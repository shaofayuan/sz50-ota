#!/bin/sh
# perfmode.sh —— WiFi6 新机三模式：性能 / 均衡 / 省电
#
# 可调旋钮（实测 2026-12-15 深度逆向后更新）：
#   【即时层——切换不断网，默认使用】
#   1. CPU governor: performance(1.35GHz) / interactive(默认) / powersave(256MHz)
#   2. WiFi 运行时功率: iw dev wlan0 set txpower fixed <mBm>
#      性能 2100(21dBm) / 均衡 auto / 省电 1300(13dBm)
#      iw 工具固化在 /mnt/data/iwtool/iw.sh（OpenWrt iw 5.16 + 加载器）
#   3. 蜂窝功耗策略: AT+SPPWS（实测仅第1位二态有效，0=省电态/1=常规态）
#      注意：它不改变 RSRP/信号强度（面板信号是下行接收值，设备发射功率管不着）
#   【深度层——重载驱动，断网 10s，可选】
#   4. WiFi 功率表 aic_userconfig_8800d80.txt 逐速率值
#      性能 +2dBm(上限21) / 均衡原厂 / 省电 -4dBm(下限10)
#      改表必须重载驱动才生效；重载三步恢复见 _pm_deep_reload()
#   LED：用户明确不动。
#
# 重载代价：WiFi 断 5-15s、客户端重连、BSSID 变化（MAC 随机化），故默认只走即时层。

PERF_CONF=/home/root/fyapp/fyapp.conf
FW_CFG=/lib/firmware/aic8800D80/aic_userconfig_8800d80.txt
USER_CFG_DIR=/mnt/data/perfmode
ORIG_CFG=/mnt/userdata/aic_userconfig.orig

# conf 读写（与 common.sh 的 conf_get/conf_set 同格式，独立实现避免依赖）
_pm_conf_get() {
    sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$PERF_CONF" 2>/dev/null | tail -n1 | tr -d '\r'
}
_pm_conf_set() {
    _k=$1; _v=$2
    if grep -q "^$_k=" "$PERF_CONF" 2>/dev/null; then
        sed -i "s|^$_k=.*|$_k=$_v|" "$PERF_CONF"
    else
        printf '%s=%s\n' "$_k" "$_v" >> "$PERF_CONF"
    fi
}

# 生成三套功率表（从原厂表派生，幂等）
_pm_gen_tables() {
    mkdir -p "$USER_CFG_DIR" 2>/dev/null || return 1
    # 原厂表基准：优先用开机备份，否则当前表
    [ -f "$ORIG_CFG" ] || cp "$FW_CFG" "$ORIG_CFG" 2>/dev/null
    [ -f "$ORIG_CFG" ] || return 1

    # 均衡 = 原厂
    cp "$ORIG_CFG" "$USER_CFG_DIR/balanced.txt" 2>/dev/null

    # 性能 = 各档 +2，上限 21
    awk -F= '/^lvl_/{v=$2+2; if(v>21)v=21; print $1"="v; next} {print}' "$ORIG_CFG" \
        > "$USER_CFG_DIR/performance.txt" 2>/dev/null

    # 省电 = 各档 -4，下限 10
    awk -F= '/^lvl_/{v=$2-4; if(v<10)v=10; print $1"="v; next} {print}' "$ORIG_CFG" \
        > "$USER_CFG_DIR/powersave.txt" 2>/dev/null
}

# ---- 即时层：WiFi 运行时功率（iw，不断网）----
_pm_iw_power() {
    _mode=$1
    [ -x /mnt/data/iwtool/iw.sh ] || return 0
    case "$_mode" in
        performance) /mnt/data/iwtool/iw.sh dev wlan0 set txpower fixed 2100 >/dev/null 2>&1 ;;
        powersave)   /mnt/data/iwtool/iw.sh dev wlan0 set txpower fixed 1300 >/dev/null 2>&1 ;;
        *)           /mnt/data/iwtool/iw.sh dev wlan0 set txpower auto   >/dev/null 2>&1 ;;
    esac
}

# ---- 即时层：蜂窝功耗策略 SPPWS（不断网）----
# ★ 2026-12-15 实测澄清：SPPWS 不是"四参数功率策略"，而是第1位的二态开关：
#   写 2,2,2,2→回读1,1,1,1；写0,2,0,0→回读0,0,0,0（后3位无效，第1位2被钳制为1）
#   电流实测：SPPWS=1 平均 -16700，SPPWS=0 平均 -18900（充电态，1比0耗电略高）
#   → 性能模式用 =1（功耗略高），省电/均衡用 =0
#   ★ 重要：SPPWS 不改变 RSRP/CSQ（实测切换前后 RSRP idx 恒 76），
#     它调的是功耗状态，不是信号强度。面板信号=下行RSRP，设备发射功率无法改变自己收到的信号。
_pm_sppws() {
    _mode=$1
    case "$_mode" in
        performance) /sbin/atcmd 'AT+SPPWS=1,0,0,0' >/dev/null 2>&1 ;;
        *)           /sbin/atcmd 'AT+SPPWS=0,0,0,0' >/dev/null 2>&1 ;;
    esac
}

