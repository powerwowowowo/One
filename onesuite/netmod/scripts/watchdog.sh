#!/system/bin/sh
# NetMod watchdog v1.6: keep AGH/relay alive and rules sticky.
# v1.6: restart AGH on health failure WITHOUT dropping DNS filtering first (fixes ad-leak windows);
#       only fall back to direct DNS if AGH still unhealthy after restart.
#       truncates agh.log > 8MB; warms common domains on network change.
MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/onesuite/netmod/scripts
MODDIR=${MODDIR%/*}
DATA=/data/adb/netmod
LOG="$DATA/netmod.log"
CTL="$MODDIR/scripts/ctl.sh"
RULES="$MODDIR/scripts/dns_rules.sh"
log() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

log "watchdog start pid=$$"
bad=0
netdev=""
tick=0
while :; do
    tick=$((tick + 1))

    if sh "$CTL" healthy; then
        if [ "$bad" -gt 0 ]; then
            log "AGH healthy again after $bad failed checks -> DNS blocking active"
        fi
        bad=0
        st=$(sh "$RULES" status 2>/dev/null | tr '\n' ' ')
        case "$st" in
            *v4=1*v6=1*) ;;
            *) sh "$RULES" add; log "DNS rules re-applied (was: $st)" ;;
        esac
    else
        bad=$((bad + 1))
        if sh "$CTL" agh-running; then
            log "AGH unresponsive (fail #$bad) -> restarting AGH (DNS redirect kept)"
            sh "$CTL" stop-agh
            sh "$CTL" start-agh
            sleep 0.5
            if sh "$CTL" healthy; then
                st=$(sh "$RULES" status 2>/dev/null | tr '\n' ' ')
                case "$st" in
                    *v4=1*v6=1*) ;;
                    *) sh "$RULES" add ;;
                esac
                log "AGH restarted and healthy -> DNS blocking kept active"
                bad=0
            elif [ "$bad" -eq 1 ]; then
                sh "$RULES" remove 2>/dev/null
                log "AGH still unhealthy after restart -> temporary direct DNS fallback"
            fi
        else
            log "AGH not running -> starting"
            sh "$CTL" start-agh
            sleep 0.5
            if sh "$CTL" healthy; then
                st=$(sh "$RULES" status 2>/dev/null | tr '\n' ' ')
                case "$st" in
                    *v4=1*v6=1*) ;;
                    *) sh "$RULES" add ;;
                esac
                log "AGH started and healthy -> DNS blocking active"
                bad=0
            elif [ "$bad" -eq 1 ]; then
                sh "$RULES" remove 2>/dev/null
                log "AGH not healthy after start -> temporary direct DNS fallback"
            fi
        fi
    fi

    # ---- IPv6 DNS relay ----
    if ! sh "$CTL" relay-running; then
        if sh "$CTL" start-relay; then
            log "ip6dns_relay restarted (v6 queue-bypass kept DNS alive)"
        fi
    fi

    # [v1.8] keep AGH upstream routed to physical WAN (bypass broken VPN tun0)
    sh "$RULES" fixup >/dev/null 2>&1

    # ---- sysctl + qdisc (periodic / on network change) ----
    dev=$(ip route get 223.5.5.5 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
    if [ "$tick" = "1" ] || [ $((tick % 15)) -eq 0 ] || { [ -n "$dev" ] && [ "$dev" != "$netdev" ]; }; then
        if [ -n "$dev" ] && [ "$dev" != "$netdev" ]; then
            if [ -n "$netdev" ]; then
                log "network change $netdev -> $dev: re-apply sysctl/qdisc/dns-rules"
            else
                log "network up ($dev): apply sysctl/qdisc/dns-rules"
            fi
            # ColorOS netd 在切换网络时会重整 mangle 表，IPv6 NFQUEUE 跳转会丢，这里立即补回
            sh "$RULES" add >/dev/null 2>&1
        fi
        sh "$MODDIR/scripts/sysctl.sh" apply
        if [ -n "$dev" ] && [ "$dev" != "$netdev" ]; then
            for _d in www.baidu.com www.qq.com www.weixin.qq.com www.taobao.com www.jd.com www.bilibili.com www.douyin.com gc-gamespace-cn.heytapmobi.com cloudconf-app-cn.heytapmobi.com; do
                "$MODDIR/bin/netprobe" dns 127.0.0.1 5353 "$_d" >/dev/null 2>&1
            done
        fi
        netdev="$dev"
    fi

    # ---- cap agh.log growth (keep last 1500 lines when over 8MB) ----
    sz=$(wc -c < "$DATA/agh/agh.log" 2>/dev/null | tr -d ' \r\n')
    case "$sz" in
        ''|*[!0-9]*) ;;
        *) if [ "$sz" -gt 8388608 ]; then
               tail -n 1500 "$DATA/agh/agh.log" > "$DATA/agh/agh.log.tmp" 2>/dev/null
               if [ -s "$DATA/agh/agh.log.tmp" ]; then
                   cat "$DATA/agh/agh.log.tmp" > "$DATA/agh/agh.log" 2>/dev/null
                   chmod 600 "$DATA/agh/agh.log" 2>/dev/null
                   log "agh.log truncated (was $sz bytes, kept last 1500 lines)"
               fi
               rm -f "$DATA/agh/agh.log.tmp"
           fi ;;
    esac

    if [ "$bad" -gt 0 ]; then sleep 5; else sleep 10; fi
done
