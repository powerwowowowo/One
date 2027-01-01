#!/system/bin/sh
# lib.sh - 公共路径常量、日志与校验函数
#
# 本文件只被 source，不直接执行。模块根目录从调用方的 $0 反推：
#   post-fs-data.sh / service.sh  → 模块根
#   bin/*.sh                      → 去掉末尾的 /bin
# 所以必须以 `. <路径>/lib.sh` 加载，且调用方 $0 需带路径或为裸文件名。

# ---------- 模块根目录推断 ----------
_lib_d=${0%/*}
[ "$_lib_d" = "$0" ] && _lib_d=.          # $0 无路径分隔符时，${0%/*} 会原样返回 $0
_lib_d=$(cd "$_lib_d" 2>/dev/null && pwd) || _lib_d=${0%/*}
case "$_lib_d" in
    */bin) MODDIR=${_lib_d%/bin} ;;
    *)     MODDIR=$_lib_d ;;
esac

# 兜底：调用方 cwd 与脚本位置不一致时上面会推错，回退到模块实际安装位置。
# 模块 id 固定为 onetomb_ballast，这里硬编码是可接受的最后防线。
if [ ! -f "$MODDIR/sys_elsa_config_list.xml" ]; then
    for _cand in /data/adb/modules/onesuite/onetomb \
                 /data/adb/modules_update/onesuite/onetomb \
                 /data/adb/modules/onetomb_ballast \
                 /data/adb/modules_update/onetomb_ballast; do
        if [ -f "$_cand/sys_elsa_config_list.xml" ]; then
            MODDIR=$_cand
            break
        fi
    done
fi

# ---------- 路径常量 ----------
TARGET=/data/oplus/os/bpm/sys_elsa_config_list.xml   # 系统固定读取的路径（挂载点）
BASE=$MODDIR/sys_elsa_config_list.xml                # 优化版 base（只读，永不修改）
OFFICIAL=$MODDIR/official_elsa_config_list.xml       # 官方原版（只读，永不修改）
RULES=$MODDIR/custom/rules.conf                      # 用户自定义层（唯一可写）
IMCONF=$MODDIR/custom/im.conf                        # IM 列表覆盖层（唯一可写）
HIDDEN=$MODDIR/custom/hidden.conf                    # 屏蔽 base 预设块的名单（唯一可写）
PARAMS=$MODDIR/custom/params.conf                    # 全局参数覆盖层（唯一可写）
MODE=$MODDIR/custom/mode.conf                        # 预设档位（唯一可写，一行四个词之一）
NAMES=$MODDIR/custom/app_names.conf                  # 包名→应用名 映射（用户可编辑，只读不校验）
RUNTIME=$MODDIR/runtime/merged.xml                   # 脚本生成，bind mount 的源
STATE=$MODDIR/state                                  # enabled / disabled
LOG=$MODDIR/tombstone_optimizer.log

# ---------- 日志轮转阈值 ----------
LOG_MAX_BYTES=65536
LOG_KEEP_LINES=500

# ---------- 输出 ----------
ok()  { echo "OK: $*"; }
err() { echo "ERR: $*" >&2; }
die() { err "$*"; exit 1; }

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null || return 0
    rotate_log
}

# 超过 LOG_MAX_BYTES 时只保留最后 LOG_KEEP_LINES 行。
# 用 cat 回写而不是 mv，保持日志文件 inode 不变。
rotate_log() {
    _sz=$(wc -c < "$LOG" 2>/dev/null | tr -d ' \t\r\n')
    case "$_sz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_sz" -le "$LOG_MAX_BYTES" ] && return 0
    _rt=$LOG.rot
    tail -n "$LOG_KEEP_LINES" "$LOG" > "$_rt" 2>/dev/null || { rm -f "$_rt"; return 0; }
    cat "$_rt" > "$LOG" 2>/dev/null
    rm -f "$_rt"
    return 0
}

# ---------- 输入校验 ----------
# 包名：只允许 [a-zA-Z0-9._]，非空且必须含点。
#
# 另外挡掉以点开头/结尾、以及含连续点的字符串。少了这三条，纯点串
# （".."、"." 这类）会因为「只含合法字符 + 含点」而被放行，然后被写进
# rules.conf / im.conf，最终变成 <SysBlackApp name=".."> 这种没人匹配得上的
# 元素。真实包名不会以点分段，所以挡掉它们不会有误伤。
valid_pkg() {
    case "$1" in
        ''|*[!a-zA-Z0-9._]*) return 1 ;;
        .*|*.)               return 1 ;;
        *..*)                return 1 ;;
    esac
    case "$1" in
        *.*) return 0 ;;
        *)   return 1 ;;
    esac
}

