#!/bin/sh
# ============================================================================
#  pwrkeyd.sh   --  SZ50 (Unisoc UDX710 / SC2730) 电源键长按接管      v1.10
# ----------------------------------------------------------------------------
# 做什么:
#    【短按】 (held < PWR_OFF_SEC)    -> 切换指示灯 全灭 ↔ 恢复自动 (v1.6)
#    【长按】 (held >= PWR_OFF_SEC):
#       按住到点立刻                     -> 全灯灭+4G/5G红灯同步闪3次 -> 关机 (HOLD_FIRE=1)
#       按住满后松手                     -> 全灯灭+4G/5G红灯同步闪3次 -> 关机 (HOLD_FIRE=0)
#    ★ 没有"长按重启"档 (2026-09-23): 关机在 PWR_OFF_SEC(4s)+2.1s 派发,
#      约第 7.6s 断电, 在 SC2730 的 8s 硬件复位之前
#      —— 长按只会关机, 不会再变重启.
#
#  ★ 短按切换指示灯 (2026-09-29, v1.6):
#    短按 (< PWR_OFF_SEC) 不再 IGNORE —— 改为:
#      · 若当前灯亮 -> 全部熄灭, 并 touch /tmp/fyapp_led_off 让 fyapp 守护的
#        led_update 跳过 (否则 5 秒一拍会把灯改回状态).
#      · 若当前灯灭 -> 删除标志, 让 fyapp 下一拍按真实状态重新点亮.
#    范围覆盖全部 11 个灯 (8 gpio + 3 sc27xx:green/blue/red).
#    运行时偏好, 重启默认亮灯 (/tmp 是 tmpfs, 重启丢 —— 与 fyapp_led_test 一致).
#    与长按严格互斥: held >= PWR_OFF_SEC*100cs 走关机路径, 不 toggle.
#
#  ★ 防拔电全灭 (2026-09-29, v1.5):
#    实测拔掉充电器后内核会尝试进入挂起 (yocto.log: Vbus not present ->
#    dwc3_gadget_run_stop timeout -> sipa thread prepare suspend err), 结果是
#    userspace 被冻住、4G/5G 红灯停止闪烁、灯全灭, 插回充电器才恢复。
#    对策: 守护启动时常驻持一个 wake_lock(KEEP_AWAKE=1), 内核不再挂起 ->
#    灯保持常亮、系统不冻结。注意这是"防挂起", 与 v1.4 的"防误关机"是两回事。
#
#  ★ 防误关机 (2026-09-28, v1.4):
#    实测【拔掉充电器】后约 6 秒, /dev/input/event0 会冒出一个伪 KEY_POWER DOWN
#    (USB gadget / 充电 IC 切换引起, 源头在厂商固件, 我们改不了), 若不理它就会
#    走 HOLD_FIRE 判成长按 -> 全灯灭 + 关机 (用户反馈的"拔充电器指示灯全灭")。
#    两道防护:
#      1) 常开 event0 的 fd: dd 每次仍只读 1 条记录, 但 fd 不关 =>
#         两条记录之间到达的事件留在内核 evdev 队列里, 不再丢 UP
#         (原来 dd 每次开/关 fd, 间隔里到达的 UP 会永久丢失 => 短按被误判长按).
#      2) 电源路径门控: usb / 充电 IC 在线状态一变, 之后 CHG_GUARD_SEC 秒内
#         收到的 KEY_POWER 事件一律忽略.
#
#  ★ 关机提示 (2026-09-22 新增, 09-23 改版):
#    到触发点后先把【所有灯熄灭】, 再让 4G(lte_red) 与 5G(nr_red) 红灯【同步闪 3 次】,
#    每次亮 0.2s、间隔 0.75s (共约 2.1s), 然后派发关机.
#    闪烁期间挂 /tmp/fyapp_led_test, 让 fyapp 守护的自动灯效让位, 不会边闪边被改回去.
#    时序: PWR_OFF_SEC(4s) + 2.1s ≈ 6.1s 发出关机 -> 约 7.6s 断电 (< 8s 硬复位).
#
#  ★ "长按重启"为什么被删掉 (2026-09-23):
#    SC2730 的"长按 8 秒硬件复位"是 PMIC 内部状态机, AP 侧【无法关闭】(见下一节).
#    所以"删除长按重启"只能靠【永远抢在它前面断电】来实现:
#      4s 触发 -> 全灯灭+同步闪 2.1s -> 派发关机(6.1s) -> 约 1.5s 断电(7.6s) < 8s.
#    也就是说: 只要长按, 结局必定是关机, 不会再出现"长按变重启".
#    注意: 关机流程若异常卡死(极小概率), 第 8 秒硬件复位仍会兜底把设备重启,
#    这是硬件保险丝, 删不掉, 也正是 FALLBACK_SEC 必须 > 0 的原因.
#
#  ★ 为什么必须 HOLD_FIRE=1 (项目实测结论, 2026-09-21):
#    PMIC 长按复位固定 8 秒, 与 AP 无关. 若"长按"这个动作【从不松手】,
#    软件等不到 UP 事件:
#      · HOLD_FIRE=0 要等 UP 事件 -> 没松手就没有 UP -> 什么都不做 -> 8s 硬复位
#      · HOLD_FIRE=1 到点自己动手 -> 才能在 8s 之前抢先关机
#    这就是为什么"一台关不了机的设备"必须用 HOLD_FIRE=1.
#
#  为什么 ">15 秒才重启" 做不到 (硬件天花板, 不是没写):
#    SC2730 的"电源键长按复位"是 PMIC 内部硬件状态机, 固定 8 秒, 与 AP 无关.
#    本机 AP 侧不存在任何可调入口, 已逐条排除:
#      * 设备树        /proc/device-tree 下无 long / pwrkey / pwroff 任何属性
#      * 内核命令行    /proc/cmdline 无长按相关参数
#      * sysfs/模块参数 无 (只有 generic runtime-pm)
#      * /proc/kallsyms  不存在 (未编译 CONFIG_KALLSYMS)
#      * 唯一可疑的 /dev/pmic (misc 10:62) ABI 未公开, 盲写风险不可接受
#    => 按满 8 秒必然被硬件夺走. 重启档的实际阈值 = 8 秒.
#
#  事件源:
#    /dev/input/event0  (gpio-keys)   记录 = 24 字节 aarch64 input_event
#      [ 0..7]  tv_sec   i64 LE
#      [ 8..15] tv_usec  i64 LE
#      [16..17] type     u16 LE    (1 = EV_KEY)
#      [18..19] code     u16 LE    (116 = KEY_POWER)
#      [20..23] value    i32 LE    (1=按下 0=松开 2=连发)
#    DT 实测: gpio-keys/key-power      linux,code=0x74(116)  GPIO191 防抖10ms
#             gpio-keys/key-reset_key  linux,code=0x73(115)  GPIO73  防抖2ms
#    gpio-keys 的 EV=3 只有 EV_SYN|EV_KEY, 无连发 => 一次按压只有 2 个按键事件.
#
#  v1.7 新增: 物理复位键(Reset_Key, code 115)长按 RESET_HOLD_SEC 秒 -> 恢复出厂设置.
#    复位范围与 Web 端 dev.cgi 的 api_sys_reset 对齐, 见 fire_factory_reset.
#    松手即取消(按住未满 RESET_HOLD_SEC 秒就松开 -> 不动作), 防误触.
#
#  ★★ 复位键还有第二个身份, 本脚本【绝不碰】: 关机状态下按住它可进 U2S 刷机模式 ★★
#    U2S/download mode 由 BootROM + SPL 在 Linux 启动【之前】采样该键电平决定,
#    时序早于内核, 更早于本守护 —— 关机/冷启动时 pwrkeyd.sh 根本没有进程在跑,
#    所以这里的"长按 3 秒恢复出厂"不可能影响进刷机模式的那条通路.
#    已确认不改动的部分(硬性约束, 后续修改务必保持):
#      · 设备树 gpio-keys/key-reset_key 保持原样(未加 wakeup-source, 未改 linux,code)
#      · bootloader / 引导环境变量 / PMIC 配置 一律不动
#      · /usr/bin/keyevent-deamon 原厂二进制不动(它负责 mmitest 相关逻辑)
#    两条语义按【设备状态】天然分开, 互不干扰:
#      关机/冷启动时按住  -> BootROM 判为进 U2S(与本脚本无关)
#      Linux 运行中按住 3s -> 恢复出厂设置(本脚本)
#    ⚠ 反向约束: 也【不要】在 do_start 之类的地方按进程名去 kill, 见启停段落注释.
#
#  ★ v1.8 修复"连续短按反而关机" (2026-10-02 用户实测):
#    v1.7 把 .held / .resetheld 当【空文件】用 —— 只有"在/不在"两态, 分不清是哪一次按压.
#    于是每次 DOWN 拉起的计时器, 醒来时只要文件还在就动手:
#    用【上一次】按压的计时器, 去判【这一次】按压的标志, 必然误判.
#    实测日志: 第1次 DOWN 在 u=68100, 第4次 DOWN 在 u=68500,
#              第1次拉起的计时器在 u=68514 醒来, 看到第4次的标志 => 判成"没松手" => 关机
#              (68100 -> 68514 正好 4.14s, 就是 PWR_OFF_SEC).
#    修法: 标志文件里存"本次按压的起始时刻(厘秒)"当 token;
#          计时器醒来必须比对 token, 对不上说明自己属于更早那次按压(早已松手) -> 静默作废.
#          电源键(116) 与 复位键(115) 同源同修 —— 后者不修会误触发恢复出厂, 后果不可逆.
#
#  用法:
#    pwrkeyd.sh start|stop|restart|status|run|dry|selftest|resetdry|version
#
#  ⚠ 解析陷阱: 位置参数 >9 必须写 ${18} 而不是 $18(后者 = ${1}8).
#     本脚本已经把踩坑验证写进 selftest T2.
# ============================================================================

