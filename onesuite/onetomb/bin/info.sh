#!/system/bin/sh
# info.sh - 只读信息查询（状态 / 日志）
#
# 用法:
#   info.sh status        输出固定 13 个键，一行 `key=value;key=value;...`
#   info.sh log [行数]    输出日志尾部，日志行之间用 0x1e（ASCII RS）连接
#
# 只读，不改动任何文件。
#
# 为什么这两个合到一起：输出都是「一整行给前端当一坨文本接走」的只读查询，
# 分两个文件只是多一份 shebang + 模块根推断 + source lib.sh 的样板。
#
# 为什么不用 JSON：部分 root 管理器的 WebUI shell 桥接回传 stdout 时会做
# 序列化，**输出里只要出现裸的双引号或裸换行，整段内容就回不到前端**
# （实测 SukiSU Ultra v4.1.3）。两个症状：
#   多行 JSON      → 只剩最后一行，回来一个 "}"，JSON.parse 直接失败
#   单行 JSON      → 22 个双引号把序列化打爆，回来 0 字节，界面显示"状态未知"
#   同样的失败在 adb 下看不出来（shell 侧输出完全正常），只有走桥接才复现。
#
# 所以 status 用 key=value，全程只用 [A-Za-z0-9._=;/:-]；log 用 0x1e 把多行
# 压成一行，前端再切回来。detect_manager.sh 用的就是 key=value 这套，一直正常。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

