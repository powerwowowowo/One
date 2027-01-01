#!/system/bin/sh
# OneHide 模块操作：查看状态 / 手动更新 keybox
MODDIR=${0%/*}
K="$MODDIR/libs/arm64-v8a/keymint"
echo "=== OneHide keybox 状态 ==="
/system/bin/sh "$MODDIR/core/keybox_updater.sh" status
echo
echo "=== 执行更新 ==="
/system/bin/sh "$MODDIR/core/keybox_updater.sh" update
echo
echo "=== OMK 诊断 ==="
[ -x "$K" ] && "$K" --webui-get-diagnostics 2>/dev/null
echo
echo "=== SOTER 本地身份 ==="
[ -x "$K" ] && "$K" --webui-get-soter-local 2>/dev/null | head -c 400
echo
echo "=== 隐藏面 ==="
echo "sus_path=$(grep -vc '^#' "$MODDIR/rules/sus_path.txt" 2>/dev/null) sus_mount=$(grep -vc '^#' "$MODDIR/rules/sus_mount.txt" 2>/dev/null) boot-hide=$(/data/adb/ksu/bin/ksud boot-hide status 2>/dev/null | head -n 1)"
echo
