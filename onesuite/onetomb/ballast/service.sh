#!/system/bin/sh
export PATH="/data/adb/ap/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"
MODDIR=${0%/*}
LOG_FILE="/data/adb/ksu_mem_opt.log"
CONF="/data/adb/ksu_mem_opt.conf"
PIN_FILE="/data/adb/ksu_mem_opt.alg_pinned"
ALG_CHOSEN_FILE="/data/adb/ksu_mem_opt.zram_alg_chosen"
PRIO_FALLBACK_FILE="/data/adb/ksu_mem_opt.prio_fallback"
APPLIED_HASH_FILE="/data/adb/ksu_mem_opt.applied_hash"
LAST_CONF_SIG=""
[ -r "$APPLIED_HASH_FILE" ] && read -r LAST_CONF_SIG < "$APPLIED_HASH_FILE" 2>/dev/null

# 引入共享库
[ -f "$MODDIR/common.sh" ] && . "$MODDIR/common.sh"

# 日志超过 200KB 时截断，否则追加
if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE")" -gt 204800 ]; then
    : > "$LOG_FILE"
fi

# 覆盖共享库的 log_* 以写入模块专用日志文件
log_info() { echo "[$(date '+%m-%d %H:%M:%S')] [INFO] $1" >> "$LOG_FILE"; }
log_warn() { echo "[$(date '+%m-%d %H:%M:%S')] [WARN] $1" >> "$LOG_FILE"; }
# 默认配置，可被 $CONF 覆盖
ROM_TYPE=""
RAM_TIER=""
ENABLE_ZRAM=1
ZRAM_PERCENT=""
ZRAM_MEM_LIMIT_PERCENT=""
ZRAM_ALG="auto"
ENABLE_VM=1
ENABLE_STOP_LOG_DAEMONS=1
ENABLE_KSM=1
KSM_SLEEP_MS=100
KSM_PAGES_TO_SCAN=1000
SWAPPINESS=120
BG_DENY_PKGS=""
DISABLE_PKGS=""
RESTRICT_PKGS=""
RECLAIM_PKGS=""
[ -f "$CONF" ] && . "$CONF"
_SRV_KB=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null)
_SRV_GB=$(( (${_SRV_KB:-16777216} + 524288) / 1048576 ))
case "$RAM_TIER" in
    8g|8G)   RAM_TIER="8g" ;;
    12g|12G) RAM_TIER="12g" ;;
    16g|16G) RAM_TIER="16g" ;;
    *) if [ "$_SRV_GB" -le 9 ]; then RAM_TIER="8g"; elif [ "$_SRV_GB" -le 13 ]; then RAM_TIER="12g"; else RAM_TIER="16g"; fi ;;
esac
if [ "$RAM_TIER" = "8g" ]; then
    _TIER_LABEL="8G"; _TIER_SWAP_MAX_KB=1310720; _TIER_HEADROOM_KB=786432
    _TIER_AVAIL_BUF="1000 750 1200 512"; _TIER_MAX_CACHED=8; _TIER_MAX_PHANTOM=12
    _DEF_ZP=100; _DEF_ZLP=50
elif [ "$RAM_TIER" = "12g" ]; then
    _TIER_LABEL="12G"; _TIER_SWAP_MAX_KB=2097152; _TIER_HEADROOM_KB=1048576
    _TIER_AVAIL_BUF="1400 1100 1600 640"; _TIER_MAX_CACHED=12; _TIER_MAX_PHANTOM=16
    _DEF_ZP=85; _DEF_ZLP=45
else
    _TIER_LABEL="16G"; _TIER_SWAP_MAX_KB=3145728; _TIER_HEADROOM_KB=1572864
    _TIER_AVAIL_BUF="1800 1400 2000 768"; _TIER_MAX_CACHED=16; _TIER_MAX_PHANTOM=16
    _DEF_ZP=75; _DEF_ZLP=45
fi
case "$ZRAM_PERCENT" in ''|*[!0-9]*) ZRAM_PERCENT=$_DEF_ZP ;; esac
case "$ZRAM_MEM_LIMIT_PERCENT" in ''|*[!0-9]*) ZRAM_MEM_LIMIT_PERCENT=$_DEF_ZLP ;; esac

# 若配置未记录 ROM_TYPE，动态探测当前系统 (HyperOS/MIUI vs ColorOS/Oplus vs FlymeOS/魅族)
if [ -z "$ROM_TYPE" ]; then
    if [ -n "$(getprop ro.mi.os.version.name)" ] || [ -n "$(getprop ro.miui.ui.version.name)" ] || [ -d /system_ext/app/miuisystem ]; then
        ROM_TYPE="hyperos"
    elif [ -n "$(getprop ro.build.version.oplusrom)" ] || [ -n "$(getprop ro.oplus.version.base)" ]; then
        ROM_TYPE="coloros"
    elif [ -n "$(getprop ro.flyme.version.id)" ] || [ -n "$(getprop ro.build.flyme.version)" ] || [ -e /proc/mz_memory ] || case "$(getprop ro.build.display.id 2>/dev/null)" in *[Ff]lyme*) true ;; *) false ;; esac; then
        ROM_TYPE="flyme"
    elif [ -n "$(getprop ro.vivo.os.version)" ] || [ -n "$(getprop ro.vivo.os.build.display.id)" ] || grep -q "^com.bbk.launcher2 " /data/system/packages.list 2>/dev/null; then
        ROM_TYPE="originos"
    else
        ROM_TYPE="generic"
    fi
fi
CUR_CONF_SIG="${ROM_TYPE}|${ZRAM_PERCENT}|${SWAPPINESS}|${BG_DENY_PKGS}|${DISABLE_PKGS}|${RESTRICT_PKGS}"

# 开机清理可能残留的压缩锁目录，防止断电/崩溃后死锁
cleanup_lock_dirs

# 仅接受数字，防止配置错误
case "$ZRAM_PERCENT" in ''|*[!0-9]*) ZRAM_PERCENT=$_DEF_ZP ;; esac
case "$ZRAM_MEM_LIMIT_PERCENT" in ''|*[!0-9]*) ZRAM_MEM_LIMIT_PERCENT=$_DEF_ZLP ;; esac
SWAPPINESS=100 # [OneTomb v3.0] 恢复 OPPO 原厂 vm_swappiness=100（配合 direct=40 兼顾前台流畅与异步压缩）
[ "$ZRAM_PERCENT" -lt 10 ] && ZRAM_PERCENT=10
[ "$ZRAM_PERCENT" -gt 110 ] && ZRAM_PERCENT=110
[ "$ZRAM_MEM_LIMIT_PERCENT" -gt 80 ] && ZRAM_MEM_LIMIT_PERCENT=80

# write_val 由 common.sh 提供 (service.sh 专用日志已在 log_info/log_warn 中处理)

# 等待系统完全启动，避开厂商 post-boot 脚本
until [ "$(getprop sys.boot_completed)" = "1" ]; do
    sleep 2
done
sleep 15

# 兼容等待 ColorOS (init.oplus.nandswap.sh) 与 HyperOS/高通 (qcom-post-boot / kernel-post-boot) 的 zram 初始化结束
# wait_vendor_zram 由 common.sh 提供
wait_vendor_zram
log_info "=== 系统启动完成，开始调优 (Universal 3in1 ${_TIER_LABEL} 档 - ROM: $ROM_TYPE) ==="

# 格式化并启用 swap，记录每一步的真实报错；带优先级失败则回退为默认优先级并记录标记供 check.sh 区分
activate_swap() {
    local dev="$1" bytes="$2" alg="$3" out
    local MKSWAP=mkswap SWAPON=swapon
    rm -f "$PRIO_FALLBACK_FILE"
    [ -x /system/bin/mkswap ] && MKSWAP=/system/bin/mkswap
    [ -x /system/bin/swapon ] && SWAPON=/system/bin/swapon
    out=$($MKSWAP "$dev" 2>&1) || { log_warn "mkswap 失败: $out"; return 1; }
    out=$($SWAPON -p 32758 "$dev" 2>&1)
    if [ $? -ne 0 ]; then
        log_warn "swapon -p 失败: $(echo "$out" | head -n 1) ，回退为默认优先级重试"
        out=$($SWAPON "$dev" 2>&1)
        if [ $? -ne 0 ]; then
            log_warn "swapon 失败: $out"
            return 1
        fi
        touch "$PRIO_FALLBACK_FILE" 2>/dev/null
    fi
    log_info "当前 comp_algorithm: $(cat /sys/block/zram0/comp_algorithm 2>/dev/null) | swaps: $(grep zram0 /proc/swaps | tr -s ' ')"
    local _zmb=""
    [ -n "$bytes" ] && _zmb=$(awk -v b="$bytes" 'BEGIN { printf "%.0f", b / 1048576 }')
    log_info "ZRAM 已启用: $([ -n "$_zmb" ] && echo "${_zmb} MB, 算法: $(alg_now)")"
    return 0
}

alg_now() { sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/block/zram0/comp_algorithm 2>/dev/null; }

# _has_zram_alg, select_best_zram_alg 由 common.sh 提供
select_best_recomp_alg() {
    local _recomp_avail="$1" _primary="$2" _cand
    [ -z "$_recomp_avail" ] && return 0
    # 主算法已是 zstd 时无需再配置二级重压缩
    [ "$_primary" = "zstd" ] && return 0
    for _cand in zstd lz4m zstdn; do
        [ "$_cand" = "$_primary" ] && continue
        if _has_zram_alg "$_recomp_avail" "$_cand"; then
            echo "$_cand"
            return 0
        fi
    done
}

setup_zram() {
    local zram_sys="/sys/block/zram0"
    rm -f "$PIN_FILE"
    local zram_dev="/dev/block/zram0"

    if [ ! -d "$zram_sys" ] || [ ! -b "$zram_dev" ]; then
        log_warn "设备不支持 zram0，跳过 ZRAM 配置。"
        return
    fi

    local mem_total_kb mem_avail_kb prev_bytes target_bytes limit_bytes
    mem_total_kb=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo)
    mem_avail_kb=$(awk '/MemAvailable/ {print $2; exit}' /proc/meminfo)
    prev_bytes=$(cat "$zram_sys/disksize" 2>/dev/null)
    # 全程 awk 64位浮点计算字节，彻底规避精简 32 位 mksh 超过 2.14GB (16G 75% ≈ 12GB) 时的有符号整数溢出
    if [ "$RAM_TIER" = "8g" ] && [ "$ZRAM_PERCENT" -ge 100 ]; then
        target_bytes=8589934592
    elif [ "$RAM_TIER" = "12g" ] && [ "$ZRAM_PERCENT" -eq 85 ]; then
        target_bytes=10737418240
    else
        target_bytes=$(awk -v m="${mem_total_kb:-0}" -v p="$ZRAM_PERCENT" 'BEGIN { printf "%.0f", int((m * p) / 100) * 1024 }')
    fi
    limit_bytes=$(awk -v m="${mem_total_kb:-0}" -v p="$ZRAM_MEM_LIMIT_PERCENT" 'BEGIN { printf "%.0f", int((m * p) / 100) * 1024 }')

    local swap_used_kb
    swap_used_kb=$(awk '/SwapTotal/ {t=$2} /SwapFree/ {f=$2} END {print t-f}' /proc/meminfo)
    # 16G 大内存适配：只要当前 Swap 占用低于 3GB 且可用物理内存富余 1.5GB 以上，即可安全卸载重置
    if [ "${swap_used_kb:-0}" -gt "$_TIER_SWAP_MAX_KB" ] || [ "${mem_avail_kb:-0}" -lt $(( ${swap_used_kb:-0} + _TIER_HEADROOM_KB )) ]; then
        log_warn "Swap 已使用 ${swap_used_kb} kB (可用物理内存 ${mem_avail_kb} kB)，跳过 ZRAM 重置。"
        if [ "$ZRAM_MEM_LIMIT_PERCENT" -gt 0 ] && [ -w "$zram_sys/mem_limit" ]; then
            local _cur_compr _safe_ml
            _cur_compr=$(awk '{print $3+0; exit}' "$zram_sys/mm_stat" 2>/dev/null)
            _safe_ml=$(awk -v l="${limit_bytes:-0}" -v c="${_cur_compr:-0}" 'BEGIN { print (l > 0 && l > (c + 536870912)) ? 1 : 0 }')
            [ "$_safe_ml" = "1" ] && write_val "$zram_sys/mem_limit" "$limit_bytes"
        fi
        return
    fi

    local avail_algs chosen_alg=""
    avail_algs=$(cat "$zram_sys/comp_algorithm" 2>/dev/null)
    chosen_alg=$(select_best_zram_alg "$avail_algs" "${ZRAM_ALG:-auto}" "$mem_total_kb")
    [ -n "$chosen_alg" ] && echo "$chosen_alg" > "$ALG_CHOSEN_FILE" 2>/dev/null
    log_info "可用算法: $avail_algs | 模式:${ZRAM_ALG:-auto} -> 自动择优: ${chosen_alg:-保持默认}"

    local _prev_bdev=""
    [ -r "$zram_sys/backing_dev" ] && _prev_bdev=$(cat "$zram_sys/backing_dev" 2>/dev/null | tr -d '() \t\r\n')
    # v7.2.29: ColorOS 混合交换池 (chp) 保护 — 若原厂 CHP 池已启用且容量 >= 目标90%，避免 swapoff/reset 破坏原厂池，仅原地收紧 mem_limit
    if [ "$_prev_bdev" = "chp" ] && grep -q "zram0" /proc/swaps 2>/dev/null; then
        local _chp_ok
        _chp_ok=$(awk -v g="${prev_bytes:-0}" -v w="${target_bytes:-0}" 'BEGIN { print (w > 0 && g >= (w * 0.90)) ? 1 : 0 }')
        if [ "$_chp_ok" = "1" ]; then
            if [ "$ZRAM_MEM_LIMIT_PERCENT" -gt 0 ] && [ -w "$zram_sys/mem_limit" ]; then
                local _cur_compr _safe_ml
                _cur_compr=$(awk '{print $3+0; exit}' "$zram_sys/mm_stat" 2>/dev/null)
                _safe_ml=$(awk -v l="${limit_bytes:-0}" -v c="${_cur_compr:-0}" 'BEGIN { print (l > 0 && l > (c + 536870912)) ? 1 : 0 }')
                [ "$_safe_ml" = "1" ] && write_val "$zram_sys/mem_limit" "$limit_bytes"
            fi
            log_info "检测到原厂 ColorOS CHP 混合交换池已达标 (${prev_bytes}B)，跳过 reset 并原地优化 mem_limit"
            return
        fi
    fi

    if grep -q "zram0" /proc/swaps; then
        if ! swapoff "$zram_dev" 2>/dev/null; then
            log_warn "卸载 zram0 失败，终止重配置。"
            return
        fi
    fi

    write_val "$zram_sys/reset" "1"
    # [OneTomb v2.7] 清理旧版磁盘回写 loop，纯内存 ZRAM 零闪存回写
    if [ "${ENABLE_ZRAM_WB:-0}" != "1" ]; then
        [ -w "$zram_sys/writeback_limit_enable" ] && write_val "$zram_sys/writeback_limit_enable" "0"
        losetup -a 2>/dev/null | while IFS=: read -r _dev _rest; do case "$_rest" in *ballast_zram_wb.img*) losetup -d "$_dev" 2>/dev/null ;; esac; done
        rm -f /data/adb/ballast_zram_wb.img 2>/dev/null
    fi
    if [ "${ENABLE_ZRAM_WB:-0}" = "1" ] && [ -n "$_prev_bdev" ] && [ "$_prev_bdev" != "none" ] && [ "$_prev_bdev" != "chp" ] && [ -b "$_prev_bdev" ] && [ -w "$zram_sys/backing_dev" ]; then
        write_val "$zram_sys/backing_dev" "$_prev_bdev"
    elif [ "${ENABLE_ZRAM_WB:-0}" = "1" ] && [ -w "$zram_sys/backing_dev" ] && { [ -z "$_prev_bdev" ] || [ "$_prev_bdev" = "none" ]; }; then
        # v7.2.29-HighAvail: Toybox 安全挂载 2~3GB ZRAM 极冷页回写盘 (限流 1.5GB/天护闪存)
        local _data_free_kb _wb_mb=0 _wb_img="/data/adb/ballast_zram_wb.img" _wb_loop=""
        _data_free_kb=$(df -k /data 2>/dev/null | awk 'NR==2 {print $4; exit}')
        case "$_data_free_kb" in ""|*[!0-9]*) _data_free_kb=0 ;; esac
        if [ "$_data_free_kb" -ge 15728640 ]; then _wb_mb=3072
        elif [ "$_data_free_kb" -ge 8388608 ]; then _wb_mb=2048
        fi
        if [ "$_wb_mb" -gt 0 ] && command -v losetup >/dev/null 2>&1; then
            _wb_loop=$(losetup -a 2>/dev/null | awk -F: -v p="$_wb_img" '$0 ~ p {print $1; exit}')
            if [ -z "$_wb_loop" ]; then
                if [ ! -f "$_wb_img" ]; then
                    truncate -s "${_wb_mb}M" "$_wb_img" 2>/dev/null || dd if=/dev/zero of="$_wb_img" bs=1048576 count=1 seek="$((_wb_mb - 1))" >/dev/null 2>&1
                    chmod 0600 "$_wb_img" 2>/dev/null
                fi
                if [ -f "$_wb_img" ]; then
                    _wb_loop=$(losetup -f 2>/dev/null)
                    if [ -n "$_wb_loop" ] && ! losetup "$_wb_loop" "$_wb_img" >/dev/null 2>&1; then
                        _wb_loop=""
                    fi
                fi
            fi
            if [ -n "$_wb_loop" ] && [ -b "$_wb_loop" ]; then
                if write_val "$zram_sys/backing_dev" "$_wb_loop"; then
                    log_info "ZRAM 极冷页回写已挂载: $_wb_loop (${_wb_mb}MB)"
                else
                    losetup -d "$_wb_loop" >/dev/null 2>&1
                    _wb_loop=""
                fi
            fi
        fi
    fi
    [ -n "$chosen_alg" ] && write_val "$zram_sys/comp_algorithm" "$chosen_alg"
    if [ -w "$zram_sys/recomp_algorithm" ]; then
        local _recomp_avail _recomp_alg
        _recomp_avail=$(cat "$zram_sys/recomp_algorithm" 2>/dev/null)
        _recomp_alg=$(select_best_recomp_alg "$_recomp_avail" "${chosen_alg:-$(alg_now)}")
        if [ -n "$_recomp_alg" ]; then
            if write_val "$zram_sys/recomp_algorithm" "algo=${_recomp_alg} priority=1"; then
                log_info "ZRAM 二级重压缩已配置 (recomp_algorithm): ${chosen_alg:-default} -> ${_recomp_alg} (熄屏零闪存损耗二次压实)"
            else
                log_info "ZRAM 二级重压缩保持内核默认配置: $(cat "$zram_sys/recomp_algorithm" 2>/dev/null)"
            fi
        fi
    fi

    if write_val "$zram_sys/disksize" "$target_bytes"; then
        if [ -n "$chosen_alg" ] && [ "$(alg_now)" != "$chosen_alg" ]; then
            write_val "$zram_sys/comp_algorithm" "$chosen_alg"
            if [ "$(alg_now)" != "$chosen_alg" ]; then
                local _want_alg="$chosen_alg"
                chosen_alg=$(alg_now)
                echo "$chosen_alg" > "$PIN_FILE"
                log_warn "内核在初始化时固定了压缩算法为 $chosen_alg，无法改为 $_want_alg。"
            fi
        fi
        if [ "$ZRAM_MEM_LIMIT_PERCENT" -gt 0 ] && [ -e "$zram_sys/mem_limit" ]; then
            write_val "$zram_sys/mem_limit" "$limit_bytes"
        fi
        local _cur_bdev_wb=""
        [ -r "$zram_sys/backing_dev" ] && _cur_bdev_wb=$(cat "$zram_sys/backing_dev" 2>/dev/null | tr -d "() \t\r\n")
        if [ -n "$_cur_bdev_wb" ] && [ "$_cur_bdev_wb" != "none" ]; then
            [ -w "$zram_sys/writeback_limit_enable" ] && write_val "$zram_sys/writeback_limit_enable" "1"
            [ -w "$zram_sys/writeback_limit" ] && write_val "$zram_sys/writeback_limit" "393216"
        fi
        if ! activate_swap "$zram_dev" "$target_bytes" "$chosen_alg"; then
            log_warn "启用新容量 swap 失败，回滚原容量 (${prev_bytes:-0}) 并恢复 swap。"
            write_val "$zram_sys/reset" "1"
            [ -n "$prev_bytes" ] && [ "$prev_bytes" != "0" ] && write_val "$zram_sys/disksize" "$prev_bytes"
            activate_swap "$zram_dev" "$prev_bytes" ""
        fi
    else
        log_warn "设置 disksize 失败，回滚原容量 (${prev_bytes:-0}) 并恢复 swap。"
        [ -n "$prev_bytes" ] && [ "$prev_bytes" != "0" ] && write_val "$zram_sys/disksize" "$prev_bytes"
        activate_swap "$zram_dev" "$prev_bytes" ""
    fi
}

setup_vm() {
    local vm="/proc/sys/vm"
    [ "$SWAPPINESS" -gt 100 ] && [ ! -e /sys/kernel/mm/lru_gen/enabled ] && SWAPPINESS=100
    write_val "$vm/swappiness" "$SWAPPINESS" || write_val "$vm/swappiness" "100"
    for _sp in /proc/oplus_mem/swappiness_para /proc/oplus_healthinfo/swappiness_para; do
        if [ -w "$_sp" ]; then
            write_val "$_sp" "vm_swappiness=$SWAPPINESS"
            write_val "$_sp" "direct_swappiness=40"
            write_val "$_sp" "swapd_swappiness=$SWAPPINESS"
        fi
    done
    write_val "$vm/page-cluster" "0"
    # v7.2.36-Tier3Push-SweetSpot 甜点平衡参数：
    # 1) vm_swappiness=120 + ColorOS direct_swappiness=40 + swapd_swappiness=120：后台积极异步换出、前台分配少同步直压，兼顾高可用内存与流畅度；
    # 2) watermark_scale_factor=10 + watermark_boost_factor=0：消除内核高水位预留扣减，多释放 400~600MB 可用内存；
    # 3) MGLRU min_ttl_ms=1000：1.0s 年轻代热页防抖保护，杜绝高频压缩抖动与切应用卡顿。
    write_val "$vm/vfs_cache_pressure" "100"
    write_val "$vm/dirty_ratio" "15"
    write_val "$vm/dirty_background_ratio" "5"
    write_val "$vm/watermark_scale_factor" "10"
    : # [OneTomb v3.0] 不将 watermark_boost_factor 写死为 0，保留内核默认碎片水位调节
    [ -e "$vm/compact_unevictable_allowed" ] && write_val "$vm/compact_unevictable_allowed" "0"
    # ColorOS (cgroup2) / Flyme (/dev/memcg smartswap) 原生 memcg 自动换出水位联调
    for _mroot in /sys/fs/cgroup /dev/memcg; do
        : # [OneTomb v2.7] 不覆盖 OPPO 原生内存压缩水位参数
    done

    if [ -e /sys/kernel/mm/lru_gen/enabled ]; then
        write_val "/sys/kernel/mm/lru_gen/enabled" "3" # [OneTomb v3.0] 显式对齐稳定态 0x0003
        write_val "/sys/kernel/mm/lru_gen/min_ttl_ms" "1000"
    fi

    # KSM 内核同页合并 (开机启用，deep_idle 模式自动加速扫描)
    if [ "${ENABLE_KSM:-0}" = "1" ] && [ -d /sys/kernel/mm/ksm ]; then
        if [ -w /sys/kernel/mm/ksm/run ]; then
            write_val "/sys/kernel/mm/ksm/run" "1"
            write_val "/sys/kernel/mm/ksm/sleep_millisecs" "${KSM_SLEEP_MS:-100}"
            write_val "/sys/kernel/mm/ksm/pages_to_scan" "${KSM_PAGES_TO_SCAN:-1000}"
            log_info "KSM 已启用 (sleep_ms=${KSM_SLEEP_MS:-100}, pages_to_scan=${KSM_PAGES_TO_SCAN:-1000})"
        fi
    fi

    # 关闭厂商无意义后台幽灵预加载 (不杀用户已打开的真实后台！)，省下 1~1.5GB 物理内存
    setprop persist.sys.oplus.preload.enable 1 2>/dev/null
    setprop sys.oplus.preload.enable 1 2>/dev/null
    setprop persist.vendor.oplus.preload "" 2>/dev/null
    setprop persist.sys.prestart.proc "" 2>/dev/null
    setprop persist.sys.miui_preload_enable 0 2>/dev/null
    setprop persist.vivo.qos.prestartapp false 2>/dev/null
    setprop persist.vivo.qos.downprestartapp false 2>/dev/null

    local lmk="/sys/module/lowmemorykiller/parameters"
    [ -d "$lmk" ] && write_val "$lmk/minfree" "18432,23040,27648,32256,55296,80640"

    if command -v cmd >/dev/null 2>&1; then
        # v6.7.6 16G 高可用与多任务平衡缓存池 (16 缓存进程 + 16 虚幻子进程)
        # [OneTomb v2.7] 撤销旧版 max_cached_processes=16 限制，恢复系统原生多任务缓存上限
        cmd device_config delete activity_manager max_cached_processes >/dev/null 2>&1
        cmd device_config delete activity_manager max_phantom_processes >/dev/null 2>&1
        cmd device_config delete activity_manager_native_boot max_cached_processes >/dev/null 2>&1
        settings delete global activity_manager_constants >/dev/null 2>&1
        # 架构解耦：将 Android 原生 CachedAppOptimizer 退居为深层缓存兜底 (cutoff_adj=900, debounce=600000ms)，
        # 由自研 Pure-C 守护进程执行 12s 温和墓碑 + 90% 冷匿名页压缩
        # [OneTomb] 不改写 AOSP CachedAppOptimizer freezer 参数，冻结统一由 ColorOS 原生 Elsa/Hans 墓碑负责
        log_info "已恢复系统原生 max_cached_processes 缓存上限（旧版16进程限制已清除）"
        # [OneTomb v3.0] 清除旧版关闭 USAP 的覆盖，恢复系统原生预孵化进程池加速冷启动
        cmd device_config delete runtime_native usap_pool_enabled >/dev/null 2>&1
        cmd device_config delete runtime_native usap_pool_size_max >/dev/null 2>&1
        cmd device_config delete runtime_native usap_pool_size_min >/dev/null 2>&1
    fi
    setprop persist.device_config.runtime_native.usap_pool_enabled "" 2>/dev/null
}

get_pids() {
    local target="$1"
    { pidof "$target" 2>/dev/null | tr ' ' '\n'; pgrep -f "^${target}($|:)" 2>/dev/null; } | sort -u
}

# 一次性缓存已安装与已禁用包列表，将开机 100+ 次 pm Binder 调用压缩为 2 次
ALL_PKGS_CACHE=""
DISABLED_PKGS_CACHE=""
# 优先直接解析 /data/system/packages.list 与 package-restrictions.xml，消除开机 pm Binder 调用
refresh_pkg_cache() {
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
}
_PKG_NL="
"
pkg_is_installed() {
    case "${_PKG_NL}${ALL_PKGS_CACHE}${_PKG_NL}" in *"${_PKG_NL}package:$1${_PKG_NL}"*) return 0 ;; esac
    return 1
}
pkg_is_disabled() {
    case "${_PKG_NL}${DISABLED_PKGS_CACHE}${_PKG_NL}" in *"${_PKG_NL}package:$1${_PKG_NL}"*) return 0 ;; esac
    return 1
}

stop_unnecessary_daemons() {
    local svc stopped_list=""
    setprop persist.traced.enable 0 2>/dev/null
    setprop persist.sys.misight.enable 0 2>/dev/null
    setprop debug.atrace.tags.enableflags 0 2>/dev/null
    setprop sys.oplus.wifi.dump.enable 0 2>/dev/null
    setprop sys.oplus.wifi.dump.needupload 0 2>/dev/null
    setprop sys.oplus.storage.tracing.switch 0 2>/dev/null
    setprop sys.oplus.bt.collect_snoop_logcat 0 2>/dev/null
    setprop sys.oplus.olc.packupminidump false 2>/dev/null
    setprop persist.vivo.qos.app.bigdata.support false 2>/dev/null
    setprop persist.vivo.rendering_big_data false 2>/dev/null
    # 同时覆盖小米澎湃OS与 ColorOS / MTK / 高通的非必要日志与遥测守护进程（仅对处于 running 状态的进程生效，绝不触碰 millet_*）
    for svc in misight vendor.mi_misight charge_logger nativehang-dumpstate traced traced_probes traced_perf incidentd dumpstate_nwatchcall qseelogd vendor.ss_ramdump vendor.ipacm-diag vendor.mstatdaemon vendor.atrace-hal-1-0 getdump_hal logcatkernel logcatlog bootlog minidump64 connsyslogger mobile_log_d netdiag bsp_kevent emdlogger wifi_dump bt_dump gps_dump lbs_dbg_ext mtk-mbrain vendor.mbrain-default bbk_atrace vendor.bbklog-default hal_cameralog_default midasd ostatsd ostats_pullerd ostats_tpd vendor.diag-router oplus.hardware.olc-2-0 criticallog oplus_sensor_fb aee_aed aee_aed64 aee_aedv aee_aedv64 aee_aed64_v2 aee_aedv64_v2; do
        if [ "$(getprop "init.svc.$svc")" = "running" ]; then
            stop "$svc" >/dev/null 2>&1
            stopped_list="$stopped_list $svc"
        fi
    done
    [ -n "$stopped_list" ] && log_info "已停止非必要原生日志/遥测守护进程:$stopped_list"
}

# 检查目标应用是否正处于前台或拥有可见/前台服务 (adj <= 200)
is_pkg_foreground_now() {
    local pkg="$1" pid adj
    for pid in $(get_pids "$pkg"); do
        [ -r "/proc/$pid/oom_score_adj" ] || continue
        read -r adj < "/proc/$pid/oom_score_adj" 2>/dev/null
        case "$adj" in ''|*[!0-9-]*) continue ;; esac
        [ "$adj" -le 100 ] && return 0
    done
    return 1
}

deny_background() {
    # v5.0 开机幂等快路径：若配置文件签名未变化（上次开机已持久化写入 /data/system/appops.xml），直接跳过 30+ 次 pm/appops Binder 调用，仅对运行中后台目标执行清理
    if [ -n "$LAST_CONF_SIG" ] && [ "$CUR_CONF_SIG" = "$LAST_CONF_SIG" ]; then
        local _p
        for _p in $BG_DENY_PKGS; do
            [ "$_p" = "com.tencent.mm" ] || [ "$_p" = "com.fcpower" ] && continue
            pkg_is_installed "$_p" || continue
            if ! is_pkg_foreground_now "$_p"; then
                am force-stop "$_p" >/dev/null 2>&1
                pkill -9 -f "^${_p}($|:)" >/dev/null 2>&1
            fi
        done
        log_info "配置未变动，开机幂等跳过重复 pm/appops Binder 调用 (已清理 BG_DENY 后台进程)"
        return 0
    fi
    if pkg_is_installed "com.tencent.mm"; then
        pm enable "com.tencent.mm/com.tencent.mm.booter.CoreService" >/dev/null 2>&1
        pm enable 'com.tencent.mm/com.tencent.mm.booter.NotifyReceiver$NotifyService' >/dev/null 2>&1
        if [ "$ROM_TYPE" != "coloros" ]; then
            pm enable "com.tencent.mm/com.xiaomi.mipush.sdk.PushMessageHandler" >/dev/null 2>&1
            pm enable "com.tencent.mm/com.xiaomi.mipush.sdk.MessageHandleService" >/dev/null 2>&1
        fi
        if [ "$ROM_TYPE" != "hyperos" ]; then
            pm enable "com.tencent.mm/com.heytap.msp.push.service.DataMessageCallbackService" >/dev/null 2>&1
            pm enable "com.tencent.mm/com.heytap.msp.push.service.CompatibleDataMessageCallbackService" >/dev/null 2>&1
        fi
        if [ "$ROM_TYPE" = "flyme" ]; then
            pm enable "com.tencent.mm/com.meizu.cloud.pushsdk.NotificationService" >/dev/null 2>&1
            pm enable "com.tencent.mm/com.meizu.cloud.pushsdk.SystemReceiver" >/dev/null 2>&1
        fi
        if [ "$ROM_TYPE" = "originos" ]; then
            pm enable "com.tencent.mm/com.vivo.push.sdk.service.CommandClientService" >/dev/null 2>&1
        fi
        cmd appops set com.tencent.mm RUN_IN_BACKGROUND allow >/dev/null 2>&1
        cmd appops set com.tencent.mm RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
        cmd appops set com.tencent.mm START_FOREGROUND allow >/dev/null 2>&1
        cmd appops set com.tencent.mm BOOT_COMPLETED allow >/dev/null 2>&1
        cmd appops set com.tencent.mm WAKE_LOCK allow >/dev/null 2>&1
        [ "$ROM_TYPE" = "hyperos" ] && cmd appops set com.tencent.mm 10008 allow >/dev/null 2>&1
        am set-standby-bucket com.tencent.mm active >/dev/null 2>&1
        dumpsys deviceidle whitelist +com.tencent.mm >/dev/null 2>&1
        if pkg_is_installed "com.xiaomi.xmsf"; then
            am set-standby-bucket com.xiaomi.xmsf active >/dev/null 2>&1
            dumpsys deviceidle whitelist +com.xiaomi.xmsf >/dev/null 2>&1
        fi
        if pkg_is_installed "com.meizu.cloud"; then
            cmd appops set com.meizu.cloud RUN_IN_BACKGROUND allow >/dev/null 2>&1
            cmd appops set com.meizu.cloud RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
            cmd appops set com.meizu.cloud WAKE_LOCK default >/dev/null 2>&1
            am set-standby-bucket com.meizu.cloud active >/dev/null 2>&1
            dumpsys deviceidle whitelist +com.meizu.cloud >/dev/null 2>&1
        fi
        log_info "已配置微信三系统推送通道常驻保活与消息秒收策略: com.tencent.mm"
    fi
    local pkg
    [ -z "$BG_DENY_PKGS" ] && return
    for pkg in $BG_DENY_PKGS; do
        [ "$pkg" = "com.tencent.mm" ] || [ "$pkg" = "com.fcpower" ] && continue
        if ! pkg_is_installed "$pkg"; then
            log_warn "应用未安装，跳过后台限制: $pkg"
            continue
        fi
        # 阻断厂商推送后台唤醒被压制应用 (MsfService 仅在 customize.sh 安装期恢复，不在开机重复 enable 以免唤醒后再杀)
        pm disable "$pkg/com.xiaomi.mipush.sdk.PushMessageHandler" >/dev/null 2>&1
        pm disable "$pkg/com.xiaomi.mipush.sdk.MessageHandleService" >/dev/null 2>&1
        pm disable "$pkg/com.heytap.msp.push.service.DataMessageCallbackService" >/dev/null 2>&1
        pm disable "$pkg/com.heytap.msp.push.service.CompatibleDataMessageCallbackService" >/dev/null 2>&1
        pm disable "$pkg/com.meizu.cloud.pushsdk.NotificationService" >/dev/null 2>&1
        pm disable "$pkg/com.meizu.cloud.pushsdk.SystemReceiver" >/dev/null 2>&1
        pm disable "$pkg/com.vivo.push.sdk.service.CommandClientService" >/dev/null 2>&1
        cmd appops set "$pkg" RUN_IN_BACKGROUND deny >/dev/null 2>&1
        cmd appops set "$pkg" RUN_ANY_IN_BACKGROUND deny >/dev/null 2>&1
        cmd appops set "$pkg" START_FOREGROUND deny >/dev/null 2>&1
        cmd appops set "$pkg" BOOT_COMPLETED ignore >/dev/null 2>&1
        cmd appops set "$pkg" WAKE_LOCK ignore >/dev/null 2>&1
        [ "$ROM_TYPE" = "hyperos" ] && cmd appops set "$pkg" 10008 ignore >/dev/null 2>&1
        am set-standby-bucket "$pkg" restricted >/dev/null 2>&1
        if ! is_pkg_foreground_now "$pkg"; then
            am force-stop "$pkg" >/dev/null 2>&1
            pkill -9 -f "^${pkg}($|:)" >/dev/null 2>&1
        fi
        log_info "已配置前台正常使用、离开前台彻底压制策略: $pkg"
    done
}

ROM_LOCKED_FILE="/data/adb/ksu_mem_opt.rom_locked_pkgs"
disable_apps() {
    # [OneTomb] 不做任何应用禁用/恢复
    return 0
}

restrict_apps() {
    local pkg pid
    [ -z "$RESTRICT_PKGS" ] && return
    for pkg in $RESTRICT_PKGS; do
        pkg_is_installed "$pkg" || continue
        if [ "$CUR_CONF_SIG" != "$LAST_CONF_SIG" ]; then
            am set-standby-bucket "$pkg" restricted >/dev/null 2>&1
            cmd appops set "$pkg" WAKE_LOCK ignore >/dev/null 2>&1
        fi
        for pid in $(get_pids "$pkg"); do
            [ -n "$pid" ] && renice -n 19 -p "$pid" >/dev/null 2>&1
        done
        log_info "已轻度压制: $pkg (待机桶: restricted, WAKE_LOCK: ignore, nice: 19)"
    done
}

# Android 17/18+ (API >= 37) 原生 Memory Limiter 协同：AOSP ignore 为单槽状态，Ballast 接管软笼时使用 ignore all 防止双端竞争覆写 pid_*/memory.high (卸载时 ignore none 还原)
sync_android_memory_limiter_ignore() {
    local _sdk_ver _ml_st _wc_uid
    _sdk_ver=$(getprop ro.build.version.sdk 2>/dev/null)
    [ "${_sdk_ver:-0}" -ge 37 ] 2>/dev/null || return 0
    command -v am >/dev/null 2>&1 || return 0
    _ml_st=$(am memory-limiter status 2>&1) || return 0
    case "$_ml_st" in
        ""|*[Dd]isabled*|*[Uu]nknown*|*[Ee]rror*|*[Ff]ail*|*[Uu]nsupported*|*[Ii]nvalid*) return 0 ;;
    esac
    if [ "${ENABLE_SYS_CAGE:-1}" = "1" ]; then
        if am memory-limiter ignore all >/dev/null 2>&1; then
            log_info "Android 17/18 原生 Memory Limiter 协同: 已执行 ignore all，由 Ballast Per-PID 软笼 + PSI 硬件熔断统一接管"
        fi
    elif [ -r /data/system/packages.list ]; then
        _wc_uid=$(awk '$1=="com.tencent.mm" && ($2 + 0 >= 10000) {print $2; exit}' /data/system/packages.list 2>/dev/null)
        if [ -n "$_wc_uid" ] && am memory-limiter ignore "$_wc_uid" >/dev/null 2>&1; then
            log_info "Android 17/18 原生 Memory Limiter 协同: 软笼未启用，仅豁免微信 UID=$_wc_uid"
        fi
    fi
}

