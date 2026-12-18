#!/bin/sh
# web.sh —— 原厂高级后台（192.168.0.1）静态 + CGI 服务
# 依赖: common.sh
#
# 背景：
#   设备原本由原厂 fyapp 在 80 端口托管 /webui（layui 后台：SIM/频段/流量/充电/系统），
#   fyapp 被本程序替换后 80 端口无人监听，192.168.0.1 就打不开了。
#   本模块用设备自带的 /webui/busybox-aarch64 托管同一份 /webui 目录，
#   静态页面与 CGI 都照常工作，不需要把 fyapp 重新跑起来。
#
# 平台事实（本机实测，勿凭经验改）：
#   1. /bin/busybox 没有 httpd，只有 /webui/busybox-aarch64 带 httpd
#   2. /webui/cgi-bin/traffic.cgi 是自带 ELF，busybox httpd 会直接 exec 它，
#      实测 POST action=get_battery 能返回真实电池数据
#   3. 原厂在 8080 端口另跑了一个「展锐高级后台」（/home/root/8080/8080）提供
#      AT 指令 / 温度 / 基站 / 锁频，该进程已停用并备份到 backup/sp8080，
#      其功能由 /webui/cgi-bin/dev.cgi 在 80 端口上接管（返回体格式保持一致）
#   4. 192.168.0.1 就是 tether 桥地址；busybox httpd 监听 0.0.0.0

WEB_DOCROOT=/webui
WEB_BUSYBOX=$WEB_DOCROOT/busybox-aarch64
WEB_PORT=80
WEB_MSG=""

# 高级后台所在地址（tether 桥地址）
web_ip() {
    _w_ip=$(ip -4 addr show "$(tether_if)" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
    [ -n "$_w_ip" ] || _w_ip=192.168.0.1
    echo "$_w_ip"
}

web_is_up() {
    netstat -ltn 2>/dev/null | grep -q "[:.]$WEB_PORT "
}

# 我方 httpd 的 pid（用 cmdline 精确匹配，避免误杀别的 busybox）
web_pids() {
    for _p in /proc/[0-9]*; do
        [ -r "$_p/cmdline" ] || continue
        _w_c=$(tr '\0' ' ' < "$_p/cmdline" 2>/dev/null)
        case "$_w_c" in
            *busybox-aarch64*httpd*) echo "${_p#/proc/}" ;;
        esac
    done
}

# 设备数据接口（dev.cgi）是否可用
web_api_up() {
    curl -s -m 3 -o /dev/null "http://127.0.0.1/cgi-bin/dev.cgi?p=api/get/sysinfo" 2>/dev/null
}

web_start() {
    if web_is_up; then
        conf_set web_autostart 1
        WEB_MSG="高级后台已在运行 (http://$(web_ip):$WEB_PORT/)"
        return 0
    fi
    if [ ! -x "$WEB_BUSYBOX" ]; then
        WEB_MSG="找不到可用的 httpd: $WEB_BUSYBOX"
        return 1
    fi
    if [ ! -f "$WEB_DOCROOT/index.html" ]; then
        WEB_MSG="找不到后台页面目录: $WEB_DOCROOT"
        return 1
    fi

    setsid "$WEB_BUSYBOX" httpd -p "$WEB_PORT" -h "$WEB_DOCROOT" >/dev/null 2>&1

    _w_i=0
    while [ "$_w_i" -lt 50 ]; do
        web_is_up && break
        sleep 0.1
        _w_i=$((_w_i + 1))
    done

    if web_is_up; then
        conf_set web_autostart 1
        logi "高级后台已在 $WEB_PORT 端口启动"
        WEB_MSG="高级后台已启动 (http://$(web_ip):$WEB_PORT/)"
        return 0
    fi
    WEB_MSG="高级后台启动失败"
    return 1
}

