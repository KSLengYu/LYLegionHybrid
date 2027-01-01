# LYLegionHybrid

[English](README.md)

原仓库名 `LegionHybrid`；内核扩展文件名仍为 `LegionHybrid.kext`。

面向 Lenovo Legion Pro 5（`16IAX10`，Arrow Lake-HX 核显 `8086:7D67` + RTX 5070 Laptop `10de:2D58`）的 macOS 26.7.3（`25G342`）BIOS Hybrid 双显 `RTD3`（`0 W`）、启停编排与显示守护仓库。

本仓库处于持续优化中，目前为实验版本，部分场景的使用体验尚不完善。仓库仅包含源码与构建脚本，不附带预编译 `.kext` 或 Mach-O 二进制文件。

## 仓库结构

- `kext/`（`com.kslengyu.LegionHybrid`，**0.4.7**）：`EC REJF(2)` / `RP01` `LDIS` 预检、`PON_`/`L23D` 上电及 2.0 秒 `DLLA` 回滚、`RP01.MEJ0()` 下电（`EC0.GATY=0` + `DL23` + `POFF`）、`GZFD` `0xe3`/`0xe7` 通知过滤、S3 `registerPrioritySleepWakeInterest` 睡前唤醒与醒后 `RP01` 中断重屏蔽、PCI 重枚举、运行时 AuxKC `__TEXT,__text` 掩码特征扫描定位 `NVRM`/`NVRMFB` 函数（`scantest` `7/7`，3 ms）、`NVAccel::getClientIterator()` 哑客户端过滤、`nv_xnu_pm_enter` 门控唤醒，以及 `NHDA@0,1`（`10de:22eb`）64 dword PCI/MSI/PCIe 保存恢复与 `IOService::message()` RTD3 通知（`0xe0004c40` / `0xe0004c41`，支持 `nhdamsg off|on`）。
- `daemon/`（`com.kslengyu.legionhybrid.*`）：**xegfx-displayd.m**、**legion-dgpu**、**xegfx-desktop-on**、**sleep-tune.sh**（`/usr/local/bin/legion-sleep-tune`）、**autostart-boot.sh**、**shutdown-quiesce.sh**、LaunchDaemon plist，以及 **install.sh** / **uninstall.sh**。
- `patches/`：**nullmoth_341_hybrid_plugin.patch**（面向 NullMoth **v3.4.1** `plugin/` 的双显/RTD3/热插拔/`NVMTL_GPU` 分流补丁）、**hybrid_plugin_wip.patch**（`WTLIntelGfx` `plugin/` 补丁）与 **nvencvt_pci_class_rtd3.patch**（`mickys/nvenc` 的 PCI `class-code` 过滤与 `rm_open()` 唤醒补丁）。

## 前置依赖

