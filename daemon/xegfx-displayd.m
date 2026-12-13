/*
 * xegfx-displayd.m — Unified Hybrid Desktop Display & OLED Manager for WTLIntelGfx
 * Copyright (c) 2026 KSLengYu
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Responsibilities:
 *   1. Multi-Display & Sidecar Mode Guard: preserves physical display resolution & high refresh
 *      rate (e.g. Internal OLED 1920x1200@165Hz HiDPI + External 2560x1440@200Hz) when virtual
 *      displays (Sidecar / AirPlay / CGVirtualDisplay) attach in extended mode.
 *   2. Live External Display Hotplug: monitors NVRMDisplay "connected-displays", disarming
 *      debug.nvaccel_iop_flip on unplug and auto-arming zero-copy flip on hot-plug.
 *   3. Clamshell & Idle OLED 0-Nit Protection: monitors IOPMrootDomain AppleClamshellState and
 *      HIDIdleTime (respecting PreventUserIdleDisplaySleep assertions) to blank the internal
 *      OLED panel via debug.xeintelfb_blank=1 without tearing down the eDP link.
 *
 * Build:
 *   clang -O2 -fobjc-arc tools/hybrid/xegfx-displayd.m \
 *     -framework Foundation -framework CoreGraphics -framework IOKit \
 *     -o xegfx-displayd
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOMessage.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <dlfcn.h>
#include <signal.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <math.h>
#include <notify.h>

static const char *kLogPath        = "/Users/Shared/legion-diag/xegfx-displayd.log";
static const char *kIdleCfgPath    = "/Library/XeGfx/desktop/oled-idle-sec";
static const char *kClamshellOff   = "/Library/XeGfx/desktop/clamshell-off";
static const char *kRtd3OnPath     = "/Library/XeGfx/desktop/rtd3-on";
static const char *kSidecarFlag    = "/tmp/xegfx-sidecar-on";

typedef struct {
    CGDirectDisplayID displayID;
    uint32_t vendor;
    uint32_t model;
    bool isBuiltin;
    size_t width;
    size_t height;
    size_t pixelWidth;
    size_t pixelHeight;
    double refreshRate;
    bool valid;
} SavedMode;

static SavedMode g_saved[8];
static bool g_blanked_by_daemon = false;
static bool g_saved_xeflip_on_blank = false;
static bool g_clamshell_disabled = false;
static CGDirectDisplayID g_clamshell_builtin_id = 0;
static pid_t g_ws_pid = 0;
static int g_cg_fail_streak = 0;
static char **g_orig_argv = NULL;
static double g_idle_offset = -1.0;
static int  g_last_ext_connected = -1;
static int64_t g_last_iop_ok = 0;
static int64_t g_arm_check_fail_base = -1;
static bool g_prev_virtual_present = false;
static CFAbsoluteTime g_last_topo_change = 0.0;
static CFAbsoluteTime g_virtual_left_at = 0.0;
static bool g_pending_avc_cleanup = false;
static int g_last_hpd_seq = -1;
static io_connect_t g_rtd3_wake_conn = IO_OBJECT_NULL;
static CFAbsoluteTime g_rtd3_wake_started = 0.0;
static CFAbsoluteTime g_rtd3_wake_until = 0.0;
static bool g_rtd3_fbprobed = false;
static CFAbsoluteTime g_wedged_since = 0.0;
static CFAbsoluteTime g_last_recover_at = 0.0;
static uint32_t g_last_phys_sig = 0;
static uid_t g_last_gui_uid = (uid_t)-1;
static uint64_t g_wall_sig = 0;
static bool g_wall_dirty = false;
static bool g_wall_dirty_dock = true;
static bool g_wall_boot_done = false;
static bool g_boot_preswitched = false;
static bool g_desktop_ready_seen = false;
static CFAbsoluteTime g_wall_dirty_since = 0.0;
static CFAbsoluteTime g_wall_overlay_since = 0.0;
static CFAbsoluteTime g_last_wall_heal = 0.0;
static int g_wall_heal_attempts = 0;
static dispatch_source_t g_timer = nil;
static uint64_t g_timer_ms = 1500;
static CFAbsoluteTime g_burst_until = 0.0;
static bool g_event_kick_queued = false;
static IONotificationPortRef g_notify_port = NULL;
static io_object_t g_res_interest = IO_OBJECT_NULL;
static io_iterator_t g_nvfb_pub_it = IO_OBJECT_NULL;
static io_iterator_t g_nvfb_term_it = IO_OBJECT_NULL;
static io_iterator_t g_disp_pub_it = IO_OBJECT_NULL;
static io_iterator_t g_disp_term_it = IO_OBJECT_NULL;

static void dlog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void dlog(const char *fmt, ...) {
    mkdir("/Users/Shared/legion-diag", 0755);
    FILE *f = fopen(kLogPath, "a");
    if (!f) return;
    time_t now = time(NULL);
    struct tm tm;
    char ts[32] = "";
    if (localtime_r(&now, &tm)) strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm);
    fprintf(f, "%s [pid=%d] ", ts, (int)getpid());
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

static void trim_log_once(void) {
    NSString *s = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:kLogPath]
                                            encoding:NSUTF8StringEncoding error:nil];
    if (!s) return;
    NSArray<NSString *> *lines = [s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    if (lines.count <= 500) return;
    NSArray<NSString *> *tail = [lines subarrayWithRange:NSMakeRange(lines.count - 350, 350)];
    [[tail componentsJoinedByString:@"\n"] writeToFile:[NSString stringWithUTF8String:kLogPath]
                                            atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static int sys_get_int(const char *name, int defVal) {
    int v = defVal;
    size_t sz = sizeof(v);
    if (sysctlbyname(name, &v, &sz, NULL, 0) != 0) return defVal;
    return v;
}

static int64_t sys_get_i64(const char *name, int64_t defVal) {
    int64_t v = defVal;
    size_t sz = sizeof(v);
    if (sysctlbyname(name, &v, &sz, NULL, 0) != 0) return defVal;
    return v;
}

static bool sys_set_int(const char *name, int val) {
    return sysctlbyname(name, NULL, NULL, &val, sizeof(val)) == 0;
}

static bool sys_set_str(const char *name, const char *val) {
    return val && sysctlbyname(name, NULL, NULL, (void *)val, strlen(val)) == 0;
}

static long boot_age_sec(void) {
    struct timeval tv = {0, 0};
    size_t sz = sizeof(tv);
    int mib[2] = {CTL_KERN, KERN_BOOTTIME};
    if (sysctl(mib, 2, &tv, &sz, NULL, 0) == 0 && tv.tv_sec > 0) {
        time_t now = time(NULL);
        if (now > tv.tv_sec) return (long)(now - tv.tv_sec);
    }
    return 999;
}

static pid_t find_proc_pid(const char *comm, uid_t uid_filter) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t sz = 0;
    if (sysctl(mib, 3, NULL, &sz, NULL, 0) != 0 || sz == 0) return 0;
    sz += sz / 4;
    struct kinfo_proc *kp = (struct kinfo_proc *)malloc(sz);
    if (!kp) return 0;
    pid_t found = 0;
    if (sysctl(mib, 3, kp, &sz, NULL, 0) == 0) {
        size_t n = sz / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < n; i++) {
            if (kp[i].kp_proc.p_pid <= 0) continue;
            if (uid_filter != (uid_t)-1 && kp[i].kp_eproc.e_ucred.cr_uid != uid_filter) continue;
            if (strncmp(kp[i].kp_proc.p_comm, comm, MAXCOMLEN) == 0) {
                found = kp[i].kp_proc.p_pid;
                break;
            }
        }
    }
    free(kp);
    return found;
}

static pid_t find_windowserver_pid(void) {
    return find_proc_pid("WindowServer", (uid_t)-1);
}

static bool gui_shell_ready(uid_t uid) {
    return find_proc_pid("Dock", uid) > 0 && find_proc_pid("WallpaperAgent", uid) > 0;
}

static bool nv_fb_has_child_class(io_service_t fb, const char *className) {
    bool found = false;
    io_iterator_t cit = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(fb, kIOServicePlane, &cit) == KERN_SUCCESS) {
        for (io_service_t ch; (ch = IOIteratorNext(cit)); IOObjectRelease(ch)) {
            if (!found && IOObjectConformsTo(ch, className)) found = true;
        }
        IOObjectRelease(cit);
    }
    return found;
}

static bool nv_fb_is_wedged(io_service_t fb) {
    bool wedged = false;
    CFTypeRef cfg = IORegistryEntryCreateCFProperty(fb, CFSTR("IOFBConfig"), kCFAllocatorDefault, 0);
    if (cfg) {
        if (CFGetTypeID(cfg) == CFDictionaryGetTypeID() &&
            CFDictionaryGetValue((CFDictionaryRef)cfg, CFSTR("IOFB0Hz")) == kCFBooleanTrue) {
            wedged = true;
        }
        CFRelease(cfg);
    }
    if (!wedged) {
        CFTypeRef rm = IORegistryEntryCreateCFProperty(fb, CFSTR("NVRMRefreshModesAdded"), kCFAllocatorDefault, 0);
        if (rm) {
            int v = -1;
            if (CFGetTypeID(rm) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)rm, kCFNumberIntType, &v);
            CFRelease(rm);
            if (v == 0) wedged = true;
        }
    }
    return wedged;
}

static bool nv_has_external_display(void) {
    io_iterator_t fbit = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("NVRMNVDAFramebuffer"), &fbit) == KERN_SUCCESS) {
        bool anyFb = false, active = false;
        for (io_service_t fb; (fb = IOIteratorNext(fbit)); IOObjectRelease(fb)) {
            anyFb = true;
            if (nv_fb_has_child_class(fb, "IODisplayConnect") &&
                (nv_fb_has_child_class(fb, "IOFramebufferSharedUserClient") ||
                 nv_fb_has_child_class(fb, "IOFramebufferUserClient")) &&
                !nv_fb_is_wedged(fb)) {
                active = true;
            }
        }
        IOObjectRelease(fbit);
        if (active) return true;
        if (anyFb) return false;
    }

    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("NVRMDisplay"), &it) != KERN_SUCCESS)
        return false;
    bool online = false;
    for (io_service_t nub; (nub = IOIteratorNext(it)); IOObjectRelease(nub)) {
        CFTypeRef cd = IORegistryEntryCreateCFProperty(nub, CFSTR("connected-displays"), kCFAllocatorDefault, 0);
        if (cd) {
            int mask = 0;
            if (CFGetTypeID(cd) == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)cd, kCFNumberIntType, &mask);
            CFRelease(cd);
            if (mask != 0) {
                online = true;
                IOObjectRelease(nub);
                break;
            }
        }
    }
    IOObjectRelease(it);
    return online;
}

static bool nv_has_wedged_external_fb(void) {
    io_iterator_t fbit = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("NVRMNVDAFramebuffer"), &fbit) == KERN_SUCCESS) {
        bool wedged = false;
        for (io_service_t fb; (fb = IOIteratorNext(fbit)); IOObjectRelease(fb)) {
            if (nv_fb_has_child_class(fb, "IODisplayConnect") && nv_fb_is_wedged(fb)) {
                wedged = true;
                break;
            }
        }
        IOObjectRelease(fbit);
        return wedged;
    }
    return false;
}

static bool ioreg_has_physical_display(uint32_t vendor, uint32_t model) {
    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &it) != KERN_SUCCESS)
        return false;
    bool found = false;
    for (io_service_t conn; (conn = IOIteratorNext(it)) && !found; IOObjectRelease(conn)) {
        io_iterator_t cit = IO_OBJECT_NULL;
        if (IORegistryEntryGetChildIterator(conn, kIOServicePlane, &cit) == KERN_SUCCESS) {
            for (io_service_t disp; (disp = IOIteratorNext(cit)); IOObjectRelease(disp)) {
                CFTypeRef vRef = IORegistryEntryCreateCFProperty(disp, CFSTR("DisplayVendorID"), kCFAllocatorDefault, 0);
                CFTypeRef pRef = IORegistryEntryCreateCFProperty(disp, CFSTR("DisplayProductID"), kCFAllocatorDefault, 0);
                uint32_t v = 0, p = 0;
                if (vRef && CFGetTypeID(vRef) == CFNumberGetTypeID())
                    CFNumberGetValue((CFNumberRef)vRef, kCFNumberSInt32Type, &v);
                if (pRef && CFGetTypeID(pRef) == CFNumberGetTypeID())
                    CFNumberGetValue((CFNumberRef)pRef, kCFNumberSInt32Type, &p);
                if (vRef) CFRelease(vRef);
                if (pRef) CFRelease(pRef);
                if (v == vendor && p == model) {
                    found = true;
                    IOObjectRelease(disp);
                    break;
                }
            }
            IOObjectRelease(cit);
        }
    }
    IOObjectRelease(it);
    return found;
}

static bool is_virtual_display(CGDirectDisplayID d) {
    if (CGDisplayIsBuiltin(d)) return false;
    uint32_t vendor = CGDisplayVendorNumber(d);
    uint32_t model  = CGDisplayModelNumber(d);
    if (vendor == 0x6161706cu && model == 0x69506164u) return true; /* 'aapl' / 'iPad' Sidecar */
    return !ioreg_has_physical_display(vendor, model);
}

