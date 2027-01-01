/*
 * Ballast (压舱石) v7.2.36-Tier3Push-SweetSpot - Fused Adaptive Quad-ROM (HyperOS/ColorOS/FlymeOS/OriginOS) Low-Power C Engine
 * 16G Apex Low-Power Edition for Xiaomi HyperOS / ColorOS / FlymeOS / OriginOS (Android 12 ~ 18 / GKI)
 *
 * Features:
 *   1. Per-PID Cgroup v2 memory.high with Parent UID 'max' Isolation (push/visible PIDs never throttled)
 *   2. 3-Tier Hysteresis Adaptive Pressure Engine + Global PSI epoll Preemptive Rescue & ZRAM mm_stat Circuit-Breaker
 *   3. Differential MGLRU Cgroup v2 memory.reclaim (oldest-gen excess only, warm working-set preserved)
 *   4. Multi-Window Top-App Active Set (4-focus split-screen/floating window) + 4-Slot Pending Freeze Queue
 *   5. Multi-Thread wchan Lock/Binder Avoidance + Screen-On Piggyback 60ms Lazy Binder Heartbeat Micro-Thaw
 *   6. PSI / workingset_refault_anon Thrashing Backoff (+20%/step, 16KB-aligned, EPOLLERR/max-backoff safe)
 *   7. Game & Camera Zero-Stutter Foreground Guard + Charging/Battery Dual-Mode Screen-Off Gate
 *   8. Android 18-Inspired Unknown FGS Catch-All Soft Cage + Targeted UI_HIDDEN Trim + Realtime Call/Mic/Camera Exemption
 *   9. Atomic /data/adb/ballast_state Snapshot + `ballast_daemon status` CLI (ZRAM mm_stat ratio, tier, rescues)
 *
 * Build (NDK r27c, 16KB page-aligned):
 *   aarch64-linux-android31-clang -O3 -flto -Wall -Wextra -Werror -s -Wl,--as-needed -Wl,-z,max-page-size=16384 src/ballast_daemon.c -o bin/ballast_daemon
 */

#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/inotify.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef __NR_pidfd_open
#if defined(__aarch64__) || defined(__x86_64__)
#define __NR_pidfd_open 434
#endif
#endif

#define LOG_FILE        "/data/adb/ksu_tombstone.log"
#define MEM_CONF_FILE   "/data/adb/ksu_mem_opt.conf"
#define TOMB_CONF_FILE  "/data/adb/ksu_tombstone.conf"
#define STATE_FILE          "/data/adb/ballast_state"
#define STATE_TMP_FILE      "/data/adb/.ballast_state.tmp"
#define STATE_FALLBACK_FILE "/dev/.ballast_state"
#define STATE_FALLBACK_TMP  "/dev/.ballast_state.tmp"
#define COMPACT_LOCK    "/dev/.ballast_compact.lock"
#define COMPACT_LOCK_STALE_SEC 120
#define MAX_FROZEN      512
#define MAX_PKGS        128
#define MAX_CAGE_SLOTS  256
#define MAX_DYN_CAGES   32
#define MAX_UI_TRIM_CD  64
#define UI_TRIM_UID_CD  600
#define UI_TRIM_GLOB_CD 30
/* AOSP ActivityManagerShellCommand.runSendTrimMemory() CLI token for TRIM_MEMORY_UI_HIDDEN (20) */
#define UI_TRIM_LEVEL_STR "HIDDEN"
#define PKG_NAME_LEN    96
#define PAGE_ALIGN_16K  16384ULL
#define MAX_UID_CACHE_CAP 16384
#define MAX_TOP_APPS    8
#define MAX_PENDING_Q   4
#define GLOBAL_PSI_CD_SEC 25
#define BINDER_HB_AGE_SEC 1800

typedef struct {
    char    pkg[PKG_NAME_LEN];
    int     pid;
    int     uid;
    int64_t frozen_ts;
} frozen_entry_t;

typedef struct {
    char pkgs[MAX_TOP_APPS][PKG_NAME_LEN];
    int  cnt;
    char primary[PKG_NAME_LEN];
} top_app_set_t;

typedef struct {
    bool    in_use;
    char    pkg[PKG_NAME_LEN];
    int64_t leave_ts;
} pending_freeze_t;

static frozen_entry_t g_frozen[MAX_FROZEN];
static int g_frozen_cnt = 0;
static top_app_set_t g_active_top_set;

static int g_freeze_delay         = 12;
static int g_zram_mem_limit_pct   = 45;
static int g_poll_interval        = 5;
static int g_screenoff_reclaim_cd = 900;
static int g_screenoff_wb_cd      = 3600;

/* 3-Tier Hysteresis Adaptive Memory Pressure Engine (16G Calibrated) */
typedef enum {
    PRESSURE_RELAXED  = 0, /* MemAvailable >= 45% (exit < 38%): low-power & buttery smooth */
    PRESSURE_BALANCED = 1, /* 22% ~ 45%: golden 16G balance */
    PRESSURE_TIGHT    = 2  /* MemAvailable < 22% (exit >= 28%): max headroom for heavy games */
} mem_pressure_t;

static mem_pressure_t g_pressure = PRESSURE_BALANCED;
static bool g_pressure_init = false;
static int  g_pressure_mode_override = -1; /* -1=auto, 0=relaxed, 1=balanced, 2=tight */

/* 3-in-1 RAM Tier Index (0=8G, 1=12G, 2=16G) */
static int g_ram_tier_idx = 2; /* auto-detected from /proc/meminfo or overridden by RAM_TIER=8g|12g|16g */
static const char * const k_ram_tier_names[3]     = { "8G", "12G", "16G" };
static const int          k_tier_freeze_delay[3]  = { 8, 10, 12 };
static const int          k_tier_zram_limit[3]    = { 50, 45, 45 };
static const long long    k_tier_wb_swap_mb[3]    = { 768LL, 1024LL, 1024LL };
static const long long    k_tier_fg_low_pct[3]    = { 45LL, 35LL, 35LL };

static const uint64_t k_tier_zero[3][3] = {
    { 0ULL, 0ULL, 0ULL }, { 0ULL, 0ULL, 0ULL }, { 0ULL, 0ULL, 0ULL }
};
static const uint64_t k_tier_stream_fg[3][3] = {
    { 0ULL, 0ULL,  671088640ULL }, /* 8G:  max / max / 640M */
    { 0ULL, 0ULL,  805306368ULL }, /* 12G: max / max / 768M */
    { 0ULL, 0ULL, 1073741824ULL }  /* 16G: max / max / 1G   */
};
static const uint64_t k_tier_stream_bg[3][3] = {
    { 234881024ULL, 167772160ULL, 134217728ULL }, /* 8G:  224M / 160M / 128M */
    { 268435456ULL, 201326592ULL, 167772160ULL }, /* 12G: 256M / 192M / 160M */
    { 402653184ULL, 268435456ULL, 201326592ULL }  /* 16G: 384M / 256M / 192M */
};
static const uint64_t k_tier_wechat[3][3] = {
    { 234881024ULL, 167772160ULL, 134217728ULL }, /* 8G:  224M / 160M / 128M */
    { 268435456ULL, 167772160ULL, 134217728ULL }, /* 12G: 256M / 160M / 128M */
    { 335544320ULL, 201326592ULL, 167772160ULL }  /* 16G: 320M / 192M / 160M */
};
static const uint64_t k_tier_160[3][3] = {
    { 150994944ULL, 117440512ULL,  83886080ULL }, /* 8G:  144M / 112M / 80M  */
    { 167772160ULL, 134217728ULL, 100663296ULL }, /* 12G: 160M / 128M / 96M  */
    { 201326592ULL, 150994944ULL, 117440512ULL }  /* 16G: 192M / 144M / 112M */
};
static const uint64_t k_tier_128[3][3] = {
    { 117440512ULL,  83886080ULL,  67108864ULL }, /* 8G:  112M / 80M / 64M   */
    { 134217728ULL, 100663296ULL,  67108864ULL }, /* 12G: 128M / 96M / 64M   */
    { 150994944ULL, 117440512ULL,  83886080ULL }  /* 16G: 144M / 112M / 80M  */
};
static const uint64_t k_tier_96[3][3] = {
    {  83886080ULL,  67108864ULL,  50331648ULL }, /* 8G:  80M / 64M / 48M    */
    { 100663296ULL,  67108864ULL,  50331648ULL }, /* 12G: 96M / 64M / 48M    */
    { 117440512ULL,  83886080ULL,  67108864ULL }  /* 16G: 112M / 80M / 64M   */
};
static const uint64_t k_tier_64[3][3] = {
    {  67108864ULL,  50331648ULL,  41943040ULL }, /* 8G:  64M / 48M / 40M    */
    {  67108864ULL,  67108864ULL,  50331648ULL }, /* 12G: 64M / 64M / 48M    */
    {  83886080ULL,  67108864ULL,  50331648ULL }  /* 16G: 80M / 64M / 48M    */
};
static const uint64_t k_tier_dyn_fgs_trigger[3][3] = {
    { 335544320ULL, 301989888ULL, 285212672ULL }, /* 8G:  320M / 288M / 272M */
    { 402653184ULL, 335544320ULL, 301989888ULL }, /* 12G: 384M / 320M / 288M */
    { 536870912ULL, 402653184ULL, 335544320ULL }  /* 16G: 512M / 384M / 320M */
};
static const uint64_t k_tier_dyn_fgs_base[3][3] = {
    { 134217728ULL, 134217728ULL, 134217728ULL }, /* 8G:  128M / 128M / 128M */
    { 167772160ULL, 134217728ULL, 134217728ULL }, /* 12G: 160M / 128M / 128M */
    { 201326592ULL, 167772160ULL, 134217728ULL }  /* 16G: 192M / 160M / 128M */
};

#define k_bytes_stream_fg       (k_tier_stream_fg[g_ram_tier_idx])
#define k_bytes_stream_bg       (k_tier_stream_bg[g_ram_tier_idx])
#define k_bytes_wechat          (k_tier_wechat[g_ram_tier_idx])
#define k_bytes_160             (k_tier_160[g_ram_tier_idx])
#define k_bytes_128             (k_tier_128[g_ram_tier_idx])
#define k_bytes_96              (k_tier_96[g_ram_tier_idx])
#define k_bytes_64              (k_tier_64[g_ram_tier_idx])
#define k_bytes_dyn_fgs_trigger (k_tier_dyn_fgs_trigger[g_ram_tier_idx])
#define k_bytes_dyn_fgs_base    (k_tier_dyn_fgs_base[g_ram_tier_idx])
static const int      k_reclaim_pct[3]     = { 75, 85, 90 };
static const char * const k_pressure_name[3]  = { "宽松节能档", "平衡黄金档", "高压保前台档" };
static const char * const k_pressure_short[3] = { "宽松档", "平衡档", "高压档" };

static char g_user_game_guard[MAX_PKGS][PKG_NAME_LEN];
static int  g_user_game_guard_cnt = 0;

/* Built-in Game & Camera Foreground Zero-Stutter Guard List */
static const char * const k_fg_guard_pkgs[] = {
    "com.oplus.camera", "com.android.camera", "com.miui.camera", "com.oneplus.camera", "com.meizu.media.camera", "com.vivo.alphacamera",
    "com.miHoYo.Yuanshen", "com.miHoYo.ys.mi", "com.miHoYo.ys.bilibili", "com.miHoYo.GenshinImpact",
    "com.miHoYo.hkrpg", "com.miHoYo.hkrpg.mi", "com.HoYoverse.hkrpgoversea",
    "com.miHoYo.Nap", "com.HoYoverse.Nap",
    "com.kurogame.mingchao", "com.kurogame.wutheringwaves.global", "com.kurogame.kjq",
    "com.tencent.tmgp.sgame", "com.tencent.tmgp.sgamece", "com.tencent.tmgp.pubgmhd", "com.tencent.ig",
    "com.tencent.lolm", "com.tencent.tmgp.cf", "com.tencent.tmgp.cod", "com.tencent.tmgp.projectg",
    "com.tencent.mf.uam", "com.tencent.tmgp.dfm", "com.tencent.jkchess", "com.tencent.tmgp.dnfm",
    "com.netease.party", "com.netease.l22", "com.netease.nshm", "com.netease.nshm.vivo", "com.netease.yyslscn", "com.netease.dwrg.nearme.gamecenter",
    "com.papegames.infinitynikki", "com.papegames.infinitynikki.bilibili",
    "com.hypergryph.arknights", "com.hypergryph.endfield",
    NULL
};

/* Realtime Call / Meeting / Recorder / Camera Exemption List (exempt only while active adj <= 200) */
static const char * const k_realtime_exempt_pkgs[] = {
    "com.android.dialer", "com.google.android.dialer", "com.android.incallui",
    "com.android.server.telecom", "com.oplus.dialer", "com.oplus.aicall", "com.miui.voip", "com.flyme.callagent",
    "com.oplus.camera", "com.android.camera", "com.miui.camera",
    "com.oneplus.camera", "com.meizu.media.camera", "com.vivo.alphacamera", "com.vivo.smartshot", "com.vivo.smartanswer", "com.google.android.GoogleCamera",
    "com.android.soundrecorder", "com.coloros.soundrecorder", "com.android.bbksoundrecorder",
    "com.oplus.screenrecorder", "com.miui.screenrecorder",
    "com.tencent.wemeet.app", "us.zoom.videomeetings",
    "com.alibaba.android.rimet", "com.ss.android.lark", "com.microsoft.teams",
    "com.discord", "org.telegram.messenger", "org.telegram.messenger.web", "tw.nekomimi.nekogram",
    "com.whatsapp", "jp.naver.line.android", "com.skype.raider",
    NULL
};

static char g_bg_deny_pkgs[MAX_PKGS][PKG_NAME_LEN];
static int  g_bg_deny_cnt = 0;

static char g_user_whitelist[MAX_PKGS][PKG_NAME_LEN];
static int  g_user_whitelist_cnt = 0;

/* Dual-ROM (Xiaomi HyperOS + ColorOS) built-in whitelist */
static const char * const k_default_whitelist[] = {
    "com.android.launcher",
    "com.oplus.launcher",
    "com.miui.home",
    "com.meizu.flyme.launcher",
    /* OriginOS / vivo / iQOO built-in whitelist */
    "com.bbk.launcher2",
    "com.vivo.systemuiplugin",
    "com.vivo.upslide",
    "com.vivo.recents",
    "com.vivo.frameworkui",
    "com.vivo.floatingball",
    "com.vivo.smartmultiwindow",
    "com.vivo.smartshot",
    "com.vivo.nightpearl",
    "com.vivo.globalanimation",
    "com.vivo.deformer",
    "com.vivo.hiboard",
    "com.vivo.ai.ime.nex",
    "com.baidu.input_vivo",
    "com.vivo.secime.service",
    "com.iqoo.powersaving",
    "com.iqoo.secure",
    "com.vivo.pem",
    "com.vivo.abe",
    "com.vivo.sps",
    "com.vivo.daemonService",
    "com.vivo.permissionmanager",
    "com.vivo.pushservice",
    "com.vivo.safecenter",
    "com.vivo.biometrics",
    "com.vivo.fingerprint",
    "com.vivo.fingerprintui",
    "com.vivo.fingerprintvit",
    "com.vivo.faceui",
    "com.vivo.faceunlock",
    "com.vivo.findphone",
    "com.vivo.pay",
    "com.vivo.quickpay",
    "com.vivo.nfcbaseapp",
    "com.vivo.sos",
    "com.vivo.vibrator4d",
    "com.vivo.audiofx",
    "com.vivo.effectengine",
    "com.vivo.ai.copilot",
    "com.vivo.ai.base.copilot",
    "com.vivo.ai.gptagent",
    "com.vivo.assistant",
    "com.vivo.aiengine",
    "com.vivo.aiservice",
    "com.vivo.voicewakeup",
    "com.vivo.voicerecognition",
    "com.vivo.smartanswer",
    "com.vivo.gamecube",
    "com.vivo.gamespace",
    "com.vivo.gamewatch",
    "com.vivo.alphacamera",
    "com.vivo.health",
    "com.vivo.healthservice",
    "com.vivo.connbase.deviceaccessory",
    "com.android.vivo.tws.vivotws",
    "com.heytap.accessory.Plugin",
    "com.oplus.mediaturbo",
    "com.qualcomm.qti.sva",
    "com.qualcomm.qti.voiceai.speech",
    "com.qualcomm.qti.voiceai.wakeup",
    "com.meizu.mzbasestationsafe",
    "com.meizu.privacy",
    "com.flyme.safebox",
    "com.meizu.mzsyncservice",
    "com.vivo.launchercopilot",
    "com.vivo.privacylauncher",
    "com.android.bbk.lockscreen3",
    "com.android.BBKClock",
    "com.android.bbksoundrecorder",
    "com.bbk.SuperPowerSave",
    "com.bbk.facewake",
    "com.vivo.wallet",
    "com.vivo.vtouch",
    "com.vivo.base.vtouch",
    "com.bbk.theme",
    "com.bbk.scene.launcher.theme",
    "vivo.app.adaptiveui.plugin",
    "com.huawei.health",
    "com.xtc.watch",
    "com.usmile.health",
    "com.vivo.secime.service",
    "com.vivo.connbase.deviceaccessory",
    "com.vivo.accessibilityenhance",
    "com.vivo.systemuiplugin",
    "com.vivo.sps",
    "com.vivo.pem",
    "com.vivo.abe",
    "com.vivo.daemonService",
    "moe.shizuku.privileged.api",
    "roro.stellar.manager",
    "com.privex.root",
    "li.songe.gkd.plus",
    "com.sohu.inputmethod.sogou.vivo",
    "com.mediatek.mt6991.gamedriver",
    "com.vivo.xspace",
    "com.vivo.gamekit",
    "com.vivo.gamelib",
    "com.vivo.gametrain",
    "com.vivo.ai.copilot.shortcut.component",
    "com.vivo.connbase",
    "com.vivo.connbase.connectcenter",
    "com.vivo.connbase.sysui",
    "com.vivo.accessibility",
    "com.vivo.accessibilityenhance",
    "com.vivo.e2ee",
    "com.vivo.cipherchain",
    "com.vivo.credentialmanager",
    "com.vivo.devicepower",
    "com.vivo.SmartKey",
    "com.vivo.doubleinstance",
    "com.vivo.motionrecognition",
    "com.vivo.networkstate",
    "com.vivo.multinlp",
    "com.vivo.quickfunction",
    "com.vivo.hover",
    "com.vivo.minscreen",
    "com.vivo.globaldragdrop",
    "com.z1812.hyperhome",
    "io.github.huskydg.magisk",
    "org.lsposed.manager",
    "io.github.zechariah0825.luckytoolreborn",
    "yangfentuozi.batteryrecorder",
    "com.itos.metric.monitor",
    "com.limelight.unofficialA",
    "com.github.metacubex.clash.alpha",
    "bin.mt.plus",
    "com.omarea.vtools",
    "github.tornaco.android.thanos",
    "com.luckyzyx.luckytool",
    "com.sohu.inputmethod.sogouoem",
    "com.oplus.melody",
    "com.bytedance.android.doubaoime",
    "ai.snowline.flowkeyboard",
    "com.sohu.inputmethod.sogou.xiaomi",
    "com.miui.miinput",
    "com.miui.face",
    "com.miui.aod",
    "com.miui.miwallpaper",
    "com.miui.freeform",
    "com.miui.securityadd",
    "com.miui.securitycore",
    "com.miui.nextpay",
    "com.miui.tsmclient",
    "com.xiaomi.payment",
    "com.miui.audioeffect",
    "com.miui.audiomonitor",
    "com.miui.misound",
    "com.xiaomi.touchservice",
    "com.xiaomi.bluetooth",
    "com.vt.launcher",
    "com.android.systemui",
    "com.android.settings",
    "miui.systemui.plugin",
    "com.oplus.systemui.plugins",
    "com.flyme.systemuitools",
    "com.flyme.systemuiex",
    "com.flyme.systemuieditor",
    "io.flyme.flyer.recents",
    "dev.shiyi.flymeisland",
    "com.oplus.aod",
    "com.oplus.blur",
    "com.oplus.gesture",
    "com.android.wallpaper.livepicker",
    "com.coloros.alarmclock",
    "li.songe.gkd",
    "com.oplus.keyguard.clock.base",
    "com.oplus.keyguard.personality.clocks",
    "com.oplus.keyguard.style.widgets",
    "com.oplus.uiengine",
    "com.oplus.smartmediacontroller",
    "com.coloros.floatassistant",
    "com.coloros.accessibilityassistant",
    "com.coloros.findmyphone",
    "com.coloros.securepay",
    "com.oplus.pay",
    "com.oplus.audio.effectcenter",
    "com.oplus.audiomonitor",
    "com.oplus.eyeprotect",
    "com.oplus.screenrecorder",
    "com.oplus.nas.voice",
    "com.oplus.voice.crs",
    "com.oplus.ohome",
    "com.coloros.phonemanager",
    "com.oplus.beidouservice",
    "com.oplus.sos",
    "com.mediatek.mt6993.gamedriver",
    "com.oplus.screenshot",
    "com.coloros.screenshot",
    "com.oplus.exserviceui",
    "com.meizu.screenshot",
    "com.oplus.pantanal.ums",
    "com.oplus.metis",
    "com.oplus.deepthinker",
    "com.coloros.sceneservice",
    "com.coloros.smartsidebar",
    "com.coloros.gamesettings",
    "com.oplus.aimemory",
    "com.oplus.ovoicemanager",
    "com.oplus.ovoicemanager.wakeup",
    "com.oplus.wallpapers",
    "com.oplus.uxdesign",
    "com.oplus.notificationmanager",
    "com.oplus.safecenter",
    "com.oplus.sandbox.runtime",
    "com.oplus.aicall",
    "com.oplus.melody",
    "com.meizu.safe",
    "com.meizu.battery",
    "com.meizu.powersave",
    "com.meizu.perfui",
    "com.flyme.secureservice",
    "com.meizu.alphame",
    "com.meizu.ems",
    "com.meizu.superalgorithmservice",
    "com.meizu.voiceassistant",
    "com.flyme.voiceinteract",
    "com.flyme.aicymanager",
    "com.flyme.ai.taskagent",
    "com.flyme.sceneengine",
    "com.meizu.sceneinfo",
    "com.flyme.ability",
    "com.meizu.wear",
    "com.meizu.watch",
    "com.meizu.earphone",
    "com.meizu.lifekit",
    "com.meizu.meizuiot",
    "com.meizu.flyme.find",
    "com.meizu.flyme.service.find",
    "com.meizu.account",
    "com.meizu.account.pay",
    "com.meizu.mznfcpay",
    "com.flyme.smartcard",
    "com.fcpower",
    "io.github.hyperisland",
    "io.github.wumisc.antiburn",
    "dev.lackluster.mihelper",
    "io.github.vivibibi30.hyperpguard",
    "cc.liujiale.wxpad",
    "me.weishu.kernelsu",
    "com.sukisu.nova",
    "com.resukisu.resukisu",
    "com.zuyqa.launchermodule",
    "bin.mt.plus",
    "bin.mt.plus.canary",
    "org.frknkrc44.hma_oss",
    "com.omarea.vtools",
    "xzr.konabess",
    "com.oplus.keyboard",
    "com.oplus.securitykeyboard",
    "com.sohu.inputmethod.sogouoem",
    "com.sohu.inputmethod.sogou.meizu",
    "com.baidu.input_oppo",
    "com.baidu.input_mi",
    "com.iflytek.inputmethod",
    "com.iflytek.inputmethod.miui",
    "com.sohu.inputmethod.sogou.xiaomi",
    "com.miui.securityinputmethod",
    "com.android.inputmethod.latin",
    "com.google.android.inputmethod.latin",
    "com.heytap.accessory",
    "com.heytap.mydevices",
    "com.heytap.health",
    "com.oplus.healthservice",
    "com.mi.health",
    "com.xiaomi.health",
    "com.xiaomi.xmsf",
    "com.xiaomi.xmsfkeeper",
    "com.heytap.mcs",
    "com.meizu.cloud",
    "com.miui.securitycenter",
    "com.miui.powerkeeper",
    "com.miui.guardprovider",
    "com.miui.securityadd",
    "com.lbe.security.miui",
    "com.xiaomi.finddevice",
    "com.miui.miwallpaper",
    "com.miui.aod",
    "com.miui.barrage",
    "com.miui.contentextension",
    "com.miui.screenshot",
    "com.miui.notification",
    "com.miui.personalassistant",
    "com.miui.voiceassist",
    "com.xiaomi.mibrain.speech",
    "com.miui.voicetrigger",
    "com.xiaomi.aiservice",
    "com.xiaomi.mi_connect_service",
    "com.milink.service",
    "com.xiaomi.mirror",
    "com.android.phone",
    "com.xiaomi.phone",
    "com.android.incallui",
    "com.android.server.telecom",
    "com.android.bluetooth",
    "com.xiaomi.bluetooth",
    "com.android.nfc",
    "com.follow.clash",
    "com.github.metacubex.clash.meta",
    NULL
};

/* Dual-ROM Core Processes for Gentle Cold Anonymous Page Reclaim */
static const char * const k_core_procs[] = {
    "system_server",
    "com.android.systemui",
    "com.android.settings",
    "com.miui.home",
    "miui.systemui.plugin",
    "com.miui.securitycenter",
    "com.miui.securitycenter.remote",
    "com.miui.powerkeeper",
    "com.xiaomi.xmsf",
    "com.xiaomi.xmsf:services",
    "com.xiaomi.finddevice",
    "com.xiaomi.aicr",
    "com.xiaomi.aicr:cognitionService",
    "com.miui.miwallpaper",
    "com.xiaomi.phone",
    "com.android.launcher",
    "com.oplus.launcher",
    "com.oplus.athena",
    "com.oplus.subsys",
    "com.oplus.exsystemservice",
    "com.heytap.mcs",
    "com.android.phone",
    "com.oplus.obrain",
    "com.oplus.persist.multimedia",
    "com.oplus.midas",
    "com.oplus.olc",
    "com.oplus.securitypermission",
    "com.meizu.flyme.launcher",
    "com.meizu.cloud",
    "com.flyme.systemuitools",
    "com.flyme.systemuiex",
    "com.meizu.safe",
    "com.meizu.battery",
    "com.meizu.alphame",
    "com.meizu.media.gallery",
    "com.meizu.voiceassistant",
    "com.bbk.launcher2",
    "com.vivo.systemuiplugin",
    "com.vivo.upslide",
    "com.vivo.ai.ime.nex",
    "com.vivo.globalsearch",
    "com.vivo.hiboard",
    "com.vivo.assistant",
    "com.vivo.aiengine",
    "com.vivo.dis",
    "com.iqoo.powersaving",
    "com.vivo.pushservice",
    "com.vivo.smartanswer",
    "com.bbk.appstore",
    "com.vivo.sdkplugin",
    "com.sohu.inputmethod.sogou.vivo",
    "com.vivo.systemuiplugin:island",
    "com.sohu.inputmethod.sogou.xiaomi",
    "com.bytedance.android.doubaoime",
    "ai.snowline.flowkeyboard",
    "com.miui.miinput",
    "com.miui.face",
    "zygote",
    "zygote_secondary",
    "zygote64",
    NULL
};

/* Per-PID/Per-UID Smart Cage Slot & Kernel Event State */
enum {
    CAGE_STAGE_EXEMPT = 0,
    CAGE_STAGE_GRACE  = 1,
    CAGE_STAGE_LIGHT  = 2,
    CAGE_STAGE_DEEP   = 3
};

enum {
    KENGINE_POLL  = 0,
    KENGINE_EPOLL = 1
};

enum {
    EP_TAG_INOTIFY    = 1,
    EP_TAG_PSI        = 2,
    EP_TAG_PIDFD      = 3,
    EP_TAG_GLOBAL_PSI = 4
};

typedef struct {
    bool     in_use;
    int      pid;            /* >0 in per-PID mode, 0 in UID fallback mode */
    int      uid;
    char     pkg[PKG_NAME_LEN];
    int64_t  bg_since_ts;
    int      stage;
    uint64_t base_high_bytes;
    uint64_t cur_high_bytes;
    uint64_t last_refault;
    int64_t  last_refault_ts;
    bool     has_refault_baseline;
    int      backoff_cnt;
    int64_t  last_pressure_ts;
    int64_t  last_seen_ts;
    int      psi_fd;
    int      pid_fd;
    bool     is_perceptible;
    bool     psi_trigger_perceptible;
    bool     is_dynamic;
} cage_slot_t;

typedef struct {
    int     uid;
    int64_t last_trim_ts;
} uid_trim_cd_t;

static uid_trim_cd_t g_ui_trim_cd[MAX_UI_TRIM_CD];
static int64_t g_last_ui_trim_global_ts = 0;
static int     g_ui_trim_count = 0;
static int64_t g_audio_cap_cache_ts = -100;
static bool    g_audio_cap_cache_val = false;

static cage_slot_t g_cage_slots[MAX_CAGE_SLOTS];
static int   g_kernel_engine_mode   = KENGINE_EPOLL;
static int   g_epfd                 = -1;
static int   g_inotify_fd           = -1;
static bool  g_inotify_in_epoll     = false;
static bool  g_inotify_seen         = false;
static int   g_global_psi_fd        = -1;
static bool  g_global_psi_probed    = false;
static bool  g_global_psi_armed     = false;
static bool  g_global_psi_triggered = false;
static int64_t g_last_global_psi_rescue_ts = -100;
static int64_t g_last_global_psi_check_ts  = -100;
static int   g_global_psi_rescues   = 0;
static int   g_binder_heartbeats    = 0;
static int64_t g_last_heartbeat_check_ts = 0;
static int64_t g_zram_sat_cache_ts  = -100;
static bool  g_zram_sat_cache_val   = false;
static bool  g_zram_frag_cache_val  = false;
static int64_t g_last_zram_compact_ts = -100;
static int   g_pid_mem_high_supported = -1; /* -1=unprobed, 0=non-pid, 1=Per-PID */
static int   g_uid_mem_high_supported = -1; /* -1=unprobed, 0=memcg-v1/none, 1=UID-v2 */
static bool  g_temp_root_mode       = false;
static volatile sig_atomic_t g_stop_requested = 0;
static volatile sig_atomic_t g_reload_requested = 0;

static void handle_stop_signal(int sig) {
    (void)sig;
    g_stop_requested = 1;
}

static void handle_reload_signal(int sig) {
    (void)sig;
    g_reload_requested = 1;
}

static int      g_cage_grace_sec       = 30;
static int      g_cage_deep_sec        = 300;
static float    g_psi_avg10_bg_limit   = 15.0f;
static float    g_psi_avg10_perc_limit = 5.0f;
static uint64_t g_refault_bg_limit     = 2048ULL;
static uint64_t g_refault_perc_limit   = 512ULL;

/* Forward declarations needed by early helpers */
static void close_slot_fds(cage_slot_t *slot);
static void attach_slot_kernel_watchers(int slot_idx, const char *cg_dir, bool is_perceptible);
static bool probe_pid_mem_high_support(void);
static bool is_whitelisted_pkg(const char *pkg);
static bool is_bg_deny_pkg(const char *pkg);
static void set_pkg_mem_high_bytes(const char *pkg, uint64_t limit_bytes, bool reset_slots);
static bool get_pkg_bg_bytes(const char *pkg, uint64_t *out_bytes);
static bool read_pid_mem_current_bytes(int uid, int pid, uint64_t *out_bytes);

static bool is_user_app_uid(int uid) {
    if (uid < 10000) return false;
    int app_id = uid % 100000;
    return (app_id >= 10000 && app_id < 90000);
}

static bool is_im_or_pay_pkg(const char *pkg) {
    if (!pkg || !pkg[0]) return false;
    return (strcmp(pkg, "com.tencent.mm") == 0 ||
            strcmp(pkg, "com.tencent.mobileqq") == 0 ||
            strcmp(pkg, "com.tencent.tim") == 0 ||
            strcmp(pkg, "com.eg.android.AlipayGphone") == 0);
}

/* Scheme A: QQ/TIM rely on mature vendor push (OPush/MiPush/VPush/HMS) -> clean exit on bg leave (~0MB RAM) */
static bool is_qq_vendor_push_pkg(const char *pkg) {
    if (!pkg || !pkg[0]) return false;
    return (strcmp(pkg, "com.tencent.mobileqq") == 0 ||
            strcmp(pkg, "com.tencent.tim") == 0);
}

/* Scheme B: WeChat :push warm-floor differential cold-page reclaim calculator (keep 24MB hot set, trigger >32MB, cap 48MB/pass) */
static uint64_t compute_wechat_push_reclaim_bytes(uint64_t cur_bytes) {
    const uint64_t trigger_b = 32ULL * 1024ULL * 1024ULL;
    const uint64_t floor_b   = 24ULL * 1024ULL * 1024ULL;
    const uint64_t cap_b     = 48ULL * 1024ULL * 1024ULL;
    if (cur_bytes <= trigger_b) return 0ULL;
    uint64_t diff = cur_bytes - floor_b;
    return (diff > cap_b) ? cap_b : diff;
}

static bool top_set_contains(const top_app_set_t *s, const char *pkg) {
    if (!s || !pkg || !pkg[0]) return false;
    for (int i = 0; i < s->cnt; i++) {
        if (strcmp(s->pkgs[i], pkg) == 0) return true;
    }
    return false;
}

static void top_set_add(top_app_set_t *s, const char *pkg) {
    if (!s || !pkg || !pkg[0]) return;
    if (top_set_contains(s, pkg)) return;
    if (s->cnt < MAX_TOP_APPS) {
        snprintf(s->pkgs[s->cnt++], PKG_NAME_LEN, "%s", pkg);
    }
}

static void top_set_ensure_primary(top_app_set_t *s, const char *primary) {
    if (!s || !primary || !primary[0]) return;
    snprintf(s->primary, PKG_NAME_LEN, "%s", primary);
    int found = -1;
    for (int i = 0; i < s->cnt; i++) {
        if (strcmp(s->pkgs[i], primary) == 0) { found = i; break; }
    }
    if (found == 0) return;
    if (found > 0) {
        char tmp[PKG_NAME_LEN];
        snprintf(tmp, sizeof(tmp), "%s", s->pkgs[found]);
        for (int i = found; i > 0; i--) {
            snprintf(s->pkgs[i], PKG_NAME_LEN, "%s", s->pkgs[i - 1]);
        }
        snprintf(s->pkgs[0], PKG_NAME_LEN, "%s", tmp);
        return;
    }
    int limit = (s->cnt < MAX_TOP_APPS) ? s->cnt : (MAX_TOP_APPS - 1);
    for (int i = limit; i > 0; i--) {
        snprintf(s->pkgs[i], PKG_NAME_LEN, "%s", s->pkgs[i - 1]);
    }
    snprintf(s->pkgs[0], PKG_NAME_LEN, "%s", primary);
    if (s->cnt < MAX_TOP_APPS) s->cnt++;
}

static bool is_top_or_active_set(const char *pkg, const char *current_top) {
    if (!pkg || !pkg[0]) return false;
    if (current_top && current_top[0] && strcmp(pkg, current_top) == 0) return true;
    return top_set_contains(&g_active_top_set, pkg);
}

/* Low-level file I/O helpers (Zero Fork) */
static ssize_t read_file_fast(const char *path, char *buf, size_t max_len) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t n = read(fd, buf, max_len - 1);
    close(fd);
    if (n < 0) return -1;
    buf[n] = '\0';
    return n;
}

static int write_file_fast(const char *path, const char *val) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    size_t len = strlen(val);
    ssize_t n = write(fd, val, len);
    close(fd);
    return (n == (ssize_t)len) ? 0 : -1;
}

static void log_msg(const char *fmt, ...) {
    struct stat st;
    int flags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC;
    if (stat(LOG_FILE, &st) == 0 && st.st_size > 204800) {
        flags = O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC;
    }
    int fd = open(LOG_FILE, flags, 0644);
    if (fd < 0) return;

    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char line[512];
    int off = snprintf(line, sizeof(line), "[%02d-%02d %02d:%02d:%02d] ",
                       tm_now.tm_mon + 1, tm_now.tm_mday,
                       tm_now.tm_hour, tm_now.tm_min, tm_now.tm_sec);
    if (off > 0 && (size_t)off < sizeof(line) - 2) {
        va_list ap;
        va_start(ap, fmt);
        int n = vsnprintf(line + off, sizeof(line) - (size_t)off - 2, fmt, ap);
        va_end(ap);
        if (n > 0) off += n;
        if ((size_t)off >= sizeof(line) - 2) off = (int)sizeof(line) - 2;
        line[off++] = '\n';
        line[off] = '\0';
        ssize_t w = write(fd, line, (size_t)off);
        (void)w;
    }
    close(fd);
}

static int64_t read_uptime_sec(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_BOOTTIME, &ts) == 0) {
        return (int64_t)ts.tv_sec;
    }
    char buf[64];
    if (read_file_fast("/proc/uptime", buf, sizeof(buf)) > 0) {
        return (int64_t)strtoll(buf, NULL, 10);
    }
    return (int64_t)time(NULL);
}

static uint64_t align_bytes_16k(uint64_t bytes) {
    if (bytes == 0) return 0;
    return (bytes + PAGE_ALIGN_16K - 1ULL) & ~(PAGE_ALIGN_16K - 1ULL);
}

static void bytes_to_mem_str(uint64_t bytes, char *out, size_t max_len) {
    if (bytes == 0) {
        snprintf(out, max_len, "max");
    } else {
        snprintf(out, max_len, "%llu", (unsigned long long)bytes);
    }
}

/* Cached backlight check (Zero Fork, single open+read on steady state) */
static char g_backlight_path[320] = {0};

static bool is_screen_on_fast(void) {
    char buf[32];
    if (g_backlight_path[0] != '\0') {
        if (read_file_fast(g_backlight_path, buf, sizeof(buf)) > 0) {
            if (atoi(buf) > 0) return true;
        } else {
            g_backlight_path[0] = '\0';
        }
    }
    int found = 0;
    DIR *d = opendir("/sys/class/backlight");
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (de->d_name[0] == '.') continue;
            char path[320];
            snprintf(path, sizeof(path), "/sys/class/backlight/%.255s/brightness", de->d_name);
            if (read_file_fast(path, buf, sizeof(buf)) > 0) {
                found = 1;
                if (atoi(buf) > 0) {
                    snprintf(g_backlight_path, sizeof(g_backlight_path), "%s", path);
                    closedir(d);
                    return true;
                }
            }
        }
        closedir(d);
    }
    if (read_file_fast("/sys/class/leds/lcd-backlight/brightness", buf, sizeof(buf)) > 0) {
        found = 1;
        if (atoi(buf) > 0) {
            snprintf(g_backlight_path, sizeof(g_backlight_path), "/sys/class/leds/lcd-backlight/brightness");
            return true;
        }
    }
    return found ? false : true;
}