# 非负整数（空串不算）
valid_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# 0 / 1
valid_flag() {
    case "$1" in 0|1) return 0 ;; *) return 1 ;; esac
}

# inherit 允许值（共 9 个）
valid_inherit() {
    case "$1" in
        lcdon|lcdoff|night|lcdoffSkipMS|nightSkipMS|extremeFg|charging|fastFreeze|minSystem)
            return 0 ;;
        *) return 1 ;;
    esac
}

# quota / bgMode：非负整数，或 "-" 表示不输出该属性。
# base 里有 12 个块无 quota 属性、2 个块是 bgMode=""，用 "-" 与之对应。
valid_num_or_absent() {
    [ "$1" = "-" ] && return 0
    valid_uint "$1"
}

# ---------- 全局参数清单（唯一事实源）----------
# 输出 12 行：标签|属性|中文名|单位|下限|上限|分组|说明
#
# 这份清单是 params.conf / list.sh params / set.sh param 三处的共同依据：
# 读取侧照它输出，写入侧照它校验。**不要在别处再抄一份** —— 抄了就会漂移，
# 到时候界面能改的项和脚本认的项对不上，是排查起来最恶心的一类 bug。
#
# 标签/属性与 XML 的对应关系是实测钉死的（前辈 App 的哨兵实验，归一化 diff
# 恰好 12 行）。几点必须知道的：
#   · <lcdOffConfig> 在 base 里出现两次，第 876 行那个是
#     <lcdOffConfig callerName="" whitePkg="" blackPkg=""/>，一个属性都不带。
#     生成侧只替换「已存在」的属性，不会污染它。
#   · <recentTime value = "15000" /> 等号两侧有空格，生成侧的正则要容忍空白。
#   · <normal> 必须行首锚定，否则会误伤 <checkTime type="normal"> 和
#     <cpuHighLoad type="normal">。
#
# trafficConfig.speed 的单位官方 XML 里没有任何注释可查（只有 speed="50"
# 和同一行的 interval="5000"）。带采样间隔的速度阈值按 KB/s 计最贴合实际，
# 官方 50 = 50KB/s，量级也说得通。这一条是推断，不是文档实证。
params_table() {
    cat <<'PARAMS_EOF'
recentTime|value|最近使用判定时间|毫秒|0|3600000|冻结延迟|多久之内用过的应用算「最近使用」。这类应用冻结节奏更慢，调大可少杀刚切走的 App。
normal|RToM|普通应用 R→M 时间|毫秒|0|3600000|冻结延迟|普通应用切到后台后，多久从运行态（R）转入维护态（M）。调大 = 更晚开始收。
normal|MToF|普通应用 M→F 时间|毫秒|0|3600000|冻结延迟|普通应用在维护态停留多久后正式冻结（F）。这个值越大越不容易杀后台。
autoStart|RToM|自启动应用 R→M 时间|毫秒|0|3600000|冻结延迟|带自启动的应用转入维护态的时间。调大可让开机后这些应用多留一会儿。
autoStart|MToF|自启动应用 M→F 时间|毫秒|0|3600000|冻结延迟|带自启动的应用正式冻结前停留多久。
lcdOnConfig|RToM|亮屏 R→M 时间|毫秒|0|3600000|冻结延迟|亮屏时应用转入维护态的时间。亮屏下冻结本来就保守，比熄屏大得多是正常的。
lcdOnConfig|MToF|亮屏 M→F 时间|毫秒|0|3600000|冻结延迟|亮屏时应用正式冻结前停留多久。
lcdOffConfig|ffTotal|熄屏快速冻结数量|个|0|200|屏幕与清理|熄屏后单轮最多快速冻结多少个应用。
lcdOffConfig|ffInterval|快速冻结间隔|毫秒|0|3600000|屏幕与清理|熄屏后连续两轮快速冻结之间的间隔。
lcdOffConfig|interval|熄屏检查间隔|毫秒|0|3600000|屏幕与清理|熄屏后多久扫描一次可冻结的应用。调大可减少熄屏后的调度次数。
trafficConfig|speed|网速豁免阈值|KB/s|0|1000000|屏幕与清理|后台应用的传输速度超过此值时暂不冻结它。具体多久由下一项的豁免持续时间决定。
trafficConfig|trafficUnfreezeTime|网速豁免持续时间|毫秒|0|3600000|屏幕与清理|检测到网速活跃后，豁免冻结持续多久。调大可降低传文件、下载被打断的概率。
PARAMS_EOF
}

