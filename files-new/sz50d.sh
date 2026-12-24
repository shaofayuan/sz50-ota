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
# ★ 2026-12-24：补 storage_fix（原列表漏了它 → 下面 command -v storage_fix 永不成立，
#   storage_fix.sh 从未执行：atrouter respawn/轮转/日志膨胀全部未固化）
for m in storage_fix hotspot state led ledw clients web net netenhance; do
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

# ★ 2026-12-19 存储优化固化：开机执行一次（幂等）。
#   原厂 atrouter 在无 PC 连接时每秒刷 4 条 user.err，占全部日志 97%
#   （新机实测 yocto.log 31802 行里 30964 行是它，1.5 小时写满 4MB×3）。
#   刷机后 inittab/rc?.d 会回到原厂状态，所以必须由守护重新应用。
#   详见 lib/storage_fix.sh 顶部注释。
command -v storage_fix >/dev/null 2>&1 && storage_fix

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
                # ★ 2026-12-19：补 13 → 46000。实测卡1 IMSI=460130349903168
                #   （前5位 46013），但网络侧 PLMN 是 **46000**（AT+COPS=? 扫描确认
                #   `CHINA MOBILE / CMCC / 46000`）。原来 13 不在表里 → 走 `*` 分支
                #   返回 `46013`（**该网络不存在**）→ RegisterManually 必被拒 →
                #   fallback 电信 46011 → Status=emergency/CRREG 2,8 → 锁5G 没网。
                #   13 属于移动（物联卡/转售号段），映射回主网 46000。
                00|02|04|07|08|13) printf '%s' '46000' ;;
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
    # ★★★ 2026-12-19 最终定论（两平台统一，实测两组卡交叉验证得出）：
    #
    #   关键矛盾：**SIM MCC/MNC 与 EF-HPLMN 哪个更可靠，不同卡并不一致**：
    #     · 新机卡1  IMSI=460130349903168 → SIM MNC=13，EF-HPLMN=`64F000`=46000
    #       `AT+COPS=?` = `CHINA MOBILE/CMCC/46000` → **EF-HPLMN 对，SIM MNC 错**
    #       （SIM MNC=13 会算出 46013，该网络不存在 → 注册被拒 → 跑到别家 → 断网）
    #     · 老机卡2  IMSI=460110666517442（中国电信）→ SIM MCC/MNC=460/11，EF-HPLMN=46000
    #       电信卡在移动网络上明显不对 → **SIM MCC/MNC 对，EF-HPLMN 错**
    #   （EF-HPLMN 被物联卡批量写卡工具统一写成 46000：对移动卡"碰巧正确"、对电信卡就错。）
    #
    #   ★ 唯一两平台都正确的是 **IMSI 号段映射表**（_plmn_from_imsi，人工维护）：
    #       46013 → 46000（移动物联/转售）、46007 → 46000（移动）、46011 → 46011（电信）
    #     所以顺序 = **① IMSI 映射 → ② SIM MCC/MNC → ③ EF-HPLMN 兜底**。
    #   ★ "是否注册正常"完全由 `_check_plmn` 的**只比 MCC**判断，与本函数返回值无关。
    _ep_imsi=$(printf '%s\n' "$_ep_sim" | sed -n '/string "SubscriberIdentity"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _ep_p=$(_plmn_from_imsi "$_ep_imsi")
    if [ -n "$_ep_p" ]; then
        printf '%s' "$_ep_p" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_p"; return 0
    fi
    # ② SIM MCC/MNC
    _ep_mcc=$(printf '%s\n' "$_ep_sim" | sed -n '/string "MobileCountryCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    _ep_mnc=$(printf '%s\n' "$_ep_sim" | sed -n '/string "MobileNetworkCode"/{n;s/.*string "\(.*\)".*/\1/p;}')
    case "$_ep_mcc" in ''|*[!0-9]*) _ep_mcc='' ;; esac
    case "$_ep_mnc" in ''|*[!0-9]*) _ep_mnc='' ;; esac
    if [ -n "$_ep_mcc" ] && [ -n "$_ep_mnc" ]; then
        _ep_p="$_ep_mcc$_ep_mnc"
        printf '%s' "$_ep_p" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_p"; return 0
    fi
    # ③ 卡内 HPLMNwAcT 兜底
    _ep_h=$(_get_hplmn_crsm "$_ep_ril")
    if [ -n "$_ep_h" ]; then
        printf '%s' "$_ep_h" > "$_ep_cache" 2>/dev/null
        printf '%s' "$_ep_h"; return 0
    fi
    return 0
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
    # ★ 2026-12-18 由 60s 缩到 15s：CFUN=0 残留会让卡彻底"消失"，
    #   60s 太久（用户已经看到卡槽不见了）。15s 仍远大于一次 CFUN 往返，
    #   且第一件事是读 sysfs/dbus，成本极低。
    [ $((_now - _last)) -ge 15 ] 2>/dev/null || return 0
    echo "$_now" > "$SIM_PRESENT_MARK" 2>/dev/null
    for _ril in /ril_0 /ril_1; do
        _slot_no=$(printf '%s' "$_ril" | tr -dc '0-9')
        _present=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
                   | sed -n '/string "Present"/{n;s/.*variant *boolean *\(.*\)/\1/p;}')
        if [ "$_present" = "true" ]; then
            # ★ 卡回来了：复位该槽的重枚举计数（下次再拔卡可以重新尝试 3 次）
            rm -f "/tmp/.sim_reinit_n$_slot_no" "/tmp/.sim_reinit_ts$_slot_no" 2>/dev/null
            continue
        fi

        # ★★ 2026-12-18 关键修复（「卡二又消失了」的真因）：
        #   反复切网络模式时，_api_netmode_at 会对目标槽做 CFUN=0 → CFUN=1 复位。
        #   如果中途被打断（切换超时/并发操作/AT 被抢占），**CFUN=1 没执行成功**，
        #   射频就停在 CFUN=0。此时槽的 Present=false、AT+CPIN 报 error、AT+CCID 读空，
        #   面板上就是「卡槽2 消失了」，而且只发 SimRefresh 根本救不回来（射频没开，
        #   卡枚举不出来）。实测：/ril_1 AT+CFUN? = 0，发一次 CFUN=1 后
        #   CPIN=READY、CCID 立即可读、Present 恢复 true。
        #   对策：Present=false 时**先查 CFUN**，为 0 就先开射频；开了还不行才 SimRefresh。
        _cfun=$(ATCMD_NODE=$_ril AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CFUN?' 2>/dev/null \
                | sed -n 's/^+CFUN: *//p' | tr -dc '0-9' | sed -n 1p)
        if [ "$_cfun" = "0" ]; then
            ATCMD_NODE=$_ril AT_CMD_TIMEOUT=10 /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
            sleep 6
            _pin=$(ATCMD_NODE=$_ril AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CPIN?' 2>/dev/null \
                   | sed -n 's/^+CPIN: *//p' | tr -d '\r\n' | sed -n 1p)
            if [ "$_pin" = "READY" ]; then
                logi "SIM射频已恢复: $_ril CFUN 0->1, CPIN=READY"
                # 通知 ofono 重新枚举 SIM（射频恢复后 ofono 视图还是旧的）
                dbus-send --system --print-reply --dest=org.ofono "$_ril" \
                    org.ofono.SimManager.SimRefresh >/dev/null 2>&1
                sleep 3
            else
                logw "SIM射频已开但 CPIN=$_pin($_ril)，需检查卡是否插好"
            fi
            continue
        fi

        # 射频本来就是开的，但 Present=false：只对「曾经识别过卡」的槽重枚举
        _known=$(conf_get "sim_ccid_slot$(printf '%s' "$_ril" | tr -dc '0-9')" 2>/dev/null)
        [ -n "$_known" ] || continue

        # ★★★ 2026-12-19 修「空槽被每 60s 做一次 CFUN=0→1，5小时刷 361 次」：
        #   实测用户**主动拔掉卡2** 后，该槽 Present=false 但 `_known`（历史 ICCID）
        #   仍在 → 新加的 CFUN 复位分支每 60s 就对空槽做一次 CFUN=0→1。
        #   危害：① 每次复位都会打断**另一槽**正在进行的搜网/注册（共用 RIL 通道）；
        #         ② 日志刷屏淹掉真告警；③ 对空槽毫无意义。
        #   ★ 修：**先查该槽的 CPIN 是否真的"有卡但没枚举完"**——
        #     空槽的 AT+CPIN? 直接回 error（无卡），有卡才是空串/READY。
        #     只有"回 error 之外的异常" 才值得复位。
        #   同时加**连续失败上限 3 次**，超了就彻底放弃（等用户插卡后自动复位）。
        _sm_n0=$(cat "/tmp/.sim_cfun_reset_n$_slot_no" 2>/dev/null)
        case "$_sm_n0" in ''|*[!0-9]*) _sm_n0=0 ;; esac
        [ "$_sm_n0" -ge 3 ] && continue

        # 用 ofono 的 Locked/PinRequired 判断"是否真的有卡"（纯 DBus，不抢 AT）
        _pinreq=$(dbus-send --system --print-reply --dest=org.ofono "$_ril" org.ofono.SimManager.GetProperties 2>/dev/null \
                  | sed -n '/string "PinRequired"/{n;s/.*string "\(.*\)".*/\1/p;}')
        # PinRequired 非 none 说明卡存在且要 PIN；none 时再靠 AT+CPIN? 的返回形态判断
        cpout=$(ATCMD_NODE=$_ril AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CPIN?' 2>/dev/null)
        case "$cpout" in
            *error*|*ERROR*|'')
                # 明确"无卡/读不到" → 空槽，不做 CFUN 复位（只做一次 SimRefresh 就够）
                _na_ts=$(cat "/tmp/.sim_empty_ts$_slot_no" 2>/dev/null)
                case "$_na_ts" in ''|*[!0-9]*) _na_ts=0 ;; esac
                _na_now=$(date +%s 2>/dev/null); case "$_na_now" in ''|*[!0-9]*) _na_now=0 ;; esac
                if [ $(( _na_now - _na_ts )) -ge 600 ]; then
                    echo "$_na_now" > "/tmp/.sim_empty_ts$_slot_no" 2>/dev/null
                    logi "SIM看护: $_ril 无卡（CPIN 报错），不打扰射频"
                fi
                continue
                ;;
        esac

        # 从 CPIN 回包解析出状态值（READY / SIM PIN / 等）
        _pin0=$(printf '%s\n' "$cpout" | sed -n 's/^+CPIN: *//p' | tr -d '\r\n' | sed -n 1p)
        if [ "$_pin0" != "READY" ]; then
            _cr_ts=$(cat "/tmp/.sim_cfun_reset_ts$_slot_no" 2>/dev/null)
            case "$_cr_ts" in ''|*[!0-9]*) _cr_ts=0 ;; esac
            _cr_now=$(date +%s 2>/dev/null); case "$_cr_now" in ''|*[!0-9]*) _cr_now=0 ;; esac
            if [ $(( _cr_now - _cr_ts )) -ge 120 ]; then
                echo "$_cr_now" > "/tmp/.sim_cfun_reset_ts$_slot_no" 2>/dev/null
                echo $((_sm_n0 + 1)) > "/tmp/.sim_cfun_reset_n$_slot_no" 2>/dev/null
                ATCMD_NODE=$_ril AT_CMD_TIMEOUT=10 /sbin/atcmd 'AT+CFUN=0' >/dev/null 2>&1
                sleep 2
                ATCMD_NODE=$_ril AT_CMD_TIMEOUT=10 /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
                _pi=0
                while [ "$_pi" -lt 10 ]; do
                    sleep 2; _pi=$((_pi + 1))
                    _pin1=$(ATCMD_NODE=$_ril AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CPIN?' 2>/dev/null \
                            | sed -n 's/^+CPIN: *//p' | tr -d '\r\n' | sed -n 1p)
                    [ "$_pin1" = "READY" ] && break
                done
                if [ "$_pin1" = "READY" ]; then
                    logi "SIM已重新枚举: $_ril CFUN复位后 CPIN=READY（${_pi}x2s）"
                    rm -f "/tmp/.sim_cfun_reset_n$_slot_no" 2>/dev/null
                    dbus-send --system --print-reply --dest=org.ofono "$_ril" \
                        org.ofono.SimManager.SimRefresh >/dev/null 2>&1
                    sleep 3
                else
                    logw "SIM CFUN复位后仍 CPIN=$_pin1($_ril)，第$((_sm_n0+1))次/最多3次"
                fi
                continue
            fi
        fi

        # ★★ 2026-12-19 修「拔卡后每 20s 刷一条 SIM丢失自愈、反复 SimRefresh」：
        #   用户**主动拔掉卡2** 后，_known（历史 ICCID）仍然存在 → 每 15~20s 就判
        #   "丢失"并 SimRefresh 一次。SIM REFRESH 会让 ofono 重新枚举 SIM，
        #   在另一槽正在做网络注册时**会干扰 AT/RIL 通道**（实测拖慢注网 3 分钟）。
        #   而且对空槽反复刷新毫无意义。
        #   ★ 修：给每个槽独立冷却（5 分钟）+ 连续 3 次无效就彻底放弃，直到
        #     该槽重新出现 Present=true 才复位。
        _sm_n=$(cat "/tmp/.sim_reinit_n$_slot_no" 2>/dev/null)
        case "$_sm_n" in ''|*[!0-9]*) _sm_n=0 ;; esac
        _sm_ts=$(cat "/tmp/.sim_reinit_ts$_slot_no" 2>/dev/null)
        case "$_sm_ts" in ''|*[!0-9]*) _sm_ts=0 ;; esac
        _sm_now=$(date +%s 2>/dev/null); case "$_sm_now" in ''|*[!0-9]*) _sm_now=0 ;; esac
        # 连续 3 次都刷不出卡 → 认为该槽确实没卡，不再刷（等用户插卡后自动复位）
        [ "$_sm_n" -ge 3 ] && continue
        [ $(( _sm_now - _sm_ts )) -ge 300 ] || continue
        echo "$_sm_now" > "/tmp/.sim_reinit_ts$_slot_no" 2>/dev/null
        echo $((_sm_n + 1)) > "/tmp/.sim_reinit_n$_slot_no" 2>/dev/null
        dbus-send --system --print-reply --dest=org.ofono "$_ril" \
            org.ofono.SimManager.SimRefresh >/dev/null 2>&1
        logi "SIM丢失自愈: $_ril Present=false，已发 SimRefresh(第$((_sm_n+1))次/最多3次)"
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
    # ★ 2026-12-18：仅5G 时以 conf netmode_ril 为准（用户选的那张卡才是持 NR 的），
    #   否则数据卡与持 NR 卡不是同一张，会对着错槽做 RegisterManually。
    if [ "$_cp_pref" = "NR 5G only" ]; then
        _cp_ril=$(conf_get netmode_ril 2>/dev/null)
    else
        _cp_ril=""
    fi
    case "$_cp_ril" in
        /ril_0|/ril_1) ;;
        *)
            _cp_ril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
                      | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n 1)
            ;;
    esac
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
        ''|*[!0-9]*) 
            # ★★ 2026-12-18 新增「manual 无运营商」救援（实测断网真因之一）：
            #   AT+COPS? 回 `1`（mode=manual 但**没有运营商**，无 PLMN 字段）时，
            #   ofono 的 MCC/MNC 也全空 → 上面直接 return，**永远不自愈**。
            #   实测该状态下 CEREG=2,8（仅紧急服务）、CGATT=0、PDP 报 NotAttached，
            #   整机断网，靠重启才能恢复。这种坏档通常是我方 RegisterManually 被打断
            #   或卡片被拒后残留的。
            #   救援：manual 且无 PLMN → 仅5G 时**重新 RegisterManually 到主网**，
            #   其余档位才恢复自动选网（Register）。
            # ★★ 2026-12-19 修「锁5G 反复掉网」的**拉锯**：
            #   原来这里无条件 `Register`（恢复 auto）。但仅5G 档位下 auto 会
            #   立刻去选**电信 46011**（实测 AT+COPS=? 里电信 forbidden 却信号强），
            #   于是形成死循环：
            #     RegisterManually 46000 → 稳定 → 某次被打断变 manual 无运营商
            #     → 本段 Register(恢复 auto) → auto 选到 46011 → CEREG 2,8 断网
            #     → "纠回主网"再 RegisterManually 46000 → 又被 auto 打断 …
            #   日志实锤：`PLMN纠回主网: 当前 46011 -> 46000/NR` 与
            #   `COPS 停在 manual 无运营商，已恢复自动选网` 交替出现。
            #   ★ 仅5G 必须**锁死在主网**，绝不能放回 auto。
            if [ "$_cp_mode" = "manual" ]; then
                _mr_ts=$(cat /tmp/.cops_manual_rescue_ts 2>/dev/null)
                case "$_mr_ts" in ''|*[!0-9]*) _mr_ts=0 ;; esac
                _mr_now=$(date +%s 2>/dev/null); case "$_mr_now" in ''|*[!0-9]*) _mr_now=0 ;; esac
                if [ $(( _mr_now - _mr_ts )) -ge 90 ]; then
                    echo "$_mr_now" > /tmp/.cops_manual_rescue_ts 2>/dev/null
                    if [ "$_cp_pref" = "NR 5G only" ]; then
                        _mrp=$(_expected_plmn "$_cp_ril" 2>/dev/null)
                        case "$_mrp" in ''|*[!0-9]*) _mrp="" ;; esac
                        if [ -n "$_mrp" ]; then
                            dbus-send --system --print-reply --reply-timeout=25000 --dest=org.ofono "$_cp_ril" \
                                org.ofono.NetworkRegistration.RegisterManually string:"$_mrp" variant:string:NR >/dev/null 2>&1
                            logw "COPS 停在 manual 无运营商($_cp_ril)，仅5G 已重锁主网 $_mrp/NR"
                        fi
                    else
                        dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
                            org.ofono.NetworkRegistration.Register >/dev/null 2>&1
                        logw "COPS 停在 manual 无运营商($_cp_ril)，已恢复自动选网救援"
                    fi
                fi
            fi
            return 0
            ;;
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
    # ★★ 2026-12-19 最关键的判据（放在一切干预之前）：
    #   实测现场：卡1 = 移动物联卡，SIM MCC/MNC = 460/**13**，
    #   但 `AT+COPS=?` 扫描出的**网络侧 PLMN 是 46000**
    #   （`CHINA MOBILE / CMCC / 46000 / act=11`；46011 电信=forbidden、
    #     46001 联通=forbidden）。
    #   → **物联卡的 SIM MNC 与网络 PLMN 本来就不相等**，这是写卡常态，不是故障。
    #   旧逻辑按"完整 PLMN 相等"判断 → 认为 46000 是错的 → 反复
    #   `RegisterManually 46013`（该网络**不存在**）→ 被拒 → fallback 到电信 46011
    #   → Status=emergency、CEREG 2,8、CSQ=99,99 → **锁 5G 直接没网**，
    #   并且每 60s 重试一次，永远好不了。
    #   ★ 因此：**只要 MCC 相同（同国家），就认为注册是正常的，立即返回**，
    #     完全不做 RegisterManually / Register。网络侧 PLMN 是权威，
    #     SIM 的 MNC 只是写卡值，不可用来"纠正"网络。
    _cp_mcc_cur=${_cp_cur%???}
    _cp_mcc_want=${_cp_want%???}
    # 同 MCC：一般是正常的，但**有一个必须纠正的场景**：
    #   卡是移动（_cp_want=46000），却注册到了**同 MCC 的别家网络**（如电信 46011）。
    #   实测现场（用户报障「锁5G 没网」的直接原因）：
    #     · `AT+COPS=?` → `(1,CHINA MOBILE,CMCC,46000,11)` available ✓
    #                       `(2,CHN-TELECOM,CTCC,46011,11)` **forbidden**
    #     · 但自动选网偏偏选了 **forbidden 的 46011** → Status=emergency、
    #       CEREG 2,8、CSQ=99,99 → 断网；而此时移动 46000 其实**完全可用**
    #       （手动 `RegisterManually 46000 NR` 立刻 CEREG 2,1 / n41 / ping 0%）。
    #   → 所以：**同 MCC 不同 MNC，且当前不是我们的目标网络** 时，仍要纠正一次
    #     （限速 120s，避免打断正常注册），把它拉回自己的主网。
    #   → 相同 MNC 或已在本网就什么都不做，绝不无脑重注册。
    if [ "$_cp_mcc_cur" = "$_cp_mcc_want" ] && [ -n "$_cp_mcc_cur" ]; then
        if [ "$_cp_cur" = "$_cp_want" ]; then
            # 已在主网：清理干预痕迹，直接放过
            rm -f /tmp/.emergency_retry_n /tmp/.plmn_correct_ts /tmp/.plmn_manual_ts 2>/dev/null
            return 0
        fi
        # ★★★ 2026-12-20 修「仅5G反复掉网死循环」：
        #   46011 是移动 SA 驻留时常见的 TDD 网络标识（与 46000 同 MCC=460，
        #   都是中国移动）。原逻辑见「同 MCC 但 MNC 不同」就 RegisterManually
        #   纠回 46000，会把**已经注册成功的 SA**强行打断 → CEREG 掉 2,0/8
        #   → 触发 NR 重抢 + manual 救援 → 又纠回 → 死循环（实测仅5G 90s 内
        #   反复 manual 无网、ping 不通）。
        #   ★ 判据：同 MCC 且**当前已 registered** → 这是正常注册，绝不干预。
        #   全国的物联卡/移动卡 SA 驻留 46011 都属此类。只有 emergency/lost
        #   （未真正注册）时才需要纠正回主网。
        if [ "$_cp_status" = "registered" ]; then
            rm -f /tmp/.plmn_manual_ts 2>/dev/null
            return 0
        fi
        # 同 MCC 但不在主网且未注册（emergency/lost）：限速纠正回主网
        if [ "$_cp_pref" = "NR 5G only" ]; then
            _cp_tech=NR
        else
            _cp_tech=LTE
        fi
        _mm_last=$(cat /tmp/.plmn_manual_ts 2>/dev/null)
        case "$_mm_last" in ''|*[!0-9]*) _mm_last=0 ;; esac
        _mm_now=$(date +%s 2>/dev/null); case "$_mm_now" in ''|*[!0-9]*) _mm_now=0 ;; esac
        if [ $(( _mm_now - _mm_last )) -ge 120 ]; then
            echo "$_mm_now" > /tmp/.plmn_manual_ts 2>/dev/null
            dbus-send --system --print-reply --reply-timeout=25000 --dest=org.ofono "$_cp_ril" \
                org.ofono.NetworkRegistration.RegisterManually string:"$_cp_want" variant:string:"$_cp_tech" >/dev/null 2>&1
            logi "PLMN纠回主网($_cp_pref): 当前 $_cp_cur -> $_cp_want/$_cp_tech"
        fi
        return 0
    fi

    if [ "$_cp_cur" != "$_cp_want" ]; then
        # ★★ 2026-12-18 修「仅5G 下卡2 每隔一分钟掉一次注册」：
        #   实测日志 `PLMN校验纠正(NR 5G only): cur=46011 -> 46000/NR`。
        #   46011 与 46000 **同属中国移动（MCC=460）**，只是 MNC 不同
        #   （460/11 是移动 TDD 网络标识，SA 驻留时 SA 小区常报 46011）。
        #   旧逻辑要求 MNC **完全等于** SIM 的 HPLMN（46000），于是把正常注册判为"错误"，
        #   强行 RegisterManually 46000/NR → **把刚稳定下来的 SA 注册打断** →
        #   CEREG 掉 2,0 / CGATT=0 → 断网一分钟再自己爬回来，循环往复。
        #   ★ 正确判据：**只比 MCC（前 3 位）**。同一国家同一运营商的不同 MNC
        #     是正常的网络内部标识，不该干预；只有跨 MCC（漫游到别国/别家）才纠正。
        _cp_mcc_cur=${_cp_cur%???}
        _cp_mcc_want=${_cp_want%???}
        if [ "$_cp_mcc_cur" != "$_cp_mcc_want" ]; then
            # 纠正限速：两次强制注册至少间隔 60s，避免把刚起来的注册又打断
            _cp_last=$(cat /tmp/.plmn_correct_ts 2>/dev/null)
            case "$_cp_last" in ''|*[!0-9]*) _cp_last=0 ;; esac
            _cp_now=$(date +%s 2>/dev/null); case "$_cp_now" in ''|*[!0-9]*) _cp_now=0 ;; esac
            if [ $(( _cp_now - _cp_last )) -ge 60 ]; then
                echo "$_cp_now" > /tmp/.plmn_correct_ts 2>/dev/null
                dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_cp_ril" \
                    org.ofono.NetworkRegistration.RegisterManually string:"$_cp_want" variant:string:"$_cp_tech" >/dev/null 2>&1
                logi "PLMN校验纠正($_cp_pref): MCC $_cp_mcc_cur -> $_cp_mcc_want"
            fi
        elif [ "$_cp_status" = "emergency" ]; then
            # ★★ 2026-12-19 核心修复（用户报障「卡1 锁5G 没网」）：
            #   实测现场：卡1 = 移动卡（SIM MCC=460/MNC=13），但**网络侧 PLMN 是 46000**
            #   （`AT+COPS=?` 扫描确认：`CHINA MOBILE / CMCC / 46000 / act=11`，
            #     而 46011 电信是 **forbidden(2)**、46001 联通 forbidden(3)）。
            #   也就是说：**物联卡的 SIM MNC(13) 与网络侧 PLMN(46000) 本来就不相等**，
            #   这是物联卡/虚拟运营商的常态，不是错误！
            #   旧逻辑把 `_cp_cur(46000) != _cp_want(46013)` 当"异常"→ 反复
            #   Register / RegisterManually 46013（**该网络根本不存在**）→
            #   被网络拒绝 → 退回电信(46011) → Status=emergency、CEREG 2,8、
            #   CSQ=99,99 → **锁5G 直接没网**，且每 60s 重试一次永不恢复。
            #   日志实锤：`PLMN校验: cur=46011 仍 emergency，已触发自动重选` 刷几十次。
            #   ★ 正确做法：**MCC 相同（同国家）就一律认为注册是正常的**，
            #     无论 MNC 是否相等 —— 网络侧 PLMN 才是权威，SIM MNC 只是写卡值。
            #     真正的异常只有一个：拿不到本网服务（CEREG 非 1/5 且 CGATT=0 且长期无数据），
            #     那属于覆盖/硬件问题，靠 Register 是救不回来的，只会更糟。
            _ce_ok=0
            # CEREG 正向证据：stat=1(本地)/5(漫游) → 注册正常，直接放过
            _ce_st=$(ATCMD_NODE=$_cp_ril AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CEREG?' 2>/dev/null \
                     | sed -n 's/^+CEREG: *//p' | cut -d, -f2 | tr -dc '0-9')
            case "$_ce_st" in 1|5) _ce_ok=1 ;; esac
            if [ "$_ce_ok" = "1" ]; then
                # CEREG 说已注册 → ofono 的 emergency 只是属性滞后，不干预
                rm -f /tmp/.emergency_retry_n 2>/dev/null
                return 0
            fi
            # CEREG 也没注册才考虑重选，但严格限速 + 上限（见下）
            _ce_n=$(cat /tmp/.emergency_retry_n 2>/dev/null)
            case "$_ce_n" in ''|*[!0-9]*) _ce_n=0 ;; esac
            if [ "$_ce_n" -ge 6 ]; then
                # 已经重试够了，暂停 10 分钟再考虑（避免刷日志 + 反复打断）
                _ce_cd=$(cat /tmp/.emergency_cool 2>/dev/null)
                case "$_ce_cd" in ''|*[!0-9]*) _ce_cd=0 ;; esac
                _ce_now=$(date +%s 2>/dev/null); case "$_ce_now" in ''|*[!0-9]*) _ce_now=0 ;; esac
                if [ $(( _ce_now - _ce_cd )) -ge 600 ]; then
                    echo "$_ce_now" > /tmp/.emergency_cool 2>/dev/null
                    echo 0 > /tmp/.emergency_retry_n 2>/dev/null
                fi
                return 0
            fi
            _cp_last=$(cat /tmp/.plmn_correct_ts 2>/dev/null)
            case "$_cp_last" in ''|*[!0-9]*) _cp_last=0 ;; esac
            _cp_now=$(date +%s 2>/dev/null); case "$_cp_now" in ''|*[!0-9]*) _cp_now=0 ;; esac
            if [ $(( _cp_now - _cp_last )) -ge 60 ]; then
                echo "$_cp_now" > /tmp/.plmn_correct_ts 2>/dev/null
                echo $((_ce_n + 1)) > /tmp/.emergency_retry_n 2>/dev/null
                dbus-send --system --print-reply --dest=org.ofono "$_cp_ril" \
                    org.ofono.NetworkRegistration.Register >/dev/null 2>&1
                logi "PLMN校验: cur=$_cp_cur 仍 emergency(第$((_ce_n+1))次)，已触发自动重选"
            fi
        elif [ "$_cp_status" = "registered" ]; then
            # 注册成功：清掉 emergency 重试计数
            rm -f /tmp/.emergency_retry_n 2>/dev/null
        fi
        # 注意：同 MCC 不同 MNC（如 46011 vs 46000）**一律不干预** —— 那是正常的。
    elif [ "$_cp_pref" = "NR 5G only" ] && [ "$_cp_mode" = "auto" ]; then
        # 仅5G档：保持手动 NR，防止 RIL 自动跳到 n78 的其他运营商（同样限速）
        _cp_last=$(cat /tmp/.plmn_manual_ts 2>/dev/null)
        case "$_cp_last" in ''|*[!0-9]*) _cp_last=0 ;; esac
        _cp_now=$(date +%s 2>/dev/null); case "$_cp_now" in ''|*[!0-9]*) _cp_now=0 ;; esac
        if [ $(( _cp_now - _cp_last )) -ge 60 ]; then
            echo "$_cp_now" > /tmp/.plmn_manual_ts 2>/dev/null
            dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono "$_cp_ril" \
                org.ofono.NetworkRegistration.RegisterManually string:"$_cp_want" variant:string:NR >/dev/null 2>&1
        fi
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
    # ★★ 2026-12-19：**档位非法校正对所有档位生效**（原来只在「仅5G」里）。
    #   实测 reboot 后 auto 档读回 `131,0`（空槽被 RIL 冲成 0），
    #   而旧逻辑因为 `_pref` 不是「仅5G」就直接跳过整段 → 非法档位永不修复。
    #   空槽的 0 会让 4G 侧也让不了位，实测会导致搜网变慢/不稳。
    #   这里无条件检查并补合法组合（合法就不碰）。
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
            # 档位非法（含读回 0，实测会导致卡搜不到网）。
            # ★★ 2026-12-18 修复：原来**硬编码 128,1**（槽1 持 NR）。但用户完全可能把
            #   仅5G 设在**卡2**（conf netmode_ril=/ril_1，档位应为 `1,128`）。
            #   硬写 128,1 会把用户的 5G 抢回卡1、把卡2 压成 LTE ——
            #   这就是"给卡2 选 5G，过 10 秒又变回卡1"的直接原因之一。
            #   现在按 conf 里记录的持 NR 槽决定，兜底才是槽1。
            # ★★ 2026-12-19 修「开机后档位被冲成 131,0」：
            #   实测 reboot 后 AT 读回 `131,0`（槽2=0 非法，因为空槽 RIL 冲成 0）。
            #   但旧逻辑**只看 netmode_ril**、硬补 `128,1`（仅5G），
            #   完全无视用户的 `netmode_pref=NR 5G/LTE auto` →
            #   把用户的自动档悄悄改成"仅5G"，而当时移动信号弱 → 直接断网。
            #   ★ 正确做法：**先看用户选的是什么档位**：
            #     · 仅5G            → 128,1（槽1持）或 1,128（槽2持）
            #     · 其他/自动/4G    → 131,3（自动 + 槽2 让位4G）
            #   槽位来自 netmode_ril，但"目标档值"来自 netmode_pref。
            _nr_ril=$(conf_get netmode_ril 2>/dev/null)
            _pref_fix=$(conf_get netmode_pref 2>/dev/null)
            case "$_pref_fix" in
                "NR 5G only")
                    case "$_nr_ril" in
                        /ril_1) _fix_pair='1,128'; _fix_slot=/ril_1 ;;
                        *)      _fix_pair='128,1'; _fix_slot=/ril_0 ;;
                    esac
                    ;;
                "LTE only")
                    # 仅4G：两槽都只 4G
                    _fix_pair='3,3'; _fix_slot=/ril_0
                    ;;
                *)
                    # 自动 / 5G+4G：槽1 自动 131，槽2 让位 3
                    case "$_nr_ril" in
                        /ril_1) _fix_pair='3,131'; _fix_slot=/ril_1 ;;
                        *)      _fix_pair='131,3'; _fix_slot=/ril_0 ;;
                    esac
                    ;;
            esac
            /sbin/atcmd "AT+SPTESTMODE=$_fix_pair" >/dev/null 2>&1
            sleep 2
            _rb=$(/sbin/atcmd 'AT+SPTESTMODE?' 2>/dev/null \
                  | sed -n 's/^+SPTESTMODE: *//p' | cut -d, -f1,2 | tr -d ' \r')
            if [ "$_rb" = "$_fix_pair" ]; then
                ATCMD_NODE=$_fix_slot /sbin/atcmd 'AT+CFUN=0' >/dev/null 2>&1
                sleep 1
                ATCMD_NODE=$_fix_slot /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
                logi "网模回放: 档位非法($_atpair) 已补 $_fix_pair 并复位$_fix_slot"
            else
                logw "网模回放: 档位非法($_atpair)，写 $_fix_pair 失败(回读=$_rb)，不再重试"
            fi
        fi
    # 非仅5G 且偏好刚被改过：恢复自动选网，清掉手动 PLMN
    if [ "$_pref" != "NR 5G only" ] && [ "$_changed" = "1" ]; then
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
# ★ 2026-12-18：BEACON 基准变量提前定义（_ap_start 成功时要重锚，它在下面才用到）
BEACON_LAST=/tmp/.ap_beacon_last
BEACON_MISS=/tmp/.ap_beacon_miss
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
    # ★ 2026-12-18：重启后 wlan0 计数器清零/重建，必须重锚 beacon 基准，
    #   否则下一拍会拿"新值 vs 重启前旧值"比较，永远判无增长 → 自锁死循环重启。
    : > "$BEACON_MISS" 2>/dev/null
    _ap_tx=$(cat /sys/class/net/"$IFACE"/statistics/tx_packets 2>/dev/null)
    _ap_rx=$(cat /sys/class/net/"$IFACE"/statistics/rx_packets 2>/dev/null)
    case "$_ap_tx" in ''|*[!0-9]*) _ap_tx=0 ;; esac
    case "$_ap_rx" in ''|*[!0-9]*) _ap_rx=0 ;; esac
    printf '%s' "$((_ap_tx + _ap_rx))" > "$BEACON_LAST" 2>/dev/null
    return 0
}