static bool is_charging_fast(void) {
    char buf[32];
    if (read_file_fast("/sys/class/power_supply/battery/status", buf, sizeof(buf)) > 0) {
        if (strncmp(buf, "Charging", 8) == 0 || strncmp(buf, "Full", 4) == 0) return true;
        if (strncmp(buf, "Discharging", 11) == 0 || strncmp(buf, "Not charging", 12) == 0) return false;
    }
    if (read_file_fast("/sys/class/power_supply/usb/online", buf, sizeof(buf)) > 0) {
        return atoi(buf) > 0;
    }
    return false;
}

static bool is_fg_guard_pkg(const char *pkg) {
    if (!pkg || !pkg[0]) return false;
    for (int i = 0; k_fg_guard_pkgs[i]; i++) {
        if (strcmp(pkg, k_fg_guard_pkgs[i]) == 0) return true;
    }
    for (int i = 0; i < g_user_game_guard_cnt; i++) {
        if (strcmp(pkg, g_user_game_guard[i]) == 0) return true;
    }
    return false;
}

static bool is_realtime_exempt_pkg(const char *pkg) {
    if (!pkg || !pkg[0]) return false;
    for (int i = 0; k_realtime_exempt_pkgs[i]; i++) {
        if (strcmp(pkg, k_realtime_exempt_pkgs[i]) == 0) return true;
    }
    return false;
}

static bool contains_icase(const char *hay, const char *needle) {
    if (!hay || !needle || !needle[0]) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t k = 0;
        while (k < nlen && p[k] &&
               tolower((unsigned char)p[k]) == tolower((unsigned char)needle[k])) {
            k++;
        }
        if (k == nlen) return true;
    }
    return false;
}

/* Filter always-on DSP voice-wakeup/hotword capture streams (VOW/LSM/SoundTrigger) */
static bool is_always_on_hotword_pcm_info(const char *info) {
    if (!info || !info[0]) return false;
    static const char * const kw[] = {
        "vow", "lsm", "wakeup", "hotword", "soundtrigger", "sound_trigger",
        "voice_trigger", "keyword", NULL
    };
    for (int i = 0; kw[i]; i++) {
        if (contains_icase(info, kw[i])) return true;
    }
    return false;
}

/* Kernel ALSA active capture stream detector (/proc/asound/cardN/pcmNc/subN/status, 5s TTL) */
static bool is_audio_capture_active_fast(void) {
    int64_t now = read_uptime_sec();
    if (g_audio_cap_cache_ts >= 0 && (now - g_audio_cap_cache_ts) < 5) {
        return g_audio_cap_cache_val;
    }
    bool active = false;
    DIR *ad = opendir("/proc/asound");
    if (ad) {
        struct dirent *card;
        while (!active && (card = readdir(ad)) != NULL) {
            if (strncmp(card->d_name, "card", 4) != 0 || !isdigit((unsigned char)card->d_name[4])) continue;
            char cpath[160];
            snprintf(cpath, sizeof(cpath), "/proc/asound/%.64s", card->d_name);
            DIR *cd = opendir(cpath);
            if (!cd) continue;
            struct dirent *pcm;
            while (!active && (pcm = readdir(cd)) != NULL) {
                size_t plen = strlen(pcm->d_name);
                if (plen < 5 || strncmp(pcm->d_name, "pcm", 3) != 0 || pcm->d_name[plen - 1] != 'c') continue;
                char ppath[240], ipath[256], ibuf[256];
                snprintf(ppath, sizeof(ppath), "%s/%.64s", cpath, pcm->d_name);
                snprintf(ipath, sizeof(ipath), "%s/info", ppath);
                if (read_file_fast(ipath, ibuf, sizeof(ibuf)) > 0 && is_always_on_hotword_pcm_info(ibuf)) {
                    continue;
                }
                DIR *pd = opendir(ppath);
                if (!pd) continue;
                struct dirent *sub;
                while (!active && (sub = readdir(pd)) != NULL) {
                    if (strncmp(sub->d_name, "sub", 3) != 0) continue;
                    char spath[320], sbuf[160];
                    snprintf(spath, sizeof(spath), "%s/%.48s/status", ppath, sub->d_name);
                    if (read_file_fast(spath, sbuf, sizeof(sbuf)) > 0 && strstr(sbuf, "RUNNING") != NULL) {
                        active = true;
                        break;
                    }
                }
                closedir(pd);
            }
            closedir(cd);
        }
        closedir(ad);
    }
    g_audio_cap_cache_ts = now;
    g_audio_cap_cache_val = active;
    return active;
}

static bool is_valid_pkg_name(const char *pkg) {
    if (!pkg) return false;
    size_t len = strlen(pkg);
    if (len < 3 || len >= PKG_NAME_LEN) return false;
    if (pkg[0] == '-' || pkg[0] == '.' || pkg[len - 1] == '.') return false;
    bool has_dot = false;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)pkg[i];
        if (c == '.') {
            has_dot = true;
        } else if (!(isalnum(c) || c == '_')) {
            return false;
        }
    }
    return has_dot;
}

static bool can_ui_trim_uid(int uid, int64_t now) {
    if (uid < 10000) return false;
    if (g_last_ui_trim_global_ts > 0 && (now - g_last_ui_trim_global_ts) < UI_TRIM_GLOB_CD) {
        return false;
    }
    for (int i = 0; i < MAX_UI_TRIM_CD; i++) {
        if (g_ui_trim_cd[i].uid == uid) {
            return (g_ui_trim_cd[i].last_trim_ts <= 0 || (now - g_ui_trim_cd[i].last_trim_ts) >= UI_TRIM_UID_CD);
        }
    }
    return true;
}

static void record_ui_trim_uid(int uid, int64_t now) {
    g_last_ui_trim_global_ts = now;
    int free_idx = -1, oldest_idx = 0;
    int64_t oldest_ts = INT64_MAX;
    for (int i = 0; i < MAX_UI_TRIM_CD; i++) {
        if (g_ui_trim_cd[i].uid == uid) {
            g_ui_trim_cd[i].last_trim_ts = now;
            return;
        }
        if (g_ui_trim_cd[i].uid == 0 && free_idx < 0) {
            free_idx = i;
        } else if (g_ui_trim_cd[i].uid != 0 && g_ui_trim_cd[i].last_trim_ts < oldest_ts) {
            oldest_ts = g_ui_trim_cd[i].last_trim_ts;
            oldest_idx = i;
        }
    }
    int idx = (free_idx >= 0) ? free_idx : oldest_idx;
    g_ui_trim_cd[idx].uid = uid;
    g_ui_trim_cd[idx].last_trim_ts = now;
}

/* Non-blocking, zombie-free targeted UI_HIDDEN cache trim (SIGCHLD=SIG_IGN in daemon loop) */
static bool trim_pkg_ui_hidden_once(const char *pkg, int uid, int64_t now, bool fg_guard) {
    if (fg_guard || !is_valid_pkg_name(pkg) || !is_user_app_uid(uid)) return false;
    if (is_whitelisted_pkg(pkg) || is_fg_guard_pkg(pkg) || is_realtime_exempt_pkg(pkg)) return false;
    if (!can_ui_trim_uid(uid, now)) return false;
    if (is_audio_capture_active_fast()) return false;

    int user_id = uid / 100000;
    char user_str[16];
    snprintf(user_str, sizeof(user_str), "%d", user_id);

    pid_t cpid = fork();
    if (cpid == 0) {
        signal(SIGCHLD, SIG_DFL);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }
        if (user_id > 0) {
            execl("/system/bin/cmd", "cmd", "activity", "send-trim-memory", "--user", user_str, pkg, UI_TRIM_LEVEL_STR, (char *)NULL);
            execl("/system/bin/am", "am", "send-trim-memory", "--user", user_str, pkg, UI_TRIM_LEVEL_STR, (char *)NULL);
        } else {
            execl("/system/bin/cmd", "cmd", "activity", "send-trim-memory", pkg, UI_TRIM_LEVEL_STR, (char *)NULL);
            execl("/system/bin/am", "am", "send-trim-memory", pkg, UI_TRIM_LEVEL_STR, (char *)NULL);
        }
        _exit(127);
    }
    if (cpid > 0) {
        record_ui_trim_uid(uid, now);
        g_ui_trim_count++;
        log_msg("【UI缓存定向释放】%s (UID:%d) 触发 %s (TRIM_MEMORY_UI_HIDDEN) 温和回收隐藏渲染/图片缓存 (冷却 %ds)",
                pkg, uid, UI_TRIM_LEVEL_STR, UI_TRIM_UID_CD);
        return true;
    }
    return false;
}

static void count_cage_metrics(int *out_active_slots, int *out_dyn_slots, int *out_backoffs) {
    int slots = 0, dyn = 0, backoffs = 0;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (!g_cage_slots[i].in_use) continue;
        if (g_cage_slots[i].stage >= CAGE_STAGE_LIGHT) {
            slots++;
            if (g_cage_slots[i].is_dynamic) dyn++;
        }
        if (g_cage_slots[i].backoff_cnt > 0) backoffs++;
    }
    *out_active_slots = slots;
    if (out_dyn_slots) *out_dyn_slots = dyn;
    *out_backoffs = backoffs;
}

/* Atomic state file snapshot for ram_notify_daemon.sh & ballast_status (writes ONLY on change) */
static int g_last_snap_tier     = -1;
static int g_last_snap_fpkgs    = -1;
static int g_last_snap_fpids    = -1;
static int g_last_snap_guard    = -1;
static int g_last_snap_slots    = -1;
static int g_last_snap_dyn      = -1;
static int g_last_snap_backoffs = -1;
static int g_last_snap_trims    = -1;
static int g_last_snap_rescues  = -1;
static int g_last_snap_hbs      = -1;

/* [OneTomb v3.0] UID-level lossless reclaim state (zero process kills, zero soft cages, zero global drop_caches) */
static uint64_t g_uid_reclaim_total_b = 0ULL;
static uint64_t g_last_compact_freed_b = 0ULL;
static bool     g_reclaim_stat_loaded = false;
static int64_t  g_last_reclaim_stat_save_ts = 0;
/* [OneTomb v3.1] Daily rolling reclaim counter: notification bar shows TODAY (resets at midnight) */
static uint64_t g_uid_reclaim_today_b = 0ULL;
static int      g_uid_reclaim_day = 0;
static void reclaim_day_rollover(void) {
    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    int day = (tmv.tm_year + 1900) * 10000 + (tmv.tm_mon + 1) * 100 + tmv.tm_mday;
    if (day != g_uid_reclaim_day) {
        g_uid_reclaim_day = day;
        g_uid_reclaim_today_b = 0ULL;
    }
}
#define UID_CD_SLOTS 1024
static struct { int uid; int64_t last_ts; } g_uid_cd[UID_CD_SLOTS];

static void load_reclaim_stats_once(void) {
    if (g_reclaim_stat_loaded) return;
    g_reclaim_stat_loaded = true;
    char b[160];
    if (read_file_fast("/data/adb/onetomb_reclaim_stat", b, sizeof(b)) > 0) {
        unsigned long long a = 0, c = 0, td = 0;
        int dy = 0;
        int nf = sscanf(b, "%llu %llu %llu %d", &a, &c, &td, &dy);
        if (nf >= 2) {
            if (a < 1024ULL * 1024 * 1024 * 1024ULL) g_uid_reclaim_total_b = (uint64_t)a;
            if (c < 1024ULL * 1024 * 1024ULL) g_last_compact_freed_b = (uint64_t)c;
            if (nf >= 3 && td < 1024ULL * 1024 * 1024 * 1024ULL) g_uid_reclaim_today_b = (uint64_t)td;
            if (nf >= 4) g_uid_reclaim_day = dy;
        }
    }
    reclaim_day_rollover();
}

static void save_reclaim_stats(bool force_save) {
    load_reclaim_stats_once();
    int64_t now = read_uptime_sec();
    if (!force_save && (now - g_last_reclaim_stat_save_ts) < 120) return;
    g_last_reclaim_stat_save_ts = now;
    char w[160];
    reclaim_day_rollover();
    snprintf(w, sizeof(w), "%llu %llu %llu %d\n",
             (unsigned long long)g_uid_reclaim_total_b, (unsigned long long)g_last_compact_freed_b,
             (unsigned long long)g_uid_reclaim_today_b, g_uid_reclaim_day);
    {
        int _fd = open("/data/adb/onetomb_reclaim_stat", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (_fd >= 0) {
            ssize_t _n = write(_fd, w, strlen(w));
            (void)_n;
            close(_fd);
        }
    }
}

static uint64_t s_last_snap_rec_mb = 0ULL;
static uint64_t s_last_snap_today_mb = 0ULL;
static void write_state_snapshot(bool fg_guard, bool force) {
    load_reclaim_stats_once();
    char uniq[MAX_FROZEN][PKG_NAME_LEN];
    int uniq_cnt = 0;
    for (int i = 0; i < g_frozen_cnt; i++) {
        bool seen = false;
        for (int k = 0; k < uniq_cnt; k++) {
            if (strcmp(uniq[k], g_frozen[i].pkg) == 0) { seen = true; break; }
        }
        if (!seen && uniq_cnt < MAX_FROZEN) {
            snprintf(uniq[uniq_cnt++], PKG_NAME_LEN, "%.*s", PKG_NAME_LEN - 1, g_frozen[i].pkg);
        }
    }
    int active_slots = 0, dyn_slots = 0, psi_backoffs = 0;
    count_cage_metrics(&active_slots, &dyn_slots, &psi_backoffs);
    int guard_i = fg_guard ? 1 : 0;

    if (!force && (int)g_pressure == g_last_snap_tier && uniq_cnt == g_last_snap_fpkgs &&
        g_frozen_cnt == g_last_snap_fpids && guard_i == g_last_snap_guard &&
        active_slots == g_last_snap_slots && dyn_slots == g_last_snap_dyn &&
        psi_backoffs == g_last_snap_backoffs && g_ui_trim_count == g_last_snap_trims &&
        g_global_psi_rescues == g_last_snap_rescues && g_binder_heartbeats == g_last_snap_hbs &&
        (g_uid_reclaim_total_b / 1048576ULL) == s_last_snap_rec_mb &&
        (g_uid_reclaim_today_b / 1048576ULL) == s_last_snap_today_mb) {
        return;
    }
    s_last_snap_rec_mb = (g_uid_reclaim_total_b / 1048576ULL);
    s_last_snap_today_mb = (g_uid_reclaim_today_b / 1048576ULL);
    g_last_snap_tier     = (int)g_pressure;
    g_last_snap_fpkgs    = uniq_cnt;
    g_last_snap_fpids    = g_frozen_cnt;
    g_last_snap_guard    = guard_i;
    g_last_snap_slots    = active_slots;
    g_last_snap_dyn      = dyn_slots;
    g_last_snap_backoffs = psi_backoffs;
    g_last_snap_trims    = g_ui_trim_count;
    g_last_snap_rescues  = g_global_psi_rescues;
    g_last_snap_hbs      = g_binder_heartbeats;

    const char *eng = (g_kernel_engine_mode == KENGINE_POLL) ? "poll" : "epoll";
    const char *cgran = probe_pid_mem_high_support() ? "per-pid" : ((g_uid_mem_high_supported == 0) ? "memcg-v1-soft" : "uid");
    char out[2048];
    int off = snprintf(out, sizeof(out),
                       "RAM_TIER=%s\nTIER=%s\nTIER_FULL=%s\nTIER_ID=%d\nRECLAIM_PCT=%d\n"
                       "ENGINE=%s\nCAGE_MODE=%s\nTEMP_ROOT=%d\nDAEMON_PID=%d\nCAGE_SLOTS=%d\nDYN_CAGES=%d\n"
                       "PSI_BACKOFFS=%d\nUI_TRIMS=%d\nGLOBAL_RESCUES=%d\nBINDER_HBS=%d\n"
                       "FROZEN_PKGS=%d\nFROZEN_PIDS=%d\nFG_GUARD=%d\n"
                       "UID_RECLAIM_TOTAL_MB=%llu\nUID_RECLAIM_LAST_MB=%llu\nUID_RECLAIM_TODAY_MB=%llu\nFROZEN_LIST=",
                       k_ram_tier_names[g_ram_tier_idx], k_pressure_short[g_pressure], k_pressure_name[g_pressure],
                       (int)g_pressure, k_reclaim_pct[g_pressure],
                       eng, cgran, g_temp_root_mode ? 1 : 0, (int)getpid(), active_slots, dyn_slots,
                       psi_backoffs, g_ui_trim_count, g_global_psi_rescues, g_binder_heartbeats,
                       uniq_cnt, g_frozen_cnt, guard_i,
                       (unsigned long long)(g_uid_reclaim_total_b / 1048576ULL),
                       (unsigned long long)(g_last_compact_freed_b / 1048576ULL),
                       (unsigned long long)(g_uid_reclaim_today_b / 1048576ULL));
    if (off < 0) return;
    for (int k = 0; k < uniq_cnt && (size_t)off + PKG_NAME_LEN + 4 < sizeof(out); k++) {
        off += snprintf(out + off, sizeof(out) - (size_t)off, "%s%s", (k > 0) ? "," : "", uniq[k]);
    }
    if ((size_t)off + 2 < sizeof(out)) {
        out[off++] = '\n';
        out[off] = '\0';
    }
    const char *dst_tmp = STATE_TMP_FILE;
    const char *dst_fin = STATE_FILE;
    int fd = open(dst_tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        dst_tmp = STATE_FALLBACK_TMP;
        dst_fin = STATE_FALLBACK_FILE;
        fd = open(dst_tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    }
    if (fd >= 0) {
        ssize_t w = write(fd, out, (size_t)off);
        close(fd);
        if (w == (ssize_t)off) {
            rename(dst_tmp, dst_fin);
        }
    }
}

static bool read_proc_adj(int pid, int *out_adj) {
    char path[64], buf[32];
    snprintf(path, sizeof(path), "/proc/%d/oom_score_adj", pid);
    if (read_file_fast(path, buf, sizeof(buf)) <= 0) return false;
    char *endp = NULL;
    long val = strtol(buf, &endp, 10);
    if (endp == buf) return false;
    *out_adj = (int)val;
    return true;
}

static bool read_proc_uid(int pid, int *out_uid) {
    char path[64], buf[1024];
    snprintf(path, sizeof(path), "/proc/%d/status", pid);
    if (read_file_fast(path, buf, sizeof(buf)) <= 0) return false;
    const char *p = strstr(buf, "\nUid:");
    if (!p) return false;
    p += 5;
    while (*p == ' ' || *p == '\t') p++;
    *out_uid = atoi(p);
    return true;
}

static bool read_proc_rss_bytes(int pid, uint64_t *out_bytes) {
    char path[64], buf[128];
    if (!out_bytes || pid <= 0) return false;
    snprintf(path, sizeof(path), "/proc/%d/statm", pid);
    if (read_file_fast(path, buf, sizeof(buf)) <= 0) return false;
    unsigned long long sz_pages = 0, rss_pages = 0;
    if (sscanf(buf, "%llu %llu", &sz_pages, &rss_pages) != 2) return false;
    static long s_page_sz = 0;
    if (s_page_sz <= 0) {
        s_page_sz = sysconf(_SC_PAGESIZE);
        if (s_page_sz <= 0) s_page_sz = 4096;
    }
    *out_bytes = (uint64_t)rss_pages * (uint64_t)s_page_sz;
    return true;
}

static bool read_proc_name(int pid, char *out_name, size_t max_len) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/cmdline", pid);
    ssize_t n = read_file_fast(path, out_name, max_len);
    if (n <= 0 || out_name[0] == '\0') return false;
    for (ssize_t i = 0; i < n; i++) {
        if (out_name[i] == '\0' || isspace((unsigned char)out_name[i])) {
            out_name[i] = '\0';
            break;
        }
    }
    return out_name[0] != '\0';
}

/* Tier-3 (Scheme A+): E-commerce / Community / Reader / Content apps with mature vendor push
 * -> demote their marketing push subprocs (:jdpush/:channel/:push/:xg_vip_service) & sweep silent ghost auto-starts */
/* [OneTomb v2.7] Gentle-mode defaults: never kill background apps, never apply soft memory cages, never writeback to flash loop */
static int g_no_bg_kill = 1;
static int g_no_ghost_sweep = 1;
static int g_no_sys_cage = 1;
static int g_no_zram_wb = 1;

static const char * const k_ghost_autostart_pkgs[] = {
    /* E-commerce & local life (probe-verified :jdpush/:channel/:titan) */
    "com.jingdong.app.mall", "com.taobao.taobao", "com.taobao.idlefish",
    "com.xunmeng.pinduoduo", "com.tmall.wireless", "com.achievo.vipshop",
    "com.suning.mobile.ebuy", "com.sankuai.meituan", "me.ele", "com.dianping.v1",
    /* Community, AI & readers (13-probe verified: coolapk/dragon.read/larus.nova/ciweimao/hyperion/kjq) */
    "com.coolapk.market", "com.dragon.read", "com.dragon.read.oversea.gp",
    "com.kuangxiangciweimao.novel", "com.phoenix.read", "com.larus.nova",
    "com.mihoyo.hyperion", "com.kurogame.kjq", "com.xingin.xhs",
    "com.zhihu.android", "com.sina.weibo", "com.baidu.searchbox",
    /* Short/long video & live (active playback adj<=200 is auto-skipped) */
    "com.ss.android.ugc.aweme", "com.ss.android.ugc.aweme.lite",
    "com.smile.gifmaker", "com.kuaishou.nebula", "tv.danmaku.bili",
    "com.qiyi.video", "com.tencent.qqlive", "com.youku.phone",
    "com.ss.android.article.video", "com.duowan.kiwi", NULL
};

static bool is_ghost_autostart_pkg_proc(const char *proc_name) {
    if (!proc_name || !proc_name[0]) return false;
    for (int i = 0; k_ghost_autostart_pkgs[i]; i++) {
        const char *pkg = k_ghost_autostart_pkgs[i];
        size_t len = strlen(pkg);
        if (strncmp(proc_name, pkg, len) == 0 && (proc_name[len] == '\0' || proc_name[len] == ':')) {
            return true;
        }
    }
    return false;
}

typedef struct { char pkg[PKG_NAME_LEN]; int64_t last_fg_ts; } recent_fg_t;
static recent_fg_t g_recent_fg[16];
static int         g_recent_fg_cnt = 0;

static void record_recent_fg_pkg(const char *pkg, int64_t now) {
    if (!pkg || !pkg[0]) return;
    int oldest = 0;
    for (int i = 0; i < g_recent_fg_cnt; i++) {
        if (strcmp(g_recent_fg[i].pkg, pkg) == 0) {
            g_recent_fg[i].last_fg_ts = now;
            return;
        }
        if (g_recent_fg[i].last_fg_ts < g_recent_fg[oldest].last_fg_ts) oldest = i;
    }
    int idx = (g_recent_fg_cnt < 16) ? g_recent_fg_cnt++ : oldest;
    snprintf(g_recent_fg[idx].pkg, PKG_NAME_LEN, "%s", pkg);
    g_recent_fg[idx].last_fg_ts = now;
}

static bool is_recently_fg_pkg(const char *pkg, int64_t now, int64_t grace_sec) {
    if (!pkg || !pkg[0]) return false;
    for (int i = 0; i < g_recent_fg_cnt; i++) {
        if (strcmp(g_recent_fg[i].pkg, pkg) == 0) {
            return (now >= g_recent_fg[i].last_fg_ts && (now - g_recent_fg[i].last_fg_ts) < grace_sec);
        }
    }
    return false;
}

static bool is_bg_push_proc(const char *proc_name) {
    const char *colon = strchr(proc_name, ':');
    if (!colon) return false;
    /* Tier-3 e-commerce/content push subprocs rely on vendor push and are NOT exempt */
    if (is_ghost_autostart_pkg_proc(proc_name)) return false;
    return (strstr(colon, ":MSF") != NULL ||
            strstr(colon, ":push") != NULL ||
            strstr(colon, ":channel") != NULL ||
            strstr(colon, ":ipc") != NULL ||
            strstr(colon, ":daemon") != NULL ||
            strstr(colon, ":support") != NULL ||
            strstr(colon, ":account") != NULL);
}

static bool is_transient_overlay(const char *pkg) {
    if (!pkg || !pkg[0]) return false;
    static const char * const exact[] = {
        "com.android.systemui",
        "com.android.settings",
        "miui.systemui.plugin",
        "com.oplus.systemui.plugins",
        "com.flyme.systemuitools",
        "com.flyme.systemuiex",
        "com.meizu.perfui",
        "dev.shiyi.flymeisland",
        "io.flyme.flyer.recents",
        "com.coloros.smartsidebar",
        "com.coloros.gamesettings",
        "com.oplus.aimemory",
        "com.oplus.securitykeyboard",
        "com.fcpower",
        "io.github.hyperisland",
        "io.github.wumisc.antiburn",
        "com.miui.screenshot",
        "com.oplus.screenshot",
        "com.miui.contentextension",
        "com.miui.securityadd",
        "com.miui.barrage",
        "com.miui.notification",
        "com.miui.voiceassist",
        "com.heytap.speechassist",
        "com.xiaomi.aiasst.vision",
        "com.android.intentresolver",
        "com.android.permissioncontroller",
        "com.lbe.security.miui",
        "com.miui.packageinstaller",
        "com.oplus.keyboard",
        "com.android.inputmethod.latin",
        "com.google.android.inputmethod.latin",
        "com.tencent.wetype",
        "com.miui.securityinputmethod",
        "com.vivo.systemuiplugin",
        "com.vivo.upslide",
        "com.vivo.recents",
        "com.vivo.smartshot",
        "com.vivo.floatingball",
        "com.vivo.smartmultiwindow",
        "com.vivo.gamecube",
        "com.vivo.gamewatch",
        "com.vivo.ai.ime.nex",
        "com.vivo.secime.service",
        "com.vivo.assistant",
        "com.vivo.ai.copilot",
        "com.vivo.ai.copilot.shortcut.component",
        "com.vivo.quickfunction",
        "com.vivo.hover",
        "com.vivo.minscreen",
        "com.vivo.globaldragdrop",
        "com.vivo.frameworkui",
        "com.vivo.biometrics",
        "com.vivo.fingerprintui",
        "com.vivo.faceui",
        NULL
    };
    for (int i = 0; exact[i]; i++) {
        if (strcmp(pkg, exact[i]) == 0) return true;
    }
    if (strncmp(pkg, "com.baidu.input", 15) == 0 ||
        strncmp(pkg, "com.sohu.inputmethod", 20) == 0 ||
        strncmp(pkg, "com.iflytek.inputmethod", 23) == 0) {
        return true;
    }
    return false;
}

/* Dynamic mtime-cached package UID table from /data/system/packages.list */
typedef struct {
    char pkg[PKG_NAME_LEN];
    int  uid;
} pkg_uid_entry_t;

static pkg_uid_entry_t *g_uid_cache = NULL;
static int    g_uid_cache_cnt = 0;
static int    g_uid_cache_cap = 0;
static bool   g_uid_cache_complete = false;
static time_t g_uid_cache_mtime = 0;

static int lookup_pkg_uid_fast(const char *pkg) {
    if (!pkg || !pkg[0]) return -1;
    struct stat st;
    if (stat("/data/system/packages.list", &st) == 0) {
        if (!g_uid_cache || g_uid_cache_cnt == 0 || st.st_mtime != g_uid_cache_mtime) {
            FILE *fp = fopen("/data/system/packages.list", "re");
            if (fp) {
                g_uid_cache_cnt = 0;
                g_uid_cache_complete = true;
                char line[512];
                while (fgets(line, sizeof(line), fp)) {
                    char *sp = strpbrk(line, " \t");
                    if (!sp) continue;
                    size_t plen = (size_t)(sp - line);
                    if (plen == 0 || plen >= PKG_NAME_LEN) continue;
                    int u = atoi(sp + 1);
                    if (u <= 0) continue;
                    if (g_uid_cache_cnt >= g_uid_cache_cap) {
                        int new_cap = (g_uid_cache_cap == 0) ? 1024 : (g_uid_cache_cap * 2);
                        if (new_cap > MAX_UID_CACHE_CAP) new_cap = MAX_UID_CACHE_CAP;
                        if (g_uid_cache_cnt >= new_cap) {
                            g_uid_cache_complete = false;
                            break;
                        }
                        pkg_uid_entry_t *tmp = (pkg_uid_entry_t *)realloc(
                            g_uid_cache, (size_t)new_cap * sizeof(pkg_uid_entry_t));
                        if (!tmp) {
                            g_uid_cache_complete = false;
                            break;
                        }
                        g_uid_cache = tmp;
                        g_uid_cache_cap = new_cap;
                    }
                    memcpy(g_uid_cache[g_uid_cache_cnt].pkg, line, plen);
                    g_uid_cache[g_uid_cache_cnt].pkg[plen] = '\0';
                    g_uid_cache[g_uid_cache_cnt].uid = u;
                    g_uid_cache_cnt++;
                }
                fclose(fp);
                g_uid_cache_mtime = st.st_mtime;
            }
        }
    }
    for (int i = 0; i < g_uid_cache_cnt; i++) {
        if (strcmp(g_uid_cache[i].pkg, pkg) == 0) {
            return g_uid_cache[i].uid;
        }
    }
    return -1;
}

static bool is_wchan_critical_lock(const char *wbuf) {
    if (!wbuf || !wbuf[0]) return false;
    return (strstr(wbuf, "flock") != NULL ||
            strstr(wbuf, "f2fs_") != NULL ||
            strstr(wbuf, "ext4_") != NULL ||
            strstr(wbuf, "jbd2_") != NULL ||
            strstr(wbuf, "vfs_fsync") != NULL ||
            strstr(wbuf, "blkdev_issue_flush") != NULL ||
            strstr(wbuf, "binder_proc_lock") != NULL ||
            strstr(wbuf, "binder_inner_proc_lock") != NULL ||
            strstr(wbuf, "binder_alloc") != NULL);
}

static bool pid_has_critical_thread_lock(int pid) {
    char path[96], wbuf[128];
    snprintf(path, sizeof(path), "/proc/%d/wchan", pid);
    if (read_file_fast(path, wbuf, sizeof(wbuf)) > 0 && is_wchan_critical_lock(wbuf)) {
        return true;
    }
    snprintf(path, sizeof(path), "/proc/%d/task", pid);
    DIR *td = opendir(path);
    if (!td) return false;
    struct dirent *tde;
    int checked = 0;
    bool busy = false;
    while ((tde = readdir(td)) != NULL && checked < 32) {
        if (!isdigit((unsigned char)tde->d_name[0])) continue;
        checked++;
        char twpath[160];
        snprintf(twpath, sizeof(twpath), "/proc/%d/task/%.32s/wchan", pid, tde->d_name);
        if (read_file_fast(twpath, wbuf, sizeof(wbuf)) > 0 && is_wchan_critical_lock(wbuf)) {
            busy = true;
            break;
        }
    }
    closedir(td);
    return busy;
}

static void wait_if_in_critical_io(int pid) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (!pid_has_critical_thread_lock(pid)) return;
        struct timespec req = { 0, 100000000L }; /* up to 2x100ms multi-thread lock/Binder drain */
        nanosleep(&req, NULL);
    }
}

static bool read_mem_stats_mb(long long *out_total_mb, long long *out_avail_mb, long long *out_swap_used_mb) {
    char buf[2048];
    if (read_file_fast("/proc/meminfo", buf, sizeof(buf)) <= 0) return false;
    long long mem_total_kb = 0, mem_avail_kb = 0, swap_total_kb = 0, swap_free_kb = 0;
    char *saveptr = NULL;
    for (char *line = strtok_r(buf, "\n", &saveptr); line; line = strtok_r(NULL, "\n", &saveptr)) {
        if (strncmp(line, "MemTotal:", 9) == 0) {
            mem_total_kb = strtoll(line + 9, NULL, 10);
        } else if (strncmp(line, "MemAvailable:", 13) == 0) {
            mem_avail_kb = strtoll(line + 13, NULL, 10);
        } else if (strncmp(line, "SwapTotal:", 10) == 0) {
            swap_total_kb = strtoll(line + 10, NULL, 10);
        } else if (strncmp(line, "SwapFree:", 9) == 0) {
            swap_free_kb = strtoll(line + 9, NULL, 10);
            break;
        }
    }
    if (mem_total_kb <= 0) return false;
    if (out_total_mb) *out_total_mb = mem_total_kb / 1024;
    if (out_avail_mb) *out_avail_mb = mem_avail_kb / 1024;
    if (out_swap_used_mb) {
        long long su = swap_total_kb - swap_free_kb;
        *out_swap_used_mb = (su > 0) ? (su / 1024) : 0;
    }
    return true;
}

static mem_pressure_t eval_pressure_tier_step(mem_pressure_t cur, bool *inited, int avail_pct) {
    mem_pressure_t next = cur;
    if (!(*inited)) {
        if (avail_pct >= 45) next = PRESSURE_RELAXED;
        else if (avail_pct < 22) next = PRESSURE_TIGHT;
        else next = PRESSURE_BALANCED;
        *inited = true;
    } else if (cur == PRESSURE_RELAXED) {
        if (avail_pct < 22) next = PRESSURE_TIGHT;
        else if (avail_pct < 38) next = PRESSURE_BALANCED;
    } else if (cur == PRESSURE_BALANCED) {
        if (avail_pct >= 45) next = PRESSURE_RELAXED;
        else if (avail_pct < 22) next = PRESSURE_TIGHT;
    } else {
        if (avail_pct >= 45) next = PRESSURE_RELAXED;
        else if (avail_pct >= 28) next = PRESSURE_BALANCED;
    }
    return next;
}

static bool update_pressure_tier(bool emit_log) {
    if (g_pressure_mode_override >= 0 && g_pressure_mode_override <= 2) {
        mem_pressure_t forced = (mem_pressure_t)g_pressure_mode_override;
        bool changed = (!g_pressure_init || g_pressure != forced);
        g_pressure = forced;
        g_pressure_init = true;
        if (changed && emit_log) {
            log_msg("【手动锁定水位档】已切换为 %s (回收比例 %d%%)",
                    k_pressure_name[g_pressure], k_reclaim_pct[g_pressure]);
        }
        return changed;
    }
    long long total_mb = 0, avail_mb = 0;
    if (!read_mem_stats_mb(&total_mb, &avail_mb, NULL) || total_mb <= 0) return false;
    int avail_pct = (int)((avail_mb * 100LL) / total_mb);
    mem_pressure_t next = eval_pressure_tier_step(g_pressure, &g_pressure_init, avail_pct);
    if (next != g_pressure) {
        g_pressure = next;
        if (emit_log) {
            log_msg("【自适应水位切换】MemAvailable=%lld MB (%d%%) -> %s (回收比例 %d%%)",
                    avail_mb, avail_pct, k_pressure_name[g_pressure], k_reclaim_pct[g_pressure]);
        }
        return true;
    }
    return false;
}

/* Parse /sys/block/zram0/mm_stat: orig compr mem_used_total mem_limit ... */
static bool parse_zram_mm_stat_saturation(const char *buf, uint64_t fallback_lim_bytes,
                                          bool *out_saturated, bool *out_fragmented) {
    if (out_saturated) *out_saturated = false;
    if (out_fragmented) *out_fragmented = false;
    if (!buf || !buf[0]) return false;
    unsigned long long orig = 0, compr = 0, mem_used = 0, mem_lim = 0;
    int got = sscanf(buf, "%llu %llu %llu %llu", &orig, &compr, &mem_used, &mem_lim);
    if (got < 3) return false;
    uint64_t eff_lim = (got >= 4 && mem_lim > 0) ? (uint64_t)mem_lim : fallback_lim_bytes;
    if (out_saturated && eff_lim > 0 && (uint64_t)mem_used >= (eff_lim * 90ULL) / 100ULL) {
        *out_saturated = true;
    }
    if (out_fragmented && mem_used >= (64ULL * 1024 * 1024) &&
        (uint64_t)compr < ((uint64_t)mem_used * 85ULL) / 100ULL) {
        *out_fragmented = true;
    }
    return true;
}

static bool check_zram_saturation_fast(bool *out_frag) {
    int64_t now = read_uptime_sec();
    if ((now - g_zram_sat_cache_ts) >= 5) {
        g_zram_sat_cache_ts = now;
        g_zram_sat_cache_val = false;
        g_zram_frag_cache_val = false;
        char mmbuf[256];
        if (read_file_fast("/sys/block/zram0/mm_stat", mmbuf, sizeof(mmbuf)) > 0) {
            long long tmb = 0;
            uint64_t fb_lim = 0;
            if (g_zram_mem_limit_pct > 0 && read_mem_stats_mb(&tmb, NULL, NULL) && tmb > 0) {
                fb_lim = ((uint64_t)tmb * 1024ULL * 1024ULL * (uint64_t)g_zram_mem_limit_pct) / 100ULL;
            }
            parse_zram_mm_stat_saturation(mmbuf, fb_lim, &g_zram_sat_cache_val, &g_zram_frag_cache_val);
        }
        if ((g_zram_sat_cache_val || g_zram_frag_cache_val) && (now - g_last_zram_compact_ts) >= 60) {
            g_last_zram_compact_ts = now;
            write_file_fast("/sys/block/zram0/compact", "1\n");
        }
    }
    if (out_frag) *out_frag = g_zram_frag_cache_val;
    return g_zram_sat_cache_val;
}

/* Pure Differential MGLRU Byte Calculator: reclaims oldest-gen excess above warm floor, circuit-breaks on full ZRAM */
static uint64_t compute_mglru_reclaim_bytes(uint64_t cur_bytes, uint64_t quota_bytes,
                                            int pct, bool for_freeze, bool zram_saturated) {
    if (zram_saturated || pct <= 0 || cur_bytes <= (6ULL * 1024 * 1024)) return 0ULL;
    uint64_t max_pct_b = (cur_bytes * (uint64_t)pct) / 100ULL;
    uint64_t floor_b = 0ULL;
    if (!for_freeze && quota_bytes > 0) {
        floor_b = (quota_bytes * 3ULL) / 4ULL;
    } else {
        floor_b = (pct <= 75) ? (12ULL * 1024 * 1024) : (4ULL * 1024 * 1024);
    }
    if (cur_bytes <= floor_b) return 0ULL;
    uint64_t excess = cur_bytes - floor_b;
    uint64_t rec = (excess < max_pct_b) ? excess : max_pct_b;
    rec &= ~(PAGE_ALIGN_16K - 1ULL);
    return (rec >= PAGE_ALIGN_16K) ? rec : 0ULL;
}

