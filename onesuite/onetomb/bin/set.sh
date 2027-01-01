#!/system/bin/sh
# set.sh - 所有「改设置」的入口（参数 / 档位 / 启停）
#
# 用法:
#   set.sh param <标签> <属性> <值|->   设置或恢复一项全局参数（写 custom/params.conf）
#   set.sh mode  <档位>                 切换预设档位（conservative|balanced|aggressive|custom）
#   set.sh switch <enabled|disabled>    启用 / 停用模块
#
# 三个子命令写的是三份不同的文件，但都遵循同一条铁律：
# **base / official 两个 XML 一个字都不动，只写 custom/ 下唯一可写的那个文件。**
#
# 入参一律走白名单校验后才落盘：标签和属性必须命中 lib.sh 的 params_table()，
# 值必须是清单里标注的范围内非负整数。三样都过了，才可能拼进文件，
# 所以包名/属性注入这条路是堵死的。
#
# ---------------------------------------------------------------------------
# 为什么 mode / switch 自己调 apply.sh，而 param 不自己调
#
# param 只改一行，前端的 saveParam() 是「set.sh param → apply.sh →
# refresh()」，apply 挂了回滚的是**内存里那一行的显示**，文件本身改了就改了。
#
# mode 是一次性重写 12 行，switch 改的是整个挂载源。apply 要是挂了，只回滚
# 内存里的显示是不够的 —— 文件已经落盘了，界面就会显示「均衡」而文件里是
# 「激进」，这正是把档位落盘（而不是只存 localStorage）要消灭的那种不一致。
# 所以这两条必须由脚本自己兜：先把旧文件各留一份，apply 挂了就整个还原。
# 别为了"统一写法"把这三条改成同一种两段式。
# ---------------------------------------------------------------------------

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