# ---------- 预设档位的参数清单（唯一事实源）----------
# 输出 24 行：模式|标签|属性|算法|参数
#
#   算法 mul <百分比>  → 值 = base 同名属性 × 百分比 ÷ 100
#   算法 set <绝对值>  → 值 = 绝对值（完全不看 base）
#
# 「均衡」**不在**这张表里 —— 它就是 base 原值，也就是 params.conf 一行不写。
# 硬塞一行 mul|100 只会得到一份和 base 一模一样的覆盖，界面上平白多 12 个
# 「已改」，而「均衡 = 什么都没动」这个语义也会被弄丢。
#
# 为什么要写成「算法 + 参数」而不是直接把 12 个数字抄两遍：
# base 一换（2026-09-27 就换过一次，169 块 → 83 块），抄死的数字就全部作废，
# 而 ×1.5 / ÷2 这个比例是拍板时真正想要的东西，让它跟着 base 走才对。
#
# 两项例外（ffTotal / speed）用 set：它们的量纲决定了"翻倍"没有意义 ——
# 熄灭后单轮冻结个数翻倍到 12 个、网速阈值翻到 75KB/s，都不是用户要的，
# 用户直接给了 6 / 10 和 75 / 25。
#
# 和 params_table() 一样，这份清单同时是 set.sh mode 的取值依据和校验依据。
# **不要在别处再抄一份。**
mode_table() {
    cat <<'MODE_EOF'
conservative|recentTime|value|mul|150
conservative|normal|RToM|mul|150
conservative|normal|MToF|mul|150
conservative|autoStart|RToM|mul|150
conservative|autoStart|MToF|mul|150
conservative|lcdOnConfig|RToM|mul|150
conservative|lcdOnConfig|MToF|mul|150
conservative|lcdOffConfig|ffTotal|set|6
conservative|lcdOffConfig|ffInterval|mul|150
conservative|lcdOffConfig|interval|mul|150
conservative|trafficConfig|speed|set|75
conservative|trafficConfig|trafficUnfreezeTime|mul|150
aggressive|recentTime|value|mul|50
aggressive|normal|RToM|mul|50
aggressive|normal|MToF|mul|50
aggressive|autoStart|RToM|mul|50
aggressive|autoStart|MToF|mul|50
aggressive|lcdOnConfig|RToM|mul|50
aggressive|lcdOnConfig|MToF|mul|50
aggressive|lcdOffConfig|ffTotal|set|10
aggressive|lcdOffConfig|ffInterval|mul|50
aggressive|lcdOffConfig|interval|mul|50
aggressive|trafficConfig|speed|set|25
aggressive|trafficConfig|trafficUnfreezeTime|mul|50
MODE_EOF
}

# 当前档位。非法值/文件缺失一律回 balanced —— 这是出厂状态，
# 也是那份"什么都没覆盖"的安全档。宁可静默回落也不要 die：
# 这个函数会被 info.sh status 调，档位文件被手改坏不该让整个状态页报错。
read_mode() {
    # 取第一行非注释、非空的内容。不能像 state 那样整文件 tr -d 掉空白 ——
    # custom/ 下的文件都带注释头（mode.conf 也不例外），拼起来会变成
    # "#说明balanced" 这种永远匹配不上的东西，然后静默回落成 balanced，
    # 于是"选了激进却显示均衡"。注释在这里是必须容忍的。
    _md=$(awk '
        { t = $0; sub(/\r$/, "", t) }
        t ~ /^[ \t]*#/ { next }
        t ~ /^[ \t]*$/ { next }
        { gsub(/[ \t]/, "", t); print t; exit }
    ' "$MODE" 2>/dev/null)
    case "$_md" in
        conservative|balanced|aggressive|custom) ;;
        *) _md=balanced ;;
    esac
    printf '%s\n' "$_md"
}

