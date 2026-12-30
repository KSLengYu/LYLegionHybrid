#!/bin/bash
# LegionHybrid daemon uninstaller.
# Copyright (c) 2026 KSLengYu
# SPDX-License-Identifier: BSD-2-Clause
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo $0" >&2; exit 1; }

PURGE=0
[ "${1:-}" = "--purge" ] && PURGE=1
NO_QUIESCE=/var/run/legionhybrid-no-quiesce
trap 'rm -f "$NO_QUIESCE"' EXIT

LABELS=(
  com.kslengyu.legionhybrid.displayd
  com.kslengyu.legionhybrid.boot
  com.kslengyu.legionhybrid.shutdown
  org.local.xegfx-displayd
  org.local.xegfx-desktop
  org.local.xegfx-shutdown
)

touch "$NO_QUIESCE"
for lbl in "${LABELS[@]}"; do
  launchctl bootout "system/$lbl" 2>/dev/null || true
  rm -f "/Library/LaunchDaemons/$lbl.plist"
done
sleep 0.3
rm -f "$NO_QUIESCE"

pkill -x xegfx-displayd 2>/dev/null || true
rm -f /Library/XeGfx/desktop/xegfx-displayd \
      /Library/XeGfx/desktop/autostart-boot.sh \
      /Library/XeGfx/desktop/shutdown-quiesce.sh \
      /Library/XeGfx/desktop/rtd3-on \
      /Library/XeGfx/desktop/.blank-state \
      /usr/local/bin/legion-dgpu \
      /usr/local/bin/xegfx-desktop-on \
      /usr/local/bin/legion-sleep-tune

if [ "$PURGE" -eq 1 ]; then
  rm -rf /Library/XeGfx/desktop/runs \
         /Library/XeGfx/desktop/oled-idle-sec \
         /Library/XeGfx/desktop/clamshell-off \
         /Library/XeGfx/desktop/promotion-manual \
         /Library/XeGfx/desktop/slpc-manual \
         /Library/XeGfx/desktop/autostart-launchd.log \
         /Library/XeGfx/desktop/autostart.log \
         /Users/Shared/legion-diag \
         /Library/GPUBundles/nvmtl-allow.txt \
         /Library/GPUBundles/nvmtl-dgpu.txt
  echo "DONE: uninstalled and purged LegionHybrid state, logs, and nvmtl config."
else
  echo "DONE: uninstalled LegionHybrid daemons and CLI helpers."
  echo "Preserved config/logs (pass --purge to remove): /Library/XeGfx/desktop/{oled-idle-sec,clamshell-off,promotion-manual,slpc-manual,runs/,autostart*.log}, /Users/Shared/legion-diag, /Library/GPUBundles/nvmtl-*.txt"
fi
