#!/bin/sh
# netenhance.sh —— 网络增强：DNS 转发 / 广告拦截 / IPv6 端口转发
#
# 设计原则（沿用本项目 net.sh/hotspot.sh 风格）：
#   - 所有配置存 fyapp.conf，守护周期巡检，规则幂等（先 -C 判存在再 -A/-D）
#   - 单一职责：本脚本只管"增强"，不碰热点/DHCP 主流程；仅在 DNS 模式下改 udhcpd 的 option dns
#   - 失败可降级：dnsmasq 起不来时自动回退公共 DNS，绝不导致客户端断网
#
# 配置项（fyapp.conf）：
#   dns_mode        = direct | relay | adblock     默认 direct（系统原样）
#   dns_upstream    = 上游 DNS，逗号分隔；空则用 223.5.5.5,114.114.114.114
#   adblock_enable  = 0|1  是否加载广告域名黑名单
#   adblock_level   = slim|full  拦截强度：slim轻度(3.6万条,省内存) / full全量(10万条,默认slim)
#   ipv6_fwd_enable = 0|1  IPv6 端口转发总开关
#   ipv6_fwd_rules  = 规则串，分号分隔：proto,extport,intip,intport
#                     例 tcp,8080,192.168.0.50,80;udp,5353,192.168.0.50,53
#
# 2026-12-15 创建

NE_ROOT=/mnt/data/netenhance
NE_BIN=$NE_ROOT/bin/dnsmasq.sh
NE_CONF=$NE_ROOT/dnsmasq.conf
NE_ADLIST=$NE_ROOT/adblock.conf          # 轻度名单(<=15字符,省内存)
NE_ADFULL=$NE_ROOT/adblock-full.conf     # 全量名单(anti-AD原版10万条)
NE_ADURL=https://anti-ad.net/anti-ad-for-dnsmasq.conf   # 公开名单(中文区命中率最高,dnsmasq原生格式)
NE_ADPROG=$NE_ROOT/adprogress.json          # 名单更新进度状态(前端轮询)
NE_AD_TOTAL=2969406                         # anti-AD名单预期字节数(用于算百分比，下载前HEAD更新)
NE_PID=$NE_ROOT/dnsmasq.pid
NE_LOG=$NE_ROOT/dnsmasq.log
NE_COUNT=$NE_ROOT/blocked.count      # 累计拦截次数（日志切割后不清零）
NE_LOGMAX=262144                     # 日志超过256KB切割（防止写满/mnt/data）
NE_IP6_MARK=/tmp/.ne_ip6_active

# ---- 配置读写（独立实现，避免依赖 common.sh 的全局作用域副作用）----
_ne_conf() {
    sed -n "s/^[[:space:]]*$1[[:space:]]*=//p" "$FYAPP_CONF" 2>/dev/null | tail -n 1 | tr -d '\r'
}
_ne_set() {
    _nk=$1; _nv=$2
    if grep -q "^$_nk=" "$FYAPP_CONF" 2>/dev/null; then
        sed -i "s|^$_nk=.*|$_nk=$_nv|" "$FYAPP_CONF"
    else
        printf '%s=%s\n' "$_nk" "$_nv" >> "$FYAPP_CONF"
    fi
}

# ---- 状态探测 ----
ne_dns_mode()     { _m=$(_ne_conf dns_mode);     case "$_m" in relay|adblock) echo "$_m" ;; *) echo direct ;; esac; }
ne_adlevel()      { _l=$(_ne_conf adblock_level); case "$_l" in full) echo full ;; *) echo slim ;; esac; }
# 当前生效的名单路径：full 且全量文件存在则用全量，否则回退 slim
_ne_adlist_cur()  { [ "$(ne_adlevel)" = "full" ] && [ -s "$NE_ADFULL" ] && { echo "$NE_ADFULL"; return 0; }; echo "$NE_ADLIST"; }
ne_adblock_on()   { [ "$(_ne_conf adblock_enable)" = "1" ] && echo 1 || echo 0; }
ne_ipv6_on()      { [ "$(_ne_conf ipv6_fwd_enable)" = "1" ] && echo 1 || echo 0; }
ne_upstream()     { _u=$(_ne_conf dns_upstream); [ -n "$_u" ] || _u="223.5.5.5,114.114.114.114"; echo "$_u"; }

