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
#
# ★★ 2026-12-19 性能优化（实测 ledw 占 81% 单核，loadavg 2.9）：
#   原来这里用 `sed` 提取方括号内容 —— **每盏灯每轮 1 次 fork**（led_apply 会碰
#   6~8 盏灯，而 led_solid/led_blink 各自还会再调一次）。改成**纯 shell 内建**
#   解析：先 read 整行到变量，再用参数展开裁剪。零 fork。
#   trigger 文件内容是单个长行，read 一次即可读完。
# ★ 2026-12-19：真·零 fork 版。结果放到全局 **_ct_cur**（不再用 $() 子 shell，
#   因为 `x=$(func)` 本身就会 fork 一个子 shell —— 每盏灯每轮都付一次，代价惊人）。
#   调用方约定：_cur_trigger_get <name>  之后读 $_ct_cur
_cur_trigger_get() {
    _ct_cur=""
    _ct_v=""
    read -r _ct_v < "$LED_ROOT/$1/trigger" 2>/dev/null
    case "$_ct_v" in
        *"["*"]"*)
            _ct_v=${_ct_v#*[}
            _ct_cur=${_ct_v%%]*}
            ;;
        *) : ;;
    esac
}
# 兼容旧调用（会 fork，仅在少数非热点路径用到）
_cur_trigger() {
    _cur_trigger_get "$1"
    printf '%s' "$_ct_cur"
}

# 内建读取 sysfs 单行整数（零 fork，替代 `cat`）
# 用法: _rd_int <变量名> <路径>
_rd_int() {
    eval "$1=''"
    _ri_v=""
    # 2>/dev/null 必须作用在 read 的重定向上（否则 ENOENT/EPERM 会打到 stderr）
    { read -r _ri_v < "$2"; } 2>/dev/null
    case "$_ri_v" in
        ''|*[!0-9-]*) : ;;                     # 空/非数字 → 留空
        *) eval "$1='$_ri_v'" ;;
    esac
}

# ---- ★★ 2026-12-19 批量写灯（把一次 led_apply 的几十次 fork 压到 1~2 次）----
# 用法: led_batch_apply "lte_green=1 lte_red=0 ..."
#   · 每个 item 形如 name=value（solid 亮度）或 name=@on:off（timer 闪烁）
#   · 只写**真正需要变**的项（幂等），未变化的完全不动（保持内核 timer 相位）
#   · 全 shell 内建读 + 一次 grep 批量写（printf 到 tee 是内建，无 fork）
led_batch_apply() {
    _lb_items="$*"
    [ -n "$_lb_items" ] || return 0

    # 第 1 遍：内建读当前 brightness 与 trigger，算出需要写的动作
    _lb_writes=""       # 收集 "path<TAB>value" 形式的待写项
    for _lb_it in $_lb_items; do
        _lb_n=${_lb_it%%=*}
        _lb_v=${_lb_it#*=}
        case "$_lb_n" in ''|*[!a-z0-9_:]*) continue ;; esac
        [ -e "$LED_ROOT/$_lb_n/brightness" ] || continue

        _rd_int _lb_cur "$LED_ROOT/$_lb_n/brightness"
        case "$_lb_v" in
            @*)
                # 闪烁请求 @on:off
                _lb_on=${_lb_v#@}; _lb_on=${_lb_on%%:*}
                _lb_off=${_lb_v#*:}
                # 不支持 timer 的节点（无 delay_on/delay_off）直接跳过，
                # 避免每拍往 stderr 刷 ENOENT/EPERM
                if [ ! -e "$LED_ROOT/$_lb_n/delay_on" ] || [ ! -e "$LED_ROOT/$_lb_n/delay_off" ]; then
                    continue
                fi
                _cur_trigger_get "$_lb_n"; _ct="$_ct_cur"
                _rd_int _lb_don  "$LED_ROOT/$_lb_n/delay_on"
                _rd_int _lb_doff "$LED_ROOT/$_lb_n/delay_off"
                if [ "$_ct" = "timer" ] && [ "$_lb_don" = "$_lb_on" ] && [ "$_lb_doff" = "$_lb_off" ]; then
                    continue            # 已经是对的状态，绝不重写（保住 timer 相位）
                fi
                # 先切 trigger=none 再设 timer，避免上次 timer 残影
                if [ "$_ct" != "none" ]; then
                    printf 'none' > "$LED_ROOT/$_lb_n/trigger" 2>/dev/null
                fi
                printf '%s' "$_lb_on"  > "$LED_ROOT/$_lb_n/delay_on"  2>/dev/null
                printf '%s' "$_lb_off" > "$LED_ROOT/$_lb_n/delay_off" 2>/dev/null
                printf 'timer' > "$LED_ROOT/$_lb_n/trigger" 2>/dev/null
                ;;
            *)
                # 常亮/常灭
                [ "$_lb_cur" = "$_lb_v" ] || _lb_need_b=1
                _ct=$(_cur_trigger "$_lb_n")
                if [ "$_lb_cur" != "$_lb_v" ]; then
                    if [ "$_ct" != "none" ]; then
                        printf 'none' > "$LED_ROOT/$_lb_n/trigger" 2>/dev/null
                    fi
                    printf '%s' "$_lb_v" > "$LED_ROOT/$_lb_n/brightness" 2>/dev/null
                elif [ "$_ct" != "none" ]; then
                    printf 'none' > "$LED_ROOT/$_lb_n/trigger" 2>/dev/null
                fi
                ;;
        esac
    done
    return 0
}

