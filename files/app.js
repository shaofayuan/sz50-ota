/* app.js —— /webui 单页后台
 * 后端统一走 /cgi-bin/dev.cgi?p=<路由>，返回体 {"Code":0,"Error":"","Data":...}
 * 修改类接口的 Data 形如 {"ok":bool,"msg":"..."}（Code 恒为 0）
 */
(function () {
    'use strict';

    var BASE = 'cgi-bin/dev.cgi?p=';

    /* ==================== 基础工具 ==================== */

    function $(s, r) { return (r || document).querySelector(s); }
    function $$(s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); }

    function esc(s) {
        return String(s == null ? '' : s)
            .replace(/&/g, '&amp;').replace(/</g, '&lt;')
            .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
    }
    function pad2(n) { return (n < 10 ? '0' : '') + n; }

    function fmtBytes(b) {
        b = Number(b) || 0;
        if (b < 1024) return b + ' B';
        if (b < 1048576) return (b / 1024).toFixed(2) + ' KiB';
        if (b < 1073741824) return (b / 1048576).toFixed(2) + ' MiB';
        return (b / 1073741824).toFixed(2) + ' GiB';
    }
    /* 内存统一用 MB 显示，不随大小在 KiB/MiB/GiB 之间跳 */
    function fmtMB(b) { return Math.round((Number(b) || 0) / 1048576) + ' MB'; }

    function fmtDur(sec) {
        sec = Math.max(0, Number(sec) || 0);
        var d = Math.floor(sec / 86400), h = Math.floor(sec % 86400 / 3600),
            m = Math.floor(sec % 3600 / 60);
        if (d > 0) return d + '天' + h + '小时';
        if (h > 0) return h + '小时' + m + '分';
        return m + '分' + pad2(Math.floor(sec % 60)) + '秒';
    }

    var toastT = null;
    /* 流体云风格提示：顶部胶囊 + 毛玻璃 + 状态图标，去掉刺眼色块。
       kind: ok / err / warn / 空(信息) */
    var TOAST_ICON = {
        ok:   '<svg viewBox="0 0 24 24"><path d="M5 13l4 4L19 7"/></svg>',
        err:  '<svg viewBox="0 0 24 24"><path d="M12 8v5M12 17h.01"/><circle cx="12" cy="12" r="9"/></svg>',
        warn: '<svg viewBox="0 0 24 24"><path d="M12 8v5M12 17h.01"/><path d="M10.3 3.9L2.6 17a2 2 0 001.7 3h15.4a2 2 0 001.7-3L13.7 3.9a2 2 0 00-3.4 0z"/></svg>',
        info: '<svg viewBox="0 0 24 24"><path d="M12 11v5M12 8h.01"/><circle cx="12" cy="12" r="9"/></svg>'
    };
    function toast(msg, kind) {
        var t = $('#toast');
        if (!t) return;
        var k = kind || 'info';
        t.innerHTML = '<span class="ti">' + (TOAST_ICON[k] || TOAST_ICON.info) + '</span>' +
                      '<span class="tm"></span>';
        t.querySelector('.tm').textContent = msg;   // 文本节点赋值，避免 HTML 注入
        t.className = 'show toast-' + k;
        clearTimeout(toastT);
        toastT = setTimeout(function () { t.className = ''; }, k === 'err' ? 5000 : 2800);
    }

    /* 统计卡数值「真的变了」时的一下轻脉冲（CSS .stat .v.flash，0.45s 缩放回弹）。
       只在增量刷新的文本节点变化分支里调用——值没变不会触发，所以不会乱闪。
       定时器挂在元素自己身上，连续变化时先取消上一个，不会叠播。 */
    function flashVal(el) {
        if (!el || !el.classList) return;
        el.classList.remove('flash');
        void el.offsetWidth;              // 强制回流，保证同一节点也能重播动画
        el.classList.add('flash');
        clearTimeout(el._flashT);
        el._flashT = setTimeout(function () { el.classList.remove('flash'); }, 500);
    }
    /* ==================== 接口 ==================== */

    function api(path, opt) {
        opt = opt || {};
        /* 禁用浏览器 HTTP 缓存：部分手机浏览器/WebView 会把 GET 结果缓存住，
           表现为数据改了页面还是上一拍的值，手动刷新才变。 */
        if (!opt.cache) opt.cache = 'no-store';
        return fetch(BASE + path, opt).then(function (r) {
            if (!r.ok) throw new Error('HTTP ' + r.status);
            return r.json();
        }).then(function (j) {
            if (!j || j.Code !== 0) throw new Error((j && j.Error) || '接口返回异常');
            return j.Data;
        });
    }
    /* ==================== 接口缓存 ==================== */
    /* 设备端每个请求都要新起一次 shell 再读 AT，单请求 0.5~1.3s（sim 双卡最慢），
       切页时若每次都干等，就是「点了半天没反应」。
       这里按接口缓存结果：命中就先用旧数据把页面画出来，同时在后台刷新，
       刷新回来再重绘一次。TTL 只决定「数据多久之后算旧、值得再拉一次」。
       实测各接口耗时：state 0.09s / network 0.83s / wifi 0.20s / sys 0.23s /
       sim 0.98s（network 最重，内部串了 8 条 AT）。
       注意 network 的 TTL 是 3s 而不是 1s：本机只有 2 个核，而每次 dev.cgi 调用在
       执行瞬间要吃掉 1.4~1.5 个核（shell 里 fork 几十个 atcmd/dbus-send/sed/grep），
       实测 network 按 1s 拉会让它长期占掉约 0.76 个核（≈整机的 38%），是机身发烫的
       主因。3s 兼顾「信号值刷新够快」与「别把 2 核打满」。 */
    var TTL = {
        'api/get/state': 1000,
        'api/get/sim': 3000,
        'api/get/network': 3000,
        'api/wifi/info': 2000,
        'api/get/sys': 1000,
        'api/get/sysinfo': 5000,
        'api/get/band/info': 2000,
        /* 这些页面的数据变化不频繁，但以前 20~30s TTL 让外部改动很久不出现；
           现在只在「当前页」轮询（PAGE_SRC），降到 5~8s 兼顾实时与设备负载。 */
        'api/traffic/get': 5000,
        'api/task/list': 5000,
        'api/dhcp/get': 5000,
        'api/wall/list': 5000,
        'api/get/sms': 8000
    };
    /* 不缓存：小区扫描是用户点「开始扫描」主动触发的，必须给实时结果。
       带 &fresh=1 的那条是锁定页每秒自动刷新用的，服务端会跳过缓存重扫。 */
    var NO_CACHE = { 'api/get/cell/scan': 1, 'api/get/cell/scan&fresh=1': 1,
        'api/update/check': 1, 'api/update/checkresult': 1, 'api/update/sources': 1 };

    var CACHE = {};      // path -> {t: 数据落地时间, d: 数据}
    var INFLIGHT = {};   // path -> Promise，同一接口并发时复用，避免重复打设备
    var REPAINT_T = null;
    /* 数据版本号：只有接口返回内容真的变了才 +1，供正文按需重绘（防止无变化空刷）。 */
    var DATA_REV = 0;
    /* 保存类操作后置 true：下一次 #view 重画强制整块替换（见 afterAction）。 */
    var HARD_RENDER = false;

    /* ==== CPU 实时曲线（系统监控页）====
       CPU_HISTORY 全局保存最近 N 个采样，页面重绘不丢数据。
       数据来自 api/get/cpu（每秒一拉，后端独立采样无缓存）。 */
    var CPU_HISTORY = [];
    var CPU_MAX = 40;
    var CPU_SMOOTH = null;   // 显示值轻度EMA，消尖刺（后端已有一层EMA）
    var CPU_W = 600, CPU_H = 92, CPU_PAD = 4;
    function cpuPush(v) {
        if (!isFinite(v)) return;
        v = Math.max(0, Math.min(100, v));
        // 轻度EMA：0.55新 + 0.45旧，比原始采样柔和但仍跟得上变化
        v = CPU_SMOOTH === null ? v : (0.55 * v + 0.45 * CPU_SMOOTH);
        CPU_SMOOTH = v;
        CPU_HISTORY.push(v);
        if (CPU_HISTORY.length > CPU_MAX) CPU_HISTORY.shift();
        cpuDraw();
    }
    // Catmull-Rom 样条转三次贝塞尔：曲线平滑穿过每个采样点，无折角
    function cpuSmoothPath(P) {
        var n = P.length;
        if (n < 2) return '';
        function at(i) { return P[i < 0 ? 0 : (i >= n ? n - 1 : i)]; }
        var d = 'M ' + P[0][0].toFixed(1) + ' ' + P[0][1].toFixed(1);
        for (var j = 0; j < n - 1; j++) {
            var p0 = at(j - 1), p1 = P[j], p2 = P[j + 1], p3 = at(j + 2);
            var c1x = p1[0] + (p2[0] - p0[0]) / 6, c1y = p1[1] + (p2[1] - p0[1]) / 6;
            var c2x = p2[0] - (p3[0] - p1[0]) / 6, c2y = p2[1] - (p3[1] - p1[1]) / 6;
            d += ' C ' + c1x.toFixed(1) + ' ' + c1y.toFixed(1) + ' ' +
                       c2x.toFixed(1) + ' ' + c2y.toFixed(1) + ' ' +
                       p2[0].toFixed(1) + ' ' + p2[1].toFixed(1);
        }
        return d;
    }
    // 返回 {d, lx, ly}：平滑路径 + 末端点坐标（供 dot 用）
    function cpuGeom() {
        var n = CPU_HISTORY.length;
        if (!n) return null;
        var P = [];
        for (var i = 0; i < n; i++) {
            var x = n === 1 ? CPU_W : (i / (n - 1)) * CPU_W;
            var y = CPU_H - CPU_PAD - (CPU_HISTORY[i] / 100) * (CPU_H - 2 * CPU_PAD);
            P.push([x, y]);
        }
        return { d: cpuSmoothPath(P), lx: P[n-1][0], ly: P[n-1][1] };
    }
    function cpuSvg() {
        // 首次渲染时若还没采样，用 sys 缓存值垫一个点，避免空图
        if (!CPU_HISTORY.length) {
            var _c0 = Number(((S.sys || {}).CpuPercent));
            if (isFinite(_c0)) CPU_HISTORY.push(Math.max(0, Math.min(100, _c0)));
        }
        var g = cpuGeom() || { d: '', lx: CPU_W, ly: CPU_H / 2 };
        var grid = '';
        for (var h = 1; h <= 3; h++) {
            var gy = (CPU_H / 4) * h;
            grid += '<line class="grid" x1="0" y1="' + gy + '" x2="' + CPU_W + '" y2="' + gy + '"/>';
        }
        var line = g.d ? '<path class="line" d="' + g.d + '"/>' : '';
        var area = g.d ? '<path class="area" d="' + g.d + ' L ' + CPU_W + ',' + CPU_H + ' L 0,' + CPU_H + ' Z"/>' : '';
        var dot = '<circle class="dot" cx="' + g.lx.toFixed(1) + '" cy="' + g.ly.toFixed(1) + '" r="3"/>';
        return '<svg class="cpu-chart" viewBox="0 0 ' + CPU_W + ' ' + CPU_H + '" preserveAspectRatio="none">' +
            '<defs><linearGradient id="cpuGrad" x1="0" y1="0" x2="0" y2="1">' +
            '<stop offset="0%" stop-color="#fbbf24" stop-opacity=".35"/>' +
            '<stop offset="100%" stop-color="#fbbf24" stop-opacity="0"/></linearGradient></defs>' +
            grid + area + line + dot + '</svg>';
    }
    function cpuDraw() {
        var box = document.getElementById('cpuChart');
        if (!box) return;
        var lb = document.getElementById('cpuNow');
        var txt = CPU_HISTORY.length ? Math.round(CPU_HISTORY[CPU_HISTORY.length-1]) + '%' : '--';
        if (lb) lb.textContent = txt;
        var g = cpuGeom();
        if (!g) { box.innerHTML = cpuSvg(); return; }
        // 复用已有SVG节点，只更新几何属性 → CSS transition 才能产生平滑动画
        var svg = box.firstChild;
        if (svg && svg.tagName && svg.tagName.toLowerCase() === 'svg' && g.d) {
            var ln = svg.querySelector ? svg.querySelector('.line') : null;
            var ar = svg.querySelector ? svg.querySelector('.area') : null;
            var dt = svg.querySelector ? svg.querySelector('.dot') : null;
            if (ln) ln.setAttribute('d', g.d);
            if (ar) ar.setAttribute('d', g.d + ' L ' + CPU_W + ',' + CPU_H + ' L 0,' + CPU_H + ' Z');
            if (dt) { dt.setAttribute('cx', g.lx.toFixed(1)); dt.setAttribute('cy', g.ly.toFixed(1)); }
        } else {
            box.innerHTML = cpuSvg();
        }
    }

    /* 这些页面上有「用户填了但还没提交」的控件（输入框、下拉、频段勾选方块）。
       后台刷新回来触发重绘会把它们冲掉：锁定页实测每约 5 秒被清一次勾选，
       表现就是「勾好频段、还没点锁定，方块自己就灭了」，也就是用户说的
       「锁频功能没法用」。所以这些页面只更新顶部统计卡，绝不重绘正文。 */
    var NO_REPAINT = { lock: 1, sim: 1, wifi: 1, mac: 1, flow: 1, task: 1, dhcp: 1, wall: 1, debug: 1, sms: 1 };
    /* lock 页的邻区表由独立 2s 定时器维护、重绘会打断扫描，永久不自动重绘；
       其余原 NO_REPAINT 页改为「脏态保护」：用户正在输入/已改动控件时不重绘，
       没在编辑时只要有新数据就增量重绘——外部/后台数据变化不再要手动刷新。 */
    var NEVER_AUTO_REPAINT = { lock: 1 };
    var PAGE_DIRTY = {};
    var PAINTED_REV = {};
    /* ★ 2026-12-18 上一次成功拉取的快照。
       **只对 SIM 类数据兜底**（用户明确要求：SIM 卡信息可以显示旧数据）。
       其余数据（网络信息/状态/系统）**绝不保留旧值** —— 用户要求"网络信息的数据
       都不要显示旧数据"，宁可显示空/刷新中，也不要把过期值当当前值误导人。 */
    var LAST_GOOD = {};
    /* 允许失败时保留旧值的路径白名单（只放 SIM 相关） */
    var STALE_OK = { 'api/get/sim': 1 };
    function pageEditing() {
        if (PAGE_DIRTY[current]) return true;
        var a = document.activeElement;
        if (a && a !== document.body && $('#view') && $('#view').contains(a)) {
            var tg = (a.tagName || '').toLowerCase();
            if (tg === 'input' || tg === 'textarea' || tg === 'select') return true;
        }
        return false;
    }

    /* 后台刷新落地后重绘当前页。60ms 内的多次刷新合并成一次；
       注意不能走 refreshPage()——那会把视图重置成「正在加载…」闪一下。
       统计卡一直挂在顶部、不受 NO_REPAINT 保护，所以每路数据回来都要顺带刷一次：
       get() 返回的是「上一次的缓存」，不在这里刷的话统计卡永远比真实数据慢一拍。 */
    function repaintSoon() {
        if (REPAINT_T) return;
        REPAINT_T = setTimeout(function () {
            REPAINT_T = null;
            paintStats();
            if (NEVER_AUTO_REPAINT[current]) return;
            if (NO_REPAINT[current]) {
                if (pageEditing()) return;
                /* 原 NO_REPAINT 页只在数据真变了时重绘（节流 + 不空刷） */
                if (PAINTED_REV[current] === DATA_REV) return;
            }
            PAINTED_REV[current] = DATA_REV;
            pageOf(current).render();
        }, 60);
    }

    /* ==================== 无闪动刷新 ==================== */
    /* 页面 render() 和顶部统计卡都是「拼 HTML → 赋值 innerHTML」。整块替换会让
       每次自动刷新都重建视图：页面闪一下、滚动回顶、正在填的输入框失焦。
       这里把 #view / #stats 的 innerHTML 赋值接管成增量更新——结构一致时只改
       变化的文本节点和属性；结构不一致（换页、首次渲染、加载占位）退回整块替换。 */
    var _setHTML = null;   // Element.prototype 上原始的 innerHTML setter

    /* 属性按新 HTML 对齐：class 的 on/off、button 的 disabled、data-* 都会变 */
    function syncAttr(x, y) {
        var i, n;
        for (i = x.attributes.length - 1; i >= 0; i--) {
            n = x.attributes[i].name;
            if (!y.hasAttribute(n)) x.removeAttribute(n);
        }
        for (i = 0; i < y.attributes.length; i++) {
            n = y.attributes[i].name;
            if (x.getAttribute(n) !== y.attributes[i].value) x.setAttribute(n, y.attributes[i].value);
        }
    }

    /* 结构一致返回 true（就地更新）；不一致返回 false，由调用方整块替换 */
    function patchNode(a, b) {
        if (!a || !b || a.nodeType !== b.nodeType) return false;
        if (a.nodeType === 3) {                       // 文本节点
            if (a.nodeValue !== b.nodeValue) {
                a.nodeValue = b.nodeValue;
                /* 顶部统计卡的数值真变了：闪一下引起注意（仅 .stat 内的 .v，
                   卡片正文里的数值不闪，避免满屏乱动）。 */
                var _pn = a.parentNode;
                if (_pn && _pn.classList && _pn.classList.contains('v') &&
                    _pn.closest && _pn.closest('.stat')) flashVal(_pn);
            }
            return true;
        }
        if (a.nodeType !== 1) return true;            // 注释等其它节点不动
        if (a.tagName !== b.tagName) return false;
        /* 输入框整体不动：后台刷新重写 value 会打断正在输入、导致输入框失焦。
           下拉框只同步选中项——保存信道/带宽后要立刻反映到下拉上（选项集变了就整块换）。 */
        if (a.tagName === 'SELECT') {
            if (a.children.length !== b.children.length) return false;
            syncAttr(a, b);
            if (a.value !== b.value) { try { a.value = b.value; } catch (e) {} }
            return true;
        }
        if (a.tagName === 'INPUT' || a.tagName === 'TEXTAREA') {
            /* 输入框：用户正在输入 / 当前页有未提交改动时绝不覆盖（防止打断输入、
               冲掉勾选）；其余时候同步新值，否则外部/后台数据变化后输入框会一直
               显示上一拍的旧值，必须手动刷新页面才变。 */
            if (a !== document.activeElement && !PAGE_DIRTY[current]) {
                var ty = (a.getAttribute('type') || '').toLowerCase();
                if (a.tagName === 'TEXTAREA') {
                    if (a.value !== b.value) a.value = b.value;
                } else if (ty === 'checkbox' || ty === 'radio') {
                    if (a.checked !== b.checked) a.checked = b.checked;
                } else if (ty !== 'file') {
                    if (a.value !== b.value) a.value = b.value;
                }
            }
            return true;
        }
        syncAttr(a, b);
        var ac = a.childNodes, bc = b.childNodes;
        if (ac.length !== bc.length) return false;
        for (var i = 0; i < ac.length; i++) {
            var x = ac[i], y = bc[i];
            if (!x || !y || x.nodeType !== y.nodeType) return false;
            /* 注意用 cloneNode：直接把 y 搬过来会把它从临时树里摘掉，
               后面 bc[i] 就成了 undefined，整个遍历会崩在半路。 */
            if (!patchNode(x, y)) a.replaceChild(y.cloneNode(true), x);
        }
        return true;
    }

    function patchInto(el, html) {
        var tmp = document.createElement('div');
        tmp.innerHTML = html;
        try {
            /* 保存后短窗口内强制整块重画：增量更新对 <select>/<input> 是跳过不动的，
               保存完下拉框仍停在旧值，用户以为「点了保存没反应」。整块重画等效于
               用户手动点了一次刷新。 */
            if (el.id === 'view' && HARD_RENDER) { HARD_RENDER = false; _setHTML.call(el, html); return; }
            if (tmp.children.length !== el.children.length) { _setHTML.call(el, html); return; }
            for (var i = 0; i < el.children.length; i++) {
                if (!patchNode(el.children[i], tmp.children[i])) { _setHTML.call(el, html); return; }
            }
        } catch (e) {
            /* 增量更新出任何意外都退回整块替换，不能因为一次失败就整页不刷新 */
            _setHTML.call(el, html);
        }
    }

    /* 给容器盖上自己的 innerHTML 访问器，让它内部的赋值自动走增量更新。
       环境不支持 defineProperty 时保持原样（退化成整块替换，功能不受影响）。 */
    function installSoft(el) {
        var d = Object.getOwnPropertyDescriptor(Element.prototype, 'innerHTML');
        if (!d || !d.set || !d.get) return;
        _setHTML = d.set;
        Object.defineProperty(el, 'innerHTML', {
            configurable: true,
            get: d.get,
            set: function (h) { patchInto(el, h); }
        });
    }

    /* 2026-12-14: 加代际标记 —— dropCache() 后仍在飞的旧请求落地时不能污染新缓存。
       旧实现只清 CACHE 不清 INFLIGHT：写操作（如改 WiFi）后旧 GET 可能还在飞，
       落地时把操作前的旧数据写回，页面闪回旧值。 */
    var CACHE_GEN = 0;
    function fetchFresh(path) {
        if (!INFLIGHT[path]) {
            var _gen = CACHE_GEN;
            INFLIGHT[path] = api(path).then(function (d) {
                delete INFLIGHT[path];
                if (_gen === CACHE_GEN) {
                    var _old = CACHE[path];
                    try {
                        if (!_old || JSON.stringify(_old.d) !== JSON.stringify(d)) DATA_REV++;
                    } catch (e) { DATA_REV++; }
                    CACHE[path] = { t: Date.now(), d: d };
                }
                return d;
            }, function (e) {
                delete INFLIGHT[path];
                throw e;
            });
        }
        return INFLIGHT[path];
    }
    function get(path) {
        if (NO_CACHE[path]) return fetchFresh(path);
        var c = CACHE[path];
        if (!c) {
            /* ★★ 2026-12-18 修「切网络模式后 SIM 卡不显示」+ 用户明确的数据新鲜度要求：
               老机是**单 AT 槽**，切档时会做 CFUN 复位/重新搜网，这段窗口里
               api/get/sim 要串十几条 AT，容易超时失败。原来 dropCache() 之后
               get() 发现没缓存就直接 fetchFresh，**失败时 Promise 拒绝 →
               渲染拿不到数据 → 整块 SIM 区域变空白**，用户看到的就是"卡不显示"。

               ★ 用户 2026-12-18 明确区分：
                 · **SIM 卡信息**：允许显示旧数据（兜底，避免空白）→ STALE_OK
                 · **网络信息等其它数据**：**一律不得显示旧数据**，失败就是失败，
                   让界面走"刷新中/--"，绝不把上一拍的过期值冒充当前值。
            */
            var keep = STALE_OK[path] ? LAST_GOOD[path] : null;
            return fetchFresh(path).then(function (d) {
                LAST_GOOD[path] = d;
                return d;
            }, function (e) {
                if (keep) return keep;
                throw e;
            });
        }
        // 有缓存就先返回，页面立刻能画出来；过期了再顺手在后台拉一次
        if (Date.now() - c.t >= (TTL[path] || 15000) && !REPAINT_T) {
            fetchFresh(path).then(function (d) {
                LAST_GOOD[path] = d;
                repaintSoon();
            }, function () {});
        }
        return Promise.resolve(c.d);
    }

    function dropCache() {
        CACHE = {};
        CACHE_GEN++;        // 作废所有在飞请求：它们落地时不会写回新缓存
        INFLIGHT = {};      // 允许新请求立即发起
    }

    /* 写接口一律清缓存：切卡/改串/开关热点/锁频/AT 指令都会改变读接口的结果，
       不清的话切回页面还会看到操作前的旧值 */
    function post(path, obj) {
        return api(path, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify(obj || {})
        }).then(function (d) {
            dropCache();
            PAGE_DIRTY[current] = false;   /* 提交成功：解除脏态，允许后台重绘 */
            /* ★ 2026-12-18 修「切网络模式后 SIM 卡不显示」：
               之前这里写的是 `S.sim = {}; S.net = {};` 再 repaintSoon()。
               repaintSoon 只有 60ms 延迟，而新的 api/get/sim 要串十几条 AT（实测 ~3s），
               所以重绘时 S.sim 还是空对象 —— 面板直接画出两张空卡槽，
               用户看到的就是「SIM 卡信息不见了」。（后端数据其实是好的，实测 16 次采样全正常。）
               ★ 正确做法：**保留旧快照**，只清 HTTP 缓存并触发重新拉取；
                 新数据落地后 refreshSrc 里的 repaintSoon 会自然重绘成新值。
                 这样过渡期间显示的是上一拍的完整数据（略旧但不会空白）。
               ★ 特别注意不能置空对象：paintSim 用 S.sim||{} 兜底，空对象照样渲染空卡槽。 */
            setTimeout(function () { tickPage(); }, 0);
            return d;
        });
    }
    /* 修改类：Data.ok=false 视为失败，成功弹提示 */
    function act(path, obj, silent) {
        return post(path, obj).then(function (d) {
            if (d && d.ok === false) throw new Error((d && d.msg) || '操作失败');
            if (!silent) toast((d && d.msg) || '操作成功', 'ok');
            return d;
        });
    }
    /* 点击 → 执行 → 出错弹提示（不再用全屏遮罩，避免「正在读取」挡住页面） */
    function run(fn) {
        return Promise.resolve().then(fn)
            .catch(function (e) { toast(e.message || String(e), 'err'); });
    }

    /* ==================== 图标 ==================== */

    var ICO = {
        device: '<rect x="6" y="2.5" width="12" height="19" rx="2.5"/><path d="M10 18.5h4"/><path d="M9 5.5h6"/>',
        sim: '<path d="M5 3.5h9l5 5V20a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V4.5a1 1 0 0 1 1-1z"/><path d="M9 12h6v6H9z"/><path d="M12 12v6M9 15h6"/>',
        globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c2.6 2.4 4 5.6 4 9s-1.4 6.6-4 9c-2.6-2.4-4-5.6-4-9s1.4-6.6 4-9z"/>',
        lock: '<rect x="4" y="10" width="16" height="11" rx="2"/><path d="M8 10V7a4 4 0 0 1 8 0v3"/><path d="M12 14v3"/>',
        wifi: '<path d="M2.5 9a15 15 0 0 1 19 0M5.5 12.5a10.5 10.5 0 0 1 13 0M8.5 16a6 6 0 0 1 7 0"/><circle cx="12" cy="19.5" r="1" fill="currentColor" stroke="none"/>',
        shield: '<path d="M12 2.5 20 5.5v6c0 4.8-3.3 8.9-8 10.5-4.7-1.6-8-5.7-8-10.5v-6z"/><path d="m9 12 2 2 4-4"/>',
        flow: '<path d="M4 7h11M11 4l3 3-3 3M20 17H9M13 14l-3 3 3 3"/>',
        clock: '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3.5 2"/>',
        router: '<rect x="3" y="14" width="18" height="8" rx="2"/><path d="M7 21v2M17 21v2M12 14V9"/><circle cx="12" cy="6" r="2"/><path d="M7.5 9.5a6 6 0 0 1 9 0"/>',
        image: '<rect x="3" y="3" width="18" height="18" rx="2.5"/><circle cx="8.5" cy="8.5" r="1.8"/><path d="m3 17 5-5 4 4 3-3 6 6"/>',
        code: '<path d="m8.5 7-5 5 5 5M15.5 7l5 5-5 5M14 4l-4 16"/>',
        power: '<path d="M12 2.5v9"/><path d="M6.8 5.8a9 9 0 1 0 10.4 0"/>',
        speed: '<path d="M4.5 18a9 9 0 1 1 15 0"/><path d="M12 13l4-4"/><circle cx="12" cy="14" r="1.4" fill="currentColor" stroke="none"/><path d="M3 18h2M19 18h2"/>',
        signal: '<path d="M3 20v-3M8 20v-6M13 20v-9M18 20V6"/><path d="M21 20H2"/>',
        temp: '<path d="M10 13.5V5a2 2 0 0 1 4 0v8.5a4.5 4.5 0 1 1-4 0z"/><path d="M12 9v7"/>',
        batt: '<rect x="2" y="7" width="17" height="10" rx="2"/><path d="M22 10.5v3"/><path d="M5 10v4M8 10v4M11 10v4"/>',
        star: '<path d="m12 3 2.8 5.7 6.2.9-4.5 4.4 1.1 6.2-5.6-3-5.6 3 1.1-6.2L3 9.6l6.2-.9z"/>',
        gear: '<circle cx="12" cy="12" r="3.2"/><path d="M12 2.5v2.2M12 19.3v2.2M4.2 7l1.9 1.1M17.9 15.9l1.9 1.1M4.2 17l1.9-1.1M17.9 8.1l1.9-1.1"/><path d="M9.5 3.2 12 4.7l2.5-1.5M9.5 20.8 12 19.3l2.5 1.5"/>',
        chip: '<rect x="6" y="6" width="12" height="12" rx="2"/><rect x="9.5" y="9.5" width="5" height="5" rx="0.7"/><path d="M9 2v4M15 2v4M9 18v4M15 18v4M2 9h4M2 15h4M18 9h4M18 15h4"/>',
        trash: '<path d="M4 7h16M9 7V4.5h6V7M6 7l1 13h10l1-13"/><path d="M10 11v5M14 11v5"/>',
        plus: '<path d="M12 5v14M5 12h14"/>',
        refresh: '<path d="M20 11a8 8 0 1 0-2.3 6.7"/><path d="M20 4v7h-7"/>',
        upload: '<path d="M12 16V4m0 0L7.5 8.5M12 4l4.5 4.5"/><path d="M4 15v4a1 1 0 0 0 1 1h14a1 1 0 0 0 1-1v-4"/>',
        check: '<path d="m4 12.5 5 5L20 6.5"/>',
        close: '<path d="M6 6l12 12M18 6 6 18"/>',
        play: '<path d="M8 5.5v13l10-6.5z"/>',
        sms: '<path d="M20.5 11.5c0 4.7-3.8 8.5-8.5 8.5-1 0-2-.1-2.9-.4L4 21l1.4-4.6A8.5 8.5 0 0 1 12 3c4.7 0 8.5 3.8 8.5 8.5z"/><path d="M8.5 11.5h7"/>',
        cloud: '<path d="M7 18a4 4 0 0 1-.4-8A6 6 0 0 1 18 11a3.5 3.5 0 0 1 .5 7H7z"/><path d="M12 12v6m0 0-2.2-2.2M12 18l2.2-2.2"/>'
    };
    function ico(n) {
        return '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" ' +
            'stroke-linecap="round" stroke-linejoin="round">' + (ICO[n] || ICO.device) + '</svg>';
    }

    /* ==================== 片段构造 ==================== */

    function rows(list) {
        return '<div class="rows">' + list.map(function (r) {
            // 第 4 项存在表示该行要加一条强度条（RSRP/RSRQ/SINR 用）。条形在标签和数值之间，
            // 数值保持右对齐，条占中间剩余空间。
            var sig = (r.length > 3 && r[3] != null)
                ? '<span class="sigbar ' + sigBarCls(r[3]) + '"><i style="width:' + r[3] + '%"></i></span>'
                : '';
            return '<div class="row"><span class="k">' + esc(r[0]) + '</span>' + sig +
                '<span class="v' + (r[2] ? ' ' + r[2] : '') + '">' + (r[1] == null ? '--' : r[1]) + '</span></div>';
        }).join('') + '</div>';
    }

    function card(o) {
        return '<section class="card' + (o.grad ? ' ' + o.grad : '') + '">' +
            '<header><div class="ico ' + (o.color || 'c-blue') + '">' + ico(o.icon) + '</div>' +
            '<div><h3>' + esc(o.title) + '</h3>' + (o.sub ? '<p>' + esc(o.sub) + '</p>' : '') + '</div>' +
            (o.right ? '<div class="hright">' + o.right + '</div>' : '') +
            '</header><div class="body">' + (o.body || '') + '</div></section>';
    }

    function field(label, ctl) {
        return '<div class="field"><label>' + esc(label) + '</label><div class="ctl">' + ctl + '</div></div>';
    }

    function sw(id, on, dis) {
        return '<div class="sw' + (on ? ' on' : '') + (dis ? ' dis' : '') + '" data-sw="' + id + '"></div>';
    }

    function tag(text, kind) { return '<span class="tag ' + (kind || 'gray') + '">' + esc(text) + '</span>'; }
    /* 号码格式化：AT+CNUM 在卡里存的是带国家码的串（实测槽2 回 8615736130633，
       部分卡会带 + 号）。国内 11 位手机号去掉 +86/86 前缀再显示，避免面板上一串
       13 位数字看着像 ICCID。非国内手机号形态（座机、国际号）原样返回，不做裁切。 */
    function fmtPhone(p) {
        var s = String(p || '').replace(/[^0-9+]/g, '');
        var t = s.replace(/^\+?86/, '');
        if (t.length === 11 && t.charAt(0) === '1') return t;
        return s;
    }
    function empty(msg) { return '<div class="empty">' + esc(msg || '暂无数据') + '</div>'; }
    function alertBox(msg, kind) { return '<div class="alert' + (kind ? ' ' + kind : '') + '">' + msg + '</div>'; }
    /* 星期显示：后端 days 是 * 或 1-7 逗号列表（1=周一..7=周日）。
       折叠成「每天 / 工作日 / 周一、周三、周五」这类中文短串，列表里一眼能看清。 */
    var WEEK_CN = { '1': '周一', '2': '周二', '3': '周三', '4': '周四', '5': '周五', '6': '周六', '7': '周日' };
    function fmtDays(d) {
        var s = String(d || '*');
        if (s === '*' || s === '1,2,3,4,5,6,7') return '每天';
        if (s === '1,2,3,4,5') return '工作日';
        return s.split(',').map(function (n) { return WEEK_CN[n] || n; }).join('、');
    }
    /* 星期选择器：7 个可点 chip（周一..周日），默认全选=每天。
       onchange 只切父级 .on 类做视觉反馈，读取时直接查 :checked。 */
    function dayPicker() {
        var labels = ['一', '二', '三', '四', '五', '六', '日'];
        var html = '<div class="daypick" id="tkDays">';
        for (var i = 1; i <= 7; i++) {
            html += '<label class="daychip on"><input type="checkbox" value="' + i + '" checked' +
                ' onchange="this.parentNode.classList.toggle(\'on\',this.checked)">' + labels[i - 1] + '</label>';
        }
        html += '</div>';
        return html;
    }

    /* ==================== 全局状态 ==================== */

    var S = { state: null, sys: null, sim: null, net: null, wifi: null, sms: null, smsErr: null };

    /* lte_nr = NSA/ENDC 双连接（LTE 锚点 + NR 载波同时在线），由后端按 act=13 且
       确实有 NR 在线时下发；nr5g = 纯 5G SA（act=11）；lte = 纯 4G（act=7/10） */
    var TECH = { lte: '4G LTE', nr5g: '5G NR', nr: '5G NR', lte_nr: '4G+5G', umts: '3G', gsm: '2G' };
    /* 只留 4 档。码值说明：
       131 = NR 5G/LTE auto（SA/NSA + LTE 自动选网，对应「自动」）
             —— 这才是出厂/开机脚本(v510_startup_shell.sh at+sptestmode=131,3)
                写进去的「真·自动」档，与开机状态一致，不会一开机就被覆盖。
       128 = SA only（对应「仅 5G」）
       900 = 哨兵值，走 ofono TechnologyPreference 的 "NSA only"（码表里没有 NSA 专属档）
       3   = TD-LTE&FDD LTE 双模（对应「仅 4G」）
       原来「自动」用过 255 和 134：255 本机 modem 直接返回 error（写不进去）；
       134(NR 5G/LTE/GSM/WCDMA auto) 是更宽松的全制式档，与开机强制写入的 131 冲突
       （开机后被 131 覆盖、界面显示的档位对不上），故「自动」统一改用 131。 */
    var NSA_ONLY = 900;
    /* 注册状态 → 文案 + 徽章色。取值见 27.007（+CREG/+CEREG 的 <stat> 同义）：
       0 未注册（且未在搜）、1 已注册（本地）、2 未注册但在搜网、3 注册被拒、
       4 未知、5 已注册（漫游）。
       ★ 展锐固件在 5G SA 下 +CREG 会回**非标准 8**（SA 没有 CS 域），所以面板
         状态必须用后端 PsReg（来自 +CEREG），不要用 Reg（来自 +CREG）。 */
    var REG_MAP = {
        '0': ['未注册', 'gray'],
        '1': ['已注册', 'green'],
        '2': ['搜索中', 'orange'],
        '3': ['被拒绝', 'red'],
        '4': ['未知', 'gray'],
        '5': ['已注册·漫游', 'blue']
    };
    var NETMODES = [
        [131, '自动'],
        [128, '仅5G'],
        [NSA_ONLY, '仅NSA'],
        [3, '仅4G']
    ];
    /* 档位描述：SIM 页「模式描述」行用，与 NETMODES 一一对应 */
    var NM_DESC = {
        '131': '自动选网（5G+4G，SA/NSA 自动）',
        '128': '仅 5G SA 组网',
        '900': '仅 5G NSA 组网（4G 锚点 + 5G）',
        '3': '仅 4G LTE 双模（TD-LTE + FDD-LTE）'
    };
    var TASK_TYPES = { shutdown: '定时关机', reboot: '定时重启', report: '流量上报', cmd: '自定义指令' };
    var LTE_LABEL = {
        TDD_41: 'B41', TDD_40: 'B40', TDD_39: 'B39', TDD_38: 'B38', TDD_34: 'B34',
        FDD_28: 'B28', FDD_20: 'B20', FDD_08: 'B8', FDD_07: 'B7', FDD_05: 'B5',
        FDD_03: 'B3', FDD_02: 'B2', FDD_01: 'B1'
    };
    var NR_LABEL = { N01: 'N1', N05: 'N5', N08: 'N8', N28: 'N28', N41: 'N41', N77: 'N77', N78: 'N78', N79: 'N79' };

    function techName(t) { return TECH[String(t || '').toLowerCase()] || (t || '--'); }

    function simSlot(n) {
        if (!S.sim || !S.sim.Slots) return null;
        for (var i = 0; i < S.sim.Slots.length; i++) {
            if (Number(S.sim.Slots[i].Slot) === Number(n)) return S.sim.Slots[i];
        }
        return null;
    }
    function hasBattery() {
        if (!S.state || !S.state.power) return false;
        var p = S.state.power;
        return (Number(p.capacity) > 0) || !!p.status;
    }

    /* 内核 /sys/class/power_supply/battery/status 原文 -> 中文 */
    function chgText(s) {
        switch (String(s || '')) {
            case 'Charging': return '充电中';
            case 'Full': return '已充满';
            case 'Discharging': return '放电中';
            case 'Not charging': return '未充电';
            case 'Unknown': return '未知';
            case '': return '--';
            default: return esc(s);
        }
    }

    /* 信号参数 → 条形长度（0~100）。只做「一眼看出强弱」的直观映射，不是精确刻度，
       区间参考 3GPP 常规取值：
         RSRP -120dBm 以下基本不可用 → 0%，-80dBm 及以上 → 100%
         RSRQ -20dB 最差 → 0%，-5dB 最好 → 100%
         SINR -20dB 最差 → 0%，+30dB 最好 → 100% */
    function sigBarPct(kind, v) {
        var n = Number(v);
        if (isNaN(n)) return null;
        var p;
        if (kind === 'rsrp') p = (n + 120) * 100 / 40;
        else if (kind === 'rsrq') p = (n + 20) * 100 / 15;
        else p = (n + 20) * 100 / 50;
        if (p < 0) p = 0;
        if (p > 100) p = 100;
        return Math.round(p);
    }
    /* 条形配色：≥60% 绿（好）、≥30% 橙（一般）、其余红（差） */
    function sigBarCls(p) { return p >= 60 ? 'g' : (p >= 30 ? 'a' : 'r'); }

    /* 首页「网络信息」卡：固定 5 行——网络类型 / 频段 BAND / 小区标识 PCI /
       频道编号 ARFCN / 信号强度 RSRP。NSA 时左右两条腿（4G 锚点 + 5G NR）并列。
       5G 侧数据来自 ServingCell（AT+SPENGMD=0,14,2）；4G 锚点参数在本机固件
       读不到（Anchor 暂为 null），对应位置显示 '--'，不编造。 */
    var NR_BAND_CODE = {
        '1': 'N1', '3': 'N3', '5': 'N5', '8': 'N8', '28': 'N28',
        '41': 'N41', '77': 'N77', '78': 'N78', '79': 'N79'
    };

    /* 取有效的 5G 服务小区：无 NR 时 14,2 全 0（Band/Arfcn 都是 0），那种不算 */
    function nrCell(net) {
        net = net || {};
        var sc = net.ServingCell;
        if (sc && String(sc.Network) === '5G' && Number(sc.Arfcn) > 0) return sc;
        return null;
    }

    /* 4 格信号：pct -> 亮几格（≥80/55/30/其余）。未激活的腿整组变灰 */
    function sigLevel(pct) {
        pct = Number(pct) || 0;
        if (pct >= 80) return 4;
        if (pct >= 55) return 3;
        if (pct >= 30) return 2;
        return 1;
    }
    function barsHtml(level, active) {
        var h = '';
        for (var i = 1; i <= 4; i++) {
            h += '<i class="' + (active && i <= level ? 'on' : '') + '" style="height:' + (5 + i * 4) + 'px"></i>';
        }
        return '<span class="bars4">' + h + '</span>';
    }

    /* 多段值拼接：ENDC 时 'B3 + N41'，只有一侧有值就只显示那一侧，都没有 '--' */
    function joinParts(parts) {
        parts = parts.filter(function (p) { return !!p; });
        return parts.length ? parts.join(' + ') : '--';
    }

    function networkInfoHTML(net) {
        /* ★ 2026-12-18：网络信息**不允许显示旧数据**。拉取失败时 S.net 会被置 null，
           这里必须安全降级成全 '--'（而不是崩或回显上一拍的频段/小区）。
           用户明确要求：网络信息一律实时，宁可空也不要过期值。 */
        if (!net) net = {};
        var tech = String(net.Technology || '');
        /* 未注册时 modem 会残留上次的小区参数（act=11/13、Band41 等），后端已把
           Technology 置 unknown；前端同步把 BAND/PCI/ARFCN/RSRP 全部按未连接出，
           不再展示残值（2026-09-23 用户反馈"没插卡为什么还有频段"）。 */
        var notConn = (tech === 'unknown' || tech === '');
        if (notConn) { tech = ''; net.Anchor = null; net.ServingCell = null; }
        var anchor = net.Anchor || null;
        var sg = notConn ? {} : (net.Signal || {});
        var sc = nrCell(net);
        var isLTE = (tech === 'lte' || tech === 'lte_nr');
        // 后端 _tech_key 给出 lte_nr / nr5g 时已确认 NR 在线（act + NR 佐证），
        // 这里直接采信，不再看 14,2 —— 否则扫描偶发全 0 时 5G 腿会一闪一闪地变灰。
        var isNR = (tech === 'nr5g' || tech === 'lte_nr');

        /* 信号格百分比：4G 优先 CESQ 的真实 RSRP，没有才退回 CSQ 百分比；
           5G 优先 14,2 服务小区 RSRP，退回 CESQ 的 NR RSRP */
        var pct4 = isLTE
            ? (sg.Rsrp != null ? sigBarPct('rsrp', sg.Rsrp) : (sg.Percent || 0))
            : 0;
        var pct5 = 0;
        if (isNR) {
            if (sc) pct5 = sigBarPct('rsrp', sc.Rsrp);
            else if (sg.NrRsrp != null) pct5 = sigBarPct('rsrp', sg.NrRsrp);
        }

        function legHtml(rat, active, pct) {
            return '<span class="leg' + (active ? '' : ' off') + '">' +
                '<span class="rpill g' + rat + '">' + (rat === 4 ? '4G' : '5G') + '</span>' +
                barsHtml(active ? sigLevel(pct) : 0, active) + '</span>';
        }

        /* 右侧大制式胶囊 */
        var modeTxt, modeCls;
        if (tech === 'lte_nr')      { modeTxt = '5G-NSA'; modeCls = ''; }
        else if (tech === 'nr5g')   { modeTxt = '5G-SA'; modeCls = ''; }
        else if (tech === 'lte')    { modeTxt = '4G LTE'; modeCls = 'lte'; }
        else if (tech === 'umts')   { modeTxt = '3G'; modeCls = 'lte'; }
        else if (tech === 'gsm')    { modeTxt = '2G'; modeCls = 'lte'; }
        else                        { modeTxt = '未连接'; modeCls = 'gray'; }

        /* ★ 2026-12-20 修「莫名的 n98 频段」：modem 服务小区偶尔上报非法 Band 值
           （实测远程刷机后出现 98），原兜底 'N'+sc.Band 会把它当成真频段显示成 N98。
           只认已知频段表；未知值一律显示 '--'，不编造频段。 */
        var nrBand = sc ? (NR_BAND_CODE[String(sc.Band)] || '--') : '';
        var lteBand = (anchor && anchor.Band) ? anchor.Band : '';
        var nrArfcn = sc ? sc.Arfcn : '';
        var lteArfcn = (anchor && anchor.Arfcn) ? anchor.Arfcn : '';
        var nrPci = sc ? sc.Pci : '';
        var ltePci = (anchor && anchor.Pci) ? anchor.Pci : '';

        /* RSRP 真值全部来自 CESQ（fyapp 同源）：4G = Signal.Rsrp，5G = sc.Rsrp / Signal.NrRsrp。
           旧版用 CSQ 折算 dBm（CSQ42 -> -29）严重虚高，实测真值约 -98。 */
        var r4 = (sg.Rsrp != null) ? numOr(sg.Rsrp) : null;
        var r5 = trueRsrp(net);   /* 唯一真源，与顶部统计卡同源 */

        function rsrpItem(rat, active, val) {
            return '<span class="rsrp-item' + (active ? '' : ' off') + '">' +
                '<span class="rpill g' + rat + '">' + (rat === 4 ? '4G' : '5G') + '</span>' +
                (val == null ? '--' : val + ' dBm') + '</span>';
        }

        /* 只画当前在线的那一档制式：没有 5G 就不出现 5G 那一项，没有 4G 同理。
           原来两项都画、不在线的那项用 off 类压灰，用户还得自己分辨哪个是当前
           真在用的；现在直接不渲染，剩下的就是当前实际制式。 */
        var legsHtml = '';
        if (isLTE) legsHtml += legHtml(4, true, pct4);
        if (isNR) legsHtml += legHtml(5, true, pct5);

        var rsrpHtml = '';
        if (isLTE) rsrpHtml += rsrpItem(4, true, r4);
        if (isNR) rsrpHtml += rsrpItem(5, true, r5);
        /* 两档都没有（未连接）时给个占位，避免这一行空着 */
        if (!rsrpHtml) rsrpHtml = '--';

        return '<div class="ni">' +
            '<div class="row"><span class="k">网络类型</span>' +
            '<span class="legs">' + legsHtml + '</span>' +
            '<span class="mode-pill ' + modeCls + '">' + modeTxt + '</span></div>' +
            '<div class="row"><span class="k">频段 BAND</span><span class="rv">' +
                joinParts([lteBand, nrBand]) + '</span></div>' +
            '<div class="row"><span class="k">小区标识 PCI</span><span class="rv">' +
                joinParts([ltePci, nrPci]) + '</span></div>' +
            '<div class="row"><span class="k">频道编号 ARFCN</span><span class="rv">' +
                joinParts([lteArfcn, nrArfcn]) + '</span></div>' +
            '<div class="row"><span class="k">信号强度 RSRP</span><span class="rsrp-list">' +
                rsrpHtml + '</span></div>' +
            '</div>';
    }

    /* ==================== 数据加载 ==================== */
    /* ★★★ 2026-12-19 新增「固有数据 / 实时数据」分层（用户要求）。
       背景：state 接口里混着两类字段，刷新语义完全不同——
         · **固有数据**：host / device_id / imei  → 出厂就定死，一辈子不变；
         · **准固有**：uptime / pid / host       → 只在重启时变，几小时不变一次；
         · **实时数据**：signal / power / thermal / mem / net / hotspot /
                        traffic / clients / leds → 秒级在变。
       原来它们被一起塞进 S.state，每次都整块覆盖、整块重绘，导致：
         · 固有字段每 1s 跟着重算一遍（白比对）
         · 重绘时把没变的设备型号/IMEI 也重写 DOM（白重排）
       现在拆出来：固有字段只在**首次**或**显式强制刷新**时更新，其余时刻复用缓存，
       实时字段照常按 TTL 轮询。这样既少了无谓重绘，也让「哪些值是真在变」一目了然。 */
    var S_STATIC = { host: '', device_id: '', imei: '' };
    var S_STATIC_GOT = 0;          /* 1 = 已取过一次（之后不再跟实时数据刷新） */
    var STATIC_KEYS = ['host', 'device_id', 'imei'];

    function loadState(opt) {
        var forceStatic = opt && opt.forceStatic;
        return get('api/get/state').then(function (d) {
            /* 首次或强制刷新时把固有字段摘出来单独存一份 */
            if (!S_STATIC_GOT || forceStatic) {
                if (d) {
                    for (var i = 0; i < STATIC_KEYS.length; i++) {
                        var k = STATIC_KEYS[i];
                        if (d[k] !== undefined && d[k] !== null && d[k] !== '') S_STATIC[k] = d[k];
                    }
                    S_STATIC_GOT = 1;
                }
            }
            /* 实时字段照常整块替换（S.state 仍是「本拍快照」，
               需要固有值时用 stateStatic(k) 读，不要直接读 S.state.imei） */
            S.state = d;
        });
    }

    /* 读固有字段：优先用缓存（切页/重绘都不会抖），缓存没有才回退到本拍快照 */
    function stateStatic(k) {
        if (S_STATIC[k] !== undefined && S_STATIC[k] !== null && S_STATIC[k] !== '') return S_STATIC[k];
        return (S.state || {})[k];
    }

    function loadSys() {
        return get('api/get/sys').then(function (d) { S.sys = d; });
    }
    /* ★ 2026-12-18 SIM 卡信息：失败时保留上一次的值（用户允许显示旧数据，
       避免切档瞬间整块空白）。仅在确实有历史数据时才保留。 */
    function loadSim() {
        return get('api/get/sim').then(function (d) {
            if (d && d.Slots && d.Slots.length) S.sim = d;
        }, function () { /* 失败保持旧值（SIM 允许） */ });
    }
    /* ★★ 2026-12-18 网络信息：**失败时必须失效**，绝不显示旧数据。
       （用户明确要求："网络信息的数据都不要显示旧数据"）
       这里显式清空 S.net，让 paintNet 走"刷新中/--"分支，
       而不是把上一拍的 PLMN/频段/小区当当前值显示。 */
    function loadNet() {
        return get('api/get/network').then(function (d) {
            if (d) S.net = d;
        }, function () {
            S.net = null;      /* 网络信息不留旧值 */
        });
    }
    function loadWifi() { return get('api/wifi/info').then(function (d) { S.wifi = d; }); }

    /* ==================== 顶部统计卡 ==================== */

    function statCards() {
        var st = S.state || {}, sig = st.signal || {}, pw = st.power || {},
            th = st.thermal || {}, hs = st.hotspot || {}, nf = st.net || {},
            net = S.net || {}, ambr = net.Cgeqosrdp || {};

        var sim = simSlot(1), sim2 = simSlot(2);
        var simTxt = '--', simCls = 't-muted';
        if (sim || sim2) {
            var anyPresent = [sim, sim2].some(function (s) { return s && String(s.Present) === 'true'; });
            if (anyPresent) { simTxt = '已插卡'; simCls = 't-green'; }
            else if (sim || sim2) { simTxt = '未检测到'; simCls = 't-orange'; }
        }

        /* connman State 反映真实数据面(PDP/connman online)，实测准确：
           PDP未激活=0(未联网)、激活=2(已联网)。注册态 Reg.Status 只代表控制面，
           5G注册成功但PDP未激活时仍=1，不能用来判断联网——保持读 sig.connected。 */
        var conn = Number(sig.connected) || 0;
        var connTxt = conn === 2 ? '已联网' : (conn === 1 ? '已连接' : '未联网');
        var connCls = conn > 0 ? 't-green' : 't-red';

        /* ★ 2026-12-16：信号真值统一走 trueRsrp(net)，与网络信息卡同一函数。
           历史反复出 bug 的根因 = 两处各写一套优先级（曾出现顶-90/下-107），
           现在只有 trueRsrp 一个口径，改一次两处同步。 */
        var dbm = trueRsrp(net);
        if (dbm == null || dbm === '') dbm = sig.dbm !== '' && sig.dbm != null ? sig.dbm : (net.Signal && net.Signal.Dbm);
        /* 百分比也用实时 dbm 折算（-70满格 ~ -120无格），不用 state 残值 percent */
        var pct = null;
        if (dbm != null && dbm !== '') {
            var _d = Number(dbm);
            if (!isNaN(_d)) pct = Math.max(0, Math.min(100, Math.round((_d + 120) * 2)));
        }
        if (pct == null) pct = (net.Signal && net.Signal.Percent != null && net.Signal.Percent !== 'null') ? net.Signal.Percent : (sig.percent !== '' && sig.percent != null ? sig.percent : null);
        /* ★ 2026-12-16：无网络时 modem CESQ/CSQ 是残值(实测 CEREG=2,0 仍报 -113)，
           顶部不该显示。★ 2026-12-16 二次修：判据必须与网络信息卡 notConn 完全同源——
           只用 net.Technology (unknown/空)，绝不引入 state.reg。
           原因：WiFi6 新机 CEREG stat 可能是 8/2 等非 1/5 值但数据正常，
           旧版加 reg 判据把有网设备的信号误清成 "--"（用户实测反馈）。
           state.sh 后端仍会清残值，前端这层只兜底网络卡口径。 */
        var _techNow = String((net || {}).Technology || '');
        if (_techNow === 'unknown' || _techNow === '') {
            dbm = null; pct = null;
        }

        var hsUp = !!hs.ap_up;
        var cap = Number(pw.capacity) || 0;

        return [
            { k: 'SIM状态', v: simTxt, cls: simCls, icon: 'sim', color: 'c-blue' },
            { k: '联网状态', v: connTxt, cls: connCls, icon: 'globe', color: 'c-green' },
            {
                k: 'QCI等级', icon: 'star', color: 'c-purple',
                v: ambr.Qci ? ('QCI ' + ambr.Qci) : '--', cls: ambr.Qci ? '' : 't-muted'
            },
            {
                k: '签约速率', icon: 'speed', color: 'c-cyan',
                v: ambr.DL ? ('<span class="t-blue">' + Math.round(ambr.DL / 1000) + '</span>' +
                    '<small>↓</small> ' + Math.round((ambr.UL || 0) / 1000)) : '--',
                cls: ambr.DL ? '' : 't-muted'
            },
            {
                k: '信号强度', icon: 'signal', color: 'c-purple',
                v: (dbm != null && dbm !== '' ? dbm + ' dBm'
                    : (pct ? pct + '%' : '--')),
                cls: ''
            },
            { k: '设备温度', v: (th.soc_c != null ? th.soc_c + '℃' : '--'), cls: 't-orange', icon: 'temp', color: 'c-orange' },
            { k: 'WiFi状态', v: hsUp ? '已开启' : '已关闭', cls: hsUp ? 't-green' : 't-muted', icon: 'wifi', color: 'c-orange' },
            {
                k: '电池电量', v: hasBattery() ? (cap + '%') : '无电池',
                cls: hasBattery() ? (cap < 20 ? 't-red' : 't-green') : 't-muted',
                icon: 'batt', color: 'c-green'
            }
        ].map(function (c) {
            return '<div class="stat hl">' +
                '<div class="ico ' + c.color + '">' + ico(c.icon) + '</div>' +
                '<div class="txt"><div class="k">' + esc(c.k) + '</div>' +
                '<div class="v ' + (c.cls || '') + '">' + (c.v == null ? '--' : c.v) + '</div></div></div>';
        }).join('');
    }

    function paintStats() { $('#stats').innerHTML = statCards(); }

    /* ==================== 路由 / 外壳 ==================== */

    /* 侧边栏按使用频率/重要性排序（2026-12-15）：
       状态类(设备信息/SIM/WiFi) → 日常功能(短信/流量/锁频) → 配置类(MAC/DHCP/定时任务)
       → 高级项(APN/网络增强) → 个性化(壁纸) → 危险操作(改串) → 系统管理(末位) */
    var PAGES = [
        { id: 'home', name: '设备信息', icon: 'device', title: '设备监控', render: pageHome },
        { id: 'sim', name: 'sim•网络', icon: 'sim', title: 'SIM 与网络', render: pageSim },
        { id: 'wifi', name: 'WiFi管理', icon: 'wifi', title: 'WiFi 管理', render: pageWifi },
        { id: 'sms', name: '短信', icon: 'sms', title: '短信', render: pageSms },
        { id: 'flow', name: '流量管理', icon: 'flow', title: '流量管理', render: pageFlow },
        { id: 'lock', name: '锁定网络', icon: 'lock', title: '网络锁定', render: pageLock },
        { id: 'mac', name: 'MAC过滤', icon: 'shield', title: 'MAC 地址过滤', render: pageMac },
        { id: 'dhcp', name: 'DHCP设置', icon: 'router', title: 'DHCP 设置', render: pageDhcp },
        { id: 'task', name: '定时任务', icon: 'clock', title: '定时任务', render: pageTask },
        { id: 'apn', name: 'APN设置', icon: 'sim', title: 'APN 设置', render: pageApn },
        { id: 'netenh', name: '网络增强', icon: 'globe', title: '网络增强', render: pageNetenh },
        { id: 'ttyd', name: 'Web终端', icon: 'code', title: 'Web 终端', render: pageTtyd },
        { id: 'wall', name: '壁纸', icon: 'image', title: '壁纸', render: pageWall },
        { id: 'debug', name: '改串•调试', icon: 'code', title: '改串与调试', render: pageDebug },
        { id: 'sys', name: '系统•管理', icon: 'power', title: '系统管理', render: pageSys }
    ];

    function pageOf(id) {
        for (var i = 0; i < PAGES.length; i++) if (PAGES[i].id === id) return PAGES[i];
        return PAGES[0];
    }

    /* 切页竞态守卫：每个页面的数据都是异步加载的（设备慢，0.2~1s 才回来）。
       如果加载期间用户切到了别的页，慢加载落地时不能还画——旧页面内容会
       整块盖掉新页面（实测：首页慢加载未回时切到 WiFi 页，首页内容把
       WiFi 页盖掉，表现为「切过去了但内容不对/开关找不到」）。
       用法：.then(paintIf('页面id', paint函数))。
       ⚠ 参数必须原样透传：paintLock/paintDhcp 等函数的入参就是接口数据，
          包一层丢掉 arguments 会让它们收到 undefined 直接抛 TypeError
          （v1.2.6 踩过：锁频页卡在「正在加载…」，报错被 run() 吞进 toast）。 */
    function paintIf(page, fn) {
        return function () { if (current === page) fn.apply(null, arguments); };
    }

    function buildNav() {
        $('#nav').innerHTML = PAGES.map(function (p) {
            return '<div class="nav-item" data-page="' + p.id + '">' + ico(p.icon) +
                '<span>' + esc(p.name) + '</span></div>';
        }).join('');
    }

    var current = '';

    function go(id, force) {
        var p = pageOf(id);
        stopCellAuto();   // 切走锁定页先停邻区自动扫描
        if (!force && current === p.id) { refreshPage(); return; }
        clearAfterTimers();
        current = p.id;
        PAGE_DIRTY[p.id] = false;
        PAINTED_REV[p.id] = DATA_REV;
        if (location.hash !== '#' + p.id) location.hash = p.id;
        $$('.nav-item').forEach(function (n) {
            n.classList.toggle('on', n.getAttribute('data-page') === p.id);
        });
        var _t = $('#pageTitle');
        _t.innerHTML = esc(p.title);
        /* 页标题滑入动画：类名摘掉→强制回流→再挂上，同一节点才能重播
           （直接 addClass 在类已存在时不会重新触发动画）。 */
        _t.classList.remove('tin'); void _t.offsetWidth; _t.classList.add('tin');
        document.title = p.title + ' - 设备监控';
        $('#view').innerHTML = '<div class="empty loading">正在加载…</div>';
        /* 手机端选完菜单就把抽屉收起来，否则点完还挡着内容要再点一次遮罩 */
        setMenu(false);
        p.render();
    }

    /* 手动刷新：先清缓存强制重取，否则点了刷新还是缓存里的旧数据 */
    function refreshPage() {
        stopCellAuto();
        clearAfterTimers();
        dropCache();
        /* ★ 2026-12-19：手动刷新时连固有数据一起重取（设备可能换了/重刷过） */
        S_STATIC_GOT = 0;
        PAGE_DIRTY[current] = false;
        PAINTED_REV[current] = DATA_REV;
        $('#view').innerHTML = '<div class="empty loading">正在加载…</div>';
        pageOf(current).render();
    }

    function onHash() {
        var id = (location.hash || '').replace(/^#/, '') || 'home';
        go(id, true);
    }

    /* ==================== 页 1：设备信息 ==================== */

    function pageHome() {
        return run(function () {
            // 先等快的三路（state/sys/wifi，毫秒级）落定就画首屏，别堵在 sim/network 的
            // 慢请求上——否则首屏要等最慢的一路才出来。
            return Promise.all([
                loadState().catch(function () {}),
                loadSys().catch(function () {}),
                loadWifi().catch(function () {})
            ]).then(function () {
                /* 快速三路落地也要校验：切走后来慢加载一样会盖掉新页面 */
                if (current !== 'home') return;
                paintHome();
                // 慢接口（sim 双卡 / network 扫描）改后台补量，画完再陆续刷新。
                loadSim().catch(function () {}).then(function () { if (current === 'home') paintHome(); });
                loadNet().catch(function () {}).then(function () { if (current === 'home') paintHome(); });
            });
        });
    }

    function paintHome() {
        var st = S.state || {}, sig = st.signal || {}, pw = st.power || {},
            th = st.thermal || {}, mem = st.mem || {}, nf = st.net || {},
            hs = st.hotspot || {}, sys = S.sys || {}, wf = S.wifi || {}, net = S.net || {};
        var s1 = simSlot(1) || {}, s2 = simSlot(2) || {};
        /* 当前ICCID 必须跟随活动卡槽（ActiveSlot）：原来固定优先卡槽1，
           只要卡槽1 有卡就永远显示卡槽1 的 ICCID，切到卡二后也不变
           （2026-09-27 用户反馈「切到卡二还是卡一的 ICCID」）。 */
        var actSlot = Number((S.sim || {}).ActiveSlot) || 0;
        var sAct = actSlot ? (simSlot(actSlot) || {}) : {};
        var curIccid = sAct.IccidLive || sAct.Iccid || '';
        /* 活动槽未定（无数据卡）时才退回原「任一槽有值即可」的兜底 */
        if (!curIccid && !actSlot) curIccid = s1.IccidLive || s1.Iccid || s2.IccidLive || s2.Iccid || '';

        // 运营商：优先用后端的 net.Operator.Name —— 它由 PLMN 映射成中文名（46000 → 中国移动），
        // 本机 AT+COPS? 只返回垃圾值。state.sh 的 sig.operator 是网络自报名（CMCC），
        // 两者不同源，中文名取不到时才退回它。
        var opName = (net.Operator && net.Operator.Name) || '';
        if (!opName || opName === '--') opName = sig.operator || '--';

        /* 当前 WiFi 频段（只显示当前值，不列 2.4G/5G 双频） */
        var wifiIs5g = String(hs.mode || wf.Mode || '').toUpperCase().indexOf('5G') >= 0;

        /* --- 设备信息 --- */
        var devRows = [
            ['设备名称', 'SZ50'],
            ['WiFi名称', esc(hs.ssid || wf.Ssid || '--')],
            ['WiFi密码', esc(hs.passphrase || wf.Pass || '--'), 'mono'],
            ['WiFi 频段', esc(wifiIs5g ? '5G' : '2.4G')],
            ['IMEI（卡槽1）', esc(s1.Imei || '--'), 'mono'],
            ['IMEI（卡槽2）', esc(s2.Imei || '--'), 'mono'],
            ['当前ICCID', esc(curIccid || '--'), 'mono'],
            ['运营商', esc(opName)]
        ];

        /* --- 网络信息：5 行制式卡，结构见 networkInfoHTML() --- */
        var netBody = networkInfoHTML(net);

        /* --- 电池 / WiFi --- */
        var third;
        if (hasBattery()) {
            var cap = Number(pw.capacity) || 0;
            third = card({
                title: '电池信息', sub: '电源状态与电量', icon: 'batt', color: 'c-green', grad: 'g-green',
                body: rows([
                    ['电池电量', '<span class="' + (cap < 20 ? 't-red' : 't-green') + '">' + cap + '%</span>'],
                    ['充电状态', chgText(pw.status)],
                    ['当前电流', (Number(pw.current_ma) || 0) + ' mA'],
                    ['电池电压', ((Number(pw.voltage_mv) || 0) / 1000).toFixed(2) + ' V'],
                    ['电池温度', (th.battery_c != null ? th.battery_c + ' ℃' : '--')],
                    ['设备温度', (th.soc_c != null ? th.soc_c + ' ℃' : '--')]
                ])
            });
        } else {
            var is5g = String(hs.mode || wf.Mode || '').toUpperCase().indexOf('5G') >= 0;
            var ssid = wf.Ssid || hs.ssid || '';
            var chVal = Number(wf.Channel) || Number(hs.channel) || (is5g ? 36 : 1);
            third = card({
                title: 'WiFi 信息', sub: '本设备无电池', icon: 'wifi', color: 'c-cyan', grad: 'g-cyan',
                body: rows([
                    ['WiFi 名称', esc(ssid ? ssid : '--')],
                    ['WiFi 频段', esc(is5g ? '5G' : '2.4G')],
                    ['WiFi 信道', 'CH ' + chVal],
                    ['接入设备', (st.client_count || 0) + ' 台']
                ])
            });
        }

        /* --- 系统监控 --- */
        var mt = Number(sys.MemTotal) || (Number(mem.total_kb) || 0) * 1024;
        var ma = Number(sys.MemAvail) || (Number(mem.avail_kb) || 0) * 1024;
        var mf = Number(sys.MemFree) || 0;
        var mc = Number(sys.MemCached) || 0;
        /* 占用按「总 - 空闲」算，把缓存一并计入（缓存也是真占着内存，只是可回收）。
           内核的 MemAvailable 已经把可回收缓存算成「可用」，用它算占用会把缓存整块排除掉，
           表现为「清完缓存占用数字纹丝不动」。取不到 MemFree 时退回 MemAvailable。 */
        var used = mf > 0 ? Math.max(0, mt - mf) : Math.max(0, mt - ma);
        var usedPct = mt > 0 ? Math.round(used * 100 / mt) : 0;
        var cpu = Number(sys.CpuPercent) || 0;
        var deg = Math.round(usedPct * 3.6);

        var memCard = card({
            title: '系统监控', sub: 'CPU、内存实时监控', icon: 'chip', color: 'c-orange', grad: 'g-orange',
            right: '<button class="btn sm primary" data-act="memClean">清理缓存</button>',
            body:
                '<div class="ring-wrap" style="gap:18px">' +
                '<div class="ring" style="width:92px;height:92px;--ring-a:' + deg + 'deg">' +
                '<span class="rv">' + usedPct + '%</span><span class="rk">内存占用</span></div>' +
                '<div class="rlist">' +
                '<div class="row"><span>总内存</span><span class="v t-orange">' + fmtMB(mt) + '</span></div>' +
                '<div class="row"><span>已用内存</span><span class="v t-blue">' + fmtMB(used) + '</span></div>' +
                '<div class="row"><span>可用内存</span><span class="v t-green">' + fmtMB(ma) + '</span></div>' +
                '<div class="row"><span>空闲内存</span><span class="v">' + fmtMB(mf) + '</span></div>' +
                '<div class="row"><span>缓存占用</span><span class="v">' + fmtMB(mc) + '</span></div>' +
                '</div></div>' +
                '<div style="margin-top:10px">' +
                '<div class="field" style="padding-bottom:6px"><label style="width:auto;font-weight:600;color:var(--txt,#1f2937)">⚡ CPU 占用率（实时）</label>' +
                '<div class="ctl" style="justify-content:flex-end"><b class="t-orange" id="cpuNow">' + cpu + '%</b></div></div>' +
                '<div id="cpuChart">' + cpuSvg() + '</div>' +
                '<div class="cpu-legend"><span>40 秒前</span><span>现在</span></div>' +
                '</div>'
        });

        var wifiCard = card({
            title: 'WiFi 概览', sub: '热点与接入情况', icon: 'wifi', color: 'c-purple', grad: 'g-purple',
            right: '<button class="btn sm primary" data-go="wifi">管理</button>',
            body: rows([
                ['WiFi 状态', hs.ap_up ? tag('已开启', 'green') : tag('已关闭', 'gray')],
                ['WiFi 名称', esc(hs.ssid || wf.Ssid || '--')],
                ['网络频段', esc((String(hs.mode || wf.Mode || '').toUpperCase().indexOf('5G') >= 0) ? '5G' : '2.4G')],
                ['信道设置', (function () {
                    var _5g = String(hs.mode || wf.Mode || '').toUpperCase().indexOf('5G') >= 0;
                    var c = Number(wf.Channel) || Number(hs.channel) || (_5g ? 36 : 1);
                    return 'CH ' + c;
                })()],
                ['加密方式', esc(wf.Protocol || hs.protocol || '--')],
                ['接入设备', (st.client_count || 0) + ' 台']
            ])
        });

        $('#view').innerHTML =
            '<div class="grid g3">' +
            card({
                title: '设备信息', sub: '设备连接与识别信息', icon: 'device', color: 'c-blue',
                right: s1.Active ? tag('卡槽1 在用', 'blue') : (s2.Active ? tag('卡槽2 在用', 'blue') : ''),
                body: rows(devRows)
            }) +
            card({
                title: '网络信息', sub: '移动网络连接状态', icon: 'globe', color: 'c-green', grad: 'g-green',
                body: netBody
            }) +
            third +
            '</div>' +
            '<div class="grid g2" style="margin-top:14px">' + memCard + wifiCard + '</div>';
    }

    /* ==================== 页 2：SIM 与网络（切卡） ==================== */

    function pageSim() {
        return run(function () {
            /* ★★ 2026-12-19 修「切卡后两张卡数据不及时刷新」的核心缺陷：
               原来这里**只** loadSim()，不碰 S.state —— 而 SIM 页上显示的
               信号格 / 注册态 / 制式 / 运营商**都取自 state.signal**（S.sim 里只有
               卡的固有信息与 Present/Online）。
               后果：切卡后 S.sim 更新了（卡换了），但 S.state.signal 还是**上一张卡的**
               信号与注册态 → 面板出现「卡槽2 已激活 但信号还是卡槽1 的」这种错配，
               用户看到的就是「两张卡数据没及时刷新」。
               → 现在 sim 与 state **并行拉**，保证卡信息与信号状态同拍对齐。 */
            return Promise.all([
                loadSim().catch(function () {}),
                loadState().catch(function () {})
            ]).then(paintIf('sim', paintSim));
        });
    }

    function paintSim() {
        var d = S.sim || {};
        var slots = d.Slots || [];
        var act = Number(d.ActiveSlot) || 0;
        var s = simSlot(act) || slots[0] || {};
        var n = Number(s.Slot) || 0;
        var nums = slots.length ? slots.map(function (x) { return Number(x.Slot); }) : [1, 2];

        /* ---------- 左卡：SIM 卡切换（两槽并排小卡 + 切换按钮） ---------- */
        function miniSlot(sl) {
            var x = simSlot(sl) || {};
            var num = Number(x.Slot) || sl;
            var on = String(x.Active) === 'true';
            /* 活动槽优先用实时读到的 ICCID，待机槽只有历史记录值 */
            var iccid = (on && x.IccidLive) ? x.IccidLive : (x.Iccid || '');
            /* 号码（MSISDN）取自后端 Phone 字段 = AT+CNUM 卡内登记号码。
               本机这两张都是**物联卡**：EF-MSISDN 未烧号，AT+CNUM 直接回 error，
               所以读不到号码是正常现象、不是故障。物联卡本身就是纯流量卡，
               面板显示「流量卡」即可（用户 2026-12-18 明确要求）。
               只有真正无卡（Present=false）时才显示 --。 */
            var cardIn = String(x.Present) === 'true';
            var phoneTxt;
            if (x.Phone) {
                phoneTxt = '<span class="mono">' + esc(fmtPhone(x.Phone)) + '</span>';
            } else if (cardIn) {
                phoneTxt = '<span class="tag orange" title="物联卡/纯流量卡，无本机号码">流量卡</span>';
            } else {
                phoneTxt = '--';
            }
            /* 状态：注册态 + 制式。制式（LTE / 4G+5G）由后端 ActText 给，
               空槽或未注册时后端通常是 "--"，此时只显示徽章不加后缀。 */
            var regTxt;
            if (!cardIn) {
                regTxt = '--';
            } else if (String(x.Flight) === 'true') {
                regTxt = tag('飞行模式', 'gray');
            } else if (!on) {
                /* ★ 2026-12-16：未启用(非数据卡)的槽位不显示"已注册"。
                   被让位成仅4G的副卡仍会保持 CS 域注册(Reg=1)，但面板头部
                   已标"未启用"，状态栏再显示绿色"已注册"自相矛盾、误导用户
                   （用户反馈"SIM卡未启用却显示已注册"）。统一显示"待命"。 */
                regTxt = tag('待命', 'gray');
            } else {
                /* 注册态优先取 PsReg（后端从 +CEREG 抽的 stat）。
                   ★ 不能只看 Reg（+CREG）：5G SA 只有分组域、没有电路域，
                     modem 的 +CREG 会回**非标准 stat=8 且 LAC 全 0**
                     （实测卡2：`+CREG: 2,8,"0000",...` 而 `+CEREG: 2,1,"2600D8",...`），
                     照 CREG 判会把一张正在 5G SA 上网的卡显示成「未知」。 */
                var stat = String(x.PsReg || x.Reg || '');
                var rm = REG_MAP[stat];
                regTxt = rm ? tag(rm[0], rm[1]) : tag('未知', 'gray');
                var act = String(x.ActText || '');
                if (act && act !== '--') {
                    regTxt += ' <span class="mono">' + esc(act) + '</span>';
                }
            }
            return '<div class="slotcard' + (on ? ' on' : '') + '">' +
                '<div class="sc-head">' +
                '<span class="sc-no">' + num + '</span><b>卡槽 ' + num + '</b>' +
                '<span class="sc-tag">' + (on ? tag('已启用', 'green') : tag('未启用', 'gray')) + '</span>' +
                '</div>' +
                rows([
                    ['运营商', esc(x.Operator || '--')],
                    ['号码', phoneTxt],
                    ['状态', regTxt],
                    ['IMEI', esc(x.Imei || '--'), 'mono'],
                    ['ICCID', esc(iccid || '--'), 'mono'],
                    ['IMSI', esc(x.Imsi || '--'), 'mono']
                ]) +
                '</div>';
        }

        var switchBtns = nums.map(function (num) {
            if (num === act) {
                return '<button class="btn primary" style="flex:1" disabled>切换到 SIM' + num + '</button>';
            }
            return '<button class="btn primary" style="flex:1" data-act="simSwitch" data-slot="' + num +
                '">切换到 SIM' + num + '</button>';
        }).join('');

        /* ---------- 右卡：网络模式（只作用于当前活动卡槽） ----------
           「仅 NSA」是 modem 级设置（ofono TechnologyPreference），活动槽取到 NSA only 时用哨兵值 900。
           档位存在 modem NV 里、与插没插卡无关，但无卡时显示选中档位会让用户误以为"有网络"
           （2026-09-23 用户反馈），故活动槽无卡时整卡只显示「无 SIM 卡」。 */
        var hasCard = String(s.Present) === 'true';
        var cur = (d.TechPref === 'NSA only') ? NSA_ONLY : Number(s.NetMode || 0);
        var curName = s.NetModeName || ('模式 ' + cur);
        for (var i = 0; i < NETMODES.length; i++) {
            if (Number(NETMODES[i][0]) === cur) { curName = NETMODES[i][1]; break; }
        }
        var modeBtns = NETMODES.map(function (m) {
            return '<button class="band' + (Number(m[0]) === cur ? ' on' : '') + '" data-act="netmode" data-slot="' + n +
                '" data-mode="' + m[0] + '">' + esc(m[1]) + '</button>';
        }).join('');

        $('#view').innerHTML =
            '<div class="grid g2">' +
            card({
                title: 'SIM 卡切换', sub: '双卡切换管理', icon: 'sim', color: 'c-blue',
                body: '<div class="grid g2">' + nums.map(miniSlot).join('') + '</div>' +
                    '<div style="display:flex;gap:10px;margin-top:12px">' + switchBtns + '</div>'
            }) +
            card({
                title: '网络模式', sub: '网络制式选择', icon: 'wifi', color: 'c-green', grad: 'g-green',
                body: hasCard
                    ? rows([
                        ['当前模式', esc(curName + '模式')],
                        ['模式代码', esc(String(cur)), 'mono'],
                        ['模式描述', esc(NM_DESC[String(cur)] || curName)]
                    ]) + '<div class="bands" style="margin-top:12px">' + modeBtns + '</div>'
                    : '<div style="padding:28px 0;text-align:center;color:var(--muted,#6b7688)">未检测到 SIM 卡，插卡后可设置网络模式</div>'
            }) +
            '</div>';
    }

    /* ==================== 页 2.5：短信 ==================== */
    /* 后端接口未实现时：api/get/sms 会 404 / Code!=0 → loadSms 失败，S.smsErr 记录原因，
       paintSms 显示「后端未启用」提示而非卡在「正在加载…」。后端接上后自动生效。 */
    function loadSms() {
        return get('api/get/sms').then(function (d) { S.sms = d; S.smsErr = null; return d; });
    }
    function loadSmsfwd() {
        return get('api/get/smsfwd').then(function (d) { S.smsfwd = d; return d; });
    }
    function pageSms() {
        return run(function () {
            return loadSms().then(function () {
                return loadSmsfwd().catch(function () {});
            }, function (e) {
                S.smsErr = (e && e.message) || '短信加载失败';
            }).then(function () {
                if (current === 'sms') paintSms();
            });
        });
    }
    function paintSms() {
        var d = S.sms || {};
        var fw = S.smsfwd || {};
        var fwen = (fw.Enabled === 1 || fw.Enabled === '1' || fw.Enabled === true);
        var fwtt = fw.TargetType || 'sms';
        var fwtg = fw.Target || '';
        var msgs = (d && d.Messages) || [];
        var listHtml;
        if (S.smsErr) {
            listHtml = alertBox(esc(S.smsErr) + '（后端短信接口尚未启用）', 'warn');
        } else if (!msgs.length) {
            listHtml = empty('暂无短信');
        } else {
            listHtml = '<div class="sms-list">' + msgs.map(function (m) {
                var box = String(m.Box || '').toUpperCase();
                var isIn = box === 'IN';
                var st = String(m.State || '').toUpperCase();
                var stTag = isIn
                    ? (st === 'UNREAD' ? tag('未读', 'red') : tag('已读', 'gray'))
                    : (st === 'FAILED' ? tag('发送失败', 'red') : tag('已发送', 'green'));
                var boxTag = tag(isIn ? '收件箱' : '已发送', isIn ? 'blue' : 'cyan');
                var sl = String(m.Slot || '');
                var slotTag = (sl === '1' || sl === '2') ? tag('卡槽' + sl, 'orange') : '';
                return '<div class="sms-item">' +
                    '<div class="sms-head">' +
                        slotTag +
                        '<span class="sms-peer">' + esc(m.Peer || '未知号码') + '</span>' +
                        boxTag + stTag +
                        '<span class="sms-time">' + esc(m.Time || '') + '</span>' +
                        '<button class="btn sm danger" data-act="smsDelete" data-idx="' + esc(String(m.Index)) + '" data-slot="' + esc(String(m.Slot)) + '">删除</button>' +
                    '</div>' +
                    '<div class="sms-text">' + esc(m.Text || '') + '</div>' +
                '</div>';
            }).join('') + '</div>';
        }
        $('#view').innerHTML =
            card({
                title: '短信', sub: '收发短信' + (d.Slot ? '（当前数据卡：卡槽 ' + esc(String(d.Slot)) + '）' : ''),
                icon: 'sms', color: 'c-blue',
                right: '<button class="btn sm primary" data-act="smsRefresh">刷新</button>',
                body: listHtml
            }) +
            card({
                title: '发送短信', sub: '输入号码与内容发送', icon: 'sms', color: 'c-cyan', grad: 'g-cyan',
                body:
                    field('接收号码', '<input type="text" id="smsTo" placeholder="例如 13800138000" maxlength="20">') +
                    field('短信内容', '<textarea id="smsText" rows="4" placeholder="输入短信内容（单条最多约 70 字）"></textarea>') +
                    '<div style="text-align:right"><button class="btn primary" data-act="smsSend">发送</button></div>'
            }) +
            card({
                title: '短信转发', sub: '收到短信自动转发到手机号 / HTTP 接口', icon: 'sms', color: 'c-orange', grad: 'g-orange',
                body:
                    field('启用转发', '<label style="display:inline-flex;align-items:center;gap:6px"><input type="checkbox" id="smsfwdEn"' + (fwen ? ' checked' : '') + '> 开启后后台自动转发</label>') +
                    field('转发到', '<label style="display:inline-flex;align-items:center;gap:4px;margin-right:10px"><input type="radio" name="smsfwdTt" value="sms"' + (fwtt === 'sms' ? ' checked' : '') + '> 手机号</label>' +
                        '<label style="display:inline-flex;align-items:center;gap:4px"><input type="radio" name="smsfwdTt" value="http"' + (fwtt === 'http' ? ' checked' : '') + '> HTTP 接口</label>') +
                    field('目标', '<input type="text" id="smsfwdTarget" style="flex:1 1 200px" placeholder="手机号 或 http(s)://..." value="' + esc(fwtg) + '">') +
                    '<div style="font-size:12px;color:var(--muted,#6b7688);margin:-2px 0 8px">原短信保留，每条只转发一次。</div>' +
                    '<div style="text-align:right"><button class="btn primary" data-act="smsfwdSave">保存</button></div>'
            });
    }

    /* ==================== 页 3：网络锁定 ==================== */

    /* 掩码规范化：取前 n 段，只留数字，用于比较「锁定掩码 vs 支持掩码」 */
    function normMask(s, n) {
        var p = String(s || '').split(','), o = [];
        for (var i = 0; i < n; i++) {
            o.push(String(p[i] || '').replace(/[^0-9]/g, '') || '0');
        }
        return o.join(',');
    }

    function pageLock() {
        return run(function () {
            return get('api/get/band/info').then(paintIf('lock', paintLock));
        });
    }

    /* 锁频/解锁接口会把「写入后的完整锁频状态」随响应一起返回，前端直接拿它重画，
       省掉再补一次 band/info 的 ~0.8s 等待（原来点完锁定界面要等近一秒才变）。
       但重选落定前设备回读到的可能还是旧值，所以过一会儿再真读一次做校正。
       锁频页在 NO_REPAINT 里不会自动重绘，必须在这里显式补一次。 */
    var RESELECT_T = null;
    function afterReselect() {
        if (RESELECT_T) clearTimeout(RESELECT_T);
        RESELECT_T = setTimeout(function () {
            RESELECT_T = null;
            if (current !== 'lock') return;
            dropCache();
            pageLock();
        }, 12000);
    }

    /* 网络模式同理：点完立刻就地画上选中的档位，重选在后台跑（sleep 8 + CFUN 复位，
       实测 10s 出头才开始重选）。等它跑完再真读一次校正——写入的是 modem 级偏好，
       AT+SPTESTMODE 要等 modem 自己同步过来才会变，早读会读到旧值。 */
    var NETMODE_T = null;
    function afterNetmode() {
        if (NETMODE_T) clearTimeout(NETMODE_T);
        NETMODE_T = setTimeout(function () {
            NETMODE_T = null;
            if (current !== 'sim') return;
            dropCache();
            pageSim();
        }, 20000);
    }

    function paintLock(info) {
        var locked = info.Locked || {}, sup = info.Support || {};

        /* 判定「未锁定」：锁定掩码 == 支持掩码（fyapp: "band is already unlock"），
           NR 另有全 0 掩码的解锁形态（fyapp NR unlock: at+splband=2,0,0,0,0）。
           未锁定时把支持频段全部点亮，表示「这些目前都可用」；用户点灭某个即
           把它排除，点「锁定频段」就只锁剩下的。 */
        var lteLockS = normMask(info.LteMask, 4), lteSupS = normMask(info.LteSupportMask, 4);
        var nrLockS = normMask(info.NrMask, 4), nrSupS = normMask(info.NrSupportMask, 4);
        var lteFree = (lteLockS === lteSupS);
        var nrZero = (nrLockS.split(',').filter(function (x) { return x !== '0'; }).length === 0);
        var nrFree = (nrLockS === nrSupS) || nrZero;

        /* 只画设备支持的频段：Support 表里为 false 的直接不渲染。
           支持表整体读不到时（异常）退回全量，避免整块空白。 */
        function supKeys(keys) {
            var ok = keys.filter(function (k) { return !!sup[k]; });
            return ok.length ? ok : keys;
        }
        /* 方块直接反映「当前可用的频段」：未锁定时（掩码等于支持掩码 / NR 全 0）
           支持的频段全部点亮，点一下熄灭即把它从锁定集合里排除。
           不再单列文字说明，锁定状态一眼可见。 */
        function bandBtns(keys, labels, isFree) {
            return supKeys(keys).map(function (k) {
                var on = isFree || locked[k];
                return '<div class="band' + (on ? ' on' : '') +
                    '" data-band="' + k + '" title="点击切换">' + esc(labels[k] || k) + '</div>';
            }).join('');
        }

        var lteKeys = ['FDD_01', 'FDD_03', 'FDD_05', 'FDD_08', 'FDD_20', 'FDD_28', 'TDD_34', 'TDD_38', 'TDD_39', 'TDD_40', 'TDD_41', 'FDD_02', 'FDD_07'];
        var nrKeys = ['N01', 'N05', 'N08', 'N28', 'N41', 'N78', 'N77', 'N79'];

        $('#view').innerHTML =
            '<div class="grid g2">' +
            card({
                title: '锁频段', icon: 'signal', color: 'c-blue',
                body:
                    '<div class="field" style="padding-top:0"><label style="width:auto;font-weight:600;color:var(--txt,#1f2937)">4G LTE 频段</label></div>' +
                    '<div class="bands">' + bandBtns(lteKeys, LTE_LABEL, lteFree) + '</div>' +
                    '<div class="field" style="margin-top:12px"><label style="width:auto;font-weight:600;color:var(--txt,#1f2937)">5G NR 频段</label></div>' +
                    '<div class="bands">' + bandBtns(nrKeys, NR_LABEL, nrFree) + '</div>' +
                    '<div style="margin-top:14px;display:flex;gap:8px">' +
                    '<button class="btn ok" data-act="bandLock">✓ 锁定频段</button>' +
                    '<button class="btn danger" data-act="bandClean">✕ 解锁频段</button></div>'
            }) +
            card({
                title: '锁小区', sub: '锁定指定频点 / 小区', icon: 'lock', color: 'c-orange', grad: 'g-orange',
                body:
                    '<div class="field" style="padding-top:0"><label>网络类型</label><div class="ctl">' +
                    '<select id="clkRat"><option value="1">4G LTE</option><option value="2">5G NR</option></select></div></div>' +
                    field('锁定方式', '<select id="clkType"><option value="1">锁小区（需 ARFCN + PCI）</option>' +
                        '<option value="0">仅锁频点（只需 ARFCN）</option></select>') +
                    field('频点 ARFCN', '<input type="text" id="clkArfcn" placeholder="例如 1650（4G）或 627264（5G）">') +
                    field('小区 PCI', '<input type="text" id="clkPci" placeholder="例如 58">') +
                    '<div style="margin-top:12px;display:flex;gap:8px">' +
                    '<button class="btn ok" data-act="cellLock">✓ 锁定小区</button>' +
                    '<button class="btn danger" data-act="cellUnlock">✕ 解除锁定</button></div>' +
                    '<div id="clkStatus" style="margin-top:12px">' +
                    '<div class="lk-idle">当前未锁定小区，模块自由选网</div></div>'
            }) +
            '</div>' +
            '<div style="margin-top:14px">' + card({
                title: '邻小区列表',
                icon: 'globe', color: 'c-green', grad: 'g-green',
                right: '<button class="btn sm primary" data-act="cellScan">立即刷新</button>',
                body: '<div id="cellBox">' + empty('正在自动扫描…') + '</div>'
            }) + '</div>';

        /* 频段方块点击切换选中态。
           和邻区表的按钮一样，这些方块节点会被 patchInto 复用（不是重建），
           而 paintLock 每次重画都会走到这里。不加标记的话每重画一次就多叠一个
           click 监听：点一下方块会被切换 N 次，N 为偶数时净效果是「没反应」，
           奇数时才动一下——这正是「勾选频段点不动 / 点完界面不变」的根因。
           节点被整体替换时标记自然丢失，会重新绑，所以这里只需判重。 */
        $$('#view .band').forEach(function (b) {
            if (b.__bandClk) return;
            b.__bandClk = 1;
            b.addEventListener('click', function () {
                if (b.classList.contains('dis')) return;
                b.classList.toggle('on');
            });
        });

        /* 启动邻区自动刷新（先停旧的，避免重入） */
        startCellAuto();
    }

    /* ---------------- 锁小区状态回显 ----------------
       用户反馈「锁小区以后没有任何显示」：原来这张卡只有输入框和两个按钮，
       锁完既看不到"锁了什么"，也看不出"到底锁上没有"。
       两层信息必须同时给，缺一个都会误导：
         · 锁列表（AT+SPFORCEFRQ=<sel>,3）—— 只证明"写进去了"
         · 服务小区（邻区表 Serving 那行）—— 才证明"真的驻留了"
       实测锁本地不存在的 1350/176 时前者照样有值，而模块早已停搜脱网
       （CSQ 0,99 / CEREG 2,0），所以不匹配时必须明确标「未驻留」。 */
    function paintLockStatus(d) {
        var box = $('#clkStatus');
        if (!box) return;
        var locks = d.Locks || [];
        var srv = null;
        (d.Cells || []).forEach(function (c) { if (c.Serving) srv = c; });
        if (!locks.length) {
            box.innerHTML = '<div class="lk-idle">当前未锁定小区，模块自由选网</div>';
            return;
        }
        function isHit(l) {
            if (!srv) return false;
            if (String(srv.Arfcn) !== String(l.Arfcn)) return false;
            return !Number(l.Type) || String(srv.Pci) === String(l.Pci);
        }
        var rows = locks.map(function (l) {
            var isNr = String(l.Rat) === '2';
            var onlyFrq = !Number(l.Type);
            var desc = (isNr ? '5G' : '4G') + ' · ARFCN ' + esc(l.Arfcn) +
                (onlyFrq ? '（仅频点）' : ' / PCI ' + esc(l.Pci));
            var hit = isHit(l);
            return '<div class="lk-row">' +
                '<span class="tag orange">🔒 已锁定</span>' +
                '<span class="mono">' + desc + '</span>' +
                '<span class="lk-sp"></span>' +
                tag(hit ? '✓ 已驻留' : '⚠ 未驻留', hit ? 'green' : 'red') +
                '</div>';
        }).join('');
        var foot;
        if (srv) {
            var any = locks.some(isHit);
            foot = '当前服务小区：' + (String(srv.Network) === '5G' ? '5G' : '4G') +
                ' ' + esc(srv.Arfcn) + '/' + esc(srv.Pci) +
                (any ? '' : '（未驻留在锁定小区上，该小区可能在本地不存在）');
        } else {
            foot = '当前没有服务小区：锁了本地不存在的频点/小区时模块会停止搜网';
        }
        box.innerHTML = '<div class="lk-box">' + rows +
            '<div class="lk-foot">' + foot + '</div></div>';
    }

    function paintCells(d) {
        var box = $('#cellBox');
        if (!box) return;
        paintLockStatus(d);
        /* 邻区表每秒重绘一次：容器接管成增量更新（行数不变就只改单元格文字，
           不会整表闪一下）。按钮节点因此会被复用，点击必须用事件委托绑一次，
           否则每刷新一秒就多叠一个 click 监听。 */
        if (!box.__soft) {
            installSoft(box);
            box.addEventListener('click', function (ev) {
                var b = ev.target;
                while (b && b !== box && !b.getAttribute('data-fill-arfcn')) b = b.parentNode;
                if (!b || b === box) return;
                $('#clkArfcn').value = b.getAttribute('data-fill-arfcn');
                $('#clkPci').value = b.getAttribute('data-fill-pci');
                if ($('#clkRat')) $('#clkRat').value = b.getAttribute('data-fill-rat');
                $('#clkType').value = '1';
                toast('已填入 ARFCN / PCI', 'ok');
            });
            box.__soft = 1;
        }
        var cells = d.Cells || [];
        if (!cells.length) {
            box.innerHTML = alertBox(esc(d.Msg || '本次扫描没有解析到小区记录。'), 'warn');
            return;
        }
        box.innerHTML = '<table class="tb cells"><thead><tr><th>网络</th><th>BAND</th><th>ARFCN</th>' +
            '<th>PCI</th><th>RSRP</th><th>RSRQ</th><th>SINR</th><th>操作</th></tr></thead><tbody>' +
            cells.map(function (c) {
                var net = String(c.Network || '') === '5G' ? '5G' : '4G';
                var band = (net === '5G' ? 'N' : 'B') + esc(c.Band);
                return '<tr><td>' + net + (c.Serving ? '<span class="t-blue">*</span>' : '') + '</td>' +
                    '<td>' + band + '</td>' +
                    '<td class="mono">' + esc(c.Arfcn) + '</td><td class="mono">' + esc(c.Pci) + '</td>' +
                    '<td class="mono">' + numOr(c.Rsrp) + '</td>' +
                    '<td class="mono">' + numOr(c.Rsrq) + '</td>' +
                    '<td class="mono">' + numOr(c.Sinr) + '</td>' +
                    '<td><button class="btn sm primary" data-fill-arfcn="' + esc(c.Arfcn) +
                    '" data-fill-pci="' + esc(c.Pci) + '" data-fill-rat="' + (net === '5G' ? '2' : '1') +
                    '">填入</button></td></tr>';
            }).join('') + '</tbody></table>';
    }

    /* 数值保留 2 位；null / 空显示 -- */
    function numOr(v) {
        return (v === null || v === undefined || v === '') ? '--' : esc(Number(v).toFixed(2));
    }

    /* ★ 2026-12-16：信号真值唯一入口——顶部统计卡与网络信息卡都调它，
       杜绝两处逻辑不一致（历史上反复出现"顶90/下107"bug）。
       口径：NR 优先服务小区扫描 sc.Rsrp(真实,-107) → fallback CESQ NrRsrp(-90虚高)
             LTE 用 Signal.Rsrp → fallback Signal.Dbm */
    function trueRsrp(net) {
        net = net || {};
        var sg = net.Signal || {}, sc = net.ServingCell || null;
        var tech = String(net.Technology || '');
        var isNR = (tech.indexOf('nr') >= 0 || tech === '5g');
        var v = null;
        if (isNR) {
            if (sc && sc.Rsrp != null) v = numOr(sc.Rsrp);
            else if (sg.NrRsrp != null && sg.NrRsrp !== 'null') v = numOr(sg.NrRsrp);
        } else {
            if (sg.Rsrp != null && sg.Rsrp !== 'null') v = numOr(sg.Rsrp);
            else if (sg.Dbm != null && sg.Dbm !== 'null') v = numOr(sg.Dbm);
        }
        return v;
    }

    /* ---------------- 邻小区自动扫描 ----------------
       进锁定页先强制扫一次，之后每 2s 静默刷新。周期刷新走**缓存版**接口，
       由服务端的 CELL_TTL(5s) 决定真正重扫的频率；只有「立即刷新」按钮和
       进页面那一次才带 &fresh=1。
       为什么：强制重扫实测 0.25~0.3s、fork 300+ 次，是整个面板最贵的一条路径，
       原来 1s 一次强制重扫，停在锁定页就等于常年烧掉大半个核。
       保留旧表，数据回来再就地更新，失败也不清空（避免页面周期性闪「扫描中」）。
       切页即停。并发请求由 INFLIGHT 去重，扫描慢于 2s 时会自动退化成
       「跑完就再扫」，不会堆积打爆 AT 通道。 */
    var cellTimer = null;
    function stopCellAuto() {
        if (cellTimer) { clearInterval(cellTimer); cellTimer = null; }
    }
    function scanOnce(showLoad, force) {
        var box = $('#cellBox');
        if (!box) return null;
        if (showLoad) box.innerHTML = '<div class="empty">扫描中，请稍候…</div>';
        var path = force ? 'api/get/cell/scan&fresh=1' : 'api/get/cell/scan';
        return get(path).then(function (d) {
            // 回调时用户可能已切页，节点不在了就不画
            if ($('#cellBox')) paintCells(d);
        }, function (e) {
            if (showLoad && $('#cellBox')) {
                $('#cellBox').innerHTML = alertBox(esc(e.message || String(e)), 'err');
            }
        });
    }
    function startCellAuto() {
        // 已在跑就别重启：锁定/解锁后页面会重绘一次，重启会让邻区表闪回「扫描中」
        if (cellTimer) { scanOnce(false); return; }
        scanOnce(true, true);
        cellTimer = setInterval(function () {
            if (current !== 'lock') { stopCellAuto(); return; }
            // 页面在后台就别扫：邻区扫描服务端要串多条 AT，1s 一次在 2 核机器上是
            // 实打实的负担，而用户在后台时根本看不到这张表。
            if (document.hidden) return;
            scanOnce(false);
        }, 2000);
    }

    /* 本机驱动不支持真·自动信道（硬件 ACS 报错、STA 扫描返回空），
       存的 0 一律折算成该频段实际生效的默认信道 $2（5G→36、2.4G→1）。 */
    function chText(v, def) {
        var n = Number(v);
        if (!v && n !== 0) return '--';
        return String(n ? n : def);
    }

    /* ==================== 页 4：WiFi 管理 ==================== */

    function pageWifi() {
        return run(function () {
            return Promise.all([loadState().catch(function () {}), loadWifi()]).then(paintIf('wifi', paintWifi));
        });
    }

    /* WiFi 代际（硬件静态属性）：不同批次模组的 AP 逻辑不同（WiFi5 的 vht_* 模板
       不能去控制 WiFi6 的 he_*），所以面板必须明确显示当前机器是第几代，
       让人一眼看出「这台该用哪套逻辑」。后端给值就信后端，没给（旧版 dev.cgi）
       就按数字自行翻译，未知显示"未知"不猜。 */
    function genName(g) {
        switch (String(g)) {
            case '6e': return 'WiFi 6E (802.11ax/6GHz)';
            case '6': return 'WiFi 6 (802.11ax)';
            case '5': return 'WiFi 5 (802.11ac)';
            case '4': return 'WiFi 4 (802.11n)';
            default: return '未知';
        }
    }
    function genTag(g, name) {
        var n = esc(name || genName(g));
        if (String(g) === '5') return tag(n, 'blue');
        if (String(g) === '6' || String(g) === '6e') return tag(n, 'green');
        if (String(g) === '4') return tag(n, 'gray');
        return '<span>' + n + '</span>';
    }

    /* WiFi 开关的乐观更新（2026-10-24：用户反馈「关掉 WiFi 后面板要很久才更新、
       还会自己跳回开启」）。
       fyapp 的状态快照是后台定期落的，点完开关立刻重读，拿到的往往还是旧值，
       于是开关先弹回原样、过几秒才变——看着像「点了没反应」。
       这里记下点击那一刻快照的 ts，在快照的 ts 追上来之前一直显示用户刚点的那一档；
       快照一旦更新（ts 变大）就自动失效，真实状态若与之不符也会立刻纠正。
       与 macPatch 同一思路，只是多了一个「有效期」。 */
    /* 2026-10-25 修正: 旧实现记「点击那一刻快照的 ts」，条件是 st.ts <= 那个 ts。
       但快照每 ~7s 就刷新一次，ts 立刻变大，乐观值随即失效 —— 而真实 ap_up 要更久
       才变过来（关热点实测 ~7s，含设备侧动作），于是开关先弹回原样、过几秒才变，
       用户看到的就是「点了没反应/得手动刷新」。
       新逻辑改成「持续到快照真的反映用户操作为止」：不依赖任何时钟比较，只比较
       期望值和真实值；再加 25s 超时兜底（开关动作最长实测约 12s）。 */
    /* 2026-10-25 二次修正: 上一版只比较「值相等就交接」，但 hsHold() 会把本地
       快照的 ap_up 改成期望值——于是下一次 paintWifi 必然判定「已追上」而解除
       乐观期；紧接着后端新快照落地（守护进程的 hotspot 块 ~6.5s 才落一次，
        ap_up 可能还是旧值），开关就被打回原形。实测：点开启 → 4.5s 后成功
       toast → 304ms 后开关弹回「关闭」，而设备侧 AP 其实是开的。
       正确逻辑：只有「比点击时所见快照更新的快照(ts 变大)」才有资格结束乐观期，
       且它的值必须与用户操作一致；快照旧、或新但值还没跟上，都继续显示用户点的。 */
    var HS_HOLD = { v: null, ts: 0, sts: 0 };
    var HS_HOLD_TIMEOUT = 25000;   /* ms */
    function hsHold(on) {
        HS_HOLD = { v: !!on, ts: Date.now(), sts: Number((S.state || {}).ts) || 0 };
        /* 顺手改本地快照，别的页面（首页的 WiFi 状态行）也算一致 */
        var st = S.state || {};
        if (st.hotspot) st.hotspot.ap_up = on ? 1 : 0;
    }
    function hsHoldClear() { HS_HOLD = { v: null, ts: 0, sts: 0 }; }

    function paintWifi() {
        var w = S.wifi || {}, st = S.state || {}, hs = st.hotspot || {};
        var up = !!hs.ap_up;
        if (HS_HOLD.v !== null) {
            var _sts = Number(st.ts) || 0;
            if (_sts > HS_HOLD.sts && up === HS_HOLD.v) {
                hsHoldClear();                      /* 新快照到了且与用户操作一致：交接 */
            } else if (Date.now() - HS_HOLD.ts > HS_HOLD_TIMEOUT) {
                hsHoldClear();                      /* 超时兜底，让快照说真话 */
            } else {
                up = HS_HOLD.v;                     /* 还没到：继续显示用户刚点的那一档 */
            }
        }
        var is5g = String(w.Mode || '').toUpperCase().indexOf('5G') >= 0;
        var clients = st.clients || [];
        /* 本机不支持自动信道：存的 0 折算成该频段实际默认（5G→36、2.4G→1） */
        var ch = Number(w.Channel) || (is5g ? 36 : 1);

        var chOpts = [];
        // Only5G 机型（AIC8800D80）只列 5G 信道，选 2.4G 信道会让 hostapd ACS 失败
        var list = (is5g || w.Only5G) ? [36, 40, 44, 48, 149, 153, 157, 161, 165] : [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13];
        list.forEach(function (c) {
            chOpts.push('<option value="' + c + '"' + (ch === c ? ' selected' : '') + '>CH ' + c + '</option>');
        });

        /* 2026-10-24：对齐原厂 WiFi 控制集——原厂无可调带宽（信道宽度）与最大连接数，
           相关控件/信息行/接口已全部移除（见 dev.cgi api/wifi/* 与 hotspot.sh）。 */
        var cliTable = clients.length
            ? '<table class="tb"><thead><tr><th>IP</th><th>MAC</th><th>类型</th><th>下行</th><th>上行</th><th>操作</th></tr></thead><tbody>' +
            clients.map(function (c) {
                return '<tr><td class="mono">' + esc(c.ip) + '</td><td class="mono">' + esc(c.mac) + '</td>' +
                    '<td>' + (c.wifi ? tag('无线', 'blue') : tag('有线', 'gray')) + '</td>' +
                    '<td>--</td><td>--</td>' +
                    '<td>' + (c.blocked ? tag('已拉黑', 'red') : '') +
                    '<button class="btn sm" data-act="kick" data-mac="' + esc(c.mac) + '">踢下线</button> ' +
                    '<button class="btn sm danger" data-act="block" data-mac="' + esc(c.mac) + '">拉黑</button>' +
                    '</td></tr>';
            }).join('') + '</tbody></table>'
            : empty('当前没有接入设备');

        $('#view').innerHTML =
            card({
                title: 'WiFi 开关', sub: '热点总开关', icon: 'wifi', color: 'c-green', grad: 'g-green',
                right: sw('hs', up),
                body: '<div style="font-size:var(--fs-md);color:var(--muted,#6b7688)">关闭会断开所有客户端；设置即时生效。</div>'
            }) +
            '<div class="grid g2" style="margin-top:14px">' +
            card({
                title: 'WiFi 信息', sub: '实时连接状态', icon: 'signal', color: 'c-green', grad: 'g-green',
                body: rows([
                    ['WiFi 标准', genTag(w.WifiGen, w.WifiGenName)],
                    ['WiFi 状态', up ? tag('已启用', 'green') : tag('已关闭', 'gray')],
                    ['WiFi 名称', esc(w.Ssid || '--')],
                    ['WiFi 密码', esc(w.Pass || '--'), 'mono'],
                    ['网络频段', esc(is5g ? '5G' : '2.4G')],
                    ['信道设置', 'CH ' + ch],
                    ['加密方式', esc(w.Protocol || '--')],
                    ['隐藏 SSID', (Number(w.Hidden) ? tag('已隐藏', 'orange') : tag('未隐藏', 'gray'))],
                    ['接入设备', (st.client_count || 0) + ' 台']
                ])
            }) +
            card({
                title: 'WiFi 设置', sub: '修改无线配置', icon: 'gear', color: 'c-purple', grad: 'g-purple',
                right: '<button class="btn primary sm" data-act="wifiSaveAll">全部保存</button>',
                body:
                    field('频段', w.Only5G
                        ? '<b style="min-width:52px">5G</b><span style="color:var(--muted,#6b7688);font-size:var(--fs-sm)">本机硬件仅支持 5GHz</span>'
                        : ('<b style="min-width:52px">' + (is5g ? '5G' : '2.4G') + '</b>' +
                           '<button class="btn primary sm" data-act="wifiMode" data-mode="' + (is5g ? '2.4' : '5') + '">切到 ' +
                           (is5g ? '2.4G' : '5G') + '</button>')) +
                    field('信道', '<select id="wifiCh">' + chOpts.join('') + '</select>' +
                        '<button class="btn primary sm" data-act="wifiChannel">保存</button>') +
                    '<div class="field"><label>隐藏 SSID</label><div class="ctl" style="justify-content:flex-end">' +
                    sw('hidden', !!Number(w.Hidden)) + '</div></div>' +
                    field('WiFi 名称', '<input type="text" id="wifiSsid" maxlength="32" value="' + esc(w.Ssid || '') + '">') +
                    field('WiFi 密码', '<input type="text" id="wifiPass" maxlength="63" value="' + esc(w.Pass || '') + '">') +
                    '<div style="text-align:right;margin-top:6px"><button class="btn primary" data-act="wifiSave">保存名称与密码</button></div>'
            }) +
            '</div>' +
            '<div style="margin-top:14px">' + card({
                title: '已连接设备', sub: '当前接入本热点的客户端', icon: 'device', color: 'c-blue',
                right: '<button class="btn sm" data-act="reloadWifi">刷新</button>',
                body: cliTable
            }) + '</div>';
    }

    /* ==================== 页 5：MAC 过滤 ==================== */

    function pageMac() {
        return run(function () {
            return loadState().catch(function () {}).then(paintIf('mac', paintMac));
        });
    }

    function paintMac() {
        var st = S.state || {};
        var mode = st.acl_mode || 'blacklist';
        var blocked = st.blocked || [], allowed = st.allowed || [];
        var clients = st.clients || [];

        function macList(arr, delAct, delTxt, kind) {
            if (!arr.length) return empty('列表为空');
            return '<table class="tb"><thead><tr><th>MAC 地址</th><th>操作</th></tr></thead><tbody>' +
                arr.map(function (m) {
                    return '<tr><td class="mono">' + esc(m) + '</td>' +
                        '<td><button class="btn sm ' + kind + '" data-act="' + delAct + '" data-mac="' + esc(m) + '">' +
                        esc(delTxt) + '</button></td></tr>';
                }).join('') + '</tbody></table>';
        }

        var quick = clients.length
            ? '<div style="font-size:var(--fs-md);color:var(--muted,#6b7688);margin-bottom:6px">点选在线设备快速加入：</div>' +
            clients.map(function (c) {
                return '<button class="btn sm" style="margin:0 6px 6px 0" data-act="' +
                    (mode === 'whitelist' ? 'allow' : 'block') + '" data-mac="' + esc(c.mac) + '">' +
                    esc(c.ip) + ' · ' + esc(c.mac) + '</button>';
            }).join('')
            : '';

        $('#view').innerHTML =
            '<div class="grid g2">' +
            card({
                title: '过滤模式', sub: '黑名单 / 白名单', icon: 'shield', color: 'c-blue',
                body:
                    '<div style="display:flex;gap:10px;margin-bottom:10px">' +
                    '<button class="btn ' + (mode === 'blacklist' ? 'primary' : '') + '" data-act="acl" data-mode="blacklist">黑名单模式</button>' +
                    '<button class="btn ' + (mode === 'whitelist' ? 'primary' : '') + '" data-act="acl" data-mode="whitelist">白名单模式</button>' +
                    '</div>' +
                    (mode === 'whitelist'
                        ? alertBox('<b>仅名单内设备</b>可接入。', 'warn')
                        : alertBox('<b>名单内设备</b>将被拒绝并踢下线。', '') ) +
                    quick
            }) +
            card({
                title: '在线设备', sub: '当前接入的客户端', icon: 'device', color: 'c-green', grad: 'g-green',
                right: '<button class="btn sm" data-act="reloadMac">刷新</button>',
                body: clients.length
                    ? '<table class="tb"><thead><tr><th>IP</th><th>MAC</th><th>状态</th></tr></thead><tbody>' +
                    clients.map(function (c) {
                        return '<tr><td class="mono">' + esc(c.ip) + '</td><td class="mono">' + esc(c.mac) + '</td>' +
                            '<td>' + (c.blocked ? tag('已拉黑', 'red') : tag('正常', 'green')) + '</td></tr>';
                    }).join('') + '</tbody></table>'
                    : empty('当前没有接入设备')
            }) +
            '</div>' +
            '<div class="grid g2" style="margin-top:14px">' +
            card({
                title: '黑名单', sub: '禁止接入的 MAC', icon: 'close', color: 'c-red', grad: 'g-red',
                body:
                    '<div class="field" style="padding-top:0"><label>MAC 地址</label><div class="ctl">' +
                    '<input type="text" id="blMac" placeholder="aa:bb:cc:dd:ee:ff">' +
                    '<button class="btn danger sm" data-act="block">拉黑</button></div></div>' +
                    macList(blocked, 'unblock', '解除', 'ok')
            }) +
            card({
                title: '白名单', sub: '仅允许接入的 MAC', icon: 'check', color: 'c-green', grad: 'g-green',
                body:
                    '<div class="field" style="padding-top:0"><label>MAC 地址</label><div class="ctl">' +
                    '<input type="text" id="wlMac" placeholder="aa:bb:cc:dd:ee:ff">' +
                    '<button class="btn ok sm" data-act="allow">加入白名单</button></div></div>' +
                    macList(allowed, 'unallow', '移出', 'danger')
            }) +
            '</div>';
    }

    /* ==================== 页 6：流量管理 ==================== */

    function pageFlow() {
        return run(function () {
            return Promise.all([
                loadState().catch(function () {}),
                get('api/traffic/get').catch(function () {}),
                get('api/cloud/status').catch(function () {})
            ]).then(function (r) { if (current === 'flow') paintFlow(r[1], r[2]); });
        });
    }

    function paintFlow(tf, cloud) {
        tf = tf || {};
        var cl = cloud || {};
        var st = S.state || {}, tr = st.traffic || {}, nf = st.net || {};
        var rxT = Number(tr.rx_today) || 0, txT = Number(tr.tx_today) || 0;
        var rxM = Number(tr.rx_month) || 0, txM = Number(tr.tx_month) || 0;
        var limit = Number(tf.LimitGb != null ? tf.LimitGb : tr.limit_gb) || 0;
        var ng = Number(tf.NgBlocked) || Number(nf.ng_blocked) || 0;
        var usedPct = limit > 0 ? ((rxM + txM) / (limit * 1073741824) * 100) : 0;

        $('#view').innerHTML =
            (ng ? alertBox('⚠ 本月流量超限，<b>客户端已断网</b>（后台可访问）。调大限额或「恢复连接」。', 'err') : '') +
            '<div class="grid g2">' +
            card({
                title: '今日流量', sub: '实时监控今日数据使用情况', icon: 'flow', color: 'c-green', grad: 'g-green',
                body: '<div style="font-size:var(--fs-md)">下载 <b class="t-blue">' + fmtBytes(rxT) + '</b>　' +
                    '上传 <b class="t-orange">' + fmtBytes(txT) + '</b></div>' +
                    '<div style="margin-top:8px;font-size:var(--fs-xl);font-weight:700">' + fmtBytes(rxT + txT) + '</div>'
            }) +
            card({
                title: '当月流量', sub: '本月累计数据使用统计', icon: 'flow', color: 'c-blue',
                right: '<button class="btn sm danger" data-act="trafficReset">清空统计</button>',
                body: '<div style="font-size:var(--fs-md)">下载 <b class="t-blue">' + fmtBytes(rxM) + '</b>　' +
                    '上传 <b class="t-orange">' + fmtBytes(txM) + '</b></div>' +
                    '<div style="margin-top:8px;font-size:var(--fs-xl);font-weight:700">' + fmtBytes(rxM + txM) + '</div>'
            }) +
            '</div>' +
            '<div class="grid g2" style="margin-top:14px">' +
            card({
                title: '流量限制设置', sub: '设置每月流量使用上限', icon: 'gear', color: 'c-purple', grad: 'g-purple',
                body:
                    alertBox('使用情况：' + usedPct.toFixed(2) + '%' +
                        (limit > 0 ? '（剩余 ' + fmtBytes(Math.max(0, limit * 1073741824 - rxM - txM)) + '）' : '（未设置限额）'),
                        usedPct >= 100 ? 'err' : '') +
                    field('限制值 (GB)', '<input type="number" id="tfLimit" min="0" step="0.1" value="' + limit + '">' +
                        '<button class="btn primary sm" data-act="trafficSet">保存设置</button>') +
                    '<div style="font-size:var(--fs-md);color:var(--muted,#6b7688)">0 为不限量；达上限只切断客户端转发，' +
                    '本后台仍可访问，方便你调大限额自救。</div>' +
                    (ng ? '<div style="margin-top:10px"><button class="btn ok" data-act="trafficUnblock">恢复连接</button></div>' : '')
            }) +
            card({
                title: '统计信息', sub: '/proc/net/dev 实时累计', icon: 'signal', color: 'c-orange', grad: 'g-orange',
                right: '<button class="btn sm" data-act="reloadFlow">刷新</button>',
                body: rows([
                    ['上行接口', esc(tf.Uplink || nf.uplink_if || '（无默认路由）'), 'mono'],
                    ['上行地址', esc(nf.uplink_ip || '--'), 'mono'],
                    ['限速状态', limit > 0 ? tag('已启用', 'green') : tag('已禁用', 'gray')],
                    ['断网状态', ng ? tag('已断网', 'red') : tag('正常', 'green')],
                    // 流量统计已改纯 /proc/net/dev + 单调累计态模型，不再依赖 vnstatd；
                    // 用 StatsActive（累计态文件存在且新鲜）反映真实采集健康度，兼容旧后端回退。
                    ['统计服务', (tf.StatsActive != null ? tf.StatsActive : tf.VnstatdRunning) ? tag('运行中', 'green') : tag('未运行', 'red')]
                ])
            }) +
            card({
                title: '云控 / 流量上报', sub: '将流量与状态上报到云端', icon: 'globe', color: 'c-cyan', grad: 'g-cyan',
                right: '<button class="btn sm primary" data-act="cloudReport">立即上报</button>',
                body:
                    (cl.Configured ? tag('已配置', 'green') + ' <span class="mono" style="font-size:12px">' + esc(cl.Url || '') + '</span>' : tag('未配置', 'gray')) +
                    field('云控地址', '<input type="text" id="cloudUrl" style="flex:1 1 200px" placeholder="http://host:port" value="' + esc(cl.Url || '') + '">') +
                    field('设备令牌', '<input type="text" id="cloudToken" style="flex:1 1 200px" placeholder="' + (cl.HasToken ? '（已设置，留空不改）' : '设备令牌') + '">') +
                    '<div style="font-size:12px;color:var(--muted,#6b7688);margin:-2px 0 8px">再到「定时任务」加 report 任务即可定时上报。</div>' +
                    '<div style="text-align:right"><button class="btn primary" data-act="cloudSave">保存</button></div>'
            }) +
            '</div>';
    }

    /* ==================== 页 7：定时任务 ==================== */

    function pageTask() {
        return run(function () {
            return get('api/task/list').then(function (d) { if (current === 'task') paintTask(d.Items || []); });
        });
    }

    var taskCache = [];

    function paintTask(items) {
        taskCache = items || [];
        var typeOpts = Object.keys(TASK_TYPES).map(function (k) {
            return '<option value="' + k + '">' + esc(TASK_TYPES[k]) + '</option>';
        }).join('');

        var list = taskCache.length
            ? '<table class="tb"><thead><tr><th>#</th><th>类型</th><th>时间</th><th>星期</th><th>启用</th><th>负载</th><th>操作</th></tr></thead><tbody>' +
            taskCache.map(function (t, i) {
                return '<tr><td>' + (i + 1) + '</td>' +
                    '<td>' + esc(TASK_TYPES[t.type] || t.type) + '</td>' +
                    '<td class="mono">' + esc(t.time) + '</td>' +
                    '<td>' + esc(fmtDays(t.days)) + '</td>' +
                    '<td>' + (Number(t.enabled) ? tag('已启用', 'green') : tag('已停用', 'gray')) + '</td>' +
                    '<td class="mono" style="max-width:260px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">' +
                    esc(t.payload || '-') + '</td>' +
                    '<td><button class="btn sm danger" data-act="taskDel" data-id="' + t.id + '">删除</button></td></tr>';
            }).join('') + '</tbody></table>'
            : empty('还没有定时任务');

        $('#view').innerHTML =
            '<div class="grid g2">' +
            card({
                title: '新增任务', sub: '添加一条定时任务', icon: 'plus', color: 'c-blue',
                body:
                    field('任务类型', '<select id="tkType">' + typeOpts + '</select>') +
                    field('执行时间', '<input type="text" id="tkTime" placeholder="HH:MM，例如 03:30" maxlength="5">') +
                    field('重复星期', dayPicker() +
                        '<span style="font-size:var(--fs-md);color:var(--muted,#6b7688);margin-left:2px">勾选要执行的星期（默认每天）</span>') +
                    field('负载内容', '<textarea id="tkPay" rows="3" placeholder="自定义指令：AT+XXX 或 shell 命令；其他类型可留空"></textarea>') +
                    '<div style="text-align:right"><button class="btn primary" data-act="taskAdd">添加任务</button></div>' +
                    '<div style="margin-top:10px;font-size:var(--fs-md);color:var(--muted,#6b7688)">' +
                    '本机没有 crond，调度由 fyapp 守护进程每分钟比对一次；同一天同一分钟只执行一次。' +
                    '「自定义指令」以 AT/at 开头会走 AT 通道，否则交给 sh 执行。</div>'
            }) +
            card({
                title: '任务列表', sub: '共 ' + taskCache.length + ' 条', icon: 'clock', color: 'c-orange', grad: 'g-orange',
                right: '<button class="btn sm" data-act="taskReload">刷新</button>',
                body: list
            }) +
            '</div>';
    }

    function taskSubmit(extra, okMsg) {
        var lines = taskCache.map(function (t) {
            return [t.type, t.time, Number(t.enabled) ? 1 : 0, (t.payload || '').replace(/\|/g, '/'), (t.days || '*')].join('|');
        });
        if (extra) lines.push(extra);
        return act('api/task/set', { text: lines.join('\n') }, true).then(function (d) {
            toast(okMsg || (d && d.msg) || '已保存', 'ok');
            return get('api/task/list').then(function (r) { paintTask(r.Items || []); });
        });
    }

    /* ==================== 页 8：DHCP 设置 ==================== */

    /* ==================== APN 设置 ==================== */
    /* ★ 2026-12-16：多APN界面依赖的常量与工具函数(同步新机时遗漏) */
    var APN_AUTH = [['none','无认证'],['pap','PAP'],['chap','CHAP']];
    var APN_PROTO = [['IP','IPv4'],['IPv6','IPv6'],['IPV4V6','IPv4/IPv6'],['dual','双栈(自动)']];
    function optsOf(pairs, cur) {
        return pairs.map(function (x) {
            return '<option value="' + x[0] + '"' + (cur === x[0] ? ' selected' : '') + '>' + x[1] + '</option>';
        }).join('');
    }
    function pageApn() {
        return run(function () {
            return Promise.all([
                get('api/apn/get').catch(function () { return {}; }),
                get('api/apn/list').catch(function () { return []; })
            ]).then(function (r) {
                paintIf('apn', paintApn)({ cur: r[0], list: Array.isArray(r[1]) ? r[1] : [] });
            });
        });
    }
    function paintApn(d) {
        d = d || {};
        var cur = d.cur || {}, list = d.list || [];
        var activeId = 0;
        list.forEach(function (x) { if (x.Active) activeId = x.Id; });

        /* ---- 卡片1：选择接入点 ---- */
        var rowsHtml = '';
        if (!list.length) {
            rowsHtml = '<div style="color:var(--muted,#6b7688);font-size:12px">暂无接入点</div>';
        } else {
            rowsHtml = list.map(function (x) {
                var on = x.Active || (activeId === 0 && x.Id === 1);
                var empty = !x.Apn;
                var label = empty ? '<span style="color:var(--muted,#6b7688)">空闲槽位</span>' : esc(x.Apn);
                var name = x.Name && x.Name !== 'Internet' ? ' <span style="color:var(--muted,#6b7688);font-size:11px">(' + esc(x.Name) + ')</span>' : '';
                var btn = empty ? '' :
                    (on ? '<span class="tag green">使用中</span>' :
                     '<button class="btn sm" data-act="apnSelect" data-id="' + x.Id + '">选用</button>');
                return '<div style="display:flex;align-items:center;gap:10px;padding:9px 10px;border:1px solid var(--color-border-tertiary);border-radius:8px;margin-bottom:6px' +
                    (on ? ';border-color:#16a34a;background:rgba(22,163,74,.05)' : '') + '">' +
                    '<span class="mono" style="min-width:22px;color:var(--muted,#6b7688);font-size:12px">' + x.Id + '</span>' +
                    '<span style="flex:1">' + label + name + '</span>' + btn +
                    (!empty && !on ? '<button class="btn sm warn" data-act="apnDelete" data-id="' + x.Id + '" title="删除此接入点">删</button>' : '') +
                    '</div>';
            }).join('');
        }
        /* ★ 2026-12-16：APN为空时显示运营商推荐值(广电cbnet等)，
           避免用户看到"--"却不知道该填什么(远程刷广电卡反馈)。 */
        var _rec = cur.Recommended || '';
        var _nameShow = cur.Name || (_rec ? _rec : '--');
        var _recTag = (!cur.Name && _rec) ? ' <span class="tag orange" title="当前运营商推荐，尚未写入">推荐</span>' : '';
        var currentLine = field('当前接入的默认 APN',
            '<b class="mono t-green" style="font-size:15px">' + esc(_nameShow) + '</b>' + _recTag + ' ' +
            (cur.Active ? '<span class="tag green">已接入</span>' : '<span class="tag">未激活</span>') +
            '<span style="color:var(--muted,#6b7688);font-size:12px;margin-left:8px">认证 ' + esc(cur.Auth || 'none') + '</span>');
        var _phApn = _rec ? _rec : 'cmnet';
        var _phName = _rec ? '运营商推荐' : '中国移动';

        /* ---- 卡片2：新建接入点 ---- */
        var emptySlots = list.filter(function (x) { return !x.Apn; });
        var slotOpts = emptySlots.length
            ? emptySlots.map(function (x) { return '<option value="' + x.Id + '">槽位 ' + x.Id + '</option>'; }).join('')
            : '<option value="2">槽位 2</option><option value="3">槽位 3</option><option value="4">槽位 4</option><option value="5">槽位 5</option>';

        $('#view').innerHTML = '<div class="grid g2">' +
            card({
                title: '选择接入点', sub: '查看当前 APN 并切换使用的接入点', icon: 'sim', color: 'c-blue', grad: 'g-blue',
                body: currentLine + rowsHtml +
                    alertBox('切换会短暂断网（约 10-30 秒）。', 'warn')
            }) +
            card({
                title: '新建接入点', sub: '把新的 APN 写入空闲槽位', icon: 'plus', color: 'c-cyan', grad: 'g-cyan',
                body:
                    field('保存到槽位', '<select id="apnNewSlot" style="flex:1">' + slotOpts + '</select>') +
                    field('名称', '<input type="text" id="apnNewName" placeholder="' + _phName + '" style="flex:1">') +
                    field('APN', '<input type="text" id="apnNewApn" placeholder="' + _phApn + '" style="flex:1">') +
                    field('用户名', '<input type="text" id="apnNewUser" placeholder="可留空" style="flex:1">') +
                    field('密码', '<input type="password" id="apnNewPass" placeholder="可留空" style="flex:1">') +
                    field('认证类型', '<select id="apnNewAuth" style="flex:1">' + optsOf(APN_AUTH, 'none') + '</select>') +
                    field('APN 协议', '<select id="apnNewProto" style="flex:1">' + optsOf(APN_PROTO, 'IP') + '</select>') +
                    '<div style="text-align:right;margin-top:8px"><button class="btn primary sm" data-act="apnCreate">新建接入点</button></div>' +
                    alertBox(_rec
                        ? ('检测到运营商推荐 APN：<b>' + esc(_rec) + '</b>，填入上框后「新建接入点」再到左侧「选用」。')
                        : '国内卡一般只填 APN（cmnet）即可；创建后到左侧「选用」。', 'info')
            }) + '</div>';
    }


    /* ==================== Web 终端 (ttyd) ==================== */
    function pageTtyd() {
        return run(function () {
            return get('api/ttyd/get').catch(function () { return {}; }).then(function (d) {
                d = d || {};
                var en = Number(d.Enable) || 0;
                var run = Number(d.Running) || 0;
                var av = Number(d.Available) || 0;
                var toggles = '<button class="btn sm' + (en ? ' primary' : '') + '" data-act="ttydToggle" data-en="1"' + (av ? '' : ' disabled') + '>开启</button>' +
                    '<button class="btn sm' + (en ? '' : ' primary') + '" data-act="ttydToggle" data-en="0">关闭</button>';
                var stateLine = field('服务状态',
                    (av ? tag('已安装', 'green') : tag('未安装', 'red')) + ' ' +
                    (en ? tag('已开启', 'green') : tag('已关闭', 'gray')) + ' ' +
                    (run ? tag('运行中', 'green') : tag('未运行', 'gray')) +
                    '<span style="color:var(--muted,#6b7688);font-size:12px;margin-left:8px">端口 7681</span>');
                var ctrlLine = field('开关', toggles);
                var iframeHtml = en && av
                    ? '<iframe src="' + esc(location.protocol + '//' + location.hostname + ':7681/') +
                      '" style="width:100%;height:520px;border:1px solid var(--line);border-radius:10px;background:#000" ' +
                      'allow="clipboard-read; clipboard-write" loading="lazy"></iframe>'
                    : '<div class="empty" style="padding:40px 10px;color:var(--muted,#6b7688)">' +
                      (av ? 'Web 终端已关闭，点击上方「开启」后在此显示终端。' : 'ttyd 未安装，请先刷入含 Web 终端的固件。') + '</div>';
                $('#view').innerHTML =
                    card({
                        title: 'Web 终端', sub: '在浏览器中直接使用设备 shell', icon: 'code', color: 'c-blue', grad: 'g-blue',
                        body: stateLine + ctrlLine +
                            alertBox('终端以 root 权限运行，仅限设备内网使用。开启后同网段任何人可访问 7681 端口。', 'warn')
                    }) +
                    '<div style="margin-top:12px">' + iframeHtml + '</div>';
            });
        });
    }

    /* ==================== 网络增强：DNS转发 / 广告拦截 / IPv6端口转发 ==================== */
    function pageNetenh() {
        return run(function () {
            return get('api/netenhance/get').then(paintIf('netenh', paintNetenh));
        });
    }

    function paintNetenh(d) {
        d = d || {};
        var dns = d.Dns || {}, v6 = d.Ipv6 || {};
        var avail = d.Available === 1;
        if (!avail) {
            $('#view').innerHTML = '<div class="grid g2">' + card({
                title: '网络增强', sub: 'DNS 转发 / 广告拦截 / IPv6 端口转发', icon: 'globe', color: 'c-blue', grad: 'g-blue',
                body: alertBox('网络增强模块未就绪（缺少 netenhance.sh），请重新刷机。', 'warn')
            }) + '</div>';
            return;
        }
        var mode = dns.Mode || 'direct';
        var MODE_BTN = [['direct','直连'],['relay','DNS转发'],['adblock','广告拦截']].map(function (x) {
            return '<button class="band' + (mode === x[0] ? ' on' : '') +
                '" data-act="neDns" data-mode="' + x[0] + '">' + x[1] + '</button>';
        }).join('');
        var v6on = String(v6.Enable) === '1';
        var v6btn = '<button class="band' + (v6on ? ' on' : '') +
            '" data-act="neV6" data-enable="' + (v6on ? '0' : '1') + '">' +
            (v6on ? '已开启' : '已关闭') + '</button>';

        $('#view').innerHTML =
            '<div class="grid g2">' +
            card({
                title: 'DNS 转发与广告拦截', sub: '自定义上游 DNS，拦截广告域名', icon: 'globe', color: 'c-blue', grad: 'g-blue',
                body:
                    '<div style="display:flex;gap:8px;flex-wrap:wrap">' + MODE_BTN + '</div>' +
                    '<div style="color:var(--muted,#6b7688);font-size:12px;margin:8px 0;line-height:1.6">' +
                    '当前：' + esc(mode === 'adblock' ? '广告拦截' : mode === 'relay' ? 'DNS转发' : '系统直连') +
                    ' · dnsmasq ' + (dns.Running ? '<span class="t-green">运行中</span>' : '<span class="t-muted">未运行</span>') +
                    '<br>已拦截 <b class="t-red">' + (dns.Blocked || 0) + '</b> 次 · 规则库 <b>' + (dns.Rules || 0) + '</b> 条' +
                    '</div>' +
                    /* ★ 2026-12-16：拦截强度选项。轻度3.6万条(省12MB内存)，全量10万条(拦截更全)。 */
                    (mode === 'adblock' ? field('拦截强度',
                        '<span style="display:flex;gap:8px;flex-wrap:wrap">' +
                        '<button class="band' + ((dns.AdLevel || 'slim') === 'slim' ? ' on' : '') +
                        '" data-act="neAdLevel" data-level="slim" title="3.6万条主流广告域名，省约12MB内存">轻度拦截</button>' +
                        '<button class="band' + ((dns.AdLevel || 'slim') === 'full' ? ' on' : '') +
                        '" data-act="neAdLevel" data-level="full" title="anti-AD全量10万条，拦截更全但多占约12MB内存">全量拦截</button>' +
                        '</span>' +
                        '<div style="color:var(--muted,#6b7688);font-size:12px;margin-top:4px">轻度≈3.6万条（省内存）/ 全量≈10万条（拦截更全）；首次切全量需联网下载名单。</div>') : '') +
                    field('上游 DNS', '<input type="text" id="neUpstream" value="' + esc(dns.Upstream || '') +
                        '" placeholder="223.5.5.5,114.114.114.114" style="flex:1">') +
                    '<div style="display:flex;gap:6px;flex-wrap:wrap;margin-top:6px">' +
                    '<button class="btn primary sm" data-act="neDnsSave">保存上游 DNS</button>' +
                    '<button class="btn sm" data-act="neAdUpdate" title="从 anti-AD 官方源(anti-ad.net)更新广告域名库，约2.9MB">更新拦截名单</button>' +
                    '<button class="btn sm" data-act="neAdReset" title="清零拦截次数统计">清零计数</button>' +
                    '</div>' +
                    alertBox('切换后需重连 WiFi 生效。拦截域名解析，不拦 App 内置 IP。名单来自 anti-AD，可在线更新。', 'warn')
            }) +
            card({
                title: 'IPv6 端口转发', sub: '将外网 IPv6 端口映射到内网设备', icon: 'router', color: 'c-purple', grad: 'g-purple',
                body:
                    '<div style="color:var(--muted,#6b7688);font-size:12px;margin-bottom:8px;line-height:1.6">' +
                    'ip6tables：' + (v6.Available === 1 ? '<span class="t-green">可用</span>' : '<span class="t-red">不可用</span>') +
                    ' · 当前规则数：' + (v6.RuleCount || 0) +
                    '</div>' +
                    field('总开关', v6btn) +
                    field('转发规则', '<textarea id="neV6Rules" rows="4" style="flex:1;font-family:monospace;font-size:12px" placeholder="tcp,8080,192.168.0.50,80">' +
                        esc(v6.Rules || '') + '</textarea>') +
                    '<div style="color:var(--muted,#6b7688);font-size:12px;margin:4px 0;line-height:1.6">' +
                    '格式：协议,外网端口,内网IP,内网端口；多条用分号分隔。<br>' +
                    '例：tcp,8080,192.168.0.50,80;udp,5353,192.168.0.50,53</div>' +
                    '<div style="text-align:right;margin-top:6px"><button class="btn primary sm" data-act="neV6Save">保存并应用</button></div>' +
                    ((v6.Available !== 1) ? alertBox('内核不支持 ip6tables NAT，规则无法下发。', 'warn') : '')
            }) +
            '</div>';
    }

    function pageDhcp() {
        return run(function () {
            return get('api/dhcp/get').then(paintIf('dhcp', paintDhcp));
        });
    }

    function paintDhcp(d) {
        d = d || {};
        $('#view').innerHTML =
            '<div class="grid g2">' +
            card({
                title: 'DHCP / 后台地址', sub: '修改本机热点网段的地址分配', icon: 'router', color: 'c-blue',
                body:
                    alertBox('修改后<b>当前页面会失效</b>，请用新地址重开。', 'warn') +
                    field('后台地址', '<input type="text" id="dhIp" value="' + esc(d.Ip || '') + '" placeholder="192.168.0.1">') +
                    field('子网掩码', '<input type="text" id="dhMask" value="' + esc(d.Mask || '255.255.255.0') + '">') +
                    field('起始地址', '<input type="text" id="dhStart" value="' + esc(d.Start || '') + '" placeholder="192.168.0.100">') +
                    field('结束地址', '<input type="text" id="dhEnd" value="' + esc(d.End || '') + '" placeholder="192.168.0.200">') +
                    field('租期 (秒)', '<input type="text" id="dhTtl" value="' + esc(d.Ttl || '86400') + '">') +
                    '<div style="text-align:right;margin-top:6px"><button class="btn primary" data-act="dhcpSave">保存并重启热点</button></div>'
            }) +
            card({
                title: '当前生效值', sub: '来自 connman Tethering.DHCP', icon: 'signal', color: 'c-green', grad: 'g-green',
                right: '<button class="btn sm" data-act="reloadDhcp">刷新</button>',
                body: rows([
                    ['后台地址', esc(d.Ip || '--'), 'mono'],
                    ['子网掩码', esc(d.Mask || '--'), 'mono'],
                    ['起始地址', esc(d.Start || '--'), 'mono'],
                    ['结束地址', esc(d.End || '--'), 'mono'],
                    ['租期', esc(d.Ttl || '--'), 'mono']
                ])
            }) +
            '</div>';
    }

    /* ==================== 页 9：壁纸 ==================== */

    function pageWall() {
        return run(function () {
            return get('api/wall/list').then(function (d) { if (current === 'wall') paintWall(d); });
        });
    }

    function paintWall(wl) {
        wl = wl || {};
        /* 主题/透明度以接口返回值为准：以前 paintWall 只读全局 themeNow/alphaNow，
           外部改动后重绘仍用旧全局值，滑块与选中芯片不更新。 */
        if (wl.Theme) applyTheme(wl.Theme);
        if (wl.CardAlpha != null) applyCardAlpha(wl.CardAlpha);
        var items = wl.Items || [], cur = String(wl.Current || '');

        /* 当前壁纸预览：找到选中项的图片地址 */
        var curItem = null;
        for (var i = 0; i < items.length; i++) { if (String(items[i].id) === cur) { curItem = items[i]; break; } }
        var previewUrl = curItem ? (BASE + 'api/wall/img&i=' + esc(curItem.id)) : '';
        var previewName = curItem ? (curItem.name || esc(curItem.id)) : '默认背景';
        var preview = '<div class="wall-preview">' +
            (previewUrl
                ? '<div class="wp-bg" style="background-image:url(' + previewUrl + ')"></div>' +
                  '<div class="wp-fg" style="background-image:url(' + previewUrl + ')"></div>'
                : '') +
            '<div class="wp-veil"></div>' +
            '<div class="wp-cap"><b>当前背景</b>' +
            '<span class="wp-badge">' + previewName + '</span>' +
            '<span class="wp-badge">' + (curItem ? '已应用壁纸' : '系统默认') + '</span>' +
            '</div></div>';

        var check = '<span class="wp-check"><svg viewBox="0 0 24 24"><path d="M5 13l4 4L19 7"/></svg></span>';
        var walls = '<div class="wall' + (cur === '' ? ' on' : '') + '" data-wall="">' +
            '<div class="none">默认背景</div>' + check +
            '<div class="wm"><span>系统默认</span></div></div>' +
            items.map(function (w) {
                var on = String(w.id) === cur;
                var pre = w.preset ? '<span class="wp">预置</span>' : '';
                var del = w.preset ? '' :
                    '<span class="del" data-act="wallDel" data-id="' + esc(w.id) + '">删除</span>';
                return '<div class="wall' + (on ? ' on' : '') + '" data-wall="' + esc(w.id) + '">' +
                    '<img src="' + BASE + 'api/wall/img&i=' + esc(w.id) + '" alt="">' + check +
                    '<div class="wm"><span>' + fmtBytes(w.size) + '</span>' + pre + del + '</div></div>';
            }).join('');

        /* 主题做成双色渐变小圆球，选中带光环 */
        var themes = '<div class="wt-row">' + THEMES.map(function (th) {
            var grad = 'linear-gradient(135deg,' + th[2] + ',' + (th[3] || th[2]) + ')';
            return '<button class="wt' + (themeNow === th[0] ? ' on' : '') + '" data-act="wallTheme" data-theme="' + th[0] + '">' +
                '<i style="background:' + grad + '"></i><span>' + esc(th[1]) + '</span></button>';
        }).join('') + '</div>';

        /* 透明度快捷档：范围滑块取值与芯片一一对应 */
        var QUICK = [[30,'通透'],[50,'清爽'],[70,'均衡'],[88,'柔和'],[100,'纯净']];
        var chips = QUICK.map(function (q) {
            return '<button class="alpha-chip' + (alphaNow === q[0] ? ' on' : '') +
                '" data-alpha="' + q[0] + '">' + q[1] + '</button>';
        }).join('');

        function secTitle(icon, text, hint) {
            return '<div class="wsec-title">' +
                '<svg viewBox="0 0 24 24">' + icon + '</svg>' + text +
                (hint ? '<span class="wsec-hint">' + hint + '</span>' : '') + '</div>';
        }
        var ICON_IMG = '<rect x="3" y="3" width="18" height="18" rx="2"/><circle cx="8.5" cy="8.5" r="1.5"/><path d="M21 15l-5-5L5 21"/>';
        var ICON_PAL = '<circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="3"/><path d="M12 3v3M12 18v3M3 12h3M18 12h3"/>';
        var ICON_ALPHA = '<circle cx="12" cy="12" r="9"/><path d="M5 12h14"/>';

        $('#view').innerHTML =
            '<div class="grid">' +
            card({
                title: '壁纸', sub: '上传图片作为全局背景（固定在最底层，不影响内容显示）', icon: 'image', color: 'c-blue',
                right: '<button class="btn sm primary" data-act="wallUploadBtn">上传图片</button>' +
                    '<input type="file" id="wallFile" accept="image/*" style="display:none">',
                body: preview +
                    secTitle(ICON_IMG, '背景图片', '点击应用') +
                    '<div class="walls">' + walls + '</div>' +
                    '<div style="margin-top:10px;font-size:var(--fs-md);color:var(--muted,#6b7688)">支持 jpg/png/gif/webp，≤3MB。预置壁纸不可删。</div>' +
                    secTitle(ICON_PAL, '界面配色', '作用于整个界面的主色') + themes +
                    secTitle(ICON_ALPHA, '内容卡透明度', '数值越小越透，壁纸越明显') +
                    '<div class="alpha-row">' +
                        '<input type="range" id="wallAlpha" min="0" max="100" step="1" value="' + alphaNow + '">' +
                        '<span class="alpha-val" id="wallAlphaVal">' + alphaNow + '%</span>' +
                    '</div>' +
                    '<div class="alpha-quick">' + chips + '</div>'
            }) +
            '</div>';
    }

    /* ==================== 页 10：改串与调试 ==================== */

    function pageDebug() {
        return run(function () {
            return loadSim().catch(function () {}).then(paintIf('debug', paintDebug));
        });
    }

    function paintDebug() {
        var s1 = simSlot(1) || {}, s2 = simSlot(2) || {};

        function imeiCard(n, s) {
            return card({
                title: '卡槽 ' + n + ' 串号', sub: '独立修改本槽 IMEI', icon: 'sim',
                color: n === 1 ? 'c-blue' : 'c-cyan', grad: n === 1 ? '' : 'g-cyan',
                body:
                    field('当前 IMEI', '<b class="mono">' + esc(s.Imei || '--') + '</b>') +
                    field('新 IMEI', '<input type="text" id="dbgIm' + n + '" maxlength="15" placeholder="15 位数字">' +
                        '<button class="btn warn sm" data-act="imei" data-slot="' + n + '">修改</button>') +
                    field('AT 指令', '<input type="text" id="dbgAt' + n + '" placeholder=\'示例：AT+SPIMEI=' + (2 - n) + ',"15位IMEI" 或 AT+CSQ\'>' +
                        '<button class="btn primary sm" data-act="atSend" data-slot="' + n + '">发送</button>')
            });
        }

        $('#view').innerHTML =
            '<div class="grid g2">' + imeiCard(1, s1) + imeiCard(2, s2) + '</div>' +
            dbgConsoleHTML();
    }

    /* 合并 AT 控制台的持久日志：改串/发 AT 后页面会 loadSim 重绘，
       重绘把 #dbgOut 的 innerHTML 冲掉，靠这个数组回填，历史不清空。 */
    var DBG_LOG = [];
    function atOut(text, kind) {
        DBG_LOG.push({ t: text, k: kind || '' });
        var box = $('#dbgOut');
        if (!box) return;
        box.innerHTML += '\n<span class="' + (kind || '') + '">' + esc(text) + '</span>';
        box.scrollTop = box.scrollHeight;
    }
    function dbgConsoleHTML() {
        var body = DBG_LOG.map(function (e) {
            return '\n<span class="' + e.k + '">' + esc(e.t) + '</span>';
        }).join('');
        return '<div class="console" id="dbgOut">' + body + '</div>';
    }

    /* ==================== 页 11：系统管理 ==================== */

    function pageSys() {
        return run(function () {
            return loadSys().catch(function () {}).then(paintIf('sys', paintSys));
        });
    }

    /* 电池管理卡片。数据取自 api/get/sys 的 Battery 段（dev.cgi 实时读 sysfs）。
       充电判据以后端的 Status 为准——它取的是充电 IC sgm4154x-charger/status，
       内核 battery/status 在本机不可信（插着快充仍报 "Not charging"）。
       电流后端已按「充电为负、放电为正」统一过符号，这里直接显示。 */
    function battCard(bt) {
        if (!bt) return '';
        var cap = Number(bt.Capacity) || 0;
        var st = String(bt.Status || '');
        var charging = (st === 'Charging' || st === 'Full');
        var cur = Number(bt.CurrentMa);
        if (isNaN(cur)) cur = 0;
        var cf = Number(bt.ChargeFull) || 0;
        var ttf = Number(bt.TimeToFull) || 0;

        return '<div style="margin-top:14px">' + card({
            title: '电池管理', sub: '充电状态与充电参数', icon: 'batt', color: 'c-green', grad: 'g-green',
            body: rows([
                ['电池电量', '<span class="' + (cap < 20 ? 't-red' : 't-green') + '">' + cap + '%</span>'],
                ['充电状态', '<span class="' + (charging ? 't-green' : 't-muted') + '">' + chgText(st) + '</span>'],
                ['当前电流', cur + ' mA'],
                ['电池电压', ((Number(bt.VoltageMv) || 0) / 1000).toFixed(2) + ' V'],
                ['电池温度', (Number(bt.TempC) || 0).toFixed(1) + ' ℃'],
                ['满充容量', cf ? Math.round(cf / 1000) + ' mAh' : '--'],
                ['剩余充满', (charging && ttf > 0) ? fmtDur(ttf) : '--'],
                ['充电类型', esc(bt.ChargeType || '--')]
            ]) +
            '<div style="height:1px;background:#e6ebf2;margin:12px 0"></div>' +
            field('充电上限 (%)', '<input type="number" id="battMax" min="20" max="100" step="1" placeholder="100" style="flex:1 1 80px" title="充到该电量即停止充电、由 USB 直供电；跌到上限-5%恢复充电。100=不限制" value="' +
                (Number(bt.ChgStop) || 100) + '">' +
                '<button class="btn primary sm" data-act="battRange">保存</button>') +
            '<div style="font-size:var(--fs-md);color:var(--muted,#6b7688);margin-top:6px">默认 100（充满为止）；设为 80 则充到 80% 停充直供。</div>' 
        }) + '</div>';
    }

    /* OTA 弹窗 */
    function otaModal() {
        var m = document.getElementById('otaModal');
        if (!m) {
            m = document.createElement('div');
            m.id = 'otaModal';
            m.style.cssText = 'position:fixed;inset:0;z-index:9999;display:none;' +
                'align-items:center;justify-content:center;background:rgba(6,12,26,.72);padding:20px';
            m.innerHTML = '<div style="background:var(--card,#fff);border-radius:16px;' +
                'padding:26px 24px;max-width:420px;width:100%;box-shadow:0 20px 60px rgba(0,0,0,.4);color:var(--txt,#1f2937)">' +
                '<div style="font-size:var(--fs-xl,20px);font-weight:700;margin-bottom:6px" id="otaModalTitle">检查更新</div>' +
                '<div id="otaModalBody" style="font-size:var(--fs-md,14px);line-height:1.7;margin:14px 0;word-break:break-all"></div>' +
                '<div id="otaModalProgress" style="display:none;font-size:12px;color:var(--muted,#6b7688);' +
                'white-space:pre-wrap;max-height:160px;overflow:auto;margin:10px 0"></div>' +
                '<div id="otaModalBtns" style="display:flex;gap:10px;justify-content:flex-end;margin-top:20px"></div>' +
                '</div>';
            document.body.appendChild(m);
        }
        return m;
    }
    function otaShowDialog(title, bodyHtml, buttons) {
        var m = otaModal();
        document.getElementById('otaModalTitle').textContent = title;
        document.getElementById('otaModalBody').innerHTML = bodyHtml;
        var box = document.getElementById('otaModalBtns');
        box.innerHTML = '';
        buttons.forEach(function (b) {
            var btn = document.createElement('button');
            btn.className = 'btn ' + (b.cls || 'sm');
            btn.textContent = b.text;
            btn.onclick = b.onClick;
            box.appendChild(btn);
        });
        var pg = document.getElementById('otaModalProgress');
        pg.style.display = 'none'; pg.textContent = '';
        m.style.display = 'flex';
    }
    function otaLoading(text) {
        var m = otaModal();
        document.getElementById('otaModalTitle').textContent = '云端更新';
        document.getElementById('otaModalBody').innerHTML =
            '<div style="display:flex;align-items:center;gap:14px;min-height:90px">' +
            '<div class="ota-spin" style="width:30px;height:30px;border:3px solid rgba(128,140,160,.3);' +
            'border-top-color:var(--accent,#3b82f6);border-radius:50%;animation:ota-spin .8s linear infinite;flex:none"></div>' +
            '<div style="font-size:var(--fs-md,14px);color:var(--txt,#1f2937)" id="otaLoadingText">' + otaEsc(text || '正在检查更新，请稍候…') + '</div></div>' +
            '<style>@keyframes ota-spin{to{transform:rotate(360deg)}}</style>';
        document.getElementById('otaModalBtns').innerHTML = '';
        var pg = document.getElementById('otaModalProgress'); pg.style.display = 'none'; pg.textContent = '';
        m.style.display = 'flex';
    }
    function otaCloseDialog() { var m = document.getElementById('otaModal'); if (m) m.style.display = 'none'; }
    function otaEsc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, function (c) {
        return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }

    var OTA_TIMER = null, OTA_SHOWN = 0, OTA_TARGET = 0, OTA_ANIM = null;
    function otaDrawProgress(v) {
        var pg = document.getElementById('otaModalProgress');
        if (!pg) return;
        pg.style.display = 'block';
        var bar = document.getElementById('otaPctBar'), txt = document.getElementById('otaPctText');
        if (bar) bar.style.width = v + '%';
        if (txt) txt.textContent = v + '%';
    }
    function otaEnsureProgressDOM() {
        var pg = document.getElementById('otaModalProgress');
        if (pg && !document.getElementById('otaPctBar')) {
            pg.innerHTML = '<div style="display:flex;justify-content:space-between;margin-bottom:5px">' +
                '<span>升级进度</span><span id="otaPctText">0%</span></div>' +
                '<div style="height:8px;background:rgba(128,140,160,.25);border-radius:4px;overflow:hidden">' +
                '<div id="otaPctBar" style="height:100%;width:0%;background:linear-gradient(90deg,var(--accent-2,#06b6d4),var(--accent,#3b82f6));' +
                'border-radius:4px;transition:width .35s ease"></div></div>';
        }
        if (pg) pg.style.display = 'block';
    }
    // 显示值平滑逼近目标值：避免后端瞬间跳变导致"10%直接完成"
    function otaAnimate() {
        if (OTA_ANIM) return;
        OTA_ANIM = setInterval(function () {
            var diff = OTA_TARGET - OTA_SHOWN;
            if (diff <= 0) { if (OTA_SHOWN !== OTA_TARGET) { OTA_SHOWN = OTA_TARGET; otaDrawProgress(OTA_SHOWN); } clearInterval(OTA_ANIM); OTA_ANIM = null; return; }
            OTA_SHOWN += Math.max(1, Math.ceil(diff * 0.18));
            if (OTA_SHOWN > OTA_TARGET) OTA_SHOWN = OTA_TARGET;
            otaDrawProgress(OTA_SHOWN);
        }, 90);
    }
    /* ★ 2026-12-16 v2：单通道检查——check 带 url（后端 single 模式只校验该源），
       前端轮询 checkresult（已加 NO_CACHE，不会再缓存 running 转圈）。
       同版本 hasUpdate=0 → 只显示"已是最新"，无升级按钮。 */
    /* ★ 2026-12-16：版本比较函数放全局——otaCheckChannel 和 otaCheck 都要用。
       之前定义在 case 'otaCheck' 内部(块级作用域)，otaGitee/otaGitHub 按钮
       调用 otaCheckChannel 时触发 "otaVerCur is not defined"。 */
    function otaVerCur() {
        var v = (document.getElementById('ver') || {}).textContent || '';
        return String(v).replace(/^v/i, '').trim();
    }
    function otaVerNewer(a, b) {
        var pa = String(a || '0').split('.').map(function (x) { return parseInt(x, 10) || 0; });
        var pb = String(b || '0').split('.').map(function (x) { return parseInt(x, 10) || 0; });
        for (var i = 0; i < Math.max(pa.length, pb.length); i++) {
            var x = pa[i] || 0, y = pb[i] || 0;
            if (x > y) return true;
            if (x < y) return false;
        }
        return false;
    }

    function otaCheckChannel(url, name) {
        otaLoading('正在通过 ' + name + ' 检查更新…');
        run(function () {
            return act('api/update/check', { url: url }).then(function () {
                var tries = 0;
                function poll() {
                    tries++;
                    return get('api/update/checkresult').then(function (d) {
                        d = d || {};
                        if (d.state === 'running') {
                            if (tries > 90) throw new Error('检查超时');
                            otaLoading('正在通过 ' + name + ' 检查（' + tries + 's）…');
                            return new Promise(function (r) { setTimeout(r, 1000); }).then(poll);
                        }
                        if (d.state !== 'success') throw new Error(d.msg || '检查失败');
                        var cur = otaVerCur() || (d.local && d.local !== '(未记录)' ? d.local : '--');
                        var hasNew = !!d.hasUpdate && otaVerNewer(d.remote, cur);
                        var body = '<div style="color:var(--muted,#6b7688);margin-bottom:6px">下载源</div>' +
                            '<div style="font-weight:600;margin-bottom:10px">' + otaEsc(name) + '</div>' +
                            '<div style="color:var(--muted,#6b7688);margin-bottom:6px">当前版本</div>' +
                            '<div style="font-size:var(--fs-lg,16px);font-weight:600;margin-bottom:12px">' + otaEsc(cur) + '</div>' +
                            '<div style="color:var(--muted,#6b7688);margin-bottom:6px">服务器版本</div>' +
                            '<div style="font-size:var(--fs-lg,16px);font-weight:700;color:var(--accent,#3b82f6);margin-bottom:6px">' + otaEsc(d.remote || '--') + '</div>' +
                            '<div>' + otaEsc(d.note || '无说明') + '</div>';
                        var btns = [];
                        if (hasNew) {
                            btns.push({ text: '从 ' + name + ' 升级', cls: 'primary sm', onClick: function () {
                                otaLoading('正在通过 ' + name + ' 下发升级…');
                                run(function () {
                                    return act('api/update/apply', { url: url }).then(function (r) {
                                        if (r && r.ok === false) throw new Error(r.msg || '下发失败');
                                        otaPollStart();
                                    });
                                }).catch(function (e) {
                                    otaShowDialog('更新失败', otaEsc(e.message || e), [
                                        { text: '关闭', cls: 'sm', onClick: otaCloseDialog }
                                    ]);
                                });
                            }});
                        }
                        btns.push({ text: '关闭', cls: 'sm', onClick: otaCloseDialog });
                        otaShowDialog(hasNew ? '发现新版本 · ' + name : '已是最新版本 · ' + name, body, btns);
                    });
                }
                return poll();
            });
        }).catch(function (e) {
            otaShowDialog('检查失败', name + '：' + otaEsc(e.message || e), [
                { text: '关闭', cls: 'sm', onClick: otaCloseDialog }
            ]);
        });
    }

    function otaPollOnce() {
        return get('api/update/status').then(function (st) {
            st = st || {};
            var pct = Number(st.progress) || 0;
            otaEnsureProgressDOM();
            if (pct > OTA_TARGET) OTA_TARGET = pct;
            otaAnimate();
            if (st.state === 'running') {
                if (!OTA_TIMER) OTA_TIMER = setInterval(otaPollOnce, 800);
            } else {
                if (OTA_TIMER) { clearInterval(OTA_TIMER); OTA_TIMER = null; }
                OTA_TARGET = 100; otaAnimate();   // 完成前先把进度走满
                var done = function () {
                    if (st.state === 'success') {
                        otaShowDialog('升级完成', '设备即将自动重启，重启后即为新版本。', [
                            { text: '关闭', cls: 'sm', onClick: otaCloseDialog }
                        ]);
                    } else if (st.state === 'failed') {
                        otaShowDialog('升级失败', '升级未完成，请稍后重试。', [
                            { text: '关闭', cls: 'sm', onClick: otaCloseDialog }
                        ]);
                    }
                };
                setTimeout(done, OTA_SHOWN >= 100 ? 200 : 1100);
            }
        }, function () {});
    }

    /* ===== 广告名单更新进度对话框（复用 otaModal 的DOM/样式）===== */
    var AD_TIMER = null;
    function adProgressShow(pct, msg) {
        var m = otaModal();
        document.getElementById('otaModalTitle').textContent = '更新拦截名单';
        var pg = document.getElementById('otaModalProgress');
        pg.style.display = 'block';
        var bar = document.getElementById('otaPctBar'), txt = document.getElementById('otaPctText');
        if (!bar) {
            pg.innerHTML = '<div style="display:flex;justify-content:space-between;margin-bottom:5px">' +
                '<span id="adProgMsg">准备中…</span><span id="otaPctText">0%</span></div>' +
                '<div style="height:8px;background:rgba(128,140,160,.25);border-radius:4px;overflow:hidden">' +
                '<div id="otaPctBar" style="height:100%;width:0%;background:linear-gradient(90deg,var(--accent-2,#06b6d4),var(--accent,#3b82f6));' +
                'border-radius:4px;transition:width .35s ease"></div></div>' +
                '<div style="font-size:11px;color:var(--muted,#6b7688);margin-top:6px">来源：anti-AD 公开名单</div>';
        }
        var bar2 = document.getElementById('otaPctBar'), txt2 = document.getElementById('otaPctText');
        if (bar2) bar2.style.width = pct + '%';
        if (txt2) txt2.textContent = pct + '%';
        var msgEl = document.getElementById('adProgMsg');
        if (msgEl) msgEl.textContent = msg || '';
        document.getElementById('otaModalBtns').innerHTML = '';
        document.getElementById('otaModal').style.display = 'flex';
    }
    function adProgressPoll() {
        return get('api/netenhance/adprogress').then(function (st) {
            st = st || {};
            var pct = Number(st.pct) || 0;
            adProgressShow(pct, st.msg || '');
            if (st.state === 'running') {
                if (!AD_TIMER) AD_TIMER = setInterval(adProgressPoll, 600);
            } else {
                if (AD_TIMER) { clearInterval(AD_TIMER); AD_TIMER = null; }
                adProgressShow(100, st.msg || '');
                var ok = st.state === 'success';
                var box = document.getElementById('otaModalBtns');
                box.innerHTML = '';
                var btn = document.createElement('button');
                btn.className = 'btn primary sm';
                btn.textContent = '关闭';
                btn.onclick = function () {
                    otaCloseDialog();
                    if (ok) { pageNetenh(); toast('拦截名单已更新', 'ok'); }
                };
                box.appendChild(btn);
                if (!ok) toast('名单更新失败，已保留原名单', 'warn');
            }
        }, function () {
            if (AD_TIMER) { clearInterval(AD_TIMER); AD_TIMER = null; }
            otaCloseDialog();
            toast('无法获取更新进度', 'warn');
        });
    }
    function adProgressStart() {
        if (AD_TIMER) { clearInterval(AD_TIMER); AD_TIMER = null; }
        adProgressShow(0, '正在连接 anti-AD 源站…');
        if (!AD_TIMER) AD_TIMER = setInterval(adProgressPoll, 600);
        adProgressPoll();
    }

    function otaPollStart() {
        OTA_SHOWN = 0; OTA_TARGET = 0;
        if (OTA_ANIM) { clearInterval(OTA_ANIM); OTA_ANIM = null; }
        otaEnsureProgressDOM(); otaDrawProgress(0);
        if (!OTA_TIMER) { otaPollOnce(); OTA_TIMER = setInterval(otaPollOnce, 800); }
    }

    function paintSys() {
        var sys = S.sys || {}, st = S.state || {};
        /* ★ 2026-12-16：两通道直接在系统页并排显示（Gitee主/GitHub备），
           每个按钮走各自单源检查，不再藏进"检查更新"二级弹窗。 */
        var giteeBtn = '<button class="btn primary sm" data-act="otaGitee" title="国内源，速度快">Gitee 更新</button>';
        var githubBtn = '<button class="btn sm" data-act="otaGitHub" title="备用源，全球可达">GitHub 更新</button>';
        var otaCardHTML = card({
            title: '云端更新', sub: '双通道 · 在线升级固件', icon: 'cloud', color: 'c-teal', grad: 'g-teal',
            body: '<div style="display:flex;gap:8px;flex-wrap:wrap">' + giteeBtn + githubBtn + '</div>' +
                '<div style="color:var(--muted,#6b7688);font-size:12px;margin-top:6px">Gitee 国内快（主）/ GitHub 备用，各查各源。</div>'
        });
        var battCardHTML = battCard(sys.Battery);
        $('#view').innerHTML =
            '<div class="grid g3">' +
            card({
                title: '重启设备', sub: '重启后热点短暂中断', icon: 'refresh', color: 'c-blue',
                body: '<button class="btn primary" data-act="power" data-mode="reboot">立即重启</button>'
            }) +
            card({
                title: '关机', sub: '需手动重新上电', icon: 'power', color: 'c-orange', grad: 'g-orange',
                body: '<button class="btn warn" data-act="power" data-mode="poweroff">立即关机</button>'
            }) +
            card({
                title: '恢复出厂设置', sub: '恢复设置，保留数据', icon: 'close', color: 'c-red', grad: 'g-red',
                body: '<button class="btn danger" data-act="reset">恢复出厂设置</button>'
            }) +
            '</div>' +
            otaCardHTML +
            battCardHTML +
            '<div style="margin-top:14px">' + card({
                title: '设备信息', sub: '系统与固件版本', icon: 'chip', color: 'c-purple', grad: 'g-purple',
                body: rows([
                    ['型号', genTag(st.wifi_gen || (st.hotspot && st.hotspot.wifi_gen))],
                    ['设备名称', 'SZ50'],
                    ['设备标识', esc(sys.DeviceId || stateStatic('device_id') || '--'), 'mono'],
                    ['系统编译', esc(sys.BuildDate || '--')],
                    ['系统版本', esc(sys.EtcVersion || '--'), 'mono'],
                    ['系统构建', esc(sys.OsVersion || '--'), 'mono'],
                    ['基带版本', esc(sys.ModemRevision || '--'), 'mono'],
                    ['运行时长', fmtDur(st.uptime || sys.Uptime)],
                    ['守护进程', (Number(st.pid) > 0 ? tag('运行中 (pid ' + st.pid + ')', 'green') : tag('未运行', 'red'))]
                ])
            }) + '</div>';
    }

    /* ==================== 事件 ==================== */

    /* 壁纸同时铺两处：
       #bg   —— 全局背景层，固定在视口最底（z-index:-1），内容全部盖在它上面，
                所以它只当背景，不影响任何内容的显示和可读性；
       #side —— 侧边栏，沿用原来「深色蒙版 + 图片」的做法，保证导航文字始终清晰。
       background-image 不能过渡，直接换是「啪」一下。这里用第二层 #bg2 做交叉
       淡入：新图先画在 #bg2 上淡入（0.45s），完成后转交 #bg、#bg2 淡出，
       两张图在交接瞬间内容一致，看不出接缝。
       wallGen 是代际计数器：连续换壁纸时，旧一轮的交接回调自动作废，
       不会把已过时的图转正。 */
    var wallGen = 0;
    function wallApply() {
        var id = wallApply.id;
        var url = id ? 'url("' + BASE + 'api/wall/img&i=' + id + '")' : '';
        var side = $('#side');
        if (side) {
            side.style.backgroundImage = id
                ? 'linear-gradient(180deg, rgba(12,22,44,.74) 0%, rgba(12,22,44,.88) 100%), url("' +
                    BASE + 'api/wall/img&i=' + id + '")'
                : '';
        }
        var bg = $('#bg'), bg2 = $('#bg2');
        if (!bg || !bg2) {                   // 没有第二层（极端旧页面）就直切
            if (bg) bg.style.backgroundImage = url;
            return;
        }
        var g = ++wallGen;
        bg2.style.backgroundImage = url;
        void bg2.offsetWidth;                // 强制回流，保证从 opacity 0 起跳
        bg2.classList.add('on');
        setTimeout(function () {
            if (g !== wallGen) return;       // 已被新一轮换图接管
            bg.style.backgroundImage = url;
            bg2.classList.remove('on');
            setTimeout(function () {         // 淡出完再清图，省一份解码常驻
                if (g === wallGen) bg2.style.backgroundImage = 'none';
            }, 500);
        }, 480);
    }

    /* 界面配色：作用于整个 WebUI 的主色（圆环/按钮/标签/图标底/页标题/侧栏 logo）。
       键名与后端 /mnt/data/fyapp/wall/theme 里存的值、app.css 的 html[data-theme=...] 一一对应；
       blue 是默认，不设 data-theme（:root 里就是它）。 */
    var THEMES = [
        ['blue',   '蓝色', '#2f6fe4', '#5b9dfb'],
        ['green',  '绿色', '#15803d', '#22c55e'],
        ['pink',   '粉色', '#ec4899', '#f9a8d4'],
        ['trendy', '新潮', '#7c3aed', '#a78bfa'],
        ['geek',   '极客', '#0e7490', '#22d3ee']
    ];
    var themeNow = 'blue';
    var alphaNow = 88;

    function themeName(key) {
        for (var i = 0; i < THEMES.length; i++) { if (THEMES[i][0] === key) return THEMES[i][1]; }
        return '蓝色';
    }

    function applyTheme(key) {
        var known = false;
        for (var i = 0; i < THEMES.length; i++) { if (THEMES[i][0] === key) { known = true; break; } }
        if (!known) key = 'blue';
        themeNow = key;
        if (key === 'blue') document.documentElement.removeAttribute('data-theme');
        else document.documentElement.setAttribute('data-theme', key);
        /* 记一份到本地：下次打开先用缓存画上，避免「先蓝后变」闪一下 */
        try { localStorage.setItem('fyappTheme', key); } catch (e) {}
    }

    /* 内容卡透明度：后端存的是 0~100 的整数，前端用 0~1 的小数喂给
       CSS 变量 --card-alpha，控制白色内容卡的透明程度（100=不透明白）。 */
    function applyCardAlpha(pct) {
        pct = Math.round(Number(pct));
        if (!(pct >= 0 && pct <= 100)) pct = 88;
        alphaNow = pct;
        document.documentElement.style.setProperty('--card-alpha', (pct / 100).toFixed(2));
        try { localStorage.setItem('fyappAlpha', String(pct)); } catch (e) {}
        var el = document.getElementById('wallAlpha');
        if (el) el.value = String(pct);
        var lb = document.getElementById('wallAlphaVal');
        if (lb) lb.textContent = pct + '%';
    }

    function bindWallpaper() {
        get('api/wall/list').then(function (d) {
            applyTheme((d && d.Theme) || 'blue');
            if (d && d.CardAlpha != null) applyCardAlpha(d.CardAlpha);
            var cur = String(d.Current || '');
            if (!cur) return;
            wallApply.id = cur;
            wallApply();
        }).catch(function () {});
    }

    /* 保存类操作成功后重画当前页，目标是「不用手动点刷新」：
       ① dropCache 后强制整块重画——增量更新会跳过 <select>/<input>，保存完下拉框
          还停在旧值，看着像没保存成功；
       ② 部分读接口是守护进程每 5~12s 才落一次的快照，保存后立刻读可能仍是旧值，
          故 3s 后再整块重画一次兜底（等效于用户点一次刷新）。
       NO_REPAINT 页面平时后台不重画正文，只有这里会补画一次——刚点完保存，
       用户不会正在输入，冲掉正在填的控件的风险很低。 */
    var AFTER_TIMERS = [];
    function clearAfterTimers() {
        for (var i = 0; i < AFTER_TIMERS.length; i++) clearTimeout(AFTER_TIMERS[i]);
        AFTER_TIMERS = [];
    }
    function afterAction(reload, soft) {
        return function () {
            if (!reload) return;
            var _pg = current;
            clearAfterTimers();
            PAGE_DIRTY[_pg] = false;
            /* 2026-12-18 xiuzheng: qiekai hou bu jishi shuaxin / shoudong shuaxin yao jiazai hen jiu
               yuanyin: mei ci dou HARD_RENDER = true -> patchInto dui #view zhijie innerHTML
               chongjian = zheng ye DOM tuidao zhonghua (baiping shubai haomiao~shumiao,
               shuru/huidong zhuangtai quandiu), zai diejia 6 ge chonghui dian.
               soft=true (zhi gai shuzhi de caozuo) -> zou zengliang gengxin, bu ying chonghui.
               ★ 2026-12-19：soft 模式下把重绘点从 6 个降到 3 个（0/1.2s/4s）。
                 原来 6 次 × 每页都会 (5s/8s/12s 也刷) 与调用方自己的后续轮询叠加，
                 实测切一下开关触发的 GET 可达 10+ 次。soft 操作（WiFi/流量/踢客户端等）
                 设备端一次就定值，多余的重绘只是白耗。 */
            var hard = !soft;
            var delays = soft ? [0, 1200, 4000] : [0, 1200, 2800, 5000, 8000, 12000];
            for (var i = 0; i < delays.length; i++) {
                (function (ms) {
                    AFTER_TIMERS.push(setTimeout(function () {
                        if (current !== _pg) return;
                        if (current === _pg && hard && !pageEditing()) HARD_RENDER = true;
                        dropCache();
                        reload();
                    }, ms));
                })(delays[i]);
            }
        };
    }

    /* 黑白名单的写操作后端已确认过（写完会回读名单文件校验），但面板读的是守护进程
       每 10s 才落一次的快照，操作完立刻重画会看到改动前的列表，像是「点了没反应」。
       这里先就地改本地快照，下一次采集自然校正。 */
    function macPatch(op, mac) {
        var st = S.state;
        if (!st) return;
        var m = String(mac || '').toLowerCase();
        function add(k) {
            st[k] = (st[k] || []).filter(function (x) { return x !== m; }).concat([m]);
        }
        function del(k) {
            st[k] = (st[k] || []).filter(function (x) { return x !== m; });
        }
        switch (op) {
            case 'block':   del('allowed'); add('blocked'); st.acl_mode = 'blacklist'; break;
            case 'unblock': del('blocked'); break;
            case 'allow':   del('blocked'); add('allowed'); st.acl_mode = 'whitelist'; break;
            case 'unallow': del('allowed'); break;
        }
        (st.clients || []).forEach(function (c) {
            if (String(c.mac).toLowerCase() !== m) return;
            if (op === 'block') c.blocked = 1;
            else if (op === 'unblock') c.blocked = 0;
        });
    }

    function onViewClick(e) {
        var t = e.target.closest ? e.target.closest('[data-act],[data-go],[data-sw],[data-wall]') : null;
        if (!t) return;
        var go2 = t.getAttribute('data-go');
        if (go2) { go(go2); return; }

        /* 壁纸点击应用 */
        var wall = t.getAttribute('data-wall');
        if (wall !== null && !t.hasAttribute('data-act')) {
            var id = wall;
            run(function () {
                return act('api/wall/active', { id: id }, true).then(function (d) {
                    toast((d && d.msg) || '已应用', 'ok');
                    /* 选「默认背景」时 id 为空串，wallApply 会把两处壁纸都清掉 */
                    wallApply.id = id;
                    wallApply();
                    $$('#view .wall').forEach(function (w) {
                        w.classList.toggle('on', w.getAttribute('data-wall') === id);
                    });
                });
            });
            return;
        }

        /* 开关 */
        var swId = t.getAttribute('data-sw');
        if (swId) {
            if (t.classList.contains('dis')) return;
            if (swId === 'hs') {
                var on = !t.classList.contains('on');
                hsHold(on);
                /* 立即按乐观值重画一次：设备侧拉起热点实测要 ~6s（hs_stop+hs_start+
                   hostapd 初始化+上线轮询），这期间没有任何事件会触发 paintWifi
                   （wifi 页在 NO_REPAINT 里，后台刷新只画统计卡），光靠 HS_HOLD
                   记着期望值是画不出来的——开关会干等 6 秒不动。
                   pageWifi() 走缓存是毫秒级，且结构没变只会增量打补丁，不会闪。 */
                pageWifi();
                run(function () {
                    return act('api/wifi/onoff', { on: on })
                        .then(afterAction(pageWifi, true), function (e) {
                            /* 失败就不要继续显示乐观值，交给下一次快照说真话 */
                            hsHoldClear();
                            pageWifi();
                            throw e;
                        });
                });
            } else if (swId.indexOf('fly') === 0) {
                var slot = Number(swId.replace('fly', ''));
                var fly = !t.classList.contains('on');
                run(function () {
                    return act('api/set/sim/flight', { slot: slot, fly: fly }).then(afterAction(pageSim, true));
                });
            } else if (swId === 'hidden') {
                var h = !t.classList.contains('on');
                run(function () {
                    return act('api/wifi/hidden', { on: h }).then(afterAction(pageWifi, true));
                });
            }
            return;
        }

        var a = t.getAttribute('data-act');
        if (!a) return;
        var mac = t.getAttribute('data-mac') || '';

        /* 频段/信道现在是运行时切换（connman 销毁并重建 AP 接口逼驱动重初始化射频，
           不重启整机、不掉网），信道没变则不打扰。 */
        if (a === 'wifiChannel') {
            var _w = S.wifi || {};
            var _is5 = String(_w.Mode || '').toUpperCase().indexOf('5G') >= 0;
            var _cur = Number(_w.Channel) || (_is5 ? 36 : 1);
            if (Number($('#wifiCh').value) === _cur) { toast('信道未变化', 'ok'); return; }
        }

        /* 慢写操作即时反馈：这些动作后端要跑 1~3s（重启热点/切卡槽/写 NV），
           不先给提示用户会以为「点了没反应」而反复点（2026-09-23 反馈）。
           先弹「执行中」toast 并禁用按钮；成功后 act 的结果 toast 会覆盖它，
           失败时 run() 的 err toast 覆盖、页面轮询会恢复按钮。 */
        var SLOW_MSG = {
            wifiMode: '正在切换频段…',
            wifiChannel: '正在保存信道…',
            wifiSave: '正在保存 WiFi 名称与密码…',
            wifiSaveAll: '正在保存全部 WiFi 设置…',
            simSwitch: '正在切换 SIM 卡槽，网络将短暂中断…',
            netmode: '正在设置网络模式…',
            bandLock: '正在下发锁频…',
            bandClean: '正在解锁频段…',
            cellLock: '正在锁小区，网络将短暂中断…',
            cellUnlock: '正在解锁小区…',
            smsSend: '正在发送短信…'
        };
        if (SLOW_MSG[a]) {
            toast(SLOW_MSG[a]);
            t.disabled = true;
        }

        switch (a) {
            case 'simSwitch':
                run(function () {
                    return act('api/set/sim/switch', { slot: Number(t.getAttribute('data-slot')) })
                        .then(function (d) {
                            /* ★★ 2026-12-19 重构：切卡后**渐进密集轮询**，替代原来固定的
                               [15s,22s,30s,40s] 四个时间点。
                               原做法的问题（用户反馈「切卡时两张卡数据不及时刷新」）：
                                 实测切卡 8~30s 才真正切过去，而 0~15s 这段**完全无反馈**，
                                 面板停在旧数据，用户以为没反应；而且只在 4 个孤立时刻刷新，
                                 中间状态变化全被跳过（像是卡二已切好但信号还没起来这类过程态）。
                               ★ 新做法：先立刻刷一次（让「切换中」立即可见），然后按
                                 1.5s→2s→3s→4s→6s 渐进拉长（前密后疏），最多 ~45s。
                                 · 前 12s 每 1.5s 一次 → 切换动作本身立刻有反馈
                                 · 之后逐步放宽 → 等搜网/注册，不把设备打满
                                 · 一旦检测到「数据卡已指向目标槽」就提前收敛到 3s 慢速，
                                   避免空转（自定义条件见下面 _swProbe 注释）
                               ★ 每轮都 dropCache()：sim/state 都强制重取，
                                 保证两张卡的 Signal/Reg/ActText 都是新值。 */
                            afterAction(pageSim, true)();
                            var _wantSlot = Number(t.getAttribute('data-slot'));
                            /* 渐进密集轮询：0s 立即 → 1.5s → 3s → 4.5s → 6s → 8s → 11s →
                               14s → 18s → 22s → 27s → 33s → 40s（前密后疏，共 13 拍，约 40s） */
                            var _seq = [0, 1500, 3000, 4500, 6000, 8000, 11000, 14000, 18000, 22000, 27000, 33000, 40000];
                            var _settled = 0;
                            var _handles = [];
                            for (var i = 0; i < _seq.length; i++) {
                                (function (idx) {
                                    var _h = setTimeout(function () {
                                        if (current !== 'sim') return;
                                        dropCache();
                                        pageSim().then(function () {
                                            /* 收敛：数据卡已指向目标槽 → 切换动作完成，
                                               剩下只是等搜网，停掉后续高频刷新，只补一次稳定确认。 */
                                            var _d = S.sim || {};
                                            if (!_settled && Number(_d.ActiveSlot) === _wantSlot) {
                                                _settled = 1;
                                                for (var k = idx + 1; k < _handles.length; k++) {
                                                    clearTimeout(_handles[k]);
                                                }
                                                _handles.push(setTimeout(function () {
                                                    if (current !== 'sim') return;
                                                    dropCache();
                                                    pageSim();
                                                }, 4000));
                                            }
                                        }).catch(function () {});
                                    }, _seq[idx]);
                                    _handles.push(_h);
                                    AFTER_TIMERS.push(_h);
                                })(i);
                            }
                        });
                });
                break;
            case 'netmode':
                var sn = Number(t.getAttribute('data-slot'));
                var md = Number(t.getAttribute('data-mode'));
                run(function () {
                    return act('api/set/netmode', { slot: sn, mode: md }, true).then(function (d) {
                        /* 后端把写入的档位一起返回了，先就地画上：复位重选在后台跑
                           （原来接口要 ~11s 才返回，点完半天没反应）。 */
                        if (d && d.Mode != null && S.sim) {
                            var s2 = simSlot(Number(d.Slot) || Number(S.sim.ActiveSlot));
                            if (s2) s2.NetMode = Number(d.Mode);
                            /* 「仅 NSA」是 modem 级偏好，paintSim 靠 TechPref 认它 */
                            S.sim.TechPref = (Number(d.Mode) === NSA_ONLY) ? 'NSA only' : '';
                            paintSim();
                            afterNetmode();
                            /* ★ 2026-12-19：切档会改信号/注册态，就地画完档位后
                               **后台补拉 state**，让信号格/制式跟着更新（否则面板停在
                               旧档位下的信号值，看起来像"切了没生效"）。 */
                            dropCache();
                            loadState().then(function () {
                                if (current === 'sim') paintSim();
                            }).catch(function () {});
                            /* 成功提示：后端返回的 msg 已含「正在重新选网，通常几秒内恢复上网」。
                               原来走 silent 分支，点完按钮毫无反馈，用户不知道有没有生效。 */
                            toast((d && d.msg) || ('卡槽 ' + sn + ' 已切换网络模式，正在重新选网'), 'ok');
                            return;
                        }
                        return pageSim().then(function () {
                            toast((d && d.msg) || ('卡槽 ' + sn + ' 已切换网络模式，正在重新选网'), 'ok');
                        });
                    });
                });
                break;
            case 'imei':
                var sl = Number(t.getAttribute('data-slot'));
                run(function () {
                    var box = $('#im' + sl) || $('#dbgIm' + sl);
                    var v = (box ? box.value : '').replace(/\D/g, '');
                    if (v.length !== 15) throw new Error('IMEI 必须是 15 位数字');
                    /* 不弹 toast：结果直接打进下方合并 AT 控制台。
                       用 post 而非 act——act 在 ok=false 时会弹错误 toast。 */
                    return post('api/set/imei', { slot: sl, imei: v }).then(function (d) {
                        d = d || {};
                        atOut('[卡槽' + sl + '] > ' + (d.Cmd || ('AT+SPIMEI=' + (2 - sl) + ',"' + v + '"')));
                        atOut(String(d.Resp || '').trim() || '(无返回)');
                        atOut('读回：' + (d.Readback || '--') + (d.ok ? '  ✓ 写入成功（重启后完全生效）' : '  ✗ ' + (d.msg || '写入失败')), d.ok ? 'ok' : 'er');
                        atOut('---');
                        /* 重绘会冲掉控制台，靠 DBG_LOG 回填；loadSim 让「当前 IMEI」立刻更新 */
                        return loadSim().catch(function () {}).then(function () {
                            if (current === 'debug') paintDebug();
                        });
                    });
                });
                break;
            case 'atSend':
                var s2 = Number(t.getAttribute('data-slot'));
                run(function () {
                    var box = $('#dbgAt' + s2);
                    var cmd = (box ? box.value : '').trim();
                    if (!cmd) throw new Error('请输入 AT 指令');
                    atOut('[卡槽' + s2 + '] > ' + cmd);
                    return post('api/exec/atcmd', { Cmd: cmd, Slot: s2 }).then(function (r) {
                        atOut(String(r || '(无返回)'));
                        atOut('---');
                    }, function (err) {
                        atOut(err.message || String(err), 'er');
                    });
                });
                break;
            case 'memClean':
                run(function () {
                    return act('api/set/mem/clean', {}).then(function () {
                        return loadSys().catch(function () {});
                    }).then(function () { if (current === 'home') paintHome(); });
                });
                break;
            case 'bandLock':
                run(function () {
                    var body = {};
                    $$('#view .band.on').forEach(function (b) { body[b.getAttribute('data-band')] = true; });
                    if (!Object.keys(body).length) throw new Error('请至少选择一个频段');
                    return post('api/set/band/lock', body).then(function (d) {
                        toast((d && d.Hint) || '锁频指令已下发', 'ok');
                        /* 后端把写入后的锁频状态一起返回了，直接拿去重画：
                           方块立刻反映勾选结果，不用干等 band/info 那次重查 */
                        if (d && d.Locked) {
                            CACHE['api/get/band/info'] = { t: Date.now(), d: d };
                            paintLock(d);
                            afterReselect();
                        } else {
                            return pageLock();
                        }
                    });
                });
                break;
            case 'bandClean':
                run(function () {
                    return act('api/set/band/cleanlock', {}, true).then(function (d) {
                        toast((d && d.Hint) || '已解锁频段', 'ok');
                        if (d && d.Locked) {
                            CACHE['api/get/band/info'] = { t: Date.now(), d: d };
                            paintLock(d);
                            afterReselect();
                        } else {
                            return pageLock();
                        }
                    });
                });
                break;
            case 'cellScan':
                run(function () { scanOnce(true, true); });
                break;
            case 'cellLock':
                run(function () {
                    var arfcn = ($('#clkArfcn').value || '').replace(/\D/g, '');
                    var pci = ($('#clkPci').value || '').replace(/\D/g, '');
                    var type = Number($('#clkType').value);
                    if (!arfcn) throw new Error('请填写频点 ARFCN');
                    if (type === 1 && !pci) throw new Error('锁小区必须填写 PCI');
                    return act('api/set/cell/lock', {
                        rat: Number($('#clkRat').value), type: type,
                        arfcn: Number(arfcn), pci: Number(pci || 0)
                    }).then(function (r) {
                        // 锁完立刻刷一次，把「锁了什么 / 现在驻留在哪」当场画出来
                        scanOnce(true, true);
                        return r;
                    });
                });
                break;
            case 'cellUnlock':
                run(function () {
                    return act('api/set/cell/unlock', {}).then(function (r) {
                        scanOnce(true, true);
                        return r;
                    });
                });
                break;
            case 'wifiSave':
                run(function () {
                    var ssid = ($('#wifiSsid').value || '').trim();
                    if (!ssid) throw new Error('WiFi 名称不能为空');
                    return act('api/wifi/set', { ssid: ssid, pass: ($('#wifiPass').value || '').trim() })
                        .then(afterAction(pageWifi));
                });
                break;
            case 'wifiMode':
                run(function () {
                    return act('api/wifi/mode', { mode: t.getAttribute('data-mode') }).then(afterAction(pageWifi, true));
                });
                break;
            case 'wifiChannel':
                run(function () {
                    return act('api/wifi/channel', { channel: Number($('#wifiCh').value) }).then(afterAction(pageWifi, true));
                });
                break;
            case 'wifiSaveAll':
                run(function () {
                    var ssid = ($('#wifiSsid').value || '').trim();
                    if (!ssid) throw new Error('WiFi 名称不能为空');
                    var pass = ($('#wifiPass').value || '').trim();
                    var ch = Number($('#wifiCh').value);
                    /* 一次请求下发全部参数，后端只重启一次 hostapd（原来串行调 2 个
                       保存接口，每个各自重启一次，实测合计约 10s）。频段与隐藏 SSID
                       是切换即生效，不在这批里。 */
                    return act('api/wifi/setall', { ssid: ssid, pass: pass, channel: ch })
                        .then(afterAction(pageWifi));
                });
                break;
            case 'battRange':
                run(function () {
                    var m = Number($('#battMax').value);
                    if (!(m >= 20 && m <= 100)) throw new Error('充电上限范围 20~100%');
                    return act('api/set/batt', { item: 'chgmax', max: m }).then(function () {
                        return loadSys().then(paintSys);
                    });
                });
                break;
            case 'reloadWifi':
                run(pageWifi);
                break;
            case 'reloadMac':
                run(pageMac);
                break;
            case 'reloadFlow':
                run(pageFlow);
                break;
            case 'reloadDhcp':
                run(pageDhcp);
                break;
            case 'kick':
                run(function () { return act('api/clients/kick', { mac: mac }).then(afterAction(current === 'mac' ? pageMac : pageWifi, true)); });
                break;
            case 'block':
                run(function () {
                    var v = mac || ($('#blMac') ? ($('#blMac').value || '').trim() : '');
                    if (!v) throw new Error('请填写 MAC 地址');
                    return act('api/clients/block', { mac: v }).then(function () {
                        macPatch('block', v);
                        if (current === 'mac') paintMac(); else pageWifi();
                    });
                });
                break;
            case 'unblock':
                run(function () {
                    return act('api/clients/unblock', { mac: mac }).then(function () {
                        macPatch('unblock', mac); paintMac();
                    });
                });
                break;
            case 'allow':
                run(function () {
                    var v2 = mac || ($('#wlMac') ? ($('#wlMac').value || '').trim() : '');
                    if (!v2) throw new Error('请填写 MAC 地址');
                    return act('api/clients/allow', { mac: v2 }).then(function () {
                        macPatch('allow', v2); paintMac();
                    });
                });
                break;
            case 'unallow':
                run(function () {
                    return act('api/clients/unallow', { mac: mac }).then(function () {
                        macPatch('unallow', mac); paintMac();
                    });
                });
                break;
            case 'acl':
                run(function () {
                    var md2 = t.getAttribute('data-mode');
                    return act('api/clients/acl', { mode: md2 }).then(function () {
                        if (S.state) S.state.acl_mode = md2;
                        paintMac();
                    });
                });
                break;
            case 'trafficSet':
                run(function () {
                    var v3 = $('#tfLimit').value;
                    if (v3 === '' || isNaN(Number(v3)) || Number(v3) < 0) throw new Error('限额必须是非负数字');
                    return act('api/traffic/set', { limit_gb: v3 }).then(afterAction(pageFlow, true));
                });
                break;
            case 'trafficReset':
                if (!confirm('确定清空 vnstat 流量统计吗？')) break;
                run(function () { return act('api/traffic/reset', {}).then(afterAction(pageFlow, true)); });
                break;
            case 'trafficUnblock':
                run(function () {
                    return act('api/traffic/set', { limit_gb: 0 }, true).then(function () {
                        toast('限额已清零，转发已恢复', 'ok');
                        return pageFlow();
                    });
                });
                break;
            case 'taskAdd':
                run(function () {
                    var ty = $('#tkType').value;
                    var tm = ($('#tkTime').value || '').trim();
                    if (!/^([01][0-9]|2[0-3]):[0-5][0-9]$/.test(tm)) throw new Error('时间格式应为 HH:MM');
                    var pay = ($('#tkPay').value || '').replace(/\r/g, '').replace(/\n/g, ' ');
                    var days = [];
                    var dp = document.querySelectorAll('#tkDays input:checked');
                    for (var k = 0; k < dp.length; k++) days.push(dp[k].value);
                    var dayStr = (days.length === 7 || days.length === 0) ? '*' : days.join(',');
                    return taskSubmit(ty + '|' + tm + '|1|' + pay.replace(/\|/g, '/') + '|' + dayStr, '任务已添加');
                });
                break;
            case 'taskDel':
                if (!confirm('确定删除这条任务吗？')) break;
                run(function () {
                    return act('api/task/del', { id: Number(t.getAttribute('data-id')) }, true).then(function (d) {
                        toast((d && d.msg) || '已删除', 'ok');
                        return pageTask();
                    });
                });
                break;
            case 'taskReload':
                run(pageTask);
                break;
            case 'ttydToggle':
                var ttydEn = Number(t.getAttribute('data-en')) || 0;
                run(function () {
                    return act('api/ttyd/set', { enable: ttydEn }).then(function () {
                        toast(ttydEn ? 'Web 终端已开启' : 'Web 终端已关闭', 'ok');
                        pageTtyd();
                    });
                });
                break;
            case 'neDns':
                var neMode = t.getAttribute('data-mode');
                if (!neMode) break;
                run(function () {
                    return act('api/netenhance/dns', { mode: neMode }).then(function () {
                        toast('DNS 模式已切换为' + (neMode === 'adblock' ? '广告拦截' : neMode === 'relay' ? 'DNS转发' : '系统直连'), 'ok');
                        pageNetenh();
                    });
                });
                break;
            case 'neAdLevel':
                var neLv = t.getAttribute('data-level');
                if (!neLv) break;
                run(function () {
                    return act('api/netenhance/adlevel', { level: neLv }).then(function () {
                        toast('拦截强度已切换为' + (neLv === 'full' ? '全量' : '轻度'), 'ok');
                        pageNetenh();
                    });
                });
                break;
            case 'neAdUpdate':
                run(function () {
                    return act('api/netenhance/adupdate', {}, true).then(function () {
                        adProgressStart();
                    });
                });
                break;
            case 'neAdReset':
                run(function () {
                    return act('api/netenhance/adreset', {}, true).then(function () {
                        toast('拦截计数已清零', 'ok'); pageNetenh();
                    });
                });
                break;
            case 'neDnsSave':
                run(function () {
                    var up = ($('#neUpstream') || {}).value || '';
                    return get('api/netenhance/get').then(function (d) {
                        return act('api/netenhance/dns', { mode: (d && d.Dns && d.Dns.Mode) || 'direct', upstream: up });
                    }).then(function () { toast('上游 DNS 已保存', 'ok'); pageNetenh(); });
                });
                break;
            case 'neV6':
                var neEn = t.getAttribute('data-enable');
                if (!neEn) break;
                run(function () {
                    return act('api/netenhance/v6', { enable: Number(neEn) }).then(function () {
                        toast('IPv6 端口转发已' + (neEn === '1' ? '开启' : '关闭'), 'ok');
                        pageNetenh();
                    });
                });
                break;
            case 'neV6Save':
                run(function () {
                    var rules = ($('#neV6Rules') || {}).value || '';
                    return act('api/netenhance/v6', { enable: 1, rules: rules }).then(function () {
                        toast('IPv6 转发规则已保存', 'ok'); pageNetenh();
                    });
                });
                break;
            /* ★ 老机单APN界面：保存/恢复默认按钮的事件处理。
               之前界面有按钮但无case，点保存无反应（历史遗留bug）。 */
            case 'apnSave':
                run(function () {
                    var name = ($('#apnName') || {}).value || '';
                    var user = ($('#apnUser') || {}).value || '';
                    var pass = ($('#apnPass') || {}).value || '';
                    var auth = ($('#apnAuth') || {}).value || 'none';
                    if (!name.trim()) { toast('APN 名称不能为空', 'warn'); return; }
                    return act('api/apn/set', {
                        name: name.trim(), user: user, pass: pass, auth: auth
                    }).then(function () {
                        toast('APN 已保存，正在重新注册网络…', 'ok');
                        setTimeout(function () { pageApn(); }, 2500);
                    });
                });
                break;
            case 'apnReset':
                run(function () {
                    return act('api/apn/reset', {}).then(function () {
                        toast('已恢复默认 APN (cmnet)，正在重新注册…', 'ok');
                        setTimeout(function () { pageApn(); }, 2500);
                    });
                });
                break;
            case 'apnSelect':
                var selId = t.getAttribute('data-id');
                if (!selId) break;
                run(function () {
                    return act('api/apn/select', { id: Number(selId) }).then(function () {
                        toast('已切换接入点，正在重新注册网络…', 'ok');
                        setTimeout(function () { pageApn(); }, 2500);
                    });
                });
                break;
            case 'apnDelete':
                var delId = t.getAttribute('data-id');
                if (!delId) break;
                run(function () {
                    return act('api/apn/delete', { id: Number(delId) }).then(function () {
                        toast('已删除接入点', 'ok'); pageApn();
                    });
                });
                break;
            case 'apnCreate':
                run(function () {
                    var slot = Number(($('#apnNewSlot') || {}).value || 2);
                    var name = ($('#apnNewName') || {}).value || '';
                    var apn = ($('#apnNewApn') || {}).value || '';
                    var user = ($('#apnNewUser') || {}).value || '';
                    var pass = ($('#apnNewPass') || {}).value || '';
                    var auth = ($('#apnNewAuth') || {}).value || 'none';
                    var proto = ($('#apnNewProto') || {}).value || 'IP';
                    if (!apn.trim()) { toast('APN 不能为空', 'warn'); return; }
                    return act('api/apn/create', {
                        id: slot, name: name.trim() || apn.trim(), apn: apn.trim(),
                        user: user, pass: pass, auth: auth, proto: proto
                    }).then(function () {
                        toast('接入点已创建，请在左侧选用', 'ok'); pageApn();
                    });
                });
                break;
            case 'dhcpSave':
                run(function () {
                    return act('api/dhcp/set', {
                        ip: ($('#dhIp').value || '').trim(),
                        mask: ($('#dhMask').value || '').trim(),
                        start: ($('#dhStart').value || '').trim(),
                        end: ($('#dhEnd').value || '').trim(),
                        ttl: ($('#dhTtl').value || '').trim()
                    }, true).then(function (d) {
                        alert((d && d.msg) || '已保存');
                        return pageDhcp();
                    });
                });
                break;
            case 'wallUploadBtn':
                $('#wallFile').click();
                break;
            case 'wallTheme':
                var thn = t.getAttribute('data-theme');
                if (thn === themeNow) break;
                run(function () {
                    return act('api/wall/theme', { theme: thn }, true).then(function (d) {
                        applyTheme(thn);
                        /* 只改选中态，不重画整页（重画会闪） */
                        var all = document.querySelectorAll('.wt');
                        for (var i = 0; i < all.length; i++) all[i].classList.remove('on');
                        t.classList.add('on');
                        toast((d && d.msg) || ('界面配色已切换为「' + themeName(thn) + '」'), 'ok');
                    });
                });
                break;
            case 'wallDel':
                if (!confirm('删除这张壁纸？')) break;
                run(function () {
                    return act('api/wall/del', { id: t.getAttribute('data-id') }).then(afterAction(pageWall, true));
                });
                break;
            /* ★ 2026-12-16：两通道独立入口——点哪个现场取该源URL，单独检查 */
            case 'otaGitee':
            case 'otaGitHub':
                (function () {
                    var isG = (t.getAttribute('data-act') === 'otaGitee');
                    var label = isG ? 'Gitee' : 'GitHub';
                    run(function () { return get('api/update/sources'); }).then(function (src) {
                        src = src || {};
                        var url = isG ? src.gitee : src.github;
                        if (!url) throw new Error(label + ' 源未配置');
                        otaCheckChannel(url, label);
                    }).catch(function (e) {
                        otaShowDialog('检查失败', label + '：' + otaEsc(e.message || e), [
                            { text: '关闭', cls: 'sm', onClick: otaCloseDialog }
                        ]);
                    });
                })();
                break;
            case 'otaCheck':
                /* ★ 2026-12-16 v2：两通道完全分开——点"检查更新"先给两个独立入口，
                   点某个才用该源单独校验(check带url+single)，不做双通道交叉校验。
                   同版本不显示升级按钮，杜绝重复升级。 */
                run(function () { return get('api/update/sources'); }).then(function (src) {
                    src = src || {};
                    var body = '<div style="color:var(--muted,#6b7688);font-size:12px;line-height:1.7">' +
                        '选择下载源分别检查（各查各的，不交叉校验）。<br>' +
                        'Gitee 国内快 · GitHub 备用；仅服务器版本高于本机时才可升级。</div>';
                    var chBtns = [];
                    if (src.gitee) chBtns.push({ text: 'Gitee 更新', cls: 'primary sm',
                        onClick: function () { otaCheckChannel(src.gitee, 'Gitee'); } });
                    if (src.github) chBtns.push({ text: 'GitHub 更新', cls: 'sm',
                        onClick: function () { otaCheckChannel(src.github, 'GitHub'); } });
                    chBtns.push({ text: '关闭', cls: 'sm', onClick: otaCloseDialog });
                    otaShowDialog('检查更新 · 选择下载源', body, chBtns);
                }, function (e) {
                    otaShowDialog('检查失败', otaEsc(e.message || e), [
                        { text: '关闭', cls: 'sm', onClick: otaCloseDialog }
                    ]);
                });
                                break;
            case 'power':
                var md = t.getAttribute('data-mode');
                if (!confirm(md === 'reboot' ? '确定立即重启设备吗？' : '确定立即关机吗？')) break;
                run(function () {
                    return post('api/sys/power', { action: md }).then(function (d) {
                        alert((d && d.msg) || '指令已下发');
                    });
                });
                break;
            case 'reset':
                if (!confirm('确定恢复出厂设置吗？\n\n程序配置 / 定时任务 / 流量限额 / 黑白名单 / DHCP / 壁纸都会被清除，' +
                    '/mnt/data 用户数据保留。执行后设备会自动重启。')) break;
                run(function () {
                    return post('api/sys/reset', { confirm: true }).then(function (d) {
                        alert((d && d.msg) || '已恢复默认设置，设备即将重启');
                    });
                });
                break;
            case 'smsRefresh':
                run(function () { dropCache(); return pageSms(); });
                break;
            case 'smsSend':
                run(function () {
                    var to = ($('#smsTo').value || '').trim();
                    var text = ($('#smsText').value || '').trim();
                    if (!to) throw new Error('请输入接收号码');
                    if (!text) throw new Error('请输入短信内容');
                    return post('api/set/sms/send', { to: to, text: text }).then(function (d) {
                        toast((d && d.msg) || '短信已发送', 'ok');
                        return pageSms();   // post 已 dropCache
                    });
                });
                break;
            case 'smsDelete':
                run(function () {
                    var idx = t.getAttribute('data-idx');
                    var slot = t.getAttribute('data-slot');
                    // index 透传为字符串：ofono 消息 id 形如 /msg_xxx（非数字），
                    // AT 模式下是数字；后端按能力各自解析。slot 指示消息所属卡槽。
                    return post('api/set/sms/delete', { index: idx, slot: slot }).then(function (d) {
                        toast((d && d.msg) || '已删除', 'ok');
                        return pageSms();
                    });
                });
                break;
            case 'smsfwdSave':
                run(function () {
                    var en = ($('#smsfwdEn') && $('#smsfwdEn').checked) ? 1 : 0;
                    var tt = document.querySelector('input[name="smsfwdTt"]:checked');
                    tt = tt ? tt.value : 'sms';
                    var target = ($('#smsfwdTarget').value || '').trim();
                    return post('api/set/smsfwd', { enabled: en, target_type: tt, target: target }).then(function (d) {
                        toast((d && d.msg) || '已保存', 'ok');
                        return pageSms();
                    });
                });
                break;
            case 'cloudSave':
                run(function () {
                    var url = ($('#cloudUrl').value || '').trim();
                    var token = ($('#cloudToken').value || '').trim();
                    return post('api/cloud/set', { url: url, token: token }).then(function (d) {
                        toast((d && d.msg) || '已保存', 'ok');
                        return pageFlow();
                    });
                });
                break;
            case 'cloudReport':
                run(function () {
                    return post('api/cloud/report', {}).then(function (d) {
                        toast((d && d.msg) || '已触发上报', 'ok');
                        return pageFlow();
                    });
                });
                break;
        }
    }

    function bindFileInputs() {
        document.addEventListener('change', function (e) {
            if (e.target.id !== 'wallFile') return;
            var f = e.target.files && e.target.files[0];
            if (!f) return;
            if (f.size > 3 * 1024 * 1024) { toast('文件太大（上限 3MB）', 'err'); e.target.value = ''; return; }
            var path = 'api/wall/upload&name=' + encodeURIComponent(f.name);
            run(function () {
                /* 这里只能用 api()（要传 File 原始 body，不能 JSON 化），
                   而 api() 不会像 post() 那样清缓存。api/wall/list 的 TTL 是 30s，
                   且壁纸页在 NO_REPAINT 里、后台刷新回来也不会重绘正文——
                   结果就是「传上去了但列表里看不到」，看着像上传失败。
                   所以上传成功后必须手动 dropCache()。 */
                return api(path, { method: 'POST', body: f }).then(function (d) {
                    toast((d && d.msg) || '上传成功', 'ok');
                    dropCache();
                    return pageWall();
                });
            });
            e.target.value = '';
        });
    }

    /* 内容卡透明度滑块：拖动时实时改（input），松手才落盘（change），
       避免拖动过程中打出一串请求。 */
    function bindAlpha() {
        document.addEventListener('input', function (e) {
            if (e.target.id !== 'wallAlpha') return;
            applyCardAlpha(e.target.value);
        });
        document.addEventListener('change', function (e) {
            if (e.target.id !== 'wallAlpha') return;
            var pct = Math.round(Number(e.target.value));
            run(function () {
                return act('api/wall/alpha', { alpha: pct }, true).then(function (d) {
                    toast((d && d.msg) || ('内容卡透明度已设为 ' + pct + '%'), 'ok');
                });
            });
        });
 

        /* 透明度快捷档位芯片：点一下即应用并落盘 */
        document.addEventListener('click', function (e) {
            var chip = e.target.closest ? e.target.closest('.alpha-chip') : null;
            if (!chip) return;
            var pct = Math.round(Number(chip.getAttribute('data-alpha')));
            if (!(pct >= 0 && pct <= 100)) return;
            applyCardAlpha(pct);
            var all = document.querySelectorAll('.alpha-chip');
            for (var i = 0; i < all.length; i++) all[i].classList.remove('on');
            chip.classList.add('on');
            run(function () {
                return act('api/wall/alpha', { alpha: pct }, true).then(function (d) {
                    toast((d && d.msg) || ('内容卡透明度已设为 ' + pct + '%'), 'ok');
                });
            });
        });
    }

    /* ==================== 时钟 / 轮询 ==================== */

    function tickClock() {
        var d = new Date();
        $('#clock').textContent = pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds());
        var st = S.state || {};
        $('#uptime').innerHTML = '运行: <b>' + fmtDur(st.uptime) + '</b>';
        var ok = Number(st.pid) > 0;
        $('#devDot').className = 'dot' + (ok ? '' : ' off');
        $('#devStat').textContent = ok ? '设备在线' : '守护进程未运行';
        $('#devName').textContent = 'SZ50';
    }

    /* 每一页正文真正要用到的接口。后台只刷「当前这一页」要的那几路——
       以前是不管用户停在哪一页，都按 1s 打 state、按 3s 打 network。
       本机只有 2 个核，而 network 每次要在 shell 里串 8 条 AT、执行瞬间吃掉
       1.4~1.5 个核，等于常年把 CPU 占着；用户点任何一个控件（改信道、开热点…）
       都要排在这些后台请求后面，表现就是「点了半天才反应」。
       state 很便宜（~0.09s）所以每页都带上，统计卡不至于完全不动。 */
    var PAGE_SRC = {
        home:  ['api/get/state', 'api/get/sys', 'api/wifi/info', 'api/get/network'],
        sim:   ['api/get/state', 'api/get/sim', 'api/get/network'],
        apn:  ['api/apn/get', 'api/apn/list'],
        lock:  ['api/get/state', 'api/get/network', 'api/get/band/info'],
        wifi:  ['api/get/state', 'api/wifi/info'],
        mac:   ['api/get/state'],
        flow:  ['api/get/state', 'api/get/sys', 'api/traffic/get', 'api/cloud/status'],
        task:  ['api/get/state', 'api/task/list'],
        dhcp:  ['api/get/state', 'api/dhcp/get'],
        netenh: ['api/netenhance/get'],
        wall:  ['api/get/state', 'api/wall/list'],
        debug: ['api/get/state', 'api/get/sim'],
        sms:   ['api/get/sms', 'api/get/smsfwd'],
        sys:   ['api/get/state', 'api/get/sys']
    };
    /* 有本地快照（S.xxx）的接口要用 loadXxx 走一遍，否则后台拿回来的新数据
       只落进 CACHE、不会进 S，页面和统计卡就一直是旧值。 */
    var SRC_LOAD = {
        'api/get/state': loadState,
        'api/get/sys': loadSys,
        'api/get/sim': loadSim,
        'api/get/network': loadNet,
        'api/wifi/info': loadWifi,
        'api/get/sms': loadSms,
        'api/get/smsfwd': loadSmsfwd
    };

    /* 刷一路接口。get() 内部按 TTL 判断该不该真的发请求，
       所以这里 1s 调一次并不会变成 1s 一次真请求。
       ★ 2026-12-18 修「切卡后面板仍是旧数据、必须等新数据覆盖」：
         原来这里只把数据写进 S.xxx，从不重绘，DOM 永远停在切换那一刻的画面。
         双卡切换后旧卡的「5G NR / Csq 99」会一直挂着，直到别处碰巧触发 render。
         现在每路落地后都走 repaintSoon()（60ms 合并、编辑中不打断）。
         repaint 是整块重拼 HTML，空字段会如实渲染成 "--"，不会残留旧值。 */
    function refreshSrc(p) {
        var fn = SRC_LOAD[p] || get;
        fn(p).then(function () { repaintSoon(); }, function () {});
    }

    /* 1s 一拍：只刷当前页要的接口 */
    function tickPage() {
        if (document.hidden) return;
        var src = PAGE_SRC[current];
        if (!src) return;
        for (var i = 0; i < src.length; i++) refreshSrc(src[i]);
    }

    /* 统计卡上的 QCI / 签约速率 / 信号强度都来自 network，而 network 只在
       home/sim/lock 三页的刷新列表里。别的页面上给个 10s 的慢兜底，
       免得这几个数字看起来像卡死了（10s 比原来的 3s 少打 70% 的 network）。 */
    var STAT_NET_MS = 10000;
    var _statNetT = 0;
    function statsTick(force) {
        if (document.hidden) return;
        var src = PAGE_SRC[current] || [];
        if (src.indexOf('api/get/network') >= 0) return;   // 这一页本来就在刷 network
        var now = Date.now();
        if (!force && now - _statNetT < STAT_NET_MS) return;
        _statNetT = now;
        loadNet().then(function () { paintStats(); }, function () {});
    }

    /* ==================== 启动 ==================== */

    /* 首屏画完后，把其它页面要用的接口预热一遍，之后切页直接命中缓存。
       只列首页没拉过的（state/sys/sim/network/wifi 首页已经在拉了）；
       串行发，避免把设备上单线程的 CGI 打满反而更慢。 */
    var PREFETCH = [
        'api/get/band/info', 'api/traffic/get', 'api/task/list',
        'api/dhcp/get', 'api/wall/list'
    ];
    function prefetch() {
        var i = 0;
        (function next() {
            if (i >= PREFETCH.length) return;
            var p = PREFETCH[i++];
            if (CACHE[p]) { next(); return; }
            fetchFresh(p).then(next, next);
        })();
    }

    /* 手机端抽屉开关。open=true 时侧栏滑入 + 遮罩显现 + 锁 body 滚动。
       桌面（>820px）没有 #side.open 的样式规则，调用是安全的空操作。 */
    function setMenu(open) {
        var sd = document.getElementById('side');
        if (!sd) return;
        sd.classList.toggle('open', !!open);
        var sc = document.getElementById('scrim');
        if (sc) sc.classList.toggle('on', !!open);
        document.body.classList.toggle('menu-open', !!open);
    }

    function boot() {
        /* 先用本地缓存的配色把界面画上，再去问后端（bindWallpaper）校准，
           否则每次打开都会先闪一下蓝色再变成用户选的颜色。 */
        try { applyTheme(localStorage.getItem('fyappTheme') || 'blue'); } catch (e) {}
        /* 透明度同理：先用本地缓存画上，bindWallpaper 再用后端值校准 */
        try { applyCardAlpha(localStorage.getItem('fyappAlpha') || 88); } catch (e) {}
        buildNav();
        bindFileInputs();
        bindAlpha();
        installSoft($('#view'));
        installSoft($('#stats'));

        $('#nav').addEventListener('click', function (e) {
            var n = e.target.closest ? e.target.closest('.nav-item') : null;
            if (n) go(n.getAttribute('data-page'));
        });
        /* 手机端抽屉：汉堡滑出 / 遮罩关闭。桌面端 #side.open 无对应规则，
           这里调用等于空操作，不会影响宽屏布局。 */
        var _mb = $('#menuBtn');
        if (_mb) {
            _mb.addEventListener('click', function () {
                setMenu(!document.getElementById('side').classList.contains('open'));
            });
        }
        var _sc = $('#scrim');
        if (_sc) _sc.addEventListener('click', function () { setMenu(false); });
        /* 转横屏 / 放宽窗口回到桌面布局时收起抽屉，否则 body.menu-open
           会残留下来把页面滚动锁死。 */
        window.addEventListener('resize', function () {
            if (window.innerWidth > 820) setMenu(false);
        });
        $('#view').addEventListener('click', onViewClick);
        /* 用户改过当前页的输入控件就标脏：后台刷新不重绘正文，防止把正在填的
           SSID/密码/频段选择冲掉；提交成功后 post()/afterAction 会清掉。 */
        function _markDirty(e) {
            var t = e.target;
            if (!t) return;
            var tg = (t.tagName || '').toLowerCase();
            if (tg === 'input' || tg === 'textarea' || tg === 'select') PAGE_DIRTY[current] = true;
        }
        $('#view').addEventListener('input', _markDirty, true);
        $('#view').addEventListener('change', _markDirty, true);
        $('#refreshBtn').addEventListener('click', function () { refreshPage(); statsTick(true); });
        window.addEventListener('hashchange', onHash);

        bindWallpaper();
        tickPage();
        statsTick(true);
        setInterval(tickClock, 1000);
        /* 1s 一拍，但只刷「当前这一页」要用的接口（PAGE_SRC），外加统计卡上
           network 的 10s 慢兜底。以前是不管在哪一页都按 1s 打 state、按 3s 打
           network，本机 2 个核被这些后台请求长期占着，用户点控件就要排队。
           另一条保留的优化：页面不可见时（切后台标签、锁屏、浏览器切走）一个请求都不发，
           回前台立刻补一次——面板多数时间是丢在后台没人看，那些请求纯属白烧电。 */
        setInterval(function () {
            tickPage(); statsTick();
            // ★ 2026-12-15 修「曲线不更新」：CPU曲线卡在首页(paintHome)，不是sys页。
            //   判据改为「曲线容器在不在DOM里」，与页面归属解耦，最可靠。
            if (!document.hidden && document.getElementById('cpuChart')) {
                api('api/get/cpu').then(function (d) { cpuPush(d && d.Cpu); }, function () {});
            }
        }, 1000);
        document.addEventListener('visibilitychange', function () {
            /* 回到前台强制作废前端缓存：否则 TTL 没到就不会重新拉，
               切回页面仍显示离开前的旧数据。 */
            if (!document.hidden) { dropCache(); tickPage(); statsTick(true); }
        });

        /* 首屏先把 sys/sim 拉一次，供统计卡与设备信息页使用 */
        loadSys().catch(function () {});
        loadSim().catch(function () { paintStats(); }).then(function () { paintStats(); });

        onHash();

        /* 延迟 2s 起跑：先让首页那几路（sim 最慢）把设备让出来，别互相抢 */
        setTimeout(prefetch, 2000);
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', boot);
    } else {
        boot();
    }
})();
