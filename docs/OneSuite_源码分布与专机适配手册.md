# OneSuite v5.2 源码分布、专属性审查与专机适配手册

> 版本基准：OneSuite v5.2（versionCode 52），OneTomb 3.1 + OneHide 5.4 + NetMod 1.8 + SwipeClean 1.0 + OneClean（CZero 重构版）
> 本机基准：一加 PMS110，ColorOS 17.0.1.201（Android 17 / API 37），SoC SM8850，内核 6.12.69-android16（16K 页），Root 为 FinaSU v1.8.2（KernelSU LKM 分支），另有 Zygisk Vector。
> 编写日期：2027-01-01。所有结论均基于本地源树与真机实测，不是猜的。

> **【v5.3.0 更新注记（2027-01-01）】** 母本已升级到 **v5.3.0（versionCode 54，`onesuite_v5.3.0.zip`，123 项，含 `META-INF/` 可被 Magisk/KernelSU/APatch 通刷）**。做移植时以 v5.3.0 为准，v5.2/v5.2.1 的差异点：
> 1. **清理单轨化**：旧 AutoPurge 自动链路默认全关（`配置.conf` 的 `master_switch=false` 等；`autopurge_ctl.sh` 补键默认值也是 false），清理统一走 `ks_clean`（CZero 面板）。`clean/action.sh` 旧手动清理退役。`clean/service.sh` 仍跑 `init/apply`，只初始化与停守护。
> 2. **隔离区有清单**：`/data/media/0/.oneclean_quarantine/manifest.tsv`（隔离名、原路径、大小、原 mtime、隔离时刻），入隔离区即写并把文件 mtime 改为隔离时刻；`ks_clean qlist/qrestore/qpurge` 与面板「大文件隔离区」读写同一份；`oneclean_ext purge` 有 manifest 时不删未登记文件。**移植时 C 源码要与 `tools/src/` 的 v5.3 版本一起带走**（`oneclean_ext.c`、`ks_clean.c/ks_part2~4.c/ks_main.c`），不要用旧 `c_sources`。
> 3. **白名单单轨**：面板 `USER_WL` 包名镜像写入 AP_WL 的 `# >>> onesuite-panel-managed` 块；`rebuild_whitelist()` 合并两边包名。
> 4. **NetMod watchdog**：状态判定必须同时看 `v4=1` 与 `v6=1`，且网络切换时重下发 `dns_rules.sh add`（ColorOS netd 会重整 mangle 表）。
> 5. **OneHide**：`sus_mount.txt` 的 dex2oat 路径换成目标机真实路径（本机 Android 17 为 `/apex/com.android.art/bin/dex2oat{,32,64}`）；`apply_rules.sh` 自动跳过不存在路径、静默不支持的 add_sus_mount/set_cmdline_or_bootconfig。
> 6. **SwipeClean** 单实例保护；`onetomb/ballast/check.sh` 的 watermark/MGLRU 判定放宽为运行态合理值（不再误报 FAIL）。

> **【v5.2.1 精简更新注记（2027-01-01）】** 本机母本已升级至 **v5.2.1（versionCode 53，安装包 `onesuite_v5.2.1.zip`）**。下文主体按 v5.2 结构描述，若做移植请直接用 v5.2.1 源树/资料包，其中已发生的变化：
> 1. **已删除以下死文件**（下文若提到它们即为历史说明）：`onehide/libs/arm64-v8a/libomk_engineer.so`（实锤孤儿 LSPlant 库）、`clean/cz/list/GCclean/`、`onetomb/webroot/`（重复旧前端）、`onetomb/META-INF/`、`onehide/autoconf.sh`（会重开 SOTER 的死脚本）、`onehide/omk_soter_auto.sh`（SOTER 已固定关，改由 `service.sh` 直接调 `keymint` 下发 `enabled:false`）；模块包内不再附带 `autopurge_scan.c`/`oneclean_ext.c`/`build.sh`/`CHANGELOG.md`（C 源码统一放在资料包 `c_sources/` 与电脑 `tools/src/`）。
> 2. **明确保留（原“疑似死文件”复核后纠正）**：`netmod/lists/*.txt` 是 `netmod/customize.sh` 的离线规则种子，不可删；4 个子目录 `module.prop` 被 `keybox_updater.sh` 等脚本依赖，不可删。
> 3. `onehide/rules/sus_path.txt` 已清理为 16 条真机有效路径（含 `/data/adb/modules/onesuite`），不含 `/data/local/tmp` 和旧模块路径；给别的专机适配时以当前这份为底再按目标机裁剪。
> 4. `ballast/service.sh` 已删 `disable_apps`/`apply_sys_mem_cages` 的 `return 0` 后死代码和零调用死函数（配置项 `ENABLE_SYS_CAGE=0` 等保留不变，行为等价）。


---

## 0. 一页结论（先看这段）

1. **这个包是专机包，不是通用包。** 它的根隐藏（SUSFS 内核模块）、墓碑路径（ColorOS Elsa）、Root 管理器交互（FinaSU 专属 boot-hide 与 WebUI 同步桥接）、白名单与 RAM 调校都是围绕你这台 PMS110 + ColorOS 17 + FinaSU 做的。**不要直接把 `onesuite_v5.2.zip` 刷进别的手机。**
2. **专机思路是对的，后续给别的手机也应该“一机一包”。** 正确做法不是写一个能兼容所有 ROM 的大而全通用包（兼容性分支越多，出 bug 和负优化的面越大），而是：**以本包为母本，针对目标手机的“型号 + ROM 版本 + 内核版本 + Root 管理器”裁剪掉不适用的部分、重编内核相关件、改名单和参数，产出一个专门 zip。**
3. **不砍子系统的前提下，最大障碍按难度排序：**
   - 第一难：**OneHide 的 `susfs_guard_lkm-android16-6.12.ko`**（内核模块，只适配 android16-6.12 GKI KMI，且本包没有它的 C 源码，只有编好的 `.ko`）。换内核版本必须拿到对应源码重编，或者目标 ROM 内核已打 SUSFS 补丁就跳过加载。
   - 第二难：**OneTomb 的“墓碑”本体是 ColorOS 私有机制**（挂载改写 `/data/oplus/os/bpm/sys_elsa_config_list.xml`）。只有一加/OPPO/realme（ColorOS/OxygenOS 国行底层）有这文件；小米 HyperOS、vivo OriginOS、魅族 Flyme、Pixel 原生**没有这个文件，硬挂必失败**，但 OneTomb 里的 Ballast 无损内存引擎（ZRAM/LMKD/回收）本身可以独立移植。
   - 第三易（相对最通用）：**NetMod（去广告 DNS）、SwipeClean（划卡杀进程）、OneClean/CZero（清理）**。这三样主体只依赖通用 Linux/Android 接口（iptables/nat、logcat、POSIX 文件系统），改少量路径、网卡名、root 桥接就能给别的专机用。
4. **安全底线：** `.ko` 绝不跨内核版本强刷；墓碑挂载点不存在就关闭墓碑子模块；root 管理器 WebUI 的 `exec` 签名先用小探针验证再开面板（尤其 FinaSU 两参数会卡死 WebView）；先在不常用的时段刷入并留好 Recovery/电脑 adb 救砖路径。

---

## 1. 源代码在哪里（完整路径表）

工程主目录（下称 `工程根`）：

```
C:\Users\Administrator\Documents\Trae-CN\temp_20261206_01\
```

