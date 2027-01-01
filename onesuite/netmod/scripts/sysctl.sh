#!/system/bin/sh
# NetMod: low-latency sysctl + keep kernel-default mq+fq qdisc (v1.1)
# usage: sysctl.sh apply|restore
set_kv() {
    f="/proc/sys/$1"; want="$2"
    [ -w "$f" ] || return 0
    cur=$(cat "$f" 2>/dev/null | tr '\r\n\t' '   ' | tr -s ' ' | sed 's/^ //; s/ $//')
    [ "$cur" = "$want" ] && return 0
    echo "$want" > "$f" 2>/dev/null
}

case "$1" in
  restore)
    echo cubic > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null
    echo pfifo_fast > /proc/sys/net/core/default_qdisc 2>/dev/null
    echo 1 > /proc/sys/net/ipv4/tcp_slow_start_after_idle 2>/dev/null
    echo 1 > /proc/sys/net/ipv4/tcp_fastopen 2>/dev/null
    echo 4294967295 > /proc/sys/net/ipv4/tcp_notsent_lowat 2>/dev/null
    echo 0 > /proc/sys/net/ipv4/tcp_no_metrics_save 2>/dev/null
    echo 0 > /proc/sys/net/ipv4/tcp_mtu_probing 2>/dev/null
    echo 1024 > /proc/sys/net/ipv4/tcp_max_syn_backlog 2>/dev/null
    echo "32768 60999" > /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null
    ;;
  *)
    set_kv net/ipv4/tcp_congestion_control bbr
    set_kv net/core/default_qdisc fq
    set_kv net/ipv4/tcp_slow_start_after_idle 0
    set_kv net/ipv4/tcp_fastopen 1
    set_kv net/ipv4/tcp_notsent_lowat 4294967295
    set_kv net/ipv4/tcp_no_metrics_save 0
    set_kv net/ipv4/tcp_mtu_probing 1
    # 连接突发容量（无副作用；端口范围默认 32768-60999 对多连接场景偏窄）
    set_kv net/ipv4/tcp_max_syn_backlog 4096
    set_kv net/ipv4/ip_local_port_range "10000 65535"
    # [v1.1] 恢复内核默认的多队列 qdisc（mq + 每队列 fq 子节点）。
    # v1.0 用单根 fq 覆盖了 mq，等于把 Wi-Fi/蜂窝的多队列（WMM/TID 硬件队列、
    # OPPO 游戏加速的 clsact/QoS 前提）压成单队列；这里只在根 qdisc 被换成
    # 单 fq / pfifo_fast 时删掉根节点，让内核重建 mq+fq；mq/htb/prio 等一律不动。
    for dev in wlan0 rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4 rmnet_data5; do
      [ -e "/sys/class/net/$dev" ] || continue
      root=$(tc qdisc show dev "$dev" 2>/dev/null | head -n 1)
      case "$root" in
        "qdisc fq "*|"qdisc pfifo_fast "*|"qdisc fq_codel "*)
          tc qdisc del dev "$dev" root 2>/dev/null ;;
      esac
    done
    ;;
esac
exit 0
