#!/bin/sh
# sz50d.sh —— WiFi6 新机(20250923/AIC8800D80) 完全接管守护 v2
# 彻底替代原厂 fyapp（去云控）：驱动/hostapd/网桥/LED/状态/面板全由我方控制。
# 保留 ofono/connman 仅作 modem + DHCP 基础设施（非云控，工作正常）。
#
# 铁律：本脚本命令行不能含 "fyapp" 字样 —— 原厂 v510 用 ps|grep fyapp 判活。
#       虽然我们禁用了 v510，仍遵守此规则以防其他脚本误判。
#
# ★ 驱动是 aic8800D80_fdrv（不是 sprdwl_ng！后者会导致内核崩溃重启）
#   modprobe 幂等安全，已加载时直接返回 0。

LOCK=/tmp/sz50d.lock
if [ -f "$LOCK" ]; then
    _old=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
        exit 0
    fi
fi
echo $$ > "$LOCK"

FYAPP_HOME=/home/root/fyapp
export FYAPP_HOME
. "$FYAPP_HOME/lib/common.sh"

# 加载我方模块函数（hotspot_ensure 绝不调用，只取查询函数）
for m in hotspot state led clients web net netenhance; do
    [ -f "$FYAPP_LIB/$m.sh" ] && . "$FYAPP_LIB/$m.sh"
done

AP_CONF_5G=/mnt/data/hostapd_compat.conf
AP_CONF_2G=/mnt/data/hostapd_2g.conf
# 按 hotspot_mode 选配置：5G 用 compat，2.4G 用原厂 2g 模板（我方改过 SSID/密码）
_ap_conf() {
    _m=$(conf_get hotspot_mode 2>/dev/null)
    case "$_m" in
        2.4|2.4G) [ -f "$AP_CONF_2G" ] && echo "$AP_CONF_2G" || echo "$AP_CONF_5G" ;;
        *)        echo "$AP_CONF_5G" ;;
    esac
}
AP_PID=/var/run/sz50_host.pid
IFACE=wlan0
BRIDGE=tether
WIFI_KO=aic8800D80_fdrv

INTERVAL=$(conf_get interval)
case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=5 ;; esac
[ "$INTERVAL" -ge 1 ] 2>/dev/null || INTERVAL=5

logi "sz50d FULL-TAKEOVER v2 started pid=$$"

# ---- 0. 网络模式回放（原厂 v510 被禁用后，没人回放 netmode_pref）----
# 新机无 atcmd，网模只能走 ofono DBus 的 TechnologyPreference。
# 开机时 RIL 常把它冲回 "LTE only"，导致配置写 5G 但实际跑 4G。
# 仅当不一致时设置，避免反复触发重附着。
_netmode_restore() {
    # ★ 2026-12-17：开机数据卡一律强制「自动131」，不回放关机前档位。
    #   用户要求「无论关机前是什么，当前卡重启后都变自动」。副卡让位3(仅4G)。
    #   同步纠正 conf 为 auto，避免面板/其它脚本读到旧档位又回放回去。
    _pref="NR 5G/LTE auto"
    conf_set netmode_pref "$_pref" 2>/dev/null
    _ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
           | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n 1)
    [ -n "$_ril" ] || _ril=/ril_0
    _cur=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.RadioSettings.GetProperties 2>/dev/null \
           | sed -n '/string "TechnologyPreference"/{n;s/.*string "\(.*\)".*/\1/p;}')
    # ofono/modem 未就绪时 _cur 为空 → 返回 1，交给循环稍后重试（开机早期常发生）
    [ -n "$_cur" ] || return 1

    # ★ 2026-12-16 修「重启后变仅4G」：RIL 开机常把两槽档位冲乱，
    #   只回放 ofono TechPref 不够——真正决定 NR 让位的是 AT+SPTESTMODE(硬件层)。
    #   必须按「数据卡在哪槽」写正确的让位对：数据卡槽=目标档位码，另一槽=3(仅4G让位)。
    #   同刻只一路带 NR(两槽都设131会 +CME ERROR:4)，另一槽必须让位。
    case "$_ril" in
        /ril_1) _slot=2 ;;
        *)      _slot=1 ;;
    esac
    # 目标档位码
    case "$_pref" in
        "NR 5G only")                  _mode=128 ;;
        "NR 5G/LTE/GSM/WCDMA auto")    _mode=134 ;;
        "NSA only")                    _mode=900 ;;
        "LTE only")                    _mode=3 ;;
        *)                             _mode=131 ;;   # NR 5G/LTE auto
    esac
    if [ "$_mode" = 3 ]; then
        # 目标本就是仅4G：数据卡槽=3，另一槽维持原样(不强行改)
        case "$_slot" in 1) _pair="3,131" ;; *) _pair="131,3" ;; esac
    else
        # 目标带NR：数据卡槽=目标码，另一槽=3 让位
        case "$_slot" in 1) _pair="$_mode,3" ;; *) _pair="3,$_mode" ;; esac
    fi
    # 读当前AT档位，只在不一致时写(避免每次开机重复触发重附着)
    _atnp=$(/sbin/atcmd 'AT+SPTESTMODE?' 2>/dev/null | sed -n 's/^+SPTESTMODE: *//p' | tr -d '\r' | sed -n '1p')
    _atcur=$(printf '%s' "$_atnp" | cut -d, -f1-2)
    if [ -n "$_atcur" ] && [ "$_atcur" != "$_pair" ]; then
        /sbin/atcmd "AT+SPTESTMODE=$_pair" >/dev/null 2>&1
        logi "网模回放(AT): 槽$_slot 数据卡, 档位 $_atcur -> $_pair ($_pref)"
    fi

    [ "$_cur" = "$_pref" ] && return 0
    dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.RadioSettings.SetProperty \
        string:TechnologyPreference "variant:string:$_pref" >/dev/null 2>&1
    sleep 2
    _new=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.RadioSettings.GetProperties 2>/dev/null \
           | sed -n '/string "TechnologyPreference"/{n;s/.*string "\(.*\)".*/\1/p;}')
    if [ "$_new" = "$_pref" ]; then
        logi "网模回放(ofono): $_ril $_cur -> $_pref"
        return 0
    fi
    return 1
}

