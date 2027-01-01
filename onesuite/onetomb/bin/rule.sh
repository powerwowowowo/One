#!/system/bin/sh
# rule.sh - 所有「改列表」的入口（自定义规则 / IM 列表 / 屏蔽预设项）
#
# 用法:
#   rule.sh set <pkg> <inherit> <quota> <bgMode> <net> <gps> [enabled]
#       新增或修改一条自定义冻结规则（写 custom/rules.conf）
#       quota / bgMode 为 "-" 表示不输出该属性；enabled 缺省为 1。
#       行序 = 首次添加顺序，不是修改顺序。幂等。
#   rule.sh del <pkg>
#       删掉这条自定义规则。幂等，本来就没有时同样返回 OK。
#   rule.sh clear
#       清空所有自定义内容（见下面 clear 分支的说明）。
#   rule.sh im <pkg> <0|1>
#       1 = 加入 IM 列表：base 里没有的话，生成 merged.xml 时补一行 <imPkg>
#       0 = 移出 IM 列表：base 里有的话，生成 merged.xml 时屏蔽掉那一行
#   rule.sh imdel <pkg>
#       撤销该包的 IM 自定义设置，回到 base 默认。
#       与 `im <pkg> 0` 的区别（前端两处入口分别对应这两个）：
#         imdel <pkg>   删掉自定义设置。该包若是 base 预置的 IM，会重新回到
#                       IM 列表；若不是，则从界面消失。
#         im <pkg> 0    明确排除。base 里是 IM 也照样屏蔽，留在界面上。
#   rule.sh hide <pkg> <0|1>
#       1 = 屏蔽 base 里的预设 <SysBlackApp> 块，0 = 恢复。幂等。
#
# 所有入参都做白名单校验后才落盘：字段会被拼进 XML 属性，
# 不校验就会有属性注入风险。
#
# 六个子命令写的是四份不同的文件，但共用同一条铁律：
# **只写 custom/ 下那一个文件，sys_elsa_config_list.xml 与
# official_elsa_config_list.xml 一字不动。** 改动要跑一次 apply
# （或重新挂载）才生效。
#
# 真正的读改写逻辑在 lib.sh 的 set_override / drop_override / keep_comments，
# 这里只负责解析参数、校验、调用、报文案 —— 所以四个旧脚本拼起来也没多少肉。
#
# 历史：set_rule.sh + del_rule.sh 先并成 rule.sh，set_im.sh + del_im.sh 并成 im.sh；
# 5.3 又把 im.sh、clear_rules.sh、hide_app.sh 一起收了进来，成了现在这一个入口。
# 那六个文件名如今只剩历史意义，别再满仓库去找它们。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

_cmd=$1
[ $# -gt 0 ] && shift

case "$_cmd" in
# ------------------------------------------------------------------- set
set)
    PKG=$1; INH=$2; QUOTA=$3; BGMODE=$4; NET=$5; GPS=$6; EN=$7
    [ -n "$EN" ] || EN=1

    [ -n "$PKG" ] || die "用法: rule.sh set <pkg> <inherit> <quota> <bgMode> <net> <gps> [enabled]"

    valid_pkg            "$PKG"    || die "非法包名: $PKG（只允许字母数字点下划线，且必须含点）"
    valid_inherit        "$INH"    || die "非法 inherit: $INH"
    valid_num_or_absent  "$QUOTA"  || die "非法 quota: $QUOTA（非负整数，或 - 表示不输出）"
    valid_num_or_absent  "$BGMODE" || die "非法 bgMode: $BGMODE（非负整数，或 - 表示不输出）"
    valid_flag           "$NET"    || die "非法 net: $NET（0 或 1）"
    valid_flag           "$GPS"    || die "非法 gps: $GPS（0 或 1）"
    valid_flag           "$EN"     || die "非法 enabled: $EN（0 或 1）"

    NEW="$PKG|$INH|$QUOTA|$BGMODE|$NET|$GPS|$EN"

    # 原地顶替：命中就换掉那一行（保留首次出现的位置），没命中才追加。
    set_override "$RULES" "$PKG" "$NEW"

    log "SET_RULE: $NEW"
    ok "已设置规则: $NEW"
    ;;

