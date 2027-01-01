#!/system/bin/sh
# NetMod uninstall: remove rules, stop daemons, restore sysctl
MODDIR=${0%/*}
pkill -f 'netmod/scripts/watchdog.sh' 2>/dev/null
if [ -f "$MODDIR/scripts/dns_rules.sh" ]; then
    /system/bin/sh "$MODDIR/scripts/dns_rules.sh" remove 2>/dev/null
fi
/system/bin/sh "$MODDIR/scripts/ctl.sh" stop-all 2>/dev/null
pkill -x AdGuardHome 2>/dev/null
pkill -x ip6dns_relay 2>/dev/null
if [ -f "$MODDIR/scripts/sysctl.sh" ]; then
    /system/bin/sh "$MODDIR/scripts/sysctl.sh" restore 2>/dev/null
fi
rm -rf /data/adb/netmod
exit 0
