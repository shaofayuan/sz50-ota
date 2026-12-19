#!/bin/sh
# hotspot.sh —— 热点（fyapp 自管 hostapd，支持信道宽度）
# 依赖: common.sh
#
# 平台事实（2026-09-27 本机实测，勿凭经验改）：
#   1. 要设置**信道宽度**必须让 hostapd 独占 wlan0。connman 的 wpa_supplicant AP
#      模式没有带宽字段；且本固件的 connman apmanager/SetProperty 是残缺桩
#      （Unisoc 的 sprd_wifi_ap_config 那条路走不通）。
#   2. 信道/带宽不支持热切换：`hostapd_cli reload` 返回 OK 但值不变，
#      `chan_switch` 报 "CSA is not supported"。改频段/信道/带宽/SSID/密码/隐藏/
#      最大连接/名单，一律**重启 hostapd 进程**（≈3~8s AP 中断），**绝不重启整机**。
#   3. connman/wpa_supplicant 与 hostapd 同时操作 wlan0 -> 驱动 wedge ->
#      硬件看门狗整机重启（实测 2 次）。故必须把 wlan0 交给 hostapd：
#      `connmanctl disable wifi` + 杀 wpa_supplicant。注意：disable wifi 会**软屏蔽
#      射频（rfkill soft block）**，必须紧跟 `rfkill unblock wifi`，否则 hostapd
#      启动报 "Operation not possible due to RF-kill" 而起不来。
#   4. 热点参数（SSID/密码/频段/信道/带宽/隐藏/最大连接/名单模式/地址池）以
#      fyapp.conf 为唯一真相源；老设备首次读取时回退 connman 旧值，SSID/密码不丢。
#   5. connman 不再做 wifi tether 后，DHCP 由 busybox udhcpd 绑 tether 桥提供，
#      NAT 由 iptables MASQUERADE 提供（复用旧 ap_keepalive.sh 的实现）。
#      若 connman 自身仍在做 tether（如 USB），则跳过自建 DHCP，避免两个 DHCP 抢答。
#   6. 5G 信道宽度与主信道强相关（实测）：
#        HT40 方向必须与「主信道在其 2 信道对里的位置」一致，否则 hostapd 静默降为 20MHz：
#          主信道是下信道 -> HT40+；是上信道 -> HT40-。
#          例：ch36(+) ch40(-) ch44(+) ch48(-)；ch149(+) ch153(-) ch157(+) ch161(-)。
#        VHT center 必须与主信道同 block：
#          80MHz:  36-48->42  52-64->58  100-112->106  116-128->122  132-144->138  149-161->155
#        DFS 信道（52-64、100-144）不能作为 AP 的 secondary -> 80 只用
#        36-48 与 149-161。选到不支持的组合时自动收敛到可用的最大宽度。
#        本机不支持 160MHz：唯一可选 block 36-64 跨 52-64 DFS，
#        实测 hostapd 配置被接受但一直停在 state=DFS，CAC 永不通过，故不提供 160。
#   7. 2.4G 的 HT40 由 hostapd 的 OBSS 扫描决定（周围有邻居时自动保持 20MHz），
#      属正常行为，不是配置错误。

HS_MSG=""

HS_IFACE=wlan0
HS_CONF=/var/run/fyapp_hostapd.conf
HS_PIDFILE=/var/run/fyapp_hostapd.pid
HS_CTRL=/var/run/hostapd
HS_UDHCPD_CONF=/var/run/fyapp_udhcpd.conf
HS_ACCEPT=/var/lib/wifi/hostapd.accept
HS_DENY=/var/lib/wifi/hostapd.deny

HS_SETTINGS=/var/lib/connman/settings
HS_STAMP=/tmp/fyapp_hs_retry
# 静默窗口: 300s 太长(固件卡死时用户要等 5 分钟才等到一次重试, 期间表现为
# "wifi 死了得手动重启"), 改 30s 让看护更快自愈(移植自 mifi 世代修复 2026-10-23).
HS_RETRY_GAP=30
HS_FAIL_COUNT=/tmp/fyapp_hs_fail   # 连续拉起失败计数 → 达阈值升级为驱动重载

# 2026-10-25: beacon 活性看护(治"WiFi 搜不到但一切看着正常"的固件楔死)
HS_BEACON_STATE=/tmp/fyapp_hs_beacon      # carrier 判据: "连续 carrier=0 的次数"(单字段)
HS_BEACON_MISS_MAX=2     # 连续几次采样(每次 30s)零增长 → 判定楔死，先软重启 hostapd
HS_BEACON_DRIVER_AT=3    # 连续几次 → 软重启无效，升级为驱动重载
HS_BEACON_COOL=/tmp/fyapp_hs_beacon_cool  # 驱动重载后的冷却戳(避免连续破坏性重载)
HS_BEACON_COOL_SEC=300   # 驱动重载后 5 分钟内不再判死(固件加载慢, 且重载本身会断网)

# 2026-10-25: beacon 判据的**固件自适应**。
#   背景：不同批次固件的 wlan0 tx_packets 是否计入 beacon 并不一致 ——
#   2024-04-29 批次(913/1344)计入(楔死时计数完全冻结，可作判据)，
#   2024-01-18 批次(97257124985562)不计入(AP 正常广播、PC 满格扫到 SSID，
#   但 tx 只有分钟级 +1)。若一律按"零增长=楔死"判，后者会被误杀：
#   无客户端时连续 3 次采样相同 → 软重启 hostapd → 再升级驱动重载，每次约 1 分钟断网。
#   故加一层基线自校准：AP 起来后先量一次真实出包速率，达到阈值才启用 tx 判据，
#   否则本固件置 off（按内核 build 日期记档；刷了别的固件会重新校准）。
#   人工可锁：fyapp hotspot beacon {auto|tx|off}
HS_BEACON_BASE=/tmp/.fyapp_hs_beacon_base   # 校准档: "t0=<秒> tx0=<值> kb=<日期>" → "mode=tx|off kb=<日期>"
HS_BEACON_BASE_MIN=50   # 基线窗口内的出包增量达到这个值，才认为"本固件 beacon 计入 tx"
HS_BEACON_BASE_SEC=30   # 基线窗口(秒)，取满一整拍
HS_BEACON_BASE_UPSEC=90 # AP 至少稳定运行这么久才允许校准
   # ⚠️ 为什么必须先等稳定：AP 刚起来那一下 wlan0 会有一波出包突发（实测计数从
   #   212 直接跳到 106214），在突发期取基线会得出「beacon 计入」的错误结论 ——
   #   2026-10-25 首次自校准就是这样误判成 mode=tx 的。稳定后真实速率：计入的固件
   #   约 10 包/s（30s ≈ 300），不计入的固件 30s 只有个位数。

CM_BIN=/usr/sbin/connmand
CM_RETRY_STAMP=/tmp/fyapp_cm_retry
CM_RETRY_GAP=20

# ---------------- 底层 ctl ----------------

# connmanctl 封装：强制 < /dev/null，带 20s 超时。轮询粒度 0.1s。
hs_ctl() {
    _o=/tmp/.fyapp_hs.$$
    connmanctl "$@" < /dev/null > "$_o" 2>&1 &
    _p=$!
    _i=0
    while [ "$_i" -lt 200 ]; do
        kill -0 "$_p" 2>/dev/null || break
        sleep 0.1
        _i=$((_i + 1))
    done
    kill -0 "$_p" 2>/dev/null && kill "$_p" 2>/dev/null
    cat "$_o" 2>/dev/null
    rm -f "$_o"
}

# hostapd_cli 封装：必须带子命令且 < /dev/null，否则进交互模式阻塞
hs_cli() {
    _o=/tmp/.fyapp_hc.$$
    hostapd_cli -i "$HS_IFACE" "$@" < /dev/null > "$_o" 2>&1 &
    _p=$!
    _i=0
    while [ "$_i" -lt 100 ]; do
        kill -0 "$_p" 2>/dev/null || break
        sleep 0.1
        _i=$((_i + 1))
    done
    kill -0 "$_p" 2>/dev/null && kill "$_p" 2>/dev/null
    cat "$_o" 2>/dev/null
    rm -f "$_o"
}

hs_running() { [ -n "$(pidof hostapd)" ]; }

# ---------------- 读取配置（fyapp.conf 优先，connman 旧值兜底） ----------------

