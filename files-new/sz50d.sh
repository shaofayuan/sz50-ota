#!/bin/sh
# sz50d.sh —— WiFi6 新机(20250923/AIC8800D80) 完全接管守护 v2
# 彻底替代原厂 fyapp（去云控）：驱动/hostapd/网桥/LED/状态/面板全由我方控制。
# 保留 ofono/connman 仅作 modem + DHCP 基础设施（非云控，工作正常）。
#
# 铁律：本脚本命令行不能含 "fyapp" 字样 —— 原厂 v510 用 ps|grep fyapp 判活。
#       虽然我们禁用了 v510，仍遵守此规则以防其他脚本误判。
#
# ★ 驱动是 aic8800D80_fdrv（不是 sprdwl_ng！后者会导致内核崩溃重启）
#   modprobe 幂等安全，已加载时直接返回 0。

LOCK=/tmp/sz50d.lock
if [ -f "$LOCK" ]; then
    _old=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
        exit 0
    fi
fi
echo $$ > "$LOCK"

FYAPP_HOME=/home/root/fyapp
export FYAPP_HOME
. "$FYAPP_HOME/lib/common.sh"

# 加载我方模块函数（hotspot_ensure 绝不调用，只取查询函数）
# ★ 2026-12-18 必须加载 ledw：新机没有 fyapp 主循环，ledw_ensure 只在那里被调用，
#   不加载/不调用 → LED worker 永远不起 → 15s 空闲熄灭不生效（实测新机灯常亮）。
for m in hotspot state led ledw clients web net netenhance; do
    [ -f "$FYAPP_LIB/$m.sh" ] && . "$FYAPP_LIB/$m.sh"
done

AP_CONF_5G=/mnt/data/hostapd_compat.conf
AP_CONF_2G=/mnt/data/hostapd_2g.conf
# 按 hotspot_mode 选配置：5G 用 compat，2.4G 用原厂 2g 模板（我方改过 SSID/密码）
_ap_conf() {
    _m=$(conf_get hotspot_mode 2>/dev/null)
    case "$_m" in
        2.4|2.4G) [ -f "$AP_CONF_2G" ] && echo "$AP_CONF_2G" || echo "$AP_CONF_5G" ;;
        *)        echo "$AP_CONF_5G" ;;
    esac
}
AP_PID=/var/run/sz50_host.pid
IFACE=wlan0
BRIDGE=tether
WIFI_KO=aic8800D80_fdrv

INTERVAL=$(conf_get interval)
case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=5 ;; esac
[ "$INTERVAL" -ge 1 ] 2>/dev/null || INTERVAL=5

logi "sz50d FULL-TAKEOVER v2 started pid=$$"

# ★ 2026-12-17：Web终端(ttyd)在任何阻塞步骤(网模回放 dbus / modprobe sleep / AP 启动最坏等 25s)之前拉起，
#   否则开机后要等 AP ENABLED 才轮得到主循环里的 ttyd_ensure，实测会晚 35~54s。
command -v ttyd_ensure >/dev/null 2>&1 && ttyd_ensure

# 读取当前已注册 PLMN（必须在 auto/LTE 态、切档前抓）
_get_reg_plmn() {
    _gp_ril=${1:-/ril_0}
    _gp_p=$(dbus-send --system --print-reply --dest=org.ofono "$_gp_ril" org.ofono.NetworkRegistration.GetProperties 2>/dev/null)
    _gp_mcc=$(printf '%s\n' "$_gp_p" | sed -n '/string "MobileCountryCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _gp_mnc=$(printf '%s\n' "$_gp_p" | sed -n '/string "MobileNetworkCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    case "$_gp_mcc" in *[!0-9]*|'') return 1 ;; esac
    case "$_gp_mnc" in *[!0-9]*|'') return 1 ;; esac
    printf '%s%s' "$_gp_mcc" "$_gp_mnc"
}

# ★ 2026-12-18 通用期望 PLMN 推导（四家运营商通用，与老机 net.sh 同逻辑）
HPLMN_CACHE_DIR=/tmp
_get_hplmn_crsm() {
    # 输出：成功则为 5~6 位 PLMN；卡内为空(FF)或失败则无输出
    # 编码按 3GPP TS 24.008 §10.5.1.13（octet1=MCCd2|MCCd1, octet2=MNCd3|MCCd3, octet3=MNCd2|MNCd1）
    _hp_ril=$1
    _hp_r=$(AT_CMD_TIMEOUT=8 ATCMD_NODE=$_hp_ril /sbin/atcmd 'AT+CRSM=176,28514,0,0,10' 2>/dev/null \
            | sed -n 's/^+CRSM: *144,[0-9]*,[ ]*\([0-9A-Fa-f]*\).*/\1/p')
    case "$_hp_r" in ''|*[!0-9A-Fa-f]*) return 0 ;; esac
    [ "${#_hp_r}" -ge 6 ] || return 0
    _hp_b1=$(printf '%s' "$_hp_r" | cut -c1-2)
    _hp_b2=$(printf '%s' "$_hp_r" | cut -c3-4)
    _hp_b3=$(printf '%s' "$_hp_r" | cut -c5-6)
    # 全 FF → 卡内未写 HPLMN，走兜底
    if [ "$_hp_b1" = "FF" ] && [ "$_hp_b2" = "FF" ] && [ "$_hp_b3" = "FF" ]; then
        return 0
    fi
    _hp_n1=$((0x$_hp_b1)); _hp_n2=$((0x$_hp_b2)); _hp_n3=$((0x$_hp_b3))
    _hp_mcc=$(printf '%d%d%d' $((_hp_n1 & 0xF)) $((_hp_n1 >> 4)) $((_hp_n2 & 0xF)))
    _hp_mnc3=$((_hp_n2 >> 4))
    if [ "$_hp_mnc3" -eq 15 ]; then
        _hp_mnc=$(printf '%02d' $(( (_hp_n3 >> 4) * 10 + (_hp_n3 & 0xF) )))
    else
        _hp_mnc=$(printf '%d%d%d' "$_hp_mnc3" $((_hp_n3 >> 4)) $((_hp_n3 & 0xF)))
    fi
    _hp_final="$_hp_mcc$_hp_mnc"
    case "$_hp_final" in ''|*[!0-9]*) return 0 ;; esac
    [ "${#_hp_final}" -ge 5 ] || return 0
    printf '%s' "$_hp_final"
}