VERSION="1.12"

SELF=$0
APP=pwrkeyd
CONF=${PWRKEYD_CONF:-/etc/pwrkeyd.conf}
RUNDIR=${PWRKEYD_RUNDIR:-/mnt/data/pwrfix}
PIDFILE=$RUNDIR/$APP.pid
RUNLOCK=$RUNDIR/.runlock          # 原子锁目录: 保证全机只有一个 run 在读 event0
LOG=$RUNDIR/$APP.log

EVDEV=${PWRKEYD_EVDEV:-/dev/input/event0}
KEY_POWER=116
KEY_RESET=115
HOLDFLAG=$RUNDIR/.held
RESETFLAG=$RUNDIR/.resetheld # 复位键"仍按住"标志; 松手或触发后删除
PPFILE=$RUNDIR/.powerpath   # 最近一次【拔电】的时刻(cs_now) —— v1.11 起只有拔电方向才写
PPGUARDHITS=$RUNDIR/.pp_hits # v1.11: 本次拔电已吞掉的伪电源键次数(达上限即提前解除门控)

# ---- 默认值(可被 $CONF 覆盖) -----------------------------------------------
PWR_OFF_SEC=4        # 按住多少秒 -> 关机   (必须 < 8)
HOLD_FIRE=1          # 1 = 按住到点立刻关机(推荐, 长按不松也能关); 0 = 松手才关
: "${DRY_RUN:=0}"    # 1 = 只记录不真关机. 用 : ${VAR:=default} 让命令行 "DRY_RUN=1 pwrkeyd.sh ..." 前缀能生效(否则被这行无条件覆盖)
GRACE_SEC=10         # 开机后多少秒内不响应
CHG_GUARD_SEC=3      # ★ v1.11: 15 -> 3。拔电后多少秒内忽略电源键(伪键窗口)。
                     #   ★ 实测(2026-10-25, 913): 拔掉充电器后 event0 会冒出【一串】伪
                     #     KEY_POWER DOWN/UP —— 固定 3 次, 首现于变化后 ~60ms, 彼此间隔
                     #     ~830ms, 每次 DOWN→UP 约 130ms, 整串跨度 ~1.7s 后自行停止。
                     #     【插电方向一个伪键都没有】(00→11 后日志干净)。
                     #     旧实现无差别屏蔽 15s, 于是用户"拔电后按键 15 秒没反应"。
                     #   ★ v1.11 三重收敛: ① 窗口 15s→3s; ② 只有拔电(→00)方向设门控,
                     #     插电不设; ③ 吞够 CHG_GUARD_MAXHITS 次立即提前解除(实测 1.7s
                     #     就恢复, 不必干等 3s)。置 0 关闭本保护(不建议)。
CHG_GUARD_MAXHITS=3  # v1.11: 拔电后最多吞掉几次伪电源键即提前解除门控(实测序列长度=3)
# ---- v1.12 伪键节奏识别(单位: 厘秒 cs, 100cs = 1s) --------------------------
# 拔电注入的伪 KEY_POWER 有两个人手做不到的特征, 用它把伪键和真键分开:
PP_GHOST_FIRST_CS=20     # 拔电后 0.2s 内就来的第一次 => 必是伪键(人手反应 >=200ms)
PP_GHOST_GAP_MIN=65      # 之后以 0.65~1.00s 的等间隔连来 => 伪键节奏(实测 830ms)
PP_GHOST_GAP_MAX=100
# 两个都不满足 => 判真实按键, 立即放行并解除门控(旧实现会连真键一起吞 15s/1.5s)
WAKE_LOCK=0          # 1 = 按住期间持 wake_lock. 本机 autosleep=off 不休眠, 无需开
KEEP_AWAKE=1         # 1 = 守护启动后【常驻】持一个 wake_lock(名字=pwrkeyd), 不释放.
                     #   ★ 实测(2026-09-29): 拔掉充电器后内核会尝试进入挂起
                     #     (yocto.log: Vbus not present -> dwc3_gadget_run_stop
                     #      timeout -> sipa thread prepare suspend err), 结果是
                     #     userspace 被冻住、4G/5G 红灯停止闪烁、灯全灭, 插回才恢复。
                     #     常驻 wake_lock 可让内核不再挂起 -> 灯保持常亮、系统不冻结。
                     #     置 0 关闭(会复现"拔电灯全灭")。
LED_TOGGLE_ON_SHORT=1 # 1 = 短按(< PWR_OFF_SEC)切换指示灯 全灭 ↔ 恢复 (v1.6).
                     #   设 0 = 关闭(回到旧行为: 短按啥也不做).
                     #   注意: 长按(>= PWR_OFF_SEC)仍走关机, 不受此项影响.
POWEROFF_CMD=/sbin/poweroff
POWEROFF_DELAY=0     # HOLD_FIRE=1 时必须 0, 8 秒窗口很窄
FALLBACK_SEC=2       # 主命令发出后 N 秒仍未断电则升级; 0 = 关闭升级
                     #   ★ 必须整数(参与 $((FALLBACK_SEC*5)) 运算).
                     #   闪灯加长后派发点=6.1s, 干净关机约 1.5s -> 7.6s 断电 < 8s.
                     #   兜底取 2(=8.1s) 只是保险: 真到那一步硬件复位(8s)已先发生,
                     #   取 1(=7.1s) 反而会抢在干净关机完成前 poweroff -f, 不要调小.
LOG_MAX=262144
LOG_SYNC=1           # 1 = 每条日志后 sync. 硬件复位会丢掉未落盘日志, 调试期务必开
DEBUG_EV=0           # 1 = 把 event0 的每个事件都记下来(排障用)
HB_SEC=30            # 守护心跳周期(秒), 0 = 关. 用来证明"按键那一刻守护还活着"

# ---- v1.7 物理复位键 -> 恢复出厂设置 ---------------------------------------
RESET_ENABLE=1       # 1 = 启用物理复位键(Reset_Key, code 115)长按恢复出厂; 0 = 关闭
                     #   ★ 用【长按】而不是短按: 复位键是刻意去按的, 长按可避免
                     #     搬运/口袋挤压造成的误触发(误触一次 = 配置全没).
RESET_HOLD_SEC=3     # 按住多少秒 -> 恢复出厂. 未满即松手 = 取消
RESET_REBOOT_DELAY=2 # 复位动作完成后多少秒重启
RESET_LED_BLINKS=3   # 复位前全灯快闪次数(提示用户"正在恢复出厂")
RESET_LED_ON=0.15    # 每次亮多久(秒)
RESET_LED_OFF=0.15   # 每次灭多久(秒)

# ---- 关机提示灯 -------------------------------------------------------------
LED_ROOT=${LED_ROOT:-/sys/class/leds}
# 闪之前先"全灯熄灭"的节点清单(全部 11 个)
PWR_LED_ALL="lte_green lte_red nr_green nr_red vbat_green vbat_red wifi_green wifi_red sc27xx:green sc27xx:blue sc27xx:red"
PWR_LED_BLINK="lte_red nr_red"  # 4G/5G 红灯同步闪
PWR_LED_BLINKS=5                # 闪烁次数
PWR_LED_ON=0.2                  # 每次亮多久(秒)
# 时序校验 (HOLD_FIRE=1, PWR_OFF_SEC=4): 4.0s 到点 -> 全灭 -> 闪 N 次 -> 派发关机.
#   每次循环 = ON + OFF = 0.2 + OFF. 要求派发点 < 8s (SC2730 硬复位) 留 1s 余量.
#   N=5, 0.2*5 + OFF*5 < 4 -> OFF*5 < 3 -> OFF < 0.6. 取 OFF=0.35 (每循环 0.55s, 5 次=2.75s,
#   派发点 6.75s < 8s). N=3 时 OFF=0.75 是旧值.
PWR_LED_OFF=0.35                # 每次间隔多久(秒)
FYAPP_LED_TESTFLAG=/tmp/fyapp_led_test   # fyapp 守护的手动灯效标志, 挂它让位
LED_OFF_FLAG=/tmp/fyapp_led_off          # v1.6: 短按"全灭"标志, fyapp 守护见此就跳过 led_update
                                        #  (与上面 fyapp_led_test 语义区分: 一个是手动测试,
                                        #   一个是用户主动关灯偏好; fyapp 的 led_update 两个
                                        #   都检查). 重启默认亮灯 (/tmp tmpfs 丢)。

[ -f "$CONF" ] && . "$CONF"

mkdir -p "$RUNDIR" 2>/dev/null

# ============================== 工具 ========================================
# 注意: 每条日志后 sync —— PMIC 硬复位是"拔电", ubifs 未 commit(默认约 5s)的
#       日志会整条丢掉, 上一次排障就是被这个坑到. 调试期必须开 LOG_SYNC.
log() {
    local _u _ts
    read _u _ < /proc/uptime 2>/dev/null
    # 2026-12-23 性能: $(date) 子壳 -> bash 内建 strftime(0 fork)
    printf -v _ts '%(%F %T)T' -1 2>/dev/null || _ts=$(date '+%F %T')
    printf '[%s u=%s] %s\n' "$_ts" "${_u/./}" "$*"
    [ "$LOG_SYNC" = "1" ] && sync 2>/dev/null
    return 0
}

