#!/system/bin/sh
# OneTomb 融合版 - 通知栏内存条（自研低功耗版）
# 标题: OneTomb · 可用 X.XX GB | 正文: 物理占用 XX% · ZRAM XX%（已用/总量）· 划掉=一键清理
export PATH="/data/adb/ap/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"
MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR="/data/adb/modules/onesuite/onetomb/ballast"
CONF="/data/adb/ksu_mem_opt.conf"
STATE_FILE="/data/adb/ballast_state"
PID_FILE="/data/adb/onetomb_ram.pid"
TAG="onetomb_ram"
POST_MODE=""
BL_NODE=""

read_mem() {
    MEM_TOTAL_KB=0; MEM_AVAIL_KB=0; SWAP_TOTAL_KB=0; SWAP_FREE_KB=0
    while read -r _k _v _; do
        case "$_k" in
            MemTotal:) MEM_TOTAL_KB="$_v" ;;
            MemAvailable:) MEM_AVAIL_KB="$_v" ;;
            SwapTotal:) SWAP_TOTAL_KB="$_v" ;;
            SwapFree:) SWAP_FREE_KB="$_v"; break ;;
        esac
    done < /proc/meminfo 2>/dev/null
    [ "${MEM_TOTAL_KB:-0}" -le 0 ] 2>/dev/null && return 1
    AVAIL_MB=$((MEM_AVAIL_KB / 1024))
    TOTAL_MB=$((MEM_TOTAL_KB / 1024))
    SWAP_MB=$(( (SWAP_TOTAL_KB - SWAP_FREE_KB) / 1024 ))
    SWAP_TOT_MB=$((SWAP_TOTAL_KB / 1024))
    [ "$AVAIL_MB" -lt 0 ] && AVAIL_MB=0
    [ "$SWAP_MB" -lt 0 ] && SWAP_MB=0
    USED_PCT=$(( ((TOTAL_MB - AVAIL_MB) * 100) / TOTAL_MB ))
    [ "$USED_PCT" -lt 0 ] && USED_PCT=0
    [ "$USED_PCT" -gt 100 ] && USED_PCT=100
    if [ "$SWAP_TOT_MB" -gt 0 ]; then SWAP_PCT=$(( (SWAP_MB * 100) / SWAP_TOT_MB )); else SWAP_PCT=0; fi
    _a=$(( (AVAIL_MB * 100) / 1024 )); _af=$((_a % 100)); [ "$_af" -lt 10 ] && _af="0$_af"
    AVAIL_GB="$((_a / 100)).${_af}"
    _s=$(( (SWAP_MB * 100) / 1024 )); _sf=$((_s % 100)); [ "$_sf" -lt 10 ] && _sf="0$_sf"
    SWAP_GB="$((_s / 100)).${_sf}"
    _st=$(( (SWAP_TOT_MB * 100) / 1024 )); _stf=$((_st % 100)); [ "$_stf" -lt 10 ] && _stf="0$_stf"
    SWAP_TOT_GB="$((_st / 100)).${_stf}"
    return 0
}

now_sec() {
    read -r _up _ < /proc/uptime 2>/dev/null
    NOW_SEC="${_up%%.*}"
    [ -n "$NOW_SEC" ] || NOW_SEC=0
}

is_screen_on() {
    if [ -n "$BL_NODE" ] && [ -r "$BL_NODE" ]; then
        read -r _bv < "$BL_NODE" 2>/dev/null
        case "$_bv" in
            *[!0-9]*|"") BL_NODE="" ;;
            *) [ "$_bv" -gt 0 ] && return 0 ;;
        esac
    fi
    _found=0
    for _bl in /sys/class/backlight/*/brightness /sys/devices/virtual/backlight/*/brightness /sys/class/leds/lcd-backlight/brightness; do
        [ -r "$_bl" ] || continue
        read -r _bv < "$_bl" 2>/dev/null
        case "$_bv" in
            *[!0-9]*|"") ;;
            *) _found=1; if [ "$_bv" -gt 0 ]; then BL_NODE="$_bl"; return 0; fi ;;
        esac
    done
    [ "$_found" -eq 1 ] && return 1
    dumpsys power 2>/dev/null | grep -q 'mWakefulness=Awake'
}

is_guard() {
    _g=0
    if [ -r "$STATE_FILE" ]; then
        while IFS='=' read -r _k _v; do
            [ "$_k" = "FG_GUARD" ] && _g="${_v:-0}"
        done < "$STATE_FILE" 2>/dev/null
    fi
    [ "$_g" = "1" ]
}

