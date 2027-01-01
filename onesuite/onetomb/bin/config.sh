#!/system/bin/sh
# config.sh - 配置备份：导出（export）与导入（import）
#
# 用法:
#   config.sh export [--b64] [输出目录]
#       把 custom/ 下 5 个可写配置导成一份 JSON 备份。
#       输出目录缺省 /sdcard/Download；没给目录而它又不可写时，依次退到
#       /storage/emulated/0/Download、/data/local/tmp。**显式给了目录就只试
#       那一个**，写不进去直接报错 —— 把文件悄悄丢到别处比报错糟得多。
#       文件名 OFreezer_config_<时间戳>.json。
#       --b64  额外把整份 JSON 用 base64 附在输出行里，给 WebUI 弹窗显示/复制用。
#
#   config.sh import <base64>        前端把用户选的文件的 base64 后当一个参数传进来
#   config.sh import --file <路径>   吃设备上的备份文件
#   config.sh import --newest        只回一行 path=<最新那份的路径>，不导入
#
# --newest 只解析路径不导入，是为了让前端能先把「要覆盖的是哪一份」画进确认框。
# 不用 getopts：mksh 的 getopts 遵循 POSIX，--file 会被当成 -- 加操作数，
# 拿不到选项名。手写 case 分发，写法对齐 apply.sh。
#
# 两个子命令的输出都**恰好一行**（桥接只可靠回传 stdout 的最后一行，理由见
# webroot/core.js 里 splitRecords 的注释）：
#     export  path=<路径>;bytes=<字节数>[;b64=<base64>|;toolarge=1]
#     import  new = path=<路径>；其余 = OK: / ERR: 一行
# 失败一律 ERR: 到 stderr + 退出码 1，stdout 保持干净。
#
# 为什么值存**原文**而不是 base64：这是用户要的「配置备份」—— diff 两份能看出
# 真改了什么，贴到聊天里人也看得懂，存 base64 的话这个文件对人眼就等于不存在。
# 代价是转义/反转义都得自己写（设备上没有 jq），那部分在 export 的 awk 与
# import 的 EXTRACT 里，有几条**实测钉死**的规矩，动它之前先把注释读完。
#
# 「原文」**不含注释行**：conf 里那段 `#` 说明头每份都带，进备份只是把文件
# 撑大。导出时整行剔掉，导入侧原样写回 —— 恢复出来的 conf 是纯数据。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

# 进 JSON 的 5 个文件。**键名就是文件名**（导入侧靠 basename 反推路径，
# 生成侧靠 basename 认文件），所以这两行里的常量顺序必须和文件名的字典序一致：
# hidden < im < mode < params < rules。lib.sh 里改路径常量时这里要一起看。
# 导出与导入两侧**必须完全一致**，否则就是「导出的备份自己导不回来」。
CFG_PATHS="$HIDDEN $IMCONF $MODE $PARAMS $RULES"
CFG_KEYS="hidden.conf im.conf mode.conf params.conf rules.conf"

_cmd=$1
[ $# -gt 0 ] && shift

case "$_cmd" in

# ================================================================ export
export)

WANT_B64=0
case "${1:-}" in
    --b64)   WANT_B64=1; shift ;;
    -*)      die "未知参数: $1（可用: --b64）" ;;
esac
OUTARG=${1:-}

# ---------- 1. 生成 JSON 到临时文件 ----------
mkdir -p "$MODDIR/custom" 2>/dev/null
_ec_json=$MODDIR/custom/.ofz_export.$$.json
cleanup() { rm -f "$_ec_json"; }
trap cleanup EXIT HUP INT TERM

# 存在的文件才交给 awk：缺失的键 awk 见不到，END 里就按空串输出，
# 正好等于「这个文件本来就没有」。
_ec_files=""
for _ec_p in $CFG_PATHS; do
    [ -f "$_ec_p" ] && _ec_files="$_ec_files $_ec_p"
done

# 一个文件都不在时**必须在这里停住**：awk 拿不到任何文件操作数会转去读
# stdin，而桥接下面那是个不会关的管道 —— 一路挂到 15s 超时才被掐死，
# 用户只看到"导出失败"。这里换成一句人话。
[ -n "$_ec_files" ] || die "custom/ 下 5 个配置文件一个都不存在，没有可导出的内容"

# 时间戳给文件名和 JSON 里各一份：文件名给人和文件管理器看，
# JSON 里那份是「这份备份是什么时候导的」的自述。
_ec_stamp=$(date +%Y%m%d_%H%M%S)
_ec_now=$(date '+%Y-%m-%d %H:%M:%S')