# 从优化版 base 里取一个元素的属性值：base_attr <标签> <属性>
# 取不到输出 "-"。取值口径必须和 gen_runtime.sh 的 set_attr_ws 完全一致，
# 否则「写进 params.conf 的值」和「base 里被覆盖的那个值」会错位。
base_attr() {
    awk -v tag="$1" -v key="$2" '
        # 行首锚定 + 标签名后必须紧跟分隔符，和 gen_runtime.sh 同一条规则：
        # 不锚定的话 <checkTime type="normal"> 会被当成 <normal>。
        $0 ~ "^[ \t]*<" tag "[ \t>/]" {
            # 属性名前面锚定 (^|[ \t])：不锚的话查 interval 会先在
            # <lcdOffConfig ... ffInterval="10000" interval="40000"> 里
            # 命中 ffInterval 的尾巴，把快速冻结间隔当成熄屏检查间隔。
            re = "(^|[ \t])" key "[ \t]*=[ \t]*\"[^\"]*\""
            if (match($0, re)) {
                m = substr($0, RSTART, RLENGTH)
                q1 = index(m, "\"")
                q2 = index(substr(m, q1 + 1), "\"") + q1
                print substr(m, q1 + 1, q2 - q1 - 1)
                found = 1
                exit
            }
        }
        END { if (!found) print "-" }
    ' "$BASE" 2>/dev/null
}

# 在 params_table 里查一项：param_lookup <标签> <属性>
# 命中则输出该行完整内容并返回 0；未命中返回 1。
param_lookup() {
    params_table | awk -F'|' -v t="$1" -v a="$2" '
        $1 == t && $2 == a { print; found = 1; exit }
        END { exit(found ? 0 : 1) }
    '
}