apply_sys_mem_cages() {
    # [OneTomb v2.7] 禁用静态软笼，避免压垮后台/相机/游戏中心进程
    return 0
}

reclaim_cold_pages() {
    # v7.2.36: 移除根 cgroup 全局 force_swapout=75 (避免误将 SystemUI/Launcher/SurfaceFlinger/输入法强行轰入 ZRAM)
    sh "$MODDIR/ram_compact.sh" compact 2 >/dev/null 2>&1
    [ -w /sys/block/zram0/compact ] && echo 1 > /sys/block/zram0/compact 2>/dev/null
    local _bdev_now=""
    [ -r /sys/block/zram0/backing_dev ] && _bdev_now=$(cat /sys/block/zram0/backing_dev 2>/dev/null | tr -d " \r\n")
    if [ -n "$_bdev_now" ] && [ "$_bdev_now" != "none" ] && [ -w /sys/block/zram0/idle ]; then
        echo all > /sys/block/zram0/idle 2>/dev/null
    fi
    sync
    [ -w /proc/sys/vm/drop_caches ] && echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
    log_info "v7.2.36-Tier3Push-SweetSpot 温和冷页整理 + ZRAM 紧缩已完成 (保护核心 UI 进程免被强行换出)"
    return 0
}

# v7.2.29: 识别软重启 / 临时 Root 晚启动场景 (内核未重启 uptime >= 180s 或 ZRAM 已有 >512MB 活跃换出)
_UPTIME_SEC=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
_SWAP_USED_KB=$(awk '/SwapTotal/ {t=$2} /SwapFree/ {f=$2} END {print (t>f)?(t-f):0}' /proc/meminfo 2>/dev/null)
_IS_SOFT_REBOOT=0
if [ "${_UPTIME_SEC:-0}" -ge 180 ] 2>/dev/null || [ "${_SWAP_USED_KB:-0}" -gt 524288 ] 2>/dev/null; then
    _IS_SOFT_REBOOT=1
    log_info "检测到软重启/运行态激活 (uptime=${_UPTIME_SEC:-0}s, SwapUsed=${_SWAP_USED_KB:-0}KB)，自动跳过高危 swapoff/reset 与 lmkd --reinit"
