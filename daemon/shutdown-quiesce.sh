#!/bin/bash
# LegionHybrid pre-shutdown GPU quiesce script.
# Copyright (c) 2026 KSLengYu
# SPDX-License-Identifier: BSD-2-Clause
PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin
LOG=/Users/Shared/legion-diag/shutdown-trace.log
NO_QUIESCE=/var/run/legionhybrid-no-quiesce
mkdir -p "$(dirname "$LOG")"
if [ -L "$LOG" ]; then rm -f "$LOG"; fi
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG" 2>/dev/null || echo 0)" -gt 600 ]; then
  LTMP="$(mktemp "$(dirname "$LOG")/.shutdown-trace.XXXXXX")"
  tail -n 400 "$LOG" > "$LTMP" && mv -f "$LTMP" "$LOG" || rm -f "$LTMP"
fi

SLP=""
log() {
  [ -L "$LOG" ] && return 0
  echo "$(date '+%F %T') [pid=$$] $*" >> "$LOG"
}

on_shutdown() {
  [ -n "$SLP" ] && kill "$SLP" 2>/dev/null || true
  if [ -f "$NO_QUIESCE" ]; then
    rm -f "$NO_QUIESCE"
    log "SIGTERM skipped (installer/uninstaller reload)"
    exit 0
  fi
  local xf0 if0 xfh0 xfi0 ifh0 xf1 if1 xfh1 xfi1 ifh1 rtd3_0 rtd3_1
  xf0=$(sysctl -n debug.nvaccel_xeflip 2>/dev/null || echo -1)
  if0=$(sysctl -n debug.nvaccel_iop_flip 2>/dev/null || echo -1)
  xfh0=$(sysctl -n debug.nvaccel_xeflip_homes 2>/dev/null || echo 0)
  xfi0=$(sysctl -n debug.nvaccel_xeflip_idle_homes 2>/dev/null || echo 0)
  ifh0=$(sysctl -n debug.nvaccel_iop_flip_home 2>/dev/null || echo 0)
  rtd3_0=$(sysctl -n debug.legionhybrid_rtd3_state 2>/dev/null || echo -1)
  log "SIGTERM-START xeflip=$xf0 iop_flip=$if0 xf_homes=$xfh0 xf_idle=$xfi0 iop_home=$ifh0 rtd3=$rtd3_0"

  # 1. Disarm zero-copy scanout on both Intel eDP and NVIDIA DP/HDMI and accelerate xeflip slot release to 100ms
  sysctl -w debug.nvaccel_iop_flip=0 debug.nvaccel_xeflip_idle_ms=100 debug.nvaccel_xeflip_gpu_scale=0 debug.nvaccel_xeflip=0 >/dev/null 2>&1 || true
  nvram xeintelfb-starts=%00 >/dev/null 2>&1 || true
  nvram xegfx-auto-starts=%00 >/dev/null 2>&1 || true

  # 2. If dGPU is sleeping in RTD3 D3cold (LDIS=1/POFF), wake it to D0 before kernel teardown touches PCIe/NVRM
  if [ "$rtd3_0" = "3" ] && [ -x /Library/XeGfx/desktop/xegfx-displayd ]; then
    /Library/XeGfx/desktop/xegfx-displayd --wake-d0 >/dev/null 2>&1 || true
  fi

  # 3. Terminate SIGTERM-deaf helper processes that otherwise trigger 20s launchd ExitTimeOut shutdownStalls
  pkill -9 -f "mediaremote-adapter\.pl|MediaRemoteAdapterTestClient|SafeEjectGPUService" 2>/dev/null || true

  # 4. Give xfIdle (100ms) and WindowServer one VBlank window (~250ms) to home both scanouts and unpin GGTT/BAR1 surfaces
  sleep 0.25

  xf1=$(sysctl -n debug.nvaccel_xeflip 2>/dev/null || echo -1)
  if1=$(sysctl -n debug.nvaccel_iop_flip 2>/dev/null || echo -1)
  xfh1=$(sysctl -n debug.nvaccel_xeflip_homes 2>/dev/null || echo 0)
  xfi1=$(sysctl -n debug.nvaccel_xeflip_idle_homes 2>/dev/null || echo 0)
  ifh1=$(sysctl -n debug.nvaccel_iop_flip_home 2>/dev/null || echo 0)
  rtd3_1=$(sysctl -n debug.legionhybrid_rtd3_state 2>/dev/null || echo -1)
  log "SIGTERM-DONE  xeflip=$xf1 iop_flip=$if1 xf_homes=$xfh1 xf_idle=$xfi1 iop_home=$ifh1 rtd3=$rtd3_1"
  sync
  exit 0
}

trap on_shutdown TERM INT
if [ "$(sysctl -n debug.nvaccel_xeflip 2>/dev/null || echo 0)" = "1" ]; then
  sysctl -w debug.nvaccel_xeflip_idle_ms=1000 >/dev/null 2>&1 || true
fi
log "DAEMON-ARMED boot=$(sysctl -n kern.boottime 2>/dev/null | tr -d '\n') xeflip=$(sysctl -n debug.nvaccel_xeflip 2>/dev/null || echo 0) iop_flip=$(sysctl -n debug.nvaccel_iop_flip 2>/dev/null || echo 0)"

while :; do
  sleep 86400 &
  SLP=$!
  wait "$SLP" 2>/dev/null || true
  SLP=""
done