raw() { printf '%s\n' "$*"; }

cs_now() {
    local _a _b
    read _a _b < /proc/uptime 2>/dev/null || return 1
    printf '%s' "${_a/./}"          # 445.94 -> 44594 (厘秒)
}

wake_lock_on()  { [ "$WAKE_LOCK" = "1" ] || return 0; echo "$APP" > /sys/power/wake_lock   2>/dev/null; return 0; }
wake_lock_off() { [ "$WAKE_LOCK" = "1" ] || return 0; echo "$APP" > /sys/power/wake_unlock 2>/dev/null; return 0; }

rotate_log() {
    local _sz
    [ -f "$LOG" ] || return 0
    _sz=$(wc -c < "$LOG" 2>/dev/null)
    case "$_sz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_sz" -gt "$LOG_MAX" ] && mv -f "$LOG" "$LOG.1"
    return 0
}

# 返回当前真正持有原子锁(RUNLOCK)的 pwrkeyd "run" 主循环 pid (排除自身), 无则空.
# 只认"持有锁且还活着"的 run —— 正在退出(EXIT trap 已清锁)或被 SIGKILL 残留的
# 进程不算, 避免重启/杀进程瞬间误判"已在运行"导致新实例起不来.
# (纯 /proc cmdline 扫描会让新旧两个 run 互相看到、双双退出, 实测 restart 直接
#  FAILED to start —— 该坑在 mifi 世代机器上踩过, 这里改用以锁为准.)
_daemon_pid() {
    local _me=$$ _lp _c
    [ -f "$RUNLOCK/pid" ] || return 1
    _lp=$(cat "$RUNLOCK/pid" 2>/dev/null)
    case "$_lp" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_lp" = "$_me" ] && return 1
    [ -d "/proc/$_lp" ] || return 1
    _c=$( { tr '\0' ' ' < /proc/$_lp/cmdline; } 2>/dev/null )
    case "$_c" in *"pwrkeyd.sh run"*) ;; *) return 1 ;; esac
    # 2026-10-23 加固: 光靠子串匹配, 若 RUNLOCK/pid 里的 pid 已死且被别的进程复用
    # (典型: 运维时 adb shell 里 grep 'pwrkeyd.sh run', 命令行同样含该子串),
    # 会误判"已在运行"而拒绝拉起. 这里再校验参数结构: 解释器 + 脚本 + run.
    case "$-" in *f*) local _f=1 ;; *) local _f=0; set -f ;; esac
    set -- $_c
    [ "$_f" = 0 ] && set +f
    [ $# -ge 2 ] || return 1
    case "$1" in
        */sh|sh|*/busybox|busybox|*pwrkeyd.sh) ;;
        *) return 1 ;;
    esac
    case "$1" in
        *pwrkeyd.sh) ;;
        *)
            case "$2" in
                *pwrkeyd.sh) ;;
                *) return 1 ;;
            esac
            ;;
    esac
    local _hit=0 _a
    for _a in "$@"; do [ "$_a" = "run" ] && _hit=1 && break; done
    [ "$_hit" = 1 ] || return 1
    echo "$_lp"
    return 0
}

# 原子锁: 保证全机只有一个 run 在读 event0. mkdir 是原子操作, 无竞态;
# 若锁已存在但持有者 pid 已死(异常退出残留), 清掉重抢, 避免起不来.
# ★ v1.10 (2026-10-24) 修复 PID 复用造成的"假阳性已在运行":
#   旧实现只认 mkdir 是否成功 + 锁里 pid 是否还活着(/proc 目录存在),
#   不校验 pid 究竟是不是 pwrkeyd 自己. 于是两种 reboot 后场景会自退:
#     场景A: 上次关机 daemon 被 SIGKILL / 只读重挂时 EXIT trap 没清锁 ->
#            RUNLOCK 目录残留在 /mnt/data(ubi, 跨重启保留). reboot 后内核
#            恰好把同一 pid 分给新 pwrkeyd(本进程=$$) -> 锁里 pid "活着" ->
#            旧逻辑不清除 -> mkdir 失败 -> 自退 -> 无人读 event0 -> 按键全失效.
#     场景B: 锁里 pid 被开机后无关进程复用 -> 旧逻辑只看 /proc 存在就当"别的
#            实例活着" -> 不清除 -> 自退.
#   新逻辑: 锁存在时, 若 (pid==$$ 是我自己) 或 (pid 已死) 或 (pid 活着但
#           cmdline 不是 pwrkeyd.sh run) -> 一律视为陈旧锁, 清掉重抢.
#   只有"锁里 pid 活着且 cmdline 确为 pwrkeyd.sh run 且不是我"才认定真·冲突.
pwrkey_take_lock() {
    if mkdir "$RUNLOCK" 2>/dev/null; then
        echo $$ > "$RUNLOCK/pid" 2>/dev/null
        return 0
    fi
    _lp=$(cat "$RUNLOCK/pid" 2>/dev/null)
    case "$_lp" in
        ''|*[!0-9]*)
            # 损坏的锁(pid 不是合法数字) -> 直接清
            rm -rf "$RUNLOCK" 2>/dev/null
            ;;
        *)
            if [ "$_lp" = "$$" ]; then
                # 场景A: 锁里就是我自己(reboot 后 pid 复用). 视为我已持有, 直接续占.
                echo $$ > "$RUNLOCK/pid" 2>/dev/null
                return 0
            fi
            if [ ! -d "/proc/$_lp" ]; then
                # pid 已死 -> 陈旧锁
                rm -rf "$RUNLOCK" 2>/dev/null
            else
                # pid 还活着: 校验它到底是不是 pwrkeyd 的另一个 run
                _c=$( { tr '\0' ' ' < /proc/$_lp/cmdline; } 2>/dev/null )
                case "$_c" in
                    *"pwrkeyd.sh run"*) ;;   # 真·另一个活实例 -> 不清, 走下面 return 1
                    *) rm -rf "$RUNLOCK" 2>/dev/null ;;  # 场景B: pid 被无关进程复用 -> 清
                esac
            fi
            ;;
    esac
    if mkdir "$RUNLOCK" 2>/dev/null; then
        echo $$ > "$RUNLOCK/pid" 2>/dev/null
        return 0
    fi
    return 1
}

is_running() {
    local _p
    # 先查 PIDFILE(快路径)
    if [ -f "$PIDFILE" ]; then
        _p=$(cat "$PIDFILE" 2>/dev/null)
        case "$_p" in ''|*[!0-9]*) ;; *)
            [ -d "/proc/$_p" ] && return 0 ;;
        esac
    fi
    # 兜底: /proc 里已有持有锁的 run 在跑(PIDFILE 缺失/损坏也能判活)
    _daemon_pid >/dev/null && return 0
    return 1
}

# 数一数当前有几个进程在用 dd 读 event0.
# 只认 cmdline 以 "dd" 开头、且(命令行写了 event0 或 fd0 指向 event0)的进程 ——
# 这样就不会把 "某条 shell 的命令行里恰好写了 event0 字样" 误算进来(踩过一次).
count_evdev_readers() {
    # 2026-12-23 性能: 原来每个 /proc/<pid> 一个 tr 子壳(+ readlink), 实测单次
    #   ~290 fork（心跳每 30s 一次, 把整机 fork 抬高一截）。改为全内建:
    #     · /proc/<pid>/comm 内建 read 判 "dd"（0 fork）; 非 dd 直接跳过
    #     · cmdline 内建 read（0 fork）
    #     · fd0 用 bash 内建 [ -ef ] 判与 $EVDEV 同 inode（替代 readlink）
    #   结果同时放全局 _CEV_N, 调用方可免 $( ) 子壳.
    local _p _c _n=0
    for _p in /proc/[0-9]*; do
        _c=""
        IFS= read -r _c 2>/dev/null < "$_p/comm" || :
        [ "$_c" = "dd" ] || continue
        _c=""
        IFS= read -r _c 2>/dev/null < "$_p/cmdline" || :
        case "$_c" in
            dd*event0*) _n=$((_n + 1)) ;;   # 老写法: dd if=<event0>
            dd*)
                # 新写法用常开 fd (dd bs=24 count=1 <&3, 见 run_loop): cmdline 里
                # 不再有 event0, 只能看它的 fd0 指向哪 —— 指向 event0 才算读者.
                if [ "$_p/fd/0" -ef "$EVDEV" ] 2>/dev/null; then _n=$((_n + 1)); fi
                ;;
        esac
    done
    _CEV_N=$_n
    printf '%s' "$_n"
}

# ---- v1.6 短按切换指示灯 ----------------------------------------------------
# 全部 11 个灯节点 (8 gpio + 3 sc27xx), 关机提示灯 PWR_LED_ALL 已经覆盖 —— 直接复用.
_leds_write_0() {
    for _n in $PWR_LED_ALL; do
        printf 'none' > "$LED_ROOT/$_n/trigger" 2>/dev/null
        printf '0'    > "$LED_ROOT/$_n/brightness" 2>/dev/null
    done
}

# 快照文件 (rW 跨重启, 同 RUNDIR). 每行: node=trigger brightness delay_on delay_off
# 格式示例: lte_red=timer 255 300 300
LED_SNAP=$RUNDIR/.led_snapshot

