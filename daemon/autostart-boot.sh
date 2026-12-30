#!/bin/bash
# LegionHybrid boot-time display/GPU convergence script.
# Copyright (c) 2026 KSLengYu
# SPDX-License-Identifier: BSD-2-Clause
PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin
D=/Library/XeGfx/desktop
RUNS_DIR="${XEGFX_RUNS_DIR:-$D/runs}"
L=$D/autostart.log
log() { echo "$(date "+%F %T") $*" >> "$L"; }
off() { touch "$D/autostart-off"; log "autostart switched OFF: $*"; sync; exit 0; }

cpupower_safe_bind() {
  local st hc
  st=$(sysctl -n debug.legioncpu.status 2>/dev/null || echo "")
  hc=$(sysctl -n debug.legioncpu.hwpcheck 2>/dev/null || echo "1")
  case "$st" in
    *"(bind,"*) [ "${hc:-1}" = "0" ] && return 0 ;;
  esac
  return 1
}

clear_auto_pending() {
  local cur
  cur=$(nvram xegfx-auto-pending 2>/dev/null | cut -f2 || true)
  if [ -n "$cur" ] && [ "$cur" != "0" ]; then
    nvram xegfx-auto-pending=0 2>/dev/null || true
  fi
}

parse_etime_sec() {
  local raw="${1// /}"
  local days=0 rest="$raw"
  [ -n "$raw" ] || return 1
  if [[ "$raw" == *-* ]]; then
    days="${raw%%-*}"
    rest="${raw#*-}"
  fi
  [[ "$days" =~ ^[0-9]+$ ]] || return 1
  local IFS=:
  local -a parts
  read -ra parts <<< "$rest"
  local h=0 m=0 s=0
  if [ "${#parts[@]}" -eq 3 ]; then
    h="${parts[0]}"; m="${parts[1]}"; s="${parts[2]}"
  elif [ "${#parts[@]}" -eq 2 ]; then
    m="${parts[0]}"; s="${parts[1]}"
  else
    return 1
  fi
  [[ "$h" =~ ^[0-9]+$ && "$m" =~ ^[0-9]+$ && "$s" =~ ^[0-9]+$ ]] || return 1
  echo $(( 10#$days * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s ))
}

boot_age_sec() {
  local mono sec boot_sec now_sec etime
  mono=$(/usr/bin/perl -MTime::HiRes -e 'print int(Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()))' 2>/dev/null || true)
  if [[ "$mono" =~ ^[0-9]+$ ]] && [ "$mono" -gt 0 ]; then
    echo "$mono"
    return 0
  fi
  boot_sec=$(sysctl -n kern.boottime 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="sec" && $(i+1)=="=") {gsub(/[^0-9]/,"",$(i+2)); print $(i+2); exit}}')
  if [[ "$boot_sec" =~ ^[0-9]+$ ]] && [ "$boot_sec" -gt 0 ]; then
    now_sec=$(date +%s)
    echo $((now_sec - boot_sec))
    return 0
  fi
  etime=$(ps -o etime= -p 1 2>/dev/null | tr -d "[:space:]")
  if sec=$(parse_etime_sec "$etime"); then
    echo "$sec"
    return 0
  fi
  echo 0
}

mkdir -p "$D" "$RUNS_DIR"
rm -f /Library/GPUBundles/nvmtl/xe-live 2>/dev/null || true
[ -f "$L" ] && tail -400 "$L" > "$L.tmp" 2>/dev/null && mv -f "$L.tmp" "$L"
log "boot $(sysctl -n kern.boottime 2>/dev/null | sed -E 's/.*\} //')"

# Gate 1: explicit disable file
[ -e "$D/autostart-off" ] && { log "off ($D/autostart-off exists): nothing done"; exit 0; }
# Gate 2: Safe Mode
[ "$(sysctl -n kern.safeboot 2>/dev/null || echo 0)" = "1" ] && { log "Safe Mode: nothing done"; exit 0; }
# Gate 3: boot-arg opt-out
case " $(sysctl -n kern.bootargs 2>/dev/null || true) " in
  *" -xegfxnoauto "*) log "boot-arg -xegfxnoauto: nothing done"; exit 0 ;;
  *" -nvoff "*) log "boot-arg -nvoff: nothing done"; exit 0 ;;
esac
# Gate 4: only proceed when XeGfxIntelFB is actually loaded
if ! kmutil showloaded --list-only 2>/dev/null | grep -F 'org.watchthelight.XeGfxIntelFB (' > /dev/null; then
  log "XeGfxIntelFB not loaded in this boot: nothing done"; exit 0
