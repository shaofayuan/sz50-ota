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
# ★ 2026-12-24：补 storage_fix（老机 sz50d 与 fyapp 共用 lib/storage_fix.sh 函数，启动后也固化一次）
for m in storage_fix hotspot state led clients web net netenhance; do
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

# ==================== 方案 A（老机，2026-12-23）：WiFi AP 交回 connman ====================
# 与稳定机 97755173938921 对齐：hostapd/udhcpd 全部停用，wlan0 由 connmand 的
# wpa_supplicant AP 模式 + tether 桥提供（fyapp 的 hotspot.sh 走 hs_cm_* 分支看护）。
# 本脚本在老机只保留「网模回放(_netmode_restore) + 网络增强巡检(ne_keep)」，
# 绝不能再做下面这些（全部会打死 connman 的 AP）：
#   · _kill_wpa      → 杀 wpa_supplicant，connman 不会自己重拉，AP 直接消失
#   · _ap_start      → 起 hostapd 抢 wlan0；老机没有 /mnt/data/hostapd_compat.conf
#   · _bridge_ensure → 手工 brctl addif 与 connman tether 管理打架
#   · _clear_dnat / _clear_qos → connman 自己维护 NAT/qdisc，不干预
#   · _wifi_ko_ensure → 老机是 sprdwl_ng，不是 aic8800D80_fdrv
CM_MODE=1
command -v connmanctl >/dev/null 2>&1 || CM_MODE=0
[ -f /var/lib/connman/settings ] || CM_MODE=0

# ---- 0. 网络模式回放（原厂 v510 被禁用后，没人回放 netmode_pref）----
# 新机无 atcmd，网模只能走 ofono DBus 的 TechnologyPreference。
# 开机时 RIL 常把它冲回 "LTE only"，导致配置写 5G 但实际跑 4G。
# 仅当不一致时设置，避免反复触发重附着。
_netmode_restore() {
    # ★★ 2026-12-23 v4d：不再硬编码 auto、不再 conf_set 覆盖面板设定的档位。
    #   原逻辑会把 conf 的 netmode_pref 强改 "NR 5G/LTE auto"（面板 12:23 设为
    #   NSA only 会被静默改回），且重启 sz50d 会触发 AT+SPTESTMODE 写入导致重附着。
    #   现改为：只读 conf 档位，不写 conf；AT/ ofono 不一致只记日志不动手。
    _pref=$(conf_get netmode_pref 2>/dev/null)
    [ -n "$_pref" ] || return 0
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
        # ★★ v4d：只观测不写 AT（避免重启 sz50d 触发 AT+SPTESTMODE 重附着；切档由面板负责）
        logw "网模不一致(仅记录未写): 槽$_slot 数据卡, AT档位 $_atcur != 期望 $_pair ($_pref)"
    fi

    # ★★ v4d：ofono TechPref 与 conf 不一致时同样只记日志，不主动 SetProperty
    if [ "$_cur" != "$_pref" ]; then
        logw "网模不一致(ofono, 仅记录未写): $_ril TechPref=$_cur 期望=$_pref"
    fi
    return 0
}

# ---- 1. 驱动加载（幂等，正确驱动）----
_wifi_ko_ensure() {
    # ★ 2026-12-23 v3：grep /proc/modules → 内建读（0 fork）
    _has_ko=0
    while read -r _km 2>/dev/null || [ -n "$_km" ]; do
        case "$_km" in "$WIFI_KO"|"$WIFI_KO "[0-9]*|"$WIFI_KO "[!0-9]*) _has_ko=1; break ;; esac
    done < /proc/modules
    if [ "$_has_ko" = 0 ]; then
        modprobe "$WIFI_KO" >/dev/null 2>&1
        sleep 3
        _has_ko=0
        while read -r _km 2>/dev/null || [ -n "$_km" ]; do
            case "$_km" in "$WIFI_KO"|"$WIFI_KO "[0-9]*|"$WIFI_KO "[!0-9]*) _has_ko=1; break ;; esac
        done < /proc/modules
        [ "$_has_ko" = 1 ] && logi "驱动已加载: $WIFI_KO" || logw "驱动加载失败: $WIFI_KO"
    fi
}