# 关灯前把每个节点当时的 trigger / brightness / delay_on / delay_off 记下来,
# 让开灯时能【精确恢复】—— 原本灭的保持灭, 原本 600ms 闪的也还是 600ms,
# 而不是一刀切全亮/全闪 (之前 v1.6b 这样做, 结果所有灯同步 500ms 闪, 看起来
# 就是"红绿一起亮 + 闪几次再变回去", 用户反馈刺眼).
# ★ trigger 节点输出格式是 "none [timer] [default-on]" 这样带括号的, 用 sed 抽 [xxx].
# ★ timer trigger 下 brightness 是瞬时值 (300ms on / 300ms off, 快照时可能刚好在 off),
#   所以只要 trigger 是 timer/heartbeat/default-on 这类"会亮的 trigger", brightness
#   一律写 max_brightness (恢复时保证"亮"), 只有 none 才记真实 brightness.
_leds_take_snapshot() {
    : > "$LED_SNAP"
    for _n in $PWR_LED_ALL; do
        [ -e "$LED_ROOT/$_n/brightness" ] || continue
        _trig=$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$LED_ROOT/$_n/trigger" 2>/dev/null)
        case "$_trig" in ''|*[!a-z_]*) _trig=none ;; esac
        _b=$(cat "$LED_ROOT/$_n/brightness" 2>/dev/null)
        _don=$(cat "$LED_ROOT/$_n/delay_on" 2>/dev/null)
        _doff=$(cat "$LED_ROOT/$_n/delay_off" 2>/dev/null)
        case "$_b" in ''|*[!0-9]*) _b=0 ;; esac
        case "$_don" in ''|*[!0-9]*) _don=0 ;; esac
        case "$_doff" in ''|*[!0-9]*) _doff=0 ;; esac
        # timer/heartbeat/default-on 是"会亮的 trigger", brightness 一律取 max_brightness
        # 恢复时保证节点"亮着" —— 如果快照时刚好在 timer 的 off 周期, 读出来是 0,
        # 直接记 0 恢复后节点就还是灭的 (trigger=timer 但 kernel 没自动切到 on).
        case "$_trig" in timer|timer-oneshot|heartbeat|default-on)
            _m=$( { cat "$LED_ROOT/$_n/max_brightness"; } 2>/dev/null )
            case "$_m" in ''|*[!0-9]*|0) _m=255 ;; esac
            _b="$_m"
            ;;
        esac
        printf '%s=%s %s %s %s\n' "$_n" "$_trig" "$_b" "$_don" "$_doff" >> "$LED_SNAP"
    done
}

# 按快照把每个节点精确恢复回去. 没有快照就当作新安装: 空操作 (节点保持当前状态,
# 实际上开关灯都会紧接着快照写文件, 所以没快照只是第一次).
# ★ 关键: 先写 trigger 再写 brightness —— 若节点之前是 none trigger + 0 brightness,
#   先写 brightness 可能被"无 trigger 无灯效"的内核状态机忽略, 导致写了也白写.
_leds_restore_snapshot() {
    [ -f "$LED_SNAP" ] || return 0
    while IFS='= ' read -r _n _trig _b _don _doff; do
        [ -n "$_n" ] || continue
        [ -e "$LED_ROOT/$_n/brightness" ] || continue
        printf '%s' "$_trig"  > "$LED_ROOT/$_n/trigger"    2>/dev/null
        case "$_trig" in timer|timer-oneshot)
            [ "$_don"  != "0" ] && printf '%s' "$_don"   > "$LED_ROOT/$_n/delay_on"   2>/dev/null
            [ "$_doff" != "0" ] && printf '%s' "$_doff"  > "$LED_ROOT/$_n/delay_off" 2>/dev/null
            ;;
        esac
        printf '%s' "$_b"   > "$LED_ROOT/$_n/brightness" 2>/dev/null
    done < "$LED_SNAP"
}

led_turn_off() {
    _leds_take_snapshot                  # 关灯前把真实状态记下来
    _leds_write_0                        # 全灭
    touch "$LED_OFF_FLAG" 2>/dev/null    # 让 fyapp 的 led_update 跳过, 不再改回
    rm -f /tmp/fyapp_led_idle_off 2>/dev/null   # v1.11 手动关灯接管，清空闲熄灭标志
    log "LED_TOGGLE 全部熄灭 (快照已写 $LED_SNAP, 已挂 $LED_OFF_FLAG)"
}

led_turn_on() {
    rm -f "$LED_OFF_FLAG"                # 去掉抑制标志, fyapp 下一拍能驱动
    rm -f /tmp/fyapp_led_idle_off 2>/dev/null   # v1.11 按键唤醒：解除空闲熄灭
    _leds_restore_snapshot               # 按快照精确恢复真实状态 (不等 fyapp)
    # 快照恢复后节点已经是精确态, fyapp 下一拍会再次覆盖 —— 完全一致或更精确(因为 state_collect 刚采集完)
    log "LED_TOGGLE 已删 $LED_OFF_FLAG, 灯按快照精确恢复 ($LED_SNAP)"
}

led_toggle() {
    # ★ v1.11 空闲 15s 自动熄灭的按键语义（2026-12-18）：
    #   若灯是因「空闲超时」而灭（/tmp/fyapp_led_idle_off 存在，但 LED_OFF_FLAG 不存在），
    #   用户短按的第一下应当是「唤醒点亮」，而不是被判成「关灯」（否则连按两次才有反应，
    #   体验很奇怪）。所以这里先清空闲标志并恢复亮灯，直接返回。
    if [ -f /tmp/fyapp_led_idle_off ] && [ ! -f "$LED_OFF_FLAG" ]; then
        rm -f /tmp/fyapp_led_idle_off 2>/dev/null
        _leds_restore_snapshot
        log "LED_TOGGLE 空闲已灭 -> 按键唤醒点亮"
        return 0
    fi
    if [ -f "$LED_OFF_FLAG" ]; then
        led_turn_on
    else
        led_turn_off
    fi
}

# 关机确认提示: 全部灯先熄灭, 然后 4G/5G 红灯同步闪 3 次(间隔 0.75s, 共约 1.8s),
# 派发关机前同步执行.
power_led_notice() {
    # 关掉 v1.6 的关灯偏好 + 清快照: 关机提示的闪灯需要驱动全部灯, 不能被抑制.
    # 重启后灯应回到真实状态 (fyapp 守护驱动), 不该从上一次"关灯偏好"快照硬恢复.
    rm -f "$LED_OFF_FLAG" "$LED_SNAP" "$FYAPP_LED_TESTFLAG" 2>/dev/null
    # 挂 fyapp 的手动灯效标志: 否则 led_update(5s 一拍)可能在闪烁中途把灯
    # 按状态改回去, 出现"闪一半被点亮".
    touch "$FYAPP_LED_TESTFLAG" 2>/dev/null

    # 1) 全灯熄灭: 清 trigger(防硬件 pattern 继续闪) + brightness 归零
    for _n in $PWR_LED_ALL; do
        printf 'none' > "$LED_ROOT/$_n/trigger" 2>/dev/null
        printf '0'    > "$LED_ROOT/$_n/brightness" 2>/dev/null
    done

    # 2) 4G/5G 红灯同步闪 N 次 (亮值取各节点 max_brightness, 写 1 会几乎看不见)
    _i=1
    while [ "$_i" -le "$PWR_LED_BLINKS" ]; do
        for _n in $PWR_LED_BLINK; do
            _m=$( { cat "$LED_ROOT/$_n/max_brightness"; } 2>/dev/null)
            [ -n "$_m" ] || _m=255
            printf '%s' "$_m" > "$LED_ROOT/$_n/brightness" 2>/dev/null
        done
        sleep "$PWR_LED_ON"
        for _n in $PWR_LED_BLINK; do
            printf '0' > "$LED_ROOT/$_n/brightness" 2>/dev/null
        done
        [ "$_i" -lt "$PWR_LED_BLINKS" ] && sleep "$PWR_LED_OFF"
        _i=$((_i + 1))
    done
    log "PWR_LED 全灯熄灭, 4G/5G红灯同步闪 ${PWR_LED_BLINKS} 次(间隔${PWR_LED_OFF}s) -> 关机"
    return 0
}