fi
# Gate 5: crash/hang loop breaker across reboots
if [ "$(nvram xegfx-auto-pending 2>/dev/null | cut -f2)" = "1" ]; then
  nvram xegfx-auto-pending=0 2>/dev/null || true
  off "previous automatic start was never confirmed (hang, panic, or hard reset)"
fi

for _ in $(seq 1 240); do
  pgrep -x WindowServer > /dev/null && break
  sleep 0.2
done
for _ in $(seq 1 240); do
  ioreg -r -c XeGfxIntelFramebuffer -d 2 2>/dev/null | grep -F 'display0' > /dev/null && break
  sleep 0.2
done
ioreg -r -c XeGfxIntelFramebuffer -d 2 2>/dev/null | grep -F 'display0' > /dev/null || {
  log "display0 not present on XeGfxIntelFramebuffer within 48s: nothing done"
  exit 0
}

# Fast path: if xegfx=1 already armed XeGfx + XeGfxAGDC + XeGfxAccel in kernel before WindowServer started,
# confirm frames directly without restarting WindowServer or running xegfx-desktop-on.
early_ok=0
case " $(sysctl -n kern.bootargs 2>/dev/null || true) " in
  *" xegfx=1 "*)
    for _ in $(seq 1 50); do
      [ "$(sysctl -n debug.xegfx_stage 2>/dev/null || echo 0)" = "7" ] && \
      [ "$(sysctl -n debug.xegfx_accelfb 2>/dev/null || echo 0)" = "1" ] && \
      [ "$(sysctl -n debug.xegfx_iop 2>/dev/null || echo 0)" = "1" ] && break
      sleep 0.2
    done
    ;;
esac
if [ "$(sysctl -n debug.xegfx_stage 2>/dev/null || echo 0)" = "7" ] && \
   [ "$(sysctl -n debug.xegfx_accelfb 2>/dev/null || echo 0)" = "1" ] && \
   [ "$(sysctl -n debug.xegfx_iop 2>/dev/null || echo 0)" = "1" ]; then
  if [ -f /Library/GPUBundles/nvmtl-allow.txt ] && grep -q '# staging' /Library/GPUBundles/nvmtl-allow.txt 2>/dev/null; then
    printf '# rung 3: everyone; -Name denies\n-SecurityAgent\n-loginwindow\n*\n!WindowServer\n' > /Library/GPUBundles/nvmtl-allow.txt
    chmod 644 /Library/GPUBundles/nvmtl-allow.txt
    log "cleared stale staging nvmtl-allow.txt for xegfx=1 auto-accel"
  fi
  log "xegfx=1 kernel auto-accel detected (stage=7 accelfb=1 iop=1); skipping WindowServer restart"
  for _ in $(seq 1 50); do
    frames=$(sysctl -n debug.xegfx_iop_ok_h4 2>/dev/null || echo 0)
    if [ "${frames:-0}" -gt 0 ]; then
      early_ok=1
      break
    fi
    sleep 0.2
  done
fi

frames=0
latest_run=""
ws_poll=""
ws_after=""
if [ "$early_ok" = "1" ]; then
  sysctl -w debug.xegfx_auto_confirm=1 > /dev/null 2>&1 || true
  sysctl -w debug.xegfx_vm_batch=16 > /dev/null 2>&1 || true
  clear_auto_pending
  ws_poll=$(pgrep -x WindowServer | head -1 || true)
  if [ "${frames:-0}" -lt 5 ]; then
    sleep 0.3
    frames=$(sysctl -n debug.xegfx_iop_ok_h4 2>/dev/null || echo 0)
  fi
  ws_after=$(pgrep -x WindowServer | head -1 || true)
  latest_run="kernel-boot"
