#!/system/bin/sh
# list.sh - 所有「列表类」只读查询的入口
#
# 用法:
#   list.sh apps [--lines]        每个 App 的当前策略（10 字段）
#   list.sh installed [--lines]   设备上桌面可见的 App（3 字段）
#   list.sh im [--lines]          IM 列表（5 字段）
#   list.sh params [--lines]      12 项全局参数的当前值/默认值（11 字段）
#
# 四条都是**只读**：base 与 custom/ 下那几个文件一个字都不改。
#
# 输出格式统一是「一整行，记录之间用 ;，字段之间用 |」。原因见 info.sh 的
# 头注释 —— 部分 root 管理器的 WebUI shell 桥接只回传 stdout 的最后一行，
# 多行输出到前端就只剩最后一条。--lines 是给 adb 调试用的，走桥接时不要带。
#
# 字段里不可能出现 ";"：包名限 [a-zA-Z0-9._]，名称里有 | 或 ; 的整条被丢弃，
# 其余字段限数字 / '-'，所以分隔符无歧义。前端 splitRecords 会丢掉末尾的空记录。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

_cmd=$1
[ $# -gt 0 ] && shift

case "$_cmd" in

# ============================================================ apps
apps)
# list.sh apps - 列出所有 App 的当前策略（前端自定义页数据源）
#
# 输出每行 10 个字段，用 | 分隔：
#   pkg|inherit|quota|bgMode|net|gps|isCustom|enabled|appName|hidden
#
#   appName 来自 custom/app_names.conf 的映射，没收录时是空串（前端回退显示
#   包名本身）。追加在末尾，只看前 8 列的老前端照常工作。
#
#   hidden=1 : 该包在 custom/hidden.conf 里 —— 生成 merged.xml 时它整个
#   <SysBlackApp> 块都不会输出（界面上的「移除预设项」）。注意这时上面那些
#   策略字段仍然照原样输出（base 原值或 rules 的值），因为 hidden.conf 只影响
#   生成时是否输出这个块，不改变它原本是什么。前端应把这种行标成「已移除」。
#
#   isCustom=0 : 该行策略来自优化版 base（enabled 恒为 1）
#   isCustom=1 : 该行策略来自 custom/rules.conf（enabled 为规则里的值）
#   quota / bgMode 为 "-" 表示不含该属性。base 里有 12 个块无 quota 属性、
#   2 个块是 bgMode=""，后者一并归一化成 "-"。
#   enabled=0 的规则：策略字段仍输出规则里保存的值（便于前端回填编辑），
#   但它当前不生效，前端应标注"已停用"。
#
#   顺序：先 base 中的 <SysBlackApp>（保持文件顺序），再追加只存在于 rules 的 App
#
# 注意：base 里被 <!-- --> 注释掉的块（com.heytap.cloud）不参与统计，
#       开标签正则锚定行首即可自然排除。
#
# 用法: list.sh apps [--lines]
#   缺省：把上面那些行压成「一整行」，记录之间用 ";" 连接。原因是部分 root
#         管理器的 WebUI shell 桥接只回传 stdout 的最后一行（见 info.sh），
#         多行输出到前端会只剩最后一条 App。字段里不可能出现 ";"（包名限
#         [a-zA-Z0-9._]，其余字段限数字/'-'），所以这个分隔符无歧义。
#   --lines：经典多行输出，给 adb 调试和 info.sh 数行数用。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

# 变量名不能叫 LINES：mksh 把 LINES 当保留变量（终端高度）在用，
# 赋值会被 shell 悄悄覆盖掉（实测赋 1 之后读出来是 24）。COLUMNS 同理。
MULTILINE=0
for _a in "$@"; do
    case "$_a" in --lines) MULTILINE=1 ;; esac
done

[ -f "$BASE" ] || die "找不到 base: $BASE"
[ -f "$RULES" ] || : > "$RULES" 2>/dev/null