# 设备自身桥地址（客户端 DNS 指向它）
_ne_self_ip() {
    # ★ 2026-12-18 修「WiFi6 新机无法切到广告拦截」：
    #   原来只认 tether / br0。新机走 connman gadget tethering，桥接口名可能是
    #   usb0/gadget*/wlan0/bridge 等，探测失败就回退 192.168.0.1 —— 若实际网段不是
    #   这个，dnsmasq 的 listen-address 会绑到不存在的地址，bind-interfaces 下
    #   直接启动失败 → ne_dns_apply 回退 direct → 面板表现为「切不过去」。
    #   改为：① tether_if 配置优先 ② 依次试常见桥名 ③ 再退「局域网侧任一私有地址」
    #   ④ 最后才硬编码兜底。
    _ip=$(ip -4 addr show "$(tether_if 2>/dev/null)" 2>/dev/null \
          | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1)
    [ -n "$_ip" ] && { echo "$_ip"; return 0; }

    for _if in tether br0 bridge usb0 gadget wlan0 eth0; do
        _ip=$(ip -4 addr show "$_if" 2>/dev/null \
              | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1)
        # 只接受私有网段，排除蜂窝侧 10.x（那是上行，不该被客户端 DNS 指过去）
        case "$_ip" in
            192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) echo "$_ip"; return 0 ;;
        esac
    done

    # 扫全部接口，取第一个 192.168.x（最典型的热点网段）
    _ip=$(ip -4 addr show 2>/dev/null | sed -n 's/.*inet \(192\.168\.[0-9.]*\)\/.*/\1/p' | head -n1)
    [ -n "$_ip" ] || _ip=$(ip -4 addr show 2>/dev/null \
          | sed -n 's/.*inet \(172\.1[6-9]\.[0-9.]*\|172\.2[0-9]\.[0-9.]*\|172\.3[01]\.[0-9.]*\)\/.*/\1/p' | head -n1)
    [ -n "$_ip" ] || _ip=192.168.0.1
    echo "$_ip"
}

# ============================================================
# DNS 转发 + 广告拦截
# ============================================================

# 生成 dnsmasq 配置：监听 5353（不抢 connman 的 53），上游可配，广告域名→0.0.0.0
# ★ 2026-12-15 实测修正：设备 connmand 内置 DNS 代理占 53，且重启 connman 会摧毁数据栈。
#   改用 iptables REDIRECT 把 53 流量透明转到 5353，完全不碰 connman/DHCP。
_ne_gen_dnsmasq_conf() {
    mkdir -p "$NE_ROOT" 2>/dev/null || return 1
    _ups=$(ne_upstream | tr ',' ' ')
    # ★ 2026-12-18：listen-address 里只能放「本机真实存在的地址」。
    #   带上不存在的 IP + bind-interfaces，dnsmasq 会启动失败（这也是新机切不过去的成因之一）。
    #   这里显式过滤：只保留 ip addr 里真有的地址；一个都没有就只留 127.0.0.1。
    _self=$(_ne_self_ip)
    _has=$(ip -4 addr show 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | grep -Fx "$_self" 2>/dev/null)
    if [ -n "$_has" ]; then
        _listen="127.0.0.1,$_self"
    else
        _listen="127.0.0.1"
    fi
    {
        echo "# 由 netenhance.sh 生成，勿手改"
        echo "listen-address=$_listen"
        echo "bind-interfaces"
        echo "port=5353"
        echo "domain-needed"
        echo "bogus-priv"
        echo "no-resolv"
        echo "cache-size=1000"
        echo "log-queries"
        echo "local-ttl=300"
        echo "neg-ttl=60"
        for _s in $_ups; do echo "server=$_s"; done
        if [ "$(ne_dns_mode)" = "adblock" ] && [ "$(ne_adblock_on)" = "1" ]; then
            _cur=$(_ne_adlist_cur); [ -f "$_cur" ] && echo "conf-file=$_cur"
        fi
        echo "log-facility=$NE_LOG"
        echo "pid-file=$NE_PID"
    } > "$NE_CONF" 2>/dev/null
}

