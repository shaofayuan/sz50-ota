#!/bin/sh
# 广告名单后台更新脚本（由 netenhance.sh 的 ne_adlist_update_async 用 setsid 拉起）
# 独立文件避免 sh -c 退出杀后台子进程。
D=/mnt/data/netenhance
PROG=$D/adprogress.json
URL=https://anti-ad.net/anti-ad-for-dnsmasq.conf
TMP=$D/adblock.conf.new
LIST=$D/adblock.conf
TOTAL=2969406

prog() {
    printf '{"state":"%s","pct":%s,"bytes":%s,"total":%s,"msg":"%s"}' \
        "$1" "$2" "$3" "$4" "$5" > "$PROG" 2>/dev/null
}

prog running 0 0 "$TOTAL" "下载名单中"
rm -f "$TMP" 2>/dev/null
# GET 下载（anti-ad.net 不响应 HEAD，直接用预置 total；实测 GET 200 约2.9MB）
curl -sL -m 120 "$URL" -o "$TMP" 2>/dev/null
_rc=$?
if [ "$_rc" -ne 0 ] || [ ! -s "$TMP" ]; then
    rm -f "$TMP"
    prog fail 0 0 "$TOTAL" "下载失败，原名单已保留"
    exit 1
fi
_n=$(grep -c '^address=/' "$TMP" 2>/dev/null)
case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
if [ "$_n" -lt 1000 ]; then
    rm -f "$TMP"
    prog fail 0 0 "$TOTAL" "名单内容异常，原名单已保留"
    exit 1
fi
prog running 96 "$TOTAL" "$TOTAL" "校验转换并精简规则"
# anti-AD 原始 address=/domain/ → 加 0.0.0.0；
# ★ 内存优化(2026-12-15)：只保留域名<=15字符的主流广告域名(约3.6万条)，
#   丢弃长尾子域。实测10万条占21MB、3.6万条占8.7MB，省12MB。
sed -n 's|^address=/\([^/]*\)/$|address=/\1/0.0.0.0|p' "$TMP" > "$TMP.full" 2>/dev/null
sed -n 's|^address=/\([^/]*\)/0\.0\.0\.0$|\1|p' "$TMP.full" \
    | awk 'length($0)<=15 {print "address=/" $0 "/0.0.0.0"}' > "$TMP.slim" 2>/dev/null
[ -s "$TMP.slim" ] || { prog fail 0 0 "$TOTAL" "精简失败，原名单已保留"; rm -f "$TMP"; exit 1; }
{ echo "# anti-AD 轻度名单(<=15字符)"; cat "$TMP.slim"; } > "$LIST" 2>/dev/null
{ echo "# anti-AD 全量名单"; cat "$TMP.full"; } > "$D/adblock-full.conf" 2>/dev/null
rm -f "$TMP" "$TMP.full" "$TMP.slim"
# 当前档位决定规则数显示
_LV=$(sed -n 's/^adblock_level=//p' /home/root/fyapp/fyapp.conf 2>/dev/null | tail -n1 | tr -d '\r')
[ "$_LV" = "full" ] && [ -f "$D/adblock-full.conf" ] && LIST_NOW=$D/adblock-full.conf || LIST_NOW=$LIST
_n=$(grep -c '^address=/' "$LIST_NOW" 2>/dev/null)
echo "$_n" > "$D/adblock.rules"
# 正在adblock模式则重载dnsmasq
_mode=$(sed -n 's/^dns_mode=//p' /home/root/fyapp/fyapp.conf 2>/dev/null | tail -n1 | tr -d '\r')
if [ "$_mode" = "adblock" ] && [ -f "$D/bin/dnsmasq.sh" ]; then
    kill "$(cat "$D/dnsmasq.pid" 2>/dev/null)" 2>/dev/null
    rm -f "$D/dnsmasq.pid"
    LD_LIBRARY_PATH="$D/lib" "$D/bin/dnsmasq" --conf-file="$D/dnsmasq.conf" >/dev/null 2>&1
fi
prog success 100 "$TOTAL" "$TOTAL" "已更新 $_n 条规则"
