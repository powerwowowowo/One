#!/system/bin/sh
# NetMod async boot: start AGH + relay, wait until AGH answers from filter cache, apply rules, then watchdog
MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/onesuite/netmod/scripts
MODDIR=${MODDIR%/*}
DATA=/data/adb/netmod
LOG="$DATA/netmod.log"
log() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

CTL="$MODDIR/scripts/ctl.sh"
sh "$CTL" prep
sh "$CTL" start-agh
sh "$CTL" start-relay

i=0
while [ "$i" -lt 90 ]; do
    sh "$CTL" healthy && break
    sleep 1
    i=$((i + 1))
done

if sh "$CTL" healthy; then
    # warm up DoT/DoH upstream connections + seed cache so first user queries are fast
    for d in www.baidu.com www.qq.com www.weixin.qq.com www.taobao.com www.jd.com www.bilibili.com www.douyin.com www.163.com www.zhihu.com www.xiaohongshu.com gc-gamespace-cn.heytapmobi.com cloudconf-app-cn.heytapmobi.com; do
        "$MODDIR/bin/netprobe" dns 127.0.0.1 5353 "$d" >/dev/null 2>&1
    done
    sh "$MODDIR/scripts/dns_rules.sh" add
    log "boot: AGH healthy after ${i}s, warmup done, DNS blocking active (v4 redirect + v6 relay)"
else
    log "boot: AGH not healthy after ${i}s, DNS stays direct (watchdog will recover)"
fi

setsid /system/bin/sh "$MODDIR/scripts/watchdog.sh" >/dev/null 2>&1 &
exit 0