# 默认广告域名黑名单（精简高命中：国内常见广告/统计域名）
_ne_ensure_adlist() {
    [ -f "$NE_ADLIST" ] && return 0
    cat > "$NE_ADLIST" << 'EOF'
# 广告/统计域名黑名单（可自行追加，一行一个 address 指令）
address=/doubleclick.net/0.0.0.0
address=/googlesyndication.com/0.0.0.0
address=/googleadservices.com/0.0.0.0
address=/admob.com/0.0.0.0
address=/admob.com.cn/0.0.0.0
address=/gdt.qq.com/0.0.0.0
address=/ad.qq.com/0.0.0.0
address=/pos.baidu.com/0.0.0.0
address=/cpro.baidu.com/0.0.0.0
address=/hm.baidu.com/0.0.0.0
address=/cnzz.com/0.0.0.0
address=/umeng.com/0.0.0.0
address=/friends.qq.com/0.0.0.0
address=/ad.sina.com.cn/0.0.0.0
address=/pagead2.googlesyndication.com/0.0.0.0
EOF
}

# 从 anti-AD 官方源更新广告名单（设备直连 anti-ad.net 实测200）
# 原始格式 address=/domain/ → 转成 address=/domain/0.0.0.0
# 目的：① 本地应答可计数(日志无forwarded) ② 兼容老dnsmasq
# 失败时保留原名单，不破坏现有拦截。
# 异步更新（前端进度条用）：后台下载+写进度文件，立即返回
# 进度文件 adprogress.json: {"state":"idle|running|success|fail","pct":N,"bytes":N,"total":N,"msg":"..."}
_ne_adprog_write() {
    printf '{"state":"%s","pct":%s,"bytes":%s,"total":%s,"msg":"%s"}' \
        "$1" "$2" "$3" "$4" "$5" > "$NE_ADPROG" 2>/dev/null
}
ne_adlist_update_async() {
    # 防重入：已在running则直接返回
    if grep -q '"state":"running"' "$NE_ADPROG" 2>/dev/null; then return 0; fi
    _ne_adprog_write running 0 0 "$NE_AD_TOTAL" "启动后台下载"
    # ★ 独立脚本 + setsid：sh -c 退出会杀普通后台子进程，必须脱离会话
    setsid sh "$NE_ROOT/bin/adupdate_bg.sh" >/dev/null 2>&1 &
    return 0
}

# 后台进度看护：每0.5s统计.tmp文件大小写进度(由守护ne_keep调用)
ne_adprog_tick() {
    grep -q '"state":"running"' "$NE_ADPROG" 2>/dev/null || return 0
    # 后台已进入"校验/完成"(pct>=95)时不覆盖，避免进度倒退
    _curpct=$(sed -n 's/.*"pct":\([0-9]*\).*/\1/p' "$NE_ADPROG" 2>/dev/null)
    case "$_curpct" in ''|*[!0-9]*) _curpct=0 ;; esac
    [ "$_curpct" -ge 95 ] && return 0
    _tmp=$NE_ROOT/adblock.conf.new
    [ -f "$_tmp" ] || return 0
    _bytes=$(stat -c %s "$_tmp" 2>/dev/null)
    case "$_bytes" in ''|*[!0-9]*) return 0 ;; esac
    _total=$(sed -n 's/.*"total":\([0-9]*\).*/\1/p' "$NE_ADPROG" 2>/dev/null)
    case "$_total" in ''|*[!0-9]*) _total=$NE_AD_TOTAL ;; esac
    _pct=0
    [ "$_total" -gt 0 ] 2>/dev/null && _pct=$((_bytes * 95 / _total))
    [ "$_pct" -gt 95 ] && _pct=95
    _ne_adprog_write running "$_pct" "$_bytes" "$_total" "下载中 $(( _bytes / 1024 ))KB"
}

ne_adprogress() {
    if [ -f "$NE_ADPROG" ]; then
        cat "$NE_ADPROG"
    else
        printf '{"state":"idle","pct":0,"bytes":0,"total":%s,"msg":""}' "$NE_AD_TOTAL"
    fi
}