static SavedMode *find_or_alloc_saved(CGDirectDisplayID d, uint32_t vendor, uint32_t model, bool builtin) {
    for (int i = 0; i < 8; i++) {
        if (g_saved[i].valid && g_saved[i].isBuiltin == builtin &&
            g_saved[i].vendor == vendor && g_saved[i].model == model) {
            g_saved[i].displayID = d;
            return &g_saved[i];
        }
    }
    for (int i = 0; i < 8; i++) {
        if (!g_saved[i].valid) {
            memset(&g_saved[i], 0, sizeof(g_saved[i]));
            g_saved[i].displayID = d;
            g_saved[i].vendor = vendor;
            g_saved[i].model = model;
            g_saved[i].isBuiltin = builtin;
            g_saved[i].valid = true;
            return &g_saved[i];
        }
    }
    return NULL;
}

static CGDisplayModeRef copy_best_matching_mode(CGDirectDisplayID d, size_t wantW, size_t wantH,
                                                size_t wantPW, size_t wantPH, double wantHz) {
    NSDictionary *opts = @{ (id)kCGDisplayShowDuplicateLowResolutionModes: @YES };
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(d, (__bridge CFDictionaryRef)opts);
    if (!modes) return NULL;
    CFIndex cnt = CFArrayGetCount(modes);
    CGDisplayModeRef best = NULL;
    double bestScore = -1e9;
    for (CFIndex i = 0; i < cnt; i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (!CGDisplayModeIsUsableForDesktopGUI(m)) continue;
        uint32_t ioFlags = CGDisplayModeGetIOFlags(m);
        if (ioFlags & 0x00000040u /* kDisplayModeInterlacedFlag */) continue;
        size_t w  = CGDisplayModeGetWidth(m);
        size_t h  = CGDisplayModeGetHeight(m);
        size_t pw = CGDisplayModeGetPixelWidth(m);
        size_t ph = CGDisplayModeGetPixelHeight(m);
        double hz = CGDisplayModeGetRefreshRate(m);
        if (w != wantW || h != wantH) continue;
        if (wantPW > 0 && pw != wantPW) continue;
        if (wantPH > 0 && ph != wantPH) continue;
        double score = (wantHz > 0.0) ? -fabs(hz - wantHz) : hz;
        if (score > bestScore) {
            bestScore = score;
            best = m;
        }
    }
    if (best) CFRetain(best);
    CFRelease(modes);
    return best;
}

static double max_refresh_for_resolution(CGDirectDisplayID d, size_t w, size_t h, size_t pw, size_t ph) {
    NSDictionary *opts = @{ (id)kCGDisplayShowDuplicateLowResolutionModes: @YES };
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(d, (__bridge CFDictionaryRef)opts);
    if (!modes) return 60.0;
    CFIndex cnt = CFArrayGetCount(modes);
    double maxHz = 0.0;
    for (CFIndex i = 0; i < cnt; i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (!CGDisplayModeIsUsableForDesktopGUI(m)) continue;
        if (CGDisplayModeGetIOFlags(m) & 0x00000040u) continue;
        if (CGDisplayModeGetWidth(m) == w && CGDisplayModeGetHeight(m) == h &&
            CGDisplayModeGetPixelWidth(m) == pw && CGDisplayModeGetPixelHeight(m) == ph) {
            double hz = CGDisplayModeGetRefreshRate(m);
            if (hz > maxHz) maxHz = hz;
        }
    }
    CFRelease(modes);
    return maxHz > 0.0 ? maxHz : 60.0;
}

static uid_t console_gui_uid(void) {
    struct stat st;
    if (stat("/dev/console", &st) == 0 && st.st_uid >= 500) {
        return st.st_uid;
    }
    return 0;
}

typedef CGError (*CGSConfigureDisplayEnabledFn)(CGDisplayConfigRef, CGDirectDisplayID, bool);