_cmd=$1
[ $# -gt 0 ] && shift

case "$_cmd" in
# ---------------------------------------------------------------- status
status)
    #   state / mountSource / customCount / appTotal / tuneMode
    #   baseExists / officialExists / runtimeExists / targetExists
    #   frozenCount / runningCount
    #   frozenScan / frozenList
    #
    # frozenScan / frozenList 是给首页「已冻结应用」卡展开看的明细：
    #   frozenScan = ps 里扫到多少个普通应用进程（0 说明这台机器的 ps 不给
    #                应用进程，前端据此区分「不支持」和「真的没冻」）
    #   frozenList = `pkg:V2/pkg:V1/pkg:KILL`，用 "/" 连接，未冻结的不列
    # 两者都是逐进程判据（ps 的 WCHAN + /proc 里的 cgroup / SIGSTOP），
    # 口径和 frozenCount 的 cgroup.freeze 统计**不是一回事**，见下面那段注释。
    # customCount = rules.conf 中 enabled=1 的条数（真正生效的自定义项）
    # appTotal    = list.sh apps 的行数（base 中的 App + 仅存在于 rules 的 App）
    # 四个 *Exists 输出 1 / 0，前端归一成布尔。
    # tuneMode    = 当前预设档位，四个词之一（见 custom/mode.conf / read_mode()）
    #
    # tuneMode 放在这里而不是 list.sh params 里：这个脚本的输出本来就是
    # key=value，前端的 parseKV 是泛型的，多一个键**前端一行解析代码都不用改**。
    # 塞进 params 就得改那边「字段数不足 11 就跳过」的判断，而且会打掉
    # device_verify.sh 里「12 条记录、每条 11 字段」两条断言。

    _st=$(read_state)
    # current_source() 会先问 NoMount（装了就用 nm 规则），再回退 mountinfo。
    # 前端只拿这个字符串跟期望源比，不关心后端，所以格式不用变。
    _src=$(current_source)
    # read_mode 已经把值白名单化过，只会是四个词之一，不可能含 ";" 或控制字符，
    # 所以这里不用像 _src 那样再洗一遍。
    _md=$(read_mode)

    _cc=0
    if [ -f "$RULES" ]; then
        _cc=$(awk '
            {
                t = $0; sub(/\r$/, "", t)
                if (t ~ /^[ \t]*#/) next
                if (t ~ /^[ \t]*$/) next
                n = split(t, f, "|")
                if (n != 7) next
                if (f[7] == "1") c++
            }
            END { print c + 0 }
        ' "$RULES" 2>/dev/null)
    fi
    case "$_cc" in ''|*[!0-9]*) _cc=0 ;; esac

    # list.sh apps 默认输出单行（记录用 ";" 连接），这里要的是行数，走 --lines。
    _at=$(sh "$MODDIR/bin/list.sh" apps --lines 2>/dev/null | wc -l | tr -d ' \t\r\n')
    case "$_at" in ''|*[!0-9]*) _at=0 ;; esac

    # [OneTomb] 只统计三方应用（pm list packages -3，剔除 ColorOS/OPPO 预装）：系统应用永不被墓碑冻结，计入会把「运行应用」虚高
    _pm_bin=/system/bin/pm; [ -x "$_pm_bin" ] || _pm_bin=pm
    _tp_pairs=$($_pm_bin list packages -3 -U 2>/dev/null | awk '{p=$1; sub(/^package:/,"",p); u=""; for(i=2;i<=NF;i++) if ($i ~ /^uid:/) {sub(/^uid:/,"",$i); u=$i}; if (u==""||p=="") next; if (index(p,"com.oplus.")==1||index(p,"com.coloros.")==1||index(p,"com.heytap.")==1||index(p,"com.oppo.")==1||index(p,"com.oneplus.")==1||index(p,"com.nearme.")==1||index(p,"com.android.")==1||index(p,"com.finshell.")==1||index(p,"com.redteamobile.")==1||index(p,"com.qualcomm.")==1||index(p,"com.qti.")==1||index(p,"com.microsoft.")==1||index(p,"com.mobiletools.")==1||index(p,"andes.oplus.")==1||index(p,"com.unionpay.")==1||index(p,"com.google.android.")==1||index(p,"vendor.")==1||index(p,"android.")==1) next; printf "%s %s ", u, p}')
    _tp_uids=$(printf '%s' "$_tp_pairs" | awk '{for(i=1;i<=NF;i+=2) printf "%s ", $i}')
    _tp_pkgs=$(printf '%s' "$_tp_pairs" | awk '{for(i=2;i<=NF;i+=2) printf "%s ", $i}')

    # 主页那两个数：+内存里+ 真实被冻结 / 还活着的应用数。
    # 判据是 cgroup v2 的 cgroup.freeze —— ColorOS 的 BPM 冻结走的就是这个，
    # 置 1 的进程就是被冻住的（实测：冻住的应用其 pid 级文件都是 1）。
    # 只认 pid 级（.../uid_X/pid_Y/cgroup.freeze）；uid 级那个（.../uid_X/cgroup.freeze）
    # 是聚合值、恒为 0，混进来会把「有冻结进程的 uid」误算成「有活进程」。
    # 只数普通应用 uid（10000-19999），9991xxxx 那批 isolate 沙箱不算应用。
    # 按 uid 去重：一个 uid 下有任一冻结进程 → 记为已冻结；否则记为运行中。
    # glob 匹配不到（老内核没有 cgroup v2）时 awk 收到空参数，输出 0 0。
    _fc=$(awk -v tpu="$_tp_uids" '
    BEGIN { n = split(tpu, ta, " "); tp_on = 0; for (i = 1; i <= n; i++) if (ta[i] != "") { tp[ta[i]] = 1; tp_on = 1 } }
    {
        n = split(FILENAME, a, "/");
        u = ""; lvl = 0;
        for (i = n - 1; i > 0; i--) if (a[i] ~ /^uid_/) { u = a[i]; lvl = (i == n - 1) ? 1 : 2; break }
        if (u == "" || lvl != 2) next;
        sub(/^uid_/, "", u);
        if (u + 0 < 10000 || u + 0 > 19999) next;
        if (tp_on && !(u in tp)) next;
        if ($1 + 0 == 1) fro[u] = 1; else run[u] = 1;
    }
    END {
        fz = 0; ac = 0;
        for (u in fro) fz++;
        for (u in run) if (!(u in fro)) ac++;
        printf "%d %d", fz, ac;
    }' /sys/fs/cgroup/*/uid_*/pid_*/cgroup.freeze 2>/dev/null)
    # 注意别对 $_fc 整体做「只许数字」的校验：它中间有个空格，
    # 那个空格的写法会把 awk 的 output 判成非法再清零。
    _fz=${_fc% *}
    _rn=${_fc#* }
    case "$_fz" in ''|*[!0-9]*) _fz=0 ;; esac
    case "$_rn" in ''|*[!0-9]*) _rn=0 ;; esac

    # [OneTomb v2.5] 全部 uid（含系统/预装）冻结数，减去三方冻结数得到系统侧冻结数（仅展示用）
    _tfz=$(awk '{
        n = split(FILENAME, a, "/");
        u = ""; lvl = 0;
        for (i = n - 1; i > 0; i--) if (a[i] ~ /^uid_/) { u = a[i]; lvl = (i == n - 1) ? 1 : 2; break }
        if (u == "" || lvl != 2) next;
        sub(/^uid_/, "", u);
        if (u + 0 < 10000 || u + 0 > 19999) next;
        if ($1 + 0 == 1) fro[u] = 1;
    }
    END { c = 0; for (u in fro) c++; print c }' /sys/fs/cgroup/*/uid_*/pid_*/cgroup.freeze 2>/dev/null)
    case "$_tfz" in ''|*[!0-9]*) _tfz=0 ;; esac
    _sfz=$((_tfz - _fz)); [ "$_sfz" -lt 0 ] 2>/dev/null && _sfz=0

    if [ -f "$BASE" ];     then _be=1; else _be=0; fi
    if [ -f "$OFFICIAL" ]; then _oe=1; else _oe=0; fi
    if [ -f "$RUNTIME" ];  then _re=1; else _re=0; fi
    if [ -e "$TARGET" ];   then _te=1; else _te=0; fi

    # 冻结明细（frozenScan / frozenList）：给 WebUI 首页「已冻结应用」卡展开看。
    #
    # 口径和上面的 frozenCount 不一样，别混：
    #   frozenCount 数的是 cgroup.freeze 里「有冻结进程的 uid」个数；
    #   这里逐进程按墓碑监视器 APK 的判据认，能区分冻结类型：
    #     V2   cgroup v2 freezer 冻着（uid 级或 pid 级 cgroup.events / cgroup.freeze）
    #     KILL 被 SIGSTOP 停住（STAT 是 T，或 /proc/<pid>/status 的 State: T）
    #     V1   旧式 freezer 冻着（freezer.state，或 cgroup 路径里有 /frozen/）
    #   以上都没查到时，再拿 ps 的 WCHAN 兜底：do_freezer_trap / get_signal /
    #   freezable_schedule 记 V2，__refrigerator 记 V1，do_signal_stop 记 KILL。
    #
    # 输出 pkg:V2/pkg:V1/... 用 "/" 连接 —— status 这行只允许
    # [A-Za-z0-9._=;/:-]，逗号会把记录分隔符弄脏。子进程名 com.foo:push
    # 截成主包，僵尸（STAT 以 Z 开头）丢掉，同一应用多个进程只留一条，
    # 取最强的一类（V2 > KILL > V1）。最多 60 条，够覆盖正常待机场景。
    # 这里只读 /proc，读不到就退化成空列表，前端会说明「没有识别到」。
    # 注意 awk 是 onetrueawk：substr 是 O(n)，但这里没用它；切片一律 split。
    _flraw=$(ps -A -o USER,PID,WCHAN,STAT,NAME 2>/dev/null | awk -v tpk="$_tp_pkgs" '
        function hasFrozenEvents(f,   l) {
            while ((getline l < f) > 0) if (l ~ /^frozen[[:space:]]+1$/) { close(f); return 1 }
            close(f); return 0
        }
        function hasCgFreeze(f,   l) {
            while ((getline l < f) > 0) if (l ~ /^[[:space:]]*1[[:space:]]*$/) { close(f); return 1 }
            close(f); return 0
        }
        function hasV2(p) {
            return hasFrozenEvents(p "/cgroup.events") || hasCgFreeze(p "/cgroup.freeze")
        }
        function uidV2(u) {
            if (u in uidCache) return uidCache[u]
            uidCache[u] = hasV2("/sys/fs/cgroup/uid_" u) ||
                          hasV2("/sys/fs/cgroup/apps/uid_" u) ||
                          hasV2("/sys/fs/cgroup/system/uid_" u)
            return uidCache[u]
        }
        function pidV2(pid,   f, l, a, p) {
            f = "/proc/" pid "/cgroup"; p = ""
            while ((getline l < f) > 0) {
                split(l, a, ":")
                if (a[1] == "0") { p = a[3]; break }
            }
            close(f)
            if (p == "") return 0
            if (p in cgCache) return cgCache[p]
            cgCache[p] = hasV2("/sys/fs/cgroup" p)
            return cgCache[p]
        }
        function stoppedBySig(pid, stat,   f, l) {
            if (stat ~ /^[Tt]/) return 1
            f = "/proc/" pid "/status"
            while ((getline l < f) > 0) if (l ~ /^State:[[:space:]]*[Tt]/) { close(f); return 1 }
            close(f); return 0
        }
        function loadV1(f,   l) {
            while ((getline l < f) > 0) v1[l] = 1
            close(f)
        }
        function v1Frozen(pid,   f, l, a, p, r, sf, s) {
            if (pid in v1) return 1
            f = "/proc/" pid "/cgroup"
            while ((getline l < f) > 0) {
                split(l, a, ":")
                if (("," a[2] ",") ~ /,freezer,/) {
                    p = a[3]
                    if (p ~ /(^|\/)frozen(\/|$)/) { close(f); return 1 }
                    for (r = 1; r <= 2; r++) {
                        sf = (r == 1 ? "/sys/fs/cgroup/freezer" : "/dev/freezer") p "/freezer.state"
                        while ((getline s < sf) > 0) if (s ~ /FROZEN|FREEZING/) { close(sf); close(f); return 1 }
                        close(sf)
                    }
                }
            }
            close(f); return 0
        }
        function wchanType(w) {
            if (w ~ /do_freezer_trap|get_signal|freezable_schedule/) return "V2"
            if (w ~ /__refrigerator/) return "V1"
            if (w ~ /do_signal_stop/) return "KILL"
            return ""
        }
        BEGIN {
            loadV1("/sys/fs/cgroup/freezer/perf/frozen/cgroup.procs")
            loadV1("/dev/freezer/perf/frozen/cgroup.procs")
            nn = 0
            scanned = 0
            rcnt = 0
            n = split(tpk, ta, " "); tp_on = 0; for (i = 1; i <= n; i++) if (ta[i] != "") { tp[ta[i]] = 1; tp_on = 1 }
        }
        $1 !~ /^u[0-9]+_a[0-9]+$/ { next }
        $4 ~ /^Z/ { next }
        $5 == "" { next }
        {
            uid = $1; sub(/^u/, "", uid); split(uid, np, "_a")
            uid = np[1] * 100000 + 10000 + np[2]
            nm = $5
            sub(/:.*/, "", nm)
            if (nm !~ /^[A-Za-z0-9._]+$/ || nm !~ /[.]/) next
            if (tp_on && !(nm in tp)) next
            scanned++
            m = ""
            if (uidV2(uid) || pidV2($2)) m = "V2"
            else if (stoppedBySig($2, $4)) m = "KILL"
            else if (v1Frozen($2)) m = "V1"
            else m = wchanType($3)
            if (m == "") { if (!(nm in rseen)) { rseen[nm] = 1; rcnt++ }; next }
            r = (m == "V2") ? 0 : ((m == "KILL") ? 1 : 2)
            if (!(nm in rank)) { rank[nm] = r; order[++nn] = nm }
            else if (r < rank[nm]) rank[nm] = r
        }
        END {
            c = 0
            printf "%d %d;", scanned, rcnt
            for (i = 1; i <= nn; i++) {
                nm = order[i]
                printf "%s:%s/", nm, (rank[nm] == 0 ? "V2" : (rank[nm] == 1 ? "KILL" : "V1"))
                if (++c >= 60) break
            }
        }' 2>/dev/null)
    # 第一段是扫到多少个应用进程，剩下的才是明细；只留 status 行允许的字符。
    _head=${_flraw%%;*}
    _scan=${_head%% *}
    _fl=${_flraw#*;}
    _rn=${_head#* }
    case "$_scan" in ''|*[!0-9]*) _scan=0 ;; esac
    _fl=$(printf '%s' "$_fl" | tr -cd 'A-Za-z0-9._:/')
    _fl=${_fl%/}

    # [OneTomb v2.4] 上次熄屏冻结快照（WebUI 亮屏时展示）
    _lfz=0; _lfl=""; _lfa=0
    if [ -r /data/adb/onetomb_frozen_snap ]; then
        _now=$(date +%s 2>/dev/null || echo 0)
        _lfz=$(sed -n 's/.*count=\([0-9]*\).*/\1/p' /data/adb/onetomb_frozen_snap 2>/dev/null | head -n 1)
        _lfl=$(sed -n 's/.*list=\([^;]*\).*/\1/p' /data/adb/onetomb_frozen_snap 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9._/:/-')
        _lts=$(sed -n 's/.*ts=\([0-9]*\).*/\1/p' /data/adb/onetomb_frozen_snap 2>/dev/null | head -n 1)
        case "$_lfz" in ''|*[!0-9]*) _lfz=0 ;; esac
        case "$_lts" in ''|*[!0-9]*) _lts=0 ;; esac
        [ "$_now" -gt "$_lts" ] 2>/dev/null && _lfa=$((_now - _lts))
    fi

    # mountSource 用真实当前挂载源；未挂载时为空字符串。
    # 保险：路径里出现 ";" 或控制字符会破坏下面的记录分隔（实际不会发生，
    # 代价为零就顺手挡一下）。
    _src=$(printf '%s' "$_src" | tr -d ';\r\n\t')

    printf 'state=%s;mountSource=%s;customCount=%s;appTotal=%s;tuneMode=%s;baseExists=%s;officialExists=%s;runtimeExists=%s;targetExists=%s;frozenCount=%s;runningCount=%s;frozenScan=%s;frozenList=%s;lastFrozenCount=%s;lastFrozenList=%s;lastFrozenAgo=%s;sysFrozenCount=%s\n' \
        "$_st" "$_src" "$_cc" "$_at" "$_md" "$_be" "$_oe" "$_re" "$_te" "$_fz" "$_rn" "$_scan" "$_fl" "$_lfz" "$_lfl" "$_lfa" "$_sfz"
    ;;

# ------------------------------------------------------------------- log
log)
    # 行数缺省 200，非法值一律回落 200，上限 2000。
    # --lines 输出经典多行（给 adb 调试用，前端不用）。
    #
    # 变量名不能叫 LINES：mksh 把 LINES 当保留变量（终端高度）在用，
    # 赋值会被 shell 悄悄覆盖掉（实测赋 1 之后读出来是 24）。COLUMNS 同理。
    N=200
    MULTILINE=0
    for _a in "$@"; do
        case "$_a" in
            --lines) MULTILINE=1 ;;
            ''|*[!0-9]*) ;;          # 非法参数直接忽略，不报错
            *) N=$_a ;;
        esac
    done
    case "$N" in ''|*[!0-9]*) N=200 ;; esac
    [ "$N" -lt 1 ] 2>/dev/null && N=200
    [ "$N" -gt 2000 ] 2>/dev/null && N=2000

    if [ ! -f "$LOG" ]; then
        echo "（日志文件不存在：$LOG）"
        exit 0
    fi

    if [ "$MULTILINE" = "1" ]; then
        tail -n "$N" "$LOG" 2>/dev/null
        exit 0
    fi

    # 行间的换行换成 0x1e。tail 最后那个换行也会被换掉，变成结尾多一个 0x1e，
    # 前端切完丢掉空记录即可。
    tail -n "$N" "$LOG" 2>/dev/null | tr '\n' '\036'
    echo
    ;;

*)
    err "用法: info.sh status | info.sh log [行数]"
    exit 1
    ;;
esac