ne_adlist_update() {
    [ -x "$(command -v curl 2>/dev/null)" ] || return 1
    _tmp=$NE_ROOT/adblock.conf.new
    curl -sL -m 90 "$NE_ADURL" -o "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
    _n=$(grep -c '^address=/' "$_tmp" 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    [ "$_n" -lt 1000 ] && { rm -f "$_tmp"; return 1; }   # 明显异常(源站改版/截断)则拒绝
    # 2026-12-16：按档位生成。全量=原样保留10万条；轻度=只留<=15字符(省12MB内存)
    # 两个名单都更新，切换档位时无需重新下载。
    sed -n 's|^address=/\([^/]*\)/$|address=/\1/0.0.0.0|p' "$_tmp" > "$_tmp.full" 2>/dev/null
    sed -n 's|^address=/\([^/]*\)/0\.0\.0\.0$|\1|p' "$_tmp.full" \
        | awk 'length($0)<=15 {print "address=/" $0 "/0.0.0.0"}' > "$_tmp.slim" 2>/dev/null
    { echo "# anti-AD 轻度名单(<=15字符)"; cat "$_tmp.slim"; } > "$NE_ADLIST" 2>/dev/null
    { echo "# anti-AD 全量名单"; cat "$_tmp.full"; } > "$NE_ADFULL" 2>/dev/null
    [ -s "$NE_ADLIST" ] || { rm -f "$_tmp" "$_tmp.full" "$_tmp.slim"; return 1; }
    rm -f "$_tmp" "$_tmp.full" "$_tmp.slim"
    _cur=$(_ne_adlist_cur)
    _n=$(grep -c '^address=/' "$_cur" 2>/dev/null)
    echo "$_n" > "$NE_ROOT/adblock.rules"
    # 若正在adblock模式，重载dnsmasq使新名单生效
    [ "$(ne_dns_mode)" = "adblock" ] && _ne_dns_start >/dev/null 2>&1
    return 0
}

# 名单规则数（供前端显示）
ne_adlist_count() {
    _cur=$(_ne_adlist_cur)
    if [ -f "$NE_ROOT/adblock.rules" ]; then
        cat "$NE_ROOT/adblock.rules"
    elif [ -f "$_cur" ]; then
        grep -c '^address=/' "$_cur" 2>/dev/null
    else
        echo 0
    fi
}

# iptables 重定向规则：把 53 流量转到 dnsmasq 的 5353
# OUTPUT 覆盖设备自身查询，PREROUTING 覆盖 WiFi/USB 客户端查询
_NE_DNS_MARK=NETDNS
_ne_redirect_add() {
    # ★ 只 REDIRECT PREROUTING（客户端经桥进来的DNS）。
    #   不能加 OUTPUT：dnsmasq 自己发往 223.5.5.5:53 的上游查询会被再次捕获，
    #   形成自我循环（实测日志 "Maximum number of concurrent DNS queries reached"）。
    #   设备自身DNS查询继续走 connman，不受影响；广告拦截对WiFi/USB客户端生效。
    iptables -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5353 -m comment --comment "$_NE_DNS_MARK" 2>/dev/null || \
    iptables -t nat -A PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5353 -m comment --comment "$_NE_DNS_MARK" 2>/dev/null
    iptables -t nat -C PREROUTING -p tcp --dport 53 -j REDIRECT --to-ports 5353 -m comment --comment "$_NE_DNS_MARK" 2>/dev/null || \
    iptables -t nat -A PREROUTING -p tcp --dport 53 -j REDIRECT --to-ports 5353 -m comment --comment "$_NE_DNS_MARK" 2>/dev/null
}
_ne_redirect_del() {
    while iptables -t nat -S 2>/dev/null | grep -q "$_NE_DNS_MARK"; do
        _line=$(iptables -t nat -S 2>/dev/null | grep -m1 "$_NE_DNS_MARK")
        case "$_line" in
            -A\ OUTPUT*)     iptables -t nat -D OUTPUT $(printf '%s' "$_line" | sed 's/^-A OUTPUT //') 2>/dev/null || break ;;
            -A\ PREROUTING*) iptables -t nat -D PREROUTING $(printf '%s' "$_line" | sed 's/^-A PREROUTING //') 2>/dev/null || break ;;
            *) break ;;
        esac
    done
}

