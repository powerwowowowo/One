#!/system/bin/sh
# OneTomb v2.5 冻结快照：熄屏会话内取并集（单次采样遇到临时解冻也不会把上次结果改小）
# 映射缓存缺失的 uid（新启用/新安装应用）会自动重建一次 tp_map 再映射
MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/onesuite/onetomb
SNAP=/data/adb/onetomb_frozen_snap
SESS=/data/adb/onetomb_frozen_session
MAP=/data/adb/onetomb_tp_map

build_map() {
    /system/bin/pm list packages -3 -U 2>/dev/null | awk '{p=$1; sub(/^package:/,"",p); u=""; for(i=2;i<=NF;i++) if ($i ~ /^uid:/) {sub(/^uid:/,"",$i); u=$i}; if (u==""||p=="") next; if (index(p,"com.oplus.")==1||index(p,"com.coloros.")==1||index(p,"com.heytap.")==1||index(p,"com.oppo.")==1||index(p,"com.oneplus.")==1||index(p,"com.nearme.")==1||index(p,"com.android.")==1||index(p,"com.finshell.")==1||index(p,"com.redteamobile.")==1||index(p,"com.qualcomm.")==1||index(p,"com.qti.")==1||index(p,"com.microsoft.")==1||index(p,"com.mobiletools.")==1||index(p,"andes.oplus.")==1||index(p,"com.unionpay.")==1||index(p,"com.google.android.")==1||index(p,"vendor.")==1||index(p,"android.")==1) next; printf "%s %s\n", u, p}' > "$MAP.tmp" 2>/dev/null && mv "$MAP.tmp" "$MAP"
}

collect_list() {
    _list=""; _cnt=0; _miss=0
    for u in $_uids; do
        p=$(awk -v u="$u" '$1==u {print $2; exit}' "$MAP" 2>/dev/null)
        if [ -z "$p" ]; then _miss=$((_miss + 1)); continue; fi
        case "/$_list/" in *"/$p:V2/"*) continue ;; esac
        _list="${_list:+$_list/}$p:V2"
        _cnt=$((_cnt + 1))
    done
}

# 1) 亮屏：清掉本次熄屏会话并退出（读背光节点，零 dumpsys 开销）
_on=0
for f in /sys/class/backlight/*/brightness /sys/devices/virtual/backlight/*/brightness; do
    [ -r "$f" ] || continue
    read -r v < "$f" 2>/dev/null
    case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -gt 0 ] && _on=1 ;; esac
    break
done
if [ "$_on" = "1" ]; then
    rm -f "$SESS" 2>/dev/null
    exit 0
fi

# 2) 三方应用 uid->pkg 映射（缓存 12 小时；剔除 ColorOS/OPPO 预装）
_now=$(date +%s 2>/dev/null || echo 0)
_ref=0
[ -f "$MAP" ] && _ref=$(stat -c %Y "$MAP" 2>/dev/null || echo 0)
case "$_ref" in ''|*[!0-9]*) _ref=0 ;; esac
if [ ! -s "$MAP" ] || [ $((_now - _ref)) -gt 43200 ] 2>/dev/null; then
    build_map
fi
[ -s "$MAP" ] || exit 0

# 3) 收集当前冻结 uid（pid 级 cgroup.freeze==1）
_uids=$(awk '{
    n = split(FILENAME, a, "/");
    u = ""; lvl = 0;
    for (i = n - 1; i > 0; i--) if (a[i] ~ /^uid_/) { u = a[i]; lvl = (i == n - 1) ? 1 : 2; break }
    if (u == "" || lvl != 2) next;
    sub(/^uid_/, "", u);
    if (u + 0 < 10000 || u + 0 > 19999) next;
    if ($1 + 0 == 1) print u;
}' /sys/fs/cgroup/*/uid_*/pid_*/cgroup.freeze 2>/dev/null | sort -u)

# 4) 当前 uid -> pkg（有映射缺失时重建缓存重试一次）
collect_list
if [ "$_miss" -gt 0 ]; then
    build_map
    collect_list
fi

# 5) 并入本次熄屏会话之前采到的结果（并集），避免单次采样偏小
if [ -s "$SESS" ]; then
    _sess=$(sed -n 's/.*list=//p' "$SESS" 2>/dev/null | head -n 1)
    if [ -n "$_sess" ]; then
        _oldifs=$IFS; IFS='/'
        for item in $_sess; do
            [ -n "$item" ] || continue
            case "/$_list/" in
                *"/$item/"*) ;;
                *) _list="${_list:+$_list/}$item"; _cnt=$((_cnt + 1)) ;;
            esac
        done
        IFS=$_oldifs
    fi
fi
[ "$_cnt" -gt 0 ] || exit 0
printf 'ts=%s;list=%s\n' "$_now" "$_list" > "$SESS.tmp" 2>/dev/null && mv "$SESS.tmp" "$SESS"
printf 'ts=%s;count=%s;list=%s\n' "$_now" "$_cnt" "$_list" > "$SNAP.tmp" 2>/dev/null && mv "$SNAP.tmp" "$SNAP"
