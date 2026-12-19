#!/bin/sh
# ledw.sh —— LED worker（v1.10，2026-10-24）
#
# 对齐原厂 fyapp 的「100ms worker + 事件驱动」灯控架构。
# 原厂是 C 程序里的 worker 线程，每 100ms 交替写 brightness，状态变化由
# sim online/offline/dial/ifup 等事件直接触发，灯几乎即时响应。
#
# 我们的灯推导依赖两类输入，成本差三个数量级：
#   ① 电量/热点标志：sysfs cat + 桥成员判断 —— 用 shell 内建 read/test 实现，
#      微秒级、零 fork，可以每 100ms 随便跑；
#   ② 注册态(S_REG)/NR(S_NR)/SIM(S_SIM)：走 ofono dbus 或 AT，单次 ~400ms，
#      不能高频轮询，由主循环的 state_signal（10s 一拍）算好后写
#      /tmp/fyapp_led_sig，worker 每 100ms 内建读它。
#
# 效果（对比改前）：
#   开关热点 / 插拔充电器 / 短按切灯  → 200ms 内反映到灯（原来最坏 15s：
#                                       state 采集 10s + led 5s）
#   注册态变化                        → state_signal 拍到的那一拍后 200ms
#                                       （原来的 15s 链砍掉 5s 的 led 节拍）
#   CPU：实测 <1%（v1.10 起睡眠改用 FIFO read -t 零 fork，原来 sleep 0.1
#        的 fork+exec 占 9.7% CPU）
#
# 与主循环的关系：
#   主循环的 led_update 保留作兜底（worker 挂了按 5s 拍子兜底，幂等写同值，
#   两个写入方不冲突）；worker 本身由主循环 ledw_ensure 每 ~1s 保活。
#
# 单例判据：pidfile + /proc/PID/cmdline 双校验（防 /tmp 跨重启残留的旧 pid 复用）。

LEDW_PID=/tmp/fyapp_ledw.pid
LEDW_SIG=/tmp/fyapp_led_sig      # state_signal 写 "REG:NR:SIM"，worker 内建读
LEDW_WAKE=/tmp/fyapp_ledw.wake   # FIFO：零 fork 睡眠 + 事件唤醒通道

# ---- v1.11: 空闲 15s 自动熄灭（2026-12-18 用户需求）----
# 规则：
#   · 灯亮起 15s 后自动全灭（"亮起"指从灭态转为亮态的时刻，不是开机时刻）
#   · 正在充电时不自动熄灭（插着充电器希望能看到充电指示）
#   · 不影响按键：短按仍由 pwrkeyd 切 LED_OFF_FLAG；且短按/长按都会重置空闲计时
#   · 任何"有意义的事件"都会重新点亮并重新计时：插拔充电器、WiFi 客户端变化、
#     注册态变化、短按按键 —— 这样用户操作时灯会亮，闲着才灭
# 实现：worker 每 100ms 已经在跑，这里只用「内建 read」读两个 sysfs + 一个标志文件，
#   零 fork，不增加 AT/CPU 压力。计时用 tick 计数（100ms/拍）。
LED_IDLE_SEC=${LED_IDLE_SEC:-15}
# 可用 conf 覆盖：led_idle_sec=15（0 表示关闭本功能，保持常亮）
_led_idle_conf=$(conf_get led_idle_sec 2>/dev/null)
case "$_led_idle_conf" in ''|*[!0-9]*) ;; *) LED_IDLE_SEC=$_led_idle_conf ;; esac
LED_IDLE_FLAG=/tmp/fyapp_led_idle_off    # 已因空闲熄灭（独立于 LED_OFF_FLAG）
LED_IDLE_MARK=/tmp/fyapp_led_idle_mark   # 计时状态: "<epoch> <last_event_sig>"

# 唤醒 worker（事件驱动，可选调用）：往 fifo 写 1 字节，worker 的 read -t
# 立即返回，把响应延迟从 100ms 拍子压到 ~0。后台化执行：worker 万一没起，
# 写 fifo 会阻塞（无读端）——丢给孤儿子 shell 挂着，不拖调用方。
ledw_wake() {
    [ -p "$LEDW_WAKE" ] || return 0
    ( echo x > "$LEDW_WAKE" ) >/dev/null 2>&1 &
    return 0
}