| 你要找的东西 | 准确位置 | 说明 |
|---|---|---|
| **完整可直接改的模块源树** | `工程根\onesuite\` | **最重要。** 133 个文件，约 65MB 解压。改这里的文件、重新压 zip 就是新模块 |
| 当前成品安装包 | `工程根\onesuite_v5.2.zip` | 与 `onesuite\` 内容对应（根目录无 META-INF，供 KernelSU/FinaSU `ksud` 安装） |
| 清理包装后端 `ks_clean` C 源码 | `工程根\tools\src\ks_clean.c`、`ks_part2.c`、`ks_part3.c`、`ks_part4.c`、`ks_main.c` | 5 个文件会被合并成 `ks_clean_all.c` 再编译 |
| `ks_clean` 一键编译脚本 | `工程根\build_ksclean.py` | 自动合并 5 个 `.c`、调用 NDK 编译并复制到 `onesuite\clean\engine\ks_clean` |
| 深度扫描引擎源码 | **权威可编译源码**：`工程根\tools\src\autopurge_scan_fixed.c`；树内 `onesuite\clean\engine\autopurge_scan.c` 已在本次整理时同步修好默认规则路径（两者现已字节一致） | 编译脚本：`onesuite\clean\engine\build.sh`（若从旧备份 `oneclean\engine\autopurge_scan.c` 拷源码，**那份旧源码仍写死 `/data/adb/modules/Clear_Rubbish/`，直接编译会复发 `ERR open deep rules`**） |
| 扩展扫描引擎源码 | `工程根\onesuite\clean\engine\oneclean_ext.c` | 对应 `clean\engine\oneclean_ext` |
| Ballast 内存守护 C 源码 | `工程根\ballast_analysis\src\ballast_daemon.c`（6018 行）及 `ballast_daemon_nofreeze.c`（6100 行，当前 `--temp-root` 模式对应的无冻结版本） | 对应 `onetomb\ballast\bin\ballast_daemon`；`ballast_analysis\` 也是 Ballast 原始独立模块全目录 |
| 拼装构建脚本（历史构建链） | `工程根\build_onesuite_v5.py` → `build_onesuite_v52.py`；补丁在 `v51_assets\` 和 `tools\patch_netmod_v18.py` | 见 1.3 防坑警告，**日常改模块不要跑它** |
| 合并前三个独立模块完整备份 | `工程根\backup_20270101\onetomb_ballast.tar`、`onehide_susfs.tar`、`netmod.tar` | 做专机时想单独拆某个子系统，从这里拿干净原件最方便 |
| 旧 OneClean 独立目录 | `工程根\oneclean\`、`工程根\netmod\` | OneClean 与 NetMod 的上游/分体目录，可供参考 |
| NDK 编译器（当前） | `C:\Users\Administrator\AppData\Local\Temp\ndk\android-ndk-r27c\toolchains\llvm\prebuilt\windows-x86_64\bin\` | **注意在 Temp 目录下，系统清理垃圾可能把它删掉**；建议挪到 `D:\Environment\android-ndk-r27c` 后同步改 `build_ksclean.py` 里的路径 |

### 1.1 哪些有源码、哪些只有二进制（移植前必须知道）

全部 ELF 可执行文件都是 **ARM64（e_machine=183，aarch64）**。如果目标手机也是 ARM64（近 6 年主流手机都是），CPU 架构不用重编（除了内核相关的 `.ko`）；但 **Android 15/16/17 若用 16KB 页大小内核，所有 ELF 必须 16KB 对齐链接（`-Wl,-z,max-page-size=16384`）**，本包内的二进制已按此标准编译或验证过。

| 二进制 / 文件 | 位置 | 来源与源码情况 | 换机处理 |
|---|---|---|---|
| `AdGuardHome` (32.1MB) | `netmod/bin/` | 开源软件 AdGuardHome 的 linux_arm64 官方/上游构建 | 通用 arm64，直接可用；也可换新版官方二进制 |
| `keymint`、`inject`、`libomk_engineer.so` | `onehide/libs/arm64-v8a/` | 来自 OMK（Oh My Keymint）的预编译发布件（Rust 工程，本工程内无 Rust 源码） | 通用 arm64 用户态注入；但与 `/system/bin/keystore2` 和 SELinux 策略强相关，换 ROM 必须实测注入是否成功（`injector.log` 不能反复 Permission denied） |
| `susfs_guard_lkm-android16-6.12.ko` (5.3MB) | `onehide/lib/` | **专用内核模块，本工程无 `.ko` 源码**；文件名标明 `android16-6.12` KMI | **换内核版本绝不能直接复用。** 需要找该 LKM 的原始发布页下载对应 `androidXX-X.XX` 版本，或不用 SUSFS LKM |
| `susfs_insmod`、`ksu_susfs`、`susfs_spoof_cmdline` | `onehide/bin/` | SUSFS 用户态工具及自制 bootconfig supercall（0x555b0）小工具（无源码在本目录） | 配合上面的 `.ko` 使用；不用 SUSFS 就整套停用 |
| `ballast_daemon` | `onetomb/ballast/bin/` | **有源码**（`ballast_analysis/src/ballast_daemon*.c`） | 可用 NDK 重编，一般直接复用 arm64 即可 |
| `ks_clean` (50KB) | `clean/engine/` | **自研，源码全在** `tools/src/` | 直接复用或改路径后 `build_ksclean.py` 重编 |
| `autopurge_scan`、`oneclean_ext` | `clean/engine/` | **有 C 源码**（AutoPurge Pro 开源引擎改造，作者 liancan） | 改完路径/品牌规则后按 `build.sh` 编译 |
| CZero 原生引擎：`tencentmm`、`mobileqq`、`ugcaweme`、`customize`、`GCclean1` | `clean/cz/list/...` | CZero 项目的 arm64 预编译二进制（本工程内无其 C/C++ 源码） | 通用 arm64 二进制 + JSON 规则；**规则在 JSON 里可改**（见下） |
| CZero 清理/白名单规则 | `clean/cz/list/clean_paths.json`、`clean_whitelist.json`、`clean/defaults/` | JSON 明文规则 | 给别的专机加/删应用规则主要改这里 + `tools/src/ks_*.c` |
| 深度清理路径规则 | `clean/engine/rules/deep_paths.conf`、`system_paths.conf` | 明文配置（目前含 `/data/oplus/log` 等 OPPO 路径） | 按目标 ROM 品牌增删路径 |

### 1.2 WebUI 前端真实分布（别被“五合一”名字误导）

`module.prop` 指定 `webroot=webroot`，但 **WebUI 实际只有 2 个页面**：

| 页面 | 文件 | 管什么 |
|---|---|---|
| 主页 | `webroot\index.html` + `webroot\core.js` | **这是 OneTomb 的控制面板**（墓碑开关、规则、冻结快照、内存状态、重启），外加一个按钮跳转到清理面板 |
| 清理页 | `webroot\clean\index.html`、`app.js`、`style.css` | CZero 风格清理面板（存储环形图、一键清理、回收站、白名单、明细勾选） |

- **OneHide、NetMod、SwipeClean 没有网页 UI**，它们的开关和状态在：
  - `action.sh`（root 管理器里的“执行/Action”按钮，汇总打印五个子系统状态）；
  - 各自配置文件与 `ctl.sh` / `ksu_susfs` 命令行（见第 2 节）。
- 另外 `onesuite\clean\webroot\`（如果存在）和 `onesuite\onetomb\webroot\` 是合并时保留下来的子模块原前端副本，**根管理器实际加载的是顶层 `onesuite\webroot\`**，改界面改顶层这份。

### 1.3 构建与打包防坑（重要）

1. **不要直接跑 `build_onesuite_v52.py` 来保存你的手改。** 它的逻辑是“先跑 `build_onesuite_v5.py` 从原始分体目录重建 v5.0 干净基线 → 再打 `v51_assets` 补丁和清理模块”。**它会覆盖你手改在 `onesuite\` 里的同名文件。** 它只适合“从原始分体零件一键复现未修改的 v5.2”。
2. **正确改包流程：**
   - 直接改 `onesuite\` 目录里的脚本 / JSON / XML / JS；
   - 改了 C 代码先重编二进制并确认已经复制进 `onesuite\...`；
   - 打包 zip 时：**zip 根目录直接就是 `module.prop`、`customize.sh`、`onetomb/` 等（外面不要再套一层 `onesuite/` 文件夹）**；
   - 所有 `.sh` 和无后缀脚本、`.toml`、`.json` 必须保持 **LF 换行（Unix）**，不能是 Windows CRLF（否则手机 sh 报 `\r: not found` 或语法错误）；当前 zip 已验证 0 个 CRLF 脚本；
   - 二进制和脚本权限交给 `customize.sh` 的 `set_perm` / `chmod`（新加的 `.sh` 或二进制记得在对应 `customize.sh` 里补 `chmod 0755`）。
3. **`META-INF` 问题：** 当前 zip 根目录**没有 `META-INF`**。因为 KernelSU 系（FinaSU / KSU / KSU Next / SukiSU）和 APatch 的 `ksud`/`apd` 安装器会忽略它、直接跑 `customize.sh`。**但如果目标手机用 Magisk（Alpha/Kitsune/官版），zip 根目录必须有 `META-INF\com\google\android\update-binary`**，可直接复制现成的 `onesuite\onetomb\META-INF\com\google\android\update-binary`（这份已同时兼容 Magisk 正路与自解包兜底）。
4. **C 编译参数基准（NDK r27c）：**
   - `ks_clean`：运行 `python build_ksclean.py`，内部参数 `-O2 -fPIE -pie -Wl,-z,max-page-size=16384`（`aarch64-linux-android31-clang`）。
   - `autopurge_scan`：按 `onesuite\clean\engine\build.sh`（同样强制 `-fPIE -pie` 与 `max-page-size=16384`，并自检 `/system/bin/linker64`、拒绝 glibc 主机程序——**在 Windows 上交叉编译绝不能产出 glibc Linux 程序**，必须是 Android Bionic 动态可执行文件）。

---

## 2. 模块目录分布与五个子系统功能详解

### 2.1 顶层目录树

```
onesuite/
├── module.prop                 # 模块身份证（id=onesuite, version=v5.2, versionCode=52, webroot=webroot）
├── customize.sh                # 安装主入口：调用各子模块安装脚本、初始化清理配置与墓碑备份、迁移旧版、清理旧独立模块
├── post-fs-data.sh             # 开机早期（挂载命名空间未隔离前）：依次跑 onehide → onetomb → netmod 的早期脚本
├── service.sh                  # 开机后期（后台并行拉起 5 个子系统的常驻守护，setsid 脱离防被杀）
├── action.sh                   # Root 管理器“执行”按钮：一次性打印五个子系统的健康状态汇总
├── uninstall.sh                # 卸载收尾：停守护、删自研路由/iptables 规则、还原墓碑文件、恢复配置/属性
│
├── onetomb/                    # 子系统一：OneTomb 3.1（墓碑冻结 + Ballast 无损内存引擎）
├── onehide/                    # 子系统二：OneHide 5.4（SUSFS 内核隐藏 + OMK Keymint 密钥认证伪装）
├── netmod/                     # 子系统三：NetMod 1.8（AdGuardHome 去广告 + 上游加速 + VPN 免疫 + BBR）
├── swipe/                      # 子系统四：SwipeClean 1.0（划卡清后台）
├── clean/                      # 子系统五：OneClean 清理子系统（CZero 引擎 + AutoPurge 深度扫描 + 回收站）
└── webroot/                    # 模块 WebUI（OneTomb 主页 + CZero 清理页）
```

### 2.2 开机与卸载的执行顺序（谁什么时候跑）

```
安装时（ksud / Magisk 调用 customize.sh）
  └─ 备份目标机原机墓碑 XML → 跑 netmod / onehide / onetomb 各自 customize.sh
  └─ 生成 /data/adb/ksu_mem_opt.conf（内存引擎配置，硬写 ROM_TYPE="coloros"）
  └─ 生成 /data/media/0/Android/OneClean/ 配置目录、/data/adb/onesuite/swipe.conf
  └─ 删除旧独立模块目录 onetomb_ballast / onehide_susfs / netmod / oneclean（防重复运行）

