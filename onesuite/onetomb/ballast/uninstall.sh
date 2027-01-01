#!/system/bin/sh
pkill -f "ram_notify_daemon.sh" >/dev/null 2>&1
pkill -f "ballast_daemon" >/dev/null 2>&1
pkill -f "tombstone_daemon.sh" >/dev/null 2>&1
sleep 1
pkill -9 -f "ram_notify_daemon.sh" >/dev/null 2>&1
pkill -9 -f "ballast_daemon" >/dev/null 2>&1
pkill -9 -f "tombstone_daemon.sh" >/dev/null 2>&1
rm -f /data/adb/ksu/bin/ram_notify /data/adb/ksu/bin/ballast_probe /data/adb/ksu/bin/ballast_status \
      /data/adb/ap/bin/compress_ram /data/adb/ap/bin/ram_clear /data/adb/ap/bin/ram_compact \
      /data/adb/ap/bin/ram_notify /data/adb/ap/bin/ballast_probe /data/adb/ap/bin/ballast_status \
      /data/adb/ap/bin/ballast_daemon \
      /data/adb/ballast_ram_notify.pid /data/adb/ballast_state /data/adb/.ballast_state.tmp \
      /dev/.ballast_ram_notify.pid /dev/.ballast_state /dev/.ballast_state.tmp /dev/.ballast_tr_vm_backup \
      /storage/emulated/0/ballast_probe.sh 2>/dev/null
rm -rf /data/local/tmp/ballast_run 2>/dev/null
if [ -f /data/adb/ballast_zram_wb.img ]; then
    _wb_l=$(losetup -a 2>/dev/null | awk -F: '/ballast_zram_wb\.img/ {print $1; exit}')
    [ -n "$_wb_l" ] && losetup -d "$_wb_l" >/dev/null 2>&1
    rm -f /data/adb/ballast_zram_wb.img 2>/dev/null
fi

for f in /sys/fs/cgroup/uid_*/cgroup.freeze /sys/fs/cgroup/uid_*/pid_*/cgroup.freeze /sys/fs/cgroup/apps/uid_*/cgroup.freeze /sys/fs/cgroup/apps/uid_*/pid_*/cgroup.freeze; do
    [ -w "$f" ] && echo 0 > "$f" 2>/dev/null
done
for f in /sys/fs/cgroup/uid_*/memory.high /sys/fs/cgroup/apps/uid_*/memory.high /sys/fs/cgroup/uid_*/pid_*/memory.high /sys/fs/cgroup/apps/uid_*/pid_*/memory.high; do
    [ -w "$f" ] && echo max > "$f" 2>/dev/null
done

BG_DENY_PKGS=""
DISABLE_PKGS=""
RESTRICT_PKGS=""
[ -f /data/adb/ksu_mem_opt.conf ] && . /data/adb/ksu_mem_opt.conf

for pkg in $BG_DENY_PKGS com.tencent.mm com.tencent.mobileqq com.tencent.tim com.eg.android.AlipayGphone com.ss.android.ugc.aweme; do
    pm enable "$pkg/com.xiaomi.mipush.sdk.PushMessageHandler" >/dev/null 2>&1
    pm enable "$pkg/com.xiaomi.mipush.sdk.MessageHandleService" >/dev/null 2>&1
    pm enable "$pkg/com.heytap.msp.push.service.DataMessageCallbackService" >/dev/null 2>&1
    pm enable "$pkg/com.heytap.msp.push.service.CompatibleDataMessageCallbackService" >/dev/null 2>&1
    pm enable "$pkg/com.meizu.cloud.pushsdk.NotificationService" >/dev/null 2>&1
    pm enable "$pkg/com.meizu.cloud.pushsdk.SystemReceiver" >/dev/null 2>&1
    pm enable "$pkg/com.vivo.push.sdk.service.CommandClientService" >/dev/null 2>&1
    cmd appops set "$pkg" RUN_IN_BACKGROUND allow >/dev/null 2>&1
    cmd appops set "$pkg" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
    cmd appops set "$pkg" START_FOREGROUND allow >/dev/null 2>&1
    cmd appops set "$pkg" BOOT_COMPLETED default >/dev/null 2>&1
    cmd appops set "$pkg" WAKE_LOCK default >/dev/null 2>&1
    cmd appops set "$pkg" 10008 allow >/dev/null 2>&1
    am set-standby-bucket "$pkg" active >/dev/null 2>&1
done

# 恢复被系统强保护降级受限的 rom_locked_pkgs 权限
if [ -f /data/adb/ksu_mem_opt.rom_locked_pkgs ]; then
    while read -r _rlp; do
        [ -n "$_rlp" ] || continue
        cmd appops set "$_rlp" RUN_IN_BACKGROUND allow >/dev/null 2>&1
        cmd appops set "$_rlp" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
        cmd appops set "$_rlp" WAKE_LOCK default >/dev/null 2>&1
        am set-standby-bucket "$_rlp" active >/dev/null 2>&1
    done < /data/adb/ksu_mem_opt.rom_locked_pkgs 2>/dev/null