hs_legacy() { sed -n "s/^Tethering.$1=//p" "$HS_SETTINGS" 2>/dev/null | tail -n 1 | tr -d '\r'; }
hs_conf_or() { _v=$(conf_get "$1"); [ -n "$_v" ] || _v=$(_hs_fallback "$1"); [ -n "$_v" ] || _v=$2; echo "$_v"; }
_hs_fallback() {
    case "$1" in
        hotspot_ssid)     hs_legacy Identifier ;;
        hotspot_pass)     hs_legacy Passphrase ;;
        hotspot_mode)     hs_legacy Mode ;;
        hotspot_max)      hs_legacy MaxStations ;;
        hotspot_hidden)   hs_legacy Ignore_broadcast ;;
        hotspot_channel)  { [ "$(hotspot_mode)" = "5G" ] && hs_legacy 5gChannel || hs_legacy Channel; } ;;
        hotspot_bandwidth) ;;
        hotspot_acl)      hs_legacy AclMode ;;
        *) ;;
    esac
}

hotspot_ssid()      { hs_conf_or hotspot_ssid "SZ-MiFi"; }
hotspot_pass()      { hs_conf_or hotspot_pass "12345678"; }
hotspot_proto()     { _v=$(conf_get hotspot_proto); [ -n "$_v" ] || _v=$(hs_legacy Protocol); [ -n "$_v" ] || _v=wpa2; echo "$_v"; }
hotspot_mode()      { _v=$(hs_conf_or hotspot_mode "2.4G"); [ "$_v" = "5G" ] && echo 5G || echo 2.4G; }
hotspot_max()       { _v=$(hs_conf_or hotspot_max "8"); _v=$(printf '%s' "$_v" | tr -dc '0-9'); [ -n "$_v" ] || _v=8; [ "$_v" -ge 1 ] 2>/dev/null && [ "$_v" -le 10 ] 2>/dev/null || _v=8; echo "$_v"; }
hotspot_hidden()    { _v=$(hs_conf_or hotspot_hidden "0"); case "$_v" in 1|on|true) echo 1 ;; *) echo 0 ;; esac; }
hotspot_channel()   { _v=$(hs_conf_or hotspot_channel "0"); echo "$_v" | tr -dc '0-9'; }
hotspot_bandwidth() { _v=$(hs_conf_or hotspot_bandwidth "0"); echo "$_v" | tr -dc '0-9'; }
hotspot_acl()       { _v=$(hs_conf_or hotspot_acl "blacklist"); [ "$_v" = "whitelist" ] && echo whitelist || echo blacklist; }

# 地址池（后台地址）：fyapp.conf 的 dhcp_pool="ip,mask,start,end,ttl"，回退 connman Tethering.DHCP
_hs_dhcp_field() {
    _d=$(conf_get dhcp_pool)
    [ -n "$_d" ] || _d=$(hs_legacy DHCP)
    printf '%s' "$_d" | cut -d, -f"$1"
}
hotspot_dhcp_ip()   { _v=$(_hs_dhcp_field 1); [ -n "$_v" ] || _v=192.168.0.1; echo "$_v"; }
hotspot_dhcp_mask() { _v=$(_hs_dhcp_field 2); [ -n "$_v" ] || _v=255.255.255.0; echo "$_v"; }
hotspot_dhcp_start(){ _v=$(_hs_dhcp_field 3); [ -n "$_v" ] || _v=192.168.0.100; echo "$_v"; }
hotspot_dhcp_end()  { _v=$(_hs_dhcp_field 4); [ -n "$_v" ] || _v=192.168.0.200; echo "$_v"; }
hotspot_dhcp_ttl()  { _v=$(_hs_dhcp_field 5); [ -n "$_v" ] || _v=86400; echo "$_v"; }

hotspot_autostart() {
    _a=$(conf_get hotspot_autostart)
    [ "$_a" = "0" ] && { echo 0; return 0; }
    echo 1
}

# ---------------- 校验 ----------------

# 2026-12-13：允许中文/UTF-8 SSID。hostapd ssid 字段硬限制 1~32【字节】，
# 中文 3 字节/字（约 10 字上限），用 wc -c 判；只拒绝引号/反斜杠/控制字符。
hs_valid_ssid() {
    [ -n "$1" ] || return 1
    _n=$(printf '%s' "$1" | wc -c)
    [ "$_n" -ge 1 ] && [ "$_n" -le 32 ] || return 1
    printf '%s' "$1" | grep -q '["\]\|[[:cntrl:]]' && return 1
    return 0
}

# WPA2 passphrase 8~63【字节】；允许 UTF-8(中文)，禁空格与控制字符。
hs_valid_pass() {
    _n=$(printf '%s' "$1" | wc -c)
    [ "$_n" -ge 8 ] && [ "$_n" -le 63 ] || return 1
    case "$1" in *' '*|*'　'*) return 1 ;; esac
    printf '%s' "$1" | grep -q '[[:cntrl:]]' && return 1
    return 0
}

hs_valid_2g_ch() {
    case "$1" in 1|2|3|4|5|6|7|8|9|10|11|12|13) return 0 ;; *) return 1 ;; esac
}

hs_valid_5g_ch() {
    case "$1" in
        36|40|44|48|52|56|60|64|100|104|108|112|116|120|124|128|132|136|140|144|149|153|157|161|165) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------- 频段/信道/带宽 计算 ----------------

# HT40 方向：主信道在其 2 信道对的下面用 +，上面用 -
hs_ht40_sign() {   # $1=band  $2=ch
    if [ "$1" = "5G" ]; then
        case "$2" in
            36|44|52|60|100|108|116|124|132|140|149|157) echo "+" ;;
            40|48|56|64|104|112|120|128|136|144|153|161|165) echo "-" ;;
            *) echo "" ;;
        esac
    else
        if [ "$2" -le 7 ]; then echo "+"; else echo "-"; fi
    fi
}

hs_center80() {
    case "$1" in
        36|40|44|48) echo 42 ;;
        52|56|60|64) echo 58 ;;
        100|104|108|112) echo 106 ;;
        116|120|124|128) echo 122 ;;
        132|136|140|144) echo 138 ;;
        149|153|157|161) echo 155 ;;
        *) echo "" ;;
    esac
}

# 计算实际生效参数：HS_E_MODE/HS_E_CH/HS_E_BW/HS_E_HT40/HS_E_CHWIDTH/HS_E_CENTER
# 请求宽度超出「该信道 + 该频段」能力时，自动收敛到可用的最大宽度。
hs_effective() {
    HS_E_MODE=$(hotspot_mode)
    HS_E_CH=$(hotspot_channel)
    HS_E_BW=$(hotspot_bandwidth)
    HS_E_TUNE=""

    if [ "$HS_E_MODE" = "5G" ]; then
        hs_valid_5g_ch "$HS_E_CH" || HS_E_CH=36
        case "$HS_E_BW" in 20|40|80) ;; *) HS_E_BW=80 ;; esac
        # 165 不支持 80
        case "$HS_E_BW" in 80) [ "$HS_E_CH" = "165" ] && HS_E_BW=40 ;; esac
        # 80 只支持 36-48 / 149-161
        if [ "$HS_E_BW" = "80" ] && [ -z "$(hs_center80 "$HS_E_CH")" ]; then
            HS_E_BW=40
        fi
    else
        hs_valid_2g_ch "$HS_E_CH" || HS_E_CH=1
        case "$HS_E_BW" in 20|40) ;; *) HS_E_BW=20 ;; esac
    fi

    HS_E_CHWIDTH=0
    HS_E_CENTER=""
    HS_E_HT40=""
    if [ "$HS_E_MODE" = "5G" ]; then
        case "$HS_E_BW" in
            40)  HS_E_HT40=$(hs_ht40_sign 5G "$HS_E_CH") ;;
            80)  HS_E_HT40=$(hs_ht40_sign 5G "$HS_E_CH"); HS_E_CHWIDTH=1; HS_E_CENTER=$(hs_center80 "$HS_E_CH") ;;
            *)   HS_E_HT40="" ;;
        esac
    else
        if [ "$HS_E_BW" = "40" ]; then
            HS_E_HT40=$(hs_ht40_sign 2.4G "$HS_E_CH")
        fi
    fi
}

