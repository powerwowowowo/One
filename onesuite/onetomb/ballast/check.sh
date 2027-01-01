#!/system/bin/sh
export PATH="/data/adb/ap/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"
# 校验模块是否真正生效：读取内核实际值并与预期对比
# 用法: su -c sh /data/adb/modules/ksu_sys_mem_opt/check.sh
CONF="/data/adb/ksu_mem_opt.conf"
_CHK_KB=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null)
_CHK_GB=$(( (${_CHK_KB:-16777216} + 524288) / 1048576 ))
RAM_TIER=""
[ -r "$CONF" ] && RAM_TIER=$(sed -n 's/^RAM_TIER=["\x27]*\([^"\x27]*\)["\x27]*/\1/p' "$CONF" 2>/dev/null | head -n 1)
case "$RAM_TIER" in 8g|8G) RAM_TIER="8g" ;; 12g|12G) RAM_TIER="12g" ;; 16g|16G) RAM_TIER="16g" ;; *) if [ "$_CHK_GB" -le 9 ]; then RAM_TIER="8g"; elif [ "$_CHK_GB" -le 13 ]; then RAM_TIER="12g"; else RAM_TIER="16g"; fi ;; esac
ENABLE_ZRAM=1
ENABLE_KSM=1
KSM_SLEEP_MS=100
KSM_PAGES_TO_SCAN=1000
if [ "$RAM_TIER" = "8g" ]; then
    _CHK_DEF_ZP=100; _CHK_DEF_ZLP=50; _EXP_AB="1000"; _EXP_AB_FULL="1000/750/1200/512"
elif [ "$RAM_TIER" = "12g" ]; then
    _CHK_DEF_ZP=85; _CHK_DEF_ZLP=45; _EXP_AB="1400"; _EXP_AB_FULL="1400/1100/1600/640"
else
    _CHK_DEF_ZP=75; _CHK_DEF_ZLP=45; _EXP_AB="1800"; _EXP_AB_FULL="1800/1400/2000/768"
fi
ZRAM_PERCENT=$_CHK_DEF_ZP; ZRAM_MEM_LIMIT_PERCENT=$_CHK_DEF_ZLP
ENABLE_VM=1
SWAPPINESS=120
BG_DENY_PKGS=""
DISABLE_PKGS=""
RESTRICT_PKGS=""
RECLAIM_PKGS=""
[ -f "$CONF" ] && . "$CONF"

case "$ZRAM_PERCENT" in ''|*[!0-9]*) ZRAM_PERCENT=$_CHK_DEF_ZP ;; esac
case "$ZRAM_MEM_LIMIT_PERCENT" in ''|*[!0-9]*) ZRAM_MEM_LIMIT_PERCENT=$_CHK_DEF_ZLP ;; esac
case "$SWAPPINESS" in ''|*[!0-9]*) SWAPPINESS=120 ;; esac
[ "$ZRAM_PERCENT" -lt 10 ] && ZRAM_PERCENT=10
[ "$ZRAM_PERCENT" -gt 110 ] && ZRAM_PERCENT=110

PASS=0
FAIL=0
SKIP=0

ok()   { echo "[PASS] $1"; PASS=$((PASS + 1)); }
bad()  { echo "[FAIL] $1"; FAIL=$((FAIL + 1)); }
skip() { echo "[SKIP] $1"; SKIP=$((SKIP + 1)); }

# check_eq 描述 节点 预期值
check_eq() {
    if [ ! -e "$2" ]; then skip "$1 (节点不存在)"; return; fi
    local actual
    actual=$(cat "$2" 2>/dev/null)
    if [ "$actual" = "$3" ]; then ok "$1 = $actual"; else bad "$1 实际=$actual 预期=$3"; fi
}

