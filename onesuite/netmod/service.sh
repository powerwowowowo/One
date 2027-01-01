#!/system/bin/sh
# NetMod service: apply sysctl synchronously, then hand off to async boot script (non-blocking)
MODDIR=${0%/*}
DATA=/data/adb/netmod
mkdir -p "$DATA/run" "$DATA/agh" 2>/dev/null

/system/bin/sh "$MODDIR/scripts/sysctl.sh" apply
setsid /system/bin/sh "$MODDIR/scripts/boot_async.sh" >/dev/null 2>&1 &
exit 0
