#!/bin/sh
# 上网共享保障
#
# 背景：厂商 fyapp 会创建 DROP_CHAINS，把热点网段的转发流量整段丢弃：
#   Chain DROP_CHAINS
#   DROP  all  --  0.0.0.0/0        <热点网段>
#   DROP  all  --  <热点网段>       0.0.0.0/0
# 结果：客户端连上热点能拿到 IP，但所有数据包在 FORWARD 链被丢，表现为"连上没网"。
# 本模块把 ACCEPT 规则持续压在 DROP_CHAINS 之前，并保证 NAT 与转发开关正常。
# iptables 规则不持久化，因此必须由守护进程周期性巡检。

net_ensure() {
    _tif=$(tether_if)

    # 热点桥尚未就绪时不动作：此时网段会退化成 /16，插进去的是基于错误值的规则
    if ! ip link show "$_tif" >/dev/null 2>&1; then
        return 0
    fi

    _net=$(ip route show dev "$_tif" scope link 2>/dev/null | awk '$1 ~ /\// {print $1; exit}')
    if [ -z "$_net" ]; then
        return 0
    fi

    _uif=$(uplink_if)

    # 1) 转发开关
    if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != "1" ]; then
        echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
        logw "ip_forward 未开启，已置 1"
    fi

    # 2) FORWARD 放行（幂等；插到链头以压过 DROP_CHAINS）
    if ! iptables -C FORWARD -s "$_net" -j ACCEPT 2>/dev/null; then
        if iptables -I FORWARD 1 -s "$_net" -j ACCEPT 2>/dev/null; then
            logi "已插入 FORWARD 放行: -s $_net"
        else
            loge "插入 FORWARD 放行失败: -s $_net"
        fi
    fi

    if ! iptables -C FORWARD -d "$_net" -j ACCEPT 2>/dev/null; then
        if iptables -I FORWARD 1 -d "$_net" -j ACCEPT 2>/dev/null; then
            logi "已插入 FORWARD 放行: -d $_net"
        else
            loge "插入 FORWARD 放行失败: -d $_net"
        fi
    fi

    # 3) NAT：热点网段经上行接口做 MASQUERADE
    if [ -z "$_uif" ]; then
        # 无上行(未插卡/未拨号/未注册)常常是常态, 每轮(约7s)都记会刷屏淹掉真告警,
        # 改成"状态变化时只记一次": 首次出现记 WARN, 恢复后清标记以便下次再记.
        if [ ! -f /tmp/fyapp_nouplink ]; then
            logw "未找到上行接口(未插卡/未注册网络?), 跳过 NAT 检查; 恢复前不再重复记录"
            : > /tmp/fyapp_nouplink 2>/dev/null
        fi
        return 0
    fi
    rm -f /tmp/fyapp_nouplink 2>/dev/null

    if ! iptables -t nat -C POSTROUTING -s "$_net" -o "$_uif" -j MASQUERADE 2>/dev/null; then
        if iptables -t nat -A POSTROUTING -s "$_net" -o "$_uif" -j MASQUERADE 2>/dev/null; then
            logi "已补充 MASQUERADE: $_net -> $_uif"
        else
            loge "补充 MASQUERADE 失败: $_net -> $_uif"
        fi
    fi
}

# ---------------- 达量断网 ----------------
# 面板「流量管理」里设的上限写在 /webui/traffic.ini 的 liuliang=<GB>（0 或空=不限量）。
# 达到上限时切的是「热点客户端的转发」（FORWARD 链上在放行规则之前插一条 -s <网段> -j DROP），
# 而不是关掉上行或热点 —— 这样后台页面仍然可达，用户还能改大限额把自己放出来。
NG_MARK=/tmp/fyapp_ng_blocked

# 当月已用字节（rx+tx），取不到时返回 0
#
# 优先用守护进程每 10s 落盘的 /tmp/fyapp_state.json 里的 rx_month/tx_month，
# 与面板「流量管理」页显示的是同一个数（state.sh 的 state_traffic：vnstat 月值 +
# 不足 5 分钟的实时增量）。
# 不要直接读 vnstat：它是 5 分钟粒度（vnstatd 每 5 分钟才落一行），只读它会让
# 「达量断网」比面板显示的数字最多晚 5 分钟才触发（面板已超限、网却没断）。
# 该文件缺失或还没采到（如刚开机 fyapp_once 里 net_traffic_guard 排在 state_collect 之前）时，
# 退回原来的 vnstat 直接读法，保证判断不落空。
net_month_bytes() {
    if [ -f /tmp/fyapp_state.json ]; then
        _mr=$(sed -n 's/^[[:space:]]*"rx_month":[[:space:]]*\([0-9][0-9]*\).*/\1/p' /tmp/fyapp_state.json 2>/dev/null | head -n 1)
        _mt=$(sed -n 's/^[[:space:]]*"tx_month":[[:space:]]*\([0-9][0-9]*\).*/\1/p' /tmp/fyapp_state.json 2>/dev/null | head -n 1)
        case "$_mr" in ''|*[!0-9]*) _mr= ;; esac
        case "$_mt" in ''|*[!0-9]*) _mt= ;; esac
        if [ -n "$_mr" ] && [ -n "$_mt" ]; then
            echo $((_mr + _mt))
            return 0
        fi
    fi

    [ -x /webui/vnstat ] || { echo 0; return 0; }
    _nif=$(uplink_if)
    [ -n "$_nif" ] || { echo 0; return 0; }
    _nmon=$(date +%Y-%m)
    _nv=$( (cd /webui 2>/dev/null && ./vnstat -i "$_nif" 2>/dev/null) | awk -v pat="^$_nmon\$" '
        { gsub(/\|/, "") }
        $1 ~ pat {
            v1 = $2 + 0; u1 = $3; v2 = $4 + 0; u2 = $5;
            m1 = 1; m2 = 1;
            if (u1 == "KiB") m1 = 1024; else if (u1 == "MiB") m1 = 1048576;
            else if (u1 == "GiB") m1 = 1073741824; else if (u1 == "TiB") m1 = 1099511627776;
            if (u2 == "KiB") m2 = 1024; else if (u2 == "MiB") m2 = 1048576;
            else if (u2 == "GiB") m2 = 1073741824; else if (u2 == "TiB") m2 = 1099511627776;
            printf "%.0f", v1 * m1 + v2 * m2;
            exit
        }')
    [ -n "$_nv" ] || _nv=0
    echo "$_nv"
}

# 解除断网（面板「恢复连接」/ 调大限额后自动调用）
net_traffic_unblock() {
    _m=$(cat "$NG_MARK" 2>/dev/null)
    [ -n "$_m" ] || _m=$(tether_cidr)
    _n=0
    while iptables -C FORWARD -s "$_m" -j DROP 2>/dev/null; do
        iptables -D FORWARD -s "$_m" -j DROP 2>/dev/null || break
        _n=$((_n + 1))
    done
    rm -f "$NG_MARK"
    [ "$_n" -gt 0 ] && logi "已解除达量断网（移除 $_n 条 DROP）"
    return 0
}

# vnstatd 保活。
# 流量统计（面板的今日/当月流量、以及达量断网判据 net_month_bytes）全靠 vnstat，
# 而 vnstat 读的是 vnstatd 维护的 /var/lib/vnstat/vnstat.db。
# 原厂只有 cgi_traffic.sh 会在自己跑的时候顺手唤起它；换成 dev.cgi + fyapp 守护进程后
# 没人管这件事了 —— 实测 DB 根本不存在、vnstatd 也没在跑，流量永远显示 0
# （面板「统计服务」那格还硬编码写着"运行中"，是假的）。
# 这里每拍查一次，缺了就补起来，顺带覆盖重启后 DB 丢失的情况。
vnstatd_ensure() {
    [ -x /webui/vnstatd ] || return 0
    # 注意：本机 busybox 没编 pgrep（旧脚本 cgi_traffic.sh 里用了，实测 command not found），
    # 只能用 ps + grep；模式写成 [v]nstatd 避免匹配到 grep 自己。
    ps 2>/dev/null | grep -q '[v]nstatd' && return 0
    (cd /webui 2>/dev/null && ./vnstatd -d >/dev/null 2>&1)
    logi "vnstatd 未运行，已唤起"
    return 0
}