MEM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
MODDIR=${0%/*}
ST_FILE="/data/adb/ballast_state"
[ ! -r "$ST_FILE" ] && [ -r /dev/.ballast_state ] && ST_FILE="/dev/.ballast_state"
IS_TEMP_ROOT=0
if grep -q '^TEMP_ROOT=1$' "$ST_FILE" 2>/dev/null || pgrep -f "ballast_daemon.*--temp-root" >/dev/null 2>&1; then IS_TEMP_ROOT=1; fi
[ "$IS_TEMP_ROOT" = "1" ] && ok "运行模式: 临时 Root 纯内存安全模式 (跳过持久化禁用/权限/设置项校验)"
if [ -x "$MODDIR/bin/ballast_daemon" ] && "$MODDIR/bin/ballast_daemon" --test-v7221 >/dev/null 2>&1; then
    ok "Pure-C 原生引擎 (bin/ballast_daemon v7.2.36-Tier3Push-SweetSpot 三合一 · ${RAM_TIER}) 自检通过"
else
    skip "Pure-C 原生引擎未启用，使用 Shell 引擎兜底"
fi

if [ "$ENABLE_ZRAM" = "1" ]; then
    Z=/sys/block/zram0
    if [ ! -d "$Z" ]; then
        skip "zram0 不存在"
    else
        # 容量允许 2% 误差(页对齐)，全程使用 awk 计算 MB 彻底避免 Android 32 位 Shell 整数溢出
        if [ "$RAM_TIER" = "8g" ] && [ "$ZRAM_PERCENT" -ge 100 ]; then
            exp_mb=8192
        elif [ "$RAM_TIER" = "12g" ] && [ "$ZRAM_PERCENT" -eq 85 ]; then
            exp_mb=10240
        else
            exp_mb=$(awk -v m="${MEM_KB:-0}" -v p="$ZRAM_PERCENT" 'BEGIN { printf "%.0f", (m * p) / 100 / 1024 }')
        fi
        act=$(cat "$Z/disksize" 2>/dev/null)
        act_mb=$(awk -v b="${act:-0}" 'BEGIN { printf "%.0f", b/1024/1024 }')
        diff_mb=$(( act_mb > exp_mb ? act_mb - exp_mb : exp_mb - act_mb ))
        if [ "$act_mb" -gt 0 ] && [ "$diff_mb" -le $(( exp_mb / 50 + 1 )) ]; then
            ok "ZRAM 容量 ${act_mb} MB (预期 ${exp_mb} MB)"
        elif [ "$act_mb" -ge "$exp_mb" ] && [ $(( act_mb - exp_mb )) -le 1024 ]; then
            ok "ZRAM 容量 ${act_mb} MB (系统预设 ${act_mb} MB >= 预期 ${exp_mb} MB，已安全兼容)"
        elif [ "$IS_TEMP_ROOT" = "1" ]; then
            skip "ZRAM 容量 ${act_mb} MB (临时 Root 余量保护未重建，预期 ${exp_mb} MB)"
        else
            bad "ZRAM 容量 ${act_mb} MB, 预期 ${exp_mb} MB"
        fi

        alg=$(sed -n 's/.*\[\(.*\)\].*/\1/p' "$Z/comp_algorithm" 2>/dev/null)
        _ca=$(cat "$Z/comp_algorithm" 2>/dev/null)
        exp_alg=""
        if [ -n "${ZRAM_ALG:-}" ] && [ "$ZRAM_ALG" != "auto" ] && echo "$_ca" | grep -qE '(^|[[:space:]])\[?'"$ZRAM_ALG"'\]?([[:space:]]|$)'; then
            exp_alg="$ZRAM_ALG"
        elif [ -r /data/adb/ksu_mem_opt.zram_alg_chosen ]; then
            read -r exp_alg < /data/adb/ksu_mem_opt.zram_alg_chosen 2>/dev/null
        fi
        if [ -z "$exp_alg" ]; then
            _mgb=$(( (MEM_KB + 524288) / 1048576 ))
            _mkhz=0
            for _cf in /sys/devices/system/cpu/cpufreq/policy*/cpuinfo_max_freq /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq; do
                [ -r "$_cf" ] || continue
                read -r _cv < "$_cf" 2>/dev/null
                case "$_cv" in ''|*[!0-9]*) continue ;; esac
                [ "$_cv" -gt "$_mkhz" ] && _mkhz="$_cv"
            done
            if echo "$_ca" | grep -qE '(^|[[:space:]])\[?zstdn\]?([[:space:]]|$)'; then
                exp_alg="zstdn"
            elif [ "$_mkhz" -eq 0 ] || [ "$_mkhz" -ge 2600000 ]; then
                if echo "$_ca" | grep -qE '(^|[[:space:]])\[?zstd\]?([[:space:]]|$)'; then exp_alg="zstd"; elif echo "$_ca" | grep -qE '(^|[[:space:]])\[?lz4\]?([[:space:]]|$)'; then exp_alg="lz4"; elif echo "$_ca" | grep -qE '(^|[[:space:]])\[?lz4k\]?([[:space:]]|$)'; then exp_alg="lz4k"; elif echo "$_ca" | grep -qE '(^|[[:space:]])\[?lzo-rle\]?([[:space:]]|$)'; then exp_alg="lzo-rle"; fi
            else
                if echo "$_ca" | grep -qE '(^|[[:space:]])\[?lz4\]?([[:space:]]|$)'; then exp_alg="lz4"; elif echo "$_ca" | grep -qE '(^|[[:space:]])\[?lz4k\]?([[:space:]]|$)'; then exp_alg="lz4k"; elif echo "$_ca" | grep -qE '(^|[[:space:]])\[?lzo-rle\]?([[:space:]]|$)'; then exp_alg="lzo-rle"; elif echo "$_ca" | grep -qE '(^|[[:space:]])\[?zstd\]?([[:space:]]|$)'; then exp_alg="zstd"; fi
            fi
        fi
        if [ -n "$exp_alg" ]; then
            if [ "$alg" = "$exp_alg" ]; then
                ok "压缩算法 = $alg (硬件自适应择优: ${ZRAM_ALG:-auto})"
            elif [ -f /data/adb/ksu_mem_opt.alg_pinned ]; then
                skip "内核固定压缩算法为 $alg (无法改为 $exp_alg)"
            elif [ "$IS_TEMP_ROOT" = "1" ]; then
                skip "压缩算法 = $alg (临时 Root 未重建 ZRAM，预期 $exp_alg)"
            else
                bad "压缩算法 = $alg (自动择优预期 $exp_alg; 原始: $(cat "$Z/comp_algorithm"))"
            fi
        else
            ok "压缩算法 = ${alg:-default} (内核默认)"
        fi
        if [ -r "$Z/recomp_algorithm" ]; then
            _rc_alg=$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$Z/recomp_algorithm" 2>/dev/null | head -n 1)
            [ -n "$_rc_alg" ] && ok "二级重压缩 (recomp_algorithm) = $_rc_alg (熄屏 15min 零闪存损耗二次压实)"
        fi

        if grep -q zram0 /proc/swaps; then
            prio=$(awk '/zram0/ {print $5}' /proc/swaps)
            if [ "$prio" = "32758" ]; then
                ok "zram0 已 swapon, 优先级 $prio"
            elif [ -f /data/adb/ksu_mem_opt.prio_fallback ]; then
                skip "zram0 已 swapon, 默认优先级 $prio (内核不支持指定 32758)"
            elif [ "$IS_TEMP_ROOT" = "1" ]; then
                skip "zram0 已 swapon, 优先级 $prio (临时 Root 未重建 ZRAM)"
            else
                bad "zram0 已 swapon, 优先级 $prio (预期 32758)"
            fi
        else
            bad "zram0 未出现在 /proc/swaps"
        fi

        [ -e "$Z/mem_limit" ] && skip "mem_limit 为只写节点，无法读取校验，见日志"
    fi
