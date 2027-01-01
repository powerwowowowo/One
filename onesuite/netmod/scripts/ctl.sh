#!/system/bin/sh
# NetMod control helper
MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/onesuite/netmod/scripts
MODDIR=${MODDIR%/*}
DATA=/data/adb/netmod
AGH="$MODDIR/bin/AdGuardHome"
NP="$MODDIR/bin/netprobe"
RELAY="$MODDIR/bin/ip6dns_relay"
SETGID="$MODDIR/bin/setgid_run"
AGH_GID=65000
QNUM=5353
LOG="$DATA/netmod.log"

log() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

proc_pid() {
    ps -A -o PID,NAME 2>/dev/null | awk -v n="$1" '$2==n {print $1; exit}'
}

agh_pid() { proc_pid AdGuardHome; }
relay_pid() { proc_pid ip6dns_relay; }

prep() {
    mkdir -p "$DATA/agh/userfilters" "$DATA/agh/data/filters" "$DATA/run"
    [ -s "$DATA/agh/AdGuardHome.yaml" ] || cp -f "$MODDIR/etc/AdGuardHome.yaml" "$DATA/agh/AdGuardHome.yaml"
    [ -s "$DATA/settings.conf" ] || cp -f "$MODDIR/etc/settings.conf" "$DATA/settings.conf" 2>/dev/null
    for f in hagezi_ultimate.txt antiad.txt hagezi_oppo.txt awavenue.txt; do
        [ -s "$DATA/agh/userfilters/$f" ] || cp -f "$MODDIR/lists/$f" "$DATA/agh/userfilters/$f" 2>/dev/null
    done
    sync_one() {
        id="$1"; src="$DATA/agh/userfilters/$2"; dst="$DATA/agh/data/filters/$id.txt"
        # 只在缓存不存在时预置离线兜底；运行时绝不覆盖在线更新后的缓存
        if [ ! -s "$dst" ]; then
            cp -f "$src" "$dst" 2>/dev/null && touch "$dst"
        fi
    }
    sync_one 101 hagezi_ultimate.txt
    sync_one 102 antiad.txt
    sync_one 103 hagezi_oppo.txt
    sync_one 104 awavenue.txt
    chmod 700 "$DATA/agh" "$DATA/agh/userfilters" "$DATA/agh/data" "$DATA/agh/data/filters" "$DATA/run" 2>/dev/null
    chmod 600 "$DATA/agh/AdGuardHome.yaml" 2>/dev/null
    chmod 644 "$DATA/agh/userfilters/"*.txt "$DATA/agh/data/filters/"*.txt 2>/dev/null
    # Go TLS trust store: Android keeps CA certs as individual files, Go wants one PEM bundle
    if [ ! -s "$DATA/cacert.pem" ]; then
        cat /system/etc/security/cacerts/* > "$DATA/cacert.pem" 2>/dev/null
        chmod 644 "$DATA/cacert.pem" 2>/dev/null
    fi
}

start_agh() {
    [ -n "$(agh_pid)" ] && return 0
    prep
    rm -f "$DATA/run/agh.pid"
    # AGH 以 root uid + 专用 gid 65000 运行：DNS 劫持规则按 gid 放行它自己的上游查询
    if [ -x "$SETGID" ]; then
        SSL_CERT_FILE="$DATA/cacert.pem" setsid "$SETGID" "$AGH_GID" "$AGH" -c "$DATA/agh/AdGuardHome.yaml" -w "$DATA/agh" \
            --no-check-update --no-permcheck --pidfile "$DATA/run/agh.pid" -l "$DATA/agh/agh.log" >/dev/null 2>&1 &
    else
        SSL_CERT_FILE="$DATA/cacert.pem" setsid "$AGH" -c "$DATA/agh/AdGuardHome.yaml" -w "$DATA/agh" \
            --no-check-update --no-permcheck --pidfile "$DATA/run/agh.pid" -l "$DATA/agh/agh.log" >/dev/null 2>&1 &
    fi
    i=0
    while [ "$i" -lt 40 ]; do
        [ -n "$(agh_pid)" ] && return 0
        sleep 0.5
        i=$((i + 1))
    done
    return 1
}

stop_agh() {
    p=$(agh_pid); [ -n "$p" ] && kill "$p" 2>/dev/null
    sleep 0.3
    p=$(agh_pid); [ -n "$p" ] && kill -9 "$p" 2>/dev/null
    rm -f "$DATA/run/agh.pid"
}

# healthy: AGH answers a blocked domain from filter cache as 0.0.0.0 (works without upstream network)
healthy() {
    [ -n "$(agh_pid)" ] || return 1
    local _try _out
    _try=1
    while [ "$_try" -le 2 ]; do
        _out=$("$NP" dns 127.0.0.1 "$QNUM" doubleclick.net 2>/dev/null)
        case "$_out" in
            *OK*ips=0.0.0.0*) return 0 ;;
        esac
        _try=$((_try + 1))
        [ "$_try" -le 2 ] && sleep 0.3
    done
    return 1
}

start_relay() {
    [ -n "$(relay_pid)" ] && return 0
    rm -f "$DATA/run/relay.log"
    setsid "$RELAY" "$QNUM" "$QNUM" 0 > "$DATA/run/relay.log" 2>&1 &
    sleep 0.3
    [ -n "$(relay_pid)" ]
}

stop_relay() {
    p=$(relay_pid); [ -n "$p" ] && kill "$p" 2>/dev/null
    sleep 0.2
    p=$(relay_pid); [ -n "$p" ] && kill -9 "$p" 2>/dev/null
}

case "$1" in
  prep) prep ;;
  agh-running) [ -n "$(agh_pid)" ] ;;
  relay-running) [ -n "$(relay_pid)" ] ;;
  healthy) healthy ;;
  start-agh) start_agh ;;
  stop-agh) stop_agh ;;
  start-relay) start_relay ;;
  stop-relay) stop_relay ;;
  start-all)
    sh "$MODDIR/scripts/sysctl.sh" apply
    prep
    start_agh
    i=0
    while [ "$i" -lt 60 ]; do
        healthy && break
        sleep 0.5
        i=$((i + 1))
    done
    start_relay
    if healthy; then
        sh "$MODDIR/scripts/dns_rules.sh" add
        log "start-all: AGH healthy, DNS rules applied, relay pid=$(relay_pid)"
    else
        log "start-all: AGH not healthy yet (watchdog will recover); DNS stays direct"
    fi
    ;;
  stop-all)
    sh "$MODDIR/scripts/dns_rules.sh" remove 2>/dev/null
    stop_relay
    stop_agh
    ;;
  update-lists)
    # 手动触发 AGH 在线更新过滤规则（失败时 AGH 自动沿用现有缓存，不影响联网）
    curl -sS -m 90 -u admin:OneTomb2026 -H "Content-Type: application/json" -X POST http://127.0.0.1:3000/control/filtering/refresh -d '{}' 2>/dev/null | head -c 400
    echo
    ;;
  status)
    echo "agh_pid=$(agh_pid)"
    echo "relay_pid=$(relay_pid)"
    if healthy; then echo "agh_health=1"; else echo "agh_health=0"; fi
    _ap=$(agh_pid); [ -n "$_ap" ] && echo "agh_gid=$(awk '/^Gid:/{print $2}' /proc/$_ap/status 2>/dev/null)"
    echo "game_accel=$(settings get global oplus.game.assistant.esports_network_enhancement_switch 2>/dev/null | tr -d '\r')"
    sh "$MODDIR/scripts/dns_rules.sh" status 2>/dev/null | tr '\n' ' '; echo
    ;;
  *) echo "usage: ctl.sh prep|start-all|stop-all|healthy|status|update-lists|start-agh|stop-agh|start-relay|stop-relay|agh-running|relay-running" ;;
esac
rc=$?
exit $rc
