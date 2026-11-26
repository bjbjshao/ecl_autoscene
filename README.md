# ecl_autoscene

HyperOS / MTK 机型的温控自动切档模块：**指定应用在前台时切到解限配置，退出或后台满 30 分钟回官方温控**。

在 Redmi K80 Ultra（dali / MT6991 / HyperOS 4.0 / Android 17，KernelSU）上开发与验证。

## 行为

| 情况 | 动作 |
| --- | --- |
| 目标应用在前台 | 切极速档：CPU/GPU 上限抬到硬件最大值，去掉官方阶梯式压频 |
| 按 Home 回桌面、进程还在 | 保持极速档，开始计时，满 30 分钟回官方 |
| 划掉卡片 / 被杀 / 崩溃（进程消失） | 回官方 |
| 灭屏 / 锁屏 | 状态不变，30 分钟计时暂停 |
| 下拉通知栏、分屏、小窗 | 仍算在前台 |

轮询是自适应的：有目标进程时 30 秒一轮，没有时 5 分钟一轮；空闲且官方档时一轮只跑一次 `ps`，不碰 `dumpsys`。

## 安装

1. 下载 `dist/ecl_autoscene-v2.2.zip`；
2. 用 KernelSU / Magisk 管理器刷入，或解压到 `/data/adb/modules/ecl_autoscene/`（`module.prop` 必须在该目录根部）；
3. 重启，或手动执行 `sh /data/adb/modules/ecl_autoscene/service.sh`。

## 配置

编辑 `/data/adb/ecl_autoscene/config.conf`，一行一个包名，保存后下一轮轮询自动生效：

```
pkg=com.tencent.tmgp.sgame
pkg=com.tencent.tmgp.dfm
pkg=com.tencent.tmgp.osgame
pkg=com.tencent.tmgp.pubgmhd
```

临时停用：`touch /data/adb/ecl_autoscene/disable`（下一轮回官方并停止切档），删除即恢复。

## 自检

```sh
sh /data/adb/modules/ecl_autoscene/daemon.sh --once
# 前台=<包名> 档位=extreme|official config=<n> 个 decrypt=<n> 段 计时=<时间戳或无>

grep -c '^\[' /data/vendor/thermal/decrypt.txt
cat /sys/devices/system/cpu/cpu{0,4,7}/cpufreq/scaling_max_freq   # 极速档应等于 cpuinfo_max_freq
```

## 原理

1. `mi_thermald` 启动时读 `/data/vendor/thermal/config/`，为空则用 `/odm/etc/` 的官方配置。
2. `thermal-normal.conf` 是**底座**，无条件加载（官方场景文件里没有任何传感器定义，全靠它）；场景文件只是叠加层，按前台应用选用（王者 → `thermal-yuanshen.conf`，三角洲/万象棋 → `thermal-tgame.conf`）。
3. 所以只替换场景文件没用——底座的 `[SS-CPU0/4/7]` 每秒都在写频率上限。要抬上限必须换底座，并且把 `target` 显式写成硬件最大值。
4. 配置是厂商加密格式，明文必须先经 `bin/ecrypt` 加密；切档时会解密回读比对，校验不过就保持官方，不会把温控弄坏。

配置里的 `@CPU0MAX@` / `@CPU4MAX@` / `@CPU7MAX@` / `@GPULEVEL@` 是占位符，切档时从 `/sys/devices/system/cpu/cpuN/cpufreq/cpuinfo_max_freq` 读真实值替换。

## 测试

`test-logic.sh` 用假的 `dumpsys` / `ps` / `date` 驱动真实脚本，本地即可跑（Windows 需 Git Bash）：

```sh
bash test-logic.sh .
```

当前 31 项断言覆盖：空闲快速路径、前台命中、退后台计时、满 30 分钟回落、进程消失回落、灭屏/锁屏暂停计时、通知下拉不算退出、`disable`、子进程不算存活、`switch.sh` 幂等、空包名、配置丢失自愈、缺底座拒绝切档。

## 已知限制

- 切换延迟最长 30 秒（有目标进程时）；从完全空闲启动游戏最坏 5 分钟发现。
- 极速档下 CPU/GPU 不再按温度阶梯降频，仅保留 60°C 的 `MONITOR-BOOST_LIMIT` 与充电保护，长时间游戏会明显发热。
- `gpu` 设备接收的是档位号，`27` 取的是官方配置里最宽松的一档，未独立验证是否为极限频档。
- 依赖厂商的 `bin/ecrypt`（aarch64）；系统 OTA 若更换密钥，加密校验会失败并保持官方，需要更新该二进制。
- 仅在一台 MTK 机型上验证，其他机型请先跑 `daemon.sh --once` 看判定是否正确。

## 更新记录

- **v2.2**（2026-11-26）：修复四个脚本里 `MODDIR=${0%/*}` 在 `$0` 不含 `/` 时返回原串的问题（表现为在模块目录内直接 `sh daemon.sh --once` 报 `daemon.sh/switch.sh: Not a directory`）；真机验证切档后 CPU0/4/7 上限分别达到 2400000 / 3300000 / 3600000。
- **v2.1**（2025-11-25）：重写为自适应轮询架构，加密投放 + 解密回读校验，31 项逻辑断言。

## 免责声明

修改系统温控会改变设备的发热与降频行为，可能影响续航、手感甚至硬件寿命。请自行评估风险，出问题先 `sh switch.sh official` 或直接卸载模块回到官方配置。