_cmd=$1
[ $# -gt 0 ] && shift

case "$_cmd" in
# ----------------------------------------------------------------- param
param)
    TAG=$1; ATTR=$2; VAL=$3

    if [ -z "$TAG" ] || [ -z "$ATTR" ] || [ -z "$VAL" ]; then
        die "用法: set.sh param <标签> <属性> <值|->"
    fi

    # 必须命中清单。命不中就说明标签/属性拼错了，或者根本不是可开放的项。
    ROW=$(param_lookup "$TAG" "$ATTR") ||
        die "未知参数: $TAG|$ATTR（可用项见 bin/lib.sh 的 params_table()）"

    LO=$(printf '%s' "$ROW" | cut -d'|' -f5)
    HI=$(printf '%s' "$ROW" | cut -d'|' -f6)

    if [ "$VAL" != "-" ]; then
        valid_uint "$VAL" || die "非法值: $VAL（非负整数，或 - 表示恢复默认）"

        # 去掉前导零再比范围：mksh 的 [ -ge ] 对 "007" 这种有可能是按八进制解释的，
        # 先归一化最省心，顺便也让写进去的值好看。
        VAL=$(printf '%s' "$VAL" | sed 's/^0*//')
        [ -n "$VAL" ] || VAL=0

        if [ "$VAL" -lt "$LO" ] || [ "$VAL" -gt "$HI" ]; then
            die "超出范围: $VAL（$TAG|$ATTR 允许 $LO - $HI）"
        fi
    fi

    mkdir -p "$MODDIR/custom" 2>/dev/null
    [ -f "$PARAMS" ] || : > "$PARAMS"

    TMP=$PARAMS.$$
    awk -v tag="$TAG" -v attr="$ATTR" -v val="$VAL" '
        BEGIN { found = 0 }
        {
            t = $0
            sub(/\r$/, "", t)
            if (t ~ /^[ \t]*#/ || t ~ /^[ \t]*$/) { print t; next }
            n = split(t, f, "|")
            if (n >= 2) {
                a = f[1]; b = f[2]
                gsub(/^[ \t]+|[ \t]+$/, "", a)
                gsub(/^[ \t]+|[ \t]+$/, "", b)
                if (a == tag && b == attr) {
                    # val == "-" 就是恢复默认：命中即丢，不打印。
                    # val 有值时只认第一次命中，重复行会被顺手去重。
                    if (val != "-" && !found) { print tag "|" attr "|" val; found = 1 }
                    next
                }
            }
            print t
        }
        END { if (val != "-" && !found) print tag "|" attr "|" val }
    ' "$PARAMS" > "$TMP" || { rm -f "$TMP"; die "生成新参数文件失败"; }

    # 用 cp -f 覆盖而不是 mv：保持 inode。params.conf 本身没有被 bind mount，
    # 但和 rules.conf / hidden.conf 保持同一套写法，将来万一要挂也不会踩雷。
    cp -f "$TMP" "$PARAMS" || { rm -f "$TMP"; die "写入 params.conf 失败"; }
    chmod 644 "$PARAMS" 2>/dev/null
    rm -f "$TMP"

    if [ "$VAL" = "-" ]; then
        log "SET_PARAM: $TAG|$ATTR 恢复默认"
        ok "已恢复默认: $TAG|$ATTR"
    else
        log "SET_PARAM: $TAG|$ATTR|$VAL"
        ok "已设置参数: $TAG|$ATTR|$VAL"
    fi
    ;;

# ------------------------------------------------------------------ mode
mode)
    case "$1" in
        conservative|balanced|aggressive|custom) ;;
        *) die "用法: set.sh mode conservative|balanced|aggressive|custom" ;;
    esac

    # 档位落在 custom/mode.conf（一行四个词之一），它对参数的影响：
    #
    #   conservative  写 params.conf = 12 行覆盖，值 = base 按 mode_table() 的 ×1.5
    #   aggressive    同上，值 = base ÷2
    #   balanced      把 params.conf 复位成只剩注释 = 一行不写 = 全部回 base 原值
    #   custom        只改 mode.conf，**params.conf 一个字都不动**
    #
    # custom 之所以不动 params.conf：切到「自定义」的语义是「从当前这组值开始
    # 逐项微调」。把预设刚写进去的 12 行留着，用户才有得改；清掉的话他得先
    # 一项项填回预设值才能调，等于把预设又手抄一遍。
    NEW=$1
    OLD=$(read_mode)

    mkdir -p "$MODDIR/custom" 2>/dev/null
    [ -f "$MODE" ]   || : > "$MODE"    2>/dev/null
    [ -f "$PARAMS" ] || : > "$PARAMS"  2>/dev/null

    if [ "$OLD" = "$NEW" ]; then
        # 档位没变，不动任何参数文件 —— 手改过 params.conf 的话要留着。
        # 但仍要校正一次挂载，和 switch 子命令同样处理。
        sh "$MODDIR/bin/apply.sh" || die "已是 $NEW，但挂载校正失败"
        ok "已是 $NEW"
        exit 0
    fi

    # ---------- 备份（回滚用）----------
    # 用 $$ 区分同一次调用，别和别的脚本的临时文件撞上。
    # 四个名字必须互不相同 —— 尤其是 BAKP 和 TMP：它们都以 $PARAMS 开头，
    # 撞上的话「准备新内容」的那次 cp 会直接把备份覆盖掉，回滚就还原成
    # 改坏之后的文件了。
    BAKM=$MODE.$$.bak
    BAKP=$PARAMS.$$.bak
    TMP=$PARAMS.$$.new

    # 变量名不能叫 LINES：mksh 把 LINES 当保留变量（终端高度）在用，赋值不被接受
    # —— 实测不是被悄悄覆盖，而是直接 `...: unexpected '/'` 报错退出
    # （bash 下却能过，所以本地沙箱测不出来，只有真机 mksh 会炸）。
    # COLUMNS 同理。list.sh / info.sh 里已经各写过一遍这条。
    MODEROWS=$PARAMS.$$.rows

    # 任何一条退出路径都要清干净，不然 custom/ 下会积临时文件
    # —— list.sh apps 以前被这类残留坑过。
    cleanup() { rm -f "$BAKM" "$BAKP" "$TMP" "$MODEROWS"; }
    trap cleanup EXIT HUP INT TERM

    cp -f "$MODE"   "$BAKM" || die "备份 mode.conf 失败"
    cp -f "$PARAMS" "$BAKP" || die "备份 params.conf 失败"

    restore() {
        cp -f "$BAKM" "$MODE"   || rm -f "$MODE"
        cp -f "$BAKP" "$PARAMS" || rm -f "$PARAMS"
        chmod 644 "$MODE" "$PARAMS" 2>/dev/null
    }

    # ---------- 1. 写档位 ----------
    # 先 keep_comments 再追加，**不能**直接 `printf ... > "$MODE"` —— 那是就地截断，
    # 会把 mode.conf 顶上的说明头整个吃掉，文件从 1335 字节缩成 9 字节。
    # 功能上 read_mode 只看第一行非注释内容，缩了也能读对，所以这个 bug 不报错、
    # 只是把文档悄悄删掉 —— 属于「跑起来全绿、看文件才发现」的那一类。
    # rule.sh clear 复位档位时用的就是 keep_comments + 追加，两边保持一致。
    keep_comments "$MODE"
    printf '%s\n' "$NEW" >> "$MODE" || { restore; die "写入 mode.conf 失败"; }
    chmod 644 "$MODE" 2>/dev/null

    # ---------- 2. 按档位处理 params.conf ----------
    case "$NEW" in
        custom)
            # 一个字都不动，见上。
            ;;
        balanced)
            # 只剩注释头 = 没有任何覆盖 = 12 项全部回 base 原值。
            keep_comments "$PARAMS" || { restore; die "复位 params.conf 失败"; }
            chmod 644 "$PARAMS" 2>/dev/null
            ;;
        *)
            # 先取出这一档对应的 12 行（算法 + 参数），再逐行算实际数值。
            mode_table | awk -F'|' -v m="$NEW" \
                '$1 == m { print $2 "|" $3 "|" $4 "|" $5 }' > "$MODEROWS" \
                || { restore; die "读取档位参数表失败"; }

            [ -s "$MODEROWS" ] || { restore; die "档位 $NEW 在 mode_table 里没有任何参数"; }

            # 保留注释头，再把新算出来的 12 行摞上去。
            cp -f "$PARAMS" "$TMP" || { restore; die "准备 params.conf 失败"; }
            keep_comments "$TMP"

            # 用 while 从文件读，不用管道 —— 管道会开子 shell，
            # 里面 die 只结束那个子 shell，脚本会带着半个文件继续往下走。
            while IFS='|' read -r tag attr how arg; do
                [ -n "$tag" ] || continue

                ROW=$(param_lookup "$tag" "$attr") ||
                    die "mode_table 里有一项不在 params_table 里: $tag|$attr（两张表漂移了）"
                LO=$(printf '%s' "$ROW" | cut -d'|' -f5)
                HI=$(printf '%s' "$ROW" | cut -d'|' -f6)

                case "$how" in
                    set)
                        VAL=$arg
                        ;;
                    mul)
                        # 从 base 现读再乘，而不是把 12 个数字抄死在这里 ——
                        # base 一换（换过一次了）抄死的数就全作废，而 ×1.5 / ÷2
                        # 这个比例才是拍板时真正想要的东西。
                        B=$(base_attr "$tag" "$attr")
                        [ "$B" = "-" ] &&
                            die "base 里找不到 $tag|$attr 的当前值，无法按比例推算"
                        valid_uint "$B" ||
                            die "base 里的 $tag|$attr 不是非负整数: $B"
                        # 四舍五入到整数。当前 12 项按 ×1.5 / ÷2 都是整除的，
                        # 加 50 只是防以后 base 换个奇数。
                        VAL=$(( (B * arg + 50) / 100 ))
                        ;;
                    *)
                        die "mode_table 里的算法不认识: $how（只认 mul / set）"
                        ;;
                esac

                valid_uint "$VAL" || die "档位 $NEW 给 $tag|$attr 算出了非整数: $VAL"

                # 范围必须过一遍：params.conf 是 gen_runtime.sh 要校验的文件，
                # 在这里拦住能给出「哪一档的哪一项越界」这种有用的报错，
                # 而不是等到生成侧统一报一句"存在非法行"。
                if [ "$VAL" -lt "$LO" ] || [ "$VAL" -gt "$HI" ]; then
                    die "档位 $NEW 给 $tag|$attr 算出的 $VAL 超出范围 $LO-$HI"
                fi

                printf '%s|%s|%s\n' "$tag" "$attr" "$VAL" >> "$TMP" ||
                    die "写入 params.conf 临时文件失败"
            done < "$MODEROWS"

            # cp -f 而不是 mv：保持 inode。（params.conf 目前没被 bind mount，
            # 但和 param 子命令 / rules.conf 保持同一套写法，将来要挂也不踩雷。）
            cp -f "$TMP" "$PARAMS" || { restore; die "写入 params.conf 失败"; }
            chmod 644 "$PARAMS" 2>/dev/null
            ;;
    esac

    # ---------- 3. 生成并挂载（失败则两个文件一起还原）----------
    if ! sh "$MODDIR/bin/apply.sh"; then
        restore
        sh "$MODDIR/bin/apply.sh" >/dev/null 2>&1
        die "切换到 $NEW 失败，已回滚到 $OLD"
    fi

    log "MODE: $OLD → $NEW"
    ok "已切换到 $NEW"
    ;;

