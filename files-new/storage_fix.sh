#!/bin/sh
# ============================================================================
# storage_fix.sh — 存储优化固化脚本（幂等，可重复执行）
#
# 背景（2026-12-19 实测）：
#   原厂 atrouter 在**无 PC 连接**时每秒刷 4 条 user.err：
#     "Failed to write data multiple times to PC!"
#     "no data write: -1, 11, Resource temporarily unavailable"
#   实测：新机 yocto.log 31802 行中 30964 行（97.4%）是它；老机 19165 行 100%。
#   1.5 小时写满 4MB，两份日志（yocto + cirt）各自轮转，合计 17~20MB。
#   我方 AT 通道 = atcmd -> atgate -> ofono DBus，**完全不依赖 atrouter**。
#
# 本脚本做四件事（都幂等）：
#   1. 注释 inittab 里的 atrouter respawn
#   2. 禁用 rc{2,3,4,5}.d/S90atrouter-init（注意：atrouter-init 的逻辑是
#      "inittab 里有就交给 init，否则自己启动" —— 所以两边都得禁，否则
#      只改 inittab 反而会让 ruinit 脚本自己把它拉起来！）
#   3. 收紧 syslog 轮转：ROTATESIZE=1024KB, ROTATEGENS=0
#   4. kill -HUP 1 让 init 重读 inittab（否则 respawn 规则还在内存里）
#
# 刷机后由 post.sh / 守护自动调用一次即可。
# ============================================================================
set -u
CHANGED=0

log() { echo "[storage_fix] $*"; }

# ---------- 1) inittab ----------
INITTAB=/etc/inittab
if [ -f "$INITTAB" ]; then
    if grep -qE '^[^#]*respawn:/usr/bin/atrouter' "$INITTAB" 2>/dev/null; then
        mount | grep -q ' / .*rw' || mount -o remount,rw / 2>/dev/null
        cp "$INITTAB" "$INITTAB.bak.storagefix" 2>/dev/null
        # 用纯 ASCII 注释（inittab 不能含中文，init 解析会出问题）
        sed -i 's|^\([^#].*respawn:/usr/bin/atrouter.*\)$|# \1   # SZ50: disabled - log flood when no PC connected. AT path = atcmd->atgate->ofono DBus.|' "$INITTAB" 2>/dev/null
        grep -qE '^[^#]*respawn:/usr/bin/atrouter' "$INITTAB" 2>/dev/null || { log "inittab: atrouter respawn 已注释"; CHANGED=1; }
    fi
fi

# ---------- 2) rc?.d 启动链接 ----------
for d in /etc/rc2.d /etc/rc3.d /etc/rc4.d /etc/rc5.d /etc/rcS.d; do
    [ -d "$d" ] || continue
    f="$d/S90atrouter-init"
    if [ -e "$f" ] && [ ! -e "$d/.disabled-S90atrouter-init" ]; then
        mv "$f" "$d/.disabled-S90atrouter-init" 2>/dev/null \
            && { log "$d/S90atrouter-init 已禁用"; CHANGED=1; }
    fi
done

# ---------- 3) 轮转参数 ----------
SLC=/etc/syslog-startup.conf
if [ -f "$SLC" ]; then
    _cur1=$(sed -n 's/^ *ROTATESIZE= *\([0-9]*\).*/\1/p' "$SLC" 2>/dev/null | head -n 1)
    _cur2=$(sed -n 's/^ *ROTATEGENS= *\([0-9]*\).*/\1/p' "$SLC" 2>/dev/null | head -n 1)
    if [ "${_cur1:-0}" != "1024" ] || [ "${_cur2:-0}" != "0" ]; then
        cp "$SLC" "$SLC.bak.storagefix" 2>/dev/null
        # ★ 注意 sed 替换串里的 & 与 \1 不能乱写（实测写成 '\11024' 会变八进制转义）
        sed -i 's/^ *ROTATESIZE= *[0-9][0-9]*/    ROTATESIZE=1024/' "$SLC" 2>/dev/null
        sed -i 's/^ *ROTATEGENS= *[0-9][0-9]*/    ROTATEGENS=0/' "$SLC" 2>/dev/null
        log "轮转参数已收紧: ROTATESIZE=1024KB ROTATEGENS=0"
        CHANGED=1
    fi
fi

# ---------- 4) 停当前 atrouter + 让 init 重读 ----------
if pidof atrouter >/dev/null 2>&1; then
    for p in $(pidof atrouter 2>/dev/null); do kill -9 "$p" 2>/dev/null; done
    log "已杀掉运行中的 atrouter"
    CHANGED=1
fi
# ★ 必须 HUP init，否则它内存里的 respawn 规则还会把它拉起来
kill -HUP 1 2>/dev/null
sleep 2

# ---------- 5) 重启 syslogd 让新轮转生效 ----------
if [ -x /etc/init.d/syslog ]; then
    /etc/init.d/syslog restart >/dev/null 2>&1
    /etc/init.d/syslog start >/dev/null 2>&1
    sleep 2
fi

# ---------- 6) 截断已经膨胀的日志 ----------
for f in /mnt/data/yocto.log /mnt/data/cirt.log; do
    [ -f "$f" ] || continue
    _sz=$(wc -c < "$f" 2>/dev/null); _sz=${_sz:-0}
    if [ "$_sz" -gt 262144 ]; then
        tail -n 200 "$f" > /tmp/_sf.tmp 2>/dev/null && mv /tmp/_sf.tmp "$f" 2>/dev/null
        log "已截断 $f (${_sz}B -> 保留末200行)"
        CHANGED=1
    fi
done
rm -f /mnt/data/yocto.log.0 /mnt/data/yocto.log.1 /mnt/data/yocto.log.2 2>/dev/null
rm -f /mnt/data/cirt.log.0 /mnt/data/cirt.log.1 2>/dev/null

# ---------- 结果 ----------
if [ "$CHANGED" = 1 ]; then
    log "完成。当前 syslogd: $(pidof syslogd 2>/dev/null || echo 未运行)"
    df -h /mnt/data 2>/dev/null | tail -n 1 | sed 's/^/  /'
else
    log "无需改动（已是优化状态）"
fi
exit 0