开机最早（post-fs-data 阶段，Zygote 启动前后）
  ├─ onehide/post-fs-data.sh：load.sh 加载 SUSFS .ko → 等 /proc/susfs_path（最多 30 秒）
  │    → apply_rules.sh（sus_path/sus_mount、cmdline/bootconfig 伪装、green 属性）
  │    → 写 keybox / injector.toml 到 /data/misc/keystore/omk → FinaSU `ksud boot-hide enable`
  ├─ onetomb/post-fs-data.sh → bin/apply.sh（挂载墓碑 XML）
  │    → ballast/post-fs-data.sh（resetprop 写 ro.lmk.* PSI 杀进程参数、pm.dexopt、dalvik.vm 堆回收参数、lmkd.reinit）
  └─ netmod/post-fs-data.sh（早期准备）

开机后期（service 阶段，后台并行 setsid）
  ├─ onehide/service.sh：启动 keymint 守护 → inject 注入 keystore2 → 改 config.toml/injector.toml（仅 md5 变了才重启 keymint）
  │    → 15 秒后 resetprop 锁 BL/green 属性伪装 → keybox 每 6 小时复查更新 → 20 秒后强制关闭 SOTER 并杀掉 soter-watch/loop
  ├─ onetomb/service.sh：启动 ballast/service.sh（ZRAM 算法/容量调校、swappiness、lru_gen、内存水位守护）
  │    → 启动 ballast_daemon（纯 C 引擎，--temp-root 模式）→ ram_notify_daemon（通知栏内存条，可关）
  │    → frozen_snap.sh 每 60 秒（亮屏秒退）→ 每 600 秒检查一次墓碑挂载是否漂移（漂移才重挂）
  ├─ netmod/service.sh：sysctl BBR 低延迟参数 → boot_async.sh 拉起 AGH(5353) + IPv6 中继 → 预热常见域名缓存
  │    → dns_rules.sh add（iptables 劫持 DNS + ip rule 12050）→ watchdog.sh 常驻巡检
  ├─ swipe/swipe_clean.sh：logcat 监听 wm_task_removed 事件常驻
  └─ clean/service.sh → auto_trigger.sh run：监听熄屏状态，熄屏满 10 分钟且距上次 ≥6 小时、电量/温度达标才自动清理（另有定时任务 crond）
