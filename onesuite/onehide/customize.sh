#!/system/bin/sh
set_perm_recursive "$MODPATH" 0 0 0755 0644
for f in load.sh post-fs-data.sh apply_rules.sh service.sh uninstall.sh action.sh; do
  set_perm "$MODPATH/$f" 0 0 0755
done
set_perm "$MODPATH/core/keybox_updater.sh" 0 0 0755
set_perm "$MODPATH/bin/susfs_insmod" 0 0 0755
set_perm "$MODPATH/bin/ksu_susfs" 0 0 0755
set_perm "$MODPATH/bin/susfs_spoof_cmdline" 0 0 0755
set_perm "$MODPATH/libs/arm64-v8a/keymint" 0 0 0755
set_perm "$MODPATH/libs/arm64-v8a/inject" 0 0 0755
ui_print "- OneHide v5.4 (PMS110 / 6.12.69-android16)"
ui_print "- SUSFS + Keymint + keybox 自动更新（SOTER 固定关闭防 CPU 空转）"
ui_print "- keybox 内置 2027-01-08 新证书，仅自动更换更晚到期证书"
