#!/system/bin/sh
# NetMod: apply sysctl as early as possible (post-fs-data)
MODDIR=${0%/*}
/system/bin/sh "$MODDIR/scripts/sysctl.sh" apply
exit 0
