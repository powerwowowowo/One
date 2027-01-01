#!/system/bin/sh
export PATH="/data/adb/ap/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"
# Ballast (压舱石 8G/12G/16G 三合一通用版 v7.2.36-Tier3Push-SweetSpot) - 双引擎内存清理与执行页音量键自选水位档位
MODDIR=${0%/*}
ACTION_MODE="$1"
ACTION_ARG2="$2"
CONF="/data/adb/ksu_mem_opt.conf"

read_mem_snap() {
    _mf=0; _ma=0; _st=0; _sf=0; _mt=0
    while read -r _k _v _; do
        case "$_k" in
            MemTotal:)     _mt="$_v" ;;
            MemFree:)      _mf="$_v" ;;
            MemAvailable:) _ma="$_v" ;;
            SwapTotal:)    _st="$_v" ;;
            SwapFree:)     _sf="$_v"; break ;;
        esac
    done < /proc/meminfo 2>/dev/null
    printf '%s %s %s %s %s' "$_ma" "$_mf" "$_st" "$_sf" "$_mt"
}

set -- $(read_mem_snap)
RAM_BEFORE="${1:-0}"; FREE_BEFORE="${2:-0}"; SWAP_TOTAL="${3:-0}"; SWAP_FREE_BEFORE="${4:-0}"; MEM_TOTAL_KB="${5:-0}"
ZRAM_USED_BEFORE=$(( (SWAP_TOTAL - SWAP_FREE_BEFORE) / 1024 ))

CUR_PMODE="auto"
if [ -r "$CONF" ]; then
    _cp=$(sed -n 's/^PRESSURE_MODE=["'\'']*\([a-zA-Z0-9]*\)["'\'']*/\1/p' "$CONF" 2>/dev/null | head -n 1)
    [ -n "$_cp" ] && CUR_PMODE="$_cp"
fi

_pmode_label() {
    case "$1" in
        relaxed|0)  echo "宽松节能档 (回收75% · 最流畅/宽软笼)" ;;
        balanced|1) echo "平衡黄金档 (回收85% · 日常均衡推荐)" ;;
        tight|2)    echo "高压保前台档 (回收90% · 重度/大游戏强压)" ;;
        *)          echo "自动自适应 (按可用水位自动切换三档)" ;;
    esac
}

echo "=========================================="
echo "  Ballast 8G/12G/16G 三合一控制与清理页"
echo "  当前水位策略: $(_pmode_label "$CUR_PMODE")"
echo "=========================================="

_IS_TR=0
if grep -q '^TEMP_ROOT=1$' /data/adb/ballast_state 2>/dev/null || \
   grep -q '^TEMP_ROOT=1$' /dev/.ballast_state 2>/dev/null || \
   pgrep -f "ballast_daemon.*--temp-root" >/dev/null 2>&1; then
    _IS_TR=1
fi

_act_vol_debounce() {
    sleep 0.18 2>/dev/null || usleep 180000 2>/dev/null || :
}