fi

# 恢复本版本 DISABLE_PKGS 及历史旧版曾禁用过的澎湃OS与ColorOS系统服务包
for pkg in $DISABLE_PKGS com.miui.analytics com.miui.systemAdSolution com.miui.bugreport com.miui.uireporter com.miui.misightservice com.xiaomi.security.onetrack com.bsp.catchlog com.xiaomi.ab com.xiaomi.ugd com.miui.hybrid com.mfashiongallery.emag com.miui.virtualsim com.miui.vsimcore com.xiaomi.minigame com.miui.newhome com.android.quicksearchbox com.miui.yellowpage com.miui.greenguard com.miui.thirdappassistant com.xiaomi.otrpbroker com.miui.carlink com.xiaomi.digitalkey com.xiaomi.aireco com.android.traceur com.android.bips com.android.dreams.basic com.google.android.printservice.recommendation com.google.android.gms.location.history com.coloros.assistantscreen com.oplus.pantanal.ums com.heytap.quicksearchbox com.oplus.linker com.nearme.instant.platform com.oplus.deepthinker com.oplus.metis com.oplus.dmp com.oplus.onetrace com.oplus.olc com.oplus.statistics.rom com.oplus.logtrial com.debug.loggerui com.heytap.research com.mediatek.gnssdebugreport com.mediatek.lbs.em2.ui com.oppo.ctautoregist com.heytap.htms com.oplus.gleanerservice com.opos.ads com.heytap.pictorial com.oplus.ocar com.heytap.opluscarlink com.oplus.cardigitalkey com.oppo.instant.local.service com.nearme.instant.card com.oplus.play com.oplus.postmanservice com.oplus.qualityprotect com.oplus.upgradeguide com.coloros.operationManual com.microsoft.appmanager com.microsoft.deviceintegrationservice com.microsoftsdk.crossdeviceservicebroker com.oplus.travelengine com.oplus.smartengine com.oplus.omoji com.coloros.childrenspace com.oplus.aiwriter com.heytap.openid com.oplus.midas com.oplus.sau com.coloros.securityguard com.oplus.framework.network.drs com.meizu.logreport com.meizu.commdiagnostic com.meizu.feedback com.meizu.dataservice com.meizu.suggestion com.meizu.mcare com.qualcomm.qti.devicestatisticsservice com.meizu.flyme.directservice com.meizu.flyme.sdkstage com.meizu.net.nativelockscreen com.ibimuyu.lockscreen com.meizu.flyme.flymebbs com.meizu.media.reader com.flyme.videoclips com.meizu.flyme.mmfvideo cn.wps.moffice.lite.meizu com.meizu.net.search com.meizu.flyme.gamecenter com.meizu.gamecenter.service com.flyme.meizu.store com.meizu.assistant com.upuphone.carlink com.upuphone.starrynet com.flyme.auto.launcherflow com.flyme.auto.notificationflow com.flyme.linkpc com.flyme.linkUnion com.flyme.virtualdevice com.meizu.remotecooperation com.flyme.dck.service com.android.dreams.phototable com.coloros.digitalwellbeing com.coloros.remoteguardservice com.heytap.colorfulengine com.oplus.beaconlink com.oplus.owork com.coloros.sharescreen com.oplus.owkservice com.oplus.vdc com.bbk.iqoo.logsystem com.bbk.iqoo.feedback com.vivo.nps com.vivo.nps.overlay com.vivo.epm com.vivo.devicereg com.vivo.fuelsummary com.vivo.numbermark com.vivo.hybrid com.vivo.magazine com.vivo.minigamecenter com.vivo.appsuggestion com.vivo.suggestion com.vivo.Tips com.vivo.childrenmode com.vivo.familycare.local com.vivo.puresearch com.vivo.vivokaraoke com.vivo.cardstore com.vivo.car.networking com.vivo.carlauncher com.vivo.pcsuite com.vivo.remoteassistant com.vivo.upnpserver com.vivo.easyshare com.vivo.vhome com.vivo.vhomeguide com.android.bbklog com.vivo.walkietalkie com.oplus.powermonitor com.oplus.apprecover com.oplus.cota com.oplus.sauhelper com.oplus.tai.borderpresearch com.oplus.tai.wifiqoe com.oplus.cellularqoe com.oplus.sense.netprediction com.oplus.sense.netscore com.oplus.nwestimate com.oplus.appdetail com.oplus.pscanvas com.oplus.contentportal com.coloros.lockassistant com.coloros.scenemode com.coloros.systemclone com.oplus.phonenoareainquire com.oplus.viewtalk com.oplus.vip com.heytap.vip com.oplus.thirdkit com.oplus.cast com.oplus.devicehub com.oplus.nearcomm com.oplus.virtualcomm com.oplus.virtualcomm2 com.coloros.oshare com.flyme.telecom.usagedata.service com.meizu.netcontactservice com.meizu.net.pedometer com.flyme.alivewallpaper com.meizu.activeviewlivewallpaper com.flyme.wordwallpaper.stroke com.meizu.flyme.toolbox com.meizu.datamigration com.flyme.scanner com.meizu.share com.vivo.cota com.vivo.networkimprove com.vivo.vmdri com.vivo.vms com.vivo.vivo3rdalgoservice com.vivo.dr com.vivo.desktopstickers com.vivo.favorite com.vivo.moodcube com.vivo.musicmixcard com.vivo.musicwidgetmix com.vivo.countdownwidget com.vivo.timerwidget com.vivo.widget.cleanspeed com.vivo.dream.clock com.vivo.dream.weather com.vivo.livewallpaper.behavior com.vivo.livewallpaper.behaviorcity com.vivo.livewallpaper.behavioriqoo com.vivo.livewallpaper.behaviormountain com.vivo.livewallpaper.behaviorskylight com.vivo.livewallpaper.box com.vivo.livewallpaper.boxconfig com.vivo.livewallpaper.boxres com.vlife.vivo.wallpaper com.vivo.video.floating com.vivo.xspace com.yozo.vivo.office com.vivo.smartLife com.vivo.iotserver com.vivo.smartremote com.vivo.share com.vivo.vdfs com.mediatek.atmwifimeta com.vivo.vivoconsole com.vivo.pie cn.com.omronhealthcare.omronplus.vivo com.fiberhome.terminal com.bbk.photoframewidget com.vivo.widget.vhome com.vivo.widget.healthcare com.vivo.healthwidget com.vivo.widget.timemanager com.vivo.widget.calendar com.vivo.widget.gallery com.vivo.widgetweather com.vivo.doubletimezoneclock com.vivo.card com.vivo.space com.vivo.smartservice com.vivo.agent com.vivo.screenagent com.vivo.singularity com.vivo.healthcode com.vivo.are com.vivo.symmetry com.miui.miservice com.xiaomi.mtb com.miui.cit com.meizu.telephonyengineermode com.oplus.bttestmode com.oplus.engineercamera com.oplus.engineermode com.oplus.engineernetwork com.oplus.nfcengineertest com.oplus.lfeh com.oplus.stdsp com.coloros.activation com.heytap.tas com.oplus.ndsf com.oplus.nhs com.oplus.cell.map com.coloros.mapcom.frame com.oplus.acc.gac com.oplus.dfs com.oplus.ether com.oplus.matrix com.miui.daemon com.miui.catcherpatch com.miui.maintenancemode com.xiaomi.barrage com.xiaomi.macro com.android.adservices.api com.android.ondevicepersonalization.services com.android.federatedcompute.services com.android.sdksandbox com.android.devicediagnostics com.android.protips com.android.egg com.android.bluetooth.channelsoundingtestapp com.android.DeviceAsWebcam com.android.virtualization.terminal com.google.android.partnersetup com.qti.qcc com.qti.qualcomm.deviceinfo com.qualcomm.qti.xrcb com.qualcomm.qti.xrvd.service com.qualcomm.qti.xrwifi com.qualcomm.qti.ridemodeaudio com.vivotouchscreen.synadeltadiff; do
    pm enable "$pkg" >/dev/null 2>&1