# ---------------- 充电参数重放 ----------------
# 面板改的充电参数写的是 sysfs（sgm4154x-charger/*），重启就回默认值。
# 用户设定存在 fyapp.conf（batt_ichg，单位 mA），这里每拍对一次账：
# 与当前值不一致才写回。conf 里没有该项就不动，免得覆盖驱动/硬件的默认值。
# （输入电流限制 iinlim 一项已删除：BSP 设计值由驱动决定，面板不再提供设置。）
BATT_CHG_DIR=/sys/class/power_supply/sgm4154x-charger
# ★ 2026-12-12: battery/capacity 实测冻结死值（真87%恒报19%），
#   充电阈值控制必须用活的电量计 fgu，否则"充到80%停"永远不触发。
BATT_CAP_NODE=/sys/class/power_supply/sc27xx-fgu/capacity

# ★ 2026-12-18 期望 PLMN（HPLMN 优先，IMSI 兜底）：
#   第一真值 = 卡内 EF_HPLMNwAcT(6F62) 里的 HPLMN，用 AT+CRSM 读，比 IMSI 解码更可靠
#     （实测移动卡 IMSI=46008 但卡内 HPLMNwAcT 指向 46000）。
#   只有卡内 HPLMN 全 FF（未写入）或读取失败时，才解析 IMSI 前 5/6 位作为基准。
#   ★ AT 通道限制：CRSM 会占唯一 AT 槽，所以结果必须缓存，且每卡只在开机/换卡时读一次。
HPLMN_CACHE_DIR=/tmp
_get_hplmn_crsm() {
    # 输出：成功则为 5~6 位 PLMN；卡内为空(FF)或失败则无输出
    # 编码按 3GPP TS 24.008 §10.5.1.13（octet1=MCCd2|MCCd1, octet2=MNCd3|MCCd3, octet3=MNCd2|MNCd1）
    _hp_ril=$1
    _hp_r=$(AT_CMD_TIMEOUT=8 ATCMD_NODE=$_hp_ril /sbin/atcmd 'AT+CRSM=176,28514,0,0,10' 2>/dev/null \
            | sed -n 's/^+CRSM: *144,[0-9]*,[ ]*\([0-9A-Fa-f]*\).*/\1/p')
    case "$_hp_r" in ''|*[!0-9A-Fa-f]*) return 0 ;; esac
    [ "${#_hp_r}" -ge 6 ] || return 0
    _hp_b1=$(printf '%s' "$_hp_r" | cut -c1-2)
    _hp_b2=$(printf '%s' "$_hp_r" | cut -c3-4)
    _hp_b3=$(printf '%s' "$_hp_r" | cut -c5-6)
    # 全 FF → 卡内未写 HPLMN，走兜底
    if [ "$_hp_b1" = "FF" ] && [ "$_hp_b2" = "FF" ] && [ "$_hp_b3" = "FF" ]; then
        return 0
    fi
    _hp_n1=$((0x$_hp_b1)); _hp_n2=$((0x$_hp_b2)); _hp_n3=$((0x$_hp_b3))
    _hp_mcc=$(printf '%d%d%d' $((_hp_n1 & 0xF)) $((_hp_n1 >> 4)) $((_hp_n2 & 0xF)))
    _hp_mnc3=$((_hp_n2 >> 4))
    if [ "$_hp_mnc3" -eq 15 ]; then
        _hp_mnc=$(printf '%02d' $(( (_hp_n3 >> 4) * 10 + (_hp_n3 & 0xF) )))
    else
        _hp_mnc=$(printf '%d%d%d' "$_hp_mnc3" $((_hp_n3 >> 4)) $((_hp_n3 & 0xF)))
    fi
    _hp_final="$_hp_mcc$_hp_mnc"
    case "$_hp_final" in ''|*[!0-9]*) return 0 ;; esac
    [ "${#_hp_final}" -ge 5 ] || return 0
    printf '%s' "$_hp_final"
}

# IMSI → PLMN（兜底）：取前 5 位（2位MNC）或前 6 位（3位MNC），按国内运营商归一
_plmn_from_imsi() {
    _pi_imsi=$1
    case "$_pi_imsi" in ''|*[!0-9]*) return 0 ;; esac
    [ "${#_pi_imsi}" -ge 5 ] || return 0
    _pi_mcc=$(printf '%s' "$_pi_imsi" | cut -c1-3)
    _pi_r5=$(printf '%s' "$_pi_imsi" | cut -c4-5)
    _pi_r6=$(printf '%s' "$_pi_imsi" | cut -c4-6)
    # 中国 MNC 均为 2 位（460xx），但部分 3 位有歧义，先按 2 位匹配
    case "$_pi_mcc" in
        460)
            case "$_pi_r5" in
                # ★ 2026-12-19：补 13 → 46000（实测卡1 IMSI=460130349903168，
                #   前5位 46013，但网络侧 PLMN 是 46000）。缺这条会返回 46013
                #   （该网络不存在）→ RegisterManually 必被拒 → fallback 到别家 →
                #   CEREG 2,8 断网。13 属于移动（物联卡/转售号段）。
                00|02|04|07|08|13) printf '%s' '46000' ;;
                01|06|09|10)    printf '%s' '46001' ;;
                03|05|11|12)    printf '%s' '46011' ;;
                15)             printf '%s' '46015' ;;
                *)              printf '%s%s' "$_pi_mcc" "$_pi_r6" ;;
            esac
            ;;
        *) printf '%s%s' "$_pi_mcc" "$_pi_r5" ;;
    esac
}

# 统一入口：HPLMN(卡内) → IMSI → SIM MCC/MNC
_expected_plmn() {
    _ep_ril=${1:-/ril_0}
    _ep_slot=$(printf '%s' "$_ep_ril" | tr -dc '0-9')
    _ep_cache="$HPLMN_CACHE_DIR/.hplmn_${_ep_slot}"
    # 缓存命中直接用（避免反复占 AT 通道）
    if [ -s "$_ep_cache" ]; then
        read -r _ep_c < "$_ep_cache" 2>/dev/null
        case "$_ep_c" in ''|*[!0-9]*) ;; *) printf '%s' "$_ep_c"; return 0 ;; esac
    fi
    _ep_sim=$(dbus-send --system --print-reply --dest=org.ofono "$_ep_ril" org.ofono.SimManager.GetProperties 2>/dev/null)
    # ★★★ 2026-12-19 最终定论（两平台统一，实测两组卡交叉验证得出）：
    #
    #   关键矛盾：**SIM MCC/MNC 与 EF-HPLMN 哪个更可靠，不同卡情况下并不一致**：
    #     · 新机卡1  IMSI=460130349903168 → SIM MNC=**13**，EF-HPLMN=`64F000`=**46000**
    #       网络侧 `AT+COPS=?` = `CHINA MOBILE/46000` → **EF-HPLMN 对，SIM MNC 错**
    #     · 老机卡2  IMSI=460110666517442（中国电信）→ SIM MCC/MNC=**460/11**，EF-HPLMN=**46000**
    #       但在移动网络里明显不对 → **SIM MCC/MNC 对，EF-HPLMN 错**
    #   （EF-HPLMN 被物联卡批量写卡工具统一写成 46000，所以它对移动卡"碰巧正确"、
    #     对电信卡就是错的。）
    #
    #   ★ 唯一两平台都正确的是 **IMSI 号段映射表**（_plmn_from_imsi，人工维护的
    #     运营商号段表）：46013→46000、46007→46000(移动)、46011→46011(电信)。
    #     所以顺序改为 **① IMSI 映射 → ② SIM MCC/MNC → ③ EF-HPLMN 兜底**。
    #   ★ 并且"是否注册正常"的判断完全由 `check_plmn` 的**只比 MCC** 逻辑负责，
    #     与本函数返回值无关 —— 两者职责分离，不同互相干扰。
    _ep_imsi=$(printf '%s\n' "$_ep_sim" | sed -n '/string "SubscriberIdentity"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _ep_p=$(_plmn_from_imsi "$_ep_imsi")
    if [ -n "$_ep_p" ]; then
        printf '%s' "$_ep_p" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_p"; return 0
    fi
    # ② SIM MCC/MNC
    _ep_mcc=$(printf '%s\n' "$_ep_sim" | sed -n '/string "MobileCountryCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _ep_mnc=$(printf '%s\n' "$_ep_sim" | sed -n '/string "MobileNetworkCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    case "$_ep_mcc" in ''|*[!0-9]*) _ep_mcc='' ;; esac
    case "$_ep_mnc" in ''|*[!0-9]*) _ep_mnc='' ;; esac
    if [ -n "$_ep_mcc" ] && [ -n "$_ep_mnc" ]; then
        _ep_p="$_ep_mcc$_ep_mnc"
        printf '%s' "$_ep_p" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_p"; return 0
    fi
    # ③ 卡内 HPLMNwAcT 兜底
    _ep_h=$(_get_hplmn_crsm "$_ep_ril")
    if [ -n "$_ep_h" ]; then
        printf '%s' "$_ep_h" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_h"; return 0
    fi
    return 0
}