# 返回值: 0=音量+, 1=音量-, 2=超时或非交互环境
wait_action_vol_key() {
    _tsec="${1:-5}"
    [ "${BALLAST_NONINTERACTIVE:-0}" = "1" ] && return 2
    command -v getevent >/dev/null 2>&1 || return 2
    command -v timeout >/dev/null 2>&1 || return 2
    _vdevs=$(getevent -lp 2>/dev/null | awk '
        /^add device / { if (hit && dev != "") print dev; dev = $NF; in_key = 0; hit = 0; next }
        /KEY \(0001\):/ { in_key = 1 }
        /(ABS|REL|SW|MSC|LED|SND|REP|FF|SYN)[[:space:]]+\(|input props:/ { in_key = 0 }
        in_key && /(^|[[:space:]])(KEY_VOLUMEUP|KEY_VOLUMEDOWN|0072|0073)([[:space:]]|\*|$)/ { hit = 1 }
        END { if (hit && dev != "") print dev }
    ')
    _vcnt=0; _vd1=""
    for _d in $_vdevs; do _vcnt=$((_vcnt + 1)); [ -z "$_vd1" ] && _vd1="$_d"; done
    _end=$(( $(date +%s 2>/dev/null || echo 0) + _tsec ))
    if [ "$_vcnt" -eq 1 ]; then
        while :; do
            _rem=$(( _end - $(date +%s 2>/dev/null || echo 0) ))
            [ "$_rem" -le 0 ] && return 2
            _ev=$(timeout "$_rem" getevent -qlc 1 "$_vd1" 2>/dev/null) || return 2
            case "$_ev" in
                *KEY_VOLUMEUP*DOWN*|*"0001 0073 00000001"*)   _act_vol_debounce; return 0 ;;
                *KEY_VOLUMEDOWN*DOWN*|*"0001 0072 00000001"*) _act_vol_debounce; return 1 ;;
            esac
        done
    elif [ "$_vcnt" -ge 2 ]; then
        _evdir="/dev/.ballast_act_key_$$"
        rm -rf "$_evdir" 2>/dev/null
        mkdir -p "$_evdir" 2>/dev/null || return 2
        _idx=0
        _spids=""
        for _vd in $_vdevs; do
            _idx=$((_idx + 1))
            (
                while :; do
                    _rem2=$(( _end - $(date +%s 2>/dev/null || echo 0) ))
                    [ "$_rem2" -le 0 ] && exit 0
                    timeout "$_rem2" getevent -qlc 1 "$_vd" > "$_evdir/out_${_idx}" 2>/dev/null &
                    _gp=$!
                    echo "$_gp" > "$_evdir/pid_${_idx}" 2>/dev/null
                    wait "$_gp" 2>/dev/null || exit 0
                    read -r _ev < "$_evdir/out_${_idx}" 2>/dev/null || exit 0
                    case "$_ev" in
                        *KEY_VOLUMEUP*DOWN*|*"0001 0073 00000001"*)   echo "UP" > "$_evdir/res"; exit 0 ;;
                        *KEY_VOLUMEDOWN*DOWN*|*"0001 0072 00000001"*) echo "DOWN" > "$_evdir/res"; exit 0 ;;
                    esac
                done
            ) &
            _spids="$_spids $!"
        done
        _res=""
        while :; do
            if [ -s "$_evdir/res" ]; then
                read -r _res < "$_evdir/res" 2>/dev/null
                break
            fi
            [ "$(date +%s 2>/dev/null || echo 0)" -ge "$_end" ] && break
            sleep 0.1 2>/dev/null || usleep 100000 2>/dev/null || sleep 1
        done
        for _pf in "$_evdir"/pid_*; do
            [ -r "$_pf" ] && { read -r _kp < "$_pf" 2>/dev/null; [ -n "$_kp" ] && { pkill -9 -P "$_kp" >/dev/null 2>&1; kill -9 "$_kp" >/dev/null 2>&1; }; }
        done
        for _sp in $_spids; do
            pkill -9 -P "$_sp" >/dev/null 2>&1
            kill -9 "$_sp" >/dev/null 2>&1
        done
        wait >/dev/null 2>&1
        rm -rf "$_evdir" 2>/dev/null
        case "$_res" in
            UP)   _act_vol_debounce; return 0 ;;
            DOWN) _act_vol_debounce; return 1 ;;
            *)    return 2 ;;
        esac
    else
        _skip=0
        while [ "$_skip" -lt 48 ]; do
            _rem=$(( _end - $(date +%s 2>/dev/null || echo 0) ))
            [ "$_rem" -le 0 ] && return 2
            _ev=$(timeout "$_rem" getevent -qlc 1 2>/dev/null) || return 2
            case "$_ev" in
                *KEY_VOLUMEUP*DOWN*|*"0001 0073 00000001"*)   _act_vol_debounce; return 0 ;;
                *KEY_VOLUMEDOWN*DOWN*|*"0001 0072 00000001"*) _act_vol_debounce; return 1 ;;
            esac
            _skip=$((_skip + 1))
        done
        return 2
    fi
}

