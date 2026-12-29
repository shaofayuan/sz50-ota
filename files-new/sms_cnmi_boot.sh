#!/bin/sh
# sms_cnmi_boot.sh - 开机把入站短信设为【落盘】模式 CNMI=3,1,0,1,0 (mt=1)，两槽都设。
# 背景：重启后 modem 会把 CNMI 复位成 3,2,1,1,1(mt=2) —— mt=2 表示新短信"直转 +CMT、不存件"，
#   而本机 oFono 没有 org.ofono.Sms 接口抓不到 +CMT → 未落盘的短信会丢。
# ★★ 2026-12-24 根治短信触发的 AT 雪崩：
#   CNMI 设在【哪条 AT 通道】，+CMTI 入站 URC 就吐在【哪条通道】。原版用 /sbin/atcmd
#   （SendAtcmd，ofono/rild 全局单槽）设 CNMI → 收短信时 +CMTI URC 落在全局单槽上，
#   与面板/采集/守护的 AT 争抢 → ofono SendAtcmd 永久 InProgress → atgate 队列堆积 →
#   dev.cgi 挂死 → httpd 子进程堆积 → web 崩。
#   改走【直连空闲串口 /dev/stty_lte6..30】（sms_read.sh cnmi），把 URC 隔离到空闲通道，
#   与 CMGL/CMGD 读取路径完全一致，彻底旁路 SendAtcmd。
#   CNMI 按 SIM 会话区分，故对两槽各调一次 sms_read.sh cnmi（各自选绑定该槽 IMSI 的通道）。
# 由 /etc/init.d/fyapp start 以 setsid 后台拉起；幂等、best-effort，
#   漏设时打开短信页 dev.cgi 的 _sms_ensure_cnmi 还会补设（同样走直连串口）。

# 等 ofono 就绪（纯 DBus 探测，不发 AT）；最多 60s
i=0
while [ "$i" -lt 30 ]; do
    dbus-send --system --print-reply --reply-timeout=3000 --dest=org.ofono \
        / org.ofono.Manager.GetDataCard >/dev/null 2>&1 && break
    i=$((i + 1)); sleep 2
done

# 对两槽各设一次 CNMI（直连空闲串口，URC 隔离到空闲通道）
j=0
while [ "$j" -lt 3 ]; do
    sh /webui/sms_read.sh cnmi 1 >/dev/null 2>&1
    sh /webui/sms_read.sh cnmi 2 >/dev/null 2>&1
    sleep 2
    j=$((j + 1))
done
exit 0
