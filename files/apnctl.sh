#!/bin/sh
# apnctl.sh —— APN 设置（通过 ofono dbus 读写数据卡的 internet context）
#
# ofono 的 APN 存在 ConnectionContext 属性里，重启后由 ofono 持久化；
# 但一旦刷机/NV 重置会丢失，所以本模块额外把配置存一份到配置文件，
# 由 pdp_ensure 在拨号前回填（已有机制，本脚本扩展了认证字段）。
#
# 配置项（apn.conf，key=value）：
#   apn_name     = cmnet              APN 名称
#   apn_user     =                    用户名（可空）
#   apn_pass     =                    密码（可空）
#   apn_auth     = none|pap|chap       认证方式
#   apn_auto     = 0|1                 1=自动从卡读取(不覆盖)
#
# 2026-12-15 创建

APN_CONF=/mnt/data/apn.conf
APN_DBUS="dbus-send --system --print-reply --dest=org.ofono"

# 找数据卡 context：优先 GetDataCard，回退遍历 ril_0/ril_1 的 internet context
_apn_ctx() {
    _dc=$($APN_DBUS / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | head -n1)
    case "$_dc" in /ril_0|/ril_1) ;; *) _dc=/ril_0 ;; esac
    for _c in "$_dc/context1" "$_dc/context2" "$_dc/context3" "$_dc/context4"; do
        _ty=$($APN_DBUS "$_c" org.ofono.ConnectionContext.GetProperties 2>/dev/null \
            | sed -n '/string "Type"/{n;s/.*string "\(.*\)".*/\1/p;}')
        [ "$_ty" = "internet" ] && { echo "$_c"; return 0; }
    done
    echo "$_dc/context1"
}

# 读 context 某属性的值（ofono GetProperties 输出 key 行 + variant value 行）
_apn_get_prop() {
    $APN_DBUS "$1" org.ofono.ConnectionContext.GetProperties 2>/dev/null \
        | sed -n "/string \"$2\"/{n;s/.*string \"\(.*\)\".*/\1/p;}" | head -n1
}

# 写 context 属性
_apn_set_prop() {
    $APN_DBUS "$1" org.ofono.ConnectionContext.SetProperty \
        string:"$2" variant:string:"$3" >/dev/null 2>&1
}

_apn_conf_get() {
    sed -n "s/^[[:space:]]*$1[[:space:]]*=//p" "$APN_CONF" 2>/dev/null | tail -n1 | tr -d '\r'
}
_apn_conf_set() {
    _k=$1; _v=$2
    [ -f "$APN_CONF" ] || : > "$APN_CONF"
    if grep -q "^$_k=" "$APN_CONF" 2>/dev/null; then
        sed -i "s|^$_k=.*|$_k=$_v|" "$APN_CONF"
    else
        printf '%s=%s\n' "$_k" "$_v" >> "$APN_CONF"
    fi
}

# 读当前生效 APN（JSON）
apn_get() {
    _ctx=$(_apn_ctx)
    # ★ 2026-12-16：context不存在时(重启/切卡/ofono未重建)从 apn.conf 兜底
    if ! $APN_DBUS "$_ctx" org.ofono.ConnectionContext.GetProperties >/dev/null 2>&1; then
        _fb_name=$(_apn_conf_get apn_name)
        _fb_user=$(_apn_conf_get apn_user)
        _fb_pass=$(_apn_conf_get apn_pass)
        _fb_auth=$(_apn_conf_get apn_auth)
        [ -n "$_fb_auth" ] || _fb_auth=none
        _rec=$(apn_auto_detect 2>/dev/null)
        printf '{"Context":"%s","Name":"%s","User":"%s","Pass":"%s","Auth":"%s","Type":"internet","Active":false,"Recommended":"%s"}' \
            "$_ctx" "$_fb_name" "$_fb_user" "$_fb_pass" "$_fb_auth" "$_rec"
        return 0
    fi
    _name=$(_apn_get_prop "$_ctx" AccessPointName)
    _user=$(_apn_get_prop "$_ctx" Username)
    _pass=$(_apn_get_prop "$_ctx" Password)
    _auth=$(_apn_get_prop "$_ctx" AuthenticationMethod)
    _type=$(_apn_get_prop "$_ctx" Type)
    _active=$( $APN_DBUS "$_ctx" org.ofono.ConnectionContext.GetProperties 2>/dev/null \
        | sed -n '/string "Active"/{n;s/.*boolean \(true\|false\).*/\1/p;}' | head -n1)
    [ -n "$_auth" ] || _auth=none
    [ -n "$_active" ] || _active=false
    # ★ 读到真实APN时顺便持久化到 apn.conf，供 context 丢失时兜底
    [ -n "$_name" ] && {
        _apn_conf_set apn_name "$_name"
        _apn_conf_set apn_user "$_user"
        _apn_conf_set apn_pass "$_pass"
        _apn_conf_set apn_auth "$_auth"
    }
    # ★ 2026-12-16：附运营商推荐APN，供面板在APN为空时提示(广电卡cbnet等)
    _rec=$(apn_auto_detect 2>/dev/null)
    printf '{"Context":"%s","Name":"%s","User":"%s","Pass":"%s","Auth":"%s","Type":"%s","Active":%s,"Recommended":"%s"}' \
        "$_ctx" "$_name" "$_user" "$_pass" "$_auth" "$_type" \
        "$([ "$_active" = true ] && echo true || echo false)" "$_rec"
}