# ---------------- WiFi 代际（WiFi 4/5/6）识别 ----------------
# 为什么要有这一层（2026-10-24）：同一机型的不同批次换了 WiFi 模组/平台后，
# AP 逻辑完全不同 —— WiFi5 的 hostapd 模板（ieee80211ac + vht_*）不能拿去控制
# WiFi6（ieee80211ax + he_* + 不同的信道/带宽折算），反之亦然。这里给出唯一的
# 代际判据，AP 模板、信道/带宽折算、面板展示全部按它分支。
# 取值：4=802.11n / 5=802.11ac / 6=802.11ax / 6e=802.11ax(含 6GHz) / 0=未知
#
# 判据链（先命中者为准）：
#   ① fyapp.conf 的 hotspot_wifi_gen —— 人工 / 新固件写死，优先级最高
#      （后续 WiFi6 机型的 AP 逻辑是要重做固件来适配的，届时就在这里写上正确的代）
#   ② _hs_platform_gen() 平台静态表 —— 按设备树 compatible 判定（本机可靠）
#   ③ $HS_GEN_PROBE_FILE 里上一次的运行时探测结果
#   ④ 未知 0
#
# ⚠️ 本机实测（2026-10-24，务必先看这段再改判据）：
#    nl80211 / 驱动侧是**支持 HE 的**：用 ieee80211ac=1 + ieee80211ax=1 起临时
#    hostapd 能到 AP-ENABLED，日志明确
#        nl80211: Set freq 5180 (ht_enabled=0, vht_enabled=1, he_enabled=1, ...)
#    iwnpi wlan0 get_wlan_cap 也返回 7。
#    但**公开规格里 SC2355(春藤5622) 只有 802.11a/b/g/n/ac 即 WiFi5**（不支持 11ax），
#    用户侧认定的也是 WiFi5。
#    → 驱动上报的能力不能直接当结论（Unisoc 驱动常把 HE caps 填上但 PHY 未必完备），
#      所以默认走 ② 平台表，③ 只作为「疑似」标记展示出来，不参与决策。
HS_GEN_PROBE_FILE=/tmp/.fyapp_wifi_gen_probe

# 平台静态表：设备树 compatible -> 代
_hs_platform_gen() {
    for _gd in /sys/firmware/devicetree/base/sprd-wlan \
               /sys/firmware/devicetree/base/wlan \
               /sys/firmware/devicetree/base/wifi; do
        [ -f "$_gd/compatible" ] || continue
        case "$(tr -d '\0' < "$_gd/compatible" 2>/dev/null)" in
            *sc2355-wifi*|*sc2355*)      echo 5;  return 0 ;;   # UWE5622 / UDX710 现役机型
            *sc2332-wifi*|*sc2336-wifi*) echo 6;  return 0 ;;   # 后续 WiFi6 批次（待核实后再列）
            *sc2632-wifi*|*sc2635-wifi*) echo 6;  return 0 ;;
        esac
    done
    return 1
}

# 运行时探测：用 hostapd 起一个带 HE 的临时实例，看 nl80211 能否以 he_enabled=1 起来。
# ⚠️ 会短时独占 wlan0（约 1~3s），必须在 AP 未运行时调用（如开机拉起 AP 之前，
#    或用户手动 `fyapp hotspot gen probe` 且当前没人在用）。
hs_probe_gen() {
    [ -d "/sys/class/net/${HS_IFACE}" ] || return 1
    command -v hostapd >/dev/null 2>&1 || return 1
    _pgc=/tmp/.fyapp_genprobe.conf
    _pgl=/tmp/.fyapp_genprobe.log
    printf '%s\n' \
        "interface=$HS_IFACE" "driver=nl80211" "ssid=fyapp-genprobe" \
        "hw_mode=a" "channel=36" "wmm_enabled=1" "auth_algs=1" \
        "ieee80211ac=1" "vht_oper_chwidth=0" "vht_oper_centr_freq_seg0_idx=36" \
        "ieee80211ax=1" "he_oper_chwidth=0" "he_oper_centr_freq_seg0_idx=36" > "$_pgc"
    : > "$_pgl"
    hostapd -dd -t "$_pgc" > "$_pgl" 2>&1 &
    _pgp=$!
    _pgi=0
    while [ "$_pgi" -lt 30 ]; do
        grep -q "AP-ENABLED\|Unable to setup interface" "$_pgl" 2>/dev/null && break
        _pgi=$((_pgi + 1))
        sleep 0.1
    done
    kill -9 "$_pgp" 2>/dev/null
    rm -f "$_pgc"
    if grep -q "he_enabled=1" "$_pgl" 2>/dev/null; then
        _pgg=6
    elif grep -q "vht_enabled=1" "$_pgl" 2>/dev/null; then
        _pgg=5
    else
        _pgg=4
    fi
    printf '%s' "$_pgg" > "$HS_GEN_PROBE_FILE" 2>/dev/null
    rm -f "$_pgl"
    echo "$_pgg"
}

# 当前代际（唯一判据入口）
#
# ⚠️ 2026-10-25 定案（安全兜底）：**平台表已判定的机型，conf 覆盖必须显式 force**。
#    913 这台（sprd,sc2355-wifi / 春藤5622）硬件就是 802.11ac，**不支持 WiFi6**；
#    虽然 nl80211 侧会报 he_enabled=1（驱动虚报），但真按 WiFi6 的 he_* 模板去控制
#    必然出问题（BSS 起不来或起成畸形）。所以：
#      · 配置值 == 平台表值  → 正常生效
#      · 配置值 != 平台表值  → 打 WARN 并按平台表执行，除非 conf 里设了
#                              hotspot_wifi_gen_force=1（CLI 的 `gen 6 force` 会写）
#      · 平台表未命中（新机型）→ 配置值直接生效，这才是给未来 WiFi6 批次留的口子
hs_wifi_gen() {
    _hg=$(conf_get hotspot_wifi_gen | tr -d '\r')
    _hforce=$(conf_get hotspot_wifi_gen_force | tr -d '\r')
    case "$_hg" in
        4|5|6)   ;;
        6e|6E)   _hg=6e ;;
        ''|auto) _hg="" ;;
        *)       _hg="" ;;
    esac
    _hplat=""
    if _hplat=$(_hs_platform_gen); then :
    else _hplat=""
    fi
    if [ -n "$_hplat" ] && [ -n "$_hg" ] && [ "$_hg" != "$_hplat" ] && [ "$_hforce" != "1" ]; then
        logw "WiFi 代际冲突：配置指定第 ${_hg} 代，但平台表判定本机为第 ${_hplat} 代 —— 已按平台表执行（确需强制请先设 hotspot_wifi_gen_force=1）"
        echo "$_hplat"
        return 0
    fi
    [ -n "$_hg" ] && { echo "$_hg"; return 0; }
    [ -n "$_hplat" ] && { echo "$_hplat"; return 0; }
    if [ -f "$HS_GEN_PROBE_FILE" ]; then
        _hg3=$(tr -d '\r' < "$HS_GEN_PROBE_FILE" 2>/dev/null)
        case "$_hg3" in 4|5|6) echo "$_hg3"; return 0 ;; esac
    fi
    echo 0
}
hotspot_wifi_gen() { hs_wifi_gen; }

# 展示用：WiFi 5 (802.11ac)
_hs_gen_label_of() {
    case "$1" in
        6e|6E) echo "WiFi 6E (802.11ax/6GHz)" ;;
        6)     echo "WiFi 6 (802.11ax)" ;;
        5)     echo "WiFi 5 (802.11ac)" ;;
        4)     echo "WiFi 4 (802.11n)" ;;
        *)     echo "未知" ;;
    esac
}
hs_wifi_gen_label() { _hs_gen_label_of "$(hs_wifi_gen)"; }

# 代际来源（面板/日志里便于判断"这个结论是怎么来的"）
hs_wifi_gen_source() {
    case "$(conf_get hotspot_wifi_gen)" in
        ''|auto) ;;
        *) echo "配置指定"; return 0 ;;
    esac
    if _hgs=$(_hs_platform_gen); then echo "平台表"; return 0; fi
    [ -f "$HS_GEN_PROBE_FILE" ] && { echo "运行时探测"; return 0; }
    echo "未知"
}

# ---------------- hostapd 配置 ----------------