```

### 2.3 子系统一：OneTomb 3.1（`onetomb/`，约 0.86MB）

| 部分 | 核心文件 | 功能与机制 |
|---|---|---|
| Elsa 墓碑配置 | `sys_elsa_config_list.xml`（优化 base）、`official_elsa_config_list.xml`（官方原版）、`custom/rules.conf`、`custom/params.conf`、`custom/hidden.conf` | 控制 ColorOS BPM 冻结服务的包名单、冻结超时（ffTimeout）、免冻结白名单（`category=100` 保护输入法等）。安装时把真机原文件备份到 `custom/stock_sys_elsa_config_list.xml` |
| 挂载引擎 | `bin/lib.sh`、`bin/apply.sh`、`bin/gen_runtime.sh`、`bin/rule.sh`、`bin/set.sh` | 合并 base+自定义规则生成 runtime XML，挂载（或绑定覆盖）到 **`/data/oplus/os/bpm/sys_elsa_config_list.xml`**。优先用 NoMount（`/data/adb/nomount/bin/nm`），否则用 bind mount。每 600s 自检一次挂载漂移 |
| 无损内存引擎 | `ballast/service.sh`、`ballast/bin/ballast_daemon`、`ballast/ram_compact.sh`、`ballast/common.sh`、`ballast/post-fs-data.sh` | ZRAM 算法选最优（优先 zstdn）、ZRAM 容量百分比、swappiness=100、MGLRU `lru_gen`、LMKD PSI 参数（`ro.lmk.use_psi=true`、`psi_complete_stall_ms=700` 等）、ART 堆回收与 dexopt 参数；守护进程零杀进程、不套软笼（`SYS_CAGE=0`）、不做 ZRAM 闪存写回（`WB=0`）、不按后台名单禁应用（`BG_DENY_PKGS=""`、`DISABLE_PKGS=""`、`disable_apps()` 首行 return） |
| 主动内存回收 | `ballast/ram_compact.sh` + C 守护 | 只在可用内存 <2GB 或内存 PSI 升高时救场（有冷却与每日回收额度持久化 `/data/adb/onetomb_reclaim_stat`）；手动深度清理走 cgroup `memory.reclaim`（`force_shrink_anon_percent` 等节点按存在情况探测） |
| 外围功能 | `ballast/ram_notify_daemon.sh`（通知栏内存条）、`bin/frozen_snap.sh`（熄屏冻结快照）、`bin/info.sh`/`list.sh`/`detect_manager.sh`（WebUI 数据接口）、`ballast/ballast_probe.sh`（只读诊断采集器） | 诊断采集器 `ballast_probe.sh` **换机适配第一步就该在目标手机上跑它**（只读，采集 ROM 类型、zram、sysctl、prop、冻结服务信息） |

**运行期数据落盘：**
- 配置：`/data/adb/ksu_mem_opt.conf`、`/data/adb/ksu_tombstone.conf`
- 日志与状态：`/data/adb/ksu_mem_opt.log`、`/data/adb/ballast_state`、`onetomb/tombstone_optimizer.log`
- 卸载还原：`uninstall.sh` 用 `custom/stock_sys_elsa_config_list.xml` 还原原机文件，并恢复 preload 属性。

### 2.4 子系统二：OneHide 5.4（`onehide/`，约 20.7MB）

| 部分 | 核心文件 | 功能与机制 |
|---|---|---|
| 内核级隐藏（SUSFS） | `load.sh`、`lib/susfs_guard_lkm-android16-6.12.ko`、`bin/susfs_insmod`、`bin/ksu_susfs`、`apply_rules.sh`、`rules/sus_path.txt`、`rules/sus_mount.txt`、`rules/try_umount.txt` | 用定制 `susfs_insmod -p ... expose_proc=1` 加载 LKM，加载后暴露 `/proc/susfs_path` 和 SUSFS supercall；向内核下发隐藏路径、隐藏挂载、卸载列表，以及修改 `/proc/cmdline` 与 `/proc/bootconfig` 里的 `orange/unlocked` 为 `green/locked`（内置 LKM 不支持标准 `0x55560` 命令，改用自带 `susfs_spoof_cmdline` 走 `0x555b0` supercall 替换 saved_boot_config） |
| 属性伪装 | `post-fs-data.sh`、`service.sh`、`apply_rules.sh` | `resetprop` 改 `ro.boot.verifiedbootstate=green`、`ro.boot.flash.locked=1`、`ro.boot.vbmeta.device_state=locked`、`ro.build.type=user`、`ro.debuggable=0` 等；调用 FinaSU 私有命令 `/data/adb/ksu/bin/ksud boot-hide enable` |
| 密钥认证伪装（OMK） | `libs/arm64-v8a/keymint`、`inject`、`libomk_engineer.so`、`injector.toml`、`config.toml`（模板/首启配置） | 运行独立的 userspace keymint 服务，用 `inject` 把载荷注入系统 `/system/bin/keystore2`，拦截 `get_key_entry`/`list_entries`/`get_security_level` 等调用。只有 `injector.toml` 的 `scoop` 名单（或 caller filter 匹配的应用）调用密钥时返回伪造的 keybox 证书链（`level=tee`）。数据与 socket 在 `/data/misc/keystore/omk/`（`rpc.sock`、`config.toml`、`injector.toml`、`keybox.xml`） |
| keybox 自动保鲜 | `core/keybox_updater.sh`、`keybox.xml`、`keybox_exp.txt`、`service.sh` 内嵌备份 | 每 6 小时检查一次，快到期才联网换；模块内置 keybox 到期晚于当前时自动替换（当前内置到期 2027-01-08）。改配置只有 md5 变化才 `touch restart.keymint`（防 rpc.sock 撞车） |
| SOTER 处理（本机血泪修复） | `omk_soter_auto.sh`、`autoconf.sh`、`service.sh` 末尾段 | 上游本想用 SOTER 本地身份模拟增强隐藏，但在 ColorOS 17 上注入失败陷入 0.34 秒/次的重试风暴（烧 14.5% CPU、掉电元凶）。**本版在 `service.sh` 开机 20 秒后强制 `enabled:false` 并杀光 `soter-watch` 与 loop 脚本**（当前真机实测 `enabled:false`，残留 watch 进程在睡大觉，51 分钟仅 0.45s CPU）。**SOTER 默认关闭是本机刻意设计，换机别乱开。** |

**运行期数据落盘：**
- `/data/misc/keystore/omk/`（配置/证书/日志 `logs/injector.log`、`logs/keymint.log`）
- `/data/adb/omk/`（重启触发文件 `restart.keymint` 等）
- `/data/adb/onehide/`（`bootconfig`、`keybox.log`、`keybox_backup/`）
- `/data/adb/onehide_boot.log`、`onehide/load.log`

### 2.5 子系统三：NetMod 1.8（`netmod/`，约 40.8MB，含规则库与 AGH 二进制）

| 部分 | 核心文件 | 功能与机制 |
|---|---|---|
| 广告过滤核心 | `bin/AdGuardHome`、`etc/AdGuardHome.yaml`、`lists/`（hagezi_ultimate 46万条、hagezi_oppo、antiad、awavenue 等）、`etc/block_extra.txt`、`etc/allow_business.txt` | AGH 监听本机 `127.0.0.1:5353`（Web 管理端口见 yaml，脚本健康检查也打 5353），拦截广告/追踪域名。`allow_business.txt` 白名单放行 ColorOS 系统服务与 CDN（防误杀系统功能），额外补拦淘宝 tanx、拼多多广告、腾讯统计等漏网域名 |
| 上游解析加速 | `etc/AdGuardHome.yaml` 的 `upstream_dns`、`upstream_timeout: 2s`、`cache_size: 33554432`（32MB） | `parallel` 并行查询：UDP 223.5.5.5 / 119.29.29.29 / 223.6.6.6 + DoH `dns.alidns.com` / `doh.pub`，谁快用谁，抗单上游丢包卡死；32MB DNS 缓存抗频繁查询抖动 |
| 流量劫持规则 | `scripts/dns_rules.sh` | 建自定义链 `ONETOMB_DNS`（名字见脚本内 CHAIN 变量），IPv4 用 `iptables -t nat` 把 OUTPUT 的 UDP/TCP 53 端口 `REDIRECT` 到 5353（排除 AGH 自身 gid、排除 `tun+`/`tap+`/`ppp+` 出口、排除指定白名单 uid/内网网段）；IPv6 用 `ip6tables -t mangle` 的 `NFQUEUE --queue-num 5353 --queue-bypass` 交给 IPv6 中继转给 AGH（内核不支持 NFQUEUE 或中继未起时 queue-bypass 直接放行不黑洞） |
| VPN 免疫（本机关键修复） | `dns_rules.sh` 的 fixup 段（`ip rule pref 12050`） | 本机装有 VPN（tun0），Android 默认策略路由把 uid 0（root/AGH）的上游 DNS 也塞进 tun0，隧道断流时 DNS 就要等 2–4 秒超时。本模块动态探测物理网卡（wlan0 优先，否则非 tun 的默认路由表）的路由表号，写入 `ip -4 rule add pref 12050 iif lo uidrange 0-0 lookup <物理表>`，让 AGH 上游 DNS 绕过 VPN 直连物理网络。**无物理网络时自动删除该规则；卸载 `remove` 时清理 12050。** |
| 看门狗与自愈 | `scripts/watchdog.sh`、`boot_async.sh`、`scripts/ctl.sh`、`bin/netprobe`、`bin/setgid_run`、`bin/ip6dns_relay` | 每 10s 跑一次 `dns_rules.sh fixup`（规则掉了补回、WiFi/流量切换自动跟随换 12050 路由表）；AGH 不健康先重启 AGH **且不撤 DNS 规则**（避免重启瞬间广告漏过或全网断 DNS），持续失败才临时直连；healthy 检查重试 2 次；`agh.log` 超 8MB 自动截断 |
| 网络协议栈调优 | `scripts/sysctl.sh` | 开 BBR 拥塞控制 + fq、关慢启动空闲重启、开 TCP Fast Open（=1）、开 PMTU 黑洞探测（`tcp_mtu_probing=1`）、扩大 syn backlog 到 4096、本地端口范围扩到 `10000 65535`、清理非默认的根 qdisc 让内核恢复多队列 mq+fq（保留 Wi-Fi WMM 与游戏加速 clsact 前提） |

**运行期数据落盘：**
- 配置/工作目录：`/data/adb/netmod/`（`agh/AdGuardHome.yaml`、`agh/agh.log`、`netmod.log`、`run/`）
- 去广告规则定制入口：`netmod/etc/AdGuardHome.yaml` 的 `user_rules`（当前 135 条，含 STUN/地图等白名单）与 `netmod/etc/block_extra.txt`。

### 2.6 子系统四：SwipeClean 1.0（`swipe/`，极小）

| 文件 | 说明 |
|---|---|
| `swipe/swipe_clean.sh` | 循环读取 `logcat -b events -v brief -T <上次时间戳> -s wm_task_removed`（系统 ActivityTaskManager 在用户从最近任务划掉卡片时打的事件）。捕获包名后等 500ms，执行 `ps -A -o PID,NAME` 找出 `pkg` 和 `pkg:*` 所有进程并 `kill` |

- **语义是 `kill` 不是 `am force-stop`**：普通后台直接清掉；带 sticky 前台服务的应用系统之后可能会自己重启它（这是 Android 机制，不是 bug）。
- 配置文件（不存在则默认开启）：`/data/adb/onesuite/swipe.conf`（`SWIPE_ENABLE=1`）。
- 白名单文件：`/data/adb/onesuite/swipe_whitelist.conf`（支持应用包名与进程名豁免）。
- 日志：`/data/adb/onesuite/swipe.log`。
- 移植注意：依赖系统 ActivityManager 打 `wm_task_removed` event log（Android 原生标准事件，主流 ROM 都有，个别深度魔改 ROM 若关掉 event log 或改名，需先用 `logcat -b events | grep -i task_removed` 验证）。另外别把微信/QQ/推送守护放进划卡即杀名单，否则收不到消息。

### 2.7 子系统五：OneClean / CZero 清理（`clean/` 2.2MB + `webroot/clean/`）

这是融合重构最多的子系统，采用**双引擎 + 自研 C 包装后端**结构：

| 层 | 文件/路径 | 干什么 |
|---|---|---|
| 自研后端（WebUI 直接调它） | `clean/engine/ks_clean`（源码 `tools/src/ks_clean*.c`） | **所有输出都是单行 JSON**。命令：`status`、`scan\|clean <wechat\|qq\|douyin\|junk\|appcache\|empty\|corpse\|bigfile>`、`trash list\|restore <id\|all>\|purge <id\|all>`、`wl list\|add\|remove`、`set recycle_days N`、`trim`、`qclear`、`history` |
| CZero 社交/专项原生引擎 | `clean/cz/list/Tencent/{tencentmm,mobileqq}`、`.../ugcaweme`、`.../customize`、`.../GCclean/GCclean1` + 同目录/上级 `clean_paths.json`、`clean_whitelist.json` | 负责微信/QQ/抖音垃圾专项识别（什么能删、什么聊天记录不能删，规则全在这些 JSON 里）、`customize` 执行隔离与 `restore` 恢复。运行时 `ks_clean` 会把它们复制到 `/data/adb/onesuite_clean` 并设 `CZERO_ROOT` 和 `CZERO_NO_NOTIFY=1` 执行 |
| AutoPurge 深度引擎 | `clean/engine/autopurge_scan`（C 源码同目录）、`clean/bin/autopurge_ctl.sh`（2000 行控制脚本）、`clean/engine/rules/*.conf`、`clean/Configuration_File/` | 负责深度垃圾扫描、系统/品牌缓存路径规则、大文件按扩展名归类、白名单管理、定时配置、日志统计、`fstrim` |
| 回收站机制（仅 CZero 专项类） | 回收站目录 `/data/media/0/Recycle/<日期>/` | `wechat`/`qq`/`douyin`/`junk` 等走 CZero `customize` 的清理进这个回收站（默认保留 2 天，`set recycle_days N` 可改），WebUI“回收站”Tab（`trash list`/`trash restore`/`trash purge`）读写它，恢复闭环实测正常 |
| 隔离区机制（`bigfile` 与旧线 2 共用） | 隔离区目录 `/data/media/0/.oneclean_quarantine` | **注意断层**：面板 `bigfile` 清理（`ks_part4.c` `do_big_action`）和旧 AutoPurge 大文件段把文件移到这里，但**面板“回收站”页不显示它**；面板上只有“清空隔离区”（`btnClearQuarantine`）和“清空大文件隔离区”（`btnClearQ2`）两个按钮调 `ks_clean qclear` 直接 `rm_tree_bytes(QDIR)` **物理删光（无确认弹窗、不可恢复）** |
| 自研安全保护逻辑（在 `ks_*.c`） | `appcache`：只删应用 `cache/` 内容、跳过正在运行（有存活进程）的 App、跳过白名单；`empty`：自研遍历空文件夹，硬编码保护 DCIM/Pictures/Download/Ringtones/Alarms/Audiobooks/Notifications/Podcasts 等标准媒体目录，未用无预览的黑盒 `emptyfolder` 二进制；`corpse`：清理前二次核对包确实未安装 | 防误删照片、防删正在用 App 的缓存导致闪退、防误删卸载残留里还属于在装应用的目录 |

> **【专机移植高危提示：先把上面隔离区断层修好再去适配别的手机】**
> 1. 旧 AutoPurge 自动清理链路（`crond` 每日 00:00/12:00 + 熄屏触发 + 低存储触发）在新 CZero 面板之外独立运行，读 `配置.conf`（含 `apk_cleaning=true`）和老 `白名单.conf`，**不读面板 `user_wl.txt`**，会把用户 `Download` 里的安装包挪进隐藏隔离区，并定期执行 `oneclean_ext purge --days N --apply`（按**原文件 `st_mtime`** 判龄，不是按隔离时间！原文件超过 N 天就会在下次大文件段立刻被 `unlink` 彻底删除）。专机适配版**强烈建议默认关闭线 2 自动清理**（或默认 `master_switch=false` 并关闭所有定时/自动子开关、不拉起 crond），只保留 CZero 手动清理。
> 2. 移植前把 `QDIR`（隔离区）统一纳入 `trash list`/`restore`/`purge` 并写 `manifest.json` 记录原路径，给 `qclear` 加确认弹窗，消除“移进去就看不见也恢复不了”的设计断层。详见 `OneTomb_交接文档.md` 第 23 节（含源码行号与恢复配对算法）。

| 自动触发 | `clean/bin/auto_trigger.sh`、`clean/service.sh`、cron 目录 `clean/cron.d`（busybox crond） | 熄屏满 10 分钟才触发、两次自动清理间隔 ≥6 小时、低存储独立冷却 ≥1 小时、低电量或电池高温顺延；电池温度读取路径写死为 `/sys/class/oplus_chg/battery/temp`（**换非 OPPO 手机要改这里，见第 3 节**） |
| 配置与用户名单 | 共享存储 `/data/media/0/Android/OneClean/`（`配置.conf`、`名单配置/*.conf`、`Stats.json`、`Clear.log`），白名单另有 `user_wl.txt`（支持 `*/pkg/*` 通配格式） | 放在共享存储是为了升级/重装模块不丢用户配置；卸载模块时默认保留此目录 |

---

## 3. 专属性审查：这包“专门适配 PMS110”体现在哪（换机必改/必查清单）

下面每条都是代码里写死的点。标 **[致命/变砖风险]** 的不改别刷，标 **[功能失效/体验差]** 的不改会白装或出怪问题。

| # | 写死的位置（文件与行号附近） | 本机专属内容 | 风险等级 | 给目标专机的处理方案 |
|---|---|---|---|---|
| 1 | `onehide/load.sh`、`onehide/post-fs-data.sh`、`onehide/lib/susfs_guard_lkm-android16-6.12.ko` | 硬加载 `android16-6.12` KMI 的 `.ko`，且用 `susfs_insmod` 强制加载 | **致命（内核模块跨版本强插有 kernel oops/重启风险）**；不带 SUSFS 时 post-fs-data 还会白等 30 秒 | 查目标机内核版本 `uname -r` 与 KMI（`android13-5.15`、`android14-6.1`、`android15-6.6`、`android16-6.12`）。**KMI 完全一致才复用 `.ko`**；不一致则换对应 KMI 的 `susfs_guard_lkm` 版本并放进 `lib/`、改 `load.sh` 文件名；若目标内核已编译 SUSFS 补丁（`/proc/susfs` 或 ksu_susfs 直接可用），直接删掉 `load.sh` 调用；不想用 SUSFS 就把 `onehide/post-fs-data.sh` 里第 1 段 SUSFS 整块去掉并删 `load.sh` 调用 |
| 2 | `onehide/apply_rules.sh`、`onehide/service.sh` | `ksu_susfs set_cmdline_or_bootconfig` 不支持后改走 `susfs_spoof_cmdline` supercall `0x555b0`；`apply_rules.sh` 直接执行 `$S add_sus_path` | 高（非本 LKM 调 supercall 失败虽只报错不崩，但日志刷屏/逻辑失效） | 换 LKM 后实测 `ksu_susfs show version` 与 `susfs_spoof_cmdline` 返回值，不匹配就删掉对应 supercall 调用 |
| 3 | `onehide/post-fs-data.sh` 末尾 | `/data/adb/ksu/bin/ksud boot-hide enable`（FinaSU 私有子命令） | 低（别的 KSU 无此命令只报错，但假安全预期） | 目标机是 FinaSU 才保留；KernelSU Next / SukiSU / Magisk 换成各自对应的隐藏方式（或删掉这 3 行） |
| 4 | `onetomb/customize.sh` L137、`onetomb/bin/lib.sh` L33、`onetomb/bin/apply.sh` L59 | 墓碑目标路径写死 `/data/oplus/os/bpm/sys_elsa_config_list.xml`；安装写入 `ROM_TYPE="coloros"` | **高（非欧加手机路径不存在）**：`apply.sh` 找不到目标会 die 报错，墓碑功能完全无效，但 `ballast` 内存引擎仍会被拉起 | **非 ColorOS（小米/vivo/魅族/Pixel）：砍掉墓碑挂载。** 把 `onetomb/customize.sh` 中调用墓碑备份和 `post-fs-data.sh` 里 `sh "$d/bin/apply.sh"` 去掉，`service.sh` 里去掉 600s 挂载自检循环，保留 `ballast` 内存引擎即可（或给新 ROM 写它自己的冻结配置）。**ColorOS 其他版本/机型：保留墓碑**，但 `sys_elsa_config_list.xml` 的 base 建议改用**目标机自己的原机 XML 做底**再套白名单（`category=100` 输入法保护、微信保活等规则），不要直接拿 PMS110 的 218 项包名单硬套（不同系统预装应用包名不同，漏保护新系统组件可能出幺蛾子） |
| 5 | `onetomb/customize.sh` L137 与 `USER_WHITELIST` | `ROM_TYPE="coloros"` 硬写；白名单写死 `com.oplus.games`、`com.heytap.mcs`、`com.coloros.alarmclock`、`com.oplus.athena` 等 OPPO 全家桶 | 中（在小米/vivo 上 ROM_TYPE 被写错，导致 zram 等待服务、推送 appops 分支走错；白名单全是非本机包，本机重要服务反而不在名单里） | 改成目标 ROM 真值：`hyperos` / `originos` / `flyme` / `coloros`（或删掉硬写让 `ballast/service.sh` 自动探测）；把 `USER_WHITELIST` 换成目标机的推送、闹钟、游戏加速、下载守护、输入法包名 |
| 6 | `onetomb/ballast/service.sh` L349–355 | 无条件 `setprop persist.sys.oplus.preload.enable 1`、同时把 `persist.sys.miui_preload_enable 0`、`persist.vivo.qos.prestartapp false` | 中（在小米上主动关掉 MIUI 预加载可能让冷启动变慢；在 vivo 上关掉 vivo 预启动也是负优化） | **按目标 ROM 只留一套**：小米留/开 miui_preload、删 oppo/vivo 行；vivo 删掉把 vivo qos 设 false 的行（若要极速冷启动应保留原生预加载或实测 A/B）；OPPO 只留 oplus 行 |
| 7 | `onetomb/ballast/post-fs-data.sh` L35–51 | `ro.lmk.*`（`psi_partial_stall_ms 150`、`complete 700`、`kill_heaviest_task true`、`swap_free_low_percentage` 按 16G/12G/8G 分档）、`pm.dexopt` 全改 `speed-profile`/`verify`、`dalvik.vm.heapminfree 2m / heapmaxfree 8m / heaptargetutilization 0.75` | 中（这些全局影响 LMK 杀后台时机与所有 Java App 的 GC 频率；本机 16GB 调校不等于 8GB/12GB 手机合适） | 按目标机内存容量重算档位（8GB 的 `heapmaxfree` 不能照搬 16GB 激进回收，容易增加小内存 GC 抖动）；用 `ballast/ballast_probe.sh` 先抓目标机原生 `ro.lmk.*` 与 `dalvik.vm.*` 做 A/B 对比，无收益就关（配置里 `ENABLE_LMKD_PSI=0`、`ENABLE_ART_OPT=0` 可直接关这两组） |
| 8 | `onetomb/ballast/service.sh` L818 调用 `stop_unnecessary_daemons` | 函数里有 `stop traced`、`persist.traced.enable 0` 等 | **当前安全**：配置 `ENABLE_STOP_LOG_DAEMONS=0` 已跳过执行 | 保持目标机配置 `ENABLE_STOP_LOG_DAEMONS=0` 关闭。千万别误改成 1，否则会关掉 Perfetto traced，影响抓 trace，且 `persist.traced.enable` 卸载脚本没还原 |
| 9 | `webroot/clean/app.js` L55 起 | 优先用 **1 参数 `exec(cmd)` 同步返回 stdout 字符串**（FinaSU 特有实现，2 参数会卡死 WebView） | 高（换 Root 管理器可能面板报错/不执行） | 已有回退（1 参返回 undefined/null 时走 3 参 `exec(cmd,'{}',cb)`）。**换机第一步在目标机的 root 管理器 WebUI 里实测桥接签名**：先跑一个无副作用的 `echo hi` 探针确认回调与返回值格式，必要时改成目标管理器原生 3 参 `exec(cmd, '{}', cb)` 为主。OneTomb 主页 `core.js` 自带多桥接探测，兼容性较好但也需实测 |
| 10 | `onehide/injector.toml`、`onehide/autoconf.sh` | `scoop` 名单写死 `"me.yuki.fina"`（FinaSU 包名）、`"com.oplus.engineermode"`（OPPO 工程模式），以及 QQ/微信/王者/CF 等本机列表 | 中（目标机的 Root 管理器 App 没被 OMK 接管证书，检测 root 的银行/政务 App 若不在 scoop 里也可能仍读到真实 attestation） | 把目标机 Root 管理器包名（如 `com.sukisu.ultra`、`me.weishu.kernelsu`、Magisk 包名）、目标机工程模式/银行 App 包名写进 `injector.toml` 的 `scoop` 和 `autoconf.sh` 的 JSON，删掉 `com.oplus.engineermode` 等目标机不存在的项。改完首次安装会由 `post-fs-data.sh` 拷到 `/data/misc/keystore/omk/injector.toml`（注意：**若目标机之前装过 OMK 或重装模块，`/data/misc/keystore/omk/injector.toml` 已存在时 `post-fs-data.sh` 不会覆盖**，需手动同步） |
| 11 | `onehide/service.sh` 的 SOTER 关闭段、`onehide/injector.toml` `[filter]` | `allow_unknown_package` 被 sed 改成 `true`，`block_android_package = true`，SOTER 强制关 | 中（OneHide 隐藏效果强依赖 OMK 注入在目标 ROM 成功） | 换机后查 `/data/misc/keystore/omk/logs/injector.log`：本机曾经报 `Permission denied (os error 13)`（keystore2 SELinux 域打不开 `/data/adb/modules/...` 下的 payload 路径）——若目标机也这样，keymint 注入根本没生效！**判据：`injector.log` 出现成功注入记录且无连续重试报错，`keymint --webui-get-diagnostics` 正常。** SOTER 保持关闭，别碰 `omk_soter_auto.sh` |
| 12 | `onehide/keybox.xml`、`keybox_exp.txt`、`service.sh` | 内置同一张 keybox（当前 `valid:true`，2027-01-08 到期） | 中（一张 keybox 在多台手机同时大量调用 Google 认证有更高的被 Google 吊销概率；被吊销就是全网用户一起失效） | 专机专用最好给每台手机配独立 keybox，或接受共用风险（模块自带 6h 自动更新可兜底）。另外 keybox 明文私钥属于敏感资产，别上传到公开 GitHub 仓库 |
| 13 | `clean/bin/auto_trigger.sh` L146 | 电池温度路径写死 `/sys/class/oplus_chg/battery/temp`（大概率后面带 fallback，但主路径是 OPPO 私有节点） | 低-中（读不到温度时温度顺延保护可能失效或取空值） | 改成通用的 `/sys/class/power_supply/battery/temp`（单位通常是 0.1°C，注意核对脚本除法）并保留目标机私有路径兜底 |
| 14 | `clean/engine/rules/system_paths.conf`、`autopurge_scan.c` | 深度清理含 `/data/oplus/log`、`/data/vendor/oplus/log`、`com.oplus.logkit` 等 ColorOS 路径（C 代码有读 `ro.product.brand` 做厂商判断） | 低-中（非 OPPO 手机这些路径不存在=扫不到，但小米/vivo 特有的日志大目录反而没覆盖） | 专机适配时把 `system_paths.conf` 里的 OPPO 行换成目标品牌真路径（小米 `/data/miui`、bugreport 缓存等先只读扫描验证安全再加；**绝不加 `/data/system`、微信 `MicroMsg` 数据库等高危目录**） |
| 15 | `clean/bin/autopurge_ctl.sh` L17、L894；`clean/*/uninstall.sh` 等 | 兜底路径含 `/data/adb/ksu/modules/onesuite/clean`、硬编码调 `/data/adb/ksu/bin/ksud module config`（有 `-x` 判断） | 低（FinaSU 本身就有 `/data/adb/ksu`；Magisk/APatch 有 `-x` 保护跳过，正常路径 `$SELF_DIR` 已覆盖） | Magisk 目标机补根目录 `META-INF`；路径兜底保持 `/data/adb/modules/onesuite` 优先即可 |
| 16 | `netmod/scripts/sysctl.sh` L40 起 | 网卡名写死 `wlan0 rmnet_data0 ... rmnet_data5` | 低（只检查 `-e` 存在性，不存在跳过） | 若目标机是联发科平台，数据网卡常叫 `ccmni0..N`，把 `ccmni0` 等加进循环列表（注意脚本设计是恢复 mq+fq，不要强行塞单 fq） |
| 17 | `netmod/scripts/dns_rules.sh` | 依赖内核 iptables `nat` + `REDIRECT`、`mangle` + `NFQUEUE`、`xt_owner`（`-m owner --gid-owner/--uid-owner`），以及 `ip rule` 策略路由；NAT REDIRECT 到 5353 | 中（精简内核若无 `xt_owner` 或 `NFQUEUE` 模块，规则添加失败） | 在目标机先跑只读检查：`iptables -t nat -m owner --help`、`ls /proc/net/ip_tables_matches` 看 `owner`、`redir`；看 `/proc/net/netfilter/nfnetlink_queue` 确认 NFQUEUE 可用。缺模块就换对应内核模块或调整 `dns_rules.sh` 规则（例如去 `-m owner` 改成按源地址/排除 AGH 监听端口） |
| 18 | `netmod/etc/allow_business.txt`、`AdGuardHome.yaml` 白名单、`lists/hagezi_oppo.txt` | 放行了一堆 `coloros.com` / `heytap` 域名，并针对 OPPO 游戏空间/推送做了放行 | 低（在小米/vivo 上只是多放行了几个 OPPO 域名，无害但不够“专机”） | 按目标品牌增删系统白名单（小米加回 miui/小米推送必要域名的防误杀白名单，否则可能误拦推送或应用商店下载） |
| 19 | 根 `customize.sh` L85 | 安装时强制删除旧模块 `onetomb_ballast onehide_susfs netmod oneclean` | 中（若目标手机**原本单独装着**同 id 的模块，会直接被删并替换） | 专机包若全新安装可保留；若想保留目标机原有的独立 NetMod/OneClean，先删掉这段 `rm -rf` 逻辑，并手动关闭重复服务，防两个守护抢 5353 端口或抢 iptables |
| 20 | `onehide/rules/sus_path.txt` | 写死隐藏 `/data/adb/modules/onehide_susfs`、本机一些旧路径（如 `/data/adb/ksu_mem_opt.conf` 等） | 低（藏旧 id `onehide_susfs` 藏不到合并后的 `onesuite` 模块目录，**模块目录本身反而没在 sus_path 里！**） | **专机适配要补上 `/data/adb/modules/onesuite` 以及目标机其他 root 痕迹路径**（检查 `rules/sus_mount.txt` 与 `try_umount.txt` 同理），否则隐藏规则是上一代的残留 |

---

## 4. 给其他手机做“专机版”的标准作业流程（SOP）

目标产出：**针对目标手机定制的一个独立 zip**，命名建议带机型/系统标识，例如 `OneSuite_PJD110_ColorOS16_v1.0.zip` 或 `OneSuite_24122RKC7C_HyperOS2_v1.0.zip`，**一机一个包**，不把一堆机型的兼容判断塞进同一个安装包。

### 阶段 0：目标机只读体检（不改目标手机任何东西）

在目标手机上用对应 root 管理器授权 adb shell `su`，只读执行（可在 Windows 写个 `probe_target.py` 通过 adb 跑）：

```sh
getprop ro.product.brand; getprop ro.product.model; getprop ro.product.device
getprop ro.build.version.release; getprop ro.build.version.sdk
getprop ro.build.version.oplusrom; getprop ro.miui.ui.version.name; getprop ro.vivo.os.version
getprop ro.product.cpu.abi; uname -a; cat /proc/version
getconf PAGE_SIZE                     # 4096 还是 16384（决定 ELF 对齐要求）
cat /proc/sys/kernel/osrelease        # 内核精确版本
cat /proc/modules | head -50          # 当前已加载内核模块
ls -l /data/adb/modules/              # 当前装了哪些模块，防冲突
ls -l /data/adb/ksu/bin/ /data/adb/ksud 2>/dev/null   # Root 方案与 ksud 路径
pm list packages | grep -Ei 'kernelsu|sukisu|magisk|fina|lsp|vector'  # Root 管理器包名
ls -la /data/oplus/os/bpm/sys_elsa_config_list.xml 2>/dev/null  # 有没有 Elsa 墓碑
cat /sys/block/zram0/comp_algorithm; cat /sys/block/zram0/disksize
cat /sys/block/zram0/recomp_algorithm 2>/dev/null   # 是否支持二级重压缩
cat /proc/sys/vm/swappiness; ls /sys/kernel/mm/lru_gen/enabled 2>/dev/null
cat /proc/sys/vm/min_free_kbytes; cat /proc/pressure/memory
ls /sys/fs/cgroup/memory.reclaim /sys/fs/cgroup/memory.pressure 2>/dev/null
ls -l /sys/class/power_supply/battery/temp /sys/class/oplus_chg/battery/temp 2>/dev/null
grep -E 'MemTotal|MemAvailable' /proc/meminfo
# 内核 netfilter 能力（NetMod 依赖）
cat /proc/net/ip_tables_matches; cat /proc/net/ip_tables_targets
ls /proc/net/netfilter/nfnetlink_queue 2>/dev/null
# keystore2 与 SOTER（OneHide 依赖）
ls -l /system/bin/keystore2; ps -A | grep -E 'keystore|keymint|soter'
```

再跑一下模块自带的只读诊断器（如果目标机能临时解压 `onesuite/onetomb/ballast/ballast_probe.sh` 运行，不改系统）：
`ballast_probe.sh` 已经内置 HyperOS / ColorOS / FlymeOS / OriginOS 的探测逻辑，直接输出 zram、内核 VM、冻结机制、预加载 prop 全貌。

### 阶段 1：按目标手机类型决定“五个子系统怎么裁/改”

**注意你的原则：给目标机做“专门”适配，就把目标机用不上/不适配的分支直接删掉，别留着空转。**（你也讨厌空转功能和空转代码。）

| 子系统 | 给另一台一加/OPPO/realme（ColorOS）专机 | 给小米/Redmi（HyperOS）专机 | 给 vivo/iQOO（OriginOS）专机 | 给 Pixel/类原生 专机 |
|---|---|---|---|---|
| OneTomb 墓碑部分 | **保留并专机化**：用目标机原机 XML 生成 `base`，重算包名与输入法/系统组件白名单，验证挂载点与 NoMount 兼容 | **砍掉墓碑 XML 挂载**（HyperOS 无 Elsa，走的是米家 freezer/millet 机制）；墓碑部分全删，只留 Ballast | **砍掉 Elsa XML 挂载**；OriginOS 后台主要靠 vivo 自家 freezer/清理策略，墓碑挂点不适用，只留 Ballast | **砍掉 Elsa XML 挂载**，只留 Ballast |
| OneTomb Ballast 内存引擎 | 保留；按目标机内存大小改 `ZRAM_PERCENT`/`RAM_TIER`/`USER_WHITELIST`/`ROM_TYPE="coloros"`；只留 oplus preload 行 | 保留；`ROM_TYPE="hyperos"`；`ZRAM_ALG` 看目标机有没有 `zstdn`（没有会自动 fallback zstd/lz4，需实测 `check.sh`）；删掉关 MIUI 预加载行；重调 LMKD/heap A/B | 保留；`ROM_TYPE="originos"`；删掉关 vivo qos 预启动的两行（originOS 预启动对冷启动帮助很大）；重调 LMKD/heap | 保留；`ROM_TYPE` 可留空走自动探测（兜底 coloros 影响很小，但建议直接把配置探测改干净）；删掉所有 oplus/miui/vivo 专属 `setprop` 行 |
| OneHide SUSFS | KMI 与目标机一致才能复用 `.ko`，否则换对应 KMI 编译版 | 强烈依赖目标机内核版本；小米内核碎片多，非 GKI 同 KMI 别混刷 `.ko` | 同左（vivo 很多 5.15/6.1/6.6 内核，看具体 KMI） | Pixel GKI KMI 明确，但仍需找对应 KMI 的 LKM |
| OneHide OMK Keymint + keybox | 保留，改 `scoop`（管理器包名、目标银行/检测 App），实测 `keystore2` 注入不撞 SELinux；SOTER 保持默认关闭，验证需要再单测 | 同左；HyperOS 的 keystore2 SELinux 策略若更严，注入失败就砍 OneHide 或改用目标机成熟的隐藏模块方案，别留半残注入守护 | 同左 | 同左 |
| NetMod 去广告网络 | 基本原样可用；检查内核 `owner`/nat/NFQUEUE；VPN 规则 12050 通用（Android VpnService 都走 tun + uidrange）；把 OPPO 白名单微调成目标机 | 同左；补小米推送/商店白名单防误杀；sysctl 网卡加 `rmnet` 或 `ccmni` | 同左；补 vivo 推送白名单 | 同左；精简掉 OPPO 专属白名单；若有原生 Private DNS 注意 AGH 的 iptables 重定向与 Private DNS（853 DoT）不冲突（脚本只劫持 53 端口），但用户开了严格 Private DNS 的应用内 DoT 不受 AGH 控制，需在说明里写清 |
| SwipeClean 划卡清后台 | 直接可用；按用户习惯配好白名单（**建议把常用 IM 加白或明确告知划卡即杀后果**） | 直接可用（先验证 `logcat -b events -s wm_task_removed` 有输出） | 同左 | 同左（原生 Android `wm_task_removed` 最标准） |
| OneClean / CZero 清理 | 基本可用；`auto_trigger.sh` 温度路径确认；规则库国内 App 通用 | 改 `auto_trigger.sh` 温度节点为 `/sys/class/power_supply/battery/temp`；清理深度路径表加小米安全/日志缓存（先 dry-run 扫体积验证） | 同左；深度路径表加 vivo 日志缓存 | 改温度节点；CZero 国内社交规则按需保留；WebUI 桥接改成 Magisk/KSU 实测可用签名 |

### 阶段 2：专机源码改造清单（动手顺序）

1. **复制母本，另起炉灶：**
   复制 `工程根\onesuite\` 为 `工程根\adapt_<目标型号>\onesuite\`。所有改动都在这个新目录里做，**绝不动你一加 PMS110 正在用的 `onesuite\` 母本和 zip**。
2. **改 `module.prop`：** 改 `name`、`version`、`versionCode=1`（或从 100 起避免与旧版比较混乱）、`description` 写清“专用于 XXX 型号 + YYY ROM + 内核 ZZZ + AAA Root”。
3. **处理内核模块与 SUSFS（`onehide/`）：**
   - 决定用哪套 SUSFS：目标机内核自带 SUSFS 补丁 / 对应 KMI 的 `susfs_guard_lkm` / 完全不用 SUSFS。
   - 改 `load.sh` 里的 `KO=` 文件名；删掉 `onehide/customize.sh` L12 写死的 `(PMS110 / 6.12.69-android16)` 字样，改成目标机字样。
   - 更新 `onehide/rules/sus_path.txt`：把不存在的 `onehide_susfs` 旧路径换成真实的模块隐藏需求（如 `/data/adb/modules/onesuite` 等，以目标机实际挂载与路径为准），清理本机专属死路径。
4. **处理 Root 管理器绑定：**
   - 改 `onehide/post-fs-data.sh` 末尾 FinaSU 专属 `ksud boot-hide`：非 FinaSU 删掉。
   - 改 `onehide/injector.toml` 与 `autoconf.sh` 的 `scoop`：换成目标机管理器包名 + 目标机需要过密钥检测的应用包名。
   - 验证 WebUI 桥接：在目标机 root 管理器里建一个临时测试 WebUI 页面跑 `window.ksu.exec` 探针（测 1 参返回值、3 参 `exec(cmd,'{}',cb)` 回调，**绝不并发调多种签名、绝不试 2 参**）。按结果固化 `webroot/clean/app.js` 的调用方式（确定目标管理器后用它的原生签名，删掉多余猜测分支）。同时检查 `webroot/core.js` 的 `SHELL_NAMES` 是否包含目标管理器的桥接对象名（如 Magisk 官方 WebUI 的桥接名通常是 `mmrl` 或 KSU 的 `ksu`——`core.js` 里已列了一批，实测为准）。
5. **处理墓碑与内存参数（`onetomb/`）：**
   - 按阶段 1 矩阵删掉非 ColorOS 的墓碑挂载逻辑（`post-fs-data.sh`、`service.sh` 600s 循环、`customize.sh` 备份逻辑、`uninstall.sh` 还原墓碑逻辑，保证非 ColorOS 干净无残留）。
   - ColorOS 专机：首次安装备份目标机原文件后，**建议用目标机原机 XML 替换包里的 `official_elsa_config_list.xml` 作为参考基准**（或在 `customize.sh` 中基于目标机原机 XML 生成 base，只把规则合并进去），保护包列表重新核对。
   - 改 `customize.sh` 中 `ROM_TYPE`、 `USER_WHITELIST`、ZRAM 档位；按内存大小改 `ballast/post-fs-data.sh` 的 LMKD/heap 参数（先保守，后 A/B）。
   - 删掉 `ballast/service.sh` L349–355 中对非本 ROM 预加载的关闭动作。
6. **处理网络与清理适配（`netmod/`、`clean/`）：**
   - 补目标品牌 DNS 防误杀白名单（推送、应用商店、OTA、支付风控域名），删减无关品牌项；更新 `sysctl.sh` 网卡列表（加 `ccmni*` 若 MTK）。
   - 改 `clean/bin/auto_trigger.sh` 电池温度节点（优先 `/sys/class/power_supply/battery/temp`，检查单位换算）；更新 `clean/engine/rules/system_paths.conf` 品牌路径。
   - 若不需要“熄屏自动清理”（刚换机调试期间建议**先关掉自动清理**避免污染 A/B 测试数据）：把 `clean/service.sh` 里拉起 `auto_trigger.sh` 的逻辑注释掉，只保留手动 WebUI 清理。
7. **补权限与卸载闭环：**
   - 检查所有新增脚本/二进制在对应 `customize.sh` 里有 `chmod 0755`。
   - **重点检查 `uninstall.sh` 和子目录 `uninstall.sh` 在目标 ROM 上不会报错中断，能把墓碑、iptables 自定义链、`ip rule pref 12050`、sysctl 全部恢复原状**（当前根 `uninstall.sh` 记得把 `netmod` 的 `dns_rules.sh remove`、`sysctl.sh restore` 串好，根 `uninstall.sh` 实测情况：已调用 `onehide`/`onetomb`/`netmod` 的 `uninstall.sh`（含 netmod 的 iptables/`ip rule 12050` 清理），并 pkill 了划卡与清理的 3 个脚本，**但没有调用 `clean/uninstall.sh`**（里面负责停 busybox crond 与清运行锁），也未杀 `busybox crond -c .../clean/cron.d`。适配版若保留清理定时任务，在根 `uninstall.sh` 里补一行 `[ -f "$ROOT/clean/uninstall.sh" ] && sh "$ROOT/clean/uninstall.sh"` 和 `pkill -f 'clean/cron.d'`，确保“干净可逆”）。
8. **编译改动的 C 程序并打包：**
   - 用 NDK r27c 重编改动过的 C 文件（`python build_ksclean.py` 注意先把脚本里输出路径指到新目录，或者手动拷贝生成物到新目录）。
   - 在电脑上用 Python `zipfile` 打包（不要右键发送压缩文件夹导致多套一层目录）：

```python
import os, zipfile
src = r"C:\path\to\adapt_MODEL\onesuite"   # 改成新模块根目录（里面有 module.prop）
out = r"C:\path\to\OneSuite_MODEL_Special_v1.0.zip"
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for dp, dn, fn in os.walk(src):
        for f in fn:
            full = os.path.join(dp, f)
            arc = os.path.relpath(full, src).replace("\\", "/")
            # 保持 Unix 权限位（0755 给脚本/二进制，0644 给其他），避免解压后没执行权限
            perm = 0o755 if (f.endswith(".sh") or "bin" in arc.split("/") or "engine" in arc.split("/") or "libs" in arc.split("/")) else 0o644
            zi = zipfile.ZipInfo.from_file(full, arc)
            zi.external_attr = (perm << 16)
            with open(full, "rb") as fp:
                z.writestr(zi, fp.read(), compress_type=zipfile.ZIP_DEFLATED)