apply_pressure_mode_switch() {
    case "$1" in
        relaxed|0)  _save_pm="relaxed" ;;
        balanced|1) _save_pm="balanced" ;;
        tight|2)    _save_pm="tight" ;;
        *)          _save_pm="auto" ;;
    esac

    echo ">>> [水位档切换] 正在写入并热生效: $(_pmode_label "$_save_pm")"
    if [ -f "$CONF" ]; then
        awk -v pm="$_save_pm" '
            BEGIN { h_pm=0 }
            /^PRESSURE_MODE=/ { printf "PRESSURE_MODE=\"%s\"\n", pm; h_pm=1; next }
            { print }
            END { if (!h_pm) printf "PRESSURE_MODE=\"%s\"\n", pm }
        ' "$CONF" > "${CONF}.tmp" && mv -f "${CONF}.tmp" "$CONF"
        chmod 0644 "$CONF" 2>/dev/null
    else
        printf 'PRESSURE_MODE="%s"\n' "$_save_pm" > "$CONF"
        chmod 0644 "$CONF" 2>/dev/null
    fi

    # 向运行中的 ballast_daemon 发送 SIGUSR1，零中断毫秒级热重载并立刻刷新全机软笼
    _dpids=$(pgrep -f "ballast_daemon.*daemon" 2>/dev/null || pgrep -x "ballast_daemon" 2>/dev/null)
    if [ -n "$_dpids" ]; then
        for _dp in $_dpids; do
            kill -USR1 "$_dp" 2>/dev/null || kill -10 "$_dp" 2>/dev/null || true
        done
        echo "  ✓ 已通知 Pure-C 守护进程 (SIGUSR1) 零中断热生效，无需重启！"
    else
        if [ -x "$MODDIR/bin/ballast_daemon" ]; then
            if [ "$_IS_TR" = "1" ]; then
                "$MODDIR/bin/ballast_daemon" --temp-root daemon >/dev/null 2>&1 &
            else
                "$MODDIR/bin/ballast_daemon" daemon >/dev/null 2>&1 &
            fi
            echo "  ✓ 已拉起 Pure-C 守护进程并应用新档位！"
        fi
    fi
    echo "  ✓ 当前生效策略: $(_pmode_label "$_save_pm")"
}

select_pressure_mode_via_vol_keys() {
    case "$CUR_PMODE" in
        relaxed|0)  _pidx=1 ;;
        balanced|1) _pidx=2 ;;
        tight|2)    _pidx=3 ;;
        *)          _pidx=0 ;;
    esac
    echo "------------------------------------------"
    echo "【音量键自选水位档位】"
    echo "  [音量+] 循环切换: 自动自适应 -> 宽松节能档 -> 平衡黄金档 -> 高压保前台档"
    echo "  [音量-] 确认并立即热生效 (10秒无操作取消)"
    while :; do
        case "$_pidx" in
            0) _cand="auto" ;;
            1) _cand="relaxed" ;;
            2) _cand="balanced" ;;
            *) _cand="tight" ;;
        esac
        echo "  ▶ 当前候选: $(_pmode_label "$_cand")"
        _pk=0
        wait_action_vol_key 10 || _pk=$?
        if [ "$_pk" -eq 0 ]; then
            _pidx=$(( (_pidx + 1) % 4 ))
        elif [ "$_pk" -eq 1 ]; then
            apply_pressure_mode_switch "$_cand"
            return 0
        else
            echo "  -> 超时未确认，保持原策略: $(_pmode_label "$CUR_PMODE")"
            return 1
        fi
    done
}

# 支持终端快捷参数: sh action.sh mode auto|relaxed|balanced|tight
if [ "$ACTION_MODE" = "mode" ]; then
    apply_pressure_mode_switch "${ACTION_ARG2:-auto}"
    echo "=========================================="
    exit 0
fi

