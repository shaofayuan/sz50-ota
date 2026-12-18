#!/bin/sh
# led.sh —— 指示灯控制（阶段5，2026-09-27 复刻参考机 fyapp 逻辑）
#
# 接管 8 个 LED 节点：
#   lte_{green,red}   4G 指示灯
#   nr_{green,red}    5G 指示灯
#   vbat_{green,red}  电量指示灯
#   wifi_{green,red}  WiFi 指示灯
#
# 依赖 state.sh 采集出的 S_* 变量（同一 shell 内，无需重新采集）。
#
# 闪烁用内核 timer trigger 实现，不占用主循环节拍。
#
# ---- 复刻说明（对照参考机 /usr/bin/fyapp，891840B，AArch64，已反汇编）----
# fyapp 的灯模式编号（worker 每 100ms 刷新，靠交替写 brightness 1/0 实现闪烁）：
#   1 = 常亮      2 = 常灭
#   6 = 300ms 同步闪   7 = 600ms 同步闪   8 = 1000ms 同步闪
# 各状态用到的灯（id：0=lte_red 1=lte_green 2=nr_red 3=nr_green 4=vbat_red
#                      5=vbat_green 6=wifi_red 7=wifi_green）：
#   gsim_dial   无卡时向云端 SIM 拨号  -> lte_red+nr_red 闪300ms，绿灯灭
#   lsim_dial   有卡、未注册（拨号中） -> 在用频段 红灯闪300ms
#   sim_online  已注册 / ifup 数据已起 -> 在用频段 绿灯常亮，红灯灭
#   sim_offline 离线                   -> 在用频段 绿灯闪1000ms
#   wifi_on wifi_green 常亮 / wifi_off 全灭
# 本文件用内核 timer trigger 表达同样的灯色/闪烁节奏（相位不同，观感一致）；
# 电量灯参考机走 sc27xx-fgu 电压阈值（batcfg：red=3700mV full=4200mV），
# 我们暂无电压采样，仍按百分比档位（见 led_apply）。

LED_ROOT=${LED_ROOT:-/sys/class/leds}
LED_TEST_FLAG=/tmp/fyapp_led_test
LED_OFF_FLAG=/tmp/fyapp_led_off     # v1.6: 用户短按电源键关灯偏好; 与上面 test flag 同口径让位
# ---- v1.7: 无网红灯自动熄灭 ----
# 无网（S_SIM=0 或 NR 已起但 4G 未注册）时，网络红灯每轮都写 red_300 持续闪。
# 很多人插着 SIM 但没信号时红灯一直闪，久了会烦。加一个上限：连续无网超过
# NET_BLINK_MAX_SEC 后红灯自动熄灭（绿灯保持灭 / 4G 注册后立即恢复）。
# NET_BLINK_TS_FILE 记录"第一次进入无网态"的 epoch 秒。
NET_BLINK_MAX_SEC=300              # 5 分钟后自动灭 (0 = 关闭本功能)
NET_BLINK_TS_FILE=/mnt/data/.fyapp_net_blink_ts   # rw 跨重启

# ---- v1.9: 灯态签名缓存 ----
# 主循环现在每 1s 调一次 led_update，而推导 8 个灯要几十次 fork + sysfs 写。
# 状态没变化时整轮跳过（零写入），既能把开销压到几次 cat，也彻底消除
# 「重写 timer trigger 打断相位」的隐患。
LED_LAST_SIG=""

# 读当前 trigger 节点的激活 trigger (格式是 "none [timer] [default-on]"...).
# 返回括号里的字符串, 读不到时返回空.
_cur_trigger() {
    sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$LED_ROOT/$1/trigger" 2>/dev/null
}

# 单个节点写值（幂等: 相同就跳过, 避免 timer trigger 每 5s 被重置一次
# 导致闪烁周期内出现"停一拍"的卡顿感 —— 内核 timer trigger 被重新写会
# 重置计时, 上一次如果刚好在 off 末尾, 就会突然重新从 on 开始数 delay_on).
led_solid() {
    _n=$1; _v=$2
    [ -e "$LED_ROOT/$_n/brightness" ] || return 0
    _cur=$(_cur_trigger "$_n")
    # timer trigger 先清 none 再写 brightness; none trigger 只写 brightness
    if [ "$_cur" != "none" ]; then
        printf 'none' > "$LED_ROOT/$_n/trigger" 2>/dev/null
    fi
    _b=$(cat "$LED_ROOT/$_n/brightness" 2>/dev/null)
    [ "$_b" = "$_v" ] && return 0      # brightness 相同: 跳过 (trigger 已保证是 none)
    printf '%s' "$_v" > "$LED_ROOT/$_n/brightness" 2>/dev/null
}

