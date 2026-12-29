#!/bin/sh
# sms_read.sh - 直连【空闲】AT 通道读/删短信
# 背景：rild 独占 /dev/stty_lte0..5（AT+数据+PPP），在它占用的通道上收发会被它抢走回包
#       （表现为读到残缺行、CMGL 只回半截）。本机 modem 还有 stty_lte6..30 一批空闲
#       AT 通道（无进程占用），实测全部能应答 AT。这些通道按各自绑定的 SIM(IMSI) 分派：
#       多数绑定活动数据卡（槽2），少数绑槽1。故按【槽 IMSI】动态挑一条匹配通道，
#       与 rild 完全隔离，读短信不再干扰网络。
# 用法:
#   sms_read.sh <slot 1|2>            读取该槽短信
#   sms_read.sh del <slot> <index>    删除该槽指定索引短信
# 读取输出(stdout): 每行 \037 分隔 index\037 box(IN|SENT)\037 state\037 peer\037 text\037 time\037 slot
# 删除输出(stdout): "ok" 或 "smsdel:<reason>"
# 读失败诊断走 stderr（dev.cgi 已 2>/dev/null，不会污染数据行）。
SLOT=${1:-2}
MODE=read
IDX=
case "$1" in
  del)  MODE=del;  SLOT=$2; IDX=$3 ;;
  cnmi) MODE=cnmi; SLOT=$2 ;;
esac
case "$SLOT" in
  1|2) ;;
  *) [ "$MODE" = del ] && echo "smsdel:badslot" || echo "smsread:badslot" >&2; exit 0 ;;
esac

CHANMAP=/tmp/.sms_chan.map
PY=/usr/bin/python
# ★ 2026-12-22：解码器路径自动适配两平台（老机 webroot=/webui，新机=/srv/www）。
#   原写死 /webui/sms_pdu.py → 新机该路径不存在 → 短信解不出来。
if [ -f /webui/sms_pdu.py ]; then
    PYSCRIPT=/webui/sms_pdu.py
elif [ -f /srv/www/sms_pdu.py ]; then
    PYSCRIPT=/srv/www/sms_pdu.py
else
    PYSCRIPT=/webui/sms_pdu.py
fi
case "$SLOT" in 2) _RIL=/ril_1 ;; 1) _RIL=/ril_0 ;; esac

# 该槽 IMSI：★ 2026-12-24 根治短信触发的 AT 雪崩 ——
#   原走 ATCMD_NODE=$_RIL /sbin/atcmd "AT+CIMI"（SendAtcmd 全局单槽），收短信/刷短信页时
#   与 rild CIAT 抢会话，导致 ofono SendAtcmd 永久 InProgress → atgate 队列堆积 →
#   dev.cgi 挂死 → httpd 子进程堆积 → web 崩。改走纯 DBus SimManager.SubscriberIdentity
#   （不占 AT 会话）；读不到则 IMSI 空，select_chan 回退按槽默认通道（不影响功能）。
IMSI=$(dbus-send --system --print-reply --reply-timeout=3000 --dest=org.ofono "$_RIL" \
       org.ofono.SimManager.GetProperties 2>/dev/null \
       | sed -n '/string "SubscriberIdentity"/{n;s/.*string "\([0-9]*\)".*/\1/p;}' \
       | sed -n '1p' | tr -dc '0-9')
case "$IMSI" in ''|*[!0-9]*) IMSI="" ;; esac

chan_cimi() {  # $1=通道号 -> 打印其绑定 IMSI（失败空）
  _dev="/dev/stty_lte$1"
  [ -c "$_dev" ] || { printf ''; return; }
  exec 4<> "$_dev" 2>/dev/null || { printf ''; return; }
  stty -F "$_dev" raw -echo 2>/dev/null
  printf 'AT+CIMI\r\n' >&4 2>/dev/null
  _r=""
  while IFS= read -r -t 2 _l <&4; do
    _l=$(printf '%s' "$_l" | tr -d '\r')
    [ -n "$_l" ] || continue
    case "$_l" in
      +CME*|*ERROR) break ;;
      OK) break ;;
      *) _r=$(printf '%s' "$_l" | tr -dc '0-9'); break ;;
    esac
  done
  exec 4<&-
  printf '%s' "$_r"
}