# ---- 2. 压制 wpa_supplicant（connman 的 STA，与 AP 模式互斥）----
_kill_wpa() {
    # ★ 2026-12-23 v3：pidof(5 fork)+子壳 → 内建扫 /proc/*/comm（0 fork）
    if _pids_by_comm wpa_supplicant; then
        for _wp in $_PIDS; do kill "$_wp" 2>/dev/null; done
    fi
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
    # ★ 2026-12-23 v3：$(cat) 子壳 → 内建 read（每 10s 调，原 2~4 fork → 0）
    _ap=""
    [ -f "$AP_PID" ] && read -r _ap 2>/dev/null < "$AP_PID" || :
    [ -n "$_ap" ] && kill -0 "$_ap" 2>/dev/null && return 0
    for _alt in /var/run/fyapp_hostapd.pid; do
        [ -f "$_alt" ] || continue
        _ap=""
        read -r _ap 2>/dev/null < "$_alt" || :
        [ -n "$_ap" ] && kill -0 "$_ap" 2>/dev/null && return 0
    done
    return 1
}

# WiFi 总开关：hotspot_autostart=0 时守护不拉起 AP（面板开关用）
_wifi_enabled() {
    # ★ 2026-12-23 v3：$(conf_get) → _conf_get_raw（去子壳）
    _conf_get_raw hotspot_autostart
    [ "$_CGV" = "0" ] && return 1
    return 0
}

_ap_stop_for_off() {
    # ★ 2026-12-23 v3：pidof(5 fork)+子壳 → 内建（0 fork）
    if _pids_by_comm hostapd; then
        for _p in $_PIDS; do kill "$_p" 2>/dev/null; done
    fi
    rm -f "$AP_PID" 2>/dev/null
    rm -f "/mnt/data/$IFACE" 2>/dev/null
}

# ---- 3b. 网桥看护（独立，必须验证 brport，否则 WiFi 客户端拿不到 DHCP）----
# 关键：wlan0 必须在 tether 桥里，DHCP/DNS(192.168.0.1) 才能服务 WiFi 客户端。
# hostapd 刚起来时接口处于中间态，addif 可能失败，故独立巡检 + 验证。
_bridge_in() {
    [ -d "/sys/class/net/$IFACE/brport" ] && return 0
    # ★★ 2026-12-23 v4：grep -qw 外部进程(2 fork/10s) -> glob 精确成员（0 fork）
    for _bi in "/sys/class/net/$BRIDGE/brif/"*; do
        [ "${_bi##*/}" = "$IFACE" ] && return 0
    done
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
    # ★★ 2026-12-23 v4：echo|grep 子壳(2 fork) -> 空串测试; tc|grep 管道(3 fork) ->
    #   tc 重定向文件 + 内建匹配（1 fork）。原每 dev 5 fork × 2 dev / 10s。
    [ -n "$_dev" ] || return 0
    [ -d "/sys/class/net/$_dev" ] || return 0
    tc qdisc show dev "$_dev" 2>/dev/null > /tmp/.sz50d_qdisc.out
    _qd=""; IFS= read -r _qd < /tmp/.sz50d_qdisc.out 2>/dev/null || :
    case "$_qd" in *htb*) ;; *) return 0 ;; esac
    tc qdisc del dev "$_dev" root 2>/dev/null
    logi "已清除 $_dev 上的 connman 限速(qdisc)"
}
_clear_qos() {
    _clear_qos_one "$BRIDGE"
    # 上行口：从默认路由接口动态获取（sipa_eth0）
    # ★ 2026-12-23 v3：ip route|awk 子壳 → 内建读 /proc/net/route（0 fork）
    _uplink=""
    while read -r _rn _rd 2>/dev/null || [ -n "$_rn" ]; do
        [ "$_rd" = "00000000" ] || continue
        _uplink=$_rn
        break
    done < /proc/net/route
    _uplink=${_uplink:-sipa_eth0}
    [ -n "$_uplink" ] && [ "$_uplink" != "$BRIDGE" ] && _clear_qos_one "$_uplink"
}