# ---- 1. 驱动加载（幂等，正确驱动）----
_wifi_ko_ensure() {
    if ! grep -q "$WIFI_KO" /proc/modules 2>/dev/null; then
        modprobe "$WIFI_KO" >/dev/null 2>&1
        sleep 3
        grep -q "$WIFI_KO" /proc/modules 2>/dev/null && logi "驱动已加载: $WIFI_KO" || logw "驱动加载失败: $WIFI_KO"
    fi
}

# ---- 2. 压制 wpa_supplicant（connman 的 STA，与 AP 模式互斥）----
_kill_wpa() {
    for _wp in $(pidof wpa_supplicant 2>/dev/null); do
        kill "$_wp" 2>/dev/null
    done
}

# ---- 3. AP 启动（复刻原厂 FUN_004137ac + 前置驱动/rfkill）----
_ap_start() {
    AP_CONF=$(_ap_conf)
    [ -f "$AP_CONF" ] || { loge "AP 配置不存在: $AP_CONF"; return 1; }
    # 若 hostapd 已真正 ENABLED，直接复用，避免无谓 down/up 导致 WiFi 抖动
    if _ap_alive && hostapd_cli -p /mnt/data -i "$IFACE" status 2>/dev/null | grep -q '^state=ENABLED'; then
        return 0
    fi
    _wifi_ko_ensure
    _kill_wpa
    rfkill unblock wlan 2>/dev/null
    # ★ 清残留控制 socket：上次 hostapd 异常退出会留下 /mnt/data/<iface>，
    #   新实例绑定失败 → ctrl_iface not configured → 卡在 COUNTRY_UPDATE 永不 ENABLED。
    rm -f "/mnt/data/$IFACE" 2>/dev/null
    # 清僵死的旧 hostapd（能进到这里说明 AP 未 ENABLED，旧进程一律清掉）
    for _hp in $(pidof hostapd 2>/dev/null); do kill -9 "$_hp" 2>/dev/null; done
    rm -f "$AP_PID" 2>/dev/null
    ifconfig "$IFACE" down 2>/dev/null
    sleep 1
    /usr/sbin/hostapd -s -B "$AP_CONF" -i "$IFACE" -P "$AP_PID" -dd >/dev/null 2>&1
    # ★ 必须等真正 ENABLED（ACS 选信道可能要十几秒），只看 PID 存活会"假成功"
    _i=0
    while [ "$_i" -lt 25 ]; do
        hostapd_cli -p /mnt/data -i "$IFACE" status 2>/dev/null | grep -q '^state=ENABLED' && break
        sleep 1
        _i=$((_i + 1))
    done
    if ! hostapd_cli -p /mnt/data -i "$IFACE" status 2>/dev/null | grep -q '^state=ENABLED'; then
        loge "hostapd 启动失败(未达 ENABLED)"
        return 1
    fi
    logi "AP 已启动: $(grep '^ssid=' "$AP_CONF")"
    return 0
}

