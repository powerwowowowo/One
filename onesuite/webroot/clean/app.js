(function () {
'use strict';

/* ============================================================
 * Bridge layer: identical proven logic as OneTomb core.js
 * ============================================================ */
var SHELL_NAMES = ['ksu', 'kernelsu', 'ksuwebui', 'jsInterface', 'sukisu', 'zako', 'apd', 'ap', '$', 'mmrl'];
function detectShell() {
    var i, k, api;
    for (i = 0; i < SHELL_NAMES.length; i++) {
        k = SHELL_NAMES[i];
        api = window[k];
        if (api && typeof api.exec === 'function') return { name: k, api: api };
    }
    try {
        var keys = Object.keys(window);
        for (i = 0; i < keys.length; i++) {
            k = keys[i];
            if (k === 'window' || k === 'self' || k === 'top' || k === 'parent' || k === 'frames') continue;
            api = window[k];
            if (api && (typeof api === 'object' || typeof api === 'function') &&
                typeof api.exec === 'function' && api.exec !== wrapExec) {
                return { name: k, api: api };
            }
        }
    } catch (e) {}
    return null;
}
var SHELL = detectShell();

function normResult(r) {
    if (r === null || r === undefined) return null;
    if (typeof r === 'string') {
        var t = r.replace(/^\s+/, '');
        if (t.charAt(0) === '{') {
            try {
                var p = JSON.parse(r);
                if (p && typeof p === 'object' && ('errno' in p || 'stdout' in p || 'out' in p)) return normResult(p);
            } catch (e) {}
        }
        return { errno: 0, stdout: r, stderr: '' };
    }
    if (typeof r === 'object') {
        var errno = 0;
        if (typeof r.errno === 'number') errno = r.errno;
        else if (typeof r.exitCode === 'number') errno = r.exitCode;
        else if (typeof r.code === 'number') errno = r.code;
        var out = (r.stdout !== undefined) ? r.stdout : (r.out !== undefined ? r.out : '');
        var err = (typeof r.stderr === 'string') ? r.stderr : '';
        return { errno: errno || 0, stdout: out === null || out === undefined ? '' : String(out), stderr: err || '' };
    }
    return { errno: 0, stdout: String(r), stderr: '' };
}

/* FinaSU/KernelSU verified: 1-arg exec(cmd) returns raw stdout string synchronously (~29ms).
 * NEVER fire multiple exec() signatures concurrently: 2-arg callback deadlocks WebView main thread on FinaSU. */
function execOneArg(cmd, timeoutMs) {
    return new Promise(function (resolve, reject) {
        var settled = false;
        var to = timeoutMs || 90000;
        var timer = setTimeout(function () {
            if (settled) return;
            settled = true;
            reject(new Error('执行超时 (' + Math.round(to / 1000) + 's)'));
        }, to);
        try {
            var ret = SHELL.api.exec(cmd);
            /* Async / thenable return */
            if (ret && typeof ret.then === 'function') {
                ret.then(function (v) {
                    if (settled) return;
                    settled = true;
                    clearTimeout(timer);
                    var nr = normResult(v);
                    resolve(nr || { errno: 0, stdout: '', stderr: '' });
                }, function (e) {
                    if (settled) return;
                    settled = true;
                    clearTimeout(timer);
                    reject(new Error('桥接异常: ' + (e && e.message ? e.message : e)));
                });
                return;
            }
            clearTimeout(timer);
            var nr = normResult(ret);
            if (ret === undefined || ret === null) {
                settled = true;
                resolve(null); /* signal to fallback */
                return;
            }
            settled = true;
            resolve(nr || { errno: 0, stdout: '', stderr: '' });
        } catch (e) {
            clearTimeout(timer);
            settled = true;
            reject(e);
        }
    });
}

function execCallback3(cmd, timeoutMs) {
    return new Promise(function (resolve, reject) {
        var name = '__kscb_' + (++_cbSeq) + '_' + Math.floor(Math.random() * 100000);
        var settled = false;
        var timer = setTimeout(function () {
            if (settled) return;
            settled = true;
            try { delete window[name]; } catch (e) {}
            reject(new Error('回调桥接超时'));
        }, timeoutMs || 60000);
        window[name] = function (code, stdout, stderr) {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            try { delete window[name]; } catch (e) {}
            resolve({ errno: Number(code) || 0, stdout: stdout == null ? '' : String(stdout), stderr: stderr == null ? '' : String(stderr) });
        };
        try {
            SHELL.api.exec(cmd, '{}', name);
        } catch (e) {
            if (!settled) {
                settled = true;
                clearTimeout(timer);
                try { delete window[name]; } catch (e2) {}
                reject(e);
            }
        }
    });
}

var _cbSeq = 0;
var _useStyle = null;

function wrapExec(cmd, timeoutMs) {
    if (!SHELL) return Promise.reject(new Error('未检测到 root 管理器桥接（请在 FinaSU / KernelSU 的 WebUI 中打开）'));
    var to = timeoutMs || 90000;
    if (_useStyle === 'cb3') return execCallback3(cmd, to);

    return execOneArg(cmd, to).then(function (r) {
        if (r !== null) {
            _useStyle = 'onearg';
            return r;
        }
        /* fallback to 3-arg callback only if 1-arg returned undefined/null */
        return execCallback3(cmd, to).then(function (r3) {
            _useStyle = 'cb3';
            return r3;
        });
    }).catch(function (e) {
        if (_useStyle === 'onearg') throw e;
        /* fallback only on bridge mismatch errors, never double-run long clean commands */
        var msg = String(e && e.message ? e.message : e);
        if (msg.indexOf('超时') >= 0) throw e;
        return execCallback3(cmd, to).then(function (r3) {
            _useStyle = 'cb3';
            return r3;
        });
    });
}

function q(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'"; }

/* ============================================================
 * Backend caller
 * ============================================================ */
var KSC = '/data/adb/modules/onesuite/clean/engine/ks_clean';
var KSC_ALT = '/data/adb/modules/oneclean/engine/ks_clean';
function runKSC(argsStr, timeoutMs) {
    var cmd = 'B=' + q(KSC) + '; [ -x "$B" ] || B=' + q(KSC_ALT) + '; "$B" ' + argsStr;
    return wrapExec(cmd, timeoutMs || 90000).then(function (res) {
        var out = (res && res.stdout) ? String(res.stdout) : '';
        var err = (res && res.stderr) ? String(res.stderr) : '';
        var i = out.indexOf('{'), j = out.lastIndexOf('}');
        if (i >= 0 && j > i) {
            try {
                var obj = JSON.parse(out.substring(i, j + 1));
                return obj;
            } catch (e) {}
        }
        var detail = err.trim() ? ('stderr: ' + err.trim().slice(0, 140)) : (out.trim() ? out.slice(0, 140) : '无 stdout');
        throw new Error('后端未返回有效 JSON（' + detail + '，errno=' + (res ? res.errno : '?') + '）');
    });
}

/* ============================================================
 * UI Helpers
 * ============================================================ */
function $(id) { return document.getElementById(id); }
function esc(s) {
    return String(s == null ? '' : s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}
function fmtBytes(n) {
    n = Number(n) || 0;
    if (n < 1024) return n + ' B';
    if (n < 1048576) return (n / 1024).toFixed(1) + ' KB';
    if (n < 1073741824) return (n / 1048576).toFixed(1) + ' MB';
    return (n / 1073741824).toFixed(2) + ' GB';
}
var toastTimer = null;
function toast(msg) {
    var t = $('toastBox');
    t.textContent = msg;
    t.classList.remove('hidden');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { t.classList.add('hidden'); }, 3200);
}

var ICONS = {
    chat: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M20 2H4c-1.1 0-2 .9-2 2v18l4-4h14c1.1 0 2-.9 2-2V4c0-1.1-.9-2-2-2z" fill="currentColor"/></svg>',
    qq: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm0 18c-4.41 0-8-3.59-8-8s3.59-8 8-8 8 3.59 8 8-3.59 8-8 8zm-3-9h2v2H9v-2zm4 0h2v2h-2v-2z" fill="currentColor"/></svg>',
    video: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M17 10.5V7c0-.55-.45-1-1-1H4c-.55 0-1 .45-1 1v10c0 .55.45 1 1 1h12c.55 0 1-.45 1-1v-3.5l4 4v-11l-4 4z" fill="currentColor"/></svg>',
    broom: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M19.36 2.72l1.42 1.42-5.72 5.71 1.07 1.07c.78.78.78 2.05 0 2.83l-6.36 6.36c-.39.39-.9.59-1.41.59-.51 0-1.02-.2-1.41-.59l-2.12-2.12c-.39-.39-.59-.9-.59-1.41 0-.51.2-1.02.59-1.41l6.36-6.36c.78-.78 2.05-.78 2.83 0l1.07 1.07 5.26-5.25zM3 21c2.5 0 4.5-2 4.5-4.5S5.5 12 3 12" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>',
    app: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M4 8h3V4h10v4h3v12H4V8zm2 2v8h12v-8H6z" fill="currentColor"/><path d="M7 4h10v4H7z" fill="none" stroke="currentColor" stroke-width="2"/></svg>',
    box: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M20 6h-8l-2-2H4c-1.1 0-2 .9-2 2v12c0 1.1.9 2 2 2h16c1.1 0 2-.9 2-2V8c0-1.1-.9-2-2-2zm0 12H4V6h5.17l2 2H20v10z" fill="currentColor"/></svg>',
    folder: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M10 4H4c-1.1 0-2 .9-2 2v12c0 1.1.9 2 2 2h16c1.1 0 2-.9 2-2V8c0-1.1-.9-2-2-2h-8l-2-2z" fill="currentColor"/></svg>',
    file: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M6 2c-1.1 0-1.99.9-1.99 2L4 20c0 1.1.89 2 2 2h8v-2H6V4h7v5h5v3h2V7l-5-5H6z" fill="currentColor"/></svg>',
    wrench: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M22.7 19l-9.1-9.1c.9-2.3.4-5-1.5-6.9-2-2-5-2.4-7.4-1.3L9 6 6 9 1.6 4.7C.4 7.1.9 10.1 2.9 12.1c1.9 1.9 4.6 2.4 6.9 1.5l9.1 9.1c.4.4 1 .4 1.4 0l2.3-2.3c.5-.4.5-1.1.1-1.4z" fill="currentColor"/></svg>'
};

var CATEGORIES = [
    { type: 'wechat',   title: '微信清理',   desc: '聊天动态文件、图片视频缓存与日志', icon: 'chat',   color: 'green',  group: 'app' },
    { type: 'qq',       title: 'QQ 清理',    desc: '接收文件缓存、Xlog 日志与临时数据', icon: 'qq',     color: 'blue',   group: 'app' },
    { type: 'douyin',   title: '抖音清理',   desc: '视频缓存、离线资源与 Web 缓存', icon: 'video',  color: 'pink',   group: 'app' },
    { type: 'junk',     title: '通用垃圾清理', desc: 'CZero 内置深度规则：残留缓存、日志、安装包残留', icon: 'broom', color: '', group: 'app' },
    { type: 'appcache', title: '应用缓存',   desc: '按应用列出缓存，自动跳过正在运行的 App', icon: 'app', color: 'blue', group: 'space' },
    { type: 'corpse',   title: '卸载残留',   desc: '已卸载应用遗留的私有目录与外部数据', icon: 'box',  color: 'orange', group: 'space' },
    { type: 'empty',    title: '空文件夹清理', desc: '删除无用空目录（保护相册、铃声、下载等标准目录）', icon: 'folder', color: 'gray', group: 'space' },
    { type: 'bigfile',  title: '大文件与安装包', desc: '超过阈值的大文件与旧包（移入隔离区，可恢复）', icon: 'file', color: 'orange', group: 'space' }
];

var state = {
    status: null,
    scanCache: {},   /* type -> last scan result */
    busy: false
};
var LS_AUTOPURGE = 'onesuite_clean_auto_purge';

/* ============================================================
 * Rendering cards
 * ============================================================ */
function renderCards() {
    var appHtml = '', spaceHtml = '';
    for (var i = 0; i < CATEGORIES.length; i++) {
        var c = CATEGORIES[i];
        var sc = state.scanCache[c.type];
        var badge = '<span class="size-badge plain">点击扫描</span>';
        if (sc) {
            if (c.type === 'empty') {
                badge = '<span class="size-badge' + (sc.count > 0 ? '' : ' plain') + '">' + (sc.count || 0) + ' 个空目录</span>';
            } else if (c.type === 'corpse') {
                badge = '<span class="size-badge' + (sc.total_bytes > 0 ? '' : ' plain') + '">' + (sc.count || 0) + ' 项 · ' + fmtBytes(sc.total_bytes) + '</span>';
            } else {
                var b = (c.type === 'bigfile') ? sc.total_bytes : sc.total_bytes;
                badge = '<span class="size-badge' + (b > 0 ? '' : ' plain') + '">' + fmtBytes(b || 0) + '</span>';
            }
        }
        var html = '<div class="clean-card" data-type="' + c.type + '">' +
            '<div class="icon-box ' + c.color + '">' + ICONS[c.icon] + '</div>' +
            '<div class="clean-info">' +
                '<div class="clean-title">' + esc(c.title) + '</div>' +
                '<div class="clean-desc">' + esc(c.desc) + '</div>' +
            '</div>' +
            '<div class="clean-right">' + badge + '</div>' +
        '</div>';
        if (c.group === 'app') appHtml += html; else spaceHtml += html;
    }
    $('appCards').innerHTML = appHtml;
    $('spaceCards').innerHTML = spaceHtml;
    var cards = document.querySelectorAll('.clean-card');
    for (var j = 0; j < cards.length; j++) {
        cards[j].addEventListener('click', function () {
            var t = this.getAttribute('data-type');
            openCategoryModal(t, false);
        });
    }
}

function renderStatus(st) {
    state.status = st;
    var total = st.disk_total || 1, free = st.disk_free || 0;
    var usedPct = Math.max(0, Math.min(100, Math.round((total - free) * 100 / total)));
    $('freeText').textContent = fmtBytes(free);
    $('diskSub').textContent = '共 ' + fmtBytes(total) + ' · 已用 ' + fmtBytes(total - free);
    $('ringPct').textContent = usedPct + '%';
    $('diskBar').style.width = usedPct + '%';

    var rbytes = st.recycle_bytes || 0, ritems = st.recycle_items || 0;
    if (rbytes > 0 || ritems > 0) {
        $('recycleBanner').classList.remove('hidden');
        $('recycleTitle').textContent = '回收站中有 ' + fmtBytes(rbytes) + '（' + ritems + ' 项）';
        $('recycleSub').textContent = '文件已安全移入回收站，点击立即释放才真正释放磁盘占用；保留 ' + (st.recycle_days || 2) + ' 天自动清理';
    } else {
        $('recycleBanner').classList.add('hidden');
    }
    $('selRecycleDays').value = String(st.recycle_days || 2);
    renderTrashSummary(st);
    var qsum = $('trashQSummary');
    if (qsum) qsum.textContent = '隔离区当前 ' + fmtBytes(st.q_bytes || 0) + ' · ' + (st.q_files || 0) + ' 个文件（可逐个恢复或彻底删除）';
}

function refreshStatus() {
    return runKSC('status', 45000).then(function (st) {
        renderStatus(st);
        setConn(true);
    }).catch(function (e) {
        setConn(false, e.message || String(e));
    });
}

function setConn(ok, msg) {
    var pill = $('connPill');
    pill.classList.remove('conn-ok', 'conn-loading', 'conn-err');
    if (ok) { pill.classList.add('conn-ok'); $('connText').textContent = '已连接'; }
    else {
        pill.classList.add('conn-err');
        $('connText').textContent = '连接失败';
        if (msg) $('connText').title = msg;
    }
}

/* ============================================================
 * Sheet modal
 * ============================================================ */
var modalBusy = false;
function openSheet(title, sub) {
    $('sheetTitle').textContent = title;
    $('sheetSub').textContent = sub || '';
    $('modalMask').classList.remove('hidden');
}
function closeSheet() {
    if (modalBusy) { toast('正在执行清理，请稍候…'); return; }
    $('modalMask').classList.add('hidden');
    state.scanCache = state.scanCache; // keep cache
}
function showLoading(msg) {
    $('sheetBody').innerHTML = '<div class="loading-box"><div class="spinner"></div><div>' + esc(msg || '正在扫描，请稍候…') + '</div></div>';
    $('sheetFoot').innerHTML = '';
}
function catMeta(t) {
    for (var i = 0; i < CATEGORIES.length; i++) if (CATEGORIES[i].type === t) return CATEGORIES[i];
    return { title: t, desc: '' };
}

/* Modal open & scan */
function ensureCloseInFoot() {
    var f = $('sheetFoot');
    if (f.querySelector && f.querySelector('.ksc-std-close')) return;
    var b = document.createElement('button');
    b.className = 'btn btn-outline ksc-std-close';
    b.textContent = '关闭';
    b.onclick = function () { closeSheet(); };
    f.insertBefore(b, f.firstChild);
}

function openCategoryModal(type, forceScan) {
    if (state.busy || modalBusy) { toast('请先等待当前任务完成'); return; }
    var m = catMeta(type);
    openSheet(m.title, m.desc);
    var cached = state.scanCache[type];
    if (cached && !forceScan) {
        renderScanModal(type, cached);
    } else {
        doScanIntoModal(type);
    }
}

function scanCmdFor(type) {
    if (type === 'bigfile') return "scan bigfile 20 7";
    return 'scan ' + q(type);
}

function doScanIntoModal(type) {
    showLoading('正在扫描「' + catMeta(type).title + '」…');
    var t0 = Date.now();
    runKSC(scanCmdFor(type), 120000).then(function (res) {
        state.scanCache[type] = res;
        renderCards();
        renderScanModal(type, res);
        var sub = $('sheetSub');
        sub.textContent = catMeta(type).desc + ' · 耗时 ' + ((Date.now() - t0) / 1000).toFixed(1) + 's';
    }).catch(function (e) {
        $('sheetBody').innerHTML = '<div class="result-banner err"><strong>扫描失败</strong>' + esc(e.message || String(e)) + '</div>';
        $('sheetFoot').innerHTML = '<button class="btn btn-tonal" id="btnRetryScan">重试扫描</button>';
        $('btnRetryScan').onclick = function () { doScanIntoModal(type); };
    });
}

function renderScanModal(type, res) {
    var body = $('sheetBody'), foot = $('sheetFoot');
    var selAllBtn = '';

    if (type === 'empty') {
        var dirs = res.items || [];
        var h = '<div class="result-banner"><strong>发现 ' + (res.count || 0) + ' 个可清理空目录</strong>已自动保护相册、DCIM、铃声、通知音、下载目录、应用根目录与隐藏目录。</div>';
        if (dirs.length === 0) h += '<div class="empty-tip">非常干净，没有需要清理的空文件夹</div>';
        for (var i = 0; i < dirs.length; i++) {
            h += '<div class="item-row"><div class="item-main"><div class="item-name">' + esc(dirs[i]) + '</div></div></div>';
        }
        body.innerHTML = h;
        foot.innerHTML = (res.count || 0) > 0
            ? '<button class="btn btn-tonal" id="mRescan">重新扫描</button><button class="btn btn-primary" id="mDoClean">清理 ' + res.count + ' 个空目录</button>'
            : '<button class="btn btn-tonal" id="mRescan">重新扫描</button>';
        $('mRescan').onclick = function () { doScanIntoModal(type); };
        if (res.count > 0) $('mDoClean').onclick = function () { doCleanInModal(type, ''); };
        return;
    }

    if (type === 'appcache') {
        var items = res.items || [];
        var selCount = 0, selBytes = 0;
        var h2 = '<div class="result-banner"><strong>可清理缓存 ' + fmtBytes(res.total_bytes || 0) + '</strong>勾选需要清理缓存的 App（默认勾选全部未运行应用），运行中的应用已自动保护跳过。</div>';
        var selOpts = '<div class="row-gap wrap mb12"><button class="btn btn-outline btn-sm" id="btnChkAll">全选可清项</button><button class="btn btn-outline btn-sm" id="btnChkNone">全不选</button></div>';
        for (var k = 0; k < items.length; k++) {
            var it = items[k];
            var can = it.allowed && !it.running;
            var chk = can ? 'checked' : '';
            var dis = can ? '' : 'disabled';
            if (can) { selCount++; selBytes += it.bytes; }
            var tags = it.running ? '<span class="tag warn">运行中保护</span>' : (!it.allowed ? '<span class="tag">白名单/部分保护</span>' : '');
            h2 += '<label class="item-row"><input type="checkbox" class="checkbox app-chk" data-pkg="' + esc(it.pkg) + '" data-bytes="' + it.bytes + '" ' + chk + ' ' + dis + '>' +
                '<div class="item-main"><div class="item-name">' + esc(it.pkg) + tags + '</div><div class="item-sub">' + esc(String(it.paths || '').replace(/;/g, ' , ')).slice(0, 90) + '</div></div>' +
                '<div class="item-size">' + fmtBytes(it.bytes) + '</div></label>';
        }
        body.innerHTML = h2 + (items.length ? selOpts.replace('class="row-gap wrap mb12"', 'class="row-gap wrap mb12" style="margin-bottom:12px"') : '<div class="empty-tip">未发现应用缓存</div>');
        /* move selector bar above list for convenience */
        if (items.length) body.insertBefore(body.lastElementChild, body.children[1]);
        var hasCleanable = items.some(function (x) { return x.allowed && !x.running; });
        foot.innerHTML = (hasCleanable
            ? '<button class="btn btn-tonal" id="mRescan">重新扫描</button><button class="btn btn-primary" id="mDoClean">清理所选</button>'
            : '<button class="btn btn-tonal" id="mRescan">重新扫描</button>');
        $('mRescan').onclick = function () { doScanIntoModal(type); };
        var bAll = $('btnChkAll'), bNone = $('btnChkNone');
        if (bAll) bAll.onclick = function () {
            var c = document.querySelectorAll('.app-chk:not([disabled])');
            for (var x = 0; x < c.length; x++) c[x].checked = true;
        };
        if (bNone) bNone.onclick = function () {
            var c = document.querySelectorAll('.app-chk');
            for (var x = 0; x < c.length; x++) c[x].checked = false;
        };
        if ($('mDoClean')) $('mDoClean').onclick = function () {
            var c = document.querySelectorAll('.app-chk');
            var pkgs = [];
            for (var x = 0; x < c.length; x++) if (c[x].checked && !c[x].disabled) pkgs.push(c[x].getAttribute('data-pkg'));
            if (!pkgs.length) { toast('请先勾选要清理的应用'); return; }
            var csv = pkgs.join(',');
            if (!/^[a-zA-Z0-9.,_]+$/.test(csv)) { toast('包名格式异常'); return; }
            doCleanInModal(type, csv);
        };
        return;
    }

    if (type === 'corpse') {
        var list = res.items || [];
        var hc = '<div class="result-banner"><strong>发现 ' + (res.count || 0) + ' 个卸载残留目录 · ' + fmtBytes(res.total_bytes || 0) + '</strong>这些应用已不在系统中。小于 512MB 的已默认勾选；大目录可能是预下载资源，默认不勾选请人工确认。</div>';
        if (list.length === 0) hc += '<div class="empty-tip">没有检测到卸载残留</div>';
        for (var r = 0; r < list.length; r++) {
            var row = list[r];
            var big = (row.risk !== 'L3');
            var ck = (!big) ? 'checked' : '';
            hc += '<label class="item-row"><input type="checkbox" class="checkbox corpse-chk" data-p="' + esc(row.path) + '" ' + ck + '>' +
                '<div class="item-main"><div class="item-name">' + esc(row.path.split('/').pop()) + (big ? '<span class="tag warn">大目录·请确认</span>' : '') + '</div>' +
                '<div class="item-sub">' + esc(row.path) + '<br>' + esc(row.note || '') + '</div></div>' +
                '<div class="item-size">' + fmtBytes(row.bytes) + '</div></label>';
        }
        body.innerHTML = hc;
        foot.innerHTML = (list.length
            ? '<button class="btn btn-tonal" id="mRescan">重新扫描</button><button class="btn btn-primary" id="mDoClean">清理勾选残留</button>'
            : '<button class="btn btn-tonal" id="mRescan">重新扫描</button>');
        $('mRescan').onclick = function () { doScanIntoModal(type); };
        if ($('mDoClean')) $('mDoClean').onclick = function () {
            var c = document.querySelectorAll('.corpse-chk'), ps = [];
            for (var x = 0; x < c.length; x++) if (c[x].checked) ps.push(c[x].getAttribute('data-p'));
            if (!ps.length) { toast('请先勾选要清理的残留项'); return; }
            var csv = ps.join(',');
            if (!/^[a-zA-Z0-9\/._,-]+$/.test(csv)) { toast('路径格式异常'); return; }
            doCleanInModal(type, csv);
        };
        return;
    }

    if (type === 'bigfile') {
        var samples = res.samples || [];
        var exts = res.by_ext || [];
        var hb = '<div class="result-banner"><strong>符合条件的文件：' + (res.total_files || 0) + ' 个 · ' + fmtBytes(res.total_bytes || 0) + '</strong>筛选条件：大于 20MB 且超过 7 天未修改的安装包、压缩包、镜像、字体等。<br>清理后<strong>移入隔离区</strong>（不会直接永久删除，可在「回收站」页逐个恢复或彻底删除）。</div>';
        if (exts.length) {
            hb += '<div class="muted mb8">按类型汇总：';
            for (var e = 0; e < exts.length && e < 12; e++) hb += '<span class="tag">' + esc(exts[e].ext) + ' · ' + fmtBytes(exts[e].bytes) + '</span>';
            hb += '</div>';
        }
        for (var s = 0; s < samples.length; s++) {
            hb += '<div class="item-row"><div class="item-main"><div class="item-name">' + esc(samples[s].path) + '</div></div><div class="item-size">' + fmtBytes(samples[s].bytes) + '</div></div>';
        }
        if (!samples.length) hb += '<div class="empty-tip">没有找到符合大文件条件的内容</div>';
        body.innerHTML = hb;
        foot.innerHTML = '<button class="btn btn-tonal" id="mRescan">重新扫描</button><button class="btn btn-primary" id="mDoClean">移入隔离区</button>';
        $('mRescan').onclick = function () { doScanIntoModal(type); };
        $('mDoClean').onclick = function () { doCleanInModal(type, ''); };
        return;
    }

    /* CZero native targets (wechat / qq / douyin / junk): show groups */
    var gs = res.groups || [];
    var ghtml = '<div class="result-banner"><strong>共扫描到 ' + fmtBytes(res.total_bytes || 0) + '（' + (res.count || 0) + ' 项）</strong>下方展示分组概览，点击「立即清理」将全部交由 CZero 原生引擎移入回收站（安全可恢复，不动个人重要文件）。</div>';
    if (!gs.length) ghtml += '<div class="empty-tip">未发现可清理项目</div>';
    for (var g = 0; g < gs.length; g++) {
        ghtml += '<div class="item-row"><div class="item-main"><div class="item-name">' + esc(gs[g].name || gs[g].label) + '</div><div class="item-sub">' + (gs[g].count || 0) + ' 项</div></div><div class="item-size">' + fmtBytes(gs[g].bytes) + '</div></div>';
    }
    body.innerHTML = ghtml;
    foot.innerHTML = '<button class="btn btn-tonal" id="mRescan">重新扫描</button><button class="btn btn-primary" id="mDoClean">立即清理 ' + fmtBytes(res.total_bytes || 0) + '</button>';
    $('mRescan').onclick = function () { doScanIntoModal(type); };
    $('mDoClean').onclick = function () { doCleanInModal(type, ''); };
}

function cleanCmdFor(type, csv) {
    if (type === 'bigfile') return "clean bigfile 20 7";
    if (type === 'appcache') return 'clean appcache ' + q(csv || 'all');
    if (type === 'corpse') return 'clean corpse ' + q(csv || '');
    return 'clean ' + q(type);
}

function doCleanInModal(type, csv) {
    modalBusy = true;
    $('sheetSub').textContent = '正在执行清理，请稍候…';
    showLoading('正在清理「' + catMeta(type).title + '」，大文件或大量项目可能需要几秒…');
    runKSC(cleanCmdFor(type, csv), 200000).then(function (res) {
        modalBusy = false;
        delete state.scanCache[type];
        renderCards();
        refreshStatus();
        renderCleanSummary([{ type: type, res: res }]);
    }).catch(function (e) {
        modalBusy = false;
        $('sheetBody').innerHTML = '<div class="result-banner err"><strong>清理命令异常</strong>' + esc(e.message || String(e)) + '<br><small>如部分文件已移入回收站，可在「回收站」页一键恢复。</small></div>';
        $('sheetFoot').innerHTML = '<button class="btn btn-tonal" id="mCloseOk">关闭</button>';
        $('mCloseOk').onclick = closeSheet;
    });
}

function renderCleanSummary(results) {
    openSheet('清理完成', '以下为真实引擎执行统计，不虚报');
    var totalFreed = 0, totalMoved = 0, totalQuarantine = 0, totalItems = 0, lines = '';
    for (var i = 0; i < results.length; i++) {
        var r = results[i].res || {}, t = results[i].type;
        var title = catMeta(t).title;
        var movedB = Number(r.moved_bytes || 0), freedB = Number(r.freed_bytes || 0), remB = Number(r.removed_bytes || 0);
        var detail = '';
        if (t === 'empty') {
            detail = '删除 ' + (r.removed || 0) + ' 个空目录';
        } else if (t === 'bigfile') {
            var qb = Number(r.removed_bytes || 0), qn = Number(r.removed_files || 0);
            if (qb > 0 || qn > 0) {
                totalQuarantine += qb;
                detail = '移入隔离区 ' + qn + ' 个文件，共 ' + fmtBytes(qb) + '（到「回收站」页下方隔离区列表逐个恢复或彻底删除）';
            } else {
                detail = '没有符合条件的文件，未移动任何内容';
            }
        } else if (movedB > 0 || (t !== 'appcache' && t !== 'corpse' && t !== 'bigfile')) {
            totalMoved += movedB;
            totalItems += (r.moved_count || 0);
            detail = '移入回收站 ' + (r.moved_count || 0) + ' 项，共 ' + fmtBytes(movedB);
        } else if (remB > 0) {
            totalFreed += freedB || remB;
            detail = '直接释放 ' + fmtBytes(freedB || remB);
        } else {
            totalFreed += freedB;
            detail = '直接释放 ' + fmtBytes(freedB) + (r.count !== undefined ? '（' + r.count + ' 个应用）' : '') + (r.skipped_running ? '，跳过 ' + r.skipped_running + ' 个运行中应用' : '');
        }
        lines += '<div class="item-row"><div class="item-main"><div class="item-name">' + esc(title) + '</div><div class="item-sub">' + esc(detail) + '</div></div></div>';
    }

    var head = '<div class="result-banner"><strong>直接释放 ' + fmtBytes(totalFreed) + ' · 移入回收站 ' + fmtBytes(totalMoved) + (totalQuarantine > 0 ? (' · 移入隔离区 ' + fmtBytes(totalQuarantine)) : '') + '</strong>';
    if (totalMoved > 0 || totalQuarantine > 0) {
        head += '提示：移入回收站/隔离区的文件尚未减少磁盘占用。';
        if (totalMoved > 0) head += '回收站可点下方<strong>「立即释放回收站空间」</strong>真正腾空间，或稍后撤销恢复；';
        if (totalQuarantine > 0) head += '隔离区请到「回收站」页下方逐个恢复或彻底删除；';
    } else {
        head += '本次清理已直接释放磁盘空间。';
    }
    head += '</div>';

    $('sheetBody').innerHTML = head + lines;
    var foot = '';
    if (totalMoved > 0) {
        foot += '<button class="btn btn-primary" id="sumPurge">立即释放回收站空间</button>';
        foot += '<button class="btn btn-tonal" id="sumRestore">撤销恢复</button>';
    }
    foot += '<button class="btn btn-outline" id="sumClose">完成</button>';
    $('sheetFoot').innerHTML = foot;

    if ($('sumPurge')) $('sumPurge').onclick = function () { trashAction('purge', 'all', true); };
    if ($('sumRestore')) $('sumRestore').onclick = function () {
        modalBusy = true;
        runKSC("trash restore all", 180000).then(function (r) {
            modalBusy = false;
            toast('已恢复 ' + (r.restored || 0) + ' 项文件到原位置');
            refreshStatus();
            closeSheet();
        }).catch(function (e) { modalBusy = false; toast('恢复失败: ' + (e.message || e)); });
    };
    $('sumClose').onclick = closeSheet;
}

/* ============================================================
 * One-click clean & scan all
 * ============================================================ */
function oneClickClean() {
    if (state.busy || modalBusy) { toast('正在执行其它任务，请稍候'); return; }
    var order = ['wechat', 'qq', 'douyin', 'junk', 'appcache', 'empty'];
    var idx = 0, results = [];
    modalBusy = true;
    openSheet('一键智能清理', '正在初始化 CZero 引擎…');

    function nextStep() {
        if (idx >= order.length) {
            modalBusy = false;
            refreshHistory();
            var st = state.status;
            var autoPurge = false;
            try { autoPurge = localStorage.getItem(LS_AUTOPURGE) === '1'; } catch (e) {}
            if (autoPurge) {
                runKSC('trash purge all', 180000).then(function (r) {
                    refreshStatus().then(function () {
                        renderCleanSummary(results);
                        toast('已自动释放回收站 ' + fmtBytes(r.freed_bytes || 0) + '，空间已真正释放');
                    });
                }).catch(function () { renderCleanSummary(results); });
            } else {
                refreshStatus().then(function () { renderCleanSummary(results); });
            }
            return;
        }
        var t = order[idx++];
        $('sheetSub').textContent = '正在清理 (' + idx + '/' + order.length + ')：' + catMeta(t).title;
        showLoading('正在清理 ' + catMeta(t).title + ' …');
        runKSC(cleanCmdFor(t, 'all'), 200000).then(function (r) {
            results.push({ type: t, res: r });
            nextStep();
        }).catch(function (e) {
            results.push({ type: t, res: { ok: false, error: String(e.message || e) } });
            nextStep();
        });
    }
    nextStep();
}

function scanAllSequential() {
    if (state.busy || modalBusy) { toast('正在执行其它任务'); return; }
    var order = ['wechat', 'qq', 'douyin', 'junk', 'appcache', 'empty'];
    var i = 0;
    modalBusy = true;
    openSheet('全部扫描', '只读扫描，不会删除任何文件');
    function step() {
        if (i >= order.length) {
            modalBusy = false;
            $('sheetTitle').textContent = '全部扫描完成';
            $('sheetSub').textContent = '各卡片已更新可清理大小，点击卡片可查看明细并清理';
            showScanOverview();
            return;
        }
        var t = order[i++];
        $('sheetSub').textContent = '扫描中 (' + i + '/' + order.length + ')：' + catMeta(t).title;
        showLoading('正在扫描 ' + catMeta(t).title + ' …');
        runKSC(scanCmdFor(t), 120000).then(function (r) {
            state.scanCache[t] = r;
            renderCards();
            step();
        }).catch(function () { step(); });
    }
    step();
}

function showScanOverview() {
    var b = '<div class="result-banner"><strong>扫描完成 · 共发现 ' + fmtBytes(overviewTotal()) + '</strong>点击任一卡片查看明细；专项与应用缓存清理会先保护聊天与个人文件。</div>';
    var totalRow = '';
    for (var i = 0; i < CATEGORIES.length; i++) {
        var c = CATEGORIES[i], sc = state.scanCache[c.type];
        if (!sc) continue;
        var bsize = sc.total_bytes || 0, cnt = sc.count || 0;
        totalRow += '<div class="item-row" data-jump="' + c.type + '" style="cursor:pointer"><div class="item-main"><div class="item-name">' + esc(c.title) + '</div><div class="item-sub">点击查看明细并清理</div></div><div class="item-size">' + (c.type === 'empty' ? cnt + ' 个' : fmtBytes(bsize)) + '</div></div>';
    }
    $('sheetBody').innerHTML = b + totalRow;
    $('sheetFoot').innerHTML = '<button class="btn btn-tonal" id="ovClose">关闭</button><button class="btn btn-primary" id="ovQuick">立即一键清理</button>';
    $('ovClose').onclick = closeSheet;
    $('ovQuick').onclick = function () { oneClickClean(); };
    var rows = $('sheetBody').querySelectorAll('[data-jump]');
    for (var k = 0; k < rows.length; k++) {
        rows[k].onclick = function () { openCategoryModal(this.getAttribute('data-jump'), false); };
    }
}
function overviewTotal() {
    var s = 0, keys = Object.keys(state.scanCache);
    for (var i = 0; i < keys.length; i++) s += state.scanCache[keys[i]].total_bytes || 0;
    return s;
}

/* ============================================================
 * Trash page
 * ============================================================ */
function renderTrashSummary(st) {
    $('trashSummary').textContent = '当前占用 ' + fmtBytes(st.recycle_bytes || 0) + ' · ' + (st.recycle_items || 0) + ' 个文件 / ' + (st.recycle_sessions || 0) + ' 个会话';
}

function askConfirm(msg) {
    try { return window.confirm(msg) === true; } catch (e) { return false; }
}

function loadTrashPage() {
    loadQuarantine();
    runKSC('trash list', 45000).then(function (r) {
        var list = r.list || [];
        if (!list.length) { $('trashList').innerHTML = '<div class="empty-tip">回收站是空的，没有待恢复或待释放的文件</div>'; return; }
        var h = '';
        for (var i = 0; i < list.length; i++) {
            var s = list[i];
            var dt = s.created ? new Date(Number(s.created) * 1000) : null;
            var ds = dt ? (dt.getMonth() + 1) + '-' + dt.getDate() + ' ' + dt.getHours() + ':' + dt.getMinutes() : '';
            h += '<div class="pad-card" style="margin-bottom:0">' +
                '<div class="row-between"><div><div class="card-title">' + esc(ds || ('会话 ' + s.id)) + '</div>' +
                '<div class="muted">' + (s.count || 0) + ' 项文件 · ' + fmtBytes(s.bytes || 0) + ' · 会话号 ' + esc(s.id) + '</div></div></div>' +
                '<div class="row-gap wrap mt12">' +
                    '<button class="btn btn-tonal btn-sm trash-res" data-id="' + esc(s.id) + '">恢复此会话</button>' +
                    '<button class="btn btn-outline btn-sm trash-pur" data-id="' + esc(s.id) + '">彻底删除此会话</button>' +
                '</div></div>';
        }
        $('trashList').innerHTML = h;
        bindBtns('.trash-res', function () { trashAction('restore', this.getAttribute('data-id'), false); });
        bindBtns('.trash-pur', function () { trashAction('purge', this.getAttribute('data-id'), false); });
    }).catch(function (e) {
        $('trashList').innerHTML = '<div class="empty-tip">读取失败：' + esc(e.message || e) + '</div>';
    });
}

function trashAction(act, id, closeModalOnDone) {
    if (modalBusy) return;
    modalBusy = true;
    toast(act === 'restore' ? '正在恢复文件…' : '正在彻底释放空间…');
    runKSC('trash ' + act + ' ' + q(id || 'all'), 180000).then(function (r) {
        modalBusy = false;
        refreshStatus();
        loadTrashPage();
        refreshHistory();
        if (closeModalOnDone) closeSheet();
        if (act === 'restore') toast('已恢复 ' + (r.restored || 0) + ' 项文件，失败 ' + (r.failed || 0));
        else toast('已释放回收站空间 ' + fmtBytes(r.freed_bytes || 0));
    }).catch(function (e) {
        modalBusy = false;
        toast('操作失败：' + (e.message || e));
    });
}

/* ---------- 大文件隔离区（/data/media/0/.oneclean_quarantine，manifest 可追溯原路径） ---------- */
function loadQuarantine() {
    var box = $('quarantineList');
    if (!box) return;
    runKSC('qlist', 45000).then(function (r) {
        var items = r.items || [];
        if (!items.length) {
            box.innerHTML = '<div class="empty-tip">隔离区是空的，没有待恢复或待释放的文件</div>';
            return;
        }
        var h = '';
        for (var i = 0; i < items.length; i++) {
            var it = items[i];
            var dt = it.ts ? new Date(Number(it.ts) * 1000) : null;
            var ds = dt ? (dt.getMonth() + 1) + '-' + dt.getDate() + ' ' + dt.getHours() + ':' + (dt.getMinutes() < 10 ? '0' : '') + dt.getMinutes() : '';
            var base = it.orig ? it.orig.split('/').pop() : it.name;
            h += '<div class="pad-card" style="margin-bottom:0">' +
                '<div class="row-between"><div style="min-width:0">' +
                '<div class="card-title" style="word-break:break-all">' + esc(base) + (it.known ? '' : '<span class="tag warn">无来源记录</span>') + '</div>' +
                '<div class="muted" style="word-break:break-all">' + (it.orig ? ('原路径 ' + esc(it.orig)) : ('隔离名 ' + esc(it.name))) + (ds ? (' · 隔离于 ' + esc(ds)) : '') + '</div>' +
                '</div><div class="item-size">' + fmtBytes(it.bytes || 0) + '</div></div>' +
                '<div class="row-gap wrap mt12">' +
                    (it.known ? '<button class="btn btn-tonal btn-sm q-res" data-name="' + esc(it.name) + '">恢复到原位置</button>' : '') +
                    '<button class="btn btn-outline btn-sm q-del" data-name="' + esc(it.name) + '">彻底删除</button>' +
                '</div></div>';
        }
        box.innerHTML = h;
        bindBtns('.q-res', function () { quarantineAction('qrestore', this.getAttribute('data-name')); });
        bindBtns('.q-del', function () {
            var nm = this.getAttribute('data-name');
            if (!askConfirm('将彻底删除隔离文件：' + nm + '\n删除后不可恢复，确定继续？')) { toast('已取消'); return; }
            quarantineAction('qpurge', nm);
        });
    }).catch(function (e) {
        box.innerHTML = '<div class="empty-tip">隔离区读取失败：' + esc(e.message || e) + '</div>';
    });
}

function quarantineAction(cmd, id) {
    if (modalBusy) return;
    modalBusy = true;
    toast(cmd === 'qrestore' ? '正在恢复隔离文件…' : '正在删除隔离文件…');
    runKSC(cmd + ' ' + q(id || 'all'), 180000).then(function (r) {
        modalBusy = false;
        if (cmd === 'qrestore') toast('已恢复 ' + (r.restored || 0) + ' 个文件' + (r.failed ? ('，失败 ' + r.failed + ' 个') : ''));
        else toast('已彻底删除 ' + (r.files || 0) + ' 个文件，释放 ' + fmtBytes(r.freed_bytes || 0));
        refreshStatus();
        loadTrashPage();
        refreshHistory();
    }).catch(function (e) {
        modalBusy = false;
        toast('操作失败：' + (e.message || e));
    });
}

/* ============================================================
 * Whitelist & settings & history
 * ============================================================ */
function loadWl() {
    runKSC('wl list', 30000).then(function (r) {
        var lines = r.lines || [];
        if (!lines.length) { $('wlList').innerHTML = '<div class="empty-tip">暂无自定义白名单（默认已启用安全保护规则）</div>'; return; }
        var h = '';
        for (var i = 0; i < lines.length; i++) {
            h += '<div class="wl-item"><span style="word-break:break-all">' + esc(lines[i]) + '</span><button class="btn btn-outline btn-sm wl-del" data-v="' + esc(lines[i]) + '">移除</button></div>';
        }
        $('wlList').innerHTML = h;
        bindBtns('.wl-del', function () {
            var v = this.getAttribute('data-v');
            runKSC('wl remove ' + q(v), 30000).then(function () { toast('已移除白名单'); loadWl(); });
        });
    });
}

function refreshHistory() {
    runKSC('history', 30000).then(function (r) {
        var items = r.items || [];
        if (!items.length) { $('historyList').innerHTML = '<div class="empty-tip">暂无操作记录</div>'; return; }
        var h = '';
        for (var i = 0; i < items.length; i++) {
            h += '<div class="hist-item"><span class="hist-time">' + esc(items[i].ts || '') + '</span>' + esc(itemLabelZh(items[i].text || '')) + '</div>';
        }
        $('historyList').innerHTML = h;
    });
}
function itemLabelZh(s) {
    return String(s).replace('into recycle bin', '移入回收站（可恢复）')
        .replace('wechat', '微信').replace('qq', 'QQ').replace('douyin', '抖音').replace('junk', '通用垃圾')
        .replace('moved ', '移入 ')
        .replace('items / ', '项 / ')
        .replace('App cache cleaned:', '应用缓存清理：')
        .replace('apps,', '个应用，')
        .replace('MB freed (skipped', 'MB，跳过运行中应用 ')
        .replace('running)', '');
}

function bindBtns(sel, fn) {
    var els = document.querySelectorAll(sel);
    for (var i = 0; i < els.length; i++) els[i].addEventListener('click', fn);
}

/* Tab switching */
function initEvents() {
    var navs = document.querySelectorAll('.nav-item');
    for (var i = 0; i < navs.length; i++) {
        navs[i].addEventListener('click', function () {
            for (var j = 0; j < navs.length; j++) navs[j].classList.remove('active');
            this.classList.add('active');
            var t = this.getAttribute('data-tab');
            $('tabHome').classList.toggle('active', t === 'Home');
            $('tabTrash').classList.toggle('active', t === 'Trash');
            $('tabSet').classList.toggle('active', t === 'Set');
            if (t === 'Trash') loadTrashPage();
            if (t === 'Set') { loadWl(); refreshHistory(); }
        });
    }
    $('btnQuickClean').onclick = oneClickClean;
    $('btnScanAll').onclick = scanAllSequential;
    $('sheetClose').onclick = closeSheet;
    $('modalMask').addEventListener('click', function (e) { if (e.target === $('modalMask')) closeSheet(); });

    $('btnBannerPurge').onclick = function () { trashAction('purge', 'all', true); };
    $('btnBannerRestore').onclick = function () { trashAction('restore', 'all', true); };
    $('btnRefreshTrash').onclick = loadTrashPage;
    $('btnTrashPurgeAll').onclick = function () { trashAction('purge', 'all', false); };
    $('btnTrashRestoreAll').onclick = function () { trashAction('restore', 'all', false); };

    var qclearFn = function () {
        if (modalBusy) return;
        var go = function (st) {
            var n = (st && st.q_files) || 0, b = (st && st.q_bytes) || 0;
            var msg = '将彻底删除隔离区中 ' + n + ' 个文件，共 ' + fmtBytes(b) + '（删除后不可恢复）。\n确定继续？';
            if (!askConfirm(msg)) { toast('已取消，未删除任何文件'); return; }
            quarantineAction('qpurge', 'all');
        };
        if (state.status) { go(state.status); }
        else {
            runKSC('status', 45000).then(go).catch(function (e) { toast('读取隔离区状态失败：' + (e.message || e)); });
        }
    };
    $('btnClearQuarantine').onclick = qclearFn;
    $('btnClearQ2').onclick = qclearFn;

    $('btnSysTrim').onclick = function () {
        toast('正在执行系统缓存裁剪与 fstrim…');
        runKSC('trim', 200000).then(function (r) {
            toast('系统缓存裁剪完成 (pm rc=' + r.pm_rc + ', fstrim rc=' + r.fstrim_rc + ')');
            refreshStatus();
        }).catch(function (e) { toast('执行失败：' + (e.message || e)); });
    };

    $('btnWlAdd').onclick = function () {
        var v = $('wlInput').value.trim();
        if (!v) { toast('请输入包名或路径'); return; }
        if (!/^[a-zA-Z0-9\/._-]+$/.test(v)) { toast('仅支持字母数字、点、下划线、横线与 / 路径'); return; }
        runKSC('wl add ' + q(v), 30000).then(function () {
            $('wlInput').value = '';
            toast('已加入白名单');
            loadWl();
        }).catch(function (e) { toast('添加失败：' + (e.message || e)); });
    };

    $('selRecycleDays').onchange = function () {
        var d = $('selRecycleDays').value;
        runKSC('set recycle_days ' + parseInt(d, 10), 30000).then(function (st) {
            renderStatus(st);
            toast('回收站自动清理保留天数已设为 ' + d + ' 天');
        });
    };

    try { $('swAutoPurge').checked = localStorage.getItem(LS_AUTOPURGE) === '1'; } catch (e) {}
    $('swAutoPurge').onchange = function () {
        try { localStorage.setItem(LS_AUTOPURGE, $('swAutoPurge').checked ? '1' : '0'); } catch (e) {}
        toast($('swAutoPurge').checked ? '已开启：一键清理后将自动彻底释放回收站' : '已关闭：清理后先保留在回收站，可手动撤销');
    };
}

/* Boot */
function boot() {
    renderCards();
    initEvents();
    var _sf = $('sheetFoot');
    if (_sf && typeof MutationObserver === 'function') {
        var _mo = new MutationObserver(function () { ensureCloseInFoot(); });
        _mo.observe(_sf, { childList: true });
    }

    if (!SHELL) {
        setConn(false, '未检测到 root 管理器桥接对象');
        $('diskSub').textContent = '请在 KernelSU / FinaSU 的模块 WebUI 中打开此页面';
        return;
    }
    var p = $("connPill"); p.classList.remove("conn-ok","conn-err"); p.classList.add("conn-loading"); $("connText").textContent = "连接中";
    refreshStatus().then(function () {
        runKSC('status', 30000).catch(function () {});
    });
}

boot();
})();
