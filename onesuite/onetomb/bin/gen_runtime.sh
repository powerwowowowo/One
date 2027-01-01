#!/system/bin/sh
# gen_runtime.sh - 合并 base（优化版）+ rules.conf / params.conf（用户层）→ runtime/merged.xml
#
# 只读：sys_elsa_config_list.xml / official_elsa_config_list.xml
# 写入：runtime/merged.xml（原地写入，保持 inode，供 bind mount 立即生效）
#
# 合并语义：
#   · rules 里 enabled=1 的 App  → 完全替换 base 中的策略
#     （inherit / quota / bgMode / net / gps 全部以 rules 为准）
#   · 其余 App                   → 原样输出 base 内容
#   · rules 有而 base 没有的 App → 在 </filter-conf> 前追加新块
#   · hidden.conf 里的 App       → 整个 <SysBlackApp> 块都不输出（屏蔽预设项）
#   · im.conf 状态 1 的包        → 补一行 <imPkg>（base 已有则不补）
#     状态 0 的包                → 丢掉 base 里对应的那行 <imPkg>
#   · params.conf 里的项         → 覆盖 base 中对应元素上的同名属性
#
# 四个用户层文件都是只读加载，本脚本只写 runtime/merged.xml。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

[ -f "$BASE" ] || die "找不到 base: $BASE"
mkdir -p "$MODDIR/runtime" || die "无法创建 runtime 目录"
[ -f "$RULES" ]  || : > "$RULES"  2>/dev/null
[ -f "$IMCONF" ] || : > "$IMCONF" 2>/dev/null
[ -f "$HIDDEN" ] || : > "$HIDDEN" 2>/dev/null
[ -f "$PARAMS" ] || : > "$PARAMS" 2>/dev/null

# params.conf 的白名单（标签|属性|下限|上限），从 lib.sh 的 params_table() 现取。
# 拼成一行传给 awk —— 清单有 12 项、还带中文说明，多行内容走 -v 赋值在
# mawk / toybox awk 上不保险。在 awk 里内联一份同样可行，但那样就有了
# 第二个事实源，改了 params_table() 忘了改这里，界面能改的项就会被生成侧
# 悄悄丢掉。宁可绕这一下。
_plist=$(params_table | awk -F'|' '{ printf "%s|%s|%s|%s;", $1, $2, $5, $6 }')

TMP=$MODDIR/runtime/.merged.$$.tmp
ERRF=$MODDIR/runtime/.merged.$$.err
rm -f "$TMP" "$ERRF"

# 探测 base 的行尾风格（实测该 base 为 CRLF）。
# 原有行由 awk 原样回写、保持原行尾；这里只用于给"新插入"的行配同样行尾。
if grep -q "$(printf '\r')" "$BASE" 2>/dev/null; then
    EOL='\r'
else
    EOL=''
fi

# ---------------------------------------------------------------
# awk 说明：
#   · 开标签用 /^[ \t]*<SysBlackApp[ \t>]/ 严格锚定行首。
#     base 里有 1 个被 <!-- --> 注释掉的块（com.heytap.cloud），
#     行首锚定可自然排除它，避免把注释"复活"成生效配置。
#   · 同样要避开 40 个 <SysBlack name="..."/>、<SysBlackPolicy>、
#     <SysBlackRestrictMask>，以及 <gpsAppType>（前缀伪装成 <gps）。
#   · 只覆盖 inherit / quota / bgMode 三个属性，
#     minVer / maxVer / name 等一律保持 base 原值。
#   · 子节点只动 <net> / <gps>，<broadcast> 等其余子节点原样保留。
# ---------------------------------------------------------------
awk -v rules="$RULES" -v eol="$EOL" -v base="$BASE" \
    -v imconf="$IMCONF" -v hidden="$HIDDEN" \
    -v pfile="$PARAMS" -v plist="$_plist" '
function get_attr(tag, key,   re, m) {
    re = key "=\"[^\"]*\""
    if (match(tag, re)) {
        m = substr(tag, RSTART, RLENGTH)
        return substr(m, length(key) + 3, length(m) - length(key) - 3)
    }
    return ABSENT
}

