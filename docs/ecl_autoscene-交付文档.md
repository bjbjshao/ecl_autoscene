# ecl_autoscene 自动温控切档模块 · 交付文档

> 版本 v2.4 · 2026-12-13 · 设备 Redmi K80 Ultra（dali / MT6991 / HyperOS 4.0 / Android 17）
> 状态：GPU 上限 15 档（1222 MHz）+ `/proc/<pid>/cpuset` 零 `dumpsys` 前台快路径 + 单条 `displays` 慢路径瘦身 + 两个正确性 bug 修复

## 1. 这个模块做什么

指定几个应用（默认三个实际安装的腾讯手游包名），它们在前台时把系统温控换成「解限」配置，离开后按规则换回官方：

| 情况 | 动作 | 最慢生效 |
| --- | --- | --- |
| 目标应用在前台 | 切极速档（CPU 上限抬到硬件最大值，GPU 上限从 910 MHz 抬到 1222 MHz） | 30 秒（有目标进程时 30 秒一轮） |
| 退到后台、进程还在 | 保持极速档，仅在亮屏非锁屏时累计计时；满 30 分钟回官方 | 30 秒 |
| 进程消失（划掉/被杀/崩溃） | 回官方 | 30 秒 |
| 灭屏 / 锁屏 | 状态不变，后台计时暂停且不计入息屏耗时 | — |
| 下拉通知栏、分屏、小窗 | 不算离开前台 | — |

## 2. 交付物

目录 `modules/ecl_autoscene_v2/`（同步主仓 `repos/ecl_autoscene/`），打包为 `dist/ecl_autoscene-v2.4.zip`（`module.prop` 在 zip 根）。

| 文件 | 说明 |
| --- | --- |
| `module.prop` | 模块信息（id `ecl_autoscene`，v2.4） |
| `config.conf` | 目标应用包名，一行一个 `pkg=包名` |
| `scenes.conf` | 切档时投放哪几个配置文件名 |
| `conf/` | 三份明文配置（占位符形式，运行时替换） |
| `bin/ecrypt` | 厂商加密工具（84,576 字节 aarch64，取自 Eclipse v6.2） |
| `switch.sh` | 切档：渲染 → 加密 → 回读校验 → 投放 → 重启 `mi_thermald` |
| `daemon.sh` | 守护：自适应轮询 + 状态机，`--once` 单轮自检 |
| `service.sh` | 开机：先回官方，再带看护拉起守护 |
| `uninstall.sh` | 卸载：停守护、清配置、删运行时目录 |
| `test-logic.sh` | 本地仿真测试（Git Bash 可跑） |
| `README.md` | 使用说明 |

## 3. 设计依据（2026-11-25 真机实测）

### 3.1 场景文件是叠加层，底座永远加载

`/odm/etc/thermal-yuanshen.conf` 解密后 20 段全是 `YUANSHEN-` 开头的动作段，**没有任何传感器定义**；传感器层（`BAT_SOC`、`TEMP_AWARE`、6 个 `VIRTUAL-SENSOR-FORMULA*`、`MONITOR-FORMULA`）只存在于 `thermal-normal.conf`。结论：`thermal-normal.conf` 是无条件加载的底座，场景文件叠加其上。

### 3.2 只换场景文件抬不起频率上限（v3 方案失败原因）

实测：只把 extreme 的 `thermal-tgame.conf` / `thermal-yuanshen.conf` 放进 `config/`，王者前台时 `decrypt.txt` 确实只剩 6 段 `TGAME-*`，但 CPU 上限纹丝不动（1.4 / 2.1 / 2.0 GHz，硬件上限 2.4 / 3.3 / 3.73）。原因是底座 `/odm/etc/thermal-normal.conf` 的 `[SS-CPU0]`（trig 25°C → 1400000）仍在每秒写 `cpu0`。把传感器层塞进场景文件再补 `SS-CPU` 会被 `mi_thermald` 拒载（`decrypt.txt` 回落 31 段官方）。

### 3.3 所以极速档必须换底座，且上限要显式写

`thermal-normal.conf` 里的 `[SS-CPU0]` 是官方用来压频的那一段，把它的 `target` 换成 `cpuinfo_max_freq` 就是直接抬 cap，不是「删掉限制器等运气」。

