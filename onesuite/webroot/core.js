/* core.js - 欧加真墓碑增强 6.0 前端桥接层与逻辑层
 *
 * 分三层：
 *   1) 桥接层  wrapExec()  —— 兼容 ksu / apd / ap / $ / mmrl，统一返回 {errno, stdout, stderr}
 *   2) 数据层  API         —— 只调模块自己的 7 个入口脚本（info.sh status|log /
 *                            list.sh apps|installed|im|params /
 *                            rule.sh set|del|clear|im|imdel|hide /
 *                            set.sh param|mode|switch / config.sh export|import /
 *                            apply.sh / detect_manager.sh），解析成对象。
 *                            5.3 起子脚本从 19 个并成 9 个，这里只列前端碰得到的
 *   3) 视图层  render/事件 —— 全部 addEventListener，无 inline onclick
 *
 * 无任何 shell 接口时自动进入 Mock 模式（内置假数据），浏览器直接打开 index.html 也能预览。
 */
(function () {
'use strict';

/* ============================================================
 * 常量
 * ============================================================ */

var MODDIR   = '/data/adb/modules/onesuite/onetomb';
var BINDIR   = MODDIR + '/bin/';
var LOGFILE  = MODDIR + '/tombstone_optimizer.log';
var TARGET   = '/data/oplus/os/bpm/sys_elsa_config_list.xml';
var RUNTIME  = MODDIR + '/runtime/merged.xml';
var OFFICIAL = MODDIR + '/official_elsa_config_list.xml';

var EXEC_TIMEOUT   = 15000;   // 普通命令超时（毫秒）
var REBOOT_TIMEOUT = 5000;    // reboot 会在返回前断连，给短超时
var AUTO_REFRESH   = 10000;   // 自动刷新间隔，用递归 setTimeout，不用 setInterval
var LOG_TAIL_LINES = 200;     // 日志页显示的行数

var OP_LOG_KEY = 'ofreezer_oplog_v1';
var OP_LOG_MAX = 15;          // 操作日志 localStorage 缓存条数
var HOME_LOG_MAX = 3;         // 首页只显示最近几条

/* 全局参数页的预设模式。前三个预设**会真的写 params.conf**：
 * 由 bin/set.sh mode 按 lib.sh 的 mode_table() 一次性重写 12 行。
 *
 * 各模式的含义（界面上不展示了，但这里记着）：
 *   保守 = 冻结节奏最慢，后台留得最久，代价是更耗电（base × 1.5）
 *   均衡 = 冻结节奏跟优化版 base 的默认一致（= params.conf 一行不写）
 *   激进 = 冻得最早最狠，后台保活最差，最省电（base ÷ 2）
 *   自定义 = 逐项手动调，只写你动过的那些 */
var TUNE_MODES = ['conservative', 'balanced', 'aggressive', 'custom'];
/* 档位**不存 localStorage**，它落在模块里的 custom/mode.conf，随 info.sh status
 * 的 tuneMode 键一起回来（见 refresh()）。
 *
 * 以前存 localStorage 是个坑：清掉管理器缓存后界面回落成「均衡」，
 * 而 params.conf 里还留着激进档写的 12 行 —— 界面和实际生效值对不上。
 * 档位是"模块的状态"，不是"这个 WebView 的状态"，就该跟着模块走。
 *
 * 这个常量现在的含义只剩「info.sh status 还没回来那一帧先按均衡画」：tune 页在
 * 主页背后，用户点过去时 status 早就回来了，实际看不到这个初值；留着只是
 * 免得首帧渲染时 tuneLocked() 拿到空串，把本该只读的列表画成可编辑。 */
var DEFAULT_TUNE_MODE = 'balanced';

/* inherit 的 9 个取值 —— 全部保留（其中 4 个当前 XML 里没用到，但接口保留） */
var INHERITS = [
    'lcdon', 'lcdoff', 'night', 'lcdoffSkipMS', 'nightSkipMS',
    'extremeFg', 'charging', 'fastFreeze', 'minSystem'
];
var INHERIT_LABEL = {
    lcdon:         'lcdon（亮屏）',
    lcdoff:        'lcdoff（灭屏）',
    night:         'night（夜间）',
    lcdoffSkipMS:  'lcdoffSkipMS（灭屏跳过后台）',
    nightSkipMS:   'nightSkipMS（夜间跳过后台）',
    extremeFg:     'extremeFg（极致前台）',
    charging:      'charging（充电）',
    fastFreeze:    'fastFreeze（快速冻结）',
    minSystem:     'minSystem（最小系统）'
};

var PKG_RE = /^[a-zA-Z0-9._]+$/;

/* list.sh params 在「base 里找不到这个属性」时输出的占位符。
 * 和 lib.sh 的 ABSENT 是同一个记号（那边是 "-"，用于 quota / bgMode）。 */
var ABSENT_VAL = '-';

/* ============================================================
 * 一、桥接层
 * ============================================================ */

/* 探测可用的 shell 接口。
 * 先按已知名字找，再兜底扫一遍 window（有些分支改了注入对象的名字）。
 * 返回 {name, api} 或 null（null 表示进入 Mock 模式）。 */
var SHELL_NAMES = ['ksu', 'kernelsu', 'ksuwebui', 'jsInterface',
                   'sukisu', 'zako', 'apd', 'ap', '$', 'mmrl'];

function detectShell() {
    var i, k, api;

    for (i = 0; i < SHELL_NAMES.length; i++) {
        k = SHELL_NAMES[i];
        api = window[k];
        if (api && typeof api.exec === 'function') return { name: k, api: api };
    }

    // 兜底：扫 window 上带 exec 的对象。必须跳过本脚本自己的 OFreezer，
    // 它的 exec 就是 wrapExec，否则会自己调自己。
    try {
        var keys = Object.keys(window);
        for (i = 0; i < keys.length; i++) {
            k = keys[i];
            if (k === 'OFreezer' || k === 'window' || k === 'self' ||
                k === 'top' || k === 'parent' || k === 'frames') continue;
            api = window[k];
            if (api && (typeof api === 'object' || typeof api === 'function') &&
                typeof api.exec === 'function' && api.exec !== wrapExec) {
                return { name: k + '（扫描发现）', api: api };
            }
        }
    } catch (e) { /* 某些实现不允许枚举 window */ }

    return null;
}

var SHELL = detectShell();
var MOCK  = !SHELL;

/* 把各家五花八门的返回值归一成 {errno, stdout, stderr}。
 * 可能拿到的形态：
 *   · JSON 字符串 '{"errno":0,"stdout":"...","stderr":"..."}'
 *   · 纯字符串（当成 stdout）
 *   · 对象 {errno|err|exitCode|code, stdout|out, stderr}
 *   · 上面的 Promise */
function normResult(r) {
    if (r === null || r === undefined) return { errno: 0, stdout: '', stderr: '' };

    if (typeof r === 'string') {
        var t = r.replace(/^\s+/, '');
        if (t.charAt(0) === '{') {
            try { return normResult(JSON.parse(r)); } catch (e) { /* 不是 JSON，当纯文本 */ }
        }
        return { errno: 0, stdout: r, stderr: '' };
    }

    if (typeof r === 'object') {
        var errno = 0;
        if (typeof r.errno === 'number')         errno = r.errno;
        else if (typeof r.exitCode === 'number') errno = r.exitCode;
        else if (typeof r.code === 'number')     errno = r.code;
        else if (typeof r.err === 'number')      errno = r.err;

        var out = (r.stdout !== undefined) ? r.stdout : ((r.out !== undefined) ? r.out : '');
        var err = (typeof r.stderr === 'string') ? r.stderr
                : ((typeof r.err === 'string') ? r.err : '');

        return {
            errno:  errno || 0,
            stdout: (out === null || out === undefined) ? '' : String(out),
            stderr: err || ''
        };
    }

    return { errno: 0, stdout: String(r), stderr: '' };
}

/* ---------- 调用风格 ----------
 *
 * KernelSU 系的原生桥接签名是：
 *     @JavascriptInterface fun exec(cmd: String, callbackFunc: String)
 * 第二个参数要传「函数名的字符串」，原生侧拿到名字后再把结果注入回来调用它。
 * 如果传的是函数对象本身，原生那边只能拿到函数源码文本，构造不出回调，
 * 于是这个 Promise 永远不会兑现 —— 表现就是前端一直转圈到超时。
 * （之前踩的就是这个坑。）
 *
 * 不同分支/版本还有另外两种形态，所以这里做一次探测，探到哪种就一直用哪种：
 *   promise   exec(cmd)              → 返回结果对象 / JSON 字符串 / Promise
 *   callback  exec(cmd, name)        → 结果回调到 window[name](errno, stdout, stderr)
 *   callback3 exec(cmd, '{}', name)  → 同上，中间多一个 options JSON
 */
var EXEC_STYLE = null;

/* promise / 同步式 */
function execViaPromise(cmd, to) {
    return new Promise(function (resolve, reject) {
        var settled = false;
        var timer = setTimeout(function () {
            if (settled) return;
            settled = true;
            reject(new Error('命令超时（' + (to / 1000) + 's）：' + cmd));
        }, to);

        function done(r) {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            resolve(normResult(r));
        }

        var ret;
        try {
            ret = SHELL.api.exec(cmd);
        } catch (e) {
            if (!settled) { settled = true; clearTimeout(timer); reject(e); }
            return;
        }

        if (ret === undefined || ret === null) {
            // 这个 API 不是同步/Promise 式，让调用方换风格（不要当超时处理）
            if (!settled) {
                settled = true;
                clearTimeout(timer);
                reject(new Error('__STYLE_MISMATCH__'));
            }
            return;
        }

        if (typeof ret.then === 'function') {
            ret.then(done, function (e) {
                if (!settled) { settled = true; clearTimeout(timer); reject(e); }
            });
        } else {
            done(ret);
        }
    });
}

/* 回调式：第二参传函数名字符串 */
var _cbSeq = 0;
function execViaCallback(cmd, to, withOptions) {
    return new Promise(function (resolve, reject) {
        var name = '__ofz_cb_' + (++_cbSeq);
        var settled = false;

        var timer = setTimeout(function () {
            if (settled) return;
            settled = true;
            try { delete window[name]; } catch (e) {}
            reject(new Error('命令超时（' + (to / 1000) + 's）：' + cmd));
        }, to);

        window[name] = function (a, b, c) {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            try { delete window[name]; } catch (e) {}
            if (a !== null && typeof a === 'object') resolve(normResult(a));
            else resolve(normResult({ errno: Number(a) || 0, stdout: b, stderr: c }));
        };

        try {
            if (withOptions) SHELL.api.exec(cmd, '{}', name);
            else             SHELL.api.exec(cmd, name);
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

function execWithStyle(style, cmd, to) {
    if (style === 'promise')   return execViaPromise(cmd, to);
    if (style === 'callback')  return execViaCallback(cmd, to, false);
    if (style === 'callback3') return execViaCallback(cmd, to, true);
    return execViaPromise(cmd, to);
}

/* 只探一次并记住结果，避免每条真实命令都试错。
 *
 * 三种风格「并行」发出去，谁先回谁赢 —— 不能串行试：
 * 某个风格不匹配时不会报错，只会一直不回调，串行的话要白等一个超时才轮到下一家。
 * 探测命令用 echo，重复执行没有任何副作用。 */
var _bridgeReady = null;
function ensureBridge() {
    if (_bridgeReady) return _bridgeReady;
    if (MOCK) { _bridgeReady = Promise.resolve('mock'); return _bridgeReady; }

    var PROBE = 'echo __ofreezer_probe__';
    var PT = 4000;
    var styles = ['promise', 'callback', 'callback3'];

    // 注意：失败的那几个必须保持 rejected，不能 resolve 成 null。
    // Promise.any 取的是第一个「兑现」的，如果失败也兑现，最先失败的那个就会被选中。
    var attempts = styles.map(function (s) {
        return execWithStyle(s, PROBE, PT).then(function () { return s; });
    });

    // Promise.any 要 Chrome 85+，老 WebView 用 Promise.all 兜底，效果一样
    var winner;
    if (typeof Promise.any === 'function') {
        winner = Promise.any(attempts).catch(function () { return null; });
    } else {
        winner = Promise.all(attempts.map(function (p) {
            return p.then(function (s) { return s; }, function () { return null; });
        })).then(function (rs) {
            for (var i = 0; i < rs.length; i++) if (rs[i]) return rs[i];
            return null;
        });
    }

    _bridgeReady = winner.then(function (s) {
        EXEC_STYLE = s || 'unknown';
        return EXEC_STYLE;
    });
    return _bridgeReady;
}

/* 统一执行入口（Promise）。MOCK 时走假数据。 */
function wrapExec(cmd, timeoutMs) {
    var to = timeoutMs || EXEC_TIMEOUT;

    if (MOCK) {
        return new Promise(function (resolve) {
            var r = MockShell.exec(cmd);
            setTimeout(function () { resolve(normResult(r)); }, 60);  // 模拟一点延迟
        });
    }

    return ensureBridge().then(function (style) {
        if (style === 'unknown') {
            throw new Error('没有可用的 shell 接口（已尝试 promise / callback / callback3 三种调用方式都无响应）');
        }
        return execWithStyle(style, cmd, to);
    });
}

/* shell 单引号转义，防止包名等参数里的特殊字符逃逸 */
function q(s) {
    return "'" + String(s).replace(/'/g, "'\\''") + "'";
}

/* 拼出 `sh '<BINDIR>xxx.sh'` 形式的命令头 */
function script(name) {
    return 'sh ' + q(BINDIR + name);
}

/* 把脚本输出切成记录数组。
 *
 * 模块脚本一律把结果压成「一整行」，记录之间用分隔符连接 —— 因为部分 root
 * 管理器的 WebUI shell 桥接只把 stdout 的**最后一行**交给前端（实测
 * SukiSU Ultra v4.1.3：`id; echo A; echo B` 只回来 "B"）。多行输出到前端
 * 就只剩最后一条，状态 JSON 会被截成 "}"，list_apps 只剩最后一个 App。
 *
 * 但别的管理器（或将来修好的版本）可能是正常的、原样回传多行，所以两种都认：
 * 优先按 sep 切；切不出多条时退回按换行切。
 */
function splitRecords(s, sep) {
    if (!s) return [];
    s = String(s).replace(/\r/g, '');
    var parts = (sep && s.indexOf(sep) >= 0) ? s.split(sep) : s.split('\n');
    var out = [];
    for (var i = 0; i < parts.length; i++) {
        if (parts[i] !== '') out.push(parts[i]);   // 连接符会留下一个尾空记录
    }
    return out;
}

/* 解析 `key=value;key=value;...` 形式的一行输出（detect_manager.sh / info.sh status）。
 * 只按每个记录里的**第一个** '=' 切，值里再出现 '=' 也不会被切坏。
 * 值可以为空（mountSource 未挂载时就是空串）。
 *
 * 首尾空白必须清掉：脚本输出以 "\n" 结尾，按 ';' 切完最后一条是
 * "targetExists=1\n"，不清的话值就成了 "1\n"，和 "1" 比不相等，
 * 布尔字段恒为 false（实测会被 harness 测出来）。 */
function parseKV(s) {
    var o = {};
    var parts = splitRecords(s, ';');
    for (var i = 0; i < parts.length; i++) {
        var eq = parts[i].indexOf('=');
        if (eq <= 0) continue;
        var k = parts[i].slice(0, eq).replace(/^\s+|\s+$/g, '');
        var v = parts[i].slice(eq + 1).replace(/^\s+|\s+$/g, '');
        if (k) o[k] = v;
    }
    return o;
}

/* info.sh status 的 frozenList：`pkg:V2/pkg:V1/pkg:KILL`，用 "/" 连接。
 * 这是逐进程认出来的冻结明细（ps 的 WCHAN + /proc 里的 cgroup 状态 + SIGSTOP），
 * 只有冻着的进程才出现，所以列表长度可能和 frozenCount 不一样 —— 那个数是
 * cgroup.freeze 里「有冻结进程的 uid」个数，两套口径，别互相校验。
 *
 * 三个标记：V2 = cgroup v2 freezer，V1 = 旧式 freezer，
 * KILL = 被 SIGSTOP 停住（不在 cgroup freezer 里，cgroup.freeze 数不到）。
 *
 * 老模块的 info.sh 没有这个键 → 返回空数组；renderFrozen() 靠
 * `frozenList === undefined` 区分「脚本版本不支持」和「真的没冻」，
 * 不要把这两种都显示成 0。
 * 包名照旧过 PKG_RE：脚本输出异常时不要把脏东西画进界面。 */
function parseFrozenList(s) {
    var out = [];
    var raw = String(s || '');
    if (!raw) return out;
    var parts = raw.split('/');
    for (var i = 0; i < parts.length; i++) {
        var p = parts[i];
        var c = p.indexOf(':');
        if (c <= 0) continue;
        var pkg = p.slice(0, c);
        var type = p.slice(c + 1).toUpperCase();
        if (type !== 'V2' && type !== 'V1' && type !== 'KILL') continue;
        if (!PKG_RE.test(pkg) || pkg.indexOf('.') < 0) continue;
        out.push({ pkg: pkg, type: type });
    }
    return out;
}

/* ============================================================
 * 二、数据层 —— 只调这几个脚本
 * ============================================================ */

var API = {};

/* info.sh status → 状态对象 {state, mountSource, customCount, appTotal, *Exists}。
 *
 * info.sh status 现在输出 `key=value;...`（原因见该脚本头注释：桥接回传 stdout 时
 * 裸双引号和裸换行会把内容打爆，JSON 用不了）。这里同时兼容旧版 JSON 输出，
 * 老模块配新前端也不会坏。 */
API.status = function () {
    return wrapExec(script('info.sh') + ' status').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || 'info.sh status 退出码 ' + r.errno);
        var txt = String(r.stdout || '').replace(/^\s+/, '');

        if (txt.charAt(0) === '{') {                 // 旧版 JSON 输出
            var i = txt.indexOf('{');
            var j = txt.lastIndexOf('}');
            if (i >= 0 && j > i) return JSON.parse(txt.slice(i, j + 1));
        }

        var o = parseKV(txt);
        if (o.state === undefined) throw new Error('info.sh status 输出无法解析');
        // 数字和布尔归一 —— 脚本侧一律输出裸 1/0
        o.customCount = parseInt(o.customCount, 10) || 0;
        o.appTotal    = parseInt(o.appTotal, 10) || 0;
    o.frozenCount  = parseInt(o.frozenCount, 10) || 0;
    o.runningCount = parseInt(o.runningCount, 10) || 0;
        var flags = ['baseExists', 'officialExists', 'runtimeExists', 'targetExists'];
        for (var k = 0; k < flags.length; k++) {
            o[flags[k]] = (o[flags[k]] === '1' || o[flags[k]] === 'true');
        }
        o.mountSource = o.mountSource || '';
        o.frozenApps = parseFrozenList(o.frozenList);
        o.lastFrozenCount = parseInt(o.lastFrozenCount, 10) || 0;
        o.lastFrozenAgo   = parseInt(o.lastFrozenAgo, 10) || 0;
        o.lastFrozenApps  = parseFrozenList(o.lastFrozenList);
        o.sysFrozenCount  = parseInt(o.sysFrozenCount, 10) || 0;
        return o;
    });
};

/* list.sh apps → [{pkg,name,inherit,quota,bgMode,net,gps,isCustom,enabled}]
 * quota / bgMode 的 "-" 归一成字符串 '-'，其余转成数字。
 * name 来自 app_names.conf，没收录时是空串，界面回退显示包名。 */
API.listApps = function () {
    return wrapExec(script('list.sh') + ' apps').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || 'list.sh apps 退出码 ' + r.errno);
        var lines = splitRecords(r.stdout, ';');
        var out = [];
        for (var i = 0; i < lines.length; i++) {
            var ln = lines[i];
            if (!ln) continue;
            var f = ln.split('|');
            if (f.length < 7) continue;                  // 字段不齐直接跳过
            // 同上：包名要过校验。它会被拼进 rule.sh 的命令行，
            // 不能让奇怪的东西走到写路径上去。
            if (!PKG_RE.test(f[0]) || f[0].indexOf('.') < 0) continue;
            out.push({
                pkg:      f[0],
                inherit:  f[1],
                quota:    f[2],
                bgMode:   f[3],
                net:      f[4] === '1' ? 1 : 0,
                gps:      f[5] === '1' ? 1 : 0,
                isCustom: f[6] === '1' ? 1 : 0,
                enabled:  (f.length >= 8 && f[7] === '0') ? 0 : 1,
                name:     f.length >= 9 ? f[8] : '',
                // 第 10 列。老模块（前一版 list.sh apps 只输出 9 列）没有这一列，
                // 缺列时按 0 处理 —— 否则新前端配老模块会把所有行都标成「已移除」。
                hidden:   (f.length >= 10 && f[9] === '1') ? 1 : 0
            });
        }
        return out;
    });
};

/* list.sh installed → [{pkg,name,kind}]，桌面可见的 App（「添加」用） */
API.listInstalled = function () {
    return wrapExec(script('list.sh') + ' installed').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || 'list.sh installed 退出码 ' + r.errno);
        var lines = splitRecords(r.stdout, ';');
        var out = [];
        for (var i = 0; i < lines.length; i++) {
            // 脚本输出以换行结尾，那个 "\n" 会粘在最后一条记录后面（splitRecords
            // 只丢空串，丢不掉它）。不 trim 的话最后会多出一个包名是 "\n" 的空白行
            // —— 实测被 harness 抓出来过。listApps 那边是靠字段数不足挡掉的，
            // 这边两三个字段也挡不住，得自己判。
            var ln = lines[i].replace(/^\s+|\s+$/g, '');
            if (!ln) continue;
            var f = ln.split('|');
            // 和 lib.sh 的 valid_pkg 同口径：只认 [a-zA-Z0-9._] 且必须带点
            if (!PKG_RE.test(f[0]) || f[0].indexOf('.') < 0) continue;
            out.push({
                pkg:  f[0],
                name: f.length >= 2 ? f[1] : '',
                // 第 3 列是脚本按设备上的 `pm list packages -s` 判出来的。
                // 缺列（老脚本只有两列）时按 'u' 处理 —— 老脚本本来就没做这个
                // 划分，把全部应用都塞进「系统应用」反而更莫名其妙。
                kind: (f.length >= 3 && f[2] === 's') ? 's' : 'u'
            });
        }
        return out;
    });
};

