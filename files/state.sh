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

# ★★ 2026-12-23 v3 性能：结果写入全局 _JESC，不写 stdout（调用方 0 子壳）。
#   原 S_xxx=$(_jesc "$v") 每处 1 子壳 fork（state_collect 一次 ~10 处）。
#   JSON 转义语义与 _jesc 完全一致。
_jescv() {
    _jv=$1
    _jv=${_jv//\\/\\\\}
    _jv=${_jv//\"/\\\"}
    _jv=${_jv//$'\r'/}
    _jv=${_jv//$'\n'/}
    _JESC=$_jv
}

# _epoch_now / _today_ymd 已移到 common.sh（net.sh 也用到，common.sh 必先加载）
# 读整份小文件内容到全局 _RV2（内建，0 fork；不保留行尾换行）
_rd_all() {
    _RV2=""
    [ -r "$1" ] || return 0
    while IFS= read -r _rl2 || [ -n "$_rl2" ]; do
        if [ -n "$_RV2" ]; then _RV2="$_RV2
$_rl2"; else _RV2=$_rl2; fi
    done < "$1" 2>/dev/null
}

# 读文件首行到全局 _RV（内建 read，0 fork）。文件不存在/为空时 _RV=""
_rd() {
    _RV=""
    [ -r "$1" ] || return 0
    IFS= read -r _RV 2>/dev/null < "$1" || :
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
    read -r _SNAP_TS 2>/dev/null < /tmp/.at_snap_sig.ts
    case "$_SNAP_TS" in ''|*[!0-9]*) _SNAP_TS=0; return 1 ;; esac
    # 新鲜度：6s 内才算有效（atcollect 2s/拍，留 3 拍余量）
    _sn_now=${SNAP_NOW:-}
    [ -n "$_sn_now" ] || { _sn_now=0; _snb=0; while read -r _k _v _; do [ "$_k" = btime ] && _snb=$_v && break; done < /proc/stat; _snu=0; IFS= read -r _snu _ 2>/dev/null < /proc/uptime; _snu=${_snu%%.*}; case "$_snb$_snu" in ''|*[!0-9]*) _sn_now=0 ;; *) _sn_now=$((_snb + _snu)) ;; esac; }
    [ $(( _sn_now - _SNAP_TS )) -le 6 ] || return 1
    # sig 快照一次读入（内建 read，零 fork）
    _SNAP_RAW=""
    read -r _SNAP_RAW 2>/dev/null < /tmp/.at_snap_sig.json
    [ -n "$_SNAP_RAW" ] || return 1
    _SNAP_OK=1
    # 用参数展开切字段（全部内建）
    _sr="$_SNAP_RAW"
    # node
    case "$_sr" in
        *'"node":"'*) _sr2=${_sr#*'"node":"'}; _SNAP_NODE=${_sr2%%\"*} ;;
    esac
    # Csq（字符串；兼容旧的裸数字写法）
    case "$_sr" in
        *'"Csq":"'*) _sr2=${_sr#*'"Csq":"'}; _SNAP_CSQ=${_sr2%%'","'*} ;;
        *'"Csq":'*)  _sr2=${_sr#*'"Csq":'};  _SNAP_CSQ=${_sr2%%,*} ;;
    esac
    _SNAP_CSQ=${_SNAP_CSQ//[!0-9]/}
    # Cereg / Creg / Cesq（字符串，需去转义 \" ）
    case "$_sr" in
        *'"Cereg":"'*) _sr2=${_sr#*'"Cereg":"'}; _SNAP_CEREG=${_sr2%%'","'*}
                        _SNAP_CEREG=${_SNAP_CEREG//\\/} ;;
    esac
    case "$_sr" in
        *'"Creg":"'*) _sr2=${_sr#*'"Creg":"'}; _SNAP_CREG=${_sr2%%'","'*}
                       _SNAP_CREG=${_SNAP_CREG//\\/} ;;
    esac
    case "$_sr" in
        *'"Cesq":"'*) _sr2=${_sr#*'"Cesq":"'}; _SNAP_CESQ=${_sr2%%'","'*}
                       _SNAP_CESQ=${_SNAP_CESQ//\\/} ;;
    esac
    # cell 快照里的 Cscon（可选，读不到不影响）
    _SNAP_RAW2=""
    read -r _SNAP_RAW2 2>/dev/null < /tmp/.at_snap_cell.json
    case "$_SNAP_RAW2" in
        *'"Cscon":"'*) _sr3=${_SNAP_RAW2#*'"Cscon":"'}; _SNAP_CSCON=${_sr3%%'","'*}
                       _SNAP_CSCON=${_SNAP_CSCON//\\/} ;;
    esac
    return 0
}

# ★★ 2026-12-24 修复（NSA 下 4G/5G 指示灯错乱）：
#   展锐 modem 在 NSA/ENDC 下 AT+CSCON? 会回**两行**：
#     +CSCON: 4,1,7,4,0  （LTE 腿 access=7）
#     +CSCON: 4,1,8,5,0  （ENDC access=8，NR 真实在线标志）
#   任一行的第 3 字段=8 即 NR 在线。与 dev.cgi 的 _cscon_accessv 同源同逻辑。
#   全内建 0 fork；入参 $1 = AT+CSCON? 原始回包；结果放全局 _CSCON_NR（0/1）。
_cscon_nr_online() {
    _CSCON_NR=0
    _cn_r=${1//$'\r'/}
    _cn_r=${_cn_r//$'\n'/';'}
    _cn_oifs=$IFS; IFS=';'
    for _cn_line in $_cn_r; do
        case "$_cn_line" in
            *'+CSCON:'*)
                _cn_a=${_cn_line#*+CSCON:}
                _cn_a=${_cn_a%%OK*}
                IFS=,
                set -- $_cn_a
                IFS=';'
                _cn_f3=${3:-}; _cn_f3=${_cn_f3//[!0-9]/}
                case "$_cn_f3" in
                    8) _CSCON_NR=1; break ;;
                esac
                ;;
        esac
    done
    IFS=$_cn_oifs
    return 0
}

_at_node() {
    # 兼容包装（内部仍走 _at_node_v；输出到 stdout）
    _at_node_v "$@"
    [ -n "$_AT_OUT" ] && printf '%s' "$_AT_OUT"
    return 0
}
# ★★ 2026-12-23 v4：结果写全局 _AT_OUT，调用方不用 $( ) 子壳（state_signal 每次省 4 fork）。
_at_node_v() {
    _AT_OUT=""
    _n=$1
    shift
    # ★ 2026-12-18 AT 通道优化：CSQ/CEREG 这类高频只读查询先读 atcollect 快照，
    #   命中就不碰串口（面板高速轮询会和 RIL 抢唯一 AT 槽）。
    # ★ 2026-12-19 扩展：加入 CESQ / CSCON（重构第二批），且改成零 fork 的批量解析。
    case "$*" in
        'AT+CSQ'|'AT+CEREG?'|'AT+CREG?'|'AT+CGREG?'|'AT+CESQ'|'AT+CSCON?')
            if [ "${_SNAP_OK:-0}" != "1" ]; then
                _at_snap_load
            fi
            if [ "${_SNAP_OK:-0}" = "1" ] && [ "$_SNAP_NODE" = "$_n" ]; then
                case "$*" in
                    'AT+CSQ')
                        # ★ 快照命中即返回（dbus 路径本机 CSQ 恒空，旧逻辑空值会落到真实 dbus SendAtcmd，每拍白耗 ~40 fork）
                        if [ -n "$_SNAP_CSQ" ]; then
                            printf -v _AT_OUT '+CSQ: %s,99\nOK\n' "$_SNAP_CSQ"
                        fi
                        return 0 ;;
                    'AT+CEREG?')
                        [ -n "$_SNAP_CEREG" ] && { printf -v _AT_OUT '+CEREG: %s\nOK\n' "$_SNAP_CEREG"; return 0; } ;;
                    'AT+CREG?')
                        [ -n "$_SNAP_CREG" ] && { printf -v _AT_OUT '+CREG: %s\nOK\n' "$_SNAP_CREG"; return 0; } ;;
                    'AT+CGREG?')
                        # +CGREG 与 +CEREG 同为 "stat,lac,ci,acT" 结构 → 快照直接命中（0 fork）
                        [ -n "$_SNAP_CREG" ] && { printf -v _AT_OUT '+CGREG: %s\nOK\n' "$_SNAP_CREG"; return 0; }
                        [ -n "$_SNAP_CEREG" ] && { printf -v _AT_OUT '+CGREG: %s\nOK\n' "$_SNAP_CEREG"; return 0; } ;;
                    'AT+CESQ')
                        # dbus 路径快照 Cesq 恒空 → 必须继续走真实 AT+CESQ 取 RSRP，
                        # 不能提前 return（否则 dbm 变空）。
                        [ -n "$_SNAP_CESQ" ] && { printf -v _AT_OUT '+CESQ: %s\nOK\n' "$_SNAP_CESQ"; return 0; } ;;
                    'AT+CSCON?')
                        # ★ 2026-12-24 修复（NSA 4G/5G 指示灯）：atcollect 的 Cscon 快照不可靠
                        #   （dbus 路径写死 "4,1" 仅 2 字段无 access；AT 回退路径 _jescv 删掉换行
                        #   把 NSA 两行拼成 "4,1,7,4,04,1,8,5,0"），任何快路命中都会丢掉第 2 行
                        #   access=8 → NSA 误判纯 LTE。故 CSCON 一律不走快路，落真实 AT 由
                        #   state_signal 的 _cscon_nr_online 逐行扫描（见该函数）。
                        ;;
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
    _AT_OUT=$(sed '1d' "$_o" 2>/dev/null | sed '1s/^[[:space:]]*string "//' | sed '$s/"$//')
    rm -f "$_o"
}

# AcT 数值转制式名
# 取值按 3GPP 27.007 §10.1.15：11 = NR connected to 5GCN、12 = NG-RAN，
# 13 = E-UTRAN connected to 5GCN（就是 NSA 的 4G 锚点）。
# 原来漏了 11/12（12 会掉到 ACT12，两边都判不出），且 10 被写成 NR。
# 现在与 dev.cgi 的 _tech_key 对齐：11/12 才是 5G，13 是 4G 锚点。
# 注意 13 只说明档位选了 NSA，NR 到底在不在线由 S_NR 单独判（见 state_signal）。
_act_name() {
    # ★ 2026-12-22：改为设置全局 _ACT_NAME（0 fork，原来 $( ) 子壳 2 fork/次）
    case "$1" in
        0) _ACT_NAME=GSM ;;
        2) _ACT_NAME=UTRAN ;;
        3) _ACT_NAME=EDGE ;;
        4) _ACT_NAME=HSDPA ;;
        5) _ACT_NAME=HSUPA ;;
        6) _ACT_NAME=HSPA ;;
        7) _ACT_NAME=LTE ;;
        8) _ACT_NAME=EC-GSM ;;
        9) _ACT_NAME=LTE-M ;;
        10) _ACT_NAME=NR ;;
        11) _ACT_NAME=NR ;;
        12) _ACT_NAME=NR ;;
        13) _ACT_NAME=LTE ;;
        *) _ACT_NAME="ACT$1" ;;
    esac
}