if [ -z "$ACTION_MODE" ] && command -v getevent >/dev/null 2>&1; then
    echo "请选择操作 (5秒无操作默认直接执行全量清理与压缩)："
    echo "  [音量+] 执行内存清理与压缩 (可选 引擎①轻量 / 引擎①+②深度)"
    echo "  [音量-] 自选水位档位 (自动 / 宽松节能档 / 平衡黄金档 / 高压保前台档)"
    _krc=0
    wait_action_vol_key 5 || _krc=$?
    if [ "$_krc" -eq 1 ]; then
        select_pressure_mode_via_vol_keys
        echo "=========================================="
        exit 0
    elif [ "$_krc" -eq 0 ]; then
        echo "请选择清理模式 (3秒无操作默认引擎①+②全开)："
        echo "  [音量+] 引擎① 轻量缓存清理 (drop_caches + compact_memory)"
        echo "  [音量-] 引擎①+② 深度压缩与ZRAM回写 (MGLRU差额换出 + 碎片紧缩)"
        _krc2=0
        wait_action_vol_key 3 || _krc2=$?
        if [ "$_krc2" -eq 0 ]; then
            echo "-> 已选择: [引擎① 轻量缓存清理]"
            ACTION_MODE="clear"
        else
            echo "-> 已选择: [引擎①+② 深度压缩与ZRAM回写]"
            ACTION_MODE="both"
        fi
    else
        echo "-> 默认执行: [引擎①+② 轻量清理 + 深度压缩与ZRAM回写]"
        ACTION_MODE="both"
    fi
fi

sh "$MODDIR/ram_compact.sh" "${ACTION_MODE:-both}" 2

if ! pgrep -f "ballast_daemon" >/dev/null 2>&1; then
    if [ -x "$MODDIR/bin/ballast_daemon" ] && "$MODDIR/bin/ballast_daemon" --selftest >/dev/null 2>&1; then
        "$MODDIR/bin/ballast_daemon" daemon --temp-root >/dev/null 2>&1 &
    fi
fi
_ACT_FD=12
if [ -r "$CONF" ]; then
    _ACT_CONF_FD=$(sed -n 's/^FREEZE_DELAY=["'\'']*\([0-9]*\)["'\'']*/\1/p' "$CONF" 2>/dev/null | head -n 1)
    [ -n "$_ACT_CONF_FD" ] && _ACT_FD="$_ACT_CONF_FD"
fi
echo "  ✓ OneTomb 内存引擎已就绪（冻结由 Elsa 墓碑负责）"

sleep 1
set -- $(read_mem_snap)
RAM_AFTER="${1:-0}"; FREE_AFTER="${2:-0}"; SWAP_TOTAL_A="${3:-$SWAP_TOTAL}"; SWAP_FREE_AFTER="${4:-0}"
ZRAM_USED_AFTER=$(( (SWAP_TOTAL_A - SWAP_FREE_AFTER) / 1024 ))

DIFF_RAM=$(( (RAM_AFTER - RAM_BEFORE) / 1024 ))
DIFF_FREE=$(( (FREE_AFTER - FREE_BEFORE) / 1024 ))
DIFF_ZRAM=$(( ZRAM_USED_AFTER - ZRAM_USED_BEFORE ))

echo "------------------------------------------"
echo "【双引擎执行结果汇总】"
echo "- 可用内存 (MemAvailable): $((RAM_BEFORE / 1024)) MB -> $((RAM_AFTER / 1024)) MB (净增: ${DIFF_RAM} MB)"
echo "- 空闲内存 (MemFree)     : $((FREE_BEFORE / 1024)) MB -> $((FREE_AFTER / 1024)) MB (净增: ${DIFF_FREE} MB)"
echo "- ZRAM 交换区占用        : ${ZRAM_USED_BEFORE} MB -> ${ZRAM_USED_AFTER} MB (变动: ${DIFF_ZRAM} MB)"
echo "- 终端快捷命令: su -c ballast_status | sh action.sh mode auto|relaxed|balanced|tight"
echo "=========================================="