# IMSI → PLMN（兜底）：取前 5 位（2位MNC）或前 6 位（3位MNC），按国内运营商归一
_plmn_from_imsi() {
    _pi_imsi=$1
    case "$_pi_imsi" in ''|*[!0-9]*) return 0 ;; esac
    [ "${#_pi_imsi}" -ge 5 ] || return 0
    _pi_mcc=$(printf '%s' "$_pi_imsi" | cut -c1-3)
    _pi_r5=$(printf '%s' "$_pi_imsi" | cut -c4-5)
    _pi_r6=$(printf '%s' "$_pi_imsi" | cut -c4-6)
    # 中国 MNC 均为 2 位（460xx），但部分 3 位有歧义，先按 2 位匹配
    case "$_pi_mcc" in
        460)
            case "$_pi_r5" in
                00|02|04|07|08) printf '%s' '46000' ;;
                01|06|09|10)    printf '%s' '46001' ;;
                03|05|11|12)    printf '%s' '46011' ;;
                15)             printf '%s' '46015' ;;
                *)              printf '%s%s' "$_pi_mcc" "$_pi_r6" ;;
            esac
            ;;
        *) printf '%s%s' "$_pi_mcc" "$_pi_r5" ;;
    esac
}

# 统一入口：HPLMN(卡内) → IMSI → SIM MCC/MNC
# ★ 2026-12-18 AT 采集线程看护（与老机同构）：
#   atcollect 是唯一允许发 AT 的常驻进程，分级采集（1s 信号 / 2s 频段·小区 /
#   5s 温度电压 / 启动一次 IMEI·ICCID），落 /tmp/.at_snap_*.json 供 CGI 只读。
#   单实例由 atcollect 自身 mkdir 锁保证；这里只做 ps 实测去重（保留最早）。
ATCOLLECT=/home/root/bin/atcollect
ATCOLLECT_PID=/tmp/.at_collect.pid
atcollect_ensure() {
    [ -x "$ATCOLLECT" ] || return 0
    # ★★ 2026-12-18 修复「AT 采集线程重复(2/3/4 份) 反复刷日志 + 反复被杀」：
    #   atcollect 循环内部会 fork 子 shell 跑 AT 命令（`$(atcmd ...)`、`( ... )` 等），
    #   busybox 下这些子进程的 cmdline *沿用父进程*，`ps | grep 'atcollect --loop'`
    #   会把它们全算进来 → 每拍都"发现 2~4 份"→ kill -9 掉 → 父循环继续 fork
    #   → 下拍又是"多份"。日志刷屏、AT 通道被反复打断，还会牵连注册。
    #   修法：只认 **父进程**（PPID 为 sz50d 或自身即为该脚本 init 级）。
    #   用 /proc/<pid>/stat 的第 4 字段（ppid）比较：只把 ppid=1 或 ppid=本脚本 的算实例。
    _me=$$
    _pids=""
    for _p in $(ps | grep '[a]tcollect --loop' | grep -v grep | awk '{print $1}'); do
        # 读 ppid；被 shell 包一层的子进程 ppid 就是 atcollect 主进程，跳过它们
        _pp=$(awk '{print $4}' "/proc/$_p/stat" 2>/dev/null)
        case "$_pp" in ''|*[!0-9]*) continue ;; esac
        if [ "$_pp" = "$_me" ] || [ "$_pp" = "1" ]; then
            _pids="$_pids $_p"
        fi
    done
    _pids=$(printf '%s' "$_pids" | tr -s ' ' '\n' | grep .)
    _n=$(printf '%s\n' "$_pids" | grep -c .)
    if [ "$_n" -ge 1 ]; then
        if [ "$_n" -gt 1 ]; then
            _keep=$(printf '%s\n' "$_pids" | sort -n | head -n 1)
            for _q in $_pids; do
                [ "$_q" = "$_keep" ] || kill -9 "$_q" 2>/dev/null
            done
            logw "AT 采集线程重复($_n 份)，已保留 $_keep"
            _keep_p=$_keep
        else
            _keep_p=$_pids
        fi
        printf '%s' "$_keep_p" > "$ATCOLLECT_PID" 2>/dev/null
        return 0
    fi
    rm -rf /tmp/.at_collect.lock.d 2>/dev/null
    "$ATCOLLECT" --loop >/dev/null 2>&1 &
    sleep 1
    _p=$(cat /tmp/.at_collect.lock.d/pid 2>/dev/null)
    [ -n "$_p" ] && printf '%s' "$_p" > "$ATCOLLECT_PID" 2>/dev/null
    logi "AT 采集线程已拉起 (pid ${_p:-?})"
}

