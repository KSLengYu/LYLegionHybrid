#!/bin/bash
# LegionHybrid S3 sleep speed & wake stability tuning tool.
# Copyright (c) 2026 KSLengYu
# SPDX-License-Identifier: BSD-2-Clause
#
# Usage:
#   legion-sleep-tune status
#   sudo legion-sleep-tune apply [--efi /Volumes/1401/EFI/OC/config.plist]
#   sudo legion-sleep-tune rollback [--efi /Volumes/1401/EFI/OC/config.plist]
#
# Environment:
#   EFI_CFG=<path>       Optional OpenCore config.plist path to patch (same as --efi).
#   IOG_NOTIFY_TO=<sec>  Optional IOGraphicsFamily gIOGNotifyTO override in seconds (unset by default; strips legacy iognotifyto=).
set -euo pipefail

PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin

CORERC_FF="/Library/Preferences/FeatureFlags/Domain/CoreRCPlugin.plist"
PM_PLIST="/Library/Preferences/com.apple.PowerManagement.plist"
NVRM_CONF="/Library/GPUBundles/nvmtl/nvrm610.conf"
BACKUP_ROOT="/Users/Shared/legion-diag"
BOOT_ARGS_GUID="7C436110-AB2A-4BBB-A880-FE41995C9F82"
IOG_TO="${IOG_NOTIFY_TO:-}"
EFI_CFG="${EFI_CFG:-}"

die() { echo "ERROR: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "Run with sudo: sudo $0 $*"; }

CMD="status"
if [ $# -gt 0 ]; then
  CMD="$1"
  shift
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --efi)
      [ $# -ge 2 ] || die "--efi requires a config.plist path"
      EFI_CFG="$2"
      shift 2
      ;;
    --efi=*)
      EFI_CFG="${1#--efi=}"
      shift
      ;;
    *)
      die "Unknown argument: $1"
      ;;
  esac
done

if [ -n "$IOG_TO" ]; then
  case "$IOG_TO" in
    *[!0-9]*|0) die "IOG_NOTIFY_TO must be a positive integer (got: $IOG_TO)" ;;
  esac
fi

read_pm_linger() {
  python3 - "$PM_PLIST" <<'PY'
import os, plistlib, sys
p = sys.argv[1]
if not os.path.exists(p):
    print("missing")
    raise SystemExit(0)
with open(p, "rb") as f:
    c = plistlib.load(f)
val = c.get("SystemPowerSettings", {}).get("DarkWake Linger Duration", None)
print("default(15s)" if val is None else val)
PY
}

read_corerc_status() {
  python3 - "$CORERC_FF" <<'PY'
import os, plistlib, sys
p = sys.argv[1]
if not os.path.exists(p):
    print("not set (system default: FeatureComplete)")
    raise SystemExit(0)
with open(p, "rb") as f:
    c = plistlib.load(f)
en = c.get("CEC", {}).get("Enabled", None)
print(f"CEC.Enabled={en} ({p})")
PY
}

read_nvrm_timeout() {
  if [ ! -f "$NVRM_CONF" ]; then
    echo "missing ($NVRM_CONF)"
    return 0
  fi
  local line
  line="$(grep -E '^NVRM_FLUSH_TIMEOUT_MS=' "$NVRM_CONF" 2>/dev/null | tail -n 1 || true)"
  if [ -n "$line" ]; then
    echo "$line"
  else
    echo "default(5000ms)"
  fi
}

read_boot_args_iog() {
  local raw tok
  raw="$(nvram "${BOOT_ARGS_GUID}:boot-args" 2>/dev/null | sed "s/^${BOOT_ARGS_GUID}:boot-args[[:space:]]*//" || true)"
  if [ -z "$raw" ]; then
    echo "unset"
    return 0
  fi
  tok="$(printf '%s\n' $raw | grep -E '^iognotifyto=' | tail -n 1 || true)"
  echo "${tok:-default(90s)}"
}

check_efi_boot_args() {
  local cfg="$1"
  python3 - "$cfg" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    c = plistlib.load(f)
ba = c.get("NVRAM", {}).get("Add", {}).get("7C436110-AB2A-4BBB-A880-FE41995C9F82", {}).get("boot-args", "")
toks = [t for t in ba.split() if t.startswith("iognotifyto=")]
print(toks[-1] if toks else "default(90s)")
PY
}

