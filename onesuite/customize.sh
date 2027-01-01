#!/system/bin/sh
# OneSuite v5.3.0 installer: OneTomb 3.1 + OneHide 5.4 + NetMod 1.8 + SwipeClean 1.0 + OneClean 5.3
ROOT="$MODPATH"

# ---- 0. migrate old stock backup BEFORE deleting old modules (supports upgrade from old OneTomb or previous OneSuite) ----
OLD_TOMB=/data/adb/modules/onetomb_ballast
OLD_SUITE=/data/adb/modules/onesuite
if [ -d "$ROOT/onetomb" ] && [ ! -f "$ROOT/onetomb/custom/stock_sys_elsa_config_list.xml" ]; then
    mkdir -p "$ROOT/onetomb/custom" 2>/dev/null
    for _src in "$OLD_SUITE/onetomb/custom/stock_sys_elsa_config_list.xml" "$OLD_TOMB/custom/stock_sys_elsa_config_list.xml"; do
        if [ -f "$_src" ]; then
            cp -f "$_src" "$ROOT/onetomb/custom/stock_sys_elsa_config_list.xml" 2>/dev/null
            ui_print "- 已迁移原机墓碑备份"
            break
        fi
    done
fi
if [ -d "$ROOT/onetomb" ]; then
    if [ -f "$OLD_SUITE/onetomb/state" ]; then
        cp -f "$OLD_SUITE/onetomb/state" "$ROOT/onetomb/state" 2>/dev/null
    elif [ -f "$OLD_TOMB/state" ]; then
        cp -f "$OLD_TOMB/state" "$ROOT/onetomb/state" 2>/dev/null
    fi
fi

# ---- 1. run sub-module installers (sourced in subshell so MODPATH points to each subsystem) ----
if [ -f "$ROOT/netmod/customize.sh" ]; then
    ( MODPATH="$ROOT/netmod"; . "$ROOT/netmod/customize.sh" )
fi
if [ -f "$ROOT/onehide/customize.sh" ]; then
    ( MODPATH="$ROOT/onehide"; . "$ROOT/onehide/customize.sh" )
fi
if [ -f "$ROOT/onetomb/customize.sh" ]; then
    ( MODPATH="$ROOT/onetomb"; . "$ROOT/onetomb/customize.sh" )
fi