# ★★ 2026-12-23 v4c：dbus-send 调用的子壳包装（0 子壳，结果放全局 _DBOUT）
#   原来 $(dbus-send ...) 每次 = 1 子壳 fork + 1 dbus-send 进程 fork；state_signal 每 10s
#   有 3 处（GetDataCard / SimManager.GetProperties / NetworkRegistration.GetProperties），
#   改重定向到 tmpfs 文件 + 内建 read -d ''，每次省 1 fork（合计 ~3 fork/10s）。
_DBUSF=/tmp/.fyapp_dbus.out
_dvm() {   # 用法: _dvm <args...>（自动加 --system --print-reply；结果 -> _DBOUT）
    _DBOUT=""
    dbus-send --system --print-reply "$@" > "$_DBUSF" 2>/dev/null
    [ -s "$_DBUSF" ] && IFS= read -r -d '' _DBOUT < "$_DBUSF" 2>/dev/null || :
    return 0
}

# ---------------- 各采集项 ----------------

state_signal() {
    S_OPERATOR=""; S_CONN=0; S_ROAM=0; S_STATE=""
    S_CSQ=""; S_DBM=""; S_SIG_PCT=""
    S_REG=""; S_ACT=""; S_LAC=""; S_CI=""
    S_NR=0
    # ★ 2026-12-19：本次采集只加载一次快照（4 条 AT 共用），避免重复读文件
    _SNAP_OK=0
    SNAP_NOW=0
    _snb=0; while read -r _k _v _; do [ "$_k" = btime ] && _snb=$_v && break; done < /proc/stat
    _snu=0; IFS= read -r _snu _ 2>/dev/null < /proc/uptime; _snu=${_snu%%.*}
    case "$_snb$_snu" in ''|*[!0-9]*) SNAP_NOW=0 ;; *) SNAP_NOW=$((_snb + _snu)) ;; esac
    _at_snap_load || :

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
    # ★ 2026-12-22：dbus|sed|head 三层管道改为子壳内纯 shell 匹配（省 2 fork/拍）
    _dvm --dest=org.ofono / org.ofono.Manager.GetDataCard
    _aril=$_DBOUT
    case "$_aril" in
        *'"/ril_1"'*) _aril=/ril_1 ;;
        *'"/ril_0"'*) _aril=/ril_0 ;;
        *) _aril="" ;;
    esac
    # 下面几条 AT 也必须发给「活动槽的 modem」：两槽各自独立，发到哪个节点只影响哪个槽。
    # /sbin/atcmd 写死 /ril_0，活动卡若是内部卡槽2（=/ril_1）时，继续用 atcmd 就会读到
    # 另一张没注册的卡的 CSQ/CGREG/CSCON → 信号格/注册态/5G 灯不跟随当前卡（与任务B 同类）。
    # GetDataCard 取不到（换卡/复位瞬间）时退回 /ril_0。
    _atril=${_aril:-/ril_0}
    _aimsi=""
    if [ -n "$_aril" ]; then
        _dvm --dest=org.ofono "$_aril" org.ofono.SimManager.GetProperties
        _smp=$_DBOUT
        _snx=0
        _saveifs=$IFS; IFS='
'
        for _snl in $_smp; do
            if [ "$_snx" = 1 ]; then
                case "$_snl" in
                    *'"'*'"'*)
                        _snv=${_snl#*\"}; _snv=${_snv%%\"*}
                        case "$_snv" in ''|*[!0-9]*) ;; *) _aimsi=$_snv ;; esac
                        break ;;
                esac
            fi
            case "$_snl" in
                *'"SubscriberIdentity"'*) _snx=1 ;;
            esac
        done
        IFS=$_saveifs
    fi

    # ★★ 2026-12-22 性能重构（对齐稳定机「几乎零 fork」）：
    #   ofono NetworkRegistration.GetProperties 一次就能拿到 Status/Name/Strength，
    #   原来 connmanctl services + services <svc> 要 fork 两次 + 多次 sed 解析，
    #   实测 state_signal 光这一段 ~120 fork。优先 ofono，失败才回退 connman。
    _oreg=""
    if [ -n "$_aril" ]; then
        _dvm --reply-timeout=3000 --dest=org.ofono "$_aril" org.ofono.NetworkRegistration.GetProperties
        _oreg=$_DBOUT
    fi
    _svc=""
    if [ -n "$_oreg" ]; then
        # 纯 shell 解析 dbus 回包（0 fork）：按行扫，取目标键的下一行
        _ost=""; _onm=""; _opct=""
        _ol=""
        while IFS= read -r _ol; do
            case "$_ol" in
                *'"Status" (string)'*|*'"Status"'*)
                    read -r _ol
                    case "$_ol" in *'string "'*) _ost=${_ol#*string \"}; _ost=${_ost%%\"*} ;; esac ;;
                *'"Name"'*)
                    read -r _ol
                    case "$_ol" in *'string "'*) _onm=${_ol#*string \"}; _onm=${_onm%%\"*} ;; esac ;;
                *'"Strength"'*)
                    read -r _ol
                    case "$_ol" in *'byte '*) _opct=${_ol#*byte }; _opct=${_opct//[!0-9]/} ;; esac ;;
            esac
        done <<_DB_EOF
$_oreg
_DB_EOF
        case "$_ost" in
            registered) S_STATE=registered ;;
            searching)  S_STATE=searching ;;
            denied)     S_STATE=denied ;;
            *)          S_STATE=${_ost:-unknown} ;;
        esac
        [ -n "$_opct" ] && S_SIG_PCT=$_opct
        _shared_conn=""; read -r _shared_conn 2>/dev/null < /tmp/.fy_wan_conn || :
        case "$_shared_conn" in
            0|1|2) S_CONN=$_shared_conn ;;
            *)
                case "$_ost" in
                    registered) S_CONN=2 ;;
                    searching)  S_CONN=1 ;;
                    *)          S_CONN=0 ;;
                esac
                ;;
        esac
        if [ -n "$_onm" ]; then
            case "$_onm" in
                *CMCC*|*"CHINA MOBILE"*|*"China Mobile"*) _onm="中国移动" ;;
                *"CHINA UNICOM"*|*"China Unicom"*)        _onm="中国联通" ;;
                *"CHINA TELECOM"*|*"China Telecom"*)      _onm="中国电信" ;;
            esac
            _jescv "$_onm"; S_OPERATOR=$_JESC
        fi
        if [ "$S_OPERATOR" != "中国移动" ] && [ "$S_OPERATOR" != "中国联通" ] && [ "$S_OPERATOR" != "中国电信" ]; then
            case "$_aimsi" in
                46000*|46002*|46004*|46007*|46008*|46013*|46014*) S_OPERATOR="中国移动" ;;
                46001*|46006*|46009*)   S_OPERATOR="中国联通" ;;
                46003*|46005*|46011*)   S_OPERATOR="中国电信" ;;
                46015*)                 S_OPERATOR="中国广电" ;;
            esac
        fi
        _svc="ofono"
    fi
    [ -n "$_svc" ] || { [ -n "$_aimsi" ] && _svc=$(connmanctl services 2>&1 | grep 'cellular_' | grep "$_aimsi" | head -n 1); }
    if [ "$_svc" != "ofono" ] && [ -n "$_svc" ]; then
        # 服务详情里的 Strength 才是系统认可的强度（0~100），可靠且稳定
        _full=$(printf '%s' "$_svc" | awk '{print $NF}')
        _det=$(connmanctl services "$_full" 2>&1)
        S_SIG_PCT=$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*Strength[[:space:]]*=[[:space:]]*//p' | head -n 1 | tr -dc '0-9')
        S_STATE=$(_jesc "$(printf '%s' "$_det" | sed -n 's/^[[:space:]]*State[[:space:]]*=[[:space:]]*//p' | head -n 1 | tr -d '\r ')")
        # ★2026-12-17 单一数据源：联网态由 fast 拍 ping 校验写入 /tmp/.fy_wan_conn，
        #   完整采集拍直接读它，不再各判各的（两拍打架是"显示旧网络"的根因）。
        _shared_conn=""; read -r _shared_conn 2>/dev/null < /tmp/.fy_wan_conn || :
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
    _at_node_v "$_atril" 'AT+CSQ'; _r=$_AT_OUT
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
    _at_node_v "$_atril" 'AT+CESQ'; _cr=$_AT_OUT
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
    _at_node_v "$_atril" 'AT+CGREG?'; _r=$_AT_OUT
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
        [ -n "$_ac" ] && { _act_name "$_ac"; S_ACT=$_ACT_NAME; }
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
        _at_node_v "$_atril" 'AT+CSCON?'; _r=$_AT_OUT
        # ★ 2026-12-24 修复（NSA 4G/5G 指示灯）：改用 _cscon_nr_online 扫描所有
        #   +CSCON: 行，任一行第 3 字段=8 即 NR 在线（详见函数注释）。
        _cscon_nr_online "$_r"
        [ "$_CSCON_NR" = 1 ] && S_NR=1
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
                _prop=$(dbus-send --system --print-reply --dest=org.ofono "$_r" \
                    org.ofono.SimManager.GetProperties 2>/dev/null)
                case "$_prop" in
                    *'"Present"'*'boolean true'*) _has=1 ;;
                esac
                [ "$_has" = 1 ] && break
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
    # ★ 2026-12-24 第4字段 SA：S_ACT=NR(act 10/11/12)=纯5G SA，否则 NSA/ENDC。
    #   led_apply 据此区分：SA 只亮 5G 绿(4G 灭)，NSA 才 4G/5G 双绿。
    #   旧 3 字段消费方读前 3 段不受影响（向后兼容）。
    _led_sa=0
    case "$S_ACT" in NR) _led_sa=1 ;; esac

    # ★★ 2026-12-25 指示灯注册态滞回去抖（修「4G/5G 灯反复切换」）：
    #   AT 会话偶发 InProgress/卡死时 CGREG 会瞬时回 stat=8(emergency) 或空，
    #   使 sig 在 1:1:1:1 与 0:0:0:0 间硬跳，4G/5G 灯反复切换。
    #   仅对【写 led_sig 的灯态】做滞回：本拍未注册(REG 非 1/5)但有卡(S_SIM=1)
    #   且最近 60s 有过有效注册(REG=1/5)时，沿用上次有效 REG:NR:SA，过滤 AT 瞬态；
    #   真无卡(S_SIM=0)或有效态超 60s 则如实反映。用独立局部变量，不污染 state.json
    #   （面板网络信息仍显示真实 AT 状态，遵守「网络信息不回退旧快照」）。
    _led_reg=$S_REG; _led_nr=$S_NR
    _gfile=/tmp/.fyapp_led_sig_good
    _gts_file=/tmp/.fyapp_led_sig_good_ts
    case "$S_REG" in
        1|5)
            printf '%s:%s:%s\n' "$S_REG" "$S_NR" "$_led_sa" > "$_gfile" 2>/dev/null
            printf '%s\n' "$SNAP_NOW" > "$_gts_file" 2>/dev/null
            ;;
        *)
            if [ "$S_SIM" = 1 ] && [ -s "$_gfile" ] && [ -s "$_gts_file" ]; then
                _gts=""; read -r _gts 2>/dev/null < "$_gts_file" || :
                case "$_gts" in ''|*[!0-9]*) _gts=0 ;; esac
                if [ $(( SNAP_NOW - _gts )) -le 60 ] 2>/dev/null; then
                    _good=""; read -r _good 2>/dev/null < "$_gfile" || :
                    _g_reg=${_good%%:*}
                    _gr=${_good#*:}; _g_nr=${_gr%%:*}; _g_sa=${_gr#*:}
                    case "$_g_reg" in
                        1|5)
                            case "$_g_sa" in 1|0) _led_reg=$_g_reg; _led_nr=$_g_nr; _led_sa=$_g_sa ;; esac
                            ;;
                    esac
                fi
            fi
            ;;
    esac
    printf '%s:%s:%s:%s\n' "$_led_reg" "$_led_nr" "$S_SIM" "$_led_sa" > /tmp/fyapp_led_sig 2>/dev/null
    # 唤醒 worker：fifo 写 1 字节 → read -t 立即返回，注册态变化 ~0ms 反映到灯
    # （不唤醒也只会晚最多 100ms 拍子；fifo 不存在时 ledw_wake 静默跳过）。
    ledw_wake 2>/dev/null
}

