#!/system/bin/sh
# NetMod: status / quick check (KernelSU action button or run in terminal)
MODDIR=${0%/*}
echo "=== NetMod 运行状态 ==="
/system/bin/sh "$MODDIR/scripts/ctl.sh" status 2>/dev/null
echo
echo "=== 拦截统计 (AdGuardHome API) ==="
curl -sS -m 6 -u admin:OneTomb2026 http://127.0.0.1:3000/control/stats 2>/dev/null | head -c 420
echo
echo
echo "=== 过滤列表 ==="
curl -sS -m 6 -u admin:OneTomb2026 http://127.0.0.1:3000/control/filtering/status 2>/dev/null | head -c 420
echo
echo
echo "=== 加速参数 ==="
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_fastopen net.ipv4.tcp_notsent_lowat net.ipv4.tcp_no_metrics_save net.ipv4.tcp_max_syn_backlog net.ipv4.ip_local_port_range 2>/dev/null
echo "--- qdisc ---"
for dev in wlan0 rmnet_data0 rmnet_data1 rmnet_data2; do
  [ -e "/sys/class/net/$dev" ] && echo "$dev: $(tc qdisc show dev "$dev" 2>/dev/null | head -n 1 | cut -d' ' -f1-2) $(tc qdisc show dev "$dev" 2>/dev/null | sed -n '2p' | cut -d' ' -f1-2)"
done
echo "--- 游戏助手三芯网络加速 ---"
echo "esports_network_enhancement=$(settings get global oplus.game.assistant.esports_network_enhancement_switch 2>/dev/null | tr -d '\r') smart_bsr=$(settings get global games_assistant_smart_bsr_control_switch 2>/dev/null | tr -d '\r')"
echo
echo "=== 最近日志 ==="
tail -n 8 /data/adb/netmod/netmod.log 2>/dev/null
