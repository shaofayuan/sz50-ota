#!/bin/sh
# fyapp 状态采集模块（只读）
# 依赖: common.sh
# 产物: /tmp/fyapp_state.json

STATE_JSON=${STATE_JSON:-/tmp/fyapp_state.json}

# ---------------- 工具 ----------------

# JSON 字符串转义（纯 shell 参数展开，0 fork）
# 2026-12-22 优化：原实现 printf|sed|tr = 3 fork/次，state.sh 里 21 处调用、
# state_collect 单次 536 fork 的主要来源之一。改成参数展开后实测 10 次调用
# 从 55 fork 降到 4 fork（只剩 $(...) 子壳那 1 次）。
# 语义与原版逐字一致（已验证含引号/反斜杠/换行场景）。
_jesc() {
    _s=$1
    _s=${_s//\\/\\\\}
    _s=${_s//\"/\\\"}
    _s=${_s//$'\r'/}
    _s=${_s//$'\n'/}
    printf '%s' "$_s"
}

# 只保留数字与小数点，为空时用默认值（纯 shell，0 fork）
_tonum() {
    _v=$1
    case "$_v" in
        ''|*[!0-9.]*) _v=$(printf '%s' "$_v" | tr -dc '0-9.') ;;
    esac
    [ -n "$_v" ] || _v=$2
    printf '%s' "$_v"
}

# 发送 AT 指令，带 5s 超时保护
# 轮询粒度 0.1s（本机 busybox sleep 支持小数）：atcmd 空闲时实测只要 16ms，
# 用 1s 粒度会让每次调用固定多花 1 秒 —— state_signal 一次要发好几条，
# 实测单次 _atcmd 1030ms、整个 state_collect 4960ms，把 5s 的守护循环拖垮。
_atcmd() {
    _o=/tmp/.fyapp_at.$$
    atcmd "$1" > "$_o" 2>&1 &
    _p=$!
    _i=0
    while [ "$_i" -lt 50 ]; do
        kill -0 "$_p" 2>/dev/null || break
        sleep 0.1
        _i=$((_i + 1))
    done
    kill -0 "$_p" 2>/dev/null && kill "$_p" 2>/dev/null
    cat "$_o" 2>/dev/null
    rm -f "$_o"
}

# 往指定 ofono 节点发 AT，带 5s 超时保护。
# 两槽是各自独立的 ofono modem（内部卡槽1=/ril_0、内部卡槽2=/ril_1），
# AT 发给哪个节点就只作用于哪个槽，互不干扰。/sbin/atcmd 写死了 /ril_0，
# 要读另一槽必须自己走 org.ofono.Modem.SendAtcmd（同 dev.cgi 的 _at_slot）。
# dbus 回包是 `string "..."` 包装，剥掉首行 method return 与首尾引号，只留 AT 文本。
# ★★ 2026-12-19 重构（第二批）：快照命中改为**一次 awk 全字段解析**。
#   原来每条 AT 命中都要 fork：cat ts + sed node + sed 字段 + 可能的 sed 反转义，
#   3~5 个进程/次，而 state_signal 一次要发 4 条 AT → 20+ fork 纯属浪费。
#   现在把快照读进内存变量（内建 read），用 shell 参数展开取字段（零 fork）。
#   结果放入 _SNAP_* 全局变量，调用方直接用。
_at_snap_load() {
    _SNAP_OK=0; _SNAP_NODE=""; _SNAP_CSQ=""; _SNAP_CEREG=""; _SNAP_CREG=""; _SNAP_CESQ=""; _SNAP_CSCON=""
    _SNAP_TS=0
    # ts 用内建 read
    read -r _SNAP_TS < /tmp/.at_snap_sig.ts 2>/dev/null
    case "$_SNAP_TS" in ''|*[!0-9]*) _SNAP_TS=0; return 1 ;; esac
    # 新鲜度：6s 内才算有效（atcollect 2s/拍，留 3 拍余量）
    _sn_now=${SNAP_NOW:-}
    [ -n "$_sn_now" ] || _sn_now=$(date +%s 2>/dev/null)
    [ $(( _sn_now - _SNAP_TS )) -le 6 ] || return 1
    # sig 快照一次读入（内建 read，零 fork）
    _SNAP_RAW=""
    read -r _SNAP_RAW < /tmp/.at_snap_sig.json 2>/dev/null
    [ -n "$_SNAP_RAW" ] || return 1
    _SNAP_OK=1
    # 用参数展开切字段（全部内建）
    _sr="$_SNAP_RAW"
    # node
    case "$_sr" in
        *'"node":"'*) _sr2=${_sr#*'"node":"'}; _SNAP_NODE=${_sr2%%\"*} ;;
    esac
    # Csq（数字）
    case "$_sr" in
        *'"Csq":'*) _sr2=${_sr#*'"Csq":'}; _SNAP_CSQ=${_sr2%%,*} ;;
    esac
    # Cereg / Creg / Cesq（字符串，需去转义 \" ）
    case "$_sr" in
        *'"Cereg":"'*) _sr2=${_sr#*'"Cereg":"'}; _SNAP_CEREG=${_sr2%%'"'*}
                        _SNAP_CEREG=$(printf '%s' "$_SNAP_CEREG" | tr -d '\\') ;;
    esac
    case "$_sr" in
        *'"Creg":"'*) _sr2=${_sr#*'"Creg":"'}; _SNAP_CREG=${_sr2%%'"'*}
                       _SNAP_CREG=$(printf '%s' "$_SNAP_CREG" | tr -d '\\') ;;
    esac
    case "$_sr" in
        *'"Cesq":"'*) _sr2=${_sr#*'"Cesq":"'}; _SNAP_CESQ=${_sr2%%'"'*}
                       _SNAP_CESQ=$(printf '%s' "$_SNAP_CESQ" | tr -d '\\') ;;
    esac
    # cell 快照里的 Cscon（可选，读不到不影响）
    _SNAP_RAW2=""
    read -r _SNAP_RAW2 < /tmp/.at_snap_cell.json 2>/dev/null
    case "$_SNAP_RAW2" in
        *'"Cscon":"'*) _sr3=${_SNAP_RAW2#*'"Cscon":"'}; _SNAP_CSCON=${_sr3%%'"'*}
                       _SNAP_CSCON=$(printf '%s' "$_SNAP_CSCON" | tr -d '\\') ;;
    esac
    return 0
}

_at_node() {
    _n=$1
    shift
    # ★ 2026-12-18 AT 通道优化：CSQ/CEREG 这类高频只读查询先读 atcollect 快照，
    #   命中就不碰串口（面板高速轮询会和 RIL 抢唯一 AT 槽）。
    # ★ 2026-12-19 扩展：加入 CESQ / CSCON（重构第二批），且改成零 fork 的批量解析。
    case "$*" in
        'AT+CSQ'|'AT+CEREG?'|'AT+CREG?'|'AT+CESQ'|'AT+CSCON?')
            if [ "${_SNAP_OK:-0}" != "1" ]; then
                _at_snap_load
            fi
            if [ "${_SNAP_OK:-0}" = "1" ] && [ "$_SNAP_NODE" = "$_n" ]; then
                case "$*" in
                    'AT+CSQ')
                        [ -n "$_SNAP_CSQ" ] && { printf '+CSQ: %s,99\nOK\n' "$_SNAP_CSQ"; return 0; } ;;
                    'AT+CEREG?')
                        [ -n "$_SNAP_CEREG" ] && { printf '+CEREG: %s\nOK\n' "$_SNAP_CEREG"; return 0; } ;;
                    'AT+CREG?')
                        [ -n "$_SNAP_CREG" ] && { printf '+CREG: %s\nOK\n' "$_SNAP_CREG"; return 0; } ;;
                    'AT+CESQ')
                        [ -n "$_SNAP_CESQ" ] && { printf '+CESQ: %s\nOK\n' "$_SNAP_CESQ"; return 0; } ;;
                    'AT+CSCON?')
                        [ -n "$_SNAP_CSCON" ] && { printf '+CSCON: %s\nOK\n' "$_SNAP_CSCON"; return 0; } ;;
                esac
            fi
            ;;
    esac
    _o=/tmp/.fyapp_at.$$
    dbus-send --system --print-reply --reply-timeout=4000 --dest=org.ofono "$_n" \
        org.ofono.Modem.SendAtcmd string:"$*" > "$_o" 2>&1 &
    _p=$!
    _i=0
    while [ "$_i" -lt 50 ]; do
        kill -0 "$_p" 2>/dev/null || break
        sleep 0.1
        _i=$((_i + 1))
    done
    kill -0 "$_p" 2>/dev/null && kill "$_p" 2>/dev/null
    sed '1d' "$_o" 2>/dev/null | sed '1s/^[[:space:]]*string "//' | sed '$s/"$//'
    rm -f "$_o"
}