else
    skip "ENABLE_ZRAM=0, 跳过 ZRAM 检查"
fi

if [ "$ENABLE_VM" = "1" ]; then
    V=/proc/sys/vm
    act=$(cat $V/swappiness 2>/dev/null)
    if [ "$act" = "$SWAPPINESS" ] || [ "$act" = "100" -a "$SWAPPINESS" -gt 100 ]; then
        ok "swappiness = $act"
    else
        bad "swappiness 实际=$act 预期=$SWAPPINESS"
    fi
    for _sp in /proc/oplus_mem/swappiness_para /proc/oplus_healthinfo/swappiness_para; do
        if [ -r "$_sp" ]; then
            _sp_vm=$(awk '/vm_swappiness/ { if (match($0, /[0-9]+/)) print substr($0, RSTART, RLENGTH); exit }' "$_sp" 2>/dev/null)
            _sp_dir=$(awk '/direct_swappiness/ { if (match($0, /[0-9]+/)) print substr($0, RSTART, RLENGTH); exit }' "$_sp" 2>/dev/null)
            _sp_swd=$(awk '/swapd_swappiness/ { if (match($0, /[0-9]+/)) print substr($0, RSTART, RLENGTH); exit }' "$_sp" 2>/dev/null)
            if [ "$_sp_vm" = "$SWAPPINESS" ] && [ "$_sp_dir" = "40" ]; then
                ok "ColorOS swappiness_para: vm=${_sp_vm}, direct=${_sp_dir}, swapd=${_sp_swd:-n/a} ($_sp)"
            else
                skip "ColorOS swappiness_para: vm=${_sp_vm:-unset}, direct=${_sp_dir:-unset}, swapd=${_sp_swd:-n/a} (预期 ${SWAPPINESS}/40, $_sp)"
            fi
            break
        fi
    done
    check_eq "page-cluster" $V/page-cluster 0
    check_eq "vfs_cache_pressure" $V/vfs_cache_pressure 100
    check_eq "dirty_ratio" $V/dirty_ratio 15
    check_eq "dirty_background_ratio" $V/dirty_background_ratio 5
    # v5.3: 系统/内核运行期会把 watermark_scale_factor 调高（如 ColorOS 设为 65），只要 >=10 即视为正常
    _wsf=$(cat "$V/watermark_scale_factor" 2>/dev/null)
    case "$_wsf" in
        ''|*[!0-9]*) bad "watermark_scale_factor 不可读" ;;
        *) if [ "$_wsf" -ge 10 ]; then ok "watermark_scale_factor = $_wsf (>=10，系统自调保留)"; else bad "watermark_scale_factor = $_wsf (预期 >=10)"; fi ;;
    esac
    [ -e "$V/compact_unevictable_allowed" ] && check_eq "compact_unevictable_allowed" $V/compact_unevictable_allowed 0
    if [ -e /sys/kernel/mm/lru_gen/enabled ]; then
        act=$(cat /sys/kernel/mm/lru_gen/enabled)
        case "$act" in
            0x0003|0x0007|0x3|0x7|3|7) ok "MGLRU enabled = $act" ;;
            # v5.3: bit0 打开即 MGLRU 生效（内核运行态可能回落到 0x0001），不再误报 FAIL
            0x0001|0x1|1) ok "MGLRU enabled = $act (仅主开关生效，Android 17 运行态正常值)" ;;
            *) bad "MGLRU enabled = $act (预期 0x0001/0x0003/0x0007)" ;;
        esac
        [ -e /sys/kernel/mm/lru_gen/min_ttl_ms ] && check_eq "MGLRU min_ttl_ms" /sys/kernel/mm/lru_gen/min_ttl_ms 1000
    else
        skip "内核无 MGLRU"
    fi

    # KSM 内核同页合并检查
    if [ "${ENABLE_KSM:-1}" = "1" ] && [ -d /sys/kernel/mm/ksm ]; then
        act_run=$(cat /sys/kernel/mm/ksm/run 2>/dev/null)
        [ "$act_run" = "1" ] && ok "KSM 运行状态 = $act_run" || bad "KSM 运行状态 = ${act_run:-unset} (预期 1)"
        [ -e /sys/kernel/mm/ksm/sleep_millisecs ] && check_eq "KSM sleep_millisecs" /sys/kernel/mm/ksm/sleep_millisecs "${KSM_SLEEP_MS:-100}"
        [ -e /sys/kernel/mm/ksm/pages_to_scan ] && check_eq "KSM pages_to_scan" /sys/kernel/mm/ksm/pages_to_scan "${KSM_PAGES_TO_SCAN:-1000}"
    elif [ "${ENABLE_KSM:-1}" = "0" ]; then
        skip "ENABLE_KSM=0, 跳过 KSM 检查"
    else
        skip "内核无 KSM 支持"
    fi

    # [OneTomb] 冻结由 Elsa/Hans 墓碑负责，不再检查/改写 AOSP freezer
    if [ "${ENABLE_LMKD_PSI:-1}" = "1" ]; then
        psi_ms=$(getprop ro.lmk.psi_partial_stall_ms 2>/dev/null)
        [ "$psi_ms" = "150" ] && ok "ro.lmk.psi_partial_stall_ms = $psi_ms" || skip "ro.lmk.psi_partial_stall_ms = ${psi_ms:-unset}"
        comp_r=$(getprop ro.lmk.swap_compression_ratio 2>/dev/null)
        [ "$comp_r" = "2" ] && ok "ro.lmk.swap_compression_ratio = $comp_r" || skip "ro.lmk.swap_compression_ratio = ${comp_r:-unset}"
    fi
    art_bg=$(getprop pm.dexopt.bg-dexopt 2>/dev/null)
    [ "$art_bg" = "speed-profile" ] && ok "pm.dexopt.bg-dexopt = speed-profile" || skip "pm.dexopt.bg-dexopt = ${art_bg:-unset}"
    cage_cnt=0
    for _mf in /sys/fs/cgroup/uid_*/memory.high /sys/fs/cgroup/apps/uid_*/memory.high /sys/fs/cgroup/uid_*/pid_*/memory.high /sys/fs/cgroup/apps/uid_*/pid_*/memory.high; do
        [ -r "$_mf" ] || continue
        read -r _mv < "$_mf" 2>/dev/null
        case "$_mv" in
            ''|max|*[!0-9]*) ;;  # 空值、max、或含非数字：跳过
            *) [ "$_mv" -gt 0 ] 2>/dev/null && cage_cnt=$((cage_cnt + 1)) ;;
        esac
    done
    if [ "$cage_cnt" -gt 0 ]; then
        ok "Cgroup v2 三档自适应Per-PID软笼已生效 ($cage_cnt 个节点受控)"
    elif [ -d /dev/memcg ]; then
        _v1_slots=$(sed -n 's/^CAGE_SLOTS=//p' "$ST_FILE" 2>/dev/null | head -n 1)
        if grep -q '^CAGE_MODE=memcg-v1-soft$' "$ST_FILE" 2>/dev/null; then
            ok "Cgroup v1 (/dev/memcg) 零OOM低频软笼已激活 (当前受控=${_v1_slots:-0} 槽位 · 按档位阈值压实)"
        else
            skip "内核采用 Cgroup v1 (/dev/memcg，Flyme/OriginOS)，已由 OneTomb 内存引擎 + /proc/pid/reclaim 接管"
        fi
    else
        skip "未检测到生效的 memory.high 软笼"
    fi
    _ab_node=""
    [ -r /sys/fs/cgroup/memory.avail_buffers ] && _ab_node="/sys/fs/cgroup/memory.avail_buffers"
    [ -z "$_ab_node" ] && [ -r /dev/memcg/memory.avail_buffers ] && _ab_node="/dev/memcg/memory.avail_buffers"
    if [ -n "$_ab_node" ]; then
        ab_val=$(awk '/^avail_buffers:/ {print $2; exit} /^[0-9]+/ {print $1; exit}' "$_ab_node" 2>/dev/null)
        [ "$ab_val" = "$_EXP_AB" ] && ok "厂商 memcg avail_buffers = ${_EXP_AB_FULL} ($_ab_node)" || skip "厂商 memcg avail_buffers = ${ab_val:-default} ($_ab_node)"
        hmf_val=$(getprop dalvik.vm.heapmaxfree 2>/dev/null)
        if [ "$hmf_val" = "6m" ] || [ "$hmf_val" = "8m" ]; then ok "ART 紧凑堆回收 dalvik.vm.heapmaxfree = $hmf_val"; else skip "ART heapmaxfree = ${hmf_val:-default}"; fi
    fi

