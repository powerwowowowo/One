#!/system/bin/sh
# customize.sh - 安装脚本（KernelSU / Magisk 在临时解压目录执行）
#
# 这里只做一件事：把**这台机器原本的**墓碑配置备份进模块的 custom/，
# 卸载时用它还原。
#
# 为什么不直接用包里自带的 official_elsa_config_list.xml：
# 那是打包时带上的通用版本（2026063000 那一份），不等于用户手机上原来那个
# 文件 —— 机型、系统版本、OTA 之后都可能不一样。要「恢复原机」，就只能
# 在装的时候从真机上抓一份下来。

TARGET=/data/oplus/os/bpm/sys_elsa_config_list.xml

# KernelSU / Magisk 都会给 $MODPATH；极少数环境没有，退到 cwd（解压目录）。
MODPATH=${MODPATH:-$(pwd)}

# 安装后的模块目录。升级/重装时先看这里有没有上次抓下来的原机备份 ——
# 有就直接搬过来，**绝不重新抓**：那一刻 TARGET 很可能正被旧模块绑着，
# 抓下来的是 merged.xml，等于把「优化后的配置」当成「原机配置」存起来，
# 卸载时就会还原出一份假的「原机档」。
OLD=/data/adb/modules/onetomb_ballast/custom/stock_sys_elsa_config_list.xml
OLD_LEGACY=/data/adb/modules/OFreezer_Tombstone_Optimizer/custom/stock_sys_elsa_config_list.xml
STOCK=$MODPATH/custom/stock_sys_elsa_config_list.xml

bar() {
    local p=$1 total=20 fill=$((p * total / 100)) i=0
    printf "\r  ["
    while [ $i -lt $fill ]; do printf "="; i=$((i+1)); done
    printf ">"
    while [ $i -lt $total ]; do printf " "; i=$((i+1)); done
    printf "] %d%%" $p
}

say() { printf "  %s\n" "$*"; }

size_of() { wc -c < "$1" 2>/dev/null | tr -d ' '; }

# 目标此刻有没有被别的东西盖住。盖住时读到的不是原机文件，这时候备份
# 等于把别的模块（或旧版本模块自己）输出的内容存成「原机档」。
covered() {
    # bind mount：mountinfo 里会出现这个路径
    grep -q 'sys_elsa_config_list.xml' /proc/self/mountinfo 2>/dev/null && return 0
    # NoMount：不产生 mount 条目，只能问它自己的规则表
    for _nm in /data/adb/nomount/bin/nm /data/adb/ksu/bin/nm /data/adb/ap/bin/nm; do
        [ -x "$_nm" ] || continue
        "$_nm" rule list 2>/dev/null | grep -q "^$TARGET " && return 0
    done
    return 1
}

reuse_old_backup() {
    # 升级安装：root customize.sh 已把旧 OneSuite/OneTomb 里的原机备份迁到新包 custom/，直接用
    if [ -f "$STOCK" ]; then
        say "沿用随包迁移的原机备份（$(size_of "$STOCK") 字节）"
        return 0
    fi
    if [ ! -f "$OLD" ] && [ -f "$OLD_LEGACY" ]; then OLD=$OLD_LEGACY; fi
    [ -f "$OLD" ] || return 1
    mkdir -p "$MODPATH/custom" 2>/dev/null
    cp -f "$OLD" "$STOCK" 2>/dev/null || return 1
    say "沿用上次抓的原机备份（$(size_of "$STOCK") 字节）"
    return 0
}

do_backup() {
    if [ -f "$STOCK" ]; then
        say "原机备份已存在，不覆盖（$(size_of "$STOCK") 字节）"
        return 0
    fi
    if [ ! -f "$TARGET" ]; then
        say "找不到 $TARGET，跳过备份"
        return 1
    fi
    if covered; then
        say "目标正被挂载/重定向覆盖，读到的不是原机文件 —— 跳过备份"
        return 1
    fi
    mkdir -p "$MODPATH/custom" 2>/dev/null
    if ! cp -f "$TARGET" "$STOCK" 2>/dev/null; then
        say "复制失败：$TARGET"
        return 1
    fi
    chmod 644 "$STOCK" 2>/dev/null
    say "已备份原机墓碑 → custom/stock_sys_elsa_config_list.xml（$(size_of "$STOCK") 字节）"
    return 0
}

