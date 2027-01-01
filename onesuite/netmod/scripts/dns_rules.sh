#!/system/bin/sh
# NetMod: DNS interception rules (v1.8)
#   IPv4: iptables nat OUTPUT dport 53 -> REDIRECT 127.0.0.1:5353 (AdGuardHome)
#   IPv6: kernel has no ip6table_nat -> NFQUEUE (userspace relay ip6dns_relay),
#         --queue-bypass guarantees DNS still flows if no relay is listening.
#   Bypass: AGH itself (gid 65000, so its upstream never loops even if upstream IP changes),
#           bootstrap DNS IPs, optional ignore_uid_list / ignore_dest_list from settings.conf.
# usage: dns_rules.sh add|remove|status|remove-v6
CHAIN=NETMOD_DNS
CHAIN6=NETMOD_DNS6
QNUM=5353
BS1=223.6.6.6
BS2=119.28.28.28

[ -f /data/adb/netmod/settings.conf ] && . /data/adb/netmod/settings.conf
AGH_GID=${AGH_GID:-65000}
ignore_uid_list=${ignore_uid_list:-}
ignore_dest_list=${ignore_dest_list:-}

add_v4() {
  iptables -t nat -N $CHAIN 2>/dev/null
  iptables -t nat -F $CHAIN 2>/dev/null
  # AGH 自身出站查询按专用 gid 放行（防止上游改成任意 IP 时被重定向回自己）
  iptables -t nat -A $CHAIN -m owner --gid-owner "$AGH_GID" -j RETURN
  # [v1.4] VPN / 游戏加速器隧道放行：走 tun/tap/ppp 接口的 DNS 交给隧道自身解析
  iptables -t nat -A $CHAIN -o tun+ -j RETURN
  iptables -t nat -A $CHAIN -o tap+ -j RETURN
  iptables -t nat -A $CHAIN -o ppp+ -j RETURN
  for uid in $ignore_uid_list; do
    case "$uid" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
    iptables -t nat -A $CHAIN -m owner --uid-owner "$uid" -j RETURN
  done
  for subnet in $ignore_dest_list; do
    iptables -t nat -A $CHAIN -d "$subnet" -j RETURN
  done
  # [v1.3] 不再豁免 bootstrap 目的 IP（AGH 上游已由 gid 65000 放行，App 指定任何 DNS 都会正常过滤）
  iptables -t nat -A $CHAIN -p udp --dport 53 -j REDIRECT --to-ports $QNUM
  iptables -t nat -A $CHAIN -p tcp --dport 53 -j REDIRECT --to-ports $QNUM
  iptables -t nat -C OUTPUT -p udp --dport 53 -j $CHAIN 2>/dev/null || iptables -t nat -A OUTPUT -p udp --dport 53 -j $CHAIN
  iptables -t nat -C OUTPUT -p tcp --dport 53 -j $CHAIN 2>/dev/null || iptables -t nat -A OUTPUT -p tcp --dport 53 -j $CHAIN
}

remove_v4() {
  n=0
  while [ "$n" -lt 4 ]; do
    iptables -t nat -C OUTPUT -p udp --dport 53 -j $CHAIN 2>/dev/null || break
    iptables -t nat -D OUTPUT -p udp --dport 53 -j $CHAIN 2>/dev/null
    n=$((n+1))
  done
  n=0
  while [ "$n" -lt 4 ]; do
    iptables -t nat -C OUTPUT -p tcp --dport 53 -j $CHAIN 2>/dev/null || break
    iptables -t nat -D OUTPUT -p tcp --dport 53 -j $CHAIN 2>/dev/null
    n=$((n+1))
  done
  iptables -t nat -F $CHAIN 2>/dev/null
  iptables -t nat -X $CHAIN 2>/dev/null
}

