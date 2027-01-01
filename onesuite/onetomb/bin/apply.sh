#!/system/bin/sh
# apply.sh - 生成 runtime 并确保挂载（幂等）
#
# 用法: apply.sh [--force]
#
#   （无参数）幂等：先把「当前 bind 源」与「期望源」比对，相同就直接返回，
#             不做任何 umount/mount，避免挂载抖动（原 service.sh 每 600s
#             无效重挂的教训）。这条路径是既有行为，改动时必须逐语句不变 ——
#             post-fs-data.sh / set.sh mode / set.sh switch 都走它。
#
#   --force   跳过「已是期望状态」短路，总是重新应用一次。
#             这是原 remount.sh 的全部内容（它已并入这里），调用方是
#             service.sh 那个 600s 巡检：生效状态漂移了要把它掰回来。
#             这一档 bind 失败**不回写内容**：force 的目的是把「生效」掰回来，
#             cp 回写不是生效，service.sh 下一轮查 current_source
#             照样报漂移，等于白做还掩盖了真实失败。
#
# 后端：装了 NoMount（nm 可用）就用 nm 规则，否则用 bind mount。两条路的
# 「已经生效了吗」都通过 lib.sh 的 current_source() 统一判断，所以幂等短路、
# --force、service.sh 巡检全都不用区分后端。

_d=${0%/*}; [ "$_d" = "$0" ] && _d=.
. "$_d/lib.sh"

# 严格解析：现有六个调用点都**不带参数**，所以这里不会伤到谁；
# 而把 --foce 这种手滑静默降级成弱路径（不重挂），比大声报错糟得多。
case "${1:-}" in
    '')      FORCE=0 ;;
    --force) FORCE=1 ;;
    *)       die "用法: apply.sh [--force]" ;;
esac

want=$(expected_source)

# 先在主 shell 里探测一次：nm_init 会把 NM_BIN 记在变量里，后面 current_source
# 跑在 $( ) 子 shell 时能继承，省掉重复的 `nm version` 往返。
nm_init >/dev/null 2>&1
cur=$(current_source)

# ---- 1) 准备挂载源 ----
if [ "$want" = "$RUNTIME" ]; then
    # 优化版：每次都要重新生成，保证 rules.conf 的改动体现到 merged.xml
    sh "$MODDIR/bin/gen_runtime.sh" >/dev/null 2>&1 || die "gen_runtime.sh 失败，未改动挂载"
    [ -f "$RUNTIME" ] || die "runtime/merged.xml 未生成"
else
    [ -f "$OFFICIAL" ] || die "缺少 official_elsa_config_list.xml"
fi

# ---- 2) 已经是期望状态 → 幂等返回（--force 跳过这一步）----
# 「目标是否存在」的检查必须留在它**后面**：提到前面的话，已经挂好的
# 无参数调用会在目标缺失时误报 die，而那种情况本来该直接幂等返回。
if [ "$FORCE" -eq 0 ] && [ "$cur" = "$want" ]; then
    ok "已生效 $want（$(current_backend)），无需变更"
    exit 0
fi

# ---- 3) 目标路径必须存在 ----
if [ ! -e "$TARGET" ]; then
    die "目标不存在: $TARGET（请确认设备为欧加 ColorOS）"
fi

# ---- 4) 应用（nm 优先，不可用或失败则退回 bind）----
backend=

if [ -n "$NM_BIN" ] && nm_rule_add "$TARGET" "$want"; then
    backend=nm
    # 从 5.x 升上来的机器，底下还压着一条 bind mount。nm 规则在 VFS 层优先，
    # 不卸也不影响读取；但留着会让 mountinfo 里有条目而生效源是 nm，
    # 排查时容易看糊涂。顺序必须是「先加规则再卸载」：加规则是原子替换，
    # 反过来做的话中间那一瞬会读到原厂文件。
    if [ -n "$(current_mount_source)" ]; then
        umount "$TARGET" 2>/dev/null && log "NM_TAKEOVER: 已接管并卸载残留 bind 挂载"
    fi
fi

if [ -z "$backend" ]; then
    # NM_BIN 非空说明 nm 在，但规则没注入成功（内核拒绝／版本不匹配／
    # 父目录是伪文件系统）。这条日志是排查「装了 NoMount 却还在用 bind」的唯一线索。
    [ -n "$NM_BIN" ] && log "NM_ADD_FAIL: 规则注入失败，退回 bind mount: $want"
    backend=bind
    umount "$TARGET" 2>/dev/null

    if ! mount --bind "$want" "$TARGET" 2>/dev/null; then
        if [ "$FORCE" -eq 1 ]; then
            # 见文件头：force 档不 cp 回写，直接报错交给下一轮巡检重试
            die "bind mount 失败: $want → $TARGET"
        fi
        # 兜底：bind mount 不生效时按内容回写（仅在内容确实不同时才写，保持幂等）
        if cmp -s "$want" "$TARGET" 2>/dev/null; then
            ok "bind mount 失败，但目标内容已一致，无需回写"
            exit 0
        fi
        cp -f "$want" "$TARGET" 2>/dev/null || die "bind mount 与内容回写均失败: $want"
        chmod 644 "$TARGET" 2>/dev/null
        chown root:root "$TARGET" 2>/dev/null
        log "FALLBACK_COPY: state=$(read_state) $want（bind mount 失败，已回写内容）"
        ok "bind mount 失败，已回写内容到目标"
        exit 0
    fi
fi

# ---- 5) 生效后复查 ----
# 两种后端都由 current_source() 统一回答，所以这段不区分后端。
cur=$(current_source)
[ "$cur" = "$want" ] || die "生效复查失败（$backend）: 期望 $want, 实际 ${cur:-（未生效）}"

if [ "$FORCE" -eq 1 ]; then
    log "FORCE_APPLY[$backend]: state=$(read_state) → $want"
    ok "已强制生效 $want（$backend）"
else
    log "APPLY[$backend]: state=$(read_state) → $want"
    ok "已生效 $want（$backend）"
fi