# 闪烁（幂等: trigger=none/delay_on/delay_off 全部相同就跳过）.
# timer trigger 下 brightness 由内核状态机驱动, 不写 brightness 避免干扰周期.
led_blink() {
    _n=$1
    [ -e "$LED_ROOT/$_n/trigger" ] || return 0
    _on=${2:-1000}; _off=${3:-1000}
    _cur=$(_cur_trigger "$_n")
    _con=$(( $(cat "$LED_ROOT/$_n/delay_on" 2>/dev/null || echo 0) == _on ? 1 : 0 ))
    _cof=$(( $(cat "$LED_ROOT/$_n/delay_off" 2>/dev/null || echo 0) == _off ? 1 : 0 ))
    # 全部相同就跳过 —— 这是电池灯"偶尔停顿一下"的直接修复:
    # 之前每轮 led_apply 都无条件写 trigger=timer, 会把 timer trigger
    # 的内核状态机重置, 正在闪烁的节奏被打断.
    [ "$_cur" = "timer" ] && [ "$_con" = 1 ] && [ "$_cof" = 1 ] && return 0
    printf 'timer' > "$LED_ROOT/$_n/trigger" 2>/dev/null
    printf '%s' "$_on"  > "$LED_ROOT/$_n/delay_on"  2>/dev/null
    printf '%s' "$_off" > "$LED_ROOT/$_n/delay_off" 2>/dev/null
}

led_off_all() {
    for _n in lte_green lte_red nr_green nr_red vbat_green vbat_red wifi_green wifi_red; do
        led_solid "$_n" 0
    done
}

# 一组灯：green 亮 / red 亮 / 绿红同亮 / 绿灯闪 / 红灯闪 / 全灭
# 闪烁档位对齐 fyapp 模式号：red_300=fyapp6 红闪300，red_600=fyapp7 红闪600，
#                            green_1000=fyapp8 绿闪1000
led_group() {
    _g=$1; _which=$2
    case "$_which" in
        green)      led_solid "${_g}_green" 1; led_solid "${_g}_red" 0 ;;
        red)        led_solid "${_g}_green" 0; led_solid "${_g}_red" 1 ;;
        both)       led_solid "${_g}_green" 1; led_solid "${_g}_red" 1 ;;
        blink)      led_solid "${_g}_red" 0;   led_blink "${_g}_green" 1000 1000 ;;
        red_blink)  led_solid "${_g}_green" 0; led_blink "${_g}_red" 1000 1000 ;;
        red_300)    led_solid "${_g}_green" 0; led_blink "${_g}_red" 300 300 ;;
        red_600)    led_solid "${_g}_green" 0; led_blink "${_g}_red" 600 600 ;;
        green_1000) led_solid "${_g}_red" 0;   led_blink "${_g}_green" 1000 1000 ;;
        *)          led_solid "${_g}_green" 0; led_solid "${_g}_red" 0 ;;
    esac
}

# ---- v1.9: 廉价输入直采 ----
# LED 真正依赖的输入里, 电量只是两个 sysfs 的 cat、热点只是看一眼桥成员名,
# 合计 ~10ms; 而完整 state_collect 实测 ~1.3s(含 vnstat/IMEI), 不可能提频。
# 所以这里绕开采集节拍直采这两项 —— 开关热点/插拔充电器能在 1s 内反映到灯上
# (原来要等最坏 15s: 采集 10s + led 5s)。信号类(S_SIM/S_NR/S_REG)要走 dbus,
# 保持原采集节拍, 不作重复开销。
led_refresh_fast_inputs() {
    # ★ battery/capacity 实测冻结，优先用电量计芯片 fgu 的活值
    _lf_cap=$(cat /sys/class/power_supply/sc27xx-fgu/capacity 2>/dev/null)
    [ -n "$_lf_cap" ] || _lf_cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
    case "$_lf_cap" in ''|*[!0-9]*) _lf_cap="" ;; esac
    [ -n "$_lf_cap" ] && S_BATT=$_lf_cap
    _lf_st=$(cat /sys/class/power_supply/sc27xx-fgu/status 2>/dev/null)
    [ -n "$_lf_st" ] || _lf_st=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
    # ★ 2026-10-25 加固: 本机两个 status 节点会互相矛盾(实测插着电真在充时
    #   sc27xx-fgu="Charging" 而 battery="Not charging"), 且都可能陈旧(拔电后
    #   仍报 Charging)。最权威的是【实际电流】: current_now 正值=充电、负值=放电
    #   (实测充电 +716000µA / 放电为负)。电流可读时以电流为准, 读不到才信 status。
    #   不这么做会表现为"拔了电灯还一直闪"或"插着电灯却是常亮"这类判反。
    _lf_amp=$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
    case "$_lf_amp" in ''|*[!0-9-]*) _lf_amp="" ;; esac
    if [ -n "$_lf_amp" ]; then
        if [ "$_lf_amp" -gt 100000 ] 2>/dev/null; then
            _lf_st=Charging
        elif [ "$_lf_amp" -lt -100000 ] 2>/dev/null; then
            _lf_st=Discharging
        fi
    fi
    [ -n "$_lf_st" ] && S_BATT_STATUS=$_lf_st
    _lf_ap=0
    _lf_br=$(tether_if 2>/dev/null)
    [ -n "$_lf_br" ] || _lf_br=tether
    ls "/sys/class/net/$_lf_br/brif" 2>/dev/null | grep -qx "${HS_IFACE:-wlan0}" && _lf_ap=1
    S_HS_AP=$_lf_ap
}