hs_gen_conf() {
    hs_effective
    _s=$(hotspot_ssid)
    _k=$(hotspot_pass)
    _mx=$(hotspot_max); [ -n "$_mx" ] || _mx=8
    _h=$(hotspot_hidden)
    _acl=$(hotspot_acl)

    mkdir -p /var/lib/wifi 2>/dev/null
    touch "$HS_ACCEPT" "$HS_DENY" 2>/dev/null

    {
        echo "interface=$HS_IFACE"
        echo "driver=nl80211"
        echo "bridge=$(tether_if)"
        echo "ssid=$_s"
        if [ "$HS_E_MODE" = "5G" ]; then echo "hw_mode=a"; else echo "hw_mode=g"; fi
        echo "channel=$HS_E_CH"
        echo "ieee80211n=1"
        if [ -n "$HS_E_HT40" ]; then
            echo "ht_capab=[HT40$HS_E_HT40][SHORT-GI-20][SHORT-GI-40]"
        else
            echo "ht_capab=[SHORT-GI-20]"
        fi
        if [ "$HS_E_MODE" = "5G" ]; then
            echo "ieee80211ac=1"
            echo "vht_oper_chwidth=$HS_E_CHWIDTH"
            [ -n "$HS_E_CENTER" ] && echo "vht_oper_centr_freq_seg0_idx=$HS_E_CENTER"
        fi
        # ★ 代际分叉：WiFi6 机型走 HE（802.11ax）参数段。
        #   不同代际的 AP 逻辑必须分开写，绝不能拿 WiFi5 的模板去控制 WiFi6
        #   （he_* 与 vht_* 的信道/中心频点折算规则不同，混用会起不来或起成畸形 BSS）。
        #   变更代际后需要重启 hostapd 生效。
        case "$(hs_wifi_gen)" in
            6|6e)
                echo "ieee80211ax=1"
                if [ "$HS_E_MODE" = "5G" ]; then
                    # 5GHz：沿用与 VHT 相同的中心频点折算（20/40 -> 信道号，80 -> 中心频点）
                    echo "he_oper_chwidth=$HS_E_CHWIDTH"
                    [ -n "$HS_E_CENTER" ] && echo "he_oper_centr_freq_seg0_idx=$HS_E_CENTER"
                else
                    echo "he_oper_chwidth=0"
                    echo "he_oper_centr_freq_seg0_idx=$HS_E_CH"
                fi
                ;;
        esac
        echo "country_code=CN"
        echo "wmm_enabled=1"
        echo "auth_algs=1"
        echo "ignore_broadcast_ssid=$_h"
        echo "max_num_sta=$_mx"
        case "$_acl" in
            whitelist) echo "macaddr_acl=1"; echo "accept_mac_file=$HS_ACCEPT" ;;
            *)         echo "macaddr_acl=0"; echo "deny_mac_file=$HS_DENY" ;;
        esac
        echo "wpa=2"
        echo "wpa_passphrase=$_k"
        echo "wpa_key_mgmt=WPA-PSK"
        echo "wpa_pairwise=CCMP"
        echo "rsn_pairwise=CCMP"
        echo "ctrl_interface=$HS_CTRL"
    } > "$HS_CONF" 2>/dev/null
}

# ---------------- wlan0 交接 / 网桥 / DHCP / NAT ----------------

# 解除射频软屏蔽（connmanctl disable wifi 会置软屏蔽）
hs_rfkill_unblock() {
    rfkill unblock wifi 2>/dev/null
    for _f in /sys/class/rfkill/rfkill*; do
        [ "$(cat "$_f/type" 2>/dev/null)" = "wlan" ] && echo 0 > "$_f/soft" 2>/dev/null
    done
}

# 把 wlan0 从 connman 手里拿过来：禁用 wifi 技术 + 解 rfkill + 杀 wpa_supplicant
hs_release_wlan() {
    # 2026-09-28: connman 的 wifi tether / 自动 SoftAP 会让它给 wlan0 上电并扫描，
    # 与 hostapd 抢同一块网卡（实测扫描就是 connman 发的）。这里连同 tether 一起关掉。
    hs_ctl tether wifi off >/dev/null 2>&1
    hs_ctl disable wifi >/dev/null 2>&1
    hs_rfkill_unblock
    ps 2>/dev/null | grep -q '[w]pa_supplicant' && killall wpa_supplicant 2>/dev/null
    return 0
}

# 保证 tether 网桥存在、有地址、已开转发；顺带把存在的 USB 网卡桥进来
hs_ensure_bridge() {
    _b=$(tether_if)
    brctl show "$_b" >/dev/null 2>&1 || brctl addbr "$_b" 2>/dev/null
    if ! ip -4 addr show "$_b" 2>/dev/null | grep -q 'inet '; then
        ifconfig "$_b" "$(hotspot_dhcp_ip)" netmask "$(hotspot_dhcp_mask)" up 2>/dev/null
    else
        ifconfig "$_b" up 2>/dev/null
    fi
    echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null

    for _u in usb0 sipa_usb0; do
        [ -e "/sys/class/net/$_u" ] || continue
        brctl show "$_b" 2>/dev/null | grep -q "[[:space:]]$_u$" && continue
        ip link show "$_u" 2>/dev/null | grep -q 'state UP' || continue
        brctl addif "$_b" "$_u" 2>/dev/null
    done
}

# connman 自身是否还在做 tether（USB 等）。是则让 connman 管 DHCP，避免两个 DHCP 抢答
hs_connman_tethering() {
    hs_ctl technologies 2>/dev/null | grep -q 'Tethering = True'
}

# busybox udhcpd 在 tether 桥上提供 DHCP（实测 connman 不再做 wifi tether 时必须自备）
hs_ensure_dhcp() {
    _b=$(tether_if)
    [ -d "/sys/class/net/$_b" ] || return 0
    _ip=$(ifconfig "$_b" 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p')
    [ -n "$_ip" ] || return 0
    hs_connman_tethering && return 0

    _start=$(hotspot_dhcp_start)
    _end=$(hotspot_dhcp_end)
    _ttl=$(hotspot_dhcp_ttl)
    cat > "$HS_UDHCPD_CONF" 2>/dev/null <<EOF
start $_start
end $_end
max_leases 200
interface $_b
option subnet $(hotspot_dhcp_mask)
option router $_ip
option dns 114.114.114.114
option dns 223.5.5.5
option lease $_ttl
lease_file /var/lib/misc/udhcpd.leases
EOF
    mkdir -p /var/lib/misc 2>/dev/null
    touch /var/lib/misc/udhcpd.leases 2>/dev/null
    if [ -z "$(pidof udhcpd)" ]; then
        /usr/sbin/udhcpd -f "$HS_UDHCPD_CONF" >/dev/null 2>&1 &
        sleep 1
        [ -n "$(pidof udhcpd)" ] && logi "udhcpd 已启动 range=$_start-$_end"
    fi
}

# NAT：让网段客户端经上游接口出网（幂等，缺失才加）
hs_ensure_nat() {
    _b=$(tether_if)
    _net="$(hotspot_dhcp_ip)/$(hotspot_dhcp_mask)"
    _up=$(ip route show default 2>/dev/null | sed -n '1p' | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}')
    [ "$_up" = "$_b" ] && _up=""
    if [ -n "$_up" ]; then
        iptables -t nat -C POSTROUTING -s "$_net" -o "$_up" -j MASQUERADE 2>/dev/null || \
            iptables -t nat -A POSTROUTING -s "$_net" -o "$_up" -j MASQUERADE 2>/dev/null
    fi
    iptables -C FORWARD -s "$_net" -j ACCEPT 2>/dev/null || iptables -A FORWARD -s "$_net" -j ACCEPT 2>/dev/null
    iptables -C FORWARD -d "$_net" -j ACCEPT 2>/dev/null || iptables -A FORWARD -d "$_net" -j ACCEPT 2>/dev/null
}

# ---------------- 状态 ----------------

# 热点是否在广播：hostapd 进程在，且 wlan0 在 tether 桥里
# 只判"进程在+在桥里"会漏掉「固件卡死但 hostapd 没崩」的假活:
# 进程在、桥也在、beacon 已停, 面板/客户端都连不上。
# 实测 sc2355 驱动 RX 超时(sprdwl_rx_mh_addr_process: out of time)后正是这个状态,
# 靠控制口 hostapd_cli status 探活 + 连续软重启失败升级驱动重载兜底。
hotspot_is_up() {
    hs_running || return 1
    ls "/sys/class/net/$(tether_if)/brif/" 2>/dev/null | grep -qx "$HS_IFACE" || return 1
    # 控制口无响应 / 状态非 ENABLED = 卡死, 必须重启
    [ "$(hotspot_ap_state 2>/dev/null)" = "ENABLED" ] || return 1
    return 0
}

hotspot_ap_state() { hs_cli status 2>/dev/null | sed -n 's/^state=//p' | head -n 1; }

hotspot_status() {
    hs_effective
    echo "热点状态: $(hotspot_is_up && echo 运行中 || echo 未运行)（hostapd 状态: $(hotspot_ap_state)）"
    echo "自动开启: $( [ "$(hotspot_autostart)" = 1 ] && echo 是 || echo 否 )"
    echo "SSID:     $(hotspot_ssid)"
    echo "密码:     $(hotspot_pass)"
    echo "频段:     $(hotspot_mode)"
    echo "WiFi 标准: $(hs_wifi_gen_label)（来源: $(hs_wifi_gen_source)；探测: $( [ -f "$HS_GEN_PROBE_FILE" ] && echo "$(cat "$HS_GEN_PROBE_FILE" 2>/dev/null)" || echo 未探测 )）"
    echo "信道:     $HS_E_CH（0=自动，已折算为实际值）"
    echo "带宽:     请求 $(hotspot_bandwidth)MHz / 实际 ${HS_E_BW}MHz"
    echo "隐藏SSID: $(hotspot_hidden)"
    echo "最大连接: $(hotspot_max) 台"
    echo "名单模式: $(hotspot_acl)"
    echo "桥接口:   $(tether_if)（$(hotspot_dhcp_ip)）"
    echo "桥成员:   $(ls /sys/class/net/$(tether_if)/brif/ 2>/dev/null | tr '\n' ' ')"
    echo "DHCP:     $( [ -n "$(pidof udhcpd)" ] && echo "udhcpd 运行中" || echo "未运行" )"
    # 2026-10-26: 楔死判据。默认看 carrier（楔死时 wlan0 掉 carrier=0，正常恒为 1）；
    # beacon 不计入 tx_packets，所以不看"出包计数"。排障时先看这一行。
    _bcr=$(cat "/sys/class/net/${HS_IFACE}/carrier" 2>/dev/null)
    _bm=0
    if [ -f "$HS_BEACON_STATE" ]; then
        read _bm < "$HS_BEACON_STATE" 2>/dev/null
        case "$_bm" in ''|*[!0-9]*) _bm=0 ;; esac
    fi
    if [ "$_bcr" = "1" ]; then
        echo "射频:     正常(carrier=1)  判据=$(hs_beacon_mode)"
    else
        echo "射频:     异常(carrier=${_bcr:-无}) 连续 ${_bm}/${HS_BEACON_MISS_MAX} 次(看护将复位)"
    fi
}

