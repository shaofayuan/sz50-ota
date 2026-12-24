#!/bin/sh
# smsfwd.sh - 收到短信自动转发到手机号或 HTTP 接口
#
# 配置: $FYAPP_HOME/smsfwd.conf
#   enabled=0|1
#   target_type=sms|http
#   target=<手机号,可带+>           (target_type=sms 时)
#          或 <http(s)://...>       (target_type=http 时)
#
# 行为:
#   - 每 20s 扫一次两个卡槽的新短信(走 /webui/sms_read.sh 的空闲 AT 通道, 与 rild 隔离)
#   - 对每条 IN 短信只转发一次: done 缓存($FYAPP_HOME/smsfwd.done)按
#     "槽:索引:内容hash" 去重, 防止重复转发 / 重启后重发
#   - 转发方式:
#       sms  : 走 oFono MessageManager.SendMessage(同 api_sms_send 的 dbus 调用) 发给目标手机号
#       http : curl POST JSON {device,slot,from,text,time,ts} 到目标 URL
#   - 原短信保留在 SIM, 不删除(用户仍可在短信页看到)
#
# 启动: /etc/init.d/fyapp start 以 `setsid sh /home/root/fyapp/smsfwd.sh &` 拉起
#       自带 mkdir 锁防重入; `smsfwd.sh once` 单次运行(便于手动测试/排障)

FYAPP_HOME=/home/root/fyapp
CONF=$FYAPP_HOME/smsfwd.conf
DONE=$FYAPP_HOME/smsfwd.done
LOCK=/tmp/.smsfwd.lock
LOG=/tmp/smsfwd.log
SLEEP=20

_log() {
  # 2026-12-23 性能: $(date) 子壳 -> bash 内建 strftime (0 fork)
  local _ts
  printf -v _ts '%(%m-%d %H:%M:%S)T' -1 2>/dev/null || _ts=$(date '+%m-%d %H:%M:%S')
  echo "$_ts smsfwd: $*" >> "$LOG" 2>/dev/null
}

ril_of() { case "$1" in 2) echo /ril_1 ;; *) echo /ril_0 ;; esac; }

_present() {  # $1=slot
  _r=$(ATCMD_NODE=$(ril_of "$1") /sbin/atcmd "AT+CPIN?" 2>/dev/null)
  case "$_r" in *READY*) return 0 ;; *) return 1 ;; esac
}

_hash() { printf '%s' "$1" | md5sum 2>/dev/null | awk '{print $1}'; }

_fwd_sms() {  # $1=peer $2=text $3=slot
  _ril=$(ril_of "$3")
  # 前缀发信人, 但总长不超过 1000(对齐 api_sms_send 限制)
  _fwd="Fwd[$(printf '%s' "$1" | tr -d '\r\n')] $(printf '%s' "$2" | tr -d '\r\n')"
  [ ${#_fwd} -gt 1000 ] && _fwd=$(printf '%s' "$_fwd" | cut -c1-1000)
  _r=$(dbus-send --system --print-reply --reply-timeout=30000 --dest=org.ofono "$_ril" \
        org.ofono.MessageManager.SendMessage string:"$TARGET" string:"$_fwd" 2>&1)
  case "$_r" in *Error*) _log "sms forward FAIL slot=$3 to=$TARGET: $_r"; return 1 ;; *) _log "sms forward OK slot=$3 to=$TARGET"; return 0 ;; esac
}

_fwd_http() {  # $1=peer $2=text $3=time $4=slot
  _dev=$(sed -n 's/^id=//p' "$FYAPP_HOME/device_id" 2>/dev/null | head -n1 | tr -d '\r')
  [ -n "$_dev" ] || _dev=$(hostname 2>/dev/null)
  _json=$(printf '{"device":"%s","slot":%s,"from":"%s","text":"%s","time":"%s","ts":%s}' \
          "$_dev" "$4" "$(printf '%s' "$1" | tr -d '\r\n' | sed 's/"/\\"/g')" \
          "$(printf '%s' "$2" | tr -d '\r\n' | sed 's/"/\\"/g')" \
          "$(printf '%s' "$3" | tr -d '\r\n')" "$(date +%s)")
  _r=$(curl -s -m 8 --connect-timeout 3 -X POST -H "Content-Type: application/json" \
        --data "$_json" "$TARGET" 2>&1)
  _code=$?
  if [ $_code -eq 0 ]; then _log "http forward OK slot=$4 -> $TARGET"; return 0
  else _log "http forward FAIL slot=$4 -> $TARGET (curl rc=$_code: $_r)"; return 1; fi
}