_expected_plmn() {
    _ep_ril=${1:-/ril_0}
    _ep_slot=$(printf '%s' "$_ep_ril" | tr -dc '0-9')
    _ep_cache="$HPLMN_CACHE_DIR/.hplmn_${_ep_slot}"
    # 缓存命中直接用（避免反复占 AT 通道）
    if [ -s "$_ep_cache" ]; then
        read -r _ep_c < "$_ep_cache" 2>/dev/null
        case "$_ep_c" in ''|*[!0-9]*) ;; *) printf '%s' "$_ep_c"; return 0 ;; esac
    fi
    _ep_sim=$(dbus-send --system --print-reply --dest=org.ofono "$_ep_ril" org.ofono.SimManager.GetProperties 2>/dev/null)
    # ① 卡内 HPLMNwAcT（第一真值）
    _ep_h=$(_get_hplmn_crsm "$_ep_ril")
    if [ -n "$_ep_h" ]; then
        printf '%s' "$_ep_h" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_h"; return 0
    fi
    # ② IMSI 兜底
    _ep_imsi=$(printf '%s\n' "$_ep_sim" | sed -n '/string "SubscriberIdentity"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _ep_p=$(_plmn_from_imsi "$_ep_imsi")
    if [ -n "$_ep_p" ]; then
        printf '%s' "$_ep_p" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_p"; return 0
    fi
    # ③ SIM MCC/MNC 最后兜底
    _ep_mcc=$(printf '%s\n' "$_ep_sim" | sed -n '/string "MobileCountryCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _ep_mnc=$(printf '%s\n' "$_ep_sim" | sed -n '/string "MobileNetworkCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    printf '%s%s' "$_ep_mcc" "$_ep_mnc"
}

# 换卡/ICCID 变化时清缓存（由 sim_ccid_remember 调用）
hplmn_cache_invalidate() {
    rm -f /tmp/.hplmn_0 /tmp/.hplmn_1 2>/dev/null
    return 0
}

# ★ 2026-12-18 SIM 丢失自愈（纯 DBus 版，绝不发 AT）：
#   与老机 net.sh 同构。新机 atgate 背后同样是唯一 AT 槽，用 AT+CCID/AT+CFUN
#   探测会和 RIL 轮询抢通道（老机实测会打出 parcel is too small → rild 断开）。
#   Present=false 且该槽曾识别过卡时，用 SimManager.SimRefresh 触发重新枚举。
SIM_PRESENT_MARK=/tmp/.sim_present_ts
sim_present_ensure() {
    _now=$(date +%s 2>/dev/null)
    _last=$(cat "$SIM_PRESENT_MARK" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -ge 60 ] 2>/dev/null || return 0
    echo "$_now" > "$SIM_PRESENT_MARK" 2>/dev/null
    for _ril in /ril_0 /ril_1; do
        _present=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
                   | sed -n '/string "Present"/{n;s/.*variant *boolean *\(.*\)/\1/p;}')
        [ "$_present" = "true" ] && continue
        # 只对「曾经识别过卡」的槽重枚举，避免对空槽反复动作
        _known=$(conf_get "sim_ccid_slot$(printf '%s' "$_ril" | tr -dc '0-9')" 2>/dev/null)
        [ -n "$_known" ] || continue
        dbus-send --system --print-reply --dest=org.ofono "$_ril" \
            org.ofono.SimManager.SimRefresh >/dev/null 2>&1
        logi "SIM丢失自愈: $_ril Present=false，已发 SimRefresh(DBus)"
    done
    return 0
}

# 记录两槽 ICCID（纯 DBus，10min 一次），供上面「曾识别过」判据使用
sim_ccid_remember() {
    _now=$(date +%s 2>/dev/null)
    _last=$(cat /tmp/.sim_ccid_ts 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $((_now - _last)) -ge 600 ] 2>/dev/null || return 0
    echo "$_now" > /tmp/.sim_ccid_ts 2>/dev/null
    for _ril in /ril_0 /ril_1; do
        _cc=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
              | sed -n '/string "CardIdentifier"/{n;s/.*string "\(.*\)".*/\1/p;}')
        [ -n "$_cc" ] && conf_set "sim_ccid_slot$(printf '%s' "$_ril" | tr -dc '0-9')" "$_cc" 2>/dev/null
    done
    return 0
}