post_notify() {
    _title="$1"; _body="$2"
    case "$POST_MODE" in
        su2000) su 2000 -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1 && return 0 ;;
        suu2000) su -u 2000 -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1 && return 0 ;;
        sushell) su shell -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1 && return 0 ;;
        sulp) su -lp 2000 -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1 && return 0 ;;
        direct) cmd notification post -t "$_title" "$TAG" "$_body" >/dev/null 2>&1 && return 0 ;;
    esac
    if su 2000 -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1; then POST_MODE="su2000"; return 0; fi
    if su -u 2000 -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1; then POST_MODE="suu2000"; return 0; fi
    if su shell -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1; then POST_MODE="sushell"; return 0; fi
    if su -lp 2000 -c "cmd notification post -t '$_title' '$TAG' '$_body'" >/dev/null 2>&1; then POST_MODE="sulp"; return 0; fi
    POST_MODE="direct"
    cmd notification post -t "$_title" "$TAG" "$_body" >/dev/null 2>&1
}

post_state() {
    _extra="$1"
    read_mem || return 1
    _title="OneTomb · 可用 ${AVAIL_GB} GB"
    if [ -n "$_extra" ]; then
        _body="${_extra} · 物理 ${USED_PCT}% · ZRAM ${SWAP_PCT}%"
    elif [ "${ENABLE_RAM_NOTIFY_ACTION:-1}" = "1" ]; then
        _rt=0
        [ -r "$STATE_FILE" ] && _rt=$(sed -n 's/^UID_RECLAIM_TODAY_MB=//p' "$STATE_FILE" 2>/dev/null | head -n 1)
        case "$_rt" in ''|*[!0-9]*) _rt=0 ;; esac
        _body="物理 ${USED_PCT}% · ZRAM ${SWAP_PCT}% · 今日已压实 ${_rt}MB · 划掉=清理"
    else
        _body="物理占用 ${USED_PCT}% · ZRAM ${SWAP_PCT}%（${SWAP_GB}/${SWAP_TOT_GB} GB）"
    fi
    post_notify "$_title" "$_body"
    LAST_AVAIL_MB="$AVAIL_MB"
    LAST_SWAP_MB="$SWAP_MB"
    now_sec
    LAST_POST_TS="$NOW_SEC"
}

do_swipe_clean() {
    post_notify "OneTomb · 正在无损压实冷内存..." "只压缩后台冷页入 ZRAM · 不杀任何后台进程"
    _out=""
    if [ -x "$MODDIR/bin/ballast_daemon" ]; then
        _out=$("$MODDIR/bin/ballast_daemon" both 2 2>/dev/null)
    elif [ -f "$MODDIR/ram_compact.sh" ]; then
        _out=$(sh "$MODDIR/ram_compact.sh" both 2 2>/dev/null)
    fi
    _z=$(printf '%s
' "$_out" | sed -n 's/^LOSSLESS_MB=//p' | tail -n 1)
    _d=$(printf '%s
' "$_out" | sed -n 's/^MEM_AVAIL_DELTA_MB=//p' | tail -n 1)
    case "$_z" in ''|*[!0-9]*) _z=0 ;; esac
    case "$_d" in ''|*[!0-9-]*) _d=0 ;; esac
    [ "$_z" -eq 0 ] && [ "${_z#-}" != "$_z" ] && _z=0
    case "$_z" in ''|*[!0-9]*) _z=0 ;; esac
    if [ "$_z" -gt 0 ]; then
        if [ "$_d" -gt 0 ]; then
            post_state "刚压实冷页 +${_z}MB · 可用 +${_d}MB"
        else
            post_state "刚压实冷页入ZRAM +${_z}MB"
        fi
    else
        post_state "后台已很干净 · 零进程被杀"
    fi
    now_sec
    LAST_ACTION_TS="$NOW_SEC"
}

set_conf_kv() {
    _ck="$1"; _cv="$2"
    mkdir -p /data/adb 2>/dev/null
    [ -f "$CONF" ] || touch "$CONF" 2>/dev/null
    [ -f "$CONF" ] || return 0
    if grep -q "^${_ck}=" "$CONF" 2>/dev/null; then
        sed -i "s/^${_ck}=.*/${_ck}=${_cv}/" "$CONF" 2>/dev/null
    else
        echo "${_ck}=${_cv}" >> "$CONF" 2>/dev/null
    fi
}