fi

if [ "$ENABLE_ZRAM" = "1" ] && [ "$_IS_SOFT_REBOOT" = "0" ]; then
    setup_zram
    # v7.2.29: 将 20s ZRAM 容量防覆写复查异步化，不阻塞 Pure-C 守护与软笼提前 20 秒上线
    (
        sleep 20
        # v7.2.29 ColorOS 16 (PHB110) MGLRU 防开机后期回落复核: 若被系统重置为 0x0000 则恢复 7 + min_ttl_ms=1000
        if [ -w /sys/kernel/mm/lru_gen/enabled ]; then
            _mglru_now=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)
            _mglru_ttl=$(cat /sys/kernel/mm/lru_gen/min_ttl_ms 2>/dev/null)
            case "$_mglru_now" in 7|0x7|0x0007) ;; *) write_val "/sys/kernel/mm/lru_gen/enabled" "7"; log_info "ColorOS 15/16 MGLRU 防回落自愈: ${_mglru_now:-0} -> 7" ;; esac
            [ "${_mglru_ttl:-0}" = "0" ] && write_val "/sys/kernel/mm/lru_gen/min_ttl_ms" "1000"
        fi
        _mt_recheck=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null)
        if [ "$RAM_TIER" = "8g" ] && [ "$ZRAM_PERCENT" -ge 100 ]; then
            want=8589934592
        elif [ "$RAM_TIER" = "12g" ] && [ "$ZRAM_PERCENT" -eq 85 ]; then
            want=10737418240
        else
            want=$(awk -v m="${_mt_recheck:-0}" -v p="$ZRAM_PERCENT" 'BEGIN { printf "%.0f", int((m * p) / 100) * 1024 }')
        fi
        got=$(cat /sys/block/zram0/disksize 2>/dev/null)
        _zdiff=$(awk -v g="${got:-0}" -v w="${want:-0}" 'BEGIN { d = (g > w) ? (g - w) : (w - g); print (w > 0 && d > (w / 100)) ? 1 : 0 }')
        if [ "$_zdiff" = "1" ]; then
            log_warn "异步复查发现 zram 容量被改动 ($got != $want)，重试一次"
            setup_zram
        fi
    ) </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
