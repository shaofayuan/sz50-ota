#!/bin/sh
# 云控上报与远程指令执行
# 依赖: common.sh state.sh net.sh
# 配置: $FYAPP_HOME/cloud.conf （电脑端自动写入）
#   cloud_url=http://192.168.0.200:8099
#   device_token=xxxxx
#
# 通道: 设备 --USB RNDIS 直连--> 电脑云控服务，不经过 4G，不消耗流量

CLOUD_CONF=$FYAPP_HOME/cloud.conf
CLOUD_FAIL=0
CLOUD_SKIP=0

_cloud_conf_get() {
    _v=$(sed -n "s/^$1=//p" "$CLOUD_CONF" 2>/dev/null | tail -n 1 | tr -d '\r')
    [ -n "$_v" ] || _v=$(conf_get "$1")
    printf '%s' "$_v"
}

cloud_url() { _cloud_conf_get cloud_url; }
cloud_token() { _cloud_conf_get device_token; }

# 设备身份：与 state.sh 共用 $FYAPP_HOME/device_id 缓存（SoC 硬件序列号）
# 正常由主循环里 state_collect 先算好，这里只做兜底
cloud_device_id() {
    if [ -z "$DEV_ID" ] && command -v state_ident >/dev/null 2>&1; then
        state_ident
    fi
    if [ -z "$DEV_ID" ]; then
        DEV_ID=$(sed -n 's/^id=//p' "$FYAPP_HOME/device_id" 2>/dev/null | head -n 1 | tr -d '\r')
    fi
    [ -n "$DEV_ID" ] || DEV_ID=$(hostname 2>/dev/null)
    [ -n "$DEV_ID" ] || DEV_ID=unknown
    printf '%s' "$DEV_ID"
}

# 向服务端回传一条指令结果
cloud_send_result() {
    _u=$(cloud_url)
    _t=$(cloud_token)
    [ -n "$_u" ] && [ -n "$_t" ] || return 0

    printf 'ID=%s\nSTATUS=%s\nMSG=%s\n' "$1" "$2" "$3" | \
        curl -s -m 8 --connect-timeout 3 \
             -X POST -H "X-Device-Token: $_t" \
             --data-binary @- \
             "$_u/api/result" >/dev/null 2>&1

    logi "指令 $1 回传: $2 - $3"
}

# 热点开关/SSID/密码/信道/隐藏 均由 lib/hotspot.sh 提供，此处不再重复实现

# 远程灯控
#   auto          退出手动模式，交回自动灯效
#   off           全部熄灭（进入手动模式）
#   <node>        指定灯常亮
#   <node>:0|1    指定灯置值
#   <node>:blink  指定灯闪烁
LED_CLI_MSG=""
cloud_set_led() {
    _m=$1
    [ -n "$_m" ] || return 1

    case "$_m" in
        auto)
            rm -f "$LED_TEST_FLAG"
            LED_CLI_MSG="已交回自动灯效"
            return 0
            ;;
        off)
            touch "$LED_TEST_FLAG"
            led_off_all
            LED_CLI_MSG="全部熄灭（手动模式）"
            return 0
            ;;
    esac

    _node=${_m%%:*}
    _val=${_m#*:}
    [ "$_val" = "$_m" ] && _val=1

    case "$_node" in
        lte_green|lte_red|nr_green|nr_red|vbat_green|vbat_red|wifi_green|wifi_red) ;;
        *) return 1 ;;
    esac

    touch "$LED_TEST_FLAG"
    if [ "$_val" = "blink" ]; then
        led_blink "$_node" 500 500
        LED_CLI_MSG="$_node 闪烁（手动模式）"
    else
        led_solid "$_node" "$_val"
        LED_CLI_MSG="$_node = $_val（手动模式）"
    fi
    return 0
}