# 与 lib.sh 的 valid_pkg 同一口径：非空、只含 [a-zA-Z0-9._]、必须含点、
# 不以点开头/结尾、无连续点。两侧口径必须一致，否则 set_* 收下的包会被
# 生成侧丢掉（或反过来）。
function ok_pkg(p) {
    if (p == "") return 0
    if (p !~ /^[a-zA-Z0-9._]+$/) return 0
    if (p !~ /\./) return 0
    if (p ~ /^\./ || p ~ /\.$/ || p ~ /\.\./) return 0
    return 1
}

function set_attr(tag, key, val,   re, p, i) {
    re = key "=\"[^\"]*\""
    if (val == ABSENT) {
        # 删除该属性（连同前导空格）
        if (match(tag, " " re)) {
            return substr(tag, 1, RSTART - 1) substr(tag, RSTART + RLENGTH)
        }
        return tag
    }
    if (match(tag, re)) {
        return substr(tag, 1, RSTART - 1) key "=\"" val "\"" substr(tag, RSTART + RLENGTH)
    }
    # 属性原本不存在 → 插到标签结束符之前
    p = 0
    for (i = 1; i <= length(tag); i++) if (substr(tag, i, 1) == ">") p = i
    if (p == 0) return tag
    if (substr(tag, p - 1, 1) == "/") p = p - 1
    return substr(tag, 1, p - 1) " " key "=\"" val "\"" substr(tag, p)
}

# 给「全局参数」用的属性替换器。和上面的 set_attr 有两个决定性区别：
#
#   1) 只替换**已经存在**的属性，属性不存在就原样返回，绝不新增。
#      原因：base 里 <lcdOffConfig> 出现两次，第二次是第 876 行的
#      <lcdOffConfig callerName="" whitePkg="" blackPkg=""/>，一个属性都不带。
#      set_attr 在属性缺失时会插入，一插就把 ffTotal / ffInterval / interval
#      塞进那行了 —— 那行是另一个语义完全不同的元素，改坏了很难看出来。
#
#   2) 等号两侧容忍空白，并且**保留原始空白**。
#      原因：base 里 <recentTime value = "15000" /> 就是这么写的，
#      set_attr 的正则 key"=..." 匹配不到，会走「插入」分支插成两个 value
#      属性 —— 重复属性在 XML 里是致命错误，整个文件直接失效。
#      这里只换引号里的内容：value = "15000" → value = "16000"，
#      不顺手把空格抹平成 value="16000"。对 base 的 diff 越小越好。
#
# 属性名前面必须锚定 (^|[ \t])：不锚的话查 interval 会先在
# <lcdOffConfig ... ffInterval="10000" interval="40000" ...> 里命中
# ffInterval 的尾巴，把快速冻结间隔改掉。
function set_attr_ws(line, key, val,   re, m, q) {
    re = "(^|[ \t])" key "[ \t]*=[ \t]*\"[^\"]*\""
    if (!match(line, re)) return line
    m = substr(line, RSTART, RLENGTH)
    # 前缀取到开引号之前，这样 key、等号和等号后的空白全都原样保留。
    #
    # 别图省事用 index(m, "=") 去切：那样切出来的是「到最后那个等号为止」，
    # 等号后面的空白会丢，value = "15000" 会变成 value ="16000"。
    # 值本身没错、XML 也合法，但凭空多了个 diff，回滚和比对的时候碍事。
    q = index(m, "\"")
    if (q == 0) return line
    return substr(line, 1, RSTART - 1) substr(m, 1, q - 1) "\"" val "\"" \
           substr(line, RSTART + RLENGTH)
}

function leading_ws(line,   i) {
    i = 0
    while (i < length(line) && (substr(line, i + 1, 1) == " " || substr(line, i + 1, 1) == "\t")) i++
    return substr(line, 1, i)
}

# 按 rules 的 net/gps 增删子节点，其余子节点原样保留
function fix_children(body, want_net, want_gps,   n, lines, i, l, out, has_net, has_gps, pad) {
    has_net = 0; has_gps = 0; out = ""
    n = split(body, lines, "\n")
    for (i = 1; i <= n; i++) {
        l = lines[i]
        if (l == "") continue
        if (l ~ /^[ \t]*<net[ \t\/>]/) {
            has_net = 1
            if (want_net == "1") out = out l "\n"
            continue
        }
        if (l ~ /^[ \t]*<gps[ \t\/>]/) {
            has_gps = 1
            if (want_gps == "1") out = out l "\n"
            continue
        }
        out = out l "\n"
    }
    pad = leading_ws(open) "    "
    if (want_net == "1" && !has_net) out = out pad "<net forceProxy=\"true\" />" eol "\n"
    if (want_gps == "1" && !has_gps) out = out pad "<gps forceProxy=\"true\" />" eol "\n"
    return out
}

