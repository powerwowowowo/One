#!/system/bin/sh
# Ballast 双引擎无损内存清理与 ZRAM 压缩回写脚本 (8G/12G/16G 三合一四系统通用版，适配 Android 12~18)
# 模式:
#   clear / broom      : 模式①「轻量缓存清理」—— sync + drop_caches(3) + compact_memory(1)
#   compact            : 模式②「无损深度压缩/回写」—— ZRAM writeback + 厂商 memcg 匿名页换出 + /proc/$pid/reclaim(anon)
#   screenoff          : 熄屏静默整合模式 —— 仅执行 ZRAM 闲置块回写 + 物理内存碎片规整 (不刷 drop_caches、不触发水位挤压)
#   deep_idle          : 模式③「深度空载整理」—— 熄屏/长时间空闲时激进回收：
#                          drop_caches=2 + compact_memory*2 + ZRAM深度回写(1GB/60min) +
#                          memcg 90%换出 + 进程级reclaim + MGLRU min_ttl_ms=100ms +
#                          watermark_scale_factor=5 + dirty_bg=3%/dirty=8% + KSM扫描
#   restore            : 模式④「参数还原」—— 将 deep_idle 修改的参数恢复默认值
#
# 用法示例:
#   su -c sh /data/adb/modules/ksu_sys_mem_opt/ram_compact.sh deep_idle   # 熄屏/空闲时运行
#   su -c sh /data/adb/modules/ksu_sys_mem_opt/ram_compact.sh restore     # 唤醒/恢复活跃时运行
#   可结合 tombstone_daemon.sh 在熄屏/亮屏自动触发

