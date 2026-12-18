#!/bin/sh
# clients.sh —— 接入客户端管理（阶段7）
# 依赖: common.sh、hotspot.sh（AP 已由 mifi 自管 hostapd）
#
# 平台事实（2026-09-27 本机实测，勿凭经验改）：
#   1. AP 由本程序的 hostapd 提供，站点列表走 hostapd 控制口：
#        hostapd_cli -i wlan0 all_sta
#      每个站点以一行 MAC 开头，随后是 key=value 明细（rx_bytes/tx_bytes/signal...）。
#      （旧方案用 connman+wpa_supplicant，站点接口在本驱动恒为空，已弃用。）
#   2. 踢人：hostapd_cli -i wlan0 deauthenticate <mac>
#   3. 黑白名单：hostapd 的 macaddr_acl + accept/deny_mac_file。
#      文件名沿用 connman 时代的 /var/lib/wifi/hostapd.{accept,deny}，
#      面板"恢复出厂"清空这两个文件仍然有效。
#      名单改动需重启 hostapd 才生效（hostapd 启动时读名单文件），本模块负责。
#   4. MAC 用小写。最大连接数上限 10（面板同步收敛）。
#   5. 拉黑后要再踢一次才会立刻掉线。

CL_MSG=""
CL_HOSTAPD_DENY=/var/lib/wifi/hostapd.deny
CL_HOSTAPD_ACCEPT=/var/lib/wifi/hostapd.accept
CL_MAX_MIN=1
CL_MAX_MAX=10

# ---------------- 底层封装 ----------------

# hostapd_cli：复用 hotspot.sh 的封装（带子命令、< /dev/null、超时）
cl_hc() {
    if command -v hs_cli >/dev/null 2>&1; then
        hs_cli "$@"
    else
        hostapd_cli -i wlan0 "$@" < /dev/null 2>&1
    fi
}

# ---------------- 读取 ----------------

# 无线站点：每行 "MAC 信号 收字节 发字节"（沿用旧 4 列格式，下游解析不用改）
clients_wifi_stations() {
    cl_hc all_sta 2>/dev/null | awk '
        function flush() {
            if (mac != "") print mac, (sig == "" ? "-100" : sig), (rx == "" ? "0" : rx), (tx == "" ? "0" : tx)
        }
        length($0) == 17 && $0 ~ /^[0-9a-fA-F:]+$/ { flush(); mac = tolower($0); rx = ""; tx = ""; sig = ""; next }
        /^rx_bytes=/ { rx = substr($0, index($0, "=") + 1) }
        /^tx_bytes=/ { tx = substr($0, index($0, "=") + 1) }
        /^signal=/   { sig = substr($0, index($0, "=") + 1) }
        END { flush() }
    '
}

# 黑名单 / 白名单里的 MAC（hostapd 名单文件，每行一个 MAC）
clients_blocked_macs() { awk '!/^#/ && length($1) == 17 { print tolower($1) }' "$CL_HOSTAPD_DENY" 2>/dev/null; }
clients_allowed_macs() { awk '!/^#/ && length($1) == 17 { print tolower($1) }' "$CL_HOSTAPD_ACCEPT" 2>/dev/null; }

# ACL 模式：blacklist / whitelist（读 fyapp.conf，回退 connman 旧值）
clients_acl_mode() {
    if command -v hotspot_acl >/dev/null 2>&1; then
        hotspot_acl
    else
        _m=$(sed -n 's/^Tethering.AclMode=//p' /var/lib/connman/settings 2>/dev/null | tail -n 1 | tr -d '\r')
        [ "$_m" = "whitelist" ] && echo whitelist || echo blacklist
    fi
}

# MAC -> IP（查 ARP 表）
cl_ip_of_mac() {
    awk -v m="$1" 'NR > 1 && tolower($4) == m { print $1; exit }' /proc/net/arp 2>/dev/null
}

# ---------------- 校验 ----------------

cl_valid_mac() {
    printf '%s' "$1" | grep -qiE '^([0-9a-f][0-9a-f]:){5}[0-9a-f][0-9a-f]$'
}

cl_norm_mac() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

# ---------------- 名单文件 ----------------

cl_file_add() {
    _f=$1; _m=$2
    mkdir -p "$(dirname "$_f")" 2>/dev/null
    touch "$_f" 2>/dev/null
    grep -qx "$_m" "$_f" 2>/dev/null || echo "$_m" >> "$_f"
}

cl_file_del() {
    _f=$1; _m=$2
    [ -f "$_f" ] || return 0
    sed -i "/^$_m\$/d" "$_f" 2>/dev/null
}