# 换卡/ICCID 变化时清缓存（由 sim_ccid_remember 调用）
hplmn_cache_invalidate() {
    rm -f /tmp/.hplmn_0 /tmp/.hplmn_1 2>/dev/null
    return 0
}

# ★ 2026-12-18 SIM 丢失自愈（纯 DBus 版，绝不发 AT）：
#   根因：本机只有一条 AT 槽，rild 自身每 ~15s 轮询 AT+SPTESTMODE。
#   若守护再用 /sbin/atcmd 发 AT+CCID / AT+CFUN 探测，就会抢串口 →
#   实测日志出现 `parcel is too small`(125次) / `invalid RIL_Token` →
#   `radio self-powered off!` → `io_disconnect: disconnected from rild` →
#   整机重启、两张 SIM 全部重新枚举（用户感知「操作一会就不读卡」）。
#   改为纯 ofono DBus：Present=false 且曾识别过该槽时，用 SimRefresh 重新枚举。
SIM_PRESENT_MARK=/tmp/.sim_present_ts
sim_present_ensure() {
    _now=$(date +%s 2>/dev/null)
    _last=$(cat "$SIM_PRESENT_MARK" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    # ★ 2026-12-18 由 60s 缩到 15s：CFUN=0 残留会让卡彻底"消失"，
    #   60s 太久（用户已经看到卡槽不见了）。15s 仍远大于一次 dbus 往返。
    [ $((_now - _last)) -ge 15 ] 2>/dev/null || return 0
    echo "$_now" > "$SIM_PRESENT_MARK" 2>/dev/null
    for _ril in /ril_0 /ril_1; do
        _present=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
                   | sed -n '/string "Present"/{n;s/.*variant *boolean *\(.*\)/\1/p;}')
        [ "$_present" = "true" ] && continue
        # ★★ 2026-12-18 加射频检查（纯 DBus，绝不发 AT —— 老机只有一条 AT 槽，
        #   用 AT+CFUN/AT+CCID 探测会和 rild 抢串口，实测触发
        #   `parcel is too small` / `invalid RIL_Token` / `io_disconnect` → 整机重启）。
        #   切网络模式时的 CFUN=0→1 若被打断，射频停在 0，该槽 SIM 直接枚举不出来，
        #   **只发 SimRefresh 完全无效**（这就是「切几次模式卡就消失」的真因）。
        #   判据用 ofono Modem 的 Online：Online=false 即射频关闭，需要拉回。
        _online=$(dbus-send --system --print-reply --reply-timeout=4000 --dest=org.ofono "$_ril" \
                  org.ofono.Modem.GetProperties 2>/dev/null \
                  | sed -n '/string "Online"/{n;s/.*boolean \(.*\)/\1/p;}')
        if [ "$_online" = "false" ]; then
            dbus-send --system --print-reply --reply-timeout=30000 --dest=org.ofono "$_ril" \
                org.ofono.Modem.SetProperty string:Online variant:boolean:true >/dev/null 2>&1
            sleep 6
            _p2=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
                  | sed -n '/string "Present"/{n;s/.*variant *boolean *\(.*\)/\1/p;}')
            if [ "$_p2" = "true" ]; then
                logi "SIM射频已恢复: $_ril Online false->true, Present=true"
            else
                logw "SIM射频已拉回但 $_ril 仍 Present=$_p2（请检查卡是否插好）"
            fi
            continue
        fi
        # 射频正常但 Present=false：只对「曾经识别过卡」的槽重枚举，避免对空槽反复动作
        _known=$(conf_get "sim_ccid_slot$(printf '%s' "$_ril" | tr -dc '0-9')" 2>/dev/null)
        [ -n "$_known" ] || continue

        # ★★ 2026-12-19 补「Online=true 但 Present=false」（与新机同源的缺口）：
        #   CFUN=0→1 复位后射频已是 1，但 SIM 还没枚举完（ofono Present=false），
        #   此时只发 `SimRefresh` **无效** —— 它只让 ofono 重读已有卡，
        #   不会让 modem 重新给 SIM 上电做完整枚举。
        #   老机是**单 AT 槽**，不能发 AT+CFUN（会与 rild 抢串口 → parcel too small
        #   → 整机重启）。所以用**纯 DBus 的 Modem Online false→true** 等效复位：
        #   ofono 的 Online=false 会让 RIL 关掉射频，true 再打开，效果等同 CFUN=0→1。
        #   限速 60s，避免反复复位。
        # ★★★ 2026-12-19 修「空槽被反复复位」（与新机同源的坑）：
        #   用户**主动拔掉卡**后 `_known` 仍在 → 会对空槽每 60s 复位一次，
        #   反复打断另一槽的搜网/注册，且日志刷屏。
        #   先用 AT+CPIN? 的返回形态区分「无卡」与「有卡未枚举」：
        #     无卡 → 直接跳过（连 SimRefresh 都不需要，10 分钟记一次即可）
        #     有卡未枚举 → 才复位，且最多 3 次，超了彻底放弃
        _sr_slot=$(printf '%s' "$_ril" | tr -dc '0-9')
        _sr_n=$(cat "/tmp/.sim_online_reset_n$_sr_slot" 2>/dev/null)
        case "$_sr_n" in ''|*[!0-9]*) _sr_n=0 ;; esac
        [ "$_sr_n" -ge 3 ] && continue
        # 老机单 AT 槽：这一次 CPIN 探测是必要的（否则无法区分空槽/有卡未枚举），
        # 但只在 Present=false 时才发，且每个槽每 15s 最多一次（外层时间戳已限）
        _cp2=$(ATCMD_NODE=$_ril AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CPIN?' 2>/dev/null)
        case "$_cp2" in
            *error*|*ERROR*|'')
                # 无卡：不做复位，10 分钟静默一次
                _e_ts=$(cat "/tmp/.sim_empty_ts$_sr_slot" 2>/dev/null)
                case "$_e_ts" in ''|*[!0-9]*) _e_ts=0 ;; esac
                _e_now=$(date +%s 2>/dev/null); case "$_e_now" in ''|*[!0-9]*) _e_now=0 ;; esac
                if [ $(( _e_now - _e_ts )) -ge 600 ]; then
                    echo "$_e_now" > "/tmp/.sim_empty_ts$_sr_slot" 2>/dev/null
                    logi "SIM看护: $_ril 无卡，不打扰射频"
                fi
                continue
                ;;
        esac
        _sr_ts=$(cat "/tmp/.sim_online_reset_ts$_sr_slot" 2>/dev/null)
        case "$_sr_ts" in ''|*[!0-9]*) _sr_ts=0 ;; esac
        _sr_now=$(date +%s 2>/dev/null); case "$_sr_now" in ''|*[!0-9]*) _sr_now=0 ;; esac
        if [ $(( _sr_now - _sr_ts )) -ge 120 ]; then
            echo "$_sr_now" > "/tmp/.sim_online_reset_ts$_sr_slot" 2>/dev/null
            echo $((_sr_n + 1)) > "/tmp/.sim_online_reset_n$_sr_slot" 2>/dev/null
            dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_ril" \
                org.ofono.Modem.SetProperty string:Online variant:boolean:false >/dev/null 2>&1
            sleep 2
            dbus-send --system --print-reply --reply-timeout=30000 --dest=org.ofono "$_ril" \
                org.ofono.Modem.SetProperty string:Online variant:boolean:true >/dev/null 2>&1
            _pi=0
            while [ "$_pi" -lt 8 ]; do
                sleep 2; _pi=$((_pi + 1))
                _p3=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
                      | sed -n '/string "Present"/{n;s/.*variant *boolean *\(.*\)/\1/p;}')
                [ "$_p3" = "true" ] && break
            done
            if [ "$_p3" = "true" ]; then
                logi "SIM已重新枚举: $_ril Online复位后 Present=true（${_pi}x2s）"
                dbus-send --system --print-reply --dest=org.ofono "$_ril" \
                    org.ofono.SimManager.SimRefresh >/dev/null 2>&1
                sleep 2
            else
                logw "SIM Online复位后仍 Present=$_p3($_ril)，第$((_sr_n+1))次/最多3次"
            fi
            continue
        fi
        dbus-send --system --print-reply --dest=org.ofono "$_ril" \
            org.ofono.SimManager.SimRefresh >/dev/null 2>&1
        logi "SIM丢失自愈: $_ril Present=false，已发 SimRefresh(DBus)"
    done
    return 0
}