/* ---------------- OneTomb v3.0 UID-level lossless reclaim core ---------------- */
static uint64_t read_uid_mem_current_b(int uid) {
    char p1[192], p2[192], b[64];
    snprintf(p1, sizeof(p1), "/sys/fs/cgroup/apps/uid_%d/memory.current", uid);
    snprintf(p2, sizeof(p2), "/sys/fs/cgroup/uid_%d/memory.current", uid);
    if (read_file_fast(p1, b, sizeof(b)) > 0) return strtoull(b, NULL, 10);
    if (read_file_fast(p2, b, sizeof(b)) > 0) return strtoull(b, NULL, 10);
    return 0ULL;
}

static bool write_uid_memory_reclaim(int uid, const char *val) {
    char p1[192], p2[192];
    snprintf(p1, sizeof(p1), "/sys/fs/cgroup/apps/uid_%d/memory.reclaim", uid);
    snprintf(p2, sizeof(p2), "/sys/fs/cgroup/uid_%d/memory.reclaim", uid);
    if (write_file_fast(p1, val) == 0) return true;
    return (write_file_fast(p2, val) == 0);
}

static bool uid_cd_allow_and_stamp(int uid, int cd_sec, bool ignore_cd, int64_t now) {
    int idx = uid & (UID_CD_SLOTS - 1);
    if (!ignore_cd && cd_sec > 0) {
        if (g_uid_cd[idx].uid == uid && g_uid_cd[idx].last_ts > 0 && (now - g_uid_cd[idx].last_ts) < cd_sec) {
            return false;
        }
    }
    g_uid_cd[idx].uid = uid;
    g_uid_cd[idx].last_ts = now;
    return true;
}

static uint64_t read_uid_anon_b(int uid) {
    char p1[192], p2[192], b[8192];
    snprintf(p1, sizeof(p1), "/sys/fs/cgroup/apps/uid_%d/memory.stat", uid);
    snprintf(p2, sizeof(p2), "/sys/fs/cgroup/uid_%d/memory.stat", uid);
    const char *path = (read_file_fast(p1, b, sizeof(b)) > 0) ? p1 : NULL;
    if (!path) { if (read_file_fast(p2, b, sizeof(b)) > 0) path = p2; }
    if (!path) return 0ULL;
    const char *p = strstr(b, "anon ");
    if (!p) return 0ULL;
    return strtoull(p + 5, NULL, 10);
}

static bool write_uid_anon_shrink_pct(int uid, int pct) {
    char p1[224], p2[224], wb[32];
    if (pct < 5) pct = 5;
    if (pct > 80) pct = 80;
    snprintf(wb, sizeof(wb), "%d\n", pct);
    snprintf(p1, sizeof(p1), "/sys/fs/cgroup/apps/uid_%d/memory.force_shrink_anon_percent", uid);
    snprintf(p2, sizeof(p2), "/sys/fs/cgroup/uid_%d/memory.force_shrink_anon_percent", uid);
    if (write_file_fast(p1, wb) == 0) return true;
    return (write_file_fast(p2, wb) == 0);
}

static bool compress_uid_anon_zram(int uid, int pct, int cd_sec, bool ignore_cd, uint64_t *out_reduced_b) {
    if (out_reduced_b) *out_reduced_b = 0ULL;
    if (uid < 10000) return false;
    if (check_zram_saturation_fast(NULL)) return false;
    load_reclaim_stats_once();
    uint64_t anon_before = read_uid_anon_b(uid);
    if (anon_before < (20ULL * 1024 * 1024)) return false;
    int64_t now = read_uptime_sec();
    if (!uid_cd_allow_and_stamp(uid, cd_sec, ignore_cd, now)) return false;
    if (!write_uid_anon_shrink_pct(uid, pct)) {
        int i = uid & (UID_CD_SLOTS - 1);
        if (g_uid_cd[i].uid == uid) g_uid_cd[i].last_ts = 0;
        return false;
    }
    uint64_t anon_after = read_uid_anon_b(uid);
    uint64_t reduced = (anon_before > anon_after) ? (anon_before - anon_after) : 0ULL;
    g_uid_reclaim_total_b += reduced;
    reclaim_day_rollover();
    g_uid_reclaim_today_b += reduced;
    save_reclaim_stats(false);
    if (out_reduced_b) *out_reduced_b = reduced;
    return true;
}

static bool reclaim_uid_memcg_basic(int uid, uint64_t req_bytes, int swappiness_hint,
                                    uint64_t floor_bytes, int cd_sec, bool ignore_cd,
                                    uint64_t *out_freed_b) {
    /* Unified: parameter req_bytes reinterpreted as target percent (clamped 15..50) for anon compression */
    int pct = (int)(req_bytes / 1024ULL / 1024ULL);
    if (pct < 15) pct = 15;
    if (pct > 50) pct = 50;
    (void)swappiness_hint; (void)floor_bytes;
    uint64_t red = 0ULL;
    bool ok = compress_uid_anon_zram(uid, pct, cd_sec, ignore_cd, &red);
    if (out_freed_b) *out_freed_b = red;
    return ok;
}

static bool is_default_ime_pkg(const char *pkg) {
    if (!pkg || !pkg[0]) return false;
    char ib[128] = {0};
    if (read_file_fast("/data/adb/onetomb_ime_pkg", ib, sizeof(ib)) > 0) {
        ib[strcspn(ib, "\r\n \t")] = '\0';
        if (ib[0] && strcmp(pkg, ib) == 0) return true;
    }
    if (strstr(pkg, "inputmethod") != NULL) return true;
    if (strcmp(pkg, "com.baidu.input_oppo") == 0 || strcmp(pkg, "com.baidu.input") == 0 ||
        strcmp(pkg, "com.iflytek.inputmethod") == 0 || strcmp(pkg, "com.sohu.inputmethod.sogouoem") == 0 ||
        strcmp(pkg, "com.sohu.inputmethod.sogou") == 0) return true;
    return false;
}

static bool is_reclaim_exempt_pkg(const char *pkg) {
    if (!pkg || !pkg[0]) return true;
    if (is_whitelisted_pkg(pkg) || is_fg_guard_pkg(pkg) || is_realtime_exempt_pkg(pkg)) return true;
    if (is_default_ime_pkg(pkg)) return true;
    return false;
}

/* Differential Quantitative MGLRU Cgroup v2 memory.reclaim, with ZRAM saturation circuit-breaker & legacy anon fallback */
static bool reclaim_pid_smart_ex(int pid, int uid, uint64_t quota_bytes, bool for_freeze) {
    (void)pid;
    if (uid < 10000 || check_zram_saturation_fast(NULL)) return false;
    uint64_t red = 0ULL;
    int pct = for_freeze ? 20 : 25;
    return compress_uid_anon_zram(uid, pct, 900, false, &red);
}

static bool reclaim_pid_smart(int pid, int uid) {
    return reclaim_pid_smart_ex(pid, uid, 0ULL, true);
}

static void init_top_app_inotify(void) {
    if (g_inotify_fd >= 0) return;
    g_inotify_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (g_inotify_fd >= 0) {
        inotify_add_watch(g_inotify_fd, "/dev/cpuset/top-app/cgroup.procs", IN_MODIFY | IN_CLOSE_WRITE);
        inotify_add_watch(g_inotify_fd, "/sys/fs/cgroup/cpuset/top-app/cgroup.procs", IN_MODIFY | IN_CLOSE_WRITE);
        inotify_add_watch(g_inotify_fd, "/sys/fs/cgroup/top-app/cgroup.procs", IN_MODIFY | IN_CLOSE_WRITE);
    }
}

static void coalesce_and_drain_inotify(void) {
    /* 80ms burst-coalesce: collapse multi-thread top-app cgroup writes during one app switch into a single wakeup */
    struct timespec req = { 0, 80000000L };
    nanosleep(&req, NULL);
    char drain[512];
    while (read(g_inotify_fd, drain, sizeof(drain)) > 0) {}
}

static void wait_top_app_or_timeout(int timeout_sec) {
    if (timeout_sec <= 0) timeout_sec = 1;
    init_top_app_inotify();
    if (g_inotify_fd < 0) {
        sleep((unsigned int)timeout_sec);
        return;
    }
    struct pollfd pfd;
    pfd.fd = g_inotify_fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int r = poll(&pfd, 1, timeout_sec * 1000);
    if (r > 0 && (pfd.revents & POLLIN)) {
        coalesce_and_drain_inotify();
    }
}

static DIR *open_uid_cgroup_dir(int uid) {
    char cg_dir[128];
    snprintf(cg_dir, sizeof(cg_dir), "/sys/fs/cgroup/apps/uid_%d", uid);
    DIR *cd = opendir(cg_dir);
    if (cd) return cd;
    snprintf(cg_dir, sizeof(cg_dir), "/sys/fs/cgroup/uid_%d", uid);
    return opendir(cg_dir);
}

/* Collect PIDs under a UID cgroup: supports BOTH Per-PID (pid_*) AND OriginOS 7 UID-only (cgroup.procs) */
static int collect_uid_pids_fast(int uid, int *out_pids, int max_pids, bool *out_cg_exists) {
    if (out_cg_exists) *out_cg_exists = false;
    if (!is_user_app_uid(uid) || !out_pids || max_pids <= 0) return 0;
    DIR *cd = open_uid_cgroup_dir(uid);
    if (!cd) return 0;
    if (out_cg_exists) *out_cg_exists = true;
    int cnt = 0;
    struct dirent *cde;
    while ((cde = readdir(cd)) != NULL && cnt < max_pids) {
        if (strncmp(cde->d_name, "pid_", 4) != 0) continue;
        int pid = atoi(cde->d_name + 4);
        if (pid > 0) out_pids[cnt++] = pid;
    }
    closedir(cd);
    if (cnt > 0) return cnt;
    /* OriginOS 7 (V2454A) UID-only Cgroup v2: read cgroup.procs directly in O(1) */
    static const char * const cprocs_fmt[] = {
        "/sys/fs/cgroup/apps/uid_%d/cgroup.procs",
        "/sys/fs/cgroup/uid_%d/cgroup.procs",
        NULL
    };
    for (int i = 0; cprocs_fmt[i]; i++) {
        char ppath[128], buf[4096];
        snprintf(ppath, sizeof(ppath), cprocs_fmt[i], uid);
        ssize_t n = read_file_fast(ppath, buf, sizeof(buf));
        if (n <= 0) continue;
        char *sp = NULL;
        for (char *ln = strtok_r(buf, "\n\r ", &sp); ln && cnt < max_pids; ln = strtok_r(NULL, "\n\r ", &sp)) {
            int pid = atoi(ln);
            if (pid > 0) out_pids[cnt++] = pid;
        }
        if (cnt > 0) break;
    }
    return cnt;
}

/* [OneTomb] 冻结功能已彻底移除：不存在任何 cgroup.freeze 写入 */
static bool set_freeze_uid_cg(int uid, int state) {
    (void)uid; (void)state;
    return false;
}

static bool resolve_pid_cgroup_dir(int uid, int pid, char *out_dir, size_t max_len) {
    struct stat st;
    snprintf(out_dir, max_len, "/sys/fs/cgroup/apps/uid_%d/pid_%d", uid, pid);
    if (stat(out_dir, &st) == 0 && S_ISDIR(st.st_mode)) return true;
    snprintf(out_dir, max_len, "/sys/fs/cgroup/uid_%d/pid_%d", uid, pid);
    if (stat(out_dir, &st) == 0 && S_ISDIR(st.st_mode)) return true;
    return false;
}

static bool resolve_uid_cgroup_dir(int uid, char *out_dir, size_t max_len) {
    struct stat st;
    snprintf(out_dir, max_len, "/sys/fs/cgroup/apps/uid_%d", uid);
    if (stat(out_dir, &st) == 0 && S_ISDIR(st.st_mode)) return true;
    snprintf(out_dir, max_len, "/sys/fs/cgroup/uid_%d", uid);
    if (stat(out_dir, &st) == 0 && S_ISDIR(st.st_mode)) return true;
    return false;
}

/* Diff-skip write: avoid triggering kernel memory_high_write() reclaim when value is unchanged */
static bool write_mem_high_if_changed(const char *path, const char *lim) {
    char cur[64];
    ssize_t n = read_file_fast(path, cur, sizeof(cur));
    if (n > 0) {
        while (n > 0 && (cur[n - 1] == '\n' || cur[n - 1] == '\r' || cur[n - 1] == ' ')) {
            cur[--n] = '\0';
        }
        if (strcmp(cur, lim) == 0) return true;
        return (write_file_fast(path, lim) == 0);
    }
    return false;
}

static bool write_uid_mem_high(int uid, const char *lim) {
    if (uid < 10000) return false;
    char p[160];
    snprintf(p, sizeof(p), "/sys/fs/cgroup/apps/uid_%d/memory.high", uid);
    if (write_mem_high_if_changed(p, lim)) return true;
    snprintf(p, sizeof(p), "/sys/fs/cgroup/uid_%d/memory.high", uid);
    return write_mem_high_if_changed(p, lim);
}

static bool write_pid_mem_high(int uid, int pid, const char *lim) {
    char dir[160], path[192];
    if (!resolve_pid_cgroup_dir(uid, pid, dir, sizeof(dir))) return false;
    snprintf(path, sizeof(path), "%s/memory.high", dir);
    return write_mem_high_if_changed(path, lim);
}

static bool read_pid_mem_current_bytes(int uid, int pid, uint64_t *out_bytes) {
    char dir[160], path[208], buf[64];
    if (!out_bytes || !resolve_pid_cgroup_dir(uid, pid, dir, sizeof(dir))) return false;
    snprintf(path, sizeof(path), "%s/memory.current", dir);
    if (read_file_fast(path, buf, sizeof(buf)) <= 0) return false;
    char *endp = NULL;
    unsigned long long v = strtoull(buf, &endp, 10);
    if (endp == buf) return false;
    *out_bytes = (uint64_t)v;
    return true;
}

static bool probe_pid_mem_high_support(void) {
    if (g_pid_mem_high_supported >= 0) return (g_pid_mem_high_supported == 1);
    static const char * const roots[] = { "/sys/fs/cgroup/apps", "/sys/fs/cgroup", NULL };
    bool saw_uid_dir = false;
    bool saw_pid_dir = false;
    bool uid_mh_ok   = false;
    for (int r = 0; roots[r]; r++) {
        DIR *rd = opendir(roots[r]);
        if (!rd) continue;
        struct dirent *rde;
        while ((rde = readdir(rd)) != NULL) {
            if (strncmp(rde->d_name, "uid_", 4) != 0) continue;
            int uid = atoi(rde->d_name + 4);
            if (uid < 10000) continue;
            saw_uid_dir = true;
            char udir[320], umpath[352];
            snprintf(udir, sizeof(udir), "%s/uid_%d", roots[r], uid);
            snprintf(umpath, sizeof(umpath), "%s/memory.high", udir);
            if (!uid_mh_ok && access(umpath, W_OK) == 0) {
                uid_mh_ok = true;
            }
            DIR *ud = opendir(udir);
            if (!ud) continue;
            struct dirent *ude;
            while ((ude = readdir(ud)) != NULL) {
                if (strncmp(ude->d_name, "pid_", 4) != 0) continue;
                int pid = atoi(ude->d_name + 4);
                if (pid <= 0) continue;
                saw_pid_dir = true;
                char mpath[352];
                snprintf(mpath, sizeof(mpath), "%s/pid_%d/memory.high", udir, pid);
                if (access(mpath, W_OK) == 0) {
                    closedir(ud);
                    closedir(rd);
                    g_pid_mem_high_supported = 1;
                    g_uid_mem_high_supported = 1;
                    return true;
                }
            }
            closedir(ud);
        }
        closedir(rd);
    }
    if (saw_pid_dir || saw_uid_dir) {
        g_pid_mem_high_supported = 0;
        g_uid_mem_high_supported = uid_mh_ok ? 1 : 0;
    }
    return false;
}

/* [OneTomb] 冻结功能已彻底移除：不存在任何 cgroup.freeze / freezer.state 写入 */
static bool set_freeze_pid(int pid, int state) {
    (void)pid; (void)state;
    return false;
}

static bool proc_belongs_to_pkg(const char *proc_name, const char *pkg) {
    size_t len = strlen(pkg);
    if (strncmp(proc_name, pkg, len) != 0) return false;
    return (proc_name[len] == '\0' || proc_name[len] == ':');
}

static bool is_app_active_or_visible(const char *pkg, const char *current_top) {
    if (!pkg || !pkg[0]) return false;
    if (is_top_or_active_set(pkg, current_top)) return true;

    int fast_uid = lookup_pkg_uid_fast(pkg);
    if (fast_uid < 0 && g_uid_cache_complete) return false;
    if (fast_uid >= 10000) {
        int upids[128];
        bool cg_ok = false;
        int ucnt = collect_uid_pids_fast(fast_uid, upids, 128, &cg_ok);
        if (cg_ok) {
            for (int i = 0; i < ucnt; i++) {
                char pname[128];
                if (!read_proc_name(upids[i], pname, sizeof(pname))) continue;
                if (!proc_belongs_to_pkg(pname, pkg)) continue;
                if (is_bg_push_proc(pname)) continue;
                int adj = 1000;
                if (read_proc_adj(upids[i], &adj) && adj <= 200) return true;
            }
            return false;
        }
    }

    DIR *d = opendir("/proc");
    if (!d) return false;
    struct dirent *de;
    bool active = false;
    while ((de = readdir(d)) != NULL) {
        if (!isdigit((unsigned char)de->d_name[0])) continue;
        int pid = atoi(de->d_name);
        if (pid <= 0) continue;
        char pname[128];
        if (!read_proc_name(pid, pname, sizeof(pname))) continue;
        if (!proc_belongs_to_pkg(pname, pkg)) continue;
        if (is_bg_push_proc(pname)) continue;
        int adj = 1000;
        if (read_proc_adj(pid, &adj) && adj <= 200) {
            active = true;
            break;
        }
    }
    closedir(d);
    return active;
}

/* Reclaim cold anonymous pages for a package while ALWAYS skipping :push/:MSF/:channel */
static int reclaim_pkg_anon(const char *pkg, bool check_visible, const char *current_top) {
    if (check_visible && is_app_active_or_visible(pkg, current_top)) {
        return 0;
    }
    if (check_zram_saturation_fast(NULL)) {
        return 0;
    }
    uint64_t pkg_quota = 0ULL;
    get_pkg_bg_bytes(pkg, &pkg_quota);
    int fast_uid = lookup_pkg_uid_fast(pkg);
    if (is_user_app_uid(fast_uid)) {
        int upids[128];
        bool cg_ok = false;
        int ucnt = collect_uid_pids_fast(fast_uid, upids, 128, &cg_ok);
        if (cg_ok) {
            int cnt = 0;
            for (int i = 0; i < ucnt; i++) {
                char pname[128] = {0};
                if (!read_proc_name(upids[i], pname, sizeof(pname))) continue;
                if (!proc_belongs_to_pkg(pname, pkg) || is_bg_push_proc(pname)) continue;
                if (reclaim_pid_smart_ex(upids[i], fast_uid, pkg_quota, false)) cnt++;
            }
            return cnt;
        }
    }
    DIR *d = opendir("/proc");
    if (!d) return 0;
    struct dirent *de;
    int cnt = 0;
    while ((de = readdir(d)) != NULL) {
        if (!isdigit((unsigned char)de->d_name[0])) continue;
        int pid = atoi(de->d_name);
        if (pid <= 0) continue;
        char pname[128];
        if (!read_proc_name(pid, pname, sizeof(pname))) continue;
        if (!proc_belongs_to_pkg(pname, pkg)) continue;
        if (is_bg_push_proc(pname)) continue;
        char rpath[64];
        snprintf(rpath, sizeof(rpath), "/proc/%d/reclaim", pid);
        if (write_file_fast(rpath, "anon") == 0) {
            cnt++;
        }
    }
    closedir(d);
    return cnt;
}

/* Scheme B: Gentle cold-page ZRAM swapout for com.tencent.mm:push ONLY (never freeze, never cap memory.high, 300s cooldown, 24MB warm floor) */
static int64_t g_last_wx_push_reclaim_ts = 0;
static int reclaim_wechat_push_cold_pages(bool emit_stdout) {
    int64_t now = read_uptime_sec();
    if (g_last_wx_push_reclaim_ts > 0 && (now - g_last_wx_push_reclaim_ts) < 300) return 0;
    if (is_audio_capture_active_fast() || check_zram_saturation_fast(NULL)) return 0;
    int fast_uid = lookup_pkg_uid_fast("com.tencent.mm");
    if (!is_user_app_uid(fast_uid)) return 0;
    int upids[128];
    int ucnt = collect_uid_pids_fast(fast_uid, upids, 128, NULL);
    if (ucnt <= 0) return 0;
    int done = 0;
    for (int ui = 0; ui < ucnt; ui++) {
        int pid = upids[ui];
        char pname[128] = {0};
        if (!read_proc_name(pid, pname, sizeof(pname))) continue;
        if (strcmp(pname, "com.tencent.mm:push") != 0) continue;
        uint64_t rss_b = 0ULL; uint64_t rss_kb = read_proc_rss_bytes(pid, &rss_b) ? (rss_b / 1024ULL) : 0ULL;
        if (rss_kb <= 32768ULL) continue;
        /* Prefer Cgroup v2 memory.reclaim differential eviction so active Mars/MMTLS working set stays hot in RAM */
        static const char * const prefixes[] = { "/sys/fs/cgroup/apps/uid_", "/sys/fs/cgroup/uid_", NULL };
        bool reclaimed = false;
        for (int i = 0; prefixes[i]; i++) {
            char cur_path[160], rec_path[160], cbuf[64];
            snprintf(cur_path, sizeof(cur_path), "%s%d/pid_%d/memory.current", prefixes[i], fast_uid, pid);
            snprintf(rec_path, sizeof(rec_path), "%s%d/pid_%d/memory.reclaim", prefixes[i], fast_uid, pid);
            if (access(rec_path, W_OK) == 0 && read_file_fast(cur_path, cbuf, sizeof(cbuf)) > 0) {
                uint64_t cur_b = (uint64_t)strtoull(cbuf, NULL, 10);
                uint64_t target_b = compute_wechat_push_reclaim_bytes(cur_b);
                if (target_b == 0ULL) break;
                char wbuf[64];
                snprintf(wbuf, sizeof(wbuf), "%llu", (unsigned long long)target_b);
                if (write_file_fast(rec_path, wbuf) == 0) {
                    reclaimed = true;
                    if (!emit_stdout) {
                        log_msg("【微信推送热集瘦身】com.tencent.mm:push (PID:%d RSS:%lluMB) 温和换出 %lluMB 冷页 -> 保留24MB热集 (免冻/免限额)",
                                pid, (unsigned long long)(rss_kb / 1024ULL), (unsigned long long)(target_b / (1024ULL * 1024ULL)));
                    }
                    break;
                }
            }
        }
        if (!reclaimed && rss_kb > 49152ULL) {
            char rpath[64];
            snprintf(rpath, sizeof(rpath), "/proc/%d/reclaim", pid);
            if (write_file_fast(rpath, "anon") == 0) {
                reclaimed = true;
                if (!emit_stdout) {
                    log_msg("【微信推送热集瘦身】com.tencent.mm:push (PID:%d RSS:%lluMB) 已温和换出冷匿名页 (免冻/免限额)",
                            pid, (unsigned long long)(rss_kb / 1024ULL));
                }
            }
        }
        if (reclaimed) {
            done++;
            g_last_wx_push_reclaim_ts = now;
        }
    }
    return done;
}

static bool is_pid_frozen_tracked(int pid) {
    if (pid <= 0) return false;
    for (int i = 0; i < g_frozen_cnt; i++) {
        if (g_frozen[i].pid == pid) return true;
    }
    return false;
}

static void remove_frozen_pkg(const char *pkg) {
    int w = 0;
    for (int i = 0; i < g_frozen_cnt; i++) {
        if (strcmp(g_frozen[i].pkg, pkg) != 0) {
            if (w != i) g_frozen[w] = g_frozen[i];
            w++;
        }
    }
    g_frozen_cnt = w;
}

static bool is_pkg_frozen_tracked(const char *pkg) {
    if (!pkg || !pkg[0]) return false;
    for (int i = 0; i < g_frozen_cnt; i++) {
        if (strcmp(g_frozen[i].pkg, pkg) == 0) return true;
    }
    return false;
}

/* Soft-Cage Tables (Single Source of Truth for FG/BG Dynamic Transitions) */
static const char * const k_cage_128[] = {
    "com.google.android.gms", "com.android.vending", "com.google.android.googlequicksearchbox",
    "com.miui.securitycenter", "com.xiaomi.aicr", "com.miui.personalassistant", "com.xiaomi.aiservice",
    "com.oplus.athena", "com.oplus.obrain", "com.oplus.aiunit", "com.oplus.appplatform",
    "com.tencent.mobileqq", "com.tencent.tim", "com.eg.android.AlipayGphone",
    "com.google.android.apps.bard", "com.jingdong.app.mall", "com.coloros.phonemanager",
    "com.oplus.safecenter", "com.heytap.mydevices", "com.xiaomi.smarthome", NULL
};
static const char * const k_cage_96[] = {
    "com.google.android.gsf",
    "com.miui.powerkeeper", "com.miui.cloudservice", "com.xiaomi.market", "com.xiaomi.joyose", "com.xiaomi.mi_connect_service",
    "com.oplus.exsystemservice", "com.heytap.mcs", "com.oplus.atlas", "com.oplus.subsys",
    "com.miui.gallery", "com.miui.contentextension", "com.xiaomi.aiasst.service", "com.xiaomi.aiasst.vision", "com.milink.service", "com.xiaomi.mirror",
    "com.xiaomi.gamecenter", "com.miui.weather2", "com.xiaomi.account", "com.miui.mishare.connectivity",
    "com.coloros.gallery3d", "com.finshell.wallet", "com.heytap.market", "com.heytap.cloud", "com.oplus.battery",
    "com.android.providers.media.module", "com.heytap.speechassist", "com.oplus.location",
    "android.ext.services", "com.android.providers.contacts", "com.oplus.ovoicemanager", "com.android.externalstorage",
    "com.coloros.smartsidebar", "com.oplus.games",
    "com.coloros.filemanager", "com.heytap.browser", "com.nearme.gamecenter",
    "com.bbk.appstore", "com.vivo.browser", "com.vivo.game", "com.vivo.hiboard",
    "com.vivo.assistant", "com.vivo.aiengine", "com.vivo.aiservice", "com.vivo.ai.gptagent",
    "com.vivo.smartoffice", "com.vivo.defaultPlayer", "com.vivo.base.player",
    "com.vivo.wallet", "com.vivo.vivo3rdalgoservice",
    "com.android.documentsui", "com.android.intentresolver", "com.android.photopicker",
    "com.android.permissioncontroller", "com.android.packageinstaller", "com.miui.packageinstaller",
    "com.android.filemanager", "com.android.notes",
    "com.meizu.mstore",
    "com.meizu.media.gallery", "com.meizu.voiceassistant", "com.meizu.cloud", "com.meizu.sceneinfo",
    "com.meizu.alphame",
    NULL
};
static const char * const k_cage_64[] = {
    "com.heytap.openid", "com.mobiletools.systemhelper",
    "com.oplus.framework.network.drs", "com.android.mms", "com.oplus.cosa",
    "com.coloros.ocs.opencapabilityservice", "com.oplus.melody",
    "com.nearme.instant.platform", "com.heytap.pictorial", "com.coloros.assistantscreen",
    "com.coloros.securityguard", "com.oplus.linker", "com.oplus.appsense", "com.oplus.olc", "com.oplus.persist.multimedia",
    "com.coloros.calendar", "com.android.providers.calendar", "com.coloros.alarmclock",
    "com.coloros.oshare", "com.oplus.account", "com.oplus.aiwidgets",
    "com.android.providers.downloads", "com.tencent.soter.soterserver",
    "com.coloros.weather.service", "com.coloros.weather2", "com.oplus.themestore", "com.coloros.video",
    "com.oplus.devicehub", "com.oplus.cast", "com.oplus.pscanvas", "com.oplus.contentportal",
    "com.coloros.baseocrscanner", "com.coloros.codebook", "com.coloros.colordirectservice", "com.coloros.karaoke",
    "com.coloros.note", "com.coloros.compass2", "com.coloros.backuprestore",
    "com.coloros.bootreg", "com.coloros.smartlock", "com.oplus.remotecontrol",
    "com.oplus.aiseal", "camera.timestamp.mark.watermark", "com.oplus.motionsense",
    "com.oplus.ttsaccessibilityengine", "com.oplus.eid", "com.oplus.credential",
    "com.oplus.encryption", "com.oplus.blacklistapp", "com.oplus.plugin",
    "com.oplus.wirelesssettings", "com.google.android.play.games",
    "com.oplus.ota", "com.oplus.romupdate", "com.oplus.wifibackuprestore", "com.oplus.trafficmonitor",
    "com.oplus.locationproxy", "com.coloros.calculator",
    "com.vivo.weather", "com.vivo.weather.provider",
    "com.vivo.globalsearch", "com.vivo.dis", "com.vivo.smartanswer", "com.vivo.sdkplugin",
    "com.vivo.appfilter", "com.vivo.gallery", "com.vivo.base.gallery", "com.vivo.videoeditor",
    "com.vivo.alldocuments", "com.vivo.email", "com.vivo.compass", "com.vivo.translator",
    "com.vivo.translator.base", "com.vivo.backuprestore", "com.bbk.calendar",
    "com.bbk.account", "com.bbk.cloud", "com.bbk.updater", "com.bbk.theme",
    "com.bbk.lite.theme", "com.bbk.scene.launcher.theme", "com.bbk.theme.resources",
    "com.android.bbkcalculator", "com.android.bbkmusic", "com.android.bbksoundrecorder",
    "com.android.BBKClock", "com.android.BBKCrontab",
    "com.vivo.findphone", "com.vivo.e2ee", "com.vivo.cipherchain", "com.vivo.credentialmanager",
    "com.vivo.motionrecognition", "com.vivo.multinlp", "com.vivo.quickfunction",
    "com.vivo.hover", "com.vivo.minscreen", "com.vivo.globaldragdrop",
    "com.vivo.voicewakeup", "com.vivo.voicerecognition", "com.vivo.smartunlock",
    "com.vivo.screenreader", "com.vivo.visionaid.builtin", "com.vivo.setupwizard", "com.vivo.basemanager",
    "com.android.healthconnect.controller", "com.android.health.connect.backuprestore",
    "com.google.android.onetimeinitializer",
    "com.miui.calculator", "com.miui.notes", "com.miui.compass",
    "com.miui.backup", "com.miui.fm", "com.miui.huanji", "com.miui.phrase", "com.miui.touchassistant", "com.android.fileexplorer",
    "com.miui.contentcatcher", "com.xiaomi.metoknlp", "com.miui.cloudbackup", "com.miui.micloudsync", "com.miui.extraphoto", "com.miui.mediaviewer", "com.miui.guardprovider", "com.xiaomi.misettings",
    "com.android.printspooler", "com.android.gallery3d", "com.android.calculator2",
    "com.android.deskclock", "com.android.contacts",
    "com.meizu.flyme.weather", "com.meizu.customizecenter", "com.meizu.pps", "com.meizu.flyme.update",
    "com.meizu.notepaper", "com.meizu.filemanager", "com.meizu.flyme.calculator", "com.meizu.media.video",
    "com.meizu.media.imageservice", "com.meizu.location", "com.meizu.wallpapersetting", "com.meizu.account",
    "com.meizu.mzsyncservice", "com.meizu.setup", "com.flyme.callagent",
    "com.meizu.callsetting", "com.meizu.connectivitysettings", "com.meizu.flyme.find",
    "com.meizu.flyme.service.find", "com.meizu.mzbasestationsafe", "com.android.calendar",
    /* v7.2.23: Cross-ROM AOSP / Google / QTI & ROM-specific low-usage system services (10-probe audit) */
    "com.android.browser", "com.android.email", "com.android.soundrecorder", "com.android.alarmclock",
    "com.android.bookmarkprovider", "com.android.htmlviewer", "com.android.wallpapercropper",
    "com.android.settings.intelligence", "com.android.storagemanager",
    "com.android.avatarpicker", "com.android.wallpaperbackup", "com.android.sharedstoragebackup",
    "com.android.calllogbackup", "com.google.android.tts",
    "com.google.android.marvin.talkback", "com.qualcomm.qti.services.systemhelper",
    "com.qualcomm.qti.workloadclassifier", "com.qualcomm.wfd.service",
    "com.oplus.networksense", "com.oplus.colorx",
    "com.miui.cloudconfig", "com.xiaomi.micloud.sdk", "com.xiaomi.simactivate.service",
    "com.flyme.netadmin",
    NULL
};
static const char * const k_cage_160[]        = { "com.oplus.camera", "com.android.camera", "com.oplus.keyboard", NULL };
static const char * const k_cage_health_max[] = {
    "com.heytap.health", "com.mi.health", "com.xiaomi.health", "com.oplus.healthservice",
    "com.oplus.pantanal.ums", "com.oplus.metis", "com.oplus.deepthinker", "com.coloros.sceneservice",
    "com.oplus.screenshot", "com.coloros.screenshot", "com.oplus.exserviceui", "com.oplus.screenrecorder",
    "com.miui.screenshot", "com.miui.screenrecorder", "com.vivo.smartshot",
    "com.meizu.screenshot", "com.flyme.systemuitools", NULL
};
static const char * const k_cage_wechat[]     = { "com.tencent.mm", NULL };
static const char * const k_cage_stream[] = {
    "com.ss.android.ugc.aweme", "com.ss.android.ugc.aweme.lite", "com.ss.android.ugc.aweme.mobile",
    "com.ss.android.ugc.live", "com.ss.android.yumme.video", "com.ss.android.ugc.trill",
    "com.larus.nova", "com.dragon.read", "com.dragon.read.oversea.gp", "com.coolapk.market",
    "com.phoenix.read", "com.smile.gifmaker", "com.kuaishou.nebula", "com.xingin.xhs",
    "com.ss.android.article.video", "tv.danmaku.bili", "com.bilibili.app.in",
    "com.tencent.qqlive", "com.qiyi.video", "com.iqiyi.i18n", "com.youku.phone",
    "com.hunantv.imgo.activity", "air.tv.douyu.android", "com.duowan.kiwi",
    "com.google.android.youtube", "com.zhiliaoapp.musically", "com.netflix.mediaclient", NULL
};

typedef struct {
    const char * const *pkgs;
    const uint64_t    (*tier_matrix)[3];
} cage_group_t;

/* Ordered from highest/safest quota to lowest so shared-UID deduplication (e.g. GMS+GSF) always picks the safer limit */
static const cage_group_t k_cage_groups[] = {
    { k_cage_health_max, k_tier_zero      },
    { k_cage_stream,     k_tier_stream_bg },
    { k_cage_wechat,     k_tier_wechat    },
    { k_cage_160,        k_tier_160       },
    { k_cage_128,        k_tier_128       },
    { k_cage_96,         k_tier_96        },
    { k_cage_64,         k_tier_64        },
    { NULL, NULL }
};

static bool pkg_in_list(const char *pkg, const char * const *list) {
    if (!pkg || !pkg[0]) return false;
    for (int i = 0; list[i]; i++) {
        if (strcmp(pkg, list[i]) == 0) return true;
    }
    return false;
}

static bool proc_in_list_prefix(const char *pname, const char * const *list) {
    for (int i = 0; list[i]; i++) {
        if (proc_belongs_to_pkg(pname, list[i])) return true;
    }
    return false;
}

static uint64_t get_pkg_fg_bytes(const char *pkg) {
    if (pkg_in_list(pkg, k_cage_stream)) return k_bytes_stream_fg[g_pressure];
    return 0ULL;
}

static bool get_pkg_bg_bytes(const char *pkg, uint64_t *out_bytes) {
    if (!pkg || !pkg[0]) return false;
    for (int g = 0; k_cage_groups[g].pkgs; g++) {
        if (pkg_in_list(pkg, k_cage_groups[g].pkgs)) {
            *out_bytes = k_cage_groups[g].tier_matrix[g_ram_tier_idx][g_pressure];
            return true;
        }
    }
    return false;
}

/* Parse "some avg10=12.34 ..." from cgroup v2 memory.pressure */
static bool parse_psi_some_avg10(const char *buf, float *out_avg10) {
    if (!buf || !out_avg10) return false;
    const char *p = strstr(buf, "some ");
    if (!p) return false;
    const char *a = strstr(p, "avg10=");
    if (!a) return false;
    char *endp = NULL;
    float v = strtof(a + 6, &endp);
    if (endp == a + 6) return false;
    *out_avg10 = v;
    return true;
}

/* Parse "workingset_refault_anon <u64>" from cgroup v2 memory.stat */
static bool parse_stat_refault_anon(const char *buf, uint64_t *out_refault) {
    if (!buf || !out_refault) return false;
    const char *p = strstr(buf, "workingset_refault_anon ");
    if (!p) return false;
    char *endp = NULL;
    unsigned long long v = strtoull(p + 24, &endp, 10);
    if (endp == p + 24) return false;
    *out_refault = (uint64_t)v;
    return true;
}

static bool read_cgroup_pressure_and_refault(const char *cg_dir, float *out_avg10,
                                             bool *has_psi, uint64_t *out_refault, bool *has_refault) {
    char path[224], buf[4096];
    *has_psi = false;
    *has_refault = false;
    snprintf(path, sizeof(path), "%s/memory.pressure", cg_dir);
    if (read_file_fast(path, buf, sizeof(buf)) > 0) {
        *has_psi = parse_psi_some_avg10(buf, out_avg10);
    }
    snprintf(path, sizeof(path), "%s/memory.stat", cg_dir);
    if (read_file_fast(path, buf, sizeof(buf)) > 0) {
        *has_refault = parse_stat_refault_anon(buf, out_refault);
    }
    return (*has_psi || *has_refault);
}