static int run_set_enabled_subcommand(int argc, const char *argv[]) {
    if (argc < 4) return 1;
    unsigned int did = 0;
    int en = 1;
    if (sscanf(argv[2], "%u", &did) != 1 || did == 0) return 1;
    en = (atoi(argv[3]) != 0) ? 1 : 0;

    CGSConfigureDisplayEnabledFn fn = (CGSConfigureDisplayEnabledFn)dlsym(RTLD_DEFAULT, "CGSConfigureDisplayEnabled");
    if (!fn) {
        dlog("set-enabled(uid=%u): CGSConfigureDisplayEnabled symbol unavailable", (unsigned)getuid());
        return 2;
    }
    CGDisplayConfigRef cfg = NULL;
    CGError err = CGBeginDisplayConfiguration(&cfg);
    if (err != kCGErrorSuccess || !cfg) {
        dlog("set-enabled(uid=%u): CGBeginDisplayConfiguration failed (%d)", (unsigned)getuid(), (int)err);
        return 3;
    }
    err = fn(cfg, (CGDirectDisplayID)did, en != 0);
    if (err != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(cfg);
        dlog("set-enabled(uid=%u): CGSConfigureDisplayEnabled(0x%x, %d) failed (%d)",
             (unsigned)getuid(), did, en, (int)err);
        return 4;
    }
    /* Session-scoped only so reboot/power-loss can never persist an offline internal panel */
    err = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
    if (err != kCGErrorSuccess) {
        dlog("set-enabled(uid=%u): CGCompleteDisplayConfiguration(0x%x, %d) failed (%d)",
             (unsigned)getuid(), did, en, (int)err);
        return 5;
    }
    dlog("set-enabled(uid=%u): display 0x%x enabled=%d committed for session", (unsigned)getuid(), did, en);
    return 0;
}

static bool invoke_set_display_enabled(CGDirectDisplayID did, bool enable) {
    if (did == 0) return false;
    uid_t cuid = console_gui_uid();
    char cmd[256];
    if (cuid >= 500) {
        snprintf(cmd, sizeof(cmd),
                 "/bin/launchctl asuser %u /Library/XeGfx/desktop/xegfx-displayd --set-enabled %u %d",
                 (unsigned)cuid, (unsigned)did, enable ? 1 : 0);
    } else {
        snprintf(cmd, sizeof(cmd),
                 "/Library/XeGfx/desktop/xegfx-displayd --set-enabled %u %d",
                 (unsigned)did, enable ? 1 : 0);
    }
    int rc = system(cmd);
    return (rc == 0);
}

static void refresh_wallpapers_ex(const char *reason, bool includeDock) {
    uid_t cuid = console_gui_uid();
    if (cuid < 500) return;
    char dockCmd[64] = "";
    if (includeDock) {
        /* Dock can ignore SIGTERM for ~15s right after login while holding a stale layer-2006 1280x800 Wallpaper overlay. */
        snprintf(dockCmd, sizeof(dockCmd), "; /usr/bin/pkill -KILL -u %u -x Dock >/dev/null 2>&1", (unsigned)cuid);
    }
    char cmd[448];
    snprintf(cmd, sizeof(cmd),
             "/usr/bin/pkill -KILL -u %u -x WallpaperImageExtension >/dev/null 2>&1; "
             "/usr/bin/pkill -KILL -u %u -x WallpaperAerialsExtension >/dev/null 2>&1; "
             "/usr/bin/pkill -KILL -u %u -x WallpaperAgent >/dev/null 2>&1%s",
             (unsigned)cuid, (unsigned)cuid, (unsigned)cuid, dockCmd);
    system(cmd);
    dlog("wallpaper: refreshed %s (%s, uid=%u)",
         includeDock ? "Dock/WallpaperAgent" : "WallpaperAgent", reason, (unsigned)cuid);
}

static bool builtin_still_in_boot_fallback(const CGDirectDisplayID *ids, uint32_t count) {
    if (count != 1 || !CGDisplayIsBuiltin(ids[0]) || boot_age_sec() >= 26) return false;
    CGRect b = CGDisplayBounds(ids[0]);
    return (b.size.width <= 1280.0 && b.size.height <= 800.0);
}

static bool dock_has_stale_wallpaper_window(uid_t uid, const CGDirectDisplayID *ids, uint32_t count, CFAbsoluteTime now) {
    pid_t dockPid = find_proc_pid("Dock", uid);
    if (dockPid <= 0) { g_wall_overlay_since = 0.0; return false; }
    CFArrayRef arr = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!arr) return false;
    NSArray *wins = (__bridge NSArray *)arr;
    bool stale = false;
    bool sawFullOverlay = false;
    for (id item in wins) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *w = (NSDictionary *)item;
        NSNumber *pidNum = w[(id)kCGWindowOwnerPID];
        if (!pidNum || pidNum.intValue != dockPid) continue;
        NSString *name = w[(id)kCGWindowName];
        if (![name isKindOfClass:[NSString class]] || ![name hasPrefix:@"Wallpaper"]) continue;
        int layer = [w[(id)kCGWindowLayer] intValue];
        CGRect wb = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &wb)) continue;
        bool matchedDisplay = false;
        for (uint32_t i = 0; i < count; i++) {
            if (is_virtual_display(ids[i])) continue;
            CGRect db = CGDisplayBounds(ids[i]);
            if (fabs(wb.size.width - db.size.width) <= 4.0 &&
                fabs(wb.size.height - db.size.height) <= 4.0) {
                matchedDisplay = true;
                break;
            }
        }
        if (!matchedDisplay) {
            dlog("wallpaper: detected mismatched Dock %s bounds (%.0fx%.0f, layer=%d)",
                 name.UTF8String, wb.size.width, wb.size.height, layer);
            stale = true;
            break;
        }
        double alpha = w[(id)kCGWindowAlpha] ? [w[(id)kCGWindowAlpha] doubleValue] : 1.0;
        if (layer >= 100 && alpha > 0.01) {
            if (g_boot_preswitched && count == 1 && boot_age_sec() < 40) {
                /* Dock #1 populates wallpaper before _addFavoriteApps() runs (~5-14s on early boot).
                 * Killing Dock while it owns matching 1920x1200 bounds causes Dock #2 to show a blank
                 * desktop until tile loading finishes; let Dock #1 drain its runloop and lower 2006. */
                continue;
            }
            sawFullOverlay = true;
            if (g_wall_overlay_since == 0.0) g_wall_overlay_since = now;
            if ((now - g_wall_overlay_since) >= 2.0) {
                dlog("wallpaper: detected stuck Dock %s overlay (layer=%d alpha=%.2f bounds=%.0fx%.0f for %.1fs)",
                     name.UTF8String, layer, alpha, wb.size.width, wb.size.height, now - g_wall_overlay_since);
                stale = true;
                break;
            }
        }
    }
    if (!sawFullOverlay && !stale) g_wall_overlay_since = 0.0;
    CFRelease(arr);
    return stale;
}

static void refresh_dock_wallpapers(const char *reason) {
    refresh_wallpapers_ex(reason, true);
}

static void save_wall_env(bool reset) {
    if (reset) {
        unsetenv("XEGFX_WALL_SIG");
        unsetenv("XEGFX_WALL_DIRTY");
        unsetenv("XEGFX_WALL_DOCK");
        unsetenv("XEGFX_WALL_BOOT");
        unsetenv("XEGFX_BOOT_PRESWITCHED");
        unsetenv("XEGFX_DESKTOP_READY_SEEN");
        return;
    }
    char buf[32];
    snprintf(buf, sizeof(buf), "%llx", (unsigned long long)g_wall_sig);
    setenv("XEGFX_WALL_SIG", buf, 1);
    setenv("XEGFX_WALL_DIRTY", g_wall_dirty ? "1" : "0", 1);
    setenv("XEGFX_WALL_DOCK", g_wall_dirty_dock ? "1" : "0", 1);
    setenv("XEGFX_WALL_BOOT", g_wall_boot_done ? "1" : "0", 1);
    setenv("XEGFX_BOOT_PRESWITCHED", g_boot_preswitched ? "1" : "0", 1);
    setenv("XEGFX_DESKTOP_READY_SEEN", g_desktop_ready_seen ? "1" : "0", 1);
}

static void load_wall_env(void) {
    const char *s = getenv("XEGFX_WALL_SIG");
    if (s && *s) g_wall_sig = strtoull(s, NULL, 16);
    const char *d = getenv("XEGFX_WALL_DIRTY");
    if (d && d[0] == '1') {
        g_wall_dirty = true;
        g_wall_dirty_since = CFAbsoluteTimeGetCurrent();
    }
    const char *k = getenv("XEGFX_WALL_DOCK");
    if (k && k[0] == '0') g_wall_dirty_dock = false;
    const char *b = getenv("XEGFX_WALL_BOOT");
    if (b && b[0] == '1') g_wall_boot_done = true;
    const char *p = getenv("XEGFX_BOOT_PRESWITCHED");
    if (p && p[0] == '1') g_boot_preswitched = true;
    const char *r = getenv("XEGFX_DESKTOP_READY_SEEN");
    if (r && r[0] == '1') g_desktop_ready_seen = true;
}