# 无网红灯自动熄灭的时间戳追踪。每轮必跑(不受签名缓存跳过), 返回 0=已闪够该灭。
_led_blink_track() {
    case "$S_NR:$S_REG:$S_SIM" in
        1:*:1|*:1:*)                    # 已注册 / NR 在线 视为有网
            [ -f "$NET_BLINK_TS_FILE" ] && rm -f "$NET_BLINK_TS_FILE"
            return 1 ;;
    esac
    if [ ! -f "$NET_BLINK_TS_FILE" ]; then
        printf '%s' "$(date +%s)" > "$NET_BLINK_TS_FILE"
        return 1
    fi
    [ "$NET_BLINK_MAX_SEC" -gt 0 ] 2>/dev/null || return 1
    _lb_ts=$(cat "$NET_BLINK_TS_FILE" 2>/dev/null)
    case "$_lb_ts" in ''|*[!0-9]*) rm -f "$NET_BLINK_TS_FILE"; return 1 ;; esac
    [ $(( $(date +%s) - _lb_ts )) -ge "$NET_BLINK_MAX_SEC" ] && return 0
    return 1
}

# 按当前状态推导每组灯的状态
led_apply() {
    LED_BLINK_STOP=0
    _led_blink_track && LED_BLINK_STOP=1
    _blink_stop=$LED_BLINK_STOP

    # ---- 网络灯：复刻 fyapp 真值表 ----
    # 无卡（fyapp gsim_dial，向云端 SIM 拨号）-> 4G/5G 红灯都闪 300ms，绿灯灭
    # 有卡、NR 在线（sim_online/ifup）      -> 5G 绿常亮，4G 灭
    # 有卡、NR 不在线：
    #     4G 已注册 -> 4G 绿常亮；未注册 -> 4G 红灯闪 300ms（lsim_dial）
    #     5G 灭
    if [ "$S_SIM" = 0 ]; then
        # 无卡: 红灯闪的时间超过 NET_BLINK_MAX_SEC 后自动熄灭, 避免持续闪
        if [ "$_blink_stop" = "1" ]; then
            led_group lte off
            led_group nr  off
        else
            led_group lte red_300
            led_group nr  red_300
        fi
    elif [ "$S_NR" = 1 ]; then
        led_group lte off
        led_group nr  green
    else
        led_group nr off
        if [ "$S_REG" = 1 ]; then
            # 已注册本来就是绿常亮, 不走红灯闪烁 —— 不受 _blink_stop 影响
            led_group lte green
        else
            # 未注册: 红灯闪 300ms, 超时后自动熄灭
            if [ "$_blink_stop" = "1" ]; then
                led_group lte off
            else
                led_group lte red_300
            fi
        fi
    fi

    # ---- WiFi：热点已开 -> 绿灯常亮；关闭 -> 全灭 ----
    # 判据必须用 S_HS_AP（wlan0 是否被 hostapd 桥进 tether），不能用 S_HS_UP：
    # tether 桥里常年挂着 USB（usb0/sipa_usb0），桥本身一直是 state UP，
    # 停用 WiFi 只杀掉 hostapd、wlan0 退出桥，桥不会 down —— 用 S_HS_UP 的
    # 话灯会永远绿（实测：hostapd 没跑、wlan0 DOWN，S_HS_UP 仍为 1）。
    if [ "$S_HS_AP" = 1 ]; then
        led_group wifi green
    else
        led_group wifi off
    fi

    # ---- 电量：满电绿 > 充电中闪绿 > 充电且<20% 红灯 > 充电且<10% 闪红 ----
    #      非充电：正常绿 > <20% 红灯 > <10% 闪红
    _cap=$S_BATT
    [ -n "$_cap" ] || _cap=0
    case "$S_BATT_STATUS" in
        Charging)
            # 充电中低于 20% 亮红灯、低于 10% 闪红：以前这里无条件闪绿，插着电快没电
            # 时也是绿的，看不出"正在充电但电量很低"。分档与非充电时保持一致。
            if [ "$_cap" -lt 10 ] 2>/dev/null; then
                led_group vbat red_blink
            elif [ "$_cap" -lt 20 ] 2>/dev/null; then
                led_group vbat red
            elif [ "$_cap" -ge 100 ] 2>/dev/null; then
                # ★ 2026-10-24 修「电量 100% 了充电灯还一直闪」（用户反馈）：
                # 本机充电器（sgm4154x / 型号 sgm41513）在恒压顶充阶段会长时间
                # **保持 status=Charging 不变 Full**。实测 100% 时的现场：
                #   battery: capacity=100 charge_counter=charge_full=3650000µAh
                #            voltage_now=4338mV(voltage_max=4400mV) current_now=245mA
                #            → 真的还在往里灌电（顶充），但电量表已经报满。
                # 原来只有 status 变成 Full 才常亮，于是 100% 之后一直闪绿，看着
                # 像"充不满/接触不良"。本节的设计本意就是「满电绿 > 充电中闪绿」，
                # 所以满电判据补上「表显已到 100%」这一条：对用户而言这就是满电，
                # 灯给常亮绿；真正终止（status=Full）后仍走下面的 Full 分支，行为一致。
                led_group vbat green
            else
                led_group vbat blink
            fi
            ;;
        Full)
            led_group vbat green
            ;;
        *)
            if [ "$_cap" -lt 10 ] 2>/dev/null; then
                led_group vbat red_blink
            elif [ "$_cap" -lt 20 ] 2>/dev/null; then
                led_group vbat red
            else
                led_group vbat green
            fi
            ;;
    esac
}