- [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx)（`v0.5` 纯核显版本，提供 `XeGfxIntelFB`、`XeGfxAccel` 与 `XeMTLDriver`）。
- NullMoth **3.4.1**（推荐，需对 `NVRM` 打 `_nvDPLibSetAdaptiveSync+4` `0x405be4: 0x41 -> 0xc3` 补丁，并用 **patches/nullmoth_341_hybrid_plugin.patch** 编译 `NVMTLDriver`）或 NullMoth `3.0`（`0x403a84: 0x41 -> 0xc3`、`NVRMFB` VBlank 跳板）。
- OpenCore ACPI 补丁：将 `_SB.PGPI.SBRG` 与 `PC00.RP01.{RSTG,PWRG,WAKG}` 的模块顶层 `Store` 转换为 `Method`（见 [KSLengYu/Legion5Pro-2025-Hackintosh](https://github.com/KSLengYu/Legion5Pro-2025-Hackintosh/tree/hybrid) 的 `hybrid` 分支）。

## 构建与安装

编译 **LegionHybrid.kext**：

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk bash kext/build.sh
```

编译并安装 **xegfx-displayd**、CLI 工具与 LaunchDaemon：

```bash
sudo bash daemon/install.sh
```

可选 S3 睡眠速度与唤醒超时配置（**install.sh** 不自动执行）：

```bash
legion-sleep-tune status
sudo legion-sleep-tune apply --efi /Volumes/1401/EFI/OC/config.plist
sudo legion-sleep-tune rollback --efi /Volumes/1401/EFI/OC/config.plist
```

**legion-sleep-tune** 执行 `pmset -a womp 0 ttyskeepawake 0 tcpkeepalive 0 powernap 0 proximitywake 0 standby 0 hibernatemode 0`（保留 `sleep`/`displaysleep`），写入 `DarkWake Linger Duration = 0`（`15 s -> 0 s`）并重启 `powerd`，禁用 `CoreRCPlugin` HDMI-CEC（`CEC.Enabled=false`，避开 30 s 阻塞），在 `nvrm610.conf` 写入 `NVRM_FLUSH_TIMEOUT_MS=30000`，并默认从指定的 `config.plist` 和 NVRAM 移除旧版 `iognotifyto=`（保持 `IOGraphicsFamily` 默认超时，避免 3 s 超时截断 `WillSleep` 导致唤醒黑屏；如需覆盖可显式设置 `IOG_NOTIFY_TO`）。备份保存在 `/Users/Shared/legion-diag/backup-sleep-speed-<timestamp>`。

## 实机已验证状态

- 冷启动独显热插拔（`legion-dgpu on`）：`DLLA=1 at poll #1`，poll #4 枚举出 `10de:2d58`，外接 `2560x1440 @ 200 Hz` 与内建 `1920x1200 @ 165 Hz` HiDPI 同时点亮。
- 无外屏冷启动护栏：**autostart-boot.sh** 与 **legion-dgpu** 通过 `cpupower_safe_bind()` 自动识别 `watchthelight` 的 [WTLLegionCpuPower](https://github.com/watchthelight-labs/WTLLegionCpuPower) `0.4.3+`（`bind`、`hwpcheck=0`），将等待缩短至 `10 s`（实测 `boot_age=18 s` 拉起独显）并跳过暂停 `hwp`；对 `<= 0.4.2` 保留 `20/23/85 s` 等待及暂停 `hwp`。
- 拔外屏退 `0 W`（`D3cold`）与热拔插/按需唤醒：**LegionHybrid 0.3.2** 下拔掉外屏不重启 `WindowServer` 自动退回 `D3cold`；Metal 或 `OBS` 在 `530–533 ms` 唤醒，`D3cold` 下插回外接 DP（`on_count=1`）恢复 `2560x1440 @ 200.0 Hz`（`nvaccel_iop_flip=1`），D0 下实测拔插（`hpd_seq=4`）不再重复写入 `debug.nvaccelfb=4` 引发 `deliverModeChange()` 与 `WindowServer` ABBA 死锁。
- 内核自动拉起快速启动与内屏桌面过渡：`xegfx=1` 在内核拉通 `stage=7`、`accelfb=1`、`iop=1` 且 `iop_ok_h4 > 0` 时，**autostart-boot.sh** 跳过重启 `WindowServer` 并写入 `debug.xegfx_auto_confirm=1` 清零 NVRAM 计数，**xegfx-displayd.m** 预切换内屏到 `1920x1200 @ 165 Hz` 并在启动前 40 秒单屏阶段避免误杀 Dock 壁纸窗口。
- `D3cold` PM-gate 防死锁：**LegionHybrid 0.3.2** 追踪 `gNvPmClosed` / `gNvPmWaited`，当 `WindowServer` 或 `IOSurface` 缓存回收在 `D3cold` 期间进入 `nv_xnu_pm_enter()` 时在 `2.88` 秒内自动唤醒放行（硬件唤醒 `532 ms`），避免触发 `120` 秒 `watchdogd` 超时崩溃。
- `D3cold` 关机前唤醒：**shutdown-quiesce.sh** 在 `SIGTERM` 检测到 `rtd3=3` 时先执行 `xegfx-displayd --wake-d0`，消除 `186` 秒 `watchdogd` 关机卡死（`D3cold` 下 `shutdown -r now` 约 `37` 秒完成重启）。
- 基准与压测（`v0.5` 基线）：随航三屏拖动外屏 `198–199 FPS` / 内屏 `163.47 FPS`；Geekbench 7 Metal 核显 `12,075` / RTX 5070 `90,524`；`I-116` 45 秒负载 `23` 轮、`109 W` / `102 °C`，`0` 掉驱动。
- **xegfx-displayd** 的闲置 `0-nit` 熄屏（`debug.xeintelfb_blank=1`）与输入唤醒已在实机验证（原 `301` 秒实测；现默认 `1200` 秒 / 20 分钟，支持 `xeoled_idle=<秒>` `boot-arg` 或 `/Library/XeGfx/desktop/oled-idle-sec` 覆盖）。
- 外接屏 10-bit 与 VRR（`nvfb10bit=1 nvfbvrr=1`）：`LG ULTRAGEAR 2560x1440 @ 200 Hz` 实机日志确认 `NVRM-fb: 10-bit scanout on mode changes`，`iop_flip=1`。
- RTX 5070 DP 音频（HDMI 未测，`10de:22eb`）：搭配 **VoodooHDA 3.7.6**（[KSLengYu/VoodooHDA-Legion](https://github.com/KSLengYu/VoodooHDA-Legion)）与 `LegionHybrid 0.4.2` 已在线，`nid=5` 从 95 字节 ELD 解析出 `LG ULTRAGEAR`（`IOAudioStreamTerminalType = 1538` DisplayPort 图标 + 64 位软音量/静音），`nhdamsg off/on` 挂起恢复无报错且恢复后 `48000 Hz` 播放通过（`96,000` 帧 / `2.06 s`）；`D0` 与完整 `0 W D3cold -> D0`（静置 `60 s` 进 `off_count=1`、`0xe0004c40 -> 0x0`，插回 `519 ms` 唤醒 `on_count=1`、`0xe0004c41 -> 0x0`、`VoodooHDADevice::resume` 重读 95 字节 ELD `presence=1 ELD_VALID=1`）物理拔插 DP 线均通过，`LG ULTRAGEAR` 保持 `48000 Hz` 默认输出且播放正常。
- 外接显示器原生亮度（[KSLengYu/LYLegionMonitorHID](https://github.com/KSLengYu/LYLegionMonitorHID)，**0.2.3**）：不依赖后台常驻软件，通过 VESA HID `0x82:0x10` 对接内核 I2C DDC `0x10`，实测 `LG ULTRAGEAR` 控制中心与系统设置滑块可用（`DisplayServicesSetBrightness(0.7469)` 将实体 DDC 从 `83/100` 调至 `62/100` 并恢复 `83/100`）；`D0` 及完整 `D3cold -> D0` 物理拔插 DP 线均可销毁并重建单个 HID 节点（读回 DDC `58/100`、`CanChangeBrightness = True`、`setReport` 均为 `attempt 1`），`corebrightnessd` 自动重连。
- **xegfx-desktop-on** 按 `1..7` 逐级步进 `debug.xegfx_stage`，每级最多重试 3 次（间隔 `1 s`），失败时输出 `debug.xegfx_results` 兜底偶发 stage `5 -> 6` 卡住。
- **legion-dgpu** 改用带标签匹配（`lh_eval_val`、`cfg_val`、`lh_nv_present`）加最多 3 次重试读取 `debug.legionhybrid_log`，消除内核 `watch RP01` 同毫秒穿插日志引发的冷启动偶发 `ABORT: LDIS clear failed (LCTL=)`。
- **LegionHybrid 0.4.2** 下的图形界面 Dock 交互式最小化动画与 `LegionZone 2.0.0` 界面均已实机通过。
- 独显 `D3cold` 唤醒硬编解码（`mickys/nvenc`）：`vtprobe` 通过，`vtencfile` 实测 `avc1` 1390 fps、`hvc1` 1146 fps、`av01`（`org.nvenc.videoencoder.av1`）1243 fps；**OBS 33.0.3** 实机录制（`1280x720` @ 30 fps）通过 `org.nvenc.videoencoder.avc`（`1697.4 kbps`、`6.666 s`、200 帧、`1,556,087 B`）、`org.nvenc.videoencoder.hevc`（`1432.9 kbps`、`6.900 s`、207 帧、`1,382,520 B`）以及 `--minimize-to-tray` 零在屏窗口模式（`1478.6 kbps`、`8.020 s`、`1,642,516 B`）出片验证，OBS 内置 `mac-videotoolbox` 仅暴露 H.264/HEVC（`av01` 由 `vtencfile` 验证）。
- 混合模式 ACPI S3 睡眠唤醒（`xeintelfbsleep=1`）：**LegionHybrid 0.4.2** 在 `WillSleep` 将独显从 `D3cold` 唤至 `D0`，在 `HasPoweredOn` 重屏蔽 `RP01` `slotctl`（`0x1029 -> 0x0000`）与共享 GSI 16（`disableInterrupt(0) -> 0x0`）、过滤 BIOS 醒后 `code=0x0` 通知、配合 `gPmGateWakeLogged` 同步 `gLastNvPmWaited` 避开 `NVRM 3.4.1` 单轮两次 `rtd3Heads()` 轮询，并改走固件 `RP01.MEJ0()` 下电（`EC0.GATY: 0x2 -> 0x0`）避免 EC 约 10 秒 SMBus 温感超时拉满风扇；`xegfx-displayd` 接入 `IORegisterForSystemPower` 并设 6 秒唤醒宽限期跳过 `count=0` 看门狗重启。三类实机场景全部通过（`WindowServer` PID `207` 存活、0 panic、0 GPU 超时）：插外屏双显 S3（内屏 `165 Hz` + 外屏 `200 Hz`）、拔外屏 `0 W D3cold` S3 -> 拔线唤醒 -> 静置 60 秒回 `0 W D3cold`（`GATY 0x2 -> 0x0`、`off_count=2`、`rtd3_state=3`、`rollbacks=0`、风扇安静、封装 `44 °C / 10 W`），以及拔外屏 S3 -> 睡眠期间插入外接 DP 线 -> 唤醒（`525 ms` `D3cold -> D0`、`on_count=3`、`2560x1440 @ 200 Hz` + `1920x1200 @ 165 Hz`、`nvaccel_iop_flip=1` `1646` 成功 / `0` 失败、`VoodooHDA` 95 字节 ELD `48000 Hz` 播放、`LegionMonitorHID` DDC 第 1 次成功）。
- **LegionHybrid 0.4.3** 启动与息屏加固：过滤 `GZFD` `code=0xe3/0xe7`（切档全程 `hpd_seq=0`，消除每 10-14 s 误踢 `hotplugKick()`）；**legion-dgpu** 改在 `PON_` 前先只读检测 `nullmoth-nv-starts`，去掉 `DLLA=1` 与 `lh rescan` 之间的盲写 `nvram -d`；**autostart-boot.sh** 在 `xegfx-auto-pending` 已为 `0` 时跳过写入，并在 Windows 热重启出现非零 GGTT `scratch` 时延后 5 s 再拉起独显；**xegfx-displayd** 检测 `IODisplayWrangler` `CurrentPowerState < 2` 时跳过息屏期 `count=0` 看门狗自重启。
- **LegionECMode 2.0.3**（[KSLengYu/LYLegionECMode](https://github.com/KSLengYu/LYLegionECMode)）EPP 中继：**xegfx-displayd** 在不改 `watchthelight` 的 [WTLLegionCpuPower](https://github.com/watchthelight-labs/WTLLegionCpuPower) 的前提下，将 `debug.legionec.target_epp` / `epp_seq`（兼容 `2.0.2` 解析 `debug.legionec.status`）转发到 `debug.legioncpu.epp`。实测安静 153、均衡 64、狂暴 32、超能 0，手动改 100 保持 3 s 未被回盖，`WTLLegionCpuPower` `passes 11 -> 18`、`miss 0`、`hpd_seq=0`。重启后确认 **2.0.3** 处于 `target_epp=153`、`epp_seq=1`、`wakes 1`。

## 已知局限与待验证项

- 外接屏 HDR10（`nvfbhdr=1`）未开启：`NVRMFB 3.4.1` 已在 `IOFBTimingRange` 通告 PQ，但 `getPixelFormats` 仍仅提供 8-bit 且 `NVRMAGDC 3.4.1` 拒绝 15/16 项 `0x711` `IOPresentment` 管线能力查询（`last_refused = 1809`），`CoreDisplay` 保持 `force8BPC = YES`、`SupportsHDRMode = False`。
- 外接 `200 Hz` RTX 5070 主屏上 Safari 退出 YouTube 全屏后，透明菜单栏左段（`x = 0..1946`）偶发残留深灰条，点桌面或触发该区域重绘即消失；关闭第三方刘海软件与临时切 `debug.nvaccel_iop_flip=0` 仍复现，内屏 Intel `XeGfx` 最多闪一下即自动清除。
- 仅支持 ACPI S3 睡眠唤醒（需 `xeintelfbsleep=1`）；不支持 S0ix 待机。
- 无线随航快速拖动窗口仍可能卡顿，尚未确认完全修复。

## 署名与许可证

- `watchthelight`（[watchthelight-labs/WTLHybridGfx](https://github.com/watchthelight-labs/WTLHybridGfx)、[watchthelight-labs/WTLLegionCpuPower](https://github.com/watchthelight-labs/WTLLegionCpuPower)）：原 `LegionHybrid` ACPI/PCI 基础实现（`BSD-2-Clause`）及 `LegionCpuPower`（`WTLLegionCpuPower`）。
- NullMoth Systems（[nullmoth/nvidia-macos-driver](https://github.com/nullmoth/nvidia-macos-driver)）：`NVRM`、`NVRMFB`、`NVAccel`、`NVRMAGDC` 与 `NVMTLDriver`（`PolyForm-Noncommercial-1.0.0`）。
- `mickys`（`mickys/nvenc`）：**patches/nvencvt_pci_class_rtd3.patch** 所修编码/解码器上游仓库（`MIT`）。
- `Game-5040`（[Game-5040/s0ix-sleep-macos](https://github.com/Game-5040/s0ix-sleep-macos)）：`CoreRCPlugin`、`DarkWake Linger Duration` 与 `NVRM_FLUSH_TIMEOUT_MS` 睡眠参数参考（`MIT`）。
- `KSLengYu`：**LegionHybrid 0.4.7** 安全护栏与 RTD3 Hook、**xegfx-displayd**、开关机守护及 **legion-dgpu**。

本仓库代码按 `BSD-2-Clause` 授权（见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)）。将 **patches/nullmoth_341_hybrid_plugin.patch** 或 **patches/hybrid_plugin_wip.patch** 合入 `plugin/` 后的插件源码与产物仍受 `PolyForm-Noncommercial-1.0.0` 约束。