# 读 smsfwd.conf 三个键到全局 _CF_EN/_CF_TT/_CF_TG（内建 read，0 fork）
_sms_conf_read() {
  _CF_EN=""; _CF_TT=""; _CF_TG=""
  [ -f "$CONF" ] || return 0
  local _ln _v
  while IFS= read -r _ln || [ -n "$_ln" ]; do
    _ln=${_ln%$'\r'}
    case "$_ln" in
      enabled=*)     _CF_EN=${_ln#enabled=} ;;
      target_type=*) _CF_TT=${_ln#target_type=} ;;
      target=*)      _CF_TG=${_ln#target=} ;;
    esac
  done < "$CONF" 2>/dev/null
}

fwd_once() {
  [ -f "$CONF" ] || return 0
  # 2026-12-23 性能: 3×(sed|tail|tr)=9 fork/20s（即便 enabled=0 也照跑）-> 内建 read
  _sms_conf_read
  ENABLED=$_CF_EN; TTYPE=$_CF_TT; TARGET=$_CF_TG
  [ "$ENABLED" = "1" ] || return 0
  [ -n "$TTYPE" ] || return 0
  [ -n "$TARGET" ] || return 0

  for _sl in 1 2; do
    _present "$_sl" || continue
    _raw=$(sh /webui/sms_read.sh "$_sl" 2>/dev/null)
    [ -n "$_raw" ] || continue
    # 每行: index\037 box\037 state\037 peer\037 text\037 time\037 slot
    IFS=$(printf '\037')
    printf '%s\n' "$_raw" | while IFS=$IFS read -r _idx _box _st _peer _txt _tm _slot2; do
      [ "$_box" = "IN" ] || continue
      [ -n "$_idx" ] || continue
      case "$_slot2" in 1|2) ;; *) continue ;; esac
      _key="$_slot2:$_idx:$(_hash "$_peer$_txt$_tm")"
      # 已转发过则跳过
      if grep -qxF "$_key" "$DONE" 2>/dev/null; then continue; fi
      # ★ 2026-12-14 修「短信每20s重复转发」：_fwd_sms/_fwd_http 成功时只写日志、
      #   不产生 stdout（return 0 而已），旧代码用 _ok=$(...) 捕获到的是空串，
      #   `if [ "$_ok" = "0" ]` 永远为假 → DONE 从不写入 → 同一条短信无限重发。
      #   改为直接捕获退出码 $?。
      case "$TTYPE" in
        sms)  _fwd_sms  "$_peer" "$_txt" "$_slot2" ; _rc=$? ;;
        http) _fwd_http "$_peer" "$_txt" "$_tm" "$_slot2" ; _rc=$? ;;
        *) _rc=1 ;;
      esac
      if [ "$_rc" -eq 0 ]; then
        echo "$_key" >> "$DONE" 2>/dev/null
        # 缓存裁剪, 保留最近 1000 条
        if [ $(wc -l < "$DONE" 2>/dev/null) -gt 1000 ]; then
          tail -n 500 "$DONE" > "$DONE.tmp" 2>/dev/null && mv "$DONE.tmp" "$DONE" 2>/dev/null
        fi
      fi
    done
    unset IFS
  done
  return 0
}

case "${1:-}" in
  once) fwd_once ;;
  *)
    # 守护模式: 自带锁防重入
    i=0
    while ! mkdir "$LOCK" 2>/dev/null; do
      i=$((i + 1)); [ "$i" -ge 30 ] && { rmdir "$LOCK" 2>/dev/null; mkdir "$LOCK" 2>/dev/null; break; }
      sleep 0.2
    done
    trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM
    # 2026-12-23: 启动日志 2×(sed|tail) -> 内建读
    _sms_conf_read
    _log "daemon start (target_type=$_CF_TT, enabled=$_CF_EN)"
    # 2026-12-23 性能: sleep $SLEEP(1 fork/20s) -> FIFO + 内建 read -t (0 fork, 0 CPU)
    _sf_ff=/tmp/.smsfwd.sleep.fifo
    _SF_W=0
    rm -f "$_sf_ff" 2>/dev/null
    if mkfifo "$_sf_ff" 2>/dev/null && exec 8<>"$_sf_ff" 2>/dev/null; then
      _SF_W=1
      trap 'rmdir "$LOCK" 2>/dev/null; rm -f /tmp/.smsfwd.sleep.fifo 2>/dev/null' EXIT INT TERM
    fi
    while true; do
      fwd_once
      if [ "$_SF_W" = "1" ]; then
        read -t "$SLEEP" _z <&8 2>/dev/null || :
      else
        sleep $SLEEP
      fi
    done
    ;;
esac