# ============================== 关机 ========================================
# 派发链(全部在自己 setsid 出来的子进程里, 被 rc0.d 杀掉也不影响):
#   sync -> [POWEROFF_DELAY]s -> /sbin/poweroff(干净: 走 rc0.d 全链)
#   -> 之后每 0.2s 打一条 [alive] tick, 日志最后一条时间戳 = 真正断电时刻
#   -> 第 FALLBACK_SEC 秒仍未断电 => sync; /sbin/poweroff -f (跳 init 直走 syscall)
#   -> 40s 仍未断电 => kernel.poweroff_cmd + sysrq 'o'
fire_poweroff() {
    if [ "$DRY_RUN" = "1" ]; then
        log "ACTION(DRY_RUN) 本应执行: sync; sleep $POWEROFF_DELAY; $POWEROFF_CMD"
        return 0
    fi
    log "ACTION 派发关机: sync; sleep $POWEROFF_DELAY; $POWEROFF_CMD  (兜底 ${FALLBACK_SEC}s)"
    sync
    setsid sh -c "
        echo \"[\$(date '+%F %T')] [fire] start delay=$POWEROFF_DELAY cmd=$POWEROFF_CMD fallback=$FALLBACK_SEC\"
        sync
        sleep $POWEROFF_DELAY
        echo \"[\$(date '+%F %T')] [fire] exec $POWEROFF_CMD\"
        $POWEROFF_CMD
        _n=0
        _fb=$(( FALLBACK_SEC * 5 ))
        while [ \"\$_n\" -lt 200 ]; do
            sleep 0.2
            _n=\$((_n + 1))
            echo \"[\$(date '+%F %T')] [alive] tick=\$_n\"
            if [ \"\$_fb\" -gt 0 ] && [ \"\$_n\" -eq \"\$_fb\" ]; then
                echo \"[\$(date '+%F %T')] [FB1] 主命令未生效 -> sync + $POWEROFF_CMD -f\"
                sync; sync; $POWEROFF_CMD -f
            fi
        done
        echo \"[\$(date '+%F %T')] [FB2] 仍未断电 -> kernel.poweroff_cmd + sysrq o\"
        echo /sbin/poweroff -f > /proc/sys/kernel/poweroff_cmd 2>/dev/null
        echo o > /proc/sysrq-trigger 2>/dev/null
        sleep 2
        echo \"[\$(date '+%F %T')] [FB3] 重试 sysrq o\"
        echo o > /proc/sysrq-trigger 2>/dev/null
    " >>"$LOG" 2>&1 </dev/null &
    return 0
}

# ============================== 恢复出厂 ====================================
# 物理复位键(Reset_Key, code 115)长按触发. 复位范围与 Web 端 dev.cgi 的
# api_sys_reset 对齐: fyapp 配置 / 定时任务 / 流量限额 / 热点黑白名单 / 壁纸,
# 然后重启. **不碰 /mnt/data 下的用户数据**(与 Web 端口径一致).
#   ★ 流量限额这里用"整文件重写"(只替换 liuliang 行): dev.cgi 原来的写法是
#     sed -n 's/^liuliang=.*/liuliang=0/p' 后整文件覆盖, 会把 traffic.ini 里
#     其余键(charge_auto/charge_max/charge_min/feixing)一起抹掉 —— 属潜在 bug,
#     本脚本不跟随该写法.
reset_led_notice() {
    # 关掉 v1.6 的关灯偏好 + 清快照: 提示闪灯要驱动全部灯, 不能被抑制
    rm -f "$LED_OFF_FLAG" "$LED_SNAP" "$FYAPP_LED_TESTFLAG" 2>/dev/null
    # 挂 fyapp 的手动灯效标志: 否则 led_update(5s 一拍)会在闪烁中途按状态改回去
    touch "$FYAPP_LED_TESTFLAG" 2>/dev/null

    _i=1
    while [ "$_i" -le "$RESET_LED_BLINKS" ]; do
        for _n in $PWR_LED_ALL; do
            printf 'none' > "$LED_ROOT/$_n/trigger" 2>/dev/null
            _m=$( { cat "$LED_ROOT/$_n/max_brightness"; } 2>/dev/null)
            [ -n "$_m" ] || _m=255
            printf '%s' "$_m" > "$LED_ROOT/$_n/brightness" 2>/dev/null
        done
        sleep "$RESET_LED_ON"
        for _n in $PWR_LED_ALL; do
            printf '0' > "$LED_ROOT/$_n/brightness" 2>/dev/null
        done
        [ "$_i" -lt "$RESET_LED_BLINKS" ] && sleep "$RESET_LED_OFF"
        _i=$((_i + 1))
    done
    log "RESET_LED 全灯快闪 ${RESET_LED_BLINKS} 次 -> 恢复出厂"
    return 0
}

fire_factory_reset() {
    log "RESET 触发恢复出厂设置"
    reset_led_notice

    if [ "$DRY_RUN" = "1" ]; then
        log "ACTION(DRY_RUN) 本应恢复出厂并重启; 实际未改动任何文件"
        return 0
    fi

    _did=""
    if [ -f /home/root/fyapp/fyapp.conf ]; then
        rm -f /home/root/fyapp/fyapp.conf
        _did="$_did fyapp.conf"
    fi
    if [ -f /home/root/fyapp/tasks.conf ]; then
        rm -f /home/root/fyapp/tasks.conf
        _did="$_did tasks.conf"
    fi
    # ★ 复位后必须补回 led_owner=self: 否则 fyapp 的 led_update() 第一行
    #   [ "$(conf_get led_owner)" = "self" ] || return 0 会永远 return,
    #   全部指示灯从此再不被驱动(复位实测踩中: 灯全灭且无法恢复; 且 dev.cgi/WebUI
    #   都没有写这个键的地方, 用户自己也没法救回来).
    #   conf_get 取最后一条, 所以直接追加即可覆盖旧值.
    printf 'led_owner=self\n' >> /home/root/fyapp/fyapp.conf
    _did="$_did led_owner=self"
    if [ -f /webui/traffic.ini ]; then
        sed 's/^liuliang=.*/liuliang=0/' /webui/traffic.ini > /tmp/.pwrkeyd_rst.$$ 2>/dev/null \
            && cat /tmp/.pwrkeyd_rst.$$ > /webui/traffic.ini
        rm -f /tmp/.pwrkeyd_rst.$$
        _did="$_did traffic.ini(liuliang=0)"
    fi
    if [ -f /var/lib/wifi/hostapd.deny ]; then
        : > /var/lib/wifi/hostapd.deny
        _did="$_did hostapd.deny"
    fi
    if [ -f /var/lib/wifi/hostapd.accept ]; then
        : > /var/lib/wifi/hostapd.accept
        _did="$_did hostapd.accept"
    fi
    rm -rf /mnt/data/fyapp/wall 2>/dev/null
    rm -f  /tmp/fyapp_ng_blocked 2>/dev/null

    log "RESET 已复位:${_did} ; /mnt/data 用户数据未动 -> ${RESET_REBOOT_DELAY}s 后重启"
    sync
    setsid sh -c "sleep $RESET_REBOOT_DELAY; /sbin/reboot" >>"$LOG" 2>&1 </dev/null &
    return 0
}

# 复位键 HOLD 计时器: 与电源键一样"按住到点即触发"; 松手则由 run_loop 删
# RESETFLAG, 本计时器醒来发现标志没了/不是自己那次的就不动作(= 取消).
# ★ v1.8: token 比对与 holdfire_timer 同构.
# ★ v1.9 新增: 复位长按期间灯反馈.
#   原厂 keyevent-deamon 的 do_factoryreset 路径【没有任何灯反馈】—— 用户按住 3s
#   期间毫无提示, 不知道自己在计时、快触发了. 这里在计时期间每秒给一次全灯脉冲
#   (reset_feedback_tick), 到 ${RESET_HOLD_SEC}s 才正式触发 fire_factory_reset
#   (其 reset_led_notice 再全灯快闪 3 次). 松手取消(RESETFLAG 没了/不是本 token)
#   立即静默退出, 不闪不动作.
#   脉冲只动 brightness 0.1s 亮/0.1s 灭, 不碰 TESTFLAG/快照 —— 与 fyapp ledw 5s 一拍
#   互不打架, 脉冲过后灯会被 ledw 改回真实态; DRY_RUN 下也照闪(反馈本就该可见).
reset_feedback_tick() {
    local _n _m
    for _n in $PWR_LED_ALL; do
        _m=$( { cat "$LED_ROOT/$_n/max_brightness"; } 2>/dev/null)
        [ -n "$_m" ] || _m=255
        printf '%s' "$_m" > "$LED_ROOT/$_n/brightness" 2>/dev/null
    done
    sleep 0.1
    for _n in $PWR_LED_ALL; do
        printf '0' > "$LED_ROOT/$_n/brightness" 2>/dev/null
    done
    sleep 0.1
}

resetfire_timer() {
    local _tok=$1 _i=0
    while [ "$_i" -lt "$RESET_HOLD_SEC" ]; do
        sleep 1
        [ -f "$RESETFLAG" ] || return 0
        if [ "$(cat "$RESETFLAG" 2>/dev/null)" != "$_tok" ]; then
            log "RESET 计时器(token=${_tok})已作废: 当前按住的是另一次按压"
            return 0
        fi
        reset_feedback_tick
        log "RESET 计时脉冲 #${_i} (共 ${RESET_HOLD_SEC})"
        _i=$((_i + 1))
    done
    log "RESET 按住已达 ${RESET_HOLD_SEC}s 未松手 -> 恢复出厂"
    rm -f "$RESETFLAG" 2>/dev/null
    fire_factory_reset
}

# ============================== 心跳 ========================================
# 主循环会阻塞在 dd 上, 没法自己打心跳, 所以另起一个独立进程.
# 它只做一件事: 每 HB_SEC 秒记一行 "守护还在 + event0 的读者数".
# 作用: 下次如果再"毫无痕迹地重启", 一眼就能分辨是
#   (a) 守护早就死了/被杀了, 还是
#   (b) 守护活着且正在读事件, 只是没到触发条件.
heartbeat_loop() {
    local _me=$1 _n _ts _z _w=0 _hb_s=${HB_SEC:-30} _ff=/tmp/.pwrkeyd_hb.fifo
    case "$_hb_s" in ''|*[!0-9]*) _hb_s=30 ;; esac
    [ "$_hb_s" -ge 1 ] 2>/dev/null || _hb_s=5
    # 2026-12-23 性能: 用 FIFO + bash 内建 read -t 代替 sleep(1 fork/30s);
    #   ⚠ 不能用 /dev/zero —— read -t 在 /dev/zero 上立刻返回空串 => 100% 忙转烧 CPU.
    #   O_RDWR 打开(exec 9<>)自己持有写端, 不会 EOF, 才会真正睡满 _hb_s.
    rm -f "$_ff" 2>/dev/null
    if mkfifo "$_ff" 2>/dev/null && exec 9<>"$_ff" 2>/dev/null; then
        _w=1
        trap 'rm -f /tmp/.pwrkeyd_hb.fifo 2>/dev/null' EXIT
        trap 'rm -f /tmp/.pwrkeyd_hb.fifo 2>/dev/null; exit 0' TERM INT
    fi
    while [ -d "/proc/$_me" ]; do
        if [ "$_w" = "1" ]; then
            read -t "$_hb_s" _z <&9 2>/dev/null || :
        else
            sleep "$_hb_s" 2>/dev/null || sleep 5
        fi
        [ -d "/proc/$_me" ] || break
        count_evdev_readers >/dev/null 2>&1; _n=$_CEV_N
        printf -v _ts '%(%F %T)T' -1 2>/dev/null || _ts=$(date '+%F %T')
        raw "[$_ts] [hb] daemon=$_me alive readers=$_n"
    done
    if [ "$_w" = "1" ]; then exec 9<&- 2>/dev/null; rm -f "$_ff" 2>/dev/null; fi
}

# ============================== 电源路径门控 ================================
# 电源路径 = usb 在线位 + 充电 IC 在线位 拼成的两位串(如 "11" 插着 / "00" 拔了).
# 一变就把当前 cs_now 写进 PPFILE; chg_guard_hold() 据此判断"是否刚变化过".
# 目的: 拔插充电器会在 event0 上注入伪 KEY_POWER, 变化后 CHG_GUARD_SEC 秒内
#       收到的电源键事件一律忽略, 避免被误判成长按关机.
pp_state() {
    # 2026-12-23 性能: 2x$(cat) 子壳（每 1s 一次 = ~4 fork/s）-> 内建 read(0 fork)
    local _u="" _c=""
    IFS= read -r _u 2>/dev/null < /sys/class/power_supply/usb/online || :
    IFS= read -r _c 2>/dev/null < /sys/class/power_supply/sgm4154x-charger/online || :
    _PPS="$_u$_c"
    printf '%s%s' "$_u" "$_c"
}

chg_guard_hold() {          # return 0 = 命中门控, 应忽略本次按键
    [ "$CHG_GUARD_SEC" -gt 0 ] 2>/dev/null || return 1
    [ -f "$PPFILE" ] || return 1
    _last=""; IFS= read -r _last 2>/dev/null < "$PPFILE" || :
    case "$_last" in ''|*[!0-9]*) return 1 ;; esac
    _now=$(cs_now)
    _d=$((_now - _last))
    [ "$_d" -ge 0 ] 2>/dev/null || return 1
    # 窗口过期 -> 顺手清干净, 下次不必再读
    if [ "$_d" -ge $((CHG_GUARD_SEC * 100)) ]; then
        rm -f "$PPFILE" "$PPGUARDHITS" 2>/dev/null
        return 1
    fi
    _h=0; _plast=0
    if [ -f "$PPGUARDHITS" ]; then
        read _h _plast < "$PPGUARDHITS" 2>/dev/null
        case "$_h" in ''|*[!0-9]*) _h=0 ;; esac
        case "$_plast" in ''|*[!0-9]*) _plast=0 ;; esac
    fi
    # v1.11: 已吞够上限(伪键序列已出完) -> 提前解除, 别再误伤真实按键
    if [ "$_h" -ge "$CHG_GUARD_MAXHITS" ]; then
        rm -f "$PPFILE" "$PPGUARDHITS" 2>/dev/null
        return 1
    fi
    # ★ v1.12 节奏识别: 不再"窗口内一律吞", 而是只吞【确实是伪键】的那些,
    #   用户在拔电后立刻按也能生效(旧实现: 拔电后 1.5s 内的按键全被吞)。
    #   实测伪键形态: ① 拔电后 ~60ms 就来的第一次(人手不可能这么快);
    #                ② 之后以 ~830ms 的【等间隔】连来(人手按不出这么准的节奏)。
    #   —— 两者都不满足 => 判为真实按键, 放行并立即解除门控。
    if [ "$_h" -eq 0 ] && [ "$_d" -lt "$PP_GHOST_FIRST_CS" ]; then
        return 0    # 首伪键
    fi
    if [ "$_plast" -gt 0 ]; then
        _dt=$((_now - _plast))
        if [ "$_dt" -ge "$PP_GHOST_GAP_MIN" ] && [ "$_dt" -le "$PP_GHOST_GAP_MAX" ]; then
            return 0    # 伪键节奏
        fi
    fi
    rm -f "$PPFILE" "$PPGUARDHITS" 2>/dev/null
    return 1
}