# ---- 即时层：CPU governor（不断网）----
_pm_cpu() {
    _mode=$1
    case "$_mode" in
        performance) _gov=performance ;;
        powersave)   _gov=powersave ;;
        *)           _gov=interactive ;;
    esac
    for _c in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -w "$_c" ] && echo "$_gov" > "$_c" 2>/dev/null
    done
}

# ---- 深度层：功率表 + 驱动重载（断网 10s）----
_pm_deep_reload() {
    _mode=$1
    _pm_gen_tables || return 1
    [ -f "$USER_CFG_DIR/$_mode.txt" ] || return 1
    cp "$USER_CFG_DIR/$_mode.txt" "$FW_CFG" 2>/dev/null || return 1
    # 父shell算好 mBm 值，拼进下面脚本文本（setsid 子shell不继承变量）
    _m_fixed=""
    case "$_mode" in performance) _m_fixed=2100 ;; powersave) _m_fixed=1300 ;; esac
    (
        /sbin/rmmod aic8800D80_fdrv >/dev/null 2>&1
        sleep 3
        /sbin/modprobe aic8800D80_fdrv >/dev/null 2>&1
        # ★ 实测：modprobe 后接口重新枚举需要 8s，sleep 太短 wlan0 会消失/DOWN
        sleep 8
        rfkill unblock wlan >/dev/null 2>&1
        ip link set wlan0 up >/dev/null 2>&1
        sleep 1
        # 重载后重新应用 iw 功率（驱动重载后可能丢失）；$_m_fixed 由父shell拼具体mBm
        [ -n "$_m_fixed" ] && /mnt/data/iwtool/iw.sh dev wlan0 set txpower fixed $_m_fixed >/dev/null 2>&1
        if ! hostapd_cli -p /mnt/data -i wlan0 ping 2>/dev/null | grep -q PONG; then
            _hp=$(ps | grep '[h]ostapd' | awk '{print $1}' | head -n1)
            [ -n "$_hp" ] && kill "$_hp" 2>/dev/null
        fi
    ) >/dev/null 2>&1 &
}

# 应用模式（即时层，不断网）：$1 = performance|balanced|powersave
perf_mode_apply() {
    _mode=$1
    case "$_mode" in
        performance|balanced|powersave) ;;
        *) echo "模式非法: $_mode"; return 1 ;;
    esac
    _pm_cpu "$_mode"
    _pm_iw_power "$_mode"
    _pm_sppws "$_mode"
    _pm_conf_set perf_mode "$_mode"
    return 0
}

# 应用模式（深度层，含功率表重载断网）：前端可选用
perf_mode_apply_deep() {
    _mode=$1
    case "$_mode" in
        performance|balanced|powersave) ;;
        *) echo "模式非法: $_mode"; return 1 ;;
    esac
    perf_mode_apply "$_mode"
    _pm_deep_reload "$_mode"
    return 0
}

# 仅应用 CPU（开机早期用，避免和驱动加载竞态）
perf_mode_cpu_only() {
    _mode=$(_pm_conf_get perf_mode)
    case "$_mode" in
        performance) _gov=performance ;;
        powersave)   _gov=powersave ;;
        *)           _gov=interactive ;;
    esac
    for _c in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -w "$_c" ] && echo "$_gov" > "$_c" 2>/dev/null
    done
}

# 开机回放：在驱动已加载、hostapd 已起后调用（sz50d.sh 主循环）
# 用标记文件而非 conf（conf 改动会触发其他逻辑）；每次开机只回放一次。
PERF_BOOT_FLAG=/tmp/.perfmode_booted
perf_mode_boot_restore() {
    [ -f "$PERF_BOOT_FLAG" ] && return 0
    _mode=$(_pm_conf_get perf_mode)
    [ -z "$_mode" ] && { : > "$PERF_BOOT_FLAG"; return 0; }
    # 均衡/未设置：确保功率表是原厂、CPU默认，无需重载
    perf_mode_apply "$_mode" >/dev/null 2>&1
    : > "$PERF_BOOT_FLAG"
}

perf_mode_get() { _pm_conf_get perf_mode; }

# 当前实际生效的模式（供面板核对：CPU governor + 功率表 md5 双证据）
perf_mode_status() {
    _gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)
    _md5=$(md5sum "$FW_CFG" 2>/dev/null | awk '{print $1}')
    _cur=$(_pm_conf_get perf_mode)
    [ -n "$_cur" ] || _cur=balanced
    printf '{"Mode":"%s","Governor":"%s","TableMd5":"%s"}' "$_cur" "$_gov" "$_md5"
}