# 启动/停止 dnsmasq
_ne_dns_start() {
    [ -x "$NE_BIN" ] || return 1
    _ne_gen_dnsmasq_conf || return 1
    _ne_dns_stop
    # ★ 2026-12-16 修「网络增强不可用」：
    #   ① dnsmasq 依赖 libnetfilter_conntrack.so.3 / libnfnetlink.so.0 / libidn.so.11，
    #      包内只有带小版本的文件(.so.3.7.0/.so.0.2.0/.so.11.6.16)，缺 SONAME 软链
    #      → 动态链接器找不到 → 启动失败 → 模式退回 direct。
    #   ② 启动没设 LD_LIBRARY_PATH，连库目录都不会搜。
    #   启动时动态建软链 + 设路径（OTA 只推文件不推软链，必须代码自愈）。
    _nelib="$NE_ROOT/lib"
    [ -d "$_nelib" ] || return 1
    ln -sf libnetfilter_conntrack.so.3.7.0 "$_nelib/libnetfilter_conntrack.so.3" 2>/dev/null
    ln -sf libnfnetlink.so.0.2.0        "$_nelib/libnfnetlink.so.0"        2>/dev/null
    ln -sf libidn.so.11.6.16            "$_nelib/libidn.so.11"             2>/dev/null
    LD_LIBRARY_PATH="$_nelib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$NE_BIN" --conf-file="$NE_CONF" >/dev/null 2>&1
    sleep 1
    [ -f "$NE_PID" ] && kill -0 "$(cat "$NE_PID" 2>/dev/null)" 2>/dev/null
}
_ne_dns_stop() {
    if [ -f "$NE_PID" ]; then
        kill "$(cat "$NE_PID" 2>/dev/null)" 2>/dev/null
        rm -f "$NE_PID"
    fi
    return 0
}

# ★ 2026-12-16：拦截强度切换。slim=3.6万条(省12MB内存) / full=10万条(全量拦截)。
# 全量文件不存在时在线下载 anti-AD 原版（刷机包已内置，OTA 升级机首次切全量需联网）。
ne_adlevel_set() {
    _lv=$1
    case "$_lv" in slim|full) ;; *) return 1 ;; esac
    if [ "$_lv" = "full" ] && [ ! -s "$NE_ADFULL" ]; then
        _tmp=$NE_ADFULL.tmp
        curl -sL -m 120 "$NE_ADURL" -o "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
        _n=$(grep -c '^address=/' "$_tmp" 2>/dev/null)
        case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
        [ "$_n" -lt 1000 ] && { rm -f "$_tmp"; return 1; }
        sed -n 's|^address=/\([^/]*\)/$|address=/\1/0.0.0.0|p' "$_tmp" > "$NE_ADFULL" 2>/dev/null
        rm -f "$_tmp"
        [ -s "$NE_ADFULL" ] || return 1
    fi
    _ne_set adblock_level "$_lv"
    _cur=$(_ne_adlist_cur)
    _n=$(grep -c '^address=/' "$_cur" 2>/dev/null)
    echo "$_n" > "$NE_ROOT/adblock.rules"
    # 正在拦截则重载 dnsmasq 生效
    [ "$(ne_dns_mode)" = "adblock" ] && _ne_dns_start >/dev/null 2>&1
    return 0
}

# DNS 模式切换入口：$1 = direct|relay|adblock
ne_dns_apply() {
    _m=$1
    case "$_m" in direct|relay|adblock) ;; *) return 1 ;; esac
    if [ "$_m" = "direct" ]; then
        _ne_redirect_del
        _ne_dns_stop
        _ne_set dns_mode direct
    else
        [ "$_m" = "adblock" ] && { _ne_ensure_adlist; _ne_set adblock_enable 1; }
        # ★ 2026-12-16 修「拦截名单没生效」：必须先落 dns_mode 再 start。
        #   _ne_dns_start 内 _ne_gen_dnsmasq_conf 用 ne_dns_mode 判断是否写
        #   conf-file=<adlist>，旧顺序 dns_mode 还是 direct → 名单没加载 → 不拦截。
        #   先设目标模式，start 失败再回退 direct（下面 else 分支已处理）。
        _ne_set dns_mode "$_m"
        if _ne_dns_start; then
            _ne_redirect_add
        else
            # dnsmasq 起不来 → 回退 direct，清理规则
            _ne_redirect_del
            _ne_dns_stop
            _ne_set dns_mode direct
            return 1
        fi
    fi
    return 0
}

# 守护巡检：确保当前模式对应状态成立
ne_dns_keep() {
    _m=$(ne_dns_mode)
    [ "$_m" = "direct" ] && return 0
    if ! { [ -f "$NE_PID" ] && kill -0 "$(cat "$NE_PID" 2>/dev/null)" 2>/dev/null; }; then
        _ne_dns_start || { _ne_redirect_del; _ne_set dns_mode direct; return 1; }
    fi
    # 规则被清（iptables-restore/重启）则重建
    iptables -t nat -S 2>/dev/null | grep -q "$_NE_DNS_MARK" || _ne_redirect_add
}