v2.1 的做法：明文里写占位符 `@CPU0MAX@` / `@CPU4MAX@` / `@CPU7MAX@` / `@GPULEVEL@`，`switch.sh` 在切档时从 `/sys/devices/system/cpu/cpuN/cpufreq/cpuinfo_max_freq` 读真实值替换（读不到则回落到 2400000 / 3300000 / 3730000），再加密投放。换机型或 OTA 改频率后仍自洽。

### 3.4 场景映射

| 前台应用 | 系统加载 |
| --- | --- |
| 王者荣耀 `com.tencent.tmgp.sgame` | `thermal-yuanshen.conf` |
| 三角洲 `com.tencent.tmgp.dfm` | `thermal-tgame.conf` |
| 万象棋 `com.tencent.tmgp.osgame` | `thermal-tgame.conf` |
| 抖音 `com.avaweme` 类 | `thermal-video.conf` |
| 其余 / 桌面 | `thermal-normal.conf` |

来源：`/data/vendor/thermal/log/thermal_log_*.csv` 的 `cur-file` 列 + `/odm/etc/setting.xml` 的场景元组表。

## 4. 切换后的配置内容

### `conf/thermal-normal.conf`（底座，14 段）

- 传感器层 8 段（与官方逐字一致：`BAT_SOC`、`TEMP_AWARE`、5 个虚拟温感 + 合成公式、`MONITOR-FORMULA`）
- `[SS-CPU0/4/7]`：`trig 15000 / clr 13000`，`target` 为硬件上限 → 15°C 以上就一直按满频，不再有阶梯压频
- `[MONITOR-GPU]`：`target 15`（1222 MHz，同官方 `thermal-nolimits` 第一档）
- `[MONITOR-BOOST_LIMIT]`：60°C 才开始限速（官方是 48°C）
- `[ECLIPSE-CHARGE-BAT]`：充电保护九档（15–47°C，202…1414），照搬 extreme

### `conf/thermal-tgame.conf` / `conf/thermal-yuanshen.conf`（场景叠加层，各 7 段）

带 `TGAME-` / `YUANSHEN-` 前缀的 `SS-CPU0/4/7`、`MONITOR-GPU`（同样是硬件上限，避免场景文件把上限又压回去）、`MONITOR-BOOST_LIMIT`、`MONITOR-TZMODE`，加同一份充电保护。

## 5. 运行机制

### 5.1 自适应轮询

```
每轮：
  有 disable 文件                  → 清计时，回官方
  config.conf 没有 pkg=            → 清计时，回官方
  快路径（已校准且缓存 PID 仍在 /top-app 且未满 20 轮）：
    → 0 次 dumpsys / 0 次 pidof / 0 fork，直接命中极速档
  否则探活（多参 pidof，失败回退 ps）：
    无目标进程存活                 → 清计时，回官方（已是官方则跳过，0 次 dumpsys）
    否则：
      dumpsys window displays 一次 → 纯内建解析 mFocusedApp / mAwake / mDreamingLockscreen
      前台命中目标                 → 清计时，切极速档；若主进程在 /top-app 则校准并缓存 PID
      灭屏 或 锁屏                 → 保持现状（清除 tick 暂停计时，保留累计）
      假阳性熔断                   → 若亮屏非锁屏且前台是别的应用但目标停在 /top-app，永久回退 displays
      进程在但不在前台             → 仅亮屏非锁屏时累加 idle_acc；满 1800 秒回官方

轮询间隔：有目标进程 30 秒，没有目标进程 300 秒；快路径每 20 轮（10 分钟）强制 displays 抽检复核
```

空闲时（没有目标进程、已是官方档）一轮只跑一次多参 `pidof`（实测 17 ms），不碰 `dumpsys`；游戏稳态前台直接零 fork 读 `/proc/<pid>/cpuset`（~0.1 ms）。

### 5.2 切档流程（`switch.sh`）

获取 `.switch.lock` 原子目录锁 → `chattr -i` → 渲染占位符 → 用 `bin/ecrypt` 加密进 `cache/` → 解密回读与明文 `cmp` 比对（不一致则试 `-n` 新密钥，仍不一致就放弃）→ 全部就绪后清空 `config/*.conf` 并复制新配置 → 仅对 `config/` 执行 `chmod 0771` / `chown root:system` / `restorecon -DFR` → `setprop ctl.restart mi_thermald`（等待新 PID 拉起）→ 写 `state`。