# AcT 数值转制式名
# 取值按 3GPP 27.007 §10.1.15：11 = NR connected to 5GCN、12 = NG-RAN，
# 13 = E-UTRAN connected to 5GCN（就是 NSA 的 4G 锚点）。
# 原来漏了 11/12（12 会掉到 ACT12，两边都判不出），且 10 被写成 NR。
# 现在与 dev.cgi 的 _tech_key 对齐：11/12 才是 5G，13 是 4G 锚点。
# 注意 13 只说明档位选了 NSA，NR 到底在不在线由 S_NR 单独判（见 state_signal）。
_act_name() {
    case "$1" in
        0) echo GSM ;;
        2) echo UTRAN ;;
        3) echo EDGE ;;
        4) echo HSDPA ;;
        5) echo HSUPA ;;
        6) echo HSPA ;;
        7) echo LTE ;;
        8) echo EC-GSM ;;
        9) echo LTE-M ;;
        10) echo NR ;;
        11) echo NR ;;
        12) echo NR ;;
        13) echo LTE ;;
        *) echo "ACT$1" ;;
    esac
}

# ---------------- 各采集项 ----------------

state_signal() {
    S_OPERATOR=""; S_CONN=0; S_ROAM=0; S_STATE=""
    S_CSQ=""; S_DBM=""; S_SIG_PCT=""
    S_REG=""; S_ACT=""; S_LAC=""; S_CI=""
    S_NR=0
    # ★ 2026-12-19：本次采集只加载一次快照（4 条 AT 共用），避免重复读文件
    _SNAP_OK=0
    SNAP_NOW=$(date +%s 2>/dev/null); case "$SNAP_NOW" in ''|*[!0-9]*) SNAP_NOW=0 ;; esac

    # 运营商与连接状态：走本地 connman，快
    # 注意：connmanctl 把结果写到 stderr，必须用 2>&1 捕获
    #
    # 两个坑（2026-09-27 用户反馈「卡二已停机仍显示已连接」）：
    #  ① connman 的 cellular_* 服务按 IMSI 命名，切卡后旧卡的服务不会消失，
    #     `grep -m1 'cellular_'` 会抓到**非活动卡**那条（旧卡还在列表里，新卡甚至
    #     可能没有服务）→ 顶部「联网状态」跟着旧卡走。改为按当前活动数据卡的 IMSI 过滤。
    #  ② 不能再拿 services 行的 `*A`/`*AO` 前缀判连接态：实测服务 State 是 idle 时
    #     也打 `*A`（该前缀含收藏/自动连接含义，不等于已连接），于是「没连上也报已连接」。
    #     连接态一律用服务详情里的 State：online=已联网、ready/association/
    #     configuration=已连接、其余(idle/disconnect/failure)=未连接。
    _aril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/.*object path "\(.*\)".*/\1/p' | head -n 1)
    # 下面几条 AT 也必须发给「活动槽的 modem」：两槽各自独立，发到哪个节点只影响哪个槽。
    # /sbin/atcmd 写死 /ril_0，活动卡若是内部卡槽2（=/ril_1）时，继续用 atcmd 就会读到
    # 另一张没注册的卡的 CSQ/CGREG/CSCON → 信号格/注册态/5G 灯不跟随当前卡（与任务B 同类）。
    # GetDataCard 取不到（换卡/复位瞬间）时退回 /ril_0。
    _atril=${_aril:-/ril_0}
    _aimsi=""
    [ -n "$_aril" ] && _aimsi=$(dbus-send --system --print-reply --dest=org.ofono "$_aril" \
        org.ofono.SimManager.GetProperties 2>/dev/null \
        | grep -A1 '"SubscriberIdentity"' | sed -n 's/.*"\([0-9]\{5,\}\)".*/\1/p' | head -n 1)

    _svc=""
    [ -n "$_aimsi" ] && _svc=$(connmanctl services 2>&1 | grep 'cellular_' | grep "$_aimsi" | head -n 1)
    if [ -n "$_svc" ]; then
        # 服务详情里的 Strength 才是系统认可的强度（0~100），可靠且稳定
        _full=$(printf '%s' "$_svc" | awk '{print $NF}')
        _det=$(connmanctl services "$_full" 2>&1)
        S_SIG_PCT=$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*Strength[[:space:]]*=[[:space:]]*//p' | head -n 1 | tr -dc '0-9')
        S_STATE=$(_jesc "$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*State[[:space:]]*=[[:space:]]*//p' | head -n 1 | tr -d '\r ')")
        # ★2026-12-17 单一数据源：联网态由 fast 拍 ping 校验写入 /tmp/.fy_wan_conn，
        #   完整采集拍直接读它，不再各判各的（两拍打架是"显示旧网络"的根因）。
        _shared_conn=$(cat /tmp/.fy_wan_conn 2>/dev/null)
        case "$_shared_conn" in
            0|1|2) S_CONN=$_shared_conn ;;
            *)
                case "$S_STATE" in
                    online)                        S_CONN=2 ;;
                    ready|association|configuration) S_CONN=1 ;;
                    *)                             S_CONN=0 ;;
                esac
                ;;
        esac
        _rm=$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*Roaming[[:space:]]*=[[:space:]]*//p' | head -n 1 | tr -d '\r ')
        case "$_rm" in True) S_ROAM=1 ;; esac
        S_OPERATOR=$(_jesc "$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*Name[[:space:]]*=[[:space:]]*//p' | head -n 1 | tr -d '\r ')")
        # ★ 2026-12-15 修「顶部显示 CMCC」：connman 的 Name 是英文/缩写，映射成中文。
        #   同时用 IMSI 前5位兜底（新机移动卡 PLMN=46013 不在旧表里也要正确）。
        case "$S_OPERATOR" in
            *CMCC*|*"CHINA MOBILE"*|*"China Mobile"*) S_OPERATOR="中国移动" ;;
            *"CHINA UNICOM"*|*"China Unicom"*)        S_OPERATOR="中国联通" ;;
            *"CHINA TELECOM"*|*"China Telecom"*)      S_OPERATOR="中国电信" ;;
        esac
        if [ "$S_OPERATOR" != "中国移动" ] && [ "$S_OPERATOR" != "中国联通" ] && [ "$S_OPERATOR" != "中国电信" ]; then
            case "$_aimsi" in
                46000*|46002*|46004*|46007*|46008*|46013*|46014*) S_OPERATOR="中国移动" ;;
                46001*|46006*|46009*)   S_OPERATOR="中国联通" ;;
                46003*|46005*|46011*)   S_OPERATOR="中国电信" ;;
                46015*)                 S_OPERATOR="中国广电" ;;
            esac
        fi
    fi

    # ★ 2026-12-14 修「4G 顶部信号强度与实际不符」：
    #   本机 modem 的 AT+CSQ 会返回非法值（实测 57/60，合法范围 0~31），旧代码只排 99，
    #   照单全收后 -113+57*2=+1dBm —— 物理上不可能，顶部就显示这个荒谬值。
    #   真值走 AT+CESQ 的 LTE RSRP（第6字段，idx→-140+idx），与 dev.cgi _cesq_vals 同源。
    #   CSQ 严格限 0~31，且只作 CESQ 不可用时的兜底。
    _r=$(_at_node "$_atril" 'AT+CSQ')
    # ★ 2026-12-19 性能优化：原来用 grep|sed|cut|tr 四级管道解析一行就 fork 5~6 次，
    #   而 state_collect 每 5s 跑一次 → 单这一行就占 1+ fork/s。
    #   改用 shell 内建参数展开，**0 fork**。判据完全保留（仍只接受 0~31）。
    _t=${_r#*+CSQ:}; _t=${_t%%,*}; _c=${_t//[!0-9]/}
    case "$_c" in ''|99|[3-9][2-9]|[1-9][0-9][0-9]*) _c="" ;; esac   # 只留 0~31
    [ -n "$_c" ] && S_CSQ=$_c

    # CESQ 真 RSRP：+CESQ: rxlev,ber,rscp,ecno,rsrq,rsrp,nr_rsrq,nr_rsrp,nr_sinr
    # ★ 2026-12-15 修「顶部信号又显示不准」：
    #   旧代码只取第6字段(LTE RSRP, -140+idx)。但 5G SA 时 LTE 腿无值(255)，
    #   AT 偶发残留一个旧 LTE 值 → 顶部显示 -97(57%)，而真正在用的是 NR -79(100%)，
    #   与网络卡的 NrRsrp 对不上，用户看到「顶部信号偏弱/不准」。
    #   修法：优先取第7字段 NR RSRP（算法 -156+idx，与 dev.cgi _cesq_vals 同源），
    #   NR 无效(255/空)才退回第6字段 LTE RSRP，都没有再用 CSQ。
    _cr=$(_at_node "$_atril" 'AT+CESQ')
    # ★ 2026-12-19 性能优化：原来 grep|sed + awk算NF + cut|tr 三路 + 3 次 awk 算术
    #   共约 12 fork。全改内建（IFS 拆字段 + \$(( )) 算术），**0 fork**。
    #   优先级与阈值全保留：NR(idx7,≤97) > LTE(idx6,≤97) > CSQ。
    _cl=${_cr#*+CESQ:}; _cl=${_cl%OK}; _cl=${_cl//$'\r'/}
    _cf=''; _nf=0
    if [ -n "$_cl" ]; then
        _oifs=$IFS; IFS=,
        # 用 set -- 拆字段，不 fork。注意不能直接用 \$7拿到则说明字段数不足
        set -- $_cl
        _nf=$#
        _lte_i=''; _nr_i=''
        [ "$_nf" -ge 6 ] && { _t=$6; _lte_i=${_t//[!0-9]/}; }
        [ "$_nf" -ge 7 ] && { _t=$7; _nr_i=${_t//[!0-9]/}; }
        IFS=$_oifs
        unset _t
    fi
    _chosen=''
    if [ -n "$_nr_i" ] && [ "$_nr_i" -le 97 ] 2>/dev/null; then
        S_DBM=$(( -156 + _nr_i ))
        _chosen=NR
    elif [ -n "$_lte_i" ] && [ "$_lte_i" -le 97 ] 2>/dev/null; then
        S_DBM=$(( -140 + _lte_i ))
        _chosen=LTE
    elif [ -n "$_c" ]; then
        S_DBM=$(( -113 + _c * 2 ))
        _chosen=CSQ
    fi
    if [ -n "$S_DBM" ]; then
        # ★ 内建算术代替 awk（0 fork）。与前端 sigBarPct 同口径：-120→0%，-80→100%。
        _p=$(( (S_DBM + 120) * 100 / 40 ))
        [ "$_p" -lt 0 ] && _p=0
        [ "$_p" -gt 100 ] && _p=100
        S_SIG_PCT=$_p
    elif [ -n "$_c" ]; then
        if [ -z "$S_SIG_PCT" ]; then
            _p=$(( _c * 100 / 31 ))
            [ "$_p" -gt 100 ] && _p=100
            [ "$_p" -lt 0 ] && _p=0
            S_SIG_PCT=$_p
        fi
    fi

    # 注册状态与制式
    _r=$(_at_node "$_atril" 'AT+CGREG?')
    # ★ 2026-12-19 性能优化：4 次 cut|tr → 内建拆字段（**0 fork**）。
    _l=${_r#*+CGREG:}; _l=${_l%OK}; _l=${_l//$'\r'/}
    if [ -n "$_l" ]; then
        _oifs=$IFS; IFS=,
        set -- $_l
        IFS=$_oifs
        _f2=$2; S_REG=${_f2//[!0-9]/}
        S_LAC=$3; S_LAC=${S_LAC//\"/}
        S_CI=$4;  S_CI=${S_CI//\"/}
        _f5=$5; _ac=${_f5//[!0-9]/}
        [ -n "$_ac" ] && S_ACT=$(_act_name "$_ac")
        unset _f2 _f5
    fi

    # NR 是否真的在线。不能用上面的 act 判：NSA 下锚点是 LTE，act 报 13，
    # _act_name 映射成 LTE，可 5G 明明连着——指示灯因此把 5G 点成红灯（实测 bug）。
    # 本机实测三条证据：
    #   +C5GREG 一直 2,4（未注册）—— 不可用，别看它
    #   +CSCON  access=8 —— 稳定（连续 6 次采样都是），NSA 下有 NR 连接就是这个值
    #   act=11/12 —— 纯 5G（SA）时 CEREG 直接报 NR
    # 判据与 dev.cgi 的 _tech_key 保持一致。
    case "$S_ACT" in NR) S_NR=1 ;; esac
    if [ "$S_NR" = 0 ]; then
        _r=$(_at_node "$_atril" 'AT+CSCON?')
        _a=$(printf '%s' "$_r" | tr -d '\r' | sed -n 's/.*+CSCON:[[:space:]]*//p' | cut -d, -f3 | tr -dc '0-9\n')
        printf '%s\n' "$_a" | grep -qx 8 && S_NR=1
    fi
    # 未注册（无卡/无服务）时 act、CSCON 都是 modem 残值：实测无卡 CEREG 报 stat=8，
    # 但 act 仍是上次注册的 NR、CSCON 仍 access=8，于是 5G 灯被点成绿色（2026-09-23
    # 用户反馈"没插卡 5G 灯亮绿"）。只有真正注册（stat=1/5）才允许 NR 在线。
    case "$S_REG" in
        1|5) ;;
        *) S_NR=0 ;;
    esac

    # SIM 在位信号 S_SIM：已注册必有卡（不用查）；未注册时 dbus 查两个 RIL 的
    # SimManager Present，区分「无卡」和「有卡无服务」。无卡时 4G/5G 灯应全灭
    # （2026-09-23 用户反馈"没插卡 4G 红灯也亮"），有卡搜不到网才保留红灯告警。
    S_SIM=1
    case "$S_REG" in
        1|5) ;;
        *)
            _has=0
            for _r in /ril_0 /ril_1; do
                dbus-send --system --print-reply --dest=org.ofono "$_r" \
                    org.ofono.SimManager.GetProperties 2>/dev/null \
                    | grep -A1 '"Present"' | grep -q 'boolean true' && _has=1
            done
            [ "$_has" = 1 ] || S_SIM=0
            ;;
    esac
    # 无卡时把 act/reg/LAC/CI 等残值一并归零，state.json 与面板/云上报同源一致，
    # 不留任何"没插卡却显示 5G/已注册/有运营商"的口子（2026-09-23 用户要求全部修）。
    # ★ 2026-12-16 回归修复：原判据用 S_REG(=AT+CGREG电路域) 清信号，
    #   5G-SA 无电路域 CGREG 常回 stat=2/8 → 正常联网的 SA 被误判无服务，
    #   S_DBM 被清空 → 顶部信号 "--"（用户实测 1.5.36正常/1.5.38异常）。
    #   改用 S_CONN(ofono DataConnectionManager online=2/ready=1) 作主判据：
    #   有数据连接 或 NR真的在线 就保留信号；都没有才清残值。
    #   真无卡由下面 S_SIM=0 分支统一清理，这里不重复。
    if [ "$S_CONN" = 0 ] && [ "$S_NR" = 0 ]; then
        S_CSQ=""; S_DBM=""; S_SIG_PCT=""
    fi
    if [ "$S_SIM" = 0 ]; then
        S_ACT=""; S_REG=0; S_LAC=""; S_CI=""
        S_NR=0; S_DBM=""; S_SIG_PCT=""; S_OPERATOR=""; S_CONN=0
    fi

    # v1.10: 把注册态三元组写给 LED worker（ledw.sh 每 100ms 用内建 read 读它，
    # 零 fork）。worker 由此在「采集到变化的那一拍后 200ms 内」更新网络灯，
    # 不必等自己那 5s 的兜底节拍。格式 "REG:NR:SIM"。
    # ★ 尾换行必须带（2026-10-24 修坑）：POSIX read 对无尾换行文件会正常赋值
    # 但返回非 0，worker 侧 `read x < f || x=":"` 曾因此把正确值覆盖成 ":"
    # → 灯恒红闪。写侧带上 \n，双保险（ledw.sh 读取侧也已改为容错）。
    printf '%s:%s:%s\n' "$S_REG" "$S_NR" "$S_SIM" > /tmp/fyapp_led_sig 2>/dev/null
    # 唤醒 worker：fifo 写 1 字节 → read -t 立即返回，注册态变化 ~0ms 反映到灯
    # （不唤醒也只会晚最多 100ms 拍子；fifo 不存在时 ledw_wake 静默跳过）。
    ledw_wake 2>/dev/null
}

# 信号段 JSON（state_collect 组装用）。单独成函数是为了让 fast 采集能
# 「整块原样搬上一份」——见 state_collect 的说明。
_state_signal_json() {
    cat <<EOF
  "signal": {
    "operator": "$S_OPERATOR",
    "connected": $S_CONN,
    "state": "$S_STATE",
    "roaming": $S_ROAM,
    "csq": "$S_CSQ",
    "dbm": "$S_DBM",
    "percent": "$S_SIG_PCT",
    "reg": "$S_REG",
    "act": "$S_ACT",
    "nr_online": $S_NR,
    "lac": "$S_LAC",
    "ci": "$S_CI"
  },
EOF
}

state_power() {
    _b=/sys/class/power_supply/battery
    _c=/sys/class/power_supply/sgm4154x-charger
    S_CHARGING=0
    # ★ 2026-12-12: battery/capacity 与 charge_counter 实测冻结（充电30s电流790mA，
    #   counter 恒689850、capacity 恒19%），是不更新的死值。sc27xx-fgu 电量计的
    #   capacity 是活的（充电中 83→91%），且与实际电压自洽，优先用之。
    S_BATT=$(_tonum "$(cat /sys/class/power_supply/sc27xx-fgu/capacity 2>/dev/null)" -1)
    [ "$S_BATT" -ge 0 ] 2>/dev/null || S_BATT=$(_tonum "$(cat $_b/capacity 2>/dev/null)" 0)
    # 充电状态以充电 IC 为准：battery/status 实测不准——插着 USB 快充、充电 IC
    # 明确报 Charging 时，它仍报 "Not charging"。读不到 IC 才退回 battery/status。
    S_BATT_STATUS=$(_jesc "$(cat $_c/status 2>/dev/null)")
    [ -n "$S_BATT_STATUS" ] || S_BATT_STATUS=$(_jesc "$(cat $_b/status 2>/dev/null)")
    case "$S_BATT_STATUS" in
        Charging|Full) S_CHARGING=1 ;;
    esac
    S_VOLT=$(_tonum "$(cat $_b/voltage_now 2>/dev/null)" 0)
    S_CURR=$(_tonum "$(cat $_b/current_now 2>/dev/null)" 0)
    # ★ 2026-12-14: 充电判据与 led.sh/ledw.sh 统一 —— 【实际电流为准】。
    #   status 节点实测会矛盾/陈旧（插电真充时 battery/status 报 Not charging，
    #   拔电后 sc27xx 仍报 Charging）。电流 >100mA=充、<-100mA=放，是本平台权威判据。
    #   此前 LED 按电流、面板按 status，两侧会在状态翻转时短暂矛盾。
    _ac=${S_CURR#-}
    if [ "$S_CURR" -gt 100000 ] 2>/dev/null; then
        S_CHARGING=1
    elif [ "$S_CURR" -lt -100000 ] 2>/dev/null; then
        S_CHARGING=0
    fi
    # 符号约定不变：面板上充电时电流显示负号。
    if [ "$S_CHARGING" = 1 ]; then S_CURR=$((0 - _ac)); else S_CURR=$_ac; fi
    S_CHG_STATUS=$(_jesc "$(cat $_c/status 2>/dev/null)")
}

state_thermal() {
    # 毫摄氏度 -> 摄氏度
    S_T_SOC=$(awk -v t="$(_tonum "$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)" 0)" 'BEGIN{printf "%.1f", t/1000}')
    S_T_BATT=$(awk -v t="$(_tonum "$(cat /sys/class/thermal/thermal_zone10/temp 2>/dev/null)" 0)" 'BEGIN{printf "%.1f", t/1000}')
}

state_mem() {
    S_MEM_TOTAL=$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)
    S_MEM_AVAIL=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null)
    [ -n "$S_MEM_TOTAL" ] || S_MEM_TOTAL=0
    [ -n "$S_MEM_AVAIL" ] || S_MEM_AVAIL=0
}

state_net() {
    S_UP_IF=$(uplink_if)
    S_UP_IP=$(_jesc "$(ip -4 addr show "$S_UP_IF" 2>/dev/null | awk '/inet /{print $2; exit}')")
    S_TIF=$(tether_if)
    S_TNET=$(tether_cidr)
    S_FWD=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)
    [ -n "$S_FWD" ] || S_FWD=0

    S_FWD_OK=0
    iptables -C FORWARD -s "$S_TNET" -j ACCEPT 2>/dev/null && S_FWD_OK=1

    S_NAT_OK=0
    if [ -n "$S_UP_IF" ]; then
        iptables -t nat -C POSTROUTING -s "$S_TNET" -o "$S_UP_IF" -j MASQUERADE 2>/dev/null && S_NAT_OK=1
    fi

    S_UPTIME=$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null)
    [ -n "$S_UPTIME" ] || S_UPTIME=0

    # 达量断网状态（由 lib/net.sh 的 net_traffic_guard 维护）
    if [ -f /tmp/fyapp_ng_blocked ]; then S_NG=1; else S_NG=0; fi
}