# ★ 2026-12-18 根因校验（全档位）：RIL 可能驻留 n78 的 46011 电信/46001 联通 NR，
#   而 SIM 是移动卡 → emergency/test PLMN 950D00。每 30s 校验当前注册 PLMN，
#   与「SIM 应有 PLMN」不一致就按当前档位强制注册回正确 PLMN（仅5G用 NR，其余用 LTE）。
#   非仅5G档纠正后恢复自动选网；仅5G档保持手动 NR 防止 RIL 再跳。
_check_plmn() {
    _cp_pref=$(conf_get netmode_pref 2>/dev/null)
    _cp_ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
              | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n 1)
    case "$_cp_ril" in /ril_0|/ril_1) ;; *) _cp_ril=/ril_0 ;; esac
    _cp_want=$(_expected_plmn "$_cp_ril")
    _cp_props=$(dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" org.ofono.NetworkRegistration.GetProperties 2>/dev/null)
    _cp_status=$(printf '%s\n' "$_cp_props" | sed -n '/string "Status"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_mode=$(printf '%s\n' "$_cp_props" | sed -n '/string "Mode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_mcc=$(printf '%s\n' "$_cp_props" | sed -n '/string "MobileCountryCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_mnc=$(printf '%s\n' "$_cp_props" | sed -n '/string "MobileNetworkCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _cp_cur="$_cp_mcc$_cp_mnc"
    [ -n "$_cp_want" ] || return 0

    # ★★ 2026-12-18 严重修复（「多切几次网络就崩」的真因）：
    #   原来直接比较 `_cp_cur != _cp_want`。但 ofono 在「切卡刚完成 / CFUN 复位中 /
    #   重新搜网中」时，NetworkRegistration 的 MobileCountryCode/MobileNetworkCode
    #   会**整组缺失**（实测 /ril_1 Status=unknown、MCC/MNC 都没有）→ _cp_cur=""。
    #   空串当然 != 46000，于是判为「PLMN 错误」→ 每 30s 调一次 RegisterManually
    #   46000/NR。而 RegisterManually 本身又要重附着 → 又把注册打断 → 下一拍又读空
    #   → 无限循环。日志特征：`PLMN校验纠正(): cur= -> 46000/NR` 反复出现，
    #   同时 PDP 承载每 20~40s 被拆掉重建，最终数据面彻底起不来（断网）。
    #   修法：**MCC/MNC 读不到（空）就一律不做纠正**，直接把这一轮当作"ofono 未就绪"
    #   跳过，等它自己注册完成。注册状态一律以 +CEREG 的正向证据为准，
    #   绝不用"读不到"来推断"错了"。
    case "$_cp_cur" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ "${#_cp_cur}" -ge 4 ] || return 0

    # 已注册且 PLMN 正确 → 什么都不做（下面 emergency/manual 分支才需要动作）
    if [ "$_cp_cur" = "$_cp_want" ] && [ "$_cp_status" = "registered" ]; then
        # 非仅5G档若长期停在 manual，恢复自动选网（一次性，不是每拍）
        if [ "$_cp_pref" != "NR 5G only" ] && [ "$_cp_mode" = "manual" ]; then
            dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
                org.ofono.NetworkRegistration.Register >/dev/null 2>&1
            logi "PLMN校验: cur=$_cp_cur 已 correct，恢复自动选网"
        fi
        return 0
    fi

    if [ "$_cp_pref" = "NR 5G only" ]; then
        _cp_tech=NR
    else
        _cp_tech=LTE
    fi
    if [ "$_cp_cur" != "$_cp_want" ]; then
        # ★ 纠正限速：两次强制注册至少间隔 60s，避免把刚起来的注册又打断
        _cp_last=$(cat /tmp/.plmn_correct_ts 2>/dev/null)
        case "$_cp_last" in ''|*[!0-9]*) _cp_last=0 ;; esac
        _cp_now=$(date +%s 2>/dev/null); case "$_cp_now" in ''|*[!0-9]*) _cp_now=0 ;; esac
        [ $(( _cp_now - _cp_last )) -ge 60 ] || return 0
        echo "$_cp_now" > /tmp/.plmn_correct_ts 2>/dev/null
        dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_cp_ril" \
            org.ofono.NetworkRegistration.RegisterManually string:"$_cp_want" variant:string:"$_cp_tech" >/dev/null 2>&1
        logi "PLMN校验纠正($_cp_pref): cur=$_cp_cur -> $_cp_want/$_cp_tech"
    elif [ "$_cp_status" = "emergency" ]; then
        # PLMN 正确但仍 emergency：手动注册会报 NotRegistered，改为触发自动重选
        dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
            org.ofono.NetworkRegistration.Register >/dev/null 2>&1
        logi "PLMN校验: cur=$_cp_cur 仍 emergency，已触发自动重选"
    elif [ "$_cp_pref" = "NR 5G only" ] && [ "$_cp_mode" = "auto" ]; then
        # 仅5G档：保持手动 NR，防止 RIL 自动跳到 n78 的其他运营商（同样限速）
        _cp_last=$(cat /tmp/.plmn_manual_ts 2>/dev/null)
        case "$_cp_last" in ''|*[!0-9]*) _cp_last=0 ;; esac
        _cp_now=$(date +%s 2>/dev/null); case "$_cp_now" in ''|*[!0-9]*) _cp_now=0 ;; esac
        [ $(( _cp_now - _cp_last )) -ge 60 ] || return 0
        echo "$_cp_now" > /tmp/.plmn_manual_ts 2>/dev/null
        dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_cp_ril" \
            org.ofono.NetworkRegistration.RegisterManually string:"$_cp_want" variant:string:NR >/dev/null 2>&1
    fi
}