awk -v keys="$CFG_KEYS" \
    -v appname="onetomb_ballast" -v ts="$_ec_now" \
    -v mode="$(read_mode)" '
BEGIN {
    nk = split(keys, K, " ")
}
# 注释行不进备份。conf 里那段说明头每份都带、还随版本变，塞进 JSON 只会
# 让备份变大、diff 变花，而恢复时它又毫无用处。
# **这个 next 必须在下面那条无模式规则之前** —— awk 的规则是按序比对的，
# 少了它，说明头会被当成正文累进 BUF。
/^[ \t]*#/ { next }
{
    # 键 = 文件名（见脚本头）。同一文件的所有行累到 BUF[k]。
    k = FILENAME
    sub(/^.*\//, "", k)
    if (!(k in SEEN)) { SEEN[k] = 1; BUF[k] = "" }
    BUF[k] = BUF[k] $0 "\n"
}
END {
    print "{"
    print "  \"app\": \"" appname "\","
    print "  \"version\": 1,"
    printf "  \"exportedAt\": \"%s\",\n", ts
    printf "  \"mode\": \"%s\",\n", mode
    print "  \"files\": {"

    # 按 keys= 给的顺序输出，**不能用 for (k in BUF)** —— awk 的数组遍历顺序
    # 不定，同一份配置导出两次内容却不同，是没法写断言的那类问题。
    for (i = 1; i <= nk; i++) {
        k = K[i]
        v = (k in BUF) ? BUF[k] : ""

        # 这里**没有**行尾校正了。原来靠 wc -c 的真实字节数判断「最后一行
        # 有没有换行符」，注释行一剔，两个长度再也对不上，那套判据就失效。
        # 代价：末尾本来没换行的文件会被补上一个。值语义上没差别（读取侧
        # 一律跳过注释和空行），且导出→导入→再导出是幂等的 —— 第一次就把
        # 状态规整掉了，第二次起逐字节一致。

        esc = v
        # 这四个 gsub 的**顺序不能换**，实测过：先转引号再转反斜杠会把 \" 里的
        # 反斜杠又转一遍，产出 \\" 这种坏串。反斜杠必须第一个处理。
        gsub(/\\/, "\\\\", esc)
        gsub(/"/,  "\\\"", esc)
        gsub(/\r/, "\\r", esc)
        gsub(/\t/, "\\t", esc)
        gsub(/\n/, "\\n", esc)

        # 剩下的 <0x20 控制字符走 \u00XX。onetrueawk 没有 ord()，
        # 用 sprintf("%c", i) 反查（真机实测 i=1..31 逐字节精确）。
        # \n \r \t 上面已经换掉了，这里扫不到它们。
        for (j = 1; j < 32; j++) {
            gsub(sprintf("%c", j), sprintf("\\u%04x", j), esc)
        }

        sep = (i < nk) ? "," : ""
        # 数据一律走 %s，绝不 printf <变量> —— conf 是用户可编辑的，
        # 里面出现 % 就会把格式串吃掉。
        printf "    \"%s\": \"%s\"%s\n", k, esc, sep
    }

    print "  }"
    print "}"
}
' $_ec_files > "$_ec_json" || die "生成 JSON 失败"

# ---------- 2. 自检 ----------
[ -s "$_ec_json" ] || die "生成的 JSON 为空"

# 末字符要先把结构换行去掉再看，否则 tail -c 1 拿到的是换行符。
# 字符串里的换行是 \n（反斜杠+n）两个字节，不受 tr 影响。
_ec_last=$(tr -d '\n' < "$_ec_json" | tail -c 1)
[ "$_ec_last" = "}" ] || die "生成的 JSON 末字符不是 }（实际: ${_ec_last:-空}）"

# 5 个键一个不能少。靠 basename 认文件，万一 lib.sh 的路径常量被改名，
# awk 会安静地输出一个空串 —— 这条就是拦那种情况的。
for _ec_k in $CFG_KEYS; do
    grep -q "\"$_ec_k\":" "$_ec_json" ||
        die "内部错误: JSON 里缺少 $_ec_k（lib.sh 的路径常量被改过？）"
done

# ---------- 3. 落盘 ----------
_ec_name=OFreezer_config_$_ec_stamp.json
_ec_dest=""

if [ -n "$OUTARG" ]; then
    [ -d "$OUTARG" ] || die "输出目录不存在: $OUTARG"
    cp -f "$_ec_json" "$OUTARG/$_ec_name" || die "写入失败: $OUTARG/$_ec_name"
    _ec_dest=$OUTARG
else
    for _ec_d in /sdcard/Download /storage/emulated/0/Download /data/local/tmp; do
        [ -d "$_ec_d" ] || continue
        if cp -f "$_ec_json" "$_ec_d/$_ec_name" 2>/dev/null; then
            _ec_dest=$_ec_d
            break
        fi
    done
    [ -n "$_ec_dest" ] ||
        die "找不到可写的输出目录（试过 /sdcard/Download 与 /data/local/tmp）"
fi

chmod 644 "$_ec_dest/$_ec_name" 2>/dev/null

_ec_size=$(wc -c < "$_ec_dest/$_ec_name" 2>/dev/null | tr -d ' \t\r\n')
case "$_ec_size" in ''|*[!0-9]*) die "读取备份大小失败"; esac