# 音量键选择。超时 / 读不到按键一律按「备份」走 —— 默认值必须是安全的那一个：
# 没备份就等于卸载后无法还原。
# getevent 要 root 且要能读到 /dev/input；管理器 App 内安装时通常拿不到按键，
# 走的就是超时分支，行为等同默认备份。
ask_backup() {
    say "音量上 = 备份原机墓碑（推荐）    音量下 = 不备份"
    say "10 秒内没有按键，默认备份"
    _k=""
    if command -v getevent >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
        _k=$(timeout 10 getevent -qlc 1 2>/dev/null \
             | awk '$2 == "EV_KEY" && $3 ~ /^KEY_VOLUME/ { print $3; exit }')
    fi
    case "$_k" in
        KEY_VOLUMEUP)
            say "收到：音量上 → 备份"
            return 0
            ;;
        KEY_VOLUMEDOWN)
            say "收到：音量下 → 不备份"
            return 1
            ;;
        *)
            say "没等到按键 → 默认备份"
            return 0
            ;;
    esac
}

echo ""
bar 0
sleep 1
bar 50
sleep 1
bar 100
echo ""
echo ""

if reuse_old_backup; then
    :
elif ask_backup; then
    do_backup
fi


# ---------- OneTomb v2.0 内存引擎配置（非交互；不禁用任何应用；冻结只走 Elsa 墓碑） ----------
_mt=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null)
_gb=$(( (${_mt:-0} + 524288) / 1048576 ))
if [ "$_gb" -le 9 ]; then _tier="8g"; _zp=100; _zl=50
elif [ "$_gb" -le 13 ]; then _tier="12g"; _zp=85; _zl=50
else _tier="16g"; _zp=85; _zl=55
fi
cat > /data/adb/ksu_mem_opt.conf <<EOF
# OneTomb 融合版 - 内存引擎配置（自用）
# 守护进程以 --temp-root 模式运行：不写 cgroup.freeze、无 Binder 微解冻、IM/支付免软笼；冻结交给 Elsa/Hans 墓碑
ROM_TYPE="coloros"
RAM_TIER="$_tier"
ENABLE_ZRAM=1
ZRAM_PERCENT=$_zp
ZRAM_MEM_LIMIT_PERCENT=$_zl
ZRAM_ALG="auto"
ENABLE_VM=1
ENABLE_LMKD_PSI=1
ENABLE_ART_OPT=1
ENABLE_SYS_CAGE=0
ENABLE_STOP_LOG_DAEMONS=0
ENABLE_KSM=0
KSM_SLEEP_MS=100
KSM_PAGES_TO_SCAN=1000
KERNEL_ENGINE_MODE="epoll"
PRESSURE_MODE="relaxed"
SWAPPINESS=100
FREEZE_DELAY=86400
BG_DENY_PKGS=""
USER_WHITELIST="com.oplus.games com.oplus.linker com.heytap.mcs com.oplus.subsys com.oplus.battery com.tencent.soter.soterserver com.android.providers.downloads com.coloros.alarmclock com.oplus.networksense com.oplus.athena com.google.android.gms com.google.android.gsf"
ENABLE_ZRAM_WB=0
DISABLE_BG_KILL=1
DISABLE_GHOST_SWEEP=1
DISABLE_SYS_CAGE=1
DISABLE_ZRAM_WB=1
DISABLE_PKGS=""
RESTRICT_PKGS=""
RECLAIM_PKGS=""
ENABLE_RAM_NOTIFY=1
ENABLE_RAM_NOTIFY_ACTION=1
EOF
cat > /data/adb/ksu_tombstone.conf <<EOF
# OneTomb 融合版：禁用 Ballast 自带冻结（交给 Elsa 墓碑）
FREEZE_DELAY=86400
POLL_INTERVAL=5
SCREENOFF_RECLAIM_CD=900
SCREENOFF_WB_CD=3600
BG_DENY_PKGS=""
EOF
chmod 644 /data/adb/ksu_mem_opt.conf /data/adb/ksu_tombstone.conf 2>/dev/null
[ -f "$MODPATH/ballast/bin/ballast_daemon" ] && chmod 0755 "$MODPATH/ballast/bin/ballast_daemon" 2>/dev/null
chmod 0755 "$MODPATH/ballast"/*.sh 2>/dev/null
say "已写入内存引擎配置（不杀后台 · 不套软笼 · 不写回磁盘 · ZRAM ${_zp}% · 冻结交给原生 Elsa）"

echo ""
echo "  OneTomb 融合版 v3.1 · by 自用"
