#!/bin/sh
# task.sh —— 定时任务（阶段8）
# 依赖: common.sh（cloud.sh 可选，用于流量上报）
#
# 平台事实：本机 busybox 没有 crond，也没有 at，所以调度靠自带主循环 tick 实现：
#   主循环 5s 一拍，task_tick 每 60s 被调用一次，比对当前 HH:MM 与任务表。
# 任务表 /home/root/fyapp/tasks.conf，每行一条，'#' 开头为注释，格式：
#   <类型>|<HH:MM>|<启用 0/1>|<负载>|<星期>
# 类型：
#   shutdown  定时关机（/sbin/poweroff）
#   reboot    定时重启（/sbin/reboot）
#   report    定时流量上报（调 cloud_report，把当前状态立即上报一次）
#   cmd       自定义指令，负载以 AT/at 开头走 atcmd，其余交给 sh -c
# 星期（第 5 字段，可选）：
#   *         每天（缺省 / 老任务无此字段也按每天处理）
#   1-7 逗号列表，1=周一…7=周日，例如 1,3,5 = 周一/周三/周五；1-5 = 工作日
# 调度判据：当前 HH:MM 命中 且 当前星期(1-7)落在任务星期集合内 才执行。
#
# 同一天同一分钟只执行一次：/tmp/.fyapp_task_stamp 记录 "YYYYMMDDHHMM"。

TASK_CONF=$FYAPP_HOME/tasks.conf
TASK_STAMP=/tmp/.fyapp_task_stamp
TASK_MSG=""

TASK_TYPES="shutdown reboot report cmd"

# 本模块要能脱离 state.sh 单独被加载（dev.cgi 就是这么用的），
# 所以自己带一份 JSON 转义，别指望 state.sh 里的那个。
_jesc() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\r\n'
}

# ---------------- 读写 ----------------

task_valid_type() {
    for _t in $TASK_TYPES; do
        [ "$_t" = "$1" ] && return 0
    done
    return 1
}

# HH:MM 合法性
task_valid_time() {
    printf '%s' "$1" | grep -qE '^([01][0-9]|2[0-3]):[0-5][0-9]$'
}

# 星期合法性：* 或 1-7 的逗号列表（允许重复/乱序，task_norm_days 负责归一化）
task_valid_days() {
    [ "$1" = "*" ] && return 0
    printf '%s' "$1" | grep -qE '^[1-7](,[1-7])*$' || return 1
    return 0
}

# 星期归一化：去重 + 按 1-7 升序 + 7 天全选时压成 *。入参非法段会被跳过。
task_norm_days() {
    _in="$1"
    _out=""
    for _n in $(printf '%s' "$_in" | tr ',' ' '); do
        case "$_n" in [1-7]) ;; *) continue ;; esac
        case "$_out" in *"$_n,"*) continue ;; esac
        _out="$_out$_n,"
    done
    _out=$(printf '%s' "$_out" | tr ',' '\n' | grep -v '^$' | sort -n | tr '\n' ',')
    _out="${_out%,}"
    _cnt=$(printf '%s' "$_out" | tr ',' '\n' | grep -c .)
    if [ "${_cnt:-0}" = 7 ]; then
        printf '*'
    else
        printf '%s' "$_out"
    fi
}

# 输出任务表 JSON（数组），编号与 task_del 一致：只数有效行，注释不计
task_list() {
    _o=""
    _i=0
    if [ -f "$TASK_CONF" ]; then
        while IFS='|' read -r _t _tm _en _pay _days; do
            case "$_t" in ''|'#'*|' '*|$'\t'*) continue ;; esac
            task_valid_type "$_t" || continue
            _i=$((_i + 1))
            _pay=$(printf '%s' "$_pay" | tr -d '\r')
            _days=$(printf '%s' "$_days" | tr -d '\r')
            [ -z "$_days" ] && _days='*'
            _o="$_o{\"id\":$_i,\"type\":\"$_t\",\"time\":\"$_tm\",\"enabled\":${_en:-0},\"payload\":\"$(_jesc "$_pay")\",\"days\":\"$_days\"},"
        done < "$TASK_CONF"
    fi
    printf '[%s]' "${_o%,}"
}

