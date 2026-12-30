#!/bin/bash
# Build script for LegionHybrid.kext.
# Copyright (c) 2026 KSLengYu
# SPDX-License-Identifier: BSD-2-Clause
set -euo pipefail
R=$(cd "$(dirname "$0")" && pwd)
if [ -z "${SDKROOT:-}" ]; then
  if [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk ]; then
    SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk
  elif [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk ]; then
    SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk
  else
    SDK=$(xcrun --sdk macosx --show-sdk-path)
  fi
else
  SDK="$SDKROOT"
fi
K="$SDK/System/Library/Frameworks/Kernel.framework/Headers"
OUT=${LEGIONHYBRID_OUT:-$R/../build}
B="$OUT/LegionHybrid.kext/Contents"
mkdir -p "$B/MacOS" "$OUT/obj"
xcrun clang++ -arch x86_64 -mmacosx-version-min=11.0 -fapple-kext -mkernel -nostdinc -isysroot "$SDK" -I"$K" \
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT -std=c++17 -fno-rtti -fno-exceptions -fno-builtin \
  -fno-common -O2 -Wall -Werror -fstack-protector-strong -Wno-unused-parameter -Wno-deprecated-declarations -Wno-inconsistent-missing-override \
  -Wno-overloaded-virtual -g -c "$R/legionhybrid.cpp" -o "$OUT/obj/legionhybrid.o"
xcrun clang++ -arch x86_64 -mmacosx-version-min=11.0 -fapple-kext -nostdlib -Xlinker -kext -lkmodc++ -lkmod -lcc_kext \
  "$OUT/obj/legionhybrid.o" -o "$B/MacOS/LegionHybrid"
cp "$R/Info.plist" "$B/Info.plist"
codesign -s - -f "$OUT/LegionHybrid.kext"
VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$R/Info.plist" 2>/dev/null || echo 0.4.7)
echo "LegionHybrid $VER $(stat -f %z "$B/MacOS/LegionHybrid") B -> $OUT/LegionHybrid.kext"