# 写 APN（参数：$1 name $2 user $3 pass $4 auth）
apn_set() {
    _name=$1; _user=$2; _pass=$3; _auth=$4
    case "$_auth" in none|pap|chap) ;; *) _auth=none ;; esac
    [ -n "$_name" ] || return 1
    _ctx=$(_apn_ctx)
    # 先存配置（供 pdp_ensure 持久化回填）
    _apn_conf_set apn_name "$_name"
    _apn_conf_set apn_user "$_user"
    _apn_conf_set apn_pass "$_pass"
    _apn_conf_set apn_auth "$_auth"
    _apn_conf_set apn_auto 0
    # 同步写 ofono
    _apn_set_prop "$_ctx" AccessPointName "$_name" || return 1
    _apn_set_prop "$_ctx" Username "$_user"
    _apn_set_prop "$_ctx" Password "$_pass"
    _apn_set_prop "$_ctx" AuthenticationMethod "$_auth"
    # 兼容旧路径：pdp_apn.conf 只存 APN 名
    printf '%s\n' "$_name" > /mnt/data/pdp_apn.conf 2>/dev/null
    return 0
}

# 恢复默认 APN（cmnet，无认证）
apn_reset() {
    apn_set cmnet "" "" none
}

# pdp_ensure 增强版：若配置里有认证信息且 ofono 当前不一致，则回填
# （net.sh 的 pdp_ensure 已有 APN 名回填，这里补认证字段）
apn_restore_auth() {
    _ctx=$(_apn_ctx)
    _u=$(_apn_conf_get apn_user)
    _p=$(_apn_conf_get apn_pass)
    _a=$(_apn_conf_get apn_auth)
    [ -n "$_a" ] || _a=none
    _cu=$(_apn_get_prop "$_ctx" Username)
    _ca=$(_apn_get_prop "$_ctx" AuthenticationMethod)
    [ "$_cu" != "$_u" ] && _apn_set_prop "$_ctx" Username "$_u"
    [ "$_ca" != "$_a" ] && _apn_set_prop "$_ctx" AuthenticationMethod "$_a"
    return 0
}

# ===== 多接入点管理（选择/新建，2026-12-15）=====

