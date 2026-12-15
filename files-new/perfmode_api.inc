# perfmode_api.inc —— 由 dev.cgi 在路由前 source，提供 perfmode 两个 API
# 独立于 dev.cgi 主文件，避免 Python 生成 shell 时的转义问题

api_get_perfmode() {
    _r=$(FYAPP_HOME=/home/root/fyapp /bin/sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/perfmode.sh; perf_mode_status' 2>/dev/null)
    # perf_mode_status 返回裸 {"Mode":...}，_ok 会自动包 Code/Error/Data
    case "$_r" in
        "{"*) _ok "$_r" ;;
        *)    _ok '{"Mode":"balanced","Governor":"unknown","TableMd5":""}' ;;
    esac
}

api_set_perfmode() {
    _body=$(_read_body)
    case "$_body" in
        *performance*) _m=performance ;;
        *balanced*)    _m=balanced ;;
        *powersave*)   _m=powersave ;;
        *) _err 1001 "invalid mode"; return 0 ;;
    esac
    # deep=true 走深度层(功率表重载断网10s)，否则只即时层(CPU+iw+SPPWS，不断网)
    case "$_body" in
        *'"deep"'*:*true*) _fn=perf_mode_apply_deep; _msg="mode switched (deep), WiFi reconnects" ;;
        *)                _fn=perf_mode_apply;     _msg="mode switched instantly" ;;
    esac
    FYAPP_HOME=/home/root/fyapp /bin/sh -c '. /home/root/fyapp/lib/common.sh; . /home/root/fyapp/lib/perfmode.sh; "$1" "$2"' sh "$_fn" "$_m" >/dev/null 2>&1
    _ok "{\"ok\":true,\"Mode\":\"$_m\",\"msg\":\"$_msg\"}"
}