# 记录两槽 ICCID（纯 DBus，10min 一次），供上面「曾识别过」判据使用
sim_ccid_remember() {
    _now=$(date +%s 2>/dev/null)
    _last=$(cat /tmp/.sim_ccid_ts 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -ge 600 ] 2>/dev/null || return 0
    echo "$_now" > /tmp/.sim_ccid_ts 2>/dev/null
    for _ril in /ril_0 /ril_1; do
        _cc=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
              | sed -n '/string "CardIdentifier"/{n;s/.*string "\(.*\)".*/\1/p;}')
        [ -n "$_cc" ] && conf_set "sim_ccid_slot$(printf '%s' "$_ril" | tr -dc '0-9')" "$_cc" 2>/dev/null
    done
    return 0
}

# ★ 2026-12-18 全档位 PLMN 校验（老机 WiFi5 版）：
#   RIL 可能驻留错误运营商(如 46011 电信)导致 emergency/test PLMN 950D00。
#   fyapp 主循环每拍调 batt_ensure，这里做 30s 冷却，不增加 fork 压力。
#   基准 plmn_nr 只在 auto + registered 时记录，避免固化错误 PLMN。
PLMN_CHECK_MARK=/tmp/.plmn_check_ts
check_plmn() {
    _now=$(date +%s 2>/dev/null)
    _last=$(cat "$PLMN_CHECK_MARK" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -ge 30 ] 2>/dev/null || return 0
    echo "$_now" > "$PLMN_CHECK_MARK" 2>/dev/null

    _cp_pref=$(conf_get netmode_pref 2>/dev/null)
    # ★ 2026-12-19：仅5G/指定卡时以 conf netmode_ril 为准（用户选的那张卡才是持 NR 的）。
    #   老机槽2 是**电信卡**，数据卡可能会换，但"该纠正哪张卡"应看用户的档位选择，
    #   否则会对错槽做 RegisterManually（把电信卡按移动 PLMN 去注册）。
    if [ "$_cp_pref" = "NR 5G only" ]; then
        _cp_ril=$(conf_get netmode_ril 2>/dev/null)
    else
        _cp_ril=""
    fi
    case "$_cp_ril" in
        /ril_0|/ril_1) ;;
        *)
            _cp_ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
                      | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n 1)
            ;;
    esac
    case "$_cp_ril" in /ril_0|/ril_1) ;; *) _cp_ril=/ril_0 ;; esac
    # ★ 动态推导 SIM 应有 PLMN（四家运营商通用），不依赖写死映射
    _cp_want=$(_expected_plmn "$_cp_ril")
    _cp_props=$(dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" org.ofono.NetworkRegistration.GetProperties 2>/dev/null)
    _cp_status=$(printf '%s\n' "$_cp_props" | sed -n '/string "Status"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_mode=$(printf '%s\n' "$_cp_props" | sed -n '/string "Mode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_mcc=$(printf '%s\n' "$_cp_props" | sed -n '/string "MobileCountryCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_mnc=$(printf '%s\n' "$_cp_props" | sed -n '/string "MobileNetworkCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_cur="$_cp_mcc$_cp_mnc"

    [ -n "$_cp_want" ] || return 0

    # ★★ 2026-12-18 严重修复（「切几次网络就断」的根因，与新机同源）：
    #   原来直接比较 `_cp_cur != _cp_want`。但 ofono 在「切卡刚完成 / CFUN 复位中 /
    #   重新搜网中」时，MobileCountryCode/MobileNetworkCode 会**整组缺失** → _cp_cur=""
    #   空串当然 != 46008，于是判为「PLMN 错误」→ 每 30s 调一次 RegisterManually，
    #   而 RegisterManually 本身又要重附着 → 又把注册打断 → 下一拍又读空 → 死循环。
    #   日志特征：`PLMN校验纠正(): cur= -> 4600x/LTE` 反复出现，同时 PDP 承载
    #   被反复拆建，最终数据面起不来（断网）。
    #   修法：**MCC/MNC 读空就一律不做纠正**，当作"ofono 未就绪"跳过。
    case "$_cp_cur" in
        ''|*[!0-9]*)
            # ★★ 2026-12-19 补「manual 无运营商」救援（与新机对齐）：
            #   `AT+COPS?` 回 `1`（mode=manual 但**没有运营商**，无 PLMN 字段）时，
            #   ofono 的 MCC/MNC 全空 → 上面本来直接 return，**永远不自愈**。
            #   实测该状态会一直挂着（COPS=1），该槽虽不供数据但也无法被人为选网恢复。
            #   → 仅5G 时重锁主网；其余档位恢复自动选网。限速 90s。
            if [ "$_cp_mode" = "manual" ]; then
                _mr_ts=$(cat /tmp/.cops_manual_rescue_ts 2>/dev/null)
                case "$_mr_ts" in ''|*[!0-9]*) _mr_ts=0 ;; esac
                _mr_now=$(date +%s 2>/dev/null); case "$_mr_now" in ''|*[!0-9]*) _mr_now=0 ;; esac
                if [ $(( _mr_now - _mr_ts )) -ge 90 ]; then
                    echo "$_mr_now" > /tmp/.cops_manual_rescue_ts 2>/dev/null
                    if [ "$_cp_pref" = "NR 5G only" ]; then
                        _mrp=$(_expected_plmn "$_cp_ril" 2>/dev/null)
                        case "$_mrp" in ''|*[!0-9]*) _mrp="" ;; esac
                        if [ -n "$_mrp" ]; then
                            dbus-send --system --print-reply --reply-timeout=25000 --dest=org.ofono "$_cp_ril" \
                                org.ofono.NetworkRegistration.RegisterManually string:"$_mrp" variant:string:NR >/dev/null 2>&1
                            logw "COPS 停在 manual 无运营商($_cp_ril)，仅5G 已重锁主网 $_mrp/NR"
                        fi
                    else
                        dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
                            org.ofono.NetworkRegistration.Register >/dev/null 2>&1
                        logw "COPS 停在 manual 无运营商($_cp_ril)，已恢复自动选网"
                    fi
                fi
            fi
            return 0
            ;;
    esac
    [ "${#_cp_cur}" -ge 4 ] || return 0

    # 已注册且 PLMN 正确 → 直接返回（不再每拍折腾）
    if [ "$_cp_cur" = "$_cp_want" ] && [ "$_cp_status" = "registered" ]; then
        if [ "$_cp_pref" != "NR 5G only" ] && [ "$_cp_mode" = "manual" ]; then
            dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
                org.ofono.NetworkRegistration.Register >/dev/null 2>&1
        fi
        return 0
    fi

    case "$_cp_pref" in "NR 5G only") _cp_tech=NR ;; *) _cp_tech=LTE ;; esac

    # ★★ 2026-12-19 关键修复（老机槽2 是**电信卡**，用户确认）：
    #   实测老机槽2：IMSI=460110666517442 → MCC=460 / MNC=**11**，运营商"中国电信"。
    #   旧逻辑要求"当前 PLMN **完全等于**期望 PLMN" 才不干预。
    #   但同一运营商在网内有多个 PLMN 标识（电信 460/11 vs 460/03；
    #   移动 46000 vs 46011 之类），SA 驻留/跨制式切换时回报值会变。
    #   一旦不等就 RegisterManually **$_cp_want** —— 对电信卡来说，
    #   期望值若因 EF-HPLMN 批写而算成 46000（移动！），就会把电信卡
    #   硬注册到移动 PLMN → 必然被网络拒绝 → CEREG 2,8 / 无服务 / 断网。
    #   日志实锤：老机 `PLMN校验纠正: cur= -> 46000/LTE` 反复出现（41 次），
    #   这就是"电信卡用不了/频繁掉网"的直接原因。
    #   ★ 正确判据：**只比 MCC（前 3 位）**。同 MCC 不同 MNC 属于正常网络标识，
    #     一律不干预；只有跨 MCC（漫游出国）才值得纠正。
    _cp_mcc_cur=${_cp_cur%???}
    _cp_mcc_want=${_cp_want%???}
    if [ "$_cp_mcc_cur" != "$_cp_mcc_want" ]; then
        # ★ 纠正限速 60s：避免把刚起来的注册又打断
        _pc_last=$(cat /tmp/.plmn_correct_ts 2>/dev/null)
        case "$_pc_last" in ''|*[!0-9]*) _pc_last=0 ;; esac
        _pc_now=$(date +%s 2>/dev/null); case "$_pc_now" in ''|*[!0-9]*) _pc_now=0 ;; esac
        [ $(( _pc_now - _pc_last )) -ge 60 ] || return 0
        echo "$_pc_now" > /tmp/.plmn_correct_ts 2>/dev/null
        dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_cp_ril" \
            org.ofono.NetworkRegistration.RegisterManually string:"$_cp_want" variant:string:"$_cp_tech" >/dev/null 2>&1
        logi "PLMN校验纠正($_cp_pref): cur=$_cp_cur -> $_cp_want/$_cp_tech"
    elif [ "$_cp_status" = "emergency" ]; then
        # PLMN 正确但仍 emergency：手动注册会报 NotRegistered，改用 DBus Register 触发自动重选
        # ★ 不发 AT+COPS=0（会与 rild 抢唯一 AT 槽，实测导致 parcel/RIL_Token 错误与重启）
        dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
            org.ofono.NetworkRegistration.Register >/dev/null 2>&1
        logi "PLMN校验: cur=$_cp_cur 仍 emergency，已触发自动重选(DBus)"
    elif [ "$_cp_pref" != "NR 5G only" ] && [ "$_cp_mode" = "manual" ]; then
        dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
            org.ofono.NetworkRegistration.Register >/dev/null 2>&1
    elif [ "$_cp_pref" = "NR 5G only" ] && [ "$_cp_mode" = "auto" ]; then
        dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_cp_ril" \
            org.ofono.NetworkRegistration.RegisterManually string:"$_cp_want" variant:string:NR >/dev/null 2>&1
    fi
}