# ------------------------------------------------------------------- del
del)
    PKG=$1
    [ -n "$PKG" ] || die "用法: rule.sh del <pkg>"
    valid_pkg "$PKG" || die "非法包名: $PKG"

    if [ ! -f "$RULES" ]; then
        ok "规则文件不存在，无需删除"
        exit 0
    fi

    drop_override "$RULES" "$PKG"; _rc=$?
    if [ "$_rc" = 3 ]; then
        ok "规则不存在（$PKG），无需删除"
        exit 0
    fi

    log "DEL_RULE: $PKG"
    ok "已删除规则: $PKG"
    ;;

# ----------------------------------------------------------------- clear
clear)
    # 管四个东西：
    #   custom/rules.conf   —— 用户自定义的冻结规则
    #   custom/hidden.conf  —— 「移除预设项」的屏蔽名单
    #   custom/params.conf  —— 全局参数覆盖层
    #   custom/mode.conf    —— 预设档位（复位成 balanced）
    #
    # 都用重定向就地截断而不是 mv，保持 inode 不变。
    #
    # hidden.conf 一开始漏掉了，「清空」后被移除的预设项不复原 —— 5.0 的 bug。
    # params.conf 是同一类漏：用户覆盖就那几样，「清空」就该清干净，不能只清
    # 界面上看得见的那部分。三个文件都归用户层，所以都在这里一起清。
    #
    # mode.conf 是第三处同类的漏：选了保守/激进档的话，params.conf 里那 12 行
    # 是「档位」写的、不是用户一行行敲的，清掉 params.conf 却把档位留在「激进」，
    # 界面就会显示激进档配一组空参数，自相矛盾。清空 = 回到优化版默认 = 均衡。
    #
    # 注意 IM 列表（im.conf）不在此列 —— 「清空」按钮的文案明确说了它不受影响。
    mkdir -p "$MODDIR/custom" 2>/dev/null

    cat > "$RULES" <<'RULES_EOF'
# 用户自定义层 —— 唯一可写的配置文件
# 格式: pkg|inherit|quota|bgMode|net|gps|enabled
#   inherit : lcdon / lcdoff / night / lcdoffSkipMS / nightSkipMS
#             extremeFg / charging / fastFreeze / minSystem
#   quota   : 冻结配额(毫秒)，非负整数；"-" 表示不输出该属性
#   bgMode  : 后台模式位掩码，非负整数；"-" 表示不输出该属性
#   net,gps : 0 / 1
#   enabled : 1 生效，0 忽略（条目保留但不参与合并）
#
# 语义：本文件提到的 App 会「完全替换」优化版 base 中的同名策略
#       （inherit/quota/bgMode/net/gps 全部以本文件为准），
#       未提到的 App 沿用优化版 base 的策略。
#       sys_elsa_config_list.xml 与 official_elsa_config_list.xml 永不被修改。
#
# 示例:
# com.tencent.mm|lcdon|800000|257|0|0|1
RULES_EOF

    chmod 644 "$RULES" 2>/dev/null

    # 复位屏蔽名单：只留 # 注释行和空行，包名行全删。
    keep_comments "$HIDDEN"
    chmod 644 "$HIDDEN" 2>/dev/null

    # 复位参数覆盖层：同样只留注释行，覆盖项全删 = 12 项全部回 base 默认。
    keep_comments "$PARAMS"
    chmod 644 "$PARAMS" 2>/dev/null

    # 复位档位。必须和上面那句一起做：单清 params.conf 会留下
    # 「档位=激进、参数=空」这种自相矛盾的状态。
    #
    # 先 keep_comments 再追加，而不是直接 printf 覆盖 —— mode.conf 的文件头
    # 写明了四个档各是什么意思，是给用户看的，不能清一次就没了。
    # （和 hidden/params 同样处理：保留各自的注释头。）
    keep_comments "$MODE"
    printf 'balanced\n' >> "$MODE"
    chmod 644 "$MODE" 2>/dev/null

    log "CLEAR_RULES"
    ok "已清空所有自定义规则"
    ;;

