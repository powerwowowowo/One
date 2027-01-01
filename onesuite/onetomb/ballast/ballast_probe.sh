#!/system/bin/sh
# Ballast (压舱石) 跨系统适配信息一键扫描脚本 (v7.2.30 增强版)
# 覆盖: HyperOS / ColorOS / FlymeOS / OriginOS (vivo/iQOO) 及通用 Android 12~18
# 用法: su -c sh ballast_probe_v7.2.30.sh  (或安装后执行 su -c ballast_probe)
# 输出: /storage/emulated/0/Ballast_ROM_Probe_<Brand>_<Model>_<Timestamp>.txt

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    if command -v su >/dev/null 2>&1; then
        _self="$0"
        case "$_self" in */*) ;; *) _self=$(command -v "$_self" 2>/dev/null || echo "$_self") ;; esac
        exec su -c "sh \"$_self\""
    fi
    echo "[WARN] 当前非 Root 身份 (uid=$(id -u 2>/dev/null))，ZRAM/Cgroup/包名将被拦截！请使用 Root 执行。"
fi

TS=$(date '+%Y%m%d_%H%M%S' 2>/dev/null || echo "00000000_000000")
BRAND=$(getprop ro.product.brand 2>/dev/null | tr -cd 'A-Za-z0-9._-')
MODEL=$(getprop ro.product.model 2>/dev/null | tr -cd 'A-Za-z0-9._-')
[ -z "$BRAND" ] && BRAND="Android"
[ -z "$MODEL" ] && MODEL="Device"

OUT_DIR="/storage/emulated/0"
[ -d "$OUT_DIR" ] || OUT_DIR="/sdcard"
mkdir -p "$OUT_DIR" 2>/dev/null
OUT_FILE="${OUT_DIR}/Ballast_ROM_Probe_${BRAND}_${MODEL}_${TS}.txt"

sec() {
    printf "\n==================== %s ====================\n" "$1"
}

_settings_get() {
    _sv=$(settings get "$1" "$2" 2>/dev/null)
    case "$_sv" in ""|*Failure*|*Failed*) _sv=$(su 2000 -c "settings get $1 $2" 2>/dev/null) ;; esac
    case "$_sv" in *Failure*|*Failed*) _sv="(restricted/unset)" ;; esac
    printf '%s' "${_sv:-null}"
}

_settings_list() {
    _sl=$(settings list "$1" 2>/dev/null)
    case "$_sl" in ""|*Failure*|*Failed*) _sl=$(su 2000 -c "settings list $1" 2>/dev/null) ;; esac
    printf '%s\n' "$_sl"
}

echo "正在扫描系统适配信息 (v7.2.30 增强版)，请稍候（约 4~7 秒）..."

{
    echo "Ballast (压舱石) 跨系统适配信息采集报告 (v7.2.30 增强版)"
    echo "采集时间: $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    echo "说明: 已自动排除 IMEI / 序列号 / MAC / 手机号等个人隐私字段"

    sec "1. 设备 / ROM / 内核基础信息"
    echo "uname: $(uname -a 2>/dev/null)"
    echo "page_size: $(getconf PAGESIZE 2>/dev/null || getconf PAGE_SIZE 2>/dev/null || echo unknown)"
    for _p in \
        ro.product.brand ro.product.manufacturer ro.product.model ro.product.device \
        ro.product.board ro.hardware ro.soc.manufacturer ro.soc.model ro.product.cpu.abi \
        ro.build.version.release ro.build.version.sdk ro.build.display.id ro.build.fingerprint \
        ro.build.version.oplusrom ro.build.version.oplusrom.display \
        ro.mi.os.version.name ro.miui.ui.version.name \
        ro.vivo.os.version ro.vivo.os.build.display.id \
        ro.build.version.magic ro.build.version.emui \
        ro.build.version.oneui ro.build.version.sem \
        ro.flyme.version.id ro.build.flyme.version ro.build.version.zui ro.build.version.myos; do
        _v=$(getprop "$_p" 2>/dev/null)
        [ -n "$_v" ] && echo "${_p}=${_v}"
    done

    sec "2. Root 环境、CPU 峰值与基础工具"
    echo "id: $(id 2>/dev/null)"
    echo "selinux: $(getenforce 2>/dev/null || echo unknown)"
    echo "ksud: $(ksud -V 2>/dev/null || /data/adb/ksud -V 2>/dev/null || echo none)"
    echo "magisk: $(magisk -v 2>/dev/null || echo none)"
    echo "apd: $(apd -V 2>/dev/null || /data/adb/apd -V 2>/dev/null || echo none)"
    echo "resetprop: $(command -v resetprop 2>/dev/null || echo none)"
    echo "losetup: $(command -v losetup 2>/dev/null || echo none) | truncate: $(command -v truncate 2>/dev/null || echo none) | setsid: $(command -v setsid 2>/dev/null || echo none) | pgrep: $(command -v pgrep 2>/dev/null || echo none) | timeout: $(command -v timeout 2>/dev/null || echo none)"
    _max_khz=0
    for _cf in /sys/devices/system/cpu/cpufreq/policy*/cpuinfo_max_freq /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq; do
        [ -r "$_cf" ] || continue
        read -r _cv < "$_cf" 2>/dev/null
        case "$_cv" in ''|*[!0-9]*) continue ;; esac
        [ "$_cv" -gt "$_max_khz" ] && _max_khz="$_cv"
    done
    echo "cpu_max_freq_khz: $_max_khz"
    echo "su_2000_test: $(su 2000 -c id 2>/dev/null || su -u 2000 -c id 2>/dev/null || su shell -c id 2>/dev/null || echo failed)"
    echo "backlight_nodes:"
    for _bl in /sys/class/backlight/*/brightness /sys/class/leds/lcd-backlight/brightness; do
        [ -r "$_bl" ] && echo "  $_bl = $(cat "$_bl" 2>/dev/null)"
    done

    sec "3. 物理内存 / Swap / ZRAM (zram0+zram1) / /data 余量"
    cat /proc/meminfo 2>/dev/null
    echo "--- /proc/swaps ---"
    cat /proc/swaps 2>/dev/null
    echo "--- df -h /data ---"
    df -h /data 2>/dev/null
    for _zdev in zram0 zram1; do
        echo "--- /sys/block/${_zdev} ---"
        if [ -d "/sys/block/${_zdev}" ]; then
            for _zf in disksize comp_algorithm max_comp_streams mem_limit mm_stat bd_stat recomp_algorithm writeback_limit_enable writeback_limit backing_dev; do
                [ -r "/sys/block/${_zdev}/$_zf" ] && echo "${_zf}: $(cat "/sys/block/${_zdev}/$_zf" 2>/dev/null)"
            done
        else
            echo "${_zdev} 不存在"
        fi
    done

    sec "4. 内核 VM / ColorOS swappiness_para / MGLRU / PSI / vmstat 抖动计数"
    for _vf in swappiness direct_swappiness page-cluster vfs_cache_pressure dirty_ratio dirty_background_ratio watermark_scale_factor watermark_boost_factor min_free_kbytes extra_free_kbytes compact_unevictable_allowed; do
        [ -r "/proc/sys/vm/$_vf" ] && echo "vm.${_vf}=$(cat "/proc/sys/vm/$_vf" 2>/dev/null)"
    done
    for _sp in /proc/oplus_mem/swappiness_para /proc/oplus_healthinfo/swappiness_para; do
        if [ -r "$_sp" ]; then
            echo "--- $_sp ---"
            cat "$_sp" 2>/dev/null
        fi
    done
    [ -r /sys/kernel/mm/lru_gen/enabled ] && echo "mglru.enabled=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)"
    [ -r /sys/kernel/mm/lru_gen/min_ttl_ms ] && echo "mglru.min_ttl_ms=$(cat /sys/kernel/mm/lru_gen/min_ttl_ms 2>/dev/null)"
    [ -r /proc/pressure/memory ] && { echo "--- /proc/pressure/memory ---"; cat /proc/pressure/memory 2>/dev/null; }
    [ -r /proc/pressure/cpu ] && { echo "--- /proc/pressure/cpu ---"; cat /proc/pressure/cpu 2>/dev/null; }
    [ -r /proc/pressure/io ] && { echo "--- /proc/pressure/io ---"; cat /proc/pressure/io 2>/dev/null; }
    if [ -r /proc/vmstat ]; then
        echo "--- /proc/vmstat (换页/回收/抖动关键计数) ---"
        grep -E '^(pswpin|pswpout|pgscan_|pgsteal_|allocstall|compact_stall|compact_migrate_scanned|workingset_refault|zswpin|zswpout|thp_)' /proc/vmstat 2>/dev/null | head -n 50
    fi

    sec "5. Cgroup 挂载、冻结节点与厂商内存控制节点"
    mount 2>/dev/null | grep -i cgroup
    echo "--- /sys/fs/cgroup 顶层 memory.* ---"
    for _cf in /sys/fs/cgroup/memory.*; do
        [ -r "$_cf" ] || continue
        echo ">>> $_cf"
        head -n 6 "$_cf" 2>/dev/null
    done
    echo "--- Cgroup v2 UID 目录样本 ---"
    ls -d /sys/fs/cgroup/uid_* /sys/fs/cgroup/apps/uid_* /sys/fs/cgroup/freezer* 2>/dev/null | head -n 15
    echo "--- Cgroup v2 冻结/限额节点抽样 (cgroup.freeze / memory.high / memory.reclaim) ---"
    ls -ld /sys/fs/cgroup/uid_*/cgroup.freeze /sys/fs/cgroup/apps/uid_*/cgroup.freeze \
           /sys/fs/cgroup/uid_*/memory.high /sys/fs/cgroup/apps/uid_*/memory.high \
           /sys/fs/cgroup/uid_*/pid_*/memory.high /sys/fs/cgroup/apps/uid_*/pid_*/memory.high \
           /sys/fs/cgroup/uid_*/pid_*/memory.reclaim /sys/fs/cgroup/apps/uid_*/pid_*/memory.reclaim 2>/dev/null | head -n 16
    echo "--- /dev/memcg 与 /dev/memcg/apps 目录样本 ---"
    ls -d /dev/memcg/* 2>/dev/null | head -n 30
    echo "--- /dev/memcg/apps 子目录样本 ---"
    ls -d /dev/memcg/apps/* 2>/dev/null | head -n 20
    echo "--- /dev/memcg 关键回收/水位节点权限与完整读值 ---"
    for _mn in /dev/memcg/memory.avail_buffers /dev/memcg/memory.compress_ratio \
               /dev/memcg/memory.force_swapout /dev/memcg/memory.force_swapout_percent \
               /dev/memcg/memory.force_reclaim_anon /dev/memcg/memory.force_reclaim_file \
               /dev/memcg/memory.force_reclaim_zram /dev/memcg/apps/memory.force_reclaim_anon \
               /dev/memcg/apps/memory.force_reclaim_zram; do
        if [ -e "$_mn" ]; then
            _perm=$(ls -ld "$_mn" 2>/dev/null | awk '{print $1}')
            echo ">>> $_mn [$_perm]"
            if [ -r "$_mn" ]; then
                _val=$(head -n 6 "$_mn" 2>/dev/null)
                printf '%s\n' "${_val:-(empty)}"
            else
                echo "(write-only)"
            fi
        fi
    done
    echo "--- 厂商特殊内存/墓碑内核节点 ---"
    ls -d /proc/*mem* /proc/*hans* /proc/*millet* /proc/*zram* /proc/*rms* /proc/*pem* /sys/module/*zram* /sys/module/*lmk* 2>/dev/null | head -n 45

    sec "6. LMKD / ART 堆 / Freezer / 厂商内存属性与原生日志服务"
    echo "--- 关键系统与厂商内存/预加载属性 (已过滤 audio 噪声) ---"
    getprop 2>/dev/null \
        | grep -iE '(\[ro\.lmk\.|\[dalvik\.vm\.heap|\[pm\.dexopt\.|\[persist\.sys\.zram|\[ro\.vendor\.qti\.sys\.fw|\[sys\.oplus\.|\[persist\.sys\.oplus\.preload|\[persist\.vendor\.oplus\.preload|\[persist\.miui\.|\[persist\.sys\.miui_preload|\[persist\.vivo\.|\[sys\.vivo\.|\[ro\.vivo\.|\[persist\.sys\.hans|\[persist\.sys\.millet|\[persist\.sys\.prestart|\[persist\.sys\.rms|\[persist\.sys\.pem)' \
        | grep -vE '(\[persist\.vivo\.audio\.|\[persist\.vendor\.audio\.|\[ro\.vivo\.audio\.)' \
        | sort | head -n 180
    echo "--- 运行中厂商日志/遥测/内存原生服务 (init.svc.* = running) ---"
    getprop 2>/dev/null \
        | grep '\[init\.svc\.' | grep '\[running\]' \
        | grep -iE 'log|diag|trace|dump|stat|vivo|bbk|iqoo|mtk|aee|rms|pem|hans|millet|oplus|miui|meizu|mbrain|bugreport' \
        | sort | head -n 80
    echo "--- device_config activity_manager_native_boot ---"
    cmd device_config list activity_manager_native_boot 2>/dev/null | grep -iE 'freez|cache|phantom|oom|mem|bg' | head -n 40
    echo "--- device_config activity_manager ---"
    cmd device_config list activity_manager 2>/dev/null | grep -iE 'freez|cache|phantom|oom|mem|bg' | head -n 40
    echo "--- activity_manager_constants ---"
    _settings_get global activity_manager_constants
    echo ""
    echo "--- am memory-limiter status ---"
    am memory-limiter status 2>/dev/null || echo "(unsupported)"

    sec "7. Top 20 CPU 进程 + Top 45 内存进程 + dumpsys meminfo 总账"
    echo "--- Top 20 CPU 占用进程 (排查 100% CPU 抖动) ---"
    if command -v top >/dev/null 2>&1; then
        top -b -n 1 -m 20 2>/dev/null | head -n 28
    else
        ps -eo pid,uid,pcpu,rss,args 2>/dev/null | sort -k3 -nr | head -n 21
    fi
    echo "--- Top 45 内存占用进程 (RSS 降序) ---"
    ps -eo pid,uid,rss,args 2>/dev/null | sort -k3 -nr | head -n 45
    echo "--- dumpsys meminfo (Top PSS + 尾部物理内存总账) ---"
    _mi_tmp="/dev/.ballast_probe_mi.$$"
    if dumpsys meminfo 2>/dev/null > "$_mi_tmp"; then
        awk '/Total PSS by process:/,/^$/' "$_mi_tmp" | head -n 45
        echo "--- dumpsys meminfo 尾部总账 (Total/Free/Used/Lost/ZRAM) ---"
        grep -E '^(Total RAM:| Free RAM:| Used RAM:| Lost RAM:|     ZRAM:|   Tuning:)' "$_mi_tmp" | head -n 20
        rm -f "$_mi_tmp" 2>/dev/null
    else
        rm -f "$_mi_tmp" 2>/dev/null
        echo "(dumpsys meminfo unavailable)"
    fi

    sec "8. 系统厂商包名与穿戴/输入法/桌面/截图/侧边栏/推送清单"
    echo "--- 穿戴/健康/输入法/桌面/截图/录屏/壁纸/游戏/侧边栏/推送/AI 相关包名 ---"
    (pm list packages -u 2>/dev/null || awk '{print "package:"$1}' /data/system/packages.list 2>/dev/null) \
        | grep -iE 'launcher|home|keyboard|ime|input|health|wear|watch|band|accessory|mydevices|sidebar|game|voice|speech|breeno|xiaoai|jovi|yoyo|bixby|copilot|push|recents|upslide|floating|multiwindow|powersaving|secure|pem|island|screenshot|screenrecorder|smartshot|wallpaper|uxdesign|exservice|pantanal|metis|deepthinker|sceneservice' \
        | sort | head -n 180
    echo "--- 厂商系统预装包名 (前 400 条，含 bbk/vivo/iqoo 全量) ---"
    (pm list packages -s 2>/dev/null || awk '{print "package:"$1}' /data/system/packages.list 2>/dev/null) \
        | grep -iE 'oplus|heytap|coloros|oppo|oneplus|realme|miui|xiaomi|vivo|iqoo|bbk|honor|hihonor|huawei|samsung|sec\.|meizu|flyme|zui|nubia|zte|nothing' \
        | sort | head -n 400

    sec "9. 后台内存显示 Settings 键与通知栏通道检测"
    echo "--- system (mem/ram/recent/task) ---"
    _settings_list system | grep -iE '(mem|ram|recent|memory_info|show_mem|task_mem)' | grep -vE 'white_list|whitelist|wallpapers_inuse' | head -n 50
    echo "--- secure (mem/ram/recent/task) ---"
    _settings_list secure | grep -iE '(mem|ram|recent|memory_info|show_mem|task_mem)' | grep -vE 'white_list|whitelist|wallpapers_inuse|no_frozen' | head -n 50
    echo "--- global (mem/ram/recent/task) ---"
    _settings_list global | grep -iE '(mem|ram|recent|memory_info|show_mem|task_mem)' | grep -vE 'white_list|whitelist|wallpapers_inuse' | head -n 50
    echo "--- cmd notification list 能力测试 ---"
    if cmd notification list >/dev/null 2>&1; then
        echo "cmd notification list (uid 0): OK ($(cmd notification list 2>/dev/null | wc -l) active)"
    elif su 2000 -c "cmd notification list" >/dev/null 2>&1; then
        echo "cmd notification list (uid 2000): OK ($(su 2000 -c 'cmd notification list' 2>/dev/null | wc -l) active)"
    else
        echo "cmd notification list: UNAVAILABLE"
    fi

    sec "10. Ballast 运行态、已装模块与挂载冲突排查"
    echo "--- ballast_state (/data/adb 或 /dev 回退) ---"
    if [ -r /data/adb/ballast_state ]; then
        cat /data/adb/ballast_state 2>/dev/null
    elif [ -r /dev/.ballast_state ]; then
        echo "(source: /dev/.ballast_state)"
        cat /dev/.ballast_state 2>/dev/null
    else
        echo "(absent)"
    fi
    echo "--- Ballast / LSPosed / 常见冲突守护进程 ---"
    ps -eo pid,uid,rss,args 2>/dev/null | grep -iE 'ballast|lspd|scene|vtools|memkiller|freezer|tombstone|zram' | grep -v grep | head -n 25
    echo "--- 已安装 Root 模块列表 (/data/adb/modules) ---"
    if [ -d /data/adb/modules ]; then
        for _md in /data/adb/modules/*; do
            [ -d "$_md" ] || continue
            _mid=$(basename "$_md")
            _mver=$(sed -n 's/^version=//p' "$_md/module.prop" 2>/dev/null | head -n 1)
            _mdis=""
            [ -f "$_md/disable" ] && _mdis=" [DISABLED]"
            echo "  ${_mid} (${_mver:-unknown})${_mdis}"
        done
    else
        echo "  (/data/adb/modules 不存在，可能为纯临时 Root)"
    fi
    echo "--- 关键系统配置 bind mount 检测 (elsa / my_stock / product) ---"
    grep -E 'sys_elsa_config_list|my_stock/etc/extension|init\.oplus\.nandswap' /proc/self/mountinfo 2>/dev/null | head -n 15 || true

    sec "扫描完成"
} > "$OUT_FILE" 2>&1

chmod 0644 "$OUT_FILE" 2>/dev/null
_sz=$(wc -c < "$OUT_FILE" 2>/dev/null || echo 0)
echo "✔ 适配信息扫描完成！"
echo "- 输出文件: $OUT_FILE"
echo "- 文件大小: ${_sz} 字节"