state_hotspot() {
    # 热点配置全部以 fyapp.conf 为准（AP 已由本程序自管 hostapd）。
    # 旧 connman 的 Tethering.* 只在 fyapp.conf 缺项时由 getter 内部兜底，
    # 这里不再直接读 /var/lib/connman/settings。
    S_HS_SSID=$(_jesc "$(hotspot_ssid)")
    S_HS_PWD=$(_jesc "$(hotspot_pass)")
    S_HS_MODE=$(_jesc "$(hotspot_mode)")
    S_HS_PROTO=$(_jesc "$(hotspot_proto)")
    S_HS_MAX=$(hotspot_max | tr -dc '0-9')
    [ -n "$S_HS_MAX" ] || S_HS_MAX=0
    S_HS_CH=$(hotspot_channel | tr -dc '0-9')
    [ -n "$S_HS_CH" ] || S_HS_CH=0
    S_HS_BW=$(hotspot_bandwidth | tr -dc '0-9')
    [ -n "$S_HS_BW" ] || S_HS_BW=0
    # 自动开启沿用本程序的语义（fyapp.conf），不是 connman 那个 AutostartSoftAP
    if [ "$(conf_get hotspot_autostart)" = "0" ]; then
        S_HS_AUTOSTART=false
    else
        S_HS_AUTOSTART=true
    fi

    # WiFi 代际（4/5/6/6e，0=未知）：不同批次模组的 AP 逻辑不同，面板按它分支展示，
    # hs_gen_conf 也按它决定要不要输出 HE(802.11ax) 参数。
    S_HS_GEN=0
    if command -v hs_wifi_gen >/dev/null 2>&1; then
        _hg=$(hs_wifi_gen 2>/dev/null)
        case "$_hg" in 4|5|6|6e) S_HS_GEN=$_hg ;; *) S_HS_GEN=0 ;; esac
    fi

    # 桥与 wlan0 是否处于 UP（注意：wlan0 UP 不代表热点开着，要看它是否在 tether 桥里）
    S_HS_UP=0
    if ip link show "$(tether_if)" 2>/dev/null | grep -q 'state UP'; then
        S_HS_UP=1
    fi
    S_HS_WIFI=0
    if ip link show wlan0 2>/dev/null | grep -q 'state UP\|state DORMANT'; then
        S_HS_WIFI=1
    fi
    S_HS_AP=0
    if ls /sys/class/net/"$(tether_if)"/brif/ 2>/dev/null | grep -qx wlan0; then
        S_HS_AP=1
    fi
}