__attribute__((noreturn))
static void reexec_daemon(bool resetWall) {
    if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
        IOServiceClose(g_rtd3_wake_conn);
        g_rtd3_wake_conn = IO_OBJECT_NULL;
    }
    save_wall_env(resetWall);
    execv("/Library/XeGfx/desktop/xegfx-displayd", g_orig_argv);
    execv(g_orig_argv[0], g_orig_argv);
    _exit(1);
}

static uint64_t compute_phys_geo_sig(const CGDirectDisplayID *ids, uint32_t count, bool *outReady) {
    uint64_t h = 14695981039346656037ULL;
    bool ready = true;
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = ids[i];
        if (is_virtual_display(d)) continue;
        CGDisplayModeRef m = CGDisplayCopyDisplayMode(d);
        if (!m) {
            ready = false;
            continue;
        }
        CGRect b = CGDisplayBounds(d);
        uint64_t vals[8] = {
            (uint64_t)d,
            (uint64_t)(CGDisplayIsMain(d) ? 1 : 0),
            (uint64_t)(int64_t)llround(b.origin.x),
            (uint64_t)(int64_t)llround(b.origin.y),
            (uint64_t)(int64_t)llround(b.size.width),
            (uint64_t)(int64_t)llround(b.size.height),
            (uint64_t)CGDisplayModeGetPixelWidth(m),
            (uint64_t)CGDisplayModeGetPixelHeight(m),
        };
        CFRelease(m);
        for (int k = 0; k < 8; k++) {
            h ^= vals[k];
            h *= 1099511628211ULL;
        }
    }
    if (outReady) *outReady = ready;
    return h;
}

static CGDirectDisplayID find_builtin_display_id(void) {
    CGDirectDisplayID ids[12];
    uint32_t cnt = 0;
    if (CGGetOnlineDisplayList(12, ids, &cnt) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < cnt; i++) {
            if (CGDisplayIsBuiltin(ids[i])) return ids[i];
        }
    }
    for (int i = 0; i < 8; i++) {
        if (g_saved[i].valid && g_saved[i].isBuiltin && g_saved[i].displayID != 0)
            return g_saved[i].displayID;
    }
    return 0;
}

static int run_apply_subcommand(int argc, const char *argv[]) {
    CGDisplayConfigRef cfg = NULL;
    CGError err = CGBeginDisplayConfiguration(&cfg);
    if (err != kCGErrorSuccess || !cfg) {
        dlog("apply-helper(uid=%u): CGBeginDisplayConfiguration failed (%d)", (unsigned)getuid(), (int)err);
        return 1;
    }
    bool changed = false;
    for (int i = 2; i < argc; i++) {
        unsigned int did = 0;
        unsigned long w = 0, h = 0, pw = 0, ph = 0;
        double hz = 0.0;
        if (sscanf(argv[i], "%u:%lu:%lu:%lu:%lu:%lf", &did, &w, &h, &pw, &ph, &hz) == 6 && did != 0) {
            CGDisplayModeRef target = copy_best_matching_mode((CGDirectDisplayID)did, w, h, pw, ph, hz);
            if (target) {
                CGConfigureDisplayWithDisplayMode(cfg, (CGDirectDisplayID)did, target, NULL);
                changed = true;
                CFRelease(target);
            }
        }
    }
    if (!changed) {
        CGCancelDisplayConfiguration(cfg);
        return 0;
    }
    err = CGCompleteDisplayConfiguration(cfg, kCGConfigurePermanently);
    if (err != kCGErrorSuccess) {
        dlog("apply-helper(uid=%u): CGCompleteDisplayConfiguration failed (%d)", (unsigned)getuid(), (int)err);
        return 2;
    }
    dlog("apply-helper(uid=%u): permanent mode restore committed", (unsigned)getuid());
    return 0;
}

static void set_timer_interval(uint64_t ms);

/* True once XeGfxAccel has completed at least one IOP frame on head 4 (safe to leave 1280x800 boot aperture). */
static bool xegfx_iop_is_live(void) {
    if (sys_get_int("debug.xegfx_iop", 0) != 1) return false;
    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPCIDevice"), &it) != KERN_SUCCESS || !it)
        return false;
    bool live = false;
    io_service_t svc = IO_OBJECT_NULL;
    while ((svc = IOIteratorNext(it)) != IO_OBJECT_NULL) {
        CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("xegfx-iop-live"), kCFAllocatorDefault, 0);
        if (prop) {
            if (CFGetTypeID(prop) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)prop))
                live = true;
            CFRelease(prop);
        }
        IOObjectRelease(svc);
        if (live) break;
    }
    IOObjectRelease(it);
    return live;
}

static void apply_display_mode_specs(NSArray<NSString *> *specs) {
    if (specs.count == 0) return;
    uid_t cuid = console_gui_uid();
    NSMutableString *cmd = [NSMutableString string];
    if (cuid >= 500) {
        [cmd appendFormat:@"/bin/launchctl asuser %u /Library/XeGfx/desktop/xegfx-displayd --apply", (unsigned)cuid];
    } else {
        [cmd appendString:@"/Library/XeGfx/desktop/xegfx-displayd --apply"];
    }
    for (NSString *sp in specs) {
        [cmd appendFormat:@" %@", sp];
    }
    system(cmd.UTF8String);
}