# 列出所有 context（JSON数组）
# 每个: {Id,Name,Apn,User,Auth,Proto,Active,Type}
apn_list() {
    _dc=$($APN_DBUS / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | head -n1)
    case "$_dc" in /ril_0|/ril_1) ;; *) _dc=/ril_0 ;; esac
    # ★ 用 GetContexts 列真实存在的context（编号可能不连续：删掉2后变1,3,4...）
    _ctxs=$($APN_DBUS "$_dc" org.ofono.ConnectionManager.GetContexts 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path ".*\/context\([0-9]*\)"$/\1/p')
    # ★ 2026-12-16：无context时用 apn.conf 构造槽位1，保证APN界面可用
    _fb_name=$(_apn_conf_get apn_name)
    if [ -z "$_ctxs" ] && [ -n "$_fb_name" ]; then
        _fb_user=$(_apn_conf_get apn_user)
        _fb_auth=$(_apn_conf_get apn_auth)
        _fb_proto=$(_apn_conf_get apn_proto)
        [ -n "$_fb_auth" ] || _fb_auth=none
        [ -n "$_fb_proto" ] || _fb_proto=IP
        printf '[{"Id":1,"Name":"%s","Apn":"%s","User":"%s","Auth":"%s","Proto":"%s","Active":false,"Type":"internet"}]' \
            "$_fb_name" "$_fb_name" "$_fb_user" "$_fb_auth" "$_fb_proto"
        return 0
    fi
    printf '['
    _first=1
    for _id in $_ctxs; do
        _c="$_dc/context$_id"
        _props=$($APN_DBUS "$_c" org.ofono.ConnectionContext.GetProperties 2>/dev/null)
        [ -z "$_props" ] && continue
        _apn=$(printf '%s' "$_props" | sed -n '/string "AccessPointName"/{n;s/.*string "\(.*\)".*/\1/p;}' | head -n1)
        _name=$(printf '%s' "$_props" | sed -n '/string "Name"/{n;s/.*string "\(.*\)".*/\1/p;}' | head -n1)
        _user=$(printf '%s' "$_props" | sed -n '/string "Username"/{n;s/.*string "\(.*\)".*/\1/p;}' | head -n1)
        _auth=$(printf '%s' "$_props" | sed -n '/string "AuthenticationMethod"/{n;s/.*string "\(.*\)".*/\1/p;}' | head -n1)
        _proto=$(printf '%s' "$_props" | sed -n '/string "Protocol"/{n;s/.*string "\(.*\)".*/\1/p;}' | head -n1)
        _type=$(printf '%s' "$_props" | sed -n '/string "Type"/{n;s/.*string "\(.*\)".*/\1/p;}' | head -n1)
        _act=$(printf '%s' "$_props" | sed -n '/string "Active"/{n;s/.*boolean \(true\|false\).*/\1/p;}' | head -n1)
        [ -z "$_auth" ] && _auth=none
        [ -z "$_proto" ] && _proto=IP
        [ -z "$_type" ] && _type=internet
        [ "$_first" = 1 ] || printf ','
        printf '{"Id":%s,"Name":"%s","Apn":"%s","User":"%s","Auth":"%s","Proto":"%s","Active":%s,"Type":"%s"}' \
            "$_id" "$_name" "$_apn" "$_user" "$_auth" "$_proto" \
            "$([ "$_act" = true ] && echo true || echo false)" "$_type"
        _first=0
    done
    printf ']'
}

# 选择接入点：把指定context设为Active，其他设为false
# 返回前先写配置持久化，随后由守护重建承载
apn_select() {
    _id=$1
    case "$_id" in 1|2|3|4|5|6|7|8|9|10) ;; *) return 1 ;; esac
    _dc=$($APN_DBUS / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | head -n1)
    case "$_dc" in /ril_0|/ril_1) ;; *) _dc=/ril_0 ;; esac
    _target="$_dc/context$_id"
    # 验证目标context真实存在
    $APN_DBUS "$_target" org.ofono.ConnectionContext.GetProperties >/dev/null 2>&1 || return 1
    # ★ 先关所有真实context的Active（用GetContexts，不猜编号）
    _ctxs=$($APN_DBUS "$_dc" org.ofono.ConnectionManager.GetContexts 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p')
    for _c in $_ctxs; do
        [ "$_c" = "$_target" ] && continue
        $APN_DBUS "$_c" org.ofono.ConnectionContext.SetProperty \
            string:Active variant:boolean:false >/dev/null 2>&1
    done
    sleep 1
    # 激活目标
    $APN_DBUS "$_target" org.ofono.ConnectionContext.SetProperty \
        string:Active variant:boolean:true >/dev/null 2>&1 || return 1
    # 持久化
    _selapn=$(_apn_get_prop "$_target" AccessPointName)
    _apn_conf_set apn_name "$_selapn"
    printf '%s\n' "$_selapn" > /mnt/data/pdp_apn.conf 2>/dev/null
    return 0
}