# 今日 / 当月流量。
# vnstat 的库是 5 分钟粒度（vnstatd 每 5 分钟才落一行），面板却每 10 秒刷一次，
# 于是「今日流量」最多滞后 5 分钟，看着像没在工作。
# 改法：vnstat 只当**锚点**（每跨天 / 每次重启锚一次），实时数值走 /proc/net/dev 的
# 上行接口计数器 —— 10 秒粒度，且计数器被重启清零、或上行接口换名时会自动重锚。
TRAFFIC_ANCHOR=/tmp/.fyapp_traffic_anchor

state_traffic() {
    S_RX_TODAY=0; S_TX_TODAY=0; S_RX_MONTH=0; S_TX_MONTH=0

    # ★★ 2026-12-18 修「流量统计不准 / 数值乱跳」（用户报障）：
    #   实测新机 **web 根是 /srv/www**（老机才是 /webui），而且**根本没有 vnstat**。
    #   旧代码写死 `/webui/traffic.ini` 与 `/webui/vnstat`，在新机双双落空，于是：
    #     · 流量上限（liuliang）永远读到空 → 限速/断网功能形同虚设
    #     · vnstat 当日/当月值恒 0 → `S_RX_MONTH` 退化等于 `S_RX_TODAY`（月=日）
    #     · 每次重锚时 `_brx = _lrx - 0 = 当前值` → 今日流量瞬间归零，
    #       而重锚触发条件（跨天/接口变化/计数器回退）在切档时频繁命中，
    #       于是面板数字一会儿大一会儿小，看起来"统计有问题"。
    #   修法：① 路径自适应（两个根都找）；② 无 vnstat 时用**日界锚点**——
    #     把「今天 0 点时的计数器值」持久化到 /mnt/data（重启不丢），
    #     这样即使没有 vnstat，"今日" 也是真正从 0 点开始算，且不会因重锚清零。
    # ★★ 2026-12-18 关键：web 根判定不能只看目录存在！
    #   实测老机 **/srv/www 也存在**（是旧的残目录），但真正的面板根是 /webui
    #   （vnstat 在 /webui/vnstat、traffic.ini 在 /webui/traffic.ini）。
    #   我上一版按 `/srv/www /webui` 顺序试目录 → 老机误选 /srv/www →
    #   vnstat 找不到、traffic.ini 读不到 → 月流量退化成等于今日、限额丢成 0。
    #   正确判据：**哪个根下真的有 vnstat 就用哪个**；都没有再按 traffic.ini 判断；
    #   实在都没有才用目录顺序兜底（新机两个文件都没有，只能兜底）。
    _webroot=""
    for _wr in /webui /srv/www /www; do
        [ -x "$_wr/vnstat" ] && { _webroot=$_wr; break; }
    done
    if [ -z "$_webroot" ]; then
        for _wr in /webui /srv/www /www; do
            [ -f "$_wr/traffic.ini" ] && { _webroot=$_wr; break; }
        done
    fi
    if [ -z "$_webroot" ]; then
        for _wr in /srv/www /webui /www; do
            [ -d "$_wr" ] && { _webroot=$_wr; break; }
        done
    fi

    S_TRAFFIC_LIMIT=""
    if [ -n "$_webroot" ] && [ -f "$_webroot/traffic.ini" ]; then
        S_TRAFFIC_LIMIT=$(sed -n 's/^liuliang=\(.*\)/\1/p' "$_webroot/traffic.ini" 2>/dev/null | tail -n 1 | tr -dc '0-9.')
    fi
    [ -n "$S_TRAFFIC_LIMIT" ] || S_TRAFFIC_LIMIT=$(sed -n 's/^liuliang=\(.*\)/\1/p' /mnt/data/traffic.ini 2>/dev/null | tail -n 1 | tr -dc '0-9.')
    [ -n "$S_TRAFFIC_LIMIT" ] || S_TRAFFIC_LIMIT=0

    _uif=$(uplink_if)
    [ -n "$_uif" ] || return 0

    # vnstat 的当日 / 当月累计（取不到就按 0，下面的"日界锚点"会兜住）
    _vd_rx=0; _vd_tx=0; _vm_rx=0; _vm_tx=0
    _vs_bin=""
    [ -n "$_webroot" ] && [ -x "$_webroot/vnstat" ] && _vs_bin="$_webroot/vnstat"
    if [ -n "$_vs_bin" ]; then
        _raw=$("$_vs_bin" -i "$_uif" 2>/dev/null)
        if [ -n "$_raw" ]; then
            _p=$(printf '%s\n' "$_raw" | _vnstat_pair '^today$')
            [ -n "$_p" ] && { _vd_rx=$(printf '%s' "$_p" | cut -d' ' -f1); _vd_tx=$(printf '%s' "$_p" | cut -d' ' -f2); }
            _vm=$(printf '%s\n' "$_raw" | _vnstat_pair "^$(date +%Y-%m)\$")
            [ -n "$_vm" ] && { _vm_rx=$(printf '%s' "$_vm" | cut -d' ' -f1); _vm_tx=$(printf '%s' "$_vm" | cut -d' ' -f2); }
        fi
    fi
    case "$_vd_rx" in ''|*[!0-9]*) _vd_rx=0 ;; esac
    case "$_vd_tx" in ''|*[!0-9]*) _vd_tx=0 ;; esac
    case "$_vm_rx" in ''|*[!0-9]*) _vm_rx=0 ;; esac
    case "$_vm_tx" in ''|*[!0-9]*) _vm_tx=0 ;; esac

    # 实时计数器：上行接口在 /proc/net/dev 里的第 2 列(rx) / 第 10 列(tx)
    _lrx=0; _ltx=0
    set -- $(awk -v I="$_uif" '{ n = $1; sub(/:$/, "", n); if (n == I) { print $2, $10; exit } }' /proc/net/dev 2>/dev/null)
    _lrx=${1:-0}; _ltx=${2:-0}
    case "$_lrx" in ''|*[!0-9]*) _lrx=0 ;; esac
    case "$_ltx" in ''|*[!0-9]*) _ltx=0 ;; esac

    # 基准 = 当天 0 点时的计数器值（= 当前 - vnstat 当日值）。
    # 跨天 / 换上行接口 / 计数器被重启清零，都要重锚一次。
    # ★★ 2026-12-18 修「今日流量乱跳 / 无故清零」：
    #   锚点原来只存 /tmp（重启即丢），且无 vnstat 时 `_brx=_lrx-0=当前值`，
    #   于是每次重锚都把已累计的流量抹掉。切档/重建 PDP 时 uplink_if 会短暂为空
    #   或换接口 → 频繁重锚 → 面板数字忽大忽小。
    #   修法：① 锚点同时落 /mnt/data（持久，重启不丢）；
    #     ② 重锚时**不回退到 0**，而是保留已有锚点（除非确实跨天/计数器回退）；
    #     ③ 无 vnstat 时，今日=当前-锚点，锚点只在"跨天"或"计数器变小"时重置。
    _tday=$(date +%Y-%m-%d)
    _bday=""; _bif=""; _brx=""; _btx=""
    for _af in "$TRAFFIC_ANCHOR" /mnt/data/traffic_anchor; do
        [ -s "$_af" ] || continue
        set -- $(cat "$_af" 2>/dev/null)
        _bday=${1:-}; _bif=${2:-}; _brx=${3:-}; _btx=${4:-}
        [ -n "$_bday" ] && break
    done
    _re=0
    # 跨天才重锚（接口变化**不再**触发重锚：切档时 uplink 会短暂变化，
    # 那时若重锚就会把当天已走的流量清零，这正是数字乱跳的主因）
    [ "$_bday" = "$_tday" ] || _re=1
    case "$_brx" in ''|*[!0-9-]*) _re=1 ;; esac
    case "$_btx" in ''|*[!0-9-]*) _re=1 ;; esac
    # 计数器回退（重启/清计数器）才重锚
    if [ "$_re" = 0 ] && [ "$_lrx" -lt "${_brx:-0}" ]; then _re=1; fi
    if [ "$_re" = 0 ] && [ "$_ltx" -lt "${_btx:-0}" ]; then _re=1; fi
    if [ "$_re" = 1 ]; then
        _brx=$((_lrx - _vd_rx))
        _btx=$((_ltx - _vd_tx))
        [ "$_brx" -ge 0 ] 2>/dev/null || _brx=0
        [ "$_btx" -ge 0 ] 2>/dev/null || _btx=0
        # ★★ 2026-12-22 18:20 修流量锚点为 0：
        #   实测 traffic_anchor = "2026-12-22 sipa_eth0 0 0"、
        #   traffic_manchor = "2026-12 0 0" → rx_today=rx_month=开机至今全部，
        #   且限速/断网判据全失效。根因：跨天/计数回退触发重锚时 _lrx 可能是 0
        #   （接口刚起/awk 未就绪），把 0 写进锚点后 _re=0 永不再更新。
        #   修法：计数无效(<=0)时**不写锚点**，下次再试。
        if [ "${_lrx:-0}" -gt 0 ] 2>/dev/null || [ "${_ltx:-0}" -gt 0 ] 2>/dev/null; then
            printf '%s %s %s %s\n' "$_tday" "$_uif" "$_brx" "$_btx" > "$TRAFFIC_ANCHOR" 2>/dev/null
            printf '%s %s %s %s\n' "$_tday" "$_uif" "$_brx" "$_btx" > /mnt/data/traffic_anchor 2>/dev/null
        fi
    fi

    S_RX_TODAY=$((_lrx - _brx))
    S_TX_TODAY=$((_ltx - _btx))
    [ "$S_RX_TODAY" -ge 0 ] || S_RX_TODAY=0
    [ "$S_TX_TODAY" -ge 0 ] || S_TX_TODAY=0

    # 当月流量。
    # 有 vnstat：= vnstat 月值 + (实时今日 - vnstat 今日)，把不足 5 分钟的增量补上。
    # ★ 无 vnstat（本机实际情况）：用**月界锚点**独立累计，不能用"月=日"糊弄
    #   —— 那会让用户以为当月只用了今天的量。月锚点同样持久化到 /mnt/data。
    if [ -n "$_vs_bin" ] && [ "$_vm_rx" -gt 0 ]; then
        S_RX_MONTH=$((_vm_rx + S_RX_TODAY - _vd_rx))
        S_TX_MONTH=$((_vm_tx + S_TX_TODAY - _vd_tx))
    else
        _tm=$(date +%Y-%m)
        _mday=""; _mrx=""; _mtx=""
        for _mf in /tmp/.fyapp_traffic_manchor /mnt/data/traffic_manchor; do
            [ -s "$_mf" ] || continue
            set -- $(cat "$_mf" 2>/dev/null)
            _mday=${1:-}; _mrx=${2:-}; _mtx=${3:-}
            [ -n "$_mday" ] && break
        done
        _mre=0
        [ "$_mday" = "$_tm" ] || _mre=1
        case "$_mrx" in ''|*[!0-9]*) _mre=1 ;; esac
        case "$_mtx" in ''|*[!0-9]*) _mre=1 ;; esac
        if [ "$_mre" = 0 ] && [ "$_lrx" -lt "$_mrx" ]; then _mre=1; fi
        if [ "$_mre" = 0 ] && [ "$_ltx" -lt "$_mtx" ]; then _mre=1; fi
        if [ "$_mre" = 1 ]; then
            # 新月锚点 = 今日基准（跨天时今日基准就是今天 0 点，可近似月初）
            _mrx=$_brx; _mtx=$_btx
            # 2026-12-22 18:20：同「日锚点」保护——计数无效时不写 0，避免
            # 月锚点也被钉成 0 → rx_month 恒等于开机至今全部流量。
            if [ "${_lrx:-0}" -gt 0 ] 2>/dev/null || [ "${_ltx:-0}" -gt 0 ] 2>/dev/null; then
                printf '%s %s %s\n' "$_tm" "$_mrx" "$_mtx" > /tmp/.fyapp_traffic_manchor 2>/dev/null
                printf '%s %s %s\n' "$_tm" "$_mrx" "$_mtx" > /mnt/data/traffic_manchor 2>/dev/null
            fi
        fi
        S_RX_MONTH=$((_lrx - _mrx))
        S_TX_MONTH=$((_ltx - _mtx))
    fi
    [ "$S_RX_MONTH" -ge 0 ] || S_RX_MONTH=0
    [ "$S_TX_MONTH" -ge 0 ] || S_TX_MONTH=0
}