update_efi_boot_args() {
  local cfg="$1"
  local action="$2"
  local val="${3:-}"
  python3 - "$cfg" "$action" "$val" <<'PY'
import plistlib, re, sys

cfg, action, val = sys.argv[1], sys.argv[2], sys.argv[3]
with open(cfg, "r", encoding="utf-8", newline="") as f:
    text = f.read()

# Find the NVRAM -> Add -> 7C436110-AB2A-4BBB-A880-FE41995C9F82 dict so we only touch the right boot-args.
guid = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
guid_pat = re.compile(r"<key>" + re.escape(guid) + r"</key>\s*<dict>")
# Match the occurrence under NVRAM -> Add and bound search to that exact <dict>...</dict> block.
def find_dict_end(s, start):
    depth = 1
    for m in re.finditer(r"<dict\s*>|</dict\s*>", s[start:]):
        if m.group(0).startswith("</"):
            depth -= 1
            if depth == 0:
                return start + m.start()
        else:
            depth += 1
    raise SystemExit("unterminated <dict> block")

nvram_m = re.search(r"<key>NVRAM</key>\s*<dict>", text)
if not nvram_m:
    raise SystemExit("NVRAM dict not found")
nvram_end = find_dict_end(text, nvram_m.end())
add_m = re.search(r"<key>Add</key>\s*<dict>", text[nvram_m.end():nvram_end])
if not add_m:
    raise SystemExit("NVRAM Add dict not found")
add_start = nvram_m.end() + add_m.end()
add_end = find_dict_end(text, add_start)
guid_m = guid_pat.search(text, add_start, add_end)
if not guid_m:
    raise SystemExit(f"GUID {guid} dict not found under NVRAM Add")
guid_dict_end = find_dict_end(text, guid_m.end())

ba_pat = re.compile(r"(<key>boot-args</key>\s*<string>)([^<]*)(</string>)")
ba_m = ba_pat.search(text, guid_m.end(), guid_dict_end)
if not ba_m:
    raise SystemExit("boot-args string not found under NVRAM Add")

orig_args = ba_m.group(2)
tokens = [t for t in orig_args.split() if not t.startswith("iognotifyto=")]
if action == "set":
    tokens.append(f"iognotifyto={val}")
new_args = " ".join(tokens)

if new_args == orig_args:
    print("unchanged")
    raise SystemExit(0)

new_text = text[:ba_m.start(2)] + new_args + text[ba_m.end(2):]
with open(cfg, "w", encoding="utf-8", newline="") as f:
    f.write(new_text)

with open(cfg, "rb") as f:
    c = plistlib.load(f)
parsed = c["NVRAM"]["Add"][guid]["boot-args"]
if parsed != new_args:
    raise SystemExit(f"parsed mismatch: {parsed!r} != {new_args!r}")
print(f"updated: {new_args}")
PY
}

update_nvram_boot_args() {
  local action="$1"
  local val="${2:-}"
  local raw new_args
  raw="$(nvram "${BOOT_ARGS_GUID}:boot-args" 2>/dev/null | sed "s/^${BOOT_ARGS_GUID}:boot-args[[:space:]]*//" || true)"
  if [ -z "$raw" ]; then
    echo "nvram boot-args unset (skipped)"
    return 0
  fi
  new_args="$(python3 - "$raw" "$action" "$val" <<'PY'
import sys
raw, action, val = sys.argv[1], sys.argv[2], sys.argv[3]
tokens = [t for t in raw.split() if not t.startswith("iognotifyto=")]
if action == "set":
    tokens.append(f"iognotifyto={val}")
print(" ".join(tokens))
PY
)"
  if [ "$new_args" = "$raw" ]; then
    echo "nvram boot-args unchanged"
    return 0
  fi
  if nvram "${BOOT_ARGS_GUID}:boot-args=${new_args}" 2>/dev/null; then
    echo "nvram boot-args updated"
  else
    local after
    after="$(nvram "${BOOT_ARGS_GUID}:boot-args" 2>/dev/null | sed "s/^${BOOT_ARGS_GUID}:boot-args[[:space:]]*//" || true)"
    if [ "$after" = "$new_args" ]; then
      echo "nvram boot-args updated in memory (flash sync skipped; config.plist applies on next boot)"
    else
      echo "nvram boot-args write skipped (DisableVariableWrite; config.plist applies on next boot)"
    fi
  fi
}