# 执行一条指令
cloud_exec() {
    _cid=$1
    _act=$2
    _st=done
    _msg=""

    case "$_act" in
        net_repair)
            net_ensure
            _msg="转发规则已校验"
            ;;
        collect_now)
            state_collect
            _msg="状态已重新采集"
            ;;
        hotspot_restart)
            if command -v hotspot_restart >/dev/null 2>&1 && hotspot_restart; then
                _msg="热点已重启"
            else
                _st=failed
                _msg="热点重启失败"
            fi
            ;;
        hotspot_on)
            if command -v hotspot_on >/dev/null 2>&1 && hotspot_on; then
                _msg="$HS_MSG"
            else
                _st=failed
                _msg="${HS_MSG:-热点模块未加载}"
            fi
            ;;
        hotspot_off)
            if command -v hotspot_off >/dev/null 2>&1 && hotspot_off; then
                _msg="$HS_MSG"
            else
                _st=failed
                _msg="${HS_MSG:-热点模块未加载}"
            fi
            ;;
        set_hidden)
            if ! command -v hotspot_set_hidden >/dev/null 2>&1; then
                _st=failed
                _msg="热点模块未加载"
            elif hotspot_set_hidden "$_mode"; then
                _msg="$HS_MSG"
            else
                _st=failed
                _msg="$HS_MSG"
            fi
            ;;
        log_tail)
            _msg=$(tail -n 15 "$FYAPP_LOG" 2>/dev/null | tr '\n' '|')
            [ -n "$_msg" ] || _msg="日志为空"
            ;;
        set_hotspot)
            if ! command -v hotspot_set_ssid_pass >/dev/null 2>&1; then
                _st=failed
                _msg="热点模块未加载"
            elif hotspot_set_ssid_pass "$_ssid" "$_pass"; then
                _msg="$HS_MSG"
            else
                _st=failed
                _msg="$HS_MSG"
            fi
            ;;
        set_max_stations)
            if ! command -v clients_set_max >/dev/null 2>&1; then
                _st=failed
                _msg="客户端模块未加载"
            elif clients_set_max "$_max"; then
                _msg="$CL_MSG"
            else
                _st=failed
                _msg="$CL_MSG"
            fi
            ;;
        kick_client)
            if ! command -v client_kick >/dev/null 2>&1; then
                _st=failed
                _msg="客户端模块未加载"
            elif client_kick "$_mac"; then
                _msg="$CL_MSG"
            else
                _st=failed
                _msg="$CL_MSG"
            fi
            ;;
        block_client)
            if ! command -v client_block >/dev/null 2>&1; then
                _st=failed
                _msg="客户端模块未加载"
            elif client_block "$_mac"; then
                _msg="$CL_MSG"
            else
                _st=failed
                _msg="$CL_MSG"
            fi
            ;;
        unblock_client)
            if ! command -v client_unblock >/dev/null 2>&1; then
                _st=failed
                _msg="客户端模块未加载"
            elif client_unblock "$_mac"; then
                _msg="$CL_MSG"
            else
                _st=failed
                _msg="$CL_MSG"
            fi
            ;;
        allow_client)
            if ! command -v client_allow >/dev/null 2>&1; then
                _st=failed
                _msg="客户端模块未加载"
            elif client_allow "$_mac"; then
                _msg="$CL_MSG"
            else
                _st=failed
                _msg="$CL_MSG"
            fi
            ;;
        unallow_client)
            if ! command -v client_unallow >/dev/null 2>&1; then
                _st=failed
                _msg="客户端模块未加载"
            elif client_unallow "$_mac"; then
                _msg="$CL_MSG"
            else
                _st=failed
                _msg="$CL_MSG"
            fi
            ;;
        set_acl_mode)
            if ! command -v clients_set_acl_mode >/dev/null 2>&1; then
                _st=failed
                _msg="客户端模块未加载"
            elif clients_set_acl_mode "$_mode"; then
                _msg="$CL_MSG"
            else
                _st=failed
                _msg="$CL_MSG"
            fi
            ;;
        set_channel)
            if ! command -v hotspot_set_channel >/dev/null 2>&1; then
                _st=failed
                _msg="热点模块未加载"
            elif hotspot_set_channel "$_ch"; then
                _msg="$HS_MSG"
            else
                _st=failed
                _msg="$HS_MSG"
            fi
            ;;
        set_led)
            if ! command -v led_solid >/dev/null 2>&1; then
                _st=failed
                _msg="灯控模块未加载"
            elif cloud_set_led "$_mode"; then
                _msg="$LED_CLI_MSG"
            else
                _st=failed
                _msg="灯控参数无效: [$_mode]"
            fi
            ;;
        reboot)
            cloud_send_result "$_cid" done "设备即将重启"
            logw "收到远程重启指令"
            sync
            reboot
            return 0
            ;;
        *)
            _st=failed
            _msg="未知指令 $_act"
            ;;
    esac

    cloud_send_result "$_cid" "$_st" "$_msg"
}