# 从 vnstat 表格里取 行首匹配 pat 的那行的 rx/tx，换算为字节
_vnstat_pair() {
    # ★ 2026-12-18：同时支持「管道传入」与「用全局 $_raw」两种调用方式
    #   （新机无 vnstat 时这段不会执行，但保持两种都通，避免以后再踩 call-by-name 坑）
    if [ -t 0 ]; then
        printf '%s' "$_raw" | awk -v pat="$1" '
        { gsub(/\|/, "") }
        $1 ~ pat {
            v1 = $2 + 0; u1 = $3; v2 = $4 + 0; u2 = $5;
            m1 = 1; m2 = 1;
            if (u1 == "KiB") m1 = 1024; else if (u1 == "MiB") m1 = 1048576;
            else if (u1 == "GiB") m1 = 1073741824; else if (u1 == "TiB") m1 = 1099511627776;
            if (u2 == "KiB") m2 = 1024; else if (u2 == "MiB") m2 = 1048576;
            else if (u2 == "GiB") m2 = 1073741824; else if (u2 == "TiB") m2 = 1099511627776;
            printf "%.0f %.0f\n", v1 * m1, v2 * m2;
            exit
        }'
    else
        awk -v pat="$1" '
        { gsub(/\|/, "") }
        $1 ~ pat {
            v1 = $2 + 0; u1 = $3; v2 = $4 + 0; u2 = $5;
            m1 = 1; m2 = 1;
            if (u1 == "KiB") m1 = 1024; else if (u1 == "MiB") m1 = 1048576;
            else if (u1 == "GiB") m1 = 1073741824; else if (u1 == "TiB") m1 = 1099511627776;
            if (u2 == "KiB") m2 = 1024; else if (u2 == "MiB") m2 = 1048576;
            else if (u2 == "GiB") m2 = 1073741824; else if (u2 == "TiB") m2 = 1099511627776;
            printf "%.0f %.0f\n", v1 * m1, v2 * m2;
            exit
        }'
    fi
}