else
    log_info "ZRAM 调优已禁用或软重启自动跳过"
fi

if [ "$ENABLE_VM" = "1" ]; then setup_vm; else log_info "VM 调优已禁用"; fi
if [ "${ENABLE_LMKD_PSI:-1}" = "1" ] && [ "$_IS_SOFT_REBOOT" = "0" ]; then lmkd --reinit >/dev/null 2>&1 || setprop lmkd.reinit 1 2>/dev/null; fi
# [OneTomb] 不执行任何 pm enable/disable，保持用户原有应用启用状态
refresh_pkg_cache
if [ "${ENABLE_STOP_LOG_DAEMONS:-1}" = "1" ]; then stop_unnecessary_daemons; else log_info "已按配置保留系统原生日志/遥测守护进程"; fi
deny_background
disable_apps
restrict_apps
printf "%s\n" "$CUR_CONF_SIG" > "$APPLIED_HASH_FILE" 2>/dev/null
cat /proc/sys/kernel/random/boot_id > /data/adb/ksu_mem_opt.perm_boot_id 2>/dev/null
sync_android_memory_limiter_ignore
apply_sys_mem_cages
reclaim_cold_pages

# v6.7.6: 双系统后台(最近任务)可用内存显示自动开启 (真机实测精准键值，零 LSPosed 依赖)
_put_setting() {
    settings put "$1" "$2" "$3" >/dev/null 2>&1 || su 2000 -c "settings put $1 $2 $3" >/dev/null 2>&1
}
apply_recents_mem_info() {
    command -v settings >/dev/null 2>&1 || return 0
    _miui_ver="$(getprop ro.miui.ui.version.name 2>/dev/null)$(getprop ro.mi.os.version.name 2>/dev/null)"
    _oplus_ver="$(getprop ro.build.version.oplusrom 2>/dev/null)"
    case "$ROM_TYPE" in
        hyperos|HyperOS)
            _put_setting system miui_recents_show_mem_info 1
            log_info "最近任务内存显示: HyperOS/MIUI 已开启 (system/miui_recents_show_mem_info=1)"
            ;;
        coloros|ColorOS)
            _put_setting secure allow_memory_info_display 1
            _put_setting secure display_memory_information_recent_task 1
            log_info "最近任务内存显示: ColorOS 已开启 (secure/allow_memory_info_display=1, display_memory_information_recent_task=1)"
            ;;
        *)
            if [ -n "$_miui_ver" ]; then
                _put_setting system miui_recents_show_mem_info 1
                log_info "最近任务内存显示: HyperOS/MIUI 已开启 (system/miui_recents_show_mem_info=1)"
            elif [ -n "$_oplus_ver" ]; then
                _put_setting secure allow_memory_info_display 1
                _put_setting secure display_memory_information_recent_task 1
                log_info "最近任务内存显示: ColorOS 已开启 (secure/allow_memory_info_display=1, display_memory_information_recent_task=1)"
            fi
            ;;
    esac
}
apply_recents_mem_info