/* 写/改一条规则 */
API.setRule = function (app, enabled) {
    var cmd = script('rule.sh') + ' ' + q('set') + ' ' +
        q(app.pkg) + ' ' + q(app.inherit) + ' ' + q(app.quota) + ' ' +
        q(app.bgMode) + ' ' + q(app.net) + ' ' + q(app.gps) + ' ' +
        q(enabled === 0 ? 0 : 1);
    return wrapExec(cmd).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'rule.sh set 失败');
        return r;
    });
};

API.delRule = function (pkg) {
    return wrapExec(script('rule.sh') + ' ' + q('del') + ' ' + q(pkg)).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'rule.sh del 失败');
        return r;
    });
};

API.clearRules = function () {
    return wrapExec(script('rule.sh') + ' clear').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'rule.sh clear 失败');
        return r;
    });
};

/* list.sh im → [{pkg,state,isCustom,name,inBase}]
 *
 *   state=1    : 在 <imPkg> 列表里 —— 系统按 IM 对待，后台进程优先保留，
 *                推送不容易断。代价是更耗电。
 *   state=0    : 被显式排除 —— base 里有这一行，也在生成 merged.xml 时摘掉。
 *   isCustom=1 : 这个状态来自 custom/im.conf（用户动过）；0 表示是优化版预置的。
 *   inBase=1   : 优化版 base 里本来就有这个包的 <imPkg>。
 *
 * 第 4 列是 appName，来自 custom/app_names.conf，没收录时是空串，
 * 界面回退显示包名。
 */
API.listIm = function () {
    return wrapExec(script('list.sh') + ' im').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || 'list.sh im 退出码 ' + r.errno);
        var lines = splitRecords(r.stdout, ';');
        var out = [];
        for (var i = 0; i < lines.length; i++) {
            var ln = lines[i].replace(/^\s+|\s+$/g, '');
            if (!ln) continue;
            var f = ln.split('|');
            if (f.length < 3) continue;
            // 包名会被拼进 rule.sh im 的命令行，必须过校验
            if (!PKG_RE.test(f[0]) || f[0].indexOf('.') < 0) continue;
            out.push({
                pkg:      f[0],
                state:    f[1] === '0' ? 0 : 1,
                isCustom: f[2] === '1' ? 1 : 0,
                name:     f.length >= 4 ? f[3] : '',
                // 老模块（前一版 list.sh im 只输出 4 列）没有这一列，
                // 缺列按 0 处理，界面上就不会误报「优化版预置」。
                inBase:   (f.length >= 5 && f[4] === '1') ? 1 : 0
            });
        }
        return out;
    });
};

/* 把某个包加进 / 移出 <imPkg>（写 custom/im.conf）。
 * 移出是「显式排除」：base 里原本有这一行也照样在生成时摘掉。 */
API.setIm = function (pkg, state) {
    return wrapExec(script('rule.sh') + ' ' + q('im') + ' ' + q(pkg) + ' ' + q(state ? 1 : 0))
        .then(function (r) {
            if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'rule.sh im 失败');
            return r;
        });
};

/* 删掉 custom/im.conf 里那条记录，回到「这个包本来是什么样」。
 * 与 setIm(pkg, 0) 的区别：base 预置过的会重新回到 IM 列表；
 * 只存在于 im.conf 的会从界面上消失。 */
API.delIm = function (pkg) {
    return wrapExec(script('rule.sh') + ' ' + q('imdel') + ' ' + q(pkg)).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'rule.sh imdel 失败');
        return r;
    });
};

/* 移除 / 恢复 base 里的一个预设块（写 custom/hidden.conf）。
 * hide=1 时生成 merged.xml 不再输出该 App 的 <SysBlackApp>，等于把它从生效
 * 配置里摘出去；两个只读 XML 一字不动，所以随时能恢复。 */
API.hideApp = function (pkg, hide) {
    return wrapExec(script('rule.sh') + ' ' + q('hide') + ' ' + q(pkg) + ' ' + q(hide ? 1 : 0))
        .then(function (r) {
            if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'rule.sh hide 失败');
            return r;
        });
};

/* list.sh params 的字段（顺序见脚本头部注释）：
 *   标签|属性|中文名|单位|下限|上限|分组|说明|当前值|默认值|是否被覆盖
 *
 * 当前值和默认值保持**字符串**，不 parseInt：base 里找不到该属性时脚本会
 * 输出 "-"，转成数字就变成 0 了 —— 那是一个看起来很正常、实际不存在的值，
 * 比直接显示 "-" 危险得多。
 *
 * over 是脚本算好的，不是前端按「cur != def」推的：用户完全可以把值设成
 * 和默认一样，那也是一条覆盖记录，语义上仍然是「已改」。 */
API.listParams = function () {
    return wrapExec(script('list.sh') + ' params').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'list.sh params 失败');
        var recs = splitRecords(r.stdout, ';'), out = [];
        for (var i = 0; i < recs.length; i++) {
            var f = recs[i].split('|');
            if (f.length < 11) continue;
            if (!f[0] || !f[1]) continue;
            out.push({
                tag: f[0], attr: f[1], name: f[2], unit: f[3],
                min: parseInt(f[4], 10) || 0,
                max: parseInt(f[5], 10) || 0,
                group: f[6], desc: f[7],
                cur: f[8], def: f[9],
                over: f[10] === '1' ? 1 : 0
            });
        }
        return out;
    });
};

/* set.sh param —— val 传 "-" 表示恢复默认。 */
API.setParam = function (tag, attr, val) {
    return wrapExec(script('set.sh') + ' ' + q('param') + ' ' + q(tag) + ' ' + q(attr) + ' ' + q(val))
        .then(function (r) {
            if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'set.sh param 失败');
            return r;
        });
};

/* set.sh mode —— 切预设档位，会在模块里重写 params.conf。
 *
 * 注意它**自己就会调 apply.sh**（apply 失败时由它回滚两个 conf 文件），
 * 所以调用方**不要再跟一条 API.apply()**。这一点和 setParam 不一样：
 * set.sh param 是纯写入，apply 由前端补。原因见 bin/set.sh mode 的文件头。 */
API.setMode = function (m) {
    return wrapExec(script('set.sh') + ' ' + q('mode') + ' ' + q(m)).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'set.sh mode 失败');
        return r.stdout || '';
    });
};

/* apply.sh —— 生成 runtime 并确保挂载（幂等）。挂载失败会非 0 退出。 */
API.apply = function () {
    return wrapExec(script('apply.sh')).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'apply.sh 失败');
        return r.stdout || '';
    });
};

API.switchMode = function (mode) {
    return wrapExec(script('set.sh') + ' ' + q('switch') + ' ' + q(mode)).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'set.sh switch 失败');
        return r.stdout || '';
    });
};

/* ---------- 配置备份（config.sh export / config.sh import）----------
 *
 * 两条通道，各有各的用处：
 *   · 导出走**文件路径**：JSON 落在 /sdcard/Download/，stdout 只回一行
 *     `path=..;bytes=..;b64=..`。原因是桥接只可靠回传 stdout 的最后一行
 *     （见 splitRecords 的注释），6KB 的 JSON 直接回传会被截掉。
 *   · 导入的 base64 那条只用于「别人把备份文本发给你」的场景，载荷大，
 *     发送前先挡一道（见 CFG_B64_MAX）。设备上有文件时优先走 --file。
 */
var CFG_B64_MAX = 128 * 1024;

/* UTF-8 安全的 base64。conf 里全是中文注释，裸 btoa() 会抛
 * InvalidCharacterError。用 unescape/encodeURIComponent 这组老写法而不是
 * TextEncoder：两者都废弃或半废弃，但前者在所有 WebView 上都有，
 * TextEncoder 在旧内核上未必 —— 这个模块要伺候的是各种刷机环境。 */
function b64enc(s) { return btoa(unescape(encodeURIComponent(s))); }
function b64dec(b) { return decodeURIComponent(escape(atob(b))); }

/* config.sh export --b64 → {path, bytes, toolarge, text}
 * 超过 96KB 时脚本回 toolarge=1、不带 b64，那就只剩路径可给。 */
API.exportConfig = function () {
    return wrapExec(script('config.sh') + ' export --b64').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || '导出失败（退出码 ' + r.errno + '）');
        var o = parseKV(r.stdout);
        if (!o.path) throw new Error('config.sh export 没有回报文件路径');
        o.bytes    = parseInt(o.bytes, 10) || 0;
        o.toolarge = (o.toolarge === '1');
        if (o.toolarge) {
            o.text = '';
        } else {
            if (!o.b64) throw new Error('config.sh export 没有回报 b64');
            try { o.text = b64dec(o.b64); } catch (e) { throw new Error('导出的 base64 解不开'); }
        }
        delete o.b64;                 // 6KB 的 base64 留在对象里没意义
        return o;
    });
};

/* config.sh import --newest → 最新那份备份的路径（只解析，不导入） */
API.newestConfig = function () {
    return wrapExec(script('config.sh') + ' import --newest').then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || '找不到可恢复的备份');
        var o = parseKV(r.stdout);
        if (!o.path) throw new Error('config.sh import --newest 没有回报文件路径');
        return o.path;
    });
};

API.importConfig = function (b64) {
    if (b64.length > CFG_B64_MAX) {
        return Promise.reject(new Error('备份太大（' + Math.round(b64.length / 1024) +
                                        'KB），请改从文件导入'));
    }
    return wrapExec(script('config.sh') + ' import ' + q(b64)).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || '导入失败（退出码 ' + r.errno + '）');
        return String(r.stdout || '').replace(/\s+$/, '');
    });
};

/* 从设备上的文件导入。**不走桥接**，JSON 一个字节都不经过前端 ——
 * 重装模块之后 WebUI 还没起来的时候，只剩这条路能救回来。 */
API.importConfigFile = function (path) {
    return wrapExec(script('config.sh') + ' import --file ' + q(path)).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || '导入失败（退出码 ' + r.errno + '）');
        return String(r.stdout || '').replace(/\s+$/, '');
    });
};

/* 管理器名字，给界面显示用 */
function managerLabel(m) {
    if (!m || !m.name || m.name === 'unknown') return '未知 / 无法识别';
    var s = { 'kernelsu':      'KernelSU',
              'kernelsu-next': 'KernelSU Next',
              'sukisu':        'SukiSU Ultra',
              'apatch':        'APatch',
              'magisk':        'Magisk' }[m.name] || m.name;
    if (m.ver) s += ' ' + m.ver;
    if (m.pkg) s += '（' + m.pkg + '）';
    return s;
}

/* 接口自检：把原始 errno / stdout / stderr 原样吐出来。
 * 真机上没法开控制台，出问题时靠这个把现场带回来。
 *
 * 每条探针都**单独**发一次 exec，不合并成一条复合命令。原因是「桥接只回传
 * stdout 最后一行」这个坑正是被复合命令掩盖掉的：命令末尾是
 * `echo "===EXIT:$?==="`，回来恰好就是这一行，看着一切正常，前面全丢了。 */
API.diagnose = function () {
    var head =
        '接口      : ' + (MOCK ? 'Mock（无 shell 接口）' : SHELL.name) + '\n' +
        '调用风格  : ' + (EXEC_STYLE || '未探测') + '\n' +
        '接口对象  : ' + (MOCK ? '-' : Object.prototype.toString.call(SHELL.api)) + '\n' +
        '管理器    : ' + managerLabel(S.manager) + '\n';

    if (MOCK) return Promise.resolve(head + '\n没有真实 shell 接口，跳过命令探针。');

    /* ③~⑥ 是「字符对照」探针，用来定位桥接到底怕什么字符。
     *
     *   ③ 双引号   —— 判别「裸双引号会不会把回传的内容打爆」
     *   ⑥ 空对象{} —— 判别「桥接会不会把长得像 JSON 的 stdout 直接当 JSON 解析」
     *                 它是**合法 JSON 且不含任何引号**：正常回来就说明不是这个原因，
     *                 空着回来就说明桥接在替我们 JSON.parse。
     *   ④ 单引号 / ⑤ 花括号（非 JSON）—— 各自的反向对照。
     *
     * 这四条决定模块脚本以后能不能输出引号，所以留在这里长期可用。 */
    var probes = [
        ['① 单行回显',          'echo __one__'],
        ['② 两行回显（换行）',  "printf '__L1__\\n__L2__\\n'"],
        ['③ 双引号',            'printf \'dq"A"dq\\n\''],
        ['④ 单引号',            "printf \"sq'B'sq\\n\""],
        ['⑤ 花括号(非JSON)',    'printf \'br{D}br\\n\''],
        ['⑥ 空对象 {}',         'printf \'{}\\n\''],
        ['⑦ 身份',              'id'],
        ['⑧ info.sh status',         script('info.sh') + ' status'],
        ['⑨ list.sh apps',      script('list.sh') + ' apps'],
        ['⑩ info.sh log 3',          script('info.sh') + ' log 3'],
        ['⑪ detect_manager.sh', script('detect_manager.sh')]
    ];

    var out = [head];
    var chain = Promise.resolve();

    probes.forEach(function (p) {
        chain = chain.then(function () {
            return wrapExec(p[1]).then(function (r) {
                var so = r.stdout || '';
                var n  = so ? splitRecords(so, '\n').length : 0;
                out.push('');
                out.push('【' + p[0] + '】');
                out.push('  命令   : ' + p[1]);
                out.push('  errno  : ' + r.errno);
                out.push('  stdout : ' + so.length + ' 字节 / ' + n + ' 行');
                out.push(so ? so.replace(/^/gm, '      ') : '      (空)');
                out.push('  stderr : ' + (r.stderr ? r.stderr.replace(/^/gm, '      ') : '(空)'));
            }, function (e) {
                out.push('');
                out.push('【' + p[0] + '】失败：' + cleanErr(e));
                out.push('  命令   : ' + p[1]);
            });
        });
    });

    return chain.then(function () {
        out.push('');
        out.push('判读方法：');
        out.push('  · ② 只看得到 __L2__ → 这个桥接只回传 stdout 的最后一行。');
        out.push('  · ③ 是空的 → 输出里不能出现双引号（序列化被打爆，整段丢）。');
        out.push('  · ⑥ 是空的 → 桥接会把像 JSON 的 stdout 当 JSON 解析掉。');
        out.push('  · ③⑤ 都正常回来 → 桥接对字符没意见，问题在别处。');
        out.push('模块脚本一律输出 key=value / 分隔符拼接的单行，不含引号、花括号、换行，');
        out.push('上面两种毛病都绕开了，所以 ⑧⑨⑩⑪ 应当都能看到完整内容。');
        return out.join('\n');
    });
};

/* info.sh log → 日志尾部若干行，直接返回行数组（脚本用 0x1e 连接成一行） */
API.readLog = function () {
    return wrapExec(script('info.sh') + ' log ' + q(LOG_TAIL_LINES)).then(function (r) {
        if (r.errno !== 0) throw new Error(r.stderr || '读取日志失败');
        return splitRecords(r.stdout, '\x1e');
    });
};

/* detect_manager.sh → {class,name,ver,bin,pkg}
 * 输出形如 "class=kernelsu;name=sukisu;ver=4.1.3;bin=/data/adb/ksud;pkg=com.sukisu.ultra" */
API.manager = function () {
    return wrapExec(script('detect_manager.sh')).then(function (r) {
        return parseKV(r.stdout);
    });
};

/* ============================================================
 * 三、通用 UI 工具
 * ============================================================ */

var $ = function (id) { return document.getElementById(id); };

var toastTimer = null;
function toast(msg, isError) {
    var el = $('toast');
    el.textContent = msg;
    el.className = 'toast show' + (isError ? ' toast-err' : '');
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { el.className = 'toast'; }, isError ? 4000 : 2000);
}

/* 通用确认/提示弹窗。
 * 不用原生 confirm()/alert()：KernelSU 的 WebView 未必实现 onJsConfirm/onJsAlert，
 * 一旦没实现，按钮就会静默失效。自己画一个最稳。 */
var dlgResolve = null;
function showDialog(opt) {
    return new Promise(function (resolve) {
        dlgResolve = resolve;
        $('dlgTitle').textContent = opt.title || '';
        // 没有正文就把整个元素收起来，否则会留一截空白
        $('dlgMsg').textContent = opt.msg || '';
        $('dlgMsg').style.display = opt.msg ? '' : 'none';
        $('dlgOk').textContent = opt.ok || '确定';
        $('dlgCancel').textContent = opt.cancel || '取消';
        $('dlgCancel').className = 'btn btn-ghost small' + (opt.hideCancel ? ' hidden' : '');
        $('dlg').className = 'modal show';
    });
}

function closeDialog(v) {
    $('dlg').className = 'modal';
    var r = dlgResolve;
    dlgResolve = null;
    if (r) r(v);
}

/* 操作日志：localStorage 缓存 15 条 */
function opLog(msg) {
    var list = readOpLog();
    list.unshift({ t: nowStr(), m: msg });
    if (list.length > OP_LOG_MAX) list = list.slice(0, OP_LOG_MAX);
    try { localStorage.setItem(OP_LOG_KEY, JSON.stringify(list)); } catch (e) { /* 无痕模式等 */ }
    renderOpLog(list);
}

function readOpLog() {
    try {
        var raw = localStorage.getItem(OP_LOG_KEY);
        var v = raw ? JSON.parse(raw) : [];
        return (v && v.length) ? v : [];
    } catch (e) { return []; }
}

function renderOpLog(list) {
    list = list || readOpLog();

    // 首页：只显示最近几条
    var home = $('homeLog');
    home.textContent = '';
    if (!list.length) {
        home.appendChild(emptyLine('暂无操作记录'));
    } else {
        for (var i = 0; i < list.length && i < HOME_LOG_MAX; i++) {
            home.appendChild(logLine(list[i]));
        }
    }

    // 日志页：全部 15 条
    var box = $('opLogList');
    if (!box) return;
    box.textContent = '';
    if (!list.length) {
        box.appendChild(emptyLine('暂无操作记录'));
    } else {
        for (var k = 0; k < list.length; k++) box.appendChild(logLine(list[k]));
    }
}

function logLine(item) {
    var d = document.createElement('div');
    d.className = 'log-entry';
    d.textContent = '[' + item.t + '] ' + item.m;
    return d;
}

function emptyLine(text) {
    var d = document.createElement('div');
    d.className = 'log-entry log-empty';
    d.textContent = text;
    return d;
}

function nowStr() {
    var d = new Date();
    function p(n) { return (n < 10 ? '0' : '') + n; }
    return p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
}

/* ============================================================
 * 四、全局状态
 * ============================================================ */

var S = {
    // 「自定义配置」页里当前停在哪一段（list / tune / im）。
    // 放在全局状态里，是为了从别的页切回来时还能回到原来那一段。
    sub: 'list',
    page: 'home',       // 当前底栏页（home/custom/log/about），后台刷新据此决定拉什么
    status: null,       // info.sh status 的结果
    apps: [],           // list.sh apps 的结果
    im: [],             // list.sh im 的结果
    params: [],         // list.sh params 的结果
    installed: [],      // list.sh installed 的结果，减去已在列表里的（「添加」用）
    installedAll: null, // list.sh installed 的原始结果（会话级缓存，切 tab / 重开弹窗不再读设备）
    addSeq: 0,          // 「添加」弹窗的请求令牌：旧响应后到时丢弃，不覆盖新结果
    imReady: false,     // S.im 是否成功读过一次（后台刷新据此做懒加载）
    paramsReady: false, // S.params 是否成功读过一次（同上）
    frozenOpen: false,  // 首页「已冻结应用」卡的明细是否展开
    // 各列表最近一次读取失败的原因（null = 正常）。让「读失败」和「真的空」
    // 在界面上是两种不同的话，而不是都显示 0 条。
    errs: { apps: null, im: null, params: null },
    manager: null,      // detect_manager.sh 的结果
    editing: null,      // 正在编辑的 App 对象
    editingIm: null,    // 正在操作的 IM 条目
    editingParam: null, // 正在编辑的参数对象
    tuneMode: DEFAULT_TUNE_MODE, // 预设档位：见 TUNE_MODES，真值由 refresh() 从 info.sh status 取回
    filter: 'all',      // all | custom | off | hidden
    keyword: '',
    imKeyword: '',
    addMode: 'rule',    // 共用的「添加」弹窗当前服务于哪个页面：rule | im
    addKind: 'u',       // 「添加」弹窗当前看的是哪一类：u 用户应用 | s 系统应用
    busy: false,        // 忙标志位，自动刷新会让路
    timer: null
};