# 信号段 JSON（state_collect 组装用）。单独成函数是为了让 fast 采集能
# 「整块原样搬上一份」——见 state_collect 的说明。
_state_signal_json() {
    # ★★ 2026-12-23 v3：cat heredoc（1 fork）+ $( ) 子壳 → 字面量内建赋值（0 fork）。
    #   结果写全局 _SIG_JSON_OUT；state_collect 直接取用，无需子壳。
    _SIG_JSON_OUT="  \"signal\": {
    \"operator\": \"$S_OPERATOR\",
    \"connected\": $S_CONN,
    \"state\": \"$S_STATE\",
    \"roaming\": $S_ROAM,
    \"csq\": \"$S_CSQ\",
    \"dbm\": \"$S_DBM\",
    \"percent\": \"$S_SIG_PCT\",
    \"reg\": \"$S_REG\",
    \"act\": \"$S_ACT\",
    \"nr_online\": $S_NR,
    \"lac\": \"$S_LAC\",
    \"ci\": \"$S_CI\"
  },"
}

state_power() {
    _b=/sys/class/power_supply/battery
    _c=/sys/class/power_supply/sgm4154x-charger
    S_CHARGING=0
    # ★★ 2026-12-22 性能重构：sysfs 读取改内建 read（_rd，0 fork），原来 6 次
    #   $(cat ...) + $(...) 子壳 + tr ≈ 22 fork/拍。
    # ★ 2026-12-12: battery/capacity 与 charge_counter 实测冻结（充电30s电流790mA，
    #   counter 恒689850、capacity 恒19%），是不更新的死值。sc27xx-fgu 电量计的
    #   capacity 是活的（充电中 83→91%），且与实际电压自洽，优先用之。
    _rd /sys/class/power_supply/sc27xx-fgu/capacity
    case "$_RV" in ''|*[!0-9]*) _batt="";; *) _batt=$_RV;; esac
    if [ -z "$_batt" ]; then
        _rd "$_b/capacity"
        case "$_RV" in ''|*[!0-9]*) _batt=0;; *) _batt=$_RV;; esac
    fi
    S_BATT=$_batt
    # 充电状态以充电 IC 为准：battery/status 实测不准——插着 USB 快充、充电 IC
    # 明确报 Charging 时，它仍报 "Not charging"。读不到 IC 才退回 battery/status。
    _rd "$_c/status"
    S_CHG_STATUS=$_RV
    [ -n "$_RV" ] || _rd "$_b/status"
    S_BATT_STATUS=$_RV
    case "$S_BATT_STATUS" in
        Charging|Full) S_CHARGING=1 ;;
    esac
    _rd "$_b/voltage_now"; case "$_RV" in ''|*[!0-9]*) _RV=0;; esac; S_VOLT=$_RV
    _rd "$_b/current_now"
    case "$_RV" in
        ''|*[!0-9-]*) _RV="" ;;
    esac
    # current_now 可能是负数（放电），只保留可选负号+数字
    case "$_RV" in
        -*) _cur_n=${_RV#-}; _cur_n=${_cur_n//[!0-9]/}; _cur="-$_cur_n" ;;
        *)  _cur_n=${_RV//[!0-9]/}; _cur="$_cur_n" ;;
    esac
    [ -n "$_cur" ] && [ "$_cur" != "-" ] || _cur=0
    S_CURR=$_cur
    # ★ 2026-12-14: 充电判据与 led.sh/ledw.sh 统一 —— 【实际电流为准】。
    #   status 节点实测会矛盾/陈旧（插电真充时 battery/status 报 Not charging，
    #   拔电后 sc27xx 仍报 Charging）。电流 >100mA=充、<-100mA=放，是本平台权威判据。
    _ac=${S_CURR#-}
    if [ "$S_CURR" -gt 100000 ] 2>/dev/null; then
        S_CHARGING=1
    elif [ "$S_CURR" -lt -100000 ] 2>/dev/null; then
        S_CHARGING=0
    fi
    # 符号约定不变：面板上充电时电流显示负号。
    if [ "$S_CHARGING" = 1 ]; then S_CURR=$((0 - _ac)); else S_CURR=$_ac; fi
}

state_thermal() {
    # 毫摄氏度 -> 摄氏度：内建算术，0 fork（原来 2 次 awk）。
    _rd /sys/class/thermal/thermal_zone0/temp
    case "$_RV" in ''|*[!0-9]*) _RV=0;; esac
    S_T_SOC="$((_RV / 1000)).$(((_RV % 1000) / 100))"
    _rd /sys/class/thermal/thermal_zone10/temp
    case "$_RV" in ''|*[!0-9]*) _RV=0;; esac
    S_T_BATT="$((_RV / 1000)).$(((_RV % 1000) / 100))"
}

state_mem() {
    # 内建 read 扫 /proc/meminfo（0 fork，原来 2 次 awk）
    # ★★ 2026-12-23 修 bug：旧实现 `_mv=${_ml#MemTotal:}` 后立刻 `${_mv%% *}`，
    #   此时字符串是 " 123456 kB"（前导空格），%% * 匹配整串（空格开头的第一字段为空）
    #   → _mv 恒空 → state.json 里 total_kb/avail_kb 恒 0（面板内存显示 0）。
    #   正确拆法：set -- 按空白拆，第 2 个位置参数才是数值。
    S_MEM_TOTAL=0; S_MEM_AVAIL=0
    if [ -r /proc/meminfo ]; then
        while IFS= read -r _ml; do
            case "$_ml" in
                MemTotal:*)
                    set -- $_ml; _mv=${2:-}; _mv=${_mv//[!0-9]/}
                    [ -n "$_mv" ] && S_MEM_TOTAL=$_mv ;;
                MemAvailable:*)
                    set -- $_ml; _mv=${2:-}; _mv=${_mv//[!0-9]/}
                    [ -n "$_mv" ] && S_MEM_AVAIL=$_mv && break ;;
            esac
        done < /proc/meminfo
    fi
}