# 启动 Pure-C 主动极速墓碑与深度换出守护服务 (自动兼容原生二进制与 Shell 回退，优雅停止旧进程防残留冻结)
pkill -f "ballast_daemon" >/dev/null 2>&1
pkill -f "tombstone_daemon.sh" >/dev/null 2>&1
sleep 1
pkill -9 -f "ballast_daemon" >/dev/null 2>&1
pkill -9 -f "tombstone_daemon.sh" >/dev/null 2>&1
chmod 0755 "$MODDIR/bin/ballast_daemon" 2>/dev/null
if [ -x "$MODDIR/bin/ballast_daemon" ] && "$MODDIR/bin/ballast_daemon" --selftest >/dev/null 2>&1; then
    nohup "$MODDIR/bin/ballast_daemon" daemon --temp-root </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
    log_info "已启动 OneTomb 内存引擎 (ballast_daemon daemon --temp-root · 无冻结功能)"
fi

# v6.7.6: 启动下拉通知栏实时可用内存条守护 (默认开启，可通过 ram_notify off 随时关闭)
pkill -f "ram_notify_daemon.sh daemon" >/dev/null 2>&1
chmod 0755 "$MODDIR/ram_notify_daemon.sh" 2>/dev/null
if [ "${ENABLE_RAM_NOTIFY:-1}" = "1" ] && [ -f "$MODDIR/ram_notify_daemon.sh" ]; then
    nohup sh "$MODDIR/ram_notify_daemon.sh" daemon </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
    log_info "已启动下拉通知栏实时内存条 (ram_notify_daemon.sh)"