# ---- 2b. OneClean config init (config lives in shared storage, preserved on upgrade) ----
CLEAN_CONF="/data/media/0/Android/OneClean"
mkdir -p "$CLEAN_CONF/名单配置" "$CLEAN_CONF/自定义定时设置" /data/adb/autopurge
chmod 0700 /data/adb/autopurge 2>/dev/null
[ -f "$CLEAN_CONF/配置.conf" ] || cp -f "$ROOT/clean/Configuration_File/配置.conf" "$CLEAN_CONF/配置.conf"
[ -f "$CLEAN_CONF/名单配置/黑名单.conf" ] || cp -f "$ROOT/clean/Configuration_File/名单配置/黑名单.conf" "$CLEAN_CONF/名单配置/黑名单.conf"
[ -f "$CLEAN_CONF/名单配置/白名单.conf" ] || cp -f "$ROOT/clean/Configuration_File/名单配置/白名单.conf" "$CLEAN_CONF/名单配置/白名单.conf"
[ -f "$CLEAN_CONF/名单配置/MT.conf" ] || cp -f "$ROOT/clean/Configuration_File/名单配置/MT.conf" "$CLEAN_CONF/名单配置/MT.conf"
[ -f "$CLEAN_CONF/自定义定时设置/定时设置.conf" ] || cp -f "$ROOT/clean/Configuration_File/自定义定时设置/定时设置.conf" "$CLEAN_CONF/自定义定时设置/定时设置.conf"
[ -f "$CLEAN_CONF/Counter" ] || printf '目录=0\n文件=0\n' > "$CLEAN_CONF/Counter"
[ -f "$CLEAN_CONF/Clear.log" ] || : > "$CLEAN_CONF/Clear.log"
[ -f "$CLEAN_CONF/History_Files.log" ] || : > "$CLEAN_CONF/History_Files.log"
for _kv in extra_maintenance=true deep_file_cleaning=true file_clean_quarantine=true file_clean_min_age_days=7 file_clean_min_mb=5; do
    _k=${_kv%%=*}; _v=${_kv#*=}
    grep -qE "^[[:space:]]*$_k[[:space:]]*=" "$CLEAN_CONF/配置.conf" 2>/dev/null || echo "$_k=$_v" >> "$CLEAN_CONF/配置.conf"
done
chmod 0755 "$ROOT/clean"/*.sh "$ROOT/clean/bin"/* "$ROOT/clean/engine/autopurge_scan" "$ROOT/clean/engine/oneclean_ext" "$ROOT/clean/engine/ks_clean" 2>/dev/null
AUTOPURGE_MODDIR="$ROOT/clean" AUTOPURGE_CONFIG_DIR="$CLEAN_CONF" sh "$ROOT/clean/bin/autopurge_ctl.sh" init >/dev/null 2>&1 || true
AUTOPURGE_MODDIR="$ROOT/clean" AUTOPURGE_CONFIG_DIR="$CLEAN_CONF" sh "$ROOT/clean/bin/autopurge_ctl.sh" sanitize_rules >/dev/null 2>&1 || true

# ---- 2. SwipeClean config (created once, editable by user) ----
mkdir -p /data/adb/onesuite
if [ ! -f /data/adb/onesuite/swipe.conf ]; then
    printf '%s\n' '# OneSuite SwipeClean 配置（改完无需重启，下次划卡自动读取）' 'SWIPE_ENABLE=1' > /data/adb/onesuite/swipe.conf
fi
if [ ! -f /data/adb/onesuite/swipe_whitelist.conf ]; then
    {
        echo '# 每行一条：包名 = 整包保护；包名:进程名 = 只保护该进程（系统应用自动跳过，无需填写）'
        echo '# 例：com.tencent.mm 表示划掉微信时不清理任何微信进程'
        echo '# 例：com.tencent.mm:push 表示划掉微信时保留推送进程，只杀其余进程'
    } > /data/adb/onesuite/swipe_whitelist.conf
fi

# ---- 3. permissions ----
set_perm_recursive "$ROOT" 0 0 0755 0644
for f in post-fs-data.sh service.sh customize.sh uninstall.sh action.sh swipe/swipe_clean.sh          onetomb/post-fs-data.sh onetomb/service.sh onetomb/customize.sh onetomb/uninstall.sh onetomb/action.sh          netmod/post-fs-data.sh netmod/service.sh netmod/customize.sh netmod/uninstall.sh netmod/action.sh          onehide/post-fs-data.sh onehide/service.sh onehide/customize.sh onehide/uninstall.sh onehide/action.sh; do
    [ -f "$ROOT/$f" ] && set_perm "$ROOT/$f" 0 0 0755
done
chmod 0755 "$ROOT"/onetomb/ballast/*.sh "$ROOT"/onetomb/ballast/bin/ballast_daemon 2>/dev/null
chmod 0755 "$ROOT"/onetomb/bin/*.sh 2>/dev/null
chmod 0755 "$ROOT"/netmod/scripts/*.sh 2>/dev/null
chmod 0755 "$ROOT"/netmod/bin/* 2>/dev/null
chmod 0755 "$ROOT"/onehide/*.sh "$ROOT"/onehide/bin/* "$ROOT"/onehide/libs/arm64-v8a/keymint "$ROOT"/onehide/libs/arm64-v8a/inject "$ROOT"/onehide/core/keybox_updater.sh 2>/dev/null
chmod 0755 "$ROOT"/clean/*.sh "$ROOT"/clean/bin/* "$ROOT"/clean/engine/* 2>/dev/null
chmod -R 0755 "$ROOT"/clean/cz 2>/dev/null
"$ROOT"/clean/engine/ks_clean status >/dev/null 2>&1 || true

# ---- 4. remove old standalone modules (must be after migration; prevents double daemons after reboot) ----
for old in onetomb_ballast onehide_susfs netmod oneclean; do
    [ -d "/data/adb/modules/$old" ] && rm -rf "/data/adb/modules/$old"
    rm -rf "/data/adb/modules_update/$old" 2>/dev/null
done

ui_print "- OneSuite v5.3.1 安装完成（5 合 1 单模块）"
ui_print "- OneTomb 3.1：Elsa 墓碑 + 无损内存引擎 + 通知栏内存条 + WebUI"
ui_print "- OneHide 5.4：SUSFS + Keymint + SOTER 固定关 + keybox 自动更新"
ui_print "- NetMod 1.8：去广告 + 防泄漏看门狗 + UDP/DoH 并行 + VPN 故障时上游物理直连保护 + IPv6 规则随网络切换自愈"
ui_print "- SwipeClean 1.0：最近任务划卡清理进程（无 Xposed，白名单可配）"
ui_print "- OneClean 5.3：单轨 CZero 面板 + 隔离区可逐文件恢复/删除 + 白名单单轨 + 旧自动清理默认关闭"
ui_print "- 旧独立模块 onetomb_ballast / onehide_susfs / netmod / oneclean 已自动移除"
