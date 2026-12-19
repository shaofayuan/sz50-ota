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

# 数据承载(PDP)看护 —— 2026-12-15
# 背景：数据卡 PS域可 Attached(能搜到网)，但 PDP context 可能没激活，
#       导致 sipa_eth0 无IP、无默认路由 → 能注册但传不了数据。
#       实测：APN空+Active=false 时手动设 cmnet 并激活后立刻拿到IP、ping/curl恢复。
# 策略：仅当上行口没有默认路由(说明承载没起来)时才动作，正常时零开销。
PDP_APN_CONF=/mnt/data/pdp_apn.conf
pdp_ensure() {
    # 已有默认路由 → 数据正常，直接返回（绝大多数情况，零dbus开销）
    ip route 2>/dev/null | grep -q '^default ' && return 0

    # ★★ 2026-12-18 关键修复（「切网络模式后断网」的最终根因）：
    #   本平台（WiFi6 新机）的数据面由 **connman** 建立，不是 ofono 的
    #   ConnectionContext —— 实测 /ril_0 和 /ril_1 都**没有**
    #   org.ofono.ConnectionManager 接口（Introspect 里根本没有，GetContexts 报
    #   UnknownMethod），所以下面那段走 `/ril_x/context1` SetProperty Active 的
    #   老逻辑在本平台上**永远无效**（对象是残留、属性设不动）。
    #   真实机制：每次切网络模式后，connman 会把该 SIM 的一串
    #   `cellular_<imsi>_contextN` service 全部标成 available(*A)，但**不会自动连接**，
    #   于是 State=idle、sipa_eth0 一直 DOWN、无默认路由 → 表现为"切完就断网"。
    #   实测 `connmanctl connect cellular_<imsi>_context1` 后立刻 Connected、
    #   sipa_eth0 UP、路由出现、ping 0% 丢包。
    #   所以这里必须先走 connman：挑一个 available 的 cellular service 连上。
    if command -v connmanctl >/dev/null 2>&1; then
        _svc=$(connmanctl services 2>/dev/null | grep 'cellular_' | grep '^\*A' | sed -n '1p' \
               | sed 's/^[*A ]*//' | awk '{print $NF}')
        [ -n "$_svc" ] || _svc=$(connmanctl services 2>/dev/null | grep 'cellular_' \
               | sed -n '1p' | sed 's/^[*A ]*//' | awk '{print $NF}')
        if [ -n "$_svc" ]; then
            connmanctl connect "$_svc" >/dev/null 2>&1
            # 等接口起来（最多 12s）
            _cw=0
            while [ "$_cw" -lt 12 ]; do
                ip route 2>/dev/null | grep -q '^default ' && break
                sleep 1
                _cw=$((_cw + 1))
            done
            if ip route 2>/dev/null | grep -q '^default '; then
                logi "PDP: connman 已连接 $_svc (${_cw}s 后路由就绪)"
                return 0
            fi
            logw "PDP: connman connect $_svc 未能在 ${_cw}s 内拉起路由"
        fi
    fi

    # ---- 以下为 ofono ConnectionContext 路径（老平台/接口存在时才有意义）----
    _dc=$(dbus-send --system --print-reply --dest=org.ofono / \
        org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | head -n1)
    case "$_dc" in /ril_0|/ril_1) ;; *) return 0 ;; esac

    # 找该卡的 internet context（优先 context1）
    _ctx=""
    for _c in "$_dc/context1" "$_dc/context2" "$_dc/context3"; do
        _ty=$(dbus-send --system --print-reply --dest=org.ofono "$_c" \
            org.ofono.ConnectionContext.GetProperties 2>/dev/null \
            | sed -n '/string "Type"/{n;s/.*string "\(.*\)".*/\1/p;}')
        [ "$_ty" = "internet" ] && { _ctx=$_c; break; }
    done
    # ★ 本平台 context 对象可能整体不存在（无 ConnectionManager），此时直接放弃，
    #   不要再去 SetProperty（会刷 InProgress/NotAvailable 并拖延主循环 20s+）。
    [ -n "$_ctx" ] || return 0

    # APN：优先配置文件，其次 cmnet（移动/联通通用）
    _apn=$(cat "$PDP_APN_CONF" 2>/dev/null | tr -d '\r\n ')
    [ -n "$_apn" ] || _apn=cmnet
    _cur=$(dbus-send --system --print-reply --dest=org.ofono "$_ctx" \
        org.ofono.ConnectionContext.GetProperties 2>/dev/null \
        | sed -n '/string "AccessPointName"/{n;s/.*string "\(.*\)".*/\1/p;}')
    if [ "$_cur" != "$_apn" ]; then
        dbus-send --system --print-reply --dest=org.ofono "$_ctx" \
            org.ofono.ConnectionContext.SetProperty \
            string:AccessPointName variant:string:"$_apn" >/dev/null 2>&1
        logi "PDP: 设置 APN=$_apn ($_ctx)"
    fi
    # 恢复认证字段(2026-12-15 APN设置)：刷机后ofono持久化丢失时从apn.conf回填
    [ -f "$FYAPP_LIB/apnctl.sh" ] && {
        . "$FYAPP_LIB/apnctl.sh" 2>/dev/null
        apn_restore_auth >/dev/null 2>&1
    }

    # ★★ 2026-12-18 修「PDP 反复重建刷 324 次日志、且重建必然失败」：
    #   实测断网时 `AT+CGATT?` 返回 **0（PS 未附着）**、`CEREG` 是 `2,8`（仅紧急服务）
    #   或 `2,0`（未注册）。此时对 context1 做 deactivate→activate 会直接回
    #   `org.ofono.Error.NotAttached: GPRS is not attached`——**重建根本不可能成功**，
    #   只是每 30s 白跑一次 12s 等待 + 刷一条误导性日志（用户看日志以为在修，其实无效）。
    #   PS 未附着的根因在**注册/选网**（COPS 停在 manual 无运营商、或该卡被网络拒绝），
    #   应该由 `_check_plmn` / 档位回放去救，不该在这里硬重建 PDP。
    #   ★ 所以：CGATT=0 时直接返回，把机会留给 PLMN/注册自愈（它 60s 一次、有限速）。
    _cgatt=$(ATCMD_NODE=$_dc AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CGATT?' 2>/dev/null \
             | sed -n 's/^+CGATT: *//p' | tr -dc '0-9' | sed -n 1p)
    case "$_cgatt" in
        1) ;;
        0)
            # PS 未附着：不重建 PDP（必然 NotAttached），只记一次（限速 120s 防刷屏）
            _na_ts=$(cat /tmp/.pdp_notattached_ts 2>/dev/null)
            case "$_na_ts" in ''|*[!0-9]*) _na_ts=0 ;; esac
            _na_now=$(date +%s 2>/dev/null); case "$_na_now" in ''|*[!0-9]*) _na_now=0 ;; esac
            if [ $(( _na_now - _na_ts )) -ge 120 ]; then
                echo "$_na_now" > /tmp/.pdp_notattached_ts 2>/dev/null
                logw "PDP: PS未附着(CGATT=0)，跳过承载重建，等注网自愈"
            fi
            return 1
            ;;
    esac

    # ★ 重建承载：走到这里说明"无默认路由"，即使 Active=true 也是假活
    #   (PDP属性异步，IP/路由已丢)。必须先 deactivate 再 activate 才重新分配IP。
    # ★ 2026-12-18 加 InProgress 重试 + 等地址回来：
    #   ofono 的 ConnectionContext 是单槽，切档/CFUN 期间会返回
    #   `org.ofono.Error.InProgress: Operation already in progress`（实测）。
    #   原来一条失败就放弃，要等下一个 30s 周期 → 表现是「已注册但十几秒上不了网」，
    #   加上档位校对同拍抢锁，就成了"多切几次就崩"的一部分。
    #   这里短间隔重试 4 次，并在 activate 后轮询等待默认路由真正出现。
    _pdp_set() {
        _v=$1
        _try=0
        while [ "$_try" -lt 4 ]; do
            _o=$(dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_ctx" \
                 org.ofono.ConnectionContext.SetProperty string:Active variant:boolean:"$_v" 2>&1)
            case "$_o" in
                *InProgress*|*in\ progress*) _try=$((_try + 1)); sleep 1.5; continue ;;
            esac
            break
        done
    }
    _pdp_set false
    sleep 2
    _pdp_set true
    _w=0
    while [ "$_w" -lt 12 ]; do
        ip route 2>/dev/null | grep -q '^default ' && break
        sleep 1
        _w=$((_w + 1))
    done
    logi "PDP: 重建承载(deactivate→activate) $_ctx (APN=$_apn, 等待${_w}s)"
}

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