# ★ 2026-12-15 修「hostapd 假活」：进程在、state=ENABLED，但 beacon 不发(tx_packets=0)。
#   根因：反复重载驱动后 hostapd 卡在半死态；原 _ap_alive 只看进程存在，永不重启。
#   对策：用 tx_packets 增量判活。beacon 约 2 个/秒，连续 2 次巡检(20s)无增长才判假活，
#   避免刚启动时短暂 0 的误判。用文件记录上次计数 + 失败次数。
_ap_beacon_ok() {
    [ -d /sys/class/net/"$IFACE" ] || return 1
    _tx=$(cat /sys/class/net/"$IFACE"/statistics/tx_packets 2>/dev/null)
    _rx=$(cat /sys/class/net/"$IFACE"/statistics/rx_packets 2>/dev/null)
    [ -n "$_tx" ] || return 1
    [ -n "$_rx" ] || _rx=0

    # ★★ 2026-12-18 修「AP 每分钟重启一次（一天 561 次），WiFi 客户端反复掉线」：
    #   原来 beacon 探活只看 tx_packets 增长。但**没有客户端连着时**，AP 只有少量
    #   管理帧，实测 60s 只涨 9 个包、甚至连续 15s 完全不动 → 每两拍（20s）就判
    #   "AP 楔死" → kill hostapd 重启。重启会踢掉已连客户端 → "能连上一会儿就断"。
    #   ★ 判据修正（双指标 + 宽宽容）：
    #     · tx **或** rx 任一增长 → 有流量，健康（客户端上传只涨 rx、下载只涨 tx）
    #     · 两者都不涨 → 累计 miss，连续 3 拍（≈30s）才判死（空闲 AP 本来就静默）
    _sum=$((_tx + _rx))
    _last=$(cat "$BEACON_LAST" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac

    # ★★ 2026-12-18 修「AP 每分钟重启一次、永远停不下来」的**死循环根因**：
    #   `_ap_start` 重启 hostapd 时 wlan0 会被重建，接口计数器**清零**（实测
    #   重启后 tx+rx 从 817087 掉回几百）。而 BEACON_LAST 还记着重启前的旧值，
    #   于是 "当前(几百) > 上次(817087)" **永远不成立** → 每拍都判"无增长" →
    #   立刻判死 → 再重启 → 计数器再次清零 → 又判死。这是一条自锁死循环，
    #   表现就是「AP 一分钟启动一次、一天几百次」，且每次重启都踢掉 WiFi 客户端。
    #   ★ 修法：计数器**回退**（当前 < 上次）说明接口被重建/清零，这不是"楔死"，
    #     而是"新账本"，应当**重锚**（把上次值更新为当前值）并视为健康。
    if [ "$_sum" -lt "$_last" ] 2>/dev/null; then
        : > "$BEACON_MISS" 2>/dev/null
        printf '%s' "$_sum" > "$BEACON_LAST" 2>/dev/null
        return 0
    fi

    if [ "$_sum" -gt "$_last" ] 2>/dev/null; then
        : > "$BEACON_MISS"; printf '%s' "$_sum" > "$BEACON_LAST"
        return 0
    fi
    printf '%s' "$_sum" > "$BEACON_LAST"
    _miss=$(cat "$BEACON_MISS" 2>/dev/null); case "$_miss" in ''|*[!0-9]*) _miss=0 ;; esac
    _miss=$((_miss + 1)); printf '%s' "$_miss" > "$BEACON_MISS"

    # ★★ 2026-12-18 决定性修复（AP 重启死循环的最后一段）：
    #   实测**没有客户端连着**时，wlan0 的 tx/rx 计数会连续几十秒**完全不变**
    #   （实例：tx+rx=817138 恒定，last 也是 817138，miss 累到 4）→ 判"楔死" →
    #   重启 hostapd。而重启后又没客户端 → 计数又不动 → 再判死 → 无限重启。
    #   这是"空闲 AP 被当成故障"的典型误判。
    #   ★ 真判据：**有没有关联客户端**。无客户端时 AP 本来就静默，只要
    #     hostapd 进程在 + state=ENABLED + 接口 up，就算健康，绝不重启。
    #     有客户端时才用计数增长判（那时不增长才真的可能是楔死）。
    _sta=$(hostapd_cli -p /mnt/data -i "$IFACE" all_sta 2>/dev/null | grep -c '^[0-9a-f][0-9a-f]:')
    if [ "${_sta:-0}" -le 0 ]; then
        # 无客户端：清空 miss，视为健康
        : > "$BEACON_MISS" 2>/dev/null
        return 0
    fi

    # ★★★ 2026-12-19 修「有客户端但空闲 → 每 3~6 分钟重启一次 AP」：
    #   实测（2026-12-19 18:20，1 个客户端在线但手机待机）：
    #     · wlan0 tx_packets=2676、rx_packets=1872，**30 秒内完全不变**（+0/+0）
    #     · miss 累到 5（阈值 4）→ 每 3~6 分钟判"楔死" → kill hostapd 重启
    #     · 16:00 之后重启了 **22 次**（日志 17:28/17:32/17:33/17:39/17:45/17:50…）
    #   ★ 根因：**已关联但空闲的客户端不产生任何数据帧**，而 beacon/管理帧
    #     不改变 tx_packets（本机驱动把 beacon 计到别处）。所以「计数不增长」
    #     在有客户端但空闲时**同样是正常的**，不能作为楔死判据。
    #   ★ 真正可靠的活性判据是 **hostapd 自己的状态机**：
    #     `status` 里 `state=ENABLED` + 进程存活 + 接口 up → AP 一定是健康的
    #     （楔死时 hostapd_cli 会连不上，或 state 变成 DISABLED/其他）。
    #   → 现在：先用 hostapd state 判定；只有 **state 读不到**（cli 连不上）
    #     且计数**连续 4 拍不增长**时，才判死。这样空闲客户端不再误判。
    _hst=$(hostapd_cli -p /mnt/data -i "$IFACE" status 2>/dev/null | sed -n 's/^state=//p')
    case "$_hst" in
        ENABLED)
            # AP 状态机健康 → 无论计数是否增长都算活着
            : > "$BEACON_MISS" 2>/dev/null
            printf '%s' "$_sum" > "$BEACON_LAST" 2>/dev/null
            return 0
            ;;
        '')
            # cli 连不上（可能 socket 被重建），退回到计数判定
            ;;
        *)
            # state 明确不是 ENABLED（DISABLED/COUNTRY_UPDATE 等）→ 真异常
            return 1
            ;;
    esac

    [ "$_miss" -lt 4 ] && return 0
    return 1
}
_ap_alive() {
    [ -f "$AP_PID" ] && kill -0 "$(cat "$AP_PID" 2>/dev/null)" 2>/dev/null || return 1

    # ★★ 2026-12-19 新增（破坏性验证发现）：**运行中 rfkill soft-block 无人解除**。
    #   实测把 /sys/class/rfkill/rfkill*/soft 写成 1 后，wlan0 变 down，
    #   `ip link set wlan0 up` 直接回 `Operation not possible due to RF-kill`，
    #   而 `_ap_start` 里的 `rfkill unblock wlan` 只在**启动那一刻**执行，
    #   运行中被重新 block（connman 掉电 / 驱动重载 / 面板开关）就永远 down，
    #   客户端搜不到 SSID。与老机 hotspot_ensure 的修法同源。
    #   纯内建判断 + 一次 rfkill 调用（只在确实被 block 时）。
    _rf_blocked=0
    for _rf in /sys/class/rfkill/rfkill*; do
        [ -d "$_rf" ] || continue
        _rt=""
        read -r _rt < "$_rf/type" 2>/dev/null
        [ "$_rt" = "wlan" ] || continue
        _rs=""
        read -r _rs < "$_rf/soft" 2>/dev/null
        [ "$_rs" = "1" ] && _rf_blocked=1
    done
    if [ "$_rf_blocked" = "1" ]; then
        rfkill unblock wlan 2>/dev/null
        rfkill unblock wifi 2>/dev/null
        for _rf in /sys/class/rfkill/rfkill*; do
            _rt=""
            read -r _rt < "$_rf/type" 2>/dev/null
            [ "$_rt" = "wlan" ] && printf '0' > "$_rf/soft" 2>/dev/null
        done
        sleep 1
        logw "wlan0 曾被 rfkill soft-block，已解除"
    fi

    # ★★ 2026-12-18 修「AP 反复重启 552 次 / WiFi 时好时坏」：
    #   实测 wlan0 会**自己变成 down**（operstate=down、carrier=0），而 hostapd 进程
    #   还活着。旧逻辑只看 tx_packets 增长，接口 down 就没流量 → 判"AP 楔死" →
    #   kill 掉 hostapd 重启。但新起的 hostapd 又会把接口弄回 down（射频未就绪时），
    #   于是 每 10s 重启一次，一天刷 552 次 `AP 已启动`，WiFi 客户端反复掉线。
    #   ★ 实测 `ip link set wlan0 up` 一步就能救回（operstate=up、carrier=1）。
    #   所以这里**先修接口**：down 就拉起来，拉起成功直接认为 AP 活着，
    #   不要重启 hostapd（重启反而更慢更容易丢配置）。
    _ops=$(cat /sys/class/net/"$IFACE"/operstate 2>/dev/null)
    case "$_ops" in
        up|unknown)
            ;;
        *)
            ip link set "$IFACE" up >/dev/null 2>&1
            sleep 1
            _ops=$(cat /sys/class/net/"$IFACE"/operstate 2>/dev/null)
            case "$_ops" in
                up|unknown)
                    loge "wlan0 曾为 down，已拉起接口（未重启 hostapd）"
                    : > "$BEACON_MISS" 2>/dev/null
                    return 0
                    ;;
            esac
            ;;
    esac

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
# ★★ 2026-12-18：桥与 DHCP 都由 connman 的 gadget tethering 提供。实测
#   connman 被重启（或切档震荡）后 gadget tethering 会变回 False、
#   tether 桥被删、67 端口消失 → WiFi 客户端连上却拿不到 IP（"WiFi 崩了"）。
#   所以这里先确保 tethering 是开的（幂等，已开则不动），再确保桥和成员。
_gadget_tether_ensure() {
    _tg=$(connmanctl technologies 2>/dev/null \
          | awk '/technology\/gadget/{f=1} f&&/Tethering/{print $3; exit}')
    [ "$_tg" = "True" ] && return 0
    connmanctl tether gadget on >/dev/null 2>&1
    sleep 2
    return 0
}

