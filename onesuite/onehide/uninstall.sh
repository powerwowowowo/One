#!/system/bin/sh
pkill -f 'onehide/libs/arm64-v8a/inject' 2>/dev/null
pkill -f 'onehide/libs/arm64-v8a/keymint' 2>/dev/null
rm -f /data/adb/onehide_boot.log
rm -rf /data/adb/onehide
rm -rf /data/adb/omk
rm -rf /data/adb/omk_soter_auto
rm -rf /data/misc/keystore/omk
exit 0