# 名单改动生效：重启 hostapd 让它重读名单文件（热点未运行时无需重启）
cl_apply_acl() {
    command -v hotspot_is_up >/dev/null 2>&1 || return 0
    if command -v hotspot_is_up >/dev/null 2>&1 && hotspot_is_up; then
        hotspot_restart
    fi
}

# ---------------- 操作 ----------------

# 踢下线
client_kick() {
    _m=$(cl_norm_mac "$1")
    cl_valid_mac "$_m" || { CL_MSG="MAC 格式无效（应为 aa:bb:cc:dd:ee:ff）"; return 1; }
    _r=$(cl_hc deauthenticate "$_m" 2>/dev/null)
    if printf '%s' "$_r" | grep -q '^OK$'; then
        CL_MSG="已把 $_m 踢下线"
        return 0
    fi
    # hostapd 对已离线的 MAC 也会回 OK；只有真正报错才提示
    case "$_r" in
        *FAIL*|*"not found"*) CL_MSG="踢下线失败: $(printf '%s' "$_r" | tr '\n' ' ')"; return 1 ;;
    esac
    CL_MSG="已把 $_m 踢下线"
    return 0
}

# 加入黑名单（并立刻踢掉；前提是 ACL 处于黑名单模式）
client_block() {
    _m=$(cl_norm_mac "$1")
    cl_valid_mac "$_m" || { CL_MSG="MAC 格式无效（应为 aa:bb:cc:dd:ee:ff）"; return 1; }

    if [ "$(clients_acl_mode)" != "blacklist" ]; then
        clients_set_acl_mode blacklist >/dev/null 2>&1
    fi
    cl_file_add "$CL_HOSTAPD_DENY" "$_m"
    if ! clients_blocked_macs | grep -qx "$_m"; then
        CL_MSG="加入黑名单失败"
        return 1
    fi
    cl_apply_acl
    client_kick "$_m" >/dev/null 2>&1
    CL_MSG="已拉黑 $_m，并断开其连接"
    return 0
}

client_unblock() {
    _m=$(cl_norm_mac "$1")
    cl_valid_mac "$_m" || { CL_MSG="MAC 格式无效（应为 aa:bb:cc:dd:ee:ff）"; return 1; }
    cl_file_del "$CL_HOSTAPD_DENY" "$_m"
    if clients_blocked_macs | grep -qx "$_m"; then
        CL_MSG="解除拉黑失败"
        return 1
    fi
    cl_apply_acl
    CL_MSG="已解除拉黑 $_m"
    return 0
}

# 白名单模式下的允许/移出
client_allow() {
    _m=$(cl_norm_mac "$1")
    cl_valid_mac "$_m" || { CL_MSG="MAC 格式无效（应为 aa:bb:cc:dd:ee:ff）"; return 1; }
    if [ "$(clients_acl_mode)" != "whitelist" ]; then
        clients_set_acl_mode whitelist >/dev/null 2>&1
    fi
    cl_file_add "$CL_HOSTAPD_ACCEPT" "$_m"
    if ! clients_allowed_macs | grep -qx "$_m"; then
        CL_MSG="加入白名单失败"
        return 1
    fi
    cl_apply_acl
    CL_MSG="已允许 $_m 接入"
    return 0
}

client_unallow() {
    _m=$(cl_norm_mac "$1")
    cl_valid_mac "$_m" || { CL_MSG="MAC 格式无效（应为 aa:bb:cc:dd:ee:ff）"; return 1; }
    cl_file_del "$CL_HOSTAPD_ACCEPT" "$_m"
    if clients_allowed_macs | grep -qx "$_m"; then
        CL_MSG="移出白名单失败"
        return 1
    fi
    cl_apply_acl
    client_kick "$_m" >/dev/null 2>&1
    CL_MSG="已把 $_m 移出白名单并踢下线"
    return 0
}

# ACL 模式：0/blacklist（黑名单）或 1/whitelist（白名单）
clients_set_acl_mode() {
    case "$1" in
        0|blacklist)  _w=blacklist ;;
        1|whitelist)  _w=whitelist ;;
        *) CL_MSG="参数应为 0/blacklist 或 1/whitelist"; return 1 ;;
    esac
    conf_set hotspot_acl "$_w"
    if [ "$(clients_acl_mode)" != "$_w" ]; then
        CL_MSG="ACL 模式写入失败"
        return 1
    fi
    cl_apply_acl
    if [ "$_w" = "whitelist" ]; then
        CL_MSG="已切为白名单模式（只有白名单内的设备能接入）"
    else
        CL_MSG="已切为黑名单模式（名单内的设备禁止接入）"
    fi
    return 0
}