# ---------------- 启动 / 停止 ----------------

hs_ensure_wlan() {
    # 2026-09-28: 先等驱动自己把 wlan0 枚举出来再说。开机早期 sprdwl_ng 加载慢，
    # 一上来就判"不存在"并 rmmod/modprobe 会白等（实测重载一次能拖到 2 分钟），
    # 而且在固件刚起来时重载驱动更容易把 WCN 搞挂。
    _i=0
    while [ "$_i" -lt 150 ]; do
        ls "/sys/class/net/$HS_IFACE" >/dev/null 2>&1 && { hs_rfkill_unblock; return 0; }
        sleep 0.1
        _i=$((_i + 1))
    done

    logw "wlan0 15s 内未出现，重载 sprdwl_ng 驱动"
    killall hostapd 2>/dev/null
    /sbin/rmmod sprdwl_ng 2>/dev/null
    sleep 3
    /sbin/modprobe sprdwl_ng 2>/dev/null

    # 重载后驱动枚举可能很慢，等满 30s 再放弃
    _i=0
    while [ "$_i" -lt 300 ]; do
        ls "/sys/class/net/$HS_IFACE" >/dev/null 2>&1 && { hs_rfkill_unblock; return 0; }
        sleep 0.1
        _i=$((_i + 1))
    done
    return 1
}

hs_start() {
    hs_ensure_wlan || { HS_MSG="WiFi 接口异常：wlan0 不存在"; return 1; }
    hs_release_wlan
    hs_ensure_bridge
    hs_gen_conf

    # 必须复位 wlan0：实测杀 wpa_supplicant 后不 down/up，hostapd 会卡在 HT_SCAN 后退出
    killall hostapd 2>/dev/null
    ifconfig "$HS_IFACE" down 2>/dev/null
    sleep 1
    ifconfig "$HS_IFACE" up 2>/dev/null
    sleep 2
    rm -rf "$HS_CTRL"
    setsid /usr/sbin/hostapd -B -i "$HS_IFACE" -P "$HS_PIDFILE" "$HS_CONF" >/dev/null 2>&1 </dev/null

    _i=0
    while [ "$_i" -lt 30 ]; do
        hs_running && break
        sleep 0.5
        _i=$((_i + 1))
    done
    if ! hs_running; then
        HS_MSG="hostapd 启动失败"
        logw "hostapd 启动失败（配置见 $HS_CONF）"
        return 1
    fi

    # 等它把 wlan0 桥进 tether（beacon 就绪）
    _i=0
    while [ "$_i" -lt 20 ]; do
        ls "/sys/class/net/$(tether_if)/brif/" 2>/dev/null | grep -qx "$HS_IFACE" && break
        sleep 0.5
        _i=$((_i + 1))
    done

    hs_ensure_dhcp
    hs_ensure_nat
    logi "hostapd 已启动 ssid=$(hotspot_ssid) $(hotspot_mode) ch=$HS_E_CH bw=${HS_E_BW}MHz state=$(hotspot_ap_state)"
    return 0
}

hs_stop() {
    killall hostapd 2>/dev/null
    _i=0
    while [ "$_i" -lt 20 ]; do
        hs_running || break
        sleep 0.5
        _i=$((_i + 1))
    done
    hs_running && killall -9 hostapd 2>/dev/null
    return 0
}

# ---------------- 对外操作 ----------------

hotspot_restart() {
    # HS_NO_RESTART=1 时只写配置不重启（hotspot_apply_all 批量下发用，
    # 避免每个参数各重启一次 hostapd）
    [ "$HS_NO_RESTART" = "1" ] && return 0
    hs_stop
    hs_start && { HS_MSG="热点已重启（${HS_E_MODE} CH${HS_E_CH} ${HS_E_BW}MHz）"; return 0; }
    HS_MSG="${HS_MSG:-热点启动失败}"
    return 1
}

hotspot_on() {
    conf_set hotspot_autostart 1
    if hotspot_is_up; then HS_MSG="热点已在运行"; return 0; fi
    if hotspot_restart; then HS_MSG="热点已开启"; return 0; fi
    return 1
}

hotspot_off() {
    conf_set hotspot_autostart 0
    hs_stop
    if ! hotspot_is_up; then HS_MSG="热点已关闭，并停用自动开启"; return 0; fi
    HS_MSG="热点关闭失败，仍在运行"
    return 1
}

# 改 SSID / 密码（写 fyapp.conf，重启 hostapd 生效）
hotspot_set_ssid_pass() {
    _s=$1
    _k=$2
    hs_valid_ssid "$_s" || { HS_MSG="SSID 非法（1~32 字节，支持中文）"; return 1; }
    if [ -n "$_k" ]; then
        hs_valid_pass "$_k" || { HS_MSG="密码非法（8~63 字节，不含空格）"; return 1; }
    else
        _k=$(hotspot_pass)
    fi
    _was_up=0; hotspot_is_up && _was_up=1
    conf_set hotspot_ssid "$_s"
    conf_set hotspot_pass "$_k"
    if [ "$_was_up" = "1" ]; then
        hotspot_restart || return 1
        HS_MSG="SSID/密码已更新并生效"
    else
        HS_MSG="SSID/密码已保存（热点关闭中，开启后生效）"
    fi
    return 0
}

# 改信道（按当前频段校验；0=自动折算为默认值）。不重启整机，只重启 hostapd。
hotspot_set_channel() {
    _n=$1
    case "$_n" in ''|*[!0-9]*) HS_MSG="信道必须是 0 或正整数（0=自动）"; return 1 ;; esac
    if [ "$(hotspot_mode)" = "5G" ]; then
        if [ "$_n" != "0" ]; then
            hs_valid_5g_ch "$_n" || { HS_MSG="5G 信道非法（可选 36/40/44/48/149/153/157/161/165）"; return 1; }
        fi
    else
        if [ "$_n" != "0" ]; then
            hs_valid_2g_ch "$_n" || { HS_MSG="2.4G 信道非法（1~13）"; return 1; }
        fi
    fi
    conf_set hotspot_channel "$_n"

    # 当前带宽若与该信道不兼容，自动收敛宽度并告知
    _bw=$(hotspot_bandwidth)
    hs_effective
    conf_set hotspot_bandwidth "$HS_E_BW"

    if hotspot_is_up; then
        hotspot_restart || return 1
    fi
    HS_MSG="信道已设为 $_n（实际 CH${HS_E_CH}，带宽 ${HS_E_BW}MHz）"
    return 0
}

# 改带宽（按频段校验：2.4G 20/40；5G 20/40/80；本机不支持 160）
hotspot_set_bandwidth() {
    case "$1" in
        20|40)
            _bw=$1
            ;;
        80)
            if [ "$(hotspot_mode)" != "5G" ]; then
                HS_MSG="2.4G 只支持 20/40MHz"; return 1
            fi
            _bw=$1
            ;;
        *) HS_MSG="带宽只能是 20/40/80 MHz（本机不支持 160MHz）"; return 1 ;;
    esac

    conf_set hotspot_bandwidth "$_bw"

    # 若当前信道不支持该宽度，自动挑一个支持的信道（仅 5G）
    if [ "$(hotspot_mode)" = "5G" ]; then
        _ch=$(hotspot_channel)
        case "$_bw" in
            80)  [ -z "$(hs_center80 "$_ch")" ]  && { conf_set hotspot_channel 36; } ;;
        esac
    fi

    hs_effective
    if hotspot_is_up; then
        hotspot_restart || return 1
    fi
    HS_MSG="带宽已设为 ${HS_E_BW}MHz（${HS_E_MODE} CH${HS_E_CH}）"
    return 0
}