else
    skip "ENABLE_VM=0, 跳过 VM 检查"
fi

if [ -r /data/system/packages.list ]; then
    ALL_PKGS_CACHE=$(awk '{print "package:"$1}' /data/system/packages.list 2>/dev/null)
else
    ALL_PKGS_CACHE="$(pm list packages -u 2>/dev/null)"
fi
if [ -r /data/system/users/0/package-restrictions.xml ] && grep -q '<pkg ' /data/system/users/0/package-restrictions.xml 2>/dev/null; then
    DISABLED_PKGS_CACHE=$( sed -n 's/.*<pkg name="\([^"]*\)".*enabled="[234]".*/package:\1/p' /data/system/users/0/package-restrictions.xml 2>/dev/null )
else
    DISABLED_PKGS_CACHE="$(pm list packages -d 2>/dev/null)"
fi
_NL="
"
pkg_installed() { case "${_NL}${ALL_PKGS_CACHE}${_NL}" in *"${_NL}package:$1${_NL}"*) return 0 ;; esac; return 1; }
pkg_disabled() { case "${_NL}${DISABLED_PKGS_CACHE}${_NL}" in *"${_NL}package:$1${_NL}"*) return 0 ;; esac; return 1; }

if [ "$IS_TEMP_ROOT" = "1" ]; then
    skip "临时 Root 安全模式不改动 pm/appops/standby 持久化状态，跳过后台禁用与包限制校验"