log "EXPORT_CONFIG: $_ec_dest/$_ec_name（$_ec_size 字节）"

# ---------- 4. 输出 ----------
# 三个分支互斥。「没要 --b64」和「太大了」**不能**并成一个 else ——
# 并了之后 `sh config.sh export`（脚本头自己推荐的手工用法）会把 6KB 的
# 备份报成 toolarge=1，而前端看到这个键就会去提示"备份较大，请用文件管理器取走"。
if [ "$WANT_B64" -eq 0 ]; then
    printf 'path=%s;bytes=%s\n' "$_ec_dest/$_ec_name" "$_ec_size"
elif [ "$_ec_size" -le 98304 ]; then
    # -w 0 不能省：toybox 的 base64 默认 76 折行，实测 24000 字符会变成 316 行，
    # 而桥接只回传最后一行。末尾那个换行也一并去掉，保证整行只有一个记录。
    _ec_b64=$(base64 -w 0 < "$_ec_dest/$_ec_name" | tr -d '\r\n')
    printf 'path=%s;bytes=%s;b64=%s\n' "$_ec_dest/$_ec_name" "$_ec_size" "$_ec_b64"
else
    printf 'path=%s;bytes=%s;toolarge=1\n' "$_ec_dest/$_ec_name" "$_ec_size"
fi

    ;;

# ================================================================ import
import)
# 持久副本。导入不可逆，「导错了想回去」除这份没有别的救命绳 ——
# 所以它不跟着 $$ 走，也不在 trap 里清。
PREVDIR=/data/local/tmp/ofz_config_prev