state_net() {
    # ★★ 2026-12-22 性能重构：原来 uplink_if/tether_if/tether_cidr 各起一串
    #   ip|awk 子壳 + iptables ×2 共 30 fork/拍；现在 ip 各调 1 次、输出用内建
    #   参数展开解析，iptables 仅保留 2 条 -C，其余读数全部内建。
    # ★★ 2026-12-23 v4：4 次 ip 命令（ip route / ip -4 addr ×2 / ip route show dev，
    #   实测 state_net 8.6 fork/次，9 成来自这 4 条外部进程）→ 全读 /proc（0 fork）：
    #     · 默认路由出口        → /proc/net/route Destination=00000000
    #     · 上行接口 IP/前缀    → /proc/net/fib_trie 的 host LOCAL(10.*/11.*)
    #                              + /proc/net/route 该口掩码推前缀长度
    #     · 桥网段              → /proc/net/route 该口 00FFFFFF 掩码(192.168.x.0/24)
    #                              fib_trie 兜底，最后仍回退 192.168.0.0/16
    #   iptables ×2 保留（业务判据不变）。
    _uif_get; S_UP_IF=$_UIF
    if [ -z "$S_UP_IF" ]; then
        _uc=""; [ -r "$UPLINK_CACHE" ] && IFS= read -r _uc 2>/dev/null < "$UPLINK_CACHE" || :
        S_UP_IF=$_uc
    fi

    # 上行 IP：找 fib_trie 里 10.*/11.* 的 host LOCAL 地址，前缀长度由该接口网段掩码推
    S_UP_IP=""
    if [ -n "$S_UP_IF" ]; then
        _upip=""
        while IFS= read -r _lt; do
            case "$_lt" in
                *"|-- "*) _lt=${_lt#*|-- }; _upip=${_lt%% *} ;;
                *"/32 host LOCAL"*)
                    case "$_upip" in
                        10.*|11.*) S_UP_IP=$_upip; break ;;
                    esac ;;
            esac
        done < /proc/net/fib_trie
        if [ -n "$S_UP_IP" ]; then
            _plen=8
            while read -r _ui _ud _ug _uf _ur _uu _um _uk _ux; do
                [ "$_ui" = "$S_UP_IF" ] || continue
                [ "$_ud" = "00000000" ] && continue
                case "$_uk" in
                    000000FF) _plen=8;  break ;;
                    0000FFFF) _plen=16; break ;;
                    00FFFFFF) _plen=24; break ;;
                    FFFFFFFF) continue ;;   # 主机路由, 跳过
                    *) _plen=24 ;;
                esac
            done < /proc/net/route
            S_UP_IP="$_upip/$_plen"
        fi
    fi

    # 桥接口（fyapp.conf 的 tether_if，缺省 tether）
    _tif_get; S_TIF=$_TIF

    # 桥网段：/proc/net/route 里该口 00FFFFFF 的网段；没有就 fib_trie 192.168.* 兜底
    S_TNET=""
    while read -r _ri _rd _rg _rf _rr _ru _rm _rmk _rx; do
        [ "$_ri" = "$S_TIF" ] || continue
        case "$_rmk" in
            00FFFFFF)
                _th=$_rd
                _o1=${_th#??????}
                _o2=${_th#????}; _o2=${_o2%??}
                _o3=${_th%????}; _o3=${_o3#??}
                _o4=${_th%??????}
                S_TNET="$((16#$_o1)).$((16#$_o2)).$((16#$_o3)).$((16#$_o4))/24"
                break ;;
        esac
    done < /proc/net/route
    if [ -z "$S_TNET" ]; then
        _tcur=""
        while IFS= read -r _lt; do
            case "$_lt" in
                *"|-- "*) _lt=${_lt#*|-- }; _tcur=${_lt%% *} ;;
                *"/32 host LOCAL"*)
                    case "$_tcur" in 192.168.*) S_TNET="${_tcur%.*}.0/24"; break ;; esac ;;
            esac
        done < /proc/net/fib_trie
    fi
    [ -n "$S_TNET" ] || S_TNET="192.168.0.0/16"

    _rd /proc/sys/net/ipv4/ip_forward
    case "$_RV" in 0|1) S_FWD=$_RV ;; *) S_FWD=0 ;; esac

    # ★★ 2026-12-23 v6：2 条 iptables -C（每 5s 拍各 1 fork）→ 一次 iptables-save 落 tmpfs
    #   文件（1 fork）+ 内建子串匹配（0 fork）。save 不可用/空时回退原 -C 判据。
    S_FWD_OK=0
    S_NAT_OK=0
    _snis=/tmp/.fyapp_st_isave.out
    iptables-save 2>/dev/null > "$_snis"
    _snraw=""
    [ -s "$_snis" ] && IFS= read -r -d '' _snraw < "$_snis" 2>/dev/null
    if [ -n "$_snraw" ]; then
        case "$_snraw" in
            *"-A FORWARD -s $S_TNET -j ACCEPT"*) S_FWD_OK=1 ;;
        esac
        if [ -n "$S_UP_IF" ]; then
            case "$_snraw" in
                *"-A POSTROUTING -s $S_TNET -o $S_UP_IF -j MASQUERADE"*) S_NAT_OK=1 ;;
            esac
        fi
    else
        iptables -C FORWARD -s "$S_TNET" -j ACCEPT 2>/dev/null && S_FWD_OK=1
        if [ -n "$S_UP_IF" ]; then
            iptables -t nat -C POSTROUTING -s "$S_TNET" -o "$S_UP_IF" -j MASQUERADE 2>/dev/null && S_NAT_OK=1
        fi
    fi

    _rd /proc/uptime
    _up=${_RV%% *}; _up=${_up%%.*}; case "$_up" in ''|*[!0-9]*) _up=0 ;; esac
    S_UPTIME=$_up

    # 达量断网状态（由 lib/net.sh 的 net_traffic_guard 维护）
    if [ -f /tmp/fyapp_ng_blocked ]; then S_NG=1; else S_NG=0; fi
}