static void check_display_modes(bool fromCallback) {
    CGDirectDisplayID ids[12];
    uint32_t count = 0;
    CGError listErr = CGGetActiveDisplayList(12, ids, &count);
    if (listErr != kCGErrorSuccess || count == 0) {
        if (!fromCallback && !g_blanked_by_daemon && !g_clamshell_disabled &&
            g_ws_pid > 0 && find_windowserver_pid() == g_ws_pid) {
            const bool earlyBoot = (boot_age_sec() < 25);
            g_cg_fail_streak++;
            if (g_cg_fail_streak >= (earlyBoot ? 3 : 4)) {
                dlog("watchdog: CGGetActiveDisplayList failed (err=%d count=%u ws=%d); re-execing for fresh CGS session",
                     (int)listErr, count, (int)g_ws_pid);
                if (earlyBoot) usleep(100000);
                else sleep(1);
                reexec_daemon(false);
            }
        }
        return;
    }
    g_cg_fail_streak = 0;

    bool hasVirtual = false;
    bool anyNullMode = false;
    uint32_t physSig = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (is_virtual_display(ids[i])) {
            hasVirtual = true;
        } else {
            physSig = (physSig * 131u) ^ (uint32_t)ids[i];
            CGDisplayModeRef probe = CGDisplayCopyDisplayMode(ids[i]);
            if (!probe) anyNullMode = true;
            else CFRelease(probe);
        }
    }

    uid_t curGuiUid = console_gui_uid();
    const bool newPhys = (g_last_phys_sig != 0 && physSig != g_last_phys_sig);
    const bool guiLogin = (g_last_gui_uid == 0 && curGuiUid >= 500);
    if ((newPhys || anyNullMode || guiLogin) && !fromCallback && !hasVirtual &&
        !g_blanked_by_daemon && !g_clamshell_disabled && boot_age_sec() >= 10) {
        dlog("watchdog: CGS session refresh (newPhys=%d anyNull=%d guiLogin=%d uid=%u); re-execing",
             (int)newPhys, (int)anyNullMode, (int)guiLogin, (unsigned)curGuiUid);
        usleep(50000);
        reexec_daemon(false);
    }
    if (physSig != 0) g_last_phys_sig = physSig;
    g_last_gui_uid = curGuiUid;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (curGuiUid < 500) {
        g_wall_sig = 0;
        g_wall_dirty = false;
        g_wall_dirty_dock = true;
        g_wall_boot_done = false;
        g_wall_heal_attempts = 0;
    } else if (!hasVirtual && !g_blanked_by_daemon && !g_clamshell_disabled) {
        bool geoReady = false;
        uint64_t geoSig = compute_phys_geo_sig(ids, count, &geoReady);
        if (geoReady && geoSig != 0) {
            if (g_wall_sig == 0) {
                g_wall_sig = geoSig;
                const long ageNow = boot_age_sec();
                if (!g_wall_boot_done && ageNow <= 45) {
                    g_wall_boot_done = true;
                    /* If displayd already switched builtin to 1920x1200 before Dock started, don't kill Dock on first login. */
                    if (!g_boot_preswitched) {
                        g_wall_dirty = true;
                        g_wall_dirty_dock = true;
                        g_wall_dirty_since = now;
                        g_wall_heal_attempts = 0;
                        if (now + 3.0 > g_burst_until) g_burst_until = now + 3.0;
                        set_timer_interval(100);
                    }
                }
            } else if (geoSig != g_wall_sig) {
                g_wall_sig = geoSig;
                g_wall_dirty = true;
                g_wall_dirty_dock = true;
                g_wall_boot_done = true;
                g_wall_dirty_since = now;
                g_wall_heal_attempts = 0;
                if (now + 3.0 > g_burst_until) g_burst_until = now + 3.0;
                set_timer_interval(100);
                dlog("wallpaper: physical display geometry changed (sig=0x%llx, displays=%u)",
                     (unsigned long long)geoSig, count);
            }
            if (g_wall_dirty) {
                if ((boot_age_sec() <= 45 && !gui_shell_ready(curGuiUid)) ||
                    builtin_still_in_boot_fallback(ids, count)) {
                    g_wall_dirty_since = now;
                } else {
                    const bool fastInternal = (!nv_has_external_display() && boot_age_sec() <= 30);
                    const double settleSec = fastInternal ? 0.15 : 1.2;
                    if ((now - g_wall_dirty_since) >= settleSec) {
                        bool withDock = g_wall_dirty_dock;
                        g_wall_dirty = false;
                        g_wall_dirty_dock = true;
                        g_wall_boot_done = true;
                        g_last_wall_heal = now;
                        refresh_wallpapers_ex(fastInternal ? "boot-internal-settled" : "geometry-settled", withDock);
                    }
                }
            } else if (gui_shell_ready(curGuiUid) && !builtin_still_in_boot_fallback(ids, count) &&
                       g_wall_heal_attempts < 3 && (now - g_last_wall_heal) >= 1.2) {
                if (dock_has_stale_wallpaper_window(curGuiUid, ids, count, now)) {
                    g_wall_heal_attempts++;
                    g_last_wall_heal = now;
                    g_wall_overlay_since = 0.0;
                    if (now + 3.0 > g_burst_until) g_burst_until = now + 3.0;
                    refresh_wallpapers_ex("stale-dock-wallpaper", true);
                }
            }
        }
    }
    if (hasVirtual != g_prev_virtual_present) {
        g_prev_virtual_present = hasVirtual;
        g_last_topo_change = now;
        if (hasVirtual) {
            int fd = open(kSidecarFlag, O_CREAT | O_WRONLY | O_TRUNC, 0644);
            if (fd >= 0) close(fd);
            g_pending_avc_cleanup = false;
            dlog("topology: virtual display attached (active displays=%u)", count);
        } else {
            unlink(kSidecarFlag);
            g_virtual_left_at = now;
            g_pending_avc_cleanup = true;
            dlog("topology: virtual display detached (active displays=%u)", count);
        }
    }

    const bool inTransitionGuard = hasVirtual || ((now - g_last_topo_change) < 6.0 && g_last_topo_change > 0.0);

    if (!inTransitionGuard) {
        static CFAbsoluteTime s_last_boot_upgrade = 0.0;
        static int s_boot_upgrade_attempts = 0;
        NSMutableArray<NSString *> *bootSpecs = nil;
        const bool allowBootPromote = (!fromCallback && !hasVirtual && count == 1 && boot_age_sec() < 30);

        /* Record user's chosen physical display modes once topology is completely settled */
        for (uint32_t i = 0; i < count; i++) {
            CGDirectDisplayID d = ids[i];
            if (is_virtual_display(d)) continue;
            if (CGDisplayMirrorsDisplay(d) != kCGNullDirectDisplay) continue;
            CGDisplayModeRef cur = CGDisplayCopyDisplayMode(d);
            if (!cur) continue;
            bool builtin = CGDisplayIsBuiltin(d);
            uint32_t vendor = CGDisplayVendorNumber(d);
            uint32_t model  = CGDisplayModelNumber(d);
            SavedMode *sm = find_or_alloc_saved(d, vendor, model, builtin);
            if (sm) {
                size_t w  = CGDisplayModeGetWidth(cur);
                size_t h  = CGDisplayModeGetHeight(cur);
                size_t pw = CGDisplayModeGetPixelWidth(cur);
                size_t ph = CGDisplayModeGetPixelHeight(cur);
                double hz = CGDisplayModeGetRefreshRate(cur);
                /* Promote boot 1280x800 to 1920x1200 as soon as IOP is live so Dock/WallpaperAgent start at native scale. */
                if (allowBootPromote && builtin && w <= 1280 && h <= 800) {
                    double bhz = max_refresh_for_resolution(d, 1920, 1200, 3840, 2400);
                    if (bhz >= 60.0) {
                        if (s_boot_upgrade_attempts < 5 && (now - s_last_boot_upgrade) >= 0.5 && xegfx_iop_is_live()) {
                            s_last_boot_upgrade = now;
                            s_boot_upgrade_attempts++;
                            bootSpecs = [NSMutableArray arrayWithObject:
                                [NSString stringWithFormat:@"%u:1920:1200:3840:2400:%.2f", (unsigned)d, bhz]];
                            const uid_t cuidNow = console_gui_uid();
                            if (cuidNow < 500) g_boot_preswitched = true;
                            dlog("boot: pre-switching builtin display 0x%x from %zux%zu -> 1920x1200 (3840x2400 px) @ %.1f Hz (uid=%u)",
                                 (unsigned)d, w, h, bhz, (unsigned)cuidNow);
                        }
                        w = 1920; h = 1200; pw = 3840; ph = 2400; hz = bhz;
                    }
                } else if (sm->width == 0 && builtin && w <= 1280 && h <= 800) {
                    double bhz = max_refresh_for_resolution(d, 1920, 1200, 3840, 2400);
                    if (bhz >= 60.0) { w = 1920; h = 1200; pw = 3840; ph = 2400; hz = bhz; }
                } else if (sm->width == 0 && !builtin && hz <= 61.0) {
                    double mhz = max_refresh_for_resolution(d, w, h, pw, ph);
                    if (mhz > 100.0) hz = mhz;
                }
                if (sm->width != w || sm->height != h || sm->pixelWidth != pw || fabs(sm->refreshRate - hz) > 1.0) {
                    sm->width = w; sm->height = h;
                    sm->pixelWidth = pw; sm->pixelHeight = ph;
                    sm->refreshRate = hz;
                    dlog("saved mode [%s 0x%x:%x]: %zux%zu (%zux%zu px) @ %.1f Hz",
                         builtin ? "builtin" : "external", vendor, model, w, h, pw, ph, hz);
                }
            }
            CFRelease(cur);
        }
        apply_display_mode_specs(bootSpecs);
        (void)fromCallback;
        return;
    }

    /* Virtual display online OR within 6s transition window: guard physical displays from fallback downgrade */
    NSMutableArray<NSString *> *specs = [NSMutableArray array];

    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = ids[i];
        if (is_virtual_display(d)) continue;
        if (CGDisplayMirrorsDisplay(d) != kCGNullDirectDisplay) continue;

        CGDisplayModeRef cur = CGDisplayCopyDisplayMode(d);
        if (!cur) continue;
        bool builtin = CGDisplayIsBuiltin(d);
        uint32_t vendor = CGDisplayVendorNumber(d);
        uint32_t model  = CGDisplayModelNumber(d);
        size_t curW  = CGDisplayModeGetWidth(cur);
        size_t curH  = CGDisplayModeGetHeight(cur);
        size_t curPW = CGDisplayModeGetPixelWidth(cur);
        size_t curPH = CGDisplayModeGetPixelHeight(cur);
        double curHz = CGDisplayModeGetRefreshRate(cur);

        SavedMode *sm = find_or_alloc_saved(d, vendor, model, builtin);
        if (sm && sm->width == 0) {
            if (builtin && curW <= 1280 && curH <= 800) {
                sm->width = 1920; sm->height = 1200;
                sm->pixelWidth = 3840; sm->pixelHeight = 2400;
                sm->refreshRate = max_refresh_for_resolution(d, 1920, 1200, 3840, 2400);
            } else {
                sm->width = curW; sm->height = curH;
                sm->pixelWidth = curPW; sm->pixelHeight = curPH;
                sm->refreshRate = max_refresh_for_resolution(d, curW, curH, curPW, curPH);
            }
        }

        if (sm && sm->width > 0) {
            bool degraded = (curW != sm->width || curH != sm->height ||
                             curPW != sm->pixelWidth || curPH != sm->pixelHeight ||
                             (sm->refreshRate > 65.0 && curHz + 2.0 < sm->refreshRate));
            if (degraded) {
                CGDisplayModeRef target = copy_best_matching_mode(d, sm->width, sm->height,
                                                                  sm->pixelWidth, sm->pixelHeight,
                                                                  sm->refreshRate);
                if (target) {
                    size_t tw  = CGDisplayModeGetWidth(target);
                    size_t th  = CGDisplayModeGetHeight(target);
                    size_t tpw = CGDisplayModeGetPixelWidth(target);
                    size_t tph = CGDisplayModeGetPixelHeight(target);
                    double thz = CGDisplayModeGetRefreshRate(target);
                    [specs addObject:[NSString stringWithFormat:@"%u:%zu:%zu:%zu:%zu:%.2f",
                                      (unsigned)d, tw, th, tpw, tph, thz]];
                    dlog("restoring %s display 0x%x from %zux%zu@%.1fHz -> %zux%zu(%zux%zupx)@%.1fHz",
                         builtin ? "builtin" : "external", d, curW, curH, curHz,
                         tw, th, tpw, tph, thz);
                    CFRelease(target);
                }
            }
        }
        CFRelease(cur);
    }

    apply_display_mode_specs(specs);
}