# 最大连接数（转调 hotspot_set_max，会重启 hostapd 生效）
clients_set_max() {
    case "$1" in
        ''|*[!0-9]*) CL_MSG="最大连接数必须是正整数"; return 1 ;;
    esac
    [ "$1" -ge "$CL_MAX_MIN" ] && [ "$1" -le "$CL_MAX_MAX" ] || {
        CL_MSG="最大连接数范围 ${CL_MAX_MIN}~${CL_MAX_MAX}"
        return 1
    }
    if command -v hotspot_set_max >/dev/null 2>&1; then
        hotspot_set_max "$1" && { CL_MSG=$HS_MSG; return 0; }
        CL_MSG=$HS_MSG
        return 1
    fi
    conf_set hotspot_max "$1"
    CL_MSG="最大连接数已设为 $1，热点重启后生效"
    return 0
}

clients_max() {
    if command -v hotspot_max >/dev/null 2>&1; then
        hotspot_max
    else
        sed -n 's/^Tethering.MaxStations=//p' /var/lib/connman/settings 2>/dev/null | tail -n 1 | tr -dc '0-9'
    fi
}

# ---------------- 采集（给 state.sh 用） ----------------

# 汇总接入客户端，输出 JSON 片段到 S_CLIENTS / S_CLI_COUNT
clients_collect() {
    S_CLIENTS=""
    S_CLI_COUNT=0
    _tmp=/tmp/.fyapp_cli.$$
    _wifi_seen=" "
    _blocked=" $(clients_blocked_macs | tr '\n' ' ')"

    clients_wifi_stations > "$_tmp" 2>/dev/null
    while read -r _mac _sig _rx _tx; do
        [ -n "$_mac" ] || continue
        _rx=$(printf '%s' "$_rx" | tr -dc '0-9')
        _tx=$(printf '%s' "$_tx" | tr -dc '0-9')
        [ -n "$_rx" ] || _rx=0
        [ -n "$_tx" ] || _tx=0
        _ip=$(cl_ip_of_mac "$_mac")
        [ -n "$_ip" ] || _ip=-
        _b=0
        case "$_blocked" in *" $_mac "*) _b=1 ;; esac
        S_CLIENTS="$S_CLIENTS{\"ip\":\"$_ip\",\"mac\":\"$_mac\",\"wifi\":1,\"rx\":$_rx,\"tx\":$_tx,\"blocked\":$_b},"
        S_CLI_COUNT=$((S_CLI_COUNT + 1))
        _wifi_seen="$_wifi_seen$_mac "
    done < "$_tmp"

    # 非无线客户端（USB RNDIS / 有线）：ARP 表里有、但不在无线站点列表里的。
    # ⚠️ 必须过滤，否则面板会出现「关掉 WiFi 还剩几台幽灵设备」（2026-10-24 实测）：
    #   ① Flags（第 3 列）必须是 0x2（ATF_COM，已解析完成）。0x0 是未完成/已失效的
    #      残条目——实测 192.168.1.4 的 Flags=0x0，设备早就不在网内，表项还没被 gc，
    #      却被当成一台在线「有线设备」显示出来；
    #   ② MAC 不能是全零（未解析）或广播地址；
    #   ③ Device（第 6 列）必须属于本机 tether 桥体系。sprd 平台 tether 上同时挂了
    #      192.168.0.0/24（WiFi AP 地址池）和 192.168.1.0/24（USB RNDIS）两个网段，
    #      但 ARP 表里也可能出现 ccmni/eth 这类外网侧邻居，那些不是「接入设备」。
    awk 'NR > 1 {
            if ($3 != "0x2") next;
            if ($4 == "00:00:00:00:00:00") next;
            if (tolower($4) == "ff:ff:ff:ff:ff:ff") next;
            d = $6; sub(/[0-9]+$/, "", d);
            if (d != "tether" && d != "usb" && d != "sipa_usb" && d != "rndis" && d != "wlan" && d != "br") next;
            print $1, $4
         }' /proc/net/arp 2>/dev/null > "$_tmp"
    while read -r _ip _mac; do
        case "$_ip" in *:*|"") continue ;; esac
        _mac=$(cl_norm_mac "$_mac")
        case "$_wifi_seen" in *" $_mac "*) continue ;; esac
        _b=0
        case "$_blocked" in *" $_mac "*) _b=1 ;; esac
        S_CLIENTS="$S_CLIENTS{\"ip\":\"$_ip\",\"mac\":\"$_mac\",\"wifi\":0,\"rx\":0,\"tx\":0,\"blocked\":$_b},"
        S_CLI_COUNT=$((S_CLI_COUNT + 1))
    done < "$_tmp"

    rm -f "$_tmp"
    # 必须去掉尾逗号：上报的 JSON 不接受 [ {...}, ]
    S_CLIENTS=${S_CLIENTS%,}
}

