#!/bin/sh
# iw 5.16 (OpenWrt musl 版) 在 glibc 设备上的加载包装。
# musl 二进制找 libc.so，glibc 是 libc.so.6 —— 自建符号链接绕过（幂等）。
[ -e /mnt/data/iwtool/lib/libc.so ] || ln -sf /lib/libc.so.6 /mnt/data/iwtool/lib/libc.so 2>/dev/null
LD_LIBRARY_PATH=/mnt/data/iwtool/lib exec /lib/ld-linux-aarch64.so.1 /mnt/data/iwtool/iw "$@"