# ---- 0. 网络模式回放（原厂 v510 被禁用后，没人回放 netmode_pref）----
# 新机无 atcmd，网模只能走 ofono DBus 的 TechnologyPreference。
# 开机时 RIL 常把它冲回 "LTE only"，导致配置写 5G 但实际跑 4G。
# 仅当不一致时设置，避免反复触发重附着。
_netmode_restore() {
    # ★ 2026-12-17 23:30：回放用户实际选择的档位（含「仅5G SA」）。
    #   早先一律强制「自动131」是为了绕开开机时 RIL 把偏好冲回 LTE only 的问题；
    #   但会让用户选的「仅5G」重启后丢失。现在无跳卡补丁已去掉 CFUN/借卡，SA 能正常注册，
    #   所以开机改为回放 conf 里合法档位；只有 conf 缺失/非法才兜底「自动131」。
    _pref=$(conf_get netmode_pref 2>/dev/null)
    case "$_pref" in
        "NR 5G only"|"NR 5G/LTE auto"|"NR 5G/LTE/GSM/WCDMA auto"|"LTE only"|"NSA only") ;;
        *) _pref="NR 5G/LTE auto"; conf_set netmode_pref "$_pref" 2>/dev/null ;;
    esac
    _ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
           | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n 1)
    [ -n "$_ril" ] || _ril=$(conf_get netmode_ril 2>/dev/null)
    case "$_ril" in /ril_0|/ril_1) ;; *) _ril=/ril_0 ;; esac
    _cur=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.RadioSettings.GetProperties 2>/dev/null \
           | sed -n '/string "TechnologyPreference"/{n;s/.*string "\(.*\)".*/\1/p;}')
    # ofono/modem 未就绪时 _cur 为空 → 返回 1，交给循环稍后重试（开机早期常发生）
    [ -n "$_cur" ] || return 1
    _changed=0
    if [ "$_cur" != "$_pref" ]; then
        dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.RadioSettings.SetProperty \
            string:TechnologyPreference "variant:string:$_pref" >/dev/null 2>&1
        sleep 2
        _new=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.RadioSettings.GetProperties 2>/dev/null \
               | sed -n '/string "TechnologyPreference"/{n;s/.*string "\(.*\)".*/\1/p;}')
        [ "$_new" = "$_pref" ] || return 1
        _changed=1
    fi
    # ★ 2026-12-18：不能只看 ofono 偏好。开机曾出现偏好已是「仅5G」但 AT 档位仍 131,1，
    #   结果实际跑在自动档。这里以 AT 回读为准校正，并在复位后强制原 PLMN 的 NR。
    if [ "$_pref" = "NR 5G only" ]; then
        # ★★ 2026-12-18 重要澄清（此前一度改错，已按 dev.cgi 的既定语义改正）：
        #      档位指令形如 SPTESTMODE(槽1码,槽2码)，是**按槽独立**的一对字段。让位值语义有三档：
        #     3   = 仅4G（真正"让出 NR"）
        #     1   = 无偏好（不参与 NR 争夺，也不强压 4G）
        #   而 dev.cgi 的 `_api_netmode_at` 已把「谁拿 NR / 谁让位」算得清清楚楚：
        #     槽1 拿 NR → 写 `128,1`
        #     槽2 拿 NR → 写 `1,128`
        #   ★ 而且本机硬件约束：**槽2 拿不到 NR**（写 `3,128` / `131,128` 类组合
        #     AT 直接回 error），5G 只能靠槽1。所以这里**绝不能**按"数据卡在哪槽"
        #     去翻转这对值，也不能每拍主动重写 —— 那会与 dev.cgi 的切换流程打架，
        #     并且反复 CFUN 复位把刚建立的注册打断（"多切几次网络就崩"的成因之一）。
        #
        #   本函数的职责收窄为「开机兜底」：只在 **AT 档位非法（读空/含 0）** 时，
        #   按 dev.cgi 同款语义补一个合法组合；合法就不碰。切换动作一律交给 dev.cgi。
        _atpair=$(/sbin/atcmd 'AT+SPTESTMODE?' 2>/dev/null \
                  | sed -n 's/^+SPTESTMODE: *//p' | tr -d ' \r')
        _a1=$(printf '%s' "$_atpair" | cut -d, -f1 | tr -dc '0-9')
        _a2=$(printf '%s' "$_atpair" | cut -d, -f2 | tr -dc '0-9')
        _bad=0
        case "$_a1" in 1|3|128|131|134|900) ;; *) _bad=1 ;; esac
        case "$_a2" in 1|3|128|131|134|900) ;; *) _bad=1 ;; esac
        if [ "$_bad" = "1" ]; then
            # 档位非法（含读回 0，实测会导致卡搜不到网）：按「槽1 持 NR」补偿
            /sbin/atcmd 'AT+SPTESTMODE=128,1' >/dev/null 2>&1
            sleep 2
            _rb=$(/sbin/atcmd 'AT+SPTESTMODE?' 2>/dev/null \
                  | sed -n 's/^+SPTESTMODE: *//p' | cut -d, -f1,2 | tr -d ' \r')
            if [ "$_rb" = "128,1" ]; then
                ATCMD_NODE=/ril_0 /sbin/atcmd 'AT+CFUN=0' >/dev/null 2>&1
                sleep 1
                ATCMD_NODE=/ril_0 /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
                logi "网模回放: 档位非法($_atpair) 已补 128,1 并复位槽1"
            else
                logw "网模回放: 档位非法($_atpair)，写 128,1 失败(回读=$_rb)，不再重试"
            fi
        fi
    elif [ "$_changed" = "1" ]; then
        # 非仅5G：恢复自动选网，清掉手动 PLMN
        dbus-send --system --print-reply --dest=org.ofono "$_ril" \
            org.ofono.NetworkRegistration.Register >/dev/null 2>&1
    fi
    logi "网模回放: $_ril $_cur -> $_pref (AT=$_pair changed=$_changed)"
    return 0
}

# ---- 1. 驱动加载（幂等，正确驱动）----
_wifi_ko_ensure() {
    if ! grep -q "$WIFI_KO" /proc/modules 2>/dev/null; then
        modprobe "$WIFI_KO" >/dev/null 2>&1
        sleep 3
        grep -q "$WIFI_KO" /proc/modules 2>/dev/null && logi "驱动已加载: $WIFI_KO" || logw "驱动加载失败: $WIFI_KO"
    fi
}

# ---- 2. 压制 wpa_supplicant（connman 的 STA，与 AP 模式互斥）----
_kill_wpa() {
    for _wp in $(pidof wpa_supplicant 2>/dev/null); do
        kill "$_wp" 2>/dev/null
    done
}

