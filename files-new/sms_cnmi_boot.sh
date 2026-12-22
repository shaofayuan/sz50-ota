#!/bin/sh
# sms_cnmi_boot.sh - 开机把入站短信设为【落盘】模式 CNMI=3,1,0,1,0 (mt=1)，两个 ril 会话都设。
# 背景：重启后 modem 会把 CNMI 复位成 3,2,1,1,1(mt=2) —— mt=2 表示新短信"直转 +CMT、不存件"，
#   而本机 oFono 没有 org.ofono.Sms 接口抓不到 +CMT → 未落盘的短信会丢。
#   实测 CNMI 是**按 SIM 会话**区分的（设空闲通道 lte6 只改了 /ril_1，/ril_0 不变），
#   故必须对 /ril_0、/ril_1 各设一次（走已验证可用的 /sbin/atcmd → SendAtcmd）。
# 由 /etc/init.d/fyapp start 以 setsid 后台拉起：先等 oFono/rild 就绪（本脚本在 rc5.d，
#   早于 inittab 的 ofonod），再设两槽并回读校验，稳定后即退出（最多 ~20s）。
# 幂等、best-effort；即使失败，打开短信页时 dev.cgi 的 _sms_ensure_cnmi 还会再设一次。
i=0
while [ "$i" -lt 30 ]; do
    r=$(ATCMD_NODE=/ril_1 /sbin/atcmd "AT+CNMI?" 2>/dev/null)
    case "$r" in *"+CNMI"*) break ;; esac
    i=$((i + 1)); sleep 2
done
j=0
while [ "$j" -lt 8 ]; do
    ATCMD_NODE=/ril_1 /sbin/atcmd "AT+CNMI=3,1,0,1,0" >/dev/null 2>&1
    ATCMD_NODE=/ril_0 /sbin/atcmd "AT+CNMI=3,1,0,1,0" >/dev/null 2>&1
    sleep 6
    a=$(ATCMD_NODE=/ril_1 /sbin/atcmd "AT+CNMI?" 2>/dev/null | tr -d '\r')
    b=$(ATCMD_NODE=/ril_0 /sbin/atcmd "AT+CNMI?" 2>/dev/null | tr -d '\r')
    case "$a" in *"3,1,0,1,0"*) ca=1 ;; *) ca=0 ;; esac
    case "$b" in *"3,1,0,1,0"*) cb=1 ;; *) cb=0 ;; esac
    [ "$ca" = 1 ] && [ "$cb" = 1 ] && exit 0
    j=$((j + 1))
done
exit 0