_bridge_in() {
    [ -d "/sys/class/net/$IFACE/brport" ] && return 0
    grep -qw "$IFACE" "/sys/class/net/$BRIDGE/brif" 2>/dev/null && return 0
    return 1
}

_bridge_ensure() {
    # ★ 先确保 connman gadget tethering 开着（DHCP 67 与桥的来源）
    _gadget_tether_ensure

    # ★★ 2026-12-18 关键修复（「WiFi 也崩了」的真因）：
    #   原来这里只做 `brctl addif`，**假定 tether 桥已存在**（它原本由 connman
    #   gadget tethering 建立）。实测：connman 重启/切档后会把桥整体删掉，
    #   此时 `brctl addif tether wlan0` 直接失败 → 桥不存在 → WiFi 客户端
    #   连上但拿不到 IP（DHCP/网关都挂在桥上），表现就是"WiFi 崩了"。
    #   修法：桥不存在就自己建（brctl addbr）+ 配 192.168.0.1/24 + 拉起，
    #   然后把 wlan0 加进去。这样不再依赖 connman 是否健在。
    _ne_rebind=""
    if [ ! -d "/sys/class/net/$BRIDGE" ]; then
        loge "网桥 $BRIDGE 不存在（connman 可能被重启），正在重建"
        brctl addbr "$BRIDGE" 2>/dev/null
        [ -d "/sys/class/net/$BRIDGE" ] || { logw "创建网桥 $BRIDGE 失败"; return 1; }
        ip addr add 192.168.0.1/24 dev "$BRIDGE" 2>/dev/null
        # 兼容原厂双网段（历史遗留，部分机型/客户端用 1.x）
        ip addr add 192.168.1.1/24 dev "$BRIDGE" 2>/dev/null
        ip link set "$BRIDGE" up 2>/dev/null
        logi "网桥 $BRIDGE 已重建并配置 192.168.0.1/24"
        # ★ 桥重建后必须让 dnsmasq 重新绑定：它启动时若 192.168.0.1 还不存在，
        #   bind-interfaces 会只绑 127.0.0.1 → WiFi 客户端解析不了域名。
        _ne_rebind=1
    fi

    # ★★ 2026-12-19 修「桥存在但缺 192.168.0.1」（破坏性验证发现）：
    #   原来只在"桥不存在"分支里配 IP。但 connman 重建桥时**只配 192.168.1.1**
    #   （gadget tethering 的默认网段），于是桥虽然在、wlan0 也在，
    #   却没有 192.168.0.1 —— 而 dnsmasq 的 listen-address 和面板入口都是 0.1
    #   → 客户端拿不到 DNS、面板打不开。
    #   ★ 改为**每轮幂等确保** 0.1 存在（ip addr add 重复执行只会报 EEXIST，无副作用）。
    if ip -4 addr show "$BRIDGE" 2>/dev/null | grep -q '192\.168\.0\.1/'; then
        :
    else
        ip addr add 192.168.0.1/24 dev "$BRIDGE" 2>/dev/null
        [ -e "/sys/class/net/$BRIDGE" ] && ip link set "$BRIDGE" up 2>/dev/null
        logw "网桥 $BRIDGE 缺 192.168.0.1，已补配（connman 只配了 1.x）"
        _ne_rebind=1
    fi

    if ! _bridge_in; then
        # wlan0 必须 UP 才能加桥（hostapd 起来后会置 UP）
        _j=0
        while [ "$_j" -lt 5 ]; do
            brctl addif "$BRIDGE" "$IFACE" 2>/dev/null
            sleep 1
            _bridge_in && { logi "wlan0 已加入 $BRIDGE 桥"; break; }
            _j=$((_j + 1))
        done
        _bridge_in || logw "wlan0 加桥失败（WiFi 客户端将无法获取 IP）"
    fi

    # ★ dnsmasq 重绑（只在桥刚重建时才做，避免每拍重起 DNS 打断解析）
    if [ "$_ne_rebind" = "1" ] && command -v ne_dns_apply >/dev/null 2>&1; then
        _dm=$(ne_dns_mode 2>/dev/null)
        case "$_dm" in direct|'') ;; *) ne_dns_apply "$_dm" >/dev/null 2>&1 ;; esac
        logi "dnsmasq 已重绑到新网桥地址"
    fi
    return 0
}

