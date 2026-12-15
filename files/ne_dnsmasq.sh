#!/bin/sh
# dnsmasq 2.76 (Debian stretch aarch64, glibc 2.24) 加载包装。
# 原生 glibc 二进制，直接运行；LD_LIBRARY_PATH 指向随包分发的 3 个依赖库
# (libidn/libnetfilter_conntrack/libnfnetlink)，设备系统没有它们。
# 2026-12-15 实测：OpenWrt musl 版因 fstat 符号不兼容 glibc，改用 Debian glibc 版。
D=/mnt/data/netenhance
export LD_LIBRARY_PATH="$D/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$D/bin/dnsmasq" "$@"