state_clients() {
    S_CLIENTS=""
    S_CLI_COUNT=0
    # 客户端汇总（无线站点 + USB/有线）由 lib/clients.sh 负责，这里只做兜底
    if command -v clients_collect >/dev/null 2>&1; then
        clients_collect
        return 0
    fi

    _tmpl=/tmp/.fyapp_cli.$$
    : > "$_tmpl"
    awk 'NR > 1 && $4 != "00:00:00:00:00:00" {print $1, $4}' /proc/net/arp 2>/dev/null >> "$_tmpl"

    _cli=""
    while read -r _ip _mac; do
        case "$_ip" in
            *:*|"") continue ;;
        esac
        _cli="$_cli{\"ip\":\"$(_jesc "$_ip")\",\"mac\":\"$(_jesc "$_mac")\",\"wifi\":0,\"rx\":0,\"tx\":0,\"blocked\":0},"
        S_CLI_COUNT=$((S_CLI_COUNT + 1))
    done < "$_tmpl"
    rm -f "$_tmpl"
    S_CLIENTS=${_cli%,}
}

# 黑白名单与 ACL 模式（由 lib/clients.sh 提供）
state_acl() {
    S_ACL_MODE=$(_jesc "$(command -v clients_acl_mode >/dev/null 2>&1 && clients_acl_mode || echo blacklist)")
    S_BLOCKED=""
    S_ALLOWED=""
    if command -v clients_blocked_macs >/dev/null 2>&1; then
        for _m in $(clients_blocked_macs); do
            S_BLOCKED="$S_BLOCKED\"$(_jesc "$_m")\","
        done
        for _m in $(clients_allowed_macs); do
            S_ALLOWED="$S_ALLOWED\"$(_jesc "$_m")\","
        done
    fi
    S_BLOCKED=${S_BLOCKED%,}
    S_ALLOWED=${S_ALLOWED%,}
}

state_led() {
    S_LED=""
    for _n in lte_green lte_red nr_green nr_red wifi_green wifi_red vbat_green vbat_red; do
        _b=$(cat "/sys/class/leds/$_n/brightness" 2>/dev/null)
        [ -n "$_b" ] && S_LED="$S_LED\"$_n\":$_b,"
    done
    S_LED=${S_LED%,}
}

state_self() {
    S_PID=$(cat "$FYAPP_PID" 2>/dev/null)
    # 【新机彻底替换适配】老机 fyapp 守护不再运行，实际守护是 sz50d.sh，
    # 它把 PID 写在 /tmp/sz50d.lock。fyapp.pid 缺失/失效时回退到这里，
    # 否则面板 state.pid=0 → 顶部显示「守护进程未运行」(假象)。
    case "$S_PID" in ''|*[!0-9]*) S_PID=0 ;; esac
    if [ "${S_PID:-0}" -le 0 ] || ! kill -0 "$S_PID" 2>/dev/null; then
        _dpp=$(cat /tmp/sz50d.lock 2>/dev/null)
        case "$_dpp" in ''|*[!0-9]*) _dpp=0 ;; esac
        if [ "$_dpp" -gt 0 ] && kill -0 "$_dpp" 2>/dev/null; then
            S_PID=$_dpp
        else
            # ★ 2026-12-14: pidfile 与新机 lock 都失效时，最后用 /proc 结构扫描兜底。
            #   手动 setsid 拉起守护（维护/看护场景）不会写 pidfile，旧逻辑直接 S_PID=0
            #   → 面板顶部误报「守护进程未运行」，实际守护好好在跑。
            #   _daemon_pid() 在 common.sh，校验"解释器+脚本路径+__daemon"参数结构，
            #   不会把自己（adb shell 里的 grep）误判成守护。
            _dpp=$(_daemon_pid 2>/dev/null)
            case "$_dpp" in ''|*[!0-9]*) S_PID=0 ;; *) S_PID=$_dpp ;; esac
        fi
    fi
}