state_hotspot() {
    # 热点配置全部以 fyapp.conf 为准（AP 已由本程序自管 hostapd）。
    # 旧 connman 的 Tethering.* 只在 fyapp.conf 缺项时由 getter 内部兜底，
    # 这里不再直接读 /var/lib/connman/settings。
    # ★★ 2026-12-22 性能重构（对齐稳定机「几乎零 fork」）：
    #   原实现每个字段 `$(hotspot_xxx)` 都是子壳 fork（8 个 getter × 2~3 层），
    #   再加 tr/grep/ip，单 state_hotspot 122 fork，是 state_collect 最大单项之一。
    #   改为：直接读 conf（conf_get 已 0 fork 解析）→ 内建参数展开清洗 → 本函数
    #   内联全部 getter 的默认值/兜底语义（与 hotspot.sh 的 getter 完全一致），
    #   只保留 ip 命令（桥/wlan0 状态）与一次 ls（brif 成员）。
    # 2026-12-22 修：conf_get 为空时按 hotspot.sh 的 getter 语义兜底
    #   （connman settings 里的 Tethering.* 旧值 → 再退默认值），否则刷机后
    #   fyapp.conf 无 hotspot_ssid/pass 时面板显示空 SSID/空密码。
    #   兜底解析用内建 read 一次读入 settings（0 fork），不再调 hs_legacy(sed|tail|tr)。
    _hs_leg_id=""; _hs_leg_pass=""; _hs_leg_mode=""; _hs_leg_max=""
    _hs_leg_proto=""; _hs_leg_acl=""; _hs_leg_ch24=""; _hs_leg_ch5=""
    if [ -r /var/lib/connman/settings ]; then
        while IFS= read -r _hl || [ -n "$_hl" ]; do
            case "$_hl" in
                Tethering.Identifier=*)    _hs_leg_id=${_hl#*=} ;;
                Tethering.Passphrase=*)    _hs_leg_pass=${_hl#*=} ;;
                Tethering.Mode=*)          _hs_leg_mode=${_hl#*=} ;;
                Tethering.MaxStations=*)   _hs_leg_max=${_hl#*=} ;;
                Tethering.Protocol=*)      _hs_leg_proto=${_hl#*=} ;;
                Tethering.AclMode=*)       _hs_leg_acl=${_hl#*=} ;;
                Tethering.Channel=*)       _hs_leg_ch24=${_hl#*=} ;;
                Tethering.5gChannel=*)     _hs_leg_ch5=${_hl#*=} ;;
            esac
        done < /var/lib/connman/settings
    fi
    conf_get hotspot_ssid;  _v=$_CGV; [ -n "$_v" ] || _v=$_hs_leg_id;   [ -n "$_v" ] || _v="SZ-MiFi"
    _jescv "$_v"; S_HS_SSID=$_JESC
    conf_get hotspot_pass;  _v=$_CGV; [ -n "$_v" ] || _v=$_hs_leg_pass; [ -n "$_v" ] || _v="12345678"
    _jescv "$_v"; S_HS_PWD=$_JESC
    conf_get hotspot_mode;  _v=$_CGV; [ -n "$_v" ] || _v=$_hs_leg_mode;  [ -n "$_v" ] || _v="2.4G"
    [ "$_v" = "5G" ] && _v=5G || _v=2.4G
    S_HS_MODE=$_v
    conf_get hotspot_proto; _v=$_CGV; [ -n "$_v" ] || _v=$_hs_leg_proto; [ -n "$_v" ] || _v=wpa2
    S_HS_PROTO=$_v
    conf_get hotspot_max;   _v=${_CGV//[!0-9]/}; [ -n "$_v" ] || { _v=${_hs_leg_max//[!0-9]/}; [ -n "$_v" ] || _v=8; }
    { [ "$_v" -ge 1 ] && [ "$_v" -le 10 ]; } 2>/dev/null || _v=8
    S_HS_MAX=$_v
    conf_get hotspot_channel;   _v=${_CGV//[!0-9]/}
    [ -n "$_v" ] || { if [ "$S_HS_MODE" = "5G" ]; then _v=${_hs_leg_ch5//[!0-9]/}; else _v=${_hs_leg_ch24//[!0-9]/}; fi; }
    S_HS_CH=${_v:-0}
    conf_get hotspot_bandwidth; _v=${_CGV//[!0-9]/}; S_HS_BW=${_v:-0}
    # 自动开启沿用本程序的语义（fyapp.conf），不是 connman 那个 AutostartSoftAP
    conf_get hotspot_autostart
    if [ "$_CGV" = "0" ]; then
        S_HS_AUTOSTART=false
    else
        S_HS_AUTOSTART=true
    fi

    # WiFi 代际（4/5/6/6e，0=未知）：不同批次模组的 AP 逻辑不同，面板按它分支展示，
    # hs_gen_conf 也按它决定要不要输出 HE(802.11ax) 参数。
    # 代际在每份 conf 里是固定值（hostapd 起来后不会变），缓存到 /tmp 避免
    # 每拍都 fork 一次 hs_wifi_gen（25 fork/拍）。
    S_HS_GEN=0
    _hg_cache=/tmp/.fyapp_hs_gen
    _hg=""
    if [ -s "$_hg_cache" ]; then
        IFS= read -r _hg 2>/dev/null < "$_hg_cache"
    fi
    if [ -z "$_hg" ] && command -v hs_wifi_gen >/dev/null 2>&1; then
        _hg=$(hs_wifi_gen 2>/dev/null)
        [ -n "$_hg" ] && printf '%s' "$_hg" > "$_hg_cache" 2>/dev/null
    fi
    case "$_hg" in 4|5|6|6e) S_HS_GEN=$_hg ;; *) S_HS_GEN=0 ;; esac

    # 桥与 wlan0 是否处于 UP（注意：wlan0 UP 不代表热点开着，要看它是否在 tether 桥里）
    # ★★ 2026-12-23 v3：原 ip link ×2 + ls（3 fork）→ 全走 sysfs（0 fork）：
    #   operstate 只有 up/down/unknown/dormant；wlan0 在 AP 模式实测 operstate=up，
    #   与旧判据 "state UP"/"state DORMANT" 等价（unknown 时再看 flags）。
    _tif_get; _tif_s=$_TIF
    _rd "/sys/class/net/$_tif_s/operstate"
    case "$_RV" in up) S_HS_UP=1 ;; *) S_HS_UP=0 ;; esac
    _rd /sys/class/net/wlan0/operstate
    case "$_RV" in
        up|dormant) S_HS_WIFI=1 ;;
        *) S_HS_WIFI=0 ;;
    esac
    S_HS_AP=0
    [ -e "/sys/class/net/$_tif_s/brif/wlan0" ] && S_HS_AP=1
    # ★★ 2026-12-23 方案 A：connman 接管时 wlan0 空闲 AP 可能被内核置 down，
    #   只要 wlan0 仍是 tether 桥成员就说明 WiFi AP 处于开启态，wifi_up 必须为 1
    #   （否则面板/JSON 会误报 WiFi 已关）。零 fork，只补这个兜底。
    [ "$S_HS_AP" = "1" ] && S_HS_WIFI=1
}

# 今日 / 当月流量。
# vnstat 的库是 5 分钟粒度（vnstatd 每 5 分钟才落一行），面板却每 10 秒刷一次，
# 于是「今日流量」最多滞后 5 分钟，看着像没在工作。
# 改法：vnstat 只当**锚点**（每跨天 / 每次重启锚一次），实时数值走 /proc/net/dev 的
# 上行接口计数器 —— 10 秒粒度，且计数器被重启清零、或上行接口换名时会自动重锚。
# ★★ 2026-12-24 流量统计重构（用户报障：不用重启射频，今日流量也会归 0）：
#   旧实现把「当天 0 点时的内核计数器值」当锚点（_brx/_btx），只在跨天/计数器
#   回退时重锚；而 PDP 重建 / sipa 接口重挂 / RIL 重载都会让 /proc/net/dev 的
#   sipa_eth0 计数器从 0 重新计（13:59:21->13:59:31 实测 142,675,528 -> 0），
#   触发重锚后 _brx=_lrx-0 归零，已累计的今日流量被整段抹掉；且无 vnstat 时
#   「月锚点=日锚点」→ rx_month 恒等于 rx_today，一并归零。
#   新模型：**单调累计**。持久保存 (day, mon, today_rx/tx, month_rx/tx,
#   上次计数器 last_rx/last_tx)；每拍只取「计数器差值 Δ」累加：
#     · Δ>=0 → 正常累加；Δ<0（计数器清零/接口重建）→ 本轮 Δ=0，但**不清零已累计值**；
#     · 跨天只清 today（month 继续累计）；跨月才清 month；
#     · 接口短暂消失（切档/重建瞬态）→ 跳过本轮，保留累计值，不回退、不重置；
#     · 只有面板「清空统计」(api/traffic/reset) 才显式清零。
#   持久化：每拍写 /tmp（内存），/mnt/data 每 60s 落盘一次（减少 flash 写入，
#   重启最多丢 60s 增量，已累计值不丢）。
TRAFFIC_ACC_TMP=/tmp/.fyapp_traffic_acc
TRAFFIC_ACC_DB=/mnt/data/traffic_acc
TRAFFIC_ACC_TS=/tmp/.fyapp_traffic_acc_ts