static void display_reconfig_cb(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)display; (void)userInfo;
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    const int64_t delays_ms[] = { 300, 1200, 2200 };
    for (size_t i = 0; i < sizeof(delays_ms) / sizeof(delays_ms[0]); i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delays_ms[i] * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            check_display_modes(true);
        });
    }
}

static bool read_iopm_state(bool *outClamshell, double *outIdleSec) {
    io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (!root) return false;
    bool clam = false;
    double idleSec = 0.0;

    CFTypeRef cRef = IORegistryEntryCreateCFProperty(root, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    if (cRef) {
        if (CFGetTypeID(cRef) == CFBooleanGetTypeID())
            clam = CFBooleanGetValue((CFBooleanRef)cRef);
        CFRelease(cRef);
    }
    IOObjectRelease(root);

    io_service_t hid = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"));
    if (hid) {
        CFTypeRef iRef = IORegistryEntryCreateCFProperty(hid, CFSTR("HIDIdleTime"), kCFAllocatorDefault, 0);
        if (iRef) {
            int64_t ns = 0;
            if (CFGetTypeID(iRef) == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)iRef, kCFNumberSInt64Type, &ns);
            if (ns > 0) idleSec = (double)ns / 1e9;
            CFRelease(iRef);
        }
        IOObjectRelease(hid);
    }
    if (outClamshell) *outClamshell = clam;
    if (outIdleSec) *outIdleSec = idleSec;
    return true;
}

static bool has_display_sleep_assertion(void) {
    CFDictionaryRef status = NULL;
    if (IOPMCopyAssertionsStatus(&status) != kIOReturnSuccess || !status) return false;
    bool active = false;
    CFTypeRef val = CFDictionaryGetValue(status, kIOPMAssertionTypePreventUserIdleDisplaySleep);
    if (val && CFGetTypeID(val) == CFNumberGetTypeID()) {
        int n = 0;
        CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n);
        active = (n > 0);
    }
    CFRelease(status);
    return active;
}

static int read_bootarg_idle_sec(void) {
    static int cached = -2;
    if (cached != -2) return cached;
    cached = -1;
    char buf[2048];
    size_t sz = sizeof(buf) - 1;
    if (sysctlbyname("kern.bootargs", buf, &sz, NULL, 0) != 0 || sz == 0) return cached;
    buf[sz] = '\0';
    char *p = buf;
    while (*p) {
        while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
        if (!*p) break;
        char *tok = p;
        while (*p && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n') p++;
        if (*p) *p++ = '\0';
        if (strncmp(tok, "xeoled_idle=", 12) == 0) {
            char *end = NULL;
            long v = strtol(tok + 12, &end, 10);
            if (end != tok + 12 && *end == '\0') {
                if (v < 0) v = 0;
                if (v > INT_MAX) v = INT_MAX;
                cached = (int)v;
            }
        }
    }
    return cached;
}

static int read_idle_limit_sec(void) {
    FILE *f = fopen(kIdleCfgPath, "r");
    if (f) {
        int v = -1;
        int ok = fscanf(f, "%d", &v);
        fclose(f);
        if (ok == 1) return v < 0 ? 0 : v;
    }
    int bootIdle = read_bootarg_idle_sec();
    if (bootIdle >= 0) return bootIdle;
    return 1200; /* Default 20 minutes OLED burn-in protection */
}

static void set_timer_interval(uint64_t ms) {
    if (g_timer && g_timer_ms == ms) return;
    g_timer_ms = ms;
    if (!g_timer) return;
    dispatch_source_set_timer(g_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)),
                              ms * NSEC_PER_MSEC,
                              50 * NSEC_PER_MSEC);
}

static void hold_dgpu_awake_for_hotplug(double seconds, const char *reason) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (g_rtd3_wake_conn == IO_OBJECT_NULL) {
        io_service_t nvr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVRM"));
        if (nvr) {
            kern_return_t kr = IOServiceOpen(nvr, mach_task_self(), 0, &g_rtd3_wake_conn);
            IOObjectRelease(nvr);
            if (kr != KERN_SUCCESS) g_rtd3_wake_conn = IO_OBJECT_NULL;
        }
        if (g_rtd3_wake_conn == IO_OBJECT_NULL) {
            io_service_t nva = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVAccel"));
            if (nva) {
                kern_return_t kr = IOServiceOpen(nva, mach_task_self(), 1, &g_rtd3_wake_conn);
                IOObjectRelease(nva);
                if (kr != KERN_SUCCESS) g_rtd3_wake_conn = IO_OBJECT_NULL;
            }
        }
        if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
            g_rtd3_wake_started = now;
            g_rtd3_fbprobed = false;
            dlog("rtd3-wake: opened dGPU client hold for %.0fs (%s)", seconds, reason);
        } else {
            dlog("rtd3-wake: could not open NVRM/NVAccel client (%s)", reason);
        }
    }
    if (now + seconds > g_rtd3_wake_until) {
        g_rtd3_wake_until = now + seconds;
    }
}

static void ensure_late_nvaccel_pipe_armed(void) {
    const int pub = sys_get_int("debug.nvaccel_heads_published", 0);
    if (pub == 0) return;
    const int piped = sys_get_int("debug.nvaccel_heads_piped", 0);
    const int iop = sys_get_int("debug.nvaccel_iop", 0);
    const bool needPipe = ((pub & ~piped) != 0);
    if (!needPipe && iop == 1) return;

    if (needPipe) {
        sys_set_int("debug.nvaccelfb", 4);
        sys_set_int("debug.nvrmfb_agdc_k5", 1);
        sys_set_int("debug.nvrmfb_agdc", 1);
    }
    if (iop != 1) {
        sys_set_int("debug.nvaccel_iop", 1);
    }
    dlog("hotplug: armed late NVAccel display pipe (pub=0x%x piped=0x%x agdc=%d iop=%d)",
         pub, sys_get_int("debug.nvaccel_heads_piped", 0),
         sys_get_int("debug.nvrmfb_agdc", 0), sys_get_int("debug.nvaccel_iop", 0));
}

