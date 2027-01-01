# LYLegionHybrid

[中文](README.zh-CN.md)

Renamed from `LegionHybrid`; the kext is still `LegionHybrid.kext`.

Dual-GPU display orchestration, `RTD3` (`0 W`), and boot/shutdown daemon for Lenovo Legion Pro 5 (`16IAX10`, Arrow Lake-HX iGPU `8086:7D67` + RTX 5070 Laptop `10de:2D58`) running macOS 26.7.3 (`25G342`) in BIOS Hybrid mode.

Experimental build under ongoing optimization; some hotplug, wake, and dual-GPU switching paths are still rough around the edges. Source and build scripts only; no prebuilt `.kext` or Mach-O binaries are included.

## Repository layout

- `kext/` (`com.kslengyu.LegionHybrid`, **0.4.7**): EC `REJF(2)` / `RP01` `LDIS` guards, `PON_`/`L23D` power-on with 2.0 s `DLLA` rollback, `RP01.MEJ0()` RTD3 power-off (`EC0.GATY=0` + `DL23` + `POFF`), `GZFD` `0xe3`/`0xe7` notify filter, S3 `registerPrioritySleepWakeInterest` pre-sleep wake and post-wake `RP01` IRQ re-masking, PCI rescan, runtime AuxKC `__TEXT,__text` masked signature scan for `NVRM` + `NVRMFB` (`scantest` `7/7` in `3 ms`), `NVAccel::getClientIterator()` dummy-client filter, `nv_xnu_pm_enter` PM-gate wakeup, and `NHDA@0,1` (`10de:22eb`) 64-dword PCI/MSI/PCIe save/restore + `IOService::message()` RTD3 notifications (`0xe0004c40` / `0xe0004c41`, `nhdamsg off|on`).
- `daemon/` (`com.kslengyu.legionhybrid.*`): **xegfx-displayd.m**, **legion-dgpu**, **xegfx-desktop-on**, **sleep-tune.sh** (`/usr/local/bin/legion-sleep-tune`), **autostart-boot.sh**, **shutdown-quiesce.sh**, LaunchDaemon plists, and **install.sh** / **uninstall.sh**.
- `patches/`: **nullmoth_341_hybrid_plugin.patch** (Hybrid dual-GPU/RTD3/hotplug/`NVMTL_GPU` patch against NullMoth **v3.4.1** `plugin/`), **hybrid_plugin_wip.patch** (`WTLIntelGfx` `plugin/` patch), and **nvencvt_pci_class_rtd3.patch** (`mickys/nvenc` PCI `class-code` filter + `D3cold` wake in `rm_open()`).

## Requirements