function flush_block(   name, tag, nb) {
    name = get_attr(open, "name")
    # 命中屏蔽名单：open / body / closeline 全都不输出，等于把 base 这个
    # 预设块从生效配置里摘掉。base 文件本身不动。
    #
    # seen[name] 必须先打上：flush_extras 靠它判断「规则里有、但还没输出过」
    # 的包，不打的话被屏蔽的块会以「新块」的身份在文件末尾被重新追加回来，
    # 屏蔽等于没做。
    if (name != ABSENT && (name in h_has)) { seen[name] = 1; hidden_skip++; return }
    if (name == ABSENT || !(name in r_has)) {
        # 未命中规则 → 原样输出
        print open
        if (body != "") printf "%s", body
        print closeline
        return
    }
    seen[name] = 1
    tag = set_attr(open,  "inherit", r_inh[name])
    tag = set_attr(tag,   "quota",   r_q[name])
    tag = set_attr(tag,   "bgMode",  r_bm[name])
    print tag
    nb = fix_children(body, r_nt[name], r_gp[name])
    if (nb != "") printf "%s", nb
    print closeline
}

# im.conf 里状态 1、但 base 本来没有的包，补在原有那些 <imPkg> 之后。
# impk_flushed 保证只补一次：正常在第一次越过 imPkg 区时触发，
# base 里一条 <imPkg> 都没有时由 </filter-conf> 分支兜底。
function flush_im_extra(   i, p) {
    if (impk_flushed) return
    impk_flushed = 1
    for (i = 1; i <= im_addn; i++) {
        p = im_add[i]
        printf "%s<imPkg pkg=\"%s\"/>%s\n", impk_ws, p, eol
    }
}

function flush_extras(   i, p, tag, out, pad) {
    for (i = 1; i <= rn; i++) {
        p = r_order[i]
        if (p in seen) continue
        tag = leading_ws(open_default) "<SysBlackApp inherit=\"" r_inh[p] "\" name=\"" p "\" minVer=\"\" maxVer=\"\""
        if (r_q[p]  != ABSENT) tag = tag " quota=\"" r_q[p] "\""
        if (r_bm[p] != ABSENT) tag = tag " bgMode=\"" r_bm[p] "\""
        tag = tag ">"
        printf "%s%s\n", tag, eol
        out = ""
        pad = leading_ws(open_default) "    "
        if (r_nt[p] == "1") out = out pad "<net forceProxy=\"true\" />" eol "\n"
        if (r_gp[p] == "1") out = out pad "<gps forceProxy=\"true\" />" eol "\n"
        if (out != "") printf "%s", out
        printf "%s%s\n", leading_ws(open_default) "</SysBlackApp>", eol
    }
}