fi

sleep 1
for _dp in $(pgrep -f "ballast_daemon daemon" 2>/dev/null); do
    [ -w "/proc/$_dp/oom_score_adj" ] && echo -1000 > "/proc/$_dp/oom_score_adj" 2>/dev/null
done
for _np in $(pgrep -f "ram_notify_daemon.sh daemon" 2>/dev/null); do
    [ -w "/proc/$_np/oom_score_adj" ] && echo -900 > "/proc/$_np/oom_score_adj" 2>/dev/null
done

chmod 0755 "$MODDIR/ram_compact.sh" 2>/dev/null
_BIN_DIRS="/data/adb/ksu/bin"
[ -d /data/adb/ap ] && _BIN_DIRS="$_BIN_DIRS /data/adb/ap/bin"
for _bd in $_BIN_DIRS; do
    mkdir -p "$_bd" 2>/dev/null
    ln -sf "$MODDIR/action.sh" "$_bd/compress_ram" 2>/dev/null
    ln -sf "$MODDIR/bin/ballast_daemon" "$_bd/ballast_daemon" 2>/dev/null
    printf '#!/system/bin/sh\nexec sh "%s/ram_compact.sh" clear "$@"\n' "$MODDIR" > "$_bd/ram_clear" 2>/dev/null
    printf '#!/system/bin/sh\nexec sh "%s/ram_compact.sh" compact "$@"\n' "$MODDIR" > "$_bd/ram_compact" 2>/dev/null
    printf '#!/system/bin/sh\nexec sh "%s/ram_notify_daemon.sh" "$@"\n' "$MODDIR" > "$_bd/ram_notify" 2>/dev/null
    printf '#!/system/bin/sh\nexec sh "%s/ballast_probe.sh" "$@"\n' "$MODDIR" > "$_bd/ballast_probe" 2>/dev/null
    printf '#!/system/bin/sh\nexec "%s/bin/ballast_daemon" status "$@"\n' "$MODDIR" > "$_bd/ballast_status" 2>/dev/null
    chmod 0755 "$_bd/ram_clear" "$_bd/ram_compact" "$_bd/ram_notify" "$_bd/ballast_probe" "$_bd/ballast_status" 2>/dev/null
done

log_info "=== 调优执行完毕 ==="

sleep 3
STATUS_FILE="/data/adb/ksu_mem_opt.status"
sh "$MODDIR/check.sh" > "$STATUS_FILE" 2>&1
summary=$(tail -n 1 "$STATUS_FILE" | tr -d '-' | sed 's/^ *//')
if grep -q '^\[FAIL\]' "$STATUS_FILE"; then
    prefix="[⚠ ${ROM_TYPE} 部分未生效 $summary]"
else
    prefix="[✔ ${ROM_TYPE} 运行正常 $summary]"
fi
# [OneTomb] 不修改主模块描述，仅记录自检摘要
log_info "自检摘要: $prefix"
log_info "自检完成 ($ROM_TYPE): $summary"
exit 0