# ---------- 0. 参数 ----------
SRC_MODE=""
SRC_ARG=""
case "${1:-}" in
    --newest)
        [ $# -eq 1 ] || die "用法: config.sh import --newest"
        SRC_MODE=newest
        ;;
    --file)
        [ $# -eq 2 ] || die "用法: config.sh import --file <路径>"
        SRC_MODE=file
        SRC_ARG=$2
        ;;
    -?)
        die "未知参数: $1（可用: <base64> / --file <路径> / --newest）"
        ;;
    "")
        die "用法: config.sh import <base64> | --file <路径> | --newest"
        ;;
    *)
        [ $# -eq 1 ] || die "用法: config.sh import <base64>"
        SRC_MODE=b64
        SRC_ARG=$1
        ;;
esac

# ---------- 1. --newest：只解析路径 ----------
if [ "$SRC_MODE" = newest ]; then
    # 按优先级找一个目录，取它下面最新的那份。不跨目录比时间 ——
    # 正常情况下 5 分钟的导出间隔远大于扫描耗时，真要比还得处理
    # toybox 的 date 没有 -r（拿不到 mtime），不值当。
    _ic_found=""
    for _ic_d in /sdcard/Download /storage/emulated/0/Download /data/local/tmp; do
        [ -d "$_ic_d" ] || continue
        # 文件名是 OFreezer_config_<时间戳>.json，没有空格，ls -t 安全
        _ic_found=$(ls -t "$_ic_d"/OFreezer_config_*.json 2>/dev/null | head -n 1)
        if [ -n "$_ic_found" ] && [ -f "$_ic_found" ]; then
            printf 'path=%s\n' "$_ic_found"
            exit 0
        fi
    done
    die "找不到任何备份文件（找过 /sdcard/Download、/storage/emulated/0/Download、/data/local/tmp）"
fi

# ---------- 2. 把 JSON 落到临时文件 ----------
# 临时目录放 /data/local/tmp，不放 $MODDIR/custom/ —— 那边是 gen_runtime.sh
# 的扫描范围，哪怕只是多一个点开头的目录也没必要去试探它的口径。
_ic_dir=/data/local/tmp/.ofz_import.$$
rm -rf "$_ic_dir"
mkdir -p "$_ic_dir" || die "无法创建临时目录: $_ic_dir"

_ic_json=$_ic_dir/in.json
_ic_err=$_ic_dir/err

# 回滚目录也交给 trap 清：脚本正常跑完时它已经没用了，持久副本还在。
_ic_prev=$MODDIR/custom/.ofz_prev.$$
cleanup() { rm -rf "$_ic_dir" "$_ic_prev"; }
trap cleanup EXIT HUP INT TERM

if [ "$SRC_MODE" = b64 ]; then
    SRC_DESC="粘贴的 base64"
    # tr 在 base64 -d 之前：命令行/剪贴板带进来的换行和空格会被 toybox
    # 静默当成结束点，不先去掉就会解出半份而 rc 仍是 0。
    printf '%s' "$SRC_ARG" | tr -d ' \t\r\n' | base64 -d > "$_ic_json" 2>/dev/null
    [ -s "$_ic_json" ] || die "base64 解码后是空的（备份内容不完整？）"
else
    SRC_DESC="$SRC_ARG"
    [ -e "$SRC_ARG" ] || die "文件不存在: $SRC_ARG"
    [ -f "$SRC_ARG" ] || die "不是普通文件: $SRC_ARG"
    [ -s "$SRC_ARG" ] || die "文件是空的: $SRC_ARG"
    cp -f "$SRC_ARG" "$_ic_json" || die "读取失败: $SRC_ARG"
fi

# ---------- 3. 结构校验（此时还一个 conf 都没碰）----------
# 下面所有 awk 的错误信息通过 $errfile 回传再由 shell 打到 stderr。
# 不写 /dev/stderr：这是 onetrueawk 的扩展，能用也不该在这种
# 「错了就改不回来」的脚本里押注一个扩展行为。
# 回传时必须走 err() 而不是裸 cat —— 前端和日志认的是「ERR: 」这个前缀，
# 一条不带前缀的裸消息会被当成「没有错误信息」，用户只看到一片空白。

# 3.1 version
_ic_ver=$(awk -v errfile="$_ic_err" '
    function isws(c) { return (c == " " || c == "\t" || c == "\r" || c == "\n") }
    function fail(m) { print m > errfile; exit 1 }
    { s = s $0 "\n" }
    END {
        p = index(s, "\"version\"")
        if (p == 0) fail("备份里没有 version 字段")
        i = p + 9
        n = length(s)
        while (i <= n && isws(substr(s, i, 1))) i++
        if (i > n || substr(s, i, 1) != ":") fail("version 字段格式坏了（冒号不在预期位置）")
        i++
        while (i <= n && isws(substr(s, i, 1))) i++
        if (i <= n && substr(s, i, 1) == "\"") i++          # 容忍 "1" 这种写法
        v = ""
        while (i <= n && (c = substr(s, i, 1)) >= "0" && c <= "9") { v = v c; i++ }
        print v
    }
' "$_ic_json") || { err "$(cat "$_ic_err" 2>/dev/null)"; exit 1; }

[ "$_ic_ver" = "1" ] ||
    die "备份的 version 不认识: ${_ic_ver:-空}（本机只认 version 1）"

# 3.2 app + 5 个文件的值，用同一个提取器（app 的值也是 JSON 字符串）
#
# 快路径 / 慢路径的分工见文件末尾的说明。
EXTRACT='
    function isws(c) { return (c == " " || c == "\t" || c == "\r" || c == "\n") }
    function fail(m) { print m > errfile; exit 1 }
    function hexv(c,   n) { n = index("0123456789abcdef", tolower(c)); return (n > 0) ? n - 1 : -1 }
    # 闭引号之后必须是逗号或右花括号。这一条是给「匹配到的闭引号其实不是闭引号」
    # 兜底的：JSON 被截断或改坏时，状态机可能把后面的 , 当字面量吃进去、把下一个
    # 键的开引号当成闭引号，于是**安安静静导进一个错的值**。没有这条就只能靠运气。
    function tail(t,   k, c) {
        k = 1
        while (k <= length(t) && isws(substr(t, k, 1))) k++
        if (k > length(t)) fail("JSON 在 " key " 的值之后就没东西了（备份被截断？）")
        c = substr(t, k, 1)
        if (c != "," && c != "}") fail("JSON 里 " key " 的值后面既不是逗号也不是右花括号（备份被改坏了？）")
    }
    # 忠实拼接：**不能**用 export 那边的 `s = s $0 "\n"`。那边是写出、需要知道
    # 真实字节数所以另配 wc -c 校正；这边是读取，凭空给文件尾巴补一个换行会让
    # 「值以孤立反斜杠结尾」这种截断看起来像「反斜杠加换行」，报错指向错误的方向。
    { s = s (NR > 1 ? "\n" : "") $0 }
    END {
        pat = "\"" key "\""
        p = index(s, pat)
        if (p == 0) fail("备份里缺少 " key)

        i = p + length(pat)
        n = length(s)
        while (i <= n && isws(substr(s, i, 1))) i++
        if (i > n || substr(s, i, 1) != ":") fail(key " 后面不是冒号（JSON 结构坏了）")
        i++
        while (i <= n && isws(substr(s, i, 1))) i++
        if (i > n || substr(s, i, 1) != "\"") fail(key " 的值不是字符串")
        i++

        rest = substr(s, i)

        # 快路径：闭引号**之前**没有反斜杠时，遇到的第一个引号必然是真的分隔符。
        # 注意判据是「闭引号之前」而不是「整个 rest 里有没有反斜杠」—— rest 一直
        # 延伸到文件末尾，后面几个文件的值里几乎必然有转义，拿整个 rest 判会让
        # 快路径永远走不到。
        q = index(rest, "\"")
        if (q == 0) fail(key " 的值没有闭引号（备份被截断？）")
        head = substr(rest, 1, q - 1)
        if (index(head, "\\") == 0) { printf "%s", head; tail(substr(rest, q + 1)); exit 0 }

        # 慢路径：值里有转义。逐字符左到右扫，见到 \\" 就把它当一个整体吃掉。
        # 正因为转义序列总是被整段消费掉，**停在循环顶端的引号必然是真正的闭
        # 引号** —— 不需要去数闭引号前面有几个连续反斜杠。那个奇偶判定
        # （偶数个反斜杠时闭引号是真的）是这套东西里最容易写错的地方，
        # 写成状态机它就不存在了。
        m = split(rest, A, "")
        j = 1
        while (j <= m) {
            c = A[j]
            if (c == "\\") {
                if (j + 1 > m) fail(key " 的值以一个孤立的反斜杠结尾（备份被截断？）")
                e = A[j + 1]
                if (e == "u") {
                    if (j + 5 > m) fail(key " 的值里有不完整的 \\u 转义（备份被截断？）")
                    h0 = hexv(A[j+2]); h1 = hexv(A[j+3]); h2 = hexv(A[j+4]); h3 = hexv(A[j+5])
                    if (h0 < 0 || h1 < 0 || h2 < 0 || h3 < 0)
                        fail(key " 的值里有非十六进制的 \\u 转义")
                    code = ((h0 * 16 + h1) * 16 + h2) * 16 + h3
                    if (code > 127)
                        fail(key " 的值里有不支持的转义码位（只认 \\u00XX 且 X<=7F，遇到的是 \\u" \
                             A[j+2] A[j+3] A[j+4] A[j+5] "）")
                    printf "%s", sprintf("%c", code)
                    j += 6
                }
                else if (e == "n")  { printf "%s", "\n"; j += 2 }
                else if (e == "r")  { printf "%s", "\r"; j += 2 }
                else if (e == "t")  { printf "%s", "\t"; j += 2 }
                else if (e == "\\") { printf "%s", "\\"; j += 2 }
                else if (e == "\"") { printf "%s", "\""; j += 2 }
                else if (e == "/")  { printf "%s", "/";  j += 2 }
                else fail(key " 的值里有不认识的转义：反斜杠加 " e "（备份被改过？）")
            }
            else if (c == "\"") {
                # split(rest, A, "") 是逐字节切（设备 awk 字节导向），
                # 所以 A[j] 就是 rest 的第 j 个字节，下标可以直接换算。
                tail(substr(rest, j + 1))
                exit 0
            }
            else {
                printf "%s", c
                j++
            }
        }
        fail(key " 的值没有闭引号（备份被截断？）")
    }
'

_ic_app=$(awk -v key=app -v errfile="$_ic_err" "$EXTRACT" "$_ic_json") ||
    { err "$(cat "$_ic_err" 2>/dev/null)"; exit 1; }
[ "$_ic_app" = "onetomb_ballast" ] ||
    die "这不是本模块的配置备份（app=${_ic_app:-空}）"

for _ic_k in $CFG_KEYS; do
    awk -v key="$_ic_k" -v errfile="$_ic_err" "$EXTRACT" "$_ic_json" > "$_ic_dir/$_ic_k" ||
        { err "$(cat "$_ic_err" 2>/dev/null)"; exit 1; }
done

# 3.3 档位。read_mode() 对非法档位是**静默回落 balanced** 的（lib.sh 里有注释），
# 所以这一条不拦就永远没人发现：文件里写着 turbo，界面显示均衡，两边都对不上。
# 判法和 lib.sh 的 read_mode 完全一致（第一行非注释非空内容、去掉空白）。
# **空 / 只有注释是合法的**：那正是「没有记录档位」的状态，read_mode 会回落
# balanced，跟导入前一模一样。在这里拒绝它反而会造出「自己的备份恢复不了自己」。
_ic_m=$(awk '
    { t = $0; sub(/\r$/, "", t) }
    t ~ /^[ \t]*#/ { next }
    t ~ /^[ \t]*$/ { next }
    { gsub(/[ \t]/, "", t); print t; exit }
' "$_ic_dir/mode.conf" 2>/dev/null)
if [ -n "$_ic_m" ]; then
    case "$_ic_m" in
        conservative|balanced|aggressive|custom) ;;
        *) die "备份里的 mode.conf 档位不认识: $_ic_m" ;;
    esac
fi

# ---------- 4. 备份现有配置 ----------
# 只备份**存在**的文件。还原时「备份目录里没有」就等于「原来就没有」，
# 于是删掉 —— 不能用「文件不存在就当无事发生」，那会把导入新建出来的
# 文件留在原地，导入就不再是可逆的了。
rm -rf "$_ic_prev"
mkdir -p "$_ic_prev" || die "无法创建回滚目录: $_ic_prev"
rm -rf "$PREVDIR"
mkdir -p "$PREVDIR" 2>/dev/null

for _ic_p in $CFG_PATHS; do
    [ -f "$_ic_p" ] || continue
    _ic_b=${_ic_p##*/}
    cp -f "$_ic_p" "$_ic_prev/$_ic_b" || die "备份 $_ic_b 失败，未做任何修改"
    cp -f "$_ic_p" "$PREVDIR/$_ic_b" 2>/dev/null
done

restore_prev() {
    for _rp in $CFG_PATHS; do
        _rb=${_rp##*/}
        if [ -f "$_ic_prev/$_rb" ]; then
            cp -f "$_ic_prev/$_rb" "$_rp" 2>/dev/null
            chmod 644 "$_rp" 2>/dev/null
        else
            rm -f "$_rp" 2>/dev/null
        fi
    done
}

# ---------- 5. 写回 ----------
for _ic_p in $CFG_PATHS; do
    _ic_b=${_ic_p##*/}
    if ! cp -f "$_ic_dir/$_ic_b" "$_ic_p"; then
        restore_prev
        die "写入 $_ic_b 失败，已回滚到导入前的配置"
    fi
    chmod 644 "$_ic_p" 2>/dev/null
done

# ---------- 6. 应用 ----------
# apply.sh 内部会跑 gen_runtime.sh 并重新挂载 —— 等于拿**既有的那个唯一
# 校验器**再验一遍导入进来的内容。这正是不在导入侧自己复刻一遍「合法的
# rules.conf 长什么样」的理由：复刻一份只会造出两边口径不一致的新坑。
#
# stdout 必须掐掉：apply.sh 成功时会往 stdout 打 «OK: 已挂载 …»，不拦的话
# 本脚本的 stdout 就变成两行，而桥接只回传**最后一行**（webroot/core.js 里
# splitRecords 的注释），前端拿到的就只剩后半截。stderr 不拦 —— 失败时
# apply.sh 自己的 ERR: 得让用户看见。
if ! sh "$MODDIR/bin/apply.sh" >/dev/null; then
    restore_prev
    # 必须重跑，理由见文件头第 3 条
    sh "$MODDIR/bin/apply.sh" >/dev/null 2>&1
    die "导入失败，已回滚到导入前的配置（原样备份仍在 $PREVDIR）"
fi

log "IMPORT_CONFIG: $SRC_DESC"
ok "已导入 5 项配置（档位 $(read_mode)，来源 $SRC_DESC），导入前的配置备份在 $PREVDIR"

    ;;

*)
    err "用法: config.sh export [--b64] [输出目录] | config.sh import <base64>|--file <路径>|--newest"
    exit 1
    ;;
esac