# ---- 3. AP 启动（复刻原厂 FUN_004137ac + 前置驱动/rfkill）----
_ap_start() {
    AP_CONF=$(_ap_conf)
    [ -f "$AP_CONF" ] || { loge "AP 配置不存在: $AP_CONF"; return 1; }
    # 若 hostapd 已真正 ENABLED，直接复用，避免无谓 down/up 导致 WiFi 抖动
    if _ap_alive && hostapd_cli -p /mnt/data -i "$IFACE" status 2>/dev/null | grep -q '^state=ENABLED'; then
        : > "$BEACON_MISS"
        return 0
    fi
    _wifi_ko_ensure
    _kill_wpa
    rfkill unblock wlan 2>/dev/null
    # ★ 清残留控制 socket：上次 hostapd 异常退出会留下 /mnt/data/<iface>，
    #   新实例绑定失败 → ctrl_iface not configured → 卡在 COUNTRY_UPDATE 永不 ENABLED。
    rm -f "/mnt/data/$IFACE" 2>/dev/null
    # 清僵死的旧 hostapd（能进到这里说明 AP 未 ENABLED，旧进程一律清掉）
    for _hp in $(pidof hostapd 2>/dev/null); do kill -9 "$_hp" 2>/dev/null; done
    rm -f "$AP_PID" 2>/dev/null
    ifconfig "$IFACE" down 2>/dev/null
    sleep 1
    # 去掉 -dd：ACS/状态调试日志曾把 syslogd 顶到 ~10% CPU，功能无影响
    /usr/sbin/hostapd -s -B "$AP_CONF" -i "$IFACE" -P "$AP_PID" >/dev/null 2>&1
    # ★ 必须等真正 ENABLED（ACS 选信道可能要十几秒），只看 PID 存活会"假成功"
    _i=0
    while [ "$_i" -lt 25 ]; do
        hostapd_cli -p /mnt/data -i "$IFACE" status 2>/dev/null | grep -q '^state=ENABLED' && break
        sleep 1
        _i=$((_i + 1))
    done
    if ! hostapd_cli -p /mnt/data -i "$IFACE" status 2>/dev/null | grep -q '^state=ENABLED'; then
        loge "hostapd 启动失败(未达 ENABLED)"
        return 1
    fi
    logi "AP 已启动: $(grep '^ssid=' "$AP_CONF")"
    return 0
}

# ★ 2026-12-15 修「hostapd 假活」：进程在、state=ENABLED，但 beacon 不发(tx_packets=0)。
#   根因：反复重载驱动后 hostapd 卡在半死态；原 _ap_alive 只看进程存在，永不重启。
#   对策：用 tx_packets 增量判活。beacon 约 2 个/秒，连续 2 次巡检(20s)无增长才判假活，
#   避免刚启动时短暂 0 的误判。用文件记录上次计数 + 失败次数。
BEACON_LAST=/tmp/.ap_beacon_last
BEACON_MISS=/tmp/.ap_beacon_miss
_ap_beacon_ok() {
    [ -d /sys/class/net/"$IFACE" ] || return 1
    _tx=$(cat /sys/class/net/"$IFACE"/statistics/tx_packets 2>/dev/null)
    [ -n "$_tx" ] || return 1
    _last=$(cat "$BEACON_LAST" 2>/dev/null)
    if [ -n "$_last" ] && [ "$_tx" -gt "$_last" ] 2>/dev/null; then
        : > "$BEACON_MISS"; printf '%s' "$_tx" > "$BEACON_LAST"
        return 0
    fi
    printf '%s' "$_tx" > "$BEACON_LAST"
    _miss=$(cat "$BEACON_MISS" 2>/dev/null); case "$_miss" in ''|*[!0-9]*) _miss=0 ;; esac
    _miss=$((_miss + 1)); printf '%s' "$_miss" > "$BEACON_MISS"
    [ "$_miss" -lt 2 ] && return 0   # 首次无增长宽容，第二次才判死
    return 1
}
_ap_alive() {
    [ -f "$AP_PID" ] && kill -0 "$(cat "$AP_PID" 2>/dev/null)" 2>/dev/null || return 1
    _ap_beacon_ok
}

# WiFi 总开关：hotspot_autostart=0 时守护不拉起 AP（面板开关用）
_wifi_enabled() {
    _v=$(conf_get hotspot_autostart 2>/dev/null)
    [ "$_v" = "0" ] && return 1
    return 0
}

_ap_stop_for_off() {
    for _p in $(pidof hostapd 2>/dev/null); do kill "$_p" 2>/dev/null; done
    rm -f "$AP_PID" 2>/dev/null
    rm -f "/mnt/data/$IFACE" 2>/dev/null
}

# ---- 3b. 网桥看护（独立，必须验证 brport，否则 WiFi 客户端拿不到 DHCP）----
# 关键：wlan0 必须在 tether 桥里，DHCP/DNS(192.168.0.1) 才能服务 WiFi 客户端。
# hostapd 刚起来时接口处于中间态，addif 可能失败，故独立巡检 + 验证。
_bridge_in() {
    [ -d "/sys/class/net/$IFACE/brport" ] && return 0
    grep -qw "$IFACE" "/sys/class/net/$BRIDGE/brif" 2>/dev/null && return 0
    return 1
}