/* ============================================================
 * 五、页面切换
 * ============================================================ */

/* 底栏只有四项。原先的「全局参数 / 白名单 / im 列表」并进了「自定义配置」，
 * 那三段由下面的 goSub() 在页内切换，不再由底栏直接切。
 * 顺序与 index.html 里 .tabbar 的排列一致，只是为了好对照 ——
 * 下面都是按名字匹配的，不依赖下标。 */
function go(page) {
    S.page = page;
    var pages = ['home', 'custom', 'log', 'about'];
    for (var i = 0; i < pages.length; i++) {
        $('page-' + pages[i]).className = 'page' + (pages[i] === page ? ' active' : '');
    }
    var tabs = document.querySelectorAll('.tab');
    for (var j = 0; j < tabs.length; j++) {
        tabs[j].className = 'tab' + (tabs[j].getAttribute('data-go') === page ? ' on' : '');
    }
    window.scrollTo(0, 0);
    if (page === 'log') loadFileLog();
    // 进「自定义配置」时回到上次停留的那一段，而不是每次都弹回白名单。
    // 注意 goSub 自己会管两条悬浮操作条的显隐，所以这里不能先关掉它们。
    if (page === 'custom') {
        goSub(S.sub || 'list');
    } else {
        $('customBar').className = 'actionbar';
        $('imBar').className = 'actionbar';
    }
}

/* 「自定义配置」页内的分段切换：白名单 / 全局参数 / IM 列表。
 * 三个容器里有两个的历史 id 不带前缀（page-tune / page-im），照旧沿用，
 * 免得 index.html、harness、样式表三处一起跟着改。 */
function goSub(sub) {
    if (sub !== 'list' && sub !== 'tune' && sub !== 'im') sub = 'list';
    S.sub = sub;
    var panes = ['list', 'tune', 'im'];
    var paneIds = { list: 'page-custom-list', tune: 'page-tune', im: 'page-im' };
    for (var i = 0; i < panes.length; i++) {
        var el = $(paneIds[panes[i]]);
        if (el) el.className = 'pane' + (panes[i] === sub ? ' active' : '');
    }
    var stabs = document.querySelectorAll('.stab');
    for (var j = 0; j < stabs.length; j++) {
        stabs[j].className = 'stab' + (stabs[j].getAttribute('data-sub') === sub ? ' on' : '');
    }
    // 白名单段有「批量启用/停用」，IM 段有「全部恢复」，参数段没有 ——
    // 每行都是点开即改、保存就写盘，用不着底部再来一条。
    $('customBar').className = 'actionbar' + (sub === 'list' ? ' show' : '');
    $('imBar').className     = 'actionbar' + (sub === 'im' ? ' show' : '');
    // 参数页每次进都重新拉一遍：档位可能在别处（比如导入配置）被改过，
    // 而这一页显示的是「当前档位 + 12 项参数」，陈旧数据会直接误导用户。
    // 后台定时刷新只在「当前正停在参数段」时才顺带拉参数，所以这里仍是
    // 进这一段的唯一拉取点，两边不会重复。
    if (sub === 'tune') loadTune();
    // IM 段：只在进入这一段时读（后台定时刷新同样只在 IM 段跟读）。
    // 拒绝在别处无条件重读，是因为真机上 list.sh im 也要跑一趟 shell。
    else if (sub === 'im') loadIm();
}

/* ============================================================
 * 六、首页
 * ============================================================ */

function renderStatus() {
    var st = S.status;
    var dot = $('dot'), label = $('label'), hint = $('hint');
    var bOpt = $('bOpt'), bOff = $('bOff');

    if (!st) {
        dot.className = 'dot unk';
        label.textContent = '状态未知';
        hint.textContent = '读取失败，请检查模块是否正确安装';
        bOpt.className = 'btn btn-opt';
        bOff.className = 'btn btn-off';
        return;
    }

    var mounted = st.mountSource || '';
    var isRuntime  = mounted === RUNTIME;
    var isOfficial = mounted === OFFICIAL;

    if (st.state === 'enabled') {
        dot.className = 'dot ' + (isRuntime ? 'on' : 'unk');
        label.textContent = '优化配置已启用';
        // 只改按钮里的文字 span，不能给按钮本身赋 textContent —— 那会把图标一起清掉
        bOpt.className = 'btn btn-opt lit';
        $('bOptTxt').textContent = '✓ 已启用';
        bOff.className = 'btn btn-off';
        $('bOffTxt').textContent = '恢复官方';
        // 一切正常时不再显示"挂载源：xxx"（用户嫌啰嗦），
        // 但异常必须留着 —— 没挂载/对不上是真问题，藏起来会让人以为一切正常。
        if (isRuntime) {
            hint.textContent = '';
        } else if (!mounted) {
            hint.textContent = '⚠ 目标文件当前没有挂载，点「启用优化」重新挂载';
        } else {
            hint.textContent = '⚠ 挂载源与状态不符：' + shortPath(mounted);
        }
    } else {
        dot.className = 'dot ' + (isOfficial ? 'off' : 'unk');
        label.textContent = '官方配置已恢复';
        bOff.className = 'btn btn-off lit';
        $('bOffTxt').textContent = '✓ 已恢复';
        bOpt.className = 'btn btn-opt';
        $('bOptTxt').textContent = '启用优化';
        if (isOfficial) {
            hint.textContent = '';
        } else if (!mounted) {
            hint.textContent = '⚠ 目标文件当前没有挂载';
        } else {
            hint.textContent = '⚠ 挂载源与状态不符：' + shortPath(mounted);
        }
    }

    bOpt.disabled = false;
    bOff.disabled = false;

    // 这两个是内存里的实时状态，不是配置条数：info.sh status 从
    // cgroup v2 的 cgroup.freeze 现算 —— 有冻结进程的应用记「已冻结」，
    // 其余还有进程活着的记「运行中」。亮屏期间系统会解冻一部分，
    // 所以这两个数会随使用情况跳动，属于正常现象。
    var fz = parseInt(st.frozenCount, 10);
    var rn = parseInt(st.runningCount, 10);
    if (isNaN(fz) || fz < 0) fz = 0;
    if (isNaN(rn) || rn < 0) rn = 0;
    var lfz = parseInt(st.lastFrozenCount, 10) || 0;
    if (isNaN(lfz) || lfz < 0) lfz = 0;
    // 亮屏时系统会解冻后台应用；当前冻结为 0 时改显示「上次熄屏冻结」的数量（明细里有说明）
    $('statCustom').textContent = String(fz > 0 ? fz : lfz);
    $('statTotal').textContent  = String(rn);
    // 卡片下面的冻结明细（老脚本没有 frozenList 时这里会显示兼容文案）
    renderFrozen();

    // 缺文件告警
    var warn = [];
    if (!st.baseExists)     warn.push('缺少 sys_elsa_config_list.xml');
    if (!st.officialExists) warn.push('缺少 official_elsa_config_list.xml');
    if (!st.targetExists)   warn.push('目标路径 ' + TARGET + ' 不存在');
    $('fileWarn').textContent = warn.length ? '⚠ ' + warn.join('；') : '';
    $('fileWarn').className = warn.length ? 'filewarn show' : 'filewarn';
}

function shortPath(p) {
    if (!p) return '（未挂载）';
    var i = p.lastIndexOf('/');
    return i >= 0 ? p.slice(i + 1) : p;
}

/* ---------- 首页「已冻结应用」卡的展开明细 ----------
 *
 * 数据源是 info.sh status 的 frozenList（见脚本里的注释）：ps 的 WCHAN +
 * /proc 里的 cgroup 状态 + SIGSTOP，逐进程判定，只有冻着的才列出来。
 * 比 cgroup.freeze 多两件事：能区分冻结类型，能抓到没进 cgroup freezer、
 * 只被 SIGSTOP 停住的进程（那类 cgroup.freeze 里是 0，但进程确实停了）。
 *
 * 名字从 app_names.conf（list.sh apps 带回来的 S.apps）取，没收录就只显示包名。
 * 面板默认收起；收起时也把行渲染好，展开瞬间不卡。 */
function frozenRow(item) {
    var row = document.createElement('div');
    row.className = 'frozen-row';
    var main = document.createElement('div');
    main.className = 'row-main frozen-main';
    var a = S.apps ? findApp(item.pkg) : null;
    if (a && a.name) {
        var nm = document.createElement('div');
        nm.className = 'frozen-name';
        nm.textContent = a.name;
        main.appendChild(nm);
    }
    var pkg = document.createElement('div');
    pkg.className = 'frozen-pkg';
    pkg.textContent = item.pkg;
    main.appendChild(pkg);
    row.appendChild(main);
    var badge = document.createElement('span');
    badge.className = 'badge ' + (item.type === 'V2' ? 'badge-v2'
        : item.type === 'V1' ? 'badge-v1' : 'badge-kill');
    badge.textContent = item.type;
    row.appendChild(badge);
    return row;
}

function renderFrozen() {
    var st = S.status;
    var list = (st && st.frozenApps) || [];
    var fromSnap = false;
    if (!list.length && st && st.lastFrozenApps && st.lastFrozenApps.length) {
        list = st.lastFrozenApps;
        fromSnap = true;
    }
    var box = $('frozenList');
    box.textContent = '';
    for (var i = 0; i < list.length; i++) box.appendChild(frozenRow(list[i]));
    var sysNote = (st && st.sysFrozenCount > 0) ? (' · 系统/预装冻结 ' + st.sysFrozenCount + ' 个（不展示）') : '';
    if (fromSnap) {
        var mins = Math.round((st.lastFrozenAgo || 0) / 60);
        $('frozenNote').textContent = '上次熄屏冻结 ' + list.length + ' 个' + (mins > 0 ? ' · ' + mins + ' 分钟前' : '') + '（亮屏时系统会解冻）' + sysNote;
    } else {
        $('frozenNote').textContent = (list.length ? ('ps 识别 ' + list.length + ' 个') : '') + sysNote;
    }

    var msg = '没有识别到已冻结的进程';
    if (!st) {
        msg = '状态读取失败，稍后会自动重试';
    } else if (st.frozenList === undefined) {
        msg = '当前模块脚本版本不输出 frozenList，看不到冻结明细';
    } else if (parseInt(st.frozenScan, 10) === 0) {
        msg = 'ps 里没扫到应用进程，这台机器的 ps 可能不支持 WCHAN 列';
    }
    var empty = $('frozenEmpty');
    empty.textContent = list.length ? '' : msg;
    empty.className = 'listempty' + (list.length ? '' : ' show');
}

/* 统计卡就是开关：点一下展开/收起，键盘 Enter/Space 也走这里。 */
function toggleFrozenPanel() {
    S.frozenOpen = !S.frozenOpen;
    $('frozenPanel').className = 'card frozen-panel' + (S.frozenOpen ? ' show' : '');
    var caret = $('frozenCaret');
    caret.textContent = S.frozenOpen ? '收起' : '展开';
    caret.className = 'frozen-caret' + (S.frozenOpen ? ' open' : '');
    $('frozenCard').setAttribute('aria-expanded', S.frozenOpen ? 'true' : 'false');
    if (S.frozenOpen) renderFrozen();
}

/* ============================================================
 * 七、自定义页
 * ============================================================ */

/* 稳定分区：自定义项浮到最上面，两组内部各自保持后端给的原有顺序。
 *
 * 不做「按修改时间排」—— 前端拿不到改动先后：rules.conf 的行序是首次添加的
 * 顺序（rule.sh set 对已有包名是原地顶替，改老规则不会挪位置），而 base 里
 * 本来就有的那些规则项夹在 base 顺序里，前端推不出它们的行号。所以只挪
 * 分界线，不动组内顺序：base 那 169 个在 XML 里是有意排过的，打乱反而更难找。
 *
 * isCustom 会在保存/删除规则时变化（applyToState 把 base 行改成自定义），
 * 所以放在 renderList 入口统一重算，不在各赋值点分别调 —— 漏一处就会出现
 * 「徽标写着自定义、行却埋在下面」的错位。重跑一遍的开销可以忽略。
 *
 * 原地写回 S.apps 而不是新数组：测试里有按 S.apps 下标去点 DOM 行的用例
 * （harness.js 的 sysuiRowIdx），两者下标必须始终一一对应。 */
function sortApps() {
    if (!S.apps) return;

    var custom = [], base = [];
    for (var i = 0; i < S.apps.length; i++) {
        (S.apps[i].isCustom ? custom : base).push(S.apps[i]);
    }

    var n = 0;
    for (var j = 0; j < custom.length; j++) S.apps[n++] = custom[j];
    for (var k = 0; k < base.length; k++)   S.apps[n++] = base[k];
}

function renderList() {
    var box = $('appList');
    box.textContent = '';

    sortApps();

    // 读取失败和「真的没有」必须分得清：前者给一行可以点的重试入口，
    // 而不是让用户对着「0 / 0 个 App」猜脚本是不是挂了。
    if (S.errs.apps) {
        $('listCount').textContent = '—';
        var em = $('listEmpty');
        em.textContent = '读取失败，点此重试';
        em.className = 'listempty show';
        return;
    }

    var kw = S.keyword.toLowerCase();
    var shown = 0;

    for (var i = 0; i < S.apps.length; i++) {
        var a = S.apps[i];
        if (kw && a.pkg.toLowerCase().indexOf(kw) < 0) continue;
        if (S.filter === 'custom' && !a.isCustom) continue;
        if (S.filter === 'hidden' && !a.hidden) continue;
        // 已移除的行归「已移除」那一档，不混进「已停用」。
        // （hidden.conf 是可以手改的，理论上会出现「自定义 + 已移除」同时成立，
        //   那种行两个筛选都能命中，这是有意的。）
        if (S.filter === 'off' && !(a.isCustom && !a.enabled && !a.hidden)) continue;
        box.appendChild(appRow(a));
        shown++;
    }

    $('listCount').textContent = shown + ' / ' + S.apps.length + ' 个 App';
    var empty = $('listEmpty');
    empty.textContent = '没有匹配的 App';
    empty.className = shown ? 'listempty' : 'listempty show';
}

/* 这一行当前是否「不生效」：停用（规则还在，只是不参与合并）或已移除
 * （整个块都不进 merged.xml）。两者都划掉显示，和真正生效的行区分开。
 * 不要用「非自定义即默认」来推 —— 已移除的 base 行 isCustom 仍是 0。 */
function rowOff(a) {
    return a.hidden ? true : (a.isCustom && !a.enabled);
}

function appRow(a) {
    var row = document.createElement('div');
    row.className = 'row' + (a.isCustom ? ' row-custom' : '') + (rowOff(a) ? ' row-off' : '');

    var main = document.createElement('div');
    main.className = 'row-main';

    // 有映射名就先显示名字（醒目），包名缩小放下面。
    // 这些都必须留在 row-main 内部：row 的 children[1] 得一直是徽标。
    if (a.name) {
        var nm = document.createElement('div');
        nm.className = 'row-name';
        nm.textContent = a.name;
        main.appendChild(nm);
    }

    var pkg = document.createElement('div');
    pkg.className = a.name ? 'row-pkg row-pkg-sub' : 'row-pkg';
    pkg.textContent = a.pkg;
    main.appendChild(pkg);

    var meta = document.createElement('div');
    meta.className = 'row-meta';
    meta.textContent = a.inherit + ' · quota ' + a.quota + ' · bgMode ' + a.bgMode +
                       ' · net ' + a.net + ' · gps ' + a.gps;
    main.appendChild(meta);

    row.appendChild(main);

    var badge = document.createElement('span');
    if (a.hidden) {
        // 已移除优先于其他状态：这个块根本不会进 merged.xml，
        // 说它是「默认」或「自定义」都不对。
        badge.className = 'badge badge-hidden';
        badge.textContent = '已移除';
    } else if (!a.isCustom) {
        badge.className = 'badge badge-base';
        badge.textContent = '默认';
    } else if (a.enabled) {
        badge.className = 'badge badge-custom';
        badge.textContent = '自定义';
    } else {
        badge.className = 'badge badge-off';
        badge.textContent = '已停用';
    }
    row.appendChild(badge);

    row.addEventListener('click', function () { openEditor(a.pkg); });
    return row;
}

function findApp(pkg) {
    for (var i = 0; i < S.apps.length; i++) if (S.apps[i].pkg === pkg) return S.apps[i];
    return null;
}

/* ---------- IM 列表页 ----------
 *
 * 数据源是 list.sh im，写操作只碰 custom/im.conf。
 *
 * 这一页只增删 <imPkg> 这一个元素。不碰 <manageAlarm type="keyIm">、
 * <pkgConfig category="1">、<trimMemWhiteConfig>、<item type="IM" keyProc=...>：
 * 后者要每个 App 各自的推送进程名（微信 :push、QQ :MSF），机器猜不出来，
 * 写错反而破坏原有映射，留给需要的人手改。
 *
 * 语义方向：进了这个列表 = 更难被冻死（拿功耗换后台存活），不是「被限制」。 */

function renderImList() {
    var box = $('imList');
    box.textContent = '';

    if (S.errs.im) {
        $('imCount').textContent = '—';
        var em = $('imEmpty');
        em.textContent = '读取失败，点此重试';
        em.className = 'listempty show';
        return;
    }

    var kw = S.imKeyword.toLowerCase();
    var shown = 0;

    for (var i = 0; i < S.im.length; i++) {
        var it = S.im[i];
        if (kw && it.pkg.toLowerCase().indexOf(kw) < 0 &&
                  (!it.name || it.name.toLowerCase().indexOf(kw) < 0)) continue;
        box.appendChild(imRow(it));
        shown++;
    }

    $('imCount').textContent = shown + ' / ' + S.im.length + ' 个条目';
    var empty = $('imEmpty');
    empty.textContent = '没有匹配的条目';
    empty.className = shown ? 'listempty' : 'listempty show';
}

function imRow(it) {
    var row = document.createElement('div');
    // 已移出的条目划掉显示 —— 和自定义页「已移除」一个观感：
    // 配置里还留着这条记录，但它当前不生效。
    row.className = 'row' + (it.state === 1 ? '' : ' row-off');

    var main = document.createElement('div');
    main.className = 'row-main';

    if (it.name) {
        var nm = document.createElement('div');
        nm.className = 'row-name';
        nm.textContent = it.name;
        main.appendChild(nm);
    }

    var pkg = document.createElement('div');
    pkg.className = it.name ? 'row-pkg row-pkg-sub' : 'row-pkg';
    pkg.textContent = it.pkg;
    main.appendChild(pkg);

    row.appendChild(main);   // children[1] 留给徽标，和自定义页同一约定

    var badge = document.createElement('span');
    if (it.state !== 1) {
        badge.className = 'badge badge-off';
        badge.textContent = '已移出';
    } else if (it.isCustom && !it.inBase) {
        badge.className = 'badge badge-custom';
        badge.textContent = '你加的';
    } else if (it.isCustom) {
        badge.className = 'badge badge-custom';
        badge.textContent = '改过';
    } else {
        badge.className = 'badge badge-base';
        badge.textContent = '预置';
    }
    row.appendChild(badge);

    row.addEventListener('click', function () { openIm(it.pkg); });
    return row;
}

function findIm(pkg) {
    for (var i = 0; i < S.im.length; i++) if (S.im[i].pkg === pkg) return S.im[i];
    return null;
}

/* IM 条目弹窗。甲方案下 IM 只动 <imPkg> 一行，没有任何可调参数，
 * 所以这里没有表单，只有两个动作按钮。 */
function openIm(pkg) {
    var it = findIm(pkg);
    if (!it) return;
    S.editingIm = it;

    $('imPkgName').textContent = it.name ? it.name + '（' + it.pkg + '）' : it.pkg;

    var src = $('imSrc');
    if (it.state !== 1) {
        src.textContent = '已被移出 IM 列表';
        src.className = 'badge badge-off';
    } else if (it.isCustom && !it.inBase) {
        src.textContent = '你加进 IM 列表的';
        src.className = 'badge badge-custom';
    } else if (it.isCustom) {
        src.textContent = '优化版预置，你改过';
        src.className = 'badge badge-custom';
    } else {
        src.textContent = '优化版预置的 IM';
        src.className = 'badge badge-base';
    }

    $('imDesc').textContent = it.state === 1
        ? '在列表里 = 系统把它当 IM 对待，后台进程优先保留，推送不容易断。\n' +
          '代价是更耗电。移出后恢复普通冻结。'
        : '不在列表里 = 按普通 App 冻结。\n' +
          '加回来会让它更不容易被冻死，推送更稳，但更耗电。';

    // 「删除记录」只在用户自己动过这一条时才出现：撤销这次自定义。
    // 该包是 base 预置的会回到预置状态（仍在列表里），
    // 只存在于 im.conf 的则从页面上消失。
    $('imForget').className = 'btn btn-ghost small' + (it.isCustom ? '' : ' hidden');
    $('imToggle').textContent = it.state === 1 ? '移出 IM 列表' : '加入 IM 列表';
    $('imToggle').className   = 'btn small ' + (it.state === 1 ? 'btn-danger' : 'btn-opt');

    $('imModal').className = 'modal show';
}

function closeIm() {
    $('imModal').className = 'modal';
    S.editingIm = null;
}