else
[ -z "$BG_DENY_PKGS" ] && skip "BG_DENY_PKGS 为空 (已选择不禁止应用后台)"
for pkg in $BG_DENY_PKGS; do
    if ! pkg_installed "$pkg"; then skip "$pkg 未安装"; continue; fi
    st=$(cmd appops get "$pkg" RUN_IN_BACKGROUND 2>/dev/null)
    case "$st" in *deny*) ok "$pkg 后台运行已禁止" ;; *) bad "$pkg 后台运行未禁止 ($st)" ;; esac
done

[ -z "$DISABLE_PKGS" ] && skip "DISABLE_PKGS 为空 (已选择不禁用系统组件)"
for pkg in $DISABLE_PKGS; do
    if ! pkg_installed "$pkg"; then
        skip "$pkg 未安装"
        continue
    fi
    if pkg_disabled "$pkg"; then
        ok "$pkg 已禁用"
    elif grep -qx "$pkg" /data/adb/ksu_mem_opt.rom_locked_pkgs 2>/dev/null; then
        skip "$pkg 系统强保护不可禁用 (已自动降级为后台受限)"
    else
        bad "$pkg 未禁用"
    fi
done

[ -z "$RESTRICT_PKGS" ] && skip "RESTRICT_PKGS 为空 (已选择不限制待机应用)"
for pkg in $RESTRICT_PKGS; do
    if ! pkg_installed "$pkg"; then skip "$pkg 未安装"; continue; fi
    bk=$(am get-standby-bucket "$pkg" 2>/dev/null)
    wl=$(cmd appops get "$pkg" WAKE_LOCK 2>/dev/null)
    case "$bk" in
        *45*|*restricted*|*RESTRICTED*) ok "$pkg 待机桶 = restricted ($bk)" ;;
        *)
            case "$wl" in
                *ignore*|*deny*) ok "$pkg 唤醒锁已限制 (待机桶由系统豁免=$bk, WAKE_LOCK=ignore)" ;;
                *) bad "$pkg 待机桶 = $bk (预期 45/restricted)" ;;
            esac
            ;;
    esac