# ---- 3y. connmand 看护（★★ 2026-12-18）----
# 实测：connmand 也会**无声退出**（pidof 为空），而 /etc/inittab 里**没有 connmand
#   的 respawn**（只有 ofono/atrouter/pwrkeyd）。connman 一死：
#     · cellular service 全部消失 → 无法 connect → sipa_eth0 DOWN → 断网
#     · gadget tethering 状态丢失 → 67(DHCP) 消失、tether 桥被删 → WiFi 客户端拿不到 IP
#   所以必须由这里兜住。拉起后顺带确保 gadget tethering 是开的。
CONNMAN_RESTART_TS=/tmp/.connman_restart_ts
connman_ensure() {
    pidof connmand >/dev/null 2>&1 && return 0
    _now=$(date +%s 2>/dev/null); case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    _last=$(cat "$CONNMAN_RESTART_TS" 2>/dev/null); case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $(( _now - _last )) -ge 60 ] || return 0
    echo "$_now" > "$CONNMAN_RESTART_TS" 2>/dev/null

    loge "connmand 进程丢失，正在重新拉起"
    setsid /usr/sbin/connmand -n -d >/dev/null 2>&1 &
    sleep 8
    if ! pidof connmand >/dev/null 2>&1; then
        logw "connmand 拉起失败"
        return 1
    fi
    # gadget tethering 是 DHCP/桥的来源，起来后立刻确保它开着
    connmanctl tether gadget on >/dev/null 2>&1
    # 等 cellular service 重新枚举出来
    _i=0
    while [ "$_i" -lt 15 ]; do
        _n=$(connmanctl services 2>/dev/null | grep -c cellular)
        [ "$_n" -gt 0 ] && break
        sleep 2
        _i=$((_i + 1))
    done
    logi "connmand 已恢复，cellular service 数=${_n:-0}"
    return 0
}