/* ---------- 添加自定义 App ----------
 *
 * 列表里原有的 App 来自 base（170 个），想给一个 base 里没有的 App 单独设策略，
 * 就得先把它加进来。数据源是 list.sh installed（桌面可见的 App）。
 *
 * 新规则的默认值取 base 里最普遍的那一档（lcdon / 120000 / 257），
 * 也就是「沿用优化版对待大多数 App 的方式」，用户在编辑弹窗里再按需改。 */

var NEW_APP = { inherit: 'lcdon', quota: '120000', bgMode: '257', net: 0, gps: 0 };

function openAdd(mode) {
    if (S.busy) return;

    // 这个弹窗两个页面共用，靠 mode 区分（缺省是自定义页那套）
    S.addMode = (mode === 'im') ? 'im' : 'rule';

    $('addTitle').textContent = S.addMode === 'im' ? '加入 IM 列表' : '添加 App';
    $('addSub').textContent = S.addMode === 'im'
        ? '仅列出设备上桌面可见、且还不在 IM 列表里的应用'
        : '仅列出设备上桌面可见、且还没在列表里的应用';

    // 「已经在列表里」的判定随模式变：
    //   规则模式 → S.apps（base 自带 + 已加过规则），避免重复添加
    //   IM 模式  → S.im 里 state=1 的那些，已经在 IM 列表里的没什么好加的
    // （state=0 的没算进去：那种行本来就在 IM 页上，用户在那儿点一下就能加回来。）
    var have = {};
    var k;
    if (S.addMode === 'im') {
        for (k = 0; k < S.im.length; k++) if (S.im[k].state === 1) have[S.im[k].pkg] = 1;
    } else {
        for (k = 0; k < S.apps.length; k++) have[S.apps[k].pkg] = 1;
    }

    // 每次打开都回到「用户应用」——绝大多数人要配的是自己装的 App，
    // 上次停在系统应用那一栏的话，下次打开会以为列表空了。
    S.addKind = 'u';
    syncAddTabs();

    $('addSearch').value = '';
    $('addList').textContent = '';
    $('addEmpty').textContent = '读取中…';
    $('addEmpty').className = 'listempty show';
    $('addModal').className = 'modal show';

    // 请求令牌：快速开关弹窗时会有两次 list.sh installed 同时在飞，
    // 只认最后一次打开的结果，旧响应后到直接丢弃（否则会用旧的 have 渲染，
    // 把刚加过的东西又列出来一遍）。
    S.addSeq++;
    var seq = S.addSeq;

    function fill(list) {
        if (seq !== S.addSeq) return;
        var rest = [];
        for (var j = 0; j < list.length; j++) {
            if (!have[list[j].pkg]) rest.push(list[j]);
        }
        S.installed = rest;
        renderAddList();
    }

    // 会话级缓存：设备上装了什么是低频变化的数据，而 `pm list packages`
    // 在真机上是秒级操作。切系统/用户 tab 本来就不重读；这里连「关掉再打开」
    // 也不再重读，只有 boot 后第一次打开弹窗才真的跑一趟 shell。
    if (S.installedAll) {
        fill(S.installedAll);
        return;
    }

    API.listInstalled().then(function (list) {
        if (seq !== S.addSeq) return;
        S.installedAll = list;
        fill(list);
    }, function (e) {
        if (seq !== S.addSeq) return;
        S.installed = [];
        $('addEmpty').textContent = '读取已安装应用失败：' + cleanErr(e);
        $('addEmpty').className = 'listempty show';
    });
}

/* 「添加」弹窗的 系统/用户 切换：把 chip 的高亮态对齐 S.addKind。
   和自定义页那排 filter chip 一样，靠 class 切换，没有额外的状态。 */
function syncAddTabs() {
    var cs = $('addTabs').children;
    for (var i = 0; i < cs.length; i++) {
        cs[i].className = 'chip' + (cs[i].getAttribute('data-kind') === S.addKind ? ' on' : '');
    }
}

function renderAddList() {
    var box = $('addList');
    box.textContent = '';

    var kw = $('addSearch').value.replace(/^\s+|\s+$/g, '').toLowerCase();
    var total = 0, shown = 0;

    for (var i = 0; i < S.installed.length; i++) {
        var it = S.installed[i];
        if (it.kind !== S.addKind) continue;
        total++;                       // 这一类的总数（过滤前），用来区分两种「空」
        if (kw && it.pkg.toLowerCase().indexOf(kw) < 0 &&
                  (!it.name || it.name.toLowerCase().indexOf(kw) < 0)) continue;
        box.appendChild(addRow(it));
        shown++;
    }

    // 空状态有两种，说法不一样：这一类还有东西、只是搜不到；或者这一整类
    // 都没得加。前者说「没有匹配」，后者才说「都已经在列表里」。
    if (shown) {
        $('addEmpty').className = 'listempty';
        return;
    }
    if (total) {
        $('addEmpty').textContent = '没有匹配的应用';
    } else if (S.addMode === 'im') {
        $('addEmpty').textContent = '没有可添加的应用（这一类的 App 都已经在 IM 列表里）';
    } else {
        $('addEmpty').textContent = '没有可添加的应用（这一类的 App 都已经在列表里）';
    }
    $('addEmpty').className = 'listempty show';
}

function addRow(it) {
    var row = document.createElement('div');
    row.className = 'row';

    var main = document.createElement('div');
    main.className = 'row-main';

    if (it.name) {
        var nm = document.createElement('div');
        nm.className = 'row-name';
        nm.textContent = it.name;
        main.appendChild(nm);
    }

    var pkg = document.createElement('div');
    pkg.className = it.name ? 'row-pkg row-pkg-sub' : 'row-pkg';
    pkg.textContent = it.pkg;
    main.appendChild(pkg);

    row.appendChild(main);

    row.addEventListener('click', function () {
        closeAdd();
        if (S.addMode === 'im') {
            // IM 模式没有中间步骤：点一下就是「加进 IM 列表」，直接走 imApply。
            // 这个包不在 S.im 里，imApply 会先补一行再乐观置成 state=1。
            imApply('on', it.pkg, it.name || '', '加入中...',
                    '已加入 IM 列表', '加入 IM 列表 ' + it.pkg);
            return;
        }
        openEditorFor({
            pkg: it.pkg,
            name: it.name || '',
            inherit: NEW_APP.inherit,
            quota: NEW_APP.quota,
            bgMode: NEW_APP.bgMode,
            net: NEW_APP.net,
            gps: NEW_APP.gps,
            isCustom: 1,       // 给个自定义的初始态，用户一保存就落成规则
            enabled: 1
        });
    });
    return row;
}

function closeAdd() {
    $('addModal').className = 'modal';
}

/* ============================================================
 * 八、编辑弹窗
 * ============================================================ */

function openEditor(pkg) {
    var a = findApp(pkg);
    if (!a) return;
    openEditorFor(a);
}

/* a 可以是 S.apps 里的对象，也可以是「添加」流程现造的临时对象 */
function openEditorFor(a) {
    S.editing = a;

    // 「添加」流程送进来的临时对象还不在列表里，也就没有规则可删。
    // 少了这个判断，新 App 的弹窗会挂着一个「删除规则」，点了是删空气。
    var isNew = !findApp(a.pkg);

    $('mPkg').textContent = a.pkg;
    if (isNew) {
        $('mSrc').textContent = '当前：未配置，保存后才生效';
        $('mSrc').className = 'badge badge-base';
    } else {
        $('mSrc').textContent = a.isCustom ? '当前：自定义覆盖' : '当前：优化版 base 默认策略';
        $('mSrc').className = 'badge ' + (a.isCustom ? 'badge-custom' : 'badge-base');
    }

    // inherit 下拉（9 个值全保留）
    var sel = $('mInherit');
    sel.textContent = '';
    for (var i = 0; i < INHERITS.length; i++) {
        var opt = document.createElement('option');
        opt.value = INHERITS[i];
        opt.textContent = INHERIT_LABEL[INHERITS[i]] || INHERITS[i];
        sel.appendChild(opt);
    }
    sel.value = INHERITS.indexOf(a.inherit) >= 0 ? a.inherit : 'lcdon';

    setNumField('mQuota', a.quota);
    setNumField('mBgMode', a.bgMode);

    $('mNet').checked = !!a.net;
    $('mGps').checked = !!a.gps;
    $('mEnabled').checked = a.enabled !== 0;

    // 只有已存在的自定义条目才能删
    $('mDelete').className = (a.isCustom && !isNew) ? 'btn btn-danger' : 'btn btn-danger hidden';

    // 「移除/恢复预设项」只对 base 行开放（!isCustom）。
    // 不给自定义行用的原因：base 块一旦进了 hidden.conf，生成时 flush_block
    // 会先判屏蔽、整块跳过，rules 里那条同名规则就被无声忽略了 —— 用户会
    // 以为规则坏了。想屏蔽就先把规则删掉（行回到 base 默认），再移除预设项。
    // 新加的 App（isNew）base 里没有，自然也无从移除。
    var canHide = !isNew && !a.isCustom;
    $('mHide').className = 'btn btn-ghost small' + (canHide ? '' : ' hidden');
    $('mHideTxt').textContent = a.hidden ? '恢复预设项' : '移除预设项';

    $('modal').className = 'modal show';
}

function setNumField(id, val) {
    var absent = (val === '-' || val === '' || val === null || val === undefined);
    $(id).value = absent ? '' : String(val);
    $(id + 'Absent').checked = absent;
    $(id).disabled = absent;
}

function getNumField(id) {
    if ($(id + 'Absent').checked) return '-';
    var v = $(id).value.replace(/\s/g, '');
    if (v === '') return null;              // 空且未勾选 = 非法
    if (!/^[0-9]+$/.test(v)) return null;
    return v;
}

function closeEditor() {
    $('modal').className = 'modal';
    S.editing = null;
}

function cloneApp(a) {
    return {
        pkg: a.pkg, name: a.name || '',
        inherit: a.inherit, quota: a.quota, bgMode: a.bgMode,
        net: a.net, gps: a.gps, isCustom: a.isCustom, enabled: a.enabled,
        hidden: a.hidden ? 1 : 0
    };
}

/* ============================================================
 * 九、动作
 * ============================================================ */

/* 保存：rule.sh set → apply.sh → 刷新。
 * 先乐观更新本行 UI，失败时红 toast + 回滚该行。 */
function saveEditor() {
    var a = S.editing;
    if (!a || S.busy) return;

    var inherit = $('mInherit').value;
    var quota   = getNumField('mQuota');
    var bgMode  = getNumField('mBgMode');

    if (INHERITS.indexOf(inherit) < 0) { toast('inherit 取值非法', true); return; }
    if (quota === null)  { toast('quota 必须是非负整数，或勾选「不输出该属性」', true); return; }
    if (bgMode === null) { toast('bgMode 必须是非负整数，或勾选「不输出该属性」', true); return; }

    var next = {
        pkg: a.pkg,
        name: a.name || '',
        inherit: inherit,
        quota: quota,
        bgMode: bgMode,
        net: $('mNet').checked ? 1 : 0,
        gps: $('mGps').checked ? 1 : 0,
        isCustom: 1,
        enabled: $('mEnabled').checked ? 1 : 0,
        hidden: a.hidden ? 1 : 0     // 保存规则不改「已移除」状态，原样带过去
    };

    var prev = cloneApp(a);

    setBusy(true, '保存中...');

    // 乐观更新：先把这一行改成新值，界面立刻有反馈
    applyToState(next);

    API.setRule(next, next.enabled)
        .then(function () { return API.apply(); })
        .then(function () {
            closeEditor();
            renderList();
            renderStatus();
            toast('已保存并应用');
            opLog('保存规则 ' + next.pkg + ' → ' + next.inherit +
                  ' quota=' + next.quota + ' bgMode=' + next.bgMode);
            return refresh();
        })
        .catch(function (e) {
            // 回滚 UI（含挂载失败的情况）
            applyToState(prev);
            renderList();
            renderStatus();
            toast('保存失败：' + cleanErr(e), true);
            opLog('保存失败 ' + next.pkg + '：' + cleanErr(e));
            if (S.editing) {
                // 弹窗还开着的话，把表单恢复到失败前的值
                setNumField('mQuota', prev.quota);
                setNumField('mBgMode', prev.bgMode);
            }
        })
        .then(function () { setBusy(false); });
}

/* 删除规则 */
function deleteRule() {
    var a = S.editing;
    if (!a || S.busy) return;

    var prev = cloneApp(a);
    // name 要带上：这个对象可能被 applyToState 当成新行 push 进去。
    // 对 base 里本就有的 App，删规则后它仍在 base，refresh() 会把行读回来；
    // 对用户「添加」进来的 App，base 里没有它，refresh() 后该行自然消失 ——
    // 乐观态只在这两者之间闪一下，不走特殊分支。
    var removed = {
        pkg: a.pkg, name: a.name || '',
        inherit: a.inherit, quota: a.quota, bgMode: a.bgMode,
        net: a.net, gps: a.gps, isCustom: 0, enabled: 1,
        hidden: a.hidden ? 1 : 0     // 删规则不动「已移除」状态
    };

    setBusy(true, '删除中...');
    applyToState(removed);   // 乐观：先按"回到 base 默认"显示

    API.delRule(a.pkg)
        .then(function () { return API.apply(); })
        .then(function () {
            closeEditor();
            renderList();
            renderStatus();
            toast('已删除规则，恢复优化版默认');
            opLog('删除规则 ' + a.pkg);
            return refresh();
        })
        .catch(function (e) {
            applyToState(prev);
            renderList();
            renderStatus();
            toast('删除失败：' + cleanErr(e), true);
            opLog('删除失败 ' + a.pkg + '：' + cleanErr(e));
        })
        .then(function () { setBusy(false); });
}

/* 移除 / 恢复 base 预设项（写 custom/hidden.conf）。
 *
 * 和「删除规则」是两码事：删除规则只动 rules.conf，base 块照样输出；
 * 移除预设项才是让整个块从 merged.xml 里消失。
 * 按钮只对 base 行可见（见 openEditorFor），所以这里不再校验 isCustom。 */
function toggleHide() {
    var a = S.editing;
    if (!a || S.busy) return;

    var hide = !a.hidden;
    var prev = cloneApp(a);

    var optimistic = cloneApp(a);
    optimistic.hidden = hide ? 1 : 0;

    setBusy(true, hide ? '移除中...' : '恢复中...');
    applyToState(optimistic);
    renderList();

    API.hideApp(a.pkg, hide ? 1 : 0)
        .then(function () { return API.apply(); })
        .then(function () {
            closeEditor();
            renderList();
            renderStatus();
            toast(hide ? '已移除预设项' : '已恢复预设项');
            opLog((hide ? '移除预设项 ' : '恢复预设项 ') + a.pkg);
            return refresh();
        })
        .catch(function (e) {
            applyToState(prev);
            renderList();
            renderStatus();
            toast((hide ? '移除失败：' : '恢复失败：') + cleanErr(e), true);
            opLog((hide ? '移除预设项失败 ' : '恢复预设项失败 ') + a.pkg + '：' + cleanErr(e));
        })
        .then(function () { setBusy(false); });
}

/* ---------- IM 列表的写操作 ---------- */

function cloneIm(x) {
    return { pkg: x.pkg, state: x.state, isCustom: x.isCustom,
             name: x.name || '', inBase: x.inBase ? 1 : 0 };
}

/* IM 写操作的公共壳：乐观更新 S.im → 调脚本 → apply.sh → 刷新，失败回滚。
 *
 *   kind='on'  加入 IM 列表（rule.sh im set <pkg> 1）
 *   kind='off' 移出 IM 列表（rule.sh im set <pkg> 0）
 *   kind='del' 删除自定义记录（rule.sh im del <pkg>），回到「这个包本来是什么样」
 *
 * 乐观态按 kind 和 inBase 推：
 *   on  → state=1, isCustom=1
 *   off → state=0, isCustom=1
 *   del → inBase 的话回到预置态（state=1, isCustom=0）；否则整行从 S.im 里去掉
 *
 * pkg 不在 S.im 里且 kind='on' 时先补一行 —— 「添加」弹窗送进来的包就是这种。 */
function imApply(kind, pkg, name, busyText, okMsg, logMsg) {
    var it = findIm(pkg);
    if (!it && kind === 'on') {
        it = { pkg: pkg, state: 0, isCustom: 0, name: name || '', inBase: 0 };
        S.im.push(it);
    }
    if (!it) return;

    var inBase = it.inBase ? 1 : 0;
    // 深拷一份快照：下面会就地改 it，浅拷的数组里还是同一个对象，回滚等于没回
    var before = S.im.map(cloneIm);

    setBusy(true, busyText);

    if (kind === 'del') {
        if (inBase) { it.state = 1; it.isCustom = 0; }
        else {
            for (var i = 0; i < S.im.length; i++) {
                if (S.im[i].pkg === pkg) { S.im.splice(i, 1); break; }
            }
        }
    } else {
        it.state = (kind === 'on') ? 1 : 0;
        it.isCustom = 1;
    }
    renderImList();

    var cmd = (kind === 'on')  ? API.setIm(pkg, 1)
            : (kind === 'off') ? API.setIm(pkg, 0)
            :                    API.delIm(pkg);

    cmd.then(function () { return API.apply(); })
        .then(function () {
            closeIm();
            renderImList();
            renderStatus();
            toast(okMsg);
            opLog(logMsg);
            return refresh();
        })
        .catch(function (e) {
            S.im = before;
            renderImList();
            renderStatus();
            toast('操作失败：' + cleanErr(e), true);
            opLog('IM 操作失败 ' + pkg + '：' + cleanErr(e));
            // 弹窗还开着的话把里面的状态也刷回真实值
            if (S.editingIm) openIm(pkg);
        })
        .then(function () { setBusy(false); });
}

function imToggle() {
    var it = S.editingIm;
    if (!it || S.busy) return;
    if (it.state === 1) {
        imApply('off', it.pkg, '', '移出中...', '已移出 IM 列表', '移出 IM 列表 ' + it.pkg);
    } else {
        imApply('on', it.pkg, '', '加入中...', '已加入 IM 列表', '加入 IM 列表 ' + it.pkg);
    }
}

function imForget() {
    var it = S.editingIm;
    if (!it || S.busy) return;
    imApply('del', it.pkg, '', '删除中...', '已删除该条记录', '删除 IM 记录 ' + it.pkg);
}

/* 把新值写回内存中的那一行（不做 shell 调用） */
function applyToState(next) {
    for (var i = 0; i < S.apps.length; i++) {
        if (S.apps[i].pkg === next.pkg) {
            S.apps[i].inherit  = next.inherit;
            S.apps[i].quota    = next.quota;
            S.apps[i].bgMode   = next.bgMode;
            S.apps[i].net      = next.net;
            S.apps[i].gps      = next.gps;
            S.apps[i].isCustom = next.isCustom;
            S.apps[i].enabled  = next.enabled;
            if (next.hidden !== undefined) S.apps[i].hidden = next.hidden ? 1 : 0;
            return;
        }
    }
    S.apps.push(cloneApp(next));   // 只存在于 rules 的 App
}

/* 切模式 */
function switchMode(mode) {
    if (S.busy) return;

    setBusy(true, mode === 'enabled' ? '启用中...' : '恢复中...');

    API.switchMode(mode)
        .then(function () {
            toast(mode === 'enabled' ? '优化配置已启用' : '官方配置已恢复');
            opLog(mode === 'enabled' ? '切换到优化版' : '切换到官方版');
            return refresh();
        })
        .catch(function (e) {
            // shell 端已自行回滚 state，这里只需把真实状态读回来
            toast('切换失败：' + cleanErr(e), true);
            opLog('切换失败（' + mode + '）：' + cleanErr(e));
            return refresh();
        })
        .then(function () { setBusy(false); });
}

/* 手动应用（自定义页底部） */
function applyNow() {
    if (S.busy) return;
    setBusy(true, '应用中...');
    API.apply()
        .then(function () {
            toast('已应用并重新生成配置');
            opLog('手动应用配置');
            return refresh();
        })
        .catch(function (e) {
            toast('应用失败：' + cleanErr(e), true);
            opLog('应用失败：' + cleanErr(e));
        })
        .then(function () { setBusy(false); });
}

/* 清空全部规则 */
function clearAll() {
    if (S.busy) return;

    showDialog({
        title: '清空全部自定义设置？',
        // 这个按钮现在管三个文件（rules / hidden / params）。
        // 文案必须把三样都点到名 —— 只写「所有 App」的话，用户不会想到
        // 参数页上那些改过的值也一并没了。
        msg: '自定义规则、被移除的预设项、参数页改过的值，都会回到优化版 base 的默认。\n\n' +
             'IM 列表不受影响，此操作不可撤销。',
        ok: '确定清空'
    }).then(function (yes) {
        if (!yes) return;

        setBusy(true, '清空中...');
        API.clearRules()
            .then(function () { return API.apply(); })
            .then(function () {
                toast('已清空全部自定义规则');
                opLog('清空全部规则');
                return refresh();
            })
            .catch(function (e) {
                toast('清空失败：' + cleanErr(e), true);
                opLog('清空失败：' + cleanErr(e));
                return refresh();
            })
            .then(function () { setBusy(false); });
    });
}

