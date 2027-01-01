# One — OneSuite v5.3.1

一加 Ace 7 Pro（PMS110 · ColorOS 17.0.1.201 · Android 17 / API 37 · 内核 6.12.69-android16 · 16GB）专用的五合一 Root 模块，已在本机真机冷启动验收。

- 版本：**OneSuite v5.3.1 / versionCode 55**
- 成品：`dist/onesuite_v5.3.1.zip`（123 项，25,328,036 字节，含 `META-INF/`，FinaSU / KernelSU / APatch / Magisk 通刷）
- sha256：`c384e5aedf64a87cd1748dbbbd7d4417190c34e28d5edcae82a950ea776a4d73`

## 组成

| 子系统 | 版本 | 作用 |
|---|---|---|
| **OneTomb** | 3.1 | Elsa 墓碑参数调优（bind 挂载 `sys_elsa_config_list.xml`）+ Ballast 无损内存引擎（已删冻结代码，只保留 ZRAM/LMKD/PSI 软笼/冷页回收）+ 通知栏内存条 + WebUI |
| **OneHide** | 5.4 | SUSFS 内核模块（android16-6.12）隐藏路径 + Keymint/keystore2 注入 + keybox 自动更新（SOTER 固定关闭，根治空转 CPU 风暴） |
| **NetMod** | 1.8 | AdGuardHome 去广告（HaGeZi Ultimate + anti-AD 等约 40 万条）+ iptables IPv4 重定向 + ip6tables NFQUEUE 中继 + BBR/三芯加速兼容 + UDP/DoH 并行上游 + VPN 断流时上游物理网卡直连 + 看门狗（切网自动补回 v4/v6 规则） |
| **SwipeClean** | 1.0 | 监听 `wm_task_removed` 划卡杀进程（无 Xposed），包级/进程级白名单，单实例保护 |
| **OneClean** | 5.3 | CZero 面板（`ks_clean` + CZero 原生引擎）：微信/QQ/抖音专项、应用缓存、卸载残留、空目录、大文件隔离区（`manifest.tsv` 逐文件可恢复/可删除）、白名单单轨 |

## 仓库结构

```
onesuite/                     完整模块源树（与成品 zip 一字节不差，可直接改后打包）
dist/onesuite_v5.3.1.zip      成品安装包
c_sources/                    自研/改造 C 源码与编译脚本
  ks_clean/                   ks_clean*.c（清理面板后端，5 段合并编译）+ build_ksclean.py
  autopurge/                  oneclean_ext.c（隔离区/大文件引擎）+ autopurge_scan.c + build_autopurge.sh
  ballast/                    ballast_daemon*.c（Ballast 无损内存守护源码）
docs/OneSuite_源码分布与专机适配手册.md   源码地图、硬编码点、分 ROM 裁剪矩阵、防变砖清单
```

## 安装

1. 下载 `dist/onesuite_v5.3.1.zip`（不要解压）。
2. 在 FinaSU / KernelSU / APatch / Magisk 的模块页选择「从本地安装」。
3. 重启。进入：**FinaSU → 模块 → OneSuite → 主页「打开 CZero 清理面板」**（WebUI 桥接只用 1 参数同步 `exec`）。
4. 安装脚本会自动迁移原机墓碑备份/状态，并移除旧的 `onetomb_ballast` / `onehide_susfs` / `netmod` / `oneclean` 独立模块。

## v5.3.1（相对 v5.2.1 的全部主要改动）

- **修复 4399 游戏盒等无法下载**：HaGeZi / anti-AD 的 `||gdtimg.com^` 误杀腾讯广点通分发 CDN `union.gdtimg.com`（4399 游戏盒部分游戏安装包就托管在这里，DNS 变 0.0.0.0 → 下载卡死重试）。已在 AGH `user_rules` 与 `allow_business.txt` 加入 `@@||union.gdtimg.com^`，其它 gdtimg 广告子域仍拦截。
- **清理单轨化**：旧 AutoPurge 自动链路（cron 00:00/12:00、熄屏触发、`apk_cleaning` 直接 rm 不进回收站）默认全部关闭（`master_switch=false` 等）；`clean/action.sh` 旧手动清理退役，统一走 CZero 面板。
- **隔离区可恢复**：入隔离区写 `manifest.tsv`（隔离名/原路径/大小/原 mtime/隔离时刻）并把文件 mtime 改为隔离时刻；`purge` 按隔离时刻判龄、有清单时未登记文件不自动删；`ks_clean` 新增 `qlist / qrestore / qpurge`；面板「回收站」页新增「大文件隔离区」逐文件列表（恢复/彻底删除），两处「清空隔离区」按钮加 `confirm()` 二次确认并显示文件数与大小。
- **面板统计修正**：`bigfile` 移入隔离区归为「移入隔离区」，不再虚报「直接释放」。
- **白名单单轨**：面板 `USER_WL` 的包名条目镜像进 `AP_WL` 的 `# >>> onesuite-panel-managed` 托管块；`rebuild_whitelist()` 合并两边包名。
- **卸载清理**：根 `uninstall.sh` 先调 `clean/uninstall.sh`，再兜底 pkill crond/auto_trigger/autopurge。
- **NetMod IPv6 自愈**：watchdog 状态判定改为 `v4=1 && v6=1`，网络切换时立即重下发 `dns_rules.sh add`。
- **SwipeClean 单实例**；**`check.sh` 误报修正**（watermark_scale_factor ≥10 即 OK、MGLRU 接受 0x1/0x0001，重启后 PASS=26 FAIL=0 SKIP=9）。
- **OneHide**：`sus_mount.txt` 的 dex2oat 路径改为 Android 17 真实 `/apex/com.android.art/bin/dex2oat{,32,64}`；`apply_rules.sh` 跳过不存在路径、静默 LKM 不支持的调用。
- **升级体验**：`onetomb/customize.sh` 复用随包迁移的原机墓碑备份，不再等 10 秒音量键；版本号统一；zip 补 `META-INF`。

## 注意与免责声明

- **专机包，不建议直刷到其它机型/内核**：`onehide/lib/susfs_guard_lkm-android16-6.12.ko` 仅适配 6.12 KMI；墓碑挂载点绑死 ColorOS 的 `/data/oplus/os/bpm/sys_elsa_config_list.xml`；其它手机请按 `docs/` 手册「一机一包」裁剪后使用。
- 已验证环境：一加 PMS110 / ColorOS 17.0.1.201 / Android 17 / FinaSU v1.8.2（KernelSU LKM 分支）+ Zygisk Vector。Magisk / APatch 仅保证 zip 结构兼容，未做实机验证。
- `onehide/keybox.xml` 为公开渠道收集的 keybox（有被吊销/到期风险），介意请自行替换。
- 刷机有风险，请先备份 `boot` / `init_boot` 与个人数据；因使用本模块造成的任何损失由使用者自负。
- 仅供个人学习与自用设备研究。