web_stop() {
    if ! web_is_up; then
        conf_set web_autostart 0
        WEB_MSG="高级后台未在运行"
        return 0
    fi

    for _w_p in $(web_pids); do
        kill "$_w_p" 2>/dev/null
    done

    _w_i=0
    while [ "$_w_i" -lt 5 ]; do
        web_is_up || break
        sleep 1
        _w_i=$((_w_i + 1))
    done

    if web_is_up; then
        WEB_MSG="高级后台停止失败，仍在运行"
        return 1
    fi

    conf_set web_autostart 0
    logi "高级后台已停止"
    WEB_MSG="高级后台已停止，并停用自动启动"
    return 0
}

web_restart() {
    web_stop >/dev/null 2>&1
    web_start
}

# 主循环钩子：掉线自愈，并保持开机后自动拉起
web_ensure() {
    [ "$(conf_get web_autostart)" = "0" ] && return 0
    web_is_up && return 0
    web_start >/dev/null 2>&1
    web_is_up || logw "${WEB_MSG:-高级后台拉起失败}"
    return 0
}

web_status() {
    if web_is_up; then
        echo "高级后台: 运行中  http://$(web_ip):$WEB_PORT/"
    else
        echo "高级后台: 未运行"
    fi
    if [ "$(conf_get web_autostart)" = "0" ]; then
        echo "自动启动: 否"
    else
        echo "自动启动: 是"
    fi
    echo "页面目录: $WEB_DOCROOT"
    echo "服务程序: $WEB_BUSYBOX"
    if [ -x "$WEB_DOCROOT/cgi-bin/traffic.cgi" ]; then
        echo "CGI 接口: $WEB_DOCROOT/cgi-bin/traffic.cgi"
    fi
    if [ -x "$WEB_DOCROOT/cgi-bin/dev.cgi" ]; then
        if web_api_up; then
            echo "数据接口: http://$(web_ip)/cgi-bin/dev.cgi（正常）"
        else
            echo "数据接口: http://$(web_ip)/cgi-bin/dev.cgi（无响应）"
        fi
    else
        echo "数据接口: 未部署 dev.cgi"
    fi
}

# ---------------- 只读接口的常驻采集 ----------------
# 面板每次轮询都要现算 network/sim/sys（最贵的 network 冷算 194 fork、sim 270 fork、
# sys 140 fork），本机只有 2 个核，实测面板开着就会把 CGI 排到客户端上去。
# 改成：CGI 请求只 cat 快照（约 1 次 fork），快照由这里按节拍驱动
#   dev.cgi __collect <kind>
# 强制重算（会跳过缓存读，见 dev.cgi 的 COLL_FORCE）。
#
# 关键约束：设备可能连着好几天没人打开面板，绝不能无条件定时采集——
# CGI 每次请求会 touch $WEB_REQ_STAMP，这里只在「最近 WEB_IDLE_MAX 秒内有人用过」
# 时才采；没人用就一拍都不采，空闲 CPU 与改造前一致（实测空闲 7% 左右）。
WEB_CGI=/webui/cgi-bin/dev.cgi
WEB_REQ_STAMP=/tmp/.devcg_lastreq
WEB_IDLE_MAX=20

web_collect() {
    [ -x "$WEB_CGI" ] || return 0
    _wc_ts=$(cat "$WEB_REQ_STAMP" 2>/dev/null)
    [ -n "$_wc_ts" ] || return 0
    case "$_wc_ts" in *[!0-9]*) return 0 ;; esac
    [ $(( $(date +%s) - _wc_ts )) -le "$WEB_IDLE_MAX" ] || return 0

    # 后台跑，不拖住 led/hotspot 巡检；同类采集还在跑就由 dev.cgi 自己的
    # pid 锁跳过这一拍，不会越堆越多（实测 busybox ash 会回收这些子进程，不留僵尸）
    setsid "$WEB_CGI" __collect "$1" >/dev/null 2>&1 &
    return 0
}

web_cli() {
    case "$1" in
        status)  web_status ;;
        start)   web_start;  echo "$WEB_MSG" ;;
        stop)    web_stop;   echo "$WEB_MSG" ;;
        restart) web_restart; echo "$WEB_MSG" ;;
        *)
            echo "用法: fyapp web {status|start|stop|restart}"
            return 1
            ;;
    esac
}