write_corerc_ff() {
  mkdir -p "$(dirname "$CORERC_FF")"
  chmod 755 "$(dirname "$CORERC_FF")"
  chown root:wheel "$(dirname "$CORERC_FF")"
  cat > "$CORERC_FF" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CEC</key>
	<dict>
		<key>Enabled</key>
		<false/>
	</dict>
</dict>
</plist>
PLIST
  chmod 644 "$CORERC_FF"
  chown root:wheel "$CORERC_FF"
  plutil -lint "$CORERC_FF" >/dev/null
}

update_pm_linger() {
  local action="$1"
  [ -f "$PM_PLIST" ] || die "$PM_PLIST not found"
  python3 - "$PM_PLIST" "$action" <<'PY'
import plistlib, sys
p, action = sys.argv[1], sys.argv[2]
with open(p, "rb") as f:
    c = plistlib.load(f)
sps = c.setdefault("SystemPowerSettings", {})
if action == "set":
    sps["DarkWake Linger Duration"] = 0
else:
    sps.pop("DarkWake Linger Duration", None)
with open(p, "wb") as f:
    plistlib.dump(c, f)
PY
  plutil -lint "$PM_PLIST" >/dev/null
  killall powerd >/dev/null 2>&1 || true
  sleep 1
}

update_nvrm_conf() {
  local action="$1"
  if [ ! -f "$NVRM_CONF" ]; then
    echo "nvrm610.conf not found (skipped)"
    return 0
  fi
  python3 - "$NVRM_CONF" "$action" <<'PY'
import sys
p, action = sys.argv[1], sys.argv[2]
with open(p, "r", encoding="utf-8") as f:
    orig_lines = f.read().splitlines()

lines = [l for l in orig_lines if not l.strip().startswith("NVRM_FLUSH_TIMEOUT_MS=")]
if action == "set":
    entry = "NVRM_FLUSH_TIMEOUT_MS=30000"
    end_marker = "# --- end my settings ---"
    if end_marker in lines:
        idx = lines.index(end_marker)
        lines.insert(idx, entry)
    else:
        lines.append(entry)

new_text = "\n".join(lines) + "\n"
with open(p, "w", encoding="utf-8") as f:
    f.write(new_text)
PY
}

cmd_status() {
  echo "=== legion-sleep-tune status ==="
  echo "DarkWake Linger : $(read_pm_linger)"
  echo "CoreRCPlugin    : $(read_corerc_status)"
  echo "NVRM timeout    : $(read_nvrm_timeout)"
  echo "NVRAM iogto     : $(read_boot_args_iog)"
  local check_efi="$EFI_CFG"
  if [ -z "$check_efi" ] && [ -f "/Volumes/1401/EFI/OC/config.plist" ]; then
    check_efi="/Volumes/1401/EFI/OC/config.plist"
  fi
  if [ -n "$check_efi" ] && [ -f "$check_efi" ]; then
    echo "EFI iogto       : $(check_efi_boot_args "$check_efi") ($check_efi)"
  fi
  echo "pmset custom    :"
  pmset -g custom | grep -E '^(Battery Power|AC Power):|[[:space:]](womp|ttyskeepawake|tcpkeepalive|powernap|proximitywake|standby|hibernatemode|sleep)[[:space:]]' || true
}