case "$1" in
    once)
        post_state
        exit $?
        ;;
    action)
        if [ "$2" = "off" ]; then
            set_conf_kv "ENABLE_RAM_NOTIFY_ACTION" "0"
            echo "已关闭划掉=一键清理"
        else
            set_conf_kv "ENABLE_RAM_NOTIFY_ACTION" "1"
            echo "已开启划掉=一键清理"
        fi
        exit 0
        ;;
    off|stop)
        set_conf_kv "ENABLE_RAM_NOTIFY" "0"
        [ -f "$PID_FILE" ] && kill "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null
        rm -f "$PID_FILE" 2>/dev/null
        pkill -f "ram_notify_daemon.sh daemon" >/dev/null 2>&1
        echo "已关闭 OneTomb 通知栏内存条"
        exit 0
        ;;
    on|start)
        set_conf_kv "ENABLE_RAM_NOTIFY" "1"
        nohup sh "$0" daemon </dev/null >/dev/null 2>&1 &
        echo "已开启 OneTomb 通知栏内存条"
        exit 0
        ;;
    status)
        if pgrep -f "ram_notify_daemon.sh daemon" >/dev/null 2>&1; then
            echo "运行中"
        else
            echo "未运行"
        fi
        exit 0
        ;;
    daemon)
        ;;
    *)
        post_state
        exit $?
        ;;
esac

if [ -f "$PID_FILE" ]; then
    _old=$(cat "$PID_FILE" 2>/dev/null)
    [ -n "$_old" ] && [ "$_old" != "$$" ] && kill "$_old" 2>/dev/null
fi
echo "$$" > "$PID_FILE" 2>/dev/null

_w=0
while [ $_w -lt 20 ]; do
    [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && break
    sleep 2
    _w=$((_w + 1))
done

ENABLE_RAM_NOTIFY=1
ENABLE_RAM_NOTIFY_ACTION=1
[ -f "$CONF" ] && . "$CONF" 2>/dev/null
if [ "${ENABLE_RAM_NOTIFY:-1}" != "1" ]; then
    rm -f "$PID_FILE" 2>/dev/null
    exit 0
fi

LAST_AVAIL_MB=-9999
LAST_SWAP_MB=-9999
LAST_POST_TS=0
LAST_ACTION_TS=0
LAST_SWIPE_CHK_TS=0
PREV_SWIPE_EV=""
EVENTS_OK=0
if logcat -b events -d -s notification_canceled >/dev/null 2>&1; then
    EVENTS_OK=1
    PREV_SWIPE_EV=$(logcat -b events -d -s notification_canceled 2>/dev/null | grep "|${TAG}|" | tail -n 1)
fi
post_state

_TICK=0
while true; do
    _TICK=$((_TICK + 1))
    if [ $((_TICK % 4)) -eq 1 ]; then
        ENABLE_RAM_NOTIFY=1
        ENABLE_RAM_NOTIFY_ACTION=1
        [ -f "$CONF" ] && . "$CONF" 2>/dev/null
        if [ "${ENABLE_RAM_NOTIFY:-1}" != "1" ]; then
            rm -f "$PID_FILE" 2>/dev/null
            exit 0
        fi
    fi
    if ! is_screen_on; then
        sleep 300
        continue
    fi
    if is_guard; then
        sleep 45
        continue
    fi
    sleep 30
    now_sec
    _now="$NOW_SEC"
    if [ "$EVENTS_OK" = "1" ] && [ "${ENABLE_RAM_NOTIFY_ACTION:-1}" = "1" ] && [ $((_now - LAST_SWIPE_CHK_TS)) -ge 60 ]; then
        LAST_SWIPE_CHK_TS="$_now"
        _ev=$(logcat -b events -d -s notification_canceled 2>/dev/null | grep "|${TAG}|" | tail -n 1)
        if [ -n "$_ev" ] && [ "$_ev" != "$PREV_SWIPE_EV" ]; then
            PREV_SWIPE_EV="$_ev"
            case "$_ev" in
                *"|${TAG}|2000,2,"*|*"|${TAG}|0,2,"*)
                    if [ $((_now - LAST_ACTION_TS)) -ge 30 ]; then
                        do_swipe_clean
                        continue
                    fi
                    ;;
            esac
            post_state
            continue
        fi
    fi
    read_mem || continue
    _da=$((AVAIL_MB - LAST_AVAIL_MB))
    [ "$_da" -lt 0 ] && _da=$((-_da))
    _ds=$((SWAP_MB - LAST_SWAP_MB))
    [ "$_ds" -lt 0 ] && _ds=$((-_ds))
    _dt=$((_now - LAST_POST_TS))
    if [ "$_da" -ge 256 ] || [ "$_ds" -ge 256 ] || [ "$_dt" -ge 120 ]; then
        post_state
    fi
done