static void check_hotplug_and_oled(void) {
    const bool extNow = nv_has_external_display();
    const long age = boot_age_sec();

    /* 0. D3cold 0W ACPI GPE (_E02 HDMI / _E03 USB-C DP -> Notify PXSX 0x81) auto-wake */
    const int hpdSeq = sys_get_int("debug.legionhybrid_hpd_seq", -1);
    if (hpdSeq >= 0) {
        if (g_last_hpd_seq < 0) {
            g_last_hpd_seq = hpdSeq;
        } else if (hpdSeq != g_last_hpd_seq) {
            const int rtd3State = sys_get_int("debug.legionhybrid_rtd3_state", 0);
            const bool likelyUnplug = (rtd3State == 0) && (extNow || g_last_ext_connected == 1);
            dlog("hotplug: ACPI HPD GPE event detected (seq %d -> %d, rtd3=D%d, likely_unplug=%d)",
                 g_last_hpd_seq, hpdSeq, rtd3State, (int)likelyUnplug);
            g_last_hpd_seq = hpdSeq;
            g_rtd3_fbprobed = false;
            g_rtd3_wake_started = CFAbsoluteTimeGetCurrent();
            if (rtd3State == 3) {
                hold_dgpu_awake_for_hotplug(12.0, "ACPI HPD GPE 0x81 (D3cold wake)");
            } else if (!likelyUnplug) {
                hold_dgpu_awake_for_hotplug(10.0, "ACPI HPD GPE 0x81 (D0 plug)");
            } else if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
                IOServiceClose(g_rtd3_wake_conn);
                g_rtd3_wake_conn = IO_OBJECT_NULL;
                dlog("rtd3-wake: released hotplug hold immediately on D0 unplug");
            }
        }
    }
    if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (!g_rtd3_fbprobed && (now - g_rtd3_wake_started) >= 2.5 &&
            sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0 &&
            sys_get_int("debug.nvaccel_heads_published", 0) == 0) {
            g_rtd3_fbprobed = true;
            if (sys_set_str("debug.legionhybrid", "fbprobe")) {
                dlog("rtd3-wake: fallback triggered debug.legionhybrid=fbprobe after D0 resume");
            }
        }
        if ((extNow && (now - g_rtd3_wake_started) >= 1.5) || now >= g_rtd3_wake_until) {
            IOServiceClose(g_rtd3_wake_conn);
            g_rtd3_wake_conn = IO_OBJECT_NULL;
            dlog("rtd3-wake: released temporary dGPU hotplug hold (ext_display=%d)", (int)extNow);
        }
    }

    if (boot_age_sec() >= 35) {
        ensure_late_nvaccel_pipe_armed();
    }

    /* Recover if NVRMNVDAFramebuffer wedged in IOFB0Hz=Yes without an active WindowServer shared client */
    if (!extNow && age >= 85 && sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0 &&
        nv_has_wedged_external_fb()) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (g_wedged_since <= 0.0) g_wedged_since = now;
        if ((now - g_wedged_since) >= 3.0 && (now - g_last_recover_at) >= 10.0) {
            g_last_recover_at = now;
            if (sys_set_str("debug.legionhybrid", "recover")) {
                dlog("hotplug: detected wedged IOFB0Hz NVRMFramebuffer -> triggered debug.legionhybrid=recover");
            }
        }
    } else {
        g_wedged_since = 0.0;
    }

    /* 1. External Display Live Hot-Plug / Unplug zero-copy flip management */
    if (age >= 15) {
        if ((int)extNow != g_last_ext_connected) {
            if (g_last_ext_connected >= 0) {
                g_burst_until = CFAbsoluteTimeGetCurrent() + 6.0;
                dlog("hotplug: NVRM external display %s (accelfb=%d iop_ok=%lld marks=%lld)",
                     extNow ? "CONNECTED" : "DISCONNECTED",
                     sys_get_int("debug.nvaccelfb", 0),
                     (long long)sys_get_i64("debug.nvaccel_iop_ok", 0),
                     (long long)sys_get_i64("debug.nvaccel_surface_gpu_marks", 0));
            }
            g_last_ext_connected = (int)extNow;
            if (!extNow) {
                if (sys_get_int("debug.nvaccel_iop_flip", 0) == 1) {
                    sys_set_int("debug.nvaccel_iop_flip", 0);
                    dlog("hotplug: disarmed debug.nvaccel_iop_flip=0 after external unplug");
                }
                g_arm_check_fail_base = -1;
            }
        }

        if (extNow) {
            int iopFlip = sys_get_int("debug.nvaccel_iop_flip", -1);
            int accelfb = sys_get_int("debug.nvaccelfb", 0);
            int iop     = sys_get_int("debug.nvaccel_iop", 0);
            int64_t iok = sys_get_i64("debug.nvaccel_iop_ok", 0);
            int64_t ifail = sys_get_i64("debug.nvaccel_iop_fail", 0);

            if (g_arm_check_fail_base >= 0) {
                if (ifail > g_arm_check_fail_base) {
                    sys_set_int("debug.nvaccel_iop_flip", 0);
                    dlog("hotplug: nvaccel_iop_fail grew (%lld -> %lld), reverted iop_flip=0",
                         (long long)g_arm_check_fail_base, (long long)ifail);
                } else {
                    dlog("hotplug: confirmed zero-copy debug.nvaccel_iop_flip=1 (iop_ok=%lld)", (long long)iok);
                }
                g_arm_check_fail_base = -1;
            } else if (iopFlip == 0 && accelfb == 1 && iop == 1 && iok > g_last_iop_ok && g_last_iop_ok > 0) {
                g_arm_check_fail_base = ifail;
                if (sys_set_int("debug.nvaccel_iop_flip", 1)) {
                    dlog("hotplug: armed debug.nvaccel_iop_flip=1 on live external display (iop_ok=%lld)", (long long)iok);
                }
            }
            g_last_iop_ok = iok;
        } else {
            g_last_iop_ok = sys_get_i64("debug.nvaccel_iop_ok", 0);
        }
    }

    /* 2. RTD3 idle cleanup after Sidecar disconnects in single-screen headless mode */
    if (g_pending_avc_cleanup && !g_prev_virtual_present && !extNow &&
        (CFAbsoluteTimeGetCurrent() - g_virtual_left_at) >= 3.0) {
        g_pending_avc_cleanup = false;
        if (access(kRtd3OnPath, F_OK) == 0) {
            dlog("rtd3: virtual display closed in single-screen mode; recycling idle avconferenced");
            system("/usr/bin/killall -9 avconferenced SidecarDisplayAgent >/dev/null 2>&1");
        }
    }

    /* 3. Clamshell Mode & Idle OLED 0-Nit Auto-Blanking */
    bool clamshell = false;
    double idleSec = 0.0;
    if (!read_iopm_state(&clamshell, &idleSec)) return;

    const bool clamshellAllowed = (access(kClamshellOff, F_OK) != 0);
    const bool wantClamshellOffline = clamshell && clamshellAllowed && extNow;
    const bool wantClamshellBlank = clamshell && clamshellAllowed && (extNow || g_prev_virtual_present);

    const int idleLimit = read_idle_limit_sec();
    if (g_idle_offset < 0.0) g_idle_offset = idleSec;
    else if (idleSec + 1.0 < g_idle_offset) g_idle_offset = 0.0;
    const double effectiveIdle = (idleSec > g_idle_offset) ? (idleSec - g_idle_offset) : 0.0;

    bool wantIdleBlank = false;
    if (idleLimit > 0 && effectiveIdle >= (double)idleLimit) {
        if (!has_display_sleep_assertion()) {
            wantIdleBlank = true;
        }
    }

    const bool wantBlank = wantClamshellBlank || wantIdleBlank;
    const int curBlank = sys_get_int("debug.xeintelfb_blank", -1);
    if (curBlank < 0) return;

    /* Real-Mac Clamshell topology promotion: take builtin display offline when lid closes with external display,
     * so WindowServer promotes external display to sole primary display; restore when lid opens or external unplugs. */
    if (!wantClamshellOffline && g_clamshell_disabled) {
        if (g_clamshell_builtin_id != 0) {
            invoke_set_display_enabled(g_clamshell_builtin_id, true);
        }
        g_clamshell_disabled = false;
        g_wall_sig = 0;
        g_wall_dirty = false;
        g_last_topo_change = CFAbsoluteTimeGetCurrent();
        dlog("clamshell: restored builtin display 0x%x online [lid_closed=%d ext=%d]",
             (unsigned)g_clamshell_builtin_id, (int)clamshell, (int)extNow);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            check_display_modes(true);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            refresh_dock_wallpapers("clamshell-exit");
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1300 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            check_display_modes(true);
        });
    }

    if (wantBlank) {
        if (curBlank == 0) {
            if (sys_get_int("debug.nvaccel_xeflip", 0) == 1) {
                sys_set_int("debug.nvaccel_xeflip", 0);
                g_saved_xeflip_on_blank = true;
            }
            if (sys_set_int("debug.xeintelfb_blank", 1)) {
                g_blanked_by_daemon = true;
                dlog("oled: blanked internal panel (0 nits) [reason=%s clamshell=%d idle=%.0fs]",
                     wantClamshellBlank ? "clamshell" : "idle", (int)clamshell, idleSec);
            } else if (g_saved_xeflip_on_blank) {
                sys_set_int("debug.nvaccel_xeflip", 1);
                g_saved_xeflip_on_blank = false;
            }
        }
        if (wantClamshellOffline && !g_clamshell_disabled) {
            CGDirectDisplayID bid = find_builtin_display_id();
            if (bid != 0 && invoke_set_display_enabled(bid, false)) {
                g_clamshell_builtin_id = bid;
                g_clamshell_disabled = true;
                g_wall_sig = 0;
                g_wall_dirty = false;
                dlog("clamshell: disabled builtin display 0x%x -> external promoted to sole primary", (unsigned)bid);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    refresh_dock_wallpapers("clamshell-enter");
                });
            }
        }
        set_timer_interval(250); /* Fast 250ms wake poll while blanked */
    } else {
        if (g_blanked_by_daemon || g_saved_xeflip_on_blank) {
            if (curBlank != 0 && g_blanked_by_daemon) {
                sys_set_int("debug.xeintelfb_blank", 0);
            }
            if (g_saved_xeflip_on_blank) {
                sys_set_int("debug.nvaccel_xeflip", 1);
                g_saved_xeflip_on_blank = false;
            }
            g_blanked_by_daemon = false;
            dlog("oled: woke internal panel [clamshell=%d idle=%.1fs curBlank=%d]", (int)clamshell, idleSec, curBlank);
        }
        const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        const bool burstPoll = (now < g_burst_until);
        const bool earlyBoot = (age >= 0 && age < 25);
        const bool fastPoll = (sys_get_int("debug.legionhybrid_rtd3_state", 0) == 3) || (g_rtd3_wake_conn != IO_OBJECT_NULL);
        set_timer_interval(burstPoll ? 100 : (earlyBoot ? 200 : (fastPoll ? 500 : 1500)));
    }
}