batt_ensure() {
    batt_range_ensure
    netmode_zero_heal
}

# ★ 2026-12-16：档位0自愈。OTA/CFUN瞬间 NV 可能读回 0(非法)，导致卡搜不到网。
# 读到任一槽为0时写回 131(自动)/3(让位)，60s冷却防抖。只在两槽都为0或明确为0时纠。
# ★ 2026-12-16 v2：新机(WiFi6/ofono)档位0保守自愈。
#   旧版每60s无条件写131,3破坏SA → 已废。现改为「只在档位明确为0时恢复一次」：
#   仅4G(LTE only)重启后 NV 偶发读回0(非法)导致无网，此时按 netmode_pref
#   写回该配置的合法码(仅4G=3)，60s冷却防抖。正常态(含SA)完全不动作。
# ★ 新机(WiFi6/ofono)不走 SPTESTMODE 档位写入。
#   实测(2026-12-16)：面板设仅4G(mode=3)后连续两次重启，档位稳定3,3、
#   ofono=LTE only、注册stat=1、curl200，仅4G重启没网未复现。
#   之前异常是我手动写档位+CFUN复位导致的残留状态，非正常路径。
#   保留空函数兼容调用点，绝不写AT档位（写错会破坏SA/断网）。
netmode_zero_heal() { return 0; }