# ---------------------------------------------------------------- switch
switch)
    # 关键约定：
    #   · 只写 state，rules.conf 永远不动，用户自定义内容不丢
    #   · disabled 时挂载源换成 official_elsa_config_list.xml
    #   · 挂载失败会回滚 state，避免"状态已切换但实际没生效"
    case "$1" in
        enabled|disabled) ;;
        *) die "用法: set.sh switch enabled|disabled" ;;
    esac

    old=$(read_state)

    if [ "$old" = "$1" ]; then
        # 状态没变，但仍要确保挂载与之相符
        sh "$MODDIR/bin/apply.sh" || die "已是 $1，但挂载校正失败"
        ok "已是 $1"
        exit 0
    fi

    # echo 写带换行的值，与 lib.sh 的读取方式保持一致
    echo "$1" > "$STATE" || die "写入 state 失败"

    if ! sh "$MODDIR/bin/apply.sh"; then
        echo "$old" > "$STATE"
        sh "$MODDIR/bin/apply.sh" >/dev/null 2>&1
        die "切换到 $1 失败，已回滚到 $old"
    fi

    log "SWITCH: $old → $1"
    ok "已切换到 $1"
    ;;

*)
    err "用法: set.sh param <标签> <属性> <值|-> | mode <档位> | switch <enabled|disabled>"
    exit 1
    ;;
esac