batt_ensure() {
    # ★★ 2026-12-19 重构（第二批）：这个函数原来是「7 件事串行」的大杂烩，
    #   而且 `sim_present_ensure` / `check_plmn` 在**主循环里又被单独调一次** →
    #   同一套逻辑每轮跑两遍（内部虽有各自的时间戳限速，但每次仍要 fork 读时间戳、
    #   做 dbus 判活，纯属浪费）。
    #   ★ 现在按「谁需要什么节拍」拆开：
    #     · batt_ensure（主循环 10s 调）= 只做**充电相关**：batt_range_ensure
    #       + rf_radio_ensure（射频看护，自带 120s 限速）
    #     · sim_present_ensure → 主循环 _tick%3（15s）单点调度
    #     · check_plmn / pdp_ensure / netmode_zero_heal / sim_ccid_remember
    #       → 统一交给 net_supervise（主循环 _tick%2，10s，内部各自限速）
    batt_range_ensure
    # 开机射频看护（reboot 验证发现的真实缺口）：实测老机 reboot 后
    # /ril_1 的 CFUN=0/Online=false → 槽2 SIM 完全不在位。用纯 DBus 优先补齐
    # （老机单 AT 槽，AT 会与 rild 抢串口），自带 120s 限速。
    rf_radio_ensure
}

# ★★ 2026-12-22 20:30：wan_data_heal —— 「有IP/PDP Active 但数据面不通」兜底自愈
#   实测场景（20:10 PDP自愈后断网 17 分钟）：
#     context1 Active=true、AT+CGACT:1,1、sipa_eth0=10.65.223.7、
#     ip route/ip rule 都正常、CEREG 2,1、CSCON 4,1、但 ping/curl 100% 丢包、
#     conntrack 出向全 UNREPLIED。
#   原 pdp_ensure 判据是「Active=false 且 无IP」，此场景永不触发 → 一直断着。
#   验证：dbus context1 Active=false→true 后 ping 立刻通、curl=200、connected=2。
#   实现：读 state 的探测失败计数（/tmp/.fy_wan_probe_fail），连续失败 >=3（已判死）
#        且探针 9s 节拍已跑过 → 做一次 PDP 重激活；限速 60s 防打死；最多连续 3 次。
wan_data_heal() {
    command -v dbus-send >/dev/null 2>&1 || return 0
    # 探测失败计数：由 state.sh 的 _conn_fast 写入（每 3s 一拍，>=3 判 no-internet）
    _wf=$(cat /tmp/.fy_wan_probe_fail 2>/dev/null)
    case "$_wf" in ''|*[!0-9]*) _wf=0 ;; esac
    [ "$_wf" -ge 3 ] || return 0
    # 必须有蜂窝数据卡
    _ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null            | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n1)
    case "$_ril" in /ril_0|/ril_1) ;; *) return 0 ;; esac
    # 必须已附着（没附着是另一回事，交给 check_plmn）
    _att=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.ConnectionManager.GetProperties 2>/dev/null            | sed -n '/string "Attached"/{n;s/.*boolean \(true\|false\).*/\1/p;}' | head -n1)
    [ "$_att" = true ] || return 0
    # 必须有 IP（无 IP 交给 pdp_ensure）
    _hasip=$(ip addr 2>/dev/null | grep -oE 'inet (10|11)\.[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
    [ -n "$_hasip" ] || return 0
    # 限速 60s
    _now=$(date +%s 2>/dev/null)
    _last=$(cat /mnt/data/.wan_data_heal 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -ge 60 ] 2>/dev/null || return 0
    echo "$_now" > /mnt/data/.wan_data_heal 2>/dev/null
    # ★★ 2026-12-22 20:35 实测修正：重激活 context1 **无效**——
    #   dbus SetProperty Active=false→true 返回成功，但 AT+CGACT? 仍是 1,1
    #   （ofono 自己又立刻激活同一条承载，IP 保持不变 10.65.223.7），
    #   数据面照样不通（ping 100% 丢包）。
    #   真正有效的是 **Modem Online false→true**（射频层重建）：
    #   实测后 sipa_eth0 重新拿到新 IP（10.65.223.7 → 10.89.243.234）、
    #   ping 57ms、connected=2、probe_fail 归零。
    #   代价：射频重建约 10~20s 无网（可接受，反正已经断了）。
    logi "WAN数据面不通(PDP有IP但ping失败): 重启射频 $(basename $_ril) Online false->true"
    dbus-send --system --print-reply --dest=org.ofono "$_ril"         org.ofono.Modem.SetProperty string:Online variant:boolean:false >/dev/null 2>&1
    sleep 2
    dbus-send --system --print-reply --dest=org.ofono "$_ril"         org.ofono.Modem.SetProperty string:Online variant:boolean:true >/dev/null 2>&1
}