_ap_alive() {
    # ★★ 2026-12-22 18:55 修「老机 AP 每 10s 判死 → 反复 _ap_start → 日志刷屏」：
    #   老机上实际跑的是 fyapp 的 hotspot.sh（hostapd 由 hs_start 起），
    #   它的 pid 文件是 /var/run/fyapp_hostapd.pid，而本脚本 AP_PID 指向
    #   /var/run/sz50_host.pid（不存在）→ _ap_alive 恒 false。
    #   后果：每 10s 调一次 _ap_start → 读 /mnt/data/hostapd_compat.conf（不存在）
    #   → loge "AP 配置不存在"，fyapp.log 一天刷 5232 条。
    #   修法：AP_PID 缺失/失效时兜底认 fyapp 的 pidfile。只认活进程，
    #   不认死文件（kill -0 失败照旧返回 false，保证真死时仍能拉起）。
    if [ -f "$AP_PID" ] && kill -0 "$(cat "$AP_PID" 2>/dev/null)" 2>/dev/null; then
        return 0
    fi
    for _alt in /var/run/fyapp_hostapd.pid; do
        [ -f "$_alt" ] || continue
        kill -0 "$(cat "$_alt" 2>/dev/null)" 2>/dev/null && return 0
    done
    return 1
}

# WiFi 总开关：hotspot_autostart=0 时守护不拉起 AP（面板开关用）
_wifi_enabled() {
    _v=$(conf_get hotspot_autostart 2>/dev/null)
    [ "$_v" = "0" ] && return 1
    return 0
}

_ap_stop_for_off() {
    for _p in $(pidof hostapd 2>/dev/null); do kill "$_p" 2>/dev/null; done
    rm -f "$AP_PID" 2>/dev/null
    rm -f "/mnt/data/$IFACE" 2>/dev/null
}

# ---- 3b. 网桥看护（独立，必须验证 brport，否则 WiFi 客户端拿不到 DHCP）----
# 关键：wlan0 必须在 tether 桥里，DHCP/DNS(192.168.0.1) 才能服务 WiFi 客户端。
# hostapd 刚起来时接口处于中间态，addif 可能失败，故独立巡检 + 验证。
_bridge_in() {
    [ -d "/sys/class/net/$IFACE/brport" ] && return 0
    grep -qw "$IFACE" "/sys/class/net/$BRIDGE/brif" 2>/dev/null && return 0
    return 1
}

_bridge_ensure() {
    _bridge_in && return 0
    # wlan0 必须 UP 才能加桥（hostapd 起来后会置 UP）
    _j=0
    while [ "$_j" -lt 5 ]; do
        brctl addif "$BRIDGE" "$IFACE" 2>/dev/null
        sleep 1
        _bridge_in && { logi "wlan0 已加入 $BRIDGE 桥"; return 0; }
        _j=$((_j + 1))
    done
    logw "wlan0 加桥失败（WiFi 客户端将无法获取 IP）"
    return 1
}

# ---- 4. Web 看护 ----
_web_ensure() {
    pidof thttpd >/dev/null 2>&1 && return 0
    /usr/sbin/thttpd -C /etc/thttpd.conf -i /var/run/thttpd.pid \
        -h 192.168.0.1 -p 80 -u root >/dev/null 2>&1
    logi "thttpd 已补拉"
}