function doReboot() {
    if (S.busy) return;

    showDialog({
        title: '是否重启设备？',
        msg: '',
        ok: '确定重启'
    }).then(function (yes) {
        if (!yes) return;
        // 顺序修正：先提示，再发 reboot（reboot 会在返回前断开 WebUI）
        toast('正在重启设备...');
        opLog('执行重启');
        setBusy(true, '重启中...');
        wrapExec('reboot', REBOOT_TIMEOUT).catch(function () { /* 断连属正常 */ });
    });
}

/* ============================================================
 * 十、刷新
 * ============================================================ */

/* 刷新。两种调用方式：
 *
 *   用户动作触发的 refresh()（启动 / 保存 / 删除 / 切档 / 清空 / 手动刷新）
 *     —— 全量重读；失败路径要靠它把磁盘上的真值拉回来，所以不能省任何一份。
 *   10 秒定时器触发的 refresh({ background: true })
 *     —— 只读当前页真正用得到的东西：状态恒读（首页+顶栏），白名单恒读；
 *        参数只在「正停在参数段」时读、IM 只在「正停在 IM 段」时读。
 *        同时不碰正在编辑的那一份数据 —— 否则弹窗里还拿着的对象会被新数组
 *        换掉，保存时就改到孤儿对象上了。
 *
 * 三份列表彼此独立，用 Promise.all 并行发，首屏不用串行等四个来回。 */
function refresh(opts) {
    opts = opts || {};
    var bg = !!opts.background;
    var inTune = S.page === 'custom' && S.sub === 'tune';
    var inIm   = S.page === 'custom' && S.sub === 'im';
    var needIm = !bg || inIm || !S.imReady;
    var needParams = !bg || inTune || !S.paramsReady;
    var editingRule  = !!(S.editing || /show/.test($('modal').className));
    var editingIm    = !!(S.editingIm || /show/.test($('imModal').className));
    var editingParam = !!(S.editingParam || /show/.test($('pmModal').className));
    var fails = 0;

    if (MOCK) $('mockBadge').className = 'mockbadge show';

    return API.status()
        .then(function (st) {
            S.status = st;
            // 档位从模块状态里来，不从 localStorage。info.sh status 的键是白名单化的
            // 四个词之一，认不出就保持原值（别把档位清成空串——那样 tuneLocked()
            // 会判成"不是自定义"，把可编辑的列表画成只读）。
            if (TUNE_MODES.indexOf(st.tuneMode) >= 0) S.tuneMode = st.tuneMode;
            renderStatus();
            // 这条横幅只该代表「现在有问题」：状态读成功就撤掉。否则一次
            // 瞬时错误会一直挂在页面顶上，把后面所有真实的提示变成噪音。
            var je = $('jsError');
            if (/show/.test(je.className)) je.className = 'jserror';
        })
        .catch(function (e) {
            S.status = null;
            renderStatus();
            opLog('读取状态失败：' + cleanErr(e));
            // 失败原因要看得见，不能只留一个"状态未知"
            $('hint').textContent = '读取失败：' + cleanErr(e);
            showJsError('读取状态失败：' + cleanErr(e));
            fails++;
        })
        .then(function () {
            var jobs = [API.listApps().then(function (apps) {
                S.apps = apps;
                S.errs.apps = null;
                if (!(bg && editingRule)) renderList();
                // 冻结明细的行名来自 S.apps（info.sh 只给包名），列表到货后补一次
                renderFrozen();
            }, function (e) {
                // 保留旧列表，但让「读失败」在页面上看得见（renderList 有专门的分支）
                S.errs.apps = cleanErr(e);
                fails++;
                opLog('读取应用列表失败：' + cleanErr(e));
                if (!(bg && editingRule)) renderList();
            })];

            if (needIm && !(bg && editingIm)) {
                jobs.push(API.listIm().then(function (im) {
                    S.im = im;
                    S.imReady = true;
                    S.errs.im = null;
                    renderImList();
                }, function (e) {
                    S.errs.im = cleanErr(e);
                    fails++;
                    opLog('读取 IM 列表失败：' + cleanErr(e));
                    renderImList();
                }));
            }

            if (needParams && !(bg && editingParam)) {
                jobs.push(API.listParams().then(function (ps) {
                    S.params = ps;
                    S.paramsReady = true;
                    S.errs.params = null;
                    renderTune();
                }, function (e) {
                    S.errs.params = cleanErr(e);
                    fails++;
                    opLog('读取参数失败：' + cleanErr(e));
                    renderTune();
                }));
            }

            return Promise.all(jobs);
        })
        // 把失败条数交给调用方：手动刷新的 toast 要按实际结果说话
        .then(function () { return { fails: fails }; });
}

/* 自动刷新：递归 setTimeout + busy 标志位，避免和手动操作撞车 */
function scheduleRefresh() {
    if (S.timer) clearTimeout(S.timer);
    S.timer = setTimeout(function () {
        // 定时刷新只跟当前页面有关的数据，别在主页也每 10 秒拉参数和 IM
        var task = (S.busy || document.hidden) ? Promise.resolve() : refresh({ background: true });
        task.then(function () { scheduleRefresh(); }, function () { scheduleRefresh(); });
    }, AUTO_REFRESH);
}

function setBusy(on, text) {
    S.busy = !!on;
    var bar = $('busyBar');
    if (on) {
        $('busyText').textContent = text || '处理中...';
        bar.className = 'busybar show';
    } else {
        bar.className = 'busybar';
    }
}

/* 把 shell 的报错压成一行，方便 toast */
function cleanErr(e) {
    var m = (e && e.message) ? e.message : String(e);
    m = m.replace(/\s+/g, ' ').replace(/^ERR:\s*/, '').trim();
    return m.length > 120 ? m.slice(0, 120) + '…' : m;
}

/* ============================================================
 * 十一、日志页
 * ============================================================ */

function loadFileLog() {
    var box = $('fileLog');
    box.textContent = '';
    box.appendChild(emptyLine('读取中...'));

    API.readLog()
        .then(function (lines) {
            box.textContent = '';
            // readLog 已经把日志切好成行了（脚本用 0x1e 连接成一行，见 splitRecords）
            if (!lines.length) { box.appendChild(emptyLine('日志为空')); return; }
            // 最新的在最上面
            lines.reverse();
            for (var i = 0; i < lines.length; i++) {
                var d = document.createElement('div');
                d.className = 'log-entry';
                d.textContent = lines[i];
                box.appendChild(d);
            }
        })
        .catch(function (e) {
            box.textContent = '';
            box.appendChild(emptyLine('读取失败：' + cleanErr(e)));
        });

    renderOpLog();
}

/* ============================================================
 * 十二、参数页（全局参数 · 冻结与屏幕）
 *
 * 这一页只做三件事：列出 12 项当前值、改一项、把某一项退回默认。
 * 每行「保存并应用」直接落盘 + 重新生成 + 重新挂载，和编辑弹窗同一条路径
 * （见 saveEditor）—— 所以没有页面级操作条。
 *
 * 手机上没法 hover，所以「默认值」不是悬浮提示，而是直接写进编辑弹窗里。
 *
 * 「全局参数」说明卡片下方那条 保守/均衡/激进/自定义 是本页的总开关：
 * 点前三个会真的调 set.sh mode 重写 params.conf（12 行），并落盘到
 * custom/mode.conf；只有「自定义」能逐项改。
 *
 * 档位本身从 info.sh status 的 tuneMode 键回来，不存 localStorage ——
 * 清一次管理器缓存就会出现"界面说均衡、params.conf 里还是激进的值"。
 * ============================================================ */

/* 预设模式下列表只读。命名成函数是因为三处都要判断（渲染、点击、行内 ↺），
 * 散着写 !S.tuneMode || S.tuneMode !== 'custom' 这种反着的表达式迟早看错一个。 */
function tuneLocked() {
    return S.tuneMode !== 'custom';
}

function renderTuneModes() {
    var box = $('tuneModes');
    var tabs = box.children;

    for (var i = 0; i < tabs.length; i++) {
        var m = tabs[i].getAttribute('data-mode');
        tabs[i].className = 'mtab' + (m === S.tuneMode ? ' on' : '');
    }
}

/* 切档。三种情况：
 *
 *   custom       不发任何写命令 —— 切到「自定义」的语义是"从当前这组值开始
 *                微调"，set.sh mode 那边也是只改 mode.conf、不动 params.conf。
 *                这里连 mode.conf 都不用改吗？要改。但不改也没关系吗？有所谓 ——
 *                不改的话下次刷新 info.sh status 回来的还是旧档位，界面会跳回去。
 *                所以「自定义」也要落盘，只是不弹确认框（它不破坏任何数据）。
 *
 *   保守/激进    整组覆盖 12 行，会盖掉你在自定义里调过的值 → 先确认。
 *   均衡         把 12 行覆盖全清掉，同样会盖掉 → 也确认，文案要说清楚是"清空"。
 *
 * 乐观更新照 saveParam 的写法：先改内存让界面立刻响应，失败再回滚 + 红 toast。
 * 文件那头由 set.sh mode 自己兜（它 apply 失败会还原两个 conf）。
 *
 * 成功之后走 refresh() 而不是只 renderTune()：这样档位从 info.sh status 重新读回来，
 * 12 项的值也一并重读 —— 界面显示的就是文件的真实状态，不是我们"以为"的状态。 */
function setTuneMode(m) {
    if (TUNE_MODES.indexOf(m) < 0 || m === S.tuneMode || S.busy) return;

    if (m === 'custom') {
        applyTuneMode(m, null);
        return;
    }

    var label = tuneModeLabel(m);
    showDialog({
        title: '切到「' + label + '」？',
        msg: (m === 'balanced'
                ? '会覆盖自定义项，恢复优化版的默认值。'
                : '会用「' + label + '」的一整组值覆盖这 12 项，你在自定义里调过的会被覆盖。')
             + '\n\n重启生效。',
        ok: '切换'
    }).then(function (yes) {
        if (yes) applyTuneMode(m, label);
    });
}

/* 落盘 + 乐观更新。label 为 null 表示切到「自定义」—— 那条不弹确认框，
 * 但**照样要落盘 mode.conf**：不写的话刷新时 info.sh status 回来的还是旧档位，
 * 界面会自己跳回去。
 *
 * 三种档位走的是同一条路径，差别只在提示文案：脚本那边已经把
 * 「custom 不动 params.conf、balanced 清空、保守/激进 写 12 行」的规则
 * 全包了，前端不需要也不应该再分叉一遍。 */
function applyTuneMode(m, label) {
    var prev = S.tuneMode;

    S.tuneMode = m;
    renderTuneModes();
    renderTune();

    setBusy(true, '切换中...');
    // set.sh mode 内部已经调过 apply.sh，这里**不要**再补一条 API.apply()。
    API.setMode(m)
        .then(function () {
            // 「自定义」不碰 params.conf，所以不需要重启；另外三种都重写了参数。
            toast(label ? '已切到「' + label + '」，重启后生效'
                        : '已切到自定义，可以逐项调整了');
            opLog('切换档位：' + prev + ' → ' + m);
            return refresh();
        })
        .catch(function (e) {
            S.tuneMode = prev;
            renderTuneModes();
            renderTune();
            toast('切换失败：' + cleanErr(e), true);
            opLog('切换档位失败：' + cleanErr(e));
        })
        .then(function () { setBusy(false); });
}

function loadTune() {
    return API.listParams().then(function (ps) {
        S.params = ps;
        S.paramsReady = true;
        S.errs.params = null;
        renderTuneModes();
        renderTune();
    }, function (e) {
        // 参数页是当前唯一内容，读失败要在页面上说清楚，不能只记日志
        S.errs.params = cleanErr(e);
        renderTune();
    });
}

/* IM 段的拉取点，和 loadTune() 对称：进入 IM 段时读一次。
 * 白名单页（S.apps）仍由 refresh() 统一提供，不在这里读。 */
function loadIm() {
    return API.listIm().then(function (im) {
        S.im = im;
        S.imReady = true;
        S.errs.im = null;
        renderImList();
    }, function (e) {
        S.errs.im = cleanErr(e);
        renderImList();
    });
}

function countOverridden() {
    var c = 0;
    for (var i = 0; i < S.params.length; i++) if (S.params[i].over) c++;
    return c;
}

function renderTune() {
    var box = $('tuneList'), n = 0, locked = tuneLocked();

    // 每次整块重建。列表只有 12 行，做增量更新省不下什么，
    // 反而多一处能把状态写歪的地方。
    box.textContent = '';

    // 只读态是加在容器上的，不逐行加 —— CSS 一条 .list.locked 就够，
    // 也让"哪几行只读"这件事只有一个来源（模式），不会和行自己的状态打架。
    box.className = 'list' + (locked ? ' locked' : '');

    // 读失败时不能画成「12 项都空着 / 列表只读」——那会被当成真实状态。
    if (S.errs.params) {
        $('tuneCount').textContent = '—';
        var em = $('tuneEmpty');
        em.textContent = '读取失败，点此重试';
        em.className = 'listempty show';
        return;
    }

    for (var i = 0; i < S.params.length; i++) {
        var p = S.params[i];

        // 分组标题跟着数据走，不写死在 HTML 里：哪一项属于哪一组由
        // list.sh params 的第 7 列决定，源头是 lib.sh 的 params_table()。
        // 数据里换顺序、加分组，这里自动跟着变。
        if (i === 0 || p.group !== S.params[i - 1].group) {
            var head = document.createElement('div');
            head.className = 'grouphead';
            head.textContent = p.group;
            box.appendChild(head);
        }

        box.appendChild(paramRow(p, locked));
        n++;
    }

    // 只读时不说"你改过几项"：那个数字在预设模式下既不能改也不代表生效值，
    // 摆在那儿只会让人以为预设已经把这些值替换掉了。
    $('tuneEmpty').textContent = '没有可调的参数';
    $('tuneCount').textContent = !n ? ''
        : (locked ? ('共 ' + n + ' 项 · 当前为「' + tuneModeLabel() + '」预设，列表只读')
                  : ('共 ' + n + ' 项，其中 ' + countOverridden() + ' 项是你改过的'));
    $('tuneEmpty').className = 'listempty' + (n ? '' : ' show');
}

/* 档位名 → 界面上那个词。不传参就用当前档位（renderTune 那条路）；
 * setTuneMode 要显示的是"即将切到的那一档"，此时 S.tuneMode 还没变，
 * 所以它显式传一个。取不到就原样回传，别让界面空一块。 */
function tuneModeLabel(m) {
    if (m === undefined) m = S.tuneMode;
    var box = $('tuneModes');
    for (var i = 0; i < box.children.length; i++) {
        if (box.children[i].getAttribute('data-mode') === m)
            return box.children[i].textContent;
    }
    return m;
}

function paramRow(p, locked) {
    var row = document.createElement('div');
    row.className = 'row' + (p.over ? ' row-custom' : '');

    var main = document.createElement('div');
    main.className = 'row-main';

    var nm = document.createElement('div');
    nm.className = 'row-name';
    nm.textContent = p.name;
    main.appendChild(nm);

    var val = document.createElement('div');
    val.className = 'row-pkg';
    val.textContent = (p.cur === ABSENT_VAL ? '—' : p.cur + (p.unit ? ' ' + p.unit : '')) +
                      (p.over ? '（默认 ' + p.def + '）' : '');
    main.appendChild(val);

    row.appendChild(main);

    // children[1] 必须一直是右边那颗 —— 和 appRow 同一条约定。
    // 它取代了以前的「默认 / 已改」徽标：颜色本身就是"点不点得动"的信号，
    // 绿 = 自定义模式能改，灰 = 预设模式只读。
    // 改没改过改看两处：行名变绿的 .row-custom，和值后面那截「（默认 3000）」，
    // 再加上只有改过的行才有的 ↺。
    // 不挂自己的监听 —— 点击冒泡到行上，由行的处理函数弹编辑框，一处逻辑。
    var edit = document.createElement('span');
    edit.className = 'row-edit' + (locked ? ' locked' : '');
    edit.textContent = '修改';
    row.appendChild(edit);

    // ↺ 只在「已改」的行上出现：默认值本来就没得恢复，摆个按钮反而让人
    // 以为点了会发生什么。放在徽标之后，不破坏上面的 children[1] 约定。
    // 预设模式下列表整体只读，连 ↺ 一起收掉 —— 留一个能点的按钮和"只读"自相矛盾。
    if (p.over && !locked) {
        var rst = document.createElement('button');
        rst.className = 'mini';
        rst.textContent = '↺';
        rst.setAttribute('title', '恢复默认');
        rst.addEventListener('click', function (ev) {
            // 不拦的话会冒泡到行的点击处理，弹出编辑弹窗
            if (ev && ev.stopPropagation) ev.stopPropagation();
            resetParam(p);
        });
        row.appendChild(rst);
    }

    row.addEventListener('click', function () { openParam(p); });
    return row;
}

function openParam(p) {
    if (S.busy) return;
    // CSS 的 .list.locked 断了指针事件，但合成事件绕得过去（测试就是这么点的），
    // 而且这层拦住才是"能不能改"的最终依据，样式只是外观。
    if (tuneLocked()) { toast('先切到「自定义」才能改这一项'); return; }

    // base 里根本没这个属性时脚本给的当前值/默认值都是 "-"。
    // 这种行只读：生成侧只替换已存在的属性、不会新增，
    // 所以写了也是一场空 —— 与其让人改完重启发现没反应，不如直接不让改。
    var unusable = (p.def === ABSENT_VAL);

    S.editingParam = p;

    $('pmName').textContent = p.name;
    $('pmDesc').textContent = p.desc;
    $('pmLabel').textContent = p.attr + (p.unit ? '（' + p.unit + '）' : '');

    $('pmSrc').className = 'badge ' + (p.over ? 'badge-custom' : 'badge-base');
    $('pmSrc').textContent = p.over ? '当前：你改过的值' : '当前：优化版默认';

    $('pmVal').value = unusable ? '' : p.cur;
    $('pmVal').disabled = unusable;
    $('pmVal').setAttribute('min', p.min);
    $('pmVal').setAttribute('max', p.max);

    $('pmHint').textContent = unusable
        ? '优化版 base 里没有这个属性，改不了'
        : ('默认 ' + p.def + (p.unit ? ' ' + p.unit : '') +
           '　可填 ' + p.min + ' – ' + p.max);

    $('pmReset').className = 'btn btn-ghost small' + (p.over ? '' : ' hidden');
    $('pmSave').className  = 'btn btn-opt small'   + (unusable ? ' hidden' : '');

    $('pmModal').className = 'modal show';
}

function closeParam() {
    $('pmModal').className = 'modal';
    S.editingParam = null;
}

/* 乐观更新：先改内存里的值让界面立刻反映，写入失败再回滚。
 * p 是 S.params 里的对象本身（不是副本），改它就是改列表。 */
function applyParamLocal(p, v, over) {
    p.cur = String(v);
    p.over = over ? 1 : 0;
}

function saveParam() {
    var p = S.editingParam;
    if (!p || S.busy) return;

    var raw = String($('pmVal').value).replace(/\s/g, '');
    if (!/^[0-9]+$/.test(raw)) { toast('请填非负整数', true); return; }

    var v = parseInt(raw, 10);
    if (v < p.min || v > p.max) {
        toast('超出范围，可填 ' + p.min + ' – ' + p.max, true);
        return;
    }

    // 填的和当前值一样就什么都不做。注意这条同时挡住了「把默认值原样填一遍」
    // —— 那样会在 params.conf 里留下一行和 base 完全相同的覆盖，
    // 界面上凭空多一个「已改」，毫无意义。
    if (String(v) === p.cur) { closeParam(); return; }

    var prev = { cur: p.cur, over: p.over };

    setBusy(true, '保存中...');
    applyParamLocal(p, v, 1);
    renderTune();

    API.setParam(p.tag, p.attr, v)
        .then(function () { return API.apply(); })
        .then(function () {
            closeParam();
            renderTune();
            renderStatus();
            toast('已写入「' + p.name + '」，重启后生效');
            opLog('设置参数 ' + p.tag + '|' + p.attr + ' = ' + v);
            return refresh();
        })
        .catch(function (e) {
            applyParamLocal(p, prev.cur, prev.over);
            renderTune();
            toast('保存失败：' + cleanErr(e), true);
            opLog('设置参数失败：' + cleanErr(e));
            // 只回滚内存不足以收尾：这条链是「set.sh param → apply.sh」两步，
            // 失败可能发生在第二步 —— 那时**文件已经写进去了**，回滚内存反而让
            // 界面显示旧值、磁盘是新值，而且不会自愈（要等下一次自动刷新，或者
            // 用户切走再切回来）。重读一次盘，让列表以文件为准。
            // 上面那次回滚仍然保留：refresh() 里的 listParams 失败时会保留旧的
            // S.params（见 refresh 的兜底），那时就只剩它兜着了。
            // S.editingParam 和 S.params 的元素是同一个对象，但 refresh 换掉的是
            // 数组本身、不是这个对象；saveParam 只从它读 tag/attr/min/max，所以
            // 弹窗还开着也照常工作。
            return refresh();
        })
        .then(function () { setBusy(false); });
}