- [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) (`v0.5` pure iGPU base for `XeGfxIntelFB`, `XeGfxAccel`, and `XeMTLDriver`).
- NullMoth **3.4.1** (recommended, with `_nvDPLibSetAdaptiveSync+4` `0x405be4: 0x41 -> 0xc3` patch and `NVMTLDriver` built with **patches/nullmoth_341_hybrid_plugin.patch**) or NullMoth `3.0` (`_nvDPLibSetAdaptiveSync` `0x403a84: 0x41 -> 0xc3`, `NVRMFB` VBlank trampoline).
- OpenCore ACPI patches converting module-level `Store` statements (`_SB.PGPI.SBRG`, `PC00.RP01.{RSTG,PWRG,WAKG}`) to `Method`s (included in the [KSLengYu/Legion5Pro-2025-Hackintosh](https://github.com/KSLengYu/Legion5Pro-2025-Hackintosh/tree/hybrid) `hybrid` branch).

## Build and install

Build **LegionHybrid.kext**:

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk bash kext/build.sh
```

Build and install **xegfx-displayd**, CLI helpers, and LaunchDaemons:

```bash
sudo bash daemon/install.sh
```

Optional S3 sleep speed and wake timeout tuning (not run by **install.sh**):

```bash
legion-sleep-tune status
sudo legion-sleep-tune apply --efi /Volumes/1401/EFI/OC/config.plist
sudo legion-sleep-tune rollback --efi /Volumes/1401/EFI/OC/config.plist
```

**legion-sleep-tune** sets `pmset -a womp 0 ttyskeepawake 0 tcpkeepalive 0 powernap 0 proximitywake 0 standby 0 hibernatemode 0` (leaving `sleep`/`displaysleep` intact), writes `DarkWake Linger Duration = 0` (`15 s -> 0 s`) and restarts `powerd`, disables `CoreRCPlugin` HDMI-CEC (`CEC.Enabled=false`, caps 30 s stall), adds `NVRM_FLUSH_TIMEOUT_MS=30000` in `nvrm610.conf`, and strips legacy `iognotifyto=` from the target `config.plist` and live NVRAM by default (leaving `IOGraphicsFamily` at its default timeout so a 3 s timeout does not cut off `WillSleep` and cause black-screen wakes; opt-in override via `IOG_NOTIFY_TO`). Backups go to `/Users/Shared/legion-diag/backup-sleep-speed-<timestamp>`.

## Observed status on test hardware

- Cold-boot dGPU bring-up (**legion-dgpu** `on`): `DLLA=1 at poll #1`, PCI `10de:2d58` enumerated at poll #4, external `2560x1440 @ 200 Hz` + internal `1920x1200 @ 165 Hz` HiDPI online.
- Headless cold-boot guard: **autostart-boot.sh** and **legion-dgpu** auto-detect `watchthelight`'s [WTLLegionCpuPower](https://github.com/watchthelight-labs/WTLLegionCpuPower) `0.4.3+` (`bind`, `hwpcheck=0`) via `cpupower_safe_bind()`, cutting boot wait to `10 s` (dGPU bring-up at `boot_age=18 s`) and skipping the `hwp` pause, while keeping the `20/23/85 s` guard and `debug.legioncpu.{hwp,hwpcheck}` pause for `<= 0.4.2`.
- Unplug to `0 W` (`D3cold`) and on-demand wake: with **LegionHybrid** `0.3.2`, unplugging the external display enters `D3cold` without restarting `WindowServer`; Metal / `OBS` wakes `10de:2d58` in `530–533 ms`, `D3cold` -> external DP hotplug (`on_count=1`) recovers `2560x1440 @ 200.0 Hz` (`nvaccel_iop_flip=1`), and live `D0` unplug/replug (`hpd_seq=4`) completes without triggering the `nvaccelfb=4` `deliverModeChange()` ABBA deadlock against `WindowServer`.
- Fast kernel iGPU path in **autostart-boot.sh** and **xegfx-displayd.m**: when `xegfx=1` brings up `stage=7`, `accelfb=1`, `iop=1`, and `iop_ok_h4 > 0` in kernel, **autostart-boot.sh** skips restarting `WindowServer`, clears `xegfx-auto-starts` via `debug.xegfx_auto_confirm=1`, pre-switches the internal display to `1920x1200 @ 165 Hz`, and skips killing Dock on stale boot wallpaper overlays during the first 40 s single-display window.
- `D3cold` PM-gate deadlock guard: tracking `gNvPmClosed` / `gNvPmWaited` in **LegionHybrid** `0.3.2` wakes `NVRM` inside `2.88 s` (`532 ms` hardware wake) when `WindowServer` or an `IOSurface` eviction enters `nv_xnu_pm_enter()` during `D3cold`, avoiding the `120 s` `watchdogd` timeout.
- `D3cold` shutdown guard: **shutdown-quiesce.sh** invokes `xegfx-displayd --wake-d0` on `SIGTERM` when `rtd3=3`, clearing the `186 s` `watchdogd` kernel shutdown stall (`37 s` full `shutdown -r now` turnaround).
- Benchmarks and stress on **v0.5**: 3-display Sidecar drag `198–199 FPS` (external) / `163.47 FPS` (internal); Geekbench 7 Metal `12,075` (Xe) / `90,524` (RTX 5070); `I-116` 45 s load `23` passes at `109 W` / `102 C` with `0` drops.
- Idle OLED 0-nit panel blanking (`debug.xeintelfb_blank=1`) verified in **xegfx-displayd** after 301 s idle (now defaults to `1200` s / 20 min; override via `xeoled_idle=<sec>` boot-arg or `/Library/XeGfx/desktop/oled-idle-sec`).
- External display 10-bit & VRR (`nvfb10bit=1 nvfbvrr=1`): verified on `LG ULTRAGEAR 2560x1440 @ 200 Hz` (`NVRM-fb: 10-bit scanout on mode changes`, `iop_flip=1`).
- RTX 5070 DP audio (HDMI untested, `10de:22eb`): online with **VoodooHDA 3.7.6** ([KSLengYu/VoodooHDA-Legion](https://github.com/KSLengYu/VoodooHDA-Legion)) + `LegionHybrid 0.4.2` (`LG ULTRAGEAR` extracted from 95-byte ELD on `nid=5`, `IOAudioStreamTerminalType = 1538` DisplayPort icon, 64-bit CoreAudio volume/mute, `nhdamsg off/on` suspend/resume passed at `48000 Hz`, `96,000` frames / `2.06 s`); physical DP unplug/replug passed in both `D0` and full `0 W D3cold -> D0` (`60 s` idle `off_count=1`, `0xe0004c40 -> 0x0`, `519 ms` wake `on_count=1`, `0xe0004c41 -> 0x0`, `VoodooHDADevice::resume`, 95-byte ELD re-read `presence=1 ELD_VALID=1`, `48000 Hz` default output and playback verified).
- External display native brightness ([KSLengYu/LYLegionMonitorHID](https://github.com/KSLengYu/LYLegionMonitorHID), **0.2.3**): Control Center and System Settings brightness slider bridges VESA HID `0x82:0x10` to kernel I2C DDC `0x10` without a user-space daemon (verified `DisplayServicesCanChangeBrightness = True`, `DisplayServicesSetBrightness(0.7469)` moved `LG ULTRAGEAR` DDC `83/100 -> 62/100 -> 83/100`); physical DP unplug/replug in both `D0` and full `D3cold -> D0` tears down and republishes a single HID nub (`CanChangeBrightness = True`, DDC `58/100`, `setReport` attempt 1) with `corebrightnessd` rebinding automatically.
- **xegfx-desktop-on** steps `debug.xegfx_stage` `1..7` with up to 3 retries (`1 s` backoff) and logs `debug.xegfx_results` on failure to handle transient boot stage `5 -> 6` races.
- **legion-dgpu** parses tagged lines (`lh_eval_val`, `cfg_val`, `lh_nv_present`) from `debug.legionhybrid_log` with up to 3 retries instead of reading only the final line, eliminating transient `ABORT: LDIS clear failed (LCTL=)` cold-boot races when kernel `watch RP01` logs interleave.
- Interactive GUI Dock window-minimize animation verified on **LegionHybrid 0.4.2** alongside `LegionZone 2.0.0`.
- Hardware video decode/encode on `D3cold` wake (`mickys/nvenc`): `vtprobe` passed and `vtencfile` measured `avc1` 1390 fps, `hvc1` 1146 fps, and `av01` (`org.nvenc.videoencoder.av1`) 1243 fps; **OBS 33.0.3** live recording (`1280x720` @ 30 fps) verified on `org.nvenc.videoencoder.avc` (`1697.4 kbps`, `6.666 s`, 200 frames, `1,556,087 B`), `org.nvenc.videoencoder.hevc` (`1432.9 kbps`, `6.900 s`, 207 frames, `1,382,520 B`), and `--minimize-to-tray` with `0` on-screen windows (`1478.6 kbps`, `8.020 s`, `1,642,516 B`), while OBS `mac-videotoolbox` exposes H.264/HEVC only (`av01` verified via `vtencfile`).
- Hybrid-mode ACPI S3 sleep/wake (`xeintelfbsleep=1`): **LegionHybrid 0.4.2** wakes `D3cold -> D0` in `WillSleep`, re-masks `RP01` `slotctl` (`0x1029 -> 0x0000`) and shared GSI 16 (`disableInterrupt(0) -> 0x0`) in `HasPoweredOn`, ignores BIOS wake `code=0x0` notifies, syncs `gLastNvPmWaited` with `gPmGateWakeLogged` across `NVRM 3.4.1`'s double `rtd3Heads()` poll, and powers off through firmware `RP01.MEJ0()` (`EC0.GATY: 0x2 -> 0x0`) so EC does not hit the ~10 s SMBus thermal fan failsafe; `xegfx-displayd` hooks `IORegisterForSystemPower` with a 6 s wake grace window to skip `count=0` watchdog restarts. Verified across 3 scenarios (`WindowServer` PID `207` preserved, 0 panics, 0 GPU timeouts): dual-display plugged-in S3 (`165 Hz` internal + `200 Hz` external), unplugged `0 W D3cold` S3 -> wake unplugged -> 60 s idle back to `0 W D3cold` (`GATY 0x2 -> 0x0`, `off_count=2`, `rtd3_state=3`, `rollbacks=0`, quiet fan, `pkg 44 C 10 W`), and unplugged S3 -> plug DP cable while asleep -> wake (`525 ms` `D3cold -> D0`, `on_count=3`, `2560x1440 @ 200 Hz` + `1920x1200 @ 165 Hz`, `nvaccel_iop_flip=1` `1646` ok / `0` fail, `VoodooHDA` 95-byte ELD `48000 Hz` playback, `LegionMonitorHID` DDC attempt 1).
- **LegionHybrid 0.4.3** boot/sleep hardening: `GZFD` `code=0xe3/0xe7` notifies are filtered (`hpd_seq=0` across mode switches, stopping 10-14 s spurious `hotplugKick()` calls); **legion-dgpu** checks `nullmoth-nv-starts` read-only before `PON_` instead of blind `nvram -d` SMM calls between `DLLA=1` and `lh rescan`; **autostart-boot.sh** skips writing `nvram xegfx-auto-pending=0` when already `0` and adds a 5 s delay when GGTT `scratch != 0` on Windows warm reboots; **xegfx-displayd** checks `IODisplayWrangler` `CurrentPowerState < 2` to skip `count=0` watchdog restarts during display sleep.
- **LegionECMode 2.0.3** ([KSLengYu/LYLegionECMode](https://github.com/KSLengYu/LYLegionECMode)) EPP relay: **xegfx-displayd** forwards `debug.legionec.target_epp` / `epp_seq` (with `debug.legionec.status` fallback on `2.0.2`) to `watchthelight`'s [WTLLegionCpuPower](https://github.com/watchthelight-labs/WTLLegionCpuPower) `debug.legioncpu.epp` without modifying `WTLLegionCpuPower`. Verified live: Quiet 153, Balanced 64, Performance 32, Extreme 0, manual 100 preserved for 3 s, `WTLLegionCpuPower` `passes 11 -> 18`, `miss 0`, `hpd_seq=0`. Post-reboot check on **2.0.3** confirmed `target_epp=153`, `epp_seq=1`, `wakes 1`.

## Known issues and limitations

- External HDR10 (`nvfbhdr=1`) stays off: `NVRMFB 3.4.1` advertises PQ in `IOFBTimingRange`, but `NVRMFB` exposes 8-bit `getPixelFormats` only and `NVRMAGDC 3.4.1` refuses 15/16 `0x711` `IOPresentment` pipeline capability queries (`last_refused = 1809`), leaving `CoreDisplay` at `force8BPC = YES` and `SupportsHDRMode = False`.
- Exiting Safari YouTube fullscreen on the external `200 Hz` RTX 5070 primary display can leave a dark-gray stale strip across the transparent macOS 26 menu bar (`x = 0..1946`) until another redraw hits that region (such as clicking the desktop); still reproduces with `debug.nvaccel_iop_flip=0` and without third-party notch apps, whereas the internal Intel `XeGfx` screen flashes once and clears.
- Only ACPI S3 sleep/wake is implemented (`xeintelfbsleep=1`); S0ix standby is unsupported.
- Fast window dragging over wireless Sidecar can still stutter and is not confirmed fixed.

## Credits and license

- `watchthelight` ([watchthelight-labs/WTLHybridGfx](https://github.com/watchthelight-labs/WTLHybridGfx), [watchthelight-labs/WTLLegionCpuPower](https://github.com/watchthelight-labs/WTLLegionCpuPower)): original `LegionHybrid` ACPI/PCI base (`BSD-2-Clause`) and `LegionCpuPower` (`WTLLegionCpuPower`).
- NullMoth Systems ([nullmoth/nvidia-macos-driver](https://github.com/nullmoth/nvidia-macos-driver)): `NVRM`, `NVRMFB`, `NVAccel`, `NVRMAGDC`, and `NVMTLDriver` (`PolyForm-Noncommercial-1.0.0`).
- `mickys` (`mickys/nvenc`): upstream encoder/decoder patched by **patches/nvencvt_pci_class_rtd3.patch** (`MIT`).
- `Game-5040` ([Game-5040/s0ix-sleep-macos](https://github.com/Game-5040/s0ix-sleep-macos)): `CoreRCPlugin`, `DarkWake Linger Duration`, and `NVRM_FLUSH_TIMEOUT_MS` sleep tuning references (`MIT`).
- `KSLengYu`: **LegionHybrid 0.4.7** guards/RTD3 hooks, **xegfx-displayd**, boot/shutdown daemons, and **legion-dgpu**.

Repository files follow `BSD-2-Clause` ([LICENSE](LICENSE) and [NOTICE](NOTICE)). Applying **patches/nullmoth_341_hybrid_plugin.patch** or **patches/hybrid_plugin_wip.patch** to `plugin/` produces plugin code governed by `PolyForm-Noncommercial-1.0.0`.