# 拦截计数：dnsmasq log-queries 记录 query[A]/query[AAAA] 和 forwarded。
# 命中黑名单（address=/x/0.0.0.0）的查询本地应答，不产生 forwarded 行。
# 拦截数 = A/AAAA query 数 - forwarded 数（PTR 等不计入）。
# 日志超阈值时切割，累计值写入 NE_COUNT 文件长期保存。
_ne_blocked_count() {
    _acc=0
    [ -f "$NE_COUNT" ] && read -r _acc < "$NE_COUNT" 2>/dev/null
    case "$_acc" in ''|*[!0-9]*) _acc=0 ;; esac
    [ -f "$NE_LOG" ] || { echo "$_acc"; return 0; }
    # ★ dnsmasq 对 address=/x/0.0.0.0 的本地应答固定记录 "config x is 0.0.0.0"
    #   直接数这行最精确（实测 query-forwarded 差值法不准：AAAA/NODATA 混淆）
    _cur=$(grep -c ' is 0.0.0.0' "$NE_LOG" 2>/dev/null)
    case "$_cur" in ''|*[!0-9]*) _cur=0 ;; esac
    echo $((_acc + _cur))
}

# 日志切割（守护巡检调用）：把日志里的拦截数累加进 NE_COUNT 后清空日志
ne_log_rotate() {
    [ -f "$NE_LOG" ] || return 0
    _sz=$(stat -c %s "$NE_LOG" 2>/dev/null)
    case "$_sz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_sz" -lt "$NE_LOGMAX" ] && return 0
    _acc=0
    [ -f "$NE_COUNT" ] && read -r _acc < "$NE_COUNT" 2>/dev/null
    case "$_acc" in ''|*[!0-9]*) _acc=0 ;; esac
    # ★ dnsmasq 对 address=/x/0.0.0.0 的本地应答固定记录 "config x is 0.0.0.0"
    #   直接数这行最精确（实测 query-forwarded 差值法不准：AAAA/NODATA 混淆）
    _cur=$(grep -c ' is 0.0.0.0' "$NE_LOG" 2>/dev/null)
    case "$_cur" in ''|*[!0-9]*) _cur=0 ;; esac
    echo $((_acc + _cur)) > "$NE_COUNT"
    # 通知 dnsmasq 重新打开日志文件（SIGHUP 平滑重载，不中断解析）
    [ -f "$NE_PID" ] && kill -HUP "$(cat "$NE_PID" 2>/dev/null)" 2>/dev/null
    : > "$NE_LOG"
}

# 清零计数（前端按钮调用）
ne_count_reset() {
    : > "$NE_COUNT"
    : > "$NE_LOG"
    [ -f "$NE_PID" ] && kill -HUP "$(cat "$NE_PID" 2>/dev/null)" 2>/dev/null
}

ne_dns_status() {
    _m=$(ne_dns_mode)
    _run=0
    [ -f "$NE_PID" ] && kill -0 "$(cat "$NE_PID" 2>/dev/null)" 2>/dev/null && _run=1
    printf '{"Mode":"%s","Running":%d,"Upstream":"%s","Adblock":%s,"AdLevel":"%s","Blocked":%s,"Rules":%s}' \
        "$_m" "$_run" "$(ne_upstream)" "$(ne_adblock_on)" "$(ne_adlevel)" "$(_ne_blocked_count)" "$(ne_adlist_count)"
}

# ============================================================
# IPv6 端口转发
# ============================================================

# 探测 ip6tables 能力（缓存结果到文件，避免每次巡检都跑）
_ne_ip6_available() {
    command -v ip6tables >/dev/null 2>&1 || return 1
    ip6tables -t nat -L -n >/dev/null 2>&1 || return 1
    return 0
}

ne_ip6_available() {
    if _ne_ip6_available; then echo 1; else echo 0; fi
}

# 生成规则列表：从 fyapp.conf 的 ipv6_fwd_rules 解析
# 格式 proto,extport,intip,intport;...
_ne_ip6_rules() {
    _r=$(_ne_conf ipv6_fwd_rules)
    [ -z "$_r" ] && return 0
    echo "$_r" | tr ';' '\n' | while read -r _line; do
        [ -n "$_line" ] && echo "$_line"
    done
}