_bridge_ensure() {
    _bridge_in && return 0
    # wlan0 必须 UP 才能加桥（hostapd 起来后会置 UP）
    _j=0
    while [ "$_j" -lt 5 ]; do
        brctl addif "$BRIDGE" "$IFACE" 2>/dev/null
        sleep 1
        _bridge_in && { logi "wlan0 已加入 $BRIDGE 桥"; return 0; }
        _j=$((_j + 1))
    done
    logw "wlan0 加桥失败（WiFi 客户端将无法获取 IP）"
    return 1
}

# ---- 4. Web 看护 ----
_web_ensure() {
    pidof thttpd >/dev/null 2>&1 && return 0
    /usr/sbin/thttpd -C /etc/thttpd.conf -i /var/run/thttpd.pid \
        -h 192.168.0.1 -p 80 -u root >/dev/null 2>&1
    logi "thttpd 已补拉"
}

# ---- 4c. 清除 connman 对 WiFi 客户端的 100Kbit 限速 ----
# connman 会给每个 DHCP 客户端在【两个方向】都加 htb 限速（50Kbit/100Kbit）：
#   - tether 桥（下行，发给客户端）
#   - sipa_eth0（上行，客户端出网）—— 这个最容易被漏掉，导致上网慢
# 100Kbit≈12KB/s，加载 app.js(152KB) 要十几秒 → 浏览器转圈超时。
_clear_qos_one() {
    _dev="$1"
    echo "$_dev" | grep -q '^$' && return 0
    [ -d "/sys/class/net/$_dev" ] || return 0
    tc qdisc show dev "$_dev" 2>/dev/null | grep -q htb || return 0
    tc qdisc del dev "$_dev" root 2>/dev/null
    logi "已清除 $_dev 上的 connman 限速(qdisc)"
}
_clear_qos() {
    _clear_qos_one "$BRIDGE"
    # 上行口：从默认路由接口动态获取（sipa_eth0）
    _uplink=$(ip route 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
    [ -n "$_uplink" ] && [ "$_uplink" != "$BRIDGE" ] && _clear_qos_one "$_uplink"
}

# ---- 5. 清除 connman 的强制门户 DNAT 劫持 ----
# connman 1.37 定制版会在客户端 DHCP 上线时添加：
#   -A PREROUTING -s <client>/32 -p tcp --dport 80 -j DNAT --to 192.168.0.1:80
# 把客户端所有 HTTP 请求劫持到本机 → 触发原厂登录墙/弹登录页。
# 彻底替换后不需要它，持续删除（connman 会在新客户端上线时再加，故需巡检）。
_clear_dnat() {
    # connman 规则格式固定：-A PREROUTING -s <IP>/32 -p tcp -m tcp --dport 80 -j DNAT --to-destination 192.168.0.1:80
    _rules=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -- '--dport 80' | grep 'DNAT' | grep -- '--to-destination 192.168.0.1')
    [ -z "$_rules" ] && return 0
    echo "$_rules" | while IFS= read -r _r; do
        _src=$(echo "$_r" | sed -n 's/.*-s \([0-9.]*\)[^ ]* .*/\1/p')
        [ -n "$_src" ] && iptables -t nat -D PREROUTING -s "$_src/32" -p tcp -m tcp --dport 80 -j DNAT --to-destination 192.168.0.1:80 2>/dev/null
    done
    logi "已清除 connman 门户 DNAT 劫持"
}

# 首次启动
NETMODE_OK=0
_netmode_restore && NETMODE_OK=1
_wifi_ko_ensure
_kill_wpa
if _wifi_enabled; then
    _ap_start || logw "首次 AP 启动失败，循环会重试"
else
    _ap_stop_for_off
    logi "WiFi 开关为关，跳过 AP 启动"
fi
sleep 2
_wifi_enabled && _bridge_ensure
# DHCP/DNS 由 connman gadget tethering 提供，不自己起 udhcpd（避免抢 67 端口）
_clear_dnat
_clear_qos