# ★★★ 2026-12-19 新增：网络侧动作统一调度（替代 batt_ensure 里的散装调用）。
#   目的：把「改网络状态」的动作集中到**一处**，并且共享一个「最近动作」闸门，
#   避免 5 套独立限速器互相打断（plmn_correct 60s / plmn_manual 90~120s /
#   nr_regrab 180s / sim_reinit 300s / emergency_retry 60s×6）。
#   本函数只负责**按顺序调用**，每个子函数仍保留自己的限速（安全）。
net_supervise() {
    # 档位 0 自愈（自带 60s 限速，只在读到 0 时才真动作）
    netmode_zero_heal
    # 记录两槽 ICCID（自带 10min 限速）
    sim_ccid_remember
    # PDP 承载自愈（内部查 CGATT，未附着直接跳过）
    pdp_ensure
    # ★★ 2026-12-22 20:30 新增「有IP但数据面不通」自愈（pl_wanself_heal）：
    #   实测：断网 17 分钟时 PDP context1 Active=true、CGACT 1,1、
    #   sipa_eth0 有 IP(10.65.223.7)、路由/策略路由都正常、RREG/CSCON 都正常，
    #   但 ping/curl 全 100% 丢包、conntrack 出向全是 UNREPLIED。
    #   原 pdp_ensure 只在「Active=false 且 无IP」时才重拨 → 这场景永不触发。
    #   实测：dbus 对 context1 SetProperty Active false→true 后 ping 立刻 54ms、
    #   curl 200、connected 回到 2，即**重激活即可救回**。
    #   故这里补一个独立的兜底自愈（自带限速，避免打死）。
    wan_data_heal
    # PLMN 校验/纠回主网（自带 60s + 90s 两级限速）
    check_plmn
    # ★ 2026-12-22 从 sz50d 迁入：锁小区「持续搜网」看护（有锁未注册才动作，
    #   自带 90s 冷却 + 无锁直接返回，几乎零开销）。
    #   sz50d 去重后不再调它，改由 fyapp 统一负责。
    celllock_seek
    # Web 终端看护
    command -v ttyd_ensure >/dev/null 2>&1 && ttyd_ensure
}

# ---- 2026-12-19 两槽射频看护（开机后 ofono 常只上电第一槽）----
RF_ENSURE_MARK=/tmp/.rf_ensure_ts
rf_radio_ensure() {
    _now=$(date +%s 2>/dev/null); case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    # ★★ 2026-12-19 修「限速完全失效」（量化实测：本函数占 94 fork，batt_ensure 76%）
    #   原实现只在**_need=1（真要动作）时**才写时间戳 —— 正常路径**永不写**，
    #   于是 `_now - _last` 永远 ≥120，每次 batt_ensure(10s) 都完整跑一遍
    #   （2 槽 × dbus GetProperties + AT+CFUN? ≈ 94 fork），白烧 9 fork/s。
    #   ★ 修：**开头就写时间戳**（先占位、后面按需动作），这样真正的 120s 限速生效。
    _last=$(cat "$RF_ENSURE_MARK" 2>/dev/null); case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -ge 120 ] || return 0
    echo "$_now" > "$RF_ENSURE_MARK" 2>/dev/null

    # ★ 2026-12-19：AT+CFUN? 一次读两槽（老机是单 AT 槽，逐槽发会翻倍开销）。
    #   用带 node 的两次调用仍是必要的（atcmd 只能指定一个 node），
    #   但把「读 CFUN」合并到循环外，且**先判 Present**：无卡槽直接不做 AT 探测
    #   （射频关着的空槽对用户无意义，插卡时 sim_present_ensure 会处理）。
    _need=0
    for _r in /ril_0 /ril_1; do
        _pr=$(dbus-send --system --print-reply --dest=org.ofono "$_r" org.ofono.SimManager.GetProperties 2>/dev/null \
              | sed -n '/string "Present"/{n;s/.*variant *boolean *\(.*\)/\1/p;}')
        # 无卡槽：不做 AT 探测（省一次 AT + 3 个管道）。插卡后由 sim_present_ensure 兜。
        [ "$_pr" = "true" ] || continue
        _cf=$(ATCMD_NODE=$_r AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CFUN?' 2>/dev/null \
              | sed -n 's/^+CFUN: *//p' | tr -dc '0-9' | sed -n 1p)
        # 射频关着就补开
        if [ "$_cf" = "0" ]; then
            _need=1
            # 先用纯 DBus 试（不占 AT 通道）
            dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_r" \
                org.ofono.Modem.SetProperty string:Online variant:boolean:false >/dev/null 2>&1
            sleep 1
            dbus-send --system --print-reply --reply-timeout=25000 --dest=org.ofono "$_r" \
                org.ofono.Modem.SetProperty string:Online variant:boolean:true >/dev/null 2>&1
            sleep 3
            _cf2=$(ATCMD_NODE=$_r AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CFUN?' 2>/dev/null \
                   | sed -n 's/^+CFUN: *//p' | tr -dc '0-9' | sed -n 1p)
            if [ "$_cf2" = "0" ]; then
                # DBus 无效 → 发一次 AT（限速由外层 120s 保证）
                ATCMD_NODE=$_r AT_CMD_TIMEOUT=12 /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
                sleep 5
                _cf3=$(ATCMD_NODE=$_r AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CFUN?' 2>/dev/null \
                       | sed -n 's/^+CFUN: *//p' | tr -dc '0-9' | sed -n 1p)
                if [ "$_cf3" = "1" ]; then
                    logi "射频看护: $_r CFUN 0->1（AT 补齐）"
                else
                    logw "射频看护: $_r CFUN 仍=$_cf3，稍后重试"
                fi
            else
                logi "射频看护: $_r CFUN 0->1（DBus 补齐）"
            fi
        fi
    done
    return 0
}

# ★ 2026-12-16：档位0自愈。OTA/CFUN瞬间 NV 可能读回 0(非法)，导致卡搜不到网。
# 读到任一槽为0时写回 131(自动)/3(让位)，60s冷却防抖。只在两槽都为0或明确为0时纠。
NETMODE_HEAL_MARK=/mnt/data/.netmode_heal
netmode_zero_heal() {
    _np=$(/sbin/atcmd 'AT+SPTESTMODE?' 2>/dev/null | sed -n 's/^+SPTESTMODE: *//p' | tr -d '\r' | sed -n '1p')
    [ -n "$_np" ] || return 0
    _n1=$(printf '%s' "$_np" | cut -d, -f1 | tr -dc '0-9')
    _n2=$(printf '%s' "$_np" | cut -d, -f2 | tr -dc '0-9')
    case "$_n1:$_n2" in 0:*) ;; *:0) ;; *) return 0 ;; esac
    _now=$(date +%s 2>/dev/null)
    _last=$(cat "$NETMODE_HEAL_MARK" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -lt 60 ] 2>/dev/null && return 0
    echo "$_now" > "$NETMODE_HEAL_MARK" 2>/dev/null
    # 按配置的目标档位纠正；无配置默认 131,3
    _pref=$(conf_get netmode_pref)
    # ★ 按数据卡槽决定让位对：数据卡槽=目标码，另一槽=3让位。
    #   写死131,3会在数据卡是槽2时把它压成仅4G(用户报障根因)。
    _ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
           | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n1)
    case "$_ril" in /ril_1) _slot=2 ;; *) _slot=1 ;; esac
    case "$_pref" in
        "NR 5G only")                  _mode=128 ;;
        "NR 5G/LTE/GSM/WCDMA auto")    _mode=134 ;;
        "NSA only")                    _mode=900 ;;
        "LTE only")                    _mode=3 ;;
        *)                             _mode=131 ;;
    esac
    if [ "$_mode" = 3 ]; then
        case "$_slot" in 1) _pair='3,131' ;; *) _pair='131,3' ;; esac
    else
        case "$_slot" in 1) _pair="$_mode,3" ;; *) _pair="3,$_mode" ;; esac
    fi
    /sbin/atcmd "AT+SPTESTMODE=$_pair" >/dev/null 2>&1
    logi "网络档位自愈: 读到0, 数据卡槽$_slot 写回 $_pair"
}