# awk 结果存进变量，不落临时文件。
#
# 用临时文件 + trap 清理试过，会漏：调用方接一个 `| head -c 200` 时脚本吃
# SIGPIPE，trap 里没列 PIPE，清理不执行，模块根目录就留下 .list_apps.<pid>
# 这样的垃圾文件（实测漏了一个）。命令替换没有这个问题，还少一次磁盘 IO。
# 代价是末尾换行会被 shell 吃掉，下面用 printf 统一补回来。

_out=$(awk -v rules="$RULES" -v names="$NAMES" -v hidden="$HIDDEN" '
function nm(p) { return (p in n_map) ? n_map[p] : "" }

function get_attr(tag, key,   re, m) {
    re = key "=\"[^\"]*\""
    if (match(tag, re)) {
        m = substr(tag, RSTART, RLENGTH)
        return substr(m, length(key) + 3, length(m) - length(key) - 3)
    }
    return ABSENT
}

# 与 lib.sh 的 valid_pkg 同一口径（见 gen_runtime.sh 的同名函数）
function ok_pkg(p) {
    if (p == "") return 0
    if (p !~ /^[a-zA-Z0-9._]+$/) return 0
    if (p !~ /\./) return 0
    if (p ~ /^\./ || p ~ /\.$/ || p ~ /\.\./) return 0
    return 1
}

function emit(   name, inh, q, bm, nt, gp, ic, en) {
    name = get_attr(open, "name")
    if (name == ABSENT || name == "") return
    if (name in r_has) {
        inh = r_inh[name]; q = r_q[name]; bm = r_bm[name]
        nt = r_nt[name];   gp = r_gp[name]
        ic = 1; en = r_en[name]
    } else {
        inh = get_attr(open, "inherit"); if (inh == ABSENT) inh = ""
        q   = get_attr(open, "quota");   if (q   == "") q   = ABSENT
        bm  = get_attr(open, "bgMode");  if (bm  == "") bm  = ABSENT
        nt = hnet; gp = hgps
        ic = 0; en = 1
    }
    seen[name] = 1
    printf "%s|%s|%s|%s|%s|%s|%d|%s|%s|%d\n", name, inh, q, bm, nt, gp, ic, en, nm(name), (name in h_has) ? 1 : 0
}

function flush_rest(   i, p) {
    for (i = 1; i <= rn; i++) {
        p = r_order[i]
        if (p in seen) continue
        printf "%s|%s|%s|%s|%s|%s|1|%s|%s|%d\n", p, r_inh[p], r_q[p], r_bm[p], r_nt[p], r_gp[p], r_en[p], nm(p), (p in h_has) ? 1 : 0
    }
}

BEGIN {
    ABSENT = "-"
    rn = 0

    # 载入 包名→应用名 映射。文件缺失、行格式不对、名称里带分隔符的，
    # 一律忽略并回退显示包名 —— 宁可显示包名，也不显示错的名称。
    while ((getline nl < names) > 0) {
        sub(/\r$/, "", nl)
        if (nl ~ /^[ \t]*#/) continue
        if (nl ~ /^[ \t]*$/) continue
        e = index(nl, "=")
        if (e < 2) continue
        np = substr(nl, 1, e - 1)
        nv = substr(nl, e + 1)
        gsub(/[ \t]/, "", np)
        if (!ok_pkg(np)) continue
        if (nv == "" || nv ~ /[|;]/) continue
        n_map[np] = nv
    }
    close(names)

    while ((getline line < rules) > 0) {
        sub(/\r$/, "", line)
        if (line ~ /^[ \t]*#/) continue
        if (line ~ /^[ \t]*$/) continue
        n = split(line, f, "|")
        if (n != 7) continue
        p = f[1]; gsub(/[ \t]/, "", p)
        if (!ok_pkg(p)) continue
        inh = f[2]; q = f[3]; bm = f[4]; nt = f[5]; gp = f[6]; en = f[7]
        gsub(/[ \t]/, "", inh); gsub(/[ \t]/, "", q);  gsub(/[ \t]/, "", bm)
        gsub(/[ \t]/, "", nt);  gsub(/[ \t]/, "", gp); gsub(/[ \t]/, "", en)
        if (inh !~ /^(lcdon|lcdoff|night|lcdoffSkipMS|nightSkipMS|extremeFg|charging|fastFreeze|minSystem)$/) continue
        if (q  != ABSENT && q  !~ /^[0-9]+$/) continue
        if (bm != ABSENT && bm !~ /^[0-9]+$/) continue
        if (nt !~ /^[01]$/ || gp !~ /^[01]$/) continue
        if (en !~ /^[01]$/) continue
        if (!(p in r_has)) r_order[++rn] = p
        r_has[p] = 1
        r_inh[p] = inh; r_q[p] = q; r_bm[p] = bm
        r_nt[p] = nt;   r_gp[p] = gp; r_en[p] = en
    }
    close(rules)

    # 载入 hidden.conf（被屏蔽的预设块）。只影响最后那一列，
    # 不改动策略字段 —— hidden.conf 管的是「生成时输不输出这个块」，
    # 不是「这个块里的策略是什么」。
    while ((getline hl < hidden) > 0) {
        sub(/\r$/, "", hl)
        if (hl ~ /^[ \t]*#/) continue
        if (hl ~ /^[ \t]*$/) continue
        hp = hl; gsub(/[ \t]/, "", hp)
        if (!ok_pkg(hp)) continue
        h_has[hp] = 1
    }
    close(hidden)
}

/^[ \t]*<SysBlackApp[ \t>]/ {
    inblk = 1; open = $0; hnet = 0; hgps = 0
    next
}

inblk && /^[ \t]*<\/SysBlackApp>/ {
    inblk = 0
    emit()
    next
}

inblk {
    if ($0 ~ /^[ \t]*<net[ \t\/>]/) hnet = 1
    if ($0 ~ /^[ \t]*<gps[ \t\/>]/) hgps = 1
    next
}

END { flush_rest() }
' "$BASE") || die "解析 base 失败: $BASE"

# 命令替换会吃掉末尾所有换行，这里统一用 printf 补一个，
# 两种形态的输出都严格以单个换行结尾。
if [ "$MULTILINE" = "1" ]; then
    printf '%s\n' "$_out"
else
    # 记录之间用 ";"。末尾会多出一个 ";"（最后一条后面的换行也被换了），
    # 前端 splitRecords 会丢掉空记录。
    # tr 把末尾换行也换掉了，输出会没有行尾；再补一个，否则 wc -l 是 0。
    printf '%s\n' "$_out" | tr '\n' ';'
    printf '\n'
fi
exit 0

    ;;

# ============================================================ installed
installed)
# list.sh installed - 列出设备上「桌面可见」的 App（前端「添加」弹窗用）
#
# 输出每行 3 个字段，用 | 分隔：
#   pkg|appName|kind
#
#   appName 是查不到时的空串，前端回退显示包名。
#   kind 是 u（用户应用）/ s（系统应用），前端据此分 tab。判定依据是
#   `pm list packages -s`：在集合里算系统，不在算用户。
#
# 压成一整行，记录之间用 ";" 连接 —— 和 list.sh apps 同理，部分管理器的
# WebUI 桥接只回传 stdout 最后一行，多行会只剩一条。
#
# 为什么不直接用 pm list packages：
#   它会把 overlay、共享库、服务型包（com.android.systemui.overlay.xxx 这类）
#   全列出来（实测 528 个），里面绝大多数不是能点开的 App，给用户选毫无意义。
#   这里改用「有启动图标」这个条件来筛（实测 151 个：用户 134 + 系统 17），
#   正是用户想配置的那批。
#
#   万一 query-activities 在别的 ROM 上不可用，退回 pm list packages -3
#   （第三方应用），至少还能用。
#
# 应用名从哪来，按优先级：
#   1. custom/app_names.conf —— 人工维护、用户可改，改了就该生效，所以排第一。
#   2. 桌面自己那份 包名→显示名 表 —— ColorOS 桌面画图标下那行字用的就是它
#      （OplusFavoritesProvider），拿到的名字和用户在桌面上看到的一致。实测
#      151 个里能查到 149 个，把「只显示包名」的从 84 个压到 2 个。
#
#      别的路都试过，走不通：dumpsys package 只给 labelRes（资源 ID，不是
#      字符串），nonLocalizedLabel 153 个里只有 12 个有值；扫遍 dumpsys 的
#      各个服务搜已知应用名，全部 0 命中；aapt / sqlite3 / xmlstarlet 本机
#      都没有（busybox 里也没带 sqlite3）。
#
#   3. 都没有 → 空串，前端显示包名。
#
#   provider 不存在（非 ColorOS）或查询失败时，这一段就是空的，整条链路自动
#   降级成「只用 app_names.conf」，不报错也不会卡住。
#
# 用法: list.sh installed [--lines]
#   缺省：压成「一整行」，记录之间用 ";" 连接（原因见上）。
#   --lines：经典多行输出，给 adb 调试用。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

MULTILINE=0
for _a in "$@"; do
    case "$_a" in --lines) MULTILINE=1 ;; esac
done

# ---------- 1. 有启动图标的包 ----------
# 输出形如：
#   Activity #0:
#     priority=0 ...
#     com.android.contacts/.DialtactsActivityAlias
# 只需要最后那种 "包名/Activity" 行，取 "/" 前面那段。
_pkgs=$(cmd package query-activities --brief \
            -a android.intent.action.MAIN \
            -c android.intent.category.LAUNCHER 2>/dev/null |
        sed -n 's|^ *\([a-zA-Z0-9._]*\)/.*|\1|p' | sort -u)

# 退回方案：拿不到就列第三方应用
if [ -z "$_pkgs" ]; then
    _pkgs=$(pm list packages -3 2>/dev/null | sed -n 's/^package://p' | sort -u)
fi

[ -n "$_pkgs" ] || die "拿不到已安装应用列表"

# ---------- 2. 系统包集合 ----------
# 拿不到就当空集合，所有包一律算用户应用 —— 比整条命令失败好。
_sys=$(pm list packages -s 2>/dev/null | sed -n 's/^package://p' | sort -u)

# ---------- 3. 桌面给出的 包名→应用名 ----------
# 输出形如：
#   Row: 1 title=主题商店, intent=#Intent;...component=com.heytap.themestore/com
#   .nearme.themespace.activities.ThemeActivity;end, itemType=0
# itemType=0 是应用项（文件夹、小部件不是）；component= 后面到 "/" 之前是包名。
# 名称里带 "|" 或 ";" 的整条丢掉 —— 那两个字符是往前端传的字段/记录分隔符，
# 混进去会把协议拆散，宁可这条没名字。
_fav=$(content query --uri content://com.android.launcher.OplusFavoritesProvider/favorites \
           --projection title:intent:itemType 2>/dev/null |
       awk '
        {
            sub(/\r$/, "")
            if ($0 !~ /component=/) next
            if ($0 !~ /itemType=0[ \t]*$/) next

            t = $0
            sub(/^.*title=/, "", t)
            sub(/, intent=.*$/, "", t)

            c = $0
            sub(/^.*component=/, "", c)
            sub(/\/.*$/, "", c)

            if (c == "" || t == "") next
            if (c !~ /^[a-zA-Z0-9._]+$/ || c !~ /\./) next
            if (t ~ /[|;]/) next
            if (c in m) next
            m[c] = t
        }
        END { for (k in m) print k "=" m[k] }
       ')

# ---------- 4. 合并 ----------
# 三份数据都走环境变量，不落临时文件。
#
# 为什么不用 awk -v：-v 会对值做反斜杠转义，149 行数据里万一有反斜杠就会被
# 悄悄改掉；ENVIRON 拿到的才是字面值。
# 为什么不落临时文件：list.sh apps 那边试过，调用方接一个 `| head` 时脚本吃
# SIGPIPE，trap 里的清理不执行，模块根目录就留下 .list_apps.<pid> 这样的
# 垃圾文件（实测漏过一个）。
#
# 变量名带 _LS_ 前缀，避免和调用方环境里的常见名撞车。
_LS_FAV=$_fav
_LS_SYS=$_sys
_LS_NAMES=$NAMES
export _LS_FAV _LS_SYS _LS_NAMES

_out=$(printf '%s\n' "$_pkgs" | awk '
BEGIN {
    # 桌面给的映射（pkg=名称，一行一条）
    n = split(ENVIRON["_LS_FAV"], fl, "\n")
    for (i = 1; i <= n; i++) {
        e = index(fl[i], "=")
        if (e < 2) continue
        fp = substr(fl[i], 1, e - 1)
        fv = substr(fl[i], e + 1)
        if (fp == "" || fv == "") continue
        fav[fp] = fv
    }

    # 系统包集合
    n = split(ENVIRON["_LS_SYS"], sl, "\n")
    for (i = 1; i <= n; i++) if (sl[i] != "") sysp[sl[i]] = 1

    # app_names.conf。文件缺失、行格式不对、名称里带分隔符的一律忽略 ——
    # 宁可显示包名，也不显示错的名称。
    names = ENVIRON["_LS_NAMES"]
    while ((getline nl < names) > 0) {
        sub(/\r$/, "", nl)
        if (nl ~ /^[ \t]*#/) continue
        if (nl ~ /^[ \t]*$/) continue
        e = index(nl, "=")
        if (e < 2) continue
        np = substr(nl, 1, e - 1)
        nv = substr(nl, e + 1)
        gsub(/[ \t]/, "", np)
        if (np == "" || np !~ /^[a-zA-Z0-9._]+$/ || np !~ /\./) continue
        if (nv == "" || nv ~ /[|;]/) continue
        n_map[np] = nv
    }
    close(names)
}
/^[a-zA-Z0-9._]+$/ && /\./ {
    if      ($0 in n_map) nm = n_map[$0]
    else if ($0 in fav)   nm = fav[$0]
    else                  nm = ""
    printf "%s|%s|%s\n", $0, nm, ($0 in sysp) ? "s" : "u"
}
') || die "生成列表失败"

if [ "$MULTILINE" = "1" ]; then
    printf '%s\n' "$_out"
else
    printf '%s\n' "$_out" | tr '\n' ';'
    printf '\n'
fi
exit 0

    ;;

# ============================================================ im
im)
# list.sh im - 列出 IM 列表（前端 IM 页数据源）
#
# 输出每行 5 个字段，用 | 分隔：
#   pkg|state|isCustom|appName|inBase
#
#   state=1    : 该包在 <imPkg> 列表里，会被当成 IM 保活（推送不被冻）
#   state=0    : 该包被显式排除 —— base 里有也在生成时屏蔽掉
#   isCustom=1 : 该状态来自 custom/im.conf
#   isCustom=0 : 来自优化版 base 的 <imPkg>，用户没动过
#
#   appName 来自 custom/app_names.conf 的映射，没收录时是空串
#   （前端回退显示包名本身）。追加在末尾，只看前 3 列的老前端照常工作。
#
#   inBase=1 : 优化版 base 里本来就有这个包的 <imPkg>。
#   前端用它区分「优化版预置的」和「用户自己加进来的」，也用来判断
#   「删除自定义记录」之后这一行会回到 IM 列表（inBase=1）
#   还是从界面上消失（inBase=0）。
#
#   顺序：先 base 里的 <imPkg>（保持文件顺序），再追加只存在于 im.conf 的包。
#
# 关于「IM 列表」的边界（重要）：
#   本模块对 IM 的增删**只作用于 <imPkg> 这一个元素**，不碰
#   <manageAlarm type="keyIm">、<pkgConfig category="1">、
#   <trimMemWhiteConfig>、<item type="IM" keyProc=...>。
#   后者需要每个 App 各自的推送进程名（微信是 :push、QQ 是 :MSF），
#   机器猜不出来，写错反而破坏原有的映射，所以留给人手动改。
#
# 用法: list.sh im [--lines]
#   缺省：压成「一整行」，记录之间用 ";" 连接。原因是部分 root 管理器的
#         WebUI shell 桥接只回传 stdout 的最后一行（见 info.sh），多行
#         输出到前端会只剩最后一条。字段里不可能出现 ";"（包名限
#         [a-zA-Z0-9._]，其余字段限数字），所以这个分隔符无歧义。
#   --lines：经典多行输出，给 adb 调试用。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

# 变量名不能叫 LINES：mksh 把 LINES 当保留变量（终端高度）在用，赋值会被
# shell 悄悄覆盖掉。COLUMNS 同理。
MULTILINE=0
for _a in "$@"; do
    case "$_a" in --lines) MULTILINE=1 ;; esac
done

[ -f "$BASE" ] || die "找不到 base: $BASE"
[ -f "$IMCONF" ] || : > "$IMCONF" 2>/dev/null

_out=$(awk -v base="$BASE" -v imconf="$IMCONF" -v names="$NAMES" '
function nm(p) { return (p in n_map) ? n_map[p] : "" }

# 与 lib.sh 的 valid_pkg 同一口径（见 gen_runtime.sh 的同名函数）
function ok_pkg(p) {
    if (p == "") return 0
    if (p !~ /^[a-zA-Z0-9._]+$/) return 0
    if (p !~ /\./) return 0
    if (p ~ /^\./ || p ~ /\.$/ || p ~ /\.\./) return 0
    return 1
}

function get_attr(tag, key,   re, m) {
    re = key "=\"[^\"]*\""
    if (match(tag, re)) {
        m = substr(tag, RSTART, RLENGTH)
        return substr(m, length(key) + 3, length(m) - length(key) - 3)
    }
    return ""
}

BEGIN {
    # ---------- 第一遍：先在 base 里把已有的 <imPkg> 与出现的先后顺序记下来 ----------
    # 开标签锚定行首，避开被 <!-- --> 注释掉的同名元素。
    while ((getline bl < base) > 0) {
        if (bl !~ /^[ \t]*<imPkg[ \t>]/) continue
        bp = get_attr(bl, "pkg")
        if (bp == "") continue
        if (!(bp in b_im)) b_order[++bn] = bp
        b_im[bp] = 1
    }
    close(base)

    # ---------- 载入 包名→应用名 映射 ----------
    # 文件缺失、行格式不对、名称里带分隔符的，一律忽略并回退显示包名
    # —— 宁可显示包名，也不显示错的名称。
    while ((getline nl < names) > 0) {
        sub(/\r$/, "", nl)
        if (nl ~ /^[ \t]*#/) continue
        if (nl ~ /^[ \t]*$/) continue
        e = index(nl, "=")
        if (e < 2) continue
        np = substr(nl, 1, e - 1)
        nv = substr(nl, e + 1)
        gsub(/[ \t]/, "", np)
        if (!ok_pkg(np)) continue
        if (nv == "" || nv ~ /[|;]/) continue
        n_map[np] = nv
    }
    close(names)

    # ---------- 载入 im.conf 覆盖层 ----------
    # 格式 pkg|0 或 pkg|1。非法行一律跳过（生成侧也不认，两边口径一致）。
    while ((getline line < imconf) > 0) {
        sub(/\r$/, "", line)
        if (line ~ /^[ \t]*#/) continue
        if (line ~ /^[ \t]*$/) continue
        n = split(line, f, "|")
        if (n < 2) continue
        p = f[1]; gsub(/[ \t]/, "", p)
        s = f[2]; gsub(/[ \t]/, "", s)
        if (!ok_pkg(p)) continue
        if (s !~ /^[01]$/) continue
        if (!(p in u_im)) u_order[++un] = p
        u_im[p] = s
    }
    close(imconf)

    # ---------- 输出：base 顺序在前 ----------
    for (i = 1; i <= bn; i++) {
        p = b_order[i]
        if (p in u_im) printf "%s|%s|1|%s|1\n", p, u_im[p], nm(p)
        else           printf "%s|1|0|%s|1\n", p, nm(p)
    }
    # ---------- 再补只存在于 im.conf 的包 ----------
    for (i = 1; i <= un; i++) {
        p = u_order[i]
        if (p in b_im) continue
        printf "%s|%s|1|%s|0\n", p, u_im[p], nm(p)
    }
}
' "$BASE") || die "解析 IM 列表失败: $BASE"

# 命令替换会吃掉末尾所有换行，这里统一用 printf 补一个，
# 两种形态的输出都严格以单个换行结尾。
if [ "$MULTILINE" = "1" ]; then
    printf '%s\n' "$_out"
else
    # 记录之间用 ";"。末尾会多出一个 ";"（最后一条后面的换行也被换了），
    # 前端 splitRecords 会丢掉空记录。
    printf '%s\n' "$_out" | tr '\n' ';'
    printf '\n'
fi
exit 0

    ;;

# ============================================================ params
params)
# list.sh params - 输出 12 项全局参数的「当前值 / 默认值」
#
# 用法: list.sh params [--lines]
#
# 默认输出**一整行**，记录之间用 ; 连接，字段之间用 | 连接：
#   标签|属性|中文名|单位|下限|上限|分组|说明|当前值|默认值|是否被覆盖
#
# 为什么不是 JSON：部分 root 管理器的 WebUI shell 桥接回传 stdout 时会做
# 序列化，**输出里只要出现裸的双引号或裸换行，整段内容就回不到前端**
# （实测 SukiSU Ultra v4.1.3，详见 info.sh 开头的说明）。所以这里沿用
# list.sh apps 的拼行格式，全程只用单行、不含引号/花括号/换行。
#
# --lines 只给 adb 调试用，走桥接时不要带。
#
# 「默认值」是从优化版 base 现读的，不是硬编码。base 哪天换了数值，
# 这里自动跟上，不会出现「界面说默认 3000、实际 base 是 5000」这种鬼话。
# 用户覆盖层（params.conf）优先；没覆盖的项当前值就是默认值。
#
# 只读：base / params.conf。本脚本不写任何文件。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

[ -f "$BASE" ] || die "找不到 base: $BASE"
[ -f "$PARAMS" ] || : > "$PARAMS" 2>/dev/null

# 要把哪些 tag|attr 从 base 里挖出来。用 ; 拼成一行再传给 awk ——
# 多行内容走 -v 赋值在 mawk / toybox awk 上不保险，而且 -v 还会处理反斜杠转义。
_pairs=$(params_table | cut -d'|' -f1,2 | tr '\n' ';')

# 一次扫完 base，拿到 12 项的默认值，顺带把 params.conf 的覆盖读进来。
# 输出：标签|属性|默认值|覆盖值;...
_vals=$(awk -v pairs="$_pairs" -v pfile="$PARAMS" '
# 取属性值。
#
# 和 gen_runtime.sh 的 get_attr 有两处关键区别，都是被实际数据逼出来的：
#
# 1) 前面必须加 (^|[ \t]) 锚定。少了它，查 interval 会先在
#    <lcdOffConfig ffTotal="8" ffInterval="10000" interval="40000" ...>
#    里命中 ffInterval 的尾巴，取回来 10000 —— 错得毫无痕迹。
# 2) 等号两侧允许空白。base 里 <recentTime value = "15000" /> 就是这种写法，
#    按 key"=..." 严格匹配会直接取不到值。
function get_attr(tag, key,   re, m) {
    re = "(^|[ \t])" key "[ \t]*=[ \t]*\"[^\"]*\""
    if (match(tag, re)) {
        m = substr(tag, RSTART, RLENGTH)
        sub(/^[^=]*=[ \t]*"/, "", m)
        sub(/"$/, "", m)
        return m
    }
    return ""
}

BEGIN {
    np = 0
    n = split(pairs, pr, ";")
    for (i = 1; i <= n; i++) {
        if (pr[i] == "") continue
        key[++np] = pr[i]
        want[pr[i]] = 1
    }

    # params.conf 覆盖层：只认 3 段、值是纯数字、且确实在清单里的行。
    # 非法行直接忽略而不是报错 —— 生成侧 gen_runtime.sh 会拦住它们，
    # 这里只需要保证「读到的都是可信的」。
    while ((getline l < pfile) > 0) {
        sub(/\r$/, "", l)
        if (l ~ /^[ \t]*#/ || l ~ /^[ \t]*$/) continue
        if (split(l, f, "|") < 3) continue
        t = f[1]; a = f[2]; v = f[3]
        gsub(/[ \t]/, "", t); gsub(/[ \t]/, "", a); gsub(/[ \t]/, "", v)
        if (v !~ /^[0-9]+$/) continue
        if (!((t "|" a) in want)) continue
        ov[t "|" a] = v
    }
    close(pfile)
}

# 严格行首锚定：<normal> 不能撞上 <checkTime type="normal"> 和
# <cpuHighLoad type="normal">，所以要求标签名后面紧跟空格 / > / /。
# 顺带把 <normalization> 这类前缀近亲也挡掉。
/^[ \t]*<(recentTime|normal|autoStart|lcdOnConfig|lcdOffConfig|trafficConfig)[ \t>\/]/ {
    if (match($0, /<[A-Za-z][A-Za-z0-9_-]*/)) {
        tg = substr($0, RSTART + 1, RLENGTH - 1)
        for (i = 1; i <= np; i++) {
            k = key[i]
            if (k in got) continue
            split(k, p, "|")
            if (p[1] != tg) continue
            got[k] = 1
            bv[k] = get_attr($0, p[2])
        }
    }
}

END {
    # got[k] 用来只认「第一次出现」。<lcdOffConfig> 在 base 里出现两次，
    # 第二次是第 876 行的 <lcdOffConfig callerName="" whitePkg="" blackPkg=""/>
    # —— 一个属性都不带。不锁第一次的话，第一处取到的值会被第二处的空值覆盖。
    for (i = 1; i <= np; i++) {
        k = key[i]
        printf "%s|%s|%s;", k, ((k in bv) && bv[k] != "" ? bv[k] : "-"), ov[k]
    }
}
' "$BASE") || die "读取 base 失败: $BASE"

# 把清单和值合起来，并在这一步算出「当前值」。
_out=$(params_table | awk -F'|' -v vals="$_vals" '
BEGIN {
    n = split(vals, r, ";")
    for (i = 1; i <= n; i++) {
        if (r[i] == "") continue
        split(r[i], f, "|")
        def[f[1] "|" f[2]] = f[3]
        ovr[f[1] "|" f[2]] = f[4]
    }
}
{
    k  = $1 "|" $2
    dv = (k in def) ? def[k] : "-"
    ov = (k in ovr) ? ovr[k] : ""
    cv = (ov != "") ? ov : dv
    printf "%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%d;", \
        $1, $2, $3, $4, $5, $6, $7, $8, cv, dv, (ov != "" ? 1 : 0)
}
')

case "$1" in
    --lines) printf '%s\n' "$_out" | tr ';' '\n' ;;
    *)       printf '%s\n' "$_out" ;;
esac

    ;;

*)
    err "用法: list.sh apps | installed | im | params [--lines]"
    exit 1
    ;;
esac
