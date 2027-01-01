#!/system/bin/sh
# OneSuite action button: consolidated status
ROOT=${0%/*}
[ "$ROOT" = "$0" ] && ROOT=/data/adb/modules/onesuite
echo "=== OneSuite v5.3.1 综合状态 ==="
echo "[OneTomb 3.1]"
sh "$ROOT/onetomb/ballast/check.sh" 2>/dev/null | tail -n 1
grep -E '^(TIER|CAGE_SLOTS|UID_RECLAIM_|GLOBAL_RESCUES|FROZEN_PKGS)' /data/adb/ballast_state 2>/dev/null
echo "[NetMod 1.8]"
/system/bin/sh "$ROOT/netmod/scripts/ctl.sh" status 2>/dev/null | head -n 8
echo "[OneHide 5.4]"
/system/bin/sh "$ROOT/onehide/core/keybox_updater.sh" status 2>/dev/null | head -n 5
echo "[SwipeClean 1.0]"
tail -n 5 /data/adb/onesuite/swipe.log 2>/dev/null
echo "[OneClean 5.3]"
grep -E '"(last_clean_time|last_run_files|last_run_freed_bytes|total_freed_bytes)"' /data/media/0/Android/OneClean/Stats.json 2>/dev/null
[ -f /data/adb/modules/onesuite/clean/auto_trigger.log ] && tail -n 1 /data/adb/modules/onesuite/clean/auto_trigger.log 2>/dev/null
exit 0
