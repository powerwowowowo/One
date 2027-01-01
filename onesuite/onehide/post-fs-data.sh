#!/system/bin/sh
MODDIR=${0%/*}
LOG=/data/adb/onehide_boot.log
echo "=== boot $(date) ===" >> "$LOG"

chmod 755 "$MODDIR/bin/susfs_insmod" "$MODDIR/bin/ksu_susfs" "$MODDIR/bin/susfs_spoof_cmdline" "$MODDIR/load.sh" "$MODDIR/apply_rules.sh" 2>/dev/null
chmod 755 "$MODDIR/service.sh" "$MODDIR/core/keybox_updater.sh" 2>/dev/null
chmod 755 "$MODDIR/libs/arm64-v8a/keymint" "$MODDIR/libs/arm64-v8a/inject" 2>/dev/null

# ---------- 1. SUSFS 内核隐藏 ----------
/system/bin/sh "$MODDIR/load.sh" >> "$LOG" 2>&1
i=0
while [ ! -e /proc/susfs_path ] && [ $i -lt 30 ]; do
  sleep 1
  i=$((i+1))
done
if [ -e /proc/susfs_path ]; then
  echo "susfs interface ready after ${i}s" >> "$LOG"
  /system/bin/sh "$MODDIR/apply_rules.sh" >> "$LOG" 2>&1
else
  echo "susfs interface missing after 30s, rules skipped" >> "$LOG"
fi

# ---------- 2. Keymint 数据目录 ----------
TARGET_DIR=/data/misc/keystore/omk
LOG_DIR=$TARGET_DIR/logs
STATE_DIR=/data/adb/omk

mkdir -p "$TARGET_DIR" "$LOG_DIR" "$STATE_DIR"
chmod 0770 "$TARGET_DIR" "$LOG_DIR"
chown 1017:1017 "$TARGET_DIR" "$LOG_DIR"
rm -f "$STATE_DIR/restart.keymint" "$STATE_DIR/restart.injector" "$STATE_DIR/restart.all"

# 首次安装：使用模块内置证书兜底（后续由 core/keybox_updater.sh 自动更新）
if [ ! -f "$TARGET_DIR/keybox.xml" ] && [ -f "$MODDIR/keybox.xml" ]; then
  cp "$MODDIR/keybox.xml" "$TARGET_DIR/keybox.xml"
fi
if [ ! -f "$TARGET_DIR/keybox_strongbox.xml" ] && [ -f "$TARGET_DIR/keybox.xml" ]; then
  cp "$TARGET_DIR/keybox.xml" "$TARGET_DIR/keybox_strongbox.xml"
fi
chown 1017:1017 "$TARGET_DIR/keybox.xml" "$TARGET_DIR/keybox_strongbox.xml" 2>/dev/null
chmod 0600 "$TARGET_DIR/keybox.xml" "$TARGET_DIR/keybox_strongbox.xml" 2>/dev/null
if [ ! -f "$TARGET_DIR/injector.toml" ] && [ -f "$MODDIR/injector.toml" ]; then
  cp "$MODDIR/injector.toml" "$TARGET_DIR/injector.toml"
fi
[ -f "$TARGET_DIR/keybox.xml" ] && chmod 0600 "$TARGET_DIR/keybox.xml" && chown 1017:1017 "$TARGET_DIR/keybox.xml"
[ -f "$TARGET_DIR/injector.toml" ] && chmod 0600 "$TARGET_DIR/injector.toml" && chown 1017:1017 "$TARGET_DIR/injector.toml"

# ---------- 3. 早期属性伪装 ----------
find_resetprop() {
  RESETPROP_MODE=direct
  RESETPROP_BIN=
  for candidate in /data/adb/ksu/bin/resetprop /data/adb/magisk/resetprop /data/adb/ap/bin/resetprop; do
    if [ -x "$candidate" ]; then
      RESETPROP_BIN=$candidate
      break
    fi
  done
  if [ -z "$RESETPROP_BIN" ] && [ -x /data/adb/ksud ]; then
    RESETPROP_BIN=/data/adb/ksud
    RESETPROP_MODE=ksud
  fi
  if [ -z "$RESETPROP_BIN" ]; then
    RESETPROP_BIN=$(command -v resetprop 2>/dev/null)
  fi
}

resetprop_set() {
  if [ "$RESETPROP_MODE" = ksud ]; then
    "$RESETPROP_BIN" resetprop -n "$1" "$2" >/dev/null 2>&1
    return 0
  fi
  "$RESETPROP_BIN" -n "$1" "$2" >/dev/null 2>&1
  if [ $? -ne 0 ]; then
    "$RESETPROP_BIN" "$1" "$2" >/dev/null 2>&1
  fi
}

find_resetprop
if [ -n "$RESETPROP_BIN" ]; then
  resetprop_set ro.boot.verifiedbootstate green
  resetprop_set ro.boot.flash.locked 1
  resetprop_set ro.boot.vbmeta.device_state locked
  resetprop_set vendor.boot.verifiedbootstate green
  resetprop_set vendor.boot.vbmeta.device_state locked
  resetprop_set ro.boot.veritymode enforcing
fi

# FinaSU 内置 boot-hide（隐藏解锁状态属性，状态持久化在 /data/adb/ksu；重装/格式化后由模块自动重新开启）
if [ -x /data/adb/ksu/bin/ksud ]; then
  /data/adb/ksu/bin/ksud boot-hide enable >/dev/null 2>&1
  echo "boot-hide: $(/data/adb/ksu/bin/ksud boot-hide status 2>/dev/null | head -n 1)" >> "$LOG"
fi
echo "post-fs-data done" >> "$LOG"