# 新建接入点：写入指定context槽（参数 id name apn user pass auth proto type）
apn_create() {
    _id=$1; _name=$2; _apn=$3; _user=$4; _pass=$5; _auth=$6; _proto=$7; _type=$8
    [ -n "$_apn" ] || return 1
    case "$_auth" in none|pap|chap) ;; *) _auth=none ;; esac
    case "$_proto" in IP|IPv6|IPV4V6|dual) ;; *) _proto=IP ;; esac
    [ -n "$_type" ] || _type=internet
    _dc=$($APN_DBUS / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | head -n1)
    case "$_dc" in /ril_0|/ril_1) ;; *) _dc=/ril_0 ;; esac
    _c="$_dc/context$_id"
    # ★ 2026-12-16: 目标context不存在时用 ofono AddContext 创建
    #   AddContext(string:type) -> object path；老机 ofono 支持此方法。
    if ! $APN_DBUS "$_c" org.ofono.ConnectionContext.GetProperties >/dev/null 2>&1; then
        _newpath=$($APN_DBUS "$_dc" org.ofono.ConnectionManager.AddContext \
            string:"$_type" 2>/dev/null \
            | sed -n 's/^[[:space:]]*object path "\([^"]*\)"$/\1/p' | head -n1)
        [ -n "$_newpath" ] || return 1
        _c="$_newpath"
    fi
    _apn_set_prop "$_c" Name "$_name" || return 1
    _apn_set_prop "$_c" AccessPointName "$_apn" || return 1
    _apn_set_prop "$_c" Username "$_user"
    _apn_set_prop "$_c" Password "$_pass"
    _apn_set_prop "$_c" AuthenticationMethod "$_auth"
    _apn_set_prop "$_c" Protocol "$_proto"
    _apn_set_prop "$_c" Type "$_type"
    return 0
}

# 删除接入点：清空指定context的APN(设为不可用)
apn_delete() {
    _id=$1
    case "$_id" in 1|2|3|4|5|6|7|8|9|10) ;; *) return 1 ;; esac
    [ "$_id" = 1 ] && return 1    # 主数据context不允许删除
    _dc=$($APN_DBUS / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/^[[:space:]]*object path "\(.*\)"$/\1/p' | head -n1)
    case "$_dc" in /ril_0|/ril_1) ;; *) _dc=/ril_0 ;; esac
    _c="$_dc/context$_id"
    $APN_DBUS "$_c" org.ofono.ConnectionContext.SetProperty \
        string:Active variant:boolean:false >/dev/null 2>&1
    # objpath 类型真正删除context（ofono会自动补一个空槽）
    $APN_DBUS "$_dc" org.ofono.ConnectionManager.RemoveContext \
        objpath:"$_c" >/dev/null 2>&1
    return $?
}

# ★ 2026-12-16：按 SIM 运营商自动推断默认 APN（远程刷机发现广电卡无默认APN没网）。
#   优先级由高到低：pdp_apn.conf → apn.conf 的 apn_name → 按 IMSI 推断。
#   IMSI 前5位 = MCCMNC：46015广电→cbnet / 46011,46003电信→ctnet /
#   46001,46006联通→3gnet / 46000,46002,46007,46008,46013移动→cmnet。
apn_auto_detect() {
    # 已保存的优先
    _a=$(cat /mnt/data/pdp_apn.conf 2>/dev/null | tr -d '\r\n ')
    [ -n "$_a" ] && { printf '%s' "$_a"; return 0; }
    _a=$(_apn_conf_get apn_name 2>/dev/null)
    [ -n "$_a" ] && { printf '%s' "$_a"; return 0; }
    # 数据卡 IMSI
    _ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
        | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n1)
    case "$_ril" in /ril_0|/ril_1) ;; *) _ril=/ril_0 ;; esac
    _imsi=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" \
        org.ofono.SimManager.GetProperties 2>/dev/null \
        | grep -A1 'SubscriberIdentity' | sed -n 's/.*"\([0-9]\{5,\}\)".*/\1/p' | head -n1)
    case "$_imsi" in
        46015*)  _a=cbnet ;;
        46011*|46003*|46005*) _a=ctnet ;;
        46001*|46006*|46009*) _a=3gnet ;;
        46000*|46002*|46004*|46007*|46008*|46013*|46014*) _a=cmnet ;;
        *)       _a=cmnet ;;
    esac
    printf '%s' "$_a"
}