BEGIN {
    ABSENT = "-"
    rn = 0; bad = 0
    open_default = "    "
    while ((getline line < rules) > 0) {
        sub(/\r$/, "", line)
        if (line ~ /^[ \t]*#/) continue
        if (line ~ /^[ \t]*$/) continue
        n = split(line, f, "|")
        if (n != 7) { bad++; continue }
        p = f[1]
        gsub(/[ \t]/, "", p)
        if (!ok_pkg(p)) { bad++; continue }
        if (f[7] != "1") continue          # enabled=0：保留但不生效
        inh = f[2]; q = f[3]; bm = f[4]; nt = f[5]; gp = f[6]
        gsub(/[ \t]/, "", inh); gsub(/[ \t]/, "", q);  gsub(/[ \t]/, "", bm)
        gsub(/[ \t]/, "", nt);  gsub(/[ \t]/, "", gp)
        if (inh !~ /^(lcdon|lcdoff|night|lcdoffSkipMS|nightSkipMS|extremeFg|charging|fastFreeze|minSystem)$/) { bad++; continue }
        if (q  != ABSENT && q  !~ /^[0-9]+$/) { bad++; continue }
        if (bm != ABSENT && bm !~ /^[0-9]+$/) { bad++; continue }
        if (nt !~ /^[01]$/ || gp !~ /^[01]$/) { bad++; continue }
        if (!(p in r_has)) r_order[++rn] = p
        r_has[p] = 1; r_inh[p] = inh; r_q[p] = q; r_bm[p] = bm
        r_nt[p] = nt; r_gp[p] = gp
    }
    close(rules)

    # ---------- base 里已有哪些 <imPkg> ----------
    # 第二遍读 base（文件不大）。只有 base 没有的包才需要补行。
    while ((getline bl < base) > 0) {
        if (bl !~ /^[ \t]*<imPkg[ \t>]/) continue
        bp = get_attr(bl, "pkg")
        if (bp != "") b_im[bp] = 1
    }
    close(base)

    # ---------- 载入 im.conf（IM 列表覆盖层）----------
    impk_ws = "    "          # 补行时的缩进，遇到真的 <imPkg> 会被覆盖
    im_addn = 0
    while ((getline il < imconf) > 0) {
        sub(/\r$/, "", il)
        if (il ~ /^[ \t]*#/) continue
        if (il ~ /^[ \t]*$/) continue
        n = split(il, f, "|")
        if (n < 2) continue
        p = f[1]; gsub(/[ \t]/, "", p)
        s = f[2]; gsub(/[ \t]/, "", s)
        if (!ok_pkg(p)) continue
        if (s !~ /^[01]$/) continue
        if (s == "0") { im_del[p] = 1; continue }
        if (p in b_im) continue              # base 已有，不必补
        if (p in im_add_has) continue
        im_add_has[p] = 1
        im_add[++im_addn] = p
    }
    close(imconf)

    # ---------- 载入 hidden.conf（要屏蔽的 base 预设块）----------
    while ((getline hl < hidden) > 0) {
        sub(/\r$/, "", hl)
        if (hl ~ /^[ \t]*#/) continue
        if (hl ~ /^[ \t]*$/) continue
        hp = hl; gsub(/[ \t]/, "", hp)
        if (!ok_pkg(hp)) continue
        h_has[hp] = 1
    }
    close(hidden)

    # ---------- 载入 params.conf（全局参数覆盖层）----------
    # 先铺白名单：标签|属性 → 上下限。清单来自 shell 侧的 params_table()。
    sn = split(plist, sr, ";")
    for (i = 1; i <= sn; i++) {
        if (sr[i] == "") continue
        if (split(sr[i], sf, "|") < 4) continue
        p_ok[sf[1] "|" sf[2]] = 1
        p_lo[sf[1] "|" sf[2]] = sf[3] + 0
        p_hi[sf[1] "|" sf[2]] = sf[4] + 0
    }

    pbad = 0; pn = 0
    while ((getline pl < pfile) > 0) {
        sub(/\r$/, "", pl)
        if (pl ~ /^[ \t]*#/) continue
        if (pl ~ /^[ \t]*$/) continue
        if (split(pl, pf, "|") < 3) { pbad++; continue }
        pt_ = pf[1]; pa = pf[2]; pv = pf[3]
        gsub(/[ \t]/, "", pt_); gsub(/[ \t]/, "", pa); gsub(/[ \t]/, "", pv)
        pk = pt_ "|" pa
        # 不在清单里 → 非法。这条同时挡住了「标签写错」「属性写错」
        # 和「属性张冠李戴」（比如 normal|lcdOffConfig 这种错配）。
        if (!(pk in p_ok)) { pbad++; continue }
        if (pv !~ /^[0-9]+$/) { pbad++; continue }
        # +0 顺带把前导零归一化，"04000" 和 "4000" 在这里等价
        v = pv + 0
        if (v < p_lo[pk] || v > p_hi[pk]) { pbad++; continue }
        p_ov[pk] = v
        if (!(pk in p_seen)) { p_seen[pk] = 1; p_keys[++pn] = pk }
    }
    close(pfile)
}

# ---------- IM 列表：<imPkg pkg="..."/> ----------
# 被 im.conf 标成 0 的包，这一行丢掉；其余原样输出。
/^[ \t]*<imPkg[ \t>]/ {
    impk_seen = 1
    impk_ws = leading_ws($0)
    ip = get_attr($0, "pkg")
    if (ip != "" && (ip in im_del)) next
    print
    im_out++
    next
}

# 第一次越过 imPkg 区时，把要补的行插在原有那些之后。
# 本规则不 next，让当前行继续走下面的通用分支。
impk_seen && !impk_flushed { flush_im_extra() }

/^[ \t]*<SysBlackApp[ \t>]/ {
    inblk = 1
    open = $0
    body = ""
    next
}

inblk && /^[ \t]*<\/SysBlackApp>/ {
    inblk = 0
    closeline = $0
    flush_block()
    next
}

inblk {
    body = body $0 "\n"
    next
}

/^[ \t]*<\/filter-conf>/ {
    flush_im_extra()       # base 里一条 <imPkg> 都没有时，只能补在这里
    flush_extras()
    print
    next
}

# ---------- 全局参数：覆盖这 6 个元素上的属性 ----------
# 位置必须在这里：上面 impk_seen 那条规则不 next，本规则一 next 就会把它
# 跳过；放在后面才能保证 flush_im_extra() 已经跑过。
#
# 行首锚定 + 标签名后必须紧跟 [ \t>\/]，两个条件缺一不可：
#   · 不锚定的话，<checkTime type="normal" .../> 和
#     <cpuHighLoad type="normal" .../> 也会被当成 <normal> 命中，
#     把 RToM/MToF 改到完全无关的元素上。
#   · 要求紧跟分隔符，顺带挡掉 <normalXXX> 这类前缀近亲。
#
# 元素跨多行不用管：第 13-14 行那个 <lcdOffConfig ...> 换行后接
# deepSleepSkipBt = "true"/>，第 14 行不以 < 开头，天然不匹配；
# 而 ffTotal / ffInterval / interval 都在第 13 行上，一次全改到位。
/^[ \t]*<(recentTime|normal|autoStart|lcdOnConfig|lcdOffConfig|trafficConfig)[ \t>\/]/ {
    t = $0
    if (match(t, /<[A-Za-z][A-Za-z0-9_-]*/)) {
        tg = substr(t, RSTART + 1, RLENGTH - 1)
        for (pi = 1; pi <= pn; pi++) {
            kk = p_keys[pi]
            split(kk, kf, "|")
            if (kf[1] == tg) t = set_attr_ws(t, kf[2], p_ov[kk])
        }
    }
    print t
    next
}

{ print }

END {
    # 回传两个数给 shell 做完整性自检，必须是 END 里最前面的语句
    # —— 下面几个 exit 会让后续语句不执行。
    #   第 1 行：实际屏蔽掉的块数（修正块数自检的容差）
    #   第 2 行：<imPkg> 应有的行数（原有保留的 + 补充的）
    print hidden_skip + 0 > "/dev/stderr"
    print im_out + im_addn > "/dev/stderr"
    if (inblk) exit 9      # 文件结构异常：块未闭合
    if (bad > 0) exit 8    # 有非法规则行（rules.conf）
    if (pbad > 0) exit 7   # 有非法参数行（params.conf）—— 单独一个码，
                           # 免得报错文案把用户指到 rules.conf 去
}
' "$BASE" > "$TMP" 2> "$ERRF"
_rc=$?

# 取回 awk 回传的两个数；awk 没跑到 END（语法错误等）时留空，下面按缺省处理
_skipped=$(sed -n '1p' "$ERRF" 2>/dev/null | tr -d ' \t\r\n')
_im_want=$(sed -n '2p' "$ERRF" 2>/dev/null | tr -d ' \t\r\n')
rm -f "$ERRF"
case "$_skipped" in ''|*[!0-9]*) _skipped=0 ;; esac
case "$_im_want" in ''|*[!0-9]*) _im_want='' ;; esac

case "$_rc" in
    0) ;;
    7) rm -f "$TMP"; die "params.conf 中存在非法行，未生成（请检查标签/属性是否在清单里、值是否在范围内）" ;;
    8) rm -f "$TMP"; die "rules.conf 中存在非法行，未生成（请检查格式/取值）" ;;
    9) rm -f "$TMP"; die "base XML 结构异常：存在未闭合的 <SysBlackApp>" ;;
    *) rm -f "$TMP"; die "awk 生成失败（exit=$_rc）" ;;