state_traffic() {
    S_RX_TODAY=0; S_TX_TODAY=0; S_RX_MONTH=0; S_TX_MONTH=0

    # 流量限额（liuliang）：web 根自适应 + /mnt/data 兜底（保持原语义）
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
        _raw_get_into "$_webroot/traffic.ini" liuliang
        S_TRAFFIC_LIMIT=${_XV//[!0-9.]/}
    fi
    if [ -z "$S_TRAFFIC_LIMIT" ]; then
        _raw_get_into /mnt/data/traffic.ini liuliang
        S_TRAFFIC_LIMIT=${_XV//[!0-9.]/}
    fi
    [ -n "$S_TRAFFIC_LIMIT" ] || S_TRAFFIC_LIMIT=0

    _uif_get; _uif=$_UIF
    _today_ymd; _tday=$_TDAY; _tmon=$_TMON

    # 实时计数器（上行接口 /proc/net/dev 第 2/10 列）；接口缺失时保持 0 但不影响累计
    _lrx=0; _ltx=0
    if [ -n "$_uif" ]; then
        while read -r _dn _drx _dp _de _dd _df _dfr _dco _dcm _dtx _dr; do
            _dn=${_dn%:}
            if [ "$_dn" = "$_uif" ]; then _lrx=$_drx; _ltx=$_dtx; break; fi
        done < /proc/net/dev 2>/dev/null
    fi
    case "$_lrx" in ''|*[!0-9]*) _lrx=0 ;; esac
    case "$_ltx" in ''|*[!0-9]*) _ltx=0 ;; esac

    # 读累计态（先 /tmp 后 /mnt/data）
    # ★★ 2026-12-24 修「流量数字反复归零/重置」：/tmp 文件由 fyapp 主循环与
    #   dev.cgi 写操作后的异步重采(mifi_cli once)并发写，若读到一个被 truncate 的半行，
    #   旧逻辑仅凭 _ad 非空就 break，导致 _atrx 等数值为空→本拍归零、下一拍又恢复。
    #   改为要求 8 个字段齐全且核心累计字段为数字才算有效，否则回退读 /mnt/data。
    _ad=""; _am=""; _atrx=""; _attx=""; _amrx=""; _amtg=""; _alrx=""; _altx=""
    for _af in "$TRAFFIC_ACC_TMP" "$TRAFFIC_ACC_DB"; do
        [ -s "$_af" ] || continue
        read -r _ad _am _atrx _attx _amrx _amtg _alrx _altx 2>/dev/null < "$_af" || :
        _ad=${_ad%$'\r'}
        # 6 个核心字段必须齐全且为纯数字，否则视为半行 → 回退读 /mnt/data
        case "$_ad" in ''|*[!0-9-]*) _ad=""; continue ;; esac
        case "$_am" in ''|*[!0-9-]*) _ad=""; continue ;; esac
        case "$_atrx" in ''|*[!0-9]*) _ad=""; continue ;; esac
        case "$_attx" in ''|*[!0-9]*) _ad=""; continue ;; esac
        case "$_amrx" in ''|*[!0-9]*) _ad=""; continue ;; esac
        case "$_amtg" in ''|*[!0-9]*) _ad=""; continue ;; esac
        break
    done
    for _v in _atrx _attx _amrx _amtg _alrx _altx; do
        eval "_x=\$$_v"
        case "$_x" in ''|*[!0-9]*) eval "$_v=" ;; esac
    done
    _fresh=0
    if [ -z "$_ad" ] || [ -z "$_am" ]; then
        _fresh=1
    fi
    if [ "$_fresh" = 1 ]; then
        # 首次迁移：从旧锚点推一个种子，尽量不丢当前已累计值
        _ad=$_tday; _am=$_tmon
        _atrx=0; _attx=0; _amrx=0; _amtg=0
        _alrx=""; _altx=""
        for _af in /tmp/.fyapp_traffic_anchor /mnt/data/traffic_anchor; do
            [ -s "$_af" ] || continue
            _sd=""; _si=""; _sr=""; _st=""
            read -r _sd _si _sr _st 2>/dev/null < "$_af" || :
            _sd=${_sd%$'\r'}
            [ -n "$_sd" ] && break
        done
        case "$_sr" in ''|*[!0-9]*) _sr=0 ;; esac
        case "$_st" in ''|*[!0-9]*) _st=0 ;; esac
        if [ "$_sd" = "$_tday" ] && [ -n "$_uif" ]; then
            [ "$_lrx" -ge "$_sr" ] && _atrx=$((_lrx - _sr)) || _atrx=0
            [ "$_ltx" -ge "$_st" ] && _attx=$((_ltx - _st)) || _attx=0
            _amrx=$_atrx; _amtg=$_attx
            _alrx=$_lrx; _altx=$_ltx
        fi
    fi

    # 跨月 → month/today 全清；跨天 → 只清 today
    _dirty=0
    if [ "$_am" != "$_tmon" ]; then
        _atrx=0; _attx=0; _amrx=0; _amtg=0
        _am=$_tmon; _ad=$_tday
        _alrx=$_lrx; _altx=$_ltx
        _dirty=1
    elif [ "$_ad" != "$_tday" ]; then
        _atrx=0; _attx=0
        _ad=$_tday
        _alrx=$_lrx; _altx=$_ltx
        _dirty=1
    fi

    # 累加差值：计数器有效（接口存在且至少一侧 >0）才更新；Δ<0 视为计数器重置，Δ=0
    if [ -n "$_uif" ] && { [ "${_lrx:-0}" -gt 0 ] 2>/dev/null || [ "${_ltx:-0}" -gt 0 ] 2>/dev/null; }; then
        if [ -z "$_alrx" ] || [ -z "$_altx" ]; then
            _alrx=$_lrx; _altx=$_ltx
            _dirty=1
        else
            if [ "$_lrx" -ge "$_alrx" ]; then _drx=$((_lrx - _alrx)); else _drx=0; fi
            if [ "$_ltx" -ge "$_altx" ]; then _dtx=$((_ltx - _altx)); else _dtx=0; fi
            _atrx=$((_atrx + _drx)); _attx=$((_attx + _dtx))
            _amrx=$((_amrx + _drx)); _amtg=$((_amtg + _dtx))
            if [ "$_drx" -gt 0 ] || [ "$_dtx" -gt 0 ]; then _dirty=1; fi
            _alrx=$_lrx; _altx=$_ltx
        fi
    fi

    S_RX_TODAY=$_atrx; S_TX_TODAY=$_attx
    S_RX_MONTH=$_amrx; S_TX_MONTH=$_amtg
    [ "$S_RX_TODAY" -ge 0 ] 2>/dev/null || S_RX_TODAY=0
    [ "$S_TX_TODAY" -ge 0 ] 2>/dev/null || S_TX_TODAY=0
    [ "$S_RX_MONTH" -ge 0 ] 2>/dev/null || S_RX_MONTH=0
    [ "$S_TX_MONTH" -ge 0 ] 2>/dev/null || S_TX_MONTH=0

    # 写回：/tmp 每拍；/mnt/data 每 10s（或有首次迁移/跨天/跨月时立即落盘）。
    # ★★ 2026-12-24 修「流量数字反复归零/回退」：
    #   原条件 `_fresh=1 || _dirty=1 && now-ts>=60` 因 shell 中 && 与 || 左结合等价于
    #   `(_fresh=1 || _dirty=1) && now-ts>=60`，导致首次迁移(_fresh=1)也必须等满 60s
    #   才落盘；且 60s 节流太长，重启/掉电时 /tmp 被清、/mnt/data 落后最多 60s 增量，
    #   界面看起来像「归零/重置」。改为：_fresh=1 立即落盘，_dirty=1 按 10s 节流落盘，
    #   把重启丢失窗口压到 10s，且首次迁移必落盘。
    _acc_line="$_ad $_am $_atrx $_attx $_amrx $_amtg ${_alrx:-0} ${_altx:-0}"
    # 原子替换：避免并发读/truncate 撞出半行（配合上面的读校验根治归零）
    printf '%s\n' "$_acc_line" > "${TRAFFIC_ACC_TMP}.tmp.$$" 2>/dev/null
    mv -f "${TRAFFIC_ACC_TMP}.tmp.$$" "$TRAFFIC_ACC_TMP" 2>/dev/null || printf '%s\n' "$_acc_line" > "$TRAFFIC_ACC_TMP" 2>/dev/null
    _epoch_now; _acc_now=$_EP
    _acc_ts=""; read -r _acc_ts 2>/dev/null < "$TRAFFIC_ACC_TS" || :
    case "$_acc_ts" in ''|*[!0-9]*) _acc_ts=0 ;; esac
    if [ "$_fresh" = 1 ] || { [ "$_dirty" = 1 ] && [ $((_acc_now - _acc_ts)) -ge 10 ]; }; then
        printf '%s\n' "$_acc_line" > "$TRAFFIC_ACC_DB" 2>/dev/null
        printf '%s\n' "$_acc_now" > "$TRAFFIC_ACC_TS" 2>/dev/null
    fi
}

# ★★ 2026-12-23 v3：vnstat 数值+单位 → 字节（结果放全局 _VB_S，0 fork）。
#   对齐原 awk：单位 KiB/MiB/GiB/TiB，四舍五入到整数。
_vnstat_to_bytes() {
    _vb_v=$1; _vb_u=$2
    _VB_S=0
    case "$_vb_v" in ''|*[!0-9.]*) return 0 ;; esac
    _vb_m=1
    case "$_vb_u" in
        KiB) _vb_m=1024 ;;
        MiB) _vb_m=1048576 ;;
        GiB) _vb_m=1073741824 ;;
        TiB) _vb_m=1099511627776 ;;
    esac
    _vb_i=${_vb_v%%.*}; _vb_i=${_vb_i:-0}
    case "$_vb_v" in
        *.*) _vb_f=${_vb_v#*.}; _vb_f=${_vb_f}000000 ;;
        *)   _vb_f=000000 ;;
    esac
    _vb_f=${_vb_f:0:6}
    _VB_S=$(( _vb_i * _vb_m + (_vb_f * _vb_m + 500000) / 1000000 ))
    return 0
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
    # ★★ 2026-12-22 性能重构：原实现 3 次子壳 + 每条 MAC 一次 _jesc 子壳（18 fork）。
    # 改为：内建读 conf 的 hotspot_acl + 内建逐行读 hostapd.deny/accept（0 fork 解析）。
    # ★★ 2026-12-23 方案 A：connman 模式真值在 settings 的 Tethering.AclMode，
    #   fyapp.conf 只是镜像；conf 缺项时回退读 settings（零 fork 逐行）。
    conf_get hotspot_acl
    _am=$_CGV
    if [ -z "$_am" ] && [ -r /var/lib/connman/settings ]; then
        while IFS= read -r _aml || [ -n "$_aml" ]; do
            case "$_aml" in
                Tethering.AclMode=*) _am=${_aml#*=} ;;
            esac
        done < /var/lib/connman/settings
    fi
    case "$_am" in whitelist) S_ACL_MODE=whitelist ;; *) S_ACL_MODE=blacklist ;; esac
    S_BLOCKED=""
    S_ALLOWED=""
    if command -v clients_blocked_macs >/dev/null 2>&1; then
        for _mf in "$CL_HOSTAPD_DENY" "$CL_HOSTAPD_ACCEPT"; do
            [ -r "$_mf" ] || continue
            while IFS= read -r _ml || [ -n "$_ml" ]; do
                case "$_ml" in
                    '#'*) continue ;;
                esac
                _mm=${_ml%% *}
                _mm=${_mm%$'\r'}
                [ ${#_mm} -eq 17 ] || continue
                if [ "$_mf" = "$CL_HOSTAPD_DENY" ]; then
                    S_BLOCKED="$S_BLOCKED\"$_mm\","
                else
                    S_ALLOWED="$S_ALLOWED\"$_mm\","
                fi
            done < "$_mf"
        done
    fi
    S_BLOCKED=${S_BLOCKED%,}
    S_ALLOWED=${S_ALLOWED%,}
}

state_led() {
    # ★★ 2026-12-22 性能重构：8 次 $(cat sysfs) → 8 次内建 read（0 fork）。
    S_LED=""
    for _n in lte_green lte_red nr_green nr_red wifi_green wifi_red vbat_green vbat_red; do
        _rd "/sys/class/leds/$_n/brightness"
        case "$_RV" in 0|1) S_LED="$S_LED\"$_n\":$_RV," ;; esac
    done
    S_LED=${S_LED%,}
}