hotspot_set_hidden() {
    case "$1" in
        on|1)  _v=1 ;;
        off|0) _v=0 ;;
        *) HS_MSG="参数应为 on 或 off"; return 1 ;;
    esac
    conf_set hotspot_hidden "$_v"
    hs_effective; hs_gen_conf
    if hotspot_is_up; then
        hotspot_restart || return 1
    fi
    [ "$_v" = 1 ] && HS_MSG="SSID 已隐藏" || HS_MSG="SSID 已恢复广播"
    return 0
}

hotspot_set_mode() {
    case "$1" in
        2.4|2.4g|2.4G|24) _nm=2.4G ;;
        5|5g|5G)           _nm=5G ;;
        *) HS_MSG="参数应为 2.4 或 5"; return 1 ;;
    esac
    if [ "$(hotspot_mode)" = "$_nm" ]; then HS_MSG="当前已是 $_nm 频段"; return 0; fi

    conf_set hotspot_mode "$_nm"
    # 信道与带宽按新频段修正
    _ch=$(hotspot_channel)
    _bw=$(hotspot_bandwidth)
    if [ "$_nm" = "5G" ]; then
        hs_valid_5g_ch "$_ch" || { _ch=36; conf_set hotspot_channel 36; }
        case "$_bw" in 20|40|80) ;; *) conf_set hotspot_bandwidth 80 ;; esac
    else
        hs_valid_2g_ch "$_ch" || { _ch=$(hotspot_channel); hs_valid_2g_ch "$_ch" || { conf_set hotspot_channel 1; }; }
        case "$_bw" in 20|40) ;; *) conf_set hotspot_bandwidth 20 ;; esac
    fi

    if hotspot_is_up; then
        hotspot_restart || return 1
    fi
    hs_effective
    HS_MSG="已切换为 $_nm 频段（CH${HS_E_CH} ${HS_E_BW}MHz）"
    return 0
}

hotspot_set_max() {
    case "$1" in ''|*[!0-9]*) HS_MSG="最大连接数必须是正整数"; return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 10 ] || { HS_MSG="最大连接数范围 1~10"; return 1; }
    conf_set hotspot_max "$1"
    if hotspot_is_up; then
        hotspot_restart || return 1
    fi
    HS_MSG="最大连接数已设为 $1"
    return 0
}

# 改后台地址/DHCP 池：ip mask start end ttl
hotspot_set_dhcp() {
    _ip=$1; _mask=$2; _s=$3; _e=$4; _ttl=$5
    [ -n "$_ip" ] || { HS_MSG="缺少后台地址"; return 1; }
    [ -n "$_mask" ] || _mask=255.255.255.0
    [ -n "$_ttl" ] || _ttl=86400
    conf_set dhcp_pool "$_ip,$_mask,$_s,$_e,$_ttl"
    if hotspot_is_up; then
        hotspot_restart || return 1
    fi
    HS_MSG="后台地址已改为 $_ip（需用 http://$_ip/ 重新打开面板）"
    return 0
}

# 面板「全部保存」：一次性下发 SSID/密码/信道。
# 前端串行调多个保存接口时，每个都会各自重启一次 hostapd（实测每次约 5s）；
# 这里各 setter 只写配置，最后统一重启一次，总耗时降到一次重启。
# 2026-10-24：对齐原厂 WiFi 控制集（原厂无可调带宽/最大连接数），applyall 收窄为 3 参；
# 带宽仍由 hotspot_bandwidth() 读取 fyapp.conf（默认 5G=80MHz），仅不再提供面板入口。
hotspot_apply_all() {
    HS_NO_RESTART=1
    hotspot_set_ssid_pass "$1" "$2" || { HS_NO_RESTART=0; return 1; }
    hotspot_set_channel "$3"          || { HS_NO_RESTART=0; return 1; }
    HS_NO_RESTART=0

    if hotspot_is_up; then
        hotspot_restart || return 1
        HS_MSG="WiFi 设置已全部生效（名称 / 密码 / 信道）"
    else
        HS_MSG="WiFi 设置已保存（热点关闭中，开启后生效）"
    fi
    return 0
}

# ---------------- connmand 保活（蜂窝数据/网关前提） ----------------

connmand_ensure() {
    [ -x "$CM_BIN" ] || return 0
    ps 2>/dev/null | grep -q '[c]onnmand' && return 0

    _now=$(date +%s)
    _last=$(cat "$CM_RETRY_STAMP" 2>/dev/null)
    [ -n "$_last" ] || _last=0
    [ $((_now - _last)) -lt "$CM_RETRY_GAP" ] && return 0

    logw "connmand 未运行，尝试拉起"
    setsid "$CM_BIN" -n >/tmp/.fyapp_cm.$$.log 2>&1 </dev/null &
    _i=0
    while [ "$_i" -lt 10 ]; do
        ps 2>/dev/null | grep -q '[c]onnmand' && break
        sleep 0.5
        _i=$((_i + 1))
    done
    rm -f /tmp/.fyapp_cm.$$.log 2>/dev/null
    if ps 2>/dev/null | grep -q '[c]onnmand'; then
        logi "connmand 已拉起"
        rm -f "$CM_RETRY_STAMP"
        rm -f "$HS_STAMP"
    else
        logw "connmand 拉起后仍退出，${CM_RETRY_GAP}s 后重试"
        printf '%s' "$_now" > "$CM_RETRY_STAMP" 2>/dev/null
    fi
    return 0
}

# 固件卡死复位：sc2355(sprdwl_ng) 偶发 RX 超时把射频楔住，只重启 hostapd 没用
#（接口还在但 beacon 已停、控制口可能也卡），必须卸载/重载驱动让固件重新初始化。
# dmesg 里 sprdwl_rx_mh_addr_process: out of time 就是该楔死的先兆。
hs_driver_reload() {
    logw "热点连续失败，重载 sprdwl_ng 驱动以复位固件"
    killall hostapd 2>/dev/null
    ifconfig "$HS_IFACE" down 2>/dev/null
    /sbin/rmmod sprdwl_ng 2>/dev/null
    sleep 2
    /sbin/modprobe sprdwl_ng 2>/dev/null
    _i=0
    while [ "$_i" -lt 300 ]; do
        ls "/sys/class/net/$HS_IFACE" >/dev/null 2>&1 && { hs_rfkill_unblock; return 0; }
        sleep 0.1
        _i=$((_i + 1))
    done
    logw "驱动重载后 ${HS_IFACE} 仍未出现"
    return 1
}

# 拉起/复位一整套：按连续失败计数决定是否升级驱动重载，再软重启 hostapd。返回 0=成功
# 连续软重启失败 = 固件大概率已楔死，升级为驱动重载一劳永逸复位。
hotspot_bring_up() {
    _fc=$(cat "$HS_FAIL_COUNT" 2>/dev/null); [ -n "$_fc" ] || _fc=0
    if [ "$_fc" -ge 2 ]; then
        hs_driver_reload || logw "驱动重载失败，仍尝试软重启 hostapd"
        _fc=0
    fi
    hs_effective; hs_gen_conf
    if hs_start; then
        rm -f "$HS_FAIL_COUNT"
        # 刚拉起: 清掉 beacon 采样基准, 避免拿 AP 停机期间的旧计数去比对而误判楔死
        rm -f "$HS_BEACON_STATE"
        logi "热点已拉起"
        return 0
    fi
    _fc=$((_fc + 1)); printf '%s' "$_fc" > "$HS_FAIL_COUNT" 2>/dev/null
    return 1
}

