# ecl_autoscene

HyperOS / MTK 机型的温控自动切档模块：**指定应用在前台时切到解限配置，退出或后台累计亮屏满 30 分钟回官方温控**。

在 Redmi K80 Ultra（dali / MT6991 / HyperOS 4.0 / Android 17，KernelSU）上开发与验证。

## 行为

| 情况 | 动作 |
| --- | --- |
| 目标应用在前台 | 切极速档：CPU 上限抬到硬件最大值，GPU 上限从官方 910 MHz（27 档）抬到 1222 MHz（15 档） |
| 按 Home 回桌面、进程还在 | 保持极速档，仅在亮屏非锁屏时累计计时，满 30 分钟回官方 |
| 划掉卡片 / 被杀 / 崩溃（进程消失） | 回官方 |
| 灭屏 / 锁屏 | 状态不变，后台计时暂停且不计入息屏耗时 |
| 下拉通知栏、分屏、小窗 | 仍算在前台 |

轮询是自适应的：有目标进程时 30 秒一轮（稳态前台走 `/proc/<pid>/cpuset == /top-app` 零 `dumpsys` 零 `ps` 快路径，每 10 分钟低频抽检防假阳性；离开 `/top-app` 时回落单条 `dumpsys window displays` 同时判定前台与亮屏/锁屏），没有目标进程时 60 秒一轮（单次多参 `pidof` 探测，不碰 `dumpsys`）。

## 安装

1. 下载 `dist/ecl_autoscene-v2.4.zip`；
2. 用 KernelSU / Magisk 管理器刷入，或解压到 `/data/adb/modules/ecl_autoscene/`（`module.prop` 必须在该目录根部）；
3. 重启，或手动执行 `sh /data/adb/modules/ecl_autoscene/service.sh`。

## 配置

编辑 `/data/adb/ecl_autoscene/config.conf`，一行一个包名（支持 `#` 行内注释），保存后下一轮轮询自动生效：

```
pkg=com.tencent.tmgp.sgame
pkg=com.tencent.tmgp.dfm
pkg=com.tencent.tmgp.osgame
```

临时停用：`touch /data/adb/ecl_autoscene/disable`（下一轮回官方并停止切档），删除即恢复。

## 自检

```sh
sh /data/adb/modules/ecl_autoscene/daemon.sh --once
# 前台=<包名> 档位=extreme|official config=<n> 个 decrypt=<n> 段 后台累计=<秒数或无>

grep -c '^\[' /data/vendor/thermal/decrypt.txt
cat /sys/devices/system/cpu/cpu{0,4,7}/cpufreq/scaling_max_freq   # 极速档应等于 cpuinfo_max_freq
grep -E 'Ceiling|LimitIndex' /proc/gpufreqv2/gpufreq_status        # 极速档 LimitIndex 应为 15（官方 27）
```

## 原理

1. `mi_thermald` 启动时读 `/data/vendor/thermal/config/`，为空则用 `/odm/etc/` 的官方配置。
2. `thermal-normal.conf` 是**底座**，无条件加载（官方场景文件里没有任何传感器定义，全靠它）；场景文件只是叠加层，按前台应用选用（王者 → `thermal-yuanshen.conf`，三角洲/万象棋 → `thermal-tgame.conf`）。
3. 所以只替换场景文件没用——底座的 `[SS-CPU0/4/7]` 与 `[MONITOR-GPU]` 每秒都在写频率上限。要抬上限必须换底座，并且显式写入目标上限。
4. 配置是厂商加密格式，明文必须先经 `bin/ecrypt` 加密；切档时会解密回读比对，校验不过就保持官方，不会把温控弄坏。

配置里的 `@CPU0MAX@` / `@CPU4MAX@` / `@CPU7MAX@` / `@GPULEVEL@` 是占位符：CPU 从 `/sys/devices/system/cpu/cpuN/cpufreq/cpuinfo_max_freq` 读硬件上限替换，`GPULV` 设为 `15`（对应 `/proc/gpufreqv2/stack_working_opp_table` 的 1222 MHz，同官方 `thermal-nolimits` 第一档）。

## 测试

`test-logic.sh` 用假的 `dumpsys` / `ps` / `date` 驱动真实脚本，本地即可跑（Windows 需 Git Bash）：

```sh
bash test-logic.sh .
```

## 已知限制

- 切换延迟最长 30 秒（有目标进程时）；从完全空闲启动游戏最坏 60 秒发现。
- 极速档下 CPU/GPU 不再按温度阶梯降频，仅保留 60°C 的 `MONITOR-BOOST_LIMIT` 与充电保护，长时间游戏会明显发热。
- 依赖厂商的 `bin/ecrypt`（aarch64）；系统 OTA 若更换密钥，加密校验会失败并保持官方，需要更新该二进制。
- 仅在一台 MTK 机型上验证，其他机型请先跑 `daemon.sh --once` 看判定是否正确。

## 更新记录

- **v2.4**（2026-12-13）：游戏稳态前台改为读 `/proc/<pid>/cpuset == /top-app` + 缓存 PID 零 `dumpsys` 零 fork 快路径（每 10 分钟自动 `displays` 抽检，假阳性自动熔断回退）；慢路径合并为单条 `dumpsys window displays`（同时取 `mFocusedApp` / `mAwake` / `mDreamingLockscreen`，彻底移除最慢的 `dumpsys power` 与全量 `dumpsys window`）；空闲探活改多参 `pidof` 并将 `POLL_IDLE` 由 300s 缩短为 60s；纯 shell 内建解析配置与窗口文本消除热路径 fork；修复空 `pkg` 滞留 `extreme` 与 `scenes.conf` 缺源文件导致每 30 秒死循环重切两个正确性 bug。
- **v2.3**（2026-11-26）：GPU 上限由 27 档（910 MHz）调整为 15 档（1222 MHz）；修复息屏/锁屏跨时误超时与 NTP 跳变；增加 `switch.sh` 原子并发锁、切档前清理旧 `.conf`、`restart_thermal` 等待新 PID、`daemon.pid` 命令行防复用校验、瞬态空焦点保护、卸载先杀双进程再删目录防竞态重建；移除未安装包名并补全本地仿真用例。
- **v2.2**（2026-11-26）：修复四个脚本里 `MODDIR=${0%/*}` 在 `$0` 不含 `/` 时返回原串的问题。
- **v2.1**（2026-11-25）：重写为自适应轮询架构，加密投放 + 解密回读校验，31 项逻辑断言。

## 免责声明

修改系统温控会改变设备的发热与降频行为，可能影响续航、手感甚至硬件寿命。请自行评估风险，出问题先 `sh switch.sh official` 或直接卸载模块回到官方配置。