# ---- 5. 清除 connman 的强制门户 DNAT 劫持 ----
# connman 1.37 定制版会在客户端 DHCP 上线时添加：
#   -A PREROUTING -s <client>/32 -p tcp --dport 80 -j DNAT --to 192.168.0.1:80
# 把客户端所有 HTTP 请求劫持到本机 → 触发原厂登录墙/弹登录页。
# 彻底替换后不需要它，持续删除（connman 会在新客户端上线时再加，故需巡检）。
_clear_dnat() {
    # connman 规则格式固定：-A PREROUTING -s <IP>/32 -p tcp -m tcp --dport 80 -j DNAT --to-destination 192.168.0.1:80
    # ★ 2026-12-23 v3：原 iptables|grep×3 + 每行 echo|sed 子壳 → 一次取回内建解析（命中才 1 fork 删）
    # ★★ 2026-12-23 v4：$(iptables ...) 子壳(1 fork) -> 重定向文件 read -d ''（0 子壳）
    iptables -t nat -S PREROUTING 2>/dev/null > /tmp/.sz50d_natpr.out
    _raw=""
    [ -s /tmp/.sz50d_natpr.out ] && IFS= read -r -d '' _raw < /tmp/.sz50d_natpr.out 2>/dev/null
    _dnat=""
    while [ -n "$_raw" ]; do
        _r=${_raw%%$'\n'*}
        case "$_raw" in *$'\n'*) _raw=${_raw#*$'\n'} ;; *) _raw="" ;; esac
        case "$_r" in *'--dport 80'*'DNAT'*'--to-destination 192.168.0.1'*) ;; *) continue ;; esac
        _src=""
        _rest=$_r
        case "$_rest" in *' -s '*) _rest=${_rest#*' -s '}; _src=${_rest%% *}; _src=${_src%%/*} ;; esac
        [ -n "$_src" ] || continue
        iptables -t nat -D PREROUTING -s "$_src/32" -p tcp -m tcp --dport 80 -j DNAT --to-destination 192.168.0.1:80 2>/dev/null
        _dnat=1
    done
    [ -n "$_dnat" ] && logi "已清除 connman 门户 DNAT 劫持"
}

# 首次启动
NETMODE_OK=0
_netmode_restore && NETMODE_OK=1
if [ "$CM_MODE" = "1" ]; then
    # ★★ 方案 A：AP 由 connman 提供，启动时只确保 connmand 在跑（并补一次 wlan0 检测）
    _pcomm_running connmand || {
        logw "connmand 未运行，拉起"
        setsid /usr/sbin/connmand -n -d >/tmp/.fyapp_cm.log 2>&1 </dev/null &
        sleep 2
    }
    logi "方案A: WiFi AP 由 connman 接管（不再运行 hostapd/udhcpd）"
else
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
fi

# ★★ 2026-12-23 v4：主循环 sleep "$INTERVAL"(1 fork/5s) -> FIFO + 内建 read -t
#   （与 pwrkeyd/atcollect/ledw 同款；禁用 /dev/zero 防忙转）。mkfifo 失败退回 sleep。
_SZ_FF=/tmp/.sz50d_sleep.fifo
rm -f "$_SZ_FF" 2>/dev/null
_SZ_FW=0
if mkfifo "$_SZ_FF" 2>/dev/null && exec 8<>"$_SZ_FF" 2>/dev/null; then
    _SZ_FW=1
    trap 'rm -f /tmp/.sz50d_sleep.fifo 2>/dev/null' EXIT
    trap 'rm -f /tmp/.sz50d_sleep.fifo 2>/dev/null; exit 0' TERM INT
fi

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
    # ★★ 方案 A：connman 接管模式（老机）下这些全部不做 —— AP/桥/DHCP/NAT 由 connman 管，
    #   本脚本只负责 connmand 进程保活；AP 失活自愈交给 fyapp 的 hotspot_ensure。
    if [ $((_tick % 2)) -eq 0 ]; then
        if [ "$CM_MODE" = "1" ]; then
            _pcomm_running connmand || {
                logw "connmand 不在，重新拉起"
                setsid /usr/sbin/connmand -n -d >/tmp/.fyapp_cm.log 2>&1 </dev/null &
            }
        else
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
    fi

    # 网络增强巡检（DNS转发/广告拦截/IPv6端口转发，10s）
    if [ $((_tick % 2)) -eq 0 ]; then
        command -v ne_keep >/dev/null 2>&1 && ne_keep
    fi

    if [ "$_SZ_FW" = "1" ]; then
        read -t "$INTERVAL" _z <&8 2>/dev/null || :
    else
        sleep "$INTERVAL"
    fi
done
