#!/system/bin/sh
# NetMod install script (KernelSU)
DATA=/data/adb/netmod

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/customize.sh" 0 0 0755
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/scripts/ctl.sh" 0 0 0755
set_perm "$MODPATH/scripts/sysctl.sh" 0 0 0755
set_perm "$MODPATH/scripts/dns_rules.sh" 0 0 0755
set_perm "$MODPATH/scripts/watchdog.sh" 0 0 0755
set_perm "$MODPATH/scripts/boot_async.sh" 0 0 0755
set_perm "$MODPATH/bin/AdGuardHome" 0 0 0755
set_perm "$MODPATH/bin/netprobe" 0 0 0755
set_perm "$MODPATH/bin/ip6dns_relay" 0 0 0755
set_perm "$MODPATH/bin/setgid_run" 0 0 0755
set_perm "$MODPATH/etc/AdGuardHome.yaml" 0 0 0600
set_perm "$MODPATH/etc/allow_business.txt" 0 0 0644
set_perm "$MODPATH/etc/settings.conf" 0 0 0644

# Prepare persistent data dir
mkdir -p "$DATA/agh/userfilters" "$DATA/agh/data/filters" "$DATA/run"
cp -f "$MODPATH/etc/AdGuardHome.yaml" "$DATA/agh/AdGuardHome.yaml"
cp -f "$MODPATH/etc/settings.conf" "$DATA/settings.conf"
for f in hagezi_ultimate.txt antiad.txt hagezi_oppo.txt awavenue.txt; do
  [ -s "$DATA/agh/userfilters/$f" ] || cp -f "$MODPATH/lists/$f" "$DATA/agh/userfilters/$f"
done
# Pre-seed AGH filter cache so it never needs to hit the network for local lists
for pair in "101:hagezi_ultimate.txt" "102:antiad.txt" "103:hagezi_oppo.txt" "104:awavenue.txt"; do
  id=${pair%%:*}; f=${pair#*:}
  dst="$DATA/agh/data/filters/$id.txt"
  if [ ! -s "$dst" ]; then
    cp -f "$DATA/agh/userfilters/$f" "$dst"; touch "$dst"
  fi
done
chmod 700 "$DATA/agh" "$DATA/agh/userfilters" "$DATA/agh/data" "$DATA/agh/data/filters" "$DATA/run" 2>/dev/null
chmod 600 "$DATA/agh/AdGuardHome.yaml" 2>/dev/null
chmod 644 "$DATA/agh/userfilters/"*.txt "$DATA/agh/data/filters/"*.txt 2>/dev/null

ui_print "- NetMod v1.8 安装完成"
ui_print "- 去广告规则: HaGeZi Ultimate + anti-AD + OPPO/realme 原生追踪 + AWAvenue (约 39.8 万条)"
ui_print "- 规则更新: 每 72 小时自动在线更新（离线可用内置缓存，更新失败不影响联网）"
ui_print "- 加速: BBR + 保留 OPPO htb/prio 与 mq+fq（三芯加速兼容）+ VPN/加速器隧道 DNS 自动放行"
ui_print "- DNS: 本地 127.0.0.1:5353，UDP 无状态高速主上游 + DoT/DoH 加密兜底，故障自动回退直连"
ui_print "- 管理面板: 浏览器打开 http://127.0.0.1:3000 (admin / OneTomb2026)"