function resetParam(p) {
    if (S.busy || !p || !p.over) return;
    // ↺ 在只读态下根本不渲染，这里防的是"先弹出确认框、再切模式"的交叉情况
    if (tuneLocked()) return;

    showDialog({
        title: '恢复默认？',
        msg: '「' + p.name + '」会退回优化版 base 的值' +
             (p.def === ABSENT_VAL ? '。' : '：' + p.def + (p.unit ? ' ' + p.unit : '') + '。'),
        ok: '恢复默认'
    }).then(function (yes) {
        if (!yes) return;

        var prev = { cur: p.cur, over: p.over };

        setBusy(true, '恢复中...');
        applyParamLocal(p, p.def === ABSENT_VAL ? p.cur : p.def, 0);
        renderTune();

        API.setParam(p.tag, p.attr, '-')
            .then(function () { return API.apply(); })
            .then(function () {
                renderTune();
                renderStatus();
                toast('已恢复默认：' + p.name);
                opLog('恢复默认参数 ' + p.tag + '|' + p.attr);
                return refresh();
            })
            .catch(function (e) {
                applyParamLocal(p, prev.cur, prev.over);
                renderTune();
                toast('恢复失败：' + cleanErr(e), true);
                opLog('恢复默认参数失败：' + cleanErr(e));
            })
            .then(function () { setBusy(false); });
    });
}

/* ============================================================
 * 十三、事件绑定（全部 addEventListener，无 inline onclick）
 * ============================================================ */

function bind() {
    // 底部 tab
    var tabs = document.querySelectorAll('.tab');
    for (var i = 0; i < tabs.length; i++) {
        tabs[i].addEventListener('click', function () { go(this.getAttribute('data-go')); });
    }
    var stabs = document.querySelectorAll('.stab');
    for (var k = 0; k < stabs.length; k++) {
        stabs[k].addEventListener('click', function () { goSub(this.getAttribute('data-sub')); });
    }

    // 首页按钮
    $('bOpt').addEventListener('click', function () { switchMode('enabled'); });
    $('bOff').addEventListener('click', function () { switchMode('disabled'); });
    $('bReboot').addEventListener('click', doReboot);
    // 全局参数页的预设模式条。和底部 tab 一样，按 data-mode 取，不按下标。
    var mtabs = $('tuneModes').children;
    for (var mi = 0; mi < mtabs.length; mi++) {
        mtabs[mi].addEventListener('click', function () {
            setTuneMode(this.getAttribute('data-mode'));
        });
    }
    $('bRefresh').addEventListener('click', function () {
        if (S.busy) return;
        setBusy(true, '刷新中...');
        refresh().then(function (r) {
            setBusy(false);
            // 只有真的都读到了才说「已刷新」：读失败却静默成功，用户会以为
            // 看到的是最新数据，而列表其实还停在旧值上。
            if (r && r.fails) toast('部分数据读取失败，列表里已标出', true);
            else toast('已刷新');
        }, function () { setBusy(false); toast('刷新失败', true); });
    });

    // 首页「已冻结应用」卡：点开/收起 ps 识别到的冻结明细。
    // 卡片是 role=button + tabindex=0，键盘 Enter/Space 等价点击。
    $('frozenCard').addEventListener('click', toggleFrozenPanel);
    $('frozenCard').addEventListener('keydown', function (ev) {
        var k = ev && (ev.key || ev.keyCode);
        if (k === 'Enter' || k === ' ' || k === 'Spacebar' || k === 13 || k === 32) {
            if (ev.preventDefault) ev.preventDefault();
            toggleFrozenPanel();
        }
    });

    // 列表读取失败时那行提示本身就是重试入口：不额外占按钮位置，
    // 也不用用户跑回主页找「刷新状态」。
    bindRetry('listEmpty', 'apps');
    bindRetry('imEmpty', 'im');
    bindRetry('tuneEmpty', 'params');

    // 自定义页：搜索
    $('search').addEventListener('input', function () {
        S.keyword = this.value.trim();
        renderList();
    });

    // 自定义页：筛选
    // 这一排 chip 里还混着「添加」弹窗的 系统/用户 两个 —— 它们同为 .chip，
    // 只靠 data-kind 区分。所以这里必须先确认拿到的是 data-filter：否则点
    // 弹窗里的 tab 会顺带走这段逻辑，把 S.filter 设成 null 并把筛选 chip
    // 的高亮全部抹掉。
    var chips = document.querySelectorAll('.chip');
    for (var j = 0; j < chips.length; j++) {
        chips[j].addEventListener('click', function () {
            var f = this.getAttribute('data-filter');
            if (f === null) return;
            S.filter = f;
            for (var k = 0; k < chips.length; k++) {
                if (chips[k].getAttribute('data-filter') === null) continue;
                chips[k].className = 'chip' + (chips[k] === this ? ' on' : '');
            }
            renderList();
        });
    }

    // 自定义页底部
    $('bApply').addEventListener('click', applyNow);
    $('bClear').addEventListener('click', clearAll);
    // 显式传 mode：直接写 addEventListener('click', openAdd) 的话第一个参数
    // 是事件对象，虽然也能落到 rule 分支，但看着像巧合，不如写清楚
    $('bAdd').addEventListener('click', function () { openAdd('rule'); });

    // IM 页
    $('imSearch').addEventListener('input', function () {
        S.imKeyword = this.value.trim();
        renderImList();
    });
    $('bImApply').addEventListener('click', applyNow);
    $('bImAdd').addEventListener('click', function () { openAdd('im'); });
    $('imToggle').addEventListener('click', imToggle);
    $('imForget').addEventListener('click', imForget);
    $('imCancel').addEventListener('click', closeIm);
    $('imModal').addEventListener('click', function (ev) {
        if (ev.target === this) closeIm();
    });

    // 添加弹窗（两个页面共用）
    $('addSearch').addEventListener('input', renderAddList);
    $('addCancel').addEventListener('click', closeAdd);

    // 添加弹窗里的 系统/用户 切换。只改视图，不重新读设备 ——
    // S.installed 里两类都在，切一下就是换个过滤条件。
    (function () {
        var cs = $('addTabs').children;
        for (var i = 0; i < cs.length; i++) {
            cs[i].addEventListener('click', function () {
                S.addKind = this.getAttribute('data-kind') === 's' ? 's' : 'u';
                syncAddTabs();
                renderAddList();
            });
        }
    })();

    // 弹窗
    $('mSave').addEventListener('click', saveEditor);
    $('mCancel').addEventListener('click', closeEditor);
    $('mDelete').addEventListener('click', deleteRule);
    $('mHide').addEventListener('click', toggleHide);

    // quota / bgMode 的「不输出该属性」勾选联动
    bindAbsent('mQuota');
    bindAbsent('mBgMode');

    // 参数页的编辑弹窗
    $('pmSave').addEventListener('click', saveParam);
    $('pmCancel').addEventListener('click', closeParam);
    $('pmReset').addEventListener('click', function () {
        var p = S.editingParam;
        if (!p) return;
        // 先关弹窗再弹确认框：两个 modal 是各自独立的元素，
        // 不关的话确认框会叠在编辑弹窗上面，看着像坏了
        closeParam();
        resetParam(p);
    });
    $('pmModal').addEventListener('click', function (ev) {
        if (ev.target === this) closeParam();
    });

    // 点遮罩关闭
    $('modal').addEventListener('click', function (ev) {
        if (ev.target === this) closeEditor();
    });
    $('addModal').addEventListener('click', function (ev) {
        if (ev.target === this) closeAdd();
    });

    // 日志页
    $('bLogRefresh').addEventListener('click', loadFileLog);

    // 关于页
    // 接口自检的界面按需求去掉了。API.diagnose() 仍然保留，需要时在控制台里
    // 敲 OFreezer.API.diagnose().then(t => console.log(t)) 就能拿到同样的信息
    // —— 万一以后换个管理器又碰上桥接把输出吃掉的老毛病，这是唯一的现场手段。
    $('bUninstall').addEventListener('click', showUninstall);
    $('bGroup').addEventListener('click', openGroup);

    // 关于页 → 配置备份
    $('bCfgExport').addEventListener('click', doExportConfig);
    $('bCfgImport').addEventListener('click', pickCfgFile);
    $('bCfgRestore').addEventListener('click', doRestoreConfig);
    // 选完文件回调。监听的是 input 自己的 change，不是按钮 —— 用户取消
    // 选择时 change 不触发，什么都不用做。
    $('cfgFile').addEventListener('change', onCfgFilePicked);
    $('cfgCopy').addEventListener('click', copyCfgText);
    $('cfgClose').addEventListener('click', closeCfgModal);
    $('cfgOk').addEventListener('click', doImportConfig);
    // 导入态只剩「取消」一个含义了：预检在选文件时就做完了，
    // 弹窗里没有「退回上一步接着改」这一步。
    $('cfgBack').addEventListener('click', closeCfgModal);
    $('cfgModal').addEventListener('click', function (ev) {
        if (ev.target === this) closeCfgModal();
    });

    // 通用弹窗
    $('dlgOk').addEventListener('click', function () { closeDialog(true); });
    $('dlgCancel').addEventListener('click', function () { closeDialog(false); });
    $('dlg').addEventListener('click', function (ev) {
        if (ev.target === this) closeDialog(false);
    });

    // Mock 模式下的失败模拟开关（仅 Mock 可见）
    if (MOCK) {
        $('mockFail').addEventListener('change', function () {
            MockShell.mountFail = this.checked;
            toast(this.checked ? 'Mock：apply 将失败' : 'Mock：apply 恢复正常');
        });
    }
}

/* 列表读取失败时的那行「读取失败，点此重试」就是重试按钮。
 * 只在对应列表确实处于错误态时响应，正常空态点了不做任何事。 */
function bindRetry(id, key) {
    $(id).addEventListener('click', function () {
        if (!S.errs[key] || S.busy) return;
        setBusy(true, '重新读取中...');
        refresh().then(function (r) {
            setBusy(false);
            if (r && r.fails) toast('还是读不到，稍后再试', true);
        }, function () {
            setBusy(false);
            toast('刷新失败', true);
        });
    });
}

function bindAbsent(id) {
    $(id + 'Absent').addEventListener('change', function () {
        var absent = this.checked;
        $(id).disabled = absent;
        if (absent) $(id).value = '';
    });
}

function showUninstall() {
    showDialog({
        title: '卸载说明',
        msg: '1. 打开 KernelSU / SukiSU / APatch 管理器\n' +
             '2. 进入「模块」页，找到「欧加真墓碑增强6.0」\n' +
             '3. 点击卸载并重启\n\n' +
             '卸载脚本会自动：\n' +
             '· 解除 bind mount\n' +
             '· 把 /data/oplus/os/bpm/sys_elsa_config_list.xml 恢复成官方原版\n' +
             '· 还原文件属主与 SELinux 上下文\n\n' +
             'custom/ 下的 rules.conf、im.conf、hidden.conf 会随模块目录一起删除，\n' +
             '需要保留请先备份。',
        ok: '知道了',
        hideCancel: true
    });
}

/* 关于页「加入交流群」：直接跳转，不再弹二级页面。
 *
 * 不能用 window.open —— WebUI 的 WebView 基本都是单窗口的，window.open 会
 * 静默返回 null，连报错都没有；也不能用 location.href，那会把模块界面本身
 * 导航走，用户就回不来了。改成让 root shell 发一个 VIEW intent，交给系统
 * 浏览器 / QQ 打开，模块页面原地不动。这条命令已在真机（ColorOS / Android 16，
 * root）验证过 am start 可用。
 *
 * URL 虽然是常量，仍然过一遍 q()：拼进 shell 命令行的东西一律转义，
 * 免得以后换链接（比如带上参数、或者改成从配置里读）时踩坑。 */
var GROUP_URL = 'https://qm.qq.com/q/gA0y697lwk';

function openGroup() {
    wrapExec('am start -a android.intent.action.VIEW -d ' + q(GROUP_URL))
        .then(function (r) {
            if (r.errno !== 0) throw new Error(r.stderr || r.stdout || 'am 退出码 ' + r.errno);
        })
        .catch(function (e) {
            // 个别精简系统会限制 am。真打不开的话，至少把地址摆出来让用户自己复制，
            // 总比点一下什么都没发生强。
            toast('打开失败：' + cleanErr(e) + '，群链接：' + GROUP_URL);
            opLog('打开交流群链接失败：' + cleanErr(e));
        });
}

/* ============================================================
 * 十三之二、配置备份界面
 * ============================================================ */

/* cfgModal 是个两态弹窗，cfgStage 记着现在是哪一态：
 *   'out'  导出：正文只读、显示 JSON，按钮 = 复制 JSON / 关闭
 *   'in'   导入：文件已选定、预检已过，正文只读显示 JSON 全文供过目，
 *          cfgSub 写明"将覆盖什么"，按钮 = 取消 / 确认导入
 *
 * 导入**没有可编辑的粘贴态**：选文件是入口（系统文件选择器），预检在选完
 * 那一刻就跑完，弹窗一出来就是最后一步。这样「选错文件」的补救路线就是
 * 点「取消」重选一次 —— 比让人对着几 KB 的 JSON 文本改要靠谱得多。 */
var cfgStage = 'out';
var CFG_KEYS_SHOWN = ['rules.conf', 'im.conf', 'hidden.conf', 'params.conf', 'mode.conf'];

/* 导入时 base64 会作为**一个参数**走桥接，太长的参数在部分管理器上会被
 * 截断，截断的 base64 解出来仍是"合法"的 JSON 前缀，只是少了几段 —— 那种
 * 备份会安安静静地导进去一半。上限取 96KB，和 config.sh export 里回传
 * b64 的门槛**同一个值**：能导出的就一定能导回来。 */
var CFG_MAX_BYTES = 98304;

/* custom/ 下那 5 个 conf 的**有效行**：去掉行尾 CR、跳过注释与空行。
 * 口径必须和 bin/lib.sh 的 read_mode / gen_runtime.sh 一致，
 * 否则前端数出来的条数和脚本读到的对不上。 */
function docLine(raw) {
    var t = String(raw == null ? '' : raw).replace(/\r$/, '');
    if (/^\s*#/.test(t) || /^\s*$/.test(t)) return '';
    return t.replace(/^\s+|\s+$/g, '');
}

/* mode.conf → 档位。取第一行有效内容再去掉内部空白，同 bin/lib.sh 的 read_mode。
 * 取不到返回空串（脚本侧会回落 balanced，那是「没记录档位」的合法状态）。 */
function modeFromConfText(text) {
    var ls = String(text == null ? '' : text).split('\n');
    for (var i = 0; i < ls.length; i++) {
        var t = docLine(ls[i]);
        if (t) return t.replace(/[ \t]/g, '');
    }
    return '';
}

function openCfgModal(stage) {
    cfgStage = stage;
    var ta = $('cfgText');
    if (stage === 'out') {
        $('cfgTitle').textContent = '导出配置';
        showCfgRows(true);
        ta.readOnly = true;
    } else {
        $('cfgTitle').textContent = '导入配置';
        showCfgRows(false);
        // 导入态也是只读：内容是刚选的那份文件，改它没有意义 ——
        // 改完不落盘、还会让"确认导入"导的和你看到的不一致。
        ta.readOnly = true;
    }
    $('cfgModal').className = 'modal show';
}

function showCfgRows(isOut) {
    $('cfgRowOut').className = 'modal-btns' + (isOut ? '' : ' hidden');
    $('cfgRowIn').className  = 'modal-btns' + (isOut ? ' hidden' : '');
    $('cfgOk').textContent = '确认导入';
    $('cfgBack').textContent = '取消';
}

function closeCfgModal() {
    $('cfgModal').className = 'modal';
    // 这块 JSON 可能有几十 KB，关掉就清掉，别留在 DOM 里
    $('cfgText').value = '';
    $('cfgOk').textContent = '确认导入';
    $('cfgBack').textContent = '取消';
}

/* 「导入」按钮：弹系统文件选择器。
 * 每次先把 value 清空 —— 同一个文件连选两次时，input 的值没变，
 * change 事件不会触发，第二次点等于没反应。 */
function pickCfgFile() {
    if (S.busy) return;
    var f = $('cfgFile');
    try { f.value = ''; } catch (e) { /* 个别 WebView 不让直接赋值，忽略 */ }
    f.click();
}

/* 文件选择器的回调。读文件是异步的，界面上的等待提示得自己收尾 ——
 * 这条路径不经过 setBusy 那套（那个是给 shell 调用用的）。 */
function onCfgFilePicked(ev) {
    var f = (ev && ev.target && ev.target.files && ev.target.files[0]) ||
            ($('cfgFile').files && $('cfgFile').files[0]);
    if (!f) return;   // 用户取消了选择
    if (f.size > CFG_MAX_BYTES) {
        toast('备份太大（' + f.size + ' 字节，上限 ' + CFG_MAX_BYTES +
              '），请改用「恢复最近备份」', true);
        return;
    }
    var fr = new FileReader();
    fr.onload = function () { handleCfgText(String(fr.result == null ? '' : fr.result)); };
    fr.onerror = function () { toast('读取文件失败：' + f.name, true); };
    fr.readAsText(f, 'UTF-8');
}

/* 拿到 JSON 原文 → 预检 → 直接把弹窗开到"确认导入"这一步。
 * 预检失败就地报错、不弹窗：把一个已经确定导不进去的备份铺满屏幕没有意义。 */
function handleCfgText(text) {
    var txt = String(text == null ? '' : text).replace(/^\s+|\s+$/g, '');
    if (!txt) { toast('这个文件是空的', true); return; }
    var r = cfgPreflight(txt);
    if (r.err) { toast(r.err, true); return; }
    openCfgModal('in');
    $('cfgSub').textContent = r.summary + r.attrs;
    $('cfgText').value = txt;
}

/* 复制：先试 navigator.clipboard（需要安全上下文），退回 execCommand。
 * KernelSU 的 WebUI 走的是本地 http，navigator.clipboard 往往是 undefined，
 * 所以 execCommand 那条不是兜底摆设，是主要路线。 */
function copyCfgText() {
    var ta = $('cfgText');
    var txt = ta.value;
    if (!txt) { toast('没有可复制的内容', true); return; }

    function fallback() {
        try {
            ta.readOnly = false;
            ta.select();
            ta.setSelectionRange(0, txt.length);
            var ok = document.execCommand && document.execCommand('copy');
            ta.readOnly = true;
            ta.blur();
            toast(ok ? '已复制到剪贴板' : '复制失败，请长按文本框手动复制', !ok);
        } catch (e) {
            toast('复制失败，请长按文本框手动复制', true);
        }
    }

    if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(txt).then(function () { toast('已复制到剪贴板'); }, fallback);
    } else {
        fallback();
    }
}

function doExportConfig() {
    if (S.busy) return;
    setBusy(true, '正在导出配置...');
    API.exportConfig().then(function (o) {
        setBusy(false);
        opLog('导出配置 → ' + o.path + '（' + o.bytes + ' 字节）');
        if (o.toolarge) {
            // 超过 96KB 不回传 base64（桥接只回最后一行，回传必然被截断）。
            // 这种情况不弹文本框，直接把路径给出来。
            showDialog({
                title: '已导出',
                msg: '配置备份已写入：\n' + o.path + '\n\n备份较大（' + o.bytes +
                     ' 字节），请用文件管理器取走。',
                ok: '知道了', hideCancel: true
            });
            return;
        }
        openCfgModal('out');
        $('cfgSub').textContent = '已保存到 ' + o.path;
        $('cfgText').value = o.text;
    }).catch(function (e) {
        setBusy(false);
        toast('导出失败：' + cleanErr(e), true);
        opLog('导出配置失败：' + cleanErr(e));
    });
}

/* 预检：把 JSON 解出来，看看是不是我们的备份、里面有哪几样、各有多少内容。
 * 这一步在**设备上什么都不改**，纯粹是为了把「将覆盖什么」写成人话给用户看。
 * 真正的校验在 config.sh import 里再做一遍 —— 前端这份是给人看的，
 * 不是安全边界。 */
function cfgPreflight(text) {
    var doc;
    try { doc = JSON.parse(text); } catch (e) { return { err: '不是合法的 JSON：' + e.message }; }
    if (!doc || typeof doc !== 'object') return { err: '备份内容不是一个对象' };
    if (doc.app !== 'onetomb_ballast') {
        return { err: '这不是本模块的配置备份（app=' + (doc.app === undefined ? '缺失' : doc.app) + '）' };
    }
    if (String(doc.version) !== '1') return { err: '备份版本不认识：' + doc.version + '（本机只认 1）' };
    if (!doc.files || typeof doc.files !== 'object') return { err: '备份里没有 files 段' };

    var missing = [];
    for (var i = 0; i < CFG_KEYS_SHOWN.length; i++) {
        var k = CFG_KEYS_SHOWN[i];
        if (typeof doc.files[k] !== 'string') missing.push(k);
    }
    if (missing.length) return { err: '备份缺这几项：' + missing.join('、') };

    // 数一数每份有多少条有效行 —— 注释和空行不算，和脚本侧的读法一致
    function countLines(s) {
        var n = 0, ls = String(s).split('\n');
        for (var i = 0; i < ls.length; i++) if (docLine(ls[i])) n++;
        return n;
    }
    // 档位合法性的判据和 bin/config.sh import 一样：**空 / 只有注释是合法的**
    // （read_mode 会回落 balanced，跟导入前一模一样），只有「写了但认不出」才拦。
    var modeTxt = modeFromConfText(doc.files['mode.conf']);
    if (modeTxt && TUNE_MODES.indexOf(modeTxt) < 0) {
        return { err: 'mode.conf 里的档位不认识：' + modeTxt };
    }
    return {
        doc: doc,
        summary: '将覆盖当前配置：白名单 ' + countLines(doc.files['rules.conf']) +
                 ' 条 / IM ' + countLines(doc.files['im.conf']) +
                 ' 条 / 屏蔽 ' + countLines(doc.files['hidden.conf']) +
                 ' 项 / 参数 ' + countLines(doc.files['params.conf']) +
                 ' 行 / 档位 ' + (modeTxt || '未指定'),
        attrs: doc.exportedAt ? ('，导出于 ' + doc.exportedAt) : ''
    };
}