# ---------------- 主循环钩子 ----------------

# 名单是文件持久化的，这里只做一件事：把黑名单里仍在线的设备踢掉
clients_update() {
    _bl=$(clients_blocked_macs | tr '\n' ' ')
    [ -n "$_bl" ] || return 0
    clients_wifi_stations > /tmp/.fyapp_cli_up.$$ 2>/dev/null
    while read -r _mac _sig _rx _tx; do
        [ -n "$_mac" ] || continue
        case " $_bl " in
            *" $_mac "*)
                cl_hc deauthenticate "$_mac" >/dev/null 2>&1
                logw "黑名单设备 $_mac 仍在连接，已踢下线"
                ;;
        esac
    done < /tmp/.fyapp_cli_up.$$
    rm -f /tmp/.fyapp_cli_up.$$
}

# ---------------- 状态输出 ----------------

clients_status() {
    _wire=$(clients_wifi_stations)
    _nw=$(printf '%s\n' "$_wire" | grep -c .)
    _bl=$(clients_blocked_macs)
    _al=$(clients_allowed_macs)

    echo "无线站点: $_nw 台"
    if [ -n "$_wire" ]; then
        printf '%s\n' "$_wire" | while read -r _mac _sig _rx _tx; do
            [ -n "$_mac" ] || continue
            _ip=$(cl_ip_of_mac "$_mac")
            [ -n "$_ip" ] || _ip=-
            echo "  $_mac  IP=$_ip  信号=${_sig}dBm  收=${_rx}B  发=${_tx}B"
        done
    fi

    if [ -n "$_bl" ]; then
        echo "黑名单 $(_c_count "$_bl") 条:"
        printf '%s\n' "$_bl" | sed 's/^/  /'
    else
        echo "黑名单: 空"
    fi
    if [ -n "$_al" ]; then
        echo "白名单 $(_c_count "$_al") 条:"
        printf '%s\n' "$_al" | sed 's/^/  /'
    else
        echo "白名单: 空"
    fi

    echo "ACL 模式: $(clients_acl_mode)（blacklist=名单内禁止，whitelist=只有名单内允许）"
    echo "最大连接: $(clients_max) 台（${CL_MAX_MIN}~${CL_MAX_MAX}）"
    if command -v hotspot_ap_state >/dev/null 2>&1 && [ "$(hotspot_ap_state)" = "ENABLED" ]; then
        echo "无线控制: hostapd 可用（state=ENABLED）"
    else
        echo "无线控制: hostapd 未运行（站点列表/踢人不可用）"
    fi
}

_c_count() { printf '%s\n' "$1" | grep -c .; }

# ---------------- 命令行 ----------------
# fyapp clients status                 查看站点、名单、ACL 模式、上限
# fyapp clients kick <mac>             踢下线
# fyapp clients block <mac>            拉黑（加入黑名单并踢下线）
# fyapp clients unblock <mac>          解除拉黑
# fyapp clients allow <mac>            加入白名单
# fyapp clients unallow <mac>          移出白名单并踢下线
# fyapp clients acl <0|1|blacklist|whitelist>  切换 ACL 模式
# fyapp clients max <n>                最大连接数
clients_cli() {
    _cmd=$1
    shift 2>/dev/null

    case "$_cmd" in
        status)
            clients_status
            ;;
        kick)
            client_kick "$1" && echo "$CL_MSG" || { echo "$CL_MSG"; return 1; }
            ;;
        block)
            client_block "$1" && echo "$CL_MSG" || { echo "$CL_MSG"; return 1; }
            ;;
        unblock)
            client_unblock "$1" && echo "$CL_MSG" || { echo "$CL_MSG"; return 1; }
            ;;
        allow)
            client_allow "$1" && echo "$CL_MSG" || { echo "$CL_MSG"; return 1; }
            ;;
        unallow)
            client_unallow "$1" && echo "$CL_MSG" || { echo "$CL_MSG"; return 1; }
            ;;
        acl)
            clients_set_acl_mode "$1" && echo "$CL_MSG" || { echo "$CL_MSG"; return 1; }
            ;;
        max)
            clients_set_max "$1" && echo "$CL_MSG" || { echo "$CL_MSG"; return 1; }
            ;;
        *)
            echo "用法: fyapp clients {status|kick <mac>|block <mac>|unblock <mac>|allow <mac>|unallow <mac>|acl <0|1|blacklist|whitelist>|max <n>}"
            ;;
    esac
}