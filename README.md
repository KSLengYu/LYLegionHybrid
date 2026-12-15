# LegionHybrid

[中文](README.zh-CN.md)

Dual-GPU display orchestration, `RTD3` (`0 W`), and boot/shutdown daemon for Lenovo Legion Pro 5 (`16IAX10`, Arrow Lake-HX iGPU `8086:7D67` + RTX 5070 Laptop `10de:2D58`) running macOS 26.7.3 (`25G342`) in BIOS Hybrid mode.

Experimental build under ongoing optimization; some hotplug, wake, and dual-GPU switching paths are still rough around the edges. Source and build scripts only; no prebuilt `.kext` or Mach-O binaries are included.

## Repository layout

- `kext/` (`com.kslengyu.LegionHybrid`, **0.4.0**): EC `REJF(2)` / `RP01` `LDIS` guards, `PON_`/`L23D` power-on with 2.0 s `DLLA` rollback, PCI rescan, and dual-version `RTD3` runtime hooks (`NVRM` + `NVRMFB` layout tables supporting NullMoth **3.4.1** and **3.0**, `NVAccel::getClientIterator()` dummy-client filter, and `nv_xnu_pm_enter` PM-gate wakeup) for `nvrtd3=1`.
- `daemon/` (`com.kslengyu.legionhybrid.*`): **xegfx-displayd.m**, **legion-dgpu**, **xegfx-desktop-on**, **autostart-boot.sh**, **shutdown-quiesce.sh**, LaunchDaemon plists, and **install.sh** / **uninstall.sh**.
- `patches/`: **nullmoth_341_hybrid_plugin.patch** (Hybrid dual-GPU/RTD3/hotplug/`NVMTL_GPU` patch against NullMoth **v3.4.1** `plugin/`), **hybrid_plugin_wip.patch** (`WTLIntelGfx` `plugin/` patch), and **nvencvt_pci_class_rtd3.patch** (`mickys/nvenc` PCI `class-code` filter + `D3cold` wake in `rm_open()`).

## Requirements

- [WTLIntelGfx](https://github.com/KSLengYu/WTLIntelGfx) (`v0.5` pure iGPU base for `XeGfxIntelFB`, `XeGfxAccel`, and `XeMTLDriver`).
- NullMoth **3.4.1** (recommended, with `_nvDPLibSetAdaptiveSync+4` `0x405be4: 0x41 -> 0xc3` patch and `NVMTLDriver` built with **patches/nullmoth_341_hybrid_plugin.patch**) or NullMoth `3.0` (`_nvDPLibSetAdaptiveSync` `0x403a84: 0x41 -> 0xc3`, `NVRMFB` VBlank trampoline).
- OpenCore ACPI patches converting module-level `Store` statements (`_SB.PGPI.SBRG`, `PC00.RP01.{RSTG,PWRG,WAKG}`) to `Method`s.

## Build and install

Build **LegionHybrid.kext**:

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk bash kext/build.sh
```

Build and install **xegfx-displayd**, CLI helpers, and LaunchDaemons:

```bash
sudo bash daemon/install.sh
```

## Observed status on test hardware

- Cold-boot dGPU bring-up (**legion-dgpu** `on`): `DLLA=1 at poll #1`, PCI `10de:2d58` enumerated at poll #4, external `2560x1440 @ 200 Hz` + internal `1920x1200 @ 165 Hz` HiDPI online.
- Headless cold-boot guard: waiting `boot_age >= 85` s in **autostart-boot.sh** and zeroing `debug.legioncpu.{hwp,hwpcheck}` around dGPU bring-up clears the `66 s` `LegionCpuPower` `mp_rv_action (19/20)` boot race and settles into `D3cold` at `171.8 s`.
- Unplug to `0 W` (`D3cold`) and on-demand wake: with **LegionHybrid** `0.3.2`, unplugging the external display enters `D3cold` without restarting `WindowServer`; Metal / `OBS` wakes `10de:2d58` in `530–533 ms`, `D3cold` -> external DP hotplug (`on_count=1`) recovers `2560x1440 @ 200.0 Hz` (`nvaccel_iop_flip=1`), and live `D0` unplug/replug (`hpd_seq=4`) completes without triggering the `nvaccelfb=4` `deliverModeChange()` ABBA deadlock against `WindowServer`.
- Fast kernel iGPU path in **autostart-boot.sh** and **xegfx-displayd.m**: when `xegfx=1` brings up `stage=7`, `accelfb=1`, `iop=1`, and `iop_ok_h4 > 0` in kernel, **autostart-boot.sh** skips restarting `WindowServer`, clears `xegfx-auto-starts` via `debug.xegfx_auto_confirm=1`, pre-switches the internal display to `1920x1200 @ 165 Hz`, and skips killing Dock on stale boot wallpaper overlays during the first 40 s single-display window.
- `D3cold` PM-gate deadlock guard: tracking `gNvPmClosed` / `gNvPmWaited` in **LegionHybrid** `0.3.2` wakes `NVRM` inside `2.88 s` (`532 ms` hardware wake) when `WindowServer` or an `IOSurface` eviction enters `nv_xnu_pm_enter()` during `D3cold`, avoiding the `120 s` `watchdogd` timeout.
- `D3cold` shutdown guard: **shutdown-quiesce.sh** invokes `xegfx-displayd --wake-d0` on `SIGTERM` when `rtd3=3`, clearing the `186 s` `watchdogd` kernel shutdown stall (`37 s` full `shutdown -r now` turnaround).
- Benchmarks and stress on **v0.5**: 3-display Sidecar drag `198–199 FPS` (external) / `163.47 FPS` (internal); Geekbench 7 Metal `12,075` (Xe) / `90,524` (RTX 5070); `I-116` 45 s load `23` passes at `109 W` / `102 C` with `0` drops.
- Idle OLED 0-nit panel blanking (`debug.xeintelfb_blank=1`) verified in **xegfx-displayd** after 301 s idle (now defaults to `1200` s / 20 min; override via `xeoled_idle=<sec>` boot-arg or `/Library/XeGfx/desktop/oled-idle-sec`).

## Known issues and limitations

- **patches/nvencvt_pci_class_rtd3.patch** is verified against `mickys/nvenc` (`2aabcab`) (`OBS` registers `org.nvenc.videoencoder.{avc,hevc}` cleanly on wake from `D3cold`), though live recording output and window-minimize stair-stepping/hide behavior remain unconfirmed on the final build.
- No DP/HDMI audio on RTX 5070 (`10de:22eb`), no system S3/S0ix sleep/wake (`pmset sleep 0`), and external 10-bit/HDR/VRR remain disabled.

## Credits and license

- `watchthelight` ([watchthelight-labs/WTLHybridGfx](https://github.com/watchthelight-labs/WTLHybridGfx)): original `LegionHybrid` ACPI/PCI base (`BSD-2-Clause`).
- `mickys` (`mickys/nvenc`): upstream encoder/decoder patched by **patches/nvencvt_pci_class_rtd3.patch** (`MIT`).
- `KSLengYu`: **LegionHybrid 0.4.0** guards/RTD3 hooks, **xegfx-displayd**, boot/shutdown daemons, and **legion-dgpu**.

Repository files follow `BSD-2-Clause` ([LICENSE](LICENSE) and [NOTICE](NOTICE)). Applying **patches/nullmoth_341_hybrid_plugin.patch** or **patches/hybrid_plugin_wip.patch** to `plugin/` produces plugin code governed by `PolyForm-Noncommercial-1.0.0`.
