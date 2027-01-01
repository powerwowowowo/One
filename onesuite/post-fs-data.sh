#!/system/bin/sh
# OneSuite post-fs-data: run sub-systems in order
ROOT=${0%/*}
[ "$ROOT" = "$0" ] && ROOT=/data/adb/modules/onesuite
[ -f "$ROOT/onehide/post-fs-data.sh" ] && /system/bin/sh "$ROOT/onehide/post-fs-data.sh"
[ -f "$ROOT/onetomb/post-fs-data.sh" ] && /system/bin/sh "$ROOT/onetomb/post-fs-data.sh"
[ -f "$ROOT/netmod/post-fs-data.sh" ] && /system/bin/sh "$ROOT/netmod/post-fs-data.sh"
exit 0
