#!/bin/sh
# perfmode.sh —— WiFi6 新机三模式：性能 / 均衡 / 省电
#
# 可调旋钮（实测 2026-12-15）：
#   1. CPU governor: performance(1.35GHz) / interactive(默认) / powersave
#      sysfs 可直接写，即时生效
#   2. WiFi 功率表 /lib/firmware/aic8800D80/aic_userconfig_8800d80.txt
#      逐速率功率值，驱动加载时读取。改表后必须重载驱动才生效。
#      性能 +2dBm(上限21) / 均衡原厂 / 省电 -4dBm(下限10)
#   3. 蜂窝射频功率：实测无 AT 接口(CPOW/SPPOWER/CPSMS 全 error)，不碰
#   4. LED：用户明确不动
#
# 驱动重载代价：WiFi 断 5-15s、客户端重连、BSSID 变化（MAC 随机化）。
# 重载后必须三步恢复：rfkill unblock wlan + ip link set wlan0 up + 重启 hostapd。
# 否则 wlan0 停在 DOWN / RF-kill 软锁（实测踩过）。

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

# 应用模式：$1 = performance|balanced|powersave
perf_mode_apply() {
    _mode=$1
    case "$_mode" in
        performance|balanced|powersave) ;;
        *) echo "模式非法: $_mode"; return 1 ;;
    esac

    _pm_gen_tables || return 1
    [ -f "$USER_CFG_DIR/$_mode.txt" ] || return 1

    # 1) CPU governor（即时生效，双核）
    case "$_mode" in
        performance) _gov=performance ;;
        powersave)   _gov=powersave ;;
        *)           _gov=interactive ;;
    esac
    for _c in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -w "$_c" ] && echo "$_gov" > "$_c" 2>/dev/null
    done

    # 2) 功率表：替换后重载驱动
    cp "$USER_CFG_DIR/$_mode.txt" "$FW_CFG" 2>/dev/null || return 1

    # 3) 重载驱动 + 三步恢复（丢后台，接口不阻塞；前台只落 conf）
    #    注意：不能只 rmmod/modprobe——实测会 rfkill 软锁 + wlan0 DOWN + hostapd 假活。
    (
        /sbin/rmmod aic8800D80_fdrv >/dev/null 2>&1
        sleep 3
        /sbin/modprobe aic8800D80_fdrv >/dev/null 2>&1
        # ★ 实测：modprobe 后接口重新枚举需要 8s，sleep 太短 wlan0 会消失/DOWN
        sleep 8
        rfkill unblock wlan >/dev/null 2>&1
        ip link set wlan0 up >/dev/null 2>&1
        sleep 1
        # hostapd 由守护 _ap_alive 重启；这里补一刀确保
        if ! hostapd_cli -p /mnt/data -i wlan0 ping 2>/dev/null | grep -q PONG; then
            _hp=$(ps | grep '[h]ostapd' | awk '{print $1}' | head -n1)
            [ -n "$_hp" ] && kill "$_hp" 2>/dev/null
        fi
    ) >/dev/null 2>&1 &

    _pm_conf_set perf_mode "$_mode"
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