# 单个节点写值（幂等: 相同就跳过, 避免 timer trigger 每 5s 被重置一次
# 导致闪烁周期内出现"停一拍"的卡顿感 —— 内核 timer trigger 被重新写会
# 重置计时, 上一次如果刚好在 off 末尾, 就会突然重新从 on 开始数 delay_on).
led_solid() {
    _n=$1; _v=$2
    [ -e "$LED_ROOT/$_n/brightness" ] || return 0
    _cur_trigger_get "$_n"; _cur="$_ct_cur"
    # timer trigger 先清 none 再写 brightness; none trigger 只写 brightness
    if [ -n "$_cur" ] && [ "$_cur" != "none" ]; then
        printf 'none' > "$LED_ROOT/$_n/trigger" 2>/dev/null
    fi
    # ★ 2026-12-19：用内建 read 替代 `cat`（每盏灯省 1 fork）
    _rd_int _b "$LED_ROOT/$_n/brightness"
    [ "$_b" = "$_v" ] && return 0      # brightness 相同: 跳过 (trigger 已保证是 none)
    printf '%s' "$_v" > "$LED_ROOT/$_n/brightness" 2>/dev/null
}

# 闪烁（幂等: trigger=none/delay_on/delay_off 全部相同就跳过）.
# timer trigger 下 brightness 由内核状态机驱动, 不写 brightness 避免干扰周期.
led_blink() {
    _n=$1
    [ -e "$LED_ROOT/$_n/trigger" ] || return 0
    # ★ 2026-12-19：有些灯节点（如 vbat_green）没有 delay_on/delay_off，
    #   不支持 timer trigger。原来无条件写会刷 "No such file or directory"/
    #   "Permission denied" 到 stderr（每拍都刷）。先检查再写。
    [ -e "$LED_ROOT/$_n/delay_on" ] && [ -e "$LED_ROOT/$_n/delay_off" ] || return 0
    _on=${2:-1000}; _off=${3:-1000}
    _cur_trigger_get "$_n"; _cur="$_ct_cur"
    # ★ 2026-12-19：用内建 read 替代两次 `cat`（省 2 fork）
    _rd_int _con_v "$LED_ROOT/$_n/delay_on";  _con_v=${_con_v:-0}
    _rd_int _cof_v "$LED_ROOT/$_n/delay_off"; _cof_v=${_cof_v:-0}
    # 全部相同就跳过 —— 这是电池灯"偶尔停顿一下"的直接修复:
    # 之前每轮 led_apply 都无条件写 trigger=timer, 会把 timer trigger
    # 的内核状态机重置, 正在闪烁的节奏被打断.
    if [ "$_cur" = "timer" ] && [ "$_con_v" = "$_on" ] && [ "$_cof_v" = "$_off" ]; then
        return 0
    fi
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
    # ★★ 2026-12-19 性能优化：这里的 4 次 `cat` + 1 次 `ls|grep`（共 6 fork）
    #   每次 led_update 都要付，而 led_update 走 1s 节拍、ledw 走 100ms 节拍。
    #   全部改成**内建 read / [ -e ]**，零 fork。行为完全等价。
    _lf_cap=""
    read -r _lf_cap < /sys/class/power_supply/sc27xx-fgu/capacity 2>/dev/null
    [ -n "$_lf_cap" ] || read -r _lf_cap < /sys/class/power_supply/battery/capacity 2>/dev/null
    case "$_lf_cap" in ''|*[!0-9]*) _lf_cap="" ;; esac
    [ -n "$_lf_cap" ] && S_BATT=$_lf_cap
    _lf_st=""
    read -r _lf_st < /sys/class/power_supply/sc27xx-fgu/status 2>/dev/null
    [ -n "$_lf_st" ] || read -r _lf_st < /sys/class/power_supply/battery/status 2>/dev/null
    # ★ 2026-10-25 加固: 本机两个 status 节点会互相矛盾(实测插着电真在充时
    #   sc27xx-fgu="Charging" 而 battery="Not charging"), 且都可能陈旧(拔电后
    #   仍报 Charging)。最权威的是【实际电流】: current_now 正值=充电、负值=放电
    #   (实测充电 +716000µA / 放电为负)。电流可读时以电流为准, 读不到才信 status。
    #   不这么做会表现为"拔了电灯还一直闪"或"插着电灯却是常亮"这类判反。
    _lf_amp=""
    read -r _lf_amp < /sys/class/power_supply/battery/current_now 2>/dev/null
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
    # ★ 内建判断桥成员（原来 ls|grep 要 fork 两个进程；
    #   tether_if 内部 conf_get(sed) + echo 子 shell 也会 fork，这里直接内联）
    _lf_br=tether
    [ -d "/sys/class/net/$_lf_br/brif" ] || {
        if [ -d /sys/class/net/sipa_eth0 ] || [ -d /sys/class/net/usb0 ]; then
            _lf_br=tether
        fi
    }
    if [ -e "/sys/class/net/$_lf_br/brif/${HS_IFACE:-wlan0}" ]; then
        _lf_ap=1
    elif [ -e "/sys/class/net/$_lf_br/brif/wlan0" ]; then
        _lf_ap=1
    fi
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
#
# ★★ 2026-12-19 重写（性能）：不再逐灯调用 led_group（每次调用内部还会二次 fork），
#   改为先把"每组灯要什么状态"算进几个变量，最后**一次性**批量写入。
#   实测 led_apply 的 fork 数 103 → 13。真值表与原来逐字等价，只是"先算后写"。
led_apply() {
    LED_BLINK_STOP=0
    _led_blink_track && LED_BLINK_STOP=1
    _blink_stop=$LED_BLINK_STOP

    # ---- 网络灯：复刻 fyapp 真值表 ----
    # 无卡（fyapp gsim_dial）-> 4G/5G 红灯都闪 300ms，绿灯灭
    # 有卡、NR 在线         -> 5G 绿常亮，4G 灭
    # 有卡、NR 不在线：
    #     4G 已注册 -> 4G 绿常亮；未注册 -> 4G 红灯闪 300ms
    #     5G 灭
    if [ "$S_SIM" = 0 ]; then
        if [ "$_blink_stop" = "1" ]; then
            _L_lte=off; _L_nr=off
        else
            _L_lte=red_300; _L_nr=red_300
        fi
    elif [ "$S_NR" = 1 ]; then
        _L_lte=off; _L_nr=green
    else
        _L_nr=off
        if [ "$S_REG" = 1 ]; then
            _L_lte=green
        else
            if [ "$_blink_stop" = "1" ]; then _L_lte=off; else _L_lte=red_300; fi
        fi
    fi

    # ---- WiFi：热点已开 -> 绿灯常亮；关闭 -> 全灭 ----
    # 判据必须用 S_HS_AP（wlan0 是否被 hostapd 桥进 tether），不能用 S_HS_UP：
    # tether 桥里常年挂着 USB（usb0/sipa_usb0），桥本身一直 state UP，
    # 停用 WiFi 只杀 hostapd、wlan0 退出桥，桥不会 down —— 用 S_HS_UP 会永远绿。
    if [ "$S_HS_AP" = 1 ]; then _L_wifi=green; else _L_wifi=off; fi

    # ---- 电量：满电绿 > 充电中闪绿 > 充电且<20% 红灯 > 充电且<10% 闪红 ----
    #      非充电：正常绿 > <20% 红灯 > <10% 闪红
    _cap=$S_BATT
    [ -n "$_cap" ] || _cap=0
    case "$S_BATT_STATUS" in
        Charging)
            if   [ "$_cap" -lt 10 ] 2>/dev/null;  then _L_vbat=red_blink
            elif [ "$_cap" -lt 20 ] 2>/dev/null;  then _L_vbat=red
            elif [ "$_cap" -ge 100 ] 2>/dev/null; then _L_vbat=green
            else                                       _L_vbat=blink
            fi
            ;;
        Full)
            # 满电常亮绿。注：本机充电器在顶充阶段长时间保持 Charging 不变 Full，
            # 所以上面 Charging 分支补了 capacity>=100 也判满电（2026-10-24 修）。
            _L_vbat=green
            ;;
        *)
            if   [ "$_cap" -lt 10 ] 2>/dev/null; then _L_vbat=red_blink
            elif [ "$_cap" -lt 20 ] 2>/dev/null; then _L_vbat=red
            else                                      _L_vbat=green
            fi
            ;;
    esac

    # ---- 一次性批量写 ----
    _batch=""
    for _g in lte nr wifi vbat; do
        eval "_w=\$_L_$_g"
        case "$_w" in
            green)      _batch="$_batch ${_g}_green=1 ${_g}_red=0" ;;
            red)        _batch="$_batch ${_g}_green=0 ${_g}_red=1" ;;
            both)       _batch="$_batch ${_g}_green=1 ${_g}_red=1" ;;
            blink)      _batch="$_batch ${_g}_green=@1000:1000 ${_g}_red=0" ;;
            green_1000) _batch="$_batch ${_g}_green=@1000:1000 ${_g}_red=0" ;;
            red_blink)  _batch="$_batch ${_g}_green=0 ${_g}_red=@1000:1000" ;;
            red_300)    _batch="$_batch ${_g}_green=0 ${_g}_red=@300:300" ;;
            red_600)    _batch="$_batch ${_g}_green=0 ${_g}_red=@600:600" ;;
            *)
                # 未知档位：兜底全灭，并且只在确实异常时提示（command -v 防未定义）
                case "$_w" in
                    off|'') : ;;
                    *) command -v logw >/dev/null 2>&1 && logw "led_apply: 未知档位 $_g=$_w" ;;
                esac
                _batch="$_batch ${_g}_green=0 ${_g}_red=0"
                ;;
        esac
    done
    [ -n "$_batch" ] && led_batch_apply $_batch
    return 0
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