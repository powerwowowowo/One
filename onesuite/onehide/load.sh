#!/system/bin/sh
# OneHide: 仅适配 OnePlus PMS110 / 6.12.69-android16 (PMS110_17.0.1.201)
MODDIR=${0%/*}
[ -d /sys/module/susfs_guard_lkm ] && exit 0
exec >"$MODDIR/load.log" 2>&1
echo "load start: $(date)"
REL=$(cat /proc/sys/kernel/osrelease 2>/dev/null)
echo "kernel: $REL"
KO="$MODDIR/lib/susfs_guard_lkm-android16-6.12.ko"
[ -s "$KO" ] || { echo "missing $KO"; exit 1; }
timeout 60 "$MODDIR/bin/susfs_insmod" -p "$KO" expose_proc=1
rc=$?
if [ "$rc" = 0 ]; then
  sed -i "s#^description=.*#description=✅ loaded | kernel $REL#" "$MODDIR/module.prop" 2>/dev/null
  echo "loaded"
else
  sed -i "s#^description=.*#description=❌ load failed rc=$rc | kernel $REL#" "$MODDIR/module.prop" 2>/dev/null
  echo "load failed rc=$rc"
fi
exit "$rc"