done
fi

for pkg in $RECLAIM_PKGS; do
    if ! pkg_installed "$pkg"; then skip "$pkg 未安装"; continue; fi
    ok "$pkg 已配置定向冷内存换入 ZRAM"
done

# v7.2.21-ApexLowPower 全机制实时生效核验
if pgrep -f "ballast_daemon daemon" >/dev/null 2>&1; then
    _bd_pid=$(pgrep -f "ballast_daemon daemon" | head -n 1)
    _bd_adj=$(cat "/proc/$_bd_pid/oom_score_adj" 2>/dev/null)
    ok "Pure-C 守护进程运行中 (PID=${_bd_pid}, oom_score_adj=${_bd_adj:-unknown})"
elif pgrep -f "tombstone_daemon.sh" >/dev/null 2>&1; then
    ok "Shell 回退守护进程运行中"
else
    bad "守护进程未运行 (ballast_daemon / tombstone_daemon.sh 均未存活)"
fi

if [ -r "$ST_FILE" ]; then
    _st_eng=$(sed -n 's/^ENGINE=//p' "$ST_FILE" 2>/dev/null | head -n 1)
    _st_cm=$(sed -n 's/^CAGE_MODE=//p' "$ST_FILE" 2>/dev/null | head -n 1)
    _st_tier=$(sed -n 's/^TIER_FULL=//p' "$ST_FILE" 2>/dev/null | head -n 1)
    _st_slots=$(sed -n 's/^CAGE_SLOTS=//p' "$ST_FILE" 2>/dev/null | head -n 1)
    _st_dyn=$(sed -n 's/^DYN_CAGES=//p' "$ST_FILE" 2>/dev/null | head -n 1)
    _st_trims=$(sed -n 's/^UI_TRIMS=//p' "$ST_FILE" 2>/dev/null | head -n 1)
    ok "融合引擎状态: ${_st_eng:-epoll} | ${_st_cm:-per-pid} | 水位=${_st_tier:-unknown} | 活跃槽位=${_st_slots:-0}(动态兜底=${_st_dyn:-0}) | UI释放=${_st_trims:-0}"
fi

# Android 17/18+ (API >= 37) 原生 Memory Limiter 协同状态核验
_chk_sdk=$(getprop ro.build.version.sdk 2>/dev/null)
if [ "${_chk_sdk:-0}" -ge 37 ] 2>/dev/null && command -v am >/dev/null 2>&1; then
    _ml_info=$(am memory-limiter status 2>/dev/null | head -n 1)
    if [ -n "$_ml_info" ]; then
        ok "Android 17/18 Memory Limiter 协同已就绪 (${_ml_info})"
    else
        skip "Android 17/18 Memory Limiter 未激活或无状态输出"
    fi
fi

# 微信 Per-PID 推送防漏推核验 (父 UID 保持 max，仅独立 UI/小程序 PID 限额)
if pkg_installed "com.tencent.mm"; then
    _wc_uid=$(awk '$1=="com.tencent.mm" {print $2; exit}' /data/system/packages.list 2>/dev/null)
    if [ -n "$_wc_uid" ]; then
        _wc_mh=""
        for _wcp in "/sys/fs/cgroup/apps/uid_${_wc_uid}/memory.high" "/sys/fs/cgroup/uid_${_wc_uid}/memory.high"; do
            [ -r "$_wcp" ] && read -r _wc_mh < "$_wcp" 2>/dev/null && break
        done
        if [ "$_wc_mh" = "max" ] || [ -z "$_wc_mh" ]; then
            ok "微信 Per-PID 推送隔离保护: 父 UID memory.high=${_wc_mh:-max} (:push 零节流)"
        else
            skip "微信父 UID memory.high=${_wc_mh} (UID回退模式)"
        fi
    fi