# 整表重写（面板提交的就是全量任务列表）
# 入参：多行文本，每行 "type|HH:MM|0/1|payload[|days]"，days 缺省按 *
task_save() {
    # 入参来自 "$(cat ...)" 时末尾换行会被命令替换吃掉，最后一行就变成
    # 「没有换行符的末行」——while read 会因 EOF 返回非 0 而跳过它，
    # 表现就是少存一条。这里统一补一个换行。
    _t=/tmp/.fyapp_task.$$
    printf '%s\n' "$1" | tr -d '\r' > "$_t" 2>/dev/null
    _n=0
    _bad=""
    while IFS='|' read -r _ty _tm _en _pay _days; do
        case "$_ty" in ''|'#'*|' '*|$'\t'*) continue ;; esac
        task_valid_type "$_ty" || { _bad="未知任务类型 $_ty"; continue; }
        task_valid_time "$_tm" || { _bad="时间格式无效 $_tm（应为 HH:MM）"; continue; }
        case "$_en" in 0|1) ;; *) _en=0 ;; esac
        case "$_days" in ''|'*') ;; *) task_valid_days "$_days" || { _bad="星期格式无效 $_days（应为 1-7 逗号列表或 *）"; continue; } ;; esac
        _n=$((_n + 1))
    done < "$_t"
    rm -f "$_t"

    [ -n "$_bad" ] && { TASK_MSG=$_bad; return 1; }

    _o=/tmp/.fyapp_task.out.$$
    : > "$_o"
    printf '# 定时任务表：<类型>|<HH:MM>|<启用 0/1>|<负载>|<星期>\n' >> "$_o"
    printf '# 类型: shutdown=定时关机 reboot=定时重启 report=定时流量上报 cmd=自定义指令\n' >> "$_o"
    printf '# 星期: * 每天; 1-7 逗号列表(1=周一..7=周日), 如 1,3,5=周一三五 1-5=工作日\n' >> "$_o"
    printf '%s\n' "$1" | tr -d '\r' | while IFS='|' read -r _ty _tm _en _pay _days; do
        case "$_ty" in ''|'#'*|' '*|$'\t'*) continue ;; esac
        task_valid_type "$_ty" || continue
        task_valid_time "$_tm" || continue
        case "$_en" in 0|1) ;; *) _en=0 ;; esac
        case "$_days" in ''|'*') _days='*' ;; *) _days=$(task_norm_days "$_days") ;; esac
        printf '%s|%s|%s|%s|%s\n' "$_ty" "$_tm" "$_en" "$(printf '%s' "$_pay" | tr -d '\r')" "$_days" >> "$_o"
    done
    cat "$_o" > "$TASK_CONF"
    rm -f "$_o"

    TASK_MSG="已保存 $_n 条任务"
    return 0
}

# 删除第 N 条（按任务表里的有效行序）
task_del() {
    case "$1" in ''|*[!0-9]*) TASK_MSG="任务编号无效"; return 1 ;; esac
    [ -f "$TASK_CONF" ] || { TASK_MSG="任务表为空"; return 1; }

    _o=/tmp/.fyapp_task.d.$$
    _i=0
    _found=0
    while IFS= read -r _line; do
        case "$_line" in
            ''|'#'*) printf '%s\n' "$_line" >> "$_o"; continue ;;
        esac
        _i=$((_i + 1))
        if [ "$_i" = "$1" ]; then
            _found=1
            continue
        fi
        printf '%s\n' "$_line" >> "$_o"
    done < "$TASK_CONF"
    cat "$_o" > "$TASK_CONF"
    rm -f "$_o"

    [ "$_found" = "1" ] || { TASK_MSG="没有编号为 $1 的任务"; return 1; }
    TASK_MSG="已删除任务 #$1"
    return 0
}

# ---------------- 执行 ----------------

task_run_cmd() {
    case "$1" in
        AT*|at*) _atcmd_task "$1" ;;
        *)       sh -c "$1" >/dev/null 2>&1 ;;
    esac
}

# 和 state.sh 里同名函数一样：带 5s 超时，避免卡死主循环
# 轮询粒度 0.1s（atcmd 实测 16ms 返回，1s 粒度每次白等 1 秒）
_atcmd_task() {
    _o=/tmp/.fyapp_task_at.$$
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

task_exec() {
    case "$1" in
        shutdown)
            logi "定时任务：关机"
            sleep 2
            /sbin/poweroff
            ;;
        reboot)
            logi "定时任务：重启"
            sleep 2
            /sbin/reboot
            ;;
        report)
            logi "定时任务：流量上报"
            if command -v cloud_report >/dev/null 2>&1; then
                cloud_report >/dev/null 2>&1
            else
                logw "cloud 模块未加载，跳过上报"
            fi
            ;;
        cmd)
            logi "定时任务：执行指令 [$2]"
            task_run_cmd "$2"
            ;;
    esac
}

# 主循环调用：每分钟最多检查一次
task_tick() {
    [ -f "$TASK_CONF" ] || return 0

    _now=$(date +%H:%M)
    _dow=$(date +%u)   # 1=周一 .. 7=周日
    _key=$(date +%Y%m%d)$_now
    [ "$(cat "$TASK_STAMP" 2>/dev/null)" = "$_key" ] && return 0
    printf '%s' "$_key" > "$TASK_STAMP" 2>/dev/null

    while IFS='|' read -r _t _tm _en _pay _days; do
        case "$_t" in ''|'#'*) continue ;; esac
        [ "$_en" = "1" ] || continue
        [ "$_tm" = "$_now" ] || continue
        case "$_days" in
            ''|'*') ;;
            *) printf ',%s,' "$_days" | grep -q ",$_dow," || continue ;;
        esac
        _pay=$(printf '%s' "$_pay" | tr -d '\r')
        task_exec "$_t" "$_pay"
    done < "$TASK_CONF"
}

# ---------------- 命令行 ----------------
# fyapp task list                  列出任务
# fyapp task run <编号>            立刻执行某条任务
task_cli() {
    case "$1" in
        list)
            task_list
            echo
            ;;
        run)
            case "$2" in ''|*[!0-9]*) echo "用法: fyapp task run <编号>"; return 1 ;; esac
            _i=0
            while IFS='|' read -r _t _tm _en _pay _days; do
                case "$_t" in ''|'#'*) continue ;; esac
                _i=$((_i + 1))
                [ "$_i" = "$2" ] || continue
                task_exec "$_t" "$(printf '%s' "$_pay" | tr -d '\r')"
                echo "已执行任务 #$2 ($_t)"
                return 0
            done < "$TASK_CONF"
            echo "没有编号为 $2 的任务"
            return 1
            ;;
        *)
            echo "用法: fyapp task {list|run <编号>}"
            ;;
    esac
}