else
  while true; do
    boot_age=$(boot_age_sec)
    [ "${boot_age:-0}" -ge 12 ] && break
    sleep 0.5
  done

  ws_stable=""
  for _ in $(seq 1 6); do
    ws1=$(pgrep -x WindowServer | head -1 || true)
    sleep 1.5
    ws2=$(pgrep -x WindowServer | head -1 || true)
    if [ -n "$ws1" ] && [ "$ws1" = "$ws2" ]; then
      ws_stable="$ws2"
      break
    fi
  done
  if [ -z "$ws_stable" ]; then
    log "WindowServer did not stabilize across 1.5s window (boot_age=$(boot_age_sec)s): skipped"
    exit 0
  fi

  boot_age=$(boot_age_sec)
  cu=$(stat -f %Su /dev/console 2>/dev/null || echo "")
  case "$cu" in
    ""|root|_windowserver|_*) ;;
    *)
      if [ "${boot_age:-999}" -gt 120 ]; then
        log "$cu logged in at boot_age=${boot_age}s (>120s): skipped to avoid log out"
        exit 0
      fi
      log "$cu auto-logged in at boot_age=${boot_age}s (<=120s): proceeding to enable iGPU acceleration"
      ;;
  esac

  [ -x /usr/local/bin/xegfx-desktop-on ] || { log "missing /usr/local/bin/xegfx-desktop-on"; exit 0; }

  nvram xegfx-auto-pending=1 2>/dev/null || true
  log "boot_age=${boot_age}s cu=${cu:-none} ws=${ws_stable} starting /usr/local/bin/xegfx-desktop-on"
  if ! XEGFX_RUNS_DIR="$RUNS_DIR" /usr/local/bin/xegfx-desktop-on > /dev/null 2>&1; then
    clear_auto_pending
    log "xegfx-desktop-on exited non-zero; left autostart enabled for next boot"
    exit 0
  fi

  for _ in $(seq 1 180); do
    sleep 0.2
    frames=$(sysctl -n debug.xegfx_iop_ok_h4 2>/dev/null || echo 0)
    latest_run=$(ls -1dt "$RUNS_DIR"/* 2>/dev/null | head -1)
    ws_poll=$(pgrep -x WindowServer | head -1 || true)
    if [ "${frames:-0}" -gt 0 ] && [ -n "$latest_run" ] && [ -n "$ws_poll" ]; then
      break
    fi
  done
  sleep 2
  frames=$(sysctl -n debug.xegfx_iop_ok_h4 2>/dev/null || echo 0)
  ws_after=$(pgrep -x WindowServer | head -1 || true)
fi

if [ "${frames:-0}" -gt 0 ] && [ -n "$latest_run" ] && [ -n "$ws_after" ] && [ "$ws_after" = "$ws_poll" ] && \
   { [ "$latest_run" = "kernel-boot" ] || ! grep -q "CRASH LOOP" "$latest_run/guard.log" 2>/dev/null; }; then
  sysctl -w debug.xegfx_auto_confirm=1 > /dev/null 2>&1 || true
  sysctl -w debug.xegfx_vm_batch=16 > /dev/null 2>&1 || true
  clear_auto_pending
  log "confirmed: $frames frames on panel (run $(basename "$latest_run"), boot_age=$(boot_age_sec)s)"
  case " $(sysctl -n kern.bootargs 2>/dev/null || true) " in
    *" -xegfxnoflip "*) log "flip: boot-arg -xegfxnoflip, left off" ;;
    *)
      if [ -e "$D/xeflip-off" ]; then
        log "flip: $D/xeflip-off exists, left off"
      else
        ws=$(pgrep -x WindowServer | head -1 || true)
        f0=$(sysctl -n debug.xegfx_iop_fail 2>/dev/null || echo 0)
        sysctl -w debug.nvaccel_xeflip_threads=16 debug.nvaccel_xeflip_gpu_scale=1 > /dev/null 2>&1 || true
        sysctl -w debug.nvaccel_xeflip=1 > /dev/null 2>&1 || true
        g=$(sysctl -n debug.nvaccel_xeflip_ggtt 2>/dev/null || echo "")
        case "$g" in
          [1-4]" slot(s)"*)
            log "flip ON: $g"
            fl0=$(sysctl -n debug.nvaccel_xeflip_flips 2>/dev/null || echo 0)
            cp0=$(sysctl -n debug.nvaccel_xeflip_copied 2>/dev/null || echo 0)
            for _ in $(seq 1 25); do
              sleep 0.2
              ws2=$(pgrep -x WindowServer | head -1 || true)
              f1=$(sysctl -n debug.xegfx_iop_fail 2>/dev/null || echo 0)
              fl=$(sysctl -n debug.nvaccel_xeflip_flips 2>/dev/null || echo 0)
              if [ "$ws2" != "$ws" ] || [ "${f1:-0}" != "${f0:-0}" ]; then
                break
              fi
              if [ "$(( ${fl:-0} - ${fl0:-0} ))" -ge 15 ]; then
                break
              fi
            done
            ws2=$(pgrep -x WindowServer | head -1 || true)
            f1=$(sysctl -n debug.xegfx_iop_fail 2>/dev/null || echo 0)
            fl=$(sysctl -n debug.nvaccel_xeflip_flips 2>/dev/null || echo 0)
            cp=$(sysctl -n debug.nvaccel_xeflip_copied 2>/dev/null || echo 0)
            if [ "$ws2" != "$ws" ] || [ "${f1:-0}" != "${f0:-0}" ]; then
              sysctl -w debug.nvaccel_xeflip=0 > /dev/null 2>&1 || true
              touch "$D/xeflip-off"
              log "flip switched OFF: WS $ws -> ${ws2:-none}, fail ${f0:-?} -> ${f1:-?}"
            else
              log "flip confirmed: $fl flipped ($(( ${cp:-0} - ${cp0:-0} )) copied)"
            fi
            ;;
          *)
            sysctl -w debug.nvaccel_xeflip=0 > /dev/null 2>&1 || true
            log "flip: no slot placed ($g), left off"
            ;;
        esac
      fi
      ;;
  esac
  if [ ! -e "$D/hybrid-auto-off" ] && [ -x /usr/local/bin/legion-dgpu ]; then
    edgp=$(sysctl -n debug.legionhybrid_edgp 2>/dev/null || echo "")
    boot_age=$(boot_age_sec)
    if cpupower_safe_bind; then
      target_age=10
      log "hybrid: LegionCpuPower bind mode active (hwpcheck=0), fast target_age=10s"
    elif [ "$edgp" = "1" ]; then
      target_age=23
      [ "${boot_age:-0}" -ge 50 ] && target_age=85
    else
      # No external display (EDGP=0/unknown): enter headless mode around ~20s uptime
      # (still avoid the ~60-66s LegionCpuPower hwpcheck window if boot already crossed 50s).
      target_age=20
      [ "${boot_age:-0}" -ge 50 ] && target_age=85
    fi
    ggtt_now="${g:-$(sysctl -n debug.nvaccel_xeflip_ggtt 2>/dev/null || echo "")}"
    warm_scratch=0
    case "$ggtt_now" in
      *"; scratch 0;"*|"") ;;
      *"; scratch "*) warm_scratch=1 ;;
    esac
    if [ "$warm_scratch" = "1" ]; then
      min_warm=$(( ${boot_age:-0} + 5 ))
      [ "$min_warm" -gt "$target_age" ] && target_age="$min_warm"
      log "hybrid: non-zero GGTT scratch (warm reboot); deferring legion-dgpu on to boot_age=${target_age}s"
    fi
    while [ "$(boot_age_sec)" -lt "$target_age" ]; do
      sleep 1
    done
    boot_age=$(boot_age_sec)
    if [ "$edgp" = "1" ]; then
      log "hybrid: external display detected (EDGP=1) at boot_age=${boot_age}s, enabling RTX 5070 (legion-dgpu on)"
    else
      log "hybrid: headless mode (EDGP=${edgp:-?}) at boot_age=${boot_age}s, enabling RTX 5070 (legion-dgpu on)"
    fi
    if /usr/local/bin/legion-dgpu on >> "$L" 2>&1; then
      for _ in $(seq 1 15); do
        hl=$(sysctl -n debug.nvaccel_headless 2>/dev/null || echo 1)
        marks=$(sysctl -n debug.nvaccel_surface_gpu_marks 2>/dev/null || echo 0)
        [ "$hl" = "1" ] || [ "${marks:-0}" -gt 0 ] && break
        sleep 0.2
      done
      hl=$(sysctl -n debug.nvaccel_headless 2>/dev/null || echo 1)
      marks=$(sysctl -n debug.nvaccel_surface_gpu_marks 2>/dev/null || echo 0)
      cu_now=$(stat -f %Su /dev/console 2>/dev/null || echo "")
      case "$cu_now" in
        ""|root|_windowserver|_*)
          if [ "$hl" = "0" ] && [ "${marks:-0}" -eq 0 ]; then
            log "hybrid: external display at loginwindow has marks=0 (null compositor); refreshing WindowServer once"
            sysctl -w debug.nvaccel_xeflip=0 debug.nvaccel_iop_flip=0 >/dev/null 2>&1 || true
            nvram xeintelfb-starts=%00 2>/dev/null || true
            launchctl kickstart -k system/com.apple.WindowServer >/dev/null 2>&1 || killall -9 WindowServer 2>/dev/null || true
            killall -9 loginwindow SecurityAgent 2>/dev/null || true
            for _ in $(seq 1 20); do
              sleep 1
              m2=$(sysctl -n debug.nvaccel_surface_gpu_marks 2>/dev/null || echo 0)
              [ "${m2:-0}" -gt 0 ] && break
            done
            sleep 2
            [ ! -e "$D/xeflip-off" ] && sysctl -w debug.nvaccel_xeflip=1 >/dev/null 2>&1 || true
            sysctl -w debug.nvaccel_iop_flip=1 >/dev/null 2>&1 || true
            log "hybrid: loginwindow WindowServer refresh done (marks=$(sysctl -n debug.nvaccel_surface_gpu_marks 2>/dev/null || echo 0))"
          fi
          ;;
      esac
    else
      log "hybrid: legion-dgpu on failed (staying on iGPU)"
    fi
  fi
else
  clear_auto_pending
  off "unconfirmed after 30s+5s (frames=${frames:-0}, ws=${ws_poll:-none}->${ws_after:-none}, run=${latest_run:-none})"
fi
sync