# 充电上限（2026-12-15 简化）：只设 batt_chg_max（默认100）。
# 达到上限 → 写 constant_charge_current=0 停充（USB 直供电）；
# 跌到上限-5% → 恢复充电（滞回）。上限=100 不限制。
BATT_MAX_HYST=5
batt_range_ensure() {
    _node="$BATT_CHG_DIR/constant_charge_current"
    _max=$(conf_get batt_chg_max)
    case "$_max" in ''|*[!0-9]*) _max=100 ;; esac
    [ "$_max" -ge 20 ] 2>/dev/null && [ "$_max" -le 100 ] 2>/dev/null || _max=100
    if [ "$_max" -ge 100 ]; then
        # ★ 从"停充态(电流0)"恢复时，batt_apply_one 因无 batt_ichg 配置会跳过 →
        #   必须显式写回驱动默认 960mA，否则永远停在0（直供电不充电）
        _cur0=$(cat "$_node" 2>/dev/null | tr -d '
')
        if [ "$_cur0" = "0" ]; then
            printf '960000' > "$_node" 2>/dev/null
            logi "充电上限：已恢复默认充电电流 960mA"
        else
            batt_apply_one batt_ichg "$_node" 100 960
        fi
        return 0
    fi
    [ -w "$_node" ] || return 0
    _cap=$(cat "$BATT_CAP_NODE" 2>/dev/null | tr -d '\r\n')
    case "$_cap" in ''|*[!0-9]*) return 0 ;; esac
    _cur=$(cat "$_node" 2>/dev/null | tr -d '\r\n')
    case "$_cur" in ''|*[!0-9]*) return 0 ;; esac
    _resume=$((_max - BATT_MAX_HYST)); [ "$_resume" -lt 5 ] && _resume=5
    if [ "$_cap" -ge "$_max" ]; then
        [ "$_cur" -eq 0 ] && return 0
        printf '0' > "$_node" 2>/dev/null
        logi "充电上限：电量 ${_cap}% 已达上限 ${_max}%，停止充电(直供电)"
    elif [ "$_cap" -le "$_resume" ]; then
        _w=$(conf_get batt_ichg)
        case "$_w" in ''|*[!0-9]*) _w=960 ;; esac   # 未设充电电流→保持驱动默认960mA,不降速
        { [ "$_w" -ge 100 ] && [ "$_w" -le 960 ]; } || _w=960
        _want=$((_w * 1000))
        [ "$_cur" -eq "$_want" ] && return 0
        printf '%s' "$_want" > "$_node" 2>/dev/null
        logi "充电上限：电量 ${_cap}% 已降到 ${_resume}%，恢复充电 ${_w}mA"
    fi
    return 0
}

# $1=conf 键  $2=sysfs 节点  $3=下限mA  $4=上限mA
batt_apply_one() {
    _w=$(conf_get "$1")
    case "$_w" in ''|*[!0-9]*) return 0 ;; esac
    { [ "$_w" -ge "$3" ] && [ "$_w" -le "$4" ]; } || return 0
    [ -w "$2" ] || return 0
    _cur=$(cat "$2" 2>/dev/null | tr -d '\r\n')
    case "$_cur" in ''|*[!0-9-]*) return 0 ;; esac
    _want=$((_w * 1000))
    # 已经一致（或在寄存器量化误差 5% 内）就不写，免得每拍都去动充电寄存器
    _d=$((_cur - _want)); [ "$_d" -lt 0 ] && _d=$((0 - _d))
    [ "$_d" -le $((_want / 20)) ] && return 0
    printf '%s' "$_want" > "$2" 2>/dev/null
    logi "重放充电参数 $1=$_w mA"
    return 0
}

net_traffic_guard() {
    _limit=$(sed -n 's/^liuliang=//p' /webui/traffic.ini 2>/dev/null | tail -n 1 | tr -dc '0-9.')
    case "$_limit" in ''|0|0.0) net_traffic_unblock; return 0 ;; esac

    _tif=$(tether_if)
    _net=$(ip route show dev "$_tif" scope link 2>/dev/null | awk '$1 ~ /\// {print $1; exit}')
    [ -n "$_net" ] || return 0

    _cap=$(awk -v g="$_limit" 'BEGIN{printf "%.0f", g * 1073741824}')
    [ -n "$_cap" ] || return 0
    _used=$(net_month_bytes)

    if [ "$_used" -ge "$_cap" ] 2>/dev/null; then
        if [ "$(cat "$NG_MARK" 2>/dev/null)" != "$_net" ]; then
            iptables -I FORWARD 1 -s "$_net" -j DROP 2>/dev/null
            printf '%s' "$_net" > "$NG_MARK" 2>/dev/null
            logw "当月流量 ${_used}B 已达上限 ${_limit}GB，已切断 $_net 转发"
        fi
    else
        net_traffic_unblock
    fi
    return 0
}

# 打印当前转发相关规则，供 status / 调试使用
net_report() {
    echo "上行接口: $(uplink_if)"
    echo "热点接口: $(tether_if)  网段: $(tether_cidr)"
    echo "--- FORWARD ---"
    iptables -L FORWARD -n -v --line-numbers 2>/dev/null | head -n 12
    echo "--- nat POSTROUTING ---"
    iptables -t nat -L POSTROUTING -n -v 2>/dev/null | head -n 8
}

# ★ 2026-12-16：PDP 数据承载自愈。
#   故障现象：刷机后 modem 已注册 5G(Attached/NRConnected=true)，但
#   ofono context1.Active=false → 无蜂窝IP、无默认路由、全站 HTTPS 超时。
#   表现为"信号满格却没网"，且云端更新/DNS名单全失败（都是下游）。
# 判据（四个条件同时满足才动作，避免干扰用户主动断开）：
#   ① 有数据卡且 Attached=true（Modem 已注册）
#   ② context1.Active=false
#   ③ 无蜂窝IP（sipa_eth0/wwan 无 10.x 地址）
#   ④ 60s 冷却，避免频繁 dbus 写
PDP_HEAL_MARK=/mnt/data/.pdp_heal
pdp_ensure() {
    command -v dbus-send >/dev/null 2>&1 || return 0
    _ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
           | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n1)
    case "$_ril" in /ril_0|/ril_1) ;; *) return 0 ;; esac
    # 已附着才处理
    _att=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.ConnectionManager.GetProperties 2>/dev/null \
           | sed -n '/string "Attached"/{n;s/.*boolean \(true\|false\).*/\1/p;}' | head -n1)
    [ "$_att" = true ] || return 0
    # context1 Active
    _ctx=$(dbus-send --system --print-reply --dest=org.ofono "$_ril/context1" org.ofono.ConnectionContext.GetProperties 2>/dev/null \
           | sed -n '/string "Active"/{n;s/.*boolean \(true\|false\).*/\1/p;}' | head -n1)
    [ "$_ctx" = false ] || return 0
    # 无蜂窝IP（10.x/11.x 私网地址，排除 tether 的 192.168.x）
    _hasip=$(ip addr 2>/dev/null | grep -oE 'inet (10|11)\.[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
    [ -z "$_hasip" ] || return 0
    # 60s 冷却
    _now=$(date +%s 2>/dev/null)
    _last=$(cat "$PDP_HEAL_MARK" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    # 2026-12-18：切卡/切档后承载可能掉，20s 冷却让网络更快自愈
    [ $((_now - _last)) -lt 20 ] 2>/dev/null && return 0
    echo "$_now" > "$PDP_HEAL_MARK" 2>/dev/null
    # ★ 2026-12-16：激活前回填 APN（广电卡无默认APN会起不来PDP）。
    #   按运营商自动推断（广电cbnet/电信ctnet/联通3gnet/移动cmnet）。
    if [ -f "$FYAPP_LIB/apnctl.sh" ]; then
        . "$FYAPP_LIB/apnctl.sh" 2>/dev/null
        _wantapn=$(apn_auto_detect 2>/dev/null)
        [ -n "$_wantapn" ] || _wantapn=cmnet
        _curapn=$(dbus-send --system --print-reply --dest=org.ofono "$_ril/context1" \
            org.ofono.ConnectionContext.GetProperties 2>/dev/null \
            | sed -n '/string "AccessPointName"/{n;s/.*string "\(.*\)".*/\1/p;}')
        if [ "$_curapn" != "$_wantapn" ]; then
            dbus-send --system --print-reply --dest=org.ofono "$_ril/context1" \
                org.ofono.ConnectionContext.SetProperty \
                string:AccessPointName variant:string:"$_wantapn" >/dev/null 2>&1
            command -v logi >/dev/null 2>&1 && logi "PDP: 自动回填APN=$_wantapn (原=$_curapn)"
        fi
        apn_restore_auth >/dev/null 2>&1
    fi
    # 激活 PDP（dbus 参数顺序：string:属性 variant:值）
    dbus-send --system --print-reply --dest=org.ofono "$_ril/context1" \
        org.ofono.ConnectionContext.SetProperty string:Active variant:boolean:true >/dev/null 2>&1
    command -v logi >/dev/null 2>&1 && logi "PDP自愈: $_ril/context1 已附着但无数据,触发激活"
}


# ==================== Web 终端 (ttyd) ====================
# 静态二进制（官方 ttyd.aarch64 1.7.7，无 libc 依赖）通过 Web 提供 shell。
# 面板在「Web终端」页用 iframe 内嵌 http://<本机host>:7681/。
# 安全：只绑内网桥 br0、限单客户端、Check Origin；由 conf ttyd_enable 控制，
#       默认关闭，用户主动开启才拉起（避免面板一开就把 root shell 暴露到局域网）。
TTYD_BIN=/home/root/bin/ttyd
TTYD_PORT=7681
TTYD_LOCK=/tmp/ttyd.lock
ttyd_running() {
    [ -f "$TTYD_LOCK" ] || return 1
    _tp=$(cat "$TTYD_LOCK" 2>/dev/null | tr -d '\r\n ')
    [ -n "$_tp" ] || return 1
    kill -0 "$_tp" 2>/dev/null || return 1
    return 0
}
ttyd_ensure() {
    command -v conf_get >/dev/null 2>&1 || return 0
    _en=$(conf_get ttyd_enable 2>/dev/null)
    case "$_en" in 1) ;; *) _en=0 ;; esac
    if [ "$_en" != "1" ]; then
        # 关闭：若有实例则停掉
        if ttyd_running; then
            kill "$(cat "$TTYD_LOCK" 2>/dev/null)" >/dev/null 2>&1
            rm -f "$TTYD_LOCK"
            command -v logi >/dev/null 2>&1 && logi "Web终端: 已关闭"
        fi
        return 0
    fi
    [ -x "$TTYD_BIN" ] || return 0
    ttyd_running && return 0
    # ★ 2026-12-17 血泪三参数：
    #   -W 必须加：ttyd 1.7.7 默认 readonly，不加则键盘输入全被丢弃(打不了字)。
    #   不加 -O：iframe里 Origin(父页host:8080)与Host(host:7681)不符→WS 1006。
    #   不加 -m 1：浏览器reconnect/残留连接占满名额→新连接被拒。不绑br0(无IP时连不上)。
    setsid "$TTYD_BIN" -p "$TTYD_PORT" -W /bin/sh >/dev/null 2>&1 &
    echo $! > "$TTYD_LOCK" 2>/dev/null
    command -v logi >/dev/null 2>&1 && logi "Web终端: 已启动 端口 $TTYD_PORT"
    return 0
}