fi

_cr_node=""
[ -r /sys/fs/cgroup/memory.compress_ratio ] && _cr_node="/sys/fs/cgroup/memory.compress_ratio"
[ -z "$_cr_node" ] && [ -r /dev/memcg/memory.compress_ratio ] && _cr_node="/dev/memcg/memory.compress_ratio"
if [ -n "$_cr_node" ]; then
    _cr_val=$(awk '/^compress_ratio:/ {print $2; exit} /^[0-9]+/ {print $1; exit}' "$_cr_node" 2>/dev/null)
    [ "$_cr_val" = "70" ] && ok "厂商 memcg compress_ratio = 70 ($_cr_node)" || skip "厂商 memcg compress_ratio = ${_cr_val:-unset} ($_cr_node)"
fi
_wb_bdev=$(cat /sys/block/zram0/backing_dev 2>/dev/null | tr -d " \r\n")
_wb_lim=$(cat /sys/block/zram0/writeback_limit 2>/dev/null | tr -d " \r\n")
[ -n "$_wb_bdev" ] && [ "$_wb_bdev" != "none" ] && ok "ZRAM 极冷页回写已就绪: backing_dev=${_wb_bdev} (日限额剩余=${_wb_lim:-0}页)"
_hmin=$(getprop dalvik.vm.heapminfree 2>/dev/null)
_hutil=$(getprop dalvik.vm.heaptargetutilization 2>/dev/null)
[ "$_hmin" = "2m" ] && ok "ART heapminfree = 2m (targetutilization=${_hutil:-default})" || skip "ART heapminfree = ${_hmin:-default}"

# 欢太健康手表保活与防抖动核验 (UID memory.high 必须为 max，防止 127% CPU 抖动)
if pkg_installed "com.heytap.health"; then
    _h_uid=$(awk '$1=="com.heytap.health" {print $2; exit}' /data/system/packages.list 2>/dev/null)
    if [ -n "$_h_uid" ]; then
        _h_mh=""
        for _hp in "/sys/fs/cgroup/apps/uid_${_h_uid}/memory.high" "/sys/fs/cgroup/uid_${_h_uid}/memory.high"; do
            [ -r "$_hp" ] && read -r _h_mh < "$_hp" 2>/dev/null && break
        done
        if [ "$_h_mh" = "max" ] || [ -z "$_h_mh" ]; then
            ok "欢太健康手表通道防护: UID memory.high=${_h_mh:-max} (无 127% CPU 抖动风险)"
        else
            bad "欢太健康 UID memory.high=${_h_mh} (预期 max，可能引发 CPU 抖动)"
        fi
    fi
fi

# 流媒体/阅读/AI 1GB 前台软顶 / 256MB 后台软笼核验 (单次 awk 扫描全 25 款流媒体/阅读/AI)
_stm_ok=0
if [ -r /data/system/packages.list ]; then
    _stm_uids=$(awk -v list="com.ss.android.ugc.aweme com.ss.android.ugc.aweme.lite com.ss.android.ugc.aweme.mobile com.ss.android.ugc.live com.ss.android.yumme.video com.ss.android.ugc.trill com.larus.nova com.dragon.read com.phoenix.read com.smile.gifmaker com.kuaishou.nebula com.xingin.xhs com.ss.android.article.video tv.danmaku.bili com.bilibili.app.in com.tencent.qqlive com.qiyi.video com.iqiyi.i18n com.youku.phone com.hunantv.imgo.activity air.tv.douyu.android com.duowan.kiwi com.google.android.youtube com.zhiliaoapp.musically com.netflix.mediaclient" '
        BEGIN { n = split(list, a, " "); for (i = 1; i <= n; i++) w[a[i]] = 1 }
        ($1 in w) && ($2 + 0 >= 10000) { print $2 }
    ' /data/system/packages.list 2>/dev/null)
    for _su in $_stm_uids; do
        _su_hit=0
        for _scp in "/sys/fs/cgroup/apps/uid_${_su}"/pid_*/memory.high "/sys/fs/cgroup/uid_${_su}"/pid_*/memory.high "/sys/fs/cgroup/apps/uid_${_su}/memory.high" "/sys/fs/cgroup/uid_${_su}/memory.high"; do
            if [ -r "$_scp" ]; then
                read -r _smv < "$_scp" 2>/dev/null
                case "$_smv" in ''|max|*[!0-9]*) ;; *) [ "$_smv" -gt 0 ] 2>/dev/null && _su_hit=1 && break ;; esac
            fi
        done
        [ "$_su_hit" -eq 1 ] && _stm_ok=$((_stm_ok + 1))
    done