# ---- 3z. rild 看护（★★ 2026-12-18 关键稳定性修复）----
# 实测事故：反复切换网络模式后，/usr/bin/sprdrild 会**直接消失**（进程没了），
#   紧接着 AT 全部返回 error、ofono 两个槽变 Online=false、connman 停在 idle、
#   sipa_eth0 DOWN → 彻底断网。而 /etc/inittab 里只有 ofono/atrouter/pwrkeyd 的
#   respawn，**没有 rild** → 挂了永远起不来，只能整机重启。这就是用户反馈的
#   「多切几次网络设备网络就崩」的最终原因。
# 对策：由 sz50d 每 10s 检查一次 rild 是否存在，丢失就按原厂命令重新拉起；
#   拉起后等 AT 可用，再重启 ofono 让它重新发现 modem（否则 ofono 停在旧状态）。
RILD_BIN=/usr/bin/sprdrild
RILD_LIB=/usr/lib/libsprd-ril.so
RILD_RESTART_TS=/tmp/.rild_restart_ts
rild_ensure() {
    pidof sprdrild >/dev/null 2>&1 && return 0
    # 冷却 60s，避免反复拉起（真硬件问题时不要刷屏/抖动）
    _now=$(date +%s 2>/dev/null); case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    _last=$(cat "$RILD_RESTART_TS" 2>/dev/null); case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    [ $(( _now - _last )) -ge 60 ] || return 0
    echo "$_now" > "$RILD_RESTART_TS" 2>/dev/null

    loge "rild 进程丢失，正在重新拉起"
    setsid "$RILD_BIN" -l "$RILD_LIB" >/dev/null 2>&1 &
    # 等 AT 可用（最多 20s）
    _i=0
    while [ "$_i" -lt 20 ]; do
        _a=$(AT_CMD_TIMEOUT=3 /sbin/atcmd 'AT' 2>/dev/null | tr -d '\r\n')
        case "$_a" in *OK*) break ;; esac
        sleep 1
        _i=$((_i + 1))
    done
    if [ "$_i" -ge 20 ]; then
        logw "rild 拉起后 AT 仍不可用（可能硬件/固件异常）"
        return 1
    fi
    logi "rild 已恢复 (${_i}s 后 AT 可用)，重启 ofono 重新发现 modem"
    # ofono 必须重启，否则它还停留在 rild 消失时的死状态（Online=false 且 SetProperty 报
    # NotAvailable/InProgress，实测无法靠 dbus 自行恢复）
    _op=$(cat /var/run/ofonod.pid 2>/dev/null)
    [ -n "$_op" ] || _op=$(pidof ofonod 2>/dev/null)
    [ -n "$_op" ] && kill -9 "$_op" 2>/dev/null
    sleep 12
    # inittab 有 respawn，会自动拉起；等它把 modem 认出来
    _j=0
    while [ "$_j" -lt 20 ]; do
        _on=$(dbus-send --system --print-reply --reply-timeout=4000 --dest=org.ofono /ril_0 \
              org.ofono.Modem.GetProperties 2>/dev/null | sed -n '/"Online"/{n;s/.*boolean \(.*\)/\1/p;}')
        [ "$_on" = "true" ] && break
        sleep 2
        _j=$((_j + 1))
    done
    logi "ofono 已重启，modem Online=${_on:-?}"
    return 0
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
NR_DEAD=0
while true; do
    _tick=$((_tick + 1))
    # Web终端(ttyd)看护放循环最前：不依赖 AP 启动结果，开机/重启后第一时间拉起
    command -v ttyd_ensure >/dev/null 2>&1 && ttyd_ensure
    # AT 采集线程看护：唯一发 AT 的常驻进程，被 kill/崩溃后负责拉起
    atcollect_ensure
    # ★ rild 看护（每 2 拍 ≈10s）：rild 是 AT/数据面的根，挂了 inittab 不会拉起，
    #   必须由这里兜住，否则整机断网且无法自愈（实测事故）
    [ $((_tick % 2)) -eq 0 ] && rild_ensure
    # ★ connmand 看护（每 2 拍 ≈10s）：connman 一死则断网 + WiFi 无 DHCP
    [ $((_tick % 2)) -eq 0 ] && connman_ensure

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
        # ★ 2026-12-18「仅5G」语义保持：绝不自动回落 LTE。
        #   SA-only 且 CEREG 非 1/5 时，只周期性重发档位 + 只复位目标槽重新抢 NR；
        #   是否退出「仅5G」只能由用户在面板明确选择。
        _npref=$(conf_get netmode_pref 2>/dev/null)
        if [ "$_npref" = "NR 5G only" ]; then
            # ★★ 2026-12-18 修复「给卡2 选 5G，过 10 秒又变回卡1」：
            #   原来这里 `_fril` 取的是 **GetDataCard（当前数据卡）**，且档位**硬编码
            #   128,1**（=槽1 持 NR）。用户把仅5G 设在卡2 时（conf netmode_ril=/ril_1，
            #   正确档位是 `1,128`），这段重抢逻辑一触发就把 5G 抢回卡1、把卡2 压成 LTE。
            #   日志实锤：`仅5G未注册，已重抢NR(128,1+目标槽复位+PLMN 46000)` 之后
            #   档位立刻从 `1,128` 变 `128,1`，槽2 act 从 11 掉到 7。
            #   ★ 现在：持 NR 的槽**以 conf netmode_ril 为准**（那是用户选的那个卡），
            #     档位按槽换算（槽1→128,1 / 槽2→1,128），不再把用户的 5G 抢到对面。
            _nr_ril=$(conf_get netmode_ril 2>/dev/null)
            case "$_nr_ril" in
                /ril_1) _fril=/ril_1; _regrab_pair='1,128' ;;
                /ril_0) _fril=/ril_0; _regrab_pair='128,1' ;;
                *)
                    # conf 没记录才退回数据卡（老行为）
                    _fril=$(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetDataCard 2>/dev/null \
                            | sed -n 's/.*object path "\([^"]*\)".*/\1/p' | head -n 1)
                    case "$_fril" in
                        /ril_1) _regrab_pair='1,128' ;;
                        *)      _fril=/ril_0; _regrab_pair='128,1' ;;
                    esac
                    ;;
            esac
            _cst=$(ATCMD_NODE=$_fril /sbin/atcmd 'AT+CEREG?' 2>/dev/null | sed -n 's/^+CEREG: *//p' | cut -d, -f2 | tr -dc '0-9')
            # ★★ 2026-12-19 修「切到仅5G 后 120s 仍不自愈」：
            #   原来 `CGATT=0` 时 `NR_FAIL=0`（=不计失败），本意是"PS 未附着时别重抢"。
            #   但实测切 128 后 **CGATT 会先掉到 0**，于是计数永远归零 →
            #   **重抢逻辑永远不触发** → 只能靠网络自己慢慢恢复（实测 24×5s=120s 都不够）。
            #   而 SA 注册失败本来就常伴随 CGATT=0（没附着），不是"别管它"的信号。
            #   ★ 现在：stat=2（搜网中，正常过程）仍不计；其余情况**一律计入**，
            #     包括 CGATT=0。阈值也区分：
            #       · 路由已无 + CGATT=0（明显断了）→ 4 拍（2min）就重抢
            #       · 其他 → 6 拍（3min）
            case "$_cst" in
                1|5) NR_FAIL=0; NR_REGRAB=0; NR_DEAD=0 ;;
                2)   NR_FAIL=0 ;;   # 搜网中，不计失败也不重置 DEAD
                *)
                    _cg=$(ATCMD_NODE=$_fril AT_CMD_TIMEOUT=4 /sbin/atcmd 'AT+CGATT?' 2>/dev/null | sed -n 's/^+CGATT: *//p' | tr -dc '0-9')
                    if [ "$_cg" = "1" ]; then
                        NR_FAIL=$((NR_FAIL + 1))
                    else
                        # CGATT=0：确实没正常驻留，计入（但走更快的阈值）
                        NR_FAIL=$((NR_FAIL + 1))
                        NR_DEAD=$((NR_DEAD + 1))
                    fi
                    ;;
            esac
            # 阈值：明显断（CGATT=0 连续）用 4 拍，其他用 6 拍
            _nr_thr=6
            [ "${NR_DEAD:-0}" -ge 2 ] && _nr_thr=4
            if [ "$NR_FAIL" -ge "$_nr_thr" ] && [ "$NR_REGRAB" = "0" ]; then
                # 第一段：现场有 NR 小区但 SA 没驻留，重发已验证序列抢一次
                # ★ 重抢也加冷却（3min），否则会与切档/校验互相打断形成死循环
                _rg_ts=$(cat /tmp/.nr_regrab_ts 2>/dev/null)
                case "$_rg_ts" in ''|*[!0-9]*) _rg_ts=0 ;; esac
                _rg_now=$(date +%s 2>/dev/null); case "$_rg_now" in ''|*[!0-9]*) _rg_now=0 ;; esac
                if [ $(( _rg_now - _rg_ts )) -ge 180 ]; then
                    echo "$_rg_now" > /tmp/.nr_regrab_ts 2>/dev/null
                    /sbin/atcmd "AT+SPTESTMODE=$_regrab_pair" >/dev/null 2>&1
                    ATCMD_NODE=$_fril /sbin/atcmd 'AT+CFUN=0' >/dev/null 2>&1
                    sleep 1
                    ATCMD_NODE=$_fril /sbin/atcmd 'AT+CFUN=1' >/dev/null 2>&1
                    # ★★ 2026-12-19 修「卡1 锁5G 没网」的关键 bug：重抢 NR 时用的 PLMN 必须
                    #   是**这张卡的真实归属**（_expected_plmn 基于 SIM MCC/MNC），
                    #   不能读 `conf plmn_nr` —— 那个 key 是历史遗留的单槽缓存，
                    #   换卡/切卡后会残留**上一张卡的值**。
                    #   实测事故：conf 里 plmn_nr 残留 **46000（移动）**，而当时持 NR 的是
                    #   电信网络环境，重抢时 RegisterManually 46000 把卡硬拉到错误网络；
                    #   反过来卡1（移动 46013）被残留值带去注册电信 46011 →
                    #   Status=emergency、CEREG 2,8 → **锁5G 直接没网**，且每 90s 重抢一次
                    #   永远好不了。日志实锤：`已重抢NR(128,1@/ril_0+...+PLMN 46000)` 反复。
                    #   ★ 改为优先 `_expected_plmn $_fril`（SIM 真值），conf 只作最后兜底。
                    _plmn=$(_expected_plmn "$_fril" 2>/dev/null)
                    case "$_plmn" in ''|*[!0-9]*) _plmn=$(conf_get plmn_nr 2>/dev/null) ;; esac
                    case "$_plmn" in ''|*[!0-9]*) _plmn="" ;; esac
                    [ -n "$_plmn" ] && setsid sh -c "
                        sleep 8
                        dbus-send --system --print-reply --reply-timeout=20000 --dest=org.ofono $_fril \
                            org.ofono.NetworkRegistration.RegisterManually string:'$_plmn' variant:string:NR >/dev/null 2>&1
                    " >/dev/null 2>&1 &
                    NR_REGRAB=1
                    logi "仅5G未注册，已重抢NR($_regrab_pair@$_fril+目标槽复位+PLMN $_plmn)"
                fi
            elif [ "$NR_FAIL" -ge 12 ]; then
                # 仍无 SA 注册（≈6 分钟）：打开下一轮重抢窗口，档位始终是 $_regrab_pair
                NR_REGRAB=0
                logi "仅5G仍未注册(已重抢$NR_FAIL拍)，保持$_regrab_pair并准备下一轮重抢"
            fi
        else
            NR_FAIL=0; NR_REGRAB=0; NR_DEAD=0
        fi
    fi
    [ $((_tick % 6)) -eq 3 ] && _check_plmn
    # ★ 2026-12-18 SIM 射频看护独立节拍（每 3 拍 ≈15s）：
    #   切档时的 CFUN=0→1 若被打断，射频会停在 0，该槽 SIM 立刻"消失"
    #   （Present=false / CPIN error / CCID 空）。这比网模校对更紧急，
    #   所以从 30s 块里提出来单独跑，内部再用 15s 时间戳防抖。
    [ $((_tick % 3)) -eq 0 ] && sim_present_ensure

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

    # PDP 数据承载看护：★ 2026-12-18 由 30s 改成每 2 拍(≈10s)
    #   原因：切网络模式后 connman 不会自动连接，需要靠这里主动 connect 才会拉起
    #   sipa_eth0。30s 太慢，用户感知是"切完要等很久才有网"。
    #   该函数第一行就判「已有默认路由直接 return」，所以正常情况下开销为零。
    #   节拍错开（tick%2==0 且不是网模/PLMN 那两拍），避免与 ofono 操作互撞。
    if [ $((_tick % 2)) -eq 0 ]; then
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
