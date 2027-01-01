#!/system/bin/sh
MODDIR=${0%/*}
S="$MODDIR/bin/ksu_susfs"
[ -f /data/adb/onehide_off ] && exit 0

# v5.3: 目标不存在就跳过（例如 modules_update 在模块转正后消失、ROM 升级后路径变化），
# 避免 LKM 打 "Failed to stat" 刷开机日志。
while IFS= read -r line; do
  case "$line" in ''|\#*) continue ;; esac
  [ -e "$line" ] || continue
  "$S" add_sus_path "$line"
done < "$MODDIR/rules/sus_path.txt"

# 本机 LKM 未实现 add_sus_mount（0x55560 not supported），失败信息丢弃避免刷开机日志；
# 换到支持 sus_mount 的内核时该段照常生效。
while IFS= read -r line; do
  case "$line" in ''|\#*) continue ;; esac
  [ -e "$line" ] || continue
  "$S" add_sus_mount "$line" >/dev/null 2>&1
done < "$MODDIR/rules/sus_mount.txt"

RP=/data/adb/ksu/bin/resetprop
[ -x "$RP" ] || RP=resetprop
"$RP" ro.boot.verifiedbootstate green 2>/dev/null
"$RP" ro.boot.flash.locked 1 2>/dev/null
"$RP" ro.boot.vbmeta.device_state locked 2>/dev/null

D=/data/adb/onehide
mkdir -p "$D"
if [ -r /proc/cmdline ]; then
  sed -e 's/androidboot.verifiedbootstate=orange/androidboot.verifiedbootstate=green/g' \
      -e 's/oplusboot.verifiedbootstate=orange/oplusboot.verifiedbootstate=green/g' \
      -e 's/androidboot.flash.locked=0/androidboot.flash.locked=1/g' \
      -e 's/oplusboot.flash.locked=0/oplusboot.flash.locked=1/g' \
      -e 's/androidboot.vbmeta.device_state=unlocked/androidboot.vbmeta.device_state=locked/g' \
      -e 's/oplusboot.vbmeta.device_state=unlocked/oplusboot.vbmeta.device_state=locked/g' \
      /proc/cmdline > "$D/cmdline" 2>/dev/null
  # 本机 LKM 不支持 ksu_susfs 的 set_cmdline_or_bootconfig(0x55560)，改由下面 susfs_spoof_cmdline 走 0x555b0
fi
if [ -r /proc/bootconfig ]; then
  sed -e 's/androidboot.verifiedbootstate = "orange"/androidboot.verifiedbootstate = "green"/g' \
      -e 's/oplusboot.verifiedbootstate = "orange"/oplusboot.verifiedbootstate = "green"/g' \
      -e 's/androidboot.flash.locked = "0"/androidboot.flash.locked = "1"/g' \
      -e 's/oplusboot.flash.locked = "0"/oplusboot.flash.locked = "1"/g' \
      -e 's/androidboot.vbmeta.device_state = "unlocked"/androidboot.vbmeta.device_state = "locked"/g' \
      -e 's/oplusboot.vbmeta.device_state = "unlocked"/oplusboot.vbmeta.device_state = "locked"/g' \
      /proc/bootconfig > "$D/bootconfig" 2>/dev/null
  # 同上：bootconfig 替换由 susfs_spoof_cmdline 完成
fi

# 这颗 SUSFS LKM 不支持 ksu_susfs 的 set_cmdline_or_bootconfig（cmd 0x55560），
# 但实现了自己的 supercall 0x555b0 用来替换 saved_boot_config；用自带小工具补上。
SPOOF="$MODDIR/bin/susfs_spoof_cmdline"
if [ -x "$SPOOF" ] && [ -s "$D/bootconfig" ]; then
  "$SPOOF" "$D/bootconfig" >> /data/adb/onehide_boot.log 2>&1
fi

exit 0