add_v6() {
  ip6tables -t mangle -N $CHAIN6 2>/dev/null
  ip6tables -t mangle -F $CHAIN6 2>/dev/null
  ip6tables -t mangle -A $CHAIN6 -m owner --gid-owner "$AGH_GID" -j RETURN
  # [v1.4] IPv6 VPN 隧道放行
  ip6tables -t mangle -A $CHAIN6 -o tun+ -j RETURN
  ip6tables -t mangle -A $CHAIN6 -o tap+ -j RETURN
  for uid in $ignore_uid_list; do
    case "$uid" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
    ip6tables -t mangle -A $CHAIN6 -m owner --uid-owner "$uid" -j RETURN
  done
  ip6tables -t mangle -A $CHAIN6 -p udp --dport 53 -j NFQUEUE --queue-num $QNUM --queue-bypass
  ip6tables -t mangle -C OUTPUT -p udp --dport 53 -j $CHAIN6 2>/dev/null || ip6tables -t mangle -I OUTPUT 1 -p udp --dport 53 -j $CHAIN6
}

remove_v6() {
  # 清理 v1.0 直接挂在 OUTPUT 的 NFQUEUE 规则
  n=0
  while [ "$n" -lt 4 ]; do
    ip6tables -t mangle -C OUTPUT -p udp --dport 53 -j NFQUEUE --queue-num $QNUM --queue-bypass 2>/dev/null || break
    ip6tables -t mangle -D OUTPUT -p udp --dport 53 -j NFQUEUE --queue-num $QNUM --queue-bypass 2>/dev/null
    n=$((n+1))
  done
  n=0
  while [ "$n" -lt 4 ]; do
    ip6tables -t mangle -C OUTPUT -p udp --dport 53 -j $CHAIN6 2>/dev/null || break
    ip6tables -t mangle -D OUTPUT -p udp --dport 53 -j $CHAIN6 2>/dev/null
    n=$((n+1))
  done
  ip6tables -t mangle -F $CHAIN6 2>/dev/null
  ip6tables -t mangle -X $CHAIN6 2>/dev/null
}

# [v1.8] Keep AGH (root uid 0) upstream DNS on physical WAN instead of a stalled VPN tun0.
# Safe: prefers wlan0 route table only when it has a default route, falls back to active cellular default;
# removes rule if no physical default route exists (never creates a blackhole).
fix_upstream_rule() {
  pd=""
  if ip -4 route show table wlan0 2>/dev/null | grep -q '^default'; then
    pd="wlan0"
  else
    for _d in $(ip -4 route show 2>/dev/null | awk '/^default/ {print $5}'); do
      case "$_d" in tun*|tap*|ppp*|dummy*|rmnet_ipa*) continue ;; esac
      if ip -4 route show table "$_d" 2>/dev/null | grep -q '^default'; then pd="$_d"; break; fi
    done
  fi
  cur=$(ip -4 rule show pref 12050 2>/dev/null | sed -n 's/.*lookup //p' | head -n 1)
  if [ -z "$pd" ]; then
    [ -n "$cur" ] && ip -4 rule del pref 12050 2>/dev/null
    return 0
  fi
  if [ "$cur" != "$pd" ]; then
    ip -4 rule del pref 12050 2>/dev/null
    ip -4 rule add pref 12050 iif lo uidrange 0-0 lookup "$pd" 2>/dev/null
  fi
}

case "$1" in
  add) add_v4; add_v6; fix_upstream_rule ;;
  remove) remove_v4; remove_v6; ip -4 rule del pref 12050 2>/dev/null ;;
  remove-v6) remove_v6 ;;
  fixup) fix_upstream_rule ;;
  status)
    iptables -t nat -C OUTPUT -p udp --dport 53 -j $CHAIN 2>/dev/null && echo "v4=1" || echo "v4=0"
    ip6tables -t mangle -C OUTPUT -p udp --dport 53 -j $CHAIN6 2>/dev/null && echo "v6=1" || echo "v6=0"
    ;;
  *) echo "usage: $0 add|remove|status|remove-v6" ;;
esac
exit 0
