#!/system/bin/sh
# OneClean 动作按钮 (v5.3.0)
# 旧 AutoPurge 手动清理（直接物理删除、不进回收站）已停用，清理统一走 CZero 面板（ks_clean）。
MODDIR="${0%/*}"
echo "- OneClean 5.3：旧 AutoPurge 手动清理已合并到 CZero 面板（所有清理先移入回收站/隔离区，可恢复）。"
echo "- 请从 FinaSU → 模块 → OneSuite WebUI → 主页「打开 CZero 清理面板」操作。"
if [ -x "$MODDIR/engine/ks_clean" ]; then
    echo "- 当前状态：$("$MODDIR/engine/ks_clean" status 2>/dev/null | head -c 300)"
fi
exit 0