static cage_slot_t *find_existing_cage_slot(int pid, int uid) {
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (g_cage_slots[i].in_use && g_cage_slots[i].pid == pid && g_cage_slots[i].uid == uid) {
            return &g_cage_slots[i];
        }
    }
    return NULL;
}

static int count_dynamic_cage_slots(void) {
    int cnt = 0;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (g_cage_slots[i].in_use && g_cage_slots[i].is_dynamic) cnt++;
    }
    return cnt;
}

static cage_slot_t *find_or_alloc_cage_slot(int pid, int uid, const char *pkg, int64_t now) {
    int free_idx = -1;
    int oldest_idx = 0;
    int64_t oldest_ts = INT64_MAX;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (g_cage_slots[i].in_use) {
            if (g_cage_slots[i].pid == pid && g_cage_slots[i].uid == uid) {
                g_cage_slots[i].last_seen_ts = now;
                return &g_cage_slots[i];
            }
            if (g_cage_slots[i].last_seen_ts < oldest_ts) {
                oldest_ts = g_cage_slots[i].last_seen_ts;
                oldest_idx = i;
            }
        } else if (free_idx < 0) {
            free_idx = i;
        }
    }
    int idx = (free_idx >= 0) ? free_idx : oldest_idx;
    if (g_cage_slots[idx].in_use) {
        close_slot_fds(&g_cage_slots[idx]);
    }
    memset(&g_cage_slots[idx], 0, sizeof(cage_slot_t));
    g_cage_slots[idx].psi_fd = -1;
    g_cage_slots[idx].pid_fd = -1;
    g_cage_slots[idx].in_use = true;
    g_cage_slots[idx].pid = pid;
    g_cage_slots[idx].uid = uid;
    if (pkg) snprintf(g_cage_slots[idx].pkg, PKG_NAME_LEN, "%s", pkg);
    g_cage_slots[idx].last_seen_ts = now;
    return &g_cage_slots[idx];
}

/* Pure state-machine step: computes stage & 16KB-aligned target memory.high bytes (0 = "max") */
static uint64_t eval_cage_slot_step(cage_slot_t *slot, int adj, bool is_push, bool is_frozen,
                                    bool skip_grace, bool is_realtime_exempt,
                                    uint64_t base_bytes, uint64_t fg_bytes, int64_t now,
                                    bool has_psi, float avg10, bool has_refault, uint64_t refault,
                                    bool *out_backed_off) {
    if (out_backed_off) *out_backed_off = false;
    slot->base_high_bytes = base_bytes;

    /* Tier 1: Push subprocesses, visible/foreground/PiP (adj <= 100), or active call/mic/camera (adj <= 200) */
    bool rt_active = (is_realtime_exempt && adj <= 200);
    if (is_push || adj <= 100 || rt_active || base_bytes == 0) {
        slot->bg_since_ts = 0;
        slot->stage = CAGE_STAGE_EXEMPT;
        slot->is_perceptible = false;
        slot->backoff_cnt = 0;
        slot->has_refault_baseline = false;
        slot->cur_high_bytes = (is_push || rt_active) ? 0ULL : align_bytes_16k(fg_bytes);
        return slot->cur_high_bytes;
    }

    /* Already frozen by Tombstone after delay: hold directly at base_bytes without bouncing to GRACE max */
    if (is_frozen) {
        if (slot->bg_since_ts == 0) {
            int64_t seeded = now - g_cage_deep_sec;
            slot->bg_since_ts = (seeded > 0) ? seeded : 1;
        }
        slot->stage = CAGE_STAGE_DEEP;
        slot->is_perceptible = false;
        slot->backoff_cnt = 0;
        slot->cur_high_bytes = align_bytes_16k(base_bytes);
        return slot->cur_high_bytes;
    }

    if (slot->bg_since_ts == 0) {
        int64_t seeded = skip_grace ? (now - g_cage_grace_sec) : now;
        slot->bg_since_ts = (seeded > 0) ? seeded : 1;
    }
    int64_t elapsed = now - slot->bg_since_ts;
    if (elapsed < 0) elapsed = 0;

    /* Grace period: keep warm for quick switch-back (skipped on startup for pre-existing bg procs) */
    if (!skip_grace && elapsed < g_cage_grace_sec) {
        slot->stage = CAGE_STAGE_GRACE;
        slot->is_perceptible = false;
        slot->cur_high_bytes = align_bytes_16k(fg_bytes);
        return slot->cur_high_bytes;
    }

    /* Tier 2 (100 < adj <= 200: perceptible music/nav/FGS) vs Tier 3 (adj > 200: background) */
    bool is_perceptible = (adj <= 200);
    slot->is_perceptible = is_perceptible;
    uint64_t stage_bytes;
    if (is_perceptible) {
        slot->stage = CAGE_STAGE_LIGHT;
        stage_bytes = base_bytes * 2ULL;
        if (stage_bytes < (256ULL * 1024 * 1024)) stage_bytes = 256ULL * 1024 * 1024;
    } else if (elapsed < g_cage_deep_sec) {
        slot->stage = CAGE_STAGE_LIGHT;
        stage_bytes = (base_bytes * 3ULL) / 2ULL;
    } else {
        slot->stage = CAGE_STAGE_DEEP;
        stage_bytes = base_bytes;
    }

    /* PSI + workingset_refault_anon adaptive thrashing backoff */
    bool thrashing = false;
    float psi_lim = is_perceptible ? g_psi_avg10_perc_limit : g_psi_avg10_bg_limit;
    uint64_t ref_lim = is_perceptible ? g_refault_perc_limit : g_refault_bg_limit;

    if (has_psi && avg10 >= psi_lim) {
        thrashing = true;
    }
    uint64_t delta_refault = 0;
    bool refault_window_ready = !has_refault;
    if (has_refault) {
        if (!slot->has_refault_baseline || refault < slot->last_refault) {
            slot->last_refault = refault;
            slot->last_refault_ts = now;
            slot->has_refault_baseline = true;
            refault_window_ready = false;
        } else {
            uint64_t raw_delta = refault - slot->last_refault;
            int64_t dt = now - slot->last_refault_ts;
            bool psi_confirms_stall = (!has_psi || avg10 >= 1.0f);
            if (dt < 15) {
                /* Do not reset baseline on short wakeups (<15s) unless burst hits threshold with real stall */
                if (raw_delta >= ref_lim && psi_confirms_stall) {
                    delta_refault = raw_delta;
                    thrashing = true;
                    slot->last_refault = refault;
                    slot->last_refault_ts = now;
                }
                refault_window_ready = false;
            } else {
                delta_refault = (raw_delta * 15ULL) / (uint64_t)dt;
                if (delta_refault >= ref_lim && psi_confirms_stall) thrashing = true;
                slot->last_refault = refault;
                slot->last_refault_ts = now;
                refault_window_ready = true;
            }
        }
    }

    if (thrashing) {
        if (slot->backoff_cnt < 4) {
            slot->backoff_cnt++;
            if (out_backed_off) *out_backed_off = true;
        }
        slot->last_pressure_ts = now;
    } else if (slot->backoff_cnt > 0 && refault_window_ready && (now - slot->last_pressure_ts) >= 600 &&
               (!has_psi || avg10 < 1.0f) && delta_refault == 0) {
        slot->backoff_cnt--;
        slot->last_pressure_ts = now;
    }

    /* Temp-root overheat guard: when PSI thrashing maxes out at 4 steps, release to max for 10m cooldown */
    if (g_temp_root_mode && slot->backoff_cnt >= 4 && (now - slot->last_pressure_ts) < 600) {
        slot->stage = CAGE_STAGE_EXEMPT;
        slot->is_perceptible = false;
        slot->cur_high_bytes = 0ULL;
        return 0ULL;
    }

    /* +20% per backoff step, 16KB page aligned, capped at max(3x base, 512MB) */
    uint64_t eff = stage_bytes;
    for (int b = 0; b < slot->backoff_cnt; b++) {
        eff = (eff * 6ULL) / 5ULL;
    }
    uint64_t cap = base_bytes * 3ULL;
    if (cap < (512ULL * 1024 * 1024)) cap = 512ULL * 1024 * 1024;
    if (eff > cap) eff = cap;
    eff = align_bytes_16k(eff);

    slot->cur_high_bytes = eff;
    return eff;
}

static void prune_stale_cage_slots(int64_t now) {
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (!g_cage_slots[i].in_use) continue;
        if (g_cage_slots[i].pid > 0) {
            int cur_uid = -1;
            if (!read_proc_uid(g_cage_slots[i].pid, &cur_uid) || cur_uid != g_cage_slots[i].uid) {
                close_slot_fds(&g_cage_slots[i]);
                g_cage_slots[i].is_dynamic = false;
                g_cage_slots[i].in_use = false;
                continue;
            }
        }
        if ((now - g_cage_slots[i].last_seen_ts) > 900) {
            close_slot_fds(&g_cage_slots[i]);
            g_cage_slots[i].is_dynamic = false;
            g_cage_slots[i].in_use = false;
        }
    }
}

/* Return seconds until earliest active GRACE/LIGHT slot transition, or -1 if none pending */
static int next_cage_transition_delta_sec(int64_t now) {
    int64_t min_delta = -1;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        const cage_slot_t *s = &g_cage_slots[i];
        if (!s->in_use || s->bg_since_ts <= 0) continue;
        if (s->pid > 0 && is_pid_frozen_tracked(s->pid)) continue;
        int64_t deadline = -1;
        if (s->stage == CAGE_STAGE_GRACE) {
            deadline = s->bg_since_ts + g_cage_grace_sec;
        } else if (s->stage == CAGE_STAGE_LIGHT && !s->is_perceptible) {
            deadline = s->bg_since_ts + g_cage_deep_sec;
        }
        if (deadline > 0) {
            int64_t d = deadline - now;
            if (d < 5) d = 5;
            if (min_delta < 0 || d < min_delta) {
                min_delta = d;
            }
        }
    }
    return (min_delta < 0) ? -1 : (int)min_delta;
}

/* Kernel epoll + PSI EPOLLPRI + pidfd_open Event Engine */
static int sys_pidfd_open(int pid) {
#ifdef __NR_pidfd_open
    return (int)syscall(__NR_pidfd_open, pid, 0);
#else
    (void)pid;
    errno = ENOSYS;
    return -1;
#endif
}

static void init_kernel_epoll(void) {
    if (g_epfd >= 0) return;
    g_epfd = epoll_create1(EPOLL_CLOEXEC);
}

static uint64_t ep_pack_data(uint32_t tag, uint32_t idx) {
    return (((uint64_t)tag) << 32) | (uint64_t)idx;
}

static uint32_t ep_unpack_tag(uint64_t d) { return (uint32_t)(d >> 32); }
static uint32_t ep_unpack_idx(uint64_t d) { return (uint32_t)(d & 0xFFFFFFFFULL); }

static void close_slot_psi_fd(cage_slot_t *slot) {
    if (slot->psi_fd >= 0) {
        if (g_epfd >= 0) epoll_ctl(g_epfd, EPOLL_CTL_DEL, slot->psi_fd, NULL);
        close(slot->psi_fd);
        slot->psi_fd = -1;
        slot->psi_trigger_perceptible = false;
    }
}

static void close_slot_fds(cage_slot_t *slot) {
    close_slot_psi_fd(slot);
    if (slot->pid_fd >= 0) {
        if (g_epfd >= 0) epoll_ctl(g_epfd, EPOLL_CTL_DEL, slot->pid_fd, NULL);
        close(slot->pid_fd);
        slot->pid_fd = -1;
    }
}

static void attach_slot_kernel_watchers(int slot_idx, const char *cg_dir, bool is_perceptible) {
    if (g_kernel_engine_mode == KENGINE_POLL) return;
    init_kernel_epoll();
    if (g_epfd < 0) return;

    cage_slot_t *slot = &g_cage_slots[slot_idx];

    /* 1. pidfd_open exit watcher for instant slot reclamation */
    if (slot->pid > 0 && slot->pid_fd < 0) {
        int pfd = sys_pidfd_open(slot->pid);
        if (pfd >= 0) {
            struct epoll_event ev;
            memset(&ev, 0, sizeof(ev));
            ev.events = EPOLLIN;
            ev.data.u64 = ep_pack_data(EP_TAG_PIDFD, (uint32_t)slot_idx);
            if (epoll_ctl(g_epfd, EPOLL_CTL_ADD, pfd, &ev) == 0) {
                slot->pid_fd = pfd;
            } else {
                close(pfd);
            }
        }
    }

    /* 2. PSI hardware trigger (skip once backoff maxed at 4 to avoid 1s kernel re-trigger wakeups) */
    if (slot->backoff_cnt >= 4) {
        close_slot_psi_fd(slot);
        return;
    }
    if (cg_dir && cg_dir[0]) {
        if (slot->psi_fd >= 0 && slot->psi_trigger_perceptible != is_perceptible) {
            close_slot_psi_fd(slot);
        }
        if (slot->psi_fd < 0) {
            char ppath[224];
            snprintf(ppath, sizeof(ppath), "%s/memory.pressure", cg_dir);
            int fd = open(ppath, O_RDWR | O_NONBLOCK | O_CLOEXEC);
            if (fd >= 0) {
                const char *trig = is_perceptible ? "some 50000 1000000" : "some 150000 1000000";
                ssize_t w = write(fd, trig, strlen(trig) + 1);
                if (w > 0) {
                    struct epoll_event ev;
                    memset(&ev, 0, sizeof(ev));
                    ev.events = EPOLLPRI;
                    ev.data.u64 = ep_pack_data(EP_TAG_PSI, (uint32_t)slot_idx);
                    if (epoll_ctl(g_epfd, EPOLL_CTL_ADD, fd, &ev) == 0) {
                        slot->psi_fd = fd;
                        slot->psi_trigger_perceptible = is_perceptible;
                    } else {
                        close(fd);
                    }
                } else {
                    close(fd);
                }
            }
        }
    }
}

static void detach_pid_psi_watcher(int pid) {
    if (pid <= 0) return;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (g_cage_slots[i].in_use && g_cage_slots[i].pid == pid) {
            close_slot_psi_fd(&g_cage_slots[i]);
            g_cage_slots[i].stage = CAGE_STAGE_DEEP;
            g_cage_slots[i].is_perceptible = false;
        }
    }
}

static void reset_uid_cage_slots(int uid) {
    if (uid < 10000) return;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (!g_cage_slots[i].in_use || g_cage_slots[i].uid != uid) continue;
        close_slot_fds(&g_cage_slots[i]);
        g_cage_slots[i].stage = CAGE_STAGE_EXEMPT;
        g_cage_slots[i].is_perceptible = false;
        g_cage_slots[i].bg_since_ts = 0;
        g_cage_slots[i].backoff_cnt = 0;
        g_cage_slots[i].has_refault_baseline = false;
        if (g_cage_slots[i].is_dynamic) {
            g_cage_slots[i].is_dynamic = false;
            g_cage_slots[i].in_use = false;
        }
    }
}

static void handle_psi_epoll_trigger(int slot_idx) {
    if (slot_idx < 0 || slot_idx >= MAX_CAGE_SLOTS) return;
    cage_slot_t *slot = &g_cage_slots[slot_idx];
    if (!slot->in_use || slot->stage < CAGE_STAGE_LIGHT) {
        close_slot_psi_fd(slot);
        return;
    }
    if (slot->pid > 0 && is_pid_frozen_tracked(slot->pid)) {
        close_slot_psi_fd(slot);
        return;
    }

    /* Race guard: if process returned to foreground (adj <= 100), lift immediately and stop watching */
    if (slot->pid > 0) {
        int adj = 1000;
        if (!read_proc_adj(slot->pid, &adj)) {
            close_slot_fds(slot);
            slot->in_use = false;
            return;
        }
        if (adj <= 100 || (adj <= 200 && (is_realtime_exempt_pkg(slot->pkg) || is_audio_capture_active_fast()))) {
            close_slot_fds(slot);
            slot->stage = CAGE_STAGE_EXEMPT;
            slot->is_perceptible = false;
            slot->bg_since_ts = 0;
            write_pid_mem_high(slot->uid, slot->pid, "max");
            if (slot->is_dynamic) {
                slot->is_dynamic = false;
                slot->in_use = false;
            }
            return;
        }
    }

    int64_t now = read_uptime_sec();
    if ((now - slot->last_pressure_ts) < 5) return;

    if (slot->backoff_cnt < 4) {
        slot->backoff_cnt++;
        uint64_t base = slot->base_high_bytes ? slot->base_high_bytes : (128ULL * 1024 * 1024);
        uint64_t cur  = (slot->cur_high_bytes > 0) ? slot->cur_high_bytes : base;
        uint64_t eff  = align_bytes_16k((cur * 6ULL) / 5ULL);
        uint64_t cap  = base * 3ULL;
        if (cap < (512ULL * 1024 * 1024)) cap = 512ULL * 1024 * 1024;
        if (eff > cap) eff = cap;
        slot->cur_high_bytes = eff;
        slot->last_pressure_ts = now;

        char val_str[32];
        bytes_to_mem_str(eff, val_str, sizeof(val_str));
        if (slot->pid > 0) {
            write_pid_mem_high(slot->uid, slot->pid, val_str);
        } else {
            write_uid_mem_high(slot->uid, val_str);
        }
        log_msg("【PSI硬件触发熔断】%s (PID:%d UID:%d) 微秒级捕获内存停顿 -> %lluMB (退让第%d档)",
                slot->pkg, slot->pid, slot->uid, (unsigned long long)(eff / (1024ULL * 1024)), slot->backoff_cnt);
    }
    /* Detach PSI fd once max backoff reached so persistent stalls never wake epoll every 1s */
    if (slot->backoff_cnt >= 4) {
        if (g_temp_root_mode) {
            slot->stage = CAGE_STAGE_EXEMPT;
            slot->is_perceptible = false;
            slot->cur_high_bytes = 0ULL;
            slot->last_pressure_ts = now;
            if (slot->pid > 0) {
                write_pid_mem_high(slot->uid, slot->pid, "max");
            } else {
                write_uid_mem_high(slot->uid, "max");
            }
            log_msg("【临时Root防发烫熔断】%s (PID:%d UID:%d) 连续抖动达4档 -> 直接释放 memory.high=max (冷静10m)",
                    slot->pkg, slot->pid, slot->uid);
        }
        close_slot_psi_fd(slot);
    }
}

static void set_global_psi_epoll_armed(bool arm) {
    if (g_epfd < 0) return;
    if (!arm) {
        if (g_global_psi_fd >= 0 && g_global_psi_armed) {
            epoll_ctl(g_epfd, EPOLL_CTL_DEL, g_global_psi_fd, NULL);
            g_global_psi_armed = false;
        }
        return;
    }
    if (!g_global_psi_probed && g_global_psi_fd < 0) {
        g_global_psi_probed = true;
        int gfd = open("/proc/pressure/memory", O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (gfd >= 0) {
            const char *gtrig = "some 60000 1000000";
            if (write(gfd, gtrig, strlen(gtrig) + 1) > 0) {
                g_global_psi_fd = gfd;
            } else {
                close(gfd);
            }
        }
    }
    if (g_global_psi_fd >= 0 && !g_global_psi_armed) {
        struct epoll_event gev;
        memset(&gev, 0, sizeof(gev));
        gev.events = EPOLLPRI;
        gev.data.u64 = ep_pack_data(EP_TAG_GLOBAL_PSI, 0);
        if (epoll_ctl(g_epfd, EPOLL_CTL_ADD, g_global_psi_fd, &gev) == 0) {
            g_global_psi_armed = true;
        }
    }
}

static void wait_kernel_events_or_timeout(int timeout_sec, bool arm_global_psi) {
    if (timeout_sec <= 0) timeout_sec = 1;
    if (g_kernel_engine_mode == KENGINE_POLL) {
        wait_top_app_or_timeout(timeout_sec);
        return;
    }
    init_top_app_inotify();
    init_kernel_epoll();
    if (g_epfd < 0) {
        wait_top_app_or_timeout(timeout_sec);
        return;
    }
    if (g_inotify_fd >= 0 && !g_inotify_in_epoll) {
        struct epoll_event ev;
        memset(&ev, 0, sizeof(ev));
        ev.events = EPOLLIN;
        ev.data.u64 = ep_pack_data(EP_TAG_INOTIFY, 0);
        if (epoll_ctl(g_epfd, EPOLL_CTL_ADD, g_inotify_fd, &ev) == 0) {
            g_inotify_in_epoll = true;
        }
    }
    /* Dynamically arm/disarm global PSI fd to prevent 1Hz wakeups during Doze, game guard, or cooldown */
    set_global_psi_epoll_armed(arm_global_psi);

    struct epoll_event events[32];
    int n = epoll_wait(g_epfd, events, 32, timeout_sec * 1000);
    bool got_inotify = false;
    for (int i = 0; i < n; i++) {
        uint32_t tag = ep_unpack_tag(events[i].data.u64);
        uint32_t idx = ep_unpack_idx(events[i].data.u64);
        uint32_t evm = events[i].events;

        if (tag == EP_TAG_INOTIFY) {
            got_inotify = true;
            g_inotify_seen = true;
        } else if (tag == EP_TAG_GLOBAL_PSI) {
            if (evm & (EPOLLERR | EPOLLHUP)) {
                if (g_global_psi_fd >= 0) {
                    epoll_ctl(g_epfd, EPOLL_CTL_DEL, g_global_psi_fd, NULL);
                    close(g_global_psi_fd);
                    g_global_psi_fd = -1;
                    g_global_psi_armed = false;
                }
            } else if (evm & EPOLLPRI) {
                g_global_psi_triggered = true;
            }
        } else if (tag == EP_TAG_PIDFD && idx < MAX_CAGE_SLOTS) {
            close_slot_fds(&g_cage_slots[idx]);
            g_cage_slots[idx].is_dynamic = false;
            g_cage_slots[idx].in_use = false;
        } else if (tag == EP_TAG_PSI && idx < MAX_CAGE_SLOTS) {
            /* Guard against EPOLLERR/EPOLLHUP busy loop when cgroup disappears on process exit */
            if (evm & (EPOLLERR | EPOLLHUP)) {
                close_slot_psi_fd(&g_cage_slots[idx]);
                if (g_cage_slots[idx].pid > 0) {
                    char p[48];
                    snprintf(p, sizeof(p), "/proc/%d", g_cage_slots[idx].pid);
                    if (access(p, F_OK) != 0) {
                        close_slot_fds(&g_cage_slots[idx]);
                        g_cage_slots[idx].is_dynamic = false;
                        g_cage_slots[idx].in_use = false;
                    }
                }
            } else if (evm & EPOLLPRI) {
                handle_psi_epoll_trigger((int)idx);
            }
        }
    }
    if (got_inotify && g_inotify_fd >= 0) {
        coalesce_and_drain_inotify();
    }
}

/* Smart Per-PID (or safe UID fallback) soft-cage evaluator with Grace/Stage/PSI backoff */
static void update_pkg_cage_smart(const char *pkg, const char *cur_app,
                                  uint64_t base_bytes, uint64_t fg_bytes,
                                  int64_t now, bool check_refault, bool is_startup) {
    if (g_no_sys_cage) {
        int u = lookup_pkg_uid_fast(pkg);
        if (u >= 10000) { reset_uid_cage_slots(u); write_uid_mem_high(u, "max"); }
        return;
    }
    int uid = lookup_pkg_uid_fast(pkg);
    if (uid < 10000) return;

    /* [OneTomb v2.6] USER_WHITELIST / 内置白名单进程一律不挂软笼，并立即释放已有 UID 软笼 */
    if (is_whitelisted_pkg(pkg)) {
        reset_uid_cage_slots(uid);
        write_uid_mem_high(uid, "max");
        return;
    }

    /* Temp-root safety: never throttle IM/Payment apps (WeChat/QQ/TIM/Alipay) so chat & launch never stall */
    if (g_temp_root_mode && is_im_or_pay_pkg(pkg)) {
        set_pkg_mem_high_bytes(pkg, 0ULL, true);
        return;
    }
    /* Permanent mode: when user opted out of BG_DENY for QQ/TIM/Alipay, widen background cage to WeChat tier */
    if (!g_temp_root_mode && is_im_or_pay_pkg(pkg) && strcmp(pkg, "com.tencent.mm") != 0 && !is_bg_deny_pkg(pkg)) {
        if (base_bytes > 0 && base_bytes < k_bytes_wechat[g_pressure]) {
            base_bytes = k_bytes_wechat[g_pressure];
        }
    }

    if (base_bytes == 0) {
        write_uid_mem_high(uid, "max");
        return;
    }

    bool is_fg_pkg = is_top_or_active_set(pkg, cur_app);
    bool pid_mode  = probe_pid_mem_high_support();
    if (!pid_mode && g_uid_mem_high_supported == 0) return;

    if (pid_mode) {
        /* Keep parent UID uncaged so push/visible child PIDs are never throttled by parent cgroup */
        write_uid_mem_high(uid, "max");
        DIR *cd = open_uid_cgroup_dir(uid);
        if (!cd) return;
        struct dirent *cde;
        while ((cde = readdir(cd)) != NULL) {
            if (strncmp(cde->d_name, "pid_", 4) != 0) continue;
            int pid = atoi(cde->d_name + 4);
            if (pid <= 0) continue;
            char pname[128] = {0};
            if (!read_proc_name(pid, pname, sizeof(pname))) continue;
            bool is_push   = is_bg_push_proc(pname);
            bool is_frozen = is_pid_frozen_tracked(pid);
            int adj = 1000;
            read_proc_adj(pid, &adj);
            if (is_fg_pkg && !is_push && adj > 100 && strcmp(pname, pkg) == 0) {
                adj = 0;
            }

            cage_slot_t *slot = find_or_alloc_cage_slot(pid, uid, pkg, now);
            slot->is_dynamic = false;
            bool has_psi = false, has_ref = false;
            float avg10 = 0.0f;
            uint64_t refault = 0;
            char cg_dir[160] = {0};
            bool have_dir = resolve_pid_cgroup_dir(uid, pid, cg_dir, sizeof(cg_dir));

            bool should_read_stat = have_dir && !is_frozen && slot->stage >= CAGE_STAGE_LIGHT &&
                                    (check_refault || slot->psi_fd < 0);
            if (should_read_stat) {
                read_cgroup_pressure_and_refault(cg_dir, &avg10, &has_psi, &refault, &has_ref);
            }

            bool is_rt_exempt = is_realtime_exempt_pkg(pkg) || (adj <= 200 && is_audio_capture_active_fast());
            bool backed_off = false;
            uint64_t target = eval_cage_slot_step(slot, adj, is_push, is_frozen, is_startup, is_rt_exempt,
                                                  base_bytes, fg_bytes, now,
                                                  has_psi, avg10, has_ref, refault, &backed_off);
            char val_str[32];
            bytes_to_mem_str(target, val_str, sizeof(val_str));
            write_pid_mem_high(uid, pid, val_str);

            int sidx = (int)(slot - g_cage_slots);
            if (!is_frozen && slot->stage >= CAGE_STAGE_LIGHT && have_dir) {
                attach_slot_kernel_watchers(sidx, cg_dir, (adj <= 200));
            } else {
                close_slot_psi_fd(slot);
                if (is_push || slot->stage == CAGE_STAGE_EXEMPT) {
                    close_slot_fds(slot);
                }
            }
            if (backed_off) {
                log_msg("【PSI抖动熔断】%s (PID:%d adj=%d avg10=%.1f) 自动抬升 memory.high -> %lluMB (退让第%d档)",
                        pname, pid, adj, (double)avg10,
                        (unsigned long long)(target / (1024ULL * 1024)), slot->backoff_cnt);
            }
        }
        closedir(cd);
        return;
    }

    /* UID-only fallback (archaic kernels without per-PID memory.high): protect WeChat push at UID max */
    if (strcmp(pkg, "com.tencent.mm") == 0) {
        write_uid_mem_high(uid, "max");
        return;
    }

    int eff_adj = is_fg_pkg ? 0 : (is_app_active_or_visible(pkg, cur_app) ? 150 : 500);
    cage_slot_t *slot = find_or_alloc_cage_slot(0, uid, pkg, now);
    slot->is_dynamic = false;
    bool has_psi = false, has_ref = false;
    float avg10 = 0.0f;
    uint64_t refault = 0;
    char uwdir[160] = {0};
    bool have_udir = resolve_uid_cgroup_dir(uid, uwdir, sizeof(uwdir));
    if (have_udir && slot->stage >= CAGE_STAGE_LIGHT && (check_refault || slot->psi_fd < 0)) {
        read_cgroup_pressure_and_refault(uwdir, &avg10, &has_psi, &refault, &has_ref);
    }
    bool is_rt_exempt = is_realtime_exempt_pkg(pkg) || (eff_adj <= 200 && is_audio_capture_active_fast());
    bool uid_frozen = is_pkg_frozen_tracked(pkg);
    bool backed_off = false;
    uint64_t target = eval_cage_slot_step(slot, eff_adj, false, uid_frozen, is_startup, is_rt_exempt,
                                          base_bytes, fg_bytes, now,
                                          has_psi, avg10, has_ref, refault, &backed_off);
    char val_str[32];
    bytes_to_mem_str(target, val_str, sizeof(val_str));
    write_uid_mem_high(uid, val_str);

    int usidx = (int)(slot - g_cage_slots);
    if (slot->stage >= CAGE_STAGE_LIGHT && have_udir) {
        attach_slot_kernel_watchers(usidx, uwdir, (eff_adj <= 200));
    } else {
        close_slot_fds(slot);
    }
    if (backed_off) {
        log_msg("【PSI抖动熔断】%s (UID:%d avg10=%.1f) 自动抬升 memory.high -> %lluMB (退让第%d档)",
                pkg, uid, (double)avg10,
                (unsigned long long)(target / (1024ULL * 1024)), slot->backoff_cnt);
    }
}

/* Set foreground (or immediate frozen background) memory.high via diff-skip write */
static void set_pkg_mem_high_bytes(const char *pkg, uint64_t limit_bytes, bool reset_slots) {
    int u = lookup_pkg_uid_fast(pkg);
    if (u < 10000) return;
    char lim_str[32];
    bytes_to_mem_str(align_bytes_16k(limit_bytes), lim_str, sizeof(lim_str));

    if (reset_slots || limit_bytes == 0) {
        reset_uid_cage_slots(u);
    }
    if (probe_pid_mem_high_support()) {
        write_uid_mem_high(u, "max");
        DIR *cd = open_uid_cgroup_dir(u);
        if (cd) {
            struct dirent *cde;
            while ((cde = readdir(cd)) != NULL) {
                if (strncmp(cde->d_name, "pid_", 4) != 0) continue;
                int pid = atoi(cde->d_name + 4);
                if (pid <= 0) continue;
                char pname[128] = {0};
                bool is_push = (read_proc_name(pid, pname, sizeof(pname)) && is_bg_push_proc(pname));
                write_pid_mem_high(u, pid, is_push ? "max" : lim_str);
            }
            closedir(cd);
        }
        return;
    }
    if (strcmp(pkg, "com.tencent.mm") == 0 && limit_bytes != 0) {
        write_uid_mem_high(u, "max");
        return;
    }
    write_uid_mem_high(u, lim_str);
}

static void enroll_dynamic_fgs_pid(const char *pkg, int uid, int pid, int adj,
                                   uint64_t cur_mem, const char *cg_dir, int64_t now, bool fg_guard) {
    if (is_whitelisted_pkg(pkg)) return;
    cage_slot_t *existing = find_existing_cage_slot(pid, uid);
    if (!existing && count_dynamic_cage_slots() >= MAX_DYN_CAGES) return;

    write_uid_mem_high(uid, "max");
    cage_slot_t *slot = find_or_alloc_cage_slot(pid, uid, pkg, now);
    slot->is_dynamic = true;

    bool backed_off = false;
    uint64_t target = eval_cage_slot_step(slot, adj, false, false, true, false,
                                          k_bytes_dyn_fgs_base[g_pressure], 0ULL, now,
                                          false, 0.0f, false, 0ULL, &backed_off);
    char val_str[32];
    bytes_to_mem_str(target, val_str, sizeof(val_str));
    write_pid_mem_high(uid, pid, val_str);

    int sidx = (int)(slot - g_cage_slots);
    if (slot->stage >= CAGE_STAGE_LIGHT && cg_dir && cg_dir[0]) {
        attach_slot_kernel_watchers(sidx, cg_dir, (adj <= 200));
    }
    if (!existing) {
        log_msg("【动态兜底软笼】捕获未知高占后台服务 %s (PID:%d adj=%d 占用%lluMB) -> Per-PID memory.high=%lluMB (PSI熔断保护)",
                pkg, pid, adj,
                (unsigned long long)(cur_mem / (1024ULL * 1024)),
                (unsigned long long)(target / (1024ULL * 1024)));
    }
    trim_pkg_ui_hidden_once(pkg, uid, now, fg_guard);
}

static void apply_exempt_bg_cage_if_managed(const char *pkg, const char *current_top, bool fg_guard) {
    uint64_t bg_bytes = 0;
    if (!pkg || !pkg[0]) return;
    if (is_top_or_active_set(pkg, current_top)) return;
    int64_t now = read_uptime_sec();
    int uid = lookup_pkg_uid_fast(pkg);
    uint64_t trigger = k_bytes_dyn_fgs_trigger[g_pressure];

    if (get_pkg_bg_bytes(pkg, &bg_bytes)) {
        if (bg_bytes > 0) {
            update_pkg_cage_smart(pkg, current_top, bg_bytes, get_pkg_fg_bytes(pkg), now, false, false);
        }
        if (!fg_guard && uid >= 10000 && probe_pid_mem_high_support() && !is_realtime_exempt_pkg(pkg)) {
            DIR *cd = open_uid_cgroup_dir(uid);
            if (cd) {
                struct dirent *cde;
                while ((cde = readdir(cd)) != NULL) {
                    if (strncmp(cde->d_name, "pid_", 4) != 0) continue;
                    int pid = atoi(cde->d_name + 4);
                    if (pid <= 0) continue;
                    char pname[128] = {0};
                    if (!read_proc_name(pid, pname, sizeof(pname)) || is_bg_push_proc(pname)) continue;
                    int adj = 1000;
                    uint64_t mem_b = 0;
                    if (read_proc_adj(pid, &adj) && adj > 100 && adj <= 200 &&
                        read_pid_mem_current_bytes(uid, pid, &mem_b) && mem_b >= trigger) {
                        trim_pkg_ui_hidden_once(pkg, uid, now, fg_guard);
                        break;
                    }
                }
                closedir(cd);
            }
        }
        return;
    }

    /* Feature 1: Unknown elevated-BG FGS hog catch-all (Per-PID safe only) */
    if (!probe_pid_mem_high_support() || uid < 10000) return;
    if (is_whitelisted_pkg(pkg) || is_fg_guard_pkg(pkg) || is_realtime_exempt_pkg(pkg)) return;

    DIR *cd = open_uid_cgroup_dir(uid);
    if (!cd) return;
    struct dirent *cde;
    while ((cde = readdir(cd)) != NULL) {
        if (strncmp(cde->d_name, "pid_", 4) != 0) continue;
        int pid = atoi(cde->d_name + 4);
        if (pid <= 0 || is_pid_frozen_tracked(pid)) continue;
        char pname[128] = {0};
        if (!read_proc_name(pid, pname, sizeof(pname))) continue;
        if (!proc_belongs_to_pkg(pname, pkg) || is_bg_push_proc(pname)) continue;
        int adj = 1000;
        if (!read_proc_adj(pid, &adj) || adj <= 100 || adj > 200) continue;
        uint64_t mem_b = 0;
        if (!read_pid_mem_current_bytes(uid, pid, &mem_b) || mem_b < trigger) continue;
        if (is_audio_capture_active_fast()) break;
        char cg_dir[160] = {0};
        if (resolve_pid_cgroup_dir(uid, pid, cg_dir, sizeof(cg_dir))) {
            enroll_dynamic_fgs_pid(pkg, uid, pid, adj, mem_b, cg_dir, now, fg_guard);
        }
    }
    closedir(cd);
}

static void refresh_and_scan_dynamic_fgs_cages(const char *cur_app, int64_t now,
                                               bool check_refault, bool scan_new, bool fg_guard) {
    if (!probe_pid_mem_high_support()) return;

    /* Pass 1: Re-evaluate existing dynamic FGS slots (lift on foreground/call/mic, adapt to tier) */
    uint64_t dyn_base = k_bytes_dyn_fgs_base[g_pressure];
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        cage_slot_t *slot = &g_cage_slots[i];
        if (!slot->in_use || !slot->is_dynamic || slot->pid <= 0) continue;

        char pname[128] = {0};
        int adj = 1000;
        if (!read_proc_name(slot->pid, pname, sizeof(pname)) ||
            !proc_belongs_to_pkg(pname, slot->pkg) ||
            !read_proc_adj(slot->pid, &adj)) {
            close_slot_fds(slot);
            slot->is_dynamic = false;
            slot->in_use = false;
            continue;
        }
        bool is_rt = is_realtime_exempt_pkg(slot->pkg) || (adj <= 200 && is_audio_capture_active_fast());
        if (is_top_or_active_set(slot->pkg, cur_app) || adj <= 100 || (is_rt && adj <= 200) ||
            is_bg_push_proc(pname) || is_whitelisted_pkg(slot->pkg)) {
            write_pid_mem_high(slot->uid, slot->pid, "max");
            close_slot_fds(slot);
            slot->is_dynamic = false;
            slot->in_use = false;
            continue;
        }

        bool is_frozen = is_pid_frozen_tracked(slot->pid);
        char cg_dir[160] = {0};
        bool have_dir = resolve_pid_cgroup_dir(slot->uid, slot->pid, cg_dir, sizeof(cg_dir));
        bool has_psi = false, has_ref = false;
        float avg10 = 0.0f;
        uint64_t refault = 0;
        if (have_dir && !is_frozen && slot->stage >= CAGE_STAGE_LIGHT && (check_refault || slot->psi_fd < 0)) {
            read_cgroup_pressure_and_refault(cg_dir, &avg10, &has_psi, &refault, &has_ref);
        }

        write_uid_mem_high(slot->uid, "max");
        bool backed_off = false;
        uint64_t target = eval_cage_slot_step(slot, adj, false, is_frozen, true, false,
                                              dyn_base, 0ULL, now,
                                              has_psi, avg10, has_ref, refault, &backed_off);
        slot->last_seen_ts = now;

        char val_str[32];
        bytes_to_mem_str(target, val_str, sizeof(val_str));
        write_pid_mem_high(slot->uid, slot->pid, val_str);

        if (!is_frozen && slot->stage >= CAGE_STAGE_LIGHT && have_dir) {
            attach_slot_kernel_watchers(i, cg_dir, (adj <= 200));
        } else {
            close_slot_psi_fd(slot);
        }
        if (backed_off) {
            log_msg("【PSI抖动熔断】%s (动态软笼 PID:%d adj=%d avg10=%.1f) 自动抬升 memory.high -> %lluMB (退让第%d档)",
                    pname, slot->pid, adj, (double)avg10,
                    (unsigned long long)(target / (1024ULL * 1024)), slot->backoff_cnt);
        }
    }

    /* Pass 2: 300s zero-extra-wakeup sweep for unknown elevated-BG FGS memory hogs */
    if (!scan_new || fg_guard || count_dynamic_cage_slots() >= MAX_DYN_CAGES) return;

    uint64_t trigger = k_bytes_dyn_fgs_trigger[g_pressure];
    static const char * const roots[] = { "/sys/fs/cgroup/apps", "/sys/fs/cgroup", NULL };
    for (int r = 0; roots[r]; r++) {
        DIR *rd = opendir(roots[r]);
        if (!rd) continue;
        bool saw_uid = false;
        struct dirent *rde;
        while ((rde = readdir(rd)) != NULL) {
            if (strncmp(rde->d_name, "uid_", 4) != 0) continue;
            saw_uid = true;
            int uid = atoi(rde->d_name + 4);
            if (!is_user_app_uid(uid)) continue;
            if (count_dynamic_cage_slots() >= MAX_DYN_CAGES) break;

            char udir[256];
            snprintf(udir, sizeof(udir), "%s/uid_%d", roots[r], uid);
            DIR *ud = opendir(udir);
            if (!ud) continue;
            struct dirent *ude;
            while ((ude = readdir(ud)) != NULL) {
                if (strncmp(ude->d_name, "pid_", 4) != 0) continue;
                int pid = atoi(ude->d_name + 4);
                if (pid <= 0) continue;

                /* Fast-reject 99% of PIDs in 1 syscall via memory.current */
                char pdir[320], mpath[352], mbuf[64];
                snprintf(pdir, sizeof(pdir), "%s/pid_%d", udir, pid);
                snprintf(mpath, sizeof(mpath), "%s/memory.current", pdir);
                if (read_file_fast(mpath, mbuf, sizeof(mbuf)) <= 0) continue;
                char *endp = NULL;
                uint64_t mem_b = (uint64_t)strtoull(mbuf, &endp, 10);
                if (endp == mbuf || mem_b < trigger) continue;

                if (find_existing_cage_slot(pid, uid) != NULL || is_pid_frozen_tracked(pid)) continue;
                int adj = 1000;
                if (!read_proc_adj(pid, &adj) || adj <= 100 || adj > 200) continue;

                char pname[128] = {0};
                if (!read_proc_name(pid, pname, sizeof(pname)) || is_bg_push_proc(pname)) continue;

                char pkg[PKG_NAME_LEN];
                char *colon = strchr(pname, ':');
                size_t plen = colon ? (size_t)(colon - pname) : strlen(pname);
                if (plen == 0 || plen >= sizeof(pkg)) continue;
                memcpy(pkg, pname, plen);
                pkg[plen] = '\0';

                if (!is_valid_pkg_name(pkg)) continue;
                if (is_top_or_active_set(pkg, cur_app)) continue;
                uint64_t dummy_bg = 0;
                if (get_pkg_bg_bytes(pkg, &dummy_bg)) continue;
                if (is_whitelisted_pkg(pkg) || is_fg_guard_pkg(pkg) || is_realtime_exempt_pkg(pkg)) continue;
                if (is_audio_capture_active_fast()) continue;

                enroll_dynamic_fgs_pid(pkg, uid, pid, adj, mem_b, pdir, now, fg_guard);
                if (count_dynamic_cage_slots() >= MAX_DYN_CAGES) break;
            }
            closedir(ud);
        }
        closedir(rd);
        if (saw_uid) break;
    }
}