cmd_apply() {
  need_root apply
  local ts bk
  ts="$(date +%Y%m%d-%H%M%S)"
  bk="${BACKUP_ROOT}/backup-sleep-speed-${ts}"
  mkdir -p "$bk"

  [ -f "$PM_PLIST" ] && cp -p "$PM_PLIST" "$bk/com.apple.PowerManagement.plist" || true
  [ -f "$CORERC_FF" ] && cp -p "$CORERC_FF" "$bk/CoreRCPlugin.plist" || true
  [ -f "$NVRM_CONF" ] && cp -p "$NVRM_CONF" "$bk/nvrm610.conf" || true
  pmset -g custom > "$bk/pmset-custom.txt" 2>/dev/null || true
  nvram "${BOOT_ARGS_GUID}:boot-args" > "$bk/nvram-boot-args.txt" 2>/dev/null || true
  if [ -n "$EFI_CFG" ]; then
    [ -f "$EFI_CFG" ] || die "EFI config not found: $EFI_CFG"
    cp -p "$EFI_CFG" "$bk/config.plist"
  fi

  # 1. Run pmset FIRST so powerd does not overwrite DarkWake Linger Duration later.
  pmset -a womp 0 ttyskeepawake 0 tcpkeepalive 0 powernap 0 proximitywake 0 standby 0 hibernatemode 0

  # 2. Set DarkWake Linger Duration = 0 and restart powerd, then verify persistence.
  update_pm_linger set
  local linger_after
  linger_after="$(read_pm_linger)"
  [ "$linger_after" = "0" ] || die "DarkWake Linger Duration did not persist after powerd restart (got: $linger_after)"

  # 3. Disable CoreRCPlugin HDMI-CEC FeatureFlag (takes full effect after reboot).
  write_corerc_ff

  # 4. Guard against 5000 ms WindowServer flush timeout on large VRAM wake.
  update_nvrm_conf set

  # 5. Update EFI config.plist if requested, with plutil validation and rollback on error.
  if [ -n "$EFI_CFG" ]; then
    if [ -n "$IOG_TO" ]; then
      if ! update_efi_boot_args "$EFI_CFG" set "$IOG_TO" || ! plutil -lint "$EFI_CFG" >/dev/null; then
        cp -p "$bk/config.plist" "$EFI_CFG"
        die "Failed to update or validate $EFI_CFG (restored from backup)"
      fi
    else
      if ! update_efi_boot_args "$EFI_CFG" delete || ! plutil -lint "$EFI_CFG" >/dev/null; then
        cp -p "$bk/config.plist" "$EFI_CFG"
        die "Failed to strip iognotifyto from $EFI_CFG (restored from backup)"
      fi
    fi
  fi

  # 6. Sync live NVRAM boot-args (takes effect on next boot).
  if [ -n "$IOG_TO" ]; then
    update_nvram_boot_args set "$IOG_TO"
  else
    update_nvram_boot_args delete
  fi

  echo "=== applied ==="
  echo "Backup dir      : $bk"
  cmd_status
  echo "Note            : CoreRCPlugin.plist and boot-args changes take full effect after reboot."
}

cmd_rollback() {
  need_root rollback
  rm -f "$CORERC_FF"
  update_pm_linger delete
  update_nvrm_conf delete
  if [ -n "$EFI_CFG" ] && [ -f "$EFI_CFG" ]; then
    local bk_tmp
    bk_tmp="$(mktemp /tmp/oc-rollback.XXXXXX)"
    cp -p "$EFI_CFG" "$bk_tmp"
    if ! update_efi_boot_args "$EFI_CFG" delete || ! plutil -lint "$EFI_CFG" >/dev/null; then
      cp -p "$bk_tmp" "$EFI_CFG"
      rm -f "$bk_tmp"
      die "Failed to strip iognotifyto from $EFI_CFG (restored)"
    fi
    rm -f "$bk_tmp"
  fi
  update_nvram_boot_args delete

  echo "=== rolled back ==="
  cmd_status
  local latest_bk
  latest_bk="$(ls -dt "${BACKUP_ROOT}"/backup-sleep-speed-* 2>/dev/null | head -n 1 || true)"
  if [ -n "$latest_bk" ]; then
    echo "Backup ref      : $latest_bk (check pmset-custom.txt to restore womp/ttyskeepawake manually)"
  fi
}

case "$CMD" in
  status) cmd_status ;;
  apply) cmd_apply ;;
  rollback) cmd_rollback ;;
  *) die "Usage: $0 status | apply [--efi <config.plist>] | rollback [--efi <config.plist>]" ;;
esac