esac

# ---------- 完整性自检 ----------
# 生成结果的块数不得少于 base 减去「实际屏蔽掉的块数」（防止解析 bug 吞掉配置）。
# 用 awk 回传的精确屏蔽数而不是 hidden.conf 的行数 —— 后者可能写了不存在的包，
# 会白白放宽容差。
_bn=$(grep -c '^[ \t]*<SysBlackApp[ \t>]' "$BASE")
_mn=$(grep -c '^[ \t]*<SysBlackApp[ \t>]' "$TMP")
case "$_mn" in ''|*[!0-9]*) _mn=0 ;; esac
[ "$_mn" -ge "$((_bn - _skipped))" ] || { rm -f "$TMP"; die "生成结果块数异常: base=$_bn merged=$_mn 屏蔽=$_skipped"; }
grep -q '^[ \t]*</filter-conf>' "$TMP" || { rm -f "$TMP"; die "生成结果缺少 </filter-conf>"; }
# <imPkg> 行数校验：与 awk 自报的应有条数精确比对。
# 不写「必须 ≥1」—— 把所有 IM 都移除是合法操作，不该拦；
# 但条数对不上说明解析出了问题，要拦。awk 没回传时跳过这项。
_in=$(grep -c '^[ \t]*<imPkg[ \t>]' "$BASE")
_on=$(grep -c '^[ \t]*<imPkg[ \t>]' "$TMP")
case "$_on" in ''|*[!0-9]*) _on=0 ;; esac
case "$_in" in ''|*[!0-9]*) _in=0 ;; esac
if [ -n "$_im_want" ] && [ "$_on" != "$_im_want" ]; then
    rm -f "$TMP"
    die "生成结果 IM 条数异常: base=$_in merged=$_on 应有=$_im_want"