state_self() {
    _rd "$FYAPP_PID"
    case "$_RV" in ''|*[!0-9]*) S_PID=0 ;; *) S_PID=$_RV ;; esac
    # 【新机彻底替换适配】老机 fyapp 守护不再运行，实际守护是 sz50d.sh，
    # 它把 PID 写在 /tmp/sz50d.lock。fyapp.pid 缺失/失效时回退到这里，
    # 否则面板 state.pid=0 → 顶部显示「守护进程未运行」(假象)。
    case "$S_PID" in ''|*[!0-9]*) S_PID=0 ;; esac
    if [ "${S_PID:-0}" -le 0 ] || ! kill -0 "$S_PID" 2>/dev/null; then
        _rd /tmp/sz50d.lock
        _dpp=$_RV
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
    # ★★ 2026-12-22 性能重构：原来 tr/sed/head ×5 + 子壳 ≈ 17 fork/拍。
    #   改为内建 read 逐行读 device_id 文件 + 纯 shell 参数展开，0 fork 解析。
    DEV_ID=""
    DEV_IMEI=""
    _old_id=""
    _old_imei=""

    if [ -r "$DEVICE_ID_FILE" ]; then
        while IFS= read -r _l || [ -n "$_l" ]; do
            _l=${_l%$'\r'}
            case "$_l" in
                id=*)   _old_id=${_l#id=} ;;
                imei=*) _old_imei=${_l#imei=} ;;
            esac
        done < "$DEVICE_ID_FILE"
    fi
    DEV_ID=$_old_id
    DEV_IMEI=$_old_imei

    if [ -z "$DEV_ID" ] && [ -r /proc/cpuinfo ]; then
        while IFS= read -r _l; do
            case "$_l" in
                Serial*:*)
                    _l=${_l#*:}; _l=${_l//[[:space:]]/}
                    DEV_ID=$_l; break ;;
            esac
        done < /proc/cpuinfo
    fi
    # 2026-10-25: 部分批次 SoC 的 eFuse 没烧序列号，/proc/cpuinfo 里是
    # "0000000000000000" —— 它**非空**会被直接采纳，导致后面两个兜底永不生效，
    # 结果是这类机器共用一个全零 device_id（云端按 X-Device-Id 认设备时全撞车）。
    # 判据：去掉所有 '0' 后为空 = 纯零 = 没有唯一性，丢弃改用 wlan0 MAC。
    case "$DEV_ID" in
        '') ;;
        *) case "${DEV_ID//0/}" in '') DEV_ID="" ;; esac ;;
    esac
    if [ -z "$DEV_ID" ]; then
        _rd /sys/class/net/wlan0/address
        DEV_ID=${_RV//:/}; DEV_ID=${DEV_ID//[!0-9A-Za-z]/}
    fi
    [ -n "$DEV_ID" ] || { _rd /proc/sys/kernel/hostname; DEV_ID=$_RV; }

    # IMEI 每 5 分钟重取一次，改串后能自动跟上；时间戳放 /tmp，不磨损 flash
    # ★★ 2026-12-23 v3：date +%s 子壳 → _epoch_now（btime+uptime，0 fork）
    _epoch_now; _now=$_EP
    [ -n "$_now" ] || _now=0
    _rd "$DEVICE_IMEI_TS"
    _last=${_RV//[!0-9]/}
    [ -n "$_last" ] || _last=0
    if [ $((_now - _last)) -ge 300 ]; then
        _n=$(_atcmd 'AT+CGSN' 2>/dev/null | tr -dc '0-9
'              | sed -n 's/^\([0-9][0-9][0-9][0-9][0-9][0-9]*\)$/\1/p' | head -n 1)
        [ -n "$_n" ] && DEV_IMEI=$_n
        printf '%s' "$_now" > "$DEVICE_IMEI_TS" 2>/dev/null
    fi

    if [ -n "$DEV_ID" ] && { [ "$DEV_ID" != "$_old_id" ] || [ "$DEV_IMEI" != "$_old_imei" ]; }; then
        printf 'id=%s
imei=%s
' "$DEV_ID" "$DEV_IMEI" > "$DEVICE_ID_FILE" 2>/dev/null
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
    # ★★ 2026-12-23 v3：输入改用全局 _CF_IN，输出全局 _CF_OUT（0 子壳 fork）。
    #   兼容旧调用 _conn_fast "$json"：参数非空时仍从 $1 取输入，但仍只写 _CF_OUT
    #   （调用方已全部改为读 _CF_OUT）。原 $( ) 子壳在 fast 拍每 5s + 全量拍每 10s
    #   各 1 次，虽只 1 fork，但子壳会复制整个 shell 状态（state_collect 中变量多）。
    _json=$1
    [ -n "$_json" ] || _json=$_CF_IN
    _CF_OUT=""
    [ -n "$_json" ] || return 0

    # 蜂窝 IP（10.x / 11.x）：fib_trie "host LOCAL" 节点（0 fork，替代 ip -4 addr）
    # ★★ 2026-12-23 修：原 case 用 '  |-- '*（要求行首恰好 2 个空格），
    #   但设备 fib_trie 里 |-- 叶子行缩进是多级变长的（实测 8 空格
    #   "        |-- 10.73.37.162"），导致 _wanip 永远为空 →
    #   整个 ping 探针/失败计数/wan_data_heal 链路永不触发，面板假在线。
    #   改用 *'|-- '* 通配（与 state_net / net.sh _cell_ip_get 一致）。
    _wanip=""
    _curip=""
    while IFS= read -r _lt; do
        case "$_lt" in
            *'|-- '*)
                _curip=${_lt#*|-- }; _curip=${_curip%% *} ;;
            *'/32 host LOCAL'*)
                case "$_curip" in
                    10.*|11.*) _wanip=$_curip; break ;;
                esac
                ;;
        esac
    done < /proc/net/fib_trie

    # ★★ 2026-12-23 v4：有蜂窝 IP 时根本不走 ofono 注册态兜底，原来却每次先发
    #   2 条 dbus-send（GetDataCard + NetworkRegistration.GetProperties ≈ 4 fork/拍，
    #   fast 拍每 5s 一次 → 0.8 fork/s 纯浪费）。挪到 else 分支，只在不走 ping 时查。
    _aril=""; _ost=""
    _st=""
    if [ -n "$_wanip" ]; then
        _epoch_now; _pnow=$_EP
        # ★★ 2026-12-23 v7：去掉 mkdir/rmdir 互斥锁（2 fork/拍，每 5s 一次）。
        #   实际互斥靠时间戳限速：先写 ts 再探测，并发拍读到新 ts 即跳过。
        #   （原锁在 ping 前就已 rmdir，本就没有互斥作用，纯浪费 fork。）
        _probe_ts=""; read -r _probe_ts 2>/dev/null < /tmp/.fy_wan_probe_ts || :
        case "$_probe_ts" in ''|*[!0-9]*) _probe_ts=0 ;; esac
        if [ $((_pnow - _probe_ts)) -ge 3 ] 2>/dev/null; then
            printf '%s\n' "$_pnow" > /tmp/.fy_wan_probe_ts 2>/dev/null
            _do_probe=1
        else
            _do_probe=0
        fi
        if [ "$_do_probe" = "1" ]; then
            if ping -I "$_wanip" -c 1 -W 2 223.5.5.5 >/dev/null 2>&1                || ping -I "$_wanip" -c 1 -W 2 223.6.6.6 >/dev/null 2>&1; then
                _ok=1
            else
                _ok=0
            fi
            # ★★ 2026-12-24 P0：重建期宽限（net.sh wan_data_heal 写 /tmp/.fy_wan_grace=epoch 截止秒）
            _grace=""; read -r _grace 2>/dev/null < /tmp/.fy_wan_grace || :
            case "$_grace" in ''|*[!0-9]*) _grace=0 ;; esac
            if [ "$_ok" = 1 ]; then
                # ★★ 2026-12-24 P0：记录最近一次 ping 成功时间（供 net.sh wan_data_heal
                #   判断「最近 12s 内确实通过」→ 窗口期不清零时也不误触发射频重启）
                printf '%s\n' "$_pnow" > /tmp/.fy_wan_ok_ts 2>/dev/null
                # 15s 窗口式清零：距上次失败 >15s 才算真恢复（防一好一坏把计数清零）
                _fts=""; read -r _fts 2>/dev/null < /tmp/.fy_wan_fail_ts || :
                case "$_fts" in ''|*[!0-9]*) _fts=0 ;; esac
                if [ "$_fts" = 0 ] || [ $((_pnow - _fts)) -gt 15 ] 2>/dev/null; then
                    printf '0\n' > /tmp/.fy_wan_probe_fail 2>/dev/null
                    rm -f /tmp/.fy_wan_fail_ts /tmp/.fy_wan_dead 2>/dev/null
                fi
                _conn=2; _st=online
            elif [ "$_pnow" -lt "$_grace" ] 2>/dev/null; then
                # 宽限期内（射频重建中）：不累计失败、不判死
                _f=""; read -r _f 2>/dev/null < /tmp/.fy_wan_probe_fail || :
                case "$_f" in ''|*[!0-9]*) _f=0 ;; esac
                if [ "$_f" -ge 1 ]; then _conn=1; _st=searching; else _conn=2; _st=online; fi
            else
                _f=""; read -r _f 2>/dev/null < /tmp/.fy_wan_probe_fail || :
                case "$_f" in ''|*[!0-9]*) _f=0 ;; esac
                # 15s 窗口（/tmp/.fy_wan_fail_ts=窗口起点）：窗口外重新起算
                _fts=""; read -r _fts 2>/dev/null < /tmp/.fy_wan_fail_ts || :
                case "$_fts" in ''|*[!0-9]*) _fts=0 ;; esac
                if [ "$_fts" = 0 ] || [ $((_pnow - _fts)) -gt 15 ] 2>/dev/null; then
                    _f=0
                    printf '%s\n' "$_pnow" > /tmp/.fy_wan_fail_ts 2>/dev/null
                fi
                _f=$((_f + 1))
                printf '%s\n' "$_f" > /tmp/.fy_wan_probe_fail 2>/dev/null
                if [ "$_f" -ge 3 ]; then
                    _conn=0; _st="no-internet"
                    printf '%s\n' "$_pnow" > /tmp/.fy_wan_dead 2>/dev/null
                else
                    _conn=1; _st=searching
                fi
            fi
        else
            _f=""; read -r _f 2>/dev/null < /tmp/.fy_wan_probe_fail || :
            case "$_f" in ''|*[!0-9]*) _f=0 ;; esac
            _epoch_now; _pnow=$_EP
            _grace=""; read -r _grace 2>/dev/null < /tmp/.fy_wan_grace || :
            case "$_grace" in ''|*[!0-9]*) _grace=0 ;; esac
            if [ "$_pnow" -lt "$_grace" ] 2>/dev/null; then
                _conn=1; _st=searching
            elif [ "$_f" -ge 3 ]; then _conn=0; _st="no-internet"
            elif [ "$_f" -ge 1 ]; then _conn=1; _st=searching
            else _conn=2; _st=online; fi
        fi
    else
        # 无蜂窝IP：用 ofono 注册态兜底（这里才需要 dbus）
        _epoch_now; _pnow=$_EP
        _dvm --reply-timeout=2000 --dest=org.ofono / org.ofono.Manager.GetDataCard
        _dc=$_DBOUT
        case "$_dc" in
            *'"/ril_0"'*) _aril=/ril_0 ;;
            *'"/ril_1"'*) _aril=/ril_1 ;;
        esac
        if [ -n "$_aril" ]; then
            _dvm --reply-timeout=2000 --dest=org.ofono "$_aril" \
                org.ofono.NetworkRegistration.GetProperties
            _oreg=$_DBOUT
            case "$_oreg" in
                *'"Status"'*'string "registered"'*) _ost=registered ;;
                *'"Status"'*'string "searching"'*)  _ost=searching ;;
                *'"Status"'*'string "denied"'*)     _ost=denied ;;
                *) _ost=unknown ;;
            esac
        fi
        case "$_ost" in
            # ★★ 2026-12-24 P1：无蜂窝 IP 就是没有数据面，一律报 connected=0「未联网」。
            #   原 P0 把 registered/searching 报 connected=1，前端 conn===1 显示「已连接」，
            #   导致「无 IP + CGATT=0 + 无默认路由」时仍显示已连接的假在线；
            #   只有真正拿到蜂窝 IP、ping 通过后（上面 _wanip 分支）才报 online/已联网。
            registered|searching|*) _conn=0; _st=searching ;;
        esac
        # 无 IP 属重建期，保留失败计数（不强制清零，防一好一坏掩盖断网）
    fi
    [ -n "$_st" ] || return 0
    printf '%s' "$_conn" > /tmp/.fy_wan_conn 2>/dev/null

    # 改 JSON 文本（纯 shell 参数展开，0 fork；旧版用 sed 两次）
    # 注意：%%/# 的尾部不要再拼一遍字面量（拼了会残留在 _rest 里导致破 JSON）。
    Q='"'
    case "$_json" in
        *"\"connected\": "*)
            _pre=${_json%%"\"connected\": "*}
            _rest=${_json#*"\"connected\": "*}
            case "$_rest" in
                *,*) _json="$_pre\"connected\": $_conn,${_rest#*,}" ;;
            esac
            ;;
    esac
    case "$_json" in
        *"\"state\": \""*)
            _pre=${_json%%"\"state\": \""*}
            _rest=${_json#*"\"state\": \""*}
            case "$_rest" in
                *$Q*) _json="$_pre\"state\": \"${_st}${Q}${_rest#*$Q}" ;;
            esac
            ;;
    esac
    # ★ percent 不由 _conn_fast 改写：state_signal 已按 CESQ/RSRP 算好百分比
    #   （实测 dbm=-85 → 87%），ofono Strength(byte 44) 是另一套尺度，
    #   在 fast 拍里覆盖它会让面板信号格回退（实测 92→44）。
    _CF_OUT=$_json
    return 0
}
state_collect() {
    # ★ 2026-12-22：date +%s 子壳（6 fork/拍）→ /proc/stat btime + /proc/uptime 内建
    S_TS=0
    _tsb=0; while read -r _tsk _tsb _; do [ "$_tsk" = btime ] && break; _tsb=0; done < /proc/stat
    _tsu=0; IFS= read -r _tsu _ 2>/dev/null < /proc/uptime; _tsu=${_tsu%%.*}
    case "$_tsb$_tsu" in ''|*[!0-9]*) S_TS=0 ;; *) S_TS=$((_tsb + _tsu)) ;; esac

    # 信号段：fast 时从旧快照里整块搬过来（正则只截 "signal" 那一段，
    # 不会碰到别的块）。取不到（首轮 / 文件坏了 / 结构变了）就老老实实走 AT。
    _sig_json=""
    if [ "$1" = "fast" ] && [ -f "$STATE_JSON" ]; then
        # ★★ 2026-12-23 v3：sed 子壳（1 fork）→ 内建逐行截取（0 fork）
        _sig_json=""
        _in_sig=0
        while IFS= read -r _jl || [ -n "$_jl" ]; do
            if [ "$_in_sig" = 0 ]; then
                case "$_jl" in
                    '  "signal": {'*) _sig_json=$_jl; _in_sig=1 ;;
                esac
            else
                _sig_json="$_sig_json