/* 「确认导入」。文本必须在 closeCfgModal() **之前**取走 —— 那个函数
 * 会把 textarea 清空（几十 KB 的 JSON 不该留在 DOM 里）。
 *
 * 这里**再预检一遍**：弹窗开着的时候用户虽然改不了正文（只读），但预检本身
 * 很便宜，而"导入一份从没验过的内容"是这个流程里唯一不可逆的动作，多验一次
 * 不亏。 */
function doImportConfig() {
    if (S.busy) return;
    if (cfgStage !== 'in') return;   // 导出态下 cfgOk 是隐藏的，防手滑
    var txt = $('cfgText').value;
    var r = cfgPreflight(txt);
    if (r.err) { toast(r.err, true); return; }
    closeCfgModal();
    runImport(function () { return API.importConfig(b64enc(txt)); }, '导入配置');
}

function runImport(task, label) {
    setBusy(true, label + '中，正在应用...');
    task().then(function (out) {
        setBusy(false);
        opLog(label + '成功');
        toast(label + '成功');
        return refresh();
    }).catch(function (e) {
        setBusy(false);
        toast(label + '失败：' + cleanErr(e), true);
        opLog(label + '失败：' + cleanErr(e));
    });
}

/* 恢复最近备份：先问是哪一份，再导入。确认框里把**完整路径**写出来 ——
 * 「最近备份」是个相对说法，用户得看见到底动的是哪个文件才敢按。 */
function doRestoreConfig() {
    if (S.busy) return;
    setBusy(true, '正在查找备份...');
    API.newestConfig().then(function (p) {
        setBusy(false);
        return showDialog({
            title: '恢复最近备份',
            msg: '将用这份备份覆盖当前配置：\n' + p + '\n\n' +
                 '导入前会自动把当前配置另存到 /data/local/tmp/ofz_config_prev/，' +
                 '万一恢复错了可以取回。',
            ok: '确认恢复', cancel: '取消'
        }).then(function (yes) {
            if (!yes) return;
            runImport(function () { return API.importConfigFile(p); }, '恢复备份');
        });
    }).catch(function (e) {
        setBusy(false);
        toast('找不到备份：' + cleanErr(e), true);
    });
}

/* ============================================================
 * 十四、Mock 数据（浏览器预览用，无 shell 接口时启用）
 * ============================================================ */

var MOCK_BASE = [
    ['com.android.systemui',      'minSystem',    '-',      '-',   0, 0],
    ['com.android.settings',      'minSystem',    '-',      '-',   0, 0],
    ['com.oplus.settings',        'minSystem',    300000,   257,   0, 0],
    ['com.tencent.mm',            'lcdon',        800000,   257,   0, 0],
    ['com.tencent.mobileqq',      'lcdon',        800000,   257,   0, 0],
    ['com.tencent.tim',           'lcdon',        700000,   257,   0, 0],
    ['com.tencent.qqlive',        'lcdoff',       600000,   257,   0, 1],
    ['com.taobao.taobao',         'lcdoff',       600000,   257,   0, 0],
    ['com.tmall.wireless',        'lcdoff',       500000,   257,   0, 0],
    ['com.eg.android.AlipayGphone','lcdon',       500000,   257,   0, 0],
    ['com.jingdong.app.mall',     'lcdoff',       500000,   257,   0, 0],
    ['com.sina.weibo',            'night',        600000,   257,   0, 0],
    ['com.zhihu.android',         'night',        600000,   257,   0, 0],
    ['com.netease.cloudmusic',    'lcdon',        900000,   257,   0, 0],
    ['com.ximalaya.ting.android', 'lcdoff',       '-',      '-',   0, 0],
    ['tv.danmaku.bili',           'lcdon',        700000,   257,   0, 0],
    ['com.ss.android.ugc.aweme',  'lcdon',        700000,   257,   0, 0],
    ['com.ss.android.article.news','lcdoff',      600000,   257,   0, 0],
    ['com.xingin.xhs',            'lcdoff',       600000,   257,   0, 0],
    ['com.smile.gifmaker',        'lcdoff',       600000,   257,   0, 0],
    ['com.tencent.mtt',           'lcdon',        700000,   257,   0, 0],
    ['com.UCMobile',              'lcdon',        700000,   257,   0, 0],
    ['com.baidu.BaiduMap',        'night',        600000,   257,   1, 1],
    ['com.autonavi.minimap',      'night',        600000,   257,   1, 1],
    ['com.tencent.qqmusic',       'lcdon',        900000,   257,   0, 0],
    ['com.spotify.music',         'lcdon',        900000,   257,   0, 0],
    ['com.microsoft.office.officehubrow', 'lcdoffSkipMS', 400000, 257, 0, 0],
    ['com.duokan.reader',         'nightSkipMS',  400000,   257,   0, 0],
    ['com.tencent.qqmail',        'extremeFg',    400000,   257,   0, 0],
    ['com.oplus.browser',         'charging',     400000,   257,   0, 0],
    ['com.heytap.browser',        'fastFreeze',   400000,   257,   0, 0],
    ['com.android.chrome',        'fastFreeze',   400000,   257,   0, 0]
];

/* 真机上是 custom/app_names.conf（人工维护、只覆盖一部分包名）。
 * 这里照着模拟：没收录的包名列表里显示的就是包名本身。 */
var MOCK_NAMES = {
    'com.tencent.mm':           '微信',
    'com.tencent.mobileqq':     'QQ',
    'com.tencent.qqmusic':      'QQ音乐',   // 真机 app_names.conf 第 22 行就有它
    // com.tencent.tim 故意不收录：IM 预置项里留一个没名字的，
    // 顺带验证 IM 列表也会走「回退显示包名」那条路
    'com.taobao.taobao':        '淘宝',
    'com.eg.android.AlipayGphone': '支付宝',
    'tv.danmaku.bili':          '哔哩哔哩',
    'com.netease.cloudmusic':   '网易云音乐',
    // 下面三个只在「添加」列表里出现，用来验证有名字的一支
    'com.ximalaya.ting.android': '喜马拉雅',
    'com.tencent.karaoke':      '全民K歌',
    // 系统应用那个 tab 里唯一有名字的一条，用来验证系统应用也会显示中文名
    'com.coloros.gallery3d':    '相册',
    // MOCK_INSTALLED 里的 com.tencent.mm.plugin.sns / com.duowan.kiwi /
    // com.android.mms 故意不收录，用来验证「没映射就回退显示包名」这条路径
};
function mockName(p) { return MOCK_NAMES[p] || ''; }

/* 设备上「桌面可见」的包（真机 list.sh installed 采到 151 个：用户 134 + 系统 17）。
 *
 * 每条是 [包名, kind]，kind 和设备上的口径一致：u 用户应用 / s 系统应用
 * （真机按 `pm list packages -s` 判，mock 里直接写死）。
 *
 * 前五个刻意选 MOCK_BASE 里已有的，用来验证「添加」列表会把列表里已有的剔除掉。
 * 剔除后用户应用应剩三个：sns / karaoke / duowan。其中 karaoke 有映射名，
 * sns 和 duowan 没收录，走「回退显示包名」那条路。
 *
 * 两个系统应用用来验证 tab 切换：gallery3d 有名字、mms 没名字，
 * 两个都**不在 MOCK_BASE 里**（这点很关键 —— MOCK_BASE 里已经有
 * com.android.settings / systemui 了，拿它们当例子会被 openAdd 按
 * 「已在列表里」剔掉，系统应用那一栏就是空的）。 */
var MOCK_INSTALLED = [
    ['com.tencent.mm',              'u'],   // 与 base 重合，不该出现在「添加」列表里
    ['com.tencent.mobileqq',        'u'],   // 同上
    ['com.eg.android.AlipayGphone', 'u'],   // 同上
    ['com.taobao.taobao',           'u'],   // 同上
    ['com.ximalaya.ting.android',   'u'],   // 同上（这个容易看错：它确实在 base 里）
    ['com.tencent.mm.plugin.sns',   'u'],   // 不在 base，没收录名字
    ['com.tencent.karaoke',         'u'],   // 不在 base，有名字
    ['com.duowan.kiwi',             'u'],   // 不在 base，没收录名字
    ['com.coloros.gallery3d',       's'],   // 不在 base，有名字
    ['com.android.mms',             's']    // 不在 base，没收录名字
];

/* 优化版 base 里的 <imPkg> 预置项（真机上是 8 条，这里 4 条够演示了）。
 * 前两个和 MOCK_BASE 重合，方便看「预置」和「你加的」两种徽标。 */
var MOCK_IM_BASE = [
    'com.tencent.mm',
    'com.tencent.mobileqq',
    'com.tencent.tim',
    'com.tencent.qqmusic'
];

/* 参数页的 fixture：标签|属性|中文名|单位|下限|上限|分组|说明|base 默认值。
 *
 * 前 8 列必须和 lib.sh 的 params_table() 一字不差（那是真机上 list.sh params
 * 输出的来源），第 9 列是 base 里的默认值 —— 真机上那一列是从
 * sys_elsa_config_list.xml 现读的，mock 里直接写死成同样的数值。
 *
 * 顺序也照着清单来：前端靠「分组变了就插标题」渲染，顺序变了分组标题的位置
 * 就跟着变，测试里的断言也就跟着变。 */
var MOCK_PARAMS = [
    ['recentTime', 'value', '最近使用判定时间', '毫秒', 0, 3600000, '冻结延迟', '多久之内用过的应用算「最近使用」。', 15000],
    ['normal', 'RToM', '普通应用 R→M 时间', '毫秒', 0, 3600000, '冻结延迟', '普通应用切到后台后，多久从运行态转入维护态。', 5000],
    ['normal', 'MToF', '普通应用 M→F 时间', '毫秒', 0, 3600000, '冻结延迟', '普通应用在维护态停留多久后正式冻结。', 3000],
    ['autoStart', 'RToM', '自启动应用 R→M 时间', '毫秒', 0, 3600000, '冻结延迟', '带自启动的应用转入维护态的时间。', 8000],
    ['autoStart', 'MToF', '自启动应用 M→F 时间', '毫秒', 0, 3600000, '冻结延迟', '带自启动的应用正式冻结前停留多久。', 4000],
    ['lcdOnConfig', 'RToM', '亮屏 R→M 时间', '毫秒', 0, 3600000, '冻结延迟', '亮屏时应用转入维护态的时间。', 20000],
    ['lcdOnConfig', 'MToF', '亮屏 M→F 时间', '毫秒', 0, 3600000, '冻结延迟', '亮屏时应用正式冻结前停留多久。', 10000],
    ['lcdOffConfig', 'ffTotal', '熄屏快速冻结数量', '个', 0, 200, '屏幕与清理', '熄屏后单轮最多快速冻结多少个应用。', 8],
    ['lcdOffConfig', 'ffInterval', '快速冻结间隔', '毫秒', 0, 3600000, '屏幕与清理', '熄屏后连续两轮快速冻结之间的间隔。', 10000],
    ['lcdOffConfig', 'interval', '熄屏检查间隔', '毫秒', 0, 3600000, '屏幕与清理', '熄屏后多久扫描一次可冻结的应用。', 40000],
    ['trafficConfig', 'speed', '网速豁免阈值', 'KB/s', 0, 1000000, '屏幕与清理', '后台应用的传输速度超过此值时暂不冻结它。', 50],
    ['trafficConfig', 'trafficUnfreezeTime', '网速豁免持续时间', '毫秒', 0, 3600000, '屏幕与清理', '检测到网速活跃后，豁免冻结持续多久。', 120000]
];