# beacon / 楔死检测（2026-10-26 定案：判据用 **carrier，不用 tx 计数**）。
#   ⚠️ 血的教训：wlan0 的 tx_packets **不含 beacon** —— 20240118 与 20240429 两个批次
#   实测一致：AP 正常广播，无客户端时 tx 只有分钟级 +1；驱动重载后依然如此。
#   拿"tx 零增长"当判据会把好好的 AP 判成楔死 → 每 60~90s 软重启 hostapd、
#   每 90s 升级驱动重载，WiFi 反复断 1 分钟（97255124596894 实测 hostapd pid
#   一路在变 3853→25996→30108）。
#   楔死的可靠特征是 **carrier=0 / operstate=down**（913 实测），正常时恒为 1，
#   与 beacon 计不计入 tx 完全无关。
#   返回 0 = 判定楔死；1 = 正常（或样本不足/取不到，一律不判死，避免误杀）。
#   每次 hotspot_ensure(30s 一拍)采样一次，状态落在 HS_BEACON_STATE。
#
#   mode: off=不判 / auto=carrier 判据（默认）/ tx=旧 tx 零增长判据
#   （只有确认某固件 beacon 计入 tx 时才人工开 tx：`fyapp hotspot beacon tx`）
# 本机内核 build 日期(YYYYMMDD)，取自 /proc/version 末尾的构建时间戳。
# 刷机包靠它 + WiFi 节点 compatible 选变体固件（见 variant.map）；排障时 `fyapp hotspot
# fingerprint` 的第一行就是它。取不到就返回 1（调用方显示为空，不影响判据）。
hs_kbuild() {
    _kby=""; _kbm=""; _kbd=""
    for _t in $(cat /proc/version 2>/dev/null); do
        case "$_t" in
            Jan) _kbm=01 ;; Feb) _kbm=02 ;; Mar) _kbm=03 ;; Apr) _kbm=04 ;;
            May) _kbm=05 ;; Jun) _kbm=06 ;; Jul) _kbm=07 ;; Aug) _kbm=08 ;;
            Sep) _kbm=09 ;; Oct) _kbm=10 ;; Nov) _kbm=11 ;; Dec) _kbm=12 ;;
            [0-9]|[0-9][0-9]) _kbd=$_t ;;
            20[0-9][0-9])     _kby=$_t ;;
        esac
    done
    [ -n "$_kby" ] && [ -n "$_kbm" ] && [ -n "$_kbd" ] || return 1
    printf '%s%s%02d\n' "$_kby" "$_kbm" "$_kbd"
}

hs_beacon_mode() {
    case "$(conf_get hs_beacon_mode 2>/dev/null | tr -d '\r')" in
        off|OFF|0) echo off; return 0 ;;
        tx|TX|1)   echo tx;  return 0 ;;
    esac
    echo auto
}

hs_beacon_stalled() {
    # ⓿ 冷却期(刚做过驱动重载): 固件重新初始化要几十秒, 这期间别再判死, 否则会
    #    连着做破坏性重载 —— 每一次都伴随约 1 分钟的 WiFi 断网。
    #    ⚠️ 必须放在判据之前：原先放在 case 之后，各分支都 return 了，这段是死代码。
    if [ -f "$HS_BEACON_COOL" ]; then
        _ct=$(cat "$HS_BEACON_COOL" 2>/dev/null)
        case "$_ct" in ''|*[!0-9]*) _ct=0 ;; esac
        if [ $(( $(date +%s) - _ct )) -lt "$HS_BEACON_COOL_SEC" ] 2>/dev/null; then
            rm -f "$HS_BEACON_STATE"
            return 1
        fi
        rm -f "$HS_BEACON_COOL"
    fi
    # ① 判据选择
    case "$(hs_beacon_mode)" in
        off)
            rm -f "$HS_BEACON_STATE"
            return 1 ;;
        auto)
            # carrier 判据：楔死时 wlan0 掉到 carrier=0 / operstate=down，正常恒为 1
            _cr=$(cat "/sys/class/net/${HS_IFACE}/carrier" 2>/dev/null)
            case "$_cr" in
                ''|*[!0-9]*) rm -f "$HS_BEACON_STATE"; return 1 ;;   # 读不到=样本不足
                1)           rm -f "$HS_BEACON_STATE"; return 1 ;;   # 正常
            esac
            _cm=0
            if [ -f "$HS_BEACON_STATE" ]; then
                read _cm < "$HS_BEACON_STATE" 2>/dev/null
                case "$_cm" in ''|*[!0-9]*) _cm=0 ;; esac
            fi
            _cm=$((_cm + 1))
            printf '%s\n' "$_cm" > "$HS_BEACON_STATE" 2>/dev/null
            [ "$_cm" -ge "$HS_BEACON_MISS_MAX" ] && return 0
            return 1 ;;
        tx)
            # 仅在确认本固件 beacon 计入 tx 时人工开启
            _tx=$(awk '/^ *wlan0:/{print $11}' /proc/net/dev 2>/dev/null)
            case "$_tx" in ''|*[!0-9]*) rm -f "$HS_BEACON_STATE"; return 1 ;; esac
            _ltx=""; _miss=0
            if [ -f "$HS_BEACON_STATE" ]; then
                read _ltx _miss < "$HS_BEACON_STATE" 2>/dev/null
                case "$_miss" in ''|*[!0-9]*) _miss=0 ;; esac
            fi
            if [ -n "$_ltx" ] && [ "$_tx" != "$_ltx" ]; then
                _miss=0
            else
                _miss=$((_miss + 1))
            fi
            printf '%s %s\n' "$_tx" "$_miss" > "$HS_BEACON_STATE" 2>/dev/null
            [ "$_miss" -ge "$HS_BEACON_MISS_MAX" ] && return 0
            return 1 ;;
    esac
    return 1
}

# 主循环：按配置保证热点处于开启状态
#
# 健康判定(hotspot_is_up)已含：进程在 + wlan0 在桥 + 控制口 hostapd_cli status
# 回 ENABLED。控制口卡死型"假活"(hostapd 进程在但 CLI 无响应)会被 ap_state 探活
# 抓到并重启；纯固件楔死(CLI 仍应答但 beacon 已停)则由 hs_beacon_stalled 抓出。
#
# ★ 2026-10-26 定案(再次推翻 10-25 的结论)：wlan0 的 tx_packets **不含 beacon**。
#   跨批次实测一致：20240118 批次(913/97257124985562) 与 20240429 批次(97255124596894)
#   在 AP 正常广播、hostapd ENABLED 的情况下，无客户端时 tx 只有分钟级 +1；
#   即使 rmmod/modprobe sprdwl_ng 重载驱动后亦然。所以"tx 零增长"根本不是楔死证据。
#   97255124596894 就因为按 tx 判死，看护每 60~90s 软重启 hostapd(pid 一路在变
#   3853→25996→30108)，WiFi 反复断 1 分钟 —— 血的教训。
#   楔死唯一可靠特征 = **carrier=0 / operstate=down**（正常恒为 1），与 tx 无关。
#   误杀风险控制：carrier 必须连续 2 次采样(60s)为 0 才软重启，连续 3 次才驱动重载，
#   重载后 5 分钟冷却期内不再判死。
hotspot_ensure() {
    [ "$(hotspot_autostart)" = "1" ] || return 0

    # ★★ 2026-12-18 修「老机 WiFi 没了（wlan0 down / 客户端搜不到 SSID）」：
    #   实测老机 phy1 变成 `Soft blocked: yes`，于是 `ip link set wlan0 up`
    #   直接回 `RTNETLINK answers: Operation not possible due to RF-kill`，
    #   wlan0 永远 down、carrier 读不到 → hostapd 起来也无法 ENABLED/无法发 beacon。
    #   原因：`hs_rfkill_unblock` 原来只在 `hs_release_wlan`（AP 启动那一刻）调用，
    #   **运行中**被谁重新 soft block（connman 掉电 / 驱动重载 / 面板开关）就没人管了。
    #   对策：每轮 ensure 先复查 rfkill，被 block 就地解除，再拉接口。
    if [ -f /sys/class/rfkill/rfkill0/soft ] || ls /sys/class/rfkill/rfkill* >/dev/null 2>&1; then
        _rf_blocked=0
        for _rf in /sys/class/rfkill/rfkill*; do
            [ -d "$_rf" ] || continue
            [ "$(cat "$_rf/type" 2>/dev/null)" = "wlan" ] || continue
            [ "$(cat "$_rf/soft" 2>/dev/null)" = "1" ] && _rf_blocked=1
        done
        if [ "$_rf_blocked" = "1" ]; then
            hs_rfkill_unblock
            sleep 1
            # 解 rfkill 后接口仍可能是 down，补一次 up
            [ -e "/sys/class/net/${HS_IFACE}" ] && {
                _ops=$(cat "/sys/class/net/${HS_IFACE}/operstate" 2>/dev/null)
                case "$_ops" in
                    up|unknown) ;;
                    *) ip link set "$HS_IFACE" up 2>/dev/null ;;
                esac
            }
            logw "wlan0 曾被 rfkill soft-block，已解除并拉起接口"
        fi
    fi

    if hotspot_is_up; then
        hs_ensure_bridge
        hs_ensure_dhcp
        hs_ensure_nat
        rm -f "$HS_FAIL_COUNT"
        # 固件楔死：一切都"看着正常"，就是不出 beacon（用户侧 = WiFi 搜不到）
        if hs_beacon_stalled; then
            _bm=$(awk '{print $1}' "$HS_BEACON_STATE" 2>/dev/null)
            case "$_bm" in ''|*[!0-9]*) _bm=0 ;; esac
            logw "热点疑似楔死：${HS_IFACE} carrier=0 连续 ${_bm} 次采样，复位中"
            if [ "$_bm" -ge "$HS_BEACON_DRIVER_AT" ]; then
                logw "软重启未能恢复 beacon，升级为驱动重载(sprdwl_ng)"
                hs_driver_reload
                printf '%s' "$(date +%s)" > "$HS_BEACON_COOL" 2>/dev/null
                rm -f "$HS_BEACON_STATE"    # 重载后计数会清零重来，重设基准
            fi
            # 注意: 软重启路径【故意不清】HS_BEACON_STATE —— 保留 miss 才能在下一次
            # 仍零增长时累加到 HS_BEACON_DRIVER_AT 升级为驱动重载；若这里清了，
            # miss 永远回到 1，就再也升不了级(楔死会一直只做无效软重启)。
            hs_start >/dev/null 2>&1
        fi
        return 0
    fi
    _now=$(date +%s)
    _last=$(cat "$HS_STAMP" 2>/dev/null); [ -n "$_last" ] || _last=0
    [ $((_now - _last)) -lt "$HS_RETRY_GAP" ] && return 0

    logw "热点未运行/失活，尝试拉起"
    if hotspot_bring_up; then
        rm -f "$HS_STAMP"
    else
        logw "热点拉起失败，${HS_RETRY_GAP}s 后重试(连续失败=$(cat "$HS_FAIL_COUNT" 2>/dev/null))"
        printf '%s' "$_now" > "$HS_STAMP" 2>/dev/null
    fi
    return 0
}