$_jl"
                case "$_jl" in
                    '  },'*) break ;;
                esac
            fi
        done < "$STATE_JSON"
    fi
    if [ -z "$_sig_json" ]; then
        state_signal
        _state_signal_json
        _sig_json=$_SIG_JSON_OUT
        # ★★ 2026-12-20 修「联网状态显示错误」：
        #   state_signal 里的 connected 读 /tmp/.fy_wan_conn，而那个文件**只由
        #   _conn_fast 的 ping 探测写入**。新机 sz50d 架构只调 state_collect（全量），
        #   **从不调 fast 拍** → _conn_fast 永不执行 → /tmp/.fy_wan_conn 卡在陈旧值
        #   （实测 fail=2 残留导致 connected=0，而实际 ping 通、路由正常）。
        #   ★ 全量路径也跑一次 _conn_fast 刷新联网态（有 3s 限速，10s 全量拍真 ping）。
        #   老机 fyapp 主循环 fast/全量交替，这里重复调也只会被 3s 限速跳过，无副作用。
        _CF_IN=$_sig_json; _conn_fast
        [ -n "$_CF_OUT" ] && _sig_json="$_CF_OUT"
    else
        # fast 拍：联网态从 connman 实时重查，避免顶部显示10s前的历史状态
        _CF_IN=$_sig_json; _conn_fast
        [ -n "$_CF_OUT" ] && _sig_json="$_CF_OUT"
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
    # ★★ 2026-12-23 v3：原 cat heredoc（1 fork）+ $(hostname)（1 fork）+ 6 次
    #   $(_jesc ...) 子壳 → 内建 printf 写文件（0 fork）。hostname 从 /proc/sys/kernel/hostname 读。
    _hn=""; read -r _hn 2>/dev/null < /proc/sys/kernel/hostname || :
    _jescv "$_hn";       _jh=$_JESC
    _jescv "$DEV_ID";    _jid=$_JESC
    _jescv "$DEV_IMEI";  _jimei=$_JESC
    _jescv "$S_UP_IF";   _jupif=$_JESC
    _jescv "$S_TIF";     _jtif=$_JESC
    _jescv "$S_TNET";    _jtn=$_JESC
    printf '{\n  "ts": %s,\n  "host": "%s",\n  "device_id": "%s",\n  "imei": "%s",\n  "pid": %s,\n  "uptime": %s,\n%s\n  "power": {\n    "capacity": %s,\n    "status": "%s",\n    "charging": %s,\n    "voltage_mv": %s,\n    "current_ma": %s\n  },\n  "thermal": {\n    "soc_c": %s,\n    "battery_c": %s\n  },\n  "mem": {\n    "total_kb": %s,\n    "avail_kb": %s\n  },\n  "net": {\n    "uplink_if": "%s",\n    "uplink_ip": "%s",\n    "tether_if": "%s",\n    "tether_net": "%s",\n    "ip_forward": %s,\n    "forward_ok": %s,\n    "nat_ok": %s,\n    "ng_blocked": %s\n  },\n  "hotspot": {\n    "wifi_gen": "%s",\n    "ssid": "%s",\n    "passphrase": "%s",\n    "mode": "%s",\n    "protocol": "%s",\n    "channel": %s,\n    "bandwidth": %s,\n    "max_stations": %s,\n    "autostart": "%s",\n    "bridge_up": %s,\n    "ap_up": %s,\n    "wifi_up": %s\n  },\n  "traffic": {\n    "rx_today": %s,\n    "tx_today": %s,\n    "rx_month": %s,\n    "tx_month": %s,\n    "limit_gb": %s\n  },\n  "clients": [ %s ],\n  "client_count": %s,\n  "acl_mode": "%s",\n  "blocked": [ %s ],\n  "allowed": [ %s ],\n  "leds": { %s }\n}\n' \
        "$S_TS" "$_jh" "$_jid" "$_jimei" "$S_PID" "$S_UPTIME" "$_sig_json" \
        "$S_BATT" "$S_BATT_STATUS" "$S_CHARGING" "$((S_VOLT / 1000))" "$((S_CURR / 1000))" \
        "$S_T_SOC" "$S_T_BATT" \
        "$S_MEM_TOTAL" "$S_MEM_AVAIL" \
        "$_jupif" "$S_UP_IP" "$_jtif" "$_jtn" "$S_FWD" "$S_FWD_OK" "$S_NAT_OK" "$S_NG" \
        "$S_HS_GEN" "$S_HS_SSID" "$S_HS_PWD" "$S_HS_MODE" "$S_HS_PROTO" "$S_HS_CH" "$S_HS_BW" "$S_HS_MAX" "$S_HS_AUTOSTART" "$S_HS_UP" "$S_HS_AP" "$S_HS_WIFI" \
        "$S_RX_TODAY" "$S_TX_TODAY" "$S_RX_MONTH" "$S_TX_MONTH" "$S_TRAFFIC_LIMIT" \
        "$S_CLIENTS" "$S_CLI_COUNT" "$S_ACL_MODE" "$S_BLOCKED" "$S_ALLOWED" "$S_LED" \
        > "$_tmp" 2>/dev/null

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