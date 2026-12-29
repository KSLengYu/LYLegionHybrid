#!/bin/bash
# LegionHybrid daemon installer.
# Copyright (c) 2026 KSLengYu
# SPDX-License-Identifier: BSD-2-Clause
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo $0" >&2; exit 1; }

D="$(cd "$(dirname "$0")" && pwd)"
OLD_LABELS=(
  org.local.xegfx-displayd
  org.local.xegfx-desktop
  org.local.xegfx-shutdown
)
NEW_LABELS=(
  com.kslengyu.legionhybrid.displayd
  com.kslengyu.legionhybrid.boot
  com.kslengyu.legionhybrid.shutdown
)

echo "==> 1. Unloading legacy and existing LaunchDaemons..."
for lbl in "${OLD_LABELS[@]}" "${NEW_LABELS[@]}"; do
  launchctl bootout "system/$lbl" 2>/dev/null || true
  rm -f "/Library/LaunchDaemons/$lbl.plist"
done
pkill -x xegfx-displayd 2>/dev/null || true

echo "==> 2. Building xegfx-displayd..."
TMPBIN="$(mktemp /tmp/xegfx-displayd.XXXXXX)"
trap 'rm -f "$TMPBIN"' EXIT
clang -O2 -fobjc-arc "$D/xegfx-displayd.m" \
  -framework Foundation -framework CoreGraphics -framework IOKit \
  -o "$TMPBIN"

echo "==> 3. Installing binaries, scripts, and LaunchDaemons..."
mkdir -p /Library/XeGfx/desktop /usr/local/bin /Library/GPUBundles
install -m 755 -o root -g wheel "$TMPBIN" /Library/XeGfx/desktop/xegfx-displayd
install -m 755 -o root -g wheel "$D/autostart-boot.sh" /Library/XeGfx/desktop/autostart-boot.sh
install -m 755 -o root -g wheel "$D/shutdown-quiesce.sh" /Library/XeGfx/desktop/shutdown-quiesce.sh
install -m 755 -o root -g wheel "$D/legion-dgpu" /usr/local/bin/legion-dgpu
install -m 755 -o root -g wheel "$D/xegfx-desktop-on" /usr/local/bin/xegfx-desktop-on
install -m 755 -o root -g wheel "$D/sleep-tune.sh" /usr/local/bin/legion-sleep-tune

if [ ! -f /Library/GPUBundles/nvmtl-allow.txt ]; then
  cat > /Library/GPUBundles/nvmtl-allow.txt <<'EOF'
# rung 3: everyone; -Name denies
-SecurityAgent
-loginwindow
*
!WindowServer
EOF
  chmod 644 /Library/GPUBundles/nvmtl-allow.txt
fi

if [ ! -f /Library/GPUBundles/nvmtl-dgpu.txt ]; then
  cat > /Library/GPUBundles/nvmtl-dgpu.txt <<'EOF'
# Apps routed to dGPU when headless offload is active
Blender
Final Cut Pro
DaVinci Resolve
OBS
Geekbench 7
EOF
  chmod 644 /Library/GPUBundles/nvmtl-dgpu.txt
fi

for lbl in "${NEW_LABELS[@]}"; do
  install -m 644 -o root -g wheel "$D/launchd/$lbl.plist" "/Library/LaunchDaemons/$lbl.plist"
  launchctl bootstrap system "/Library/LaunchDaemons/$lbl.plist"
done

echo "DONE: installed com.kslengyu.legionhybrid daemons."
