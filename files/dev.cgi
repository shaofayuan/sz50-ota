#!/webui/busybox-aarch64 sh
# dev.cgi —— 展锐「8080 高级后台」的替代实现，直接集成在 192.168.0.1 的 /webui 上
#
# 为什么用查询串路由：
#   busybox httpd 只把 /webui/cgi-bin/ 下的可执行文件当 CGI，不支持路径路由，
#   所以 /webui/index.html 里 baseUrl 由 'http://<ip>:8080/' 改成
#   'http://<ip>/cgi-bin/dev.cgi?p='，其余 baseUrl + 'api/xxx' 的调用点原样可用。
#
# 路由：
#   GET  ?p=api/get/sysinfo        温度 / 电池 / 内存
#   GET  ?p=api/get/network        网络与基站信息（结果缓存 8s，避免面板轮询打满 AT 通道）
#   POST ?p=api/exec/atcmd         {"Method":"execat","Cmd":"AT+XX"}
#   GET  ?p=api/get/band/info      频段锁状态 + 设备支持的频段
#   POST ?p=api/set/band/lock      {"FDD_01":true,...}  按勾选锁频
#   GET  ?p=api/set/band/cleanlock 解除锁频（LTE 恢复全支持频段，NR 清空锁）
#
# 统一返回体（与 8080 一致）：{"Code":0,"Error":"","Data":...}
#
# 频段掩码编码（本机实测反解，详见 project_memory.md）：
#   LTE 读 at+splband=0，写 at+splband=1,<tdd49_64>,<tdd33_48>,<fdd17_32>,<fdd1_16>,0
#   LTE 支持 at+splband=5
#   NR  读 at+splband=3，写 at+splband=2,<b1>,0,<b3>,0
#   NR  支持 at+splband=4
#   频段 N -> bit (N-1)（按各自区段）只对 LTE 成立；
#   NR 的位序与频段号无关，见下方 bit_nr()（厂商 fyapp/ofono 双向标定）

PATH=/sbin:/usr/sbin:/bin:/usr/bin:$PATH
export PATH

# 功能完整的 busybox（httpd 自己就是这个），比系统 /bin/busybox 1.27.2 多不少东西
BB_FULL=/webui/busybox-aarch64

# ---------------- 运行模式 ----------------
# busybox httpd 调起时才有 REQUEST_METHOD；由 fyapp 守护进程驱动做常驻采集时没有，
# 此时 _out() 只吐 body、不吐 HTTP 头（stdout 由调用方丢弃）。
CGI_MODE=1
[ -n "$REQUEST_METHOD" ] || CGI_MODE=0

# httpd 的 CGI 环境很干净，atcmd 不一定在 PATH 里，显式定位
ATCMD=""
for _c in /sbin/atcmd /usr/sbin/atcmd /bin/atcmd /usr/bin/atcmd; do
    [ -x "$_c" ] && { ATCMD=$_c; break; }
done
[ -n "$ATCMD" ] || ATCMD=atcmd

NET_CACHE=/tmp/.devcg_net.json
NET_STAMP=/tmp/.devcg_net.ts
# 这个接口内部要串 8 条左右的 AT（CEREG/CSQ/C5GREG/CESQ/CGEQOSRDP/小区扫描/dbus 运营商），
# 单次冷算 1.2s、小区缓存热时 0.83s，所以缓存不能省。
# TTL 由 3s 放宽到 8s：快照现在由 fyapp 守护进程按 ~5s 节拍强制重算（见 __collect），
# 面板请求基本只做一次 cat；TTL 只要盖住采集节拍与抖动即可，偶尔算漏就自行冷算补上。
# ★ 2026-12-18 用户要求「网络信息不要显示旧数据」→ 从 6s 收到 3s：
#   切档/断网后最多 3s 就重算，不会长时间挂着过期频段/PCI。代价是冷算略增，
#   但采集快照几乎命中，实测影响很小。
NET_TTL=3

SIM_CACHE=/tmp/.devcg_sim.json
SIM_STAMP=/tmp/.devcg_sim.ts
# 双卡信息是最贵的读接口（实测 420~460 fork：两槽各串 Present/Modem.GetProperties/
# SimManager.GetProperties 三次 dbus + CIMI/CREG/CSQ/CNUM/制式 若干 AT）。
# 缓存 15s（约 1.5 倍采集节拍），理由同 NET_TTL。切卡/飞行/改串/网络模式等写操作
# 会主动删缓存，写后立刻能看到新值。
SIM_TTL=10
# 写操作后丢弃双卡缓存与网络缓存（这些写操作都会改变网络信息），面板立刻看到新值
_sim_cache_drop() { rm -f "$SIM_CACHE" "$SIM_STAMP" "$NET_CACHE" "$NET_STAMP" 2>/dev/null; }

# ★ 2026-12-18 软化失效（修「切换网络模式时 SIM 信息消失一会」）：
#   _sim_cache_drop 是硬删——删完之后重建一次要串十几条 AT，实测约 3s。
#   若前端正好在这 3s 内轮询（1s 一拍，必然命中），读到的是「没缓存 → 现算」，
#   而 modem 此时正在 CFUN 复位/重新搜网，AT 读卡大概率失败 → Present/CIMI/CCID
#   全空 → 面板上 SIM 信息整块消失，等搜网完成下一拍才恢复。
#   这正是用户反馈的现象：切网络模式后信息消失一会，刷新/有网才回来。
#   对策：写操作只把时间戳改旧（让缓存「过期但可读」），不删内容。
#   这样这 3s 窗口里前端仍拿到**上一拍的完整数据**，只是稍旧；等真值算出来再覆盖。
#   既不影响「写后看到新值」（TTL 立即过期，下一次请求就会重算），也不会有空窗。
_sim_cache_soft_drop() {
    _epoch_nowv; _sd=$_EPOCH
    if [ -f "$SIM_CACHE" ]; then
        # 回退 1 小时：远超 SIM_TTL(10s)，下次请求必定重算，但内容还在
        printf '%s' "$(( _sd - 3600 ))" > "$SIM_STAMP" 2>/dev/null
    fi
    if [ -f "$NET_CACHE" ]; then
        printf '%s' "$(( _sd - 3600 ))" > "$NET_STAMP" 2>/dev/null
    fi
}

# ★ 2026-12-17 写操作后统一失效所有只读快照缓存：SIM/NET/SYS 快照、锁小区列表缓存、
#   活动槽缓存、小区扫描缓存都在内。否则写完后轮询仍命中旧快照（6~10s TTL），
#   面板先显示「前一会的数据」，要过一阵或手动刷新才变。
_all_cache_drop() {
    rm -f "$SIM_CACHE" "$SIM_STAMP" "$NET_CACHE" "$NET_STAMP" \
          "$SYS_CACHE" "$SYS_STAMP" /tmp/.devcg_locks.json /tmp/.devcg_actslot \
          ${CELL_CACHE_PREFIX}_*.json ${CELL_STAMP_PREFIX}_* 2>/dev/null
}

# ★ 写操作返回后异步重采一次 /tmp/fyapp_state.json（fast 模式，sysfs/conf/客户端段，
#   不碰 AT 信号段，约 1.5s），让面板下一拍（~1s）就能看到新值，不再等守护 5s/10s
#   节拍或手动刷新。使用独立临时文件再原子 mv，避免与守护同时写 .tmp 互相覆盖。
_state_refresh_bg() {
    setsid sh -c '
        FYAPP_HOME=${FYAPP_HOME:-/home/root/fyapp}; export FYAPP_HOME
        . "$FYAPP_HOME/lib/common.sh" 2>/dev/null || exit 0
        for _m in net state led ledw clients hotspot web cloud task; do
            [ -f "$FYAPP_LIB/$_m.sh" ] && . "$FYAPP_LIB/$_m.sh"
        done
        _sj="/tmp/.devcg_state_refresh.$$"
        cp -f /tmp/fyapp_state.json "$_sj" 2>/dev/null
        STATE_JSON="$_sj"
        state_collect fast >/dev/null 2>&1
        [ -s "$_sj" ] && mv -f "$_sj" /tmp/fyapp_state.json 2>/dev/null
        rm -f "$_sj" "$_sj.tmp" "$_sj.lock" 2>/dev/null
    ' >/dev/null 2>&1 &
}

# 切卡进行中标记：api_set_sim_switch 要跑约 30s（让位 NR → 切数据卡 → 设自动 + 落定）。
#   ★ 这期间活动槽/档位是中间态（旧卡刚被压成「仅4G」以让出 NR），而 fyapp 守护进程的
#     常驻采集器（dev.cgi __collect sim，见下）会周期性调 api_get_sim 重算快照。若把
#     这个中间态写进 $SIM_CACHE，切完卡面板读到它 -> 先显示「仅4G」，下一拍采集才变回
#     「自动」——正是用户反馈的「切卡时网络模式跳 仅4G 然后又跳回 自动」。
#   ★ 对策：切卡期间既不读、也不写双卡快照；切完再删一次，保证面板读到的是切卡后的真值。
#   文件内容=开始时刻(epoch)，超过 180s 视为陈旧(进程被杀残留)自动失效，防止永久不吃缓存。
SWITCH_LOCK=/tmp/.devcg_sim_switching
_sim_switch_busy() {
    [ -f "$SWITCH_LOCK" ] || return 1
    _sb=""; read -r _sb 2>/dev/null < "$SWITCH_LOCK" || :
    case "$_sb" in ''|*[!0-9]*) rm -f "$SWITCH_LOCK"; return 1 ;; esac
    _epoch_nowv
    [ $(( _EPOCH - _sb )) -lt 180 ] 2>/dev/null
}
_sim_switch_begin() { _epoch_nowv; printf '%s' "$_EPOCH" > "$SWITCH_LOCK" 2>/dev/null; }
_sim_switch_end()   { rm -f "$SWITCH_LOCK"; _sim_cache_drop; }

SYS_CACHE=/tmp/.devcg_sys.json
SYS_STAMP=/tmp/.devcg_sys.ts
SYS_TTL=8

# ---- 常驻采集快照 ----
# 每次 CGI 请求 touch 一下 REQ_STAMP；fyapp 守护进程只在「最近 20s 内有人请求」
# 时才驱动 `dev.cgi __collect <kind>` 重算快照（见 lib/web.sh 的 web_collect）。
# 没人用面板时一拍都不采：设备只有 2 个核，无条件定时采集会把空闲 CPU 从 7%
# 推到 20% 以上，反而更费电更烫。
REQ_STAMP=/tmp/.devcg_lastreq
# 采集模式：强制跳过缓存读，保证每次都被真的重算
COLL_FORCE=0

# 命中新鲜快照则把整包 JSON 打到 stdout 并返回 0，否则返回 1（调用方自行冷算）。
# 采集器停了（面板关了）快照会越来越旧，超过 TTL 就回退现算，绝不给用户看陈旧数据。
# $1=快照文件 $2=时间戳文件 $3=陈旧上限(秒) $4=当前 epoch
_snap_get() {
    [ "$COLL_FORCE" = 1 ] && return 1
    [ -f "$1" ] || return 1
    _sg_ts=""
    read -r _sg_ts 2>/dev/null < "$2" || :
    case "$_sg_ts" in ''|*[!0-9]*) return 1 ;; esac
    [ $(( $4 - _sg_ts )) -lt "$3" ] 2>/dev/null || return 1
    cat "$1"
}
# $1=快照文件 $2=整包 JSON $3=时间戳文件
_snap_put() { printf '%s' "$2" > "$1"; _epoch_nowv; printf '%s' "$_EPOCH" > "$3"; }

# ★ 2026-12-23 v3：零 fork 取当前 epoch（原来 $(date +%s) 每次 1 fork，
#   api_network/api_get_state/_active_slot?/_snap_get 等每条请求都调）。
#   内核 /proc/stat 的 btime(开机 epoch) + /proc/uptime(秒.百分秒) = 当前 epoch。
#   每天重读一次 btime（_E_BT/_E_BTD），避免设备长时间运行漂移。
_E_BT=""; _E_BTD=""
_epoch_nowv() {
    _en_d=""; read -r _en_d _en_rest 2>/dev/null < /proc/uptime || :
    _en_d=${_en_d%%.*}
    case "$_en_d" in ''|*[!0-9]*) _EPOCH=$(date +%s); return 0 ;; esac
    if [ -z "$_E_BT" ] || [ "$_en_d" -lt "$_E_BTD" ] || [ $((_en_d - _E_BTD)) -ge 86400 ]; then
        _en_b=""
        while read -r _en_k _en_v _ 2>/dev/null; do
            [ "$_en_k" = "btime" ] && { _en_b=$_en_v; break; }
        done < /proc/stat
        case "$_en_b" in ''|*[!0-9]*) _EPOCH=$(date +%s); return 0 ;; esac
        _E_BT=$_en_b; _E_BTD=$_en_d
    fi
    _EPOCH=$((_E_BT + _en_d))
}
_epoch_now() { _epoch_nowv; printf '%s' "$_EPOCH"; }

# AT 快照纯 shell 解析（仿 state.sh _at_snap_load，0 fork）
# 结果放 _AS_TS/_AS_OK/_AS_NODE/_AS_CSQ/_AS_CEREG/_AS_CREG/_AS_CESQ/_AS_C5GREG/_AS_COPS
_as_snap_sigv() {
    _AS_OK=0; _AS_TS=0; _AS_NODE=""; _AS_CSQ=""; _AS_CEREG=""; _AS_CREG=""; _AS_CESQ=""
    read -r _AS_TS 2>/dev/null < /tmp/.at_snap_sig.ts || :
    case "$_AS_TS" in ''|*[!0-9]*) _AS_TS=0; return 1 ;; esac
    _as_raw=""
    read -r _as_raw 2>/dev/null < /tmp/.at_snap_sig.json || :
    [ -n "$_as_raw" ] || return 1
    _AS_OK=1
    case "$_as_raw" in
        *'"node":"'*) _as_t=${_as_raw#*'"node":"'}; _AS_NODE=${_as_t%%'"'*} ;;
    esac
    case "$_as_raw" in
        *'"Csq":"'*) _as_t=${_as_raw#*'"Csq":"'}; _AS_CSQ=${_as_t%%'","'*} ;;
        *'"Csq":'*)  _as_t=${_as_raw#*'"Csq":'};  _AS_CSQ=${_as_t%%,*} ;;
    esac
    _AS_CSQ=${_AS_CSQ//[!0-9]/}
    case "$_as_raw" in
        *'"Cereg":"'*) _as_t=${_as_raw#*'"Cereg":"'}; _AS_CEREG=${_as_t%%'","'*}; _AS_CEREG=${_AS_CEREG//\/} ;;
    esac
    case "$_as_raw" in
        *'"Creg":"'*) _as_t=${_as_raw#*'"Creg":"'}; _AS_CREG=${_as_t%%'","'*}; _AS_CREG=${_AS_CREG//\/} ;;
    esac
    case "$_as_raw" in
        *'"Cesq":"'*) _as_t=${_as_raw#*'"Cesq":"'}; _AS_CESQ=${_as_t%%'","'*}; _AS_CESQ=${_AS_CESQ//\/} ;;
    esac
    return 0
}
_as_snap_cellv() {
    _AS_C5GREG=""; _AS_COPS=""
    _as_raw=""
    read -r _as_raw 2>/dev/null < /tmp/.at_snap_cell.json || :
    [ -n "$_as_raw" ] || return 1
    case "$_as_raw" in
        *'"Cops":"'*)   _as_t=${_as_raw#*'"Cops":"'};   _AS_COPS=${_as_t%%'","'*}; _AS_COPS=${_AS_COPS//\/} ;;
    esac
    case "$_as_raw" in
        *'"C5greg":"'*) _as_t=${_as_raw#*'"C5greg":"'}; _AS_C5GREG=${_as_t%%'","'*}; _AS_C5GREG=${_AS_C5GREG//\/} ;;
    esac
    return 0
}

# ---------------- 基础工具 ----------------

# JSON 字符串转义
# AT 命令的返回体天然是多行文本（含裸换行/制表等控制字符），不转义直接塞进
# JSON 字符串会让前端 JSON.parse 报 "Bad control character in string literal"。
# 这里先把控制字符清理掉，再把换行统一还原成 \n 转义序列。
#
# 实测：这条管道（tr|tr|sed|awk）每次调用 fork 5 次，而一个 api/get/sim 要调它
# 26 次、api/get/network 要调 10 次，光转义就占掉整个接口 15%~25% 的 fork 数。
# 合进一个 awk 后降到 2 次（printf 子 shell + awk），实测 100 次调用 502 → 202 个
# 进程，输出逐字节一致（含引号/反斜杠/多行/控制字符用例）。
BS='\'
NL='\n'
_jesc() {
    # ★★ 2026-12-23 v3：原来 printf|awk = 2 fork/次（api/get/sim 调 26 次、network 10 次）。
    #   改纯 shell 参数展开（0 fork），输出与 awk 版逐字节一致（设备实测 13 用例）。
    #   busybox ash 注意：${x//pat/rep} 的 rep 里反斜杠不折叠 → 借变量 BS、NL。
    _j=$1
    _j=${_j//$'\r'/}
    case "$_j" in
        *[[:cntrl:]]*) _j=$(printf '%s' "$_j" | tr -d '\001-\011\013\014\016-\037') ;;
    esac
    _j=${_j//$BS/$BS$BS}
    _j=${_j//\"/\\\"}
    _j=${_j//$'\n'/$NL}
    printf '%s' "$_j"
}
# 零子壳版：结果放 _JE（调用点写 _jescv "$x"; ... "$_JE"）
_jescv() {
    _j=$1
    _j=${_j//$'\r'/}
    case "$_j" in
        *[[:cntrl:]]*) _j=$(printf '%s' "$_j" | tr -d '\001-\011\013\014\016-\037') ;;
    esac
    _j=${_j//$BS/$BS$BS}
    _j=${_j//\"/\\\"}
    _j=${_j//$'\n'/$NL}
    _JE=$_j
}

# 等后台子进程 $1 结束，最多约 4s。结束返回 0，超时返回 1。
#
# 为什么不是直接 `while kill -0; do sleep 0.02; done`：
# 本机 fork 一次 sleep 要 ~20ms（sleep 是外部命令，不是 shell 内建），而
# dbus-send / atcmd 实测 6~40ms 就返回——每次调用都要白等一整个 sleep。
# 一个接口要发十几到几十次这类调用（api/get/sim 约 27 次），这个「起步价」
# 累积起来就是秒级卡顿（实测：裸 dbus-send 6ms，加轮询后 50ms）。
# 改成先用 shell 内建的 kill -0 空转 500 圈（不 fork，几毫秒）——绝大多数
# 调用在这一步就结束了；跑到 500 圈还没完才退化成 sleep 轮询兜底，
# 4s 硬超时的语义不变（实测 200 次 GetProperties 由 50ms/次降到 15ms/次）。
_waitpid() {
    _i=0
    while [ "$_i" -lt 500 ]; do
        kill -0 "$1" 2>/dev/null || return 0
        _i=$((_i + 1))
    done
    # ★ 2026-12-22：兜底不能再 sleep 0.02（busybox 实际 1 秒！），改空转 + 少量大睡。
    #   空转 5000 圈约几十毫秒；仍未结束才按 1 秒粒度等，最多 4 轮（≈4s 硬超时不变）。
    _i=0
    while [ "$_i" -lt 5000 ]; do
        kill -0 "$1" 2>/dev/null || return 0
        _i=$((_i + 1))
    done
    _i=0
    while [ "$_i" -lt 4 ]; do
        kill -0 "$1" 2>/dev/null || return 0
        sleep 1
        _i=$((_i + 1))
    done
    return 1
}

# 带超时的 AT 指令（零子壳版：输出放 _ATXOUT）
_atxv() {
    _o=/tmp/.devcg_at.$$
    "$ATCMD" "$1" >"$_o" 2>&1 &
    _p=$!
    _waitpid "$_p" || kill "$_p" 2>/dev/null
    _ATXOUT=""
    while IFS= read -r _axl || [ -n "$_axl" ]; do
        _ATXOUT="${_ATXOUT}${_axl}"$'\n'
    done < "$_o" 2>/dev/null
    rm -f "$_o"
}
_atx() { _atxv "$1"; printf '%s' "$_ATXOUT"; }

# 取 AT 响应里某个 +XXX: 之后的第一行
_atval() {
    # ★ 2026-12-23 v3：原 `_atx|sed|sed|tr` = 4 fork；改内建解析（1 fork，仅 _atx）。
    _av_o=$(_atx "$1")
    _av_r=""
    while IFS= read -r _av_l; do
        case "$_av_l" in
            *"$2:"*)
                _av_l=${_av_l#*"$2:"}
                _av_l=${_av_l#"${_av_l%%[! ]*}"}
                _av_r=${_av_l%$'\r'}
                break
                ;;
        esac
    done <<EOF
$_av_o
EOF
    printf '%s' "$_av_r"
}
# 零子壳版：结果放 _ATV
_atvalv() {
    _atxv "$1"
    _ATV=""
    while IFS= read -r _av_l || [ -n "$_av_l" ]; do
        case "$_av_l" in
            *"$2:"*)
                _av_l=${_av_l#*"$2:"}
                _av_l=${_av_l#"${_av_l%%[! ]*}"}
                _ATV=${_av_l%$'\r'}
                break
                ;;
        esac
    done <<EOF
$_ATXOUT
EOF
}

_out() {
    # 采集模式（非 CGI）只吐 body，让调用方直接重定向丢弃/落盘
    if [ "$CGI_MODE" = 1 ]; then
        printf 'Content-Type: application/json; charset=utf-8\r\n'
        printf 'Cache-Control: no-store\r\n\r\n'
    fi
    printf '%s' "$1"
}
_ok()  { _out "{\"Code\":0,\"Error\":\"\",\"Data\":$1}"; }
_err() { _out "{\"Code\":$1,\"Error\":\"$(_jesc "$2")\",\"Data\":null}"; }

_read_body() {
    _n=${CONTENT_LENGTH:-0}
    [ -n "$_n" ] || _n=0
    [ "$_n" -gt 0 ] 2>/dev/null || return 0
    [ "$_n" -gt 16384 ] && _n=16384
    dd bs=1 count="$_n" 2>/dev/null
}

# 判断 POST 体里 "<key>":true
_has_true() {
    printf '%s' "$1" | grep -q "\"$2\"[[:space:]]*:[[:space:]]*true"
}

# ---------------- 温度 / 电池 ----------------

# ★ 2026-12-15：CPU 实时曲线专用接口。
#   独立于 api/get/sys（后者有 15s 快照缓存，做不了秒级曲线）。
#   用独立状态文件 /tmp/.devcg_cpu_live，避免干扰 sys 接口的 EMA 采样节奏。
api_get_cpu() {
    # ★ 2026-12-23 v3：原 awk×2（2 fork）+ /proc/stat 解析；改内建 read + 整数算术。
    _tt=0; _ii=0; _seen=0
    read -r _k _u _n _s _id _io _ir _si _st _g _gn 2>/dev/null < /proc/stat || :
    if [ "$_k" = "cpu" ]; then
        _tt=$(( ${_u:-0} + ${_n:-0} + ${_s:-0} + ${_id:-0} + ${_io:-0} + ${_ir:-0} + ${_si:-0} + ${_st:-0} + ${_g:-0} + ${_gn:-0} ))
        _ii=$(( ${_id:-0} + ${_io:-0} ))
        _seen=1
    fi
    [ "$_seen" = 1 ] || { _ok '{"Cpu":0}'; return 0; }
    _pt=0; _pi=0
    [ -f /tmp/.devcg_cpu_live ] && read -r _pt _pi < /tmp/.devcg_cpu_live
    _val=0
    if [ "$_tt" -gt "$_pt" ] 2>/dev/null; then
        # (d-i)*1000/d 取整 → 一位小数
        _d=$(( _tt - _pt )); _di=$(( (_tt - _pt) - (_ii - _pi) ))
        _val=$(( _di * 1000 / _d ))
        [ "$_val" -lt 0 ] && _val=0
        [ "$_val" -gt 1000 ] && _val=1000
        _val="$(( _val / 10 )).$(( _val % 10 ))"
    fi
    printf '%s %s' "$_tt" "$_ii" > /tmp/.devcg_cpu_live
    _ok "{\"Cpu\":$_val}"
}

api_sysinfo() {
    # CPU_TEMP：11 个 thermal zone 的毫摄氏度，顺序与 zone0..zone10 一致
    # THERMAL：同一批数据带 zone 名称，供「温度」页展示（CPU_TEMP 保持 8080 的数组契约）
    # ★ 2026-12-23 v3：thermal/battery 循环原来每文件 2 个 $(cat|tr) 子壳
    #   （11 zone × 2 + 28 属性 = 50 fork）；改内建 read + 参数展开（0 fork）。
    #   battery 属性名大写用 tr 统一一次? 仅做 key 名，这里用内建 case 小写转大写表。
    _t=""
    _th=""
    for _i in 0 1 2 3 4 5 6 7 8 9 10; do
        _v=""
        read -r _v 2>/dev/null < "/sys/class/thermal/thermal_zone$_i/temp" || :
        _v=${_v//[!0-9-]/}
        [ -n "$_v" ] || _v=0
        _n=""
        read -r _n 2>/dev/null < "/sys/class/thermal/thermal_zone$_i/type" || :
        _n=${_n//$'\r'/}
        _jescv "$_n"
        _t="$_t$_v,"
        _th="$_th{\"Name\":\"$_JE\",\"Temp\":$_v},"
    done
    _t=${_t%,}
    _th=${_th%,}

    _d="\"CPU_TEMP\":[$_t],\"THERMAL\":[$_th]"
    for _f in /sys/class/power_supply/battery/*; do
        [ -f "$_f" ] || continue
        _k=${_f##*/}
        case "$_k" in uevent|type) continue ;; esac
        _v=""
        read -r _v 2>/dev/null < "$_f" || :
        _v=${_v//$'\r'/}
        [ -n "$_v" ] || continue
        case "$_k" in
            capacity) _ku=CAPACITY ;;
            capacity_level) _ku=CAPACITY_LEVEL ;;
            charge_control_limit) _ku=CHARGE_CONTROL_LIMIT ;;
            charge_counter) _ku=CHARGE_COUNTER ;;
            charge_full) _ku=CHARGE_FULL ;;
            charge_full_design) _ku=CHARGE_FULL_DESIGN ;;
            constant_charge_current) _ku=CONSTANT_CHARGE_CURRENT ;;
            current_avg) _ku=CURRENT_AVG ;;
            current_max) _ku=CURRENT_MAX ;;
            current_now) _ku=CURRENT_NOW ;;
            cycle_count) _ku=CYCLE_COUNT ;;
            health) _ku=HEALTH ;;
            input_current_limit) _ku=INPUT_CURRENT_LIMIT ;;
            online) _ku=ONLINE ;;
            power) _ku=POWER ;;
            present) _ku=PRESENT ;;
            sprd_vote) _ku=SPRD_VOTE ;;
            status) _ku=STATUS ;;
            technology) _ku=TECHNOLOGY ;;
            temp) _ku=TEMP ;;
            time_to_full_now) _ku=TIME_TO_FULL_NOW ;;
            voltage_avg) _ku=VOLTAGE_AVG ;;
            voltage_max) _ku=VOLTAGE_MAX ;;
            voltage_max_design) _ku=VOLTAGE_MAX_DESIGN ;;
            voltage_now) _ku=VOLTAGE_NOW ;;
            *) _ku=$(printf '%s' "$_k" | tr 'a-z' 'A-Z') ;;
        esac
        case "$_v" in
            *[!0-9-]*) _jescv "$_v"; _d="$_d,\"POWER_SUPPLY_$_ku\":\"$_JE\"" ;;
            *)         _d="$_d,\"POWER_SUPPLY_$_ku\":$_v" ;;
        esac
    done

    _mt=""; _mf=""
    while read -r _mk _mv _mx 2>/dev/null || [ -n "$_mk" ]; do
        case "$_mk" in
            MemTotal:)     _mt=$(( ${_mv:-0} * 1024 )) ;;
            MemAvailable:) _mf=$(( ${_mv:-0} * 1024 )) ;;
        esac
    done < /proc/meminfo
    [ -n "$_mt" ] && _d="$_d,\"totalram\":$_mt"
    [ -n "$_mf" ] && _d="$_d,\"freeram\":$_mf"

    _ok "{$_d}"
}

# ---------------- 网络 / 基站 ----------------

# 注册状态码 -> 文字
_reg_textv() {
    case "$1" in
        0) _RT="未注册，未搜索" ;;
        1) _RT="已注册（本地网）" ;;
        2) _RT="已搜索，未注册" ;;
        3) _RT="注册被拒" ;;
        4) _RT="未知" ;;
        5) _RT="已注册（漫游）" ;;
        6) _RT="已注册（仅短信）" ;;
        8) _RT="已注册（厂商扩展码）" ;;
        "") _RT="--" ;;
        *) _RT="状态$1" ;;
    esac
}
_reg_text() { _reg_textv "$1"; printf '%s' "$_RT"; }

# MCCMNC -> 运营商名
# ★ 2026-12-15：补 46013（新机移动物联网卡实测PLMN，旧表没有→回退SPN显示"CMCC"）
_op_namev() {
    case "$1" in
        46000|46002|46004|46007|46008|46013|46014) _ON="中国移动" ;;
        46001|46006|46009) _ON="中国联通" ;;
        46003|46005|46011) _ON="中国电信" ;;
        46015) _ON="中国广电" ;;
        "") _ON="--" ;;
        *) _ON="$1" ;;
    esac
}
_op_name() { _op_namev "$1"; printf '%s' "$_ON"; }
# SPN英文名 -> 中文（PLMN未收录时的兜底，双保险）
_op_spn_cnv() {
    case "$1" in
        CMCC|"CHINA MOBILE"|"China Mobile"|"中国移动") _OSPN="中国移动" ;;
        "CHINA UNICOM"|"China Unicom"|"中国联通") _OSPN="中国联通" ;;
        "CHINA TELECOM"|"China Telecom"|"中国电信") _OSPN="中国电信" ;;
        *) _OSPN="$1" ;;
    esac
}
_op_spn_cn() { _op_spn_cnv "$1"; printf '%s' "$_OSPN"; }

# AcT -> 制式文案（3GPP TS 27.007 §7.3 <act>）
_act_textv() {
    case "$1" in
        0) _ACTT="GSM" ;;
        2) _ACTT="UTRAN" ;;
        3) _ACTT="EDGE" ;;
        7|9|10) _ACTT="LTE" ;;
        11|12) _ACTT="NR" ;;
        13) _ACTT="LTE+NR" ;;
        "") _ACTT="--" ;;
        *) _ACTT="ACT$1" ;;
    esac
}
_act_text() { _act_textv "$1"; printf '%s' "$_ACTT"; }

# act + NR 在线佐证 -> 面板制式 key（前端 TECH 表认 lte / nr5g / lte_nr / umts / gsm）
#   $1 = act（+CEREG? 上报，取不到时用 +COPS? 的 act）
#   $2 = +C5GREG? 的 stat（可空）
#   $3 = +CSCON? 的 access（可空）
#   $4 = 服务小区是不是 5G（1/空）
#
# 依据 3GPP TS 27.007 §7.3：
#   7 / 9  E-UTRAN                    -> 4G LTE
#   10     E-UTRA connected to 5GCN   -> 4G LTE（无线侧仍是 LTE）
#   11     NR connected to 5GCN       -> 5G NR（SA，纯 5G）
#   12     NG-RAN                     -> 5G NR
#   13     E-UTRA-NR dual connectivity-> 4G+5G（NSA/ENDC），但必须真有 NR 在线。
#
# 两条实测教训（都别再踩）：
# 1) 严禁用「C5GREG 已注册 + CEREG 已注册」判 ENDC。Unisoc 在 SA 下会把 5GS 注册
#    状态镜像到 +CEREG：本机纯 5G 时 +CEREG 与 +C5GREG 同时显示已注册、act 都是 11，
#    且 +CEREG 的 CI 就是 +C5GREG 那个 NR 小区 NCI 的低 28 位（同一个小区，没有 LTE
#    锚点）。按「双注册」判会把纯 5G 误报成 4G+5G。
# 2) act=13 只说明档位/能力选了 NSA，不等于 NR 真的在线：本机档位 131 在没有 NR
#    覆盖时 +CEREG 也报 13，而 C5GREG 未注册、CSCON access=7、小区扫描全 0，
#    实际跑的是 4G LTE，此时面板必须显示 4G。
_tech_keyv() {
    case "$1" in
        13)
            case "$2" in 1|5) _TK="lte_nr"; return ;; esac
            case "$3" in 8) _TK="lte_nr"; return ;; esac
            [ "$4" = 1 ] && { _TK="lte_nr"; return; }
            _TK="lte"
            ;;
        11|12) _TK="nr5g" ;;
        10|7|9) _TK="lte" ;;
        0|3) _TK="gsm" ;;
        2|4|5|6) _TK="umts" ;;
        *) _TK="unknown" ;;
    esac
}
_tech_key() { _tech_keyv "$1" "$2" "$3" "$4"; printf '%s' "$_TK"; }

# 制式 key -> 面板文案
_tech_labelv() {
    case "$1" in
        lte) _TL="LTE" ;;
        nr5g) _TL="5G NR" ;;
        lte_nr) _TL="4G+5G" ;;
        umts) _TL="3G" ;;
        gsm) _TL="2G" ;;
        *) _TL="--" ;;
    esac
}
_tech_label() { _tech_labelv "$1"; printf '%s' "$_TL"; }

# 签约信息：AT+CGEQOSRDP（3GPP 27.007 §10.1.23）
# 厂商 8080 后端用的就是这个命令（二进制里可见 CGEQOSRDP / Qci 字样）。
#
# 字段含义（3GPP 27.007 §10.1.23）：
#   <cid>,<QCI>,<DL_GBR>,<UL_GBR>,<DL_MBR>,<UL_MBR>,<DL_AMBR>,<UL_AMBR>
#     1     2     3        4        5       6        7        8
# 本机实测：+CGEQOSRDP: 1,8,0,0,0,0,500000,100000
#   → QCI=8，GBR/MBR 全 0，真正的「签约速率」在 7/8 的 APN-AMBR（500000/100000 kbps）。
# 原先读的是 5/6（MBR），在 NSA/非 GBR 承载下恒为 0，所以面板「签约速率」一直显示 0。
# 改为读 7/8：AMBR 是签约量（全网聚合上限），才是面板上「签约速率」该展示的值。
# 单位 kbps，面板按 /1000 显示成 Mbps。
_QOS_CACHE=/mnt/data/netenhance/qos.cache
_cgeqosrdpv() {
    # ★ 2026-12-23 v3b：结果放 _CQ（JSON），包装 _cgeqosrdp 保留给旧调用点。
    if [ -n "${1:-}" ]; then _slot=$1; else _active_slotv; _slot=$_ACT_SLOT; fi
    _atval_slotv "$_slot" 'AT+CEREG?' '+CEREG'
    _reg=$_ASV
    _oifs=$IFS; IFS=,
    set -- $_reg
    IFS=$_oifs
    _qs=${2:-}
    case "$_qs" in 1|5) ;; *) _CQ='{}'; return 0 ;; esac
    _q=''; _dl=''; _ul=''
    _qo=/tmp/.devcg_qos.$$
    _at_slot "$_slot" 'AT+CGEQOSRDP' > "$_qo" 2>/dev/null
    _line=""
    while IFS= read -r _l || [ -n "$_l" ]; do
        case "$_l" in
            *'+CGEQOSRDP:'*) _line=${_l#*'+CGEQOSRDP:'}; _line=${_line//$'\r'/}; _line=${_line//\"/}; _line=${_line// /}; break ;;
        esac
    done < "$_qo" 2>/dev/null
    rm -f "$_qo"
    if [ -n "$_line" ]; then
        _oifs=$IFS; IFS=,
        set -- $_line
        IFS=$_oifs
        if [ "$#" -ge 8 ]; then
            _q=${2:-}; _dl=${7:-}; _ul=${8:-}
            _q=${_q//[!0-9]/}; _dl=${_dl//[!0-9]/}; _ul=${_ul//[!0-9]/}
        fi
    fi
    if [ -n "$_q" ]; then
        printf '%s,%s,%s\n' "$_q" "${_dl:-0}" "${_ul:-0}" > "$_QOS_CACHE" 2>/dev/null
    else
        _cached=""
        read -r _cached 2>/dev/null < "$_QOS_CACHE" || :
        _cached=${_cached%$'\r'}
        case "$_cached" in
            *,*,*)
                _oifs=$IFS; IFS=,
                set -- $_cached
                IFS=$_oifs
                _q=${1:-}; _dl=${2:-}; _ul=${3:-}
                ;;
            *) _CQ='{}'; return 0 ;;
        esac
    fi
    [ -n "$_q" ] || { _CQ='{}'; return 0; }
    _CQ="{\"Qci\":${_q},\"DL\":${_dl:-0},\"UL\":${_ul:-0}}"
}
_cgeqosrdp() { _cgeqosrdpv "$1"; printf '%s' "$_CQ"; }

# CESQ 扩展信号（3GPP 27.007 §8.69）：fyapp 取 RSRP 用的就是 at+cesq。
# 回显 9 字段（后 3 个是 Unisoc 的 NR 扩展）：
#   rxlev,ber,rscp,ecno,LTE_rsrq,LTE_rsrp[,NR_ssrsrp,NR_ssrsrq,NR_sinr]
# 255 / 缺测 = 未知 -> null。换算：
#   LTE rsrp idx: -140+idx（0~97）；LTE rsrq idx: -19.5+idx/2（0~34）
#   NR  ss-rsrp : -156+idx（0~127）；NR ss-rsrq: -43+idx/2（0~98）；
#   NR  sinr    : -23 +idx/2（0~127）
# 之前记忆写「at+cesq 返回 error」是错误结论（实测只在切换瞬间偶发 error），
# 纯 LTE / ENDC / SA 态都能稳定回包，比 AT+CSQ 折算的虚高 dBm（CSQ42 -> -29）真实得多。
_cesq_vals() {
    # $1=内部槽号（默认当前活动槽）：CESQ 是每槽独立测量，必须发往活动槽
    _slot=${1:-$(_active_slot)}
    _l=$(_atval_slot "$_slot" 'at+cesq' '+CESQ')
    # ★ 2026-12-23 v3：原 awk×5 + cut×9（14 fork/次，api_network 每次必调）；
    #   改纯 shell 逗号切字段 + 内建 printf %.2f（bb ash printf 支持浮点，实测）。
    _oifs=$IFS; IFS=,
    set -- $_l
    IFS=$_oifs
    _n=$#
    _q=${5:-}; _r=${6:-}
    _nr=''; _nq=''; _ns=''
    if [ "$_n" -ge 9 ]; then
        _nr=${7:-}; _nq=${8:-}; _ns=${9:-}
    fi
    # 定点整数运算（值×2 存 _h，还原成两位小数），不 fork
    case "$_q"  in ''|255|*[!0-9]*) _cesq_q=null  ;; *) _fmt2 $(( -39 + _q )); _cesq_q=$_F2 ;; esac
    case "$_r"  in ''|255|*[!0-9]*) _cesq_r=null  ;; *) _fmt2 $(( (-140 + _r) * 2 )); _cesq_r=$_F2 ;; esac
    case "$_nr" in ''|255|*[!0-9]*) _cesq_nr=null ;; *) _fmt2 $(( (-156 + _nr) * 2 )); _cesq_nr=$_F2 ;; esac
    case "$_nq" in ''|255|*[!0-9]*) _cesq_nq=null ;; *) _fmt2 $(( -86 + _nq )); _cesq_nq=$_F2 ;; esac
    case "$_ns" in ''|255|*[!0-9]*) _cesq_ns=null ;; *) _fmt2 $(( -46 + _ns )); _cesq_ns=$_F2 ;; esac
}

# 定点数值→两位小数文本（$1 = 值×2 的整数），结果放 _F2（不 fork）
_fmt2() {
    _h=$1
    if [ "$_h" -lt 0 ]; then _sgn=-; _h=$(( -_h )); else _sgn=; fi
    _F2="${_sgn}$(( _h / 2 )).$(( (_h % 2) * 5 ))0"
}

api_network() {
    _epoch_nowv; _now=$_EPOCH
    _b=$(_snap_get "$NET_CACHE" "$NET_STAMP" "$NET_TTL" "$_now") && { _out "$_b"; return 0; }

    # 本接口所有 AT 读取都必须跟随「当前活动数据卡」对应的 ril。
    # /sbin/atcmd 写死了 /ril_0（内部卡槽1），当活动卡走的是另一个 ril（/ril_1）时，
    # 继续用 atcmd 就会读到另一张没注册的卡的 CEREG(stat=2) → 被下面判成「未注册」，
    # 整包制式/信号被清空，面板显示「无信号」（用户 2026-09-27 反馈「切到卡一无信号」）。
    # 实测两槽测量互相独立：同一时刻 /ril_0 CSQ=29、/ril_1 CSQ=37；
    # AT+SPQ4GNCELLEX 在 /ril_0 直接 error、在 /ril_1 才返回邻区表。
    # 所以先取活动槽，再一律用 _atval_slot / _at_slot 发往该槽的 ril。
    _active_slotv; _slot_now=$_ACT_SLOT

    # 优先 LTE/NR 的 CEREG，其次 GSM/UMTS 的 CGREG
    _atval_slotv "$_slot_now" 'AT+CEREG?' '+CEREG'; _cereg=$_ASV
    _atval_slotv "$_slot_now" 'AT+CGREG?' '+CGREG'; _cgreg=$_ASV
    _line=$_cereg
    [ -n "$_line" ] || _line=$_cgreg
    if [ -z "$_line" ]; then _atval_slotv "$_slot_now" 'AT+CREG?' '+CREG'; _line=$_ASV; fi

    # ★ 2026-12-23 v3b: 4×(printf|cut|tr) -> IFS=, 切字段 + 参数展开（0 fork）
    _oifs=$IFS; IFS=,
    set -- $_line
    IFS=$_oifs
    _stat=${2:-}; _stat=${_stat//[!0-9]/}
    _lac=${3:-}; _lac=${_lac//\"/}; _lac=${_lac// /}
    _ci=${4:-}; _ci=${_ci//\"/}; _ci=${_ci// /}
    _act=${5:-}; _act=${_act//[!0-9]/}

    # 运营商：本机固件的 AT+COPS? 不可用——实测恒返回 +COPS: 0,0,"s",11，
    # 第 3 字段（网络名/PLMN）是垃圾值 "s"，直接采信面板就显示「s」。
    # 改走 ofono 的 NetworkRegistration：MCC/MNC 是驻留网的 PLMN（本机 460/00），
    # 一次 GetProperties 同时拿到 PLMN、网络名（CMCC）和注册状态，省掉 AT 往返。
    # 只有 ofono 未就绪（取不到 MCC）时才退回 AT+COPS?。
    _ril_ofv "$_slot_now"
    _dbusv "$_RIL" org.ofono.NetworkRegistration.GetProperties; _regdump=$_DBOUT
    _prop_ofv "$_regdump" MobileCountryCode; _op=$_POV
    _prop_ofv "$_regdump" MobileNetworkCode; _op=$_op$_POV
    _prop_ofv "$_regdump" Name; _opofono=$_POV
    _prop_ofv "$_regdump" Status
    case "$_POV" in
        registered) _opstat=1 ;;
        roaming)    _opstat=5 ;;
        searching)  _opstat=2 ;;
        denied)     _opstat=3 ;;
        *)          _opstat=0 ;;
    esac
    # 未注册时 ofono 报的是「当前扫到/驻留过的网络」，不一定是本卡的网络：
    # 实测档位切到「仅5G」扫到电信 N78 时，NetworkRegistration 就报 460/11，
    # 面板会把中国移动的卡显示成「中国电信」（Status 还是 0）。所以只有真的
    # 注册上了（registered/roaming）才采信它，否则退回 SimManager 的归属 PLMN。
    case "$_opstat" in
        1|5) ;;
        *)   _op='' ;;
    esac
    if [ -z "$_op" ]; then
        _dbusv "$_RIL" org.ofono.SimManager.GetProperties; _simdump=$_DBOUT
        _prop_ofv "$_simdump" MobileCountryCode; _op=$_POV
        _prop_ofv "$_simdump" MobileNetworkCode; _op=$_op$_POV
        _prop_ofv "$_simdump" ServiceProviderName; _opofono=$_POV
    fi
    if [ -z "$_op" ]; then
        _atval_slotv "$_slot_now" 'AT+COPS?' '+COPS'; _cops=$_ASV
        _oifs=$IFS; IFS=,
        set -- $_cops
        IFS=$_oifs
        _op=${3:-}; _op=${_op//\"/}
        _opstat=${1:-}; _opstat=${_opstat//[!0-9]/}
    fi
    # PLMN 优先映射成中文名（46000 → 中国移动）；未收录的 PLMN 用 ofono 报的网络名兜底
    _op_namev "$_op"; _opname=$_ON
    if [ "$_opname" = "$_op" ] && [ -n "$_opofono" ]; then _op_spn_cnv "$_opofono"; _opname=$_OSPN; fi

    # ★ 2026-12-14 修「顶部与网络卡信号偶尔不同步」：
    #   本机 AT+CSQ 会返回非法值（实测 50~60，合法 0~31），旧代码只排 99，
    #   _dbm=-113+50*2=-13（荒谬）、_pct=100 封顶 —— 与顶部(state.sh 已修)不一致。
    #   真值用 CESQ 的 LTE Rsrp（与 state.sh、Signal.Rsrp 同源同算法）。
    #   CSQ 严格限 0~31，仅作 CESQ 不可测时兜底。
    _cesq_vals "$_slot_now"     # 先算 CESQ，下面 _dbm/_pct 用其 _cesq_r
    _atval_slotv "$_slot_now" 'AT+CSQ' '+CSQ'
    _oifs=$IFS; IFS=,
    set -- $_ASV
    IFS=$_oifs
    _csq=${1:-}; _csq=${_csq//[!0-9]/}
    case "$_csq" in ''|99|[3-9][2-9]|[1-9][0-9][0-9]*) _csq="" ;; esac
    # 2026-12-23 v3: 4 awk 子壳 -> 整数算术（dbm 向下取整，与 awk printf %d 一致）
    _dbm=null
    _pct=null
    if [ -n "$_cesq_r" ] && [ "$_cesq_r" != "null" ]; then
        _dbmi=${_cesq_r%%.*}
        # C printf %d / awk printf %d 对负小数向零截断：-99.00 -> -99；-99.50 -> -99
        _dbm=$_dbmi
        _pct=$(( (_dbm + 120) * 100 / 40 ))
        [ "$_pct" -lt 0 ] && _pct=0
        [ "$_pct" -gt 100 ] && _pct=100
    elif [ -n "$_csq" ]; then
        _dbm=$(( -113 + _csq * 2 ))
        _pct=$(( _csq * 100 / 31 ))
        [ "$_pct" -gt 100 ] && _pct=100
    fi

    # 服务小区（BAND / ARFCN / PCI / RSRP / RSRQ / SINR）：取自 _cells_json 的第一项，
    # 与「网络锁定」页邻区表里标 * 的那一行是同一份数据。_cells_json 里 NR 排在 4G 前面，
    # 所以有 NR 时第一项是 5G 小区，纯 LTE 时才是 4G 小区。
    _cells_jsonv "$_slot_now" 1; _cells=$_CJ
    _sc=""
    case "$_cells" in
        '[{'*) _sc=${_cells#'['}; _sc=${_sc%%'}'*}; _sc="$_sc}" ;;
    esac
    [ -n "$_sc" ] || _sc=null

    # 制式判定：按 +CEREG? 的 act 映射，act=13 再补一条「NR 真的在线」佐证。
    # 完整理由见 _tech_key 上方的注释。
    _atval_slotv "$_slot_now" 'AT+C5GREG?' '+C5GREG'
    _oifs=$IFS; IFS=,
    set -- $_ASV
    IFS=$_oifs
    _nrstat=${2:-}; _nrstat=${_nrstat//[!0-9]/}
    _has5g=0
    case "$_sc" in *'"Network":"5G"'*) _has5g=1 ;; esac
    _csacc=""
    if [ "$_act" = 13 ] && [ "$_has5g" = 0 ]; then
        case "$_nrstat" in
            1|5) ;;
            *) _cscon_accessv "$_slot_now"; _csacc=$_CA ;;
        esac
    fi
    _tech_keyv "$_act" "$_nrstat" "$_csacc" "$_has5g"; _tech=$_TK
    # act 取不到（无卡 / 未注册）时退回 NR 证据：C5GREG 已注册或服务小区是 5G
    if [ "$_tech" = "unknown" ]; then
        case "$_nrstat" in
            1|5) _tech="nr5g" ;;
            *) [ "$_has5g" = 1 ] && _tech="nr5g" ;;
        esac
    fi
    # 无卡 / 未注册时 act、LAC/CI、运营商、信号全是 modem 残值：实测无卡时 CEREG 报
    # stat=8，但 act 仍是上次注册的 11、运营商仍报"中国移动 46000"、NR 信号仍有值，
    # 面板于是"没插卡却显示运营商/频段/信号/已注册"（2026-09-23 用户反馈）。
    # 判据双保险，任一成立即按「未连接」出数、清空全部网络字段：
    #   ① 两槽 SimManager Present 皆 false（无卡，最硬的判据）；
    #   ② stat 非 1/5 且非空（有卡但未注册 / 搜网中）。
    # stat 读空（AT 偶发失败）且确有卡时不动，维持原值防面板闪断。
    _dbus_propv /ril_0 org.ofono.SimManager Present; _p0=$_DPV
    _dbus_propv /ril_1 org.ofono.SimManager Present; _p1=$_DPV
    _no_sim=0
    { [ "$_p0" = "true" ] || [ "$_p1" = "true" ]; } || _no_sim=1
    _no_net=$_no_sim
    case "$_stat" in
        1|5) ;;
        "") ;;
        *) _no_net=1 ;;
    esac
    if [ "$_no_net" = 1 ]; then
        _tech="unknown"; _sc=null
        _lac=""; _ci=""; _act=""
        # 运营商只有"真无卡"才清空：有卡未注册时 SimManager 的 SPN 是卡里读出来的
        # 真实归属运营商（不是残值），显示它 + "搜索中"状态是正确信息。
        if [ "$_no_sim" = 1 ]; then
            _opname=""; _op=""; _opstat=0
            # 无卡：注册状态也归零（stat=8 会被文案说成"已注册"，误导）
            _stat=0
        fi
    fi

    # 4G 腿参数（BAND / PCI / ARFCN）：取 _cells_json 里第一个 4G 项。
    # 纯 LTE 时它就是服务小区——前端 lteBand/ltePci/lteArfcn 只读 Anchor，
    # 所以纯 LTE 也必须填，否则 4G 的 BAND/PCI/ARFCN 会一直是 '--'；
    # ENDC 时它是 LTE 锚点。SA / 未注册时没有 4G 腿，保持 null。
    # （旧版这里只 dump AT+SPENGMD=0,14,1 攒证据：实测纯 LTE 下全 0、ENDC 下字段无法标定，
    #   已由 AT+SPQ4GNCELLEX=4,4 取代。）
    _anchor=null
    case "$_tech" in
        lte|lte_nr)
            # ★ 2026-12-23 v3b: grep|sed + printf|sed（4 fork）-> 纯 shell 截取首个 4G 项 + 补 B 前缀
            case "$_cells" in
                *'{"Network":"4G"'*)
                    _a=${_cells#*'{"Network":"4G"'}
                    _a='{"Network":"4G"'"${_a%%'}'*}"}
                    case "$_a" in
                        *'"Band":"'*)
                            _ap=${_a%%'"Band":"'*}
                            _aq=${_a#*'"Band":"'}
                            _av=${_aq%%'"'*}
                            _ar=${_aq#*'"'}
                            case "$_av" in
                                ''|*[!0-9]*) ;;
                                *) _a="${_ap}\"Band\":\"B${_av}\"${_ar}" ;;
                            esac
                            ;;
                    esac
                    _anchor=$_a
                    ;;
            esac
            ;;
    esac

    _cgeqosrdpv "$_slot_now"; _cq=$_CQ
    # ★ 2026-12-23 v3b: printf 子壳 -> 字符串拼接（0 fork）
    _data='{"Network":[],"Technology":"'"$_tech"'","Cgeqosrdp":'"$_cq"',"ServingCell":'"$_sc"',"Anchor":'"$_anchor"','
    _reg_textv "${_stat:-0}"; _jescv "$_RT"; _j_rt=$_JE
    _jescv "$_lac"; _j_lac=$_JE
    _jescv "$_ci"; _j_ci=$_JE
    _act_textv "$_act"; _jescv "$_ACTT"; _actt=$_JE
    _data="$_data\"Reg\":{\"Status\":${_stat:-0},\"StatusText\":\"$_j_rt\",\"Lac\":\"$_j_lac\",\"Ci\":\"$_j_ci\",\"Act\":\"${_act:-}\",\"ActText\":\"$_actt\"},"
    # 未连接（无卡/未注册）时 CESQ/CSQ 同样是残值（实测无卡 NrRsrp=-91、Sinr=12.5），
    # 信号字段整体置 null，面板显示 --。
    if [ "$_no_net" = 1 ]; then
        _csq=99; _dbm=null; _pct=null
        _cesq_r=null; _cesq_q=null; _cesq_nr=null; _cesq_nq=null; _cesq_ns=null
    fi
    _data="$_data\"Signal\":{\"Csq\":${_csq:-0},\"Dbm\":$_dbm,\"Percent\":$_pct,\"Rsrp\":$_cesq_r,\"Rsrq\":$_cesq_q,\"NrRsrp\":$_cesq_nr,\"NrRsrq\":$_cesq_nq,\"NrSinr\":$_cesq_ns},"
    _jescv "$_opname"; _j_opn=$_JE
    _jescv "$_op"; _j_pl=$_JE
    _data="$_data\"Operator\":{\"Name\":\"$_j_opn\",\"Plmn\":\"$_j_pl\",\"Status\":${_opstat:-0}}}"

    # ★★ 2026-12-18 用户明确要求：「网络信息的数据都不要显示旧数据」。
    #   原来这里采到空（ServingCell=null，即本次 AT 失败/切档中）会**直接返回
    #   上一次的缓存快照**，于是面板一直挂着切档前/断网前的频段、PCI、ARFCN，
    #   看起来像"网络信息是好的"，实际是过期值 —— 这正是用户看到的现象。
    #   现在改为：采不到就**如实返回空**（不落缓存、不沿用旧值），前端显示 '--'。
    #   SIM 卡信息是另一回事（用户允许保留旧值），走的是 api/get/sim 那条路径，
    #   那边仍用 _sim_cache_soft_drop 保留内容，不受此处影响。
    case "$_data" in
        *'"ServingCell":null'*)
            # 不写缓存、不回退旧缓存：直接把本次的"空"如实吐出去
            _body="{\"Code\":0,\"Error\":\"\",\"Data\":$_data}"
            rm -f "$NET_CACHE" "$NET_STAMP" 2>/dev/null
            _out "$_body"
            return 0
            ;;
    esac
    _body="{\"Code\":0,\"Error\":\"\",\"Data\":$_data}"
    printf '%s' "$_body" > "$NET_CACHE"
    printf '%s' "$_now" > "$NET_STAMP"
    _out "$_body"
}


# ---------------- OTA 更新（云端固件升级）----------------
OTA_SH=/home/root/fyapp/ota.sh
OTA_CONF=/home/root/fyapp/ota.conf

api_update_url() {
    # ★ 2026-12-16 双源：Gitee 主(国内快) / GitHub 备，ota.sh 内部自动切换
    _u=$(sed -n 's/^[[:space:]]*update_url_gitee[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '\r')
    [ -n "$_u" ] || _u=$(sed -n 's/^[[:space:]]*update_url[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '\r')
    printf '%s' "$_u"
}
# ★ 2026-12-16：双下载通道（Gitee主 / GitHub备），供更新对话框选择
api_update_sources() {
    _g=$(sed -n 's/^[[:space:]]*update_url_gitee[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '\r')
    _h=$(sed -n 's/^[[:space:]]*update_url[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '\r')
    _mf=$(sed -n 's/^[[:space:]]*manifest[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '\r')
    _ok "{\"gitee\":\"$(_jesc "$_g")\",\"github\":\"$(_jesc "$_h")\",\"manifest\":\"$(_jesc "$_mf")\"}"
}

# ★ 2026-12-16 二次修：check 必须异步。
#   v1.5.38 改用 raw.githubusercontent.com 小清单，但设备网络(移动/电信)普遍
#   解析/连接失败 → 两网都"无法连接服务器"。改回 codeload(已验证两网可达)，
#   但后台跑避免 CGI 超时(同步下载0.68MB在慢卡会超httpd时限→Failed to fetch)。
api_update_check() {
    _u=$(api_update_url)
    # ★ 2026-12-16：前端指定通道时只校验该源（单源模式），避免双通道都校验
    _ab=$(_read_body)
    _ub=$(printf '%s' "$_ab" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _single=0
    case "$_ub" in
        https://gitee.com/*|https://github.com/*|https://codeload.github.com/*)
            _u="$_ub"; _single=1 ;;
    esac
    [ -n "$_u" ] || { _err 1001 "未配置更新地址"; return 0; }
    [ -x "$OTA_SH" ] || { _err 1002 "设备缺少 ota.sh"; return 0; }
    rm -f /mnt/userdata/ota.check.done /mnt/userdata/ota.check.result 2>/dev/null
    : > /mnt/userdata/ota.check.done 2>/dev/null
    date +%s > /mnt/userdata/ota.check.start 2>/dev/null
    setsid /bin/sh -c '[ "$5" = "1" ] && export OTA_SINGLE=1; "$1" check "$2" > "$3" 2>&1; echo $? > "$4"' \
        sh "$OTA_SH" "$_u" /mnt/userdata/ota.check.result /mnt/userdata/ota.check.done "$_single" \
        >/dev/null 2>&1 </dev/null &
    _res 0 "已开始检查"
}

# 检查更新结果（前端轮询）
api_update_checkresult() {
    _done=$(cat /mnt/userdata/ota.check.done 2>/dev/null)
    case "$_done" in
        0|1) ;;
        *) _ok '{"state":"running"}'; return 0 ;;
    esac
    _r=$(cat /mnt/userdata/ota.check.result 2>/dev/null)
    _remote=$(printf '%s' "$_r" | grep -m1 '远程版本=' | awk '{print $1}' | cut -d= -f2)
    _note=$(printf '%s' "$_r" | grep -m1 '说明=' | sed 's/^说明=//' | tr -d '\r')
    _local=$(printf '%s' "$_r" | grep -m1 '本地版本=' | sed 's/^本地版本=//' | tr -d '\r')
    _total=$(printf '%s' "$_r" | grep -m1 '远程版本=' | sed 's/.*文件数=//' | awk '{print $1}' | tr -dc '0-9')
    [ -n "$_total" ] || _total=0
    printf '%s' "$_total" > /mnt/userdata/ota.total 2>/dev/null
    if [ "$_done" != "0" ] || [ -z "$_remote" ]; then
        # ★ 带出后端日志尾部，区分"网络超时/HTTP错误/解析失败"，不再笼统报错
        _why=$(printf '%s' "$_r" | grep -iE '失败|错误|error|超时|timeout|curl|下载|curl:' | tail -n2 | tr '\n' ' ' | cut -c1-120)
        [ -z "$_why" ] && _why="下载超时或网络不可达"
        _ok "{\"state\":\"failed\",\"msg\":\"$(_jesc "$_why")\"}"
        return 0
    fi
    _has=0
    if [ -z "$_local" ] || [ "$_local" = "(未记录)" ] || [ "$_remote" != "$_local" ]; then _has=1; fi
    _ok "{\"state\":\"success\",\"remote\":\"$(_jesc "$_remote")\",\"note\":\"$(_jesc "$_note")\",\"hasUpdate\":$_has,\"local\":\"$(_jesc "$_local")\"}"
}

api_update_apply() {
    _u=$(api_update_url)
    # ★ 2026-12-16：允许前端指定下载通道(url参数)。白名单校验防注入：
    #   只接受 gitee.com / github.com / codeload.github.com 的 https URL。
    _ab=$(_read_body)
    _ub=$(printf '%s' "$_ab" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    case "$_ub" in
        https://gitee.com/*|https://github.com/*|https://codeload.github.com/*|https://raw.githubusercontent.com/*)
            _u="$_ub" ;;
        '') ;;
        *) _err 1001 "非法下载源"; return 0 ;;
    esac
    [ -n "$_u" ] || { _err 1001 "未配置更新地址"; return 0; }
    [ -x "$OTA_SH" ] || { _err 1002 "设备缺少 ota.sh"; return 0; }
    # ★ 2026-12-14 修：防重复——ota.run 存在说明已有升级在跑，拒绝再启动第二个，
    #   避免多进程同时下载/覆盖导致状态错乱、反复重启。
    #   （残留的假 run 由 status 的 180s 超时检测清理）
    if [ -f /mnt/userdata/ota.run ]; then
        # ★ 2026-12-14 修：只有"新鲜"的升级(ota.start 在180s内)才算真在跑、拒绝重复。
        #   ota.start 不存在或过期 = 残留的假 run（重启/崩溃遗留），必须允许重新升级，
        #   否则用户永远卡在假running、无法自救（之前只看 run+done 就误锁死）。
        _stamp=$(cat /mnt/userdata/ota.start 2>/dev/null)
        case "$_stamp" in ''|*[!0-9]*) _stamp=0 ;; esac
        _epoch_nowv; _age=$(( _EPOCH - _stamp ))
        if [ "$_stamp" -gt 0 ] && [ "$_age" -lt 180 ]; then
            _ok '{"ok":false,"msg":"升级已在进行中，请勿重复点击"}'; return 0
        fi
        # 残留：清掉再继续
        rm -f /mnt/userdata/ota.run 2>/dev/null
    fi
    # ★ 自举引导：旧版 ota.sh 禁止更新自身(*/ota.sh)，会导致清单含 ota.sh 时升级中断。
    #   dev.cgi 本身可 OTA 更新，由它负责在升级前就地解除该禁令——
    #   这样无论设备上是哪版 ota.sh，都不再需要手动 push 引导。
    if grep -q '\*/ota.sh|' "$OTA_SH" 2>/dev/null; then
        mount -o remount,rw / 2>/dev/null
        sed -i 's|\*/ota\.sh|/dev/|' "$OTA_SH" 2>/dev/null
        chmod 755 "$OTA_SH" 2>/dev/null
    fi
    rm -f /mnt/userdata/ota.done /mnt/userdata/ota.rebooted 2>/dev/null
    echo 0 > /mnt/userdata/ota.progress 2>/dev/null
    : > /mnt/userdata/ota.run 2>/dev/null
    date +%s > /mnt/userdata/ota.start 2>/dev/null
    : > /mnt/userdata/ota.log 2>/dev/null
    setsid /bin/sh -c '"$1" apply "$2" >/dev/null 2>&1; echo $? > /mnt/userdata/ota.done; rm -f /mnt/userdata/ota.run' \
        sh "$OTA_SH" "$_u" >/dev/null 2>&1 </dev/null &
    _res 0 "已开始更新"
}
api_update_rollback() {
    [ -x "$OTA_SH" ] || { _err 1002 "设备缺少 ota.sh"; return 0; }
    rm -f /mnt/userdata/ota.done 2>/dev/null
    setsid /bin/sh -c '"$1" rollback >/dev/null 2>&1; echo $? > /mnt/userdata/ota.done'         sh "$OTA_SH" >/dev/null 2>&1 </dev/null &
    _res 0 "已开始回滚, 请用 update/status 查看进度"
}
api_update_status() {
    _log=""
    [ -f /mnt/userdata/ota.log ] && _log=$(tail -n 12 /mnt/userdata/ota.log 2>/dev/null | tr '\n' '|')
    _done=$(cat /mnt/userdata/ota.done 2>/dev/null)
    if [ -f /mnt/userdata/ota.run ]; then
        # ★ 2026-12-14 修：设备重启后 ota.run 会残留（apply 写了 run 但被重启打断），
        #   旧逻辑只看 run 存在就判 running → 永远转圈。
        #   加超时：ota.log 最后更新超过 180s 视为残留，清理并判 failed。
        _epoch_nowv; _now=$_EPOCH
        # busybox stat 无 -c %Y，改读 apply 启动时写的纯数字时间戳文件。
        # ★ ota.start 不存在 = 旧版遗留的残留 run（旧apply没写时间戳）→ 直接判残留。
        _lm=$(cat /mnt/userdata/ota.start 2>/dev/null)
        case "$_lm" in ''|*[!0-9]*) _lm=0 ;; esac
        if [ "$_lm" -eq 0 ] || [ $(( _now - _lm )) -gt 180 ]; then
            rm -f /mnt/userdata/ota.run 2>/dev/null
            echo 1 > /mnt/userdata/ota.done 2>/dev/null
            _done=1
            _st=failed
        else
            _st=running
        fi
    else
        case "$_done" in
            0) _st=success ;;
            '') _st=idle ;;
            *)  _st=failed ;;
        esac
    fi
    # 进度百分比：直接读 ota.sh 实时写入的进度文件（真实反映各阶段）
    _pct=$(cat /mnt/userdata/ota.progress 2>/dev/null)
    case "$_pct" in ''|*[!0-9]*) _pct=0 ;; esac
    [ "$_pct" -gt 100 ] 2>/dev/null && _pct=100
    [ "$_st" = success ] && _pct=100
    # 升级成功后自动重启（延迟 4s 让前端看到"升级完成"，flag 防重复）
    if [ "$_st" = success ] && [ ! -f /mnt/userdata/ota.rebooted ]; then
        : > /mnt/userdata/ota.rebooted 2>/dev/null
        (sleep 4; sync; /sbin/reboot >/dev/null 2>&1) >/dev/null 2>&1 &
    fi
    _ok "{\"state\":\"$_st\",\"progress\":$_pct,\"log\":\"$(_jesc "$_log")\"}"
}

# ---------------- AT 指令 ----------------

api_atcmd() {
    _body=$(_read_body)
    # AT 指令自带引号时（改串用的 AT+SPIMEI=0,"<IMEI>"），JSON 里是 \"
    # 直接按 "\([^"]*\)" 取会在第一个引号处截断，只剩 AT+SPIMEI=0,\，
    # 送到 modem 就是 error。所以先把 \" 换成占位符，取值后再还原。
    _q=$(printf '\001')
    _body=$(printf '%s' "$_body" | sed "s/\\\\\"/$_q/g")
    _cmd=$(printf '%s' "$_body" | sed -n 's/.*"Cmd"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _cmd=$(printf '%s' "$_cmd" | sed "s/$_q/\"/g")
    [ -n "$_cmd" ] || _cmd=$(printf '%s' "$QUERY_STRING" | sed -n 's/.*[?&]cmd=\([^&]*\).*/\1/p')
    if [ -z "$_cmd" ]; then
        _err 1001 "缺少 Cmd 参数"
        return 0
    fi
    case "$_cmd" in
        AT*|at*) ;;
        *) _err 1002 "只允许 AT 指令"; return 0 ;;
    esac

    # 卡槽：可选 Slot=1|2，默认 1。入参是对外槽号，与内部槽号一致（见 _ext_slot），
    # 再走 _at_slot（内部 _ril_of 映射内部槽→ril）：卡槽1 走 /ril_0（与 atcmd 等价），
    # 卡槽2 必须走 /ril_1，见 _at_slot。
    _slot=$(printf '%s' "$_body" | sed -n 's/.*"Slot"[[:space:]]*:[[:space:]]*\([12]\).*/\1/p' | sed -n '1p')
    [ -n "$_slot" ] || _slot=$(printf '%s' "$QUERY_STRING" | sed -n 's/.*[?&]slot=\([12]\).*/\1/p' | sed -n '1p')
    [ -n "$_slot" ] || _slot=1
    _r=$(_at_slot "$(_ext_slot "$_slot")" "$_cmd")
    # 改串写成功后同步厂商配置，否则「设备信息」两行读不到新值（见 _sync_imei_cfg）
    case "$_r" in
        *OK*) _sync_imei_cfg "$_cmd" ;;
    esac
    _ok "\"$(_jesc "$_r")\""
}

# ---------------- 频段锁 ----------------

# LTE 掩码位（本机实测：频段 N -> bit (N-1)，按区段各自计数）
#
# 结果写进 _fl / _bi（区段号 / 段内位号），不再 echo。
# 原来用 _p=$(bit_lte "$_k") 取值，每个频段都要 fork 一个子 shell；
# 一次 band/info 要算 4 遍掩码、每遍 21 个频段，就是 84 个进程，
# 实测占了该接口 ~800ms 的大头。改成直接写变量后不再 fork。
# 认不出的 key 会留下 _fl=0，调用方据此跳过。
bit_lte() {
    _fl=0; _bi=0
    case "$1" in
        TDD_41) _fl=2; _bi=8 ;;
        TDD_40) _fl=2; _bi=7 ;;
        TDD_39) _fl=2; _bi=6 ;;
        TDD_38) _fl=2; _bi=5 ;;
        TDD_34) _fl=2; _bi=1 ;;
        FDD_28) _fl=3; _bi=11 ;;
        FDD_20) _fl=3; _bi=3 ;;
        FDD_08) _fl=4; _bi=7 ;;
        FDD_07) _fl=4; _bi=6 ;;
        FDD_05) _fl=4; _bi=4 ;;
        FDD_03) _fl=4; _bi=2 ;;
        FDD_02) _fl=4; _bi=1 ;;
        FDD_01) _fl=4; _bi=0 ;;
    esac
}

# NR 掩码位（位序非按频段号连续，且与 LTE 的「band-1」规则完全不同）
#
# 权威来源一：厂商 fyapp.bin 的 at_band_nr_lock(arg0→f1, arg1→f3) 三个频段函数
#   at_band_n1_only  → at_band_nr_lock(1,   0)    ⇒ n1  = f1:0
#   at_band_n41_only → at_band_nr_lock(0,   0x10) ⇒ n41 = f3:4
#   at_band_n78_only → at_band_nr_lock(0,   0x200)⇒ n78 = f3:9
# 权威来源二：ofono RadioSettings.GetBandInfo 的 SupportedNR/LockedNR 是 33 位串，
#   逐位写 splband 单比特后回读，位置与 splband 位一一对应（实测）：
#     f1:0→第14位, f1:5→第9位, f1:9→第5位, f3:4→第21位, f3:9→第16位
#   该 33 位串的位序即厂商 app_demo 里的 NR 频段名表
#   （N74 N71 N70 N66 N28 N25 N20 N12 N08 N07 N05 N03 N02 N01 reserved N79 N78
#     N77 N51 N50 N41 N40 N39 N38 N34 SUL_N86 ... SDL_N75，共 33 项），
#   于是 f1:0→N01、f1:5→N08、f1:9→N28、f3:4→N41，与 fyapp 的 n1/n41 完全吻合。
#
# 本机支持掩码 at+splband=4 = 545,0,1552,0，置位 f1{0,5,9} + f3{4,9,10}，
# 按上面两条来源正好落成 6 个真实频段：n1 / n8 / n28 / n41 / n78 / n79。
# 旧表把「6 个置位按频段号升序硬对齐」（N28→f3:4、N41→f3:9、N78→f3:10）是错的，
# 其中 N28→f3:4 恰好是 n41 的位——这就是「只锁 n28 却仍连 n41」的根因。
#
# N05/N77 不在支持掩码内，页面按「设备不支持」置灰不可勾选，取值仅作占位。
# 同 bit_lte：结果写 _fl / _bi，不再 echo（省掉每个频段一次 fork）。
bit_nr() {
    _fl=0; _bi=0
    case "$1" in
        N01) _fl=1; _bi=0 ;;
        N05) _fl=1; _bi=3 ;;
        N08) _fl=1; _bi=5 ;;
        N28) _fl=1; _bi=9 ;;
        N41) _fl=3; _bi=4 ;;
        N77) _fl=3; _bi=7 ;;
        N78) _fl=3; _bi=9 ;;
        N79) _fl=3; _bi=10 ;;
    esac
}

LTE_KEYS="TDD_41 TDD_40 TDD_39 TDD_38 TDD_34 FDD_28 FDD_20 FDD_08 FDD_07 FDD_05 FDD_03 FDD_02 FDD_01"
NR_KEYS="N01 N05 N08 N28 N41 N77 N78 N79"

# 读掩码，参数为 AT 索引
_lte_lock() { _atval_slot "$(_act_slot)" 'at+splband=0' '+SPLBAND'; }
_nr_lock()  { _atval_slot "$(_act_slot)" 'at+splband=3' '+SPLBAND'; }

# 支持掩码是「这块 modem 支持哪些频段」，硬件能力，不会变。但一次 _atval 要起
# atcmd + 6 个进程（实测 ~60ms），而 band/info 每次都要读两遍。缓到 /tmp，
# 命中时用 shell 内建 read 取，零 fork。
# 除了快，更重要的是：锁频/解锁会把 AT+CFUN=0 丢到后台，modem 复位期间再查
# 支持掩码会拿到空串（实测 cleanlock 响应里 NrSupportMask 变成 ""，前端据此
# 画出来的频段表就是错的）。走缓存就完全不受复位影响。
# 首次仍走 AT；读到空或非法值不写缓存，下次重试，不会把坏值固化下来。
_sup_cache() {
    _sc_f=/tmp/.devcg_sup_$1
    _sc_v=""
    if [ -s "$_sc_f" ]; then
        read -r _sc_v < "$_sc_f" 2>/dev/null
    fi
    case "$_sc_v" in
        ''|*[!0-9,]*) ;;
        *) printf '%s' "$_sc_v"; return 0 ;;
    esac
    _sc_v=$(_atval_slot "$(_act_slot)" "$2" '+SPLBAND')
    case "$_sc_v" in
        ''|*[!0-9,]*) printf '%s' "$_sc_v"; return 0 ;;
    esac
    printf '%s' "$_sc_v" > "$_sc_f" 2>/dev/null
    printf '%s' "$_sc_v"
}
_lte_sup()  { _sup_cache lte 'at+splband=5'; }
_nr_sup()   { _sup_cache nr  'at+splband=4'; }

# 掩码 -> 各频段 true/false
_mask_json() {
    _mask=$1
    _grp=$2      # lte | nr
    _keys=$3
    # 掩码四段改用 shell 内建拆分：原来每段一个 `printf|cut|tr`（3 个 fork），
    # 4 段就是 12 个进程，而这个接口每次要算 4 遍掩码。
    _oifs=$IFS
    IFS=,
    set -- $_mask
    IFS=$_oifs
    _f1=${1:-0}; _f2=${2:-0}; _f3=${3:-0}; _f4=${4:-0}
    case "$_f1" in ''|*[!0-9]*) _f1=0 ;; esac
    case "$_f2" in ''|*[!0-9]*) _f2=0 ;; esac
    case "$_f3" in ''|*[!0-9]*) _f3=0 ;; esac
    case "$_f4" in ''|*[!0-9]*) _f4=0 ;; esac

    _o=""
    for _k in $_keys; do
        # 直接调用把结果写进 _fl/_bi，不再用 $(bit_lte ...) 取返回值
        if [ "$_grp" = "lte" ]; then bit_lte "$_k"; else bit_nr "$_k"; fi
        [ "$_fl" -gt 0 ] || continue
        case "$_fl" in
            1) _v=$_f1 ;;
            2) _v=$_f2 ;;
            3) _v=$_f3 ;;
            4) _v=$_f4 ;;
        esac
        if [ $((_v & (1 << _bi))) -ne 0 ]; then _b=true; else _b=false; fi
        _o="$_o\"$_k\":$_b,"
    done
    printf '%s' "${_o%,}"
}

# 拼出 band/info 的字段体（不含最外层花括号）。
# 锁频/解锁接口复用它，把写入后的完整状态随响应一起返回，前端拿到就能立刻重画，
# 不必再补一次 band/info 查询——那次查询要 ~0.8s，正是「点完锁定界面不动」的来源。
_band_info_fields() {
    _blm=$1
    _bnm=$2
    _bls=$(_lte_sup)
    _bns=$(_nr_sup)
    printf '"Locked":{%s,%s},"Support":{%s,%s},"LteMask":"%s","NrMask":"%s","LteSupportMask":"%s","NrSupportMask":"%s"' \
        "$(_mask_json "$_blm" lte "$LTE_KEYS")" \
        "$(_mask_json "$_bnm" nr "$NR_KEYS")" \
        "$(_mask_json "$_bls" lte "$LTE_KEYS")" \
        "$(_mask_json "$_bns" nr "$NR_KEYS")" \
        "$(_jesc "$_blm")" "$(_jesc "$_bnm")" \
        "$(_jesc "$_bls")" "$(_jesc "$_bns")"
}

api_band_info() {
    _ok "{$(_band_info_fields "$(_lte_lock)" "$(_nr_lock)")}"
}

# 按勾选表算掩码，成功则回显写入用的 AT，失败（该组一个都没勾）回显空
_build_mask() {
    _body=$1
    _grp=$2
    _keys=$3
    if [ "$_grp" = "lte" ]; then _idx=1; else _idx=2; fi
    _f1=0; _f2=0; _f3=0; _f4=0
    _any=0
    # 一次把请求体里所有 "<key>":true 的 key 提取出来（4 个进程），
    # 不再每个频段调一次 _has_true（一次锁定 21 个频段就是 21 个 grep 进程，
    # 实测是锁频接口耗时的大头）。先去掉空白，兼容前端之外的调用方。
    _on=$(printf '%s' "$_body" | tr -d ' \t\r\n' \
          | grep -o '"[A-Za-z0-9_]*":true' \
          | sed 's/"//g; s/:true$//' | tr '\n' ' ')
    for _k in $_keys; do
        case " $_on " in *" $_k "*) ;; *) continue ;; esac
        if [ "$_grp" = "lte" ]; then bit_lte "$_k"; else bit_nr "$_k"; fi
        [ "$_fl" -gt 0 ] || continue
        _add=$((1 << _bi))
        case "$_fl" in
            1) _f1=$((_f1 + _add)) ;;
            2) _f2=$((_f2 + _add)) ;;
            3) _f3=$((_f3 + _add)) ;;
            4) _f4=$((_f4 + _add)) ;;
        esac
        _any=1
    done
    [ "$_any" = "1" ] || return 1
    if [ "$_idx" = "1" ]; then
        printf 'at+splband=1,%s,%s,%s,%s,0' "$_f1" "$_f2" "$_f3" "$_f4"
    else
        printf 'at+splband=2,%s,0,%s,0' "$_f1" "$_f3"
    fi
}

# 锁频/解锁写完掩码只是「登记」了限制，modem 不会立刻用新掩码重选——已实测证死：
#   - AT+COPS=0             ：已注册时等于 no-op，设备赖在原频段不动
#                              （用户「明明取消勾选 B3，结果还停在 B3」的根因）
#   - AT+COPS=2 脱网 + COPS=0 ：重注册后仍回到原频段，掩码不被采纳
#   - AT+CFUN=0 → AT+CFUN=1 ：重注册后服务小区落到掩码限定频段（写 B8-only 掩码→实测驻留 B8）✓
# 结论：本固件下 SPLBAND 只有「协议栈复位」才真正生效。原厂 fyapp 走 NV 持久化 + 重启
# 生效，本质也是栈复位。CFUN 复位比 netmode 改档温和——只动 SPLBAND、不动
# TechnologyPreference，实测不会导致「活动槽跳变」（DC 前后一致），原担心是 netmode
# 路径的现象，此处不成立；仍加一道回读纠正兜底。
# 约 2s 掉线 + 30s 重注册，丢后台跑：接口立即返回，面板靠自动刷新看结果，
# 掩码在上面已经同步写完了。
_band_reselect() {
    _s=$(_act_slot)
    _rn=$(_ril_of "$_s")
    case "$_rn" in /ril_0|/ril_1) ;; *) return 0 ;; esac
    # 捕获复位前的网络模式：AT+CFUN=0/1 会把 TechnologyPreference 冲回默认 LTE only
    # （用户设的「NR 5G/LTE auto」会丢），复位后按此值纠正回，保持与原厂一致。
    _tp=$(_tech_pref "$_s")
    setsid sh -c "
        dbus-send --system --print-reply --reply-timeout=8000 --dest=org.ofono $_rn org.ofono.Modem.SendAtcmd string:'AT+CFUN=0' >/dev/null 2>&1
        sleep 2
        dbus-send --system --print-reply --reply-timeout=8000 --dest=org.ofono $_rn org.ofono.Modem.SendAtcmd string:'AT+CFUN=1' >/dev/null 2>&1
        # 复位后 ofono 可能短暂把数据卡改判到另一槽（netmode 路径曾出现）；
        # 回读比对，不一致就纠正回写入掩码的目标槽，保持与原厂一致（数据卡不动）。
        _dc=\$(dbus-send --system --print-reply --reply-timeout=8000 --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null | sed -n 's/^[[:space:]]*object path \"\(.*\)\"\$/\1/p' | sed -n '1p')
        [ -n \"\$_dc\" ] && [ \"\$_dc\" != \"$_rn\" ] && dbus-send --system --print-reply --reply-timeout=8000 --dest=org.ofono / org.ofono.Manager.SetDataCard objpath:$_rn >/dev/null 2>&1
        # 复位会把网络模式冲回默认 LTE only，按复位前的值纠正回（读→比→设，最多 5 轮）。
        _tp='$_tp'
        if [ -n \"\$_tp\" ] && [ \"\$_tp\" != \"LTE only\" ]; then
            _i=0
            while [ \$_i -lt 5 ]; do
                _c=\$(dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono $_rn org.ofono.RadioSettings.GetProperties 2>/dev/null)
                case \"\$_c\" in *\"\$_tp\"*) break ;; esac
                dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono $_rn org.ofono.RadioSettings.SetProperty string:TechnologyPreference variant:string:\"\$_tp\" >/dev/null 2>&1
                _i=\$((_i + 1))
                [ \$_i -lt 5 ] && sleep 5
            done
        fi
    " >/dev/null 2>&1 &
}

# 网络模式改完**不做** CFUN 复位（2026-09-27 实测）：
#   1) 没必要：只 SetProperty 之后实测 5s 内就自己重新附着（CEREG 2,2 → 2,1，
#      NSA / NR auto / NR only 三档都验过）。旧注释说的「不复位就一直 CEREG stat=0」
#      是老 AT+SPTESTMODE 路径的结论。
#   2) 有害：CFUN=0 让目标 ril 掉线后，ofono 会把数据卡改判到另一槽
#      （GetDataCard /ril_1 → /ril_0），活动槽跟着跳；前端改完 20s 后的回读正好落在
#      这个窗口里，就画成另一槽的模式（槽1 为了让出 NR 被压成 3）→ 面板显示「仅 4G」，
#      而机器实际是用户选的档位（用户反馈「切完网络模式界面偶尔跳回仅4G」）。
#      而且对卡槽1 更糟：复位会把数据卡从卡槽1 改判回卡槽2，等于切卡没生效。
# 档位的生效与让位都由 _netmode_settle 的「读→比→重设」循环兜底，够用。
#
# 原厂 v510_startup_shell.sh 的「落定」循环，照搬：
#   GetProperties 读当前档位 → 已等于目标就 break → 否则 SetProperty TechnologyPreference，
#   最多 retry 5 次、每次隔 5s。原厂只对当前数据卡做，且从不写 AT+SPTESTMODE。
# 丢后台跑：接口不该为它阻塞 25s（前端 app.js afterNetmode 会在 20s 后回读校正）。
# setsid 子 shell 拿不到本文件的函数，所以整条 dbus-send 拼进脚本文本。
# $1 = 内部槽号  $2 = 目标 TechnologyPreference 名
_netmode_settle() {
    _sril=$(_ril_of "$1")
    _sq="dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono $_sril org.ofono.RadioSettings.GetProperties"
    _ss="dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono $_sril org.ofono.RadioSettings.SetProperty string:TechnologyPreference variant:string:'$2'"
    setsid sh -c "
        _i=0
        while [ \$_i -lt 5 ]; do
            _c=\$($_sq 2>/dev/null)
            case \"\$_c\" in
                *\"$2\"*) break ;;
            esac
            $_ss >/dev/null 2>&1
            _i=\$((_i + 1))
            [ \$_i -lt 5 ] && sleep 5
        done
    " >/dev/null 2>&1 &
}

api_band_lock() {
    _body=$(_read_body)
    [ -n "$_body" ] || { _err 1001 "空请求体"; return 0; }

    # 勾选为空的分组视为「不改动」，避免误锁成 0 个频段
    _did=""
    _newl=""
    _newr=""
    _r1=$(_build_mask "$_body" lte "$LTE_KEYS")
    if [ $? -eq 0 ] && [ -n "$_r1" ]; then
        _at_slot "$(_act_slot)" "$_r1" >/dev/null 2>&1
        # 写入的掩码本身就是结果，去掉 AT 前缀直接回显，省一次回读
        _newl=$(printf '%s' "$_r1" | sed 's/^at+splband=1,//')
        _did="${_did}\"Lte\":\"$(_jesc "$_r1")\","
    fi
    _r2=$(_build_mask "$_body" nr "$NR_KEYS")
    if [ $? -eq 0 ] && [ -n "$_r2" ]; then
        _at_slot "$(_act_slot)" "$_r2" >/dev/null 2>&1
        _newr=$(printf '%s' "$_r2" | sed 's/^at+splband=2,//')
        _did="${_did}\"Nr\":\"$(_jesc "$_r2")\","
    fi

    if [ -z "$_did" ]; then
        _err 1003 "没有勾选任何频段"
        return 0
    fi

    # 没勾选的分组沿用当前值（空闲时单条 AT 仅 ~16ms）
    [ -n "$_newl" ] || _newl=$(_lte_lock)
    [ -n "$_newr" ] || _newr=$(_nr_lock)

    # 先把完整锁频状态读出来，再触发复位重选。
    # 顺序不能反：_band_reselect 会在后台立刻发 AT+CFUN=0，modem 复位期间再读
    # 掩码会拿到空值（实测 cleanlock 响应里 NrSupportMask 变成 ""），
    # 前端据此画出来的频段表就是错的。
    _fields=$(_band_info_fields "$_newl" "$_newr")
    _band_reselect
    _ok "{$_did \"Reselect\":true,\"Hint\":\"已锁定，正在重新选网（协议栈复位），通常 20~40 秒恢复上网\",$_fields}"
}

api_band_cleanlock() {
    _ls=$(_lte_sup)
    _l1=$(printf '%s' "$_ls" | cut -d, -f1 | tr -dc '0-9')
    _l2=$(printf '%s' "$_ls" | cut -d, -f2 | tr -dc '0-9')
    _l3=$(printf '%s' "$_ls" | cut -d, -f3 | tr -dc '0-9')
    _l4=$(printf '%s' "$_ls" | cut -d, -f4 | tr -dc '0-9')
    [ -n "$_l1" ] || _l1=0
    [ -n "$_l2" ] || _l2=0
    [ -n "$_l3" ] || _l3=0
    [ -n "$_l4" ] || _l4=0
    # 必须用双引号：原来写成单引号，$_l1 原样发给 modem 直接 AT 报错，
    # LTE 掩码根本没改回全频段（实测「解锁频段」后 B3 仍锁着就是这个原因）。
    _at_slot "$(_act_slot)" "at+splband=1,$_l1,$_l2,$_l3,$_l4,0" >/dev/null 2>&1
    _at_slot "$(_act_slot)" 'at+splband=2,0,0,0,0' >/dev/null 2>&1
    # 解锁同样要复位重选才会真的回到全频段，丢后台（详见 _band_reselect 注释）
    # 同样先读状态再复位，避免 modem 复位期间读到空掩码
    _fields=$(_band_info_fields "$_l1,$_l2,$_l3,$_l4,0" "0,0,0,0")
    _band_reselect
    _ok "{\"Reselect\":true,\"Hint\":\"已解锁，正在重新选网（协议栈复位），通常 20~40 秒恢复上网\",$_fields}"
}

# ---------------- SIM 卡槽 IMEI ----------------

# IMEI 以 modem 为准，从 modem 实时读（AT+SPIMEI?），配置只作兜底。
#
# 坑：AT+SPIMEI? 只认「当前活动卡槽」，直接发（atcmd、AT+CGSN）永远只能拿到活动槽那一个值，
# 所以以前只能退回读配置。但 ofono 在本机挂了两个 RIL 实例：
#   /ril_0 对应卡槽1、/ril_1 对应卡槽2（org.ofono.Modem.SendAtcmd 是厂商扩展方法，
#   /sbin/atcmd 也是走它，只是写死了 /ril_0）。
# 把同一条 AT+SPIMEI? 分别发给两个实例，就能分别读到两个卡槽的真实值 ——
# 实测写入 AT+SPIMEI=1,"<新值>" 后 /ril_1 立即跟着变、/ril_0 不动，是实时的真值而非记录值。
#
# commoncfg 里的两份 IMEI 只是厂商程序设置时记下来的值：
#   cfg_common_imei0|2|868599064923255   -> 卡槽1
#   cfg_common_imei1|2|868599064923263   -> 卡槽2
# 改串（AT+SPIMEI=<上报码>,"<IMEI>"）成功后仍由 _sync_imei_cfg 写回它，
# 保持与厂商面板一致；面板取不到 modem 时才用它兜底。
FY_CFG=""
for _c in /mnt/data/fy/config/commoncfg /mnt/userdata/data/fy/config/commoncfg; do
    [ -f "$_c" ] && { FY_CFG=$_c; break; }
done

# 取配置里 "<tag>|<类型>|<值>" 的值
_cfg_val() {
    # ★ 2026-12-23 v3：原 sed|sed（2 fork）；改内建按 "|" 取第 3 段（同 tag 取最后一行）。
    [ -n "$FY_CFG" ] || return 0
    _cv_r=""
    while IFS= read -r _cv_l || [ -n "$_cv_l" ]; do
        _cv_l=${_cv_l%$'\r'}
        case "$_cv_l" in
            "$1|"*)
                _cv_t=${_cv_l#"$1|"}
                case "$_cv_t" in
                    *'|'*) _cv_r=${_cv_t#*'|'} ;;
                esac
                ;;
        esac
    done < "$FY_CFG" 2>/dev/null
    printf '%s' "$_cv_r"
}

# 从 modem 实时读某个卡槽的 IMEI（$1 = ofono 的 modem 路径）
# 【2026-10-25】ofono 链（sprdrild stub 顶上后 ofonod 无 modem）不可用时
# dbus-send 无有效输出 → 兜底走 /sbin/atcmd（直连 /dev/stty_lte1，绕过 ofono/rild）。
# AT+CGSN 是 modem 级单值：本机双槽同 IMEI 869500071553167（固件行为，非 bug）。
# atcmd 兜底也拿不到时返回空，由调用方退 Serial / cfg 记录值。
_live_imeiv() {
    _o=/tmp/.devcg_db.$$
    dbus-send --system --print-reply --dest=org.ofono "$1" \
        org.ofono.Modem.SendAtcmd string:"AT+SPIMEI?" >"$_o" 2>/dev/null &
    _p=$!
    wait "$_p" 2>/dev/null
    kill -0 "$_p" 2>/dev/null && kill "$_p" 2>/dev/null
    # ★ 2026-12-23 v3：原 `tr|sed|sed` 3 个 fork；改内建扫 15 位纯数字行。
    _v=""
    while IFS= read -r _l || [ -n "$_l" ]; do
        _l=${_l//$'\r'/}
        _l=${_l// /}
        case "$_l" in
            *[!0-9]*|'') continue ;;
        esac
        [ ${#_l} -eq 15 ] && { _v=$_l; break; }
    done < "$_o" 2>/dev/null
    rm -f "$_o"
    if [ -z "$_v" ]; then
        /sbin/atcmd 'AT+CGSN' 2>/dev/null > "$_o"
        while IFS= read -r _l || [ -n "$_l" ]; do
            _l=${_l//$'\r'/}
            _l=${_l// /}
            case "$_l" in
                *[!0-9]*|'') continue ;;
            esac
            [ ${#_l} -eq 15 ] && { _v=$_l; break; }
        done < "$_o" 2>/dev/null
        rm -f "$_o"
    fi
    _LIVE_IMEI=$_v
}
_live_imei() { _live_imeiv "$1"; printf '%s' "$_LIVE_IMEI"; }

api_siminfo() {
    _live_imeiv /ril_0; _i0=$_LIVE_IMEI
    _live_imeiv /ril_1; _i1=$_LIVE_IMEI
    # ofono 没起来 / 单 modem 机型时退回配置里的记录值，别把面板刷成空
    [ -n "$_i0" ] || _i0=$(_cfg_val cfg_common_imei0)
    [ -n "$_i1" ] || _i1=$(_cfg_val cfg_common_imei1)
    _jescv "$_i0"; _j_i0=$_JE
    _jescv "$_i1"; _j_i1=$_JE
    _ok "{\"Imei0\":\"$_j_i0\",\"Imei1\":\"$_j_i1\"}"
}

# 就地把 "<tag>|<类型>|<值>" 的值换成新值。
# 不用 sed -i：它是写临时文件再 rename，会换掉 inode 并丢掉 0001 权限，
# 而 /mnt/data 与 /mnt/userdata 是同一个 ubifs 的两次挂载（inode 相同），
# 所以改用 cat 覆盖写（原地截断），保持 inode 与权限不变。
_cfg_set() {
    [ -n "$FY_CFG" ] || return 0
    [ -f "$FY_CFG" ] || return 0
    [ "$(_cfg_val "$1")" = "$2" ] && return 0
    _bak=/home/root/fyapp/backup/commoncfg.pre-imei-sync
    [ -f "$_bak" ] || cp "$FY_CFG" "$_bak" 2>/dev/null
    _t=/tmp/.devcg_cfg.$$
    sed "s#^\($1\)|\([^|]*\)|.*#\1|\2|$2#" "$FY_CFG" > "$_t" 2>/dev/null || { rm -f "$_t"; return 0; }
    grep -q "^$1|" "$_t" || { rm -f "$_t"; return 0; }
    cat "$_t" > "$FY_CFG"
    rm -f "$_t"
}

# 改串成功后调用。只认 AT+SPIMEI=<上报码>,"<15位IMEI>"，
# 上报码 0 = 卡槽1（cfg_common_imei0），1 = 卡槽2（cfg_common_imei1）。
_sync_imei_cfg() {
    _arg=${1#*=}
    _idx=$(printf '%s' "$_arg" | sed -n 's/^\([0-9]\{1,2\}\),.*/\1/p')
    _val=$(printf '%s' "$_arg" | sed -n 's/^[0-9]\{1,2\}, *"\([0-9]\{15\}\)".*$/\1/p')
    [ -n "$_val" ] || return 0
    case "$_idx" in
        0) _cfg_set cfg_common_imei0 "$_val" ;;
        1) _cfg_set cfg_common_imei1 "$_val" ;;
    esac
}

# ---------------- 通用小工具 ----------------

# JSON 取数字字段
_jnum() {
    printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9]\{1,\}\).*/\1/p" | sed -n '1p'
}

# JSON 取字符串字段（先按 api_atcmd 的做法处理转义引号，避免在第一个 \" 处截断）
_jstr() {
    _q=$(printf '\001')
    _v=$(printf '%s' "$1" | sed "s/\\\\\"/$_q/g" \
        | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | sed -n '1p')
    printf '%s' "$_v" | sed "s/$_q/\"/g"
}

# JSON 取布尔字段
_jbool() {
    if _has_true "$1" "$2"; then echo true; else echo false; fi
}

# 修改类接口统一返回体：Data.ok + Data.msg（Code 恒为 0，参数错误才用 _err）
_res() {
    if [ "$1" = "0" ]; then
        _ok "{\"ok\":true,\"msg\":\"$(_jesc "$2")\"}"
    else
        _ok "{\"ok\":false,\"msg\":\"$(_jesc "$2")\"}"
    fi
}

# fyapp.conf 读取（dev.cgi 是独立 CGI，不加载 common.sh）
_conf_get() {
    # ★ 2026-12-23 v3：原 sed|tail|tr（3 fork）；改内建读 /home/root/fyapp/fyapp.conf
    #   取最后一个匹配键的值（同 tail -n 1 语义）。
    _cg_r=""
    while IFS= read -r _cg_l || [ -n "$_cg_l" ]; do
        _cg_l=${_cg_l%$'\r'}
        _cg_l=${_cg_l#"${_cg_l%%[![:space:]]*}"}
        case "$_cg_l" in
            "$1="*) _cg_r=${_cg_l#*=} ;;
            "$1 "[!0-9A-Za-z_]*'='*) _cg_t=${_cg_l#*=}; _cg_r=$_cg_t ;;
        esac
    done < /home/root/fyapp/fyapp.conf 2>/dev/null
    printf '%s' "$_cg_r"
}
_conf_getv() {
    _cg_r=""
    while IFS= read -r _cg_l || [ -n "$_cg_l" ]; do
        _cg_l=${_cg_l%$'\r'}
        _cg_l=${_cg_l#"${_cg_l%%[![:space:]]*}"}
        case "$_cg_l" in
            "$1="*) _cg_r=${_cg_l#*=} ;;
        esac
    done < /home/root/fyapp/fyapp.conf 2>/dev/null
    _CGV=$_cg_r
}

# fyapp.conf 写入（同键只留一行）
# 临时变量用独有名字：本函数全局作用域，用 _k/_v 会覆盖调用方同名变量
# （见 lib/common.sh conf_set 的同类坑）。
_conf_set() {
    _cfk=$1; _cfv=$2; _f=/home/root/fyapp/fyapp.conf
    [ -f "$_f" ] || : > "$_f"
    if grep -qE "^[[:space:]]*$_cfk[[:space:]]*=" "$_f" 2>/dev/null; then
        sed -i "s|^[[:space:]]*$_cfk[[:space:]]*=.*|$_cfk=$_cfv|" "$_f"
    else
        [ -n "$(tail -c 1 "$_f" 2>/dev/null)" ] && printf '\n' >> "$_f"
        printf '%s=%s\n' "$_cfk" "$_cfv" >> "$_f"
    fi
}

# 调 fyapp 命令行（写操作复用已验证的脚本逻辑），结果放 MIFI_OUT，返回其退出码
# 轮询粒度 0.1s（本机 busybox sleep 支持小数）：fyapp 命令行实测百毫秒级就结束，
# 用 1s 粒度会让每个写接口固定多等最多 1 秒。
MIFI_OUT=""
_mifi_cli() {
    _o=/tmp/.devcg_mifi.$$
    /home/root/fyapp/fyapp "$@" > "$_o" 2>&1 &
    _p=$!
    # ★ 2026-12-22：原用 kill -0 + sleep 0.1 轮询（busybox sleep 0.1 实际 1 秒！，
    #   900 轮上限形同 900 秒）。改用 wait 精确等待，并在同一次 wait 里取返回码
    #   （子进程只能被回收一次，不能再 wait 第二次）。
    wait "$_p" 2>/dev/null
    _rc=$?
    if kill -0 "$_p" 2>/dev/null; then
        kill "$_p" 2>/dev/null
        MIFI_OUT="操作超时（热点重启较慢时请稍后在设备信息页确认结果）"
        rm -f "$_o"
        return 124
    fi
    MIFI_OUT=$(cat "$_o" 2>/dev/null)
    rm -f "$_o"
    return $_rc
}

# 把 stdin 原样落盘（壁纸上传用，Content-Length 由 httpd 给出）
_save_body() {
    _n=${CONTENT_LENGTH:-0}
    [ -n "$_n" ] || _n=0
    [ "$_n" -gt 0 ] 2>/dev/null || return 1
    # 必须用 head -c，不能用 dd bs=4096：系统 /bin/busybox 1.27.2 的 dd 在 bs>1
    # 遇到「短读」就当场结束——httpd 喂 CGI 的 stdin 是管道，客户端数据没到齐时
    # 就会短读，dd 只写出几十字节就退出（实测期望 20000 字节只拿到 40~97），
    # 于是「上传壁纸/升级包偶尔失败」。系统 busybox 无 iflag=fullblock、head 无 -c，
    # 而 /webui/busybox-aarch64 1.36.1 的 head -c 内部循环读满 N 字节，短读不丢数据。
    if [ -x "$BB_FULL" ]; then
        "$BB_FULL" head -c "$_n" > "$1" 2>/dev/null
    else
        dd bs=1 count="$_n" > "$1" 2>/dev/null
    fi
    _got=$(wc -c < "$1" 2>/dev/null | tr -dc '0-9')
    [ "${_got:-0}" -ge "$_n" ] 2>/dev/null
}

# ---------------- ofono / 双卡 ----------------

# dbus-send 封装（带 4s 硬超时，ofono 正常几十毫秒返回）
# ★ 2026-12-22：改用 shell 内建 wait 精确等待。原 _waitpid 靠 kill -0 空转 + sleep 兜底，
#   busybox 的 sleep 不支持小数（sleep 0.02 实测 1 秒）→ 一旦进兜底就白等 1 秒。
#   dbus-send 自带 --reply-timeout=4000，最坏也会自行退出，无需轮询。
_dbusv() {
    # 零子壳版：结果放 _DBOUT（原 $(...) 会为整个 dbus 输出再 fork 一次）
    _o=/tmp/.devcg_db.$$
    dbus-send --system --print-reply --reply-timeout=4000 --dest=org.ofono "$@" >"$_o" 2>&1 &
    _p=$!
    wait "$_p" 2>/dev/null
    kill -0 "$_p" 2>/dev/null && kill "$_p" 2>/dev/null
    _DBOUT=""
    while IFS= read -r _db_l || [ -n "$_db_l" ]; do
        _DBOUT="${_DBOUT}${_db_l}"$'\n'
    done < "$_o" 2>/dev/null
    rm -f "$_o"
}
_dbus() { _dbusv "$@"; printf '%s' "$_DBOUT"; }

# 同 _dbus，但可以指定更长的 reply-timeout（毫秒）。给 RadioSettings.SetProperty 用：
# 它是慢操作，实测设 'NSA only' 要 4s 出头，用 _dbus 那 4s 上限会被 _waitpid kill 掉、
# 回一个 NoReply —— 其实已经设成功了（2026-09-27 回归实测）。默认等待跟着 timeout 走。
_dbus_tv() {
    _t=$1; shift
    _o=/tmp/.devcg_db.$$
    dbus-send --system --print-reply --reply-timeout="$_t" --dest=org.ofono "$@" >"$_o" 2>&1 &
    _p=$!
    # ★★ 2026-12-22 修「Web 偶发慢 2 秒」—— 用 shell 内建 wait 精确等待（busybox
    #   sleep 不支持小数，sleep 0.1 实际 1 秒，旧轮询白等 ≥1s）。
    wait "$_p" 2>/dev/null
    kill -0 "$_p" 2>/dev/null && kill "$_p" 2>/dev/null
    _DBOUT=""
    while IFS= read -r _db_l || [ -n "$_db_l" ]; do
        _DBOUT="${_DBOUT}${_db_l}"$'\n'
    done < "$_o" 2>/dev/null
    rm -f "$_o"
}
_dbus_t() { _dbus_tv "$@"; printf '%s' "$_DBOUT"; }

# 内部槽号(1/2) -> ofono 节点
# 内部槽号是「固件口径」，只在本文件内部用：内部1 = /ril_0、内部2 = /ril_1。
# 依据：厂商 AT+SPIMEI 上报码 0=固件卡一、1=固件卡二；受控写实验证明 码0 落 /ril_0、
# 码1 落 /ril_1。
_ril_ofv() {
    case "$1" in 2) _RIL=/ril_1 ;; *) _RIL=/ril_0 ;; esac
}
_ril_of() { _ril_ofv "$1"; printf '%s' "$_RIL"; }

# 面板对外槽号 <-> 内部槽号。
# 【2026-09-27 更正】：对外槽号与内部槽号**直接对应** —— 卡槽1 = 内部1 = /ril_0、
# 卡槽2 = 内部2 = /ril_1（正对上 AT+SPIMEI 上报码 0/1）。
# 原来那套 `3-s` 镜像（对外1=内部2、对外2=内部1）已废弃：它让面板「卡槽1」实际
# 写到 /ril_1、改串也落上报码 1，与卡槽编号、上报码都对不上
# （用户 2026-09-27 反馈「卡槽一应对应 0、卡槽二对应 1」）。保留函数只为少改调用点，语义即恒等。
_ext_slot() {
    echo "${1:-1}"
}

# 读 ofono 属性：_dbus_prop <节点> <接口> <键>
# 字符串型属性在 dbus 回包里是 `variant string "xxx"`，这里把外层引号一并去掉，
# 否则 Serial / Revision 这类值会带着 " 被塞进 JSON（前端显示成 \"xxx\"）。
_dbus_prop() {
    # ★ 2026-12-23 v3：原 `_dbus | awk`（awk 1 fork/属性）；改走 _dbus + 内建 _prop_of。
    _prop_of "$(_dbus "$1" "$2.GetProperties")" "$3"
}

# 从「一次 GetProperties 的原始回包」里取某个键，避免每取一个属性就发一次 dbus。
# 用法：_dump=$(_dbus /ril_0 org.ofono.Modem.GetProperties); _prop_of "$_dump" Serial
# 本机 /ril_0 的 Modem 接口有 Online / Serial / Revision 等多个键，
# 原来分开取要发 3 次 dbus（每次都有轮询起步价），现在 1 次搞定。
# ★ 2026-12-23 v3：原 awk 1 fork/次（api_network 8~10 次、api_get_sim ~8 次）；
#   改纯 shell 逐行状态机：`string "<k>"` 的下一行 `variant <type> <value>` 为值。
_prop_of() {
    _po_k=$2; _po_r=""; _po_hit=0
    _po_ifs=$IFS; IFS=$'\n'
    for _po_l in $1; do
        if [ "$_po_hit" = 0 ]; then
            case "$_po_l" in
                *"string \"$_po_k\""*)
                    # 精确：该行 trim 后应为 string "<k>"
                    _po_t=${_po_l#"${_po_l%%[![:space:]]*}"}
                    _po_t=${_po_t%"${_po_t##*[![:space:]]}"}
                    [ "$_po_t" = "string \"$_po_k\"" ] && _po_hit=1
                    ;;
            esac
        else
            case "$_po_l" in
                *variant*)
                    _po_v=${_po_l#*variant}
                    _po_v=${_po_v#"${_po_v%%[![:space:]]*}"}
                    case "$_po_v" in
                        *' '*) _po_v=${_po_v#* } ;;
                        *) _po_v="" ;;
                    esac
                    _po_v=${_po_v#"${_po_v%%[![:space:]]*}"}
                    _po_v=${_po_v%"${_po_v##*[![:space:]]}"}
                    case "$_po_v" in
                        \"*\") _po_v=${_po_v#\"}; _po_v=${_po_v%\"} ;;
                    esac
                    _po_r=$_po_v
                    break
                    ;;
            esac
        fi
    done
    IFS=$_po_ifs
    printf '%s' "$_po_r"
}

# 零子壳版：值放 _DPV（调用点 `_dbus_propv <node> <iface> <key>; _v=$_DPV`）
_dbus_propv() {
    _dbusv "$1" "$2.GetProperties"
    _prop_ofv "$_DBOUT" "$3"
    _DPV=$_POV
}
_prop_ofv() {
    _po_k=$2; _POV=""; _po_hit=0
    _po_ifs=$IFS; IFS=$'\n'
    for _po_l in $1; do
        if [ "$_po_hit" = 0 ]; then
            case "$_po_l" in
                *"string \"$_po_k\""*)
                    _po_t=${_po_l#"${_po_l%%[![:space:]]*}"}
                    _po_t=${_po_t%"${_po_t##*[![:space:]]}"}
                    [ "$_po_t" = "string \"$_po_k\"" ] && _po_hit=1
                    ;;
            esac
        else
            case "$_po_l" in
                *variant*)
                    _po_v=${_po_l#*variant}
                    _po_v=${_po_v#"${_po_v%%[![:space:]]*}"}
                    case "$_po_v" in
                        *' '*) _po_v=${_po_v#* } ;;
                        *) _po_v="" ;;
                    esac
                    _po_v=${_po_v#"${_po_v%%[![:space:]]*}"}
                    _po_v=${_po_v%"${_po_v##*[![:space:]]}"}
                    case "$_po_v" in
                        \"*\") _po_v=${_po_v#\"}; _po_v=${_po_v%\"} ;;
                    esac
                    _POV=$_po_v
                    break
                    ;;
            esac
        fi
    done
    IFS=$_po_ifs
}

# 往指定卡槽发 AT。
# 【2026-10-25 更正】/sbin/atcmd 已重写成直连 /dev/stty_lte1（不再经 ofono/rild，
# 也不再"写死 /ril_0"——旧注释的前提已失效）。当前 ofono 链因 sprdrild stub
# 整体不可用，dbus-send 无有效输出 → 兜底 /sbin/atcmd 直连。
# 注意：atcmd 直连走活动卡（当前槽1）通道，槽2 的 AT 物理上读不到；单卡场景
# 槽2 字段为空即真实状态。atcmd 输出含 OK/error 行，下游 sed 只取 +XXX: 行天然兼容。
_at_slot() {
    _slot=$1
    shift
    _node=$(_ril_of "$_slot")
    # ★2026-12-17 整体改造：所有 AT 统一经 /sbin/atgate（全局 flock 串行 +
    #   InProgress 重试），彻底消除多进程并发撞 AT 单槽的问题。
    #   事务持有者（api_cell_lock 等）用 AT_TXN_FD 复用已持有的锁，整段原子。
    ATCMD_NODE="$_node" /sbin/atgate "$*"
}

# 取指定卡槽某条 AT 响应里 +XXX: 之后的内容
_atval_slotv() {
    # ★ 2026-12-18 AT 通道优化：高频只读（CEREG/CSQ/C5GREG/COPS）先读 atcollect 快照。
    # ★ 2026-12-23 v3：快照命中路径原来是 `sed|sed` + `sed 's/\"//g'` 共 3 fork/次
    #   （api_network 一次请求调 5~6 次 = 15+ fork）；改纯 shell 解析（0 fork）。
    _as_kind=""
    case "$2" in
        'AT+CEREG?'|'AT+CREG?'|'AT+CGREG?') _as_kind=sig ;;
        'AT+CSQ')                           _as_kind=sig ;;
        'at+cesq'|'AT+CESQ')                _as_kind=sig ;;
        'AT+C5GREG?')                       _as_kind=cell ;;
        'AT+COPS?')                         _as_kind=cell ;;
    esac
    if [ -n "$_as_kind" ]; then
        # 快照是 atcollect 按「当前活动槽」采的：先看 sig/cell 快照里的 node 是否就是
        # 本次请求的槽（快照无 node 时才问 _active_slot）。这样热路径 0 fork。
        _as_node=""
        if [ "$_as_kind" = sig ]; then
            _as_snap_sigv
            _as_node=$_AS_NODE
        else
            _as_cell_raw=""
            read -r _as_cell_raw 2>/dev/null < /tmp/.at_snap_cell.json || :
            case "$_as_cell_raw" in
                *'"node":"'*) _as_t=${_as_cell_raw#*'"node":"'}; _as_node=${_as_t%%'"'*} ;;
            esac
        fi
        [ -n "$_as_node" ] || _as_node=$(_ril_of "$(_active_slot)")
        if [ "$_as_node" = "$(_ril_of "$1")" ]; then
            if [ "$_as_kind" = sig ]; then
                case "$_as_ts" in ''|*[!0-9]*) _as_fresh=0 ;; *) _as_fresh=1 ;; esac
                if [ "$_as_fresh" = 1 ] && [ "$_AS_OK" = 1 ]; then
                    _epoch_nowv
                    if [ $(( _EPOCH - _as_ts )) -le 6 ]; then
                        case "$2" in
                            'AT+CEREG?') _as_hit=$_AS_CEREG ;;
                            'AT+CREG?')  _as_hit=$_AS_CREG ;;
                            'AT+CGREG?') _as_hit=$_AS_CREG; [ -n "$_as_hit" ] || _as_hit=$_AS_CEREG ;;
                            'AT+CSQ')    _as_hit=$_AS_CSQ ;;
                            'at+cesq'|'AT+CESQ') _as_hit=$_AS_CESQ ;;
                            *) _as_hit="" ;;
                        esac
                        if [ -n "$_as_hit" ]; then _ASV=$_as_hit; return 0; fi
                    fi
                fi
            else
                _epoch_nowv
                _as_ts=0
                read -r _as_ts 2>/dev/null < /tmp/.at_snap_cell.ts || :
                case "$_as_ts" in ''|*[!0-9]*) _as_fresh=0 ;; *) _as_fresh=1 ;; esac
                if [ "$_as_fresh" = 1 ] && [ $(( _EPOCH - _as_ts )) -le 6 ]; then
                    _as_snap_cellv
                    case "$2" in
                        'AT+C5GREG?') _as_hit=$_AS_C5GREG ;;
                        'AT+COPS?')   _as_hit=$_AS_COPS ;;
                        *) _as_hit="" ;;
                    esac
                    if [ -n "$_as_hit" ]; then _ASV=$_as_hit; return 0; fi
                fi
            fi
        fi
    fi
    # 回退直连 AT：原来 `atgate | sed | sed | tr` 4 fork；改内建（只剩 atgate 1 fork）
    _ATSLOT_OUT=""
    _as_o=/tmp/.devcg_atv.$$
    _at_slot "$1" "$2" > "$_as_o" 2>/dev/null
    _av_r=""
    while IFS= read -r _av_l || [ -n "$_av_l" ]; do
        case "$_av_l" in
            *"$3:"*)
                _av_l=${_av_l#*"$3:"}
                _av_l=${_av_l#"${_av_l%%[! ]*}"}
                _av_r=${_av_l%$'\r'}
                break
                ;;
        esac
    done < "$_as_o" 2>/dev/null
    rm -f "$_as_o"
    _ASV=$_av_r
}
_atval_slot() {
    _atval_slotv "$1" "$2" "$3"
    printf '%s' "$_ASV"
}

# 取某槽 +CSCON? 的 access（第 3 字段）。
# NSA/ENDC 下本机 modem 会回**两行**：实测 `+CSCON: 4,1,7,4,0`（LTE 腿 access=7）
# 与 `+CSCON: 4,1,8,5,0`（ENDC access=8）。只取首行会把 ENDC 误判成纯 LTE
# （卡槽卡的制式就显示成「LTE」而不是「4G+5G」），所以只要有一行是 8 就按 8 算。
_cscon_accessv() {
    # ★ 2026-12-23 v3b：结果放 _CA；包装 _cscon_access 保留。
    _cf=/tmp/.devcg_cscon.$$
    _at_slot "$1" 'AT+CSCON?' > "$_cf" 2>/dev/null
    _ca_first=""; _ca_eight=0
    while IFS= read -r _l || [ -n "$_l" ]; do
        case "$_l" in
            *'+CSCON:'*)
                _l=${_l#*'+CSCON:'}
                _oifs=$IFS; IFS=,
                set -- $_l
                IFS=$_oifs
                _a=${3:-}
                _a=${_a//[!0-9]/}
                [ -n "$_ca_first" ] || _ca_first=$_a
                [ "$_a" = "8" ] && _ca_eight=1
                ;;
        esac
    done < "$_cf" 2>/dev/null
    rm -f "$_cf"
    if [ "$_ca_eight" = 1 ]; then _CA=8; else _CA=$_ca_first; fi
}
_cscon_access() { _cscon_accessv "$1"; printf '%s' "$_CA"; }

# 取某槽 AT 响应里第一行长数字串（AT+CIMI 这类没有 +XXX: 前缀）
_atdigits_slotv() {
    # ★ 2026-12-23 v3b：结果放 _ADIG；包装 _atdigits_slot 保留。
    _df=/tmp/.devcg_atd.$$
    _at_slot "$1" "$2" > "$_df" 2>/dev/null
    _ADIG=""
    while IFS= read -r _ad_l || [ -n "$_ad_l" ]; do
        _ad_l=${_ad_l//$'\r'/}
        case "$_ad_l" in ''|*[!0-9]*) continue ;; esac
        [ ${#_ad_l} -ge 5 ] && { _ADIG=$_ad_l; break; }
    done < "$_df" 2>/dev/null
    rm -f "$_df"
}
_atdigits_slot() { _atdigits_slotv "$1" "$2"; printf '%s' "$_ADIG"; }

# 卡槽制式文案：与 api_network 的 _tech 用同一套判据（理由见 _tech_key 上方注释）
# 用 +CEREG? 而不是 +CREG?：后者是 CS 域，LTE/NSA 下恒为「仅紧急呼叫」(stat=8)。
_slot_tech_textv() {
    # 2026-12-23 v3: 原来 5 条 cut/tr 子壳；改纯 shell 切字段，结果放 _STT
    _atval_slotv "$1" 'AT+CEREG?' '+CEREG'; _cre=$_ASV
    _oifs=$IFS; IFS=,
    set -- $_cre
    IFS=$_oifs
    _ca=${5:-}; _ca=${_ca//[!0-9]/}
    _ps=${2:-}; _ps=${_ps//[!0-9]/}
    _atval_slotv "$1" 'AT+C5GREG?' '+C5GREG'
    _oifs=$IFS; IFS=,
    set -- $_ASV
    IFS=$_oifs
    _ns=${2:-}; _ns=${_ns//[!0-9]/}
    _ac=""
    if [ "$_ca" = 13 ]; then
        case "$_ns" in
            1|5) ;;
            *) _cscon_accessv "$1"; _ac=$_CA ;;
        esac
    fi
    _tech_keyv "$_ca" "$_ns" "$_ac" ""
    _tech_labelv "$_TK"
    _STT="${_TL}|${_ps}"
}
_slot_tech_text() { _slot_tech_textv "$1"; printf '%s' "$_STT"; }

# 卡槽 IMEI：以 modem 实时上报为准（AT+SPIMEI?，与 api_siminfo 同一来源）。
# 坑：ofono 的 Modem.Serial 只在 ofonod 启动时读一次，之后用 AT+SPIMEI= 改写**不会更新**。
# 实测改串明明成功（AT 返回 OK、AT+CGSN 与 AT+SPIMEI? 都变成新值），但回读 Serial 仍是旧值，
# api_set_imei 的比对就永远失败 → 报「写入返回： OK（当前读回 <旧值>）」，
# 用户看到的就是「改串没反应/无法使用」。所以实时值优先，取不到（modem 忙/无响应）才退回 Serial。
_slot_imei() {
    _ril_ofv "$1"
    _live_imeiv "$_RIL"; _v=$_LIVE_IMEI
    [ -n "$_v" ] || { _dbus_propv "$_RIL" org.ofono.Modem Serial; _v=$_DPV; }
    printf '%s' "$_v"
}

# 活动数据卡槽（返回物理卡槽号 1/2）
# 主判据用 ofono GetDataCard：实测它跟着真正在跑数据的卡走（/ril_0=卡槽1、/ril_1=卡槽2，
# 2026-09-23 机身标签定版口径）。
# 不再首选 AT+SPCONFIGSIMSLOT?（见下）：拿它当首选会和 GetDataCard 打架。
# 也不再拿 SPIMEI 比对兜底：两槽 IMEI 可能相同。
_active_slotv() {
    # ★ 2026-12-23 v3：加零子壳版（结果放 _ACT_SLOT），并把 GetDataCard 的
    #   `sed|sed` 改内建（原来每轮 2 fork）。
    _i=0
    while [ "$_i" -lt 3 ]; do
        _dbus_tv 8000 / org.ofono.Manager.GetDataCard
        _p=""
        while IFS= read -r _l || [ -n "$_l" ]; do
            _l=${_l#"${_l%%[![:space:]]*}"}
            case "$_l" in
                'object path "'*) _p=${_l#*'object path "'}; _p=${_p%\"}; break ;;
            esac
        done <<EOF
$_DBOUT
EOF
        case "$_p" in
            */ril_0) _ACT_SLOT=1; return 0 ;;
            */ril_1) _ACT_SLOT=2; return 0 ;;
        esac
        _i=$((_i + 1))
        [ "$_i" -lt 3 ] && sleep 2
    done
    _conf_getv netmode_ril
    case "$_CGV" in
        /ril_0) _ACT_SLOT=1; return 0 ;;
        /ril_1) _ACT_SLOT=2; return 0 ;;
    esac
    _dbus_propv /ril_0 org.ofono.SimManager Present; _p0=$_DPV
    _dbus_propv /ril_1 org.ofono.SimManager Present; _p1=$_DPV
    [ "$_p0" = "true" ] && [ "$_p1" != "true" ] && { _ACT_SLOT=1; return 0; }
    [ "$_p1" = "true" ] && { _ACT_SLOT=2; return 0; }
    _atvalv 'AT+SPCONFIGSIMSLOT?' '+SPCONFIGSIMSLOT'
    case "${_ATV//[!0-9]/}" in
        16777731) _ACT_SLOT=1; return 0 ;;
        66051)    _ACT_SLOT=2; return 0 ;;
    esac
    _ACT_SLOT=0
}
_active_slot() {
    _active_slotv
    printf '%s' "$_ACT_SLOT"
}

# 活动槽缓存版（3s TTL）：锁频/锁小区一次要读 4 个掩码，每次 _active_slot 都要
# 3 次 GetDataCard 重试（含 sleep 2）太慢。这里缓存 3 秒，切卡后自然过期。
_act_slot() {
    _f=/tmp/.devcg_actslot
    _epoch_nowv; _now=$_EPOCH
    if [ -s "$_f" ]; then
        _v=$(sed -n '1p' "$_f" 2>/dev/null)
        _ts=$(sed -n '2p' "$_f" 2>/dev/null)
        case "$_v" in
            1|2) case "$_ts" in ''|*[!0-9]*) ;; *) [ $((_now - _ts)) -lt 3 ] && { echo "$_v"; return 0; } ;; esac ;;
        esac
    fi
    _v=$(_active_slot)
    case "$_v" in 1|2) { echo "$_v"; echo "$_now"; } > "$_f" 2>/dev/null ;; esac
    echo "$_v"
}

# ---------------- 网络模式（卡槽级） ----------------

# AT+SPTESTMODE 的 mode 码表（厂商 fyapp 的权威表，strings fyapp.bin）
# 注意：131/134/135/137 都是「SA/NSA 都允许」，**码表里没有 NSA 专属档**，
# 所以「仅 NSA」不能用 sptestmode 表达，只能走 ofono 的 TechnologyPreference（见 _tech_pref）。
_netmode_namev() {
    case "$1" in
        1)   _NMNAME="仅 4G TD-LTE" ;;
        2)   _NMNAME="仅 4G FDD-LTE" ;;
        3)   _NMNAME="仅 4G（TDD+FDD）" ;;
        4)   _NMNAME="4G/3G/2G" ;;
        5)   _NMNAME="4G TDD/3G/2G" ;;
        6)   _NMNAME="4G TDD+FDD/3G/2G" ;;
        7)   _NMNAME="4G TDD/3G TD/2G" ;;
        8)   _NMNAME="4G TDD+FDD/3G TD/2G" ;;
        9)   _NMNAME="4G TDD+FDD/3G TD+W/2G" ;;
        10)  _NMNAME="仅 2G GSM" ;;
        11)  _NMNAME="仅 3G WCDMA" ;;
        12)  _NMNAME="仅 3G TD-SCDMA" ;;
        13)  _NMNAME="3G TD+W 双模" ;;
        14)  _NMNAME="3G WCDMA+2G" ;;
        21)  _NMNAME="4G+2G" ;;
        24)  _NMNAME="4G+3G" ;;
        128) _NMNAME="仅 5G SA" ;;
        131) _NMNAME="5G+4G（SA/NSA）" ;;
        134) _NMNAME="5G+4G+3G+2G" ;;
        135) _NMNAME="5G+4G+3G(TD)+2G" ;;
        137) _NMNAME="5G+4G+3G+2G（全）" ;;
        255) _NMNAME="3G/2G 双模" ;;
        900) _NMNAME="仅 NSA（5G+4G）" ;;
        "")  _NMNAME="--" ;;
        *)   _NMNAME="模式$1" ;;
    esac
}
_netmode_name() { _netmode_namev "$1"; printf '%s' "$_NMNAME"; }

# 读 ofono 的技术偏好 TechnologyPreference（modem 级，不是卡槽级）。
# 这是唯一能表达「仅 NSA」的地方：设成 "NSA only" 后实测 CEREG act=13、CSCON access=8。
_tech_prefv() {
    # 2026-12-23 v3: dbus|sed 2 fork -> _dbusv + 内建取 TechnologyPreference 的下一行值
    _ril_ofv "${1:-1}"
    _dbusv "$_RIL" org.ofono.RadioSettings.GetProperties 2>/dev/null
    _TP=""
    _tph=0
    while IFS= read -r _l || [ -n "$_l" ]; do
        if [ "$_tph" = 0 ]; then
            case "$_l" in
                *'string "TechnologyPreference"'*) _tph=1 ;;
            esac
        else
            case "$_l" in
                *'variant'*)
                    _v=${_l#*variant}
                    _v=${_v#*string }
                    _v=${_v# }
                    _v=${_v#\"}
                    _v=${_v%\"}
                    _TP=$_v
                    break
                    ;;
            esac
        fi
    done <<EOF
$_DBOUT
EOF
}
_tech_pref() { _tech_prefv "$1"; printf '%s' "$_TP"; }

# 设技术偏好（原厂选网的唯一入口）。
# 1) 设完必须 CFUN 复位才会重新附着，否则会一直 CEREG stat=0（无服务）；
# 2) 它会由 RIL 自己换算并改写 AT+SPTESTMODE（含让另一 modem 让出 NR），
#    所以**不要再自己写 AT+SPTESTMODE**，否则会绕开 RIL 的账本、撞上 +CME ERROR: 4。
# 返回 dbus 原始回包：调用方要据此判成败（RIL 对非数据卡会直接 Operation failed），
# 不能再 >/dev/null 2>&1 吞掉，否则又是「面板说成功、实际没变」。
_set_tech_pref() {
    _dbus_t 20000 "$(_ril_of "${2:-1}")" org.ofono.RadioSettings.SetProperty \
        string:"TechnologyPreference" variant:string:"$1" 2>&1
}

# TechPref 名 → mode 码（_pref_of_mode 的逆）
_mode_of_prefv() {
    case "$1" in
        "NSA only")                       _MP=900 ;;
        "NR 5G only")                     _MP=128 ;;
        "NR 5G/LTE auto")                 _MP=131 ;;
        "NR 5G/LTE/GSM/WCDMA auto")       _MP=134 ;;
        "LTE only")                       _MP=3 ;;
        *) _MP="" ;;
    esac
}
_mode_of_pref() { _mode_of_prefv "$1"; printf '%s' "$_MP"; }

# 当前两个槽的 mode 码，回显 "m1 m2"
# 【WiFi6 新机适配】无 atcmd（新机只有 ofono DBus），AT+SPTESTMODE? 读不到 →
# 旧逻辑把 _m1 写死 131，导致切换网模后面板永远显示「5G+4G 自动」、
# 用户以为「切换了没反应」（实际后端 TechPref 已变）。
# 所以优先从各槽 ofono RadioSettings.TechnologyPreference 反推 mode；
# AT 仅作老机（有 atcmd）兜底。
_netmode_pair() {
    _tech_prefv 1; _nm1=$_TP
    _tech_prefv 2; _nm2=$_TP
    _m1=$(_mode_of_pref "$_nm1")
    _m2=$(_mode_of_pref "$_nm2")
    if [ -n "$_m1" ] || [ -n "$_m2" ]; then
        [ -n "$_m1" ] || _m1=3
        [ -n "$_m2" ] || _m2=3
        _NM_PAIR="$_m1 $_m2"
        return 0
    fi
    # 老机兜底：AT+SPTESTMODE?
    _atvalv 'AT+SPTESTMODE?' '+SPTESTMODE'; _nm=$_ATV
    _oifs=$IFS; IFS=,
    set -- $_nm
    IFS=$_oifs
    _m1=${1:-}; _m1=${_m1//[!0-9]/}
    _m2=${2:-}; _m2=${_m2//[!0-9]/}
    [ -n "$_m1" ] || _m1=131
    case "$_m2" in ''|0) _m2=1 ;; esac
    _NM_PAIR="$_m1 $_m2"
}

# ---------------- ICCID（无卡时只有厂商配置有值） ----------------

ICCID_CFG=""
for _c in /mnt/data/fy/config/iccidcfg /mnt/userdata/data/fy/config/iccidcfg; do
    [ -f "$_c" ] && { ICCID_CFG=$_c; break; }
done

_iccid_cfgv() {
    # ★ 2026-12-23 v3b：原 sed|sed|tr 3 fork；改内建读 ICCID_CFG 取 "<tag>|<类型>|<值>" 第 3 段首行。
    _CV=""
    [ -n "$ICCID_CFG" ] || return 0
    while IFS= read -r _iv_l || [ -n "$_iv_l" ]; do
        _iv_l=${_iv_l%$'\r'}
        case "$_iv_l" in
            "$1|"*)
                _iv_t=${_iv_l#*|}
                case "$_iv_t" in
                    *'|'*) _CV=${_iv_t#*|} ;;
                    *) _CV="" ;;
                esac
                return 0
                ;;
        esac
    done < "$ICCID_CFG" 2>/dev/null
}
_iccid_cfg() { _iccid_cfgv "$1"; printf '%s' "$_CV"; }

# 槽1 用 isim（内置卡）、槽2 用 esim2，取不到再互相兜底
_slot_iccid_cfgv() {
    if [ "$1" = "2" ]; then
        _iccid_cfgv cfg_iccid_loc_esim2
        [ -n "$_CV" ] || _iccid_cfgv cfg_iccid_loc_isim2
    else
        _iccid_cfgv cfg_iccid_loc_isim
        [ -n "$_CV" ] || _iccid_cfgv cfg_iccid_loc_esim
    fi
    _SIC=$_CV
}
_slot_iccid_cfg() { _slot_iccid_cfgv "$1"; printf '%s' "$_SIC"; }

# ---------------- 系统信息 ----------------

# CPU 占用率：一阶平滑（EMA）。
# 原实现是「本次与上次调用 /proc/stat 的差值」，但面板每 1s 拉一次、首页还有 5 路并发，
# 两次调用常常只隔几十毫秒，抽到的是瞬时尖峰 —— 实测本机 2 核真实占用只有 ~20%，
# 面板却经常显示 50%+，看着像负载爆了。改成：
#     显示值 = 0.7 × 上次显示值 + 0.3 × 本次瞬时值
# 既跟得上真实均值，又不会被单次尖峰带飞。EMA 与 /proc/stat 快照一起存盘，
# 所以并发的那几路也会推进平滑，数值稳定。
# 两次调用时间差为 0（并发撞在一起）时不注入「假 0」，保持上次值不变。
_cpu_pct() {
    _cs=$(awk '/^cpu /{t=0; for(i=2;i<=NF;i++) t+=$i; printf "%s %s", t, $5+$6; exit}' /proc/stat 2>/dev/null)
    [ -n "$_cs" ] || { echo 0; return 0; }
    _tt=${_cs%% *}
    _ii=${_cs##* }
    _pt=0; _pi=0; _pe=""
    if [ -f /tmp/.devcg_cpu ]; then
        read -r _pt _pi _pe < /tmp/.devcg_cpu
    fi
    _dt=$((_tt - _pt))
    _di=$((_ii - _pi))
    if [ "$_dt" -gt 0 ] 2>/dev/null; then
        _inst=$(awk -v d="$_dt" -v i="$_di" 'BEGIN{ p=(d-i)*100/d; if(p<0)p=0; if(p>100)p=100; printf "%.1f", p }')
        if [ -n "$_pe" ]; then
            _pe=$(awk -v p="$_pe" -v i="$_inst" 'BEGIN{ v=0.7*p+0.3*i; if(v<0)v=0; if(v>100)v=100; printf "%.1f", v }')
        else
            # 首次运行没有历史 EMA，直接用瞬时值，避免从 0 慢慢往上爬
            _pe=$_inst
        fi
    fi
    [ -n "$_pe" ] || _pe=0
    printf '%s %s %s' "$_tt" "$_ii" "$_pe" > /tmp/.devcg_cpu.new
    mv -f /tmp/.devcg_cpu.new /tmp/.devcg_cpu 2>/dev/null
    printf '%s' "$_pe"
}

# ---------------- 电池 ----------------
# 本机电池读取有两个坑（实测，勿凭经验改）：
#   1) /sys/class/power_supply/battery/status 不准：插着 USB 快充、充电 IC 明确报
#      Charging 时，它仍报 "Not charging"。所以「是否在充电」一律以充电 IC
#      sgm4154x-charger/status 为准，battery/status 只在读不到时兜底。
#   2) battery/current_now 充电时是正数；面板约定「充电为负、放电为正」，
#      这里按充电状态统一符号后再输出，前端直接用。
#   3) battery/input_current_limit 与 battery/constant_charge_current 读回是乱值
#      （2 亿多，驱动没做单位换算），只有 sgm4154x-charger 下那两个是真值。
BATT_DIR=/sys/class/power_supply/battery
CHG_DIR=/sys/class/power_supply/sgm4154x-charger

_bat_rd() { cat "$1" 2>/dev/null | tr -d '\r\n'; }

# 读整数节点，空值/非数字回退为 $2
_bat_rdn() {
    _v=$(_bat_rd "$1")
    case "$_v" in
        ''|*[!0-9-]*) printf '%s' "$2" ;;
        *) printf '%s' "$_v" ;;
    esac
}

_bat_status() {
    _s=$(_bat_rd "$CHG_DIR/status")
    [ -n "$_s" ] || _s=$(_bat_rd "$BATT_DIR/status")
    printf '%s' "$_s"
}

# 充电中/已充满都算「在充电」（Full 时电流也带负号，表示电池已吃满）
_bat_charging() {
    case "$(_bat_status)" in
        Charging|Full) echo 1 ;;
        *) echo 0 ;;
    esac
}

_bat_json() {
    _st=$(_bat_status)
    case "$_st" in Charging|Full) _chg=1 ;; *) _chg=0 ;; esac
    # ★ 2026-12-12: battery/capacity 冻结死值（充放电都不动），统一改用电量计 fgu 活值，
    #   与 state.sh/led.sh/ledw.sh 同源，消除面板 19/90 横跳。读不到才退回 battery。
    _cap=$(_bat_rdn "/sys/class/power_supply/sc27xx-fgu/capacity" -1)
    [ "$_cap" -ge 0 ] 2>/dev/null || _cap=$(_bat_rdn "$BATT_DIR/capacity" 0)
    _v=$(_bat_rdn "$BATT_DIR/voltage_now" 0)
    _i=$(_bat_rdn "$BATT_DIR/current_now" 0)
    _ai=${_i#-}
    if [ "$_chg" = 1 ]; then _i=$((0 - _ai)); else _i=$_ai; fi
    _t=$(_bat_rdn "$BATT_DIR/temp" 0)
    _present=0
    [ -f "$BATT_DIR/present" ] && _present=$(_bat_rdn "$BATT_DIR/present" 0)
    # 充电区间（用户设定，存 fyapp.conf）：低于 Start% 恢复充电，充到 Stop% 停止；0=未启用
    _cs=$(_conf_get batt_chg_max); case "$_cs" in ''|*[!0-9]*) _cs=100 ;; esac
    [ "$_cs" -ge 20 ] 2>/dev/null && [ "$_cs" -le 100 ] 2>/dev/null || _cs=100
    _ce=$_cs
    # ★ 2026-12-12: 原厂 charge_type 实测报 Fast 但 input_current_limit 仅 500mA
    #   （USB SDP 标准电流），盲信会显示"快充"误导。按实际电流限制修正。
    _ct=$(_bat_rd "$CHG_DIR/charge_type")
    _ill=$(_bat_rdn "$CHG_DIR/input_current_limit" 0)
    [ -n "$_ct" ] || _ct=Unknown
    if [ "$_ill" -gt 0 ] 2>/dev/null && [ "$_ill" -le 550000 ]; then
        _ct="USB标准 (500mA)"
    elif [ "$_ill" -gt 550000 ] 2>/dev/null && [ "$_ill" -le 1000000 ]; then
        _ct="USB3 (900mA)"
    elif [ "$_ill" -gt 1000000 ] 2>/dev/null; then
        _ct="快充 ($((_ill / 1000))mA)"
    fi
    printf '{"Present":%s,"Capacity":%s,"Status":"%s","Charging":%s,"VoltageMv":%s,"CurrentMa":%s,"TempC":%s,"ChargeFull":%s,"ChargeCounter":%s,"TimeToFull":%s,"ChargeType":"%s","UsbType":"%s","Technology":"%s","InputCurrentLimit":%s,"ConstantChargeCurrent":%s,"CurrentMax":%s,"ChgStart":%s,"ChgStop":%s}' \
        "$_present" "$_cap" "$(_jesc "$_st")" "$_chg" "$((_v / 1000))" "$((_i / 1000))" \
        "$(awk -v t="$_t" 'BEGIN{printf "%.1f", t/10}')" \
        "$(_bat_rdn "$BATT_DIR/charge_full" 0)" \
        "$(_bat_rdn "$BATT_DIR/charge_counter" 0)" \
        "$(_bat_rdn "$BATT_DIR/time_to_full_now" 0)" \
        "$(_jesc "$_ct")" \
        "$(_jesc "$(_bat_rd "$CHG_DIR/usb_type")")" \
        "$(_jesc "$(_bat_rd "$BATT_DIR/technology")")" \
        "$(_bat_rdn "$CHG_DIR/input_current_limit" 0)" \
        "$(_bat_rdn "$CHG_DIR/constant_charge_current" 0)" \
        "$(_bat_rdn "$BATT_DIR/current_max" 0)" \
        "$_cs" "$_ce"
}

api_get_sys() {
    _epoch_nowv; _now=$_EPOCH
    _b=$(_snap_get "$SYS_CACHE" "$SYS_STAMP" "$SYS_TTL" "$_now") && { _out "$_b"; return 0; }

    # 系统编译时间：/proc/version 的 "#1 SMP PREEMPT <时间>" 段
    _build=$(sed -n 's/.*PREEMPT \(.*\)$/\1/p' /proc/version 2>/dev/null | tr -d '\r\n')
    [ -n "$_build" ] || _build=$(cat /proc/version 2>/dev/null | tr -d '\r\n')
    _ever=$(cat /etc/version 2>/dev/null | tr -d '\r\n')
    _osv=$(sed -n 's/^VERSION="\(.*\)"$/\1/p' /etc/os-release 2>/dev/null | sed -n '1p')
    # _dbus_prop 的 awk 会把 variant 的外层引号一起带出来，这里去掉
    _rev=$(_dbus_prop /ril_0 org.ofono.Modem Revision | tr -d '"')

    # 内存四项一次读完（原来把同一个 /proc/meminfo 读了四遍）
    set -- $(awk '/^MemTotal:/{t=$2*1024} /^MemAvailable:/{a=$2*1024} /^MemFree:/{f=$2*1024} /^Cached:/{c=$2*1024} END{printf "%s %s %s %s", t+0, a+0, f+0, c+0}' /proc/meminfo 2>/dev/null)
    _mt=${1:-0}; _ma=${2:-0}; _mb=${3:-0}; _mc=${4:-0}

    _up=$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null)
    [ -n "$_up" ] || _up=0

    # 根分区与数据分区（取整到 KB）。一次 df 同时问两个挂载点：
    # /mnt/data 是 /mnt/userdata 的软链，df 按参数顺序各出一行，正好四个数。
    _dfv=$(df -k / /mnt/data 2>/dev/null | awk 'NR>1{printf "%s %s\n", $2, $3}')
    _rk=0; _ru=0; _dk=0; _du=0; _dn=0
    for _v in $_dfv; do
        _dn=$((_dn + 1))
        case "$_dn" in
            1) _rk=$_v ;; 2) _ru=$_v ;; 3) _dk=$_v ;; 4) _du=$_v ;;
        esac
    done

    _did=$(cat /home/root/fyapp/device_id 2>/dev/null | sed -n 's/^id=//p' | sed -n '1p')
    [ -n "$_did" ] || _did=$(sed -n 's/^Serial[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | sed -n '1p' | tr -dc '0-9A-Za-z')

    _body="{\"Code\":0,\"Error\":\"\",\"Data\":{\"BuildDate\":\"$(_jesc "$_build")\",\"EtcVersion\":\"$(_jesc "$_ever")\",\"OsVersion\":\"$(_jesc "$_osv")\",\"ModemRevision\":\"$(_jesc "$_rev")\",\"Host\":\"$(_jesc "$(hostname 2>/dev/null)")\",\"DeviceId\":\"$(_jesc "$_did")\",\"CpuPercent\":$(_cpu_pct),\"MemTotal\":$_mt,\"MemAvail\":$_ma,\"MemFree\":$_mb,\"MemCached\":$_mc,\"Uptime\":$_up,\"RootTotalKb\":$_rk,\"RootUsedKb\":$_ru,\"DataTotalKb\":$_dk,\"DataUsedKb\":$_du,\"Battery\":$(_bat_json)}}"
    _snap_put "$SYS_CACHE" "$_body" "$SYS_STAMP"
    _out "$_body"
}

# 清理缓存：sync 落盘后丢弃 page cache（/proc/sys/vm/drop_caches=3）
# 这是内核提供的标准接口，只回收文件缓存，不会杀进程、不影响已打开的文件
# 注意：判据必须用 Cached 的下降量。MemAvailable = MemFree + 可回收缓存，
# 丢缓存只是把「可回收缓存」变成 MemFree，MemAvailable 几乎不变（实测只涨 100KB 级）
api_mem_clean() {
    _cb=$(awk '/^Cached:/{print $2}' /proc/meminfo 2>/dev/null)
    [ -n "$_cb" ] || _cb=0
    sync
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
    _rc=$?
    sleep 1

    _ca=$(awk '/^Cached:/{print $2}' /proc/meminfo 2>/dev/null)
    _mt=$(awk '/^MemTotal:/{print $2*1024}' /proc/meminfo 2>/dev/null)
    _ma=$(awk '/^MemAvailable:/{print $2*1024}' /proc/meminfo 2>/dev/null)
    _mf=$(awk '/^MemFree:/{print $2*1024}' /proc/meminfo 2>/dev/null)
    _mc=$(awk '/^Cached:/{print $2*1024}' /proc/meminfo 2>/dev/null)
    [ -n "$_ca" ] || _ca=0
    [ -n "$_mt" ] || _mt=0; [ -n "$_ma" ] || _ma=0
    [ -n "$_mf" ] || _mf=0; [ -n "$_mc" ] || _mc=0

    if [ "$_rc" != "0" ]; then
        _err 1004 "清理失败：drop_caches 不可写"
        return 0
    fi

    _fk=$(( _cb - _ca ))
    [ "$_fk" -lt 0 ] && _fk=0
    if [ "$_fk" -ge 1024 ]; then
        _msg="已清理缓存，释放 $(( (_fk + 512) / 1024 )) MB"
    else
        _msg="已清理缓存，当前已无多余缓存"
    fi

    # 内存数字刚变，丢掉 sys 快照，免得面板立刻又读回清理前的旧值
    rm -f "$SYS_CACHE" "$SYS_STAMP" 2>/dev/null

    _ok "{\"ok\":true,\"msg\":\"$(_jesc "$_msg")\",\"Freed\":$(( _fk * 1024 )),\"MemTotal\":$_mt,\"MemAvail\":$_ma,\"MemFree\":$_mf,\"MemCached\":$_mc}"
}

# 设置充电上限（只设一个最高电量，默认100=不限制）
api_set_batt() {
    _body=$(_read_body)
    _m=$(printf '%s' "$_body" | sed -n 's/.*"max"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p')
    [ -n "$_m" ] || _m=$(printf '%s' "$_body" | sed -n 's/.*"stop"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p')
    case "$_m" in ''|*[!0-9]*) _err 1001 "电量无效"; return 0 ;; esac
    if [ "$_m" -lt 20 ] || [ "$_m" -gt 100 ]; then
        _err 1001 "充电上限范围 20~100"; return 0
    fi
    _conf_set batt_chg_max "$_m"
    FYAPP_HOME=/home/root/fyapp sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/net.sh; batt_range_ensure' >/dev/null 2>&1
    if [ "$_m" -ge 100 ]; then
        _res 0 "充电上限已关闭（充满为止）"
    else
        _res 0 "充电上限已设为 ${_m}%（达到后直供电）"
    fi
}

# ---------------- 状态快照 ----------------

api_get_state() {
    # ★ 2026-12-23 v3：$(cat) → 内建 read（0 fork）
    _v=""
    while IFS= read -r _l || [ -n "$_l" ]; do
        _v="${_v}${_l}"$'\n'
    done < /tmp/fyapp_state.json 2>/dev/null
    _v=${_v%$'\n'}
    [ -n "$_v" ] || { _err 1001 "状态尚未采集（fyapp 守护进程可能未运行）"; return 0; }
    _ok "$_v"
}

# ---------------- 双卡：信息 / 切卡 / 飞行 / 改串 / 网络模式 ----------------

api_get_sim() {
    _epoch_nowv; _now=$_EPOCH
    # 切卡进行中不读快照：那段窗口是中间态，读了面板会显示「仅4G」(见 SWITCH_LOCK 说明)
    if ! _sim_switch_busy; then
        _b=$(_snap_get "$SIM_CACHE" "$SIM_STAMP" "$SIM_TTL" "$_now") && { _out "$_b"; return 0; }
    fi

    # _active_slot 给的是内部槽号；对外槽号与内部槽号直接对应（见 _ext_slot）
    _active_slotv; _acti=$_ACT_SLOT
    _act=$_acti
    _netmode_pair
    set -- $_NM_PAIR
    _m1=$1
    _m2=$2

    _arr=""
    # 遍历顺序决定面板上两张小卡的位置：数组先出现的在左。对外槽号 == 内部槽号，
    # 按内部槽号**升序**遍历，输出即对外 1、2 升序，面板上「卡槽1 在左、卡槽2 在右」。
    for _s in 1 2; do
        _ril=$(_ril_of "$_s")
        # 先查 Present（SimManager 一次 dbus）：空槽走快速路径，省掉 IMEI/ICCID/制式
        # 等所有 AT 与 dbus。单卡用户每刷一次 SIM 页少跑 ~11 条 AT + 3 次 dbus，
        # 实测接口从 1.2s 降到 ~0.4s，点击不再卡。
        _dbus_propv "$_ril" org.ofono.SimManager Present; _present=$_DPV
        # 【2026-10-25】ofono 链不可用（stub rild）→ 兜底 AT+CPIN?（直连，与射频无关）
        [ -n "$_present" ] || {
            case "$(/sbin/atcmd 'AT+CPIN?' 2>/dev/null)" in
                *READY*) _present=true ;;
                *ERROR*|*error*) _present=false ;;
                *) _present=unknown ;;
            esac
        }
        # Modem 接口的 Online（飞行态判据）一次 GetProperties 取到
        _dbusv "$_ril" org.ofono.Modem.GetProperties; _mdump=$_DBOUT
        _prop_ofv "$_mdump" Online; _online=$_POV
        # 【2026-10-25】stub rild 下 ofono 的 Modem 视图是僵尸：Powered/Online 永远 false、
        # 不随射频更新（实测 AT+CFUN?=1、CREG 已注册 LTE，这里仍报 false）。非空的 stale
        # false 会骗过下面 [ -n "$_online" ] 兜底条件 → 面板显示「飞行模式/不在线」。
        # Powered=false 即陈旧标记（真 modem 通电时 ofono 报 true），清空改信 AT。
        _prop_ofv "$_mdump" Powered; [ "$_POV" = "false" ] && _online=""
        # 【2026-10-25】ofono 链不可用 → 兜底 AT+CFUN?（+CFUN:1=online / 0=飞行）
        [ -n "$_online" ] || {
            case "$(/sbin/atcmd 'AT+CFUN?' 2>/dev/null)" in
                *'+CFUN: 1'*) _online=true ;;
                *'+CFUN: 0'*) _online=false ;;
                *) _online=unknown ;;
            esac
        }

        if [ "$_present" != "true" ]; then
            # 空槽：IMEI 也必须实时读（AT+SPIMEI? 走本槽 ril，不依赖卡）。
            # 原来直接用 Serial——那是 ofonod 启动时的快照，改串后永远不变，
            # 无卡时面板「当前 IMEI」就一直停在旧串号（2026-09-23 用户反馈）。
            # 读不到才退回 Serial。其余字段留空维持空槽快速路径。
            _live_imeiv "$_ril"; _imei=$_LIVE_IMEI
            [ -n "$_imei" ] || { _prop_ofv "$_mdump" Serial; _imei=$_POV; }
            # 全链失败（ofono 死 + atcmd 无回包）时退回配置记录值，与 api_siminfo
            # 同源（cfg_common_imei0/1）；cfg 是旧串，仅优于面板显示 "--"
            [ -n "$_imei" ] || _imei=$(_cfg_val cfg_common_imei$((_s - 1)))
            _live_cc=""
            _cc=""
            _imsi=""
            _opn="--"
            _plmn=""
            _rstat=""
            _csq=""
            _num=""
            _tech_text=""
            _psreg=""
        else
            # IMEI 以实时值为准（理由见 _slot_imei 上方注释）：Serial 是 ofonod 启动时的
            # 快照，改串后不更新，会让面板一直显示旧串号
            _live_imeiv "$_ril"; _imei=$_LIVE_IMEI
            [ -n "$_imei" ] || { _prop_ofv "$_mdump" Serial; _imei=$_POV; }
            # 全链失败（ofono 死 + atcmd 无回包）时退回配置记录值，与 api_siminfo
            # 同源（cfg_common_imei0/1）；cfg 是旧串，仅优于面板显示 "--"
            [ -n "$_imei" ] || _imei=$(_cfg_val cfg_common_imei$((_s - 1)))

            # ICCID：首选 ofono 登记的卡内真值（拔插实测跟着卡走）。
            # 不能用 AT+ICCID 文本提取：本机 ICCID 含字母（如 898600b7...），
            # tr -dc '0-9' 会把字母当分隔符截断，实时读取必然为空。
            # 配置里的登记值只在没卡时兜底（厂商 eSIM 场景），换自己的卡后
            # 登记值就是旧卡，优先信 ofono。
            _dbusv "$_ril" org.ofono.SimManager.GetProperties; _simd=$_DBOUT
            _prop_ofv "$_simd" CardIdentifier; _live_cc=$_POV
            _cc=$_live_cc
            [ -n "$_cc" ] || { _slot_iccid_cfgv "$_s"; _cc=$_SIC; }
            _atdigits_slotv "$_s" 'AT+CIMI'; _imsi=$_ADIG

            # 运营商：AT+COPS? 在本机固件上返回垃圾值（实测槽1 "s"、槽2 "0"），
            # 面板会直接显示这个垃圾串。改从 ofono SimManager 取卡内签约 PLMN
            # （MCC+MNC，槽1 实测 460/07），取不到再用 IMSI 前 5 位推（IMSI 必以 MCC+MNC 开头）。
            # 顺带省掉一次 AT 往返（复用上面的 _simd，不再单独发 dbus）。
            _prop_ofv "$_simd" MobileCountryCode; _plmn=$_POV
            _prop_ofv "$_simd" MobileNetworkCode; _plmn=$_plmn$_POV
            if [ -z "$_plmn" ]; then
                _plmn=${_imsi:0:5}
                _plmn=${_plmn//[!0-9]/}
                [ ${#_plmn} -ge 5 ] || _plmn=""
            fi
            # PLMN 优先映射中文名；未收录的 PLMN 用卡里写的运营商名兜底
            _op_namev "$_plmn"; _opn=$_ON
            if [ "$_opn" = "$_plmn" ]; then
                _prop_ofv "$_simd" ServiceProviderName
                _op_spn_cnv "$_POV"; _opn=$_OSPN
            fi
            [ -n "$_opn" ] || _opn=--
            _atval_slotv "$_s" 'AT+CREG?' '+CREG'
            _oifs=$IFS; IFS=,
            set -- $_ASV
            IFS=$_oifs
            _rstat=${2:-}; _rstat=${_rstat//[!0-9]/}
            _atval_slotv "$_s" 'AT+CSQ' '+CSQ'
            _oifs=$IFS; IFS=,
            set -- $_ASV
            IFS=$_oifs
            _csq=${1:-}; _csq=${_csq//[!0-9]/}
            # ★ 2026-12-18 用户 10 步方案 第4步「IMEI/ICCID/型号启动读一次」同理：
            #   本机号码(AT+CNUM)属于静态签约信息，卡不换就不会变。原来每 2s 采一次，
            #   实测几分钟内 158 次全是这条，是 AT 通道最大的浪费点。
            #   ★ 分两种情况处理（用户要求：物联卡显示「流量卡」，正常手机卡必须显示号码）：
            #     ① 读到号码 → 永久缓存（换卡 ICCID 变才失效）。手机卡立刻显示号码。
            #     ② 读不到   → 只做**短期**负缓存（TTL 300s），不是永久。
            #        原因：AT+CNUM 偶发超时/失败也会"读不到"，若永久记住，
            #        手机卡会被永久误判成物联卡、再也读不出号码。
            #        TTL 到期自动重试，正常手机卡最多 5 分钟内一定能显示出来。
            _num=""
            _numcc="${_live_cc:-$_cc}"
            case "$_numcc" in ''|*[!0-9A-Za-z]*) _numcc="" ;; esac
            _numkey="simnum_${_s}_${_numcc}"
            _numnegkey="simnumneg_${_s}_${_numcc}"
            if [ -n "$_numcc" ]; then
                _conf_getv "$_numkey"; _num=$_CGV
                # 负缓存有效期判断
                _conf_getv "$_numnegkey"; _numneg=$_CGV
                case "$_numneg" in ''|*[!0-9]*) _numneg=0 ;; esac
                _epoch_nowv
                if [ "$_numneg" -gt 0 ] && [ $(( _EPOCH - _numneg )) -lt 300 ]; then
                    # 负缓存仍有效：这一拍不再发 AT
                    [ -n "$_num" ] || _num=""
                    _num_skip=1
                else
                    _num_skip=0
                fi
            else
                _num_skip=0
            fi
            if [ "$_num_skip" != "1" ] && [ -z "$_num" ]; then
                _atval_slotv "$_s" 'AT+CNUM' '+CNUM'
                _oifs=$IFS; IFS=,
                set -- $_ASV
                IFS=$_oifs
                _num=${2:-}
                _num=${_num//\"/}
                _num=${_num//[!0-9+]/}
                if [ -n "$_numcc" ]; then
                    if [ -n "$_num" ]; then
                        # ① 拿到号码：永久缓存 + 清掉负缓存
                        _conf_set "$_numkey" "$_num" 2>/dev/null
                        _conf_set "$_numnegkey" 0 2>/dev/null
                    else
                        # ② 没拿到：只记时间戳，300s 后自动重试
                        _epoch_nowv; _conf_set "$_numnegkey" "$_EPOCH" 2>/dev/null
                    fi
                fi
            fi
            # _slot_tech_text 回 "制式|PS注册态"：PS 注册态来自 +CEREG，是 5G SA 下
            # 唯一可信的“有没有网”判据（_rstat 用的 +CREG 在 SA 下会回非标准 8）。
            _slot_tech_textv "$_s"; _tech_all=$_STT
            _tech_text=${_tech_all%%|*}
            _psreg=${_tech_all##*|}
            # 老固件 / 回包不带 stat 时退回 CREG，至少不比原来差
            [ -n "$_psreg" ] || _psreg=$_rstat
        fi

        if [ "$_s" = "1" ]; then _m=$_m1; else _m=$_m2; fi

        _isfly=false
        if [ "$_online" = "false" ]; then
            # ★ 假飞行拦截：ofono zombie 视图可能报 Online=false（stub rild 下不随射频更新），
            #   但 modem 实际在线（能收基站/CEREG 已注册）。注册态是硬件级真值：
            #   PsReg/Reg = 1(home)/5(roam)/6(home SMS-only)/8(roam SMS-only) 均为已注册。
            #   已注册就绝不是飞行模式 -> 纠正 Online 并取消飞行判定。
            case "$_psreg:$_rstat" in
                1:*|5:*|6:*|8:*|*:1|*:5|*:6|*:8) _online=true ;;
            esac
            [ "$_online" = "false" ] && _isfly=true
        fi
        _isact=false
        [ "$_acti" = "$_s" ] && _isact=true

        # 2026-12-23 v3: 11 处 $(_jesc) 子壳 -> _jescv 内建（0 fork）
        _jescv "$_online"; _j_on=$_JE
        _jescv "$_present"; _j_pr=$_JE
        _jescv "$_imei"; _j_im=$_JE
        _jescv "$_cc"; _j_cc=$_JE
        _jescv "$_live_cc"; _j_lc=$_JE
        _jescv "$_imsi"; _j_si=$_JE
        _jescv "$_num"; _j_nm=$_JE
        _jescv "$_opn"; _j_op=$_JE
        _jescv "$_plmn"; _j_pl=$_JE
        _jescv "$_tech_text"; _j_tt=$_JE
        _netmode_namev "$_m"; _jescv "$_NMNAME"; _j_mn=$_JE
        _arr="$_arr{\"Slot\":$_s,\"Active\":$_isact,\"Flight\":$_isfly,\"Online\":\"$_j_on\",\"Present\":\"$_j_pr\",\"Imei\":\"$_j_im\",\"Iccid\":\"$_j_cc\",\"IccidLive\":\"$_j_lc\",\"Imsi\":\"$_j_si\",\"Phone\":\"$_j_nm\",\"Operator\":\"$_j_op\",\"Plmn\":\"$_j_pl\",\"Reg\":\"${_rstat:-}\",\"PsReg\":\"${_psreg:-}\",\"ActText\":\"$_j_tt\",\"Csq\":\"${_csq:-}\",\"NetMode\":\"${_m:-}\",\"NetModeName\":\"$_j_mn\"},"
    done

    # 【2026-10-25】TechPref 回退：stub rild 下 /ril_0 的 RadioSettings 直接 UnknownMethod，
    # _tech_pref 返回空 → 面板把活动槽画成「None」。空时退回 conf 里记的档位，再不行按自动。
    _tech_prefv "$_acti"; _tp=$_TP
    _conf_getv netmode_pref; [ -n "$_tp" ] || _tp=$_CGV
    [ -n "$_tp" ] || _tp="NR 5G/LTE auto"
    _jescv "$_tp"; _j_tp=$_JE
    _body="{\"Code\":0,\"Error\":\"\",\"Data\":{\"ActiveSlot\":$_act,\"TechPref\":\"$_j_tp\",\"Slots\":[${_arr%,}]}}"
    # 切卡进行中不写快照：否则把中间态固化下来，切完面板会先显示「仅4G」(见 SWITCH_LOCK 说明)
    if ! _sim_switch_busy; then
        # ★ 2026-12-18 空值保护（修「切网络模式后 SIM 信息消失」）：
        #   切档瞬间 modem 正在 CFUN 复位/重搜网，读卡会失败 → 两槽全判成无卡。
        #   若旧快照里明明有卡，说明这是中间态而不是真拔卡，此时**不覆盖**快照，
        #   直接沿用旧值返回，面板就不会闪成空。
        #   判据：新结果里两槽 Present 都是 false，且旧快照里至少有一槽 true。
        # ★ 2026-12-23 v3b: 2×grep -c 子壳 -> 内建 case 命中（只需要「有没有」，0 fork）
        _new_has=0
        case "$_body" in *'"Present":"true"'*) _new_has=1 ;; esac
        if [ "$_new_has" = 0 ] && [ -s "$SIM_CACHE" ]; then
            _old_body=""
            IFS= read -r _old_body 2>/dev/null < "$SIM_CACHE" || :
            _old_has=0
            case "$_old_body" in *'"Present":"true"'*) _old_has=1 ;; esac
            if [ "$_old_has" -gt 0 ]; then
                # 保留旧快照与时间戳，本次直接回旧值（下一次请求继续尝试重算）
                _out "$(cat "$SIM_CACHE" 2>/dev/null)"
                return 0
            fi
        fi
        printf '%s' "$_body" > "$SIM_CACHE"
        printf '%s' "$_now" > "$SIM_STAMP"
    fi
    _out "$_body"
}

api_set_sim_switch() {
    _sim_cache_drop
    _body=$(_read_body)
    # 2026-12-17 写操作溯源：只记真实的切卡/改档请求，便于区分面板点击与设备自发行为
    echo "$(date '+%F %T') SET_SIM_SWITCH body=$_body remote=$REMOTE_ADDR" >> /home/root/fyapp/log/api_write.log 2>/dev/null
    _slot=$(_jnum "$_body" slot)
    case "$_slot" in 1|2) ;; *) _err 1001 "slot 必须是 1 或 2"; return 0 ;; esac
    # 进入切卡：标记进行中，防止常驻采集器把中间态(仅4G)写进双卡快照(见 SWITCH_LOCK 说明)
    _sim_switch_begin
    # 入参是对外槽号，与内部槽号一致（见 _ext_slot），统一按内部槽号处理
    _islot=$(_ext_slot "$_slot")

    # 2026-09-26 参考机可恢复实验结论：AT+SPCONFIGSIMSLOT **不是单/双卡开关**。
    # 本平台两个 modem 各自对应一个物理槽，两槽的卡**任何时刻都能同时读到**；
    # 66051 与 16777731 都实测为双卡（两张卡都在），区别只是「哪个 modem 对应哪个
    # 物理槽」被调换。所以切卡根本不需要动这个 NV。
    # 而"写 mux + AT+CFUN=0/1 复位"会让 ofono 把另一个 ril 枚举失败（SimManager 属性
    # 全丢、Present 永远 false，变成空存根），写回原值 / 重启 ofonod 都拉不回来，
    # **必须整机重启才恢复**——这正是"切到卡一就读不到卡二"的原因。
    # 因此切卡只切数据卡：把 ofono 的活动数据卡指到目标 ril，不动 mux、不做 CFUN 复位，
    # 两个 ril 全程在线，两张卡信息随时可读。
    # 注意 dbus 类型必须写 objpath:，写成 object: 会报 Unknown type —— 等于没调用。
    _tril=$(_ril_of "$_islot")
    # 【2026-10-27】目标槽无卡 → 直接拒绝，别去 SetOnline/SetDataCard 空槽再干等 30s
    # （空槽 SetDataCard 永远成功不了，原逻辑轮询 30s 才报「切换失败」，用户感知=卡死）。
    # 判据与 api_get_sim 一致：SimManager.Present=true 才算有卡；ofono 链不可用时回退 AT+CPIN?。
    _present=$(_dbus_prop "$_tril" org.ofono.SimManager Present)
    [ -n "$_present" ] || {
        case "$(/sbin/atcmd 'AT+CPIN?' 2>/dev/null)" in
            *READY*) _present=true ;;
        esac
    }
    case "$_present" in
        true) ;;
        *)
            _sim_switch_end
            _res 1 "卡槽 $_slot 当前无卡，无法切换数据卡"
            return 0 ;;
    esac
    # 2026-09-27: 目标槽的 modem 若处于离线（本机开机默认停在 CFUN=0，见 v510_startup_shell.sh），
    # SetDataCard 会直接报 org.ofono.Error.NotOnline —— 这正是刷机后新机「无法切卡槽」的原因。
    # 所以切之前先确保目标 ril 在线（与开机脚本同一手段，ofono 自己走 RIL 账本），再切数据卡。
    if [ "$(_dbus_prop "$_tril" org.ofono.Modem Online)" != "true" ]; then
        _dbus "$_tril" org.ofono.Modem.SetOnline boolean:true >/dev/null 2>&1
        _oi=0
        while [ "$_oi" -lt 8 ]; do
            sleep 1
            [ "$(_dbus_prop "$_tril" org.ofono.Modem Online)" = "true" ] && break
            _oi=$((_oi + 1))
        done
    fi
    # 2026-09-27: 切卡前先让「旧数据卡那一路」把 NR 让出来。本平台同刻只允许一路 modem 带 NR，
    # 而 RIL 无法在一条 SetProperty 里同时完成「从另一路收回 NR + 给这一路分配 NR」——实测切到
    # 卡槽1 后设 131/128/900 一律 Operation failed，就是因为旧数据卡那一路还占着 NR。
    # 让位必须趁旧那一路**还是**数据卡时做（RIL 只认数据卡那一路），所以放在 SetDataCard 之前。
    _odc=$(_dbus / org.ofono.Manager.GetDataCard \
         | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
    # 【2026-10-26】原厂式：默认不让位。
    # 逆向结论：原厂 setDefaultDataPhoneId 内部就是 dbus SetDataCard，和我们同一个调用；
    # 但原厂切卡**只做这一步**，没有任何「把旧卡降为仅4G」的动作（fyapp 日志链可证）。
    # 让位是我们自己加的，它是切卡慢的主因（要等 RIL 收回 NR，2~6s）。
    # 默认开启（设 sim_switch_yield=0 可关闭；关闭后不再纠正 NR 归属，
    #   切到档位是「仅4G」的槽会停在 4G，甚至出现 NR 被非数据卡占着的错配）。
    # 【2026-10-27】让位重写：目标是把「非目标槽」降到仅4G、把 NR 腾出来。
    # 判据从「旧数据卡是不是对面」改成**看对面的实际档位**：
    #   RIL 只接受「数据卡那一路」的 SetProperty（实测 2026-10-27），所以当数据卡
    #   已经是目标槽、而对面占着 NR 时，直接降对面会被静默忽略，随后给目标槽
    #   设 auto 必然 Operation failed（实验E：SetDataCard 到 /ril_0 后设 auto 失败）。
    # 解法是「借道」：先把数据卡借到对面让它降下来，再由后面的 SetDataCard 切回目标。
    if [ "$(_conf_get sim_switch_yield)" != "0" ]; then
        _oslot=1; [ "$_islot" = "1" ] && _oslot=2
        # 对面本来就是仅4G → 无需让位（反复切卡时经常如此，能省 2~6s）
        # 【2026-10-27】让位护栏同 api_set_netmode：对面槽为空槽(无 RadioSettings、
        # _tech_pref 返回空)或已仅4G时跳过 —— 否则切到工作槽时会对空槽反复 SetProperty
        # (20s×5)+读回(4s×5)+借道轮询(10s)，单次切卡卡 20~40s（同类 bug）。
        case "$(_tech_pref "$_oslot")" in
            ''|"LTE only") ;;
            *)
            _oril=$(_ril_of "$_oslot")
            if [ "$_odc" != "$_oril" ]; then
                # ① 借道：把数据卡挪到对面（只有对面是数据卡时 RIL 才肯收它的降档请求）
                _dbus / org.ofono.Manager.SetDataCard objpath:"$_oril" >/dev/null 2>&1
                _bi=0
                while [ "$_bi" -lt 10 ]; do
                    _bdc=$(_dbus / org.ofono.Manager.GetDataCard \
                         | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
                    [ "$_bdc" = "$_oril" ] && break
                    _bi=$((_bi + 1))
                    [ "$_bi" -lt 10 ] && sleep 1
                done
            fi
            # ② 降对面的档位，并确认真的降下来（RIL 会「回 OK 但不执行」）
            _set_tech_pref "LTE only" "$_oslot" >/dev/null 2>&1
            _wi=0
            while [ "$_wi" -lt 5 ]; do
                # 先查再等：SetProperty 多数时候会同步等到 RIL 做完才返回，成功直接命中
                [ "$(_tech_pref "$_oslot")" = "LTE only" ] && break
                sleep 2
                _set_tech_pref "LTE only" "$_oslot" >/dev/null 2>&1
                _wi=$((_wi + 1))
            done
            ;;
        esac
    fi

    # 【2026-10-26】SetDataCard 必须回读确认 + 重试。
    # RIL 在重选窗口里会「回 OK 但不执行」，而数据卡迁移本身也要几秒才生效
    # （api_set_netmode 里自己都轮询到 15s）。原来 sleep 2 读一次就判死，必然误判。
    # 最多 3 轮、每轮最多 12s；成功即走（比固定 sleep 更快，也更准）。
    _now=""
    _si=0
    while [ "$_si" -lt 3 ]; do
        _r=$(_dbus / org.ofono.Manager.SetDataCard objpath:"$_tril")
        _i=0
        while [ "$_i" -lt 10 ]; do
            _now=$(_dbus / org.ofono.Manager.GetDataCard \
                 | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
            [ "$_now" = "$_tril" ] && break
            _i=$((_i + 1))
            [ "$_i" -lt 10 ] && sleep 1
        done
        [ "$_now" = "$_tril" ] && break
        _si=$((_si + 1))
        [ "$_si" -lt 3 ] && sleep 2
    done
    if [ "$_now" = "$_tril" ]; then
        # 2026-09-27: 切卡后按原厂方式把目标卡槽档位设为「自动」(NR 5G/LTE auto)，避免另一槽
        # 残留的「仅4G」(3) 让切过来这张卡继续贴在 4G 上。
        # 走 ofono SetProperty（RIL 自己换算 NV 组合），不再直接写 AT+SPTESTMODE：原厂 RIL 只认
        # 数据卡那一路、并由它负责让另一 modem 让出 NR，自己写 NV 会绕过 RIL 的账本并撞上
        # +CME ERROR: 4（详见 api_set_netmode 上方注释）。
        _conf_set netmode_pref "NR 5G/LTE auto"
        _conf_set netmode_ril "$_tril"
        # 【2026-10-26】原厂式：默认不在切卡时改网络模式。
        # 原厂的网络模式是独立流程（query netmode sim1/sim2 → set sim mode），与切卡解耦，
        # 切完档位保持原样。我们原来在这里强制设「自动」，正是 RIL 报 Operation failed
        # （另一路还占着 NR）的高发点，也是「切卡偶尔报错」的直接来源。
        # 默认开启（设 sim_switch_setmode=0 可关闭：切卡完全不动档位）。
        if [ "$(_conf_get sim_switch_setmode)" != "0" ] && [ "$(_tech_pref "$_islot")" != "NR 5G/LTE auto" ]; then
            # 【2026-10-26】档位设置改**后台**，不再同步等。
            # 本机同刻只允许一路 modem 带 NR，切卡那一瞬间旧那路还没放开，RIL 对
            # 「带 NR」的 SetProperty 必然回 Operation failed；等它放开要好几秒。
            # 同步重试会把切卡按钮卡 10~20s（用户反馈「切卡槽速度很慢」），
            # 而卡本身已经切好了，档位晚几秒生效完全不影响使用。
            # 交给 _netmode_settle（后台 setsid 的「读→比→重设」5 次×5s）跑完即可。
            # 让位刚做完，此时设「自动」通常一次就成。先同步试一次拿到真结果：
            # 成了直接回「已设为自动」，被 RIL 拒绝才转后台，避免接口干等 10~25s。
            _sp=$(_set_tech_pref "NR 5G/LTE auto" "$_islot")
            case "$_sp" in
                *Error*|*error*)
                    _netmode_settle "$_islot" "NR 5G/LTE auto"
                    _sim_switch_end
                    _res 0 "已切换到卡槽 $_slot（网络模式正在后台设为自动，约 10~25 秒完成）"
                    return 0 ;;
            esac
            _netmode_settle "$_islot" "NR 5G/LTE auto"
            _sim_switch_end
            _res 0 "已切换到卡槽 $_slot（网络模式已设为自动）"
            return 0
        fi
        _sim_switch_end
        # 原厂式不碰档位，但要如实告诉用户切过去之后这张卡现在是什么档位，
        # 免得「切完没 5G」时一头雾水（要改档位去「网络模式」页）。
        _cur=$(_tech_pref "$_islot")
        _res 0 "已切换到卡槽 $_slot（网络模式保持 ${_cur:-未知}）"
    elif [ "$(_dbus_prop "$_tril" org.ofono.SimManager Present)" != "true" ]; then
        _sim_switch_end
        _res 1 "卡槽 $_slot 当前无卡，无法切换数据卡"
    else
        _sim_switch_end
        # $_r 里只有一行 dbus 的 method return 头（RIL 是「回 OK 但不执行」），
        # 贴给用户完全看不懂，所以不再原样带出，改成可操作的说法。
        _oslot_n=1; [ "$_slot" = "1" ] && _oslot_n=2
        _res 1 "切换失败：数据卡仍是 ${_now:-未知}（RIL 未接受切换，请稍后重试；若反复失败可先切回卡槽 $_oslot_n 再切）"
    fi
}

api_set_sim_flight() {
    # ★ 2026-12-18 同 netmode：软失效而非硬删，避免重建期(约3s)面板 SIM 信息闪空
    _sim_cache_soft_drop
    _body=$(_read_body)
    _slot=$(_jnum "$_body" slot)
    case "$_slot" in 1|2) ;; *) _err 1001 "slot 必须是 1 或 2"; return 0 ;; esac
    _fly=$(_jbool "$_body" flight)
    _ril=$(_ril_of "$(_ext_slot "$_slot")")
    # 【2026-10-27】空槽直接拒绝，别对无卡的 modem 发 SetOnline（与切卡一致）。
    _present=$(_dbus_prop "$_ril" org.ofono.SimManager Present)
    [ -n "$_present" ] || {
        case "$(/sbin/atcmd 'AT+CPIN?' 2>/dev/null)" in
            *READY*) _present=true ;;
        esac
    }
    case "$_present" in
        true) ;;
        *) _res 1 "卡槽 $_slot 当前无卡，无法设置飞行模式"; return 0 ;;
    esac

    if [ "$_fly" = "true" ]; then _b=false; else _b=true; fi
    _r=$(_dbus "$_ril" org.ofono.Modem.SetOnline boolean:"$_b")
    sleep 3
    _cur=$(_dbus_prop "$_ril" org.ofono.Modem Online)

    if [ "$_fly" = "true" ] && [ "$_cur" = "false" ]; then
        _res 0 "卡槽 $_slot 已开启飞行模式"
    elif [ "$_fly" = "false" ] && [ "$_cur" = "true" ]; then
        _res 0 "卡槽 $_slot 已关闭飞行模式"
    else
        _res 1 "设置未生效（当前 Online=$_cur）：$(printf '%s' "$_r" | tr '\n' ' ')"
    fi
}

api_set_imei() {
    # ★ 2026-12-18 同 netmode：软失效而非硬删，避免重建期(约3s)面板 SIM 信息闪空
    _sim_cache_soft_drop
    _body=$(_read_body)
    _slot=$(_jnum "$_body" slot)
    _imei=$(_jstr "$_body" imei)
    case "$_slot" in 1|2) ;; *) _err 1001 "slot 必须是 1 或 2"; return 0 ;; esac
    printf '%s' "$_imei" | grep -qE '^[0-9]{15}$' || { _err 1002 "IMEI 必须是 15 位数字"; return 0; }

    # 上报码按**内部槽号**取：码 0 -> /ril_0（内部槽1）、码 1 -> /ril_1（内部槽2）。
    # 与厂商惯例、cfg_common_imei0/1 一致（受控写实验 A~D：落哪个槽只看码，
    # 与"从哪个 ril 实例发"无关）。对外槽号与内部槽号一致：卡槽1 -> 码0、卡槽2 -> 码1。
    # Cmd/Resp/Readback 一并透出，前端打进合并 AT 控制台（不再弹 toast）。
    _islot=$(_ext_slot "$_slot")
    _cmd="AT+SPIMEI=$((_islot - 1)),\"$_imei\""
    _r=$(_atx "$_cmd")
    case "$_r" in
        *OK*) _sync_imei_cfg "$_cmd" ;;
    esac
    _now=$(_slot_imei "$_islot")
    if [ "$_now" = "$_imei" ]; then
        _m="卡槽 $_slot 串号已改为 $_imei（重启后完全生效）"
        _okb=true
    else
        _m="写入返回：$(printf '%s' "$_r" | tr '\n' ' ')（当前读回 $_now）"
        _okb=false
    fi
    _ok "{\"ok\":$_okb,\"msg\":\"$(_jesc "$_m")\",\"Cmd\":\"$(_jesc "$_cmd")\",\"Resp\":\"$(_jesc "$_r")\",\"Readback\":\"$(_jesc "$_now")\"}"
}

# 面板档位 -> ofono TechnologyPreference 名（名字表来自 libofono.so）。
# 实测联动：'NR 5G/LTE/GSM/WCDMA auto'->sptestmode 134、'NR 5G only'->128、'NSA only'->131。
# 网络模式一律走 ofono RadioSettings.SetProperty，**不再直接写 AT+SPTESTMODE** ——
# 这就是原厂（破解机）的选网方式，理由见 api_set_netmode 上方注释。
_pref_of_mode() {
    case "$1" in
        900) echo "NSA only" ;;
        128) echo "NR 5G only" ;;
        131) echo "NR 5G/LTE auto" ;;
        134) echo "NR 5G/LTE/GSM/WCDMA auto" ;;
        3)   echo "LTE only" ;;
    esac
}

# AT+SPTESTMODE 直写选网（2026-10-25 新增，stub rild 专用路径）。
# 为什么需要它：sprdrild 换成 stub 后 ofono 没有 RadioSettings 接口，下面那套 dbus
# 选网链整个是死的（GetDataCard 报 SimNotReady、SetProperty UnknownMethod），
# 而 AT 通道健在（/sbin/atcmd 直连 /dev/stty_lte1）。厂商码表见 _netmode_name。
# 字段序按 atcmd 视角：AT+SPTESTMODE=<槽1>,<槽2>（字段1=卡槽1、字段2=卡槽2，见 _netmode_pair）。
# CP 硬限制：两槽不能同时带 NR（128/131/134/135/137/900 均带 NR），实测 131,131 → +CME ERROR: 4。
# 故目标带 NR 时另一槽必须让成 3（仅4G）；目标就是 3 时另一槽维持原值。
# ⚠️ 真 rild 活着时禁止走这条路（会绕开 RIL 账本、撞 +CME ERROR: 4，见 api_set_netmode 注释），
# 所以调用方必须先探测 dbus 链确实死了才进来。
# $1=面板槽号(1/2)  $2=mode 码  $3=ofono 偏好名（仅用于 conf 记录）
_api_netmode_at() {
    _aslot=$1; _amode=$2; _aname=$3
    set -- $(_netmode_pair)
    _c1=${1:-131}; _c2=${2:-3}
    # ★ 2026-12-15 修「SA→SA 仍复位导致20s断网」：
    #   _netmode_pair 优先用 ofono tech_pref（槽1报 LTE only=3），但 SA 让位值在
    #   AT 档位是 1（1,128）。两个口径不同 → _n1=1 vs _c1=3 永远不等 → 每次点
    #   「仅5G」都执行完整 CFUN 复位、断网20s。
    #   写入目标是 AT 档位，早退比较也必须用 AT 原始回读（保留让位值1），同口径。
    _atpair=$(/sbin/atcmd 'AT+SPTESTMODE?' 2>/dev/null | sed -n 's/^+SPTESTMODE: *//p' | tr -d '
')
    _a1=$(printf '%s' "$_atpair" | cut -d, -f1 | tr -dc '0-9')
    _a2=$(printf '%s' "$_atpair" | cut -d, -f2 | tr -dc '0-9')
    # ★ 2026-12-24 对齐稳定机「空闲槽恒 0 不搜网」+ net.sh netmode_zero_heal：
    #   0 只可能是**非数据槽**的合法「不启用搜网」态；数据卡槽读回 0 才是非法(搜不到网)。
    #   原来任一槽 0 一律判非法兜底 131/3，会在纯4G覆盖下把空闲槽拉成 131 带 NR 搜网、
    #   与数据槽争抢射频打断 PDP 用户面（实测双向对照 100% 复现）。
    #   故按数据卡槽区分：非数据槽 0 放行，数据槽 0 才兜底默认。
    _dslot_at=$(_act_slot)
    case "$_a1" in 0|1|3|128|131|134|900) ;; *) _a1='' ;; esac
    case "$_a2" in 0|1|3|128|131|134|900) ;; *) _a2='' ;; esac
    if [ -n "$_a1" ] && [ -n "$_a2" ]; then _c1=$_a1; _c2=$_a2; fi
    case "$_dslot_at" in
        1) case "$_c1" in ''|0) _c1=131 ;; esac; case "$_c2" in '') _c2=3 ;; esac ;;
        *) case "$_c2" in ''|0) _c2=3 ;; esac; case "$_c1" in '') _c1=1 ;; esac ;;
    esac
    # 注意：不再把让位值 1 兜底成 3 —— 1 是 SA 的合法让位值
    if [ "$_aslot" = "1" ]; then
        _n1=$_amode
        case "$_amode" in
            3)   _n2=$_c2 ;;
            # ★ 2026-12-18：卡1要拿 NR 时，对面让位值用 1(无偏好)而不是 3(仅4G)。
            #   实测 131,3 时卡1只注册 LTE；131,1 + 目标槽单独 CFUN 后卡1拿到 SA NR
            #   (n41 504990/287)，且不碰数据卡、不会卡一卡二跳。
            128|131|134|900) _n2=1 ;;
            *)   _n2=3 ;;
        esac
    else
        _n2=$_amode
        case "$_amode" in
            3)   _n1=$_c1 ;;
            128) _n1=1 ;;   # ★ 仅5G SA：另一槽让位1
            *)   _n1=3 ;;
        esac
    fi
    # 目标对 == 当前对 → 无需改动（与 dbus 路径的「已是」早退同口径）
    if [ "$_n1" = "$_c1" ] && [ "$_n2" = "$_c2" ]; then
        _conf_set netmode_pref "$_aname"
        _conf_set netmode_ril "$(_ril_of "$_aslot")"
        _ok "{\"ok\":true,\"msg\":\"$(_jesc "卡槽 $_aslot 已是 $(_netmode_name "$_amode")，无需改动")\",\"Mode\":$_amode,\"Slot\":$_aslot,\"Reselect\":false}"
        return 0
    fi
    _w=$(_atx "AT+SPTESTMODE=$_n1,$_n2")
    case "$_w" in
        *OK*) ;;
        *) _err 1003 "AT 写入失败：$(printf '%s' "$_w" | tr '\n' ' ')" ; return 0 ;;
    esac
    # 记住用户选择（与 dbus 路径同口径：modem NV 不跨重启保留档位，落 conf 供回放/回显）
    _conf_set netmode_pref "$_aname"
    _conf_set netmode_ril "$(_ril_of "$_aslot")"
    # ★ 2026-12-18「卡1拿5G」优化：
    #   取消旧的「两槽都 CFUN + 借数据卡」序列（会 SIM 重枚举、卡一卡二跳），
    #   也**不能**整槽 Powered=false（实测 ofono 后续无法恢复、连 AT/数据卡一起丢）。
    #   改为：目标槽档位含 NR 时，只对目标槽做一次 CFUN=0/1（显式 ATCMD_NODE，不换槽、
    #   不借卡、不碰对面槽），让 RIL 重新分配 NR；随后轻量回读补写。
    #   实测卡1 131,1 + 目标槽 CFUN 可拿到 n41 SA NR，radio-off 只发生在目标槽。
    _nmpair="$_n1,$_n2"
    _tril=$(_ril_of "$_aslot")
    _need_nr=0
    case "$_amode" in 128|131|134|900) _need_nr=1 ;; esac
    # ★★★ 2026-12-20 二次优化：目标槽已是数据卡时不做 CFUN（仅写档位 9s 就自然拿 NR，
    #   数据卡全程稳定）；CFUN 会让 RIL 把数据卡短暂翻到另一槽，面板能感知"卡跳了一下"。
    #   只有目标槽不是数据卡（卡1抢NR）才需要 CFUN 触发 RIL 重新分配 NR。
    _pre_dc_probe=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
                    | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
    if [ "$_pre_dc_probe" = "$_tril" ]; then
        _need_nr=0
    fi
    # ★★ 2026-12-20 修「切网络模式后卡自动跳」：CFUN 复位会让 RIL 把数据卡改判到另一槽。
    #   记下切档前的数据卡，后台 CFUN 完成后回读，偏离就纠正回来（切档不改数据卡归属）。
    _pre_dc=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
              | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
    case "$_pre_dc" in /ril_0|/ril_1) ;; *) _pre_dc="" ;; esac
    # 切档前抓当前已注册 PLMN（auto/LTE 态），供仅5G复位后强制注册 NR
    _plmn128=$(_get_reg_plmn "$_tril")
    echo "$(date '+%F %T') PLMN_CAPTURE ril=$_tril val=[$_plmn128]" >> /home/root/fyapp/log/api_write.log 2>/dev/null
    if [ -n "$_plmn128" ]; then
        _gp_imsi=$(dbus-send --system --print-reply --dest=org.ofono "$_tril" org.ofono.SimManager.GetProperties 2>/dev/null \
                   | sed -n '/string "SubscriberIdentity"/{n;s/.*string "\(.*\)".*/\1/p;}')
        case "$_gp_imsi" in ''|*[!0-9]*) _plmn_key=plmn_nr ;; *) _plmn_key="plmn_$_gp_imsi" ;; esac
        _conf_set "$_plmn_key" "$_plmn128"
    fi
    setsid sh -c "
        if [ '$_need_nr' = '1' ]; then
            sleep 2
            ATCMD_NODE=$_tril /sbin/atcmd 'AT+CFUN=0' >/dev/null 2>&1
            sleep 1
            ATCMD_NODE=$_tril /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
            sleep 2
            # ★★ 2026-12-20 数据卡回读纠正：CFUN 后 RIL 可能把数据卡改判到另一槽。
            #   偏离切档前的值就纠正回来（最多 3 轮，每轮回读确认）。
            if [ -n '$_pre_dc' ]; then
                _cd=0
                while [ \$_cd -lt 3 ]; do
                    _dcn=\$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
                        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
                    [ "\$_dcn" = '$_pre_dc' ] && break
                    dbus-send --system --print-reply --reply-timeout=8000 --dest=org.ofono / \
                        org.ofono.Manager.SetDataCard objpath:$_pre_dc >/dev/null 2>&1
                    _di=0
                    while [ \$_di -lt 8 ]; do
                        sleep 1
                        _dcn=\$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
                            | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
                        [ "\$_dcn" = '$_pre_dc' ] && break
                        _di=\$((_di + 1))
                    done
                    _cd=\$((_cd + 1))
                done
            fi
        fi
        _i=0
        while [ \$_i -lt 4 ]; do
            sleep 2
            _v=\$(/sbin/atcmd 'AT+SPTESTMODE?' 2>/dev/null | sed -n 's/^+SPTESTMODE: *//p' | tr -d '\r')
            _f=\$(printf '%s' \"\$_v\" | cut -d, -f1,2 | tr -d ' ')
            [ \"\$_f\" = '$_nmpair' ] && break
            /sbin/atcmd 'AT+SPTESTMODE=$_nmpair' >/dev/null 2>&1
            _i=\$((_i + 1))
        done
        if [ '$_amode' = '128' ] && [ -n '$_plmn128' ]; then
            # 等注册起来后再强制原 PLMN 的 NR，避免 RIL 跳到 n78 电信/联通
            _j=0
            while [ \$_j -lt 10 ]; do
                _cst=\$(/sbin/atcmd 'AT+CEREG?' 2>/dev/null | sed -n 's/^+CEREG: *//p' | cut -d, -f2 | tr -dc '0-9')
                case \"\$_cst\" in 1|5) break ;; esac
                sleep 3
                _j=\$((_j + 1))
            done
            dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono '$_tril' \
                org.ofono.NetworkRegistration.RegisterManually string:'$_plmn128' variant:string:NR >/dev/null 2>&1
        fi
    " >/dev/null 2>&1 &
    # 把写入的档位一起返回，前端拿到就能立刻把选中的按钮画上，不必等回读
    _nm="卡槽 $_aslot 已设为 $(_netmode_name "$_amode")（正在重新选网，通常几秒内恢复上网）"
    _ok "{\"ok\":true,\"msg\":\"$(_jesc "$_nm")\",\"Mode\":$_amode,\"Slot\":$_aslot,\"Reselect\":true}"
}

api_set_netmode() {
    # ★ 2026-12-18 用软化失效替代硬删：切档会触发 CFUN 复位/重新搜网（约 3s），
    #   这段窗口里读卡会失败。硬删缓存会让面板 SIM 信息整块消失；
    #   软化后前端仍读到上一拍的完整数据，搜网完成即被新值覆盖。
    _sim_cache_soft_drop
    _body=$(_read_body)
    # 2026-12-17 写操作溯源：只记真实的切卡/改档请求，便于区分面板点击与设备自发行为
    echo "$(date '+%F %T') SET_NETMODE body=$_body remote=$REMOTE_ADDR" >> /home/root/fyapp/log/api_write.log 2>/dev/null
    _slot=$(_jnum "$_body" slot)
    _mode=$(_jnum "$_body" mode)
    case "$_slot" in 1|2) ;; *) _err 1001 "slot 必须是 1 或 2"; return 0 ;; esac
    [ -n "$_mode" ] || { _err 1001 "缺少 mode"; return 0; }
    [ "$_mode" = "0" ] && { _err 1002 "mode=0 非法（本机会 error）"; return 0; }

    _name=$(_pref_of_mode "$_mode")
    [ -n "$_name" ] || { _err 1005 "未知档位 $_mode"; return 0; }
    _islot=$(_ext_slot "$_slot")

    # 【2026-10-25】档位只能落在「当前在用卡」上。本机同刻只有一路 modem 能带 NR：
    # 空槽设档既改不动在用卡的档位，又会把 netmode_ril 记成空槽 —— 下次开机 v510 回放
    # 就按空槽落档、把在用卡让位成仅4G。这正是用户报障「改了不保存、自己变回去」的根因。
    # 所以不管用户点哪一槽，一律纠正到当前在用槽再落档（前端提示沿用纠正后的槽号）。
    _actv=$(_active_slot)
    if [ "${_actv:-0}" != "0" ] && [ "$_islot" != "$_actv" ]; then
        _islot=$_actv
        _slot=$_actv
    fi

    _ril=$(_ril_of "$_islot")

    # 【2026-10-25】stub rild 下 ofono 没有 RadioSettings 接口（/ril_0 上 GetProperties
    # 直接 UnknownMethod），下面整套 dbus 选网链是死的：GetDataCard 报 SimNotReady、
    # SetDataCard/SetProperty 全败，界面表现 = 轮询 15s+sleep 5s 后报错
    # （用户 2026-10-25 报障「设备网络模式切换有问题」）。探测到接口不在 →
    # 改走 AT+SPTESTMODE 直写（_api_netmode_at）。
    # 探测必须认死回包：真 rild 活着时 GetProperties 会列出 TechnologyPreference，
    # 那时仍走原厂 ofono 流程（AT 直写会绕开 RIL 账本，见下方大段注释）。
    case "$(_dbus "$_ril" org.ofono.RadioSettings.GetProperties 2>/dev/null)" in
        *TechnologyPreference*) ;;
        *) _api_netmode_at "$_slot" "$_mode" "$_name"; return 0 ;;
    esac
    # ★ 2026-12-12: 仅5G SA(128) 特例 —— dbus 路径的「让对面降 LTE only(3)」会让
    #   SA 注册停在 stat=8（实测收不到网），而参考版纯 AT 的 128,1 能正常注册。
    #   所以 128 一律走 AT 路径写 128,1，跳过 dbus 的复杂让位。
    if [ "$_mode" = "128" ]; then
        _api_netmode_at "$_slot" "$_mode" "$_name"; return 0
    fi

    # ---- 照搬原厂（破解机）的选网方式，见 /usr/bin/v510_startup_shell.sh ----
    # 破解机之所以「能随便切网络模式」，是因为它选网只走这一条路、只碰一张卡：
    #   1) 起点是 Manager.GetDataCard，拿到**当前数据卡**（一次只有一张在跑数据）；
    #   2) 对它读 RadioSettings.GetProperties，档位已等于目标就 break（原厂 while 第一件事）；
    #   3) 不等就 SetProperty TechnologyPreference=<name>，最多 retry 5 次、每次 sleep 5；
    #   4) **全程从不写 AT+SPTESTMODE** —— 两个 modem 的 NV 组合交给 RIL 自己去拼。
    # 所以它永远拼不出「两个 modem 同时带 NR」，也就不会撞上本机硬限制
    # （AT+SPTESTMODE=131,131 / 131,128 一律 +CME ERROR: 4），更不会把 modem 搞进降级态。
    # 我上一版直接写 AT+SPTESTMODE=<目标>,<另一槽=3>，正是踩了这条限制、且绕过 RIL 的账本，
    # 才出现「另一个槽占着 NR 时 SetProperty 报 Operation failed」→ 切换失败/降级。
    #
    # 原厂 RIL 只接受「数据卡」这一路的偏好改动（libsprd-ril.so strings:
    # 'SetLTEPreferredNetType: not data card'），对非数据卡 SetProperty 会被静默忽略，
    # 所以先把目标槽设为数据卡，再走上面那套「读→比→设→重试」。
    _dc=$(_dbus / org.ofono.Manager.GetDataCard \
         | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
    # 本平台同刻只允许一路 modem 带 NR，而 RIL 无法在一条 SetProperty 里同时完成
    # 「从另一路收回 NR + 给这一路分配 NR」——实测切到卡槽1 后设 131/128/900 一律
    # Operation failed，就是因为卡槽2 那一路还占着 NR。
    # 所以先让当前数据卡那一路降到「仅4G」把 NR 让出来（这步必须趁它**还是**数据卡时做，
    # RIL 只认数据卡那一路），再切数据卡、再设目标档位。实测这样必成功
    # （SPTESTMODE 3,131 → 131,3）。目标档位本身就是「仅4G」时无需让位。
    _oslot=1; [ "$_islot" = "1" ] && _oslot=2
    # 【2026-10-26】让位判据重做：原来只在「数据卡正好在对面」时才让位，
    # 于是「对面占着 NR、而数据卡已经是目标槽」时无从下手 —— 直接设带 NR 的档位
    # 必然 Operation failed（切到卡槽1 后想改「自动」失败就是这个）。
    # 判据改成看**对面的实际档位**：只要对面还占着 NR，就得先把它降下去。
    # 而 RIL 只接受数据卡那一路的 SetProperty，所以要把数据卡「借」到对面再降。
    _nm_dc() {
        _dbus / org.ofono.Manager.GetDataCard \
            | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p'
    }
    # 【2026-10-27】让位前先确认「对面槽真能持 NR」：空槽（无 SIM / 无 RadioSettings
    # 接口，_tech_pref 返回空）根本带不了 NR，无需、也不该去降它。否则会对着一个
    # 没有 RadioSettings 的槽反复 SetProperty（20s 超时 ×5）+ 读回（4s ×5），
    # 单次切档被卡 20~60s（用户报「切换网络模式很卡、等 1 分钟」的根因）。
    if [ "$_name" != "LTE only" ]; then
        case "$(_tech_pref "$_oslot")" in
            ''|"LTE only") ;;   # 空槽或已仅4G → 跳过让位
            *)
            _oril=$(_ril_of "$_oslot")
            if [ "$_dc" != "$_oril" ]; then
                # ① 数据卡借到对面（只有对面是数据卡时 RIL 才肯收它的降档请求）
                _dbus / org.ofono.Manager.SetDataCard objpath:"$_oril" >/dev/null 2>&1
                _i=0
                while [ "$_i" -lt 10 ]; do
                    _dc=$(_nm_dc)
                    [ "$_dc" = "$_oril" ] && break
                    _i=$((_i + 1)); [ "$_i" -lt 10 ] && sleep 1
                done
            fi
            # ② 让对面降为仅4G，把 NR 交出来
            _set_tech_pref "LTE only" "$_oslot" >/dev/null 2>&1
            _wi=0
            while [ "$_wi" -lt 5 ]; do
                [ "$(_tech_pref "$_oslot")" = "LTE only" ] && break
                sleep 2
                _set_tech_pref "LTE only" "$_oslot" >/dev/null 2>&1
                _wi=$((_wi + 1))
            done
            # ③ 数据卡切回目标槽（本次真正要改的就是它）
            if [ "$_oril" != "$_ril" ]; then
                _dbus / org.ofono.Manager.SetDataCard objpath:"$_ril" >/dev/null 2>&1
                _i=0
                while [ "$_i" -lt 10 ]; do
                    _dc=$(_nm_dc)
                    [ "$_dc" = "$_ril" ] && break
                    _i=$((_i + 1)); [ "$_i" -lt 10 ] && sleep 1
                done
                sleep 2
            fi
            ;;
        esac
    fi
    if [ "$_dc" != "$_ril" ]; then
        _dbus / org.ofono.Manager.SetDataCard objpath:"$_ril" >/dev/null 2>&1
        # 数据卡迁移不是瞬间生效：实测紧跟着 SetProperty 会 Operation failed。
        # 轮询 GetDataCard 直到真的报成目标 ril（最多 15s），再给 modem 5s 稳住。
        _i=0
        while [ "$_i" -lt 15 ]; do
            sleep 1
            _dc=$(_dbus / org.ofono.Manager.GetDataCard \
                 | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | sed -n '1p')
            [ "$_dc" = "$_ril" ] && break
            _i=$((_i + 1))
        done
        sleep 5
    fi

    # 读当前偏好：已经等于目标就跳过（原厂 break 条件）
    if [ "$(_tech_pref "$_islot")" = "$_name" ]; then
        _conf_set netmode_pref "$_name"
        _conf_set netmode_ril "$_ril"
        _ok "{\"ok\":true,\"msg\":\"$(_jesc "卡槽 $_slot 已是 $(_netmode_name "$_mode")，无需改动")\",\"Mode\":$_mode,\"Slot\":$_slot,\"Reselect\":false}"
        return 0
    fi

    # 设偏好：返回值不吞，RIL 拒绝时如实报错（原厂是循环重试，这里先同步试一次拿到真回包）
    _sp=$(_set_tech_pref "$_name" "$_islot")
    case "$_sp" in
        *Error*|*error*)
            _err 1003 "设置失败：$(printf '%s' "$_sp" | tr '\n' ' ')" ; return 0 ;;
    esac

    # 记住用户选择：modem NV 不跨重启保留档位（2026-09-26 实测：停掉开机强制写后重启，
    # 档位回落到 ofono 默认 134，不是用户设的档），故把偏好名与目标 ril 节点落进 fyapp.conf，
    # 由开机脚本 v510_startup_shell.sh 回放（见该脚本 netmode_pref）。
    _conf_set netmode_pref "$_name"
    _conf_set netmode_ril "$_ril"
    # ★ 2026-12-18 卡1抢 NR：dbus 路径原本不写 AT 档位，卡1长期停在 131,3/LTE。
    #   实测「显式写 131,1 + 只复位目标槽」能让卡1拿到 n41 SA NR，且不碰数据卡、
    #   不对对面槽做 CFUN、不借卡，避免卡一卡二跳。仅卡1 + 带 NR 的档位执行。
    # ★★★ 2026-12-20 禁用「卡1抢NR」后台（写131,1+CFUN会把数据卡从卡1推到卡2）。
    #   让位逻辑写的 131,3 下卡1是自动档、能正常拿 NR，这段多余且是跳卡根源。
    _do_nr_grab=0
    # 原厂那套「读→比→重设，5 次 × 5s」的落定循环丢后台，接口不阻塞 25s（见 _netmode_settle）。
    # 卡1抢 NR 已由上面的显式 AT+CFUN 序列接管，跳过 settle 避免并发打架。
    [ "$_do_nr_grab" = "1" ] || _netmode_settle "$_islot" "$_name"
    # 把写入的档位一起返回，前端拿到就能立刻把选中的按钮画上，不必等回读
    _nm="卡槽 $_slot 已设为 $(_netmode_name "$_mode")（正在重新选网，通常几秒内恢复上网）"
    _ok "{\"ok\":true,\"msg\":\"$(_jesc "$_nm")\",\"Mode\":$_mode,\"Slot\":$_slot,\"Reselect\":true}"
}

# ---------------- 锁小区 / 邻区扫描 ----------------

# 小区测量缓存：首页与锁定页都要用，共用一份，避免重复打 AT 通道。
# TTL 5s：首页「网络信息」卡的信号值也走这里，压到 20s 的话面板上数值十几秒不动。
# 文件名带 per-slot 后缀：两槽测量互相独立（实测同一时刻 /ril_0 CSQ=29、/ril_1 CSQ=37），
# 共用一份的话切卡后首页会短暂显示上一张卡的小区/服务小区。
CELL_CACHE_PREFIX=/tmp/.devcg_cells
CELL_STAMP_PREFIX=/tmp/.devcg_cells_ts
CELL_TTL=5
# ★2026-12-17 邻区 10 秒滑动窗口缓存：modem 14,2(LTE 邻区 EX) 异步测量，
#   单次扫描只吐 0~4 个小区、每轮都在变；原逻辑每次重扫直接覆盖结果，
#   面板上邻区时有时无、2s 一刷就闪。改为按小区维护「最后见到时间」，
#   10 秒内见过的所有小区取并集显示（本次新扫到的排前、指标取最新；
#   本次没扫到但 10s 内见过的保留、清掉 Serving 标记），超过 10s 未见才过期。
#   文件格式每行: 时间戳<TAB>网络<TAB>ARFCN<TAB>PCI<TAB>JSON
CELL_WIN_PREFIX=/tmp/.devcg_nbwin
CELL_WIN=10
# 带 &fresh=1 时跳过缓存强制重扫（只给「立即刷新」按钮和进页面首次扫描用）。
# 冷扫描实测 0.25~0.3s、fork 300+ 次（整个 dev.cgi 里最贵的一条路径），
# 所以周期刷新必须走缓存版，让重扫频率由 CELL_TTL 兜住。
CELL_FRESH=0

# 邻区 10s 滑动窗口合并：输入本轮 NR/4G JSON 数组（可为 []），输出 10s 内
# 见过的全部小区并集 JSON（NR/4G 顺序保持），同时原子更新窗口文件。
# 本次扫到的小区按扫描顺序排前面（保证 _cells_json 首项仍是当前服务小区），
# 仅在窗口内但本次未扫到的排后面并把 Serving 置 false（避免多个 * / 锁状态误判）。
_cells_win_merge() {
    _wslot=$1; _wnow=$2; _wnr=$3; _wlte=$4
    _win="${CELL_WIN_PREFIX}_${_wslot}"
    _wout="${_win}.tmp.$$"
    [ -f "$_win" ] || : > "$_win" 2>/dev/null
    W_NR="$_wnr" W_LTE="$_wlte" W_NOW="$_wnow" W_IN="$_win" W_OUT="$_wout" W_TTL="$CELL_WIN" awk '
    function fld(o, k,   r) {
        if (match(o, "\"" k "\":\"[^\"]*\"")) {
            r = substr(o, RSTART, RLENGTH)
            sub(/^[^:]*:"/, "", r); sub(/"$/, "", r)
            return r
        }
        if (match(o, "\"" k "\":[^,}]*")) {
            r = substr(o, RSTART, RLENGTH)
            sub(/^[^:]*:/, "", r)
            return r
        }
        return ""
    }
    function addarr(arr,   rest, o, key, an) {
        if (arr == "" || arr == "[]") return
        rest = arr
        while (match(rest, /\{[^{}]*\}/)) {
            o = substr(rest, RSTART, RLENGTH)
            rest = substr(rest, RSTART + RLENGTH)
            an = fld(o, "Arfcn")
            if (an == "") continue
            # 同一小区标识: 网络+ARFCN+PCI（跨频段/同 PCI 不同 ARFCN 不会误合并）
            key = fld(o, "Network") "\t" an "\t" fld(o, "Pci")
            if (!(key in js)) order[++norder] = key
            js[key] = o
            ts[key] = now
            if (!(key in fresh)) { fresh[key] = 1; forder[++nfresh] = key }
        }
    }
    BEGIN {
        now = ENVIRON["W_NOW"] + 0
        w = ENVIRON["W_TTL"] + 0
        win = ENVIRON["W_IN"]
        wout = ENVIRON["W_OUT"]
        while ((getline line < win) > 0) {
            if (line == "") continue
            m = split(line, a, "\t")
            if (m < 5) continue
            if (now - (a[1] + 0) > w) continue
            key = a[2] "\t" a[3] "\t" a[4]
            if (key in js) continue
            ts[key] = a[1] + 0
            js[key] = a[5]
            order[++norder] = key
        }
        close(win)
        addarr(ENVIRON["W_NR"])
        addarr(ENVIRON["W_LTE"])
        out = ""; n = 0; wout_s = ""
        # ★2026-12-20：先输出 Serving:true 的项——api_get_network 取合并数组首项
        #   当服务小区，必须保证真服务小区排第一，否则面板把弱邻区当服务小区显示。
        for (pass = 1; pass <= 2; pass++) {
          for (i = 1; i <= nfresh; i++) {
            key = forder[i]
            if (!(key in js)) continue
            is_sv = (js[key] ~ /"Serving":true/)
            if ((pass == 1 && !is_sv) || (pass == 2 && is_sv)) continue
            if (n > 0) out = out ","
            out = out js[key]; n++
            kp_n = split(key, kp, "\t")
            wout_s = wout_s sprintf("%s\t%s\t%s\t%s\t%s\n", ts[key], kp[1], kp[2], kp[3], js[key])
          }
        }
        for (i = 1; i <= norder; i++) {
            key = order[i]
            if (key in fresh) continue
            if (now - ts[key] > w) continue
            j = js[key]
            sub(/"Serving":true/, "\"Serving\":false", j)
            js[key] = j
            if (n > 0) out = out ","
            out = out j; n++
            kp_n = split(key, kp, "\t")
            wout_s = wout_s sprintf("%s\t%s\t%s\t%s\t%s\n", ts[key], kp[1], kp[2], kp[3], j)
        }
        printf "[%s]", out
        printf "%s", wout_s > wout
        close(wout)
    }' </dev/null
    [ -f "$_wout" ] && mv -f "$_wout" "$_win" 2>/dev/null
    return 0
}

# 输出小区数组 JSON，NR 在前、4G 在后（api_network 用首项判「NR 是否在线」）。
# 数值都是 0.01 倍：-11168 -> -111.68 dBm
_cells_jsonv() {
    # ★ 2026-12-23 v3b：结果放 _CJ；去掉 cat 子壳与 _active_slot 子壳，包装 _cells_json 保留。
    if [ -n "${1:-}" ]; then _slot=$1; else _active_slotv; _slot=$_ACT_SLOT; fi
    _cc=${CELL_CACHE_PREFIX}_${_slot}.json
    _csf=${CELL_STAMP_PREFIX}_${_slot}
    _epoch_nowv; _now=$_EPOCH
    _ts=""
    read -r _ts 2>/dev/null < "$_csf" || :
    _ts=${_ts%$'\r'}
    case "$_ts" in ''|*[!0-9]*) _ts="" ;; esac
    if [ "$CELL_FRESH" = 0 ] && [ -f "$_cc" ] && [ -n "$_ts" ]; then
        if [ $((_now - _ts)) -lt "$CELL_TTL" ]; then
            _CJ=""
            IFS= read -r _CJ 2>/dev/null < "$_cc" || :
            return 0
        fi
    fi
    _nr=$(_nr_cells_json "$_slot" "${2:-0}")
    case "$_nr" in
        ''|'[]') _lte=$(_lte_cells_json "$_slot" 1) ;;
        *)       _lte=$(_lte_cells_json "$_slot" 0) ;;
    esac
    _epoch_nowv; _now=$_EPOCH
    _o=$(_cells_win_merge "$_slot" "$_now" "$_nr" "$_lte")
    if [ "$_o" = "[]" ]; then
        if [ -f "$_cc" ]; then
            _CJ=""
            IFS= read -r _CJ 2>/dev/null < "$_cc" || :
        else
            _CJ='[]'
        fi
        return 0
    fi
    printf '%s' "$_o" > "$_cc"
    printf '%s' "$_now" > "$_csf"
    _CJ=$_o
}
_cells_json() { _cells_jsonv "$@"; printf '%s' "$_CJ"; }

# 5G 小区：AT+SPENGMD=0,14,2 的回显是 11 组「按小区排列」的数组，实测语义：
#   组1=Band  组2=ARFCN  组3=PCI  组4=RSRP  组5=RSRQ  组6=SINR
#   （组7~11 含义未确认，不采用）
# 组与组之间也是 '-' 分隔，而组4~6 的值本身带负号，直接按 '-' 切会把负号切掉。
# 判据：紧跟在数字后面的 '-' 是组分隔符，前面是逗号（或行首）的 '-' 是负号。
# 第一项是服务小区（实测排在最前且 RSRP 最强，与原厂面板把首行标 5G* 的做法一致）。
#
# 整条解析放在一个 awk 里：原来是「sed 切组 + 每字段 cut|tr + 每数值 awk」，
# 每个小区 20 多次 fork，一次冷扫描光 5G 这块就 50 多次；合并后固定 2 次。
_nr_cells_json() {
    # ★2026-12-17 修「邻区总显示1个」：实测 modem 14,2 邻区测量是异步的，
    #   同位置连续读数在 0~4 个小区间跳。原厂面板每次 API 连发 4 轮 14,1/14,2
    #   取丰富那次所以稳定显示多个；我们原来第一次读到0就用 14,1 单小区兜底
    #   并写缓存 → 面板长期只显示1个。改为：连采4次取小区数最多的。
    _slot_x="${1:-$(_active_slot)}"
    _fast="${2:-0}"
    _maxtry=4
    # ★★ 2026-12-22 15:40 修「NSA 下 5G 频段不显示」：
    #   fast(首页/network 接口) 原来 _maxtry=1，只采 1 次 14,2。而 modem 的
    #   NR 邻区测量是**异步**的，同一位置连续读数在 0~4 个小区间跳。
    #   实测（NSA 已建立、CSCON access=8、NrRsrp=-80）：fast 模式采到全 0
    #   → _nr=[] → Network 数组空、ServingCell 只有 4G 锚点 → 面板看不到 5G 频段，
    #   而同一时刻直接发 AT+SPENGMD=0,14,2 能拿到 41/504990/302。
    #   修法：fast 也允许退一步重试（空时再采一次），仍远小于完整模式的 4 次。
    [ "$_fast" = 1 ] && _maxtry=2
    _r=""
    _best=0
    for _try in 1 2 3 4; do
        _rt=$(_at_slot "$_slot_x" 'AT+SPENGMD=0,14,2')
        _nb=$(printf '%s' "$_rt" | grep -oE '[0-9]{6,}' | wc -l)
        if [ "$_nb" -gt "$_best" ] 2>/dev/null; then _best=$_nb; _r="$_rt"; fi
        [ "$_best" -ge 3 ] && break
        [ "$_try" -ge "$_maxtry" ] && break
    done
    _hasbig=$_best
    # ★★ 2026-12-20 修「服务小区在邻小区里乱跳」：
    #   原逻辑把 14,2 邻区列表**首项**当服务小区。但实测同位置 14,1(真正服务小区)
    #   与 14,2 首项的 PCI 不同（例：14,1 PCI=553 而 14,2 首项 PCI=131）——
    #   多小区环境下 modem 的邻区返回顺序不保证服务小区在首位，
    #   于是面板把某个弱邻区(如 -140dB 的 n1)标成服务小区，看起来就是"网络乱跳"。
    #   ★ 修法：用「RSRP 最强的邻区」当服务小区，不额外发 AT。
    #   实测额外发 14,1 会让 atgate 全局 AT 槽堆积(35 个进程卡死→SIM 枚举失败→断网)，
    #   而真服务小区信号通常最强，用 RSRP 判据零成本且更稳。
    if [ "$_hasbig" -eq 0 ] 2>/dev/null; then
        # 4次全0（多为锁小区/无覆盖）才用 14,1 服务详情兜底出1个服务小区
        _r=$(_at_slot "$_slot_x" 'AT+SPENGMD=0,14,2')
        _r1=$(_at_slot "${1:-$(_active_slot)}" 'AT+SPENGMD=0,14,1')
        _fb=$(printf '%s' "$_r1" | awk '
            function digits(s){gsub(/[^0-9]/,"",s);return s}
            function signed(s){gsub(/[^0-9-]/,"",s);return s}
            function fmt(s){return (s==""?"null":sprintf("%.2f",s/100))}
            /-/ && !seen {
                seen=1; p=$0; gsub(/\r/,"",p); gsub(/ /,"",p)
                # 取首个 "Band-ARFCN-PCI" 段（逗号前）
                split(p, seg, ",")
                split(seg[1], F, "-")
                vb=digits(F[1]); va=digits(F[2]); vp=digits(F[3])
                if (va+0>0) {
                    # RSRP/RSRQ 在后续段里：找第一个以 "--" 开头含负数的段
                    vr=""; vq=""
                    for(i=2;i<=8 && i<=length(seg);i++){
                        t=seg[i]; gsub(/^[0-9]+-/,"",t)
                        if (t ~ /^-[0-9]+/) { if(vr==""){vr=signed(t)} else if(vq==""){vq=signed(t)} }
                    }
                    net=(va+0>=100000)?"5G":"4G"
                    printf "[{\"Network\":\"%s\",\"Band\":\"%s\",\"Arfcn\":\"%s\",\"Pci\":\"%s\",\"Rsrp\":%s,\"Rsrq\":%s,\"Sinr\":null,\"Serving\":true}]", net, vb, va, vp, fmt(vr), fmt(vq)
                }
            }
            END{if(!seen)printf "[]"}')
        [ -n "$_fb" ] && { printf '%s' "$_fb"; return 0; }
    fi
    printf '%s' "$_r" | awk '
    function digits(s) { gsub(/[^0-9]/, "", s); return s }
    function signed(s) { gsub(/[^0-9-]/, "", s); return s }
    function fmt(s) { return (s == "" ? "null" : sprintf("%.2f", s / 100)) }
    sv_arfcn = ""; sv_pci = ""
    # ★2026-12-17 跨频段兜底：回显Band为空/0时用NR-ARFCN反推(3GPP TS38.104)
    #   N1:422000-434000 N3:361000-376000 N8:185000-192000 N28:151600-160600
    #   N41:499200-537999 N77/N78:620000-680000 N79:693334-733333
    function nrband(a,   n) {
        n = a + 0
        if (n >= 151600 && n <= 160600) return "28"
        if (n >= 185000 && n <= 192000) return "8"
        if (n >= 361000 && n <= 376000) return "3"
        if (n >= 422000 && n <= 434000) return "1"
        if (n >= 499200 && n <= 537999) return "41"
        if (n >= 620000 && n <= 680000) return "78"
        if (n >= 693334 && n <= 733333) return "79"
        return ""
    }
    /-/ && !seen {
        seen = 1
        p = $0
        gsub(/\r/, "", p); gsub(/ /, "", p)
        # 等价于 sed "s/\([0-9]\)-/\1\n/g"：数字后的 '-' 是分隔符（丢掉），其余 '-' 是负号
        res = ""; len = length(p); k = 1
        while (k <= len) {
            c = substr(p, k, 1)
            if (c ~ /[0-9]/ && substr(p, k + 1, 1) == "-") { res = res c "\n"; k += 2 }
            else { res = res c; k += 1 }
        }
        split(res, G, "\n")
        nb = split(G[1], B, ",")
        split(G[2], A, ","); split(G[3], P, ",")
        split(G[4], R, ","); split(G[5], Q, ","); split(G[6], S, ",")
        # ★ 找 RSRP 最强的项当服务小区（值为负数，数值越大信号越好）
        best_rsrp = -9999
        for (z = 1; z <= nb; z++) {
            vaz = digits(A[z]); vpz = digits(P[z]); vrz = signed(R[z])
            if (vaz == "" || vaz + 0 <= 0) continue
            if (vrz != "" && (vrz + 0) > best_rsrp) { best_rsrp = vrz + 0; sv_arfcn = vaz; sv_pci = vpz }
        }
        o = ""
        for (i = 1; i <= nb; i++) {
            vb = digits(B[i]); va = digits(A[i]); vp = digits(P[i])
            # ★ 2026-12-20 修「莫名的 n98 频段」：modem 偶尔上报非法 Band（实测 98），
            #   原样透传给前端会显示成 N98。只认本机支持的 NR 频段白名单，
            #   非法值清空 → 下面 nrband(va) 用 ARFCN 反推真实频段。
            # ★★★ 2026-12-22 15:45 修「NSA 不能正常显示 5G 频段」真根因：
            #   设备上的 awk 是 busybox 1.27.2 的，**不支持 switch 语句**——
            #   实测 `awk` 直接报 `Unexpected token`，整段解析崩溃输出空，
            #   于是 _nr_cells_json 永远返回 [] → 5G 小区全部丢失。
            #   改写成 if 链（等价语义，busybox awk 兼容）。
            if (!(vb == "1" || vb == "3" || vb == "5" || vb == "8" || vb == "28" || vb == "41" || vb == "77" || vb == "78" || vb == "79")) vb = ""
            vr = signed(R[i]); vq = signed(Q[i]); vs = signed(S[i])
            # 没有 NR 时 14,2 回一列全 0 的占位（Band/ARFCN/PCI 都是 0），
            # 那不是真小区，丢掉；否则纯 LTE 下邻区表会多出一行假的 4G 小区
            if (va == "" || va + 0 <= 0) continue
            # NR-ARFCN 从 10 万起，LTE 的 EARFCN 最多 6 万，据此判制式
            net = (va + 0 >= 100000) ? "5G" : "4G"
            # ★Band为空/0时按ARFCN反推——modem有时只对服务小区报band，
            #   邻区band留空，导致跨频段邻区(如N41)显示成空/当前频段。
            if (vb == "" || vb + 0 == 0) vb = nrband(va)
            # ★ 服务小区按 14,1 的真实 (ARFCN,PCI) 精确匹配，不再用列表首项
            s = "false"
            if (sv_arfcn != "" && sv_pci != "" && va == sv_arfcn && vp == sv_pci) { s = "true"; got_serving = 1 }
            o = o "{\"Network\":\"" net "\",\"Band\":\"" vb "\",\"Arfcn\":\"" va "\",\"Pci\":\"" vp "\",\"Rsrp\":" fmt(vr) ",\"Rsrq\":" fmt(vq) ",\"Sinr\":" fmt(vs) ",\"Serving\":" s "},"
        }
        sub(/,$/, "", o)
        printf "[%s]", o
    }
    END { if (!seen) printf "[]" }'
}

# 4G 小区：AT+SPQ4GNCELLEX=4,4（libsprd-ril.so 的 requestGetCellInfoList 用的就是它，
# 原厂 fyapp 没用这条，所以面板一直读不到 4G 频段）。
# 回显布局（实测）：首项是服务小区 4 个值，紧跟的第 5 个值是「邻区个数」，
# 之后每 4 个值一个邻区：
#   +SPQ4GNCELL: 3590,91,-9940,-1242,7, 3590,352,-9702,-1088, 1350,176,-11251,-1471, ...
#                └── 服务小区 ──┘ ↑邻区数  └──────── 7 个邻区，各 4 个值 ────────┘
# 每组 4 个值 = EARFCN, PCI, RSRP, RSRQ（RSRP/RSRQ 是 0.01 倍）。
# EARFCN 反推 B8 / B3 / B41 / B39，全部落在 at+splband=5 的支持掩码内
# （fdd_1_16=149 -> B1/3/5/8，tdd_33_48=482 -> B34/38/39/40/41），可交叉印证解析正确。
# 首项确为服务小区：RSRP -99.40 与 at+cesq 的 LTE rsrp -99.00 对得上；同一时刻的
# AT+SPQ4GNCELL（不带 EX）也只在首条多打这个「邻区个数」，PCI 0x5B 与 EX 首组一致。
# $1=1 时把首项标为服务小区（仅 NR 数组为空时才有意义，见 _cells_json）。
#
# 整条解析放在一个 awk 里：原来每个小区要 4 次 cut|tr + 1 次频段 awk + 2 次数值 awk，
# 9 个小区就是 190 多次 fork，是冷扫描里最贵的一段（合并后固定 2 次）。
# 频段表原在 _lte_band_of，一并搬进来（EARFCN -> 频段号，3GPP TS 36.101 Table 5.7.3-1
# 的下行范围；支持掩码 at+splband=5 只说明「能用」哪些频段，当前驻留在哪个只能由
# EARFCN 反推）。
_lte_cells_json() {
    # $1=内部槽号（默认当前活动槽） $2=1 时把首项标为服务小区
    _r=$(_atval_slot "${1:-$(_active_slot)}" 'AT+SPQ4GNCELLEX=4,4' '+SPQ4GNCELL')
    # ★2026-12-17：补采一次取更长的邻区串(异步测量间隙兜底)
    _r2=$(_atval_slot "${1:-$(_active_slot)}" 'AT+SPQ4GNCELLEX=4,4' '+SPQ4GNCELL')
    [ ${#_r2} -gt ${#_r} ] && _r="$_r2"
    [ -n "$_r" ] || { printf '[]'; return 0; }
    printf '%s' "$_r" | awk -v srv="${2:-0}" '
    BEGIN {
        FS = ","
        NB = split("1:0:599 2:600:1199 3:1200:1949 4:1950:2399 5:2400:2649 6:2650:2749 7:2750:3449 8:3450:3799 9:3800:4149 10:4150:4749 11:4750:4949 12:5010:5179 13:5180:5279 14:5280:5379 17:5730:5849 18:5850:5999 19:6000:6149 20:6150:6449 21:6450:6599 22:6600:7399 23:7500:7699 24:7700:8039 25:8040:8689 26:8690:9039 27:9040:9209 28:9210:9659 29:9660:9769 30:9770:9869 31:9870:9919 32:9920:10359 33:36000:36199 34:36200:36349 35:36350:36949 36:36950:37549 37:37550:37749 38:37750:38249 39:38250:38649 40:38650:39649 41:39650:41589 42:41590:43589 43:43590:45589 44:45590:46589 65:65536:66435 66:66436:67335 67:67336:67535 68:67536:67835 69:67836:68335 70:68336:68585 71:68586:68935", _bl, " ")
    }
    function digits(s) { gsub(/[^0-9]/, "", s); return s }
    function signed(s) { gsub(/[^0-9-]/, "", s); return s }
    function fmt(s) { return (s == "" ? "null" : sprintf("%.2f", s / 100)) }
    function band(n,   _i, _p) {
        for (_i = 1; _i <= NB; _i++) {
            split(_bl[_i], _p, ":")
            if (n + 0 >= _p[2] + 0 && n + 0 <= _p[3] + 0) return _p[1]
        }
        return ""
    }
    {
        n = NF; o = ""; i = 1
        while (i <= n) {
            e = digits($i); p = digits($(i + 1))
            vr = signed($(i + 2)); vq = signed($(i + 3))
            if (e == "" || e + 0 <= 0) break
            s = (i == 1 && srv + 0 == 1) ? "true" : "false"
            o = o "{\"Network\":\"4G\",\"Band\":\"" band(e) "\",\"Arfcn\":\"" e "\",\"Pci\":\"" p "\",\"Rsrp\":" fmt(vr) ",\"Rsrq\":" fmt(vq) ",\"Sinr\":null,\"Serving\":" s "},"
            # 服务小区后面紧跟着一个「邻区个数」，跳过它（i=6 才是第一个邻区）
            if (i == 1) i = 6; else i = i + 4
        }
        sub(/,$/, "", o)
        printf "[%s]", o
    }'
}

api_cell_scan() {
    # 未注册（无卡/无服务）时 modem 的邻区表是残值：实测无卡仍吐旧 NR 小区
    # （Band41/PCI302），面板邻区列表就"凭空有小区"（2026-09-23 用户反馈）。
    # 先查 CEREG/CGREG 的 stat，非 1/5 直接回空并清缓存。stat 读空（AT 偶发失败）
    # 不动，维持原逻辑防闪断。与 api_network 一样，AT 必须发往当前活动槽的 ril。
    _active_slotv; _slot_now=$_ACT_SLOT
    # 锁定状态与会话无关：哪怕已脱网（锁了不存在的小区）也要回给前端，
    # 用户正是靠这条才看得出「我锁的是 1350/176，现在根本没驻留」。
    _locks=$(_cell_locks_json)
    _atval_slotv "$_slot_now" 'AT+CEREG?' '+CEREG'
    _oifs=$IFS; IFS=,
    set -- $_ASV
    IFS=$_oifs
    _st=${2:-}; _st=${_st//[!0-9]/}
    if [ -z "$_st" ]; then
        _atval_slotv "$_slot_now" 'AT+CGREG?' '+CGREG'
        _oifs=$IFS; IFS=,
        set -- $_ASV
        IFS=$_oifs
        _st=${2:-}; _st=${_st//[!0-9]/}
    fi
    case "$_st" in
        1|5|'') ;;
        *)
            rm -f ${CELL_CACHE_PREFIX}_*.json ${CELL_STAMP_PREFIX}_* ${CELL_WIN_PREFIX}_* 2>/dev/null
            _ok "{\"Cells\":[],\"Locks\":$_locks,\"Msg\":\"未注册网络（无 SIM / 无服务），邻区表不可信\"}"
            return 0
            ;;
    esac
    _cells_jsonv "$_slot_now"; _cells=$_CJ
    if [ "$_cells" = "[]" ]; then
        _ok "{\"Cells\":[],\"Locks\":$_locks,\"Msg\":\"本次扫描没有数据：设备无 SIM / 无信号时 modem 不返回邻区\"}"
    else
        _ok "{\"Cells\":$_cells,\"Locks\":$_locks}"
    fi
}

# 锁小区/锁频点：真正生效的指令是 AT+SPFORCEFRQ（与厂商 8080 后台同款），
# AT+SPCELLLOCK 在本机固件上是空实现（回 OK 但不锁）。
#   第1参数（制式）：12=LTE，16=NR
#   第2参数（动作）：0=清除，2=锁定，3=查询，4=按 arfcn/pci 删除单条
#   查询回显：无锁 = "12,3"；有锁 = "12,3,<arfcn>,<pci>[,<arfcn>,<pci>...]"
#   锁频点不指定 PCI 时第4参数传 4294967295（0xFFFFFFFF，通配）
# 必须用 AT+SFUN=5（下线）…AT+SFUN=4（上线）包住，锁才会真正生效。
_cell_sel() {
    case "$1" in 1) printf 12 ;; 2) printf 16 ;; esac
}

# 读回当前锁定条目（12=LTE / 16=NR 两张表合并），输出 JSON 数组。
# 回显：无锁 "12,3"；有锁 "12,3,<arfcn>,<pci>[,<arfcn>,<pci>...]"，
# PCI=4294967295 表示只锁频点（无 PCI 限制）。
# 5s 文件缓存：邻区表每 2s 刷一次，锁定状态却几乎不变，没必要每次多打两条 AT
# （这台机器只有 2 核，AT 通道还只有一条，能省就省）。锁/解锁后会主动 rm 掉。
_cell_locks_json() {
    _f=/tmp/.devcg_locks.json
    _epoch_nowv; _now=$_EPOCH
    if [ -s "$_f" ]; then
        _ts=$(sed -n '1p' "$_f" 2>/dev/null)
        _j=$(sed -n '2p' "$_f" 2>/dev/null)
        case "$_ts" in
            ''|*[!0-9]*) ;;
            *)
                if [ $((_now - _ts)) -lt 5 ] && [ -n "$_j" ]; then
                    printf '%s' "$_j"
                    return 0
                fi
                ;;
        esac
    fi
    _o=""
    _readfail=0
    for _s in 12 16; do
        _q=$(_atval_slot "$(_act_slot)" "AT+SPFORCEFRQ=$_s,3" SPFORCEFRQ)
        case "$_q" in
            "$_s,3") continue ;;
            "$_s,3,"*) _q=${_q#$_s,3,} ;;
            # ★2026-12-17：AT读失败(空/error)不能当成"无锁"——否则一张表偶发失败
            #   就会写出 [] 覆盖缓存，面板显示"没锁小区"(用户报明明锁了却显示没锁)。
            *) _readfail=1; continue ;;
        esac
        [ -n "$_q" ] || { _readfail=1; continue; }
        _rat=1
        [ "$_s" = "16" ] && _rat=2
        _o="$_o$(printf '%s' "$_q" | awk -F, -v r="$_rat" '{
            for (i = 1; i + 1 <= NF; i += 2) {
                a = $i; p = $(i + 1)
                gsub(/[^0-9]/, "", a); gsub(/[^0-9]/, "", p)
                if (a == "") continue
                t = (p == "4294967295" || p == "") ? 0 : 1
                printf "{\"Rat\":%s,\"Type\":%s,\"Arfcn\":\"%s\",\"Pci\":\"%s\"},", r, t, a, (t ? p : "")
            }
        }')"
    done
    _o=${_o%,}
    _o="[$_o]"
    # AT读失败时保留上次有效缓存（哪怕过期），绝不写空 [] 误导面板
    if [ "$_readfail" = "1" ]; then
        _oldj=$(sed -n '2p' "$_f" 2>/dev/null)
        [ -n "$_oldj" ] && { printf '%s' "$_oldj"; return 0; }
    fi
    { printf '%s\n%s\n' "$_now" "$_o"; } > "$_f" 2>/dev/null
    printf '%s' "$_o"
}

# 读当前**服务小区**的 "arfcn,pci"（无服务时为空）。$1=制式 1(4G)/2(5G)。
# 为什么必须单独做这一层：AT+SPFORCEFRQ=<rat>,3 回的是「锁列表内容」，
# 它只证明写进去了，完全不代表模块真的 camp 在那个小区上（实测锁本地不存在的
# 1350,176 时列表照样有值，而模块早已停搜脱网，CSQ 0,99 / CEREG 2,0）。
# 唯一的驻留证据就是服务小区 = 目标值，所以锁完必须回读这一条。
_serv_cell() {
    case "$1" in
        2)
            # ★2026-12-17 修「锁小区后判未生效」：锁定态下 14,2(邻区测量)停报全0，
            #   但 14,1(服务详情)仍准(格式 78-633984-806,... = Band-ARFCN-PCI)。
            #   优先用 14,1 读服务小区，读不到再退回 14,2。
            _r1=$(_at_slot "$(_act_slot)" 'AT+SPENGMD=0,14,1')
            _sv=$(printf '%s' "$_r1" | awk '
                function digits(s){gsub(/[^0-9]/,"",s);return s}
                /78-[0-9]/ {
                    p=$0; gsub(/\r/,"",p); gsub(/ /,"",p)
                    split(p,F,"-")
                    a=digits(F[2]); c=F[3]; sub(/,.*/,"",c); c=digits(c)
                    if (a+0>0) { printf "%s,%s", a, c; exit }
                }')
            if [ -n "$_sv" ]; then printf '%s' "$_sv"; return 0; fi
            _r=$(_at_slot "$(_act_slot)" 'AT+SPENGMD=0,14,2')
            printf '%s' "$_r" | awk '
            function digits(s) { gsub(/[^0-9]/, "", s); return s }
            !seen && /,/ {
                p = $0; gsub(/\r/, "", p); gsub(/ /, "", p)
                res = ""; len = length(p); k = 1
                while (k <= len) {
                    c = substr(p, k, 1)
                    if (c ~ /[0-9]/ && substr(p, k + 1, 1) == "-") { res = res c "\n"; k += 2 }
                    else { res = res c; k += 1 }
                }
                nb = split(res, G, "\n")
                split(G[2], A, ","); split(G[3], P, ",")
                va = digits(A[1]); vp = digits(P[1])
                if (va != "" && va + 0 > 0) { seen = 1; printf "%s,%s", va, vp }
            }'
            ;;
        *)
            _r=$(_atval_slot "$(_act_slot)" 'AT+SPQ4GNCELLEX=4,4' '+SPQ4GNCELL')
            printf '%s' "$_r" | awk -F, '
            {
                e = $1; p = $2
                gsub(/[^0-9]/, "", e); gsub(/[^0-9]/, "", p)
                if (e != "" && e + 0 > 0) { printf "%s,%s", e, p; exit }
            }'
            ;;
    esac
}

# 清空某制式的全部锁定条目：先发 0（清除），再回读，把残留条目用 4 逐条删掉。
# 结果写入全局 _CLR_Q12 / _CLR_Q16（回读值），解锁可直接复用，不再重复回读。
_cell_clear() {
    _clr_r=$1
    _clr_slot=$(_act_slot)
    _at_slot "$_clr_slot" "AT+SPFORCEFRQ=$_clr_r,0" >/dev/null
    _clr_q=$(_atval_slot "$_clr_slot" "AT+SPFORCEFRQ=$_clr_r,3" SPFORCEFRQ)
    case "$_clr_q" in
        "$_clr_r,3,"*)
            _clr_rest=${_clr_q#$_clr_r,3,}
            _clr_ifs=$IFS
            IFS=,
            set -- $_clr_rest
            IFS=$_clr_ifs
            while [ $# -ge 2 ]; do
                _at_slot "$_clr_slot" "AT+SPFORCEFRQ=$_clr_r,4,$1,$2" >/dev/null
                shift 2
            done
            # 删完再回读确认一次
            _clr_q=$(_atval_slot "$_clr_slot" "AT+SPFORCEFRQ=$_clr_r,3" SPFORCEFRQ)
            ;;
    esac
    if [ "$_clr_r" = "12" ]; then _CLR_Q12=$_clr_q; else _CLR_Q16=$_clr_q; fi
}

api_cell_lock() {
    # 参数校验放取锁之前：非法请求不占全局 AT 事务锁。
    _body=$(_read_body)
    _rat=$(_jnum "$_body" rat)
    _type=$(_jnum "$_body" type)
    _arfcn=$(_jnum "$_body" arfcn)
    _pci=$(_jnum "$_body" pci)

    case "$_rat" in 1|2) ;; *) _err 1001 "rat 必须是 1(4G) 或 2(5G)"; return 0 ;; esac
    case "$_type" in 0|1) ;; *) _err 1001 "type 必须是 0(锁频点) 或 1(锁小区)"; return 0 ;; esac
    [ -n "$_arfcn" ] || { _err 1001 "缺少 arfcn（频点值）"; return 0; }

    if [ "$_type" = "1" ]; then
        [ -n "$_pci" ] || { _err 1001 "锁小区必须填写 PCI"; return 0; }
        _pci_v=$_pci
        _desc="小区 $_arfcn/$_pci"
    else
        _pci_v=4294967295
        _desc="频点 $_arfcn"
    fi

    # 原子事务：整段 AT 序列持全局锁，守护/采集无法插队。
    exec 9>/tmp/.sz50_at_global.lock
    flock -x 9
    export AT_TXN_FD=1
    # ★2026-12-17 锁小区提速（10.5s → ~4s）：
    #   1) 去掉 SFUN=5 后的 sleep 1、返回前的 sleep 2 + _serv_cell 等待（驻留结果交给面板轮询）；
    #   2) 锁列表回读改到 SFUN=4 之前（射频下线态回读 ~0.06s、最稳），
    #      并做 写入→回读 最多两轮确认，彻底避免旧逻辑在 COPS=0 搜网忙时回读
    #      超时/拿到空串 → 误报「锁列表未写入」，过一会又显示锁上；
    #   3) 无论写入结果如何都会发 SFUN=4 把射频拉回上线，绝不把设备留在下线态。
    _slot=$(_act_slot)
    _sel=$(_cell_sel "$_rat")
    # 原厂 traffic.cgi 序列：SFUN=5(下线) -> SPFORCEFRQ=<rat>,2,... -> SFUN=4(上线)
    _at_slot "$_slot" 'AT+SFUN=5' >/dev/null
    _cell_clear 16
    _cell_clear 12
    _okw=0; _q=""; _r=""; _tryw=0
    while [ "$_tryw" -lt 2 ] && [ "$_okw" != 1 ]; do
        _tryw=$((_tryw + 1))
        _r=$(_at_slot "$_slot" "AT+SPFORCEFRQ=$_sel,2,$_arfcn,$_pci_v")
        case "$_r" in
            *OK*)
                _tryr=0
                while [ "$_tryr" -lt 3 ]; do
                    _tryr=$((_tryr + 1))
                    _q=$(_atval_slot "$_slot" "AT+SPFORCEFRQ=$_sel,3" SPFORCEFRQ)
                    case "$_q" in
                        *"$_arfcn,$_pci_v"*) _okw=1; break ;;
                    esac
                done
                ;;
        esac
    done
    # 射频恢复上线（锁失败也要执行，避免停在 SFUN=5 脱网）
    _at_slot "$_slot" 'AT+SFUN=4' >/dev/null
    if [ "$_okw" != 1 ]; then
        _res 1 "锁定失败：锁列表未写入（回读 $_sel,3 = ${_q:-空}；写入回显：$(printf '%s' "$_r" | tr '\n' ' ')）"
        return 0
    fi
    # ★ 2026-12-17 再修：删掉 4s 后的后台 COPS=0 兜底。
    #   实测锁到弱邻区(100/56, RSRP -105/RSRQ -21)时模块无法驻留注册，COPS=0 不但救不回来，
    #   还会让 sprd-ril 长时间占用 AT 单槽（约 40~180s），期间面板邻区/状态接口全部超时，
    #   表现为「锁完页面打不开、一直转圈」。SFUN=4 上线后正常小区 1~3s 自注册，无需踢网。
    rm -f /tmp/.devcg_locks.json 2>/dev/null
    _res 0 "已写入锁定：${_desc}（锁列表已确认）。模块正在重选驻留，稍后刷新查看"
}

api_cell_unlock() {
    # ★2026-12-17 原子事务 + 去等待：去掉 sleep 1/sleep 2 与重复回读，解锁 8.2s → ~3s。
    exec 9>/tmp/.sz50_at_global.lock
    flock -x 9
    export AT_TXN_FD=1
    _slot=$(_act_slot)
    _CLR_Q12=""; _CLR_Q16=""
    _at_slot "$_slot" 'AT+SFUN=5' >/dev/null
    _cell_clear 16
    _cell_clear 12
    _at_slot "$_slot" 'AT+SFUN=4' >/dev/null
    rm -f /tmp/.devcg_locks.json 2>/dev/null
    if [ "$_CLR_Q12" != "12,3" ] || [ "$_CLR_Q16" != "16,3" ]; then
        _res 0 "已解除（回读 4G:${_CLR_Q12:-无} 5G:${_CLR_Q16:-无}，基站重选生效需数十秒）"
        return 0
    fi
    _res 0 "已解除小区/频点锁定（锁列表已清空），基站重选需数十秒，稍后刷新查看"
}

# ---------------- WiFi（读写） ----------------
# 读：热点配置以 fyapp.conf 为准（AP 已由 fyapp 自管 hostapd，不再走 connman Tethering.*）；
#     fyapp.conf 缺项时回退 connman settings（老机器首次升级场景）。
#     热点是否运行交给 /tmp/fyapp_state.json 的 hotspot 段，前端合并展示。
# 写：全部转调 `fyapp hotspot ...`，复用已验证的逻辑。

HS_SETTINGS=/var/lib/connman/settings

# fyapp.conf 优先、connman settings 兜底
_wifi_conf() {
    _k=$1; _leg=$2
    _v=$(_conf_get "$_k")
    [ -n "$_v" ] || _v=$(sed -n "s/^Tethering.$_leg=//p" "$HS_SETTINGS" 2>/dev/null | tail -n 1 | tr -d '\r')
    printf '%s' "$_v"
}

# ==================== WiFi6 新机写适配 ====================
# 新机（aic8800D80 / 无 atcmd）AP 由 hostapd_compat.conf + 我方守护提供，
# 老机那套 _mifi_cli -> fyapp CLI -> hs_gen_conf(/var/run/fyapp_hostapd.conf)
# 会杀掉我方 AP 并用不兼容的老机配置重启 → 失败。故新机写操作直接改
# hostapd_compat.conf，并 kill hostapd 让守护用新配置自动重启（10s 内）。
_HAP6=/mnt/data/hostapd_compat.conf
_HAP6_2G=/mnt/data/hostapd_2g.conf
_wifi6_is_new() {
    [ -f "$_HAP6" ] && ! command -v atcmd >/dev/null 2>&1
}

# ★★ 2026-12-23 方案 A：老机 AP 交回 connman/wpa_supplicant（与参考机一致）。
#   判据：connmanctl + wpa_cli + connman settings 都在（老机）。
#   此模式下 wifi 实际参数看 wpa_cli status + fyapp.conf/settings，不能再读
#   历史残留的 /var/run/fyapp_hostapd.conf（里面 channel=36 会误导面板）。
_wifi_cm_mode() {
    if [ -x /usr/bin/connmanctl ] || command -v connmanctl >/dev/null 2>&1; then
        if [ -x /usr/sbin/wpa_cli ] || command -v wpa_cli >/dev/null 2>&1; then
            [ -f "$HS_SETTINGS" ] && return 0
        fi
    fi
    return 1
}

_wpa_status() {
    if [ -x /usr/sbin/wpa_cli ]; then
        /usr/sbin/wpa_cli -i wlan0 status 2>/dev/null < /dev/null
    elif command -v wpa_cli >/dev/null 2>&1; then
        wpa_cli -i wlan0 status 2>/dev/null < /dev/null
    fi
}

_cm_ctl() {
    if [ -x /usr/bin/connmanctl ]; then
        /usr/bin/connmanctl "$@" < /dev/null 2>&1
    elif command -v connmanctl >/dev/null 2>&1; then
        connmanctl "$@" < /dev/null 2>&1
    fi
}

# 当前频段生效的 hostapd 配置（5G=compat / 2.4G=hostapd_2g）
_wifi6_active_conf() {
    _mc=$(_conf_get hotspot_mode)
    if [ "$_mc" = "2.4G" ] || [ "$_mc" = "2.4" ]; then
        [ -f "$_HAP6_2G" ] && echo "$_HAP6_2G" || echo "$_HAP6"
    else
        echo "$_HAP6"
    fi
}

# 改当前生效 hostapd 配置的键值（不存在则追加）；同时由调用方同步 fyapp.conf
_wifi6_set() {
    _k=$1; _v=$2
    _cf=$(_wifi6_active_conf)
    [ -f "$_cf" ] || return 1
    if grep -qE "^[[:space:]]*$_k[[:space:]]*=" "$_cf"; then
        sed -i "s|^[[:space:]]*$_k[[:space:]]*=.*|$_k=$_v|" "$_cf"
    else
        [ -n "$(tail -c 1 "$_cf" 2>/dev/null)" ] && printf '\n' >> "$_cf"
        printf '%s=%s\n' "$_k" "$_v" >> "$_cf"
    fi
    return 0
}

# 让新配置生效：kill hostapd，守护看护会在 10s 内用 compat 配置重启
_wifi6_restart() {
    rm -f "/mnt/data/wlan0" 2>/dev/null
    for _p in $(pidof hostapd 2>/dev/null); do kill "$_p" 2>/dev/null; done
    rm -f /var/run/sz50_host.pid 2>/dev/null
    return 0
}

# 校验（与 lib/hotspot.sh 的 hs_valid_* 一致）
# SSID 校验（2026-12-13）：允许中文/UTF-8。hostapd 的 ssid 字段限制是 1~32【字节】，
# 不是字符 —— 中文 3 字节/字，所以最长约 10 个汉字，必须用 wc -c 按字节判。
# 只拒绝会破坏 hostapd 配置或 JSON 的字符：控制字符(含换行/tab)与双引号、反斜杠。
_wifi6_valid_ssid() {
    # 1~32 字节（hostapd 硬限制）；拒绝引号/反斜杠/控制字符，其余 UTF-8(含中文)放行
    [ -n "$1" ] || return 1
    _n=$(printf '%s' "$1" | wc -c)
    [ "$_n" -ge 1 ] && [ "$_n" -le 32 ] || return 1
    printf '%s' "$1" | grep -q '["\]\|[[:cntrl:]]' && return 1
    return 0
}
_wifi6_valid_pass() {
    # WPA2 passphrase 8~63 字节；禁空格（原逻辑保留）
    _n=$(printf '%s' "$1" | wc -c)
    [ "$_n" -ge 8 ] && [ "$_n" -le 63 ] || return 1
    case "$1" in *' '*|*'　'*) return 1 ;; esac
    return 0
}

api_wifi_info() {
    # 【WiFi6 彻底替换适配】AP 由我方 hostapd 配置提供，不再经过 fyapp.conf/connman。
    # 按当前频段选配置（5G=hostapd_compat.conf / 2.4G=hostapd_2g.conf），
    # 优先从实际生效的 hostapd 配置读，保证面板显示 = 真实 AP 参数。
    _hmode_conf=$(_conf_get hotspot_mode)
    # ★2026-12-17 修：老机(有atcmd)的 AP 实际配置在 /var/run/fyapp_hostapd.conf，
    #   不是新机的 /mnt/data/hostapd_compat.conf。之前硬编码新机路径导致老机
    #   面板读不到真实SSID/密码(用户报「WiFi账号被改/显示不出来」)。
    #   SSID 持久源是 /var/lib/connman/settings 的 Tethering.Identifier，
    #   hotspot.sh 据此生成 /var/run/fyapp_hostapd.conf 供 hostapd 实际使用。
    if _wifi_cm_mode; then
        # 方案 A：老机实际生效参数从 wpa_cli status 取（freq/ssid），密码/模式/隐藏/
        # 最大连接/ACL 从 fyapp.conf 回退 settings（_wifi_conf 已实现）。
        _hssid=""; _hpass=""; _hhide=""; _hmax=""; _hchan=""; _hfreq=""
        _wst=$(_wpa_status)
        _hssid=$(printf '%s\n' "$_wst" | sed -n 's/^ssid=//p' | tail -n 1)
        _hfreq=$(printf '%s\n' "$_wst" | sed -n 's/^freq=//p' | tail -n 1 | tr -dc '0-9')
        if [ -n "$_hfreq" ]; then
            if [ "$_hfreq" -ge 5000 ] 2>/dev/null; then
                _hchan=$(( (_hfreq - 5000) / 5 ))
            elif [ "$_hfreq" -ge 2412 ] 2>/dev/null; then
                _hchan=$(( (_hfreq - 2407) / 5 ))
            fi
        fi
    elif ! _wifi6_is_new; then
        _HAP=/var/run/fyapp_hostapd.conf
        [ -f "$_HAP" ] || _HAP=/etc/hostapd.conf
    elif [ "$_hmode_conf" = "2.4G" ] || [ "$_hmode_conf" = "2.4" ]; then
        _HAP=/mnt/data/hostapd_2g.conf
        [ -f "$_HAP" ] || _HAP=/mnt/data/hostapd_compat.conf
    else
        _HAP=/mnt/data/hostapd_compat.conf
        [ -f "$_HAP" ] || _HAP=/mnt/data/hostapd_5g.conf
    fi
    if ! _wifi_cm_mode; then
        _hssid=$(sed -n 's/^ssid=//p' "$_HAP" 2>/dev/null | tail -n 1)
        _hpass=$(sed -n 's/^wpa_passphrase=//p' "$_HAP" 2>/dev/null | tail -n 1)
        _hhide=$(sed -n 's/^ignore_broadcast_ssid=//p' "$_HAP" 2>/dev/null | tail -n 1 | tr -dc '0-9')
        _hmax=$(sed -n 's/^max_num_sta=//p' "$_HAP" 2>/dev/null | tail -n 1 | tr -dc '0-9')
        # 实际运行信道/频段：hostapd_cli 的状态最权威（ACS 选完后的值）
        _hchan=$(hostapd_cli -p /mnt/data -i wlan0 status 2>/dev/null | sed -n 's/^channel=//p' | tail -n 1 | tr -dc '0-9')
        _hfreq=$(hostapd_cli -p /mnt/data -i wlan0 status 2>/dev/null | sed -n 's/^freq=//p' | tail -n 1 | tr -dc '0-9')
    fi

    _ssid=$(_wifi_conf hotspot_ssid Identifier)
    _pwd=$(_wifi_conf hotspot_pass Passphrase)
    _mode=$(_wifi_conf hotspot_mode Mode)
    _proto=$(_wifi_conf hotspot_proto Protocol)
    [ -n "$_proto" ] || _proto=wpa2
    _hide=$(_wifi_conf hotspot_hidden Ignore_broadcast)
    _hide=$(printf '%s' "$_hide" | tr -dc '0-9')
    _max=$(_wifi_conf hotspot_max MaxStations)
    _max=$(printf '%s' "$_max" | tr -dc '0-9')
    _ch5=$(sed -n 's/^Tethering.5gChannel=//p' "$HS_SETTINGS" 2>/dev/null | tail -n 1 | tr -dc '0-9')
    _ch2=$(sed -n 's/^Tethering.Channel=//p' "$HS_SETTINGS" 2>/dev/null | tail -n 1 | tr -dc '0-9')
    _dhcp=$(_conf_get dhcp_pool)
    [ -n "$_dhcp" ] || _dhcp=$(sed -n 's/^Tethering.DHCP=//p' "$HS_SETTINGS" 2>/dev/null | tail -n 1 | tr -d '\r')
    _acl=$(_wifi_conf hotspot_acl AclMode)
    [ -n "$_acl" ] || _acl=blacklist

    # 用 hostapd 实际值覆盖（彻底替换后这是唯一真值来源）
    [ -n "$_hssid" ] && _ssid=$_hssid
    [ -n "$_hpass" ] && _pwd=$_hpass
    [ -n "$_hhide" ] && _hide=$_hhide
    [ -n "$_hmax" ] && _max=$_hmax
    [ -n "$_hchan" ] && _ech=$_hchan
    # 频段按实际频率判定：>=4900MHz 为 5G（信道 36/149 等）
    if [ -n "$_hfreq" ] && [ "$_hfreq" -ge 4900 ] 2>/dev/null; then
        _mode=5G
    elif [ -n "$_hchan" ] && [ "$_hchan" -ge 36 ] 2>/dev/null; then
        _mode=5G
    fi
    _ch5=$_hchan
    _ch2=$_hchan

    # 期望信道以本地配置为准：热点关闭时 connman 会把信道清零
    [ -n "$_ech" ] || { if [ "$_mode" = "5G" ]; then _ech=$_ch5; else _ech=$_ch2; fi; }
    if [ -z "$_ech" ] && _wifi_cm_mode; then
        _ech=$(_conf_get hotspot_channel); _ech=$(printf '%s' "$_ech" | tr -dc '0-9')
    fi
    [ -n "$_ech" ] || _ech=0

    # 期望带宽（MHz）：0=自动/默认；本程序按频段与信道自动收敛
    _ebw=$(_conf_get hotspot_bandwidth)
    _ebw=$(printf '%s' "$_ebw" | tr -dc '0-9')
    if [ -z "$_ebw" ] && _wifi_cm_mode; then
        if [ "$_mode" = "5G" ]; then _ebw=80; else _ebw=20; fi
    fi

    _auto=$(_conf_get hotspot_autostart)
    [ "$_auto" = "0" ] && _auto=false || _auto=true

    # Channel5g/Channel2g 是旧字段（保留兼容），Channel 为当前频段的生效值
    [ -n "$_ch5" ] || _ch5=$_ech
    [ -n "$_ch2" ] || _ch2=$_ech
    # WiFi 代际（4=802.11n / 5=802.11ac / 6=802.11ax / 6e=802.11ax+6GHz / 0=未知）：
    # 不同批次模组的 AP 逻辑不同（he_* vs vht_*），面板据此分支展示与控制。
    # 代际是硬件静态属性，直接取守护进程落的快照即可（不必再 fork 一次 fyapp CLI；
    # 真值由 lib/hotspot.sh 的 hs_wifi_gen() 统一判定，避免两处逻辑分叉）。
    _gen=$(sed -n 's/.*"wifi_gen": *"\([^"]*\)".*/\1/p' /tmp/fyapp_state.json 2>/dev/null | head -n 1)
    case "$_gen" in 4|5|6|6e) ;; *) _gen=0 ;; esac
    case "$_gen" in
        6e) _genname="WiFi 6E (802.11ax/6GHz)" ;;
        6)  _genname="WiFi 6 (802.11ax)" ;;
        5)  _genname="WiFi 5 (802.11ac)" ;;
        4)  _genname="WiFi 4 (802.11n)" ;;
        *)  _genname="未知" ;;
    esac

    # 新机实测支持双频（原厂 hostapd_2g.conf 可用），Only5G=0 让前端显示频段切换
    _only5g=0
    _ok "{\"Ssid\":\"$(_jesc "$_ssid")\",\"Pass\":\"$(_jesc "$_pwd")\",\"Mode\":\"$(_jesc "$_mode")\",\"Protocol\":\"$(_jesc "$_proto")\",\"Hidden\":${_hide:-0},\"MaxStations\":${_max:-0},\"Channel5g\":${_ch5:-0},\"Channel2g\":${_ch2:-0},\"Channel\":${_ech:-0},\"Bandwidth\":${_ebw:-0},\"Dhcp\":\"$(_jesc "$_dhcp")\",\"AclMode\":\"$(_jesc "$_acl")\",\"Autostart\":$_auto,\"WifiGen\":\"$_gen\",\"WifiGenName\":\"$(_jesc "$_genname")\",\"Only5G\":$_only5g}"
}

api_wifi_onoff() {
    _body=$(_read_body)
    _on=$(_jbool "$_body" on)
    if _wifi6_is_new; then
        _HAP6=$(_wifi6_active_conf)
        if [ "$_on" = "true" ]; then
            _conf_set hotspot_autostart 1
            _wifi6_restart
            _res 0 "WiFi 已开启（守护约 10s 内恢复热点）"
        else
            _conf_set hotspot_autostart 0
            for _p in $(pidof hostapd 2>/dev/null); do kill "$_p" 2>/dev/null; done
            rm -f /var/run/sz50_host.pid 2>/dev/null
            _res 0 "WiFi 已关闭（守护已按开关停用热点）"
        fi
        return 0
    fi
    if [ "$_on" = "true" ]; then _mifi_cli hotspot on; else _mifi_cli hotspot off; fi
    _res $? "$MIFI_OUT"
}

api_wifi_set() {
    _body=$(_read_body)
    _ssid=$(_jstr "$_body" ssid)
    _pass=$(_jstr "$_body" pass)
    [ -n "$_ssid" ] || { _err 1001 "SSID 不能为空"; return 0; }
    if _wifi6_is_new; then
        _HAP6=$(_wifi6_active_conf)
        _wifi6_valid_ssid "$_ssid" || { _err 1002 "SSID 非法（1~32 字节，支持中文）"; return 0; }
        _oldpass=$(sed -n 's/^wpa_passphrase=//p' "$_HAP6" | tail -n 1)
        [ -n "$_pass" ] || _pass=$_oldpass
        [ -z "$_pass" ] && _pass=12345678
        _wifi6_valid_pass "$_pass" || { _err 1003 "密码非法（8~63 位）"; return 0; }
        _wifi6_set ssid "$_ssid"
        _wifi6_set wpa_passphrase "$_pass"
        _conf_set hotspot_ssid "$_ssid"
        _conf_set hotspot_pass "$_pass"
        _wifi6_restart
        _res 0 "WiFi 名称/密码已保存，热点约 10s 内用新配置恢复"
        return 0
    fi
    if [ -n "$_pass" ]; then
        _mifi_cli hotspot ssid "$_ssid" "$_pass"
    else
        _mifi_cli hotspot ssid "$_ssid"
    fi
    _res $? "$MIFI_OUT"
}

# 一次性下发全部 WiFi 设置：各参数只写配置，最后统一重启一次 hostapd。
api_wifi_setall() {
    _body=$(_read_body)
    _ssid=$(_jstr "$_body" ssid)
    _pass=$(_jstr "$_body" pass)
    _ch=$(_jnum "$_body" channel)
    [ -n "$_ssid" ] || { _err 1001 "SSID 不能为空"; return 0; }
    [ -n "$_ch" ] || _ch=0
    if _wifi6_is_new; then
        _HAP6=$(_wifi6_active_conf)
        _wifi6_valid_ssid "$_ssid" || { _err 1002 "SSID 非法（1~32 字节，支持中文）"; return 0; }
        _oldpass=$(sed -n 's/^wpa_passphrase=//p' "$_HAP6" | tail -n 1)
        [ -n "$_pass" ] || _pass=$_oldpass
        [ -z "$_pass" ] && _pass=12345678
        _wifi6_valid_pass "$_pass" || { _err 1003 "密码非法"; return 0; }
        _wifi6_set ssid "$_ssid"
        _wifi6_set wpa_passphrase "$_pass"
        # ★ 本机 hw_mode=any + 固定 channel 会 Interface initialization failed，
        #   必须保持 channel=0(ACS)，用 chanlist 约束到目标信道附近让 ACS 选中它。
        _wifi6_set channel 0
        _mm=$(_conf_get hotspot_mode)
        case "$_mm" in 2.4|2.4G) _deflist="1-11" ;; *) _deflist="36-48 149-165" ;; esac
        if [ "$_ch" != "0" ]; then
            sed -i "s/^chanlist=.*/chanlist=$_ch-$_ch/" "$_HAP6"
            grep -q '^chanlist=' "$_HAP6" || sed -i "/^channel=/a chanlist=$_ch-$_ch" "$_HAP6"
        else
            sed -i "s/^chanlist=.*/chanlist=$_deflist/" "$_HAP6"
            grep -q '^chanlist=' "$_HAP6" || sed -i "/^channel=/a chanlist=$_deflist" "$_HAP6"
        fi
        _conf_set hotspot_ssid "$_ssid"
        _conf_set hotspot_pass "$_pass"
        [ "$_ch" != "0" ] && _conf_set hotspot_channel "$_ch"
        _wifi6_restart
        _res 0 "WiFi 设置已保存，热点约 10s 内用新配置恢复"
        return 0
    fi
    _mifi_cli hotspot applyall "$_ssid" "$_pass" "$_ch"
    _res $? "$MIFI_OUT"
}

api_wifi_mode() {
    _body=$(_read_body)
    _mode=$(_jstr "$_body" mode)
    case "$_mode" in 2.4|2.4G|5|5G) ;; *) _err 1001 "mode 必须是 2.4 或 5"; return 0 ;; esac
    if _wifi6_is_new; then
        _HAP6=$(_wifi6_active_conf)
        # 新机两个频段各用一套 hostapd 配置（原厂 hostapd_2g.conf 实测可用，
        # chanlist=1-11 + 注释掉 vht/he chwidth + force_40mhz=1）。
        # 切换 = 改 hotspot_mode + kill hostapd，守护按模式选用对应配置重启。
        _HAP2=/mnt/data/hostapd_2g.conf
        case "$_mode" in
            2.4|2.4G)
                if [ -f "$_HAP2" ]; then
                    # 同步当前 SSID/密码到 2.4G 配置（保持用户设置）
                    _s5=$(sed -n 's/^ssid=//p' "$_HAP6" | tail -n 1)
                    _p5=$(sed -n 's/^wpa_passphrase=//p' "$_HAP6" | tail -n 1)
                    [ -n "$_s5" ] && sed -i "s/^ssid=.*/ssid=$_s5/" "$_HAP2"
                    [ -n "$_p5" ] && sed -i "s/^wpa_passphrase=.*/wpa_passphrase=$_p5/" "$_HAP2"
                    _conf_set hotspot_mode 2.4G
                    _wifi6_restart
                    _res 0 "已切到 2.4GHz，热点约 10s 内恢复"
                else
                    _res 1 "2.4G 配置文件缺失（/mnt/data/hostapd_2g.conf）"
                fi
                ;;
            *)
                _conf_set hotspot_mode 5G
                _wifi6_restart
                _res 0 "已切到 5GHz，热点约 10s 内恢复"
                ;;
        esac
        return 0
    fi
    _mifi_cli hotspot mode "$_mode"
    _res $? "$MIFI_OUT"
}

api_wifi_channel() {
    _body=$(_read_body)
    _ch=$(_jnum "$_body" channel)
    [ -n "$_ch" ] || { _err 1001 "缺少 channel（0=自动）"; return 0; }
    if _wifi6_is_new; then
        _HAP6=$(_wifi6_active_conf)
        # 固定 channel 在本机起不来，保持 channel=0 + chanlist 约束
        _wifi6_set channel 0
        _mm=$(_conf_get hotspot_mode)
        case "$_mm" in 2.4|2.4G) _deflist="1-11" ;; *) _deflist="36-48 149-165" ;; esac
        if [ "$_ch" = "0" ]; then
            sed -i "s/^chanlist=.*/chanlist=$_deflist/" "$_HAP6"
            grep -q '^chanlist=' "$_HAP6" || sed -i "/^channel=/a chanlist=$_deflist" "$_HAP6"
        else
            sed -i "s/^chanlist=.*/chanlist=$_ch-$_ch/" "$_HAP6"
            grep -q '^chanlist=' "$_HAP6" || sed -i "/^channel=/a chanlist=$_ch-$_ch" "$_HAP6"
        fi
        _conf_set hotspot_channel "$_ch"
        _wifi6_restart
        [ "$_ch" = "0" ] && _msg="信道已设为自动，热点约 10s 内恢复" || _msg="信道已设为 $_ch，热点约 10s 内恢复"
        _res 0 "$_msg"
        return 0
    fi
    _mifi_cli hotspot channel "$_ch"
    _res $? "$MIFI_OUT"
}

api_wifi_hidden() {
    _body=$(_read_body)
    _on=$(_jbool "$_body" on)
    if _wifi6_is_new; then
        _HAP6=$(_wifi6_active_conf)
        if [ "$_on" = "true" ]; then
            _wifi6_set ignore_broadcast_ssid 1; _conf_set hotspot_hidden 1; _msg="已隐藏 SSID"
        else
            _wifi6_set ignore_broadcast_ssid 0; _conf_set hotspot_hidden 0; _msg="已显示 SSID"
        fi
        _wifi6_restart
        _res 0 "$_msg，热点约 10s 内恢复"
        return 0
    fi
    if [ "$_on" = "true" ]; then _mifi_cli hotspot hidden on; else _mifi_cli hotspot hidden off; fi
    _res $? "$MIFI_OUT"
}

# ---------------- 客户端 / MAC 过滤 ----------------

api_clients_op() {
    _op=$1
    _body=$(_read_body)
    _mac=$(_jstr "$_body" mac)

    if _wifi6_is_new; then
        _HAP6=$(_wifi6_active_conf)
        _DENY=/var/lib/wifi/hostapd.deny
        _ACCEPT=/var/lib/wifi/hostapd.accept
        mkdir -p /var/lib/wifi 2>/dev/null
        touch "$_DENY" "$_ACCEPT" 2>/dev/null
        case "$_op" in
            kick)
                [ -n "$_mac" ] || { _err 1001 "缺少 mac"; return 0; }
                hostapd_cli -p /mnt/data -i wlan0 deauthenticate "$_mac" >/dev/null 2>&1
                _res 0 "已踢除客户端 $_mac"
                ;;
            acl)
                _mode=$(_jstr "$_body" mode)
                case "$_mode" in blacklist|whitelist) ;; *) _err 1001 "mode 必须是 blacklist 或 whitelist"; return 0 ;; esac
                if [ "$_mode" = whitelist ]; then
                    _wifi6_set macaddr_acl 1
                    sed -i '/^deny_mac_file=/d' "$_HAP6"
                    grep -q '^accept_mac_file=' "$_HAP6" || echo "accept_mac_file=$_ACCEPT" >> "$_HAP6"
                else
                    _wifi6_set macaddr_acl 0
                    sed -i '/^accept_mac_file=/d' "$_HAP6"
                    grep -q '^deny_mac_file=' "$_HAP6" || echo "deny_mac_file=$_DENY" >> "$_HAP6"
                fi
                _conf_set hotspot_acl "$_mode"
                _wifi6_restart
                _res 0 "ACL 已切到 $_mode，热点约 10s 内恢复"
                ;;
            max)
                _n=$(_jnum "$_body" max)
                [ -n "$_n" ] || { _err 1001 "缺少 max"; return 0; }
                _wifi6_set max_num_sta "$_n"
                _conf_set hotspot_max "$_n"
                _wifi6_restart
                _res 0 "最大接入数已设为 $_n，热点约 10s 内恢复"
                ;;
            block|unblock|allow|unallow)
                [ -n "$_mac" ] || { _err 1001 "缺少 mac"; return 0; }
                case "$_op" in
                    block)   f=$_DENY;   grep -qi "^$_mac" "$f" || echo "$_mac" >> "$f"; _acl=blacklist ;;
                    unblock) f=$_DENY;   sed -i "/^$_mac/d" "$f" ;;
                    allow)   f=$_ACCEPT; grep -qi "^$_mac" "$f" || echo "$_mac" >> "$f"; _acl=whitelist ;;
                    unallow) f=$_ACCEPT; sed -i "/^$_mac/d" "$f" ;;
                esac
                # 确保对应过滤文件被 hostapd 使用
                if [ "$_acl" = whitelist ]; then
                    _wifi6_set macaddr_acl 1
                    sed -i '/^deny_mac_file=/d' "$_HAP6"
                    grep -q '^accept_mac_file=' "$_HAP6" || echo "accept_mac_file=$_ACCEPT" >> "$_HAP6"
                else
                    _wifi6_set macaddr_acl 0
                    sed -i '/^accept_mac_file=/d' "$_HAP6"
                    grep -q '^deny_mac_file=' "$_HAP6" || echo "deny_mac_file=$_DENY" >> "$_HAP6"
                fi
                _wifi6_restart
                case "$_op" in
                    block)   _msg="已拉黑 $_mac" ;;
                    unblock) _msg="已解除拉黑 $_mac" ;;
                    allow)   _msg="已加入白名单 $_mac" ;;
                    unallow) _msg="已移出白名单 $_mac" ;;
                esac
                _res 0 "$_msg，热点约 10s 内恢复"
                ;;
            *)
                _err 1001 "未知操作 $_op" ;;
        esac
        return 0
    fi

    case "$_op" in
        acl)
            _mode=$(_jstr "$_body" mode)
            case "$_mode" in blacklist|whitelist) ;; *) _err 1001 "mode 必须是 blacklist 或 whitelist"; return 0 ;; esac
            _mifi_cli clients acl "$_mode"
            ;;
        max)
            _n=$(_jnum "$_body" max)
            [ -n "$_n" ] || { _err 1001 "缺少 max"; return 0; }
            _mifi_cli clients max "$_n"
            ;;
        *)
            [ -n "$_mac" ] || { _err 1001 "缺少 mac"; return 0; }
            _mifi_cli clients "$_op" "$_mac"
            ;;
    esac
    _res $? "$MIFI_OUT"
}

# ---------------- 流量 ----------------

TRAFFIC_INI=/webui/traffic.ini

_traffic_ini_set() {
    [ -f "$TRAFFIC_INI" ] || : > "$TRAFFIC_INI"
    _t=/tmp/.devcg_tf.$$
    if grep -qE "^$1=" "$TRAFFIC_INI" 2>/dev/null; then
        sed "s|^$1=.*|$1=$2|" "$TRAFFIC_INI" > "$_t"
    else
        cat "$TRAFFIC_INI" > "$_t" 2>/dev/null
        [ -n "$(tail -c 1 "$_t" 2>/dev/null)" ] && printf '\n' >> "$_t"
        printf '%s=%s\n' "$1" "$2" >> "$_t"
    fi
    cat "$_t" > "$TRAFFIC_INI"
    rm -f "$_t"
}

api_traffic_get() {
    _limit=$(sed -n 's/^liuliang=//p' "$TRAFFIC_INI" 2>/dev/null | tail -n 1 | tr -dc '0-9.')
    [ -n "$_limit" ] || _limit=0
    _ng=0
    [ -f /tmp/fyapp_ng_blocked ] && _ng=1
    _if=$(ip route 2>/dev/null | awk '$1=="default" { for (i=2;i<=NF;i++) if ($i=="dev") { print $(i+1); exit } }')
    # vnstatd 是否在跑。面板原来把这格硬编码成「运行中」，而实测 vnstatd 从没被启动过
    # （DB 都不存在、流量恒为 0），等于一直在骗人。本机 busybox 无 pgrep，用 ps+grep。
    _vs=0
    ps 2>/dev/null | grep -q '[v]nstatd' && _vs=1
    _ok "{\"LimitGb\":$_limit,\"NgBlocked\":$_ng,\"Uplink\":\"$(_jesc "$_if")\",\"VnstatdRunning\":$_vs}"
}

api_traffic_set() {
    _body=$(_read_body)
    _v=$(_jstr "$_body" limit_gb)
    [ -n "$_v" ] || _v=$(_jnum "$_body" limit_gb)
    case "$_v" in ''|*[!0-9.]*) _err 1001 "限额必须是数字（0=不限量）"; return 0 ;; esac
    _traffic_ini_set liuliang "$_v"

    # 调大限额后立刻解除断网，免得用户被自己的限额锁在门外。
    # 只能走 fyapp once：dev.cgi 是独立 CGI、不加载 common.sh / net.sh，
    # net_traffic_unblock 在这里根本不存在，直接调用只会 command not found。
    # fyapp once 会跑一轮 net_traffic_guard，限额调大后它自己会解除那条 DROP。
    _mifi_cli once >/dev/null 2>&1

    _res 0 "月流量限额已设为 ${_v} GB（0=不限量），守护进程已在 10s 内重新判断断网状态"
}

api_traffic_reset() {
    # 清空流量统计。三个要点，缺一个就会「点了清空但面板数字不变」（2026-09-27 实测）：
    #   1. 先停 vnstatd：它攥着 DB 的 fd，直接删文件的话新库不会被写入；
    #   2. 删掉 state.sh 的实时锚点 /tmp/.fyapp_traffic_anchor —— 锚点存的是
    #      「当天 0 点时的内核计数器」（= 当前计数器 - vnstat 当日值），只在这三件事
    #      发生时重算：跨天 / 换上行接口 / 计数器回退。vnstat 归零后锚点若不动，
    #      今日流量仍 = 内核计数器 - 旧锚点 ≈ 重置前的旧值，看着就是「清空无效」；
    #   3. 不要调 `vnstat --create`：本机是 vnStat 2.11 beta1，**没有这个参数**
    #      （实测报 Unknown parameter "--create"），原来那句从来就没成功过，
    #      只是因为失败被忽略了，看起来才「偶尔能清零」。
    #      实际做法：删掉 DB 后重启 vnstatd —— 它启动时会自动重建数据库，
    #      并把原本登记的接口一并重新加回（实测 --dbiflist 里 sipa_eth0/usb0/tether/wlan0 都在）。
    _db=/var/lib/vnstat/vnstat.db

    # 2026-12-24：老机实测无 vnstat（/webui、/srv/www 都没有 vnstat/vnstatd，
    # 流量统计已改纯 /proc/net/dev + 累计态模型）。此时不要再走 vnstatd/DB 重建，
    # 否则接口必回「统计清空失败：vnstatd 未能重建数据库」，但数字其实已清零。
    _has_vn=0
    [ -x /webui/vnstat ] && _has_vn=1
    [ -x /webui/vnstatd ] && _has_vn=1
    [ -x /srv/www/vnstat ] && _has_vn=1
    [ -x /srv/www/vnstatd ] && _has_vn=1

    # 备份到 /tmp（tmpfs，重启即丢）。先清掉上一次的：不清的话反复点「清空统计」
    # 会在内存里堆一堆 70~350KB 的库副本，白白吃 RAM。
    rm -f /tmp/vnstat.db.bak.* 2>/dev/null
    [ -f "$_db" ] && cp -f "$_db" "/tmp/vnstat.db.bak.$$" 2>/dev/null

    # 本机 busybox 无 pgrep，用 ps + grep（模式 [v]nstatd 避免匹配到 grep 自己）
    if ps 2>/dev/null | grep -q '[v]nstatd'; then
        killall vnstatd 2>/dev/null
        # ★ 2026-12-22：sleep 0.1 在 busybox 实为 1 秒（30 轮=30s），改空转轮询。
        _i=0
        while [ "$_i" -lt 3000 ]; do
            ps 2>/dev/null | grep -q '[v]nstatd' || break
            _i=$((_i + 1))
        done
        ps 2>/dev/null | grep -q '[v]nstatd' && killall -9 vnstatd 2>/dev/null
    fi

    [ -f "$_db" ] && rm -f "$_db"
    rm -f /tmp/.fyapp_traffic_anchor
    # 2026-12-24 流量统计改单调累计模型：清空时必须同时清掉累计态与旧锚点，
    # 否则清空后下一拍会从累计态继续算出旧值（看着"清空无效"）。
    rm -f /tmp/.fyapp_traffic_acc /mnt/data/traffic_acc /tmp/.fyapp_traffic_acc_ts
    rm -f /tmp/.fyapp_traffic_manchor /mnt/data/traffic_manchor /mnt/data/traffic_anchor

    # 本机没有 vnstat：累计态已清掉，直接成功返回（并要求立刻重采一次）。
    if [ "$_has_vn" = 0 ]; then
        _mifi_cli once >/dev/null 2>&1
        _res 0 "统计已清空"
        return 0
    fi

    # 把 vnstatd 拉回来（它会自建库）。不能只靠 _mifi_cli once ——
    # fyapp_once() 里没有 vnstatd_ensure（那只在主循环的 60s 节拍里）。
    (cd /webui 2>/dev/null && ./vnstatd -d >/dev/null 2>&1)
    sleep 2

    if [ ! -f "$_db" ]; then
        # 守护进程 60s 内还会再补一次 vnstatd，不会一直没统计
        _res 1 "统计清空失败：vnstatd 未能重建数据库（下拉菜单里再点一次，或稍后重试）"
        return 0
    fi

    # 立刻重采一次，让面板读到的就是清零后的值，不用等下一拍
    _mifi_cli once >/dev/null 2>&1
    _res 0 "统计已清空（本次清零前的数据库备份在 /tmp，重启后自动丢弃）"
}

# ---------------- 定时任务 ----------------

api_task_list() {
    _v=$(/home/root/fyapp/fyapp task list 2>/dev/null | head -n 1)
    [ -n "$_v" ] || _v='[]'
    _out "{\"Code\":0,\"Error\":\"\",\"Data\":{\"Items\":$_v}}"
}

api_task_save() {
    _body=$(_read_body)
    # 任务表整体以 "type|HH:MM|0/1|payload" 多行文本提交，避免在 JSON 里再嵌套一层转义
    _txt=$(_jstr "$_body" text)
    if [ -z "$_txt" ]; then
        # 空表示"清空全部任务"
        : > /home/root/fyapp/tasks.conf
        _res 0 "已清空全部定时任务"
        return 0
    fi

    # 请求体里的换行是 JSON 转义（字面量 \n 两个字符），必须还原成真换行，
    # 否则整段会被当成一行任务。临时文件用固定名：内层 sh 里 $$ 是自己的 pid，
    # 用 /tmp/.devcg_task.$$ 会导致写读不是同一个文件。
    TASK_TMP=/tmp/.devcg_task.in
    printf '%s' "$_txt" | awk '{ gsub(/\\r/, ""); gsub(/\\n/, "\n"); printf "%s\n", $0 }' > "$TASK_TMP"

    _rc=1
    _msg="保存失败"
    if [ -f /home/root/fyapp/lib/task.sh ]; then
        _r=$(FYAPP_HOME=/home/root/fyapp sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/task.sh; task_save "$(cat /tmp/.devcg_task.in)"; echo "RC=$?"; echo "MSG=$TASK_MSG"' 2>&1)
        _rc=$(printf '%s' "$_r" | sed -n 's/^RC=//p' | sed -n '1p')
        _msg=$(printf '%s' "$_r" | sed -n 's/^MSG=//p' | sed -n '1p')
    fi
    rm -f "$TASK_TMP"
    _res "${_rc:-1}" "${_msg:-保存失败}"
}

api_task_del() {
    _body=$(_read_body)
    _id=$(_jnum "$_body" id)
    [ -n "$_id" ] || { _err 1001 "缺少 id"; return 0; }
    if [ -f /home/root/fyapp/lib/task.sh ]; then
        _r=$(FYAPP_HOME=/home/root/fyapp sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/task.sh; task_del '"$_id"'; echo "RC=$?"; echo "MSG=$TASK_MSG"' 2>&1)
        _rc=$(printf '%s' "$_r" | sed -n 's/^RC=//p' | sed -n '1p')
        _msg=$(printf '%s' "$_r" | sed -n 's/^MSG=//p' | sed -n '1p')
        _res "${_rc:-1}" "${_msg:-删除失败}"
        return 0
    fi
    _err 1002 "设备上没有 lib/task.sh"
}

# ---------------- DHCP / 后台地址 ----------------

# ---- 网络增强：DNS转发/广告拦截/IPv6端口转发（2026-12-15 适配老机）----
_ne_lib=/home/root/fyapp/lib/netenhance.sh
_ne_call() {
    FYAPP_HOME=/home/root/fyapp /bin/sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/netenhance.sh; '"$1" 2>/dev/null
}
api_netenhance_get() {
    [ -f "$_ne_lib" ] || { _ok '{"Available":0,"Dns":{"Mode":"direct","Running":0},"Ipv6":{"Enable":0,"Available":0}}'; return 0; }
    _dns=$(_ne_call 'ne_dns_status')
    _v6=$(_ne_call 'ne_ip6_status')
    _ok "{\"Available\":1,\"Dns\":$_dns,\"Ipv6\":$_v6}"
}
api_netenhance_dns() {
    _body=$(_read_body)
    _m=$(printf '%s' "$_body" | sed -n 's/.*"mode"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    case "$_m" in direct|relay|adblock) ;; *) _err 1001 "invalid dns mode"; return 0 ;; esac
    _up=$(printf '%s' "$_body" | sed -n 's/.*"upstream"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    [ -n "$_up" ] && _ne_call "_ne_set dns_upstream '$_up'" >/dev/null 2>&1
    _ne_call "ne_dns_apply '$_m'" >/dev/null 2>&1
    _ok "{\"ok\":true,\"Mode\":\"$_m\"}"
}
# ★ 2026-12-16：拦截强度切换 slim(3.6万条省内存) / full(10万条全量)
api_netenhance_adlevel() {
    [ -f "$_ne_lib" ] || { _err 1002 "网络增强模块不可用"; return 0; }
    _body=$(_read_body)
    _lv=$(printf '%s' "$_body" | sed -n 's/.*"level"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p')
    case "$_lv" in slim|full) ;; *) _err 1001 "level 必须是 slim 或 full"; return 0 ;; esac
    if _ne_call "ne_adlevel_set '$_lv'"; then
        _n=$(_ne_call 'ne_adlist_count')
        _res 0 "已切换为$( [ "$_lv" = full ] && echo 全量 || echo 轻度 )拦截（$_n 条规则）"
    else
        _err 1003 "切换失败（全量名单下载失败?）"
    fi
}

api_netenhance_v6() {
    _body=$(_read_body)
    _en=$(printf '%s' "$_body" | sed -n 's/.*"enable"[[:space:]]*:[[:space:]]*\([01]\).*/\1/p')
    case "$_en" in 0|1) ;; *) _err 1001 "invalid enable"; return 0 ;; esac
    _rules=$(printf '%s' "$_body" | sed -n 's/.*"rules"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _ne_call "_ne_set ipv6_fwd_enable '$_en'" >/dev/null 2>&1
    [ -n "$_rules" ] && _ne_call "_ne_set ipv6_fwd_rules '$_rules'" >/dev/null 2>&1
    _ne_call 'ne_ip6_apply' >/dev/null 2>&1
    _ok "{\"ok\":true,\"Enable\":$_en}"
}
api_netenhance_ad() {
    _body=$(_read_body)
    _en=$(printf '%s' "$_body" | sed -n 's/.*"enable"[[:space:]]*:[[:space:]]*\([01]\).*/\1/p')
    case "$_en" in 0|1) ;; *) _err 1001 "invalid enable"; return 0 ;; esac
    _ne_call "_ne_set adblock_enable '$_en'" >/dev/null 2>&1
    [ "$(_ne_call 'ne_dns_mode')" = "adblock" ] && _ne_call 'ne_dns_apply adblock' >/dev/null 2>&1
    _ok "{\"ok\":true,\"Adblock\":$_en}"
}
api_netenhance_adupdate() {
    _ne_call 'ne_adlist_update_async' >/dev/null 2>&1
    _ok '{"ok":true}'
}
api_netenhance_adprogress() {
    _p=$(_ne_call 'ne_adprog_tick; ne_adprogress' 2>/dev/null | tail -n1)
    case "$_p" in
        \{*) _ok "$_p" ;;
        *)   _ok '{"state":"idle","pct":0,"bytes":0,"total":0,"msg":""}' ;;
    esac
}
api_netenhance_adreset() {
    _ne_call 'ne_count_reset' >/dev/null 2>&1
    _ok '{"ok":true}'
}


# ---- Web终端 (ttyd) ----
_ttyd_bin=/home/root/bin/ttyd
_ttyd_call() {
    FYAPP_HOME=/home/root/fyapp /bin/sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/net.sh; '"$1" 2>/dev/null
}
api_ttyd_get() {
    _en=$(_conf_get ttyd_enable)
    case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    [ -x "$_ttyd_bin" ] && _av=1 || _av=0
    _run=0
    _ttyd_call 'ttyd_running' >/dev/null 2>&1 && _run=1
    _ok "{\"Enable\":$_en,\"Running\":$_run,\"Available\":$_av,\"Port\":7681}"
}
api_ttyd_set() {
    _body=$(_read_body)
    _en=$(printf '%s' "$_body" | sed -n 's/.*"enable"[[:space:]]*:[[:space:]]*\([01]\).*/\1/p')
    case "$_en" in 0|1) ;; *) _err 1001 "invalid enable"; return 0 ;; esac
    [ -x "$_ttyd_bin" ] || { _err 2001 "ttyd 未安装"; return 0; }
    _conf_set ttyd_enable "$_en"
    _ttyd_call 'ttyd_ensure' >/dev/null 2>&1
    _ok "{\"ok\":true,\"Enable\":$_en}"
}

# ---- APN 设置 ----
_apn_lib=/home/root/fyapp/lib/apnctl.sh
_apn_call() {
    FYAPP_HOME=/home/root/fyapp /bin/sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/apnctl.sh; '"$1" 2>/dev/null
}
api_apn_list() {
    [ -f "$_apn_lib" ] || { _ok '[]'; return 0; }
    _r=$(_apn_call 'apn_list' 2>/dev/null | tail -n1)
    case "$_r" in \[*) _ok "$_r" ;; *) _ok '[]' ;; esac
}
api_apn_select() {
    [ -f "$_apn_lib" ] || { _err 2001 "not supported"; return 0; }
    _body=$(_read_body)
    _id=$(printf '%s' "$_body" | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*\([0-9]\).*/\1/p')
    case "$_id" in 1|2|3|4|5) ;; *) _err 1001 "invalid id"; return 0 ;; esac
    _apn_call "apn_select '$_id'" >/dev/null 2>&1 && _ok '{"ok":true}' || _err 1002 "切换失败"
}
api_apn_create() {
    [ -f "$_apn_lib" ] || { _err 2001 "not supported"; return 0; }
    _body=$(_read_body)
    _id=$(printf '%s' "$_body" | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*\([0-9]\).*/\1/p')
    _n=$(printf '%s' "$_body" | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _apn=$(printf '%s' "$_body" | sed -n 's/.*"apn"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _u=$(printf '%s' "$_body" | sed -n 's/.*"user"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _pw=$(printf '%s' "$_body" | sed -n 's/.*"pass"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _a=$(printf '%s' "$_body" | sed -n 's/.*"auth"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _pr=$(printf '%s' "$_body" | sed -n 's/.*"proto"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    # ★ 2026-12-16: 放宽id范围——apn_create用AddContext自动分配编号,id仅提示
    case "$_id" in 1|2|3|4|5|6|7|8|9|10) ;; *) _err 1001 "invalid id"; return 0 ;; esac
    [ -n "$_apn" ] || { _err 1001 "APN不能为空"; return 0; }
    [ -n "$_n" ] || _n="$_apn"
    _apn_call "apn_create '$_id' '$_n' '$_apn' '$_u' '$_pw' '$_a' '$_pr' internet" >/dev/null 2>&1 \
        && _ok '{"ok":true}' || _err 1002 "创建失败"
}
api_apn_delete() {
    [ -f "$_apn_lib" ] || { _err 2001 "not supported"; return 0; }
    _body=$(_read_body)
    _id=$(printf '%s' "$_body" | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*\([0-9]\).*/\1/p')
    case "$_id" in 1|2|3|4|5) ;; *) _err 1001 "invalid id"; return 0 ;; esac
    _apn_call "apn_delete '$_id'" >/dev/null 2>&1 && _ok '{"ok":true}' || _err 1002 "删除失败"
}

api_apn_get() {
    [ -f "$_apn_lib" ] || { _ok '{"Name":"cmnet","User":"","Pass":"","Auth":"none","Type":"internet","Active":true}'; return 0; }
    _r=$(_apn_call 'apn_get' | tail -n1)
    case "$_r" in \{*) _ok "$_r" ;; *) _err 1001 "读取APN失败" ;; esac
}
api_apn_set() {
    [ -f "$_apn_lib" ] || { _err 2001 "not supported"; return 0; }
    _body=$(_read_body)
    _n=$(printf '%s' "$_body" | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _u=$(printf '%s' "$_body" | sed -n 's/.*"user"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _p=$(printf '%s' "$_body" | sed -n 's/.*"pass"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    _a=$(printf '%s' "$_body" | sed -n 's/.*"auth"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    [ -n "$_n" ] || { _err 1001 "APN名称不能为空"; return 0; }
    case "$_a" in none|pap|chap) ;; *) _a=none ;; esac
    _apn_call "apn_set '$_n' '$_u' '$_p' '$_a'" >/dev/null 2>&1
    _ok '{"ok":true}'
}
api_apn_reset() {
    [ -f "$_apn_lib" ] || { _err 2001 "not supported"; return 0; }
    _apn_call 'apn_reset' >/dev/null 2>&1
    _ok '{"ok":true}'
}

api_dhcp_get() {
    # 以 fyapp.conf 的 dhcp_pool 为准（AP/DHCP 已由 fyapp 自管），回退 connman 旧值
    _d=$(_conf_get dhcp_pool)
    [ -n "$_d" ] || _d=$(sed -n 's/^Tethering.DHCP=//p' "$HS_SETTINGS" 2>/dev/null | tail -n 1 | tr -d '\r')
    _ip=$(printf '%s' "$_d" | cut -d, -f1)
    _mask=$(printf '%s' "$_d" | cut -d, -f2)
    _s=$(printf '%s' "$_d" | cut -d, -f3)
    _e=$(printf '%s' "$_d" | cut -d, -f4)
    _ttl=$(printf '%s' "$_d" | cut -d, -f5)
    [ -n "$_ip" ] || _ip=$(ip -4 addr show "$(_conf_get tether_if)" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
    [ -n "$_ip" ] || _ip=192.168.0.1
    [ -n "$_mask" ] || _mask=255.255.255.0
    [ -n "$_ttl" ] || _ttl=86400
    # ★ 2026-10-25: 面板 DHCP 页一直显示"起始/结束"为空 —— 因为 fyapp.conf 里根本
    #   没有 dhcp_pool(只在用户改过时才写)，而实际生效的是运行时生成的 udhcpd 配置。
    #   缺哪段就从运行配置回退，保证面板看到的与真实下发的地址池一致(不会误导排障)。
    # ★★ 2026-12-23 方案 A：connman 接管时 DHCP 由 connmand 出，旧 udhcpd.conf 是残留
    #   （里面的 start/end 可能已被用户改过、与 connman 实际下发不一致），connman 模式
    #   不回退读它；地址池真值来自 Tethering.DHCP / dhcp_pool（上面已取）。
    if ! _wifi_cm_mode; then
        [ -n "$_s" ] || _s=$(sed -n 's/^start[[:space:]]\+//p' /var/run/fyapp_udhcpd.conf 2>/dev/null | tail -n 1 | tr -d '\r')
        [ -n "$_e" ] || _e=$(sed -n 's/^end[[:space:]]\+//p' /var/run/fyapp_udhcpd.conf 2>/dev/null | tail -n 1 | tr -d '\r')
    fi
    _ok "{\"Ip\":\"$(_jesc "$_ip")\",\"Mask\":\"$(_jesc "$_mask")\",\"Start\":\"$(_jesc "$_s")\",\"End\":\"$(_jesc "$_e")\",\"Ttl\":\"$(_jesc "$_ttl")\"}"
}

# 合法点分十进制 IPv4
_valid_ip() {
    printf '%s' "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    for _o in $(printf '%s' "$1" | tr '.' ' '); do
        [ "$_o" -le 255 ] 2>/dev/null || return 1
    done
    return 0
}

api_dhcp_set() {
    _body=$(_read_body)
    _ip=$(_jstr "$_body" ip)
    _mask=$(_jstr "$_body" mask)
    _s=$(_jstr "$_body" start)
    _e=$(_jstr "$_body" end)
    _ttl=$(_jstr "$_body" ttl)
    _ttl=$(printf '%s' "$_ttl" | tr -dc '0-9')
    [ -n "$_ttl" ] || _ttl=86400

    _valid_ip "$_ip"   || { _err 1001 "后台地址格式无效"; return 0; }
    _valid_ip "$_mask" || { _err 1001 "子网掩码格式无效"; return 0; }
    [ -n "$_s" ] && { _valid_ip "$_s" || { _err 1001 "起始地址格式无效"; return 0; }; }
    [ -n "$_e" ] && { _valid_ip "$_e" || { _err 1001 "结束地址格式无效"; return 0; }; }

    # 写入 fyapp.conf 的 dhcp_pool，并重启热点让它生效（复用 fyapp hotspot dhcp）
    _mifi_cli hotspot dhcp "$_ip" "$_mask" "$_s" "$_e" "$_ttl"
    _rc=$?
    _now=$(_conf_get dhcp_pool)
    case "$_now" in
        "$_ip,"*) ;;
        *) _res 1 "写入失败：$(printf '%s' "$MIFI_OUT" | tr '\n' ' ')"; return 0 ;;
    esac
    [ "$_rc" = 0 ] || { _res 1 "$(printf '%s' "$MIFI_OUT" | tr '\n' ' ')"; return 0; }

    # 改了后台地址后当前页面会失效，需用新地址重开
    _res 0 "后台地址已改为 $_ip（需重新用 http://$_ip/ 打开面板）"
}

# ---------------- 壁纸 ----------------

WALL_DIR=/mnt/data/fyapp/wall
WALL_MAX=3145728          # 单张 3MB
WALL_THEME="$WALL_DIR/theme"   # 界面配色键名：blue/green/pink/trendy/geek
WALL_ALPHA="$WALL_DIR/alpha"   # 内容卡透明度：0~100 的整数（100=不透明白），默认 88
# 预置壁纸（对齐原厂 img/bg_1.jpg）：随 webui 包发布 → 恢复出厂不清、不可删除。
# ID 是非数字串，active 文件与各 API 的 ID 过滤都必须兼容它（见下 tr -dc 'a-z0-9_'）。
WALL_PRESET_DIR=/webui/img
WALL_PRESET_ID=bg_1
WALL_PRESET_FILE="$WALL_PRESET_DIR/$WALL_PRESET_ID.jpg"

# 读内容卡透明度，缺失或非法一律回 88
_wall_alpha() {
    _a=$(cat "$WALL_ALPHA" 2>/dev/null | tr -dc '0-9')
    case "$_a" in
        ''|*[!0-9]*) printf '88' ;;
        *) [ "$_a" -le 100 ] 2>/dev/null && printf '%s' "$_a" || printf '88' ;;
    esac
}

# 读界面配色，非法或缺失一律回 blue
_wall_theme() {
    _t=$(cat "$WALL_THEME" 2>/dev/null | tr -dc 'a-z')
    case "$_t" in
        green|pink|trendy|geek) printf '%s' "$_t" ;;
        *) printf 'blue' ;;
    esac
}

_wall_theme_name() {
    case "$1" in
        green)  printf '绿色' ;;
        pink)   printf '粉色' ;;
        trendy) printf '新潮' ;;
        geek)   printf '极客' ;;
        *)      printf '蓝色' ;;
    esac
}

api_wall_list() {
    mkdir -p "$WALL_DIR" 2>/dev/null
    _o=""
    # 预置壁纸排最前（文件缺失则自动隐藏，不报错）
    if [ -f "$WALL_PRESET_FILE" ]; then
        _sz=$(wc -c < "$WALL_PRESET_FILE" 2>/dev/null | tr -dc '0-9')
        _o="$_o{\"id\":\"$WALL_PRESET_ID\",\"ext\":\"jpg\",\"size\":${_sz:-0},\"preset\":true},"
    fi
    for _f in "$WALL_DIR"/w_*; do
        [ -f "$_f" ] || continue
        _b=$(basename "$_f")
        _id=${_b#w_}
        _id=${_id%%.*}
        _sz=$(wc -c < "$_f" 2>/dev/null | tr -dc '0-9')
        _o="$_o{\"id\":\"$_id\",\"ext\":\"${_b##*.}\",\"size\":${_sz:-0}},"
    done
    # active 可能是数字（上传壁纸）或 bg_1（预置），过滤集放宽到 a-z0-9_
    _cur=$(cat "$WALL_DIR/active" 2>/dev/null | tr -dc 'a-z0-9_')
    _ok "{\"Items\":[${_o%,}],\"Current\":\"${_cur:-}\",\"Theme\":\"$(_wall_theme)\",\"CardAlpha\":$(_wall_alpha)}"
}

api_wall_theme() {
    _body=$(_read_body)
    _t=$(_jstr "$_body" theme | tr 'A-Z' 'a-z' | tr -dc 'a-z')
    case "$_t" in
        blue|green|pink|trendy|geek) ;;
        *) _err 1001 "配色只能是 blue/green/pink/trendy/geek"; return 0 ;;
    esac
    mkdir -p "$WALL_DIR" 2>/dev/null
    printf '%s' "$_t" > "$WALL_THEME"
    [ "$(_wall_theme)" = "$_t" ] || { _err 1002 "配色写入失败"; return 0; }
    _res 0 "界面配色已切换为「$(_wall_theme_name "$_t")」"
}

api_wall_alpha() {
    _body=$(_read_body)
    _a=$(_jnum "$_body" alpha | tr -dc '0-9')
    [ -n "$_a" ] || { _err 1001 "缺少 alpha（0~100）"; return 0; }
    [ "$_a" -le 100 ] 2>/dev/null || { _err 1001 "alpha 必须在 0~100 之间"; return 0; }
    # 去掉前导 0（避免后面前导 0 被当八进制），空串按 0
    _a=$(printf '%s' "$_a" | sed 's/^0*//')
    [ -n "$_a" ] || _a=0
    mkdir -p "$WALL_DIR" 2>/dev/null
    printf '%s' "$_a" > "$WALL_ALPHA"
    [ "$(_wall_alpha)" = "$_a" ] || { _err 1002 "透明度写入失败"; return 0; }
    _res 0 "内容卡透明度已设为 ${_a}%"
}

api_wall_img() {
    # ID 放宽到 [0-9a-z_]：数字=上传壁纸，bg_1=预置壁纸（过滤后无路径穿越面）
    _i=$(printf '%s' "$QUERY_STRING" | sed -n 's/.*[?&]i=\([0-9a-z_]\{1,\}\).*/\1/p' | sed -n '1p')
    [ -n "$_i" ] || { _err 1001 "缺少 i 参数"; return 0; }
    if [ "$_i" = "$WALL_PRESET_ID" ]; then
        _f="$WALL_PRESET_FILE"
    else
        _f=$(ls "$WALL_DIR"/w_${_i}.* 2>/dev/null | sed -n '1p')
    fi
    [ -f "$_f" ] || { _err 404 "壁纸不存在"; return 0; }
    case "${_f##*.}" in
        jpg|jpeg) _ct=image/jpeg ;;
        png)      _ct=image/png ;;
        gif)      _ct=image/gif ;;
        webp)     _ct=image/webp ;;
        *)        _ct=application/octet-stream ;;
    esac
    printf 'Content-Type: %s\r\n' "$_ct"
    printf 'Cache-Control: max-age=60\r\n\r\n'
    cat "$_f"
}

api_wall_upload() {
    _name=$(printf '%s' "$QUERY_STRING" | sed -n 's/.*[?&]name=\([^&]*\).*/\1/p' | sed -n '1p')
    _ext=$(printf '%s' "$_name" | tr 'A-Z' 'a-z' | sed -n 's/.*\.\([a-z0-9]\{2,4\}\)$/\1/p')
    case "$_ext" in
        jpg|jpeg|png|gif|webp) ;;
        *) _err 1001 "只支持 jpg / png / gif / webp 图片"; return 0 ;;
    esac
    _len=${CONTENT_LENGTH:-0}
    [ "$_len" -gt 0 ] 2>/dev/null || { _err 1002 "空请求体"; return 0; }
    [ "$_len" -gt "$WALL_MAX" ] && { _err 1003 "图片太大（上限 3MB）"; return 0; }

    mkdir -p "$WALL_DIR" 2>/dev/null
    _max=0
    for _f in "$WALL_DIR"/w_*; do
        [ -f "$_f" ] || continue
        _b=${_f##*/w_}
        _b=${_b%%.*}
        [ "$_b" -gt "$_max" ] 2>/dev/null && _max=$_b
    done
    _id=$((_max + 1))
    _dst="$WALL_DIR/w_${_id}.$_ext"
    : > "$_dst"
    if ! _save_body "$_dst"; then
        rm -f "$_dst"
        _err 1004 "接收图片失败（可能磁盘空间不足）"
        return 0
    fi
    _ok "{\"ok\":true,\"msg\":\"已上传壁纸 #$_id\",\"id\":\"$_id\",\"ext\":\"$_ext\"}"
}

api_wall_active() {
    _body=$(_read_body)
    _id=$(_jstr "$_body" id | tr -dc 'a-z0-9_')
    mkdir -p "$WALL_DIR" 2>/dev/null
    if [ -z "$_id" ]; then
        rm -f "$WALL_DIR/active"
        _res 0 "已恢复默认壁纸"
        return 0
    fi
    if [ "$_id" = "$WALL_PRESET_ID" ]; then
        [ -f "$WALL_PRESET_FILE" ] || { _err 404 "预置壁纸文件缺失"; return 0; }
        printf '%s' "$_id" > "$WALL_DIR/active"
        _res 0 "已切换预置壁纸"
        return 0
    fi
    case "$_id" in *[!0-9]*) _err 1001 "壁纸 ID 不合法"; return 0 ;; esac
    [ -n "$(ls "$WALL_DIR"/w_${_id}.* 2>/dev/null)" ] || { _err 1001 "壁纸 #$_id 不存在"; return 0; }
    printf '%s' "$_id" > "$WALL_DIR/active"
    _res 0 "已切换壁纸 #$_id"
}

api_wall_del() {
    _body=$(_read_body)
    _id=$(_jstr "$_body" id | tr -dc 'a-z0-9_')
    [ -n "$_id" ] || { _err 1001 "缺少 id"; return 0; }
    [ "$_id" = "$WALL_PRESET_ID" ] && { _err 1001 "预置壁纸不可删除"; return 0; }
    case "$_id" in *[!0-9]*) _err 1001 "壁纸 ID 不合法"; return 0 ;; esac
    _f=$(ls "$WALL_DIR"/w_${_id}.* 2>/dev/null | sed -n '1p')
    [ -f "$_f" ] || { _err 404 "壁纸 #$_id 不存在"; return 0; }
    rm -f "$_f"
    if [ "$(cat "$WALL_DIR/active" 2>/dev/null | tr -dc 'a-z0-9_')" = "$_id" ]; then
        rm -f "$WALL_DIR/active"
    fi
    _res 0 "已删除壁纸 #$_id"
}

# ---------------- 系统管理 ----------------

api_sys_power() {
    _body=$(_read_body)
    _act=$(_jstr "$_body" action)
    case "$_act" in
        reboot|poweroff) ;;
        *) _err 1001 "action 必须是 reboot 或 poweroff"; return 0 ;; esac

    _cmd=/sbin/reboot
    [ "$_act" = "poweroff" ] && _cmd=/sbin/poweroff
    [ -x "$_cmd" ] || { _err 1002 "$_cmd 不存在"; return 0; }

    printf 'Content-Type: application/json; charset=utf-8\r\n'
    printf 'Cache-Control: no-store\r\n\r\n'
    if [ "$_act" = "reboot" ]; then
        printf '%s' '{"Code":0,"Error":"","Data":{"ok":true,"msg":"设备正在重启，请等待 1~2 分钟"}}'
    else
        printf '%s' '{"Code":0,"Error":"","Data":{"ok":true,"msg":"设备正在关机"}}'
    fi
    # 必须脱离 httpd 的进程组，否则响应还没发完就被回收
    setsid sh -c "sleep 2; $_cmd" >/dev/null 2>&1 &
    return 0
}

# 恢复出厂：只清本程序与 connman 的「设置」，绝不碰 /mnt/data 里的用户数据
api_sys_reset() {
    _body=$(_read_body)
    _confirm=$(_jbool "$_body" confirm)
    [ "$_confirm" = "true" ] || { _err 1001 "未确认（confirm 必须为 true）"; return 0; }

    _did=""
    [ -f /home/root/fyapp/fyapp.conf ] && { rm -f /home/root/fyapp/fyapp.conf; _did="${_did}fyapp.conf " ; }
    # ★ 复位后补回 led_owner=self：不补则 led_update() 首行判断永假，全部指示灯永久熄灭，
    #   且 Web/面板没有写这个键的入口，用户无法自救（实测踩坑）。
    # 显式写默认SSID/密码：避免 fallback 到 connman 残留(实测重启被写回)
    # ★ 默认 SSID = SZ + 串号后6位(-5G)，密码 12345678 —— 与原厂一致
    _SN=$(sed -n "s/.*androidboot.serialno=//p" /proc/cmdline | cut -d" " -f1 | tail -c 7)
    _DEFSSID="SZ${_SN}-5G"
    [ -n "$_SN" ] || _DEFSSID="SZ-MiFi"
    printf "led_owner=self\nhotspot_ssid=$_DEFSSID\nhotspot_pass=12345678\n" >> /home/root/fyapp/fyapp.conf 2>/dev/null
    _did="$_did led_owner=self "
    [ -f /home/root/fyapp/tasks.conf ] && { rm -f /home/root/fyapp/tasks.conf; _did="${_did}定时任务 "; }
    [ -f "$TRAFFIC_INI" ] && { sed -n 's/^liuliang=.*/liuliang=0/p' "$TRAFFIC_INI" > /tmp/.devcg_rst.$$ 2>/dev/null; cat /tmp/.devcg_rst.$$ > "$TRAFFIC_INI"; rm -f /tmp/.devcg_rst.$$; _did="${_did}流量限额 "; }
    # ★ WiFi 恢复出厂设置：SSID/密码/信道/频段恢复原厂值。
    #   面板改过的 SSID/密码存在 hostapd conf 里，删 fyapp.conf 不会复位它们。
    [ -f /mnt/data/hostapd_compat.conf ] && { printf 'interface=wlan0
ctrl_interface=/mnt/data
ssid=SZ421682-5G
hw_mode=any
channel=0
chanlist=36-48 149-165
country_code=CN
auth_algs=1
driver=nl80211
wme_enabled=1
wpa=2
wpa_passphrase=12345678
ieee80211n=1
ieee80211ac=1
ieee80211ax=1
vht_oper_chwidth=1
he_oper_chwidth=1
he_basic_mcs_nss_set=65530
he_twt_required=0
he_su_beamformee=1
vht_capab=[SHORT-GI-40][VHT40+][SHORT-GI-80][MAX-A-MPDU-LEN-EXP7]
ht_capab=[SHORT-GI-20][SHORT-GI-40][HT40+]
rsn_pairwise=CCMP
beacon_int=100
acs_num_scans=5
max_num_sta=32
ignore_broadcast_ssid=0
macaddr_acl=0
deny_mac_file=/var/lib/wifi/hostapd.deny
' > /mnt/data/hostapd_compat.conf; _did="$_did WiFi(hostapd_compat.conf) "; }
    [ -f /mnt/data/hostapd_2g.conf ] && { printf 'interface=wlan0
ctrl_interface=/mnt/data
#bridge=br0
ssid=SZ421682-5G
hw_mode=any
channel=0
chanlist=1-11
country_code=CN
auth_algs=1
driver=nl80211
wme_enabled=1
wpa=2
wpa_passphrase=12345678
ieee80211n=1
ieee80211ac=1
ieee80211ax=1
#ieee80211w=2
#vht_oper_chwidth=1
#vht_oper_centr_freq_seg0_idx=42
#vht_oper_centr_freq_seg1_idx=58
#he_oper_chwidth=1
#he_oper_centr_freq_seg0_idx=42
#he_oper_centr_freq_seg1_idx=58
he_basic_mcs_nss_set=65530
he_twt_required=0
#he_su_beamformer=1
he_su_beamformee=1
vht_capab=[SHORT-GI-40][VHT40+][MAX-A-MPDU-LEN-EXP7]
ht_capab=[SHORT-GI-20][SHORT-GI-40][HT40+]
#wpa_key_mgmt=SAE
#wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
beacon_int=100
acs_num_scans=5
force_40mhz=1
' > /mnt/data/hostapd_2g.conf; _did="$_did WiFi(hostapd_2g.conf) "; }
    # ★ 原厂 fyapp 的 WiFi 配置真源：/mnt/data/fy/config/wificfg。
    #   面板改的 SSID/密码写在这里，不重置就永远保留改过的值（实测）。
    #   ⚠️ 必须同时清 wificfg.bak —— 原厂 fyapp 开机时从 .bak 恢复主配置，
    #      只清主文件重启后 SSID 会被写回（实测踩坑）。
    #   原厂默认 ssid/pwd 为空，这里清空 2.4G/5G 的 ssid/pwd，其它字段保留。
    for _wcf in /mnt/data/fy/config/wificfg /mnt/data/fy/config/wificfg.bak; do
        [ -f "$_wcf" ] || continue
        for _k in cfg_wifi2_ssid cfg_wifi2_pwd cfg_wifi5_ssid cfg_wifi5_pwd cfg_wifi_defssid cfg_wifi_defpwd; do
            sed -i "s#^${_k}|2|.*#${_k}|2|#" "$_wcf" 2>/dev/null
        done
        _did="$_did 原厂WiFi($_wcf 的 SSID/密码) "
    done
    # ★ connman settings 是 SSID/密码的最终源头（hs_legacy 从这里读 Tethering.Identifier）。
    #   不清这里，即使 fyapp.conf/wificfg 都清了，hotspot_ssid() 的 fallback 仍会读到旧 SSID。
    #   清空 Identifier/Passphrase 让 hotspot_ssid() 回落到硬编码默认 SZ-MiFi/12345678。
    #   ⚠️ connman 启动时从 settings.<profile> 副本恢复 Identifier，
    #      只清主 settings 不够 —— 重启后会被副本写回（实测）。全部一起清。
    for _cs in /var/lib/connman/settings /var/lib/connman/settings.*; do
        [ -f "$_cs" ] || continue
        sed -i "s#^Tethering.Identifier=.*#Tethering.Identifier=#" "$_cs" 2>/dev/null
        sed -i "s#^Tethering.Passphrase=.*#Tethering.Passphrase=#" "$_cs" 2>/dev/null
        sed -i "s#^Tethering.Channel=.*#Tethering.Channel=0#" "$_cs" 2>/dev/null
        sed -i "s#^Tethering.5gChannel=.*#Tethering.5gChannel=0#" "$_cs" 2>/dev/null
    done
    _did="$_did connman(SSID/密码) "
    # ★ 最终源头：原厂 fyapp 的 wifiinfo 快照（带空格格式 TetheringIdentifier = xxx），
    #   开机时从这里恢复 connman 对象；不清它重启后 SSID 又被写回（实测）。
    [ -f /mnt/data/fy/config/wifiinfo ] && {
        sed -i "s#^[[:space:]]*TetheringIdentifier[[:space:]]*=.*#  TetheringIdentifier = #" /mnt/data/fy/config/wifiinfo 2>/dev/null
        sed -i "s#^[[:space:]]*TetheringPassphrase[[:space:]]*=.*#  TetheringPassphrase = #" /mnt/data/fy/config/wifiinfo 2>/dev/null
        _did="$_did wifiinfo(SSID/密码) "
    }
    # ★★ 2026-12-23 方案 A：connman 的名单文件由 connmanctl 维护（带两行 # 注释头），
    #   直接 `: >` 会丢注释头且内存 ACL 未同步（下次 connmanctl 操作又会把旧 MAC 写回）。
    #   connman 模式逐条 connmanctl 移除并保留注释头；旧 hostapd 模式保持原样清空。
    if _wifi_cm_mode; then
        for _af in deny accept; do
            _tf=/var/lib/wifi/hostapd.$_af
            [ -f "$_tf" ] || continue
            if [ "$_af" = "deny" ]; then _cm_ctl TetheringAclMode 0 >/dev/null 2>&1; else _cm_ctl TetheringAclMode 1 >/dev/null 2>&1; fi
            while IFS= read -r _al || [ -n "$_al" ]; do
                case "$_al" in ''|\#*) continue ;; esac
                _am=${_al%% *}; _am=$(printf '%s' "$_am" | tr 'A-Z' 'a-z')
                case "$_am" in ??:??:??:??:??:??) ;; *) continue ;; esac
                if [ "$_af" = "deny" ]; then _cm_ctl BlackListRemove "$_am" >/dev/null 2>&1
                else _cm_ctl WhiteListRemove "$_am" >/dev/null 2>&1; fi
            done < "$_tf"
            # 兜底：仅保留 # 注释行（若 connman 未清干净）
            sed -i '/^#/!d' "$_tf" 2>/dev/null
            [ "$_af" = "deny" ] && _did="${_did}黑名单 " || _did="${_did}白名单 "
        done
        # 复位后 ACL 模式回到出厂默认 blacklist（上面为删 accept 临时切过 whitelist）
        _cm_ctl TetheringAclMode 0 >/dev/null 2>&1
    else
        [ -f /var/lib/wifi/hostapd.deny ] && { : > /var/lib/wifi/hostapd.deny; _did="${_did}黑名单 "; }
        [ -f /var/lib/wifi/hostapd.accept ] && { : > /var/lib/wifi/hostapd.accept; _did="${_did}白名单 "; }
    fi
    # 热点配置（SSID/密码/频段/信道/带宽/最大连接数/ACL/DHCP 池）全部存在 fyapp.conf，
    # 上面删掉 fyapp.conf 即已复位，无需再动 connman。
    _did="${_did}DHCP/热点配置 "

    rm -rf /mnt/data/fyapp/wall 2>/dev/null
    rm -f /tmp/fyapp_ng_blocked

    printf 'Content-Type: application/json; charset=utf-8\r\n'
    printf 'Cache-Control: no-store\r\n\r\n'
    printf '%s' "{\"Code\":0,\"Error\":\"\",\"Data\":{\"ok\":true,\"msg\":\"已恢复默认设置（$_did）；/mnt/data 用户数据未动。设备即将重启\"}}"
    setsid sh -c 'sleep 3; /sbin/reboot' >/dev/null 2>&1 &
    return 0
}

# ---------------- 短信（SMS） ----------------
# 接收/删除路径：本机 oFono 无 org.ofono.Sms 接口（不当 SMS agent，不会抓入站、也不经
#   MessageManager 暴露收件）；且经 org.ofono.Modem.SendAtcmd(atcmd) 读/删 CMGL/CMGD 会被
#   rild 的 CIAT 拦截并挂死 oFono 的 AT 会话。故【接收/删除一律走直连原始串口】
#   /dev/stty_lteN（sms_read.sh，同 ims_sms.sh 旁路 rild 的办法，加锁+单次短持+少用）。
# 发送路径：仍走 oFono MessageManager.SendMessage（已验证可用，参考 sms_sz50.c）。
# 存储前提：设备侧 CNMI 必须设为 mt=1（AT+CNMI=3,1,0,1,0）让入站短信落盘，否则 CMGL 读不到；
#   该设置已在启动脚本固化（见 rc 启动挂载点：fyapp 启动 / rc5.d 旁挂）。
# 字段分隔用 \037（unit separator）：_jesc 会把它从文本正文里剥掉，故正文不会含此分隔符。

# 短信能力探测：有活动卡槽即视为可用（收发分别走串口/ofono）
_sms_cap() {
    _slot=$(_act_slot)
    case "$_slot" in 1|2) echo at ;; *) echo none ;; esac
}

# 判断某槽是否插卡（避免对空槽开串口）
# 注：dbus 回包里 `string "Present"` 与 `variant boolean true` 分两行，
# 直接 awk 取 $2 只会得到 "Present" 而永远拿不到 true → 必须用 _dbus_prop（它会 getline 取下一行）。
_sim_present() {
    _p=$(_dbus_prop "$(_ril_of "$1")" org.ofono.SimManager Present)
    [ "$_p" = "true" ] && echo 1 || echo 0
}

# 确保入站短信落盘：CNMI 设 mt=1（AT+CNMI=3,1,0,1,0）。best-effort，失败忽略。
# 这样即使设备重启回到默认 mt=2，首次打开短信页也会把落盘模式纠正回来。
_sms_ensure_cnmi() {
    for _sl in 1 2; do
        _ril=$(_ril_of "$_sl")
        _dbus "$_ril" org.ofono.Modem.SendAtcmd string:"AT+CNMI=3,1,0,1,0" >/dev/null 2>&1
    done
}

# 列短信：读所有【已插卡】槽（直连串口，避免空槽开串口），合并
_sms_list_serial() {
    _sms_ensure_cnmi
    for _sl in 1 2; do
        [ "$(_sim_present "$_sl")" = 1 ] || continue
        sh /webui/sms_read.sh "$_sl" 2>/dev/null
    done
}

api_get_sms() {
    _slot=$(_act_slot)
    case "$_slot" in 1|2) ;; *) _err 1010 "无活动卡槽（设备未插卡或双槽皆空）"; return 0 ;; esac
    _raw=$(_sms_list_serial)
    _arr=""
    _tmp=/tmp/.devcg_sms.$$
    printf '%s\n' "$_raw" > "$_tmp"
    while IFS=$(printf '\037') read -r _id _box _st _peer _txt _tm _slot2; do
        [ -n "$_id" ] || continue
        # 只接受槽号合法的数据行；任何诊断/残缺行直接丢弃，避免变成假短信
        case "$_slot2" in 1|2) ;; *) continue ;; esac
        _o="{\"Index\":\"$(_jesc "$_id")\",\"Box\":\"$(_jesc "$_box")\",\"State\":\"$(_jesc "$_st")\",\"Peer\":\"$(_jesc "$_peer")\",\"Text\":\"$(_jesc "$_txt")\",\"Time\":\"$(_jesc "$_tm")\",\"Slot\":$(_jesc "$_slot2")}"
        if [ -z "$_arr" ]; then _arr="$_o"; else _arr="$_arr,$_o"; fi
    done < "$_tmp"
    rm -f "$_tmp"
    _ok "{\"Slot\":$_slot,\"Cap\":\"at\",\"Messages\":[$_arr]}"
}

api_sms_send() {
    _body=$(_read_body)
    _to=$(_jstr "$_body" to | tr -d ' \t')
    _text=$(_jstr "$_body" text)
    [ -n "$_to" ] || { _err 1001 "缺少接收号码"; return 0; }
    [ -n "$_text" ] || { _err 1001 "缺少短信内容"; return 0; }
    case "$_to" in
        +*) ;;
        *[!0-9]*) _err 1001 "号码只能是数字，可带 + 国家码"; return 0 ;;
    esac
    [ ${#_text} -le 1000 ] || { _err 1001 "单条短信过长（上限 1000 字）"; return 0; }
    _slot=$(_act_slot)
    case "$_slot" in 1|2) ;; *) _err 1010 "无活动卡槽，无法发送"; return 0 ;; esac
    # 发送走 oFono（已验证可用）；如 oFono 不可用则报不支持（AT+CMGS 旁路后续可加）。
    _ril=$(_ril_of "$_slot")
    _r=$(_dbus_t 30000 "$_ril" org.ofono.MessageManager.SendMessage string:"$_to" string:"$_text" 2>/dev/null)
    case "$_r" in
        *Error*) _res 1 "发送失败（modem 返回：$(_jesc "$_r" | tr '\n' ' ')）" ;;
        *)       _res 0 "已提交发送（通过 oFono）" ;;
    esac
}

api_sms_delete() {
    _body=$(_read_body)
    _idx=$(_jstr "$_body" index | tr -d ' \t')
    _dslot=$(_jstr "$_body" slot | tr -d ' \t')
    [ -n "$_idx" ] || { _err 1001 "缺少 index"; return 0; }
    case "$_dslot" in 1|2) ;; *) _dslot=$(_act_slot) ;; esac
    case "$_dslot" in 1|2) ;; *) _err 1010 "无活动卡槽，无法删除"; return 0 ;; esac
    _n=$(printf '%s' "$_idx" | tr -dc '0-9')
    [ -n "$_n" ] || { _err 1001 "index 必须是数字"; return 0; }
    _out=$(sh /webui/sms_read.sh del "$_dslot" "$_n" 2>/dev/null)
    case "$_out" in
        ok)        _res 0 "已删除（通过串口 AT+CMGD）" ;;
        smsdel:*)  _err 1013 "删除失败：$(_jesc "$_out")" ;;
        *)         _res 1 "删除失败：$(_jesc "$_out" | tr '\n' ' ')" ;;
    esac
}

# ---------------- 短信转发 ----------------
# 配置: /home/root/fyapp/smsfwd.conf  enabled / target_type(sms|http) / target
# 守护: /home/root/fyapp/smsfwd.sh（init.d 开机拉起，收到短信后按配置转发）
SMSFWD_CONF=/home/root/fyapp/smsfwd.conf

api_get_smsfwd() {
    _en=$(sed -n 's/^enabled=//p' "$SMSFWD_CONF" 2>/dev/null | tail -n 1 | tr -d '\r')
    _tt=$(sed -n 's/^target_type=//p' "$SMSFWD_CONF" 2>/dev/null | tail -n 1 | tr -d '\r')
    _tg=$(sed -n 's/^target=//p' "$SMSFWD_CONF" 2>/dev/null | tail -n 1 | tr -d '\r')
    [ -n "$_en" ] || _en=0
    [ -n "$_tt" ] || _tt=sms
    _ok "{\"Enabled\":$_en,\"TargetType\":\"$(_jesc "$_tt")\",\"Target\":\"$(_jesc "$_tg")\"}"
}

api_set_smsfwd() {
    _body=$(_read_body)
    _en=$(_jnum "$_body" enabled)
    _tt=$(_jstr "$_body" target_type | tr -d ' \t')
    _tg=$(_jstr "$_body" target | tr -d ' \t\r')
    case "$_en" in 0|1) ;; *) _en=0 ;; esac
    case "$_tt" in sms|http) ;; *) _err 1001 "target_type 必须是 sms 或 http"; return 0 ;; esac
    case "$_tt" in
        sms)
            case "$_tg" in
                +*) ;;
                *[!0-9]*) _err 1001 "手机号只能是数字，可带 + 国家码"; return 0 ;;
            esac
            ;;
        http)
            case "$_tg" in
                http://*|https://*) ;;
                *) _err 1001 "HTTP 目标必须是 http:// 或 https:// 开头的完整 URL"; return 0 ;;
            esac
            ;;
    esac
    {
        echo "# 短信转发配置（api/set/smsfwd 写入）"
        echo "enabled=$_en"
        echo "target_type=$_tt"
        echo "target=$_tg"
    } > "$SMSFWD_CONF"
    _res 0 "已保存短信转发配置（$([ "$_en" = 1 ] && echo 已启用 || echo 已关闭)，目标类型=$_tt）"
}

# ---------------- 云控 / 流量上报 ----------------
# 配置: /home/root/fyapp/cloud.conf  cloud_url / device_token
# 上报逻辑复用 lib/cloud.sh 的 cloud_report（POST STATE_JSON 到 cloud_url/api/ingest）
CLOUD_CONF=/home/root/fyapp/cloud.conf
_cloud_get() { sed -n "s/^[[:space:]]*$1[[:space:]]*=//p" "$CLOUD_CONF" 2>/dev/null | tail -n 1 | tr -d '\r'; }

api_get_cloud() {
    _u=$(_cloud_get cloud_url)
    _t=$(_cloud_get device_token)
    _cfg=0; [ -n "$_u" ] && _cfg=1
    _mask=""
    [ -n "$_t" ] && _mask="$(printf '%s' "$_t" | cut -c1-4)****$(printf '%s' "$_t" | rev | cut -c1-4 | rev)"
    _ok "{\"Configured\":$_cfg,\"Url\":\"$(_jesc "$_u")\",\"TokenMask\":\"$(_jesc "$_mask")\",\"HasToken\":$([ -n "$_t" ] && echo 1 || echo 0)}"
}

api_set_cloud() {
    _body=$(_read_body)
    _u=$(_jstr "$_body" url | tr -d ' \t\r')
    _t=$(_jstr "$_body" token | tr -d ' \t\r')
    case "$_u" in
        http://*|https://*) ;;
        *) _err 1001 "云控地址必须是 http:// 或 https:// 开头的完整 URL"; return 0 ;;
    esac
    # 令牌留空则不修改（前端已设置过、出于安全不回显）
    [ -z "$_t" ] && _t=$(_cloud_get device_token)
    [ -f "$CLOUD_CONF" ] || : > "$CLOUD_CONF"
    _set_cloud_k() {
        _k=$1; _v=$2
        if grep -qE "^[[:space:]]*$_k[[:space:]]*=" "$CLOUD_CONF" 2>/dev/null; then
            sed -i "s|^[[:space:]]*$_k[[:space:]]*=.*|$_k=$_v|" "$CLOUD_CONF"
        else
            [ -n "$(tail -c 1 "$CLOUD_CONF" 2>/dev/null)" ] && printf '\n' >> "$CLOUD_CONF"
            printf '%s=%s\n' "$_k" "$_v" >> "$CLOUD_CONF"
        fi
    }
    _set_cloud_k cloud_url "$_u"
    _set_cloud_k device_token "$_t"
    _res 0 "已保存云控配置（地址 + 设备令牌）"
}

api_cloud_report() {
    _r=$(FYAPP_HOME=/home/root/fyapp STATE_JSON=/tmp/fyapp_state.json sh -c \
        '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/cloud.sh; cloud_report; echo "FAIL=$CLOUD_FAIL"' 2>&1)
    _fail=$(printf '%s' "$_r" | sed -n 's/^FAIL=//p' | sed -n '1p')
    case "$_fail" in
        ''|0) _res 0 "已触发上报（云控地址可达即上报成功）" ;;
        *)    _res 1 "上报失败：云控地址不可达或被拒绝（详见设备日志）" ;;
    esac
}

# ---------------- 路由 ----------------

# 邻区表实时刷新：带 &fresh=1 就跳过 20s 缓存，本次强制重扫
case "$QUERY_STRING" in
    *p=api/get/cell/scan*fresh=1*) CELL_FRESH=1 ;;
esac

# ---------------- 常驻采集入口（由 fyapp 守护进程调用，不是 CGI 请求） ----------------

# 把某个只读接口强制重算一遍并落盘（api_* 函数自己会写快照），stdout 丢弃。
# 同一路采集还没跑完就跳过这一拍：AT 偶尔卡住时不会越堆越多。
if [ "$CGI_MODE" = 0 ] && [ "$1" = "__collect" ]; then
    COLL_FORCE=1
    _ck=$2
    _cl="/tmp/.devcg_coll_$_ck.pid"
    _cp=$(cat "$_cl" 2>/dev/null)
    if [ -n "$_cp" ] && [ "$_cp" != "$$" ] && kill -0 "$_cp" 2>/dev/null; then
        exit 0
    fi
    printf '%s' "$$" > "$_cl"
    case "$_ck" in
        net) api_network ;;
        sim) api_get_sim ;;
        sys) api_get_sys ;;
        *)   rm -f "$_cl"; exit 1 ;;
    esac >/dev/null 2>&1
    rm -f "$_cl"
    exit 0
fi

# 每次 CGI 请求把当前时间写进 REQ_STAMP：fyapp 守护进程据此判断「最近有人用」，
# 没人用就完全不采集。必须写 epoch 而不是 touch —— touch 出来的是 0 字节空文件，
# 读到的最近请求时间就是空，采集器会把「有人用」误判成「没人用」永远不采（已踩坑）。
if [ "$CGI_MODE" = 1 ]; then
    _epoch_nowv; printf '%s' "$_EPOCH" > "$REQ_STAMP" 2>/dev/null
fi

case "$QUERY_STRING" in
    *p=api/get/sysinfo*)         api_sysinfo ;;
    *p=api/get/network*)         api_network ;;
    *p=api/update/sources*)     api_update_sources ;;
    *p=api/update/checkresult*)  api_update_checkresult ;;
    *p=api/update/check*)        api_update_check ;;
    *p=api/update/apply*)        api_update_apply ;;
    *p=api/update/rollback*)     api_update_rollback ;;
    *p=api/update/status*)       api_update_status ;;
    *p=api/exec/atcmd*)          api_atcmd ;;
    *p=api/get/band/info*)       api_band_info ;;
    *p=api/set/band/lock*)       api_band_lock ;;
    *p=api/set/band/cleanlock*)  api_band_cleanlock ;;
    *p=api/set/mem/clean*)       api_mem_clean ;;
    *p=api/get/siminfo*)         api_siminfo ;;
    *p=api/get/state*)           api_get_state ;;
    *p=api/get/cpu*)             api_get_cpu ;;
    *p=api/get/sys*)             api_get_sys ;;
    *p=api/get/sim*)             api_get_sim ;;
    *p=api/set/sim/switch*)      api_set_sim_switch ;;
    *p=api/set/sim/flight*)      api_set_sim_flight ;;
    *p=api/set/imei*)            api_set_imei ;;
    *p=api/set/netmode*)         api_set_netmode ;;
    *p=api/get/cell/scan*)       api_cell_scan ;;
    *p=api/set/cell/lock*)       api_cell_lock ;;
    *p=api/set/cell/unlock*)     api_cell_unlock ;;
    *p=api/wifi/info*)           api_wifi_info ;;
    *p=api/wifi/onoff*)          api_wifi_onoff ;;
    *p=api/wifi/setall*)         api_wifi_setall ;;
    *p=api/wifi/set*)            api_wifi_set ;;
    *p=api/wifi/mode*)           api_wifi_mode ;;
    *p=api/wifi/channel*)        api_wifi_channel ;;
    *p=api/wifi/hidden*)         api_wifi_hidden ;;
    *p=api/clients/kick*)        api_clients_op kick ;;
    *p=api/clients/block*)       api_clients_op block ;;
    *p=api/clients/unblock*)     api_clients_op unblock ;;
    *p=api/clients/allow*)       api_clients_op allow ;;
    *p=api/clients/unallow*)     api_clients_op unallow ;;
    *p=api/clients/acl*)         api_clients_op acl ;;
    *p=api/clients/max*)         api_clients_op max ;;
    *p=api/traffic/get*)         api_traffic_get ;;
    *p=api/traffic/set*)         api_traffic_set ;;
    *p=api/traffic/reset*)       api_traffic_reset ;;
    *p=api/task/list*)           api_task_list ;;
    *p=api/task/set*)            api_task_save ;;
    *p=api/task/del*)            api_task_del ;;
    *p=api/netenhance/get*)      api_netenhance_get ;;
    *p=api/netenhance/dns*)      api_netenhance_dns ;;
    *p=api/netenhance/v6*)       api_netenhance_v6 ;;
    *p=api/netenhance/adupdate*) api_netenhance_adupdate ;;
    *p=api/netenhance/adprogress*) api_netenhance_adprogress ;;
    *p=api/netenhance/adreset*)  api_netenhance_adreset ;;
    *p=api/netenhance/adlevel*)  api_netenhance_adlevel ;;
    *p=api/netenhance/ad*)       api_netenhance_ad ;;
    *p=api/ttyd/get*)            api_ttyd_get ;;
    *p=api/ttyd/set*)            api_ttyd_set ;;
    *p=api/apn/list*)            api_apn_list ;;
    *p=api/apn/select*)          api_apn_select ;;
    *p=api/apn/create*)          api_apn_create ;;
    *p=api/apn/delete*)          api_apn_delete ;;
    *p=api/apn/get*)             api_apn_get ;;
    *p=api/apn/set*)             api_apn_set ;;
    *p=api/apn/reset*)           api_apn_reset ;;
    *p=api/dhcp/get*)            api_dhcp_get ;;
    *p=api/dhcp/set*)            api_dhcp_set ;;
    *p=api/wall/img*)            api_wall_img ;;
    *p=api/wall/list*)           api_wall_list ;;
    *p=api/wall/upload*)         api_wall_upload ;;
    *p=api/wall/active*)         api_wall_active ;;
    *p=api/wall/del*)            api_wall_del ;;
    *p=api/wall/theme*)          api_wall_theme ;;
    *p=api/wall/alpha*)          api_wall_alpha ;;
    *p=api/sys/power*)           api_sys_power ;;
    *p=api/sys/reset*)           api_sys_reset ;;
    *p=api/set/batt*)            api_set_batt ;;
    *p=api/get/smsfwd*)          api_get_smsfwd ;;
    *p=api/set/smsfwd*)          api_set_smsfwd ;;
    *p=api/get/sms*)             api_get_sms ;;
    *p=api/set/sms/send*)        api_sms_send ;;
    *p=api/set/sms/delete*)      api_sms_delete ;;
    *p=api/cloud/status*)        api_get_cloud ;;
    *p=api/cloud/set*)           api_set_cloud ;;
    *p=api/cloud/report*)        api_cloud_report ;;
    *) _err 404 "未知接口: $(_jesc "$QUERY_STRING")" ;;
esac

# ★ 2026-12-17：所有写操作（POST，含 WiFi/APN/锁频/锁小区/网络模式/任务/壁纸…）
#   统一在响应返回后失效服务端读缓存并异步补采状态快照，解决「改完数据 Web 仍是
#   上一拍旧值、手动刷新才更新」。GET 只读接口不走这里。
if [ "$CGI_MODE" = 1 ] && [ "$REQUEST_METHOD" = "POST" ]; then
    _all_cache_drop
    _state_refresh_bg
fi