done

for pkg in $RESTRICT_PKGS com.google.android.gms com.android.vending com.google.android.gsf com.xiaomi.aicr com.xiaomi.gamecenter com.xiaomi.gamecenter.sdk.service com.xiaomi.shop com.xiaomi.vipaccount com.xiaomi.market com.mobiletools.systemhelper com.meizu.mstore com.meizu.customizecenter com.meizu.cloud com.meizu.flyme.weather com.meizu.pps com.coloros.weather.service com.coloros.weather2 com.oplus.vip com.heytap.vip com.oplus.themestore com.nearme.gamecenter com.vivo.game com.vivo.browser com.bbk.appstore com.vivo.weather com.vivo.weather.provider com.vivo.globalsearch com.vivo.appfilter; do
    am set-standby-bucket "$pkg" active >/dev/null 2>&1
    cmd appops set "$pkg" WAKE_LOCK default >/dev/null 2>&1
done

rm -f /data/adb/ksu_mem_opt.conf /data/adb/ksu_mem_opt.log /data/adb/ksu_mem_opt.status /data/adb/ksu_mem_opt.alg_pinned /data/adb/ksu_mem_opt.prio_fallback /data/adb/ksu_mem_opt.applied_hash /data/adb/ksu_mem_opt.v53_healed /data/adb/ksu_mem_opt.v675_douyin_migrated /data/adb/ksu_mem_opt.v679_migrated /data/adb/ksu_mem_opt.perm_boot_id /data/adb/ksu_mem_opt.rom_locked_pkgs /data/adb/ksu_mem_opt.zram_alg_chosen
rm -f /data/adb/ksu_tombstone.conf /data/adb/ksu_tombstone.log /data/adb/.ksu_uid_cache /data/adb/ksu/bin/compress_ram /data/adb/ksu/bin/ram_clear /data/adb/ksu/bin/ram_compact /data/adb/ksu/bin/ballast_daemon
rmdir /data/adb/.ballast_compact.lock /dev/.ballast_compact.lock 2>/dev/null

