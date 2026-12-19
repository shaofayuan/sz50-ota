#!/bin/sh
# ota.sh —— 设备端文件级 OTA 更新（面板「系统更新」调用）
#
# 用法:
#   ota.sh check              检查更新：输出版本清单要点
#   ota.sh apply <version.json URL>   下载+校验+覆盖+重启守护
#
# 安全设计:
#   - 只更新 version.json 里列出的文件（脚本/前端/配置），绝不碰分区镜像
#   - 每个文件 sha256 校验通过才覆盖；任一失败整体中止，不写任何文件
#   - 不备份原文件（省 /mnt/userdata 空间）；rootfs 先 remount rw 再写
#   - 用 curl(优先)/wget 下载到临时目录，不直接写目标路径
#   - 全程写日志 /mnt/userdata/ota.log
#
# 存放位置: 设备 /home/root/fyapp/ota.sh

LOG=/mnt/userdata/ota.log
BASE_URL=""
TMP=/tmp/.ota.$$
WORK=/mnt/userdata
OTA_CONF=/home/root/fyapp/ota.conf
# ★ 2026-12-16 双源：Gitee 主(国内快) / GitHub 备(全球可达)。
#   ota.conf: update_url_gitee=<主>  update_url=<备>
#   任一源失败自动切换另一源，清单与文件都从同一源取（避免混源sha不符）。
URL_PRIMARY=$(sed -n 's/^[[:space:]]*update_url_gitee[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '\r')
URL_BACKUP=$(sed -n 's/^[[:space:]]*update_url[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '\r')
# 清单文件名：ota.conf 可写 manifest=version-new.json 指定新机专用清单，默认 version.json
MANIFEST=$(sed -n 's/^[[:space:]]*manifest[[:space:]]*=[[:space:]]*//p' "$OTA_CONF" 2>/dev/null | head -n1 | tr -d '
')
[ -n "$MANIFEST" ] || MANIFEST=version.json

QUIET=0   # check 模式设为1：只 echo 不写日志，避免查询污染 status 的进度日志
log() {
    [ "$QUIET" = 1 ] || echo "$(date '+%F %T') $*" >> "$LOG" 2>/dev/null
    echo "$*"
}
die() { log "错误: $*"; cleanup; exit 1; }
cleanup() { rm -rf "$TMP" 2>/dev/null; }
# 实时进度：dev.cgi 的 status 直接读这个文件，不再靠日志猜
PROGRESS=/mnt/userdata/ota.progress
progress() { printf '%s' "$1" > "$PROGRESS" 2>/dev/null; }

# 下载函数：优先 curl（实测 busybox wget 访问 Gitee raw 会 400，curl -L 正常），
# 没有 curl 才退回 wget。两个工具设备都有，但 curl 对 HTTPS 重定向兼容更好。
_dl() {
    _dst=$1; _url=$2; _timeout=$3
    # ★ 2026-12-15 修「云端更新提示连接不到服务器」：
    #   OTA包从几十KB涨到~900KB(42文件,含adblock名单)，设备移动网络25s下不完，
    #   curl被 -m 25 掐断→3次重试全超时→面板报"连接不到服务器"。
    #   实测设备20s只下319KB。单次上限提到120s，zip下载传90s，逐文件仍30s。
    #   多次重试+非空校验保留，失败仍会退出，不会无限卡。
    _per=120
    case "$_timeout" in ''|*[!0-9]*) _per=120 ;; *) [ "$_timeout" -lt 120 ] && _per=$_timeout ;; esac
    _try=0
    while [ "$_try" -lt 3 ]; do
        _try=$((_try+1))
        rm -f "$_dst" 2>/dev/null
        if command -v curl >/dev/null 2>&1; then
            # ★ 2026-12-16：-4 强制IPv4。电信卡DNS(::1本地转发)会返回IPv6地址,
            #   但设备IPv6出网常不通→curl先试IPv6超时才回退,表现为'连不上服务器'。
            curl -4 -sL -m "$_per" --connect-timeout 8 -o "$_dst" "$_url" 2>/dev/null
        elif command -v wget >/dev/null 2>&1; then
            wget -q -T "$_per" -O "$_dst" "$_url" 2>/dev/null
        else
            return 1
        fi
        if [ -s "$_dst" ]; then
            [ "$_try" -gt 1 ] && log "下载重试第 $_try 次成功"
            return 0
        fi
        [ "$_try" -lt 3 ] && sleep 2
    done
    return 1
}
command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || die "设备无 curl/wget"
mkdir -p "$TMP" 2>/dev/null || die "无法建临时目录"

# 平台探测：老机=old，新机(WiFi6)=new。
# ★ 2026-12-14 二次修：绝不能用硬件特征（cmdline/驱动/thttpd）判平台——
#   老机(cmdline含udx710、有/srv/www残留、装了aic8800)全命中 → 被误判 new，
#   读着 old 清单却报"清单=old 本机=new"，两台机都升不了。
#   最可靠判据 = ota.conf 的 manifest 字段（它决定读哪个清单，绝不会自相矛盾）：
#   新机 manifest=version-new.json → new；老机默认 version.json → old。
_local_platform() {
    [ "$MANIFEST" = "version-new.json" ] && { echo new; return 0; }
    echo old
}

# ★ 双源清单获取：按 主(Gitee) → 备(GitHub) 顺序尝试。
#   _get_manifest 成功会把结果放 $TMP/ver.json；失败时清理临时文件再试下一个源。
#   注意：manifest 和后续文件必须来自同一源（BASE_URL 由成功的 URL 决定）。
_get_manifest_multi() {
    _given=${1:-}
    # 调用方显式给了 URL 时：仍把另一源作为兜底（check/apply 从 dev.cgi 拿到的是主源）
    if [ -n "$_given" ]; then
        _first="$_given"
        if [ "$_given" = "$URL_PRIMARY" ]; then _second="$URL_BACKUP"
        elif [ "$_given" = "$URL_BACKUP" ]; then _second="$URL_PRIMARY"
        else _second="$URL_BACKUP" ; fi
    else
        _first="$URL_PRIMARY"; _second="$URL_BACKUP"
    fi
    # ★ 2026-12-16：单源模式——前端指定通道时只校验该源，不做主备切换
    #   （避免点"Gitee更新"却因失败又去校验GitHub，用户要求两通道独立）
    [ "$OTA_SINGLE" = "1" ] && _second=""
    for _u in "$_first" "$_second"; do
        [ -n "$_u" ] || continue
        rm -f "$TMP/ver.json" "$TMP/pkg.zip" 2>/dev/null
        rm -rf "$TMP/pkg" 2>/dev/null
        if _get_manifest "$_u"; then
            OTA_USED_URL="$_u"
            log "更新源: $_u"
            return 0
        fi
        log "更新源不可用，尝试备用: $_u"
    done
    return 1
}

# 取版本清单：URL 指向 zip(codeload) 时，下载 zip 并从包内读 version.json；
# 否则直接下载 version.json。结果统一放 $TMP/ver.json，zip 留在 $TMP/pkg.zip 供 apply 用。
_IS_ZIP=0   # 全局标记：来源是否为 zip（apply 据此决定从包内取文件）
_get_manifest() {
    _u=$1
    case "$_u" in
        *.zip|*codeload.githubusercontent.com*|*codeload.github.com*)
            _IS_ZIP=1
            log "zip清单模式: $_u"
            progress 10
            # ★ 2026-12-14 修：codeload CDN 会缓存旧 zip，导致清单sha与文件不符校验失败。
            #   加时间戳 query 绕过缓存（codeload 忽略该参数，但 CDN 视为新 URL）。
            _dl_url="$_u"
            case "$_dl_url" in
                *\?*) _dl_url="$_dl_url&_t=$(date +%s)" ;;
                *)    _dl_url="$_dl_url?_t=$(date +%s)" ;;
            esac
            _dl "$TMP/pkg.zip" "$_dl_url" 90 || return 1
            progress 35
            [ -s "$TMP/pkg.zip" ] || return 1
            mkdir -p "$TMP/pkg" 2>/dev/null
            unzip -o -q "$TMP/pkg.zip" -d "$TMP/pkg" 2>/dev/null || return 1
            # GitHub codeload zip 带一层「仓库名-分支/」前缀，version.json 不在根，
            # 用 find 递归找（本地测试包没有前缀也能找到）
            _vf=$(find "$TMP/pkg" -name "$MANIFEST" -type f 2>/dev/null | head -n1)
            [ -n "$_vf" ] || { log "zip内无$MANIFEST"; return 1; }
            cp -f "$_vf" "$TMP/ver.json"
            ;;
        *)
            # ★ 2026-12-16 修：Gitee raw 非zip清单必须按 MANIFEST 选文件。
            #   ota.conf 里 gitee URL 写死 version.json，但新机 MANIFEST=version-new.json，
            #   不替换会下到老机清单(files/xxx)→平台不符/Gitee更新失败。
            _mu="$_u"
            if [ "$MANIFEST" != "version.json" ]; then
                case "$_u" in
                    */version.json) _mu="${_u%version.json}$MANIFEST" ;;
                esac
            fi
            log "raw清单: $_mu"
            _dl "$TMP/ver.json" "$_mu" 12 || return 1
            ;;
    esac
    [ -s "$TMP/ver.json" ]
}