var MockShell = {
    mountFail: false,
    state: 'enabled',
    rules: {},          // pkg -> {inherit, quota, bgMode, net, gps, enabled}
    order: [],
    imRules: {},        // pkg -> 0|1，模拟 custom/im.conf
    imOrder: [],
    hidden: {},         // pkg -> 1，模拟 custom/hidden.conf
    params: {},         // '标签|属性' -> 值，模拟 custom/params.conf
    mode: 'balanced',   // 模拟 custom/mode.conf —— 出厂就是均衡

    // 模拟 custom/ 下 5 个可写 conf 的**原文**（含注释头）。导出/导入搬的是
    // 文本，mock 里就得真存文本 —— 只存解析后的结构，「导出会不会把注释
    // 也带走」那类断言就成了假绿（_backupText 要剔的正是这里这几行）。
    cfgFiles: {
        'rules.conf':  '# 白名单覆盖（包名|inherit|quota|bgMode|net|gps|启用）\n# 一行一条，空行和 # 开头的行会被忽略\n',
        'im.conf':     '# IM 列表覆盖（包名|0|1）\n',
        'hidden.conf': '# 屏蔽 base 预设块的名单，每行一个包名\n',
        'params.conf': '# 全局参数覆盖（标签|属性|值）\n',
        'mode.conf':   '# 预设档位：conservative / balanced / aggressive / custom\nbalanced\n'
    },
    lastExport: '',         // 最近一次导出的 JSON 文本，--file / --newest 用
    lastExportPath: '',

    log: [
        '[2026-09-18 19:40:02] APPLY[bind]: state=enabled → ' + RUNTIME,
        '[2026-09-18 19:40:02] OK: 已生效 ' + RUNTIME + '（bind）',
        '[2026-09-18 19:41:10] SET_RULE: com.tencent.mm|lcdon|800000|257|0|0|1',
        '[2026-09-18 19:41:11] OK: 已生成 runtime/merged.xml（base 169 块 → merged 169 块）'
    ],

    /* 极简命令解析：只认前端会发的那几条 */
    /* 极简命令解析：只认前端会发的那几条。
     *
     * 5.3 把 19 个子脚本并成了 9 个，命令从「脚本名决定动作」变成
     * 「脚本名 + 子命令」两层，所以这里全部按 `名字 + 子命令` 匹配，
     * 并且**必须锚定路径分隔符**：script() 生成的是 `sh '<BINDIR>xxx.sh'`，
     * BINDIR 以 / 结尾，脚本名前永远有个 /。不锚定的话 list.sh 的 im
     * 会撞上别的东西，rule.sh 的 set 会撞上 reset —— 现在撞不上不代表
     * 以后加个子命令还撞不上。
     *
     * 子命令之间也有顺序要求：
     *   · config.sh import 的 --newest / --file 本身也长得像「一个参数」，
     *     先匹配裸 base64 那条会把选项名当载荷收下。
     *   · rule.sh 的 imdel 要在 im 前面 —— im 那条要求 im 后面紧跟空白，
     *     严格说 imdel 撞不上，但别指望这个巧合。
     */
    exec: function (cmd) {
        var c = cmd.replace(/'/g, '');          // mock 里不需要真转义
        var m;

        if ((m = c.match(/(^|\/)info\.sh\s+status/)))  return this._status();
        if ((m = c.match(/(^|\/)info\.sh\s+log/)))
            return { errno: 0, stdout: this.log.slice().reverse().join('\n') + '\n', stderr: '' };

        if ((m = c.match(/(^|\/)list\.sh\s+installed/))) return this._installed();
        if ((m = c.match(/(^|\/)list\.sh\s+apps/)))      return this._list();
        if ((m = c.match(/(^|\/)list\.sh\s+im/)))        return this._imList();
        if ((m = c.match(/(^|\/)list\.sh\s+params/)))    return this._params();

        if ((m = c.match(/(^|\/)set\.sh\s+param\s+(\S+)\s+(\S+)\s+(\S+)/)))
            return this._paramSet(m[2], m[3], m[4]);
        if ((m = c.match(/(^|\/)set\.sh\s+mode\s+(\S+)/)))   return this._modeSet(m[2]);
        if ((m = c.match(/(^|\/)set\.sh\s+switch\s+(\S+)/))) return this._switch(m[2]);

        if ((m = c.match(/(^|\/)rule\.sh\s+set\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)/)))
            return this._set(m[2], m[3], m[4], m[5], m[6], m[7], m[8]);
        if ((m = c.match(/(^|\/)rule\.sh\s+del\s+(\S+)/)))   return this._del(m[2]);
        if ((m = c.match(/(^|\/)rule\.sh\s+imdel\s+(\S+)/))) return this._imDel(m[2]);
        if ((m = c.match(/(^|\/)rule\.sh\s+im\s+(\S+)\s+(\S+)/)))  return this._imSet(m[2], m[3]);
        if ((m = c.match(/(^|\/)rule\.sh\s+hide\s+(\S+)\s+(\S+)/))) return this._hide(m[2], m[3]);
        if ((m = c.match(/(^|\/)rule\.sh\s+clear/)))         return this._clear();

        if ((m = c.match(/(^|\/)config\.sh\s+export/)))             return this._exportConfig(c.indexOf('--b64') >= 0);
        if ((m = c.match(/(^|\/)config\.sh\s+import\s+--newest/)))  return this._newestConfig();
        if ((m = c.match(/(^|\/)config\.sh\s+import\s+--file\s+(\S+)/))) return this._importConfigFile(m[2]);
        if ((m = c.match(/(^|\/)config\.sh\s+import\s+(\S+)/)))     return this._importConfig(m[2]);

        if (c.indexOf('apply.sh') >= 0)      return this._apply();
        if (c.indexOf('info.sh log') >= 0)        return { errno: 0, stdout: this.log.slice().reverse().join('\n') + '\n', stderr: '' };
        if (c.indexOf('detect_manager.sh') >= 0)
            return { errno: 0, stdout: 'class=kernelsu;name=kernelsu;ver=4.0.0;bin=/data/adb/ksud;pkg=me.weishu.kernelsu\n', stderr: '' };
        if (/^reboot/.test(c))               return { errno: 0, stdout: '', stderr: '' };
        // 关于页的「加入交流群」。真机上由系统浏览器接管，mock 里只回显一行，
        // 免得预览时每次都弹「打开失败」——mock 里根本没有 am。
        if (/^am start/.test(c))             return { errno: 0, stdout: 'Starting: Intent { act=android.intent.action.VIEW }\n', stderr: '' };

        return { errno: 127, stdout: '', stderr: 'MockShell: 未实现的命令 ' + c };
    },

    _ok: function (s) { return { errno: 0, stdout: (s || '') + '\n', stderr: '' }; },
    _err: function (s) { return { errno: 1, stdout: '', stderr: s + '\n' }; },

    _status: function () {
        var src = (this.state === 'enabled') ? RUNTIME : OFFICIAL;
        var cc = 0;
        for (var i = 0; i < this.order.length; i++) {
            if (this.rules[this.order[i]].enabled === 1) cc++;
        }
        // 真机上这两个数来自 cgroup.freeze 的实时统计，mock 造不出来，
        // 固定给一组像样的值（冻结 17 / 运行 40）让前端逻辑跑通。
        var frozen = 17, running = 40;
        // 冻结明细（frozenList）也要造一份，否则首页那张卡展开是空的。
        // 取前 17 个 base 包名和 frozenCount 对齐；类型以 V2 为主，
        // 夹一个 V1 / 一个 KILL，三种徽标在预览里都能看到。
        var fl = [];
        for (var fi = 0; fi < MOCK_BASE.length && fl.length < frozen; fi++) {
            var ft = (fi === 3) ? 'V1' : (fi === 9 ? 'KILL' : 'V2');
            fl.push(MOCK_BASE[fi][0] + ':' + ft);
        }
        // 与 info.sh status 生产格式一致：key=value;... 一行，不带引号/花括号/换行
        var txt =
            'state=' + this.state +
            ';mountSource=' + src +
            ';customCount=' + cc +
            ';appTotal=' + this._all().length +
            ';tuneMode=' + this.mode +
            ';baseExists=1;officialExists=1;runtimeExists=1;targetExists=1' +
            ';frozenCount=' + frozen + ';runningCount=' + running +
            ';frozenScan=' + this._all().length + ';frozenList=' + fl.join('/') + '\n';
        return this._ok(txt);
    },

    /* 返回和 list.sh apps 一致的 10 字段行（第 9 是应用名，第 10 是 hidden） */
    _all: function () {
        var rows = [];
        for (var i = 0; i < MOCK_BASE.length; i++) {
            var b = MOCK_BASE[i];
            var pkg = b[0];
            var hid = this.hidden[pkg] ? 1 : 0;
            if (this.rules[pkg]) {
                var r = this.rules[pkg];
                rows.push([pkg, r.inherit, r.quota, r.bgMode, r.net, r.gps, 1, r.enabled, mockName(pkg), hid]);
            } else {
                rows.push([pkg, b[1], b[2] === '-' ? '-' : String(b[2]), b[3] === '-' ? '-' : String(b[3]), b[4], b[5], 0, 1, mockName(pkg), hid]);
            }
        }
        // 只存在于 rules 的 App
        for (var k = 0; k < this.order.length; k++) {
            var p = this.order[k];
            var found = false;
            for (var j = 0; j < MOCK_BASE.length; j++) if (MOCK_BASE[j][0] === p) { found = true; break; }
            if (found) continue;
            var rr = this.rules[p];
            rows.push([p, rr.inherit, rr.quota, rr.bgMode, rr.net, rr.gps, 1, rr.enabled, mockName(p), 0]);
        }
        return rows;
    },

    /* 和 list.sh im 一致的 5 字段行：pkg|state|isCustom|appName|inBase。
     * 顺序也一样：先 base 预置的（保持原序），再补只存在于 im.conf 的。 */
    _imList: function () {
        var out = [], seen = {}, i, p;
        for (i = 0; i < MOCK_IM_BASE.length; i++) {
            p = MOCK_IM_BASE[i];
            seen[p] = 1;
            if (p in this.imRules) out.push(p + '|' + this.imRules[p] + '|1|' + mockName(p) + '|1');
            else                   out.push(p + '|1|0|' + mockName(p) + '|1');
        }
        for (i = 0; i < this.imOrder.length; i++) {
            p = this.imOrder[i];
            if (seen[p]) continue;
            out.push(p + '|' + this.imRules[p] + '|1|' + mockName(p) + '|0');
        }
        return this._ok(out.join(';') + ';');
    },

    /* 和 list.sh params 一致的 11 字段行：
     *   标签|属性|中文名|单位|下限|上限|分组|说明|当前值|默认值|是否被覆盖
     * 一字不差地照抄真机格式，前端走的才是和真机同一条解析路径
     * （和 _status / _list 一个道理）。 */
    _params: function () {
        var out = '';
        for (var i = 0; i < MOCK_PARAMS.length; i++) {
            var m = MOCK_PARAMS[i];
            var k = m[0] + '|' + m[1];
            var ov = (k in this.params) ? this.params[k] : '';
            var cur = (ov !== '') ? ov : String(m[8]);
            out += m[0] + '|' + m[1] + '|' + m[2] + '|' + m[3] + '|' + m[4] + '|' + m[5] +
                   '|' + m[6] + '|' + m[7] + '|' + cur + '|' + m[8] + '|' +
                   (ov !== '' ? 1 : 0) + ';';
        }
        return this._ok(out);
    },

    _paramSet: function (tag, attr, val) {
        var k = tag + '|' + attr, known = false, i;
        for (i = 0; i < MOCK_PARAMS.length; i++) {
            if (MOCK_PARAMS[i][0] === tag && MOCK_PARAMS[i][1] === attr) { known = true; break; }
        }
        // 真机的 set.sh param 拿 params_table() 做白名单校验，mock 也得拦 ——
        // 否则测试里标签写错是绿的，上真机直接失败
        if (!known) return this._err('ERR: 未知参数: ' + k);

        if (val === '-') {
            delete this.params[k];
            this.log.push('[' + nowStr() + '] SET_PARAM: ' + k + ' 恢复默认');
            return this._ok('OK: 已恢复默认: ' + k);
        }
        if (!/^[0-9]+$/.test(val)) return this._err('ERR: 非法值: ' + val);

        this.params[k] = val;
        this.log.push('[' + nowStr() + '] SET_PARAM: ' + k + '|' + val);
        return this._ok('OK: 已设置参数: ' + k + '|' + val);
    },

    /* 和 list.sh installed 一致的 3 字段行：pkg|appName|kind。
     *
     * 真机脚本列的是**所有桌面可见的 App**（实测 151 个），不预先剔掉 base 里
     * 已有的 —— 这个减法统一由前端 openAdd() 做，因为「已在列表里」的判定
     * 两个页面不一样：自定义页看 S.apps，IM 页看 S.im。
     * mock 必须照做，否则 IM 页会加不了任何已在墓碑列表里的 App（比如抖音）。
     *
     * 真机上应用名来自两层（custom/app_names.conf → 桌面 provider），mock 里
     * 不还原这个分层，直接给合并后的结果。 */
    _installed: function () {
        var out = [];
        for (var j = 0; j < MOCK_INSTALLED.length; j++) {
            var e = MOCK_INSTALLED[j];
            out.push(e[0] + '|' + mockName(e[0]) + '|' + e[1]);
        }
        return this._ok(out.join(';') + ';');
    },

    _list: function () {
        var rows = this._all(), out = [];
        for (var i = 0; i < rows.length; i++) out.push(rows[i].join('|'));
        // 真机的 list.sh apps 输出「一整行」、记录用 ";" 连接（见脚本头注释），
        // Mock 跟着照做，这样走的就是和真机同一条解析路径。
        return this._ok(out.join(';') + ';');
    },

    _apply: function () {
        if (this.mountFail) {
            return this._err('ERR: 生效复查失败（bind）: 期望 ' + RUNTIME + ', 实际 （未生效）');
        }
        this.log.push('[' + nowStr() + '] OK: 已生成 runtime/merged.xml（base 169 块 → merged ' + this._all().length + ' 块）');
        return this._ok('OK: 已生效 ' + ((this.state === 'enabled') ? RUNTIME : OFFICIAL) + '（bind）');
    },

    _set: function (pkg, inh, quota, bm, net, gps, en) {
        if (!PKG_RE.test(pkg) || pkg.indexOf('.') < 0) return this._err('ERR: 非法包名: ' + pkg);
        if (INHERITS.indexOf(inh) < 0) return this._err('ERR: 非法 inherit: ' + inh);
        if (quota !== '-' && !/^[0-9]+$/.test(quota)) return this._err('ERR: 非法 quota: ' + quota);
        if (bm !== '-' && !/^[0-9]+$/.test(bm)) return this._err('ERR: 非法 bgMode: ' + bm);
        if (!(this.rules[pkg])) this.order.push(pkg);
        // 数字字段统一转成 number：命令参数是字符串，不转的话后面 === 1 会判错
        this.rules[pkg] = {
            inherit: inh, quota: quota, bgMode: bm,
            net: Number(net), gps: Number(gps), enabled: Number(en)
        };
        this.log.push('[' + nowStr() + '] SET_RULE: ' + pkg + '|' + inh + '|' + quota + '|' + bm + '|' + net + '|' + gps + '|' + en);
        return this._ok('OK: 已设置规则: ' + pkg + '|' + inh + '|' + quota + '|' + bm + '|' + net + '|' + gps + '|' + en);
    },

    _del: function (pkg) {
        if (!this.rules[pkg]) return this._ok('OK: 规则不存在（' + pkg + '），无需删除');
        delete this.rules[pkg];
        var o = [];
        for (var i = 0; i < this.order.length; i++) if (this.order[i] !== pkg) o.push(this.order[i]);
        this.order = o;
        this.log.push('[' + nowStr() + '] DEL_RULE: ' + pkg);
        return this._ok('OK: 已删除规则: ' + pkg);
    },

    _clear: function () {
        this.rules = {};
        this.order = [];
        // hidden.conf 也归 rule.sh clear 管，mock 必须跟着清 ——
        // 否则测试里「清空后被移除的预设项复原」永远是绿的。
        this.hidden = {};
        // params.conf 是同一个道理：rule.sh clear 会把它复位成只剩注释。
        // mock 不同步清的话，「清空后参数回到默认」这条测试也是假绿的。
        this.params = {};
        // mode.conf 是第三处：rule.sh clear 也会把档位复位成 balanced
        // （不然会留下「档位=激进、参数=空」这种自相矛盾的状态）。
        this.mode = 'balanced';
        this.log.push('[' + nowStr() + '] CLEAR_RULES');
        return this._ok('OK: 已清空所有自定义规则');
    },

    /* ---- 配置备份：模拟 config.sh export / config.sh import ---- */

    /* 输出格式和真脚本一致：stdout 恰好一行 key=value;...。
     * 不带 --b64 就只回 path 和 bytes，**不回 toolarge** —— 那一位的语义是
     * 「要过 b64 但太大了」，mock 里没有 96KB 这个上限，所以它永远不出现。
     * （前端唯一的调用点永远带 --b64，这条分支只给手工调试用。） */
    _exportConfig: function (withB64) {
        var f = {}, i, k;
        for (i = 0; i < CFG_KEYS_SHOWN.length; i++) {
            k = CFG_KEYS_SHOWN[i];
            f[k] = this._backupText(this.cfgFiles[k]);
        }
        var text = JSON.stringify({
            app: 'onetomb_ballast', version: 1,
            exportedAt: nowStr(), mode: this.mode, files: f
        }, null, 2);
        this.lastExport = text;
        this.lastExportPath = '/sdcard/Download/OFreezer_config_20260101_120000.json';
        // bytes 是 UTF-8 字节数：conf 里全是中文，用 JS 的 string.length
        // 会少算一大截，和真脚本的 wc -c 对不上。
        var bytes = unescape(encodeURIComponent(text)).length;
        if (!withB64) {
            return this._ok('path=' + this.lastExportPath + ';bytes=' + bytes);
        }
        return this._ok('path=' + this.lastExportPath + ';bytes=' + bytes + ';b64=' + b64enc(text));
    },

    /* 备份里的 conf 正文 —— config.sh export 的 awk 有一句
     * `/^[ \t]*#/ { next }`，注释行整行进不来。mock 不跟着剔的话，
     * 「导出后备份里不该有注释」这条断言在 mock 里是绿的、到真机才红，
     * 而 mock 存在的意义恰好是提前拦住这类偏差。
     * 空行**保留**：真脚本那边也没剔，值语义上两边读法都跳过它。 */
    _backupText: function (text) {
        if (typeof text !== 'string' || text === '') return '';
        var ls = text.split('\n'), out = [], i;
        // 文件以换行结尾时 split 会多给一个空串，那不是一行 —— awk 也不会
        // 为它产生记录。不剔掉的话备份末尾会凭空多一个空行。
        if (ls[ls.length - 1] === '') ls.pop();
        for (i = 0; i < ls.length; i++) {
            if (/^[ \t]*#/.test(ls[i])) continue;
            out.push(ls[i]);
        }
        // 每条记录后面都补一个 \n，和 awk 的 `BUF[k] = BUF[k] $0 "\n"` 一致：
        // 真脚本产出的值**总是**以换行结尾（哪怕原文件末尾没有）。
        return out.length ? out.join('\n') + '\n' : '';
    },

    _newestConfig: function () {
        if (!this.lastExport) return this._err('ERR: 找不到任何备份文件');
        return this._ok('path=' + this.lastExportPath);
    },

    _importConfigFile: function (p) {
        // mock 里只有「最近一次导出」这一份是存在的
        if (!this.lastExport) return this._err('ERR: 文件不存在: ' + p);
        return this._applyCfgText(this.lastExport);
    },

    _importConfig: function (b64) {
        // 留一份原样的载荷，好让 harness 断言「前端发出去的 base64 解回来
        // 和原文一模一样」—— 中文注释在 btoa/atob 上是真会炸的，
        // 只断言导入成功看不出这一点（导入失败也是红，但看不出为什么）。
        this.lastImportB64 = b64;
        var text;
        try { text = b64dec(b64); } catch (e) { return this._err('ERR: base64 解码后不是有效内容'); }
        return this._applyCfgText(text);
    },

    /* 校验顺序和 bin/config.sh import 对齐（app → version → 5 个键一个不少），
     * 免得 mock 里过的用例到真机才炸。缺键**报错**而不是跳过：跳过会让一份
     * 截断的 JSON 静默导入一半，而缺键只可能来自文件损坏或手改。 */
    _applyCfgText: function (text) {
        var doc;
        try { doc = JSON.parse(text); } catch (e) { return this._err('ERR: 不是合法的 JSON'); }
        if (!doc || typeof doc !== 'object')  return this._err('ERR: 备份内容不是一个对象');
        if (doc.app !== 'onetomb_ballast') return this._err('ERR: 这不是本模块的配置备份');
        if (String(doc.version) !== '1')      return this._err('ERR: 备份的 version 不认识: ' + doc.version);
        if (!doc.files || typeof doc.files !== 'object') return this._err('ERR: 备份里没有 files 段');

        var i, k, want = [];
        for (i = 0; i < CFG_KEYS_SHOWN.length; i++) {
            k = CFG_KEYS_SHOWN[i];
            if (typeof doc.files[k] !== 'string') want.push(k);
        }
        if (want.length) return this._err('ERR: 备份里缺少 ' + want.join('、'));

        for (i = 0; i < CFG_KEYS_SHOWN.length; i++) {
            this.cfgFiles[CFG_KEYS_SHOWN[i]] = doc.files[CFG_KEYS_SHOWN[i]];
        }
        this._rebuildFromCfg();
        this.log.push('[' + nowStr() + '] IMPORT_CONFIG: 5 项配置');
        return this._ok('OK: 已导入 5 项配置（档位 ' + this.mode + '），' +
                        '导入前的配置备份在 /data/local/tmp/ofz_config_prev');
    },

    /* 把 conf 原文重新解析回内存状态。不重建的话，导入之后界面上什么都看不到
     * 变化，「导入后白名单真的变了」这类断言就是假绿的。 */
    _rebuildFromCfg: function () {
        var ls, t, i, f;

        this.rules = {}; this.order = []; this.hidden = {};
        this.imRules = {}; this.imOrder = []; this.params = {};

        ls = String(this.cfgFiles['rules.conf'] || '').split('\n');
        for (i = 0; i < ls.length; i++) {
            t = docLine(ls[i]); if (!t) continue;
            f = t.split('|');
            if (f.length < 7 || !PKG_RE.test(f[0]) || INHERITS.indexOf(f[1]) < 0) continue;
            this.rules[f[0]] = { inherit: f[1], quota: f[2], bgMode: f[3],
                                 net: Number(f[4]), gps: Number(f[5]), enabled: Number(f[6]) };
            this.order.push(f[0]);
        }
        ls = String(this.cfgFiles['im.conf'] || '').split('\n');
        for (i = 0; i < ls.length; i++) {
            t = docLine(ls[i]); if (!t) continue;
            f = t.split('|');
            if (f.length < 2 || !PKG_RE.test(f[0]) || f[0].indexOf('.') < 0) continue;
            this.imRules[f[0]] = Number(f[1]) ? 1 : 0;
            this.imOrder.push(f[0]);
        }
        ls = String(this.cfgFiles['hidden.conf'] || '').split('\n');
        for (i = 0; i < ls.length; i++) {
            t = docLine(ls[i]); if (!t) continue;
            if (PKG_RE.test(t) && t.indexOf('.') >= 0) this.hidden[t] = 1;
        }
        ls = String(this.cfgFiles['params.conf'] || '').split('\n');
        for (i = 0; i < ls.length; i++) {
            t = docLine(ls[i]); if (!t) continue;
            f = t.split('|');
            if (f.length >= 3) this.params[f[0] + '|' + f[1]] = f[2];
        }
        var m = modeFromConfText(this.cfgFiles['mode.conf']);
        if (TUNE_MODES.indexOf(m) >= 0) this.mode = m;
    },

    /* 模拟 set.sh mode。规则和 bin/set.sh mode 一一对应：
     *   custom       只改档位，params 一个字不动
     *   balanced     params 清空 = 12 项全部回 base 默认
     *   保守 / 激进  params 整组重写成 12 行
     *
     * 数值照 lib.sh 的 mode_table() 复现（×1.5 / ÷2，ffTotal 和 speed 用绝对值）。
     * 断言一般只关心"发了哪一档、params 有没有被整组换掉"，
     * 但 mock 算得对才敢写「切到保守后 12 项都变成已改」这类用例。 */
    _modeSet: function (mode) {
        if (TUNE_MODES.indexOf(mode) < 0)
            return this._err('ERR: 用法: set.sh mode conservative|balanced|aggressive|custom');

        var old = this.mode;
        if (old === mode) return this._ok('OK: 已是 ' + mode);

        // 真机那边 set.sh mode 自己会调 apply.sh，挂了就把两个 conf 一起还原。
        // mock 照着来：挂载失败时 mode 和 params **都不动** —— 要是这里改了、
        // 真机不改，测试里「切档失败后参数没被改」那条就是假绿的。
        if (this.mountFail)
            return this._err('ERR: 切换到 ' + mode + ' 失败，已回滚到 ' + old);

        if (mode === 'balanced') {
            this.params = {};
        } else if (mode !== 'custom') {
            var pct = (mode === 'conservative') ? 150 : 50;
            this.params = {};
            for (var i = 0; i < MOCK_PARAMS.length; i++) {
                var m = MOCK_PARAMS[i], k = m[0] + '|' + m[1];
                if (k === 'lcdOffConfig|ffTotal')
                    this.params[k] = String(mode === 'conservative' ? 6 : 10);
                else if (k === 'trafficConfig|speed')
                    this.params[k] = String(mode === 'conservative' ? 75 : 25);
                else
                    this.params[k] = String(Math.round(m[8] * pct / 100));
            }
        }
        // custom：params 保持原样，用户从当前这组值接着调

        this.mode = mode;
        this.log.push('[' + nowStr() + '] MODE: ' + old + ' → ' + mode);
        return this._ok('OK: 已切换到 ' + mode);
    },

    _imSet: function (pkg, st) {
        if (!PKG_RE.test(pkg) || pkg.indexOf('.') < 0) return this._err('ERR: 非法包名: ' + pkg);
        if (st !== '0' && st !== '1') return this._err('ERR: 非法状态: ' + st);
        if (!(pkg in this.imRules)) this.imOrder.push(pkg);
        this.imRules[pkg] = Number(st);
        this.log.push('[' + nowStr() + '] SET_IM: ' + pkg + '|' + st);
        return this._ok('OK: ' + (st === '1' ? '已加入 IM 列表: ' : '已移出 IM 列表: ') + pkg);
    },

    _imDel: function (pkg) {
        if (!(pkg in this.imRules)) return this._ok('OK: 没有自定义 IM 设置（' + pkg + '），无需删除');
        delete this.imRules[pkg];
        var o = [];
        for (var i = 0; i < this.imOrder.length; i++) if (this.imOrder[i] !== pkg) o.push(this.imOrder[i]);
        this.imOrder = o;
        this.log.push('[' + nowStr() + '] DEL_IM: ' + pkg);
        return this._ok('OK: 已撤销 IM 设置: ' + pkg);
    },

    _hide: function (pkg, st) {
        if (!PKG_RE.test(pkg) || pkg.indexOf('.') < 0) return this._err('ERR: 非法包名: ' + pkg);
        if (st === '1') {
            if (!this.hidden[pkg]) {
                this.hidden[pkg] = 1;
                this.log.push('[' + nowStr() + '] HIDE_APP: ' + pkg + '|1');
            }
            return this._ok('OK: 已屏蔽预设项: ' + pkg);
        }
        if (!this.hidden[pkg]) return this._ok('OK: 预设项 ' + pkg + ' 本来就没被屏蔽，无需恢复');
        delete this.hidden[pkg];
        this.log.push('[' + nowStr() + '] HIDE_APP: ' + pkg + '|0');
        return this._ok('OK: 已恢复预设项: ' + pkg);
    },

    _switch: function (mode) {
        if (mode !== 'enabled' && mode !== 'disabled') return this._err('ERR: 用法: set.sh switch enabled|disabled');
        var old = this.state;
        this.state = mode;
        this.log.push('[' + nowStr() + '] SWITCH: ' + old + ' → ' + mode);
        return this._ok('OK: 已切换到 ' + mode);
    }
};

/* ============================================================
 * 十五、启动
 * ============================================================ */

/* 识别 root 管理器。关于页不再显示它了，但检测结果仍写进操作日志，
 * 出问题时那行「运行环境：SukiSU Ultra 4.1.3」是很有用的现场信息。
 * 失败静默，不打扰用户。 */
function loadManager() {
    if (MOCK) return;
    API.manager().then(function (m) {
        S.manager = m;
        if (m && m.name && m.name !== 'unknown') opLog('运行环境：' + managerLabel(m));
    }, function () { /* 拿不到就不记，不是错误 */ });
}

function boot() {
    // 档位不用在这里读 —— 它跟着 refresh() 里的 info.sh status 一起回来
    // （S.tuneMode = st.tuneMode），而 refresh() 在下面。
    bind();
    renderOpLog();

    if (MOCK) {
        document.body.className = 'mock-mode';
        opLog('未检测到 shell 接口，已进入 Mock 预览模式');
    } else {
        opLog('WebUI 加载完成（接口：' + SHELL.name + '）');
    }

    // 管理器识别只影响「关于」页的显示，单独发，不拖累主刷新流程。
    loadManager();

    setBusy(true, '加载中...');
    refresh().then(function () {
        setBusy(false);
        go('home');
        scheduleRefresh();
    }, function () {
        setBusy(false);
        go('home');
        scheduleRefresh();
    });
}

/* 兜底：任何未捕获的 JS 错误都直接画在页面上。
 * 之前漏了一个不存在的 DOM id，导致 refresh() 整条链断掉、界面只剩「状态未知」，
 * 而用户看不到任何原因。现在这类错误会立刻显形。 */
function showJsError(msg) {
    var el = document.getElementById('jsError');
    if (!el) return;
    el.textContent = '⚠ WebUI 脚本错误：' + msg;
    el.className = 'jserror show';
}

window.addEventListener('error', function (ev) {
    showJsError((ev && ev.message ? ev.message : '未知错误') +
                (ev && ev.lineno ? '（第 ' + ev.lineno + ' 行）' : ''));
});

window.addEventListener('unhandledrejection', function (ev) {
    var r = ev && ev.reason;
    showJsError((r && r.message) ? r.message : String(r));
});

// 暴露给控制台调试用
window.OFreezer = { S: S, API: API, exec: wrapExec, mock: MockShell, refresh: refresh };

if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
} else {
    boot();
}

})();