powerpath_loop() {
    local _me=$1 _cur _prev _z _w=0 _ff=/tmp/.pwrkeyd_pp.fifo
    pp_state >/dev/null 2>&1; _prev=$_PPS
    # v1.11: 启动时不再无条件写 PPFILE —— 那会让开机瞬间平白多一段门控期,
    #        而开机宽限(GRACE_SEC)已经覆盖了那段时间。
    rm -f "$PPGUARDHITS" 2>/dev/null
    # 2026-12-23 性能: sleep 1 外部进程(1 fork/s) -> FIFO + 内建 read -t 1(0 fork, 0 CPU)
    rm -f "$_ff" 2>/dev/null
    if mkfifo "$_ff" 2>/dev/null && exec 9<>"$_ff" 2>/dev/null; then
        _w=1
        trap 'rm -f /tmp/.pwrkeyd_pp.fifo 2>/dev/null' EXIT
        trap 'rm -f /tmp/.pwrkeyd_pp.fifo 2>/dev/null; exit 0' TERM INT
    fi
    while [ -d "/proc/$_me" ]; do
        if [ "$_w" = "1" ]; then
            read -t 1 _z <&9 2>/dev/null || :
        else
            sleep 1 2>/dev/null || sleep 2
        fi
        [ -d "/proc/$_me" ] || break
        pp_state >/dev/null 2>&1; _cur=$_PPS
        if [ "$_cur" != "$_prev" ]; then
            _prev="$_cur"
            rm -f "$PPGUARDHITS" 2>/dev/null
            # v1.11: 只有【拔电】(变成全 0) 才会注入伪电源键 —— 实测插电方向一个都没有。
            #        旧代码插电也设门控, 于是"一插上充电器按键就十几秒没反应"。
            if [ "$_cur" = "00" ]; then
                printf '%s' "$(cs_now)" > "$PPFILE"
                log "拔电(usb/chger=$_cur) -> 最多 ${CHG_GUARD_SEC}s / ${CHG_GUARD_MAXHITS} 次内忽略伪电源键"
            else
                rm -f "$PPFILE" 2>/dev/null
                log "电源路径变化: usb/chger=$_cur (插电方向无伪键, 不设门控)"
            fi
        fi
    done
    if [ "$_w" = "1" ]; then exec 9<&- 2>/dev/null; rm -f "$_ff" 2>/dev/null; fi
}