fi

# [OneTomb v3.0] Safety invariants + default IME freeze exemption (works even before user unlock)
sed -i 's/<abKillConfig enable="true"/<abKillConfig enable="false"/g' "$TMP" 2>/dev/null
IME_PKG=$(settings get secure default_input_method 2>/dev/null | cut -d/ -f1 | tr -d ' \r\n')
case "$IME_PKG" in *.*) ;; *) IME_PKG="" ;; esac
# Collect candidate IME packages from base XML <default-input-pkg> plus live settings value (if available)
CAND_IME=$(grep "<default-input-pkg" "$TMP" 2>/dev/null | sed -n 's/.*name="\([^"]*\)".*/\1/p' | tr '\r\n' ' ')
[ -n "$IME_PKG" ] && CAND_IME="$CAND_IME $IME_PKG"
FIRST_IME=""
for _ip in $CAND_IME; do
    case "$_ip" in *.*) ;; *) continue ;; esac
    [ -z "$FIRST_IME" ] && FIRST_IME="$_ip"
    if ! grep "<pkgConfig" "$TMP" 2>/dev/null | grep "category=\"100\"" | grep -F "name=\"$_ip\"" >/dev/null 2>&1; then
        awk -v ip="$_ip" '{ line=$0; sub(/\r$/, "", line); if (line ~ /<\/filter-conf>/) print "    <pkgConfig category=\"100\" name=\"" ip "\" />"; print line }' "$TMP" > "$TMP.ime" 2>/dev/null
        if [ -s "$TMP.ime" ]; then cat "$TMP.ime" > "$TMP"; fi
        rm -f "$TMP.ime" 2>/dev/null
    fi
done
[ -n "$IME_PKG" ] || IME_PKG="$FIRST_IME"
[ -n "$IME_PKG" ] && printf '%s\n' "$IME_PKG" > /data/adb/onetomb_ime_pkg 2>/dev/null

# ---------- 原地写入，保持 inode ----------
# 必须用 cp -f 覆盖而不是 mv，否则 inode 变化会让已建立的 bind mount 失效
cp -f "$TMP" "$RUNTIME" || { rm -f "$TMP"; die "写入 $RUNTIME 失败"; }
rm -f "$TMP"

ok "已生成 runtime/merged.xml（base $_bn 块 → merged $_mn 块，屏蔽 $_skipped 块，IM $_in→$_on 条）"