select_chan() {
  # 缓存优先（每次仍用 CIMI 复核，防换卡/重启后错位）
  if [ -n "$IMSI" ] && [ -f "$CHANMAP" ]; then
    _c=$(awk -F= -v i="$IMSI" '$1==i{print $2; exit}' "$CHANMAP" 2>/dev/null)
    if [ -n "$_c" ] && [ "$(chan_cimi "$_c")" = "$IMSI" ]; then echo "$_c"; return; fi
  fi
  for _n in 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    if [ -n "$IMSI" ]; then
      if [ "$(chan_cimi "$_n")" = "$IMSI" ]; then
        { awk -F= -v i="$IMSI" '$1!=i' "$CHANMAP" 2>/dev/null; printf '%s=%s\n' "$IMSI" "$_n"; } > "$CHANMAP.t.$$"
        mv "$CHANMAP.t.$$" "$CHANMAP" 2>/dev/null
        echo "$_n"; return
      fi
    else
      # 无 IMSI 兜底：按槽默认（槽2→6，槽1→12）
      case "$SLOT" in 2) echo 6 ;; 1) echo 12 ;; esac
      return
    fi
  done
  echo ""
}

CH=$(select_chan)
if [ -z "$CH" ]; then
  [ "$MODE" = del ] && echo "smsdel:nochan" || echo "smsread:nochan" >&2
  exit 0
fi
DEV="/dev/stty_lte$CH"

LOCK=/tmp/.smsrd.lte$CH.lock
_i=0
while ! mkdir "$LOCK" 2>/dev/null; do
  _i=$((_i + 1))
  if [ "$_i" -ge 30 ]; then rmdir "$LOCK" 2>/dev/null; mkdir "$LOCK" 2>/dev/null; break; fi
  sleep 0.1
done

exec 3<> "$DEV" 2>/dev/null || { rmdir "$LOCK" 2>/dev/null; [ "$MODE" = del ] && echo "smsdel:openfail" || echo "smsread:openfail" >&2; exit 0; }
trap 'rmdir "$LOCK" 2>/dev/null; exec 3<&- 2>/dev/null; exec 4<&- 2>/dev/null' EXIT INT TERM
stty -F "$DEV" raw -echo 2>/dev/null

send_wait() {  # $1=cmd  $2=timeout
  printf '%s\r\n' "$1" >&3 2>/dev/null || return 1
  while IFS= read -r -t "${2:-3}" _l <&3; do
    _l=$(printf '%s' "$_l" | tr -d '\r')
    [ -n "$_l" ] || continue
    case "$_l" in *OK|*ERROR) return 0 ;; esac
  done
  return 1
}

# ★ 2026-12-24：设 CNMI 也走直连空闲串口（旁路 SendAtcmd，避免收短信时挂死全局 AT 会话）
if [ "$MODE" = cnmi ]; then
  send_wait "AT+CNMI=3,1,0,1,0" 3 >/dev/null 2>&1
  echo "ok"
  exit 0
fi

if [ "$MODE" = del ]; then
  send_wait "AT+CMGF=0" 2
  printf 'AT+CMGD=%s\r\n' "$IDX" >&3 2>/dev/null
  _ok=0
  while IFS= read -r -t 4 _l <&3; do
    _l=$(printf '%s' "$_l" | tr -d '\r')
    [ -n "$_l" ] || continue
    case "$_l" in *OK) _ok=1; break ;; *ERROR*) break ;; esac
  done
  [ "$_ok" = 1 ] && echo "ok" || echo "smsdel:fail"
  exit 0
fi

# ---- 读取模式：PDU 模式 CMGL=4，整段抓包交给 python 解码 ----
send_wait "AT+CMGF=0" 2 >/dev/null 2>&1
send_wait 'AT+CPMS="SM","SM","SM"' 3 >/dev/null 2>&1
printf 'AT+CMGL=4\r\n' >&3 2>/dev/null

RAW=/tmp/.smsrd.raw.$$
{
  _n=0
  while IFS= read -r -t 4 _l <&3; do
    _l=$(printf '%s' "$_l" | tr -d '\r')
    printf '%s\n' "$_l"
    case "$_l" in *OK|*ERROR) break ;; esac
    _n=$((_n + 1)); [ "$_n" -gt 600 ] && break
  done
} > "$RAW"

if [ -x "$PY" ] && [ -f "$PYSCRIPT" ]; then
  "$PY" "$PYSCRIPT" "$SLOT" < "$RAW"
else
  echo "smsread:nopython" >&2
fi
rm -f "$RAW"
exit 0