# 解析服务端下发的 KV 文本指令块
cloud_parse() {
    _id=""
    _action=""
    _ssid=""
    _pass=""
    _max=""
    _ch=""
    _mode=""
    _mac=""

    while IFS= read -r _line; do
        case "$_line" in
            END)
                [ -n "$_action" ] && cloud_exec "$_id" "$_action"
                _id=""; _action=""; _ssid=""; _pass=""; _max=""; _ch=""; _mode=""; _mac=""
                ;;
            ID=*)     _id=${_line#ID=} ;;
            ACTION=*) _action=${_line#ACTION=} ;;
            SSID=*)   _ssid=${_line#SSID=} ;;
            PASS=*)   _pass=${_line#PASS=} ;;
            MAX=*)    _max=${_line#MAX=} ;;
            CHANNEL=*) _ch=${_line#CHANNEL=} ;;
            MODE=*)   _mode=${_line#MODE=} ;;
            MAC=*)    _mac=${_line#MAC=} ;;
        esac
    done <<EOF
$1
EOF
}

# 主入口：上报状态 + 取回指令
cloud_report() {
    _u=$(cloud_url)
    _t=$(cloud_token)
    [ -n "$_u" ] || return 0
    [ -n "$_t" ] || return 0
    [ -f "$STATE_JSON" ] || return 0

    # 连续失败后退避：3 次失败起，每 4 次调用才真实重试一次
    if [ "$CLOUD_FAIL" -ge 3 ]; then
        CLOUD_SKIP=$((CLOUD_SKIP + 1))
        [ $((CLOUD_SKIP % 4)) -ne 0 ] && return 0
    fi

    _resp=$(curl -s -m 8 --connect-timeout 3 \
                 -X POST \
                 -H "Content-Type: application/json" \
                 -H "X-Device-Token: $_t" \
                 -H "X-Device-Id: $(cloud_device_id)" \
                 --data-binary "@$STATE_JSON" \
                 "$_u/api/ingest" 2>/dev/null)

    if [ $? -ne 0 ]; then
        CLOUD_FAIL=$((CLOUD_FAIL + 1))
        [ "$CLOUD_FAIL" -eq 1 ] && logw "云控上报失败 ($_u)"
        return 0
    fi

    # 服务端以 200 返回 ok:false（例如 JSON 被拒），只看 curl 退出码会静默失败
    case "$_resp" in
        *'"ok": false'*|*'"ok":false'*)
            CLOUD_FAIL=$((CLOUD_FAIL + 1))
            [ "$CLOUD_FAIL" -eq 1 ] && logw "云控拒绝上报: [$_resp]"
            return 0
            ;;
    esac

    if [ "$CLOUD_FAIL" -ge 3 ]; then
        logi "云控已恢复"
    fi
    CLOUD_FAIL=0
    CLOUD_SKIP=0

    [ -n "$_resp" ] && cloud_parse "$_resp"
    return 0
}

cloud_report_status() {
    echo "云控地址: $(cloud_url)"
    echo "设备令牌: $(cloud_token)"
    echo "设备标识: $(cloud_device_id)"
    echo "设备 IMEI: $DEV_IMEI"
    echo "连续失败: $CLOUD_FAIL"
}