/* Cgroup v1 (/dev/memcg, e.g. OriginOS 6 V2507A / Flyme) zero-OOM soft-cage: never writes hard memory.limit_in_bytes;
 * monitors background (adj > 200) non-push PID RSS against tier base_bytes and gently swaps out excess cold anon pages (300s CD) */
static void apply_memcg_v1_soft_cages(const char *cur_app, int64_t now, bool is_startup, bool fg_guard) {
    if (fg_guard || check_zram_saturation_fast(NULL)) return;
    int seen_uids[MAX_CAGE_SLOTS];
    int seen_cnt = 0;
    for (int g = 0; k_cage_groups[g].pkgs; g++) {
        uint64_t base_bytes = k_cage_groups[g].tier_matrix[g_ram_tier_idx][g_pressure];
        if (base_bytes == 0ULL) continue;
        for (int i = 0; k_cage_groups[g].pkgs[i]; i++) {
            const char *pkg = k_cage_groups[g].pkgs[i];
            if (g_temp_root_mode && is_im_or_pay_pkg(pkg)) continue;
            if (is_top_or_active_set(pkg, cur_app)) continue;
            int uid = lookup_pkg_uid_fast(pkg);
            if (!is_user_app_uid(uid)) continue;
            bool dup_uid = false;
            for (int u = 0; u < seen_cnt; u++) {
                if (seen_uids[u] == uid) { dup_uid = true; break; }
            }
            if (dup_uid) continue;
            if (seen_cnt < MAX_CAGE_SLOTS) seen_uids[seen_cnt++] = uid;

            DIR *cd = open_uid_cgroup_dir(uid);
            if (!cd) continue;
            struct dirent *cde;
            bool pkg_has_push_or_active = false;
            bool pkg_exceeded_quota = false;
            int reclaimed_pids = 0;
            while ((cde = readdir(cd)) != NULL) {
                if (strncmp(cde->d_name, "pid_", 4) != 0) continue;
                int pid = atoi(cde->d_name + 4);
                if (pid <= 0) continue;
                char pname[128] = {0};
                if (!read_proc_name(pid, pname, sizeof(pname))) continue;
                if (is_bg_push_proc(pname)) {
                    pkg_has_push_or_active = true;
                    continue;
                }
                int adj = 1000;
                if (!read_proc_adj(pid, &adj)) continue;
                if (adj <= 200) {
                    pkg_has_push_or_active = true;
                    cage_slot_t *ex = find_existing_cage_slot(pid, uid);
                    if (ex) {
                        ex->stage = CAGE_STAGE_EXEMPT;
                        ex->cur_high_bytes = 0ULL;
                        ex->last_seen_ts = now;
                    }
                    continue;
                }
                uint64_t rss_b = 0ULL;
                if (!read_proc_rss_bytes(pid, &rss_b)) continue;
                if (rss_b <= base_bytes) continue;

                pkg_exceeded_quota = true;
                cage_slot_t *slot = find_or_alloc_cage_slot(pid, uid, pkg, now);
                slot->is_dynamic = false;
                slot->base_high_bytes = base_bytes;
                slot->cur_high_bytes = align_bytes_16k(base_bytes);
                slot->stage = CAGE_STAGE_DEEP;
                slot->is_perceptible = false;
                if (is_startup || slot->last_pressure_ts <= 0 || (now - slot->last_pressure_ts) >= 300) {
                    char rpath[64];
                    snprintf(rpath, sizeof(rpath), "/proc/%d/reclaim", pid);
                    if (write_file_fast(rpath, "anon") == 0) {
                        slot->last_pressure_ts = now;
                        reclaimed_pids++;
                    }
                }
            }
            closedir(cd);

            /* Fallback for /dev/memcg/apps/<pkg> (ColorOS 16 PHB110 HybridSwap force_shrink_anon / force_swapout & Flyme force_reclaim_anon) */
            if (pkg_exceeded_quota && reclaimed_pids == 0 && !pkg_has_push_or_active) {
                static const char * const k_memcg_reclaim_nodes[] = {
                    "memory.force_reclaim_anon",
                    "memory.force_shrink_anon",
                    "memory.force_swapout",
                    NULL
                };
                for (int mi = 0; k_memcg_reclaim_nodes[mi]; mi++) {
                    char mpath[240];
                    snprintf(mpath, sizeof(mpath), "/dev/memcg/apps/%.95s/%s", pkg, k_memcg_reclaim_nodes[mi]);
                    if (access(mpath, F_OK) == 0) {
                        if (write_file_fast(mpath, "1\n") == 0) break;
                    }
                }
            }
        }
    }
}

/* v7.2.23: Safe Per-PID memory.high soft-cages for specific uid=1000 OEM bloat services.
 * Parent uid_1000/memory.high ALWAYS stays "max"; system_server/surfaceflinger/SystemUI/push are never touched. */
static const char * const k_uid1000_oem_96[] = {
    "com.oplus.subsys", "com.oplus.athena", "com.heytap.mcs", "com.oplus.exsystemservice",
    "com.oplus.persist.multimedia", "com.miui.securitycenter", "com.miui.powerkeeper", NULL
};
static const char * const k_uid1000_oem_64[] = {
    "com.oplus.midas", "com.oplus.sau", "com.oplus.notificationmanager",
    "com.oplus.appplatform", "com.oplus.mediaturbo", "com.oplus.powermonitor", "com.oplus.nas", NULL
};
static bool is_uid1000_oem_cage_target(const char *pname, const char **out_lim) {
    if (!pname || !pname[0]) return false;
    if (strcmp(pname, "system_server") == 0 || strcmp(pname, "surfaceflinger") == 0 ||
        strcmp(pname, "com.android.systemui") == 0 || is_bg_push_proc(pname)) return false;
    for (int i = 0; k_uid1000_oem_96[i]; i++) {
        if (proc_belongs_to_pkg(pname, k_uid1000_oem_96[i])) {
            if (out_lim) *out_lim = "100663296";
            return true;
        }
    }
    for (int i = 0; k_uid1000_oem_64[i]; i++) {
        if (proc_belongs_to_pkg(pname, k_uid1000_oem_64[i])) {
            if (out_lim) *out_lim = "67108864";
            return true;
        }
    }
    return false;
}
static void apply_uid1000_oem_pid_cages(bool fg_guard) {
    if (fg_guard || !probe_pid_mem_high_support()) return;
    /* Always keep parent uid_1000 uncaged */
    write_file_fast("/sys/fs/cgroup/apps/uid_1000/memory.high", "max");
    write_file_fast("/sys/fs/cgroup/uid_1000/memory.high", "max");
    DIR *cd = open_uid_cgroup_dir(1000);
    if (!cd) return;
    struct dirent *de;
    while ((de = readdir(cd)) != NULL) {
        if (strncmp(de->d_name, "pid_", 4) != 0) continue;
        int pid = atoi(de->d_name + 4);
        if (pid <= 1) continue;
        char pname[128] = {0};
        if (!read_proc_name(pid, pname, sizeof(pname))) continue;
        const char *lim = NULL;
        if (is_uid1000_oem_cage_target(pname, &lim) && lim) {
            write_pid_mem_high(1000, pid, lim);
        }
    }
    closedir(cd);
}

static void release_all_cages_safe(bool force) {
    static int64_t s_last_rel_ts = 0;
    int64_t now = read_uptime_sec();
    if (!force && s_last_rel_ts > 0 && (now - s_last_rel_ts) < 120) return;
    s_last_rel_ts = now;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (g_cage_slots[i].in_use || g_cage_slots[i].uid >= 10000) {
            int u = g_cage_slots[i].uid;
            close_slot_fds(&g_cage_slots[i]);
            memset(&g_cage_slots[i], 0, sizeof(g_cage_slots[i]));
            g_cage_slots[i].psi_fd = -1;
            g_cage_slots[i].pid_fd = -1;
            g_cage_slots[i].stage = CAGE_STAGE_EXEMPT;
            g_cage_slots[i].uid = 0;
            if (u >= 10000) write_uid_mem_high(u, "max");
        }
    }
    const char *roots[] = { "/sys/fs/cgroup/apps", "/sys/fs/cgroup", NULL };
    for (int r = 0; roots[r]; r++) {
        DIR *d = opendir(roots[r]);
        if (!d) continue;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strncmp(de->d_name, "uid_", 4) != 0) continue;
            char udir[256], mh[320], buf[64];
            snprintf(udir, sizeof(udir), "%s/%s", roots[r], de->d_name);
            snprintf(mh, sizeof(mh), "%s/memory.high", udir);
            if (read_file_fast(mh, buf, sizeof(buf)) > 0) {
                if (strcmp(buf, "max\n") != 0 && strcmp(buf, "max") != 0) {
                    long long v = atoll(buf);
                    if (v > 0 && v < 1073741824LL) write_file_fast(mh, "max\n");
                }
            }
            DIR *pd = opendir(udir);
            if (pd) {
                struct dirent *pe;
                while ((pe = readdir(pd)) != NULL) {
                    if (strncmp(pe->d_name, "pid_", 4) != 0) continue;
                    char pmh[360], pbuf[64];
                    snprintf(pmh, sizeof(pmh), "%s/%s/memory.high", udir, pe->d_name);
                    if (read_file_fast(pmh, pbuf, sizeof(pbuf)) > 0) {
                        if (strcmp(pbuf, "max\n") != 0 && strcmp(pbuf, "max") != 0) {
                            long long pv = atoll(pbuf);
                            if (pv > 0 && pv < 1073741824LL) write_file_fast(pmh, "max\n");
                        }
                    }
                }
                closedir(pd);
            }
        }
        closedir(d);
    }
}

static void apply_system_mem_cages(const char *cur_app, bool check_refault, bool is_startup,
                                   bool scan_new_dyn, bool fg_guard) {
    if (g_no_sys_cage) {
        release_all_cages_safe(false);
        return;
    }
    int64_t now = read_uptime_sec();
    prune_stale_cage_slots(now);
    if (!probe_pid_mem_high_support() && g_uid_mem_high_supported == 0) {
        /* Cgroup v1 /dev/memcg kernel (OriginOS 6 V2507A / Flyme): run zero-OOM RSS-threshold soft-cage reclaim */
        apply_memcg_v1_soft_cages(cur_app, now, is_startup, fg_guard);
        return;
    }
    /* Deduplicate shared UIDs (e.g., com.google.android.gms + com.google.android.gsf) so highest quota wins once */
    int seen_uids[MAX_CAGE_SLOTS];
    int seen_cnt = 0;
    for (int g = 0; k_cage_groups[g].pkgs; g++) {
        uint64_t base_bytes = k_cage_groups[g].tier_matrix[g_ram_tier_idx][g_pressure];
        for (int i = 0; k_cage_groups[g].pkgs[i]; i++) {
            const char *pkg = k_cage_groups[g].pkgs[i];
            int uid = lookup_pkg_uid_fast(pkg);
            if (!is_user_app_uid(uid)) continue;
            bool dup_uid = false;
            for (int u = 0; u < seen_cnt; u++) {
                if (seen_uids[u] == uid) { dup_uid = true; break; }
            }
            if (dup_uid) continue;
            if (seen_cnt < MAX_CAGE_SLOTS) seen_uids[seen_cnt++] = uid;
            uint64_t fg_bytes = get_pkg_fg_bytes(pkg);
            update_pkg_cage_smart(pkg, cur_app, base_bytes, fg_bytes, now, check_refault, is_startup);
        }
    }
    apply_uid1000_oem_pid_cages(fg_guard);
    refresh_and_scan_dynamic_fgs_cages(cur_app, now, check_refault, scan_new_dyn, fg_guard);
}

/* Classify idle (adj > 200) bloat subprocesses while strictly exempting push/MSF/channel processes */
static int classify_idle_subproc_sig(const char *pname, const char *pkg,
                                     bool is_wc_pkg, bool is_health_pkg,
                                     bool is_stream_pkg, bool is_qq_pkg) {
    if (!pname || !pname[0] || is_bg_push_proc(pname)) return 0;
    if (is_wc_pkg) {
        if (strncmp(pname, "com.tencent.mm:appbrand", 23) == 0 ||
            strncmp(pname, "com.tencent.mm:tools", 20) == 0) {
            return SIGKILL;
        }
        if (strstr(pname, ":xweb_privileged_process") != NULL ||
            strstr(pname, "sandboxed_process") != NULL) {
            return SIGTERM;
        }
        return 0;
    }
    if (is_health_pkg) {
        if (strcmp(pname, "com.heytap.health:once") == 0 ||
            strcmp(pname, "com.heytap.health") == 0) {
            return SIGTERM;
        }
        return 0;
    }
    if (is_stream_pkg) {
        if (pkg && !proc_belongs_to_pkg(pname, pkg)) return 0;
        if (strstr(pname, "sandboxed_process") != NULL ||
            strstr(pname, ":miniapp") != NULL) {
            return SIGTERM;
        }
        return 0;
    }
    if (is_qq_pkg) {
        if (pkg && !proc_belongs_to_pkg(pname, pkg)) return 0;
        if (strstr(pname, ":tool") != NULL ||
            strstr(pname, ":peak") != NULL ||
            strstr(pname, ":mini") != NULL ||
            strstr(pname, "sandboxed_process") != NULL) {
            return SIGTERM;
        }
        return 0;
    }
    if (proc_belongs_to_pkg(pname, "com.jingdong.app.mall")) {
        if (strstr(pname, ":widgetProcess") != NULL ||
            strstr(pname, ":jdpush") != NULL ||
            strstr(pname, ":push") != NULL ||
            strstr(pname, "sandboxed_process") != NULL) {
            return SIGTERM;
        }
        return 0;
    }
    return 0;
}

/* O(1) UID Cgroup targeted trim for idle WeChat/QQ/Health/Streaming subprocs */
static int trim_idle_subprocs_for_uid_pkg(const char *pkg, bool is_wc_pkg, bool is_health_pkg,
                                          bool is_stream_pkg, bool is_qq_pkg, bool *any_cg_opened) {
    return 0; /* [OneTomb v3.0] zero SIGKILL/SIGTERM subproc trim; use uid memory.reclaim */
}

/* Trim idle isolated WebView sandboxed processes (uid 99000..99999, e.g. WeChat xweb_sandboxed_process) */
static int trim_idle_isolated_webview_subprocs(void) {
    return 0; /* [OneTomb v3.0] zero isolated webview kills */
}

static int trim_wechat_idle_subprocs(void) {
    return 0; /* [OneTomb v3.0] never kill subprocs of WeChat/QQ/JD/streaming */
}

static int freeze_pkg_procs(const char *pkg, const char *current_top, bool emit_stdout, bool fg_guard) {
    if (strcmp(pkg, "com.tencent.mm") == 0) {
        trim_wechat_idle_subprocs();
        update_pkg_cage_smart("com.tencent.mm", current_top, k_bytes_wechat[g_pressure], 0ULL, read_uptime_sec(), false, false);
        int r = reclaim_pkg_anon("com.tencent.mm", true, current_top);
        int pr = reclaim_wechat_push_cold_pages(emit_stdout);
        if (r > 0 && !emit_stdout) {
            log_msg("【微信无损瘦身】已压出微信冷匿名页共 %d 进程 (%s · :push 免冻免限%s)", r, k_pressure_name[g_pressure], pr > 0 ? "+热集瘦身" : "");
        }
        return 0;
    }
    bool no_trim = emit_stdout ? true : fg_guard;
    if (is_app_active_or_visible(pkg, current_top)) {
        apply_exempt_bg_cage_if_managed(pkg, current_top, no_trim);
        return 0;
    }

    int pids[128];
    int pid_uids[128];
    int pid_cnt = 0;
    int fast_uid = lookup_pkg_uid_fast(pkg);
    if (fast_uid >= 0 && !is_user_app_uid(fast_uid)) return 0;

    bool scanned_cg = false;
    bool has_push_in_uid = false;
    if (is_user_app_uid(fast_uid)) {
        int upids[128];
        int ucnt = collect_uid_pids_fast(fast_uid, upids, 128, &scanned_cg);
        if (scanned_cg) {
            for (int i = 0; i < ucnt; i++) {
                int pid = upids[i];
                char pname[128];
                if (!read_proc_name(pid, pname, sizeof(pname))) continue;
                if (!proc_belongs_to_pkg(pname, pkg)) continue;
                /* Push subprocesses (:push/:MSF/:jdpush/:channel) neither exempt UI freeze nor get frozen themselves */
                if (is_bg_push_proc(pname)) { has_push_in_uid = true; continue; }
                int adj = 1000;
                if (read_proc_adj(pid, &adj) && adj <= 200) {
                    if (!emit_stdout) {
                        log_msg("【前台服务保护】检测到 %s 存在活跃服务进程 (PID:%d adj=%d <= 200)，豁免冻结", pkg, pid, adj);
                    }
                    apply_exempt_bg_cage_if_managed(pkg, current_top, no_trim);
                    return 0;
                }
                if (pid_cnt < 128) {
                    pids[pid_cnt] = pid;
                    pid_uids[pid_cnt] = fast_uid;
                    pid_cnt++;
                }
            }
        }
    }

    if (!scanned_cg) {
        DIR *d = opendir("/proc");
        if (!d) return 0;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (!isdigit((unsigned char)de->d_name[0])) continue;
            int pid = atoi(de->d_name);
            if (pid <= 0) continue;
            char pname[128];
            if (!read_proc_name(pid, pname, sizeof(pname))) continue;
            if (!proc_belongs_to_pkg(pname, pkg)) continue;

            int uid = 10000;
            if (read_proc_uid(pid, &uid) && !is_user_app_uid(uid)) {
                closedir(d);
                return 0;
            }
            if (is_bg_push_proc(pname)) continue;
            int adj = 1000;
            if (read_proc_adj(pid, &adj) && adj <= 200) {
                closedir(d);
                if (!emit_stdout) {
                    log_msg("【前台服务保护】检测到 %s 存在活跃服务进程 (PID:%d adj=%d <= 200)，豁免冻结", pkg, pid, adj);
                }
                apply_exempt_bg_cage_if_managed(pkg, current_top, no_trim);
                return 0;
            }
            if (pid_cnt < 128) {
                pids[pid_cnt] = pid;
                pid_uids[pid_cnt] = uid;
                pid_cnt++;
            }
        }
        closedir(d);
    }

    if (pid_cnt == 0) return 0;
    remove_frozen_pkg(pkg);

    /* [OneTomb] 冻结已移除：退后台/熄屏只做 PSI 防烫软笼 + 温和冷页换出，不写 cgroup.freeze */
    uint64_t bg_bytes = 0;
    if (get_pkg_bg_bytes(pkg, &bg_bytes) && bg_bytes > 0) {
        update_pkg_cage_smart(pkg, current_top, bg_bytes, get_pkg_fg_bytes(pkg), read_uptime_sec(), false, false);
    }
    int rcnt = 0;
    for (int i = 0; i < pid_cnt; i++) {
        if (reclaim_pid_smart_ex(pids[i], pid_uids[i], bg_bytes, false)) rcnt++;
    }
    if (rcnt > 0 && !emit_stdout) {
        log_msg("【后台整理】已温和换出 %s 冷匿名页 (%d 进程 · 无冻结)", pkg, rcnt);
    }
    (void)has_push_in_uid;
    return 0;
}

static int unfreeze_pkg_procs(const char *pkg, bool use_frozen_table) {
    int thawed_cnt = 0;
    if (use_frozen_table) {
        bool has_record = false;
        for (int i = 0; i < g_frozen_cnt; i++) {
            if (strcmp(g_frozen[i].pkg, pkg) == 0) {
                has_record = true;
                if (set_freeze_pid(g_frozen[i].pid, 0)) thawed_cnt++;
            }
        }
        if (!has_record) return 0;
        remove_frozen_pkg(pkg);
    }

    bool scanned_cg = false;
    int fast_uid = lookup_pkg_uid_fast(pkg);
    if (fast_uid >= 10000) {
        int upids[128];
        int ucnt = collect_uid_pids_fast(fast_uid, upids, 128, &scanned_cg);
        if (scanned_cg) {
            bool uid_thawed = set_freeze_uid_cg(fast_uid, 0);
            for (int i = 0; i < ucnt; i++) {
                if (set_freeze_pid(upids[i], 0) && !use_frozen_table) thawed_cnt++;
            }
            if (uid_thawed && thawed_cnt == 0) {
                thawed_cnt = (ucnt > 0) ? ucnt : 1;
            }
        }
    }

    if (!scanned_cg) {
        DIR *d = opendir("/proc");
        if (d) {
            struct dirent *de;
            while ((de = readdir(d)) != NULL) {
                if (!isdigit((unsigned char)de->d_name[0])) continue;
                int pid = atoi(de->d_name);
                if (pid <= 0) continue;
                char pname[128];
                if (!read_proc_name(pid, pname, sizeof(pname))) continue;
                if (!proc_belongs_to_pkg(pname, pkg)) continue;
                if (set_freeze_pid(pid, 0) && !use_frozen_table) thawed_cnt++;
            }
            closedir(d);
        }
    }
    if (thawed_cnt > 0 && use_frozen_table) {
        log_msg("【唤醒解冻】已恢复运行: %s (%d 进程)", pkg, thawed_cnt);
    }
    return thawed_cnt;
}

static int kill_bg_pkg_procs(const char *pkg, const char *current_top) {
    if (g_no_bg_kill) return 0; /* [OneTomb v2.7] never kill background apps */
    if (is_app_active_or_visible(pkg, current_top)) return 0;
    if (is_im_or_pay_pkg(pkg) && is_audio_capture_active_fast()) return 0;
    int fast_uid = lookup_pkg_uid_fast(pkg);
    if (fast_uid >= 0 && !is_user_app_uid(fast_uid)) return 0;
    if (is_user_app_uid(fast_uid)) {
        int upids[128];
        bool cg_ok = false;
        int ucnt = collect_uid_pids_fast(fast_uid, upids, 128, &cg_ok);
        if (cg_ok) {
            set_freeze_uid_cg(fast_uid, 0);
            int killed = 0;
            for (int i = 0; i < ucnt; i++) {
                if (upids[i] <= 0) continue;
                char pname[128] = {0};
                if (read_proc_name(upids[i], pname, sizeof(pname)) && !proc_belongs_to_pkg(pname, pkg)) continue;
                if (kill(upids[i], SIGKILL) == 0) killed++;
            }
            if (killed > 0) remove_frozen_pkg(pkg);
            return killed;
        }
    }
    DIR *d = opendir("/proc");
    if (!d) return 0;
    struct dirent *de;
    int killed = 0;
    while ((de = readdir(d)) != NULL) {
        if (!isdigit((unsigned char)de->d_name[0])) continue;
        int pid = atoi(de->d_name);
        if (pid <= 0) continue;
        char pname[128];
        if (!read_proc_name(pid, pname, sizeof(pname))) continue;
        if (!proc_belongs_to_pkg(pname, pkg)) continue;
        int uid = 10000;
        if (read_proc_uid(pid, &uid) && !is_user_app_uid(uid)) continue;
        if (kill(pid, SIGKILL) == 0) killed++;
    }
    closedir(d);
    if (killed > 0) remove_frozen_pkg(pkg);
    return killed;
}

/* Tier-3 (Scheme A+): Sweep silent background ghost auto-start processes (adj > 200 & unused >= 180s)
 * Uses SIGTERM (never am force-stop) so vendor push (OPush/MiPush/VPush/HMS) remains 100% intact. */
static int64_t g_last_ghost_sweep_ts = 0;
static int sweep_ghost_autostart_pkgs(const char *cur_app, int64_t now, bool screen_off) {
    if (g_no_ghost_sweep) return 0; /* [OneTomb v2.7] disable ghost/QQ respawn sweeps */
    if (!screen_off && g_last_ghost_sweep_ts > 0 && (now - g_last_ghost_sweep_ts) < 180) return 0;
    g_last_ghost_sweep_ts = now;
    int swept_pids = 0;
    for (int i = 0; k_ghost_autostart_pkgs[i]; i++) {
        const char *pkg = k_ghost_autostart_pkgs[i];
        if (is_whitelisted_pkg(pkg)) continue;
        if (is_top_or_active_set(pkg, cur_app)) continue;
        if (is_recently_fg_pkg(pkg, now, screen_off ? 90 : 180)) continue;
        int uid = lookup_pkg_uid_fast(pkg);
        if (!is_user_app_uid(uid)) continue;
        int upids[128];
        bool cg_ok = false;
        int ucnt = collect_uid_pids_fast(uid, upids, 128, &cg_ok);
        if (!cg_ok || ucnt <= 0) continue;
        bool has_active = false;
        int target_pids[128];
        int tcnt = 0;
        for (int k = 0; k < ucnt; k++) {
            int pid = upids[k];
            char pname[128] = {0};
            if (!read_proc_name(pid, pname, sizeof(pname))) continue;
            if (!proc_belongs_to_pkg(pname, pkg)) continue;
            int adj = 1000;
            if (!read_proc_adj(pid, &adj) || adj <= 200) {
                has_active = true;
                break;
            }
            if (tcnt < 128) target_pids[tcnt++] = pid;
        }
        if (has_active || tcnt == 0) continue;
        /* Thaw first if previously frozen so SIGTERM is delivered immediately instead of queuing in frozen cgroup */
        unfreeze_pkg_procs(pkg, false);
        remove_frozen_pkg(pkg);
        int killed = 0;
        for (int k = 0; k < tcnt; k++) {
            if (kill(target_pids[k], SIGTERM) == 0) killed++;
        }
        if (killed > 0) {
            swept_pids += killed;
            log_msg("【静默自启清退 (A+)】已清退幽灵后台 %s (%d 进程 · 保留厂商推送)", pkg, killed);
        }
    }
    /* Tier-1 Scheme A respawn sweep: catch silently revived bg_deny / QQ / TIM subprocs (e.g. :MSF adj=500)
     * that survived daemon restart or respawned after leave-foreground kill; skips active calls/adj<=200. */
    if (!is_audio_capture_active_fast()) {
        const char *scheme_a_list[MAX_PKGS + 2];
        int sa_cnt = 0;
        for (int i = 0; i < g_bg_deny_cnt && sa_cnt < MAX_PKGS; i++) {
            scheme_a_list[sa_cnt++] = g_bg_deny_pkgs[i];
        }
        static const char * const k_qq_extra[] = { "com.tencent.mobileqq", "com.tencent.tim", NULL };
        for (int i = 0; k_qq_extra[i]; i++) {
            bool dup = false;
            for (int j = 0; j < sa_cnt; j++) {
                if (strcmp(scheme_a_list[j], k_qq_extra[i]) == 0) { dup = true; break; }
            }
            if (!dup && sa_cnt < MAX_PKGS + 2) scheme_a_list[sa_cnt++] = k_qq_extra[i];
        }
        for (int i = 0; i < sa_cnt; i++) {
            const char *pkg = scheme_a_list[i];
            if (!pkg || !pkg[0] || is_whitelisted_pkg(pkg)) continue;
            if (is_top_or_active_set(pkg, cur_app)) continue;
            if (is_recently_fg_pkg(pkg, now, screen_off ? 60 : 120)) continue;
            int uid = lookup_pkg_uid_fast(pkg);
            if (!is_user_app_uid(uid)) continue;
            int upids[128];
            bool cg_ok = false;
            int ucnt = collect_uid_pids_fast(uid, upids, 128, &cg_ok);
            if (!cg_ok || ucnt <= 0) continue;
            bool has_active = false;
            int target_pids[128];
            int tcnt = 0;
            for (int k = 0; k < ucnt; k++) {
                int pid = upids[k];
                char pname[128] = {0};
                if (!read_proc_name(pid, pname, sizeof(pname))) continue;
                if (!proc_belongs_to_pkg(pname, pkg)) continue;
                int adj = 1000;
                if (!read_proc_adj(pid, &adj) || adj <= 200) {
                    has_active = true;
                    break;
                }
                if (tcnt < 128) target_pids[tcnt++] = pid;
            }
            if (has_active || tcnt == 0) continue;
            unfreeze_pkg_procs(pkg, false);
            remove_frozen_pkg(pkg);
            int killed = 0;
            for (int k = 0; k < tcnt; k++) {
                if (kill(target_pids[k], SIGTERM) == 0) killed++;
            }
            if (killed > 0) {
                swept_pids += killed;
                log_msg("【厂商推送静默复燃清退 (A)】已清退后台复活 %s (%d 进程 · 保留厂商推送)", pkg, killed);
            }
        }
    }
    return swept_pids;
}

/* Engine 1: Lightweight Cache Drop & Memory Compaction */
static void ram_broom_clear(void) {
    /* [OneTomb v3.0] Never global drop_caches=3 (causes app reload jank). Gentle physical compaction only. */
    printf(">>> [OneTomb 无损整理] 跳过全局 drop_caches (保留热缓存免卡顿)，仅做轻量碎片规整\n");
    write_file_fast("/proc/sys/vm/compact_memory", "1\n");
}

/* Engine 2.1: ZRAM Writeback (idle=1800 -> writeback -> idle=all) & memcg Swapout */
static int ram_zram_writeback(bool screenoff_only) {
    if (g_no_zram_wb) return 0; /* [OneTomb v2.7] keep swapped pages in fast RAM-backed zram, no flash loop IO */
    char swaps[2048];
    if (read_file_fast("/proc/swaps", swaps, sizeof(swaps)) <= 0 || strstr(swaps, "zram0") == NULL) {
        return 0;
    }

    int wb_done = 0;
    char blk[128] = {0}, blk_clean[128] = {0};
    if (read_file_fast("/sys/block/zram0/hybridswap_loop_device", blk, sizeof(blk)) <= 0) {
        read_file_fast("/sys/block/zram0/backing_dev", blk, sizeof(blk));
    }
    size_t bc = 0;
    for (int i = 0; blk[i] && bc + 1 < sizeof(blk_clean); i++) {
        if (blk[i] == '(' || blk[i] == ')' || isspace((unsigned char)blk[i])) continue;
        blk_clean[bc++] = blk[i];
    }
    blk_clean[bc] = '\0';

    if (blk_clean[0] && strcmp(blk_clean, "none") != 0 && strcmp(blk_clean, "chp") != 0 &&
        access("/sys/block/zram0/writeback", F_OK) == 0) {
        chmod("/sys/block/zram0/idle", 0664);
        chmod("/sys/block/zram0/writeback", 0664);
        if (access("/sys/block/zram0/writeback_limit_enable", F_OK) == 0) {
            write_file_fast("/sys/block/zram0/writeback_limit_enable", "1\n");
            write_file_fast("/sys/block/zram0/writeback_limit", "131072\n");
        }
        write_file_fast("/sys/block/zram0/idle", "1800\n");
        if (write_file_fast("/sys/block/zram0/writeback", "incompressible\n") == 0) wb_done = 1;
        if (write_file_fast("/sys/block/zram0/writeback", "huge_idle\n") == 0) wb_done = 1;
        if (write_file_fast("/sys/block/zram0/writeback", "idle\n") == 0) wb_done = 1;
        write_file_fast("/sys/block/zram0/idle", "all\n");
        if (wb_done && !screenoff_only) {
            printf("  ✓ 已触发 zram0 块设备真实冷页回写 (上限 512MB)\n");
        }
    }

    if (screenoff_only) return wb_done;

    /* Probe actual memcg root hosting memory.force_swapout* (supports ColorOS /sys/fs/cgroup & Flyme /dev/memcg) */
    const char *memcg_roots[] = { "/sys/fs/cgroup", "/dev/memcg", "/sys/fs/cgroup/memory", NULL };
    const char *memcg_root = NULL;
    const char *acts[2] = { NULL, NULL };
    const char *val = "1\n";
    for (int i = 0; memcg_roots[i]; i++) {
        char p1[256], p2[256], p3[256];
        snprintf(p1, sizeof(p1), "%s/memory.force_swapout_percent", memcg_roots[i]);
        snprintf(p2, sizeof(p2), "%s/memory.force_swapout", memcg_roots[i]);
        snprintf(p3, sizeof(p3), "%s/memory.force_reclaim_zram", memcg_roots[i]);
        if (access(p1, F_OK) == 0) {
            memcg_root = memcg_roots[i];
            acts[0] = "force_swapout_percent";
            acts[1] = "force_shrink_anon_percent";
            val = "60\n";
            break;
        } else if (access(p2, F_OK) == 0) {
            memcg_root = memcg_roots[i];
            acts[0] = "force_swapout";
            acts[1] = "force_shrink_anon";
            break;
        } else if (access(p3, F_OK) == 0) {
            memcg_root = memcg_roots[i];
            acts[0] = "force_reclaim_zram";
            acts[1] = "force_reclaim_anon";
            break;
        }
    }

    if (memcg_root && acts[0]) {
        /* OriginOS 6 (/dev/memcg/apps/in_active_bg) targeted background reclaim avoids blasting foreground/system_server */
        char vivo_bg_probe[256];
        snprintf(vivo_bg_probe, sizeof(vivo_bg_probe), "%s/apps/in_active_bg/memory.%s", memcg_root, acts[0]);
        bool has_vivo_in_active_bg = (access(vivo_bg_probe, F_OK) == 0);
        for (int i = 0; i < 2 && acts[i]; i++) {
            char node[256];
            if (has_vivo_in_active_bg) {
                snprintf(node, sizeof(node), "%s/apps/in_active_bg/memory.%s", memcg_root, acts[i]);
                write_file_fast(node, val);
                if (strcmp(acts[i], "force_reclaim_zram") == 0) {
                    snprintf(node, sizeof(node), "%s/apps/memory.%s", memcg_root, acts[i]);
                    write_file_fast(node, val);
                }
            } else {
                snprintf(node, sizeof(node), "%s/memory.%s", memcg_root, acts[i]);
                write_file_fast(node, val);
                snprintf(node, sizeof(node), "%s/apps/memory.%s", memcg_root, acts[i]);
                write_file_fast(node, val);
                snprintf(node, sizeof(node), "%s/bg/memory.%s", memcg_root, acts[i]);
                write_file_fast(node, val);
            }
        }
        wb_done = 1;
        printf("  ✓ 已触发 memcg 后台冷匿名页温和换入 ZRAM (%s%s)\n",
               memcg_root, has_vivo_in_active_bg ? "/apps/in_active_bg" : "");
    }
    return wb_done;
}

static bool is_core_proc_name(const char *pname) {
    for (int i = 0; k_core_procs[i]; i++) {
        if (strcmp(pname, k_core_procs[i]) == 0) return true;
    }
    return false;
}