# ------------------------------------------------------------------ hide
hide)
    # 为什么需要它：
    #   base（sys_elsa_config_list.xml）是只读的，界面上的「删除规则」只能删
    #   custom/rules.conf 里的自定义行。base 自带的预设项删不掉 —— 把规则
    #   enabled 设成 0 只是「跳过覆盖」，base 块照样原样输出。要让它真的从
    #   生效配置里消失，只能在生成 merged.xml 时把那个块丢掉。
    #
    # 代价：被屏蔽的 App 不再受本模块的冻结策略管辖，会比原来更耗电。
    # 只想让某个 App 的策略回到别处去调，而不是彻底不管它，就不该用它。
    PKG=$1; ST=$2

    [ -n "$PKG" ] || die "用法: rule.sh hide <pkg> <0|1>"
    [ -n "$ST" ]  || die "用法: rule.sh hide <pkg> <0|1>"

    valid_pkg  "$PKG" || die "非法包名: $PKG（只允许字母数字点下划线，且必须含点）"
    valid_flag "$ST"  || die "非法状态: $ST（0 或 1）"

    mkdir -p "$MODDIR/custom" 2>/dev/null
    [ -f "$HIDDEN" ] || : > "$HIDDEN"

    TMP=$HIDDEN.$$
    awk -v pkg="$PKG" -v st="$ST" '
        BEGIN { found = 0; hit = 0 }
        {
            t = $0
            sub(/\r$/, "", t)
            if (t ~ /^[ \t]*#/ || t ~ /^[ \t]*$/) { print t; next }
            k = t; gsub(/^[ \t]+|[ \t]+$/, "", k)
            if (k == pkg) {
                hit++
                if (st == "1") { if (!found) { print pkg; found = 1 } }
                # st == 0：命中就丢弃，即从名单移除
                next
            }
            print t
        }
        END {
            if (st == "1" && !found) print pkg
            if (st == "0" && hit == 0) exit 3
        }
    ' "$HIDDEN" > "$TMP"
    _rc=$?

    case "$_rc" in
        0) ;;
        3) rm -f "$TMP"; ok "预设项 $PKG 本来就没被屏蔽，无需恢复"; exit 0 ;;
        *) rm -f "$TMP"; die "写入失败（awk exit=$_rc）" ;;
    esac

    cp -f "$TMP" "$HIDDEN" || { rm -f "$TMP"; die "写入 hidden.conf 失败"; }
    chmod 644 "$HIDDEN" 2>/dev/null
    rm -f "$TMP"

    log "HIDE_APP: $PKG|$ST"
    if [ "$ST" = "1" ]; then
        ok "已屏蔽预设项: $PKG"
    else
        ok "已恢复预设项: $PKG"
    fi
    ;;

# -------------------------------------------------------------------- im
im)
    PKG=$1; ST=$2

    [ -n "$PKG" ] || die "用法: rule.sh im <pkg> <0|1>"
    [ -n "$ST" ]  || die "用法: rule.sh im <pkg> <0|1>"

    valid_pkg  "$PKG" || die "非法包名: $PKG（只允许字母数字点下划线，且必须含点）"
    valid_flag "$ST"  || die "非法状态: $ST（0 或 1）"

    NEW="$PKG|$ST"

    set_override "$IMCONF" "$PKG" "$NEW"

    log "SET_IM: $NEW"
    if [ "$ST" = "1" ]; then
        ok "已加入 IM 列表: $PKG"
    else
        ok "已移出 IM 列表: $PKG"
    fi
    ;;

# ----------------------------------------------------------------- imdel
imdel)
    PKG=$1
    [ -n "$PKG" ] || die "用法: rule.sh imdel <pkg>"
    valid_pkg "$PKG" || die "非法包名: $PKG"

    if [ ! -f "$IMCONF" ]; then
        ok "IM 配置文件不存在，无需删除"
        exit 0
    fi

    drop_override "$IMCONF" "$PKG"; _rc=$?
    if [ "$_rc" = 3 ]; then
        ok "没有自定义 IM 设置（$PKG），无需删除"
        exit 0
    fi

    log "DEL_IM: $PKG"
    ok "已撤销 IM 设置: $PKG"
    ;;

*)
    err "用法: rule.sh set|del|clear|im|imdel|hide ...（详见 bin/rule.sh 开头的说明）"
    exit 1
    ;;
esac