# ---------------- 设备标识 ----------------
# 云控是多设备共用一台服务器，必须靠自己区分身份。
# 主键用 SoC 硬件序列号（UDX710 efuse，刷机改串都不会变），IMEI 只用于面板上辨认。
# 缓存写在 $FYAPP_HOME/device_id，仅当值变化才落盘，避免频繁写 flash。
DEVICE_ID_FILE=$FYAPP_HOME/device_id
DEVICE_IMEI_TS=/tmp/fyapp_imei_ts

state_ident() {
    DEV_ID=""
    DEV_IMEI=""
    _old_id=""
    _old_imei=""

    if [ -f "$DEVICE_ID_FILE" ]; then
        _r=$(tr -d '\r' < "$DEVICE_ID_FILE" 2>/dev/null)
        _old_id=$(printf '%s\n' "$_r" | sed -n 's/^id=//p' | head -n 1)
        _old_imei=$(printf '%s\n' "$_r" | sed -n 's/^imei=//p' | head -n 1)
    fi
    DEV_ID=$_old_id
    DEV_IMEI=$_old_imei

    [ -n "$DEV_ID" ] || DEV_ID=$(sed -n 's/^Serial[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null \
                                 | head -n 1 | tr -dc '0-9A-Za-z')
    # 2026-10-25: 部分批次 SoC 的 eFuse 没烧序列号，/proc/cpuinfo 里是
    # "0000000000000000" —— 它**非空**会被直接采纳，导致后面两个兜底永不生效，
    # 结果是这类机器共用一个全零 device_id（云端按 X-Device-Id 认设备时全撞车）。
    # 判据：去掉所有 '0' 后为空 = 纯零 = 没有唯一性，丢弃改用 wlan0 MAC。
    case "$DEV_ID" in
        '') ;;
        *)  [ -n "$(printf '%s' "$DEV_ID" | tr -d '0')" ] || DEV_ID="" ;;
    esac
    [ -n "$DEV_ID" ] || DEV_ID=$(cat /sys/class/net/wlan0/address 2>/dev/null | tr -d ':\r')
    [ -n "$DEV_ID" ] || DEV_ID=$(hostname 2>/dev/null)

    # IMEI 每 5 分钟重取一次，改串后能自动跟上；时间戳放 /tmp，不磨损 flash
    _now=$(date +%s)
    [ -n "$_now" ] || _now=0
    _last=$(tr -dc '0-9' < "$DEVICE_IMEI_TS" 2>/dev/null)
    [ -n "$_last" ] || _last=0
    if [ $((_now - _last)) -ge 300 ]; then
        _n=$(_atcmd 'AT+CGSN' 2>/dev/null | tr -dc '0-9\n' \
             | sed -n 's/^\([0-9][0-9][0-9][0-9][0-9][0-9]*\)$/\1/p' | head -n 1)
        [ -n "$_n" ] && DEV_IMEI=$_n
        printf '%s' "$_now" > "$DEVICE_IMEI_TS" 2>/dev/null
    fi

    if [ -n "$DEV_ID" ] && { [ "$DEV_ID" != "$_old_id" ] || [ "$DEV_IMEI" != "$_old_imei" ]; }; then
        printf 'id=%s\nimei=%s\n' "$DEV_ID" "$DEV_IMEI" > "$DEVICE_ID_FILE" 2>/dev/null
    fi
    return 0
}

# ---------------- 汇总 ----------------

# state_collect [fast]
#   不带参数 = 全量：信号段重新走 AT 采集（10s 一拍）。
#   带 "fast" = 只刷 sysfs 段（热点 / 接入设备 / 流量 / 电量 / 灯…），信号段
#   从上一份快照原样搬过来（5s 一拍）。
#
# 为什么要有 fast 模式（2026-10-24 用户反馈「关掉 WiFi 后 web 很久才更新」）：
#   原来整份快照只有 10s 一拍，而单次 state_collect 实测 1.58s（其中信号段 AT
#   占 0.65s），叠加主循环其它模块后实测快照 12~13s 才落一次；面板 5s 轮询拿到的
#   是十几秒前的数据，点完 WiFi 开关要等十几秒才变、还会先「跳回去」一下。
#   而用户点一下就盯着看的字段（ap_up / clients）全在 sysfs 段，与 AT 无关。
#   把信号段（AT）留在 10s，其余提到 5s —— 既让面板跟手，又不违反单 AT 槽铁律
#   （AT 频率翻倍会显著抬高 InProgress 死锁概率）。

# ★ 2026-12-16：fast 拍轻量刷新「联网态」三字段（connected/state/percent）。
#   背景：state_collect fast 每5s把整个signal段从旧快照原样搬来，联网态
#   实际10s才更新一次 → 顶部"联网状态/信号格"显示历史数据（用户反馈）。
#   这里只重查 connman State（dbus，不碰AT，不违反单AT槽），替换搬来的旧值；
#   dbm/csq 等 AT 信号值仍保持10s节拍不变。
_conn_fast() {
    [ -n "$1" ] || return 0
    _cfile="$1"
    _aril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n1)
    [ -n "$_aril" ] || return 0
    _aimsi=$(dbus-send --system --print-reply --dest=org.ofono "$_aril" \
        org.ofono.SimManager.GetProperties 2>/dev/null \
        | grep -A1 '"SubscriberIdentity"' | sed -n 's/.*"\([0-9]\{5,\}\)".*/\1/p' | head -n1)
    [ -n "$_aimsi" ] || return 0
    _svc=$(connmanctl services 2>&1 | grep 'cellular_' | grep "$_aimsi" | head -n1)
    [ -n "$_svc" ] || return 0
    _full=$(printf '%s' "$_svc" | awk '{print $NF}')
    _det=$(connmanctl services "$_full" 2>&1)
    _st=$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*State[[:space:]]*=[[:space:]]*//p' | head -n1 | tr -d '\r ')
    _pct=$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*Strength[[:space:]]*=[[:space:]]*//p' | head -n1 | tr -dc '0-9')
    # ★2026-12-17 实时性重构：connman State 不可靠（PDP 重建后常卡在 ready，
    #   但数据其实通；或反过来 State=online 但数据断）。改以【数据面 ping 为准】：
    #   有蜂窝IP + ping通 → connected=2；连续2次失败(6s) → connected=0。
    #   connman State 只作兜底（无IP/无服务时）。
    _wanip=$(ip addr 2>/dev/null | grep -oE 'inet (10|11)\.[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | awk '{print $2}')
    if [ -n "$_wanip" ]; then
        _pnow=$(date +%s 2>/dev/null)
        # 2026-12-22 节流用 mkdir 原子锁：原来读文件-判断-写文件有竞态，
        # 多个 CGI 并发时会同时通过 -ge 3 判断，实测 1.4 次/秒（设计 0.33）。
        # mkdir 原子，只有一个进程能抢到，杜绝节流穿透。
        _got_lock=0
        mkdir /tmp/.fy_wan_probe.lock 2>/dev/null && _got_lock=1
        if [ "$_got_lock" = "1" ]; then
            _probe_ts=$(cat /tmp/.fy_wan_probe_ts 2>/dev/null)
            case "$_probe_ts" in ''|*[!0-9]*) _probe_ts=0 ;; esac
            rmdir /tmp/.fy_wan_probe.lock 2>/dev/null
            if [ $((_pnow - _probe_ts)) -ge 3 ] 2>/dev/null; then
                echo "$_pnow" > /tmp/.fy_wan_probe_ts 2>/dev/null
                _do_probe=1
            else
                _do_probe=0
            fi
        else
            _do_probe=0
        fi
        if [ "$_do_probe" = "1" ]; then
            # 2026-12-22 15:00 回滚 TCP 探测（v1.5.136 引入退化）:
            # TCP 每次建连接 -> TIME_WAIT 堆积(9->30) -> 移动网络判异常流量限速。
            # 实测 ping -W2 20/20 成功、curl 20/20 失败，该网络对 ICMP 正常、
            # 对 TCP 短连接不友好。原「ICMP 被运营商丢弃」结论不普遍成立。
            # 恢复 ping（-W 2 避免 CPU 争抢假失败），节流已加原子锁。
            if ping -I "$_wanip" -c 1 -W 2 223.5.5.5 >/dev/null 2>&1 \
               || ping -I "$_wanip" -c 1 -W 2 223.6.6.6 >/dev/null 2>&1; then
                _ok=1
            else
                _ok=0
            fi
            if [ "$_ok" = 1 ]; then
                echo 0 > /tmp/.fy_wan_probe_fail 2>/dev/null
                rm -f /tmp/.fy_wan_dead 2>/dev/null
                _conn=2; _st=online
            else
                _f=$(cat /tmp/.fy_wan_probe_fail 2>/dev/null)
                case "$_f" in ''|*[!0-9]*) _f=0 ;; esac
                _f=$((_f + 1))
                echo "$_f" > /tmp/.fy_wan_probe_fail 2>/dev/null
                # ★ 2026-12-22：阈值 2 → 3。原来看 2 次失败（≈6s）就判死，
                #   而探测节流是 3s/次，2 次只覆盖 6 秒——一次基站切换/ARQ 重传
                #   抖动就够把面板打成"未联网"。放宽到 3 次（≈9s）留够容错，
                #   真断网时 9 秒内照样报出来，不影响准确性。
                if [ "$_f" -ge 3 ]; then
                    _conn=0; _st="no-internet"
                    date +%s > /tmp/.fy_wan_dead 2>/dev/null
                else
                    _conn=1
                fi
            fi
        else
            _f=$(cat /tmp/.fy_wan_probe_fail 2>/dev/null)
            case "$_f" in ''|*[!0-9]*) _f=0 ;; esac
            if [ "$_f" -ge 3 ]; then _conn=0; _st="no-internet"
            elif [ "$_f" -ge 1 ]; then _conn=1
            else _conn=2; _st=online; fi
        fi
    else
        # 无蜂窝IP：以 connman State 兜底
        case "$_st" in
            online)                          _conn=2 ;;
            ready|association|configuration) _conn=1 ;;
            *)                               _conn=0 ;;
        esac
        echo 0 > /tmp/.fy_wan_probe_fail 2>/dev/null
    fi
    [ -n "$_st" ] || return 0
    # ★单一数据源：把判定结果写共享文件，供完整采集拍(state_signal)直接读取，
    #   消除 fast 拍与完整拍各判各的导致 connected 在 2/1/0 之间跳。
    printf '%s' "$_conn" > /tmp/.fy_wan_conn 2>/dev/null
    # 改 JSON 文本本身（写入前），不是改旧文件——否则随后整份覆盖会丢掉
    _json="$1"
    _json=$(printf '%s' "$_json" | sed "s/\"connected\": [0-9]*/\"connected\": $_conn/")
    _json=$(printf '%s' "$_json" | sed "s/\"state\": \"[^\"]*\"/\"state\": \"$_st\"/")
    [ -n "$_pct" ] && _json=$(printf '%s' "$_json" | sed "s/\"percent\": \"[^\"]*\"/\"percent\": \"$_pct\"/")
    printf '%s' "$_json"
}