# ★ 2026-12-17：锁小区"持续搜网"看护（不解锁！）。
#   实测根因：SFUN=5→写SPFORCEFRQ锁→SFUN=4 后，modem 常停在 CEREG stat=2
#   （搜网中但不再主动重注册）。此时发 AT+COPS=0（自动选网）能重新触发注册，
#   且【保留锁列表】（CFUN=0→1 也会重注册但会清空锁，绝不能用）。
#   策略：有锁 + CEREG 非1/5 → 每 90s 发一次 COPS=0 踢它重搜，坚持到连上锁定小区。
#   全程不清锁、不解锁、不用 CFUN（CFUN=0→1 实测会清掉锁列表）。
#   用户明确要求：锁上后持续搜网直到命中，绝不自动放弃/解锁。
CELLLOCK_SEEK_LAST=/tmp/.celllock_seek_ts
CELLLOCK_SEEK_CD=90
celllock_seek() {
    # 有无锁定：任一张锁表有条目
    _l12=$(/sbin/atcmd 'AT+SPFORCEFRQ=12,3' 2>/dev/null | tr -d '\r' | grep SPFORCEFRQ | head -n1)
    _l16=$(/sbin/atcmd 'AT+SPFORCEFRQ=16,3' 2>/dev/null | tr -d '\r' | grep SPFORCEFRQ | head -n1)
    case "$_l12:$_l16" in
        *",3,"*) : ;;   # 有锁
        *) return 0 ;;
    esac
    # 已注册(stat 1/5) = 已连上，停手
    _st=$(/sbin/atcmd 'AT+CEREG?' 2>/dev/null | tr -d '\r' | grep CEREG | cut -d, -f2 | tr -dc '0-9')
    case "$_st" in 1|5) return 0 ;; esac
    # 未注册(2=搜网中/0=未注册/3=拒绝) + 有锁 → 冷却期内只踢一次 COPS=0
    _now=$(date +%s 2>/dev/null)
    _last=$(cat "$CELLLOCK_SEEK_LAST" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -lt "$CELLLOCK_SEEK_CD" ] 2>/dev/null && return 0
    echo "$_now" > "$CELLLOCK_SEEK_LAST" 2>/dev/null
    /sbin/atcmd 'AT+COPS=0' >/dev/null 2>&1
    command -v logi >/dev/null 2>&1 && logi "锁小区看护: 有锁但未注册(CEREG=$_st)，已触发 COPS=0 重新搜网（保留锁定）"
    return 0
}

# ============================================================================
# ★★ 2026-12-18 rild / SIM 射频看护（与 WiFi6 新机同构，wifi5 老机也要）
#
# 实机事故（老机 SN 97755174101344 复现）：
#   `kill -9 sprdrild` 后 25s，rild 仍是 NO、AT 全 error、无默认路由 → 彻底断网。
#   根因：/etc/inittab 里只有 ofono(k2)、atrouter(k3)、pwrkeyd(k4) 三条 respawn，
#   **sprdrild 和 connmand 都没有** → 挂了永远起不来，只能整机重启。
#   这与 WiFi6 新机完全同源（新机已用 sz50d.sh 的 rild_ensure 修掉）。
#
# 第二个事故：反复切网络模式时，dev.cgi 的 `CFUN=0 → CFUN=1` 若被打断，
#   射频停在 CFUN=0 → 该槽 Present=false / AT+CPIN error / AT+CCID 空 =
#   面板显示「卡槽消失」。**只发 SimRefresh 救不回来**（射频没开，卡枚举不出来）。
#
# 注意老机是**单 AT 槽**（一条等回包，连发会死锁），所以这里：
#   · 只在确实出问题时才发 AT，且串行、带超时；
#   · 读 CFUN 用 AT_CMD_TIMEOUT 短超时，避免长时间占槽。
# ============================================================================
RILD_BIN=/usr/bin/sprdrild
RILD_LIB=/usr/lib/libsprd-ril.so
RILD_RESTART_TS=/tmp/.rild_restart_ts
SIM_PRESENT_TS=/tmp/.sim_present_ts

rild_ensure() {
    pidof sprdrild >/dev/null 2>&1 && return 0
    _now=$(date +%s 2>/dev/null); case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    _last=$(cat "$RILD_RESTART_TS" 2>/dev/null); case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $(( _now - _last )) -ge 60 ] || return 0
    echo "$_now" > "$RILD_RESTART_TS" 2>/dev/null

    command -v loge >/dev/null 2>&1 && loge "rild 进程丢失，正在重新拉起"
    setsid "$RILD_BIN" -l "$RILD_LIB" >/dev/null 2>&1 &
    _i=0
    while [ "$_i" -lt 20 ]; do
        _a=$(AT_CMD_TIMEOUT=3 /sbin/atcmd 'AT' 2>/dev/null | tr -d '\r\n')
        case "$_a" in *OK*) break ;; esac
        sleep 1
        _i=$((_i + 1))
    done
    if [ "$_i" -ge 20 ]; then
        command -v logw >/dev/null 2>&1 && logw "rild 拉起后 AT 仍不可用"
        return 1
    fi
    # ofono 必须重启，否则停在 rild 消失时的死状态
    # （Online=false，SetProperty 报 NotAvailable/InProgress，靠 dbus 自愈不了）
    _op=$(cat /var/run/ofonod.pid 2>/dev/null)
    [ -n "$_op" ] || _op=$(pidof ofonod 2>/dev/null)
    [ -n "$_op" ] && kill -9 "$_op" 2>/dev/null
    sleep 12
    _j=0
    while [ "$_j" -lt 20 ]; do
        _on=$(dbus-send --system --print-reply --reply-timeout=4000 --dest=org.ofono /ril_1 \
              org.ofono.Modem.GetProperties 2>/dev/null | sed -n '/"Online"/{n;s/.*boolean \(.*\)/\1/p;}')
        [ "$_on" = "true" ] && break
        sleep 2
        _j=$((_j + 1))
    done
    command -v logi >/dev/null 2>&1 && logi "rild 已恢复(${_i}s)，ofono 重启完成 Online=${_on:-?}"
    return 0
}