cmd device_config delete runtime_native usap_pool_enabled >/dev/null 2>&1
cmd device_config delete runtime_native usap_pool_size_max >/dev/null 2>&1
cmd device_config delete runtime_native usap_pool_size_min >/dev/null 2>&1
cmd device_config delete activity_manager max_cached_processes >/dev/null 2>&1
cmd device_config delete activity_manager max_phantom_processes >/dev/null 2>&1
cmd device_config delete activity_manager_native_boot max_cached_processes >/dev/null 2>&1
cmd device_config delete activity_manager_native_boot use_freezer >/dev/null 2>&1
cmd device_config delete activity_manager_native_boot freeze_debounce_timeout >/dev/null 2>&1
cmd device_config delete activity_manager_native_boot freezer_cutoff_adj >/dev/null 2>&1
settings delete global activity_manager_constants >/dev/null 2>&1
setprop persist.device_config.runtime_native.usap_pool_enabled "" 2>/dev/null
setprop persist.traced.enable "" 2>/dev/null
setprop persist.sys.misight.enable "" 2>/dev/null
setprop persist.sys.oplus.preload.enable "" 2>/dev/null
setprop persist.vendor.oplus.preload "" 2>/dev/null
setprop persist.sys.prestart.proc "" 2>/dev/null
setprop persist.sys.miui_preload_enable "" 2>/dev/null
setprop persist.vivo.qos.prestartapp "" 2>/dev/null
setprop persist.vivo.qos.downprestartapp "" 2>/dev/null
setprop persist.vivo.qos.app.bigdata.support "" 2>/dev/null
setprop persist.vivo.rendering_big_data "" 2>/dev/null
setprop debug.atrace.tags.enableflags "" 2>/dev/null
setprop sys.oplus.preload.enable "" 2>/dev/null
setprop sys.oplus.wifi.dump.enable "" 2>/dev/null
setprop sys.oplus.wifi.dump.needupload "" 2>/dev/null
setprop sys.oplus.storage.tracing.switch "" 2>/dev/null
setprop sys.oplus.bt.collect_snoop_logcat "" 2>/dev/null
setprop sys.oplus.olc.packupminidump "" 2>/dev/null
_un_kb=$(awk '/MemTotal/ {print $2; exit}' /proc/meminfo 2>/dev/null)
_un_gb=$(( (${_un_kb:-16777216} + 524288) / 1048576 ))
if [ "$_un_gb" -le 9 ]; then _un_ab="1000 800 1200 512"; elif [ "$_un_gb" -le 13 ]; then _un_ab="1600 1300 1800 1024"; else _un_ab="2500 2200 2500 1536"; fi
[ -w /sys/fs/cgroup/memory.avail_buffers ] && echo "$_un_ab" > /sys/fs/cgroup/memory.avail_buffers 2>/dev/null
[ -w /sys/fs/cgroup/memory.compress_ratio ] && echo "30" > /sys/fs/cgroup/memory.compress_ratio 2>/dev/null
[ -w /dev/memcg/memory.avail_buffers ] && echo "$_un_ab" > /dev/memcg/memory.avail_buffers 2>/dev/null
[ -w /dev/memcg/memory.compress_ratio ] && echo "30" > /dev/memcg/memory.compress_ratio 2>/dev/null
for _sp in /proc/oplus_mem/swappiness_para /proc/oplus_healthinfo/swappiness_para; do
    if [ -w "$_sp" ]; then
        echo "vm_swappiness=100" > "$_sp" 2>/dev/null
        echo "direct_swappiness=60" > "$_sp" 2>/dev/null
    fi
done
_sdk_ver=$(getprop ro.build.version.sdk 2>/dev/null)
if [ "${_sdk_ver:-0}" -ge 37 ] 2>/dev/null && command -v am >/dev/null 2>&1; then
    am memory-limiter ignore none >/dev/null 2>&1
fi