MODE="${1:-both}"
LEVEL="${2:-2}"
LOCK_DIR="/dev/.ballast_compact.lock"
MODDIR=${0%/*}
NATIVE_BIN="$MODDIR/bin/ballast_daemon"
chmod 0755 "$NATIVE_BIN" 2>/dev/null

# 读取配置 (用于 deep_idle 模式参数)
CONF="/data/adb/ksu_mem_opt.conf"
[ -f "$CONF" ] && . "$CONF" 2>/dev/null
ENABLE_KSM="${ENABLE_KSM:-1}"
KSM_SLEEP_MS="${KSM_SLEEP_MS:-100}"
KSM_PAGES_TO_SCAN="${KSM_PAGES_TO_SCAN:-1000}"

# v7.2.16 无损增效器：严禁 am kill-all 杀后台！C 引擎已持锁且带 ZRAM 饱和熔断完成 memcg 换出与 zram0/compact，此处仅补充温和图形缓存释放与欢太健康闲置清理
lossless_trim_and_zram_compact() {
    local mode_tag="${1:-both}"
    if [ "$mode_tag" != "screenoff" ] && [ "$mode_tag" != "clear" ] && [ "$mode_tag" != "broom" ] && [ "$mode_tag" != "1" ]; then
        # 仅向系统底座与桌面发送温和 BACKGROUND (40) 归还闲置图形纹理池，绝不调用 am kill-all 杀后台进程！
        for _cp in system_server com.android.systemui com.oplus.launcher com.miui.home com.android.launcher com.meizu.flyme.launcher com.bbk.launcher2 com.oplus.keyboard com.sohu.inputmethod.sogouoem com.sohu.inputmethod.sogou.meizu com.sohu.inputmethod.sogou.vivo com.vivo.ai.ime.nex com.baidu.input_vivo com.tencent.mm; do
            am send-trim-memory "$_cp" BACKGROUND >/dev/null 2>&1
        done
        # v6.4.3: 温和清理闲置的欢太健康 :once 与已退后台缓存主进程（永远保留 :transport 与 :SportDaemonService 保手表）
        for _hp in $(pidof com.heytap.health:once 2>/dev/null); do
            _hadj=$(cat "/proc/$_hp/oom_score_adj" 2>/dev/null)
            [ "${_hadj:-0}" -gt 200 ] 2>/dev/null && kill -15 "$_hp" 2>/dev/null
        done
        for _hp in $(pidof com.heytap.health 2>/dev/null); do
            _hadj=$(cat "/proc/$_hp/oom_score_adj" 2>/dev/null)
            [ "${_hadj:-0}" -gt 200 ] 2>/dev/null && kill -15 "$_hp" 2>/dev/null
        done
        # v7.2.21: ZRAM 未饱和时恢复根 Cgroup 75% 冷匿名页压出 + zram0/compact 物理页紧缩，拉高空载物理可用内存
        local _z_sat=0
        if [ -r /sys/block/zram0/mm_stat ]; then
            _z_sat=$(awk '{ orig=$1+0; compr=$3+0; lim=$4+0; print (lim > 0 && compr >= (lim * 0.90)) ? 1 : 0; exit }' /sys/block/zram0/mm_stat 2>/dev/null)
        fi
        if [ "${_z_sat:-0}" = "0" ]; then
            for _mr in /sys/fs/cgroup /dev/memcg; do
                for _mact in force_swapout_percent force_shrink_anon_percent; do
                    [ -w "${_mr}/memory.${_mact}" ] && echo 75 > "${_mr}/memory.${_mact}" 2>/dev/null
                done
            done
        fi
        echo "  ✓ 已完成系统底座温和图形缓存释放 + 根 Cgroup 冷匿名页压出"
    fi
    if [ -w /sys/block/zram0/compact ]; then
        echo 1 > /sys/block/zram0/compact 2>/dev/null
        [ "$mode_tag" != "screenoff" ] && echo "  ✓ 已触发 zram0 zsmalloc 物理页紧缩 (无损归还压缩池碎片内存)"
    fi
}

if [ -x "$NATIVE_BIN" ] && "$NATIVE_BIN" --selftest >/dev/null 2>&1; then
    "$NATIVE_BIN" "$MODE" "$LEVEL"
    lossless_trim_and_zram_compact "$MODE"
    exit 0
fi

# ─────────────────────────────────────────────────────────────
# 引擎 ①：轻量缓存清理与碎片规整
# ─────────────────────────────────────────────────────────────
ram_broom_clear() {
    echo ">>> [引擎① 轻量清理] 正在同步脏页、释放内核可回收缓存并规整内存碎片..."
    sync
    if [ -w /proc/sys/vm/drop_caches ]; then
        echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
        echo "  ✓ 已释放干净 PageCache / dentry / inode 缓存 (drop_caches=3)"
    fi
    if [ -w /proc/sys/vm/compact_memory ]; then
        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
        echo "  ✓ 已触发物理内存碎片规整 (compact_memory=1)"
    fi
}

# ─────────────────────────────────────────────────────────────
# 引擎 ②：无损内存冷页压缩与 ZRAM 闲置回写（不销毁后台 Activity 页面状态）
# ─────────────────────────────────────────────────────────────
ram_zram_writeback() {
    local mode_tag="${1:-normal}" wb_done=0
    if ! grep -q zram0 /proc/swaps 2>/dev/null; then
        return 0
    fi

    # A. 标准内核 /sys/block/zram0/writeback 通道 (兼容 ColorOS hybridswap_loop_device 与 小米 backing_dev，单次限额 512MB)
    local blk=""
    if [ -f /sys/block/zram0/hybridswap_loop_device ]; then
        blk=$(cat /sys/block/zram0/hybridswap_loop_device 2>/dev/null)
    elif [ -f /sys/block/zram0/backing_dev ]; then
        blk=$(cat /sys/block/zram0/backing_dev 2>/dev/null)
    fi

    blk=$(printf '%s' "$blk" | tr -d '() \t\r\n')
    if [ -n "$blk" ] && [ "$blk" != "none" ] && [ "$blk" != "chp" ] && [ -f /sys/block/zram0/writeback ]; then
        chmod 0664 /sys/block/zram0/idle /sys/block/zram0/writeback 2>/dev/null
        if [ -f /sys/block/zram0/writeback_limit_enable ]; then
            echo 1 > /sys/block/zram0/writeback_limit_enable 2>/dev/null
            echo $((512 * 1024 / 4)) > /sys/block/zram0/writeback_limit 2>/dev/null
        fi
        # 优先按真实闲置秒数 (1800s=30分钟) 标记真正冷页，绝不在回写前粗暴执行 echo all > zram0/idle 把热页当作冷页刷入闪存；
        # 先回写上一周期存活至今的真实冷页与不可压缩页，最后再做下一周期的老化标记。
        echo 1800 > /sys/block/zram0/idle 2>/dev/null
        for t in incompressible huge_idle idle; do
            echo "$t" > /sys/block/zram0/writeback 2>/dev/null && wb_done=1
        done
        echo all > /sys/block/zram0/idle 2>/dev/null
        [ "$wb_done" -eq 1 ] && echo "  ✓ 已触发 zram0 块设备冷页回写 (上限 512MB)"
    fi

    [ "$mode_tag" = "screenoff" ] && return $wb_done

    # B. 厂商 memcg 匿名页换出节点（按实际存在节点探测，兼容 ColorOS /sys/fs/cgroup 与 Flyme /dev/memcg 混合拓扑）
    local memcg_root=""
    for d in /sys/fs/cgroup /dev/memcg /sys/fs/cgroup/memory; do
        if [ -f "$d/memory.force_swapout_percent" ] || [ -f "$d/memory.force_swapout" ] || [ -f "$d/memory.force_reclaim_zram" ]; then
            memcg_root="$d"
            break
        fi
    done

    if [ -n "$memcg_root" ]; then
        local actions=""
        if [ -f "$memcg_root/memory.force_swapout_percent" ]; then
            actions="force_swapout_percent force_shrink_anon_percent"
        elif [ -f "$memcg_root/memory.force_swapout" ]; then
            actions="force_swapout force_shrink_anon"
        elif [ -f "$memcg_root/memory.force_reclaim_zram" ]; then
            actions="force_reclaim_zram force_reclaim_anon"
        fi

        if [ -n "$actions" ]; then
            if [ -d "$memcg_root/apps/in_active_bg" ]; then
                for act in $actions; do
                    local v=1
                    case "$act" in *percent) v=60 ;; esac
                    [ -w "$memcg_root/apps/in_active_bg/memory.$act" ] && echo "$v" > "$memcg_root/apps/in_active_bg/memory.$act" 2>/dev/null
                    [ "$act" = "force_reclaim_zram" ] && [ -w "$memcg_root/apps/memory.$act" ] && echo "$v" > "$memcg_root/apps/memory.$act" 2>/dev/null
                done
                wb_done=1
                echo "  ✓ 已触发 memcg 后台冷匿名页温和换入 ZRAM ($memcg_root/apps/in_active_bg)"
            else
                for act in $actions; do
                    local v=1
                    case "$act" in *percent) v=60 ;; esac
                    [ -w "$memcg_root/memory.$act" ] && echo "$v" > "$memcg_root/memory.$act" 2>/dev/null
                    for sub in "$memcg_root"/apps "$memcg_root"/bg; do
                        [ -d "$sub" ] || continue
                        [ -w "$sub/memory.$act" ] && echo "$v" > "$sub/memory.$act" 2>/dev/null
                    done
                done
                wb_done=1
                echo "  ✓ 已触发 memcg 后台冷匿名页温和换入 ZRAM ($memcg_root)"
            fi
        fi
    fi
    return $wb_done
}

# 2.2 GKI 进程级无损冷匿名页回收（同时覆盖 ColorOS 与 小米澎湃OS 系统核心底座，仅回收 adj > 200 进程，100% 保留后台页面与前台服务状态）
ram_force_reclaim() {
    local reclaimed_cnt=0 pid_dir pid adj uid _k _u _rest
    for pid_dir in /proc/[0-9]*; do
        pid=${pid_dir#/proc/}
        [ -r "$pid_dir/oom_score_adj" ] || continue
        adj=""
        read -r adj < "$pid_dir/oom_score_adj" 2>/dev/null || continue
        [ -n "$adj" ] && [ "$adj" -gt 200 ] 2>/dev/null || continue
        uid=""
        while read -r _k _u _rest; do
            [ "$_k" = "Uid:" ] && { uid="$_u"; break; }
        done < "$pid_dir/status" 2>/dev/null
        [ "${uid:-0}" -ge 10000 ] || continue
        _pname=""
        _pname=$(tr '\0' ' ' < "$pid_dir/cmdline" 2>/dev/null)
        _pname=${_pname%%[[:space:]]*}
        case "$_pname" in
            com.fcpower|com.fcpower:*|*:MSF*|*:push*|*:jdpush*|*:channel*|*:ipc*|*:daemon*|*:support*|*:account*) continue ;;
        esac
        if [ -w "$pid_dir/reclaim" ]; then
            echo "anon" > "$pid_dir/reclaim" 2>/dev/null && reclaimed_cnt=$((reclaimed_cnt + 1))
        fi
    done

    # 四系统核心底座温和冷匿名页回收 (pidof自动跳过非本机进程)
    for core_proc in system_server com.android.systemui com.miui.home miui.systemui.plugin com.miui.securitycenter com.miui.securitycenter.remote com.miui.powerkeeper com.xiaomi.xmsf com.xiaomi.xmsf:services com.xiaomi.finddevice com.xiaomi.aicr com.xiaomi.aicr:cognitionService com.miui.miwallpaper com.xiaomi.phone com.android.launcher com.oplus.launcher com.oplus.athena com.oplus.subsys com.android.phone com.oplus.obrain com.oplus.persist.multimedia com.oplus.midas com.meizu.flyme.launcher com.flyme.systemuitools com.flyme.systemuiex com.meizu.safe com.meizu.battery com.meizu.alphame com.meizu.media.gallery com.meizu.voiceassistant com.bbk.launcher2 com.vivo.systemuiplugin com.vivo.upslide com.sohu.inputmethod.sogou.vivo com.vivo.ai.ime.nex com.vivo.globalsearch com.vivo.hiboard com.vivo.assistant com.vivo.aiengine com.vivo.dis com.iqoo.powersaving com.vivo.pushservice com.vivo.smartanswer com.bbk.appstore com.vivo.sdkplugin zygote zygote_secondary zygote64; do
        for cpid in $(pidof "$core_proc" 2>/dev/null); do
            if [ -w "/proc/$cpid/reclaim" ]; then
                echo "anon" > "/proc/$cpid/reclaim" 2>/dev/null && reclaimed_cnt=$((reclaimed_cnt + 1))
            fi
        done
    done
    echo "  ✓ 已无损将 ${reclaimed_cnt} 个后台与四系统核心进程的冷匿名页压入 ZRAM (后台页面完整保留)"
}

ram_compact_run() {
    local mode_tag="${1:-normal}"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        local _lm _nw
        _lm=$(stat -c %Y "$LOCK_DIR" 2>/dev/null)
        _nw=$(date +%s 2>/dev/null)
        if [ -n "$_lm" ] && [ -n "$_nw" ] && [ $((_nw - _lm)) -ge 120 ] 2>/dev/null; then
            rmdir "$LOCK_DIR" 2>/dev/null
            mkdir "$LOCK_DIR" 2>/dev/null || { echo "  ! 已有内存压缩任务正在执行，跳过重复调用"; return 0; }
        else
            echo "  ! 已有内存压缩任务正在执行，跳过重复调用"
            return 0
        fi
    fi
    trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT INT TERM

    echo ">>> [引擎② 无损压缩/回写] 正在执行 ZRAM 闲置回写与冷匿名页换出..."
    ram_zram_writeback "$mode_tag"
    [ "$mode_tag" != "screenoff" ] && ram_force_reclaim
    [ -w /sys/block/zram0/compact ] && echo 1 > /sys/block/zram0/compact 2>/dev/null
    if [ -w /proc/sys/vm/compact_memory ]; then
        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
    fi

    rmdir "$LOCK_DIR" 2>/dev/null
    trap - EXIT INT TERM
}

# ─────────────────────────────────────────────────────────────
# 空载/熄屏深度整理：最大化可用物理内存
# ─────────────────────────────────────────────────────────────
ram_deep_idle() {
    local mode_tag="deep_idle"
    echo ">>> [引擎③ 深度空载整理] 正在激进回收以最大化可用物理内存..."

    # 1) 同步脏页到存储，防止丢数据
    sync

    # 2) 释放可回收缓存 (drop_caches=1 仅清 PageCache，保留 inode/dentry)
    if [ -w /proc/sys/vm/drop_caches ]; then
        echo 1 > /proc/sys/vm/drop_caches 2>/dev/null
        echo "  ✓ 已释放 PageCache (drop_caches=1，保留 inode/dentry 避免再次打开文件慢)"
    fi

    # 3) 物理内存碎片规整 (紧缩内存，产生更大连续块)
    if [ -w /proc/sys/vm/compact_memory ]; then
        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
        echo "  ✓ 已触发物理内存碎片规整 (compact_memory=1)"
    fi

    # 4) ZRAM 深度回写：更长的 idle 时间标记，更大的回写限额
    if grep -q zram0 /proc/swaps 2>/dev/null; then
        local blk=""
        if [ -f /sys/block/zram0/hybridswap_loop_device ]; then
            blk=$(cat /sys/block/zram0/hybridswap_loop_device 2>/dev/null)
        elif [ -f /sys/block/zram0/backing_dev ]; then
            blk=$(cat /sys/block/zram0/backing_dev 2>/dev/null)
        fi
        blk=$(printf '%s' "$blk" | tr -d '() \t\r\n')
        if [ -n "$blk" ] && [ "$blk" != "none" ] && [ "$blk" != "chp" ] && [ -f /sys/block/zram0/writeback ]; then
            chmod 0664 /sys/block/zram0/idle /sys/block/zram0/writeback 2>/dev/null
            if [ -f /sys/block/zram0/writeback_limit_enable ]; then
                echo 1 > /sys/block/zram0/writeback_limit_enable 2>/dev/null
                # deep_idle 时放宽到 1GB
                echo $((1024 * 1024 / 4)) > /sys/block/zram0/writeback_limit 2>/dev/null
            fi
            # 3600s=60分钟：只回写真正长期未访问的冷页
            echo 3600 > /sys/block/zram0/idle 2>/dev/null
            local wb_done=0
            for t in incompressible huge_idle idle; do
                echo "$t" > /sys/block/zram0/writeback 2>/dev/null && wb_done=1
            done
            echo all > /sys/block/zram0/idle 2>/dev/null
            [ "$wb_done" -eq 1 ] && echo "  ✓ 已触发 zram0 深度冷页回写 (上限 1GB，冷却 60min)"
        fi
        # ZRAM 内部碎片整理
        [ -w /sys/block/zram0/compact ] && echo 1 > /sys/block/zram0/compact 2>/dev/null
    fi

    # 5) 厂商 memcg 激进冷页换出
    local memcg_root=""
    for d in /sys/fs/cgroup /dev/memcg /sys/fs/cgroup/memory; do
        if [ -f "$d/memory.force_swapout_percent" ] || [ -f "$d/memory.force_swapout" ] || [ -f "$d/memory.force_reclaim_zram" ]; then
            memcg_root="$d"
            break
        fi
    done
    if [ -n "$memcg_root" ]; then
        local actions=""
        if [ -f "$memcg_root/memory.force_swapout_percent" ]; then
            actions="force_swapout_percent force_shrink_anon_percent"
        elif [ -f "$memcg_root/memory.force_swapout" ]; then
            actions="force_swapout force_shrink_anon"
        elif [ -f "$memcg_root/memory.force_reclaim_zram" ]; then
            actions="force_reclaim_zram force_reclaim_anon"
        fi
        if [ -n "$actions" ]; then
            for act in $actions; do
                local v=1
                case "$act" in *percent) v=90 ;; esac  # deep_idle 用 90%
                [ -w "$memcg_root/memory.$act" ] && echo "$v" > "$memcg_root/memory.$act" 2>/dev/null
                for sub in "$memcg_root"/apps "$memcg_root"/bg "$memcg_root"/apps/in_active_bg; do
                    [ -d "$sub" ] || continue
                    [ -w "$sub/memory.$act" ] && echo "$v" > "$sub/memory.$act" 2>/dev/null
                done
            done
            echo "  ✓ 已触发 memcg 激进冷匿名页换入 ZRAM (90%)"
        fi
    fi

    # 6) 进程级 /proc/$pid/reclaim (anon) - 仅针对 adj > 200 的纯后台进程
    local reclaimed_cnt=0 pid_dir pid adj uid _k _u _rest
    for pid_dir in /proc/[0-9]*; do
        pid=${pid_dir#/proc/}
        [ -r "$pid_dir/oom_score_adj" ] || continue
        adj=""
        read -r adj < "$pid_dir/oom_score_adj" 2>/dev/null || continue
        [ -n "$adj" ] && [ "$adj" -gt 200 ] 2>/dev/null || continue
        uid=""
        while read -r _k _u _rest; do
            [ "$_k" = "Uid:" ] && { uid="$_u"; break; }
        done < "$pid_dir/status" 2>/dev/null
        [ "${uid:-0}" -ge 10000 ] || continue
        _pname=""
        _pname=$(tr '\0' ' ' < "$pid_dir/cmdline" 2>/dev/null)
        _pname=${_pname%%[[:space:]]*}
        case "$_pname" in
            com.fcpower|com.fcpower:*|*:MSF*|*:push*|*:jdpush*|*:channel*|*:ipc*|*:daemon*|*:support*|*:account*) continue ;;
        esac
        if [ -w "$pid_dir/reclaim" ]; then
            echo "anon" > "$pid_dir/reclaim" 2>/dev/null && reclaimed_cnt=$((reclaimed_cnt + 1))
        fi
    done
    [ "$reclaimed_cnt" -gt 0 ] && echo "  ✓ 已无损将 ${reclaimed_cnt} 个纯后台进程冷匿名页压入 ZRAM"

    # 7) MGLRU 加速回收 (缩短 min_ttl_ms，让冷页更快被回收)
    if [ -w /sys/kernel/mm/lru_gen/min_ttl_ms ]; then
        echo 100 > /sys/kernel/mm/lru_gen/min_ttl_ms 2>/dev/null
        echo "  ✓ MGLRU min_ttl_ms 调低至 100ms (加速冷页识别)"
    fi
    if [ -w /sys/kernel/mm/lru_gen/enabled ]; then
        # 确保 MGLRU 启用 (0x0003 = anon + file)
        echo 3 > /sys/kernel/mm/lru_gen/enabled 2>/dev/null
    fi

    # 8) 降低 watermark_scale_factor (允许更多内存用于应用，保留更少预留)
    if [ -w /proc/sys/vm/watermark_scale_factor ]; then
        echo 5 > /proc/sys/vm/watermark_scale_factor 2>/dev/null  # 默认 10 -> 5 (0.1% -> 0.05%)
        echo "  ✓ watermark_scale_factor 降至 5 (减少预留内存，提升可用内存)"
    fi

    # 9) 降低 dirty_ratio / dirty_background_ratio (更激进写回脏页)
    if [ -w /proc/sys/vm/dirty_background_ratio ]; then
        echo 3 > /proc/sys/vm/dirty_background_ratio 2>/dev/null  # 默认 10 -> 3
    fi
    if [ -w /proc/sys/vm/dirty_ratio ]; then
        echo 8 > /proc/sys/vm/dirty_ratio 2>/dev/null  # 默认 20 -> 8
    fi
    if [ -w /proc/sys/vm/dirty_expire_centisecs ]; then
        echo 1500 > /proc/sys/vm/dirty_expire_centisecs 2>/dev/null  # 15秒 -> 更快过期
    fi
    if [ -w /proc/sys/vm/dirty_writeback_centisecs ]; then
        echo 500 > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null  # 5秒一次写回
    fi
    echo "  ✓ 脏页比例降级 (dirty_bg=3%, dirty=8%) + 写回间隔加速"

    # 10) KSM 内核同页合并 (去重匿名页，省 5-15% 内存)
    if [ "$ENABLE_KSM" = "1" ] && [ -d /sys/kernel/mm/ksm ]; then
        if [ -w /sys/kernel/mm/ksm/run ]; then
            echo 1 > /sys/kernel/mm/ksm/run 2>/dev/null
            [ -w /sys/kernel/mm/ksm/sleep_millisecs ] && echo "$KSM_SLEEP_MS" > /sys/kernel/mm/ksm/sleep_millisecs 2>/dev/null
            [ -w /sys/kernel/mm/ksm/pages_to_scan ] && echo "$KSM_PAGES_TO_SCAN" > /sys/kernel/mm/ksm/pages_to_scan 2>/dev/null
            echo "  ✓ KSM 已启用 (sleep_ms=$KSM_SLEEP_MS, pages_to_scan=$KSM_PAGES_TO_SCAN)"
        fi
    fi

    # 11) 最后再次规整内存碎片
    if [ -w /proc/sys/vm/compact_memory ]; then
        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
    fi

    echo "  ✓ 深度空载整理完成 (建议熄屏或长时间空闲时运行)"
}

# ─────────────────────────────────────────────────────────────
# 恢复默认参数 (从 deep_idle 返回正常模式)
# ─────────────────────────────────────────────────────────────
ram_restore_defaults() {
    echo ">>> [恢复默认] 正在还原内存管理参数..."

    # MGLRU 恢复
    if [ -w /sys/kernel/mm/lru_gen/min_ttl_ms ]; then
        echo 1000 > /sys/kernel/mm/lru_gen/min_ttl_ms 2>/dev/null
    fi

    # Watermark 恢复
    if [ -w /proc/sys/vm/watermark_scale_factor ]; then
        echo 10 > /proc/sys/vm/watermark_scale_factor 2>/dev/null
    fi

    # Dirty ratio 恢复
    if [ -w /proc/sys/vm/dirty_background_ratio ]; then
        echo 10 > /proc/sys/vm/dirty_background_ratio 2>/dev/null
    fi
    if [ -w /proc/sys/vm/dirty_ratio ]; then
        echo 20 > /proc/sys/vm/dirty_ratio 2>/dev/null
    fi
    if [ -w /proc/sys/vm/dirty_expire_centisecs ]; then
        echo 3000 > /proc/sys/vm/dirty_expire_centisecs 2>/dev/null
    fi
    if [ -w /proc/sys/vm/dirty_writeback_centisecs ]; then
        echo 3000 > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null
    fi

    # KSM 停止 (可选，通常建议保持开启)
    # if [ -w /sys/kernel/mm/ksm/run ]; then
    #     echo 0 > /sys/kernel/mm/ksm/run 2>/dev/null
    # fi

    echo "  ✓ 已恢复默认内存管理参数"
}

case "$MODE" in
    clear|broom|1)
        ram_broom_clear
        ;;
    screenoff)
        ram_compact_run "screenoff"
        ;;
    compact|reclaim|2)
        ram_compact_run "normal"
        ;;
    deep_idle|3)
        ram_deep_idle
        ;;
    restore|reset)
        ram_restore_defaults
        ;;
    both|all|*)
        ram_broom_clear
        ram_compact_run "normal"
        ;;
esac