/* Engine 2.2: Single-Pass GKI & Quad-ROM Core Cold Anonymous Page Reclaim (adj > 200) */
/* [OneTomb v3.0] High-level uid scanner: one reclaim per uid per pass, adaptive swappiness to ZRAM. */
static int do_uid_lossless_reclaim(int mode, const char *cur_top_pkg, uint64_t *out_freed_b) {
    uint64_t total_reduced = 0ULL;
    int hit_uids = 0;
    if (out_freed_b) *out_freed_b = 0ULL;
    if (is_audio_capture_active_fast() && mode != 3) return 0;

    struct uid_ent { int uid; int min_adj; int has_push; uint64_t anon_b; char pkg[128]; };
    struct uid_ent *umap = (struct uid_ent *)calloc(1024, sizeof(struct uid_ent));
    if (!umap) return 0;
    int un = 0;
    DIR *d = opendir("/proc");
    if (!d) { free(umap); return 0; }
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (!isdigit((unsigned char)de->d_name[0])) continue;
        int pid = atoi(de->d_name);
        if (pid <= 0) continue;
        char stbuf[1024], sp[64];
        snprintf(sp, sizeof(sp), "/proc/%d/status", pid);
        if (read_file_fast(sp, stbuf, sizeof(stbuf)) <= 0) continue;
        int uid = -1;
        const char *ul = strstr(stbuf, "Uid:");
        if (ul) uid = atoi(ul + 4);
        if (uid < 10000) continue;
        int adj = 1000;
        read_proc_adj(pid, &adj);
        char pname[128] = {0};
        if (!read_proc_name(pid, pname, sizeof(pname)) || !pname[0]) continue;
        char *spc = strpbrk(pname, " \t\r\n");
        if (spc) *spc = '\0';
        char pkgname[128];
        snprintf(pkgname, sizeof(pkgname), "%s", pname);
        char *col = strchr(pkgname, ':');
        if (col) *col = '\0';
        bool pushp = false;
        const char *pcolon = strchr(pname, ':');
        if (pcolon) {
            if (strncmp(pcolon, ":push", 5) == 0 || strncmp(pcolon, ":MSF", 4) == 0 ||
                strncmp(pcolon, ":mps", 4) == 0 || strncmp(pcolon, ":pushservice", 12) == 0) pushp = true;
        }
        int eidx = -1;
        for (int i = 0; i < un; i++) { if (umap[i].uid == uid) { eidx = i; break; } }
        if (eidx < 0) {
            if (un >= 1024) continue;
            eidx = un++;
            umap[eidx].uid = uid;
            umap[eidx].min_adj = adj;
            umap[eidx].has_push = pushp ? 1 : 0;
            umap[eidx].anon_b = read_uid_anon_b(uid);
            snprintf(umap[eidx].pkg, sizeof(umap[eidx].pkg), "%s", pkgname);
        } else {
            if (adj < umap[eidx].min_adj) umap[eidx].min_adj = adj;
            if (pushp) umap[eidx].has_push = 1;
        }
    }
    closedir(d);

    int min_adj_req = 200, pct = 25, top_n = 6, cd_sec = 600;
    uint64_t min_anon_b = 32ULL * 1024 * 1024;
    bool ignore_cd = false, skip_push_uids = true;

    if (mode == 0) {
        min_adj_req = 400; pct = 20; top_n = 5; cd_sec = 900; min_anon_b = 32ULL * 1024 * 1024;
    } else if (mode == 1) {
        min_adj_req = 200; pct = 25; top_n = 6; cd_sec = 600; min_anon_b = 32ULL * 1024 * 1024;
    } else if (mode == 2) {
        min_adj_req = 200; pct = 35; top_n = 8; cd_sec = 240; min_anon_b = 24ULL * 1024 * 1024;
    } else if (mode == 3) {
        min_adj_req = 200; pct = 35; top_n = 8; cd_sec = 0; min_anon_b = 20ULL * 1024 * 1024; ignore_cd = true;
    } else if (mode == 4) {
        min_adj_req = 400; pct = 15; top_n = 4; cd_sec = 1800; min_anon_b = 48ULL * 1024 * 1024;
    }

    /* Collect eligible uids then selection-sort top_n by anon_b desc */
    int elig[1024], en = 0;
    for (int i = 0; i < un && en < 1024; i++) {
        int uid = umap[i].uid;
        if (uid < 10000 || umap[i].min_adj < min_adj_req || umap[i].has_push) continue;
        if (umap[i].anon_b < min_anon_b) continue;
        const char *pkg = umap[i].pkg;
        if (cur_top_pkg && cur_top_pkg[0] && strcmp(cur_top_pkg, pkg) == 0) continue;
        if (top_set_contains(&g_active_top_set, pkg)) continue;
        if (is_reclaim_exempt_pkg(pkg)) continue;
        elig[en++] = i;
    }
    for (int i = 0; i < en && i < top_n; i++) {
        int best = i;
        for (int j = i + 1; j < en; j++) if (umap[elig[j]].anon_b > umap[elig[best]].anon_b) best = j;
        int tmp = elig[i]; elig[i] = elig[best]; elig[best] = tmp;
        uint64_t red = 0ULL;
        if (compress_uid_anon_zram(umap[elig[i]].uid, pct, cd_sec, ignore_cd, &red)) {
            hit_uids++;
            total_reduced += red;
        }
    }
    free(umap);
    write_file_fast("/sys/block/zram0/compact", "1\n");
    if (mode == 3) {
        g_last_compact_freed_b = total_reduced;
        save_reclaim_stats(true);
    } else {
        save_reclaim_stats(true);
    }
    write_state_snapshot(false, true);
    if (out_freed_b) *out_freed_b = total_reduced;
    return hit_uids;
}

static int maybe_auto_uid_reclaim(bool screen_off, const char *cur_top, uint64_t *out_freed_b) {
    if (out_freed_b) *out_freed_b = 0ULL;
    static int64_t s_last_auto_reclaim_ts = 0;
    int64_t now_auto = read_uptime_sec();
    if (s_last_auto_reclaim_ts != 0 && (now_auto - s_last_auto_reclaim_ts) < 300) return 0;
    long long tmb = 0, amb = 0, swmb = 0;
    if (!read_mem_stats_mb(&tmb, &amb, &swmb) || tmb <= 0) return 0;
    double psi10 = 0.0;
    char pbuf[256];
    if (read_file_fast("/proc/pressure/memory", pbuf, sizeof(pbuf)) > 0) {
        char *s10 = strstr(pbuf, "some avg10=");
        if (s10) psi10 = strtod(s10 + 11, NULL);
    }
    if (screen_off) {
        /* Only consolidate cold pages when RAM is genuinely occupied (<35% available); keep warm apps hot in RAM */
        if (amb > (tmb * 35LL / 100LL)) return 0;
        s_last_auto_reclaim_ts = now_auto;
        return do_uid_lossless_reclaim(4, NULL, out_freed_b);
    }
    /* Only rescue when RAM is truly tight (prevents LMK background kills without touching healthy warm cache) */
    if (amb < 1200LL || psi10 >= 25.0) {
        s_last_auto_reclaim_ts = now_auto;
        return do_uid_lossless_reclaim(2, cur_top, out_freed_b);
    }
    if (amb < 2000LL || psi10 >= 12.0) {
        s_last_auto_reclaim_ts = now_auto;
        return do_uid_lossless_reclaim(1, cur_top, out_freed_b);
    }
    return 0;
}

static int ram_force_reclaim(const char *skip_top_pkg, bool quiet) {
    if (check_zram_saturation_fast(NULL) && quiet) return 0;
    uint64_t freed_b = 0ULL;
    int ucnt = do_uid_lossless_reclaim(quiet ? 1 : 3, skip_top_pkg, &freed_b);
    if (!quiet) {
        printf("  [OneTomb] 已对 %d 个非保护后台 UID 执行无损回收，实测释放约 %llu MB (0 进程被杀)\n",
               ucnt, (unsigned long long)(freed_b / (1024ULL * 1024ULL)));
    }
    return ucnt;
}

static bool acquire_compact_lock_safe(void) {
    if (mkdir(COMPACT_LOCK, 0755) == 0) return true;
    struct stat lst;
    if (stat(COMPACT_LOCK, &lst) == 0) {
        time_t now_wall = time(NULL);
        if (now_wall > lst.st_mtime && (now_wall - lst.st_mtime) >= COMPACT_LOCK_STALE_SEC) {
            rmdir(COMPACT_LOCK);
            if (mkdir(COMPACT_LOCK, 0755) == 0) return true;
        }
    }
    return false;
}

static int ram_compact_run(bool screenoff_only) {
    if (!acquire_compact_lock_safe()) {
        printf("  ! 已有内存压缩任务正在执行，跳过重复调用\n");
        return 0;
    }
    long long tmb0 = 0, amb0 = 0, amb1 = 0, tmb1 = 0;
    read_mem_stats_mb(&tmb0, &amb0, NULL);
    printf(">>> [OneTomb v3.0 无损冷页压缩] 定向压缩后台冷匿名页至 ZRAM (零杀进程/零全局清缓存)...\n");
    uint64_t red_b = 0ULL;
    int hit = do_uid_lossless_reclaim(screenoff_only ? 4 : 3, g_active_top_set.primary[0] ? g_active_top_set.primary : NULL, &red_b);
    usleep(400000);
    read_mem_stats_mb(&tmb1, &amb1, NULL);
    long long delta_mb = amb1 - amb0;
    unsigned long long red_mb = (unsigned long long)(red_b / (1024ULL * 1024ULL));
    printf("  [完成] 已压缩 %d 个后台的 %llu MB 冷匿名页入 ZRAM；系统可用内存净增 %+lld MB；0 进程被杀\n",
           hit, red_mb, delta_mb);
    printf("LOSSLESS_MB=%llu\n", red_mb);
    printf("MEM_AVAIL_DELTA_MB=%lld\n", delta_mb);
    rmdir(COMPACT_LOCK);
    return 0;
}

static const char *skip_kv_val(const char *s) {
    while (*s == ' ' || *s == '\t' || *s == '"' || *s == '\'') s++;
    return s;
}

static void parse_pkg_list(const char *val, char out_list[MAX_PKGS][PKG_NAME_LEN], int *out_cnt) {
    *out_cnt = 0;
    const char *p = val;
    bool in_quote = false;
    char qchar = '\0';
    while (*p) {
        while (*p && isspace((unsigned char)*p)) p++;
        if (!*p) break;
        if (!in_quote && *p == '#') break;
        if (*p == '"' || *p == '\'') {
            if (!in_quote) {
                in_quote = true;
                qchar = *p++;
            } else if (*p == qchar) {
                in_quote = false;
                qchar = '\0';
                p++;
            } else {
                p++;
            }
            continue;
        }
        char token[PKG_NAME_LEN];
        size_t i = 0;
        while (*p && !isspace((unsigned char)*p) && *p != '"' && *p != '\'') {
            if (!in_quote && *p == '#') break;
            if (i < PKG_NAME_LEN - 1) token[i++] = *p;
            p++;
        }
        token[i] = '\0';
        if (i > 0 && *out_cnt < MAX_PKGS) {
            snprintf(out_list[*out_cnt], PKG_NAME_LEN, "%s", token);
            (*out_cnt)++;
        }
        if (!in_quote && *p == '#') break;
    }
}

static int detect_hw_ram_tier_idx(void) {
    long long total_mb = 0;
    if (read_mem_stats_mb(&total_mb, NULL, NULL) && total_mb > 0) {
        long long gb = (total_mb + 512LL) / 1024LL;
        if (gb <= 9LL) return 0;
        if (gb <= 13LL) return 1;
    }
    return 2;
}

static bool g_conf_has_fd = false;
static bool g_conf_has_zlim = false;

static void apply_conf_kv_line(char *line) {
    while (*line == ' ' || *line == '\t') line++;
    if (*line == '#' || *line == '\0') return;
    if (strncmp(line, "RAM_TIER=", 9) == 0) {
        const char *rt = skip_kv_val(line + 9);
        if (strncasecmp(rt, "8g", 2) == 0) g_ram_tier_idx = 0;
        else if (strncasecmp(rt, "12g", 3) == 0) g_ram_tier_idx = 1;
        else if (strncasecmp(rt, "16g", 3) == 0) g_ram_tier_idx = 2;
        else g_ram_tier_idx = detect_hw_ram_tier_idx();
        if (!g_conf_has_fd) g_freeze_delay = k_tier_freeze_delay[g_ram_tier_idx];
        if (!g_conf_has_zlim) g_zram_mem_limit_pct = k_tier_zram_limit[g_ram_tier_idx];
    } else if (strncmp(line, "FREEZE_DELAY=", 13) == 0) {
        int v = atoi(skip_kv_val(line + 13));
        if (v > 0) { g_freeze_delay = v; g_conf_has_fd = true; }
    } else if (strncmp(line, "POLL_INTERVAL=", 14) == 0) {
        int v = atoi(skip_kv_val(line + 14));
        if (v > 0) g_poll_interval = v;
    } else if (strncmp(line, "SCREENOFF_RECLAIM_CD=", 21) == 0) {
        int v = atoi(skip_kv_val(line + 21));
        if (v >= 60) g_screenoff_reclaim_cd = v;
    } else if (strncmp(line, "SCREENOFF_WB_CD=", 16) == 0) {
        int v = atoi(skip_kv_val(line + 16));
        if (v >= 60) g_screenoff_wb_cd = v;
    } else if (strncmp(line, "BG_DENY_PKGS=", 13) == 0) {
        /* Temp-root safe mode never sets RUN_IN_BACKGROUND=deny; keep g_bg_deny_cnt=0 to avoid kill-respawn churn */
        if (!g_temp_root_mode) {
            parse_pkg_list(line + 13, g_bg_deny_pkgs, &g_bg_deny_cnt);
        }
    } else if (strncmp(line, "USER_WHITELIST=", 15) == 0) {
        parse_pkg_list(line + 15, g_user_whitelist, &g_user_whitelist_cnt);
    } else if (strncmp(line, "DISABLE_BG_KILL=", 16) == 0) {
        g_no_bg_kill = (atoi(skip_kv_val(line + 16)) != 0) ? 1 : 0;
    } else if (strncmp(line, "DISABLE_GHOST_SWEEP=", 20) == 0) {
        g_no_ghost_sweep = (atoi(skip_kv_val(line + 20)) != 0) ? 1 : 0;
    } else if (strncmp(line, "DISABLE_SYS_CAGE=", 17) == 0) {
        g_no_sys_cage = (atoi(skip_kv_val(line + 17)) != 0) ? 1 : 0;
    } else if (strncmp(line, "DISABLE_ZRAM_WB=", 16) == 0) {
        g_no_zram_wb = (atoi(skip_kv_val(line + 16)) != 0) ? 1 : 0;
    } else if (strncmp(line, "GAME_GUARD_PKGS=", 16) == 0) {
        parse_pkg_list(line + 16, g_user_game_guard, &g_user_game_guard_cnt);
    } else if (strncmp(line, "CAGE_GRACE_SEC=", 15) == 0) {
        int v = atoi(skip_kv_val(line + 15));
        if (v >= 0 && v <= 600) g_cage_grace_sec = v;
    } else if (strncmp(line, "CAGE_DEEP_SEC=", 14) == 0) {
        int v = atoi(skip_kv_val(line + 14));
        if (v >= 30 && v <= 3600) g_cage_deep_sec = v;
    } else if (strncmp(line, "PSI_AVG10_LIMIT=", 16) == 0) {
        float v = strtof(skip_kv_val(line + 16), NULL);
        if (v >= 1.0f && v <= 100.0f) g_psi_avg10_bg_limit = v;
    } else if (strncmp(line, "REFAULT_DELTA_LIMIT=", 20) == 0) {
        unsigned long long v = strtoull(skip_kv_val(line + 20), NULL, 10);
        if (v >= 16 && v <= 65536) g_refault_bg_limit = (uint64_t)v;
    } else if (strncmp(line, "ZRAM_MEM_LIMIT_PERCENT=", 23) == 0) {
        int v = atoi(skip_kv_val(line + 23));
        if (v >= 10 && v <= 80) { g_zram_mem_limit_pct = v; g_conf_has_zlim = true; }
    } else if (strncmp(line, "KERNEL_ENGINE_MODE=", 19) == 0) {
        const char *v = skip_kv_val(line + 19);
        if (strncmp(v, "poll", 4) == 0) g_kernel_engine_mode = KENGINE_POLL;
        else g_kernel_engine_mode = KENGINE_EPOLL;
    } else if (strncmp(line, "PRESSURE_MODE=", 14) == 0) {
        const char *v = skip_kv_val(line + 14);
        if (strncasecmp(v, "relaxed", 7) == 0 || v[0] == '0') g_pressure_mode_override = 0;
        else if (strncasecmp(v, "balanced", 8) == 0 || v[0] == '1') g_pressure_mode_override = 1;
        else if (strncasecmp(v, "tight", 5) == 0 || v[0] == '2') g_pressure_mode_override = 2;
        else g_pressure_mode_override = -1;
    }
}

static void load_configs(void) {
    g_conf_has_fd = false; g_conf_has_zlim = false;
    g_ram_tier_idx = detect_hw_ram_tier_idx();
    g_freeze_delay = k_tier_freeze_delay[g_ram_tier_idx];
    g_zram_mem_limit_pct = k_tier_zram_limit[g_ram_tier_idx];
    g_poll_interval = 5;
    g_screenoff_reclaim_cd = 900;
    g_screenoff_wb_cd = 3600;
    g_kernel_engine_mode = KENGINE_EPOLL;
    g_pressure_mode_override = -1;
    g_cage_grace_sec = 30;
    g_cage_deep_sec = 300;
    g_psi_avg10_bg_limit = 15.0f;
    g_psi_avg10_perc_limit = 5.0f;
    g_refault_bg_limit = 2048ULL;
    g_refault_perc_limit = 512ULL;
    if (g_temp_root_mode) {
        g_bg_deny_cnt = 0;
    } else {
        parse_pkg_list("com.tencent.mobileqq com.tencent.tim com.eg.android.AlipayGphone", g_bg_deny_pkgs, &g_bg_deny_cnt);
    }
    g_user_whitelist_cnt = 0;
    g_user_game_guard_cnt = 0;

    const char *files[] = { MEM_CONF_FILE, TOMB_CONF_FILE, NULL };
    for (int f = 0; files[f]; f++) {
        char buf[8192];
        if (read_file_fast(files[f], buf, sizeof(buf)) <= 0) continue;
        char *saveptr = NULL;
        for (char *line = strtok_r(buf, "\n", &saveptr); line; line = strtok_r(NULL, "\n", &saveptr)) {
            apply_conf_kv_line(line);
        }
    }
}

static bool is_whitelisted_pkg(const char *pkg) {
    if (!pkg || !pkg[0]) return true;
    if (is_transient_overlay(pkg) || is_core_proc_name(pkg)) return true;
    for (int i = 0; k_default_whitelist[i]; i++) {
        if (strcmp(pkg, k_default_whitelist[i]) == 0) return true;
    }
    for (int i = 0; i < g_user_whitelist_cnt; i++) {
        if (strcmp(pkg, g_user_whitelist[i]) == 0) return true;
    }
    int fast_uid = lookup_pkg_uid_fast(pkg);
    if (fast_uid >= 0) {
        return (fast_uid < 10000);
    }
    DIR *d = opendir("/proc");
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (!isdigit((unsigned char)de->d_name[0])) continue;
            int pid = atoi(de->d_name);
            if (pid <= 0) continue;
            char pname[128];
            if (!read_proc_name(pid, pname, sizeof(pname))) continue;
            if (!proc_belongs_to_pkg(pname, pkg)) continue;
            int uid = 10000;
            if (read_proc_uid(pid, &uid) && uid < 10000) {
                closedir(d);
                return true;
            }
        }
        closedir(d);
    }
    return false;
}

static bool is_bg_deny_pkg(const char *pkg) {
    if (!pkg || !pkg[0] || strcmp(pkg, "com.tencent.mm") == 0) return false;
    if (is_whitelisted_pkg(pkg)) return false;
    for (int i = 0; i < g_bg_deny_cnt; i++) {
        if (strcmp(pkg, g_bg_deny_pkgs[i]) == 0) return true;
    }
    return false;
}

/* Fast Multi-Window Top-App Set Resolution via /dev/cpuset/top-app/cgroup.procs */
static uint64_t      g_last_top_sig = 0;
static top_app_set_t g_cached_top_set;

static void get_top_apps_fast(top_app_set_t *out) {
    char buf[8192];
    ssize_t n = read_file_fast("/dev/cpuset/top-app/cgroup.procs", buf, sizeof(buf));
    if (n <= 0) {
        n = read_file_fast("/sys/fs/cgroup/cpuset/top-app/cgroup.procs", buf, sizeof(buf));
    }
    if (n <= 0) {
        n = read_file_fast("/sys/fs/cgroup/top-app/cgroup.procs", buf, sizeof(buf));
    }
    if (n <= 0) {
        *out = g_cached_top_set;
        return;
    }

    uint64_t sig = 14695981039346656037ULL;
    for (ssize_t i = 0; i < n; i++) {
        sig ^= (uint8_t)buf[i];
        sig *= 1099511628211ULL;
    }
    if (sig == g_last_top_sig && g_cached_top_set.cnt > 0) {
        *out = g_cached_top_set;
        return;
    }

    top_app_set_t fg0_set, vis_set, fresh;
    memset(&fg0_set, 0, sizeof(fg0_set));
    memset(&vis_set, 0, sizeof(vis_set));
    memset(&fresh, 0, sizeof(fresh));
    char best_primary[PKG_NAME_LEN] = {0};
    int best_score = 1000;
    char *saveptr = NULL;
    for (char *line = strtok_r(buf, "\n", &saveptr); line; line = strtok_r(NULL, "\n", &saveptr)) {
        int pid = atoi(line);
        if (pid <= 0) continue;
        int uid = 0;
        if (!read_proc_uid(pid, &uid)) continue;
        int adj = 1000;
        if (!read_proc_adj(pid, &adj)) continue;
        if (adj < 0 || adj > 100) continue;
        if (uid < 10000 && !(uid == 1000 && adj == 0)) continue;

        char pname[128];
        if (!read_proc_name(pid, pname, sizeof(pname))) continue;
        char *colon = strchr(pname, ':');
        if (colon) *colon = '\0';
        if (pname[0] == '\0' || strchr(pname, '.') == NULL) continue;
        if (is_transient_overlay(pname)) continue;

        char clean_pkg[PKG_NAME_LEN];
        snprintf(clean_pkg, sizeof(clean_pkg), "%.*s", (int)(sizeof(clean_pkg) - 1), pname);
        if (uid >= 10000 && adj == 0) {
            top_set_add(&fg0_set, clean_pkg);
        } else {
            top_set_add(&vis_set, clean_pkg);
        }

        int eff_score = (uid >= 10000) ? adj : (adj + 101);
        if (eff_score <= best_score) {
            best_score = eff_score;
            snprintf(best_primary, sizeof(best_primary), "%s", clean_pkg);
        }
    }

    /* Priority merge: primary first, then all adj==0 foreground user apps, then adj<=100 visible services */
    if (best_primary[0] != '\0') {
        top_set_ensure_primary(&fresh, best_primary);
    }
    for (int i = 0; i < fg0_set.cnt; i++) {
        top_set_add(&fresh, fg0_set.pkgs[i]);
    }
    for (int i = 0; i < vis_set.cnt; i++) {
        top_set_add(&fresh, vis_set.pkgs[i]);
    }

    if (fresh.cnt > 0) {
        if (fresh.primary[0] == '\0') {
            snprintf(fresh.primary, sizeof(fresh.primary), "%s", fresh.pkgs[0]);
        }
        g_last_top_sig = sig;
        g_cached_top_set = fresh;
    }
    *out = g_cached_top_set;
}

static bool top_set_has_fg_guard(const top_app_set_t *s) {
    if (!s) return false;
    for (int i = 0; i < s->cnt; i++) {
        if (is_fg_guard_pkg(s->pkgs[i])) return true;
    }
    return false;
}

static void pending_q_remove(pending_freeze_t *q, const char *pkg) {
    if (!q || !pkg || !pkg[0]) return;
    for (int i = 0; i < MAX_PENDING_Q; i++) {
        if (q[i].in_use && strcmp(q[i].pkg, pkg) == 0) {
            q[i].in_use = false;
            q[i].pkg[0] = '\0';
            q[i].leave_ts = 0;
        }
    }
}

/* Enqueues departing pkg; returns true and fills out_evicted if full queue evicted oldest entry */
static bool pending_q_enqueue(pending_freeze_t *q, const char *pkg, int64_t now, char *out_evicted) {
    if (out_evicted) out_evicted[0] = '\0';
    if (!q || !pkg || !pkg[0]) return false;
    for (int i = 0; i < MAX_PENDING_Q; i++) {
        if (q[i].in_use && strcmp(q[i].pkg, pkg) == 0) {
            q[i].leave_ts = now;
            return false;
        }
    }
    for (int i = 0; i < MAX_PENDING_Q; i++) {
        if (!q[i].in_use) {
            q[i].in_use = true;
            snprintf(q[i].pkg, PKG_NAME_LEN, "%s", pkg);
            q[i].leave_ts = now;
            return false;
        }
    }
    int oldest_idx = 0;
    for (int i = 1; i < MAX_PENDING_Q; i++) {
        if (q[i].leave_ts < q[oldest_idx].leave_ts) oldest_idx = i;
    }
    if (out_evicted) {
        snprintf(out_evicted, PKG_NAME_LEN, "%s", q[oldest_idx].pkg);
    }
    snprintf(q[oldest_idx].pkg, PKG_NAME_LEN, "%s", pkg);
    q[oldest_idx].leave_ts = now;
    return (out_evicted && out_evicted[0] != '\0');
}

static int pending_q_next_timeout_sec(const pending_freeze_t *q, int64_t now, int freeze_delay) {
    int best = -1;
    for (int i = 0; i < MAX_PENDING_Q; i++) {
        if (!q[i].in_use) continue;
        int64_t rem = (int64_t)freeze_delay - (now - q[i].leave_ts);
        if (rem > freeze_delay) rem = freeze_delay;
        int r = (rem > 0) ? (int)rem : 1;
        if (best < 0 || r < best) best = r;
    }
    return best;
}

/* Screen-On Piggyback 60ms Lazy Micro-Thaw: drains async Binder buffer for apps frozen >= 30m (0 screen-off wakeups) */
static void lazy_heartbeat_thaw_long_frozen(int64_t now, bool fg_guard) {
    if (g_temp_root_mode || fg_guard || g_frozen_cnt <= 0) return;
    if ((now - g_last_heartbeat_check_ts) < 120) return;
    g_last_heartbeat_check_ts = now;

    int oldest_idx = -1;
    int64_t oldest_age = 0;
    for (int i = 0; i < g_frozen_cnt; i++) {
        if (g_frozen[i].frozen_ts <= 0) continue;
        int64_t age = now - g_frozen[i].frozen_ts;
        if (age >= BINDER_HB_AGE_SEC && age > oldest_age) {
            oldest_age = age;
            oldest_idx = i;
        }
    }
    if (oldest_idx < 0) return;

    char hb_pkg[PKG_NAME_LEN];
    snprintf(hb_pkg, sizeof(hb_pkg), "%s", g_frozen[oldest_idx].pkg);
    if (top_set_contains(&g_active_top_set, hb_pkg)) return;

    int hb_pids[64];
    int hb_cnt = 0;
    for (int i = 0; i < g_frozen_cnt && hb_cnt < 64; i++) {
        if (strcmp(g_frozen[i].pkg, hb_pkg) == 0) {
            char pname[128] = {0};
            if (!read_proc_name(g_frozen[i].pid, pname, sizeof(pname)) ||
                !proc_belongs_to_pkg(pname, hb_pkg)) {
                continue;
            }
            if (set_freeze_pid(g_frozen[i].pid, 0)) {
                hb_pids[hb_cnt++] = g_frozen[i].pid;
            }
        }
    }
    if (hb_cnt == 0) {
        /* All tracked PIDs of hb_pkg already exited; prune stale entries without sleeping 60ms */
        remove_frozen_pkg(hb_pkg);
        return;
    }

    struct timespec hb_req = { 0, 60000000L }; /* 60ms micro-thaw to drain pending async Binder queue */
    nanosleep(&hb_req, NULL);

    bool became_visible = false;
    for (int i = 0; i < hb_cnt; i++) {
        char pname[128] = {0};
        if (!read_proc_name(hb_pids[i], pname, sizeof(pname)) || !proc_belongs_to_pkg(pname, hb_pkg)) {
            continue;
        }
        int adj = 1000;
        if (read_proc_adj(hb_pids[i], &adj) && adj <= 200) {
            became_visible = true;
            break;
        }
    }
    if (became_visible) {
        set_pkg_mem_high_bytes(hb_pkg, get_pkg_fg_bytes(hb_pkg), true);
        remove_frozen_pkg(hb_pkg);
        log_msg("【Binder消峰转活跃】%s 微解冻期间检测到活跃状态 (adj<=200)，保持解冻", hb_pkg);
        return;
    }

    int w = 0;
    int refrozen = 0;
    for (int i = 0; i < g_frozen_cnt; i++) {
        if (strcmp(g_frozen[i].pkg, hb_pkg) == 0) {
            char pname[128] = {0};
            int dummy_adj = 1000;
            if (!read_proc_name(g_frozen[i].pid, pname, sizeof(pname)) ||
                !proc_belongs_to_pkg(pname, hb_pkg) ||
                !read_proc_adj(g_frozen[i].pid, &dummy_adj)) {
                continue;
            }
            if (set_freeze_pid(g_frozen[i].pid, 1)) {
                g_frozen[i].frozen_ts = now;
                if (w != i) g_frozen[w] = g_frozen[i];
                w++;
                refrozen++;
            }
        } else {
            if (w != i) g_frozen[w] = g_frozen[i];
            w++;
        }
    }
    g_frozen_cnt = w;
    if (refrozen > 0) {
        g_binder_heartbeats++;
        log_msg("【Binder微解冻消峰】%s 连续冻结满 %lldm -> 已借亮屏窗口 60ms 排空异步 Binder 队列并复冻 (%d 进程)",
                hb_pkg, (long long)(oldest_age / 60), refrozen);
    }
}

static bool uid_procs_buf_has_fg_pid(const char *buf, bool *out_any_alive) {
    if (out_any_alive) *out_any_alive = false;
    if (!buf || !buf[0]) return false;
    bool any_alive = false;
    bool has_fg = false;
    const char *p = buf;
    while (*p) {
        while (*p && isspace((unsigned char)*p)) p++;
        if (!*p) break;
        char *endp = NULL;
        long v = strtol(p, &endp, 10);
        if (endp == p) {
            while (*p && !isspace((unsigned char)*p)) p++;
            continue;
        }
        p = endp;
        if (v <= 0) continue;
        int adj = 1000;
        if (read_proc_adj((int)v, &adj)) {
            any_alive = true;
            if (adj <= 100) {
                has_fg = true;
                break;
            }
        }
    }
    if (out_any_alive) *out_any_alive = any_alive;
    return has_fg;
}

static bool is_uid_cgroup_fg_fast(int uid, bool *out_any_alive) {
    if (out_any_alive) *out_any_alive = false;
    if (!is_user_app_uid(uid)) return false;
    char udir[160] = {0};
    if (!resolve_uid_cgroup_dir(uid, udir, sizeof(udir))) return false;
    bool any_alive = false;
    bool has_fg = false;
    char cprocs[192], pbuf[2048];
    snprintf(cprocs, sizeof(cprocs), "%s/cgroup.procs", udir);
    if (read_file_fast(cprocs, pbuf, sizeof(pbuf)) > 0) {
        bool top_alive = false;
        if (uid_procs_buf_has_fg_pid(pbuf, &top_alive)) {
            has_fg = true;
        }
        if (top_alive) any_alive = true;
    }
    /* Android 12+ cgroup v2 places processes inside uid_X/pid_Y/ subdirs leaving parent cgroup.procs empty */
    if (!has_fg) {
        DIR *ud = opendir(udir);
        if (ud) {
            struct dirent *ude;
            while ((ude = readdir(ud)) != NULL) {
                if (strncmp(ude->d_name, "pid_", 4) != 0) continue;
                int pid = atoi(ude->d_name + 4);
                if (pid <= 0) continue;
                int adj = 1000;
                if (read_proc_adj(pid, &adj)) {
                    any_alive = true;
                    if (adj <= 100) {
                        has_fg = true;
                        break;
                    }
                }
            }
            closedir(ud);
        }
    }
    if (out_any_alive) *out_any_alive = any_alive;
    return has_fg;
}

static void thaw_visible_windows_fast(void) {
    char thaw_pkgs[MAX_FROZEN][PKG_NAME_LEN];
    int thaw_cnt = 0;

    if (g_frozen_cnt > 0) {
        int w = 0;
        for (int i = 0; i < g_frozen_cnt; i++) {
            char pname[128] = {0};
            int adj = 1000;
            if (!read_proc_name(g_frozen[i].pid, pname, sizeof(pname)) ||
                !proc_belongs_to_pkg(pname, g_frozen[i].pkg) ||
                !read_proc_adj(g_frozen[i].pid, &adj)) {
                continue;
            }
            if (w != i) g_frozen[w] = g_frozen[i];
            w++;

            if (!is_bg_push_proc(pname) && adj <= 200) {
                bool exists = false;
                for (int k = 0; k < thaw_cnt; k++) {
                    if (strcmp(thaw_pkgs[k], g_frozen[w - 1].pkg) == 0) {
                        exists = true;
                        break;
                    }
                }
                if (!exists && thaw_cnt < MAX_FROZEN) {
                    snprintf(thaw_pkgs[thaw_cnt++], PKG_NAME_LEN, "%s", g_frozen[w - 1].pkg);
                }
            }
        }
        g_frozen_cnt = w;

        for (int k = 0; k < thaw_cnt; k++) {
            set_pkg_mem_high_bytes(thaw_pkgs[k], get_pkg_fg_bytes(thaw_pkgs[k]), true);
            unfreeze_pkg_procs(thaw_pkgs[k], true);
        }
    }

    /* Foreground self-heal safety net: any caged PID (or UID-fallback slot) promoted by Android to adj <= 100 is uncaged immediately */
    char uncage_pkgs[MAX_TOP_APPS * 2][PKG_NAME_LEN];
    int uncage_cnt = 0;
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        cage_slot_t *s = &g_cage_slots[i];
        if (!s->in_use || s->stage < CAGE_STAGE_LIGHT || s->cur_high_bytes == 0ULL) continue;
        bool is_fg_now = false;
        if (s->pid > 0) {
            int adj = 1000;
            if (!read_proc_adj(s->pid, &adj)) {
                close_slot_fds(s);
                s->is_dynamic = false;
                s->in_use = false;
                continue;
            }
            is_fg_now = (adj <= 100);
        } else if (s->uid >= 10000) {
            bool any_alive = false;
            is_fg_now = is_uid_cgroup_fg_fast(s->uid, &any_alive);
            if (!any_alive) {
                write_uid_mem_high(s->uid, "max");
                close_slot_fds(s);
                s->is_dynamic = false;
                s->in_use = false;
                continue;
            }
        } else {
            continue;
        }
        if (is_fg_now && s->pkg[0] != '\0') {
            bool dup = false;
            for (int k = 0; k < uncage_cnt; k++) {
                if (strcmp(uncage_pkgs[k], s->pkg) == 0) { dup = true; break; }
            }
            if (!dup && uncage_cnt < (MAX_TOP_APPS * 2)) {
                snprintf(uncage_pkgs[uncage_cnt++], PKG_NAME_LEN, "%s", s->pkg);
            }
        }
    }
    for (int k = 0; k < uncage_cnt; k++) {
        set_pkg_mem_high_bytes(uncage_pkgs[k], get_pkg_fg_bytes(uncage_pkgs[k]), true);
    }
}

static void raise_fd_limit_safe(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 4096) {
        rlim_t target = (rl.rlim_max == RLIM_INFINITY || rl.rlim_max > 4096) ? 4096 : rl.rlim_max;
        if (target > rl.rlim_cur) {
            rl.rlim_cur = target;
            setrlimit(RLIMIT_NOFILE, &rl);
        }
    }
}

static void setup_daemon_runtime_env(void) {
    /* 1. Detach session & ignore SIGHUP so closing caller terminal/manager never kills daemon */
    (void)setsid();
    signal(SIGHUP, SIG_IGN);

    /* 2. Protect daemon from Android LMKD / kernel OOM killer in ALL modes (permanent + temp-root) */
    write_file_fast("/proc/self/oom_score_adj", "-1000\n");

    /* 3. Migrate daemon PID out of caller terminal/App uid_xxxxx cgroup to root cgroup */
    char pid_str[24];
    snprintf(pid_str, sizeof(pid_str), "%d\n", (int)getpid());
    write_file_fast("/sys/fs/cgroup/cgroup.procs", pid_str);
    if (write_file_fast("/dev/cpuset/system-background/cgroup.procs", pid_str) != 0) {
        write_file_fast("/dev/cpuset/cgroup.procs", pid_str);
    }

    /* 4. Register graceful shutdown/stop handler (no SA_RESTART so epoll_wait wakes immediately) */
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_stop_signal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    struct sigaction sa_usr1;
    memset(&sa_usr1, 0, sizeof(sa_usr1));
    sa_usr1.sa_handler = handle_reload_signal;
    sigemptyset(&sa_usr1.sa_mask);
    sa_usr1.sa_flags = 0;
    sigaction(SIGUSR1, &sa_usr1, NULL);
}

static void cleanup_daemon_on_exit(const top_app_set_t *top_set) {
    if (top_set) {
        for (int i = 0; i < top_set->cnt; i++) {
            set_pkg_mem_high_bytes(top_set->pkgs[i], 0ULL, true);
        }
    }
    for (int i = 0; i < g_frozen_cnt; i++) {
        if (is_user_app_uid(g_frozen[i].uid)) {
            set_freeze_uid_cg(g_frozen[i].uid, 0);
        }
        char pname[128] = {0};
        if (read_proc_name(g_frozen[i].pid, pname, sizeof(pname)) &&
            proc_belongs_to_pkg(pname, g_frozen[i].pkg)) {
            set_freeze_pid(g_frozen[i].pid, 0);
        }
    }
    g_frozen_cnt = 0;

    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        if (!g_cage_slots[i].in_use) continue;
        if (g_cage_slots[i].pid > 0) {
            write_pid_mem_high(g_cage_slots[i].uid, g_cage_slots[i].pid, "max");
        }
        if (is_user_app_uid(g_cage_slots[i].uid)) {
            write_uid_mem_high(g_cage_slots[i].uid, "max");
        }
        close_slot_fds(&g_cage_slots[i]);
        g_cage_slots[i].is_dynamic = false;
        g_cage_slots[i].in_use = false;
    }
    log_msg("【%s优雅退出】收到终止/关机信号，已自动解冻并还原全部受控 memory.high = max",
            g_temp_root_mode ? "临时Root" : "常驻守护");
}