# ---------- 挂载状态 ----------
# 读取当前 bind mount 的源（绝对路径）；未挂载时输出空行。
#
# 注意：toybox 的 `mount` 对 bind mount 只显示底层块设备，例如
#   /dev/block/dm-78 on /data/oplus/os/bpm/sys_elsa_config_list.xml type f2fs (rw,...)
# 真正的源在 /proc/self/mountinfo 第 4 字段。该字段相对底层文件系统根，
# /data 前缀会被剥掉（实测 /data/adb/modules/X → /adb/modules/X），需补回。
current_mount_source() {
    _ms=$(awk -v t="$TARGET" '$5 == t { print $4; exit }' /proc/self/mountinfo 2>/dev/null)
    [ -z "$_ms" ] && return 0
    case "$_ms" in
        /data/*) printf '%s\n' "$_ms" ;;
        *)       printf '/data%s\n' "$_ms" ;;
    esac
}

# ---------- NoMount（nm）后端 ----------
#
# NoMount 是 KernelSU/APatch 的元模块（maxsteeel/nomount），用内核 VFS 层的
# 路径重定向代替 mount：不产生任何挂载记录，/proc/mounts 干净。
#
# 它**不拦截 mount(2)**，所以本模块原来的 bind mount 在它下面照常工作 ——
# 也就是说装不装 NoMount，老路子都能跑。这里加的第二条路只是让装了 NoMount
# 的机器可以改用 nm 规则，少一条挂载痕迹。
#
# 两条路都留着：nm 探测失败（没装 / LKM 没加载 / 版本对不上）就退回 bind，
# 保证「装了更干净，没装也能用」。
#
# nm 规则存在内核 RAM 里，重启即失效，每次开机都要重新注入 —— 这是它的设计，
# 不是缺陷，别写成「规则丢失」。
#
# 幂等性：内核 nm_add_rule 对 uid 0-0（默认范围）的同名虚拟路径是**原地替换**
# （nomount.c:1606-1613 replace=true），重复 add 不会 EEXIST，也没有「先删再
# 建」的空窗期。所以 apply.sh 可以直接 add，不需要 del + add。
NM_BIN=

# 找到可用的 nm 就把路径写进 NM_BIN 并返回 0。
# 三个候选路径对应 NoMount 把自己软链到各个 root 管理器 bin 目录的方式。
nm_init() {
    [ -n "$NM_BIN" ] && return 0
    for _ni_c in /data/adb/nomount/bin/nm /data/adb/ksu/bin/nm /data/adb/ap/bin/nm; do
        # 只判 -x 不够：LKM 没加载时二进制在，但任何规则操作都会失败。
        # `nm version` 要真的跟内核通一次信，是最便宜的活体探针。
        if [ -x "$_ni_c" ] && "$_ni_c" version >/dev/null 2>&1; then
            NM_BIN=$_ni_c
            unset _ni_c
            return 0
        fi
        # 二进制在但探测失败 = NoMount 装了却没起来（内核没打补丁 / LKM 加载失败 /
        # 被 bootloop 保护禁用）。这条日志是以后排查「为什么没用上 nm」的唯一线索。
        if [ -x "$_ni_c" ]; then
            log "NM_PROBE_FAIL: $_ni_c 存在但 version 无响应，退回 bind mount"
        fi
    done
    unset _ni_c
    return 1
}

# 从 `nm rule list` 取出某个虚拟路径当前的 real 源；没有规则就输出空。
#
# 非 --json 的输出格式是 `<virtual> -> <real>[ (opaque)][ [UID: ...]]`
# （userspace/src/nm.c:259-279）。设备上没有 jq，就按这个格式切，别引入解析依赖。
nm_rule_real() {
    [ -n "$NM_BIN" ] || return 0
    "$NM_BIN" rule list 2>/dev/null | awk -v t="$1" '
        BEGIN { p = t " -> "; n = length(p) }
        substr($0, 1, n) == p {
            s = substr($0, n + 1)
            sub(/ \(opaque\)$/, "", s)
            sub(/ \[UID:.*$/, "", s)
            print s
            exit
        }'
}

# 加一条映射规则。失败返回非 0，由调用方决定是否退回 bind。
nm_rule_add() {
    [ -n "$NM_BIN" ] || return 1
    "$NM_BIN" rule add "$1" "$2" >/dev/null 2>&1
}

# 当前实际生效的源。
#
# 先问 nm：它的规则装在 VFS 层，lookup 时先于挂载结果返回，所以只要规则在，
# 真正生效的就是它 —— 哪怕底下还压着一条 bind mount。没有规则才看 mountinfo。
current_source() {
    nm_init 2>/dev/null
    _cs_r=$(nm_rule_real "$TARGET")
    if [ -n "$_cs_r" ]; then
        printf '%s\n' "$_cs_r"
        unset _cs_r
        return 0
    fi
    unset _cs_r
    current_mount_source
}

# 当前生效方式：nm / bind / none。给日志和 info.sh status 用，不参与判断。
current_backend() {
    nm_init 2>/dev/null
    if [ -n "$(nm_rule_real "$TARGET")" ]; then
        printf 'nm\n'
    elif [ -n "$(current_mount_source)" ]; then
        printf 'bind\n'
    else
        printf 'none\n'
    fi
}

# 把文件就地复位成「只剩 # 注释行和空行」。
#
# 在变量里过一遍、写完再截断：不用第二个 heredoc（表头改一次要改两处），
# 也不用 grep 落临时文件（会在 custom/ 下留垃圾，list.sh apps 踩过）。
# 重定向就地截断而不是 mv，保持 inode 不变。
#
# 住在这里是因为 rule.sh clear（清空）和 set.sh mode（切到均衡档）都要它，
# 两个脚本各抄一份的话，哪天表头规则变了只改一处就会对不上。
keep_comments() {
    [ -f "$1" ] || return 0
    _kc=""
    while IFS= read -r _kl || [ -n "$_kl" ]; do
        case "$_kl" in
            ''|'#'*) _kc="$_kc$_kl
" ;;
        esac
    done < "$1"
    printf '%s' "$_kc" > "$1"
    unset _kc _kl
}

# ---------- 覆盖层文件的读改写（唯一事实源）----------
#
# rules.conf / im.conf 共用同一套「按第 1 字段为 key」的编辑动作，原来是
# set_rule.sh / del_rule.sh / set_im.sh / del_im.sh 各抄一份 awk
# —— 四份逐字节相同。抽到这里，改一处就够（它们现在都只是 rule.sh 的子命令）。
#
# **hidden.conf 不在其中**：它的每行是个裸包名，而 gen_runtime.sh 是**整行**
# 读它（hp = hl，不 split）；这两个 helper 走的是 `split(t,f,"|")` 取 f[1]。
# 对裸包名恰好等价，但哪行里一旦出现 `|`，写入侧按前缀当 key、生成侧整行当
# 包名，两边就对不上了。所以 rule.sh hide 保留自己那份整行 awk —— 别顺手统一。
#
# set.sh param 也共用不了：它按 tag|attr **两个**字段做 key。

# set_override <文件> <key> <新行>
#   第 1 字段等于 key 的行换成 <新行>（保留首次出现的位置），同名重复行丢弃；
#   一条没命中就追加到末尾。注释行 / 空行原样保留，行尾 \r 一律剥掉。
#   父目录与文件不存在时自动创建。写盘失败直接 die。
set_override() {
    _so_f=$1; _so_k=$2; _so_l=$3
    _so_d=${_so_f%/*}
    [ "$_so_d" = "$_so_f" ] || mkdir -p "$_so_d" 2>/dev/null
    [ -f "$_so_f" ] || : > "$_so_f"
    _so_t=$_so_f.$$
    awk -v key="$_so_k" -v line="$_so_l" '
        BEGIN { found = 0 }
        {
            t = $0
            sub(/\r$/, "", t)
            if (t ~ /^[ \t]*#/ || t ~ /^[ \t]*$/) { print t; next }
            n = split(t, f, "|")
            if (n >= 1) {
                k = f[1]; gsub(/^[ \t]+|[ \t]+$/, "", k)
                if (k == key) {
                    if (!found) { print line; found = 1 }
                    next
                }
            }
            print t
        }
        END { if (!found) print line }
    ' "$_so_f" > "$_so_t" || { rm -f "$_so_t"; die "生成新配置失败: $_so_f"; }
    write_conf "$_so_t" "$_so_f" "写入 ${_so_f##*/} 失败"
    unset _so_f _so_k _so_l _so_t _so_d
}