# ---- 4c. 清除 connman 对 WiFi 客户端的 100Kbit 限速 ----
# connman 会给每个 DHCP 客户端在【两个方向】都加 htb 限速（50Kbit/100Kbit）：
#   - tether 桥（下行，发给客户端）
#   - sipa_eth0（上行，客户端出网）—— 这个最容易被漏掉，导致上网慢
# 100Kbit≈12KB/s，加载 app.js(152KB) 要十几秒 → 浏览器转圈超时。
_clear_qos_one() {
    _dev="$1"
    echo "$_dev" | grep -q '^$' && return 0
    [ -d "/sys/class/net/$_dev" ] || return 0
    tc qdisc show dev "$_dev" 2>/dev/null | grep -q htb || return 0
    tc qdisc del dev "$_dev" root 2>/dev/null
    logi "已清除 $_dev 上的 connman 限速(qdisc)"
}
_clear_qos() {
    _clear_qos_one "$BRIDGE"
    # 上行口：从默认路由接口动态获取（sipa_eth0）
    _uplink=$(ip route 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
    [ -n "$_uplink" ] && [ "$_uplink" != "$BRIDGE" ] && _clear_qos_one "$_uplink"
}

# ---- 5. 清除 connman 的强制门户 DNAT 劫持 ----
# connman 1.37 定制版会在客户端 DHCP 上线时添加：
#   -A PREROUTING -s <client>/32 -p tcp --dport 80 -j DNAT --to 192.168.0.1:80
# 把客户端所有 HTTP 请求劫持到本机 → 触发原厂登录墙/弹登录页。
# 彻底替换后不需要它，持续删除（connman 会在新客户端上线时再加，故需巡检）。
_clear_dnat() {
    # connman 规则格式固定：-A PREROUTING -s <IP>/32 -p tcp -m tcp --dport 80 -j DNAT --to-destination 192.168.0.1:80
    _rules=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -- '--dport 80' | grep 'DNAT' | grep -- '--to-destination 192.168.0.1')
    [ -z "$_rules" ] && return 0
    echo "$_rules" | while IFS= read -r _r; do
        _src=$(echo "$_r" | sed -n 's/.*-s \([0-9.]*\)[^ ]* .*/\1/p')
        [ -n "$_src" ] && iptables -t nat -D PREROUTING -s "$_src/32" -p tcp -m tcp --dport 80 -j DNAT --to-destination 192.168.0.1:80 2>/dev/null
    done
    logi "已清除 connman 门户 DNAT 劫持"
}

# 首次启动
NETMODE_OK=0
_netmode_restore && NETMODE_OK=1
_wifi_ko_ensure
_kill_wpa
if _wifi_enabled; then
    _ap_start || logw "首次 AP 启动失败，循环会重试"
else
    _ap_stop_for_off
    logi "WiFi 开关为关，跳过 AP 启动"
fi
sleep 2
_wifi_enabled && _bridge_ensure
# DHCP/DNS 由 connman gadget tethering 提供，不自己起 udhcpd（避免抢 67 端口）
_clear_dnat
_clear_qos

_tick=0
while true; do
    _tick=$((_tick + 1))

    # ============================================================
    # ★★ 2026-12-22 去重改造（CPU 优化）：
    #   本机同时跑 `fyapp __daemon`（1s 节拍）与本脚本（5s 节拍），
    #   实测两者重复执行 9 个函数：state_collect / led_update / net_ensure /
    #   netmode_zero_heal / pdp_ensure / clients_update / web_ensure /
    #   celllock_seek / ttyd_ensure。
    #   其中 state_collect 单次耗时 1.44s，在 1s 节拍上本来就超时，还被跑两遍。
    #   ★ 现在本脚本**只保留 fyapp 没有的职责**：
    #       _ap_alive / _ap_start / _ap_stop_for_off / _bridge_ensure（AP+桥看护）
    #       _kill_wpa（压制 wpa 抢 wlan0）
    #       _clear_dnat / _clear_qos（门户 DNAT / QoS 残留清理）
    #       ne_keep（netenhance 巡检）
    #       _netmode_restore（网模回放，fyapp 无此逻辑）
    #   其余全部交给 fyapp，避免双跑。
    # ============================================================

    # 网模回放：开机早期 ofono 未就绪会失败，每 30s 重试直到成功（成功后不再动）
    if [ "$NETMODE_OK" = "0" ] && [ $((_tick % 6)) -eq 0 ]; then
        _netmode_restore && NETMODE_OK=1
    fi

    # 每 10s：压制 wpa + AP 看护 + 桥看护 + NAT + 清门户 DNAT
    if [ $((_tick % 2)) -eq 0 ]; then
        _kill_wpa
        if _wifi_enabled; then
            _ap_alive || { _ap_start; sleep 2; }
            _bridge_ensure
        else
            _ap_stop_for_off
        fi
        _clear_dnat
        _clear_qos
    fi

    # 网络增强巡检（DNS转发/广告拦截/IPv6端口转发，10s）
    if [ $((_tick % 2)) -eq 0 ]; then
        command -v ne_keep >/dev/null 2>&1 && ne_keep
    fi

    sleep "$INTERVAL"
done