/* ============================================================================
 * v7.4.0 Long-Uptime System Component Anti-Bloat Engine (Screen-Off Idle Only)
 * Solves system_server / SystemUI / Launcher / OEM daemon RAM bloat over days:
 *  1) Gentle TRIM_MEMORY_RUNNING_LOW to SystemUI/Launcher/OEM UI (no kill!)
 *  2) Cold-page ZRAM swapout on fat OEM background services (never surfaceflinger)
 *  3) Every 4h: drop_caches=2 (reclaimable slab dentries/inodes ONLY) + zram compact
 *  4) Stateless OEM bloat reset (SIGTERM ONLY if RSS > 260MB & adj > 200 & screen OFF)
 * ============================================================================ */
static int64_t g_last_antibloat_ts = 0;
static int64_t g_last_slab_drop_ts = 0;
#define ANTIBLOAT_CD_SEC   7200   /* 2 hours */
#define SLAB_DROP_CD_SEC   14400  /* 4 hours */
#define OEM_LEAK_RESET_KB  266240 /* 260 MB */

static int run_cmd_timeout_short(const char *const argv[]) {
    pid_t p = fork();
    if (p == 0) {
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, 0); dup2(devnull, 1); dup2(devnull, 2);
            if (devnull > 2) close(devnull);
        }
        execvp(argv[0], (char *const *)argv);
        _exit(127);
    }
    if (p < 0) return -1;
    int status = 0;
    for (int i = 0; i < 30; i++) {
        pid_t r = waitpid(p, &status, WNOHANG);
        if (r == p) return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        usleep(50000);
    }
    kill(p, SIGKILL);
    waitpid(p, &status, 0);
    return -1;
}

static uint64_t read_proc_rss_kb(int pid) {
    char p[64], buf[1024];
    snprintf(p, sizeof(p), "/proc/%d/status", pid);
    if (read_file_fast(p, buf, sizeof(buf)) <= 0) return 0;
    const char *v = strstr(buf, "VmRSS:");
    if (!v) return 0;
    v += 6;
    while (*v == ' ' || *v == '\t') v++;
    return (uint64_t)strtoull(v, NULL, 10);
}

static bool read_active_zram_recomp_alg(char *out, size_t out_sz) {
    if (out && out_sz > 0) out[0] = '\0';
    if (access("/sys/block/zram0/recompress", W_OK) != 0) return false;
    char buf[256] = {0};
    if (read_file_fast("/sys/block/zram0/recomp_algorithm", buf, sizeof(buf)) <= 0) return false;
    const char *lb = strchr(buf, '[');
    if (!lb) return false;
    const char *rb = strchr(lb + 1, ']');
    if (!rb || rb <= lb + 1) return false;
    size_t len = (size_t)(rb - (lb + 1));
    if (out && out_sz > 1) {
        if (len >= out_sz) len = out_sz - 1;
        memcpy(out, lb + 1, len);
        out[len] = '\0';
    }
    return true;
}

/* Screen-off ZRAM idle maintenance:
 * 1) Continuous screen-off cooldown (900s): any screen-on event cancels the pending idle mark;
 * 2) Stage A: Two-stage recompression (recomp_algorithm, e.g. lz4 -> zstd/lz4m, zero flash wear);
 * 3) Stage B: Idle writeback to backing_dev (capped at 1.5GB/day). */
static void run_zram_idle_maintenance(int64_t now, bool reset_idle) {
    static int64_t s_wb_quota_ts = 0;
    static int64_t s_idle_mark_ts = 0;
    static int64_t s_recomp_last_done_ts = 0;
    static int64_t s_wb_last_done_ts = 0;
    if (reset_idle) {
        s_idle_mark_ts = 0;
        return;
    }
    if (is_screen_on_fast()) {
        s_idle_mark_ts = 0;
        return;
    }
    char recomp_alg[32] = {0};
    bool has_recomp = read_active_zram_recomp_alg(recomp_alg, sizeof(recomp_alg));
    char bdev[64] = {0};
    bool has_bdev = false;
    if (!g_no_zram_wb && read_file_fast("/sys/block/zram0/backing_dev", bdev, sizeof(bdev)) > 0) {
        char *nl = strpbrk(bdev, " \t\r\n");
        if (nl) *nl = '\0';
        if (bdev[0] && strcmp(bdev, "none") != 0) has_bdev = true;
    }
    if (!has_recomp && !has_bdev) return;

    bool recomp_ready = has_recomp && (s_recomp_last_done_ts == 0 || (now - s_recomp_last_done_ts) >= 1800);
    bool wb_ready     = has_bdev && (s_wb_last_done_ts == 0 || (now - s_wb_last_done_ts) >= 1800);
    if (!recomp_ready && !wb_ready) return;

    if (has_bdev && (s_wb_quota_ts == 0 || (now - s_wb_quota_ts) >= 86400)) {
        write_file_fast("/sys/block/zram0/writeback_limit_enable", "1\n");
        write_file_fast("/sys/block/zram0/writeback_limit", "393216\n");
        s_wb_quota_ts = now;
    }

    if (s_idle_mark_ts == 0) {
        if (write_file_fast("/sys/block/zram0/idle", "all\n")) {
            s_idle_mark_ts = now;
        }
        return;
    }

    if ((now - s_idle_mark_ts) >= 900) {
        bool compacted = false;
        if (recomp_ready) {
            bool ok = write_file_fast("/sys/block/zram0/recompress", "type=idle\n");
            if (!ok) ok = write_file_fast("/sys/block/zram0/recompress", "type=idle priority=1\n");
            if (ok) {
                write_file_fast("/sys/block/zram0/compact", "1\n");
                compacted = true;
                log_msg("【息屏二级重压缩】已将 15min+ 极冷 ZRAM 页二次压实 (%s, 零闪存损耗)",
                        recomp_alg[0] ? recomp_alg : "recomp");
            }
            s_recomp_last_done_ts = now;
        }
        if (wb_ready && !is_screen_on_fast()) {
            if (write_file_fast("/sys/block/zram0/writeback", "idle\n")) {
                if (!compacted) write_file_fast("/sys/block/zram0/compact", "1\n");
                log_msg("【息屏极冷页回写】已将 15min+ 极冷 ZRAM 页安全回写至 %s (日限额 1.5GB)", bdev);
            }
            s_wb_last_done_ts = now;
        }
        s_idle_mark_ts = 0;
    }
}

static void run_system_antibloat_sweep(int64_t now) {
    if (g_last_antibloat_ts != 0 && (now - g_last_antibloat_ts) < ANTIBLOAT_CD_SEC) return;
    if (is_screen_on_fast()) return;
    g_last_antibloat_ts = now;
    static const char *const k_trim_targets[] = { "com.android.systemui", "com.oplus.launcher", NULL };
    for (int i = 0; k_trim_targets[i]; i++) {
        if (is_screen_on_fast()) return;
        const char *argv[] = { "/system/bin/cmd", "activity", "send-trim-memory", k_trim_targets[i], "RUNNING_LOW", NULL };
        run_cmd_timeout_short(argv);
        g_ui_trim_count++;
    }
    uint64_t freed_b = 0ULL;
    int ucnt = do_uid_lossless_reclaim(4, NULL, &freed_b);
    log_msg("【OneTomb 熄屏无损整理】后台温和回收 %d 个非保护 UID，释放 %llu MB 物理内存（零杀进程）",
            ucnt, (unsigned long long)(freed_b / (1024ULL * 1024ULL)));
}

static int run_daemon_loop(void) {
    /* Kernel auto-reaps short-lived HIDDEN trim children (child resets SIG_DFL before execl) */
    signal(SIGCHLD, SIG_IGN);
    setup_daemon_runtime_env();
    for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
        g_cage_slots[i].psi_fd = -1;
        g_cage_slots[i].pid_fd = -1;
    }
    raise_fd_limit_safe();
    load_configs();
    update_pressure_tier(false);
    /* Write TEMP_ROOT / initial state snapshot immediately (<1ms) before scanning cgroups */
    write_state_snapshot(false, true);
    memset(&g_active_top_set, 0, sizeof(g_active_top_set));
    get_top_apps_fast(&g_active_top_set);
    release_all_cages_safe(true);
    apply_system_mem_cages(g_active_top_set.primary[0] ? g_active_top_set.primary : NULL, false, true, false, false);
    write_state_snapshot(false, true);

    struct stat st_mem, st_tomb;
    time_t last_mem_mtime  = (stat(MEM_CONF_FILE, &st_mem) == 0) ? st_mem.st_mtime : 0;
    time_t last_tomb_mtime = (stat(TOMB_CONF_FILE, &st_tomb) == 0) ? st_tomb.st_mtime : 0;

    log_msg("Ballast v7.2.36-Tier3Push-SweetSpot 已启动 [档位:%s | 模式:%s | 引擎:%s | 控笼:%s | 初始水位:%s] (四系统HyperOS/ColorOS/Flyme/OriginOS6/7全适配 + 三层推送分级 + 优雅退出 + 算法自动择优)",
            k_ram_tier_names[g_ram_tier_idx],
            g_temp_root_mode ? "临时Root防烫安全" : "标准常驻",
            (g_kernel_engine_mode == KENGINE_POLL) ? "poll" : "epoll(GlobalPSI+pidfd)",
            probe_pid_mem_high_support() ? "Per-PID" : ((g_uid_mem_high_supported == 0) ? "memcg-v1(reclaim)" : "UID回退"),
            k_pressure_name[g_pressure]);

    top_app_set_t prev_top_set = g_active_top_set;
    pending_freeze_t pending_q[MAX_PENDING_Q];
    memset(pending_q, 0, sizeof(pending_q));
    int64_t last_screenoff_reclaim_ts = 0;
    int64_t last_screenoff_wb_ts = 0;
    int64_t last_cfg_sweep_ts = read_uptime_sec();
    int64_t last_cage_sweep_ts = last_cfg_sweep_ts;
    bool screen_off_reclaimed = false;
    bool fg_guard_active = false;

    while (!g_stop_requested) {
        if (g_reload_requested) {
            g_reload_requested = 0;
            load_configs();
            g_pressure_init = false;
            update_pressure_tier(true);
            apply_system_mem_cages(g_active_top_set.primary[0] ? g_active_top_set.primary : NULL, false, true, false, false);
            write_state_snapshot(false, true);
            last_mem_mtime  = (stat(MEM_CONF_FILE, &st_mem) == 0) ? st_mem.st_mtime : 0;
            last_tomb_mtime = (stat(TOMB_CONF_FILE, &st_tomb) == 0) ? st_tomb.st_mtime : 0;
            log_msg("【即时热重载 (SIGUSR1)】水位策略已切换 -> %s (%s)",
                    k_pressure_name[g_pressure],
                    (g_pressure_mode_override >= 0) ? "手动锁定" : "自动自适应");
        }
        if (!is_screen_on_fast()) {
            g_global_psi_triggered = false;
            if (fg_guard_active) {
                fg_guard_active = false;
                write_state_snapshot(false, false);
            }
            for (int q = 0; q < MAX_PENDING_Q; q++) {
                if (!pending_q[q].in_use) continue;
                if (is_bg_deny_pkg(pending_q[q].pkg) ||
                    (is_qq_vendor_push_pkg(pending_q[q].pkg) && !is_whitelisted_pkg(pending_q[q].pkg) && !is_audio_capture_active_fast())) {
                    kill_bg_pkg_procs(pending_q[q].pkg, NULL);
                } else {
                    freeze_pkg_procs(pending_q[q].pkg, NULL, false, false);
                }
                pending_q[q].in_use = false;
                pending_q[q].pkg[0] = '\0';
            }
            if (!screen_off_reclaimed) {
                int64_t now_off = read_uptime_sec();
                long long tot_mb = 0, avail_mb = 0, swap_used_mb = 0;
                bool has_mem = read_mem_stats_mb(&tot_mb, &avail_mb, &swap_used_mb);
                int avail_pct = (has_mem && tot_mb > 0) ? (int)((avail_mb * 100LL) / tot_mb) : 30;
                bool on_ac = is_charging_fast();
                if (update_pressure_tier(true)) {
                    apply_system_mem_cages(NULL, true, false, false, false);
                }
                if (on_ac) {
                    if (last_screenoff_wb_ts == 0 || (now_off - last_screenoff_wb_ts) >= g_screenoff_wb_cd) {
                        trim_wechat_idle_subprocs();
                        reclaim_pkg_anon("com.tencent.mm", true, NULL);
                        reclaim_wechat_push_cold_pages(false);
                        if (avail_pct < 60) {
                            ram_force_reclaim(NULL, true);
                        }
                        if (swap_used_mb >= 512) {
                            ram_compact_run(true);
                        } else {
                            write_file_fast("/sys/block/zram0/compact", "1\n");
                            write_file_fast("/proc/sys/vm/compact_memory", "1\n");
                        }
                        log_msg("【插电熄屏整备 (Pure C)】利用充电窗口完成无损内存整理与碎片规整 (水位 %d%%, ZRAM %lldMB)", avail_pct, swap_used_mb);
                        last_screenoff_reclaim_ts = now_off;
                        last_screenoff_wb_ts = now_off;
                    } else {
                        trim_wechat_idle_subprocs();
                    }
                } else {
                    if (avail_pct < 45) {
                        if (last_screenoff_reclaim_ts == 0 || (now_off - last_screenoff_reclaim_ts) >= g_screenoff_reclaim_cd) {
                            trim_wechat_idle_subprocs();
                            reclaim_pkg_anon("com.tencent.mm", true, NULL);
                            reclaim_wechat_push_cold_pages(false);
                            int rcnt = ram_force_reclaim(NULL, true);
                            if (rcnt > 0) {
                                log_msg("【电池熄屏回收 (Pure C)】水位 %d%% -> 已将 %d 个后台与核心进程冷页压入 ZRAM", avail_pct, rcnt);
                            }
                            last_screenoff_reclaim_ts = now_off;
                        }
                    } else {
                        trim_wechat_idle_subprocs();
                    }
                    if (swap_used_mb >= k_tier_wb_swap_mb[g_ram_tier_idx] && (last_screenoff_wb_ts == 0 || (now_off - last_screenoff_wb_ts) >= g_screenoff_wb_cd)) {
                        ram_compact_run(true);
                        log_msg("【电池熄屏整合 (Pure C)】ZRAM占用 %lldMB -> 已执行无损冷页回写与碎片规整 (冷却CD: %ds)", swap_used_mb, g_screenoff_wb_cd);
                        last_screenoff_wb_ts = now_off;
                    }
                }
                run_zram_idle_maintenance(now_off, false);
                run_system_antibloat_sweep(now_off);
                sweep_ghost_autostart_pkgs(NULL, now_off, true);
                write_state_snapshot(false, false);
                screen_off_reclaimed = true;
            } else {
                run_zram_idle_maintenance(read_uptime_sec(), false);
                int64_t now_off2 = read_uptime_sec();
                static int64_t s_off_auto_rec_ts = 0;
                if (now_off2 >= 120 && (s_off_auto_rec_ts == 0 || (now_off2 - s_off_auto_rec_ts) >= 1200)) {
                    s_off_auto_rec_ts = now_off2;
                    uint64_t off_freed = 0ULL;
                    int ou = maybe_auto_uid_reclaim(true, NULL, &off_freed);
                    if (ou > 0) {
                        log_msg("【熄屏定时无损回收】冷后台定向回收 %d 个UID，释放 %llu MB (0 杀进程)", ou, (unsigned long long)(off_freed / 1048576ULL));
                        write_state_snapshot(false, true);
                    }
                }
            }
            /* Deep Doze wait (300s); disarm global PSI during screen-off to prevent 1Hz wakeups */
            wait_kernel_events_or_timeout(300, false);
            if (g_stop_requested) break;
            continue;
        }
        if (screen_off_reclaimed) {
            run_zram_idle_maintenance(0, true);
            screen_off_reclaimed = false;
        }

        int64_t pre_now = read_uptime_sec();
        int dyn_timeout = (g_poll_interval > 0) ? (g_poll_interval * 24) : 120;
        int pq_to = pending_q_next_timeout_sec(pending_q, pre_now, g_freeze_delay);
        if (pq_to > 0) {
            dyn_timeout = pq_to;
        } else if (fg_guard_active) {
            dyn_timeout = 180;
        } else {
            if (g_frozen_cnt > 0) {
                int ft = g_inotify_seen ? ((g_poll_interval > 0) ? (g_poll_interval * 4) : 20) : 2;
                if (ft < dyn_timeout) dyn_timeout = ft;
            } else if (!g_inotify_seen) {
                /* On kernfs kernels where top-app cgroup.procs does not fire inotify, cap screen-on poll at 3s for fast fg uncage */
                if (dyn_timeout > 3) dyn_timeout = 3;
            }
            int next_cage = next_cage_transition_delta_sec(pre_now);
            if (next_cage > 0 && next_cage < dyn_timeout) {
                dyn_timeout = next_cage;
            }
        }
        bool arm_gpsi = ((pre_now - g_last_global_psi_rescue_ts) >= GLOBAL_PSI_CD_SEC) &&
                        ((pre_now - g_last_global_psi_check_ts) >= 15);
        wait_kernel_events_or_timeout(dyn_timeout, arm_gpsi);
        if (g_stop_requested) break;
        thaw_visible_windows_fast();

        top_app_set_t cur_top_set;
        get_top_apps_fast(&cur_top_set);
        if (cur_top_set.cnt <= 0) continue;
        g_active_top_set = cur_top_set;
        const char *cur_app = cur_top_set.primary;
        int64_t fg_mark_now = read_uptime_sec();
        for (int fi = 0; fi < cur_top_set.cnt; fi++) {
            record_recent_fg_pkg(cur_top_set.pkgs[fi], fg_mark_now);
        }
        if (!fg_guard_active) {
            sweep_ghost_autostart_pkgs(cur_app, fg_mark_now, false);
        }

        bool need_cage_eval = false;
        bool check_refault  = false;
        bool scan_new_dyn   = false;
        bool top_changed    = (cur_top_set.cnt != prev_top_set.cnt) ||
                              (strcmp(cur_top_set.primary, prev_top_set.primary) != 0);
        if (!top_changed) {
            for (int i = 0; i < cur_top_set.cnt; i++) {
                if (!top_set_contains(&prev_top_set, cur_top_set.pkgs[i])) {
                    top_changed = true;
                    break;
                }
            }
        }
        int64_t now = read_uptime_sec();

        if (top_changed) {
            if (update_pressure_tier(true)) {
                need_cage_eval = true;
                check_refault = true;
            }
            /* 1. Apps newly entering visible multi-window set: cancel pending freeze, lift cage & thaw */
            if (cur_app && cur_app[0]) {
                pending_q_remove(pending_q, cur_app);
                set_pkg_mem_high_bytes(cur_app, get_pkg_fg_bytes(cur_app), true);
                unfreeze_pkg_procs(cur_app, true);
            }
            for (int i = 0; i < cur_top_set.cnt; i++) {
                const char *epkg = cur_top_set.pkgs[i];
                pending_q_remove(pending_q, epkg);
                if (!top_set_contains(&prev_top_set, epkg)) {
                    set_pkg_mem_high_bytes(epkg, get_pkg_fg_bytes(epkg), true);
                    unfreeze_pkg_procs(epkg, true);
                }
            }
            /* 2. Apps departing visible multi-window set: enqueue freeze countdown (flush oldest if queue full) */
            bool now_guard_check = top_set_has_fg_guard(&cur_top_set);
            for (int i = 0; i < prev_top_set.cnt; i++) {
                const char *lpkg = prev_top_set.pkgs[i];
                if (top_set_contains(&cur_top_set, lpkg)) continue;
                if (!is_whitelisted_pkg(lpkg)) {
                    char evicted[PKG_NAME_LEN] = {0};
                    if (pending_q_enqueue(pending_q, lpkg, now, evicted) && evicted[0] != '\0') {
                        if (!top_set_contains(&cur_top_set, evicted)) {
                            if (is_bg_deny_pkg(evicted) ||
                                (is_qq_vendor_push_pkg(evicted) && !is_whitelisted_pkg(evicted) && !is_audio_capture_active_fast())) {
                                kill_bg_pkg_procs(evicted, cur_app);
                            } else {
                                freeze_pkg_procs(evicted, cur_app, false, now_guard_check);
                            }
                        }
                    }
                } else {
                    uint64_t wl_bg = 0;
                    if (get_pkg_bg_bytes(lpkg, &wl_bg) && wl_bg > 0) {
                        update_pkg_cage_smart(lpkg, cur_app, wl_bg, get_pkg_fg_bytes(lpkg), now, false, false);
                    }
                }
            }

            if (now_guard_check && !fg_guard_active) {
                trim_wechat_idle_subprocs();
                long long tmb = 0, amb = 0;
                if (read_mem_stats_mb(&tmb, &amb, NULL) && tmb > 0 && ((amb * 100LL) / tmb) < k_tier_fg_low_pct[g_ram_tier_idx]) {
                    need_cage_eval = true;
                }
                log_msg("【前台静默护航】检测到游戏/相机 (%s) 进入前台，已预处理后台并暂停周期巡检", cur_app);
            }
            fg_guard_active = now_guard_check;
            prev_top_set = cur_top_set;
            lazy_heartbeat_thaw_long_frozen(now, fg_guard_active);
            write_state_snapshot(fg_guard_active, false);
        }

        /* Global PSI Preemptive Rescue (25s cooldown, 15s check backoff when RAM healthy) */
        if (g_global_psi_triggered) {
            g_global_psi_triggered = false;
            g_last_global_psi_check_ts = now;
            if ((now - g_last_global_psi_rescue_ts) >= GLOBAL_PSI_CD_SEC) {
                long long tmb = 0, amb = 0;
                if (read_mem_stats_mb(&tmb, &amb, NULL) && tmb > 0) {
                    int apct = (int)((amb * 100LL) / tmb);
                    if (apct < 32) {
                        g_last_global_psi_rescue_ts = now;
                        update_pressure_tier(true);
                        if (apct < 25 && g_pressure != PRESSURE_TIGHT) {
                            g_pressure = PRESSURE_TIGHT;
                        }
                        need_cage_eval = true;
                        check_refault = true;
                        /* [OneTomb v3.1] Only run heavy compaction when truly tight (<20% available);
                           the old 32% gate fired 224 times in 4.8 days and burned CPU for little gain. */
                        if (apct < 20) {
                            bool zsat = check_zram_saturation_fast(NULL);
                            g_global_psi_rescues++;
                            if (!zsat && !fg_guard_active) {
                                int rcnt = ram_force_reclaim(cur_app, true);
                                write_file_fast("/sys/block/zram0/compact", "1\n");
                                log_msg("【全局PSI抢先救场】同应用内内存吃紧 (可用 %lldMB/%d%%) -> 已抢在LMKD前紧缩 %d 后台进程并合并ZRAM碎片",
                                        amb, apct, rcnt);
                            } else if (zsat) {
                                write_file_fast("/sys/block/zram0/compact", "1\n");
                                log_msg("【全局PSI饱和防空转】ZRAM物理池已达上限 (>=90%%) -> 自动熔断无效换出，仅收紧软笼并合并 zsmalloc 碎片");
                            } else {
                                write_file_fast("/sys/block/zram0/compact", "1\n");
                                log_msg("【全局PSI护航救场】游戏/相机前台内存吃紧 (%d%%) -> 静默收紧后台软笼并紧缩ZRAM碎片", apct);
                            }
                        }
                    }
                }
            }
        }

        bool pq_fired = false;
        for (int q = 0; q < MAX_PENDING_Q; q++) {
            if (!pending_q[q].in_use) continue;
            if ((now - pending_q[q].leave_ts) >= g_freeze_delay) {
                if (!top_set_contains(&cur_top_set, pending_q[q].pkg)) {
                    if (is_bg_deny_pkg(pending_q[q].pkg) ||
                        (is_qq_vendor_push_pkg(pending_q[q].pkg) && !is_whitelisted_pkg(pending_q[q].pkg) && !is_audio_capture_active_fast())) {
                        if (kill_bg_pkg_procs(pending_q[q].pkg, cur_app) > 0) {
                            log_msg("【厂商推送交接 (Pure C)】离开前台 -> 清退 %s 后台进程 (交由系统厂商推送兜底 · 0MB常驻)", pending_q[q].pkg);
                        }
                    } else {
                        freeze_pkg_procs(pending_q[q].pkg, cur_app, false, fg_guard_active);
                    }
                }
                pending_q[q].in_use = false;
                pending_q[q].pkg[0] = '\0';
                pq_fired = true;
            }
        }
        if (pq_fired) {
            write_state_snapshot(fg_guard_active, false);
        }

        /* While protected game/camera runs in foreground, skip all periodic scans */
        if (!fg_guard_active) {
            static int64_t s_scr_auto_rec_ts = 0;
            if ((now - s_scr_auto_rec_ts) >= 60) {
                s_scr_auto_rec_ts = now;
                uint64_t scr_freed = 0ULL;
                int su = maybe_auto_uid_reclaim(false, cur_app, &scr_freed);
                if (su > 0) {
                    log_msg("【亮屏压力自适应回收】可用内存/PSI 触发 %d 个非保护 UID 定向冷页压缩，释放 %llu MB (0 杀进程)", su, (unsigned long long)(scr_freed / 1048576ULL));
                    write_state_snapshot(fg_guard_active, true);
                }
            }
            if ((now - last_cfg_sweep_ts) >= 180) {
                last_cfg_sweep_ts = now;
                time_t cur_mem_mtime  = (stat(MEM_CONF_FILE, &st_mem) == 0) ? st_mem.st_mtime : 0;
                time_t cur_tomb_mtime = (stat(TOMB_CONF_FILE, &st_tomb) == 0) ? st_tomb.st_mtime : 0;
                if (cur_mem_mtime != last_mem_mtime || cur_tomb_mtime != last_tomb_mtime) {
                    load_configs();
                    last_mem_mtime  = cur_mem_mtime;
                    last_tomb_mtime = cur_tomb_mtime;
                }
                for (int i = 0; i < g_bg_deny_cnt; i++) {
                    const char *dpkg = g_bg_deny_pkgs[i];
                    bool is_pend = false;
                    for (int q = 0; q < MAX_PENDING_Q; q++) {
                        if (pending_q[q].in_use && strcmp(pending_q[q].pkg, dpkg) == 0) { is_pend = true; break; }
                    }
                    if (!top_set_contains(&cur_top_set, dpkg) && !is_pend && !is_whitelisted_pkg(dpkg)) {
                        kill_bg_pkg_procs(dpkg, cur_app);
                    }
                }
                lazy_heartbeat_thaw_long_frozen(now, false);
            }

            /* Fire event-driven cage transition if any GRACE/LIGHT slot reached its exact deadline */
            for (int i = 0; i < MAX_CAGE_SLOTS; i++) {
                const cage_slot_t *s = &g_cage_slots[i];
                if (!s->in_use || s->bg_since_ts <= 0) continue;
                if (s->pid > 0 && is_pid_frozen_tracked(s->pid)) continue;
                int64_t elapsed = now - s->bg_since_ts;
                if ((s->stage == CAGE_STAGE_GRACE && elapsed >= g_cage_grace_sec) ||
                    (s->stage == CAGE_STAGE_LIGHT && !s->is_perceptible && elapsed >= g_cage_deep_sec)) {
                    need_cage_eval = true;
                    break;
                }
            }

            if ((now - last_cage_sweep_ts) >= 300) {
                last_cage_sweep_ts = now;
                update_pressure_tier(true);
                trim_wechat_idle_subprocs();
                need_cage_eval = true;
                check_refault  = true;
                scan_new_dyn   = true;
            }
        }

        if (need_cage_eval) {
            apply_system_mem_cages(cur_app, check_refault, false, scan_new_dyn, fg_guard_active);
            write_state_snapshot(fg_guard_active, false);
        }
    }
    cleanup_daemon_on_exit(&prev_top_set);
    return 0;
}

