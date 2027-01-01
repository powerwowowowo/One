#!/system/bin/sh
# Ballast v6.0 Apex - Early Boot LMKD PSI & ART dex2oat Space-Balanced Tuning
MODDIR=${0%/*}
CONF="/data/adb/ksu_mem_opt.conf"
ENABLE_LMKD_PSI=1
ENABLE_ART_OPT=1
[ -f "$CONF" ] && . "$CONF"

RESETPROP=""
if command -v resetprop >/dev/null 2>&1; then
    RESETPROP="resetprop"
elif [ -x /data/adb/ksu/bin/resetprop ]; then
    RESETPROP="/data/adb/ksu/bin/resetprop"
elif [ -x /data/adb/ap/bin/resetprop ]; then
    RESETPROP="/data/adb/ap/bin/resetprop"
fi

case "${RAM_TIER:-}" in
    8g|8G|12g|12G|16g|16G) _PFD_TIER="$RAM_TIER" ;;
    *)
        _pfd_kb=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null)
        _pfd_gb=$(( (${_pfd_kb:-16777216} + 524288) / 1048576 ))
        if [ "$_pfd_gb" -le 9 ]; then _PFD_TIER="8g"; elif [ "$_pfd_gb" -le 13 ]; then _PFD_TIER="12g"; else _PFD_TIER="16g"; fi
        ;;
esac
_PFD_LMK_LOW=10; _PFD_HEAP_MAX="8m"
case "$_PFD_TIER" in 8g|8G) _PFD_LMK_LOW=15; _PFD_HEAP_MAX="6m" ;; esac
if [ -n "$RESETPROP" ]; then
    if [ "$ENABLE_LMKD_PSI" = "1" ]; then
        "$RESETPROP" -n ro.lmk.use_psi true
        "$RESETPROP" -n ro.lmk.use_minfree_levels false
        "$RESETPROP" -n ro.lmk.psi_partial_stall_ms 150
        "$RESETPROP" -n ro.lmk.psi_complete_stall_ms 700
        "$RESETPROP" -n ro.lmk.thrashing_limit 120
        "$RESETPROP" -n ro.lmk.thrashing_limit_decay 10
        "$RESETPROP" -n ro.lmk.swap_free_low_percentage "$_PFD_LMK_LOW"
        "$RESETPROP" -n ro.lmk.swap_compression_ratio 2
        "$RESETPROP" -n ro.lmk.kill_heaviest_task true
        setprop lmkd.reinit 1 2>/dev/null
    fi
    if [ "$ENABLE_ART_OPT" = "1" ]; then
        # Keep hot paths fast with speed-profile while avoiding bloated 'everything' .odex file-page mappings
        "$RESETPROP" -n pm.dexopt.bg-dexopt speed-profile
        "$RESETPROP" -n pm.dexopt.install speed-profile
        "$RESETPROP" -n pm.dexopt.first-boot verify
        "$RESETPROP" -n pm.dexopt.boot-after-ota verify
        # v6.5.4: 借用紧凑堆回收策略，逼迫 system_server/systemui 与所有 Java 进程及时归还闲置堆内存给内核（不降低 heapsize 上限，零 OOM 风险）
        "$RESETPROP" -n dalvik.vm.heapminfree 2m
        "$RESETPROP" -n dalvik.vm.heapmaxfree "$_PFD_HEAP_MAX"
        "$RESETPROP" -n dalvik.vm.heaptargetutilization 0.75
    fi
fi
exit 0
