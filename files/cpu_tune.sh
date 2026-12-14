#!/bin/sh
# CPU 调频保守优化（2026-12-14）
#
# 背景：本机展锐 UDX710 双核，interactive governor 默认 hispeed_freq=1352000（最高频），
# above_hispeed_delay=20000。实测该配置下 CPU 频繁在 256MHz↔1.35GHz 间跳变，
# 每次跳变产生 IPI（实测 IPI0 ~238次/秒）+ arch_timer 中断，机身持续温热。
# time_in_state 统计显示最高频累计驻留 1.8 小时（占 13.8%）。
#
# 优化（保守、实测无害）：
#   hispeed_freq        1352000 → 1014000  升频目标降一档，避免动辄冲顶
#   above_hispeed_delay 20000    → 50000    升频后多等 50ms 再评估，减少震荡
#
# 不改 target_loads（本机内核只接受单值，改了会全档位一起变，风险大）；
# 不改 io_is_busy（实测设 1 反而更热，已回退）；
# 不改 scaling_max_freq（限频不省电，只是延长工作时间，且高负载会卡）。
#
# 失败不影响启动：所有写入都吞掉错误。

D=/sys/devices/system/cpu/cpu0/cpufreq/interactive
[ -d "$D" ] || exit 0

# 每个 CPU 都可能独立，但对 cpu0 写 governor 参数通常全局生效（同 policy）
[ -w "$D/hispeed_freq" ] && echo 1014000 > "$D/hispeed_freq" 2>/dev/null
[ -w "$D/above_hispeed_delay" ] && echo 50000 > "$D/above_hispeed_delay" 2>/dev/null

exit 0
