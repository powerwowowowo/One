#!/system/bin/sh
# OneHide service v5.1: 一次性启动 + 轻量后台（SOTER 配置 / keybox 周期复查）
MODDIR=${0%/*}
STATE_DIR=/data/adb/omk
mkdir -p "$STATE_DIR"

# [OneHide v5.4] 开机 keymint 启动前：若模块内置 keybox 到期晚于当前 keybox，则直接换上更晚到期的证书（零额外重启中断）
_BKB="$MODDIR/keybox.xml"
_BEXP="$(cat "$MODDIR/keybox_exp.txt" 2>/dev/null | tr -d ' \r\n')"
_EXPF="/data/adb/onehide/keybox.exp"
_OMK="/data/misc/keystore/omk"
if [ -s "$_BKB" ] && [ -d "$_OMK" ] && [ -n "$_BEXP" ]; then
  _CEXP="$(cat "$_EXPF" 2>/dev/null | tr -d ' \r\n')"
  _CSHA="$(sha256sum "$_OMK/keybox.xml" 2>/dev/null | cut -d' ' -f1)"
  _BSHA="$(sha256sum "$_BKB" 2>/dev/null | cut -d' ' -f1)"
  if [ "$_CSHA" != "$_BSHA" ] && { [ -z "$_CEXP" ] || [ "$_BEXP" \> "$_CEXP" ]; }; then
    mkdir -p /data/adb/onehide/keybox_backup 2>/dev/null
    [ -s "$_OMK/keybox.xml" ] && cp -f "$_OMK/keybox.xml" "/data/adb/onehide/keybox_backup/keybox-$(date +%Y%m%d-%H%M%S).xml" 2>/dev/null
    cp -f "$_BKB" "$_OMK/keybox.xml"
    cp -f "$_BKB" "$_OMK/keybox_strongbox.xml"
    chown 1017:1017 "$_OMK/keybox.xml" "$_OMK/keybox_strongbox.xml" 2>/dev/null
    chmod 0600 "$_OMK/keybox.xml" "$_OMK/keybox_strongbox.xml" 2>/dev/null
    printf '%s\n' "$_BEXP" > "$_EXPF" 2>/dev/null
    echo "$(date '+%F %T') [bundled] 已应用内置更晚到期 keybox (到期 $_BEXP)" >> /data/adb/onehide/keybox.log
  fi
fi

# keymint 常驻服务（功能本体，与系统 keystore 同级开销）
"$MODDIR/libs/arm64-v8a/keymint" >/dev/null 2>&1 &
sleep 3

# 一次性注入 keystore2
"$MODDIR/libs/arm64-v8a/inject" >/dev/null 2>&1 &

# ---------- OMK 配置自动修正（首次生成后应用隐藏增强项）----------
i=0
while [ ! -s /data/misc/keystore/omk/config.toml ] && [ $i -lt 30 ]; do
  sleep 1
  i=$((i+1))
done
CFG=/data/misc/keystore/omk/config.toml
INJ=/data/misc/keystore/omk/injector.toml
_BEFORE_MD5=$(md5sum "$CFG" "$INJ" 2>/dev/null)
if [ -s "$CFG" ]; then
  sed -i 's/^force_skip_system_biometric_hat_verification = false/force_skip_system_biometric_hat_verification = true/' "$CFG" 2>/dev/null
  sed -i 's/^mask_strongbox_feature = true/mask_strongbox_feature = false/' "$CFG" 2>/dev/null
  sed -i 's/^log_level = "debug"/log_level = "info"/' "$CFG" 2>/dev/null
fi
if [ -s "$INJ" ]; then
  sed -i 's/^allow_unknown_package = false/allow_unknown_package = true/' "$INJ" 2>/dev/null
  sed -i 's/^log_level = "debug"/log_level = "info"/' "$INJ" 2>/dev/null
fi
_AFTER_MD5=$(md5sum "$CFG" "$INJ" 2>/dev/null)
if [ -n "$_BEFORE_MD5" ] && [ "$_BEFORE_MD5" != "$_AFTER_MD5" ]; then
  touch /data/adb/omk/restart.keymint 2>/dev/null
fi

# 属性伪装（一次性）
sleep 15
RESETPROP_BIN="$(command -v resetprop 2>/dev/null)"
[ -z "$RESETPROP_BIN" ] && [ -x /data/adb/ksu/bin/resetprop ] && RESETPROP_BIN=/data/adb/ksu/bin/resetprop

if [ -n "$RESETPROP_BIN" ]; then
  "$RESETPROP_BIN" -w sys.boot_completed 0
  for kv in \
    "ro.boot.vbmeta.invalidate_on_error=yes" \
    "ro.boot.vbmeta.avb_version=1.2" \
    "ro.boot.vbmeta.hash_alg=sha256" \
    "ro.boot.vbmeta.device_state=locked" \
    "ro.boot.verifiedbootstate=green" \
    "ro.boot.flash.locked=1" \
    "ro.boot.veritymode=enforcing" \
    "ro.boot.warranty_bit=0" \
    "ro.warranty_bit=0" \
    "ro.debuggable=0" \
    "ro.force.debuggable=0" \
    "ro.secure=1" \
    "ro.adb.secure=1" \
    "ro.build.type=user" \
    "ro.build.tags=release-keys" \
    "ro.vendor.boot.warranty_bit=0" \
    "ro.vendor.warranty_bit=0" \
    "vendor.boot.vbmeta.device_state=locked" \
    "vendor.boot.verifiedbootstate=green" \
    "sys.oem_unlock_allowed=0" \
    "ro.secureboot.lockstate=locked" \
    "ro.boot.realmebootstate=green" \
    "ro.boot.realme.lockstate=1" \
    "ro.crypto.state=encrypted"; do
    "$RESETPROP_BIN" "${kv%%=*}" "${kv#*=}" >/dev/null 2>&1
  done
  [ "$("$RESETPROP_BIN" ro.kernel.qemu)" != "" ] && "$RESETPROP_BIN" ro.kernel.qemu "" >/dev/null 2>&1
fi
setprop persist.logd.size ""
setprop persist.logd.size.crash ""
setprop persist.logd.size.system ""
setprop persist.logd.size.main ""

# ---------- SUSFS bootconfig 伪装（LKM 的 spoof_cmdline supercall 0x555b0）----------
# ksu_susfs 自带的 set_cmdline_or_bootconfig 在这颗 LKM 上报 not supported，
# 改用自带小工具走同一 supercall 把 /proc/bootconfig 置为 green 版本。
if [ -x "$MODDIR/bin/susfs_spoof_cmdline" ] && [ -s /data/adb/onehide/bootconfig ]; then
  "$MODDIR/bin/susfs_spoof_cmdline" /data/adb/onehide/bootconfig >> /data/adb/onehide_boot.log 2>&1
fi

# ---------- keybox 自动更新：开机检查一次 + 每 6 小时复查（快到期才联网）----------
(
  i=0
  while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 120 ]; do
    sleep 3
    i=$((i+1))
  done
  sleep 30
  while true; do
    auto=$(grep -E '^auto=' /data/adb/onehide/keybox.conf 2>/dev/null | cut -d= -f2)
    [ "$auto" = "0" ] || /system/bin/sh "$MODDIR/core/keybox_updater.sh" check >> /data/adb/onehide/keybox.log 2>&1
    sleep 21600
  done
) &

# SOTER 本地注入在 ColorOS 17 会失败重试风暴（恒定高 CPU），固定关闭；保留 keybox/TEE 认证
# 直接调用内置 keymint 下发 enabled:false，不依赖外部 SOTER 自动脚本
(
  sleep 20
  _KB="$MODDIR/libs/arm64-v8a/keymint"
  if [ -x "$_KB" ]; then
    _B64=$(printf '%s' '{"action":"enabled","enabled":false}' | base64 | tr -d '\n')
    "$_KB" --webui-set-soter-local-base64 "$_B64" >/dev/null 2>&1
  fi
  for _p in $(pgrep -f 'inject.*soter-watch' 2>/dev/null); do kill -9 "$_p" 2>/dev/null; done
) &