print("packed:", out)
```
   - 打包前跑一个自检脚本：确认所有 `.sh` 无 `\r\n`、无 `Clear_Rubbish` 残留路径、`.ko` 文件名与 `load.sh` 引用一致、`module.prop` 格式正确；若目标用 Magisk，确认 zip 里包含 `META-INF/com/google/android/update-binary`（压缩时给 update-binary 设 0755）。

### 阶段 3：真机安全刷入与专机验收（必须真机通过才算成）

**刷入前准备（防变砖三件套）：**
1. 目标机解锁 BL、Root 正常，电脑装好 adb/fastboot，**确认能进 Recovery 或 Root 管理器的安全模式（连续按音量键禁用模块）**。
2. 建议第一次用 **adb 在线安装 + 不立刻重启**（或装好后先别 reboot，先人工执行模块关键脚本冒烟测试）：
   - FinaSU / KernelSU：`adb push OneSuite_XXX.zip /data/local/tmp/` 然后 `adb shell su -c 'ksud module install /data/local/tmp/OneSuite_XXX.zip'`（ksud 路径按目标机实际来）。装完**先别重启**，手动跑 `sh /data/adb/modules/onesuite/post-fs-data.sh` 风险高（会提前 load ko），所以**只手动跑无副作用的检查与脚本语法检查**：
     - `sh -n` 检查每一个 `.sh` 的语法（`for f in ...; do sh -n "$f" || echo BAD:$f; done`）。
     - 确认 `module.prop` 里 `id=onesuite`。
   - 如果新加了 `.ko`：先单独 `insmod` 风险测试不如在真机重启时验证——**首次重启手边开着电脑 adb**，万一卡开机，adb 还能用时立刻 `adb shell su -c 'touch /data/adb/modules/onesuite/disable'` 或直接删模块目录重启，救回来。
3. 首次重启验收清单（全过才算完）：

| 验收项 | 验证命令（adb shell su -c） | 合格标准 |
|---|---|---|
| 能正常进系统、桌面不卡死 | `getprop sys.boot_completed` | 返回 `1` |
| SUSFS LKM 与隐藏生效（若启用） | `cat /data/adb/onehide_boot.log`、`cat /data/adb/modules/onesuite/onehide/load.log` | `load.log` 写 `loaded`，无 oops/重启；`/proc/susfs_path` 存在；`sus_path` 规则已下发 |
| keymint 注入成功、keybox 有效 | `/data/adb/modules/onesuite/onehide/libs/arm64-v8a/keymint --webui-get-diagnostics`；`tail -n 50 /data/misc/keystore/omk/logs/injector.log` | 无持续注入失败重试，无 CPU 异常飙升；用 key attestation App 查证书链有效 |
| SOTER 没在偷跑 CPU | `top -b -n 1 | head -30` | 无 `inject --soter-watch` 高占用，无 `omk_soter_auto.sh` 常驻吃 CPU |
| 墓碑（仅 ColorOS）挂载正确 | `grep sys_elsa_config_list /proc/self/mountinfo` | 挂载源指向模块 runtime 文件；WebUI 开关能切换 |
| 内存引擎工作正常且不乱杀 | `cat /data/adb/ballast_state`；`cat /data/adb/ksu_mem_opt.log | tail -30`；`logcat -d -b all | grep lowmemorykiller` | ZRAM 算法如预期，`ENABLE_STOP_LOG_DAEMONS=0` 生效，无异常杀前台/IM |
| 去广告 DNS 正常且速度达标 | `sh /data/adb/modules/onesuite/netmod/scripts/dns_rules.sh status`；`time ping -c 3 223.5.5.5`；用浏览器开网页/播视频 | `v4=1`（或目标预期）；解析走 AGH 无卡顿；看门狗日志正常无频繁重启 AGH；`ip rule` 12050 指向正确物理表 |
| 划卡清后台符合预期 | `tail -n 20 /data/adb/onesuite/swipe.log` | 划掉一个测试 App 卡片后日志记录杀进程，白名单 App 不被杀 |
| 清理闭环 + 回收站恢复可用 | WebUI 打开面板跑一次 QQ 专项 scan → clean → trash list → restore | 各步返回 JSON 无报错；恢复后重扫字节数回到清理前 |
| 功耗与发热 A/B 对比 | 使用 24–48 小时看息屏耗电（`/sys/class/power_supply/battery/` 或系统耗电统计）与亮屏流畅度 | 息屏耗电不高于装机前（参考本机正常水平约 46mAh/h 量级，视目标机电池容量折算百分比）；**任何 A/B 测试无正向效果的参数立即撤回** |

---

## 5. 十条专机适配红线（背下来能省一次刷机）

1. **`.ko` 不跨 KMI/内核强刷。** 文件名叫 `android16-6.12` 就只给 android16-6.12 用；5.15、6.1、6.6 一律换对应 KMI 版本。
2. **非 ColorOS 绝不碰 `/data/oplus/os/bpm/` 墓碑挂载**，只移植 Ballast 内存引擎。
3. **不给目标 ROM 负优化预加载。** 别把 `persist.sys.miui_preload_enable=0`、`persist.vivo.qos.prestartapp=false` 带到小米/vivo 上。
4. **SOTER 注入在没彻底验证前保持 `enabled:false`。** 本机 14.5% CPU、烧电烧到发烫的教训就是它。SUSFS/keybox/TEE 认证伪装本身不依赖 SOTER。
5. **WebUI 桥接签名先探针实测、串行执行。** FinaSU 专属的两参数 `exec(cmd, cb)` 卡死坑不要在别的管理器上重演（也别反过来把 FinaSU 专属 1 参硬套给不支持它的管理器）。
6. **SUSFS `scoop` 名单和 `sus_path` 每次换机都重列。** 不清理旧 FinaSU / OPPO 死配置，就谈不上“专门适配这台手机”。
7. **keybox 不当公共垃圾到处撒。** 多台设备尽量用不同 keybox；私钥文件别传公开网盘/公开 GitHub。
8. **所有删除默认走回收站，所有清理先 dry-run 看明细。** 新品牌路径规则没验证前，绝不把自动熄屏清理开着直接上（先关 `clean/service.sh` 里的 auto_trigger 自启，手动验证一周再开）。
9. **安装脚本别乱删目标机原有模块。** 根 `customize.sh` 里删 `oneclean`、`netmod` 等旧目录的逻辑按目标机情况保留或删掉，别替用户做主删了他原本要用的东西。
10. **一机一包，专机专用。** 给 A 手机调好的 zip 不要顺手刷给 B 手机；每换一台新手机，回到阶段 0 重新跑只读体检再定制。