static void schedule_hotplug_burst(const char *why) {
    (void)why;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now + 6.0 > g_burst_until) g_burst_until = now + 6.0;
    set_timer_interval(100);
    if (g_event_kick_queued) return;
    g_event_kick_queued = true;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            g_event_kick_queued = false;
            check_display_modes(true);
            check_hotplug_and_oled();
        }
    });
}

static void on_iokit_interest(void *refcon, io_service_t service, uint32_t messageType, void *messageArgument) {
    (void)refcon; (void)service; (void)messageArgument;
    if (messageType == kIOMessageServicePropertyChange) {
        schedule_hotplug_burst("IOResources HPD notify");
    }
}

static void drain_io_iterator(io_iterator_t it) {
    for (io_object_t obj; (obj = IOIteratorNext(it)); IOObjectRelease(obj)) {}
}

static void on_iokit_match(void *refcon, io_iterator_t iterator) {
    const char *why = (const char *)refcon;
    drain_io_iterator(iterator);
    schedule_hotplug_burst(why ? why : "IOKit match");
}

static void setup_iokit_notifications(void) {
    g_notify_port = IONotificationPortCreate(kIOMainPortDefault);
    if (!g_notify_port) return;
    CFRunLoopSourceRef src = IONotificationPortGetRunLoopSource(g_notify_port);
    if (src) CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);

    io_service_t res = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOResources"));
    if (res) {
        IOServiceAddInterestNotification(g_notify_port, res, kIOGeneralInterest, on_iokit_interest, NULL, &g_res_interest);
        IOObjectRelease(res);
    }

    if (IOServiceAddMatchingNotification(g_notify_port, kIOPublishNotification,
            IOServiceMatching("NVRMNVDAFramebuffer"), on_iokit_match, (void *)"NVRMFB publish", &g_nvfb_pub_it) == KERN_SUCCESS) {
        drain_io_iterator(g_nvfb_pub_it);
    }
    if (IOServiceAddMatchingNotification(g_notify_port, kIOTerminatedNotification,
            IOServiceMatching("NVRMNVDAFramebuffer"), on_iokit_match, (void *)"NVRMFB term", &g_nvfb_term_it) == KERN_SUCCESS) {
        drain_io_iterator(g_nvfb_term_it);
    }
    if (IOServiceAddMatchingNotification(g_notify_port, kIOPublishNotification,
            IOServiceMatching("IODisplayConnect"), on_iokit_match, (void *)"IODisplayConnect publish", &g_disp_pub_it) == KERN_SUCCESS) {
        drain_io_iterator(g_disp_pub_it);
    }
    if (IOServiceAddMatchingNotification(g_notify_port, kIOTerminatedNotification,
            IOServiceMatching("IODisplayConnect"), on_iokit_match, (void *)"IODisplayConnect term", &g_disp_term_it) == KERN_SUCCESS) {
        drain_io_iterator(g_disp_term_it);
    }
}

static void clean_exit_handler(void) {
    if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
        IOServiceClose(g_rtd3_wake_conn);
        g_rtd3_wake_conn = IO_OBJECT_NULL;
    }
    if (g_clamshell_disabled && g_clamshell_builtin_id != 0) {
        invoke_set_display_enabled(g_clamshell_builtin_id, true);
        g_clamshell_disabled = false;
    }
    if (g_blanked_by_daemon) {
        sys_set_int("debug.xeintelfb_blank", 0);
        if (g_saved_xeflip_on_blank) {
            sys_set_int("debug.nvaccel_xeflip", 1);
            g_saved_xeflip_on_blank = false;
        }
        g_blanked_by_daemon = false;
    }
    dlog("daemon exiting cleanly on signal");
    _exit(0);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        g_orig_argv = (char **)argv;
        if (argc >= 2 && strcmp(argv[1], "--apply") == 0) {
            return run_apply_subcommand(argc, argv);
        }
        if (argc >= 2 && strcmp(argv[1], "--set-enabled") == 0) {
            return run_set_enabled_subcommand(argc, argv);
        }
        if (argc >= 2 && strcmp(argv[1], "--wake-d0") == 0) {
            if (sys_get_int("debug.legionhybrid_rtd3_state", 0) == 3) {
                io_service_t nvr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVRM"));
                if (nvr) {
                    io_connect_t conn = IO_OBJECT_NULL;
                    if (IOServiceOpen(nvr, mach_task_self(), 0, &conn) == KERN_SUCCESS && conn != IO_OBJECT_NULL) {
                        for (int i = 0; i < 60; i++) {
                            if (sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0) break;
                            usleep(50000);
                        }
                        IOServiceClose(conn);
                    }
                    IOObjectRelease(nvr);
                }
            }
            return (sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0) ? 0 : 1;
        }
        if (argc >= 2 && strcmp(argv[1], "--wake-dgpu") == 0) {
            hold_dgpu_awake_for_hotplug(10.0, "CLI --wake-dgpu");
            if (g_rtd3_wake_conn == IO_OBJECT_NULL) return 1;
            for (int i = 0; i < 60; i++) {
                if (sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0) break;
                usleep(50000);
            }
            usleep(200000);
            sys_set_str("debug.legionhybrid", "fbprobe");
            for (int i = 0; i < 40; i++) {
                if (sys_get_int("debug.nvaccel_heads_published", 0) != 0) break;
                usleep(50000);
            }
            ensure_late_nvaccel_pipe_armed();
            IOServiceClose(g_rtd3_wake_conn);
            g_rtd3_wake_conn = IO_OBJECT_NULL;
            return 0;
        }
        trim_log_once();
        load_wall_env();
        dlog("xegfx-displayd started (boot_age=%lds idle_limit=%ds)", boot_age_sec(), read_idle_limit_sec());

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigTerm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigTerm, ^{ clean_exit_handler(); });
        dispatch_resume(sigTerm);

        dispatch_source_t sigInt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigInt, ^{ clean_exit_handler(); });
        dispatch_resume(sigInt);

        /* Wait until WindowServer is running before binding CoreGraphics CGSDefaultConnection */
        while ((g_ws_pid = find_windowserver_pid()) <= 0) {
            usleep(500000);
        }
        dlog("bound to WindowServer pid=%d", (int)g_ws_pid);

        CGDisplayRegisterReconfigurationCallback(display_reconfig_cb, NULL);
        setup_iokit_notifications();
        int sessionNotifyTok = 0;
        notify_register_dispatch("com.apple.system.sessionagent.sessionstatechanged", &sessionNotifyTok, dispatch_get_main_queue(), ^(int token) {
            (void)token;
            if (boot_age_sec() <= 45 && !g_desktop_ready_seen) {
                uid_t cuid = console_gui_uid();
                if (cuid >= 500 && gui_shell_ready(cuid)) {
                    g_desktop_ready_seen = true;
                    dlog("boot: detected loginwindow ContinueAfterDesktopReady (uid=%u)", (unsigned)cuid);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        check_display_modes(true);
                    });
                }
            }
        });
        check_display_modes(false);
        check_hotplug_and_oled();

        g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(g_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(g_timer_ms * NSEC_PER_MSEC)),
                                  g_timer_ms * NSEC_PER_MSEC,
                                  100 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(g_timer, ^{
            @autoreleasepool {
                pid_t curWs = find_windowserver_pid();
                if (curWs > 0 && g_ws_pid > 0 && curWs != g_ws_pid) {
                    dlog("watchdog: WindowServer restarted (pid %d -> %d); waiting 2s before re-execing for fresh CGS session",
                         (int)g_ws_pid, (int)curWs);
                    sleep(2);
                    reexec_daemon(true);
                }
                check_display_modes(false);
                check_hotplug_and_oled();
            }
        });
        dispatch_resume(g_timer);

        CFRunLoopRun();
    }
    return 0;
}