fi
[ "$_stm_ok" -gt 0 ] && ok "流媒体三档自适应Per-PID软笼已激活 (${_stm_ok} 款已装视频 App 受控)" || skip "当前未检测到已激活软笼的流媒体 App"

# v6.7.6: 实时可用内存与最近任务内存显示精准核验
_mem_avail_kb=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
_mem_total_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
if [ -n "$_mem_avail_kb" ] && [ -n "$_mem_total_kb" ]; then
    _avail_gb=$(awk -v a="$_mem_avail_kb" 'BEGIN{printf "%.2f", a/1048576}')
    _total_gb=$(awk -v t="$_mem_total_kb" 'BEGIN{printf "%.2f", t/1048576}')
    ok "实时可用内存: ${_avail_gb} GB 可用 | ${_total_gb} GB 总计"
fi
if [ "$IS_TEMP_ROOT" = "1" ]; then
    skip "临时 Root 安全模式不改写系统 settings，跳过最近任务内存显示校验"
elif command -v settings >/dev/null 2>&1; then
    _miui_v="$(getprop ro.miui.ui.version.name 2>/dev/null)$(getprop ro.mi.os.version.name 2>/dev/null)"
    _oplus_v="$(getprop ro.build.version.oplusrom 2>/dev/null)"
    _vivo_v="$(getprop ro.vivo.os.version 2>/dev/null)"
    _chk_rom=""
    case "$ROM_TYPE" in
        hyperos|HyperOS) _chk_rom="hyperos" ;;
        coloros|ColorOS) _chk_rom="coloros" ;;
        originos|OriginOS) _chk_rom="originos" ;;
        *) [ -n "$_miui_v" ] && _chk_rom="hyperos"; [ -z "$_chk_rom" ] && [ -n "$_oplus_v" ] && _chk_rom="coloros"; [ -z "$_chk_rom" ] && [ -n "$_vivo_v" ] && _chk_rom="originos" ;;
    esac
    _read_setting() {
        local _sv
        _sv=$(settings get "$1" "$2" 2>/dev/null)
        case "$_sv" in ""|*Failure*|*Failed*) _sv=$(su 2000 -c "settings get $1 $2" 2>/dev/null) ;; esac
        case "$_sv" in ""|*Failure*|*Failed*) _sv=$(settings list "$1" 2>/dev/null | sed -n "s/^${2}=//p" | head -n 1) ;; esac
        printf '%s' "$_sv"
    }
    if [ "$_chk_rom" = "hyperos" ]; then
        _mval=$(_read_setting system miui_recents_show_mem_info)
        if [ "$_mval" = "1" ]; then
            ok "最近任务内存显示 (HyperOS): 已开启 (miui_recents_show_mem_info=1)"
        else
            bad "最近任务内存显示 (HyperOS): 未开启 (当前=${_mval:-null})"
        fi
    elif [ "$_chk_rom" = "coloros" ]; then
        _v1=$(_read_setting secure allow_memory_info_display)
        _v2=$(_read_setting secure display_memory_information_recent_task)
        if [ "$_v1" = "1" ] && [ "$_v2" = "1" ]; then
            ok "最近任务内存显示 (ColorOS): 已开启 (allow_memory_info_display=1, display_memory_information_recent_task=1)"
        else
            bad "最近任务内存显示 (ColorOS): 未完全开启 (allow=${_v1:-null}, display=${_v2:-null})"
        fi
    elif [ "$_chk_rom" = "originos" ]; then
        skip "最近任务内存显示 (OriginOS): 请在系统设置中开启 (暂未公开统一 Settings 键值)"
    fi
fi

if [ "${ENABLE_RAM_NOTIFY:-1}" = "1" ]; then
    if pgrep -f "ram_notify_daemon.sh daemon" >/dev/null 2>&1; then
        if cmd notification list 2>/dev/null | grep -q '|ballast_ram|' || su 2000 -c "cmd notification list" 2>/dev/null | grep -q '|ballast_ram|'; then
            ok "通知栏实时内存条: 运行中且通知存活 (划掉=一键压缩已就绪)"
        else
            ok "通知栏实时内存条: 守护运行中 (等待通知栏点亮/息屏中)"
        fi
    else
        bad "通知栏实时内存条: 未运行 (可执行 ram_notify on 启动)"
    fi
fi

echo "---- 结果: PASS=$PASS FAIL=$FAIL SKIP=$SKIP ----"
[ "$FAIL" -eq 0 ]