state_collect() {
    S_TS=$(date +%s)
    [ -n "$S_TS" ] || S_TS=0

    # 信号段：fast 时从旧快照里整块搬过来（正则只截 "signal" 那一段，
    # 不会碰到别的块）。取不到（首轮 / 文件坏了 / 结构变了）就老老实实走 AT。
    _sig_json=""
    if [ "$1" = "fast" ] && [ -f "$STATE_JSON" ]; then
        _sig_json=$(sed -n '/^  "signal": {/,/^  },$/p' "$STATE_JSON" 2>/dev/null)
    fi
    if [ -z "$_sig_json" ]; then
        state_signal
        _sig_json=$(_state_signal_json)
        # ★★ 2026-12-20 修「联网状态显示错误」：
        #   state_signal 里的 connected 读 /tmp/.fy_wan_conn，而那个文件**只由
        #   _conn_fast 的 ping 探测写入**。新机 sz50d 架构只调 state_collect（全量），
        #   **从不调 fast 拍** → _conn_fast 永不执行 → /tmp/.fy_wan_conn 卡在陈旧值
        #   （实测 fail=2 残留导致 connected=0，而实际 ping 通、路由正常）。
        #   ★ 全量路径也跑一次 _conn_fast 刷新联网态（有 3s 限速，10s 全量拍真 ping）。
        #   老机 fyapp 主循环 fast/全量交替，这里重复调也只会被 3s 限速跳过，无副作用。
        _fresh=$(_conn_fast "$_sig_json")
        [ -n "$_fresh" ] && _sig_json="$_fresh"
    else
        # fast 拍：联网态从 connman 实时重查，避免顶部显示10s前的历史状态
        _fresh=$(_conn_fast "$_sig_json")
        [ -n "$_fresh" ] && _sig_json="$_fresh"
    fi

    state_power
    state_thermal
    state_mem
    state_net
    state_hotspot
    state_traffic
    state_clients
    state_acl
    state_led
    state_self
    state_ident

    _tmp="$STATE_JSON.tmp"
    cat > "$_tmp" <<EOF
{
  "ts": $S_TS,
  "host": "$(_jesc "$(hostname 2>/dev/null)")",
  "device_id": "$(_jesc "$DEV_ID")",
  "imei": "$(_jesc "$DEV_IMEI")",
  "pid": $S_PID,
  "uptime": $S_UPTIME,
$_sig_json
  "power": {
    "capacity": $S_BATT,
    "status": "$S_BATT_STATUS",
    "charging": $S_CHARGING,
    "voltage_mv": $((S_VOLT / 1000)),
    "current_ma": $((S_CURR / 1000))
  },
  "thermal": {
    "soc_c": $S_T_SOC,
    "battery_c": $S_T_BATT
  },
  "mem": {
    "total_kb": $S_MEM_TOTAL,
    "avail_kb": $S_MEM_AVAIL
  },
  "net": {
    "uplink_if": "$(_jesc "$S_UP_IF")",
    "uplink_ip": "$S_UP_IP",
    "tether_if": "$(_jesc "$S_TIF")",
    "tether_net": "$(_jesc "$S_TNET")",
    "ip_forward": $S_FWD,
    "forward_ok": $S_FWD_OK,
    "nat_ok": $S_NAT_OK,
    "ng_blocked": $S_NG
  },
  "hotspot": {
    "wifi_gen": "$S_HS_GEN",
    "ssid": "$S_HS_SSID",
    "passphrase": "$S_HS_PWD",
    "mode": "$S_HS_MODE",
    "protocol": "$S_HS_PROTO",
    "channel": $S_HS_CH,
    "bandwidth": $S_HS_BW,
    "max_stations": $S_HS_MAX,
    "autostart": "$S_HS_AUTOSTART",
    "bridge_up": $S_HS_UP,
    "ap_up": $S_HS_AP,
    "wifi_up": $S_HS_WIFI
  },
  "traffic": {
    "rx_today": $S_RX_TODAY,
    "tx_today": $S_TX_TODAY,
    "rx_month": $S_RX_MONTH,
    "tx_month": $S_TX_MONTH,
    "limit_gb": $S_TRAFFIC_LIMIT
  },
  "clients": [ $S_CLIENTS ],
  "client_count": $S_CLI_COUNT,
  "acl_mode": "$S_ACL_MODE",
  "blocked": [ $S_BLOCKED ],
  "allowed": [ $S_ALLOWED ],
  "leds": { $S_LED }
}
EOF

    mv -f "$_tmp" "$STATE_JSON" 2>/dev/null || cp -f "$_tmp" "$STATE_JSON" 2>/dev/null
    rm -f "$_tmp"

    # S_DBM 在 CSQ 不可用(未插卡/未注册/LTE 返回 99)时按设计留空, 面板会显示百分比;
    # 但日志里打成 "信号=dBm/" 很难读, 这里补一句人话(不改采集逻辑本身).
    if [ -n "$S_DBM" ]; then
        _st_sig="${S_DBM}dBm/${S_ACT}"
    else
        _st_sig="无服务(未插卡/未注册)"
    fi
    # fast 拍不写日志：5s 一条会把日志灌满（轮转 1MB，冲掉故障现场）。
    # 全量拍每 10s 一条，信息量与以前一致。
    if [ "$1" = "fast" ]; then
        return 0
    fi
    logi "状态已采集: 信号=${_st_sig} 电量=${S_BATT}% 客户端=${S_CLI_COUNT} 今日流量=$((S_RX_TODAY + S_TX_TODAY))/字节"
}