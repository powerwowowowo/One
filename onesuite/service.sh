#!/system/bin/sh
# OneSuite service: start all sub-systems detached
ROOT=${0%/*}
[ "$ROOT" = "$0" ] && ROOT=/data/adb/modules/onesuite
[ -f "$ROOT/onehide/service.sh" ] && ( setsid /system/bin/sh "$ROOT/onehide/service.sh" >/dev/null 2>&1 </dev/null & )
[ -f "$ROOT/onetomb/service.sh" ] && ( setsid /system/bin/sh "$ROOT/onetomb/service.sh" >/dev/null 2>&1 </dev/null & )
[ -f "$ROOT/netmod/service.sh" ] && ( setsid /system/bin/sh "$ROOT/netmod/service.sh" >/dev/null 2>&1 </dev/null & )
[ -f "$ROOT/swipe/swipe_clean.sh" ] && ( setsid /system/bin/sh "$ROOT/swipe/swipe_clean.sh" >/dev/null 2>&1 </dev/null & )
[ -f "$ROOT/clean/service.sh" ] && ( setsid /system/bin/sh "$ROOT/clean/service.sh" >/dev/null 2>&1 </dev/null & )
exit 0
