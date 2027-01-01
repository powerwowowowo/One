#!/system/bin/sh
# OneSuite SwipeClean v1.0
# 无 Xposed 复刻 SwipeKillLSP：监听系统 events 日志的 wm_task_removed 事件，
# 最近任务卡片被划掉/清除后，延迟 500ms 清理该应用的全部进程。
# 特性：应用级白名单 + 进程级白名单（pkg:proc），系统应用自动跳过，配置实时生效。
ROOT=${0%/*}
[ "$ROOT" = "$0" ] && ROOT=.
DATA=${ONESUITE_DATA:-/data/adb/onesuite}
LOG="$DATA/swipe.log"
CONF="$DATA/swipe.conf"
WL="$DATA/swipe_whitelist.conf"
SYSWL="$DATA/swipe_syspkgs.txt"
mkdir -p "$DATA" 2>/dev/null

log() {
  echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null
  # rotate at 128KB keep last 200 lines
  _sz=$(wc -c < "$LOG" 2>/dev/null || echo 0)
  if [ "${_sz:-0}" -gt 131072 ]; then
    tail -n 200 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG" 2>/dev/null
  fi
}

[ -f "$CONF" ] && . "$CONF" 2>/dev/null
[ "${SWIPE_ENABLE:-1}" = "1" ] || exit 0

# v5.3 单实例保护：同一脚本只允许一个守护（避免热更新/重复 service 拉起双开重复杀进程）
for _p in /proc/[0-9]*; do
  _pid=${_p#/proc/}
  [ "$_pid" = "$$" ] && continue
  [ -r "$_p/cmdline" ] || continue
  _cmd=$(tr '\000' ' ' < "$_p/cmdline" 2>/dev/null)
  case "$_cmd" in
    *swipe/swipe_clean.sh*) exit 0 ;;
  esac
done

# Wait for boot completed
_i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 120 ]; do
  sleep 2; _i=$((_i + 1))
done

refresh_syswl() {
  pm list packages -s 2>/dev/null | sed 's/^package://' > "$SYSWL.tmp" 2>/dev/null && mv -f "$SYSWL.tmp" "$SYSWL" 2>/dev/null
}
refresh_syswl

# Build whitelist snapshot (package-level lines "pkg" and process rules "pkg:proc")
build_wl() {
  WL_PKGS=""
  WL_PROCS=""
  [ -f "$WL" ] || return 0
  while IFS= read -r _l || [ -n "$_l" ]; do
    _l=${_l%%#*}
    _l=$(printf '%s' "$_l" | tr -d ' \t\r')
    [ -z "$_l" ] && continue
    case "$_l" in
      *:*)
        _wp=${_l%%:*}; _wpr=${_l#*:}
        WL_PROCS="$WL_PROCS $_wp=$_wpr"
        ;;
      *)
        WL_PKGS="$WL_PKGS $_l"
        ;;
    esac
  done < "$WL"
}
build_wl

is_wl_pkg() {
  _p="$1"
  case " $WL_PKGS " in *" $_p "*) return 0;; esac
  return 1
}
is_wl_proc() {
  _p="$1"; _n="$2"; _short="$3"
  for _e in $WL_PROCS; do
    _ep=${_e%%=*}; _er=${_e#*=}
    if [ "$_ep" = "$_p" ] && { [ "$_n" = "$_er" ] || [ "$_n" = "$_p:$_er" ] || [ "$_short" = "$_er" ]; }; then
      return 0
    fi
  done
  return 1
}
is_sys_pkg() {
  grep -qxF "$1" "$SYSWL" 2>/dev/null
}

handle_removed() {
  _line="$1"
  # Extract actual package from ActivityRecord first, then task affinity
  _pkg=$(printf '%s' "$_line" | sed -n 's/.*ActivityRecord{[^}]* u[0-9][0-9]* \([^ ]*\)\/.*/\1/p')
  [ -z "$_pkg" ] && _pkg=$(printf '%s' "$_line" | sed -n 's/.*A=[0-9]*:\([^ }]*\).*/\1/p')
  case "$_pkg" in
    *.*) ;;
    *) return 0 ;;
  esac
  # Skip OneSuite's own helper / system packages
  case "$_pkg" in
    android|com.android.systemui) return 0 ;;
  esac
  if is_sys_pkg "$_pkg"; then return 0; fi
  build_wl
  if is_wl_pkg "$_pkg"; then
    log "skip(wl) $_pkg"
    return 0
  fi
  # SwipeKillLSP behavior: wait 500ms for system to settle, then kill all procs of pkg
  sleep 0.5
  _res=$(ps -A -o PID,NAME 2>/dev/null | awk -v p="$_pkg" '
      index($2, p) == 1 && ($2 == p || substr($2, length(p) + 1, 1) == ":") { print $1, $2 }
  ' | while read -r _pid _name; do
    case "$_name" in
      "$_pkg") _short="" ;;
      *) _short=${_name#"$_pkg:"} ;;
    esac
    if is_wl_proc "$_pkg" "$_name" "$_short"; then
      echo "kept:$_pid(${_name#"$_pkg"})"
      continue
    fi
    if kill -9 "$_pid" 2>/dev/null; then
      echo "killed:$_pid"
    else
      echo "fail:$_pid"
    fi
  done)
  log "swipe $_pkg ${_res:-no-proc}"
}

# Stream events from now. -T with timestamp does not imply -d on Android logcat.
_nowts=$(date '+%m-%d %H:%M:%S.000')
log "daemon-start syswl=$(wc -l < "$SYSWL" 2>/dev/null || echo 0) wl='$WL_PKGS'"
# -T with timestamp form streams only events logged after now (verified on ColorOS 17 / Android 17).
# Outer loop: if logcat stream ever dies, refresh lists and reconnect instead of exiting.
while true; do
  refresh_syswl
  build_wl
  _nowts=$(date '+%m-%d %H:%M:%S.000')
  logcat -b events -v brief -T "$_nowts" -s wm_task_removed 2>/dev/null | while IFS= read -r _ln; do
    case "$_ln" in
      *wm_task_removed*) handle_removed "$_ln" ;;
    esac
  done
  log "logcat-stream-ended, restarting in 2s"
  sleep 2
done
