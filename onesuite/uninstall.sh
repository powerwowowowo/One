#!/system/bin/sh
ROOT=${0%/*}
[ "$ROOT" = "$0" ] && ROOT=/data/adb/modules/onesuite
pkill -f 'swipe/swipe_clean.sh' 2>/dev/null
# v5.3: 先走 OneClean 自己的卸载脚本（停 Timing/interval/auto_trigger 并清锁），再兜底清 crond 与残留进程
[ -f "$ROOT/clean/uninstall.sh" ] && /system/bin/sh "$ROOT/clean/uninstall.sh" >/dev/null 2>&1
pkill -f 'onesuite/clean/bin/auto_trigger.sh' 2>/dev/null
pkill -f 'onesuite/clean/bin/Timing_Settings.sh' 2>/dev/null
pkill -f 'onesuite/clean/bin/interval_daemon.sh' 2>/dev/null
pkill -f 'crond -f -c /data/adb/modules/onesuite/clean/cron.d' 2>/dev/null
pkill -f 'onesuite/clean/bin/autopurge_ctl.sh' 2>/dev/null
[ -f "$ROOT/onehide/uninstall.sh" ] && /system/bin/sh "$ROOT/onehide/uninstall.sh" >/dev/null 2>&1
[ -f "$ROOT/onetomb/uninstall.sh" ] && /system/bin/sh "$ROOT/onetomb/uninstall.sh" >/dev/null 2>&1
[ -f "$ROOT/netmod/uninstall.sh" ] && /system/bin/sh "$ROOT/netmod/uninstall.sh" >/dev/null 2>&1
rm -rf /data/adb/onesuite 2>/dev/null
rm -rf /data/adb/autopurge /data/adb/onesuite_clean 2>/dev/null
exit 0