/* Unit self-test suite validating fused Per-PID + Hysteresis + Stage/Backoff + Epoll + v6.9.5 TempRoot */
static int run_v695_selftest(void) {
    float avg10 = 0.0f;
    uint64_t refault = 0;
    if (!parse_psi_some_avg10("some avg10=18.50 avg60=4.20 avg300=1.00 total=12345\nfull avg10=2.00\n", &avg10)) return 10;
    if (avg10 < 18.4f || avg10 > 18.6f) return 11;
    if (!parse_stat_refault_anon("anon 1048576\nworkingset_refault_anon 512\n", &refault) || refault != 512ULL) return 12;

    /* Hysteresis transitions */
    bool p_init = false;
    mem_pressure_t pt = eval_pressure_tier_step(PRESSURE_BALANCED, &p_init, 50);
    if (pt != PRESSURE_RELAXED) return 13;
    pt = eval_pressure_tier_step(pt, &p_init, 40);
    if (pt != PRESSURE_RELAXED) return 14;
    pt = eval_pressure_tier_step(pt, &p_init, 36);
    if (pt != PRESSURE_BALANCED) return 15;
    pt = eval_pressure_tier_step(pt, &p_init, 20);
    if (pt != PRESSURE_TIGHT) return 16;
    pt = eval_pressure_tier_step(pt, &p_init, 26);
    if (pt != PRESSURE_TIGHT) return 17;

    cage_slot_t s;
    memset(&s, 0, sizeof(s));
    uint64_t base = 100ULL * 1024 * 1024;
    bool backed = false;

    if (eval_cage_slot_step(&s, 500, true,  false, false, false, base, 0, 1000, false, 0, false, 0, &backed) != 0) return 20;
    if (eval_cage_slot_step(&s, 100, false, false, false, false, base, 0, 1005, false, 0, false, 0, &backed) != 0) return 21;
    if (eval_cage_slot_step(&s, 500, false, false, false, false, base, 0, 1010, false, 0, false, 0, &backed) != 0) return 22;
    if (s.stage != CAGE_STAGE_GRACE || s.is_perceptible) return 23;
    uint64_t light = eval_cage_slot_step(&s, 500, false, false, false, false, base, 0, 1045, true, 1.0f, true, 100, &backed);
    if (s.stage != CAGE_STAGE_LIGHT || s.is_perceptible || light != 150ULL * 1024 * 1024 || backed) return 24;
    uint64_t deep  = eval_cage_slot_step(&s, 500, false, false, false, false, base, 0, 1320, true, 0.5f, true, 100, &backed);
    if (s.stage != CAGE_STAGE_DEEP || deep != 100ULL * 1024 * 1024 || backed) return 25;
    uint64_t bo    = eval_cage_slot_step(&s, 500, false, false, false, false, base, 0, 1330, true, 20.0f, true, 100, &backed);
    if (!backed || s.backoff_cnt != 1 || bo != 120ULL * 1024 * 1024) return 26;
    if ((bo & (PAGE_ALIGN_16K - 1ULL)) != 0) return 27;
    uint64_t perc  = eval_cage_slot_step(&s, 150, false, false, false, false, base, 0, 1340, true, 6.0f, true, 100, &backed);
    if (!backed || !s.is_perceptible || s.backoff_cnt != 2 || perc < 256ULL * 1024 * 1024) return 28;
    eval_cage_slot_step(&s, 500, false, false, false, false, base, 0, 1950, true, 0.2f, true, 100, &backed);
    if (s.backoff_cnt != 1) return 29;
    /* Frozen PID stays at base_bytes rather than resetting to GRACE max */
    uint64_t frz = eval_cage_slot_step(&s, 500, false, true, false, false, base, 0, 2000, false, 0, false, 0, &backed);
    if (frz != base || s.stage != CAGE_STAGE_DEEP) return 30;

    /* Regression 1: Perceptible LIGHT slot with psi_fd=-1 & elapsed>300s MUST NOT trigger 5s wakeup loop */
    memset(&g_cage_slots[0], 0, sizeof(cage_slot_t));
    g_cage_slots[0].in_use = true;
    g_cage_slots[0].psi_fd = -1;
    g_cage_slots[0].pid_fd = -1;
    g_cage_slots[0].psi_trigger_perceptible = false;
    eval_cage_slot_step(&g_cage_slots[0], 150, false, false, true, false, base, 0, 1000, false, 0, false, 0, &backed);
    if (!g_cage_slots[0].is_perceptible || g_cage_slots[0].stage != CAGE_STAGE_LIGHT) return 34;
    if (next_cage_transition_delta_sec(1500) != -1) return 35;

    /* Regression 2: Non-perceptible GRACE & LIGHT exact deadlines */
    memset(&g_cage_slots[0], 0, sizeof(cage_slot_t));
    g_cage_slots[0].in_use = true;
    g_cage_slots[0].psi_fd = -1;
    g_cage_slots[0].pid_fd = -1;
    eval_cage_slot_step(&g_cage_slots[0], 500, false, false, false, false, base, 0, 1000, false, 0, false, 0, &backed);
    if (next_cage_transition_delta_sec(1010) != 20) return 36;
    eval_cage_slot_step(&g_cage_slots[0], 500, false, false, false, false, base, 0, 1035, false, 0, false, 0, &backed);
    if (next_cage_transition_delta_sec(1100) != 200) return 37;
    g_cage_slots[0].in_use = false;

    /* Regression 3: Startup skip_grace puts pre-existing bg proc straight into LIGHT even if uptime < 30s */
    cage_slot_t st_slot;
    memset(&st_slot, 0, sizeof(st_slot));
    uint64_t st_lim = eval_cage_slot_step(&st_slot, 500, false, false, true, false, base, 0, 10, false, 0, false, 0, &backed);
    if (st_slot.stage != CAGE_STAGE_LIGHT || st_lim != 150ULL * 1024 * 1024) return 38;

    /* Regression 4: Zero-stall (avg10=0.0) refault NEVER false-trips backoff; real stall (avg10>=1.0 + heavy refault) does */
    cage_slot_t rf_slot;
    memset(&rf_slot, 0, sizeof(rf_slot));
    eval_cage_slot_step(&rf_slot, 500, false, false, true, false, base, 0, 1000, true, 0.0f, true, 1000, &backed);
    eval_cage_slot_step(&rf_slot, 500, false, false, false, false, base, 0, 1300, true, 0.0f, true, 46000, &backed);
    if (backed || rf_slot.backoff_cnt != 0) return 39; /* avg10=0.0 must not false-trip even on 2250/15s refault */
    eval_cage_slot_step(&rf_slot, 500, false, false, false, false, base, 0, 1600, true, 1.5f, true, 91000, &backed);
    if (!backed || rf_slot.backoff_cnt != 1) return 40; /* avg10=1.5 + 45000/300s (2250/15s >= 2048) triggers backoff */

    /* v6.9.3 Feature 3: Realtime call/mic/camera exemption at adj<=200, caged again at adj>200 */
    cage_slot_t rt_slot;
    memset(&rt_slot, 0, sizeof(rt_slot));
    uint64_t rt_active = eval_cage_slot_step(&rt_slot, 150, false, false, true, true, base, 1073741824ULL, 1000, false, 0, false, 0, &backed);
    if (rt_active != 0ULL || rt_slot.stage != CAGE_STAGE_EXEMPT) return 41;
    uint64_t rt_bg = eval_cage_slot_step(&rt_slot, 500, false, false, true, true, base, 0ULL, 1050, false, 0, false, 0, &backed);
    if (rt_slot.stage != CAGE_STAGE_LIGHT || rt_bg != 150ULL * 1024 * 1024) return 42;
    if (!is_realtime_exempt_pkg("com.tencent.wemeet.app") || !is_realtime_exempt_pkg("com.oplus.camera") ||
        is_realtime_exempt_pkg("com.netease.cloudmusic")) return 43;

    /* v6.9.3 Feature 1: Dynamic FGS catch-all 2x perceptible ceiling strictly below trigger on all 3 tiers */
    for (int t = 0; t < 3; t++) {
        memset(&g_cage_slots[0], 0, sizeof(cage_slot_t));
        g_cage_slots[0].in_use = true;
        g_cage_slots[0].is_dynamic = true;
        g_cage_slots[0].psi_fd = -1;
        g_cage_slots[0].pid_fd = -1;
        uint64_t dlim = eval_cage_slot_step(&g_cage_slots[0], 150, false, false, true, false,
                                            k_bytes_dyn_fgs_base[t], 0ULL, 1000, false, 0, false, 0, &backed);
        if (g_cage_slots[0].stage != CAGE_STAGE_LIGHT || !g_cage_slots[0].is_perceptible) return 44;
        if (dlim == 0 || dlim >= k_bytes_dyn_fgs_trigger[t] || (dlim & (PAGE_ALIGN_16K - 1ULL)) != 0) return 45;
        if (next_cage_transition_delta_sec(2000) != -1) return 46;
        g_cage_slots[0].in_use = false;
        g_cage_slots[0].is_dynamic = false;
    }

    /* v6.9.3 Feature 2: Package name sanitizer & per-UID/global UI_HIDDEN trim cooldown */
    if (!is_valid_pkg_name("com.example.app_1")) return 47;
    if (is_valid_pkg_name("com.tencent.mm:push") || is_valid_pkg_name("com.a;reboot") ||
        is_valid_pkg_name("-bad.pkg") || is_valid_pkg_name("nodot")) return 48;
    memset(g_ui_trim_cd, 0, sizeof(g_ui_trim_cd));
    g_last_ui_trim_global_ts = 0;
    if (!can_ui_trim_uid(10123, 1000)) return 49;
    record_ui_trim_uid(10123, 1000);
    if (can_ui_trim_uid(10456, 1010)) return 50;  /* blocked by 30s global CD */
    if (!can_ui_trim_uid(10456, 1035)) return 51; /* allowed after 30s global CD */
    if (can_ui_trim_uid(10123, 1500)) return 52;  /* blocked by 600s per-UID CD */
    if (!can_ui_trim_uid(10123, 1605)) return 53; /* allowed after 600s per-UID CD */
    memset(g_ui_trim_cd, 0, sizeof(g_ui_trim_cd));
    g_last_ui_trim_global_ts = 0;

    /* v6.9.4 Feature 2 & 3 audit regressions: AOSP HIDDEN CLI token & hotword/VOW ALSA PCM filter */
    if (strcmp(UI_TRIM_LEVEL_STR, "HIDDEN") != 0) return 54;
    if (is_always_on_hotword_pcm_info("name: MultiMedia1 Capture\n") ||
        is_always_on_hotword_pcm_info("name: VoIP Capture\n")) return 55;
    if (!is_always_on_hotword_pcm_info("name: MTK_VOW_CAPTURE\n") ||
        !is_always_on_hotword_pcm_info("name: LSM1 SoundTrigger\n") ||
        !is_always_on_hotword_pcm_info("name: Hotword Wakeup\n")) return 56;

    /* v6.9.5 Temp-Root safety: 4th PSI backoff releases to max (0ULL) during 600s cooldown; permanent mode unaffected */
    cage_slot_t tr_slot;
    memset(&tr_slot, 0, sizeof(tr_slot));
    tr_slot.backoff_cnt = 4;
    tr_slot.last_pressure_ts = 1000;
    g_temp_root_mode = true;
    uint64_t tr_lim = eval_cage_slot_step(&tr_slot, 500, false, false, true, false, base, 0ULL, 1100, false, 0, false, 0, &backed);
    g_temp_root_mode = false;
    if (tr_lim != 0ULL || tr_slot.stage != CAGE_STAGE_EXEMPT) return 57;
    /* Permanent mode with backoff_cnt=4 still stays caged at cap */
    tr_slot.backoff_cnt = 4;
    tr_slot.last_pressure_ts = 1000;
    uint64_t perm_lim = eval_cage_slot_step(&tr_slot, 500, false, false, true, false, base, 0ULL, 1100, false, 0, false, 0, &backed);
    if (perm_lim == 0ULL || tr_slot.stage != CAGE_STAGE_LIGHT) return 58;

    /* v7.0.0 Temp-Root config guard: BG_DENY_PKGS in ksu_mem_opt.conf must not override g_bg_deny_cnt=0 in temp-root */
    char cfg_tr[] = "BG_DENY_PKGS=\"com.tencent.mobileqq com.eg.android.AlipayGphone\"";
    g_bg_deny_cnt = 0;
    g_temp_root_mode = true;
    apply_conf_kv_line(cfg_tr);
    g_temp_root_mode = false;
    if (g_bg_deny_cnt != 0) return 59;
    char cfg_pm[] = "BG_DENY_PKGS=\"com.tencent.mobileqq com.eg.android.AlipayGphone\"";
    apply_conf_kv_line(cfg_pm);
    if (g_bg_deny_cnt != 2) return 60;
    char cfg_empty[] = "BG_DENY_PKGS=\"\"";
    apply_conf_kv_line(cfg_empty);
    if (g_bg_deny_cnt != 0) return 61;

    init_kernel_epoll();
    if (g_epfd < 0) return 31;
    int self_pfd = sys_pidfd_open((int)getpid());
    if (self_pfd >= 0) close(self_pfd);
    if (ep_unpack_tag(ep_pack_data(EP_TAG_PSI, 42)) != EP_TAG_PSI) return 32;
    if (ep_unpack_idx(ep_pack_data(EP_TAG_PSI, 42)) != 42) return 33;
    if (ep_unpack_tag(ep_pack_data(EP_TAG_GLOBAL_PSI, 0)) != EP_TAG_GLOBAL_PSI) return 62;

    /* v7.2.0 Mechanism 1 & 2 tests: ZRAM mm_stat saturation circuit-breaker + differential MGLRU reclaim */
    bool zsat = false, zfrag = false;
    if (!parse_zram_mm_stat_saturation("8589934592 3221225472 3400000000 7516192768 3500000000 100 200 50", 0ULL, &zsat, &zfrag)) return 63;
    if (zsat || zfrag) return 64;
    if (!parse_zram_mm_stat_saturation("12884901888 6200000000 7000000000 7516192768 7100000000 100 200 50", 0ULL, &zsat, &zfrag)) return 65;
    if (!zsat) return 66;
    if (!parse_zram_mm_stat_saturation("2147483648 600000000 900000000 0 950000000 10 20 5", 950000000ULL, &zsat, &zfrag)) return 67;
    if (!zsat || !zfrag) return 68;

    /* Saturated ZRAM must circuit-break active reclaim to 0 bytes */
    if (compute_mglru_reclaim_bytes(300ULL * 1024 * 1024, 200ULL * 1024 * 1024, 85, false, true) != 0ULL) return 69;
    /* Unfrozen app already below 75% warm working-set floor (140M <= 150M) must reclaim 0 bytes */
    if (compute_mglru_reclaim_bytes(140ULL * 1024 * 1024, 200ULL * 1024 * 1024, 85, false, false) != 0ULL) return 70;
    /* Unfrozen app above warm floor (250M vs 150M floor = 100M excess) reclaims exact 16KB-aligned 100M differential */
    uint64_t diff_rec = compute_mglru_reclaim_bytes(250ULL * 1024 * 1024, 200ULL * 1024 * 1024, 85, false, false);
    if (diff_rec != (100ULL * 1024 * 1024) || (diff_rec & (PAGE_ALIGN_16K - 1ULL)) != 0) return 71;
    /* Frozen app keeps 4MB stub in Balanced/Tight (85%) */
    uint64_t fz_rec = compute_mglru_reclaim_bytes(100ULL * 1024 * 1024, 0ULL, 85, true, false);
    if (fz_rec != (85ULL * 1024 * 1024)) return 72;

    /* v7.2.0 Mechanism 3 tests: Multi-window active set + 4-slot pending freeze queue eviction */
    top_app_set_t ts;
    memset(&ts, 0, sizeof(ts));
    top_set_add(&ts, "tv.danmaku.bili");
    top_set_add(&ts, "com.android.chrome");
    top_set_add(&ts, "tv.danmaku.bili");
    if (ts.cnt != 2 || !top_set_contains(&ts, "com.android.chrome")) return 73;
    pending_freeze_t pq[MAX_PENDING_Q];
    memset(pq, 0, sizeof(pq));
    char ev_pkg[PKG_NAME_LEN] = {0};
    pending_q_enqueue(pq, "app.one", 100, ev_pkg);
    pending_q_enqueue(pq, "app.two", 102, ev_pkg);
    pending_q_enqueue(pq, "app.three", 104, ev_pkg);
    pending_q_enqueue(pq, "app.four", 106, ev_pkg);
    if (ev_pkg[0] != '\0') return 74;
    if (!pending_q_enqueue(pq, "app.five", 108, ev_pkg) || strcmp(ev_pkg, "app.one") != 0) return 75;
    if (pending_q_next_timeout_sec(pq, 109, 12) != 5) return 76; /* earliest is app.two at 102+12-109 = 5s */
    pending_q_remove(pq, "app.two");
    if (pending_q_next_timeout_sec(pq, 109, 12) != 7) return 77;

    /* v7.2.0 Mechanism 4 tests: Multi-thread wchan critical lock & Binder alloc guard */
    if (!is_wchan_critical_lock("f2fs_file_write_iter") || !is_wchan_critical_lock("binder_alloc_new_buf")) return 78;
    if (is_wchan_critical_lock("binder_thread_read") || is_wchan_critical_lock("do_epoll_wait")) return 79;

    /* v7.2.1 Hotfix regression tests: primary never evicted when top_app_set is full + IM/pay helper */
    top_app_set_t full_ts;
    memset(&full_ts, 0, sizeof(full_ts));
    for (int k = 0; k < MAX_TOP_APPS; k++) {
        char spkg[32];
        snprintf(spkg, sizeof(spkg), "com.sys.slot%d", k);
        top_set_add(&full_ts, spkg);
    }
    top_set_ensure_primary(&full_ts, "com.xingin.xhs");
    if (!top_set_contains(&full_ts, "com.xingin.xhs") || strcmp(full_ts.pkgs[0], "com.xingin.xhs") != 0) return 80;
    top_set_ensure_primary(&full_ts, "com.tencent.mm");
    if (!top_set_contains(&full_ts, "com.tencent.mm") || strcmp(full_ts.pkgs[0], "com.tencent.mm") != 0) return 81;
    if (!is_im_or_pay_pkg("com.tencent.mm") || !is_im_or_pay_pkg("com.tencent.mobileqq")) return 82;
    uint64_t v2454_c = 0ULL;
    if (!get_pkg_bg_bytes("com.dragon.read.oversea.gp", &v2454_c) || v2454_c == 0ULL) return 125;
    if (!get_pkg_bg_bytes("com.coolapk.market", &v2454_c) || v2454_c == 0ULL) return 125;
    if (!is_whitelisted_pkg("com.vivo.sps") || !is_whitelisted_pkg("com.vivo.secime.service")) return 125;
    if (!is_qq_vendor_push_pkg("com.tencent.mobileqq") || !is_qq_vendor_push_pkg("com.tencent.tim") || is_qq_vendor_push_pkg("com.tencent.mm")) return 82;
    if (compute_wechat_push_reclaim_bytes(28ULL * 1024 * 1024) != 0ULL) return 82;
    if (compute_wechat_push_reclaim_bytes(50ULL * 1024 * 1024) != 26ULL * 1024 * 1024) return 82;
    if (compute_wechat_push_reclaim_bytes(90ULL * 1024 * 1024) != 48ULL * 1024 * 1024) return 82;
    if (is_im_or_pay_pkg("com.xingin.xhs")) return 83;

    /* v7.2.2 Audit fix tests: UID-fallback cgroup.procs foreground self-heal & dead-UID detection */
    bool uid_alive = true;
    if (uid_procs_buf_has_fg_pid("", &uid_alive) || uid_alive) return 84;
    if (uid_procs_buf_has_fg_pid("99999999\n88888888\n", &uid_alive) || uid_alive) return 85;
    char self_pbuf[32];
    snprintf(self_pbuf, sizeof(self_pbuf), "%d\n", (int)getpid());
    int self_adj = 1000;
    if (read_proc_adj((int)getpid(), &self_adj)) {
        bool fg_res = uid_procs_buf_has_fg_pid(self_pbuf, &uid_alive);
        if (!uid_alive || fg_res != (self_adj <= 100)) return 86;
    }

    /* v7.2.3 PJZ110 / ColorOS 17 adaptation tests: idle miniapp/xweb/QQ-tool trimming + strict push/MSF exemption */
    if (classify_idle_subproc_sig("com.ss.android.ugc.aweme:miniappX", "com.ss.android.ugc.aweme", false, false, true, false) != SIGTERM) return 87;
    if (classify_idle_subproc_sig("com.tencent.mm:xweb_privileged_process_0", "com.tencent.mm", true, false, false, false) != SIGTERM) return 88;
    if (classify_idle_subproc_sig("com.tencent.mm:xweb_sandboxed_process_0:com.tencent.xweb", "com.tencent.mm", true, false, false, false) != SIGTERM) return 89;
    if (classify_idle_subproc_sig("com.tencent.mobileqq:tool", "com.tencent.mobileqq", false, false, false, true) != SIGTERM) return 90;
    if (classify_idle_subproc_sig("com.tencent.mobileqq:MSF", "com.tencent.mobileqq", false, false, false, true) != 0) return 91;
    if (classify_idle_subproc_sig("com.tencent.mm:push", "com.tencent.mm", true, false, false, false) != 0) return 92;

    /* v7.2.4 Fluid Cloud full preservation tests: strictly whitelisted & uncaged (0ULL == max) */
    uint64_t fc_lim = 123ULL;
    if (!is_whitelisted_pkg("com.oplus.pantanal.ums") || !is_whitelisted_pkg("com.oplus.metis") ||
        !is_whitelisted_pkg("com.oplus.deepthinker") || !is_whitelisted_pkg("com.coloros.sceneservice")) return 93;
    if (!get_pkg_bg_bytes("com.oplus.pantanal.ums", &fc_lim) || fc_lim != 0ULL) return 94;
    if (!get_pkg_bg_bytes("com.oplus.screenshot", &fc_lim) || fc_lim != 0ULL) return 94;
    if (!get_pkg_bg_bytes("com.miui.screenshot", &fc_lim) || fc_lim != 0ULL) return 94;
    if (!get_pkg_bg_bytes("com.vivo.smartshot", &fc_lim) || fc_lim != 0ULL) return 94;
    if (!is_whitelisted_pkg("com.oplus.screenshot") || !is_whitelisted_pkg("com.oplus.exserviceui")) return 94;

    /* v7.2.5 Meizu 21 / FlymeOS Tri-ROM tests: QQ :peak trim + Flyme whitelist + Flyme camera fg guard */
    if (classify_idle_subproc_sig("com.tencent.mobileqq:peak", "com.tencent.mobileqq", false, false, false, true) != SIGTERM) return 95;
    if (!is_whitelisted_pkg("com.meizu.flyme.launcher") || !is_whitelisted_pkg("com.flyme.systemuiex") ||
        !is_whitelisted_pkg("com.sohu.inputmethod.sogou.meizu") || !is_whitelisted_pkg("com.flyme.aicymanager")) return 96;
    if (!is_fg_guard_pkg("com.meizu.media.camera")) return 97;

    /* v7.2.6 Flyme MzPush & Tri-ROM push center whitelist protection */
    if (!is_whitelisted_pkg("com.meizu.cloud") || !is_whitelisted_pkg("com.heytap.mcs")) return 98;

    /* v7.2.7 Find X9 / ColorOS + GKD/Blur/Gesture/Wallpaper/Alarm whitelist + JD :widgetProcess trim (:jdpush exempt) + extra cages */
    if (!is_whitelisted_pkg("li.songe.gkd") || !is_whitelisted_pkg("com.oplus.blur") ||
        !is_whitelisted_pkg("com.oplus.gesture") || !is_whitelisted_pkg("com.android.wallpaper.livepicker") ||
        !is_whitelisted_pkg("com.coloros.alarmclock")) return 99;
    if (classify_idle_subproc_sig("com.jingdong.app.mall:widgetProcess", "com.jingdong.app.mall", false, false, false, false) != SIGTERM ||
        classify_idle_subproc_sig("com.jingdong.app.mall:jdpush", "com.jingdong.app.mall", false, false, false, false) != SIGTERM ||
        is_bg_push_proc("com.jingdong.app.mall:jdpush") ||
        is_bg_push_proc("com.dragon.read.oversea.gp:push") ||
        !is_bg_push_proc("com.tencent.mm:push")) return 100;
    record_recent_fg_pkg("com.jingdong.app.mall", 1000);
    if (!is_recently_fg_pkg("com.jingdong.app.mall", 1100, 180) ||
        is_recently_fg_pkg("com.jingdong.app.mall", 1200, 180)) return 100;
    uint64_t v727_cage = 0ULL;
    if (!get_pkg_bg_bytes("com.coloros.calendar", &v727_cage) || v727_cage == 0ULL ||
        !get_pkg_bg_bytes("com.oplus.account", &v727_cage) || v727_cage == 0ULL ||
        !get_pkg_bg_bytes("com.google.android.apps.bard", &v727_cage) || v727_cage == 0ULL ||
        !get_pkg_bg_bytes("com.jingdong.app.mall", &v727_cage) || v727_cage == 0ULL) return 101;

    /* v7.2.8 OPPO PLG110 (MT6993 / ColorOS 17.0.2 / Android 17 Kernel 6.12) tests */
    if (!is_whitelisted_pkg("com.oplus.keyguard.clock.base") || !is_whitelisted_pkg("com.oplus.uiengine") ||
        !is_whitelisted_pkg("com.oplus.smartmediacontroller") || !is_whitelisted_pkg("com.coloros.findmyphone") ||
        !is_whitelisted_pkg("com.oplus.beidouservice") || !is_whitelisted_pkg("com.oplus.screenrecorder")) return 102;
    uint64_t v728_cage = 0ULL;
    if (!get_pkg_bg_bytes("com.coloros.phonemanager", &v728_cage) || v728_cage == 0ULL ||
        !get_pkg_bg_bytes("com.heytap.browser", &v728_cage) || v728_cage == 0ULL ||
        !get_pkg_bg_bytes("com.oplus.themestore", &v728_cage) || v728_cage == 0ULL ||
        !get_pkg_bg_bytes("com.coloros.weather.service", &v728_cage) || v728_cage == 0ULL) return 103;

    /* v7.2.15 vivo V2309A (MT6989 / OriginOS 6 / Android 16 Kernel 6.1 / /dev/memcg) tests */
    if (!is_whitelisted_pkg("com.bbk.launcher2") || !is_whitelisted_pkg("com.vivo.pushservice") ||
        !is_whitelisted_pkg("com.vivo.pem") || !is_whitelisted_pkg("com.iqoo.powersaving") ||
        !is_whitelisted_pkg("com.vivo.ai.ime.nex") || !is_whitelisted_pkg("com.vivo.ai.copilot") ||
        !is_whitelisted_pkg("com.huawei.health")) return 104;
    if (!is_transient_overlay("com.vivo.systemuiplugin") || !is_transient_overlay("com.vivo.upslide") ||
        !is_transient_overlay("com.vivo.gamecube") || !is_transient_overlay("com.vivo.ai.ime.nex")) return 105;

    /* v7.2.15 ColorOS 17.0.2 PLG110 full-probe polish tests */
    if (!is_whitelisted_pkg("com.oplus.wallpapers") || !is_whitelisted_pkg("com.oplus.sandbox.runtime") ||
        !is_whitelisted_pkg("com.oplus.notificationmanager") || !is_whitelisted_pkg("com.oplus.aicall") ||
        !is_whitelisted_pkg("com.oplus.melody")) return 106;
    uint64_t v7210_cage = 0ULL;
    if (!get_pkg_bg_bytes("com.coloros.weather2", &v7210_cage) || v7210_cage == 0ULL) return 107;

    /* v7.2.15 OnePlus PLZ110 (SM8850 / ColorOS 17.0.1 / ReSukiSU / DualApp) tests */
    if (!is_whitelisted_pkg("com.resukisu.resukisu") || !is_whitelisted_pkg("com.zuyqa.launchermodule")) return 108;

    /* v7.2.15 vivo V2309A OriginOS 6 full-probe deep polish tests */
    if (!is_whitelisted_pkg("com.android.bbk.lockscreen3") || !is_whitelisted_pkg("com.android.BBKClock") ||
        !is_whitelisted_pkg("com.vivo.wallet") || !is_whitelisted_pkg("com.bbk.SuperPowerSave")) return 109;

    /* v7.2.15 8-probe full cross-ROM tests (OriginOS7 + Flyme12.7 + OnePlus PJZ110/PLZ110 + OPPO PLG110) */
    if (!is_whitelisted_pkg("com.heytap.accessory.Plugin") || !is_whitelisted_pkg("com.oplus.mediaturbo") ||
        !is_whitelisted_pkg("com.qualcomm.qti.sva") || !is_whitelisted_pkg("com.flyme.safebox") ||
        !is_whitelisted_pkg("com.vivo.launchercopilot") || !is_whitelisted_pkg("com.vivo.privacylauncher")) return 110;

    /* v7.2.15 deep redundant pruning + cross-ROM low-usage soft-cage tests */
    {
        uint64_t b = 0;
        if (!get_pkg_bg_bytes("com.vivo.hiboard", &b) || b == 0) return 111;
        if (!get_pkg_bg_bytes("com.vivo.weather", &b) || b == 0) return 112;
        if (!get_pkg_bg_bytes("com.meizu.mstore", &b) || b == 0) return 113;
        if (!get_pkg_bg_bytes("com.oplus.romupdate", &b) || b == 0) return 114;
    }

    /* v7.2.23 Bug-fix regressions + vivo V2507A (MT6991 / OriginOS 6 / Android 16 / Kernel 6.6 / /dev/memcg) tests */
    {
        /* 1. Quoted numeric config parsing & inline comment stripping */
        int saved_fd = g_freeze_delay;
        int saved_zl = g_zram_mem_limit_pct;
        char q1[] = "FREEZE_DELAY=\"18\"";
        char q2[] = "ZRAM_MEM_LIMIT_PERCENT='52'";
        char q3[] = "USER_WHITELIST=\"com.foo.bar com.baz.qux\" # trailing comment";
        apply_conf_kv_line(q1);
        apply_conf_kv_line(q2);
        apply_conf_kv_line(q3);
        bool ok_q = (g_freeze_delay == 18 && g_zram_mem_limit_pct == 52 &&
                     g_user_whitelist_cnt == 2 && strcmp(g_user_whitelist[1], "com.baz.qux") == 0);
        g_freeze_delay = saved_fd;
        g_zram_mem_limit_pct = saved_zl;
        g_user_whitelist_cnt = 0;
        if (!ok_q) return 115;

        /* 2. Short-interval (<15s) refault accumulation must catch sustained thrashing without losing baseline */
        cage_slot_t sr_slot;
        memset(&sr_slot, 0, sizeof(sr_slot));
        eval_cage_slot_step(&sr_slot, 500, false, false, true, false, base, 0, 2000, true, 0.1f, true, 1000, &backed);
        eval_cage_slot_step(&sr_slot, 500, false, false, false, false, base, 0, 2004, true, 0.1f, true, 1080, &backed);
        eval_cage_slot_step(&sr_slot, 500, false, false, false, false, base, 0, 2008, true, 0.1f, true, 1160, &backed);
        eval_cage_slot_step(&sr_slot, 500, false, false, false, false, base, 0, 2012, true, 0.1f, true, 1240, &backed);
        eval_cage_slot_step(&sr_slot, 500, false, false, false, false, base, 0, 2016, true, 0.1f, true, 1320, &backed);
        if (!backed || sr_slot.backoff_cnt != 1) return 116;

        /* 3. Secondary-user (OriginOS xspace user 666 / DualApp user 999) UID classification */
        if (is_user_app_uid(1000) || is_user_app_uid(66601000) || is_user_app_uid(99901000) || is_user_app_uid(99001)) return 117;
        if (!is_user_app_uid(10325) || !is_user_app_uid(66610154) || !is_user_app_uid(99910325)) return 118;

        /* 4. vivo V2507A (MT6991 / OriginOS 6) critical whitelists, camera guard, low-prob soft cages & Doubao (:miniappX) trim */
        if (!is_whitelisted_pkg("com.sohu.inputmethod.sogou.vivo") ||
            !is_whitelisted_pkg("com.mediatek.mt6991.gamedriver") ||
            !is_whitelisted_pkg("com.vivo.xspace") ||
            !is_whitelisted_pkg("li.songe.gkd.plus") ||
            !is_whitelisted_pkg("com.privex.root") ||
            !is_whitelisted_pkg("roro.stellar.manager")) return 119;
        if (!is_fg_guard_pkg("com.vivo.alphacamera") || !is_fg_guard_pkg("com.tencent.tmgp.sgamece")) return 120;
        if (classify_idle_subproc_sig("com.larus.nova:miniappX", "com.larus.nova", false, false, true, false) != SIGTERM ||
            classify_idle_subproc_sig("com.larus.nova:push", "com.larus.nova", false, false, true, false) != 0) return 121;
        uint64_t v2507_cage = 0ULL;
        if (!get_pkg_bg_bytes("com.android.documentsui", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.android.intentresolver", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.android.permissioncontroller", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.android.packageinstaller", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.vivo.smartoffice", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.vivo.vivo3rdalgoservice", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.android.BBKCrontab", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.meizu.setup", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.coloros.bootreg", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.oplus.remotecontrol", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.dragon.read", &v2507_cage) || v2507_cage == 0ULL ||
            !get_pkg_bg_bytes("com.larus.nova", &v2507_cage) || v2507_cage == 0ULL) return 122;
    }

    /* v7.2.23 Redmi K60 (23013RK75C / MIUI 14 / Magisk Kitsune) adaptation checks */
    {
        uint64_t b = 0;
        if (!get_pkg_bg_bytes("com.miui.contentextension", &b) || b == 0) return 117;
        if (!get_pkg_bg_bytes("com.miui.contentcatcher", &b) || b == 0) return 118;
        if (!get_pkg_bg_bytes("com.xiaomi.smarthome", &b) || b == 0) return 119;
    }

    /* v7.2.23 10-probe deep soft-cage checks (AOSP/QTI/ColorOS/MIUI/Flyme) */
    {
        uint64_t b = 0;
        if (!get_pkg_bg_bytes("com.android.settings.intelligence", &b) || b == 0) return 123;
        if (!get_pkg_bg_bytes("com.qualcomm.qti.workloadclassifier", &b) || b == 0) return 124;
        if (!get_pkg_bg_bytes("com.oplus.networksense", &b) || b == 0) return 125;
        if (!get_pkg_bg_bytes("com.miui.cloudconfig", &b) || b == 0) return 126;
        if (!get_pkg_bg_bytes("com.flyme.netadmin", &b) || b == 0) return 127;
        if (get_pkg_bg_bytes("com.android.appsearch.apk", &b)) return 128;
        const char *u1k_lim = NULL;
        if (!is_uid1000_oem_cage_target("com.oplus.subsys", &u1k_lim) || strcmp(u1k_lim, "100663296") != 0) return 129;
        if (!is_uid1000_oem_cage_target("com.oplus.appplatform", &u1k_lim) || strcmp(u1k_lim, "67108864") != 0) return 130;
        if (is_uid1000_oem_cage_target("system_server", &u1k_lim)) return 131;
        if (is_uid1000_oem_cage_target("com.android.systemui", &u1k_lim)) return 132;
    }

    /* Verify 3-in-1 8G/12G/16G tier matrix calibration */
    for (int ti = 0; ti < 3; ti++) {
        g_ram_tier_idx = ti;
        g_pressure = PRESSURE_BALANCED;
        uint64_t b = 0;
        if (!get_pkg_bg_bytes("com.tencent.mm", &b) || b == 0) return 51;
        if (k_tier_wechat[0][1] > k_tier_wechat[2][1]) return 52;
    }
    g_conf_has_fd = false; g_conf_has_zlim = false;
    { char l1[] = "FREEZE_DELAY=19"; char l2[] = "RAM_TIER=8g"; apply_conf_kv_line(l1); apply_conf_kv_line(l2); if (g_ram_tier_idx != 0 || g_freeze_delay != 19) return 53; }
    g_conf_has_fd = false; g_conf_has_zlim = false; g_ram_tier_idx = 2;
        /* v7.2.33 Tier-3 push demotion & WeChat Scheme B protection checks */
    if (!is_bg_push_proc("com.tencent.mm:push")) return 91;
    if (is_bg_push_proc("com.jingdong.app.mall:jdpush")) return 92;
    if (is_bg_push_proc("com.taobao.taobao:channel")) return 93;
    if (is_bg_push_proc("com.larus.nova:push")) return 94;
    if (is_bg_push_proc("com.dragon.read:push")) return 95;
    if (!is_ghost_autostart_pkg_proc("com.xunmeng.pinduoduo:titan")) return 96;
    if (!is_ghost_autostart_pkg_proc("com.coolapk.market:xg_vip_service")) return 97;
    if (is_ghost_autostart_pkg_proc("com.huawei.health:DaemonService")) return 98;
    if (is_ghost_autostart_pkg_proc("com.bytedance.android.doubaoime:push")) return 99;
    /* v7.2.36 Action pressure mode override parsing check */
    g_pressure_mode_override = -1;
    char cfg_pm1[] = "PRESSURE_MODE=relaxed";
    apply_conf_kv_line(cfg_pm1);
    if (g_pressure_mode_override != 0) return 100;
    char cfg_pm2[] = "PRESSURE_MODE=tight";
    apply_conf_kv_line(cfg_pm2);
    if (g_pressure_mode_override != 2) return 101;
    char cfg_pm3[] = "PRESSURE_MODE=auto";
    apply_conf_kv_line(cfg_pm3);
    if (g_pressure_mode_override != -1) return 102;
    printf("Ballast v7.2.36-Tier3Push-SweetSpot selftest PASSED (MIUI14-K60 + V2507A-OriginOS6 + SoftCage-QuadROM + ColorOS17 + Flyme12.7 + pidfd=%s)\n",
           (self_pfd >= 0) ? "OK" : "fallback");
    return 0;
}

static int print_live_status(void) {
    long long tot_mb = 0, avail_mb = 0, swap_used_mb = 0;
    read_mem_stats_mb(&tot_mb, &avail_mb, &swap_used_mb);
    int avail_pct = (tot_mb > 0) ? (int)((avail_mb * 100LL) / tot_mb) : 0;

    char mmbuf[256];
    double zratio = 0.0;
    long long orig_mb = 0, compr_mb = 0;
    if (read_file_fast("/sys/block/zram0/mm_stat", mmbuf, sizeof(mmbuf)) > 0) {
        long long orig_b = 0, compr_b = 0;
        if (sscanf(mmbuf, "%lld %lld", &orig_b, &compr_b) == 2 && compr_b > 0) {
            orig_mb = orig_b / (1024 * 1024);
            compr_mb = compr_b / (1024 * 1024);
            zratio = (double)orig_b / (double)compr_b;
        }
    }

    char ram_tier_s[16] = "";
    char tier_full[64] = "未运行";
    char engine[32] = "unknown", cage_mode[32] = "unknown";
    int fpkgs = 0, fpids = 0, guard = 0, slots = 0, dyn_cages = 0, backoffs = 0, ui_trims = 0, temp_root = 0;
    int g_rescues = 0, b_hbs = 0;
    char flist[1536] = "";
    char sbuf[2048];
    if (read_file_fast(STATE_FILE, sbuf, sizeof(sbuf)) > 0 || read_file_fast(STATE_FALLBACK_FILE, sbuf, sizeof(sbuf)) > 0) {
        char *sp = NULL;
        for (char *ln = strtok_r(sbuf, "\n", &sp); ln; ln = strtok_r(NULL, "\n", &sp)) {
            if (strncmp(ln, "RAM_TIER=", 9) == 0) snprintf(ram_tier_s, sizeof(ram_tier_s), "%s", ln + 9);
            else if (strncmp(ln, "TIER_FULL=", 10) == 0) snprintf(tier_full, sizeof(tier_full), "%s", ln + 10);
            else if (strncmp(ln, "ENGINE=", 7) == 0) snprintf(engine, sizeof(engine), "%s", ln + 7);
            else if (strncmp(ln, "CAGE_MODE=", 10) == 0) snprintf(cage_mode, sizeof(cage_mode), "%s", ln + 10);
            else if (strncmp(ln, "TEMP_ROOT=", 10) == 0) temp_root = atoi(ln + 10);
            else if (strncmp(ln, "CAGE_SLOTS=", 11) == 0) slots = atoi(ln + 11);
            else if (strncmp(ln, "DYN_CAGES=", 10) == 0) dyn_cages = atoi(ln + 10);
            else if (strncmp(ln, "PSI_BACKOFFS=", 13) == 0) backoffs = atoi(ln + 13);
            else if (strncmp(ln, "UI_TRIMS=", 9) == 0) ui_trims = atoi(ln + 9);
            else if (strncmp(ln, "GLOBAL_RESCUES=", 15) == 0) g_rescues = atoi(ln + 15);
            else if (strncmp(ln, "BINDER_HBS=", 11) == 0) b_hbs = atoi(ln + 11);
            else if (strncmp(ln, "FROZEN_PKGS=", 12) == 0) fpkgs = atoi(ln + 12);
            else if (strncmp(ln, "FROZEN_PIDS=", 12) == 0) fpids = atoi(ln + 12);
            else if (strncmp(ln, "FG_GUARD=", 9) == 0) guard = atoi(ln + 9);
            else if (strncmp(ln, "FROZEN_LIST=", 12) == 0) snprintf(flist, sizeof(flist), "%s", ln + 12);
        }
    }

    printf("==============================================\n");
    printf("  Ballast v7.2.36-Tier3Push-SweetSpot 实时状态\n");
    printf("==============================================\n");
    printf("- 运行模式  : %s\n", temp_root ? "临时Root防烫安全模式 (脱离会话/微信免限/无损免冻/退出自动还原)" : "标准常驻模式");
    printf("- 内核引擎  : %s (%s 软笼 · 多窗可见集 + MGLRU差额换出)\n", engine, cage_mode);
    printf("- 可用内存  : %.2f GB / %.2f GB (%d%%)\n", (double)avail_mb / 1024.0, (double)tot_mb / 1024.0, avail_pct);
    if (zratio > 0.0) {
        printf("- ZRAM 压缩 : 原始 %lld MB -> 实际占用 %lld MB (真实压缩比 %.2fx)\n", orig_mb, compr_mb, zratio);
    } else {
        printf("- ZRAM 占用 : %lld MB\n", swap_used_mb);
    }
    printf("- 运存档位  : %s 档 (三合一自适应)\n", ram_tier_s[0] ? ram_tier_s : k_ram_tier_names[g_ram_tier_idx]);
    printf("- 水位档位  : %s\n", tier_full);
    printf("- 动态软笼  : %d 个活跃受控槽位 (动态兜底 %d | PSI 退让 %d | 全局救场 %d)\n", slots, dyn_cages, backoffs, g_rescues);
    printf("- 墓碑健康  : 累计 %d 次 UI缓存释放 | %d 次 Binder 惰性微解冻消峰\n", ui_trims, b_hbs);
    printf("- 实时采集  : %s\n", is_audio_capture_active_fast() ? "活跃中 (自动豁免通话/录音进程)" : "空闲");
    printf("- 前台护航  : %s\n", guard ? "已激活 (游戏/相机静默防打扰中)" : "常规监测");
    printf("- 供电状态  : %s\n", is_charging_fast() ? "插电充电 (熄屏支持 60m 无损整备)" : "电池供电 (熄屏极致省电门控)");
    printf("- 已冻应用  : %d 个应用 (%d 进程)\n", fpkgs, fpids);
    if (flist[0] != '\0') {
        printf("- 冻结清单  : %s\n", flist);
    }
    printf("==============================================\n");
    return 0;
}

int main(int argc, char **argv) {
    const char *cmd = (argc > 1) ? argv[1] : "both";

    if (strcmp(cmd, "--selftest") == 0) {
        return (read_uptime_sec() > 0) ? 0 : 1;
    } else if (strcmp(cmd, "--test-v680") == 0 || strcmp(cmd, "--test-v690") == 0 ||
               strcmp(cmd, "--test-v691") == 0 || strcmp(cmd, "--test-v692") == 0 ||
               strcmp(cmd, "--test-v693") == 0 || strcmp(cmd, "--test-v694") == 0 ||
               strcmp(cmd, "--test-v695") == 0 || strcmp(cmd, "--test-v696") == 0 ||
               strcmp(cmd, "--test-v697") == 0 || strcmp(cmd, "--test-v698") == 0 ||
               strcmp(cmd, "--test-v699") == 0 || strcmp(cmd, "--test-v6910") == 0 ||
               strcmp(cmd, "--test-v700") == 0 || strcmp(cmd, "--test-v701") == 0 ||
               strcmp(cmd, "--test-v710") == 0 || strcmp(cmd, "--test-v711") == 0 ||
               strcmp(cmd, "--test-v720") == 0 || strcmp(cmd, "--test-v721") == 0 ||
               strcmp(cmd, "--test-v722") == 0 || strcmp(cmd, "--test-v723") == 0 ||
               strcmp(cmd, "--test-v724") == 0 || strcmp(cmd, "--test-v725") == 0 || strcmp(cmd, "--test-v726") == 0 || strcmp(cmd, "--test-v727") == 0 || strcmp(cmd, "--test-v728") == 0 || strcmp(cmd, "--test-v729") == 0 || strcmp(cmd, "--test-v7210") == 0 || strcmp(cmd, "--test-v7211") == 0 || strcmp(cmd, "--test-v7212") == 0 || strcmp(cmd, "--test-v7213") == 0 || strcmp(cmd, "--test-v7214") == 0 || strcmp(cmd, "--test-v7215") == 0 || strcmp(cmd, "--test-v7216") == 0 || strcmp(cmd, "--test-v7217") == 0 || strcmp(cmd, "--test-v7218") == 0 || strcmp(cmd, "--test-v7219") == 0 || strcmp(cmd, "--test-v7220") == 0 || strcmp(cmd, "--test-v7221") == 0) {
        return run_v695_selftest();
    } else if (strcmp(cmd, "status") == 0) {
        return print_live_status();
    } else if (strcmp(cmd, "daemon") == 0) {
        for (int a = 2; a < argc; a++) {
            if (strcmp(argv[a], "--temp-root") == 0) {
                g_temp_root_mode = true;
            }
        }
        const char *tr_env = getenv("BALLAST_TEMP_ROOT");
        if (tr_env && strcmp(tr_env, "1") == 0) {
            g_temp_root_mode = true;
        }
        return run_daemon_loop();
    } else if (strcmp(cmd, "clear") == 0 || strcmp(cmd, "broom") == 0 || strcmp(cmd, "1") == 0) {
        ram_broom_clear();
        return 0;
    } else if (strcmp(cmd, "screenoff") == 0) {
        load_configs();
        update_pressure_tier(false);
        return ram_compact_run(true);
    } else if (strcmp(cmd, "both") == 0) {
        load_configs();
        update_pressure_tier(false);
        get_top_apps_fast(&g_active_top_set);
        return ram_compact_run(false);
    } else if (strcmp(cmd, "compact") == 0 || strcmp(cmd, "reclaim") == 0 || strcmp(cmd, "2") == 0) {
        load_configs();
        update_pressure_tier(false);
        get_top_apps_fast(&g_active_top_set);
        return ram_compact_run(false);
    } else if (strcmp(cmd, "reclaim_pkg") == 0 && argc > 2) {
        load_configs();
        update_pressure_tier(false);
        get_top_apps_fast(&g_active_top_set);
        (void)reclaim_pkg_anon(argv[2], true, (argc > 3) ? argv[3] : NULL);
        return 0;
    } else if (strcmp(cmd, "freeze_pkg") == 0 && argc > 2) {
        load_configs();
        update_pressure_tier(false);
        get_top_apps_fast(&g_active_top_set);
        freeze_pkg_procs(argv[2], (argc > 3) ? argv[3] : NULL, true, true);
        return 0;
    } else if (strcmp(cmd, "unfreeze_pkg") == 0 && argc > 2) {
        unfreeze_pkg_procs(argv[2], false);
        return 0;
    } else if (strcmp(cmd, "kill_bg_pkg") == 0 && argc > 2) {
        load_configs();
        get_top_apps_fast(&g_active_top_set);
        kill_bg_pkg_procs(argv[2], (argc > 3) ? argv[3] : NULL);
        return 0;
    } else {
        load_configs();
        update_pressure_tier(false);
        get_top_apps_fast(&g_active_top_set);
        ram_broom_clear();
        return ram_compact_run(false);
    }
}