# ---------- check: 只读取远程清单，不做任何写入 ----------
if [ "$1" = "check" ]; then
    QUIET=1
    URL=${2:-}
    [ -n "$URL" ] || die "用法: ota.sh check <version.json|zip URL>"
    _get_manifest_multi "$URL" || die "下载版本清单失败(主备源均不可用)"
    # 用 grep 提取关键字段（无 jq）
    _v=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/ver.json" | head -n1)
    _d=$(sed -n 's/.*"released"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/ver.json" | head -n1)
    _n=$(sed -n 's/.*"note"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/ver.json" | head -n1)
    _c=$(grep -c '"path"' "$TMP/ver.json" 2>/dev/null)
    _p=$(sed -n 's/.*"platform"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/ver.json" | head -n1)
    echo "远程版本=$_v 发布=$_d 文件数=$_c 平台=${_p:-未标注}"
    echo "说明=$_n"
    echo "本机平台=$(_local_platform)"
    [ -n "$_p" ] && [ "$_p" != "$(_local_platform)" ] && echo "警告: 清单平台与本机不符, 请勿升级"
    # 本地版本：读面板 index.html 里实际运行的前端版本（用户看到的）。
    # ★ 2026-12-14 终极修：老机上残留了旧的 /srv/www/index.html(1.3.9)，
    #   之前 for 循环先扫 /srv/www 读到 1.3.9 就 break，永远读不到真正的 /webui(1.5.1)，
    #   导致"明明1.5.1却报当前1.3.9、提示发现新版本"。
    #   按平台只读对应目录：new→/srv/www，old→/webui，不再两个都扫。
    if [ "$(_local_platform)" = "new" ]; then
        _idx=/srv/www/index.html
    else
        _idx=/webui/index.html
    fi
    _live=""
    if [ -f "$_idx" ]; then
        # 简单 BRE：[0-9] 要求版本号紧跟其后，注释里的 "app.js?v=" 无数字自然排除
        _live=$(grep -o 'app\.js?v=[0-9][0-9.]*' "$_idx" 2>/dev/null | head -n1 | cut -d= -f2)
    fi
    if [ -n "$_live" ]; then
        echo "本地版本=$_live"
    elif [ -f "$WORK/ota_version" ]; then
        echo "本地版本=$(cat "$WORK/ota_version" 2>/dev/null)"
    else
        echo "本地版本=(未记录)"
    fi
    cleanup
    exit 0
fi

# ---------- apply: 下载 + 校验 + 覆盖 ----------
if [ "$1" = "apply" ]; then
    URL=${2:-}
    [ -n "$URL" ] || die "用法: ota.sh apply <version.json URL>"
    log "=== OTA 开始: $URL ==="
    progress 5

    _get_manifest_multi "$URL" || die "下载版本清单失败(主备源均不可用)"
    _v=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/ver.json" | head -n1)
    [ -n "$_v" ] || die "版本清单格式错误"
    # 平台校验：清单标注了 platform 且与本机不符时拒绝，避免写错路径变砖
    _p=$(sed -n 's/.*"platform"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/ver.json" | head -n1)
    if [ -n "$_p" ] && [ "$_p" != "$(_local_platform)" ]; then
        die "平台不符: 清单=$_p 本机=$(_local_platform), 已拒绝升级"
    fi
    log "目标版本=$_v 平台=$_p"

    # 解析 files 数组：每个 {path,url,sha256} 块。用 awk 拆成 TSV 三列。
    awk '
      /"path"/    { p=$0; sub(/.*"path"[[:space:]]*:[[:space:]]*"/,"",p); sub(/".*/,"",p) }
      /"url"/     { u=$0; sub(/.*"url"[[:space:]]*:[[:space:]]*"/,"",u); sub(/".*/,"",u) }
      /"sha256"/  { s=$0; sub(/.*"sha256"[[:space:]]*:[[:space:]]*"/,"",s); sub(/".*/,"",s);
                    if(p!="" && u!="" && s!=""){ print p "\t" u "\t" s; p=u=s="" } }
    ' "$TMP/ver.json" > "$TMP/files.tsv"
    [ -s "$TMP/files.tsv" ] || die "清单里没有可更新文件"

    # 基准 URL = 清单 URL 去掉末尾文件名
    # ★ 双源：用实际成功的源作基准（Gitee逐文件 / GitHub zip）
    _eff=${OTA_USED_URL:-$URL}
    BASE_URL=${_eff%/*}

    # ★ zip 包模式（GitHub 用）：清单里有 "package": "<完整URL>" 时，
    #   只下载一个 zip（走 codeload.github.com，绕过被墙的 raw 域名），
    #   解压后从包内取文件。逐文件模式作为兼容保留。
    _pkg=$(sed -n 's/.*"package"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP/ver.json" | head -n1)
    # URL 本身是 zip 时强制进 zip 分支（即使 manifest 没写 package 字段）
    [ "$_IS_ZIP" = 1 ] && [ -z "$_pkg" ] && _pkg="$_eff"
    if [ -n "$_pkg" ]; then
        # 若 _get_manifest 已从 zip URL 下载并解压过，直接用；否则按 package URL 下载
        if [ ! -f "$TMP/pkg.zip" ]; then
            case "$_pkg" in http://*|https://*) ;; *) die "非法 package URL: $_pkg" ;; esac
            log "zip包模式: $_pkg"
            _dl "$TMP/pkg.zip" "$_pkg" 90 || die "下载 zip 包失败"
        fi
        [ -s "$TMP/pkg.zip" ] || die "zip 包为空"
        [ -d "$TMP/pkg" ] || mkdir -p "$TMP/pkg" 2>/dev/null || die "无法建解压目录"
        unzip -o -q "$TMP/pkg.zip" -d "$TMP/pkg" 2>/dev/null || die "zip 解压失败"
    fi

    # 阶段1：全部下载 + 校验（此阶段不写任何目标文件）
    _total=$(wc -l < "$TMP/files.tsv" 2>/dev/null)
    case "$_total" in ''|*[!0-9]*|0) _total=1 ;; esac
    _i=0
    while IFS="$(printf '\t')" read -r _path _rel _sha; do
        _i=$((_i+1))
        [ -n "$_path" ] || continue
        case "$_path" in /*) ;; *) die "非法目标路径: $_path" ;; esac
        # 禁止更新分区设备；ota.sh 允许自更新（原子替换，进度修复必须能OTA生效）
        case "$_path" in
            /dev/*|/proc/*|/sys/*|/dev/mtd*) die "禁止更新路径: $_path" ;;
        esac
        if [ -n "$_pkg" ]; then
            # zip 模式：按清单 url 的完整相对路径定位（files/app.js 或 files-new/app.js）。
            # ★ 2026-12-14 修：zip 内现在同时有 files/ 和 files-new/ 两套同名文件，
            #   旧代码只取 basename + find|head 会拿到先出现的老机版 → 新机校验必失败。
            #   _rel 形如 files-new/app.js，用路径后缀精确匹配。
            _bn=${_rel##*/}
            _src=$(find "$TMP/pkg" -type f -path "*/$_rel" 2>/dev/null | head -n1)
            [ -n "$_src" ] || die "zip 包内找不到: $_rel"
            cp -f "$_src" "$TMP/f$_i" 2>/dev/null || die "取包内文件失败: $_rel"
        else
            log "[$_i] 下载 $_rel"
            _dl "$TMP/f$_i" "$BASE_URL/$_rel" 30 || die "下载失败: $_rel"
        fi
        [ -s "$TMP/f$_i" ] || die "下载为空: $_rel"
        _got=$(sha256sum "$TMP/f$_i" 2>/dev/null | awk '{print $1}')
        [ "$_got" = "$_sha" ] || die "SHA256 不匹配: $_rel (期望 $_sha 实际 $_got)"
        log "[$_i] 校验通过"
        progress $(( 35 + _i * 20 / _total ))
        # ★ Gitee raw 逐文件下载有连续请求限流（实测第13个文件超时），
        #   间隔1.5s避限流；GitHub zip模式不受影响。
        if [ -z "$_pkg" ] && printf '%s' "$_eff" | grep -q 'gitee.com'; then
            sleep 1.5
        else
            sleep 0.15
        fi
    done < "$TMP/files.tsv"

    # 阶段3：覆盖（rootfs 默认 ro，必须先 remount rw；busybox 无 chmod --reference）
    # ★ 2026-12-14 修「写入失败」：设备重启后 rootfs 回到 ro，旧代码没 remount 直接写必失败。
    mount -o remount,rw / 2>/dev/null
    _i=0
    while IFS="$(printf '\t')" read -r _path _rel _sha; do
        _i=$((_i+1))
        _dir=${_path%/*}
        mkdir -p "$_dir" 2>/dev/null
        cp -f "$TMP/f$_i" "$_path.ota_new" 2>/dev/null || die "写入失败: $_path（rootfs只读?）"
        # busybox chmod 无 --reference
        # ★ 2026-12-14 修：*.js/*.py 曾被归到 * 分支给755，thttpd 对可执行文件返回403，
        #   导致新机 app.js 加载失败、页面无数据。静态资源必须644。
        case "$_path" in
            *.conf|*.ini|*.html|*.css|*.js|*.py|*.json|*.txt|*.pem|*.png|*.jpg|*.svg) chmod 644 "$_path.ota_new" 2>/dev/null ;;
            *) chmod 755 "$_path.ota_new" 2>/dev/null ;;
        esac
        mv -f "$_path.ota_new" "$_path" 2>/dev/null || die "替换失败: $_path"
        log "已更新 $_path"
        progress $(( 55 + _i * 40 / _total ))
        sleep 0.15
    done < "$TMP/files.tsv"
    sync
    mount -o remount,ro / 2>/dev/null

    # 记录版本（不备份原文件，省空间）
    echo "$_v" > "$WORK/ota_version"
    progress 100
    log "=== OTA 成功: $_v ($_total 个文件) ==="
    cleanup

    # ★ 重启守护使新代码生效（延迟 2s 让 CGI 先返回）。
    #   2026-12-17 修：老机也有 /tmp/sz50d.lock，旧判据会把老机误判成新机、
    #   只重启 sz50d 不重启 fyapp。改用 _local_platform()（基于 MANIFEST，可靠）。
    #   用 setsid 脱离 CGI 会话。
    #   ★★ 2026-12-19 修「老机被误启 sz50d 导致双守护抢资源」：
    #     老机的守护是 **fyapp**（由 /etc/rc5.d/S98fyapp 拉起），
    #     sz50d 是**新机专属**。原代码不分平台都启动 sz50d，
    #     实测老机升级后 fyapp(7329) 与 sz50d(23664) 同时在跑，
    #     两者都做 AP 看护/桥维护 → 互相打断（AP 反复重启）。
    #     → 现在按 _local_platform() 严格分支：
    #         new → 只重启 sz50d（+ fyapp 若有）
    #         old → 只重启 fyapp，**绝不启动 sz50d**
    _pf=$(_local_platform)
    (sleep 2
     if [ "$_pf" = "new" ]; then
         # --- 新机：重启 sz50d ---
         if [ -f /tmp/sz50d.lock ]; then
             for p in $(cat /tmp/sz50d.lock 2>/dev/null); do kill "$p" 2>/dev/null; done
             rm -f /tmp/sz50d.lock
         fi
         if [ -x /home/root/sz50d.sh ]; then
             setsid /bin/sh /home/root/sz50d.sh >/dev/null 2>&1 </dev/null &
         fi
         # 新机上 fyapp 若存在（旧版残留）也一起重载
         for p in $(ps | grep '[f]yapp __daemon' | awk '{print $1}'); do kill "$p" 2>/dev/null; done
     else
         # --- 老机：只重启 fyapp，不碰 sz50d ---
         for p in $(ps | grep '[f]yapp __daemon' | awk '{print $1}'); do kill "$p" 2>/dev/null; done
         sleep 2
         if [ -x /home/root/fyapp/fyapp ]; then
             setsid /bin/sh /home/root/fyapp/fyapp __daemon >/dev/null 2>&1 </dev/null &
             echo $! > /tmp/fyapp.pid
         fi
     fi
    ) >/dev/null 2>&1 &
    exit 0
fi

# ---------- rollback: 已禁用（不备份原文件，无回滚数据）----------
if [ "$1" = "rollback" ]; then
    log "错误: 当前配置不备份原文件，无法回滚"
    echo "不支持回滚：升级不备份原文件（为节省空间）。如需回滚请用刷机包重刷。"
    exit 1
fi

echo "用法: ota.sh check <url> | ota.sh apply <url> | ota.sh rollback"
cleanup
exit 1