# ============================== 主循环 ======================================
run_loop() {
    # 单例: 已存在持有锁的 run(非自身)就退出, 绝不读 event0 —— 杜绝
    # "两个 run 同读 -> 一次短按被 toggle 两次抵消(按键失效)".
    if _dp=$(_daemon_pid); [ -n "$_dp" ]; then
        _dpp=$(awk '{print $4}' /proc/$_dp/stat 2>/dev/null)
        _dcmd=$( { tr '\0' ' ' < /proc/$_dp/cmdline; } 2>/dev/null )
        log "singleton(run_loop): 另一 run($_dp, ppid=$_dpp cmd=$_dcmd) 已活跃, 退出"
        exit 0
    fi
    # 原子锁: 全机只允许一个 run 读 event0. 抢不到就退出.
    pwrkey_take_lock || { echo "another pwrkeyd run active, exit"; exit 0; }
    trap 'rm -rf "$RUNLOCK" 2>/dev/null' EXIT TERM INT
    echo $$ > "$PIDFILE"
    rm -f "$HOLDFLAG" "$RESETFLAG" 2>/dev/null  # 只在主循环启动时清标志, 绝不能在计时器里清!
    log "START v$VERSION evdev=$EVDEV pwr_off=${PWR_OFF_SEC}s hold_fire=$HOLD_FIRE grace=${GRACE_SEC}s chg_guard=${CHG_GUARD_SEC}s keep_awake=$KEEP_AWAKE led_toggle_short=$LED_TOGGLE_ON_SHORT dry=$DRY_RUN fallback=${FALLBACK_SEC}s dbg=$DEBUG_EV hb=${HB_SEC}s reset=${RESET_ENABLE}/${RESET_HOLD_SEC}s"

    if [ "$HB_SEC" -gt 0 ] 2>/dev/null; then
        setsid sh "$SELF" _hb $$ >>"$LOG" 2>&1 </dev/null &
    fi
    if [ "$CHG_GUARD_SEC" -gt 0 ] 2>/dev/null; then
        setsid sh "$SELF" _pp $$ >>"$LOG" 2>&1 </dev/null &
    fi

    # 常驻 wake_lock: 阻止拔电后内核挂起(见 KEEP_AWAKE 默认值处说明).
    # 名字复用 $APP(pwrkeyd), 与按住期间的临时锁同名, 但这里一直不释放.
    if [ "$KEEP_AWAKE" = "1" ]; then
        echo "$APP" > /sys/power/wake_lock 2>/dev/null
        log "KEEP_AWAKE 已常驻持有 wake_lock($APP) -> 阻止拔电后内核挂起"
    fi

    local _ev _type _code _val _now _t0 _down _held _start _n _rt0 _rdown _was_held
    _t0=0; _down=0; _held=0; _rt0=0; _rdown=0; _was_held=0
    _start=$(cs_now)

    # 常开 event0 的 fd: dd 每次仍只读 1 条记录, 但 fd 不关 =>
    # 两条记录之间到达的事件留在内核 evdev 队列里, 不再因 close 而丢失 UP
    # (原来 dd 每次开/关 fd, 间隔里到达的 UP 会永久丢失 => 短按被误判长按).
    exec 3<"$EVDEV" 2>/dev/null || log "WARN 无法打开 $EVDEV"

    while :; do
        _ev=$(dd bs=24 count=1 <&3 2>/dev/null | hexdump -v -e '24/1 "%02x " "\n"')

        if [ -z "$_ev" ]; then
            log "WARN evdev 读空($EVDEV 可能消失), 300ms 后重试"
            sleep 0.3
            continue
        fi

        set -- $_ev
        _n=$#
        if [ "$_n" -ne 24 ]; then
            log "WARN 事件记录字段数异常(n=$_n), 丢弃"
            continue
        fi

        _type=$((0x${18}${17}))      # 注意: 必须 ${18} ${17}, 不能 $18 $17
        _code=$((0x${20}${19}))
        _val=$((0x${21}))

        [ "$DEBUG_EV" = "1" ] && log "EV type=$_type code=$_code value=$_val"

        [ "$_type" = "1" ] || continue          # 只关心 EV_KEY

        # ---- 物理复位键 (Reset_Key, code 115): 长按 -> 恢复出厂设置 ----
        if [ "$_code" = "$KEY_RESET" ]; then
            [ "$RESET_ENABLE" = "1" ] || continue
            _now=$(cs_now)
            if [ "$_val" = "1" ]; then
                # 开机宽限期内不响应: 防开机瞬间 GPIO 抖动被当成"按住不放",
                # 3s 后就把配置清了 —— 这个后果不可逆, 宁可多一层保护.
                if [ $((_now - _start)) -lt $((GRACE_SEC * 100)) ]; then
                    log "KEY_RESET DOWN (开机宽限期内, 忽略)"
                    continue
                fi
                _rt0=$_now; _rdown=1
                log "KEY_RESET DOWN"
                # ★ v1.8: 同样写 token, 见 holdfire 处说明.
                #   复位键这里不修的话, 连按几次会误触发恢复出厂 —— 后果不可逆.
                printf '%s' "$_rt0" > "$RESETFLAG"
                setsid sh "$SELF" resetfire "$_rt0" >>"$LOG" 2>&1 </dev/null &
            elif [ "$_val" = "0" ]; then
                if [ "$_rdown" != "1" ]; then
                    log "KEY_RESET UP (未见 DOWN, 忽略)"
                    continue
                fi
                _rdown=0
                _was_held=0
                [ -f "$RESETFLAG" ] && _was_held=1
                rm -f "$RESETFLAG" 2>/dev/null
                if [ "$_was_held" = "1" ]; then
                    log "KEY_RESET UP   held=$((_now - _rt0))cs (未满 ${RESET_HOLD_SEC}s, 已取消)"
                else
                    log "KEY_RESET UP   held=$((_now - _rt0))cs (已触发, 重启在途)"
                fi
            fi
            continue
        fi

        [ "$_code" = "$KEY_POWER" ] || continue # 其余只关心 KEY_POWER

        _now=$(cs_now)

        if [ "$_val" = "1" ]; then
            if chg_guard_hold; then
                # 刚拔电: 判为充电器拔出产生的伪按键, 完全当作没发生
                _down=0
                _h=""; IFS= read -r _h 2>/dev/null < "$PPGUARDHITS" || :
                _h=${_h%% *}
                case "$_h" in ''|*[!0-9]*) _h=0 ;; esac
                printf '%s %s\n' "$((_h + 1))" "$_now" > "$PPGUARDHITS" 2>/dev/null
                log "IGNORE 拔电伪电源键(第 $((_h + 1))/${CHG_GUARD_MAXHITS} 次, 节奏识别命中)"
                continue
            fi
            _t0=$_now; _down=1
            log "KEY_POWER DOWN"
            wake_lock_on
            if [ "$HOLD_FIRE" = "1" ]; then
                # 按住到点即关机: 拉一个 detached 计时器.
                # ★ 标志里写【本次按压的起始时刻】当 token (v1.8):
                #   旧写法只 : > 空文件, 于是"上一次按压"拉起的计时器醒来时,
                #   会把"这一次按压"新建的标志误认成自己那次还没松手 -> 连续短按被误关机.
                printf '%s' "$_t0" > "$HOLDFLAG"
                setsid sh "$SELF" holdfire "$_t0" >>"$LOG" 2>&1 </dev/null &
            fi

        elif [ "$_val" = "0" ]; then
            if [ "$_down" != "1" ]; then
                log "KEY_POWER UP (未见 DOWN, 忽略)"
                continue
            fi
            _down=0
            wake_lock_off
            rm -f "$HOLDFLAG" 2>/dev/null
            _held=$((_now - _t0))
            log "KEY_POWER UP   held=${_held}cs"

            # 开机宽限期内一律不动作: 无论短按长按, 都是开机瞬间的抖动
            if [ $((_now - _start)) -lt $((GRACE_SEC * 100)) ]; then
                log "SKIP 开机宽限期内(前 ${GRACE_SEC}s), 不动作"
                continue
            fi

            if [ "$_held" -lt "$((PWR_OFF_SEC * 100))" ]; then
                # ---- 短按分支: v1.6 切换指示灯 ----
                if [ "$LED_TOGGLE_ON_SHORT" = "1" ]; then
                    led_toggle
                else
                    log "IGNORE 短按 (< $((PWR_OFF_SEC * 100))cs), LED_TOGGLE_ON_SHORT=0"
                fi
            elif [ "$HOLD_FIRE" = "1" ]; then
                # 长按 + HOLD_FIRE=1: 计时器已在 ${PWR_OFF_SEC}s 时派发关机, 这里什么都不做.
                # 注意: held >= PWR_OFF_SEC*100cs 但没关机的极端情况(计时器被杀),
                # 由下面的 FALLBACK_SEC/hardware reset 兜底, 不要在这里再补发一次关机
                # (会与已派发的 /sbin/poweroff 重入, 风险是 sysrq 'o' 重复).
                log "HOLD_FIRE 长按 UP (held=${_held}cs), 计时器已在 ${PWR_OFF_SEC}s 处置"
            else
                # 长按 + HOLD_FIRE=0: 松手才关机 (保留旧行为)
                power_led_notice
                fire_poweroff
            fi
        fi
    done
}

# HOLD_FIRE=1 用的计时器: 睡 PWR_OFF_SEC 秒, 醒来若 .held 仍【属于我这一次按压】=> 关机.
# ★ v1.8: 必须比对 token. 不比对的话, 更早那次按压拉起的计时器会把"本次按压"新建的标志
#   当成自己那次的, 连续短按 3~4 次就误判长按 -> 关机(用户实测, 见文件头 v1.8 说明).
holdfire_timer() {
    local _tok=$1
    sleep "$PWR_OFF_SEC"
    [ -f "$HOLDFLAG" ] || return 0
    if [ "$(cat "$HOLDFLAG" 2>/dev/null)" != "$_tok" ]; then
        log "HOLD_FIRE 计时器(token=${_tok})已作废: 当前按住的是另一次按压"
        return 0
    fi
    log "HOLD_FIRE 按住已达 ${PWR_OFF_SEC}s 未松手 -> 关机"
    rm -f "$HOLDFLAG" 2>/dev/null
    power_led_notice
    fire_poweroff
}

# ============================== 启停 ========================================
# 注意: ps 里会看到两条 "pwrkeyd.sh run" —— 不是重复守护!
#   其中一条是 run_loop 里 $(dd ... | hexdump ...) 的【命令替换子 shell】,
#   子进程继承父进程 argv, 所以长得一模一样; 它阻塞在 dd 上读 event0, 会长期存在.
#   判别方法: 真正的守护持有 $PIDFILE, 且其子进程里有 _hb / _pp; 子 shell 没有.
#   ⚠ 绝对不要按 cmdline 通配去 kill "pwrkeyd.sh run" —— 会把 event0 的读管道打断.
do_start() {
    rotate_log
    if is_running; then
        echo "$APP already running (pid $(cat "$PIDFILE"))"
        return 0
    fi
    rm -f "$PIDFILE"
    setsid sh "$SELF" run >>"$LOG" 2>&1 </dev/null &
    local _i=0
    while [ "$_i" -lt 40 ]; do
        [ -f "$PIDFILE" ] && break
        sleep 0.1; _i=$((_i + 1))
    done
    if is_running; then
        echo "$APP started (pid $(cat "$PIDFILE"))"
        return 0
    fi
    echo "$APP FAILED to start; log tail:"
    tail -n 20 "$LOG" 2>/dev/null
    return 1
}