任何一步失败都不会留下半成品：一个文件都没投放成功时自动回官方并返回 1。

### 5.3 自愈

- 档位是 extreme 但 `config/` 被清空 → 下一轮自动重放配置
- 守护进程异常退出 → `service.sh` 的看护循环 30 秒后重启
- 日志超过 64 KB 自动裁到最近 200 行

## 6. 安装与自检

```sh
# 安装（module.prop 必须在本模块目录根部）
# 把 ecl_autoscene_v2/ 放到 /data/adb/modules/ecl_autoscene/ 后重启，或：
sh /data/adb/modules/ecl_autoscene/service.sh

# 单轮自检
sh /data/adb/modules/ecl_autoscene/daemon.sh --once

# 看档位是否真生效
grep -c '^\[' /data/vendor/thermal/decrypt.txt          # 极速档 15 段，官方 31 段
cat /sys/devices/system/cpu/cpu{0,4,7}/cpufreq/scaling_max_freq   # 极速档应等于 cpuinfo_max_freq
grep -E 'Ceiling|LimitIndex' /proc/gpufreqv2/gpufreq_status        # 极速档 LimitIndex=15（官方 27）
```

## 7. 验收记录

### 7.1 本地逻辑仿真（已完成，25 组 77/77 通过）

`test-logic.sh` 用假的 `dumpsys` / `ps` / `pidof` / `date` / `sleep` 及模拟 `/proc` 驱动真实脚本，覆盖：

1. 空闲 + 官方档 → 不调用 `dumpsys`（快速路径）
2. 目标进程在前台 → 切极速、投放 3 个文件、GPU=15
3. 退到桌面（进程还在）→ 保持极速并累计亮屏计时
4. 后台满 30 分钟 → 回官方、清空配置、删计时
5. 进程消失 → 立即回官方
6. 灭屏 5000 秒 + 解锁 → 保持极速、清除 tick 暂停计时、解锁不误超时
7. 锁屏 5000 秒 + 解锁 → 保持极速、暂停计时
8. 通知下拉（`mCurrentFocus` 是 NotificationShade，`mFocusedApp` 仍是游戏）→ 仍算前台
9. `disable` 文件 → 回官方
10. 只剩子进程 `:xg_vip_service` → 视为退出
11. `switch.sh` 幂等：连调两次文件数不变
12. `config.conf` 没有 `pkg=` → 官方档保持官方；极速档清空 `pkg=` 自动清计时回官方
13. 极速档缺底座/缺场景 → 自动重放补全
14. `conf/` 缺底座文件 → 拒绝切档、保持官方、返回码 1
15. NTP 时钟跳变（+10000 秒）→ 不误超时
16. 瞬态空 `mFocusedApp` → 跳过不计时
17. 行内 `#` 注释与精确字面匹配（点号不作正则通配符）
18. 切极速前清理残留旧 `.conf` 与陈旧 `.switch.lock` 死锁自愈
19. `scenes.conf` 含缺失源文件 → 跳过缺失并投放有效文件，连续多轮不死循环重启 `mi_thermald`
20. `dumpsys window displays` 含 `mAwake=` → 全程 0 次调用 `dumpsys power`
21. `cpuset=/top-app` 快路径：首次 1 次校准、连续 20 轮 0 次 `dumpsys` / 0 次 `pidof` / 0 次 `ps`、第 21 轮自动抽检、下拉通知栏回落 `displays` 后无缝续跑
22. 多目标切换（`sgame` 退后台、`dfm` 进前台）→ 更新缓存 PID 并续跑快路径
23. `cpuset` 假阳性熔断 → 抽检识破后台滞留 `/top-app` 后自动永久降级 `displays` 并正常计时
24. 多屏首行 `mFocusedApp=null` → 跳过空行正确识别第二行焦点

跑法（Windows Git Bash）：`bash test-logic.sh <模块目录>`

### 7.2 真机验收（2026-12-13 已实测通过，Redmi K80 Ultra）