# worker 是否在跑
ledw_running() {
    _lwp=$(cat "$LEDW_PID" 2>/dev/null)
    [ -n "$_lwp" ] || return 1
    [ -d "/proc/$_lwp" ] || return 1
    # cmdline 里必须带 ledw 特征字（防旧 pid 被别的进程复用）
    tr '\0' ' ' < "/proc/$_lwp/cmdline" 2>/dev/null | grep -q 'ledw' || return 1
    return 0
}

ledw_start() {
    ledw_running && { echo "ledw 已在运行 (pid $(cat "$LEDW_PID" 2>/dev/null))"; return 0; }
    rm -f "$LEDW_PID"
    # ★ 2026-12-18 WiFi6 新机修复：FYAPP_SELF 只在 fyapp 主程序里定义，
    #   新机由 sz50d.sh 驱动（不加载 fyapp）→ FYAPP_SELF 为空 → 原来这里
    #   会执行 `setsid "" ledw run` 直接失败，LED worker 永远起不来，
    #   15s 空闲熄灭自然不生效。这里回退到固定路径。
    _self=${FYAPP_SELF:-/home/root/fyapp/fyapp}
    [ -x "$_self" ] || _self=/home/root/fyapp/fyapp
    # 注意：这里必须是 `ledw run` 直接进主循环；若用 `ledw start`，新进程会
    # 再次走进 ledw_start → 无限递归拉起。
    if command -v setsid >/dev/null 2>&1; then
        setsid "$_self" ledw run >/dev/null 2>&1 &
    else
        nohup "$_self" ledw run >/dev/null 2>&1 &
    fi
    _i=0
    while [ "$_i" -lt 25 ]; do
        ledw_running && break
        sleep 0.2
        _i=$((_i + 1))
    done
    if ledw_running; then
        echo "ledw 已启动 (pid $(cat "$LEDW_PID" 2>/dev/null))"
        return 0
    fi
    echo "ledw 启动失败"
    return 1
}

ledw_stop() {
    ledw_running || { rm -f "$LEDW_PID"; echo "ledw 未在运行"; return 0; }
    _lwp=$(cat "$LEDW_PID" 2>/dev/null)
    kill "$_lwp" 2>/dev/null
    _i=0
    while [ "$_i" -lt 30 ] && [ -d "/proc/$_lwp" ]; do
        sleep 0.1
        _i=$((_i + 1))
    done
    [ -d "/proc/$_lwp" ] && kill -9 "$_lwp" 2>/dev/null
    rm -f "$LEDW_PID"
    echo "ledw 已停止"
}

# 主循环保活入口：worker 不在就悄悄拉起（不打屏，避免刷日志）
ledw_ensure() {
    ledw_running || ledw_start >/dev/null 2>&1
    return 0
}

