#!/system/bin/sh
# service.sh - 开机后守护：确保 state 存在，每 600 秒校正一次生效状态
#
# 旧的检测方式 `mount | grep "$TARGET" | grep -o "$MODDIR/[^ ]*"` 是坏的：
# toybox 的 mount 对 bind mount 只输出底层块设备，不含模块路径，
# 于是 cur 恒为空、条件恒成立，每 600 秒无效重挂一次（实测日志 670 行全是 REMOUNT）。
# 现改用 lib.sh 的 current_source()：装了 NoMount 就问 nm 规则，否则读
# /proc/self/mountinfo 第 4 字段。两条路统一返回「当前真正生效的源」。
#
# 顺带一个副作用，是好事：NoMount 的 LKM 在开机早期可能比本脚本晚就绪，
# 那一轮走 bind；等 LKM 起来后的某一轮，apply.sh 会自己发现 nm 可用并接管，
# 同时卸掉 bind —— 不需要额外的迁移逻辑。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.       # $0 无路径分隔符时 ${0%/*} 会原样返回 $0
. "$_d/bin/lib.sh"                          # lib.sh 内部会确定 MODDIR（含兜底）

sleep 20

# 确保 state 存在（默认 enabled）
[ -f "$STATE" ] || echo "enabled" > "$STATE"

# 启动内存引擎（后台，自行等待 boot_completed；冻结只由 Elsa 墓碑负责）
if [ -f "$MODDIR/ballast/service.sh" ] && ! pgrep -f "onesuite/onetomb/ballast/service.sh" >/dev/null 2>&1; then
    ( sh "$MODDIR/ballast/service.sh" >> "$MODDIR/ballast.log" 2>&1 & ) &
fi

# [OneTomb v3.0] 记录当前默认输入法包名供无损内存引擎豁免
_ime_pkg=$(settings get secure default_input_method 2>/dev/null | cut -d/ -f1 | tr -d ' 
')
case "$_ime_pkg" in *.*) printf '%s
' "$_ime_pkg" > /data/adb/onetomb_ime_pkg 2>/dev/null ;; esac

# [OneTomb] 熄屏冻结快照循环（仅熄屏时采样；一次熄屏会话内取并集，亮屏清会话）
if [ -f "$MODDIR/bin/frozen_snap.sh" ]; then
    rm -f /data/adb/onetomb_frozen_session 2>/dev/null
    ( while true; do sleep 60; sh "$MODDIR/bin/frozen_snap.sh" >/dev/null 2>&1; done ) &
fi

while true; do
    want=$(expected_source)
    cur=$(current_source)

    if [ "$cur" != "$want" ]; then
        log "DRIFT: state=$(read_state) backend=$(current_backend) want=$want cur=${cur:-未生效}"
        sh "$MODDIR/bin/apply.sh" --force >> "$LOG" 2>&1
    fi

    sleep 600
done