do_stop() {
    if ! is_running; then
        rm -f "$PIDFILE"
        rm -rf "$RUNLOCK" 2>/dev/null   # 清原子锁残留, 否则下次 start 抢不到锁起不来
        # 守护没跑也可能残留临时锁(异常退出), 一并清掉.
        # ★ 注意: KEEP_AWAKE 的常驻锁(名字=$APP)故意不在这里释放 ——
        #   它的作用是"整个 uptime 期间不让内核挂起", 重启守护/升级代码都不该丢它;
        #   设备真正关机时内核 wake_lock 框架会自己清理.
        [ "$WAKE_LOCK" = "1" ] && echo "$APP" > /sys/power/wake_unlock 2>/dev/null
        echo "$APP not running"
        return 0
    fi
    local _p _i=0
    _p=$(cat "$PIDFILE")
    # 负号 = 杀整个进程组 (daemon 是被 setsid 拉起的组长, 组内还有阻塞中的 dd/hexdump)
    kill -TERM "-$_p" 2>/dev/null || kill -TERM "$_p" 2>/dev/null
    while [ -d "/proc/$_p" ] && [ "$_i" -lt 30 ]; do
        sleep 0.1; _i=$((_i + 1))
    done
    if [ -d "/proc/$_p" ]; then
        kill -KILL "-$_p" 2>/dev/null || kill -KILL "$_p" 2>/dev/null
        sleep 0.2
    fi
    rm -f "$PIDFILE"
    rm -rf "$RUNLOCK" 2>/dev/null      # 清原子锁, 否则下次 start 抢不到锁起不来
    # 只释放"按住期间的临时锁", KEEP_AWAKE 常驻锁留给内核管理 (见上)
    [ "$WAKE_LOCK" = "1" ] && echo "$APP" > /sys/power/wake_unlock 2>/dev/null
    echo "$APP stopped (pid $_p), keep-awake lock retained for uptime"
    return 0
}

# ============================== 自检 ========================================
selftest() {
    echo "== $APP v$VERSION selftest =="
    local rc=0 _ev _t _c _v _cs _n

    # T1 事件设备
    if [ -c "$EVDEV" ]; then
        echo "  PASS T1  $EVDEV 是字符设备"
    else
        echo "  FAIL T1  $EVDEV 不存在/不是字符设备"; rc=1
    fi

    # T2 24 字节记录解析 (踩坑回归: 必须 ${18} 不是 $18)
    _ev=$(printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\001\000\164\000\001\000\000\000' \
          | hexdump -v -e '24/1 "%02x " "\n"')
    set -- $_ev
    _n=$#
    _t=$((0x${18}${17})); _c=$((0x${20}${19})); _v=$((0x${21}))
    if [ "$_n" = "24" ] && [ "$_t" = "1" ] && [ "$_c" = "116" ] && [ "$_v" = "1" ]; then
        echo "  PASS T2  记录解析 n=$_n type=$_t code=$_c value=$_v"
    else
        echo "  FAIL T2  记录解析 n=$_n type=$_t code=$_c value=$_v (期望 n=24 type=1 code=116 value=1)"; rc=1
    fi

    # T3 时间源
    _cs=$(cs_now)
    case "$_cs" in ''|*[!0-9]*) echo "  FAIL T3  /proc/uptime 取值异常 [$_cs]"; rc=1 ;;
                 *) echo "  PASS T3  时间源 /proc/uptime -> ${_cs}cs" ;;
    esac

    # T4 关机命令
    if [ -x "$POWEROFF_CMD" ]; then
        echo "  PASS T4  $POWEROFF_CMD 可执行"
    else
        echo "  FAIL T4  $POWEROFF_CMD 不存在/不可执行"; rc=1
    fi

    # T5 运行目录可写
    if ( : > "$RUNDIR/.st" ) 2>/dev/null; then
        rm -f "$RUNDIR/.st"; echo "  PASS T5  $RUNDIR 可写"
    else
        echo "  FAIL T5  $RUNDIR 不可写"; rc=1
    fi

    # T6 阈值必须小于 8 秒, 否则会被 SC2730 硬件复位抢走
    if [ "$PWR_OFF_SEC" -ge 1 ] 2>/dev/null && [ "$PWR_OFF_SEC" -le 7 ] 2>/dev/null; then
        echo "  PASS T6  PWR_OFF_SEC=$PWR_OFF_SEC (< 8, 躲得开 PMIC)"
    else
        echo "  FAIL T6  PWR_OFF_SEC=$PWR_OFF_SEC 必须是 1..7 (PMIC 8 秒硬复位)"; rc=1
    fi

    # T7 hexdump 支持 -e
    if hexdump -v -e '1/1 "%02x "' /dev/null >/dev/null 2>&1; then
        echo "  PASS T7  hexdump -e 可用"
    else
        echo "  FAIL T7  hexdump 不支持 -e (解析无法工作)"; rc=1
    fi

    # T8 触发模式合法性
    case "$HOLD_FIRE" in
        0) echo "  PASS T8  HOLD_FIRE=0 (到点后松手才关机)" ;;
        1) echo "  PASS T8  HOLD_FIRE=1 (按住到 ${PWR_OFF_SEC}s 立刻关机; 长按不松也能关)" ;;
        *) echo "  FAIL T8  HOLD_FIRE=$HOLD_FIRE 只能是 0 或 1"; rc=1 ;;
    esac

    # T9 HOLD_FIRE=1 时派发延迟必须为 0
    if [ "$HOLD_FIRE" = "1" ]; then
        if [ "$POWEROFF_DELAY" = "0" ]; then
            echo "  PASS T9  HOLD_FIRE=1 且 POWEROFF_DELAY=0 (8 秒窗口够用)"
        else
            echo "  FAIL T9  HOLD_FIRE=1 但 POWEROFF_DELAY=$POWEROFF_DELAY, 应设 0"; rc=1
        fi
    else
        echo "  PASS T9  HOLD_FIRE=0 (POWEROFF_DELAY 不敏感)"
    fi

    # T10 event0 读者数 (守护没跑时应恰好是我们自己这条 shell 之外为 0)
    _n=$(count_evdev_readers)
    echo "  INFO T10 当前读到 event0 的进程数 = $_n (守护运行时含它自己的 dd, 通常 +powerd/keyevent-deamon)"

    # T11 日志可写 + sync 可靠
    if echo "selftest $(date '+%F %T')" >> "$LOG" 2>/dev/null; then
        echo "  PASS T11 $LOG 可写"
    else
        echo "  FAIL T11 $LOG 不可写"; rc=1
    fi

    echo "== 结论: $([ "$rc" = "0" ] && echo '全部通过' || echo '存在失败项') =="
    return $rc
}

usage() {
    cat <<EOF
$APP v$VERSION -- SZ50 电源键长按接管

  按住触发(HOLD_FIRE=1): 按住 >= ${PWR_OFF_SEC}s, 全灯灭 -> 4G/5G红灯同步闪3次 -> 关机  <- 当前
  松手触发(HOLD_FIRE=0): 按住 >= ${PWR_OFF_SEC}s 后松手, 同上
  长按重启            : 已删除 —— 关机最迟 ${PWR_OFF_SEC}s+1.9s+${FALLBACK_SEC}s 断电,
                      永远抢在 SC2730 的 8s 硬件复位之前, 长按只会关机

  物理复位键(Reset_Key): 按住 >= ${RESET_HOLD_SEC}s 未松手 -> 全灯快闪 ${RESET_LED_BLINKS} 次 -> 恢复出厂设置并重启
                      未满 ${RESET_HOLD_SEC}s 就松手 = 取消   (RESET_ENABLE=$RESET_ENABLE)

用法: $0 {start|stop|restart|status|run|dry|selftest|resetdry|version}
  start     后台启动 (开机自启走 /etc/init.d/pwrkeyd)
  stop      停止
  restart   重启
  status    查看状态 + 事件0读数 + 最近日志
  run       前台运行(调试)
  dry       前台运行, 但只记录不真关机
  selftest  自检
  resetdry  演练恢复出厂: 只闪灯 + 记日志, 不改任何文件、不重启
EOF
}

# ============================================================================
case "$1" in
    start)    do_start ;;
    stop)     do_stop ;;
    restart)  do_stop; do_start ;;
    status)
        if is_running; then
            echo "$APP RUNNING  pid=$(cat "$PIDFILE")  v$VERSION"
            echo "config: PWR_OFF_SEC=$PWR_OFF_SEC HOLD_FIRE=$HOLD_FIRE DRY_RUN=$DRY_RUN DELAY=$POWEROFF_DELAY FALLBACK=$FALLBACK_SEC DBG=$DEBUG_EV HB=$HB_SEC RESET=$RESET_ENABLE/${RESET_HOLD_SEC}s"
            echo "event0 readers: $(count_evdev_readers)"
            echo "--- log tail ---"
            tail -n 8 "$LOG" 2>/dev/null
        else
            echo "$APP STOPPED"
        fi
        ;;
    run)
        # 单例守卫: 已有别的 run 持有锁就退出(防双读抵消短按)
        if _dp=$(_daemon_pid); [ -n "$_dp" ]; then
            echo "singleton: 另一活跃 run 已存在 pid=$_dp, 退出"
            exit 0
        fi
        DRY_RUN=${DRY_RUN} run_loop ;;
    dry)
        # 必须 export: HOLD_FIRE 的 holdfire 计时器是 setsid 子进程, 不导出的话
        # 子进程里 DRY_RUN 为空 -> 测试会变成真关机 (2026-09-22 实测踩中).
        export DRY_RUN=1
        VERBOSE=1
        run_loop
        ;;
    holdfire)  holdfire_timer "$2" ;;
    resetfire) resetfire_timer "$2" ;;
    resetdry)  DRY_RUN=1; fire_factory_reset ;;
    _hb)       heartbeat_loop "$2" ;;
    _pp)      powerpath_loop "$2" ;;
    selftest) selftest ;;
    version)  echo "$APP v$VERSION" ;;
    *)        usage; exit 1 ;;
esac