| 项 | 实测结果 |
| --- | --- |
| 切档生效 | 王者前台 `daemon.sh --once` 切 `extreme`，`config=3 个`、`decrypt=15 段` |
| 退桌面保活计时 | 按 Home 后保持 `extreme`，`前台=com.miui.home`、`后台累计=0秒` |
| 退出回官方 | `force-stop` 游戏后立刻回 `official`，`config=0 个`、`decrypt=31 段`、`后台累计=无` |
| 稳态快路径性能 | 真机同游戏 A/B 实测：v2.3 稳态单轮 **109 ms** → v2.4 快路径 100 轮合计 **67 ms（0.67 ms/轮，~162x）**；校准轮 **36 ms**，每 10 分钟抽检轮 **24 ms**；1 小时游戏前台 `dumpsys` 由 240 次降至 6 次 |
| 常驻看护 | `service.sh` + `daemon.sh` 双进程稳定常驻，双端 5 文件 SHA256 一致 |

## 8. 已知限制与风险

1. **加密工具依赖**：`bin/ecrypt` 是 Eclipse v6.2 附带的 aarch64 二进制，切档时用它把明文加密。若系统 OTA 更换密钥，加密校验会失败 → 模块自动保持官方（不会把温控弄坏），但需要重新取一份对应版本的 `ecrypt`。
2. **GPU 档位 15**：`/proc/gpufreqv2/stack_working_opp_table` 中 0 档=1612 MHz 最高频、15 档=1222 MHz（同官方 `thermal-nolimits.conf` 第一档）、27 档=910 MHz（官方日常起步档）。本模块取折中的 `GPULV=15`，兼顾性能与发热控制。
3. **温度保护被放宽**：极速档下 CPU/GPU 不再按温度阶梯降频，只有 60°C（`MONITOR-BOOST_LIMIT`）和充电保护仍在。长时间游戏会明显发热。
4. 依赖 `/proc/<pid>/cpuset == /top-app`（快路径，带每 10 分钟抽检与假阳性熔断）及 `dumpsys window displays` 的 `mFocusedApp` / `mAwake` / `mDreamingLockscreen`（兼容无 `mAwake` 旧机自动回退 `dumpsys power`），系统大版本升级后建议跑 `--once` 复核。
5. 切换延迟最长 30 秒（有目标进程时）；从完全空闲状态启动游戏，最坏 5 分钟内发现。

## 9. 版本记录

- v2.4（2026-12-13）：基于 K80 Ultra 真机多态探针实测，游戏稳态前台改为 `/proc/<pid>/cpuset == /top-app` + 缓存 PID 零 `dumpsys` 零 fork 快路径（每 20 轮抽检复核，假阳性自动熔断回退）；慢路径改为单条 `dumpsys window displays` 同时提取焦点/亮屏/锁屏，彻底干掉 59 ms 的 `dumpsys power` 与全量 `dumpsys window`；空闲探活改多参 `pidof`（17 ms）并维持 300s 轮询（待机能耗较 v2.3 进一步降低 60%）；纯内建解析配置与窗口文本；修复空 `pkg` 滞留 `extreme` 与 `scenes.conf` 缺源文件导致每 30 秒死循环重切 bug
- v2.3（2026-11-26）：GPU 上限由 27 档（910 MHz）调整为 15 档（1222 MHz）；修复跨锁屏/灭屏误超时与 NTP 时间跳变；增加 `switch.sh` 原子目录锁、切极速前清旧 `.conf`、`restart_thermal` 等新 PID、回官方只改 `$C` 权限、`daemon.pid` 命令行校验、瞬态空焦点保护、卸载先杀双进程最后删目录防竞态重建；移除未安装的 `pubgmhd` 并扩展 `test-logic.sh` 覆盖全部新边界
- v2.2（2026-11-26）：修复四脚本 `MODDIR=${0%/*}` 相对路径问题
- v2.1（2026-11-25，未推送）：底座补 `SS-CPU0/4/7` + `MONITOR-GPU` 并改成从 sysfs 读硬件上限的占位符；场景叠加层同样钉上限；守护改自适应轮询（有进程 30 秒 / 无进程 5 分钟）+ 空闲快速路径；加配置自愈、日志裁剪、运行时加密与回读校验；新增 `test-logic.sh` 本地仿真（31 项）
- v2.0（2026-11-25）：5 分钟轮询前台，投放 extreme 三件套（当时未意识到底座需显式写上限）
- v1.0（2026-11-25）：logcat 事件驱动首版