# ---------------- 命令行 ----------------
# fyapp hotspot status|on|off|restart
# fyapp hotspot ssid <名称> [密码] | pass <密码>
# fyapp hotspot channel <n> | bandwidth <20|40|80> | mode <2.4|5>
# fyapp hotspot max <n> | hidden on|off | auto on|off
# fyapp hotspot dhcp <ip> <mask> <start> <end> <ttl>
hotspot_cli() {
    _cmd=$1
    shift 2>/dev/null
    case "$_cmd" in
        status)   hotspot_status ;;
        on)       hotspot_on && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        off)      hotspot_off && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        restart)  hotspot_restart && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        ssid)     hotspot_set_ssid_pass "$1" "$2" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        pass)     hotspot_set_ssid_pass "$(hotspot_ssid)" "$1" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        channel)  hotspot_set_channel "$1" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        bandwidth) hotspot_set_bandwidth "$1" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        mode)     hotspot_set_mode "$1" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        max)      hotspot_set_max "$1" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        hidden)   hotspot_set_hidden "$1" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        dhcp)     hotspot_set_dhcp "$1" "$2" "$3" "$4" "$5" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        applyall) hotspot_apply_all "$1" "$2" "$3" && echo "$HS_MSG" || { echo "$HS_MSG"; return 1; } ;;
        auto)
            case "$1" in
                on)  conf_set hotspot_autostart 1; echo "已开启自动开启热点" ;;
                off) conf_set hotspot_autostart 0; echo "已停用自动开启热点" ;;
                *)   echo "用法: fyapp hotspot auto {on|off}"; return 1 ;;
            esac
            ;;
        beacon)
            case "$1" in
                ''|status)
                    echo "判据模式:  $(hs_beacon_mode)  (conf hs_beacon_mode，空=auto)"
                    echo "内核build: $(hs_kbuild)"
                    echo "carrier:   $(cat /sys/class/net/${HS_IFACE}/carrier 2>/dev/null || echo 无)  operstate: $(cat /sys/class/net/${HS_IFACE}/operstate 2>/dev/null || echo 无)"
                    echo "连0计数:   $(cat "$HS_BEACON_STATE" 2>/dev/null || echo 无) / $HS_BEACON_MISS_MAX"
                    echo "驱动模块:  $(lsmod 2>/dev/null | grep -iE 'sprdwl' | head -n 1)"
                    echo "说明: auto=按 carrier 判楔死(默认, 推荐)；off=完全不判；tx=按出包计数判(已证实会误杀, 仅在确认本固件 beacon 计入 tx 时才用)。"
                    ;;
                auto|tx|off)
                    conf_set hs_beacon_mode "$1"
                    rm -f "$HS_BEACON_BASE" "$HS_BEACON_STATE"
                    echo "beacon 楔死判据已设为 $1"
                    ;;
                recal)
                    rm -f "$HS_BEACON_BASE" "$HS_BEACON_STATE"
                    echo "已清除校准档，下一次热点看护(30s 内)会重新测量"
                    ;;
                *) echo "用法: fyapp hotspot beacon {status|auto|tx|off|recal}"; return 1 ;;
            esac
            ;;
        fingerprint)
            echo "内核版本:   $(uname -r)"
            echo "内核build:  $(hs_kbuild)"
            echo "设备树:     $(tr -d '\0' < /sys/firmware/devicetree/base/compatible 2>/dev/null | tr '\n' ' ')"
            echo "WiFi 节点:  $(tr -d '\0' < /sys/firmware/devicetree/base/sprd-wlan/compatible 2>/dev/null || echo 无)"
            echo "WiFi 代际:  $(hs_wifi_gen)（$(hs_wifi_gen_label)）来源: $(hs_wifi_gen_source)"
            echo "驱动模块:   $(lsmod 2>/dev/null | grep -iE 'sprdwl' | head -n 1)"
            echo "用途: 刷机包按‘内核build + WiFi 节点’选变体固件，见 variant.map"
            ;;
        gen)
            case "$1" in
                '')   # 只读显示
                    echo "WiFi 标准: $(hs_wifi_gen_label)"
                    echo "代际取值:  $(hs_wifi_gen)（0=未知）"
                    echo "判据来源:  $(hs_wifi_gen_source)"
                    echo "上次探测:  $( [ -f "$HS_GEN_PROBE_FILE" ] && cat "$HS_GEN_PROBE_FILE" || echo 未探测 )"
                    echo "平台节点:  $(tr -d '\0' < /sys/firmware/devicetree/base/sprd-wlan/compatible 2>/dev/null || echo 无)"
                    ;;
                probe)
                    # 会短时独占 wlan0：先停 AP，测完再按开关恢复
                    _wason=0
                    if pidof hostapd >/dev/null 2>&1; then
                        _wason=1
                        hotspot_off >/dev/null 2>&1
                        sleep 1
                    fi
                    _g=$(hs_probe_gen)
                    echo "探测结果: 第 ${_g} 代（$(_hs_gen_label_of "$_g")）"
                    echo "说明: nl80211 侧 he_enabled=1 只代表驱动上报支持 11ax，不等于该批次一定是 WiFi6 —— 以平台表和机型规格为准。"
                    [ "$_wason" = 1 ] && { hotspot_on >/dev/null 2>&1; echo "已按开关恢复热点"; }
                    ;;
                4|5|6|6e)
                    # 平台表已判定且不一致 → 拒绝（除非显式 force）：
                    # 913 硬件不支持 WiFi6，误切会让 AP 逻辑全错。
                    _gplat=""
                    _hs_platform_gen >/dev/null 2>&1 && _gplat=$(_hs_platform_gen)
                    if [ -n "$_gplat" ] && [ "$_gplat" != "$1" ] && [ "$2" != "force" ]; then
                        echo "拒绝：平台表判定本机为第 ${_gplat} 代（$(_hs_gen_label_of "$_gplat")），与指定的第 $1 代不符。"
                        echo "      913 的硬件（sprd,sc2355-wifi）不支持 WiFi6，切过去 AP 会按 he_* 参数起，必然出问题。"
                        echo "      确要强制：fyapp hotspot gen $1 force（并在 hotspot restart 后自行验证）"
                        return 1
                    fi
                    if [ "$2" = "force" ]; then conf_set hotspot_wifi_gen_force 1; else conf_set hotspot_wifi_gen_force 0; fi
                    conf_set hotspot_wifi_gen "$1"
                    # ⚠️ 提示语里绝不能写反引号：双引号内的 `cmd` 会被 shell 当命令替换
                    # 直接执行（2026-10-25 踩坑：提示里的 `fyapp hotspot restart` 真跑了一次
                    # 重启，CLI 当场卡死）。要写命令就写成普通文本。
                    echo "已指定 WiFi 代际为 $1（$(hs_wifi_gen_label)）；需执行 fyapp hotspot restart 后生效"
                    ;;
                auto|clear) conf_set hotspot_wifi_gen auto; conf_set hotspot_wifi_gen_force 0; echo "已恢复自动判定（$(hs_wifi_gen_label)）" ;;
                *) echo "用法: fyapp hotspot gen [probe|auto|4|5|6|6e]"; return 1 ;;
            esac
            ;;
        *)
            echo "用法: fyapp hotspot {status|on|off|restart|ssid <名称> [密码]|pass <密码>|channel <信道>|bandwidth <20|40|80>|mode <2.4|5>|max <n>|hidden on|off|auto on|off|dhcp <ip> <mask> <start> <end> <ttl>|applyall <名称> [密码] <信道>}"
            ;;
    esac
}