_tick=0
NR_FAIL=0
NR_REGRAB=0
while true; do
    _tick=$((_tick + 1))
    # Web终端(ttyd)看护放循环最前：不依赖 AP 启动结果，开机/重启后第一时间拉起
    command -v ttyd_ensure >/dev/null 2>&1 && ttyd_ensure
    # AT 采集线程看护：唯一发 AT 的常驻进程，被 kill/崩溃后负责拉起
    atcollect_ensure

    # 网模校对 / PLMN 校验 / SIM 自愈：合并为「每 30s 一次、且互斥」
    # ★ 2026-12-18 重要修复（「多切几次网络就崩」的调度成因）：
    #   这三件事都会操作 modem（SetProperty / RegisterManually / SimRefresh）。
    #   原来它们排在同一拍里**依次**执行：先 SetProperty TechnologyPreference，
    #   紧接着 _check_plmn 又 RegisterManually —— 相当于自己把刚设好的注册打断，
    #   下一拍再设、再打断，循环往复；叠加 PDP 自愈反复重建承载 → 数据面起不来。
    #   现在：同一拍里只允许一个动作，且每个动作自带 60s 冷却（见各函数内部）。
    #   三者轮流：tick%6==0 校对网模，tick%6==3 校验 PLMN，避免同拍连击。
    if [ "$NETMODE_OK" = "0" ] || [ $((_tick % 6)) -eq 0 ]; then
        _netmode_restore >/dev/null 2>&1 && NETMODE_OK=1
        sim_ccid_remember
        sim_present_ensure
        # ★ 2026-12-18「仅5G」语义保持：绝不自动回落 LTE。
        #   SA-only 且 CEREG 非 1/5 时，只周期性重发 128,1 + 只复位目标槽重新抢 NR；
        #   是否退出「仅5G」只能由用户在面板明确选择。
        _npref=$(conf_get netmode_pref 2>/dev/null)
        if [ "$_npref" = "NR 5G only" ]; then
            _fril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
                    | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n 1)
            case "$_fril" in /ril_0|/ril_1) ;; *) _fril=/ril_0 ;; esac
            _cst=$(ATCMD_NODE=$_fril /sbin/atcmd 'AT+CEREG?' 2>/dev/null | sed -n 's/^+CEREG: *//p' | cut -d, -f2 | tr -dc '0-9')
            case "$_cst" in
                1|5) NR_FAIL=0; NR_REGRAB=0 ;;
                *)   NR_FAIL=$((NR_FAIL + 1)) ;;
            esac
            if [ "$NR_FAIL" -ge 3 ] && [ "$NR_REGRAB" = "0" ]; then
                # 第一段：现场有 NR 小区但 SA 没驻留，重发已验证序列抢一次
                # ★ 重抢也加冷却（3min），否则会与切档/校验互相打断形成死循环
                _rg_ts=$(cat /tmp/.nr_regrab_ts 2>/dev/null)
                case "$_rg_ts" in ''|*[!0-9]*) _rg_ts=0 ;; esac
                _rg_now=$(date +%s 2>/dev/null); case "$_rg_now" in ''|*[!0-9]*) _rg_now=0 ;; esac
                if [ $(( _rg_now - _rg_ts )) -ge 180 ]; then
                    echo "$_rg_now" > /tmp/.nr_regrab_ts 2>/dev/null
                    /sbin/atcmd 'AT+SPTESTMODE=128,1' >/dev/null 2>&1
                    ATCMD_NODE=$_fril /sbin/atcmd 'AT+CFUN=0' >/dev/null 2>&1
                    sleep 1
                    ATCMD_NODE=$_fril /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
                    _plmn=$(conf_get plmn_nr 2>/dev/null)
                    [ -n "$_plmn" ] && setsid sh -c "
                        sleep 8
                        dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono $_fril \
                            org.ofono.NetworkRegistration.RegisterManually string:'$_plmn' variant:string:NR >/dev/null 2>&1
                    " >/dev/null 2>&1 &
                    NR_REGRAB=1
                    logi "仅5G未注册，已重抢NR(128,1+目标槽复位+PLMN $_plmn)"
                fi
            elif [ "$NR_FAIL" -ge 6 ]; then
                # 仍无 SA 注册：打开下一轮重抢窗口（间隔约 3min），档位始终是 128,1
                NR_REGRAB=0
                logi "仅5G仍未注册，保持128,1并准备下一轮重抢"
            fi
        else
            NR_FAIL=0; NR_REGRAB=0
        fi
    fi
    [ $((_tick % 6)) -eq 3 ] && _check_plmn

    # 每 10s：压制 wpa + AP 看护 + 桥看护 + Web 看护 + NAT + 清门户 DNAT
    if [ $((_tick % 2)) -eq 0 ]; then
        _kill_wpa
        if _wifi_enabled; then
            _ap_alive || { _ap_start; sleep 2; }
            _bridge_ensure
        else
            _ap_stop_for_off
        fi
        _web_ensure
        command -v net_ensure >/dev/null 2>&1 && net_ensure
        # 网络增强巡检：DNS转发/广告拦截/IPv6端口转发规则（10s一次足够）
        command -v ne_keep >/dev/null 2>&1 && ne_keep
        _clear_dnat
        _clear_qos
    fi

    # PDP 数据承载看护：每30s一次，仅当无默认路由才重建承载（修能注册但传不了数据）
    # ★ 2026-12-18 错开节拍：原来和 _netmode_restore 同在 tick%6==0 那一拍，
    #   两者都要动 modem，ofono 返回 `org.ofono.Error.InProgress: Operation already
    #   in progress`，导致 PDP 重建与档位校对互相打断、谁都做不成 → 数据面起不来。
    #   现在挪到 tick%6==2，与网模校对(0)、PLMN校验(3)三拍分离。
    if [ $((_tick % 6)) -eq 2 ]; then
        command -v pdp_ensure >/dev/null 2>&1 && pdp_ensure
    fi

    # 状态采集 + LED（我方全权控制）
    # ★ 2026-12-18 fork 优化：实测一次 state_collect 会产生约 400 个短进程，
    #   每 5s 无条件跑 = 80+ fork/s、loadavg 2.5（CPU 空闲但队列很长）。
    #   面板有请求时(REQ_STAMP 20s 内)仍每拍全量采，保证 UI 实时；
    #   没人看面板时降到每 60s 一次，LED/状态最多滞后 60s，不影响体验。
    _wts=$(cat /tmp/.devcg_lastreq 2>/dev/null)
    case "$_wts" in ''|*[!0-9]*) _wts=0 ;; esac
    if [ $(( $(date +%s) - _wts )) -le 20 ] || [ $((_tick % 12)) -eq 0 ]; then
        command -v state_collect >/dev/null 2>&1 && state_collect
    fi
    command -v led_update >/dev/null 2>&1 && led_update
    # ★ 2026-12-18 LED worker 看护：worker 负责 100ms 灯态刷新 + 15s 空闲熄灭计时。
    #   新机没有 fyapp 主循环，必须由 sz50d 保活，否则灯永远不灭（实测）。
    [ $((_tick % 2)) -eq 0 ] && command -v ledw_ensure >/dev/null 2>&1 && ledw_ensure
    [ $((_tick % 3)) -eq 0 ] && command -v clients_update >/dev/null 2>&1 && clients_update

    sleep "$INTERVAL"
done