# 应用 IPv6 端口转发规则（幂等：用注解 -m comment 标记，先清理旧的再加）
ne_ip6_apply() {
    _on=$(ne_ipv6_on)
    if [ "$_on" != "1" ]; then
        ne_ip6_stop
        return 0
    fi
    _ne_ip6_available || return 1
    # 先清掉所有带我们标记的规则（comment NE_IP6）
    while ip6tables -t nat -S PREROUTING 2>/dev/null | grep -q 'NE_IP6'; do
        _rule=$(ip6tables -t nat -S PREROUTING 2>/dev/null | grep -m1 'NE_IP6' | sed 's/^-A PREROUTING //')
        ip6tables -t nat -D PREROUTING $_rule 2>/dev/null || break
    done
    while ip6tables -t nat -S POSTROUTING 2>/dev/null | grep -q 'NE_IP6'; do
        _rule=$(ip6tables -t nat -S POSTROUTING 2>/dev/null | grep -m1 'NE_IP6' | sed 's/^-A POSTROUTING //')
        ip6tables -t nat -D POSTROUTING $_rule 2>/dev/null || break
    done
    # 开启 IPv6 转发
    echo 1 > /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null
    # 加新规则
    _cnt=0
    _ne_ip6_rules | while IFS=, read -r _proto _ext _intip _intport; do
        [ -n "$_proto" ] && [ -n "$_ext" ] && [ -n "$_intip" ] && [ -n "$_intport" ] || continue
        ip6tables -t nat -A PREROUTING -p "$_proto" --dport "$_ext" \
            -j DNAT --to-destination "[$_intip]:$_intport" -m comment --comment NE_IP6 2>/dev/null && _cnt=$((_cnt+1))
        ip6tables -t nat -A POSTROUTING -p "$_proto" -d "$_intip" --dport "$_intport" \
            -j MASQUERADE -m comment --comment NE_IP6 2>/dev/null
    done
    : > "$NE_IP6_MARK"
    return 0
}

# 停止 IPv6 转发（清规则 + 恢复转发开关默认值）
ne_ip6_stop() {
    if _ne_ip6_available; then
        while ip6tables -t nat -S PREROUTING 2>/dev/null | grep -q 'NE_IP6'; do
            _rule=$(ip6tables -t nat -S PREROUTING 2>/dev/null | grep -m1 'NE_IP6' | sed 's/^-A PREROUTING //')
            ip6tables -t nat -D PREROUTING $_rule 2>/dev/null || break
        done
        while ip6tables -t nat -S POSTROUTING 2>/dev/null | grep -q 'NE_IP6'; do
            _rule=$(ip6tables -t nat -S POSTROUTING 2>/dev/null | grep -m1 'NE_IP6' | sed 's/^-A POSTROUTING //')
            ip6tables -t nat -D POSTROUTING $_rule 2>/dev/null || break
        done
    fi
    rm -f "$NE_IP6_MARK"
    return 0
}

# 守护巡检：规则被清（重启/connman 刷新）后重建
ne_ip6_keep() {
    [ "$(ne_ipv6_on)" = "1" ] || return 0
    [ -f "$NE_IP6_MARK" ] || { ne_ip6_apply; return 0; }
    # 标记在但规则被清 → 重建
    if _ne_ip6_available; then
        ip6tables -t nat -S PREROUTING 2>/dev/null | grep -q 'NE_IP6' || ne_ip6_apply
    fi
}

ne_ip6_status() {
    _on=$(ne_ipv6_on)
    _avail=$(ne_ip6_available)
    _cnt=0
    if [ "$_avail" = "1" ]; then
        _cnt=$(ip6tables -t nat -S 2>/dev/null | grep -c 'NE_IP6')
    fi
    case "$_cnt" in ''|*[!0-9]*) _cnt=0 ;; esac
    printf '{"Enable":%s,"Available":%s,"RuleCount":%s,"Rules":"%s"}' \
        "$_on" "$_avail" "$_cnt" "$(_ne_conf ipv6_fwd_rules)"
}

# ============================================================
# 总入口（供守护调用）
# ============================================================
ne_keep() {
    ne_adprog_tick
    ne_log_rotate
    ne_dns_keep
    ne_ip6_keep
}

ne_boot_restore() {
    _m=$(ne_dns_mode)
    [ "$_m" != "direct" ] && ne_dns_apply "$_m" >/dev/null 2>&1
    [ "$(ne_ipv6_on)" = "1" ] && ne_ip6_apply >/dev/null 2>&1
}