# 主循环调用：仅当 led_owner=self 时驱动；手动测试 / 用户关灯期间让位
# v1.9: 节拍由主循环提到 1s；这里做「廉价输入直采 + 灯态签名缓存」，
#       状态没变时整轮只花几次 cat。
led_update() {
    [ "$(conf_get led_owner)" = "self" ] || return 0
    # 手动测试让位: fyapp led test/blink/off 期间
    [ -f "$LED_TEST_FLAG" ] && return 0
    # v1.6: 用户短按电源键关灯让位 (pwrkeyd 写的 /tmp/fyapp_led_off)
    [ -f "$LED_OFF_FLAG" ] && return 0
    # ★ v1.11: 空闲 15s 自动熄灭期间同样让位，否则 5s 兜底会把灯又点亮
    [ -f /tmp/fyapp_led_idle_off ] && return 0
    # 状态尚未采集完成前不要推导，否则会用空值点出错误灯色
    [ -n "$S_TS" ] || return 0

    led_refresh_fast_inputs

    LED_BLINK_STOP=0
    _led_blink_track && LED_BLINK_STOP=1
    _led_sig="$S_SIM:$S_NR:$S_REG:$S_HS_AP:$S_BATT:$S_BATT_STATUS:$LED_BLINK_STOP"
    [ "$_led_sig" = "$LED_LAST_SIG" ] && return 0
    LED_LAST_SIG=$_led_sig

    led_apply
}

# ---- 命令行：逐个灯验证用 ----
# fyapp led test <node> <0|1>   单灯点亮/熄灭（进入手动模式）
# fyapp led blink <node>        单灯闪烁
# fyapp led auto                退出手动模式，交回自动逻辑
# fyapp led status              打印全部节点当前值
led_cli() {
    _cmd=$1; _n=$2; _v=$3
    case "$_cmd" in
        test)
            touch "$LED_TEST_FLAG"
            led_solid "$_n" "${_v:-1}"
            echo "$_n = $(cat "$LED_ROOT/$_n/brightness" 2>/dev/null) (手动模式，已挂起自动逻辑)"
            ;;
        blink)
            touch "$LED_TEST_FLAG"
            led_blink "$_n" "${_v:-500}" "${4:-500}"
            echo "$_n = 闪烁 (手动模式)"
            ;;
        off)
            touch "$LED_TEST_FLAG"
            led_off_all
            echo "全部熄灭 (手动模式)"
            ;;
        auto)
            rm -f "$LED_TEST_FLAG"
            echo "已退出手动模式，下一拍交回自动逻辑"
            ;;
        status)
            echo "led_owner=$(conf_get led_owner)  手动模式=$( [ -f "$LED_TEST_FLAG" ] && echo 是 || echo 否 )"
            for _n in lte_green lte_red nr_green nr_red vbat_green vbat_red wifi_green wifi_red; do
                printf '  %-12s brightness=%-4s trigger=%s\n' "$_n" \
                    "$(cat "$LED_ROOT/$_n/brightness" 2>/dev/null)" \
                    "$(sed -n 's/.*\[\(.*\)\].*/\1/p' "$LED_ROOT/$_n/trigger" 2>/dev/null)"
            done
            ;;
        *)
            echo "用法: fyapp led {test <node> <0|1>|blink <node>|off|auto|status}"
            echo "节点: lte_green lte_red nr_green nr_red vbat_green vbat_red wifi_green wifi_red"
            ;;
    esac
}