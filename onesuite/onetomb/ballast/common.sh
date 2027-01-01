#!/system/bin/sh
# Ballast 共享库 - 通用工具函数 (v7.2.36+)
# 由 customize.sh/service.sh/start_temp_root.sh/tombstone_daemon.sh/ram_* 引用
# 用法: . /data/adb/modules/ksu_sys_mem_opt/common.sh

# ─────────────────────────────────────────────────────────────
# 版本与路径
# ─────────────────────────────────────────────────────────────
COMMON_SH_VERSION="7.2.36"
# 仅在未定义时初始化，避免覆盖调用者已设置的 MODDIR
[ -z "$MODDIR" ] && MODDIR="${0%/*}"
[ "$MODDIR" = "$0" ] && MODDIR="/data/adb/modules/ksu_sys_mem_opt"

# ─────────────────────────────────────────────────────────────
# 日志工具
# ─────────────────────────────────────────────────────────────
log() {
    local tag="${LOG_TAG:-ballast}"
    echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee /dev/kmsg | sed "s/^/$tag: /" >/dev/null 2>&1
}
log_info()  { log "[I] $*"; }
log_warn()  { log "[W] $*"; }
# ─────────────────────────────────────────────────────────────
# ZRAM 算法检测与自动择优 (service.sh + start_temp_root.sh 共用)
# ─────────────────────────────────────────────────────────────
_has_zram_alg() {
    local _avail="$1" _needle="$2"
    case " $_avail " in
        *" $_needle "*|*" [$_needle] "*) return 0 ;;
    esac
    return 1
}

select_best_zram_alg() {
    local _avail="$1" _pref="${2:-auto}" _mem_kb="${3:-0}"
    local _mem_gb _max_khz=0 _f _v _has_recomp=0
    [ -z "$_avail" ] && { echo "lz4"; return 0; }
    # 用户显式指定且可用
    if [ -n "$_pref" ] && [ "$_pref" != "auto" ] && _has_zram_alg "$_avail" "$_pref"; then
        echo "$_pref"
        return 0
    fi
    _mem_gb=$(( (_mem_kb + 524288) / 1048576 ))
    [ -e /sys/block/zram0/recomp_algorithm ] && _has_recomp=1
    # 读取最大 CPU 频率 (kHz) 判断算力
    for _f in /sys/devices/system/cpu/cpufreq/policy*/cpuinfo_max_freq /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq; do
        [ -r "$_f" ] || continue
        read -r _v < "$_f" 2>/dev/null
        case "$_v" in ''|*[!0-9]*) continue ;; esac
        [ "$_v" -gt "$_max_khz" ] && _max_khz="$_v"
    done
    # 1) OEM NEON/硬件加速 zstdn 兼顾高压缩率与低延迟，全档位优先
    if _has_zram_alg "$_avail" "zstdn"; then
        echo "zstdn"
        return 0
    fi
    # 2) 16G+ 大内存档位 或 支持二级重压缩的 12G 档位：主算法优先极速 lz4，兼顾前台零掉帧与冷页熄屏二次压实
    if [ "$_mem_gb" -ge 14 ] || { [ "$_mem_gb" -ge 10 ] && [ "$_has_recomp" -eq 1 ]; }; then
        if _has_zram_alg "$_avail" "lz4"; then echo "lz4"
        elif _has_zram_alg "$_avail" "lz4k"; then echo "lz4k"
        elif _has_zram_alg "$_avail" "lzo-rle"; then echo "lzo-rle"
        elif _has_zram_alg "$_avail" "zstd"; then echo "zstd"
        fi
    # 3) 8G 吃紧档位 / 无二级重压缩的 12G 旗舰芯：优先高压缩比 zstd 换取更高物理留存
    elif [ "$_max_khz" -eq 0 ] || [ "$_max_khz" -ge 2600000 ]; then
        if _has_zram_alg "$_avail" "zstd"; then echo "zstd"
        elif _has_zram_alg "$_avail" "lz4"; then echo "lz4"
        elif _has_zram_alg "$_avail" "lz4k"; then echo "lz4k"
        elif _has_zram_alg "$_avail" "lzo-rle"; then echo "lzo-rle"
        fi
    else
        if _has_zram_alg "$_avail" "lz4"; then echo "lz4"
        elif _has_zram_alg "$_avail" "lz4k"; then echo "lz4k"
        elif _has_zram_alg "$_avail" "lzo-rle"; then echo "lzo-rle"
        elif _has_zram_alg "$_avail" "zstd"; then echo "zstd"
        fi
    fi
}

# ─────────────────────────────────────────────────────────────
# 安全写入节点 (service.sh 使用)
# ─────────────────────────────────────────────────────────────
write_val() {
    local node="$1" value="$2"
    if [ ! -e "$node" ]; then
        log_warn "跳过不存在的节点: $node"
        return 1
    fi
    if echo "$value" > "$node" 2>/dev/null; then
        log_info "写入成功: $node = $value"
        return 0
    fi
    log_warn "写入失败: $node (目标值: $value)"
    return 1
}

# ─────────────────────────────────────────────────────────────
# 纯 Shell 读取 /proc/$pid/status 的有效 UID (字段 2：effective UID)
# ─────────────────────────────────────────────────────────────
read_proc_uid() {
    local _pid="$1" _k _real _eff _rest
    [ -r "/proc/$_pid/status" ] || return 1
    while read -r _k _real _eff _rest; do
        if [ "$_k" = "Uid:" ]; then
            printf '%s' "$_eff"   # 返回有效 UID (字段 2)，用于判断进程当前权限
            return 0
        fi
    done < "/proc/$_pid/status" 2>/dev/null
    return 1
}

# ─────────────────────────────────────────────────────────────
# 纯 Shell 读取 /proc/$pid/cmdline 的进程名 (零 tr/awk/cat 子进程)
# ─────────────────────────────────────────────────────────────
read_proc_name() {
    local _pid="$1" _cmd=""
    [ -r "/proc/$_pid/cmdline" ] || return 1
    IFS= read -r -d '' _cmd < "/proc/$_pid/cmdline" 2>/dev/null || [ -n "$_cmd" ] || return 1
    _cmd=${_cmd%%[[:space:]]*}
    [ -n "$_cmd" ] || return 1
    printf '%s' "$_cmd"
}

# ─────────────────────────────────────────────────────────────
# 纯 Shell 读取 /proc/uptime 整数秒 (零 date 子进程)
# ─────────────────────────────────────────────────────────────
read_uptime_sec() {
    local _up _idle
    if read -r _up _idle < /proc/uptime 2>/dev/null; then
        printf '%s' "${_up%%.*}"
        return 0
    fi
    date +%s
}

# ─────────────────────────────────────────────────────────────
# 亮/熄屏检测 (零 cat 子进程，遍历多背光节点)
# ─────────────────────────────────────────────────────────────
is_screen_on_fast() {
    local _b _val _found=0
    for _b in /sys/class/backlight/*/brightness /sys/class/leds/lcd-backlight/brightness; do
        if [ -r "$_b" ]; then
            _found=1
            read -r _val < "$_b" 2>/dev/null
            _val=${_val%%[[:space:]]*}
            [ "${_val:-0}" -gt 0 ] 2>/dev/null && return 0
        fi
    done
    [ "$_found" -eq 1 ] && return 1
    return 0  # 未找到背光节点时默认亮屏
}
is_screen_on() { is_screen_on_fast; }

# ─────────────────────────────────────────────────────────────
# 等待厂商 zram/init 脚本完成 (service.sh 使用)
# ─────────────────────────────────────────────────────────────
wait_vendor_zram() {
    local i=0 svc waited_ms=0
    for svc in init.oplus.nandswap.sh qcom-post-boot kernel-post-boot; do
        [ -z "$(getprop init.svc.$svc)" ] && continue
        i=0
        while [ $i -lt 30 ]; do
            if [ "$(getprop init.svc.$svc)" = "stopped" ]; then
                break
            fi
            sleep 0.5
            i=$((i + 1))
            waited_ms=$((waited_ms + 500))
        done
    done
    sleep 2
    log_info "已等待厂商 post-boot / zram 脚本完成 (识别系统: ${ROM_TYPE:-unknown}, 额外等待 ${waited_ms}ms)"
}

# ─────────────────────────────────────────────────────────────
# 通用清理锁目录
# ─────────────────────────────────────────────────────────────
cleanup_lock_dirs() {
    rm -rf /dev/.ballast_compact.lock /data/adb/.ballast_compact.lock 2>/dev/null
}