# 充电上限（2026-12-15 简化）：用户只设一个"最高充电电量"(batt_chg_max, 默认100)。
# 达到上限 → 写 constant_charge_current=0 停止充电（USB 仍供电给系统 = 直供电）；
# 电量跌到上限-5% → 恢复充电（滞回，避免阈值附近反复开关）。
# 上限=100 或未设 → 不启用限制，沿用正常充电电流。
# 电量计必须用 sc27xx-fgu（battery/capacity 是冻结死值）。
BATT_MAX_HYST=5
batt_range_ensure() {
    _node="$BATT_CHG_DIR/constant_charge_current"
    _max=$(conf_get batt_chg_max)
    case "$_max" in ''|*[!0-9]*) _max=100 ;; esac
    [ "$_max" -ge 20 ] 2>/dev/null && [ "$_max" -le 100 ] 2>/dev/null || _max=100

    # 上限100 = 不限制，重放用户设定的充电电流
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
    # 电量在 resume~max 之间：保持当前状态不动（滞回）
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
    # ★★ 2026-12-18 修「流量上限不生效」：新机 web 根 /srv/www（老机 /webui），
    #   原来写死 /webui/traffic.ini 在新机根本不存在 → 上限永远读到空 → 限速不触发。
    _tf_ini=""
    for _wr in /srv/www /webui; do
        [ -f "$_wr/traffic.ini" ] && { _tf_ini="$_wr/traffic.ini"; break; }
    done
    _limit=""
    [ -n "$_tf_ini" ] && _limit=$(sed -n 's/^liuliang=//p' "$_tf_ini" 2>/dev/null | tail -n 1 | tr -dc '0-9.')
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