# drop_override <文件> <key>   —— 调用方必须先确认文件存在
#   0 = 至少删了一条，已写盘
#   3 = 一条都没删到，文件原样、不写盘（调用方翻成「本来就没有」那句 ok）
#
# 这里必须是 `return 3` 而不是 `exit 3`：老写法里 exit 3 退的是 **awk**，
# 由 shell 读 $?；抽成函数后再 exit 的话会把整个 rule.sh 干掉，
# 调用方那句 ok 消息就没了。调用方要紧接着取 $?：
#     drop_override "$RULES" "$PKG"; _rc=$?
#     [ "$_rc" = 3 ] && { ok "…"; exit 0; }
# 项目里没有任何 set -e，return 3 不会被谁吃掉。
drop_override() {
    _do_f=$1; _do_k=$2
    _do_t=$_do_f.$$
    awk -v key="$_do_k" '
        {
            t = $0
            sub(/\r$/, "", t)
            if (t ~ /^[ \t]*#/ || t ~ /^[ \t]*$/) { print t; next }
            n = split(t, f, "|")
            if (n >= 1) {
                k = f[1]; gsub(/^[ \t]+|[ \t]+$/, "", k)
                if (k == key) { hit++; next }
            }
            print t
        }
        END { if (hit == 0) exit 3 }
    ' "$_do_f" > "$_do_t"
    _do_rc=$?
    case "$_do_rc" in
        0) write_conf "$_do_t" "$_do_f" "写入 ${_do_f##*/} 失败" ;;
        3) rm -f "$_do_t"; unset _do_f _do_k _do_t _do_rc; return 3 ;;
        *) rm -f "$_do_t"; die "删除失败（awk exit=$_do_rc）" ;;
    esac
    unset _do_f _do_k _do_t _do_rc
}

# write_conf <临时文件> <目标文件> <失败消息>
#   cp -f 覆盖而不是 mv —— 目标可能被 bind mount，必须保住 inode。
write_conf() {
    cp -f "$1" "$2" || { rm -f "$1"; die "$3"; }
    chmod 644 "$2" 2>/dev/null
    rm -f "$1"
}

# 当前 state（缺失视为 enabled），已去掉首尾空白
read_state() {
    _st=$(cat "$STATE" 2>/dev/null | tr -d ' \t\r\n')
    [ -z "$_st" ] && _st=enabled
    printf '%s\n' "$_st"
}

# 当前 state 下应当挂载的源
expected_source() {
    if [ "$(read_state)" = "disabled" ]; then
        printf '%s\n' "$OFFICIAL"
    else
        printf '%s\n' "$RUNTIME"
    fi
}
