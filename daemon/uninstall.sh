#!/bin/bash
# LegionHybrid daemon uninstaller.
# Copyright (c) 2026 KSLengYu
# SPDX-License-Identifier: BSD-2-Clause
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo $0" >&2; exit 1; }

LABELS=(
  com.kslengyu.legionhybrid.displayd
  com.kslengyu.legionhybrid.boot
  com.kslengyu.legionhybrid.shutdown
  org.local.xegfx-displayd
  org.local.xegfx-desktop
  org.local.xegfx-shutdown
)

for lbl in "${LABELS[@]}"; do
  launchctl bootout "system/$lbl" 2>/dev/null || true
  rm -f "/Library/LaunchDaemons/$lbl.plist"
done

pkill -x xegfx-displayd 2>/dev/null || true
rm -f /Library/XeGfx/desktop/xegfx-displayd \
      /Library/XeGfx/desktop/autostart-boot.sh \
      /Library/XeGfx/desktop/shutdown-quiesce.sh \
      /Library/XeGfx/desktop/rtd3-on \
      /usr/local/bin/legion-dgpu \
      /usr/local/bin/xegfx-desktop-on \
      /usr/local/bin/legion-sleep-tune

echo "DONE: uninstalled LegionHybrid daemons and CLI helpers."