# ================= worker 主循环 =================
# 由 `fyapp ledw` 拉起（走 CLI 入口，保证 common.sh/led.sh 等模块已加载）。
ledw_run() {
    echo $$ > "$LEDW_PID"
    trap 'rm -f "$LEDW_PID"; exit 0' TERM INT
    logi "led worker 启动 (pid $$, 100ms 节拍, 事件驱动)"

    # 唤醒 FIFO：O_RDWR 对 FIFO 打开必成功（mkfifo 成功的前提下）。
    # 睡眠靠 read -t 0.1 <& 3（内建零 fork，原来 sleep 0.1 的 fork+exec 占 9.7% CPU）；
    # 事件方往 fifo 写 1 字节（ledw_wake）→ read 立即返回，~0 延迟响应。
    _wake_ok=0
    rm -f "$LEDW_WAKE"
    if mkfifo "$LEDW_WAKE" 2>/dev/null && [ -p "$LEDW_WAKE" ]; then
        exec 3<> "$LEDW_WAKE"
        _wake_ok=1
    fi

    # 桥接口与 wlan 名各探一次就够（热点的桥是 tether，运行期不变）
    _br=$(tether_if 2>/dev/null)
    [ -n "$_br" ] || _br=tether
    _if=${HS_IFACE:-wlan0}
    _own=$(conf_get led_owner)
    [ -n "$_own" ] || _own=self

    # ★ v1.11 充电器节点探测（启动时一次，循环里只 read，零 fork）：
    #   老机是 sgm4154x-charger，新机/其它硬件可能是 ac / charger / wireless 等。
    #   判据看 type 字段（USB/Mains/Wireless）而不是名字，兼容性最好。
    _chg_node=""
    for _cd in /sys/class/power_supply/*; do
        [ -d "$_cd" ] || continue
        _ct=$(cat "$_cd/type" 2>/dev/null)
        case "$_ct" in
            USB|Mains|Wireless)
                [ -e "$_cd/online" ] && { _chg_node=$(basename "$_cd"); break; }
                ;;
        esac
    done

    _last=""
    _tick=0
    _idle_ticks=0        # v1.11 空闲计时（100ms/拍）
    _idle_fired=0        # 是否已因空闲熄灭
    _evt_last=""         # 上次事件签名
    # ★ 2026-12-19：sysfs 输入降频到 1s，这些变量必须先初始化，
    #   否则第 1~9 拍会是空值（S_SIM 等三元组解析错）。
    _cap=""; _st=""; _amp=""; _ap=0; _sig=":"
    _off=0; _tst=0
    while true; do
        _tick=$((_tick + 1))

        # ★★ 2026-12-19 性能优化（实测 ledw 吃 75~81% 单核、loadavg 2.9）：
        #   原实现**每 100ms** 都去读 5 个 sysfs（capacity/status/current_now/
        #   brif 成员/sig 文件）= 120 次 sysfs open+read+close 每秒 —— 这才是
        #   75% CPU 的主体（不是 led_apply 写灯）。
        #   但这些值的时间尺度差得很远：
        #     · 电量 capacity：1% 一跳，几分钟才变
        #     · 充电态 status/current：秒级
        #     · sig（REG:NR:SIM）：由 state_collect 写，10s 一拍
        #     · 桥成员 brif：只在开/关热点时变
        #   → 统一降到 **每 3 拍（约 1s，拍子=0.3s）读一次**，用户完全感知不到差别。
        #   ★ 只有两个**用户交互标志**必须保持 100ms 精度（按键/面板点一下要立刻响应）：
        #     /tmp/fyapp_led_off、/tmp/fyapp_led_test —— 这两个是 [ -f ]，无 IO 代价。
        if [ $((_tick % 3)) -eq 1 ]; then
            # ---- 廉价输入：全 shell 内建，零 fork ----
            # ★ battery/capacity 冻结，优先用电量计 fgu 活值
            read _cap < /sys/class/power_supply/sc27xx-fgu/capacity 2>/dev/null || _cap=""
            [ -n "$_cap" ] || read _cap < /sys/class/power_supply/battery/capacity 2>/dev/null || _cap=""
            read _st < /sys/class/power_supply/sc27xx-fgu/status 2>/dev/null || _st=""
            [ -n "$_st" ] || read _st < /sys/class/power_supply/battery/status 2>/dev/null || _st=""
            # ★ 2026-12-12 补：与 led.sh 的 2026-10-25 加固对齐（worker 漏同步）。
            #   本机 sc27xx-fgu/status 与 battery/status 互相矛盾且可能陈旧，
            #   真值是【实际电流】：>100mA 充电、<-100mA 放电，读不到才信 status。
            #   不做会以为主机没在充电 → 走 * 分支常亮绿 → "充电指示灯不闪"。
            read _amp < /sys/class/power_supply/battery/current_now 2>/dev/null || _amp=""
            case "$_amp" in ''|*[!0-9-]*) _amp="" ;; esac
            if [ -n "$_amp" ]; then
                if [ "$_amp" -gt 100000 ] 2>/dev/null; then
                    _st=Charging
                elif [ "$_amp" -lt -100000 ] 2>/dev/null; then
                    _st=Discharging
                fi
            fi
            _ap=0
            [ -e "/sys/class/net/$_br/brif/$_if" ] && _ap=1
            # sig 文件读取（2026-10-24 修坑）：
            # POSIX read 对「无尾换行的文件」会把内容照常赋给变量、但返回非 0（EOF）。
            # state_signal 用 printf 写 sig（长期无尾换行），所以绝不能写
            # `read _sig < f || _sig=":"` —— 那会把读到的正确值覆盖成 ":"，
            # 解析出 S_REG/S_NR/S_SIM 全空 → led_apply 恒走 red_300 分支
            # （lte 红闪 300ms + 绿灯永不亮），且 _cur 签名恒定后不再重放，
            # 内核 timer 残留永久闪。实测：read 返回 1 但 val=[1:0:1]。
            # 正确做法：先清空再 read，读不到（文件缺失）才兜底 ":"。
            _sig=""
            read _sig < "$LEDW_SIG" 2>/dev/null
            [ -n "$_sig" ] || _sig=":"
        fi
        # ★ 用户交互标志：每 100ms 都查（纯 [ -f ]，无 IO 成本，保证按键秒响应）
        _off=0
        [ -f /tmp/fyapp_led_off ] && _off=1
        _tst=0
        [ -f /tmp/fyapp_led_test ] && _tst=1

        # ---- v1.11 空闲自动熄灭：判定是否正在充电（零 fork，纯内建 read）----
        # 判据按可靠性排序：充电器 IC online=1 最准；usb/online 次之；
        # 再看电池电流 >100mA（正在实际充入）；最后看 status=Charging/Full。
        # ★ 注意「Full」也算充电中：充满后插着充电器，用户仍希望灯亮着。
        # ★ 2026-12-18 新老机充电节点名不同：老机 sgm4154x-charger/usb，
        #   新机可能是 ac/usb/等。为了不每拍 glob fork，充电节点在 worker 启动时
        #   探测一次（_chg_node 候选列表），循环里只 read 文件，零 fork。
        _chg=0
        if [ -n "$_chg_node" ]; then
            read _co < "/sys/class/power_supply/$_chg_node/online" 2>/dev/null || _co=""
            [ "$_co" = "1" ] && _chg=1
        fi
        if [ "$_chg" = 0 ]; then
            read _uo < /sys/class/power_supply/usb/online 2>/dev/null || _uo=""
            [ "$_uo" = "1" ] && _chg=1
        fi
        if [ "$_chg" = 0 ]; then
            case "$_st" in
                Charging|Full) _chg=1 ;;
            esac
        fi
        # 调试/自测钩子：LED_IDLE_IGNORE_CHG=1 时忽略充电状态，用于在插着电源的机器上
        # 验证「15s 自动熄灭」逻辑本身是否正确（正式环境不要设这个变量）。
        [ "${LED_IDLE_IGNORE_CHG:-0}" = "1" ] && _chg=0

        # led_owner 每 5s 重读一次（面板可改；conf_get 是 sed fork，不能每拍跑）
        # led_owner 每 5s 重读（拍子 0.3s → 17 拍 ≈ 5s）
        [ $((_tick % 17)) -eq 1 ] && { _own=$(conf_get led_owner); [ -n "$_own" ] || _own=self; }

        # ---- v1.11 空闲 15s 自动熄灭 ----
        # "事件"= 会影响用户观察的输入变化：电量档、充电状态、热点、注册态/信号、
        #   按键开关灯、客户端数变化。事件一来就把计时归零并重新点亮。
        # 充电中不计时、不熄灭（用户明确要求）。
        # 定时器用 _tick（100ms/拍）累计，避免 fork date。
        _evt="$_cap|$_st|$_ap|$_sig|$_chg"
        if [ "$_evt" != "$_evt_last" ]; then
            _evt_last="$_evt"
            # ★★ v1.12 修「自动熄灭后又自己亮」（用户 2026-12-18 报障：
            #   「拔了充电器以后明明自动熄灭了，等会又亮」「我全部拔了也会这样」）。
            #   原逻辑：任何"事件"变化都 `rm LED_IDLE_FLAG` + `_idle_fired=0`，
            #   等于把熄灭状态整个撤销 → 重新计时 15s，灯就立刻先亮起来。
            #   而事件签名里含**电量 _cap**（1% 一跳）、**充电态 _st**（USB 供电
            #   插拔、充电/放电切换都跳）、**信号 _sig**（注册态抖动）——
            #   设备正常运行时这些一直在变，所以"熄了又亮"会反复发生。
            #   ★ 正确语义：熄灭是**用户级状态**，只有用户明确动作才能解除
            #     （电源键短按 / 面板点"点亮" / 灯被接管）。
            #     普通状态波动只重置计时，**不解除熄灭、不点亮**。
            _idle_ticks=0
        fi
        if [ "$_chg" = 1 ]; then
            # 充电中：不因空闲熄灭；**但已熄灭的不要因为插上充电器又亮起来**
            # （v1.12：用户拔插电源很频繁，若这里 rm 标志就等于每次插电都点亮，
            #   与"自动熄灭"直接冲突。已熄灭就维持熄灭。）
            _idle_ticks=0
            if [ "$_idle_fired" != 1 ]; then
                rm -f "$LED_IDLE_FLAG" 2>/dev/null
            fi
        elif [ "$_off" = 0 ] && [ "$_tst" = 0 ] && [ "$_own" = "self" ] && [ "$LED_IDLE_SEC" -gt 0 ] 2>/dev/null; then
            # 只在「灯确实该亮」的情况下计时（用户主动关灯/测试模式/灯交给别人时不参与）
            # ★ 若标志被外部清掉（按键唤醒 / 面板唤醒），说明用户要求重新点亮：
            #   立即解除 _idle_fired 并强制重绘一次（_last 清空让下面必然走 led_apply）。
            if [ ! -f "$LED_IDLE_FLAG" ] && [ "$_idle_fired" = 1 ]; then
                _idle_fired=0
                _idle_ticks=0
                _last=""
                ledw_wake
            fi
            _idle_ticks=$((_idle_ticks + 1))
            # ★ 拍子 0.3s：LED_IDLE_SEC 秒 = LED_IDLE_SEC/0.3 拍
            _idle_limit=$((LED_IDLE_SEC * 10 / 3))
            if [ "$_idle_ticks" -ge "$_idle_limit" ] && [ "$_idle_fired" = 0 ]; then
                _idle_fired=1
                : > "$LED_IDLE_FLAG" 2>/dev/null
                led_off_all
            fi
        else
            _idle_ticks=0
            _idle_fired=0
        fi

        # _cur 末尾拼 _tick/300（≈每 30s 变一次）：_led_blink_track 的 5min
        # 无网自动灭是时间驱动的，输入不变时签名缓存会把它饿死；更重要的是
        # 第三方写灯（如原厂 fyapp 被意外拉起踩灯）后，靠这个 30s 节拍
        # 无条件重放一次 led_apply 自愈回正确态，不用等人为重启 worker。
        # led_solid/led_blink 全部幂等（同值跳过），重放不会打断 timer 相位。
        # ★ 末尾拼 _tick/100（拍子 0.3s → 每 30s 变一次，与原来的 _tick/300 等效）
        _cur="$_cap|$_st|$_ap|$_sig|$_off|$_tst|$_own|$((_tick / 100))"
        if [ "$_cur" != "$_last" ]; then
            _last=$_cur
            # 解析注册态三元组 "REG:NR:SIM"（state_signal 写）
            S_REG=${_sig%%:*}
            _rest=${_sig#*:}
            S_NR=${_rest%%:*}
            S_SIM=${_rest#*:}
            S_HS_AP=$_ap
            S_BATT=$_cap
            [ -n "$S_BATT" ] || S_BATT=0
            S_BATT_STATUS=$_st
            [ -n "$S_BATT_STATUS" ] || S_BATT_STATUS=Unknown
            S_TS=1

            if [ "$_own" != "self" ]; then
                :                       # 灯交给别人（原厂 fyapp 在管），不动
            elif [ "$_tst" = 1 ]; then
                :                       # 手动测试模式：led_cli 在管，不动
            elif [ "$_off" = 1 ]; then
                led_off_all             # 用户短按关灯：灭一次后签名不变就不再动
            elif [ "$_idle_fired" = 1 ]; then
                :                       # ★ v1.11 已因空闲熄灭：保持灭，别被 30s 重放点亮
            else
                led_apply
            fi
        fi

        # ---- 睡眠：有事件 ~0ms 醒，无事件自适应睡 ----
        # ★★ 2026-12-19 性能优化（51% → 目标 <15%）：
        #   `read -t 0.1` 每 100ms 唤醒一次 = 10 次/秒调度，这是剩余 CPU 的主体。
        #   但**闪烁是内核 timer trigger 驱动的**（trigger=timer + delay_on/off），
        #   worker 根本不需要 100ms 精度去"维持"闪烁 —— 它只在状态变化时写一次
        #   寄存器，之后内核自己按 300/600/1000ms 翻转。
        #   所以：无 fifo 事件时睡 **0.3s**（3 次/秒），有事件时仍立即醒。
        #   用户按键/面板操作会写 fifo（ledw_wake），响应仍是 ~0ms，无感知差异。
        if [ "$_wake_ok" = 1 ]; then
            read -t 0.3 _w <& 3 2>/dev/null
        else
            sleep 0.3
        fi
    done
}

# ================= CLI =================
ledw_cli() {
    case "$1" in
        start)  ledw_start ;;
        stop)   ledw_stop ;;
        run)    ledw_run ;;       # worker 主循环入口（ledw_start 内部用）
        status)
            if ledw_running; then
                echo "ledw 运行中 (pid $(cat "$LEDW_PID" 2>/dev/null))"
            else
                echo "ledw 未运行（主循环 led_update 按 5s 兜底）"
            fi
            ;;
        *)
            echo "用法: fyapp ledw {start|stop|status}"
            ;;
    esac
}
