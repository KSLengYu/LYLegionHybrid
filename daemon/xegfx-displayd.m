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
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <signal.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <math.h>

static const char *kLogPath        = "/Users/Shared/legion-diag/xegfx-displayd.log";
static const char *kIdleCfgPath    = "/Library/XeGfx/desktop/oled-idle-sec";
static const char *kClamshellOff   = "/Library/XeGfx/desktop/clamshell-off";
static const char *kRtd3OnPath     = "/Library/XeGfx/desktop/rtd3-on";
static const char *kBlankStatePath = "/Library/XeGfx/desktop/.blank-state";
static const char *kSidecarFlag    = "/tmp/xegfx-sidecar-on";
static const char *kWsPlistPath    = "/Library/Preferences/com.apple.windowserver.plist";

static double monotonic_now(void) {
    struct timespec ts = {0, 0};
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
    }
    return CFAbsoluteTimeGetCurrent();
}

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
static double g_last_topo_change = 0.0;
static double g_virtual_left_at = 0.0;
static bool g_pending_avc_cleanup = false;
static int g_last_hpd_seq = -1;
static int g_last_ec_epp_seq = -1;
static int g_last_ec_fb_mode = -1;
static int g_last_ec_fb_ac = -1;
static int g_last_ec_fb_wakes = -1;
static io_connect_t g_rtd3_wake_conn = IO_OBJECT_NULL;
static double g_rtd3_wake_started = 0.0;
static double g_rtd3_wake_until = 0.0;
static bool g_rtd3_fbprobed = false;
static double g_wedged_since = 0.0;
static double g_last_recover_at = 0.0;
static uint32_t g_last_phys_sig = 0;
static uid_t g_last_gui_uid = (uid_t)-1;
static bool g_boot_preset_done = false;
static double g_wall_mismatch_since = 0.0;
static double g_wall_mismatch_last_heal = 0.0;
static double g_wall_check_until = 0.0;
static int g_wall_mismatch_heals = 0;
static int g_saved_evict_idx = 0;
static double g_last_reexec_at = 0.0;
static int g_reexec_streak = 0;
static int g_any_null_streak = 0;
static double g_healthy_since = 0.0;
static double g_guard_epoch_topo = -1.0;
static int g_guard_epoch_attempts = 0;
static double g_clamshell_reenable_next_at = 0.0;
static double g_clamshell_reenable_backoff = 1.0;
static double g_clamshell_disable_next_at = 0.0;
static double g_clamshell_disable_backoff = 1.0;
static bool g_power_source_dirty = true;
static double g_last_power_check_at = 0.0;
static int g_cached_idle_limit = -1;
static double g_cached_idle_checked_at = 0.0;
static time_t g_cached_idle_mtime = 0;
static int g_dlog_writes = 0;
static dispatch_source_t g_timer = nil;
static dispatch_source_t g_ws_proc_src = nil;
static dispatch_source_t g_reconfig_timer = nil;
static CFRunLoopSourceRef g_ps_notify_src = NULL;
static uint64_t g_timer_ms = 1500;
static double g_burst_until = 0.0;
static bool g_event_kick_queued = false;
static IONotificationPortRef g_notify_port = NULL;
static io_object_t g_res_interest = IO_OBJECT_NULL;
static io_iterator_t g_nvfb_pub_it = IO_OBJECT_NULL;
static io_iterator_t g_nvfb_term_it = IO_OBJECT_NULL;
static io_iterator_t g_disp_pub_it = IO_OBJECT_NULL;
static io_iterator_t g_disp_term_it = IO_OBJECT_NULL;
static io_connect_t g_pm_root_port = IO_OBJECT_NULL;
static IONotificationPortRef g_pm_notify_port = NULL;
static io_object_t g_pm_notifier = IO_OBJECT_NULL;
static bool g_system_sleeping = false;
static double g_sleep_wake_grace_until = 0.0;

static void trim_log_once(void);

static void dlog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void dlog(const char *fmt, ...) {
    mkdir("/Users/Shared/legion-diag", 0755);
    int fd = open(kLogPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0644);
    if (fd < 0) return;
    struct stat st = {};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return;
    }
    if ((++g_dlog_writes % 200) == 0 && st.st_size > 512 * 1024) {
        close(fd);
        trim_log_once();
        fd = open(kLogPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0644);
        if (fd < 0) return;
    }
    FILE *f = fdopen(fd, "a");
    if (!f) { close(fd); return; }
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
    struct stat lst;
    if (lstat(kLogPath, &lst) != 0 || !S_ISREG(lst.st_mode)) return;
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

static bool sys_get_str(const char *name, char *buf, size_t cap) {
    if (!buf || cap == 0) return false;
    buf[0] = '\0';
    size_t sz = cap - 1;
    if (sysctlbyname(name, buf, &sz, NULL, 0) != 0) {
        buf[0] = '\0';
        return false;
    }
    if (sz >= cap) sz = cap - 1;
    buf[sz] = '\0';
    return true;
}

static bool sys_set_int(const char *name, int val) {
    return sysctlbyname(name, NULL, NULL, &val, sizeof(val)) == 0;
}

static bool sys_set_str(const char *name, const char *val) {
    return val && sysctlbyname(name, NULL, NULL, (void *)val, strlen(val)) == 0;
}

static long boot_age_sec(void) {
    struct timespec ts = {0, 0};
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0 && ts.tv_sec >= 0) {
        return (long)ts.tv_sec;
    }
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
    return find_proc_pid("WindowServer", (uid_t)88);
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
    for (io_service_t conn; !found && (conn = IOIteratorNext(it)); IOObjectRelease(conn)) {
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
    if (vendor == 0x756e6b6eu) return false; /* 'unkn' offline-transition placeholder */
    if (vendor == 0x756e6b6eu) return false; /* 'unkn' offline-transition placeholder */
    /* Standard 15-bit EISA/PNP EDID manufacturer IDs (1..0xFFFF) belong to physical monitors,
       not Sidecar/AirPlay/virtual displays (which use 4CC vendors like 'aapl' or 0). */
    if (vendor > 0 && vendor <= 0xFFFFu) return false;
    if (ioreg_has_physical_display(vendor, model)) return false;
    for (int i = 0; i < 8; i++) {
        if (g_saved[i].valid && !g_saved[i].isBuiltin &&
            g_saved[i].vendor == vendor && g_saved[i].model == model) {
            return false;
        }
    }
    return true;
}

static bool installer_progress_onscreen(void) {
    CFArrayRef wins = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!wins) return false;
    bool active = false;
    CFIndex n = CFArrayGetCount(wins);
    for (CFIndex i = 0; i < n; i++) {
        NSDictionary *w = (__bridge NSDictionary *)CFArrayGetValueAtIndex(wins, i);
        NSString *owner = w[(id)kCGWindowOwnerName];
        if (![owner isEqualToString:@"Installer Progress"]) continue;
        NSNumber *alpha = w[(id)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.01) continue;
        NSDictionary *b = w[(id)kCGWindowBounds];
        double bw = [b[@"Width"] doubleValue];
        double bh = [b[@"Height"] doubleValue];
        if (bw >= 200.0 && bh >= 200.0) {
            active = true;
            break;
        }
    }
    CFRelease(wins);
    return active;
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
    /* Evict oldest external slot (round-robin) when all 8 slots are occupied */
    int victim = -1;
    for (int k = 0; k < 8; k++) {
        int idx = (g_saved_evict_idx + k) % 8;
        if (!g_saved[idx].isBuiltin) { victim = idx; break; }
    }
    if (victim < 0) victim = g_saved_evict_idx % 8;
    g_saved_evict_idx = (victim + 1) % 8;
    memset(&g_saved[victim], 0, sizeof(g_saved[victim]));
    g_saved[victim].displayID = d;
    g_saved[victim].vendor = vendor;
    g_saved[victim].model = model;
    g_saved[victim].isBuiltin = builtin;
    g_saved[victim].valid = true;
    return &g_saved[victim];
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

static void persist_blank_state_file(void) {
    if (!g_blanked_by_daemon && !g_saved_xeflip_on_blank && !g_clamshell_disabled) {
        unlink(kBlankStatePath);
        return;
    }
    int fd = open(kBlankStatePath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
    if (fd < 0) return;
    char sbuf[64];
    int n = snprintf(sbuf, sizeof(sbuf), "%d:%d:%d:%u\n",
                     g_blanked_by_daemon ? 1 : 0,
                     g_saved_xeflip_on_blank ? 1 : 0,
                     g_clamshell_disabled ? 1 : 0,
                     (unsigned)g_clamshell_builtin_id);
    if (n > 0) (void)write(fd, sbuf, (size_t)n);
    close(fd);
}

static bool safe_create_flag_file(const char *path) {
    struct stat st;
    if (lstat(path, &st) == 0) {
        if (!S_ISREG(st.st_mode) || st.st_uid != geteuid()) {
            unlink(path);
        } else {
            return true;
        }
    }
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0644);
    if (fd >= 0) {
        close(fd);
        return true;
    }
    if (errno == EEXIST && lstat(path, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid()) {
        return true;
    }
    return false;
}

static void serialize_state_to_env(void) {
    char buf[1024];
    size_t off = 0;
    buf[0] = '\0';
    for (int i = 0; i < 8; i++) {
        if (!g_saved[i].valid || g_saved[i].width == 0 || g_saved[i].height == 0) continue;
        int w = snprintf(buf + off, sizeof(buf) - off, "%s%d:%x:%x:%zu:%zu:%zu:%zu:%.2f",
                         off ? "," : "",
                         g_saved[i].isBuiltin ? 1 : 0,
                         g_saved[i].vendor,
                         g_saved[i].model,
                         g_saved[i].width,
                         g_saved[i].height,
                         g_saved[i].pixelWidth,
                         g_saved[i].pixelHeight,
                         g_saved[i].refreshRate);
        if (w <= 0 || (size_t)w >= sizeof(buf) - off) break;
        off += (size_t)w;
    }
    if (off > 0) setenv("XEGFX_SAVED_MODES", buf, 1);
    else unsetenv("XEGFX_SAVED_MODES");

    double now = monotonic_now();
    if (g_last_topo_change > 0.0) {
        double rem = 6.0 - (now - g_last_topo_change);
        if (rem > 0.0) {
            char rbuf[32];
            snprintf(rbuf, sizeof(rbuf), "%.2f", rem > 6.0 ? 6.0 : rem);
            setenv("XEGFX_TOPO_GUARD_REM", rbuf, 1);
        } else {
            unsetenv("XEGFX_TOPO_GUARD_REM");
        }
    } else {
        unsetenv("XEGFX_TOPO_GUARD_REM");
    }

    char bbuf[64];
    snprintf(bbuf, sizeof(bbuf), "%d:%d:%d:%u",
             g_blanked_by_daemon ? 1 : 0,
             g_saved_xeflip_on_blank ? 1 : 0,
             g_clamshell_disabled ? 1 : 0,
             (unsigned)g_clamshell_builtin_id);
    setenv("XEGFX_BLANK_STATE", bbuf, 1);
    persist_blank_state_file();

    if (g_last_reexec_at > 0.0) {
        char tsbuf[32];
        snprintf(tsbuf, sizeof(tsbuf), "%.3f", g_last_reexec_at);
        setenv("XEGFX_LAST_REEXEC", tsbuf, 1);
    } else {
        unsetenv("XEGFX_LAST_REEXEC");
    }
    char skbuf[16];
    snprintf(skbuf, sizeof(skbuf), "%d", g_reexec_streak);
    setenv("XEGFX_REEXEC_STREAK", skbuf, 1);
}

static void restore_state_from_env(void) {
    const char *modesEnv = getenv("XEGFX_SAVED_MODES");
    if (modesEnv && modesEnv[0] != '\0') {
        char copy[1024];
        strlcpy(copy, modesEnv, sizeof(copy));
        int idx = 0;
        char *saveptr = NULL;
        for (char *tok = strtok_r(copy, ",", &saveptr); tok && idx < 8; tok = strtok_r(NULL, ",", &saveptr)) {
            int bi = 0;
            unsigned int vendor = 0, model = 0;
            size_t w = 0, h = 0, pw = 0, ph = 0;
            double hz = 0.0;
            if (sscanf(tok, "%d:%x:%x:%zu:%zu:%zu:%zu:%lf",
                       &bi, &vendor, &model, &w, &h, &pw, &ph, &hz) == 8 &&
                w >= 640 && h >= 480 && pw >= w && ph >= h && hz >= 24.0 && hz <= 500.0) {
                memset(&g_saved[idx], 0, sizeof(g_saved[idx]));
                g_saved[idx].isBuiltin = (bi != 0);
                g_saved[idx].vendor = vendor;
                g_saved[idx].model = model;
                g_saved[idx].width = w;
                g_saved[idx].height = h;
                g_saved[idx].pixelWidth = pw;
                g_saved[idx].pixelHeight = ph;
                g_saved[idx].refreshRate = hz;
                g_saved[idx].valid = true;
                idx++;
            }
        }
        unsetenv("XEGFX_SAVED_MODES");
    }

    const char *remEnv = getenv("XEGFX_TOPO_GUARD_REM");
    if (remEnv && remEnv[0] != '\0') {
        double rem = strtod(remEnv, NULL);
        if (rem > 0.0) {
            if (rem > 6.0) rem = 6.0;
            g_last_topo_change = monotonic_now() - (6.0 - rem);
        }
        unsetenv("XEGFX_TOPO_GUARD_REM");
    }

    const char *blankEnv = getenv("XEGFX_BLANK_STATE");
    char fbuf[64] = "";
    if (!blankEnv || blankEnv[0] == '\0') {
        FILE *bf = fopen(kBlankStatePath, "r");
        if (bf) {
            if (fgets(fbuf, sizeof(fbuf), bf)) blankEnv = fbuf;
            fclose(bf);
        }
    }
    if (blankEnv && blankEnv[0] != '\0') {
        int b = 0, sx = 0, cd = 0;
        unsigned int bid = 0;
        if (sscanf(blankEnv, "%d:%d:%d:%u", &b, &sx, &cd, &bid) == 4) {
            g_blanked_by_daemon = (b != 0);
            g_saved_xeflip_on_blank = (sx != 0);
            g_clamshell_disabled = (cd != 0);
            g_clamshell_builtin_id = (CGDirectDisplayID)bid;
        }
        unsetenv("XEGFX_BLANK_STATE");
    }

    const char *lrEnv = getenv("XEGFX_LAST_REEXEC");
    if (lrEnv && lrEnv[0] != '\0') {
        g_last_reexec_at = strtod(lrEnv, NULL);
        unsetenv("XEGFX_LAST_REEXEC");
    }
    const char *skEnv = getenv("XEGFX_REEXEC_STREAK");
    if (skEnv && skEnv[0] != '\0') {
        g_reexec_streak = atoi(skEnv);
        if (g_reexec_streak < 0) g_reexec_streak = 0;
        unsetenv("XEGFX_REEXEC_STREAK");
    }
    g_wall_check_until = monotonic_now() + 15.0;
}

__attribute__((noreturn))
static void reexec_daemon(bool countTowardsBackoff) {
    if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
        IOServiceClose(g_rtd3_wake_conn);
        g_rtd3_wake_conn = IO_OBJECT_NULL;
    }
    if (countTowardsBackoff) {
        g_last_reexec_at = monotonic_now();
        g_reexec_streak++;
    }
    serialize_state_to_env();
    execv("/Library/XeGfx/desktop/xegfx-displayd", g_orig_argv);
    execv(g_orig_argv[0], g_orig_argv);
    _exit(1);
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

static int run_apply_subcommand(int argc, const char *argv[], bool permanent) {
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
    err = CGCompleteDisplayConfiguration(cfg, permanent ? kCGConfigurePermanently : kCGConfigureForSession);
    if (err != kCGErrorSuccess) {
        dlog("apply-helper(uid=%u): CGCompleteDisplayConfiguration failed (%d)", (unsigned)getuid(), (int)err);
        return 2;
    }
    dlog("apply-helper(uid=%u): %s mode restore committed",
         (unsigned)getuid(), permanent ? "permanent" : "session");
    return 0;
}

static void set_timer_interval(uint64_t ms);
static bool is_display_wrangler_asleep(void);

static bool is_console_screen_locked(void) {
    CFDictionaryRef sess = CGSessionCopyCurrentDictionary();
    if (!sess) return false;
    bool locked = false;
    CFTypeRef lockRef = CFDictionaryGetValue(sess, CFSTR("CGSSessionScreenIsLocked"));
    if (lockRef && CFGetTypeID(lockRef) == CFBooleanGetTypeID() &&
        CFBooleanGetValue((CFBooleanRef)lockRef)) {
        locked = true;
    }
    CFTypeRef consoleRef = CFDictionaryGetValue(sess, kCGSessionOnConsoleKey);
    if (consoleRef && CFGetTypeID(consoleRef) == CFBooleanGetTypeID() &&
        !CFBooleanGetValue((CFBooleanRef)consoleRef)) {
        locked = true;
    }
    CFRelease(sess);
    return locked;
}

static bool dock_has_mismatched_wallpaper(uid_t uid, const CGDirectDisplayID *ids, uint32_t count,
                                          char *desc, size_t descSz) {
    if (g_system_sleeping || is_display_wrangler_asleep() || is_console_screen_locked()) {
        return false;
    }
    pid_t dockPid = find_proc_pid("Dock", uid);
    if (dockPid <= 0) return false;
    CFArrayRef arr = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    if (!arr) return false;
    NSArray *wins = (__bridge NSArray *)arr;
    bool mismatched = false;
    int dockWinCount = 0;
    CGRect wpBounds[64];
    int wpCount = 0;
    for (id item in wins) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *w = (NSDictionary *)item;
        NSNumber *pidNum = w[(id)kCGWindowOwnerPID];
        if (!pidNum || pidNum.intValue != dockPid) continue;
        dockWinCount++;
        NSString *name = w[(id)kCGWindowName];
        NSNumber *layerNum = w[(id)kCGWindowLayer];
        bool isNamedWp = ([name isKindOfClass:[NSString class]] && [name hasPrefix:@"Wallpaper"]);
        bool isLayerWp = (!isNamedWp &&
                          (![name isKindOfClass:[NSString class]] || name.length == 0) &&
                          layerNum && layerNum.intValue <= -2147483620);
        if (!isNamedWp && !isLayerWp) continue;
        CGRect wb = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &wb)) continue;
        if (wb.size.width < 100.0 || wb.size.height < 100.0) continue;
        if (wpCount < 64) {
            wpBounds[wpCount++] = wb;
        }
        if (isNamedWp && [w[(id)kCGWindowIsOnscreen] boolValue]) {
            bool matchedDisplay = false;
            for (uint32_t i = 0; i < count; i++) {
                CGRect db = CGDisplayBounds(ids[i]);
                if (fabs(wb.size.width - db.size.width) <= 4.0 &&
                    fabs(wb.size.height - db.size.height) <= 4.0) {
                    matchedDisplay = true;
                    break;
                }
            }
            if (!matchedDisplay) {
                if (desc && descSz > 0) {
                    snprintf(desc, descSz, "%s %.0fx%.0f", name.UTF8String, wb.size.width, wb.size.height);
                }
                mismatched = true;
                break;
            }
        }
    }
    if (!mismatched && dockWinCount > 0 && !(wpCount == 0 && count <= 1 && boot_age_sec() < 40)) {
        for (uint32_t i = 0; i < count; i++) {
            CGDirectDisplayID d = ids[i];
            if (is_virtual_display(d)) continue;
            if (CGDisplayMirrorsDisplay(d) != kCGNullDirectDisplay) continue;
            CGRect db = CGDisplayBounds(d);
            if (db.size.width < 100.0 || db.size.height < 100.0) continue;
            bool covered = false;
            for (int j = 0; j < wpCount; j++) {
                if (fabs(wpBounds[j].origin.x - db.origin.x) <= 4.0 &&
                    fabs(wpBounds[j].origin.y - db.origin.y) <= 4.0 &&
                    fabs(wpBounds[j].size.width - db.size.width) <= 4.0 &&
                    fabs(wpBounds[j].size.height - db.size.height) <= 4.0) {
                    covered = true;
                    break;
                }
            }
            if (!covered) {
                if (desc && descSz > 0) {
                    snprintf(desc, descSz, "missing %s 0x%x (%.0f,%.0f %.0fx%.0f)",
                             CGDisplayIsBuiltin(d) ? "builtin" : "external",
                             (unsigned)d, db.origin.x, db.origin.y, db.size.width, db.size.height);
                }
                mismatched = true;
                break;
            }
        }
    }
    CFRelease(arr);
    return mismatched;
}

static void apply_display_mode_specs_ex(NSArray<NSString *> *specs, bool permanent) {
    if (specs.count == 0) return;
    uid_t cuid = console_gui_uid();
    const char *flag = permanent ? "--apply" : "--apply-session";
    NSMutableString *cmd = [NSMutableString string];
    if (cuid >= 500) {
        [cmd appendFormat:@"/bin/launchctl asuser %u /Library/XeGfx/desktop/xegfx-displayd %s", (unsigned)cuid, flag];
    } else {
        [cmd appendFormat:@"/Library/XeGfx/desktop/xegfx-displayd %s", flag];
    }
    for (NSString *sp in specs) {
        [cmd appendFormat:@" %@", sp];
    }
    system(cmd.UTF8String);
}

static void apply_display_mode_specs(NSArray<NSString *> *specs) {
    apply_display_mode_specs_ex(specs, true);
}

static bool is_display_wrangler_asleep(void) {
    io_service_t wrangler = IOServiceGetMatchingService(kIOMainPortDefault,
                                                        IOServiceMatching("IODisplayWrangler"));
    if (!wrangler) return false;
    bool asleep = false;
    CFTypeRef pmRef = IORegistryEntryCreateCFProperty(wrangler, CFSTR("IOPowerManagement"),
                                                      kCFAllocatorDefault, 0);
    if (pmRef) {
        if (CFGetTypeID(pmRef) == CFDictionaryGetTypeID()) {
            CFTypeRef curRef = CFDictionaryGetValue((CFDictionaryRef)pmRef, CFSTR("CurrentPowerState"));
            if (curRef && CFGetTypeID(curRef) == CFNumberGetTypeID()) {
                int state = 4;
                if (CFNumberGetValue((CFNumberRef)curRef, kCFNumberIntType, &state)) {
                    asleep = (state < 2);
                }
            }
        }
        CFRelease(pmRef);
    }
    IOObjectRelease(wrangler);
    return asleep;
}

/* True once XeGfxAccel has completed at least one IOP frame on head 4 (safe to leave 1280x800 boot aperture). */
static bool xegfx_iop_is_live(void) {
    return sys_get_int("debug.xegfx_iop", 0) == 1 &&
           sys_get_i64("debug.xegfx_iop_ok_h4", 0) > 0;
}

static bool read_saved_builtin_preset_from_file(const char *path, uint32_t vendor, uint32_t model,
                                                bool preferSingle, size_t *outW, size_t *outH,
                                                size_t *outPW, size_t *outPH, double *outHz) {
    if (!path) return false;
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (![plist isKindOfClass:[NSDictionary class]]) return false;
    id raw = plist[@"DisplayAnyUserSets"] ?: plist[@"DisplaySets"];
    NSArray *sets = nil;
    if ([raw isKindOfClass:[NSDictionary class]]) {
        id cfg = ((NSDictionary *)raw)[@"Configs"];
        if ([cfg isKindOfClass:[NSArray class]]) sets = cfg;
    } else if ([raw isKindOfClass:[NSArray class]]) {
        sets = raw;
    }
    if (!sets || sets.count == 0) return false;

    for (int pass = 0; pass < 2; pass++) {
        if (pass == 0 && !preferSingle) continue;
        for (id item in sets) {
            NSArray *dc = nil;
            if ([item isKindOfClass:[NSDictionary class]]) {
                id cfg = ((NSDictionary *)item)[@"DisplayConfig"];
                if ([cfg isKindOfClass:[NSArray class]]) dc = cfg;
            } else if ([item isKindOfClass:[NSArray class]]) {
                dc = item;
            }
            if (!dc || dc.count == 0) continue;
            if (pass == 0 && dc.count != 1) continue;
            for (id obj in dc) {
                if (![obj isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *entry = (NSDictionary *)obj;
                uint32_t ev = [entry[@"DisplayVendorID"] unsignedIntValue];
                uint32_t em = [entry[@"DisplayProductID"] unsignedIntValue];
                if (ev != vendor || em != model) continue;
                NSDictionary *mode = [entry[@"Mode"] isKindOfClass:[NSDictionary class]] ? entry[@"Mode"] : nil;
                size_t w = [entry[@"Width"] unsignedLongValue];
                size_t h = [entry[@"Height"] unsignedLongValue];
                if ((w == 0 || h == 0) && mode) {
                    w = [mode[@"Width"] unsignedLongValue];
                    h = [mode[@"Height"] unsignedLongValue];
                }
                size_t pw = mode ? [mode[@"kCGDisplayPixelsWide"] unsignedLongValue] : 0;
                size_t ph = mode ? [mode[@"kCGDisplayPixelsHigh"] unsignedLongValue] : 0;
                if (pw == 0 || ph == 0) {
                    double scale = [entry[@"Resolution"] doubleValue];
                    if (scale < 1.0) scale = 1.0;
                    pw = (size_t)llround((double)w * scale);
                    ph = (size_t)llround((double)h * scale);
                }
                double hz = mode ? [mode[@"RefreshRate"] doubleValue] : 0.0;
                if (w < 640 || h < 480 || pw < w || ph < h) continue;
                if (outW) *outW = w;
                if (outH) *outH = h;
                if (outPW) *outPW = pw;
                if (outPH) *outPH = ph;
                if (outHz) *outHz = hz;
                return true;
            }
        }
    }
    return false;
}

static void check_display_modes(bool fromCallback) {
    CGDirectDisplayID ids[12];
    uint32_t count = 0;
    CGError listErr = CGGetActiveDisplayList(12, ids, &count);
    if (listErr != kCGErrorSuccess || count == 0) {
        if (g_system_sleeping || monotonic_now() < g_sleep_wake_grace_until ||
            (listErr == kCGErrorSuccess && count == 0 && is_display_wrangler_asleep())) {
            g_cg_fail_streak = 0;
            return;
        }
        if (!fromCallback && !g_blanked_by_daemon && !g_clamshell_disabled &&
            g_ws_pid > 0 && find_windowserver_pid() == g_ws_pid) {
            const bool earlyBoot = (listErr == kCGErrorSuccess && count == 0 && boot_age_sec() < 25);
            const bool earlyIopLive = earlyBoot && xegfx_iop_is_live();
            g_cg_fail_streak++;
            const int failThresh = earlyBoot ? (earlyIopLive ? 3 : 20) : 4;
            if (g_cg_fail_streak >= failThresh) {
                if (!earlyBoot) {
                    double nowFail = monotonic_now();
                    double minGap = (g_reexec_streak >= 3) ? 60.0 : 10.0;
                    if (g_last_reexec_at > 0.0 && (nowFail - g_last_reexec_at) < minGap) return;
                }
                dlog("watchdog: CGGetActiveDisplayList failed (err=%d count=%u ws=%d iop=%d); re-execing for fresh CGS session",
                     (int)listErr, count, (int)g_ws_pid, (int)earlyIopLive);
                if (earlyIopLive) usleep(100000);
                else if (earlyBoot) usleep(250000);
                else sleep(1);
                reexec_daemon(!earlyBoot);
            }
        }
        return;
    }
    g_cg_fail_streak = 0;

    double now = monotonic_now();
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
    if (anyNullMode) {
        g_any_null_streak++;
        g_healthy_since = 0.0;
    } else {
        g_any_null_streak = 0;
        if (g_healthy_since <= 0.0) g_healthy_since = now;
        else if ((now - g_healthy_since) >= 30.0) g_reexec_streak = 0;
    }

    uid_t curGuiUid = console_gui_uid();
    const bool newPhys = (g_last_phys_sig != 0 && physSig != g_last_phys_sig);
    const bool guiLogin = (g_last_gui_uid == 0 && curGuiUid >= 500);
    if (newPhys || anyNullMode || guiLogin) {
        g_last_topo_change = now;
        g_wall_check_until = now + 15.0;
    }
    const bool wantNullReexec = (anyNullMode && g_any_null_streak >= 2);
    const bool eventDriven = (newPhys || guiLogin);
    if ((eventDriven || wantNullReexec) && !fromCallback && !hasVirtual &&
        !g_blanked_by_daemon && !g_clamshell_disabled && boot_age_sec() >= 10) {
        double minGap = (g_reexec_streak >= 3) ? 60.0 : 10.0;
        if (eventDriven || g_last_reexec_at <= 0.0 || (now - g_last_reexec_at) >= minGap) {
            dlog("watchdog: CGS session refresh (newPhys=%d anyNull=%d guiLogin=%d uid=%u streak=%d); re-execing",
                 (int)newPhys, (int)anyNullMode, (int)guiLogin, (unsigned)curGuiUid, g_reexec_streak);
            usleep(50000);
            reexec_daemon(!eventDriven);
        }
    }
    if (physSig != 0) {
        if (g_last_phys_sig != 0 && physSig != g_last_phys_sig) g_wall_mismatch_heals = 0;
        g_last_phys_sig = physSig;
    }
    g_last_gui_uid = curGuiUid;
    if (curGuiUid < 500) {
        g_wall_mismatch_since = 0.0;
        g_wall_mismatch_heals = 0;
    }
    if (anyNullMode) {
        if (now + 2.0 > g_burst_until) g_burst_until = now + 2.0;
        return;
    }

    if (hasVirtual != g_prev_virtual_present) {
        g_prev_virtual_present = hasVirtual;
        g_last_topo_change = now;
        g_wall_check_until = now + 15.0;
        if (hasVirtual) {
            safe_create_flag_file(kSidecarFlag);
            g_pending_avc_cleanup = false;
            dlog("topology: virtual display attached (active displays=%u)", count);
        } else {
            unlink(kSidecarFlag);
            g_virtual_left_at = now;
            g_pending_avc_cleanup = true;
            dlog("topology: virtual display detached (active displays=%u)", count);
        }
    }

    const double guardWindow = hasVirtual ? 8.0 : 6.0;
    const bool inTransitionGuard = (g_last_topo_change > 0.0 && (now - g_last_topo_change) < guardWindow);

    if (!inTransitionGuard) {
        uint32_t physCount = 0;
        for (uint32_t i = 0; i < count; i++) {
            if (!is_virtual_display(ids[i])) physCount++;
        }
        const long age = boot_age_sec();
        if (!g_boot_preset_done && age >= 45) {
            g_boot_preset_done = true;
            setenv("XEGFX_BOOT_PRESET_DONE", "1", 1);
        }
        bool deferForBootSplash = false;
        if (!g_boot_preset_done && !hasVirtual && !g_blanked_by_daemon && !g_clamshell_disabled &&
            age < 25 && installer_progress_onscreen()) {
            deferForBootSplash = true;
            static bool s_logged_ip_wait = false;
            if (!s_logged_ip_wait) {
                s_logged_ip_wait = true;
                dlog("boot: deferring builtin pre-switch while Installer Progress is onscreen");
            }
            set_timer_interval(250);
        }
        const bool wantBootPreset = (!g_boot_preset_done && !hasVirtual && !deferForBootSplash &&
                                     !g_blanked_by_daemon && !g_clamshell_disabled && age < 45);
        static double s_last_boot_apply = 0.0;
        static int s_boot_apply_attempts = 0;
        NSMutableArray<NSString *> *bootSpecs = nil;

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
                size_t curW = w, curH = h, curPW = pw, curPH = ph;
                double curHz = hz;
                if (builtin && wantBootPreset) {
                    size_t tw = 0, th = 0, tpw = 0, tph = 0;
                    double thz = 0.0;
                    bool hasPreset = read_saved_builtin_preset_from_file(kWsPlistPath, vendor, model,
                                                                         physCount == 1, &tw, &th, &tpw, &tph, &thz);
                    if (hasPreset && thz <= 0.0) {
                        thz = max_refresh_for_resolution(d, tw, th, tpw, tph);
                    } else if (!hasPreset && curW <= 1280 && curH <= 800) {
                        double bhz = max_refresh_for_resolution(d, 1920, 1200, 3840, 2400);
                        if (bhz >= 60.0) { tw = 1920; th = 1200; tpw = 3840; tph = 2400; thz = bhz; hasPreset = true; }
                    }
                    if (hasPreset) {
                        bool matchesPreset = (curW == tw && curH == th && curPW == tpw && curPH == tph &&
                                              (thz <= 0.0 || fabs(curHz - thz) <= 2.0));
                        if (matchesPreset) {
                            if (curGuiUid >= 500) {
                                g_boot_preset_done = true;
                                setenv("XEGFX_BOOT_PRESET_DONE", "1", 1);
                                dlog("boot: preset active [builtin 0x%x:%x]: %zux%zu (%zux%zu px) @ %.1f Hz (uid=%u)",
                                     vendor, model, curW, curH, curPW, curPH, curHz, (unsigned)curGuiUid);
                            }
                        } else {
                            CGDisplayModeRef target = copy_best_matching_mode(d, tw, th, tpw, tph, thz);
                            if (target) {
                                w = tw; h = th; pw = tpw; ph = tph; hz = thz;
                                if (!fromCallback && xegfx_iop_is_live()) {
                                    const int maxAttempts = (curGuiUid >= 500) ? 5 : 3;
                                    if (s_boot_apply_attempts < maxAttempts && (now - s_last_boot_apply) >= 0.4) {
                                        s_last_boot_apply = now;
                                        s_boot_apply_attempts++;
                                        if (!bootSpecs) bootSpecs = [NSMutableArray array];
                                        [bootSpecs addObject:[NSString stringWithFormat:@"%u:%zu:%zu:%zu:%zu:%.2f",
                                                              (unsigned)d, tw, th, tpw, tph, thz]];
                                        dlog("boot: pre-switching builtin 0x%x from %zux%zu@%.1fHz -> %zux%zu(%zux%zupx)@%.1fHz (uid=%u, attempt=%d)",
                                             (unsigned)d, curW, curH, curHz, tw, th, tpw, tph, thz,
                                             (unsigned)curGuiUid, s_boot_apply_attempts);
                                    } else if (curGuiUid >= 500 && s_boot_apply_attempts >= maxAttempts) {
                                        g_boot_preset_done = true;
                                        setenv("XEGFX_BOOT_PRESET_DONE", "1", 1);
                                        dlog("boot: preset restore exhausted (%d attempts); keeping %zux%zu@%.1fHz",
                                             s_boot_apply_attempts, curW, curH, curHz);
                                    }
                                }
                                CFRelease(target);
                            } else if (curGuiUid >= 500) {
                                g_boot_preset_done = true;
                                setenv("XEGFX_BOOT_PRESET_DONE", "1", 1);
                            }
                        }
                    } else if (curGuiUid >= 500) {
                        g_boot_preset_done = true;
                        setenv("XEGFX_BOOT_PRESET_DONE", "1", 1);
                    }
                } else if (sm->width == 0 && hz <= 61.0) {
                    double mhz = max_refresh_for_resolution(d, w, h, pw, ph);
                    if (mhz > 100.0) {
                        hz = mhz;
                        if (builtin && !fromCallback && xegfx_iop_is_live()) {
                            if (!bootSpecs) bootSpecs = [NSMutableArray array];
                            [bootSpecs addObject:[NSString stringWithFormat:@"%u:%zu:%zu:%zu:%zu:%.2f",
                                                  (unsigned)d, w, h, pw, ph, hz]];
                            dlog("boot: promoting builtin 0x%x from %.1fHz -> %zux%zu(%zux%zupx)@%.1fHz",
                                 (unsigned)d, curHz, w, h, pw, ph, hz);
                        }
                    }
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
        if (bootSpecs.count > 0) {
            apply_display_mode_specs_ex(bootSpecs, false);
            if (now + 2.0 > g_burst_until) g_burst_until = now + 2.0;
            if (now + 15.0 > g_wall_check_until) g_wall_check_until = now + 15.0;
            set_timer_interval(100);
        }
        if (curGuiUid >= 500 && !g_blanked_by_daemon && !g_clamshell_disabled &&
            !g_system_sleeping && now >= (g_sleep_wake_grace_until - 3.0) &&
            g_wall_mismatch_heals < 2 && now < g_wall_check_until) {
            char mmDesc[96] = "";
            if (dock_has_mismatched_wallpaper(curGuiUid, ids, count, mmDesc, sizeof(mmDesc))) {
                if (g_wall_mismatch_since == 0.0) g_wall_mismatch_since = now;
                if ((now - g_wall_mismatch_since) >= 1.5 && (now - g_wall_mismatch_last_heal) >= 5.0) {
                    g_wall_mismatch_heals++;
                    g_wall_mismatch_since = 0.0;
                    g_wall_mismatch_last_heal = now;
                    char cmd[320];
                    snprintf(cmd, sizeof(cmd),
                             "/usr/bin/pkill -KILL -u %u -x WallpaperImageExtension >/dev/null 2>&1; "
                             "/usr/bin/pkill -KILL -u %u -x WallpaperAgent >/dev/null 2>&1; "
                             "/usr/bin/pkill -KILL -u %u -x Dock >/dev/null 2>&1",
                             (unsigned)curGuiUid, (unsigned)curGuiUid, (unsigned)curGuiUid);
                    system(cmd);
                    dlog("wallpaper: recycled mismatched Dock %s (uid=%u, attempt=%d)",
                         mmDesc, (unsigned)curGuiUid, g_wall_mismatch_heals);
                }
            } else {
                g_wall_mismatch_since = 0.0;
            }
        }
        (void)fromCallback;
        return;
    }

    /* Transition guard window: protect physical displays from fallback downgrade while capping retries */
    if (g_guard_epoch_topo != g_last_topo_change) {
        g_guard_epoch_topo = g_last_topo_change;
        g_guard_epoch_attempts = 0;
    }
    if (g_guard_epoch_attempts >= 3) return;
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
                    bool alreadyBest = (tw == curW && th == curH && tpw == curPW && tph == curPH &&
                                        fabs(thz - curHz) < 0.5);
                    if (!alreadyBest) {
                        [specs addObject:[NSString stringWithFormat:@"%u:%zu:%zu:%zu:%zu:%.2f",
                                          (unsigned)d, tw, th, tpw, tph, thz]];
                        dlog("restoring %s display 0x%x from %zux%zu@%.1fHz -> %zux%zu(%zux%zupx)@%.1fHz",
                             builtin ? "builtin" : "external", d, curW, curH, curHz,
                             tw, th, tpw, tph, thz);
                    }
                    CFRelease(target);
                }
            }
        }
        CFRelease(cur);
    }

    if (specs.count > 0) {
        g_guard_epoch_attempts++;
        apply_display_mode_specs(specs);
    }
}

static void display_reconfig_cb(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)display; (void)userInfo;
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    if (!g_reconfig_timer) {
        g_reconfig_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(g_reconfig_timer, ^{
            @autoreleasepool {
                check_display_modes(true);
            }
        });
        dispatch_resume(g_reconfig_timer);
    }
    dispatch_source_set_timer(g_reconfig_timer,
                              dispatch_time(DISPATCH_TIME_NOW, 350 * (int64_t)NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER,
                              50 * NSEC_PER_MSEC);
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
    double now = monotonic_now();
    if (g_cached_idle_limit >= 0 && (now - g_cached_idle_checked_at) < 30.0) {
        return g_cached_idle_limit;
    }
    g_cached_idle_checked_at = now;
    struct stat st;
    if (stat(kIdleCfgPath, &st) == 0) {
        if (g_cached_idle_limit < 0 || st.st_mtimespec.tv_sec != g_cached_idle_mtime) {
            FILE *f = fopen(kIdleCfgPath, "r");
            if (f) {
                int v = -1;
                int ok = fscanf(f, "%d", &v);
                fclose(f);
                if (ok == 1) {
                    g_cached_idle_limit = v < 0 ? 0 : v;
                    g_cached_idle_mtime = st.st_mtimespec.tv_sec;
                    return g_cached_idle_limit;
                }
            }
        } else {
            return g_cached_idle_limit;
        }
    }
    int bootIdle = read_bootarg_idle_sec();
    g_cached_idle_limit = (bootIdle >= 0) ? bootIdle : 1200; /* Default 20 minutes OLED burn-in protection */
    return g_cached_idle_limit;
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
    double now = monotonic_now();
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

static bool is_contiguous_head_mask(int pub) {
    return pub > 0 && ((((unsigned)pub) & (((unsigned)pub) + 1u)) == 0);
}

static int nv_expected_fb_count(void) {
    int best = 1;
    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("NVRMDisplay"), &it) != KERN_SUCCESS) {
        return best;
    }
    for (io_service_t nub; (nub = IOIteratorNext(it)); IOObjectRelease(nub)) {
        CFTypeRef cd = IORegistryEntryCreateCFProperty(nub, CFSTR("connected-displays"), kCFAllocatorDefault, 0);
        if (cd) {
            int v = 0;
            if (CFGetTypeID(cd) == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)cd, kCFNumberIntType, &v);
            CFRelease(cd);
            if (v >= 1 && v <= 4 && v > best) best = v;
        }
    }
    IOObjectRelease(it);
    return best;
}

static void ensure_late_nvaccel_pipe_armed(bool forceImmediate) {
    const int pub = sys_get_int("debug.nvaccel_heads_published", 0);
    if (!is_contiguous_head_mask(pub)) return;

    static int s_last_pub = 0;
    static double s_pub_stable_since = 0.0;
    const double now = monotonic_now();
    if (pub != s_last_pub) {
        s_last_pub = pub;
        s_pub_stable_since = now;
    }

    const int piped = sys_get_int("debug.nvaccel_heads_piped", 0);
    const int agdc  = sys_get_int("debug.nvrmfb_agdc", 0);
    const int iop   = sys_get_int("debug.nvaccel_iop", 0);
    const bool needPipe = ((pub & ~piped) != 0);
    const bool needAgdc = (agdc != 1);
    const bool needIop  = (iop != 1);
    if (!needPipe && !needAgdc && !needIop) return;

    if (!forceImmediate) {
        const int wantHeads = nv_expected_fb_count();
        if (__builtin_popcount((unsigned)pub) < wantHeads && (now - s_pub_stable_since) < 1.5) {
            return;
        }
        if (sys_get_int("debug.legionhybrid_armed", 0) == 1 && (now - s_pub_stable_since) < 1.2) {
            return;
        }
    }

    if (needPipe) {
        sys_set_int("debug.nvaccelfb", 4);
    }
    if (needAgdc) {
        sys_set_int("debug.nvrmfb_agdc_k5", 1);
        sys_set_int("debug.nvrmfb_agdc", 1);
    }
    if (needIop) {
        sys_set_int("debug.nvaccel_iop", 1);
    }
    char fbmap[192] = "";
    sys_get_str("debug.nvrmfb_agdc_fbmap", fbmap, sizeof(fbmap));
    dlog("hotplug: armed late NVAccel display pipe (pub=0x%x piped=0x%x agdc=%d iop=%d fbmap=\"%s\")",
         pub, sys_get_int("debug.nvaccel_heads_piped", 0),
         sys_get_int("debug.nvrmfb_agdc", 0), sys_get_int("debug.nvaccel_iop", 0),
         fbmap);
}

static int g_last_promo_ac = -1;

static int detect_ac_power(void) {
    char sbuf[512];
    size_t sz = sizeof(sbuf) - 1;
    if (sysctlbyname("debug.legionec.status", sbuf, &sz, NULL, 0) == 0 && sz > 0) {
        sbuf[sz] = '\0';
        if (strstr(sbuf, ", ac 1")) return 1;
        if (strstr(sbuf, ", ac 0")) return 0;
    }
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    if (!blob) return -1;
    CFStringRef t = IOPSGetProvidingPowerSourceType(blob);
    int ac = -1;
    if (t) {
        if (CFStringCompare(t, CFSTR(kIOPMACPowerKey), 0) == kCFCompareEqualTo) ac = 1;
        else if (CFStringCompare(t, CFSTR(kIOPMBatteryPowerKey), 0) == kCFCompareEqualTo) ac = 0;
    }
    CFRelease(blob);
    return ac;
}

static void sync_promotion_power_policy(void) {
    double now = monotonic_now();
    if (!g_power_source_dirty && (now - g_last_power_check_at) < 30.0) return;
    g_power_source_dirty = false;
    g_last_power_check_at = now;
    if (sys_get_int("debug.legionhybrid_mux_state", 1) == 2) return;
    int ac = detect_ac_power();
    if (ac < 0) return;
    if (ac == g_last_promo_ac) return;
    g_last_promo_ac = ac;
    if (access("/Library/XeGfx/desktop/promotion-manual", F_OK) != 0) {
        int cur = sys_get_int("debug.xeintelfb_promotion", -1);
        int want = (ac == 1) ? 0 : 1;
        if (cur >= 0 && cur != want && sys_set_int("debug.xeintelfb_promotion", want)) {
            dlog("promotion: power=%s -> debug.xeintelfb_promotion %d -> %d",
                 ac ? "AC (locked 165Hz)" : "Battery (adaptive 60-165Hz)", cur, want);
        }
    }
    if (access("/Library/XeGfx/desktop/slpc-manual", F_OK) != 0 &&
        sys_get_int("debug.xegfx_stage", 0) >= 7 &&
        sys_get_int("debug.xegfx_running", 0) == 0) {
        int wantMinMhz = (ac == 1) ? 1850 : 550;
        int curMinMhz = sys_get_int("debug.xegfx_min_mhz", -1);
        if (curMinMhz >= 0 && curMinMhz != wantMinMhz && sys_set_int("debug.xegfx_min_mhz", wantMinMhz)) {
            dlog("slpc: power=%s -> debug.xegfx_min_mhz %d -> %d",
                 ac ? "AC (locked 1850MHz)" : "Battery (550MHz min)", curMinMhz, wantMinMhz);
        }
    }
}

static int compute_ec_epp(int mode, int ac) {
    if (!ac) {
        if (mode == 1) return 184;
        if (mode == 3) return 84;
        return 128;
    }
    switch (mode) {
        case 1: return 153;
        case 2: return 64;
        case 3: return 32;
        case 0xE0: return 0;
        case 0xFF: return 32;
        default: return 64;
    }
}

static void sync_legionec_epp(long bootAge) {
    if (bootAge < 35) return;
    if (sys_get_int("debug.legionec.epp", 0) != 1) return;

    int eppSeq = sys_get_int("debug.legionec.epp_seq", -1);
    if (eppSeq >= 0) {
        if (eppSeq == g_last_ec_epp_seq) return;
        int wantEpp = sys_get_int("debug.legionec.target_epp", -1);
        if (wantEpp < 0 || wantEpp > 255) return;
        int curEpp = sys_get_int("debug.legioncpu.epp", -1);
        if (curEpp < 0) return;
        bool applied = (curEpp == wantEpp);
        if (!applied && sys_set_int("debug.legioncpu.epp", wantEpp)) {
            dlog("ec-epp: synced debug.legioncpu.epp %d -> %d (seq=%d)", curEpp, wantEpp, eppSeq);
            applied = true;
        }
        if (applied) g_last_ec_epp_seq = eppSeq;
        return;
    }

    char sbuf[512];
    size_t sz = sizeof(sbuf) - 1;
    if (sysctlbyname("debug.legionec.status", sbuf, &sz, NULL, 0) != 0 || sz == 0) return;
    sbuf[sz] = '\0';

    unsigned int modeU = 0;
    int ac = -1, wakes = -1;
    if (sscanf(sbuf, "mode 0x%x", &modeU) != 1) return;
    const char *pAc = strstr(sbuf, ", ac ");
    if (!pAc || sscanf(pAc, ", ac %d", &ac) != 1) return;
    const char *pWakes = strstr(sbuf, ", wakes ");
    if (!pWakes || sscanf(pWakes, ", wakes %d", &wakes) != 1) return;

    int mode = (int)modeU;
    if (mode == g_last_ec_fb_mode && ac == g_last_ec_fb_ac && wakes == g_last_ec_fb_wakes) return;

    int wantEpp = compute_ec_epp(mode, ac);
    int curEpp = sys_get_int("debug.legioncpu.epp", -1);
    if (curEpp < 0) return;
    bool applied = (curEpp == wantEpp);
    if (!applied && sys_set_int("debug.legioncpu.epp", wantEpp)) {
        dlog("ec-epp: synced debug.legioncpu.epp %d -> %d (mode=0x%x ac=%d)", curEpp, wantEpp, mode, ac);
        applied = true;
    }
    if (applied) {
        g_last_ec_fb_mode = mode;
        g_last_ec_fb_ac = ac;
        g_last_ec_fb_wakes = wakes;
    }
}

static void update_steady_timer(long age, bool wantBlank) {
    if (wantBlank) {
        set_timer_interval(250); /* Fast 250ms wake poll while blanked */
        return;
    }
    const double now = monotonic_now();
    const bool burstPoll = (now < g_burst_until);
    const bool earlyBoot = (age >= 0 && age < 25);
    const bool fastPoll = (g_rtd3_wake_conn != IO_OBJECT_NULL);
    set_timer_interval(burstPoll ? 100 : (earlyBoot ? 200 : (fastPoll ? 500 : 1500)));
}

static void check_hotplug_and_oled(void) {
    const bool extNow = nv_has_external_display();
    const long age = boot_age_sec();
    sync_promotion_power_policy();
    sync_legionec_epp(age);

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
            g_rtd3_wake_started = monotonic_now();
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
        double now = monotonic_now();
        if (!g_rtd3_fbprobed && (now - g_rtd3_wake_started) >= 1.2 &&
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

    if (age >= 35) {
        ensure_late_nvaccel_pipe_armed(false);
    }

    /* Recover if NVRMNVDAFramebuffer wedged in IOFB0Hz=Yes without an active WindowServer shared client */
    if (!extNow && age >= 85 && sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0 &&
        nv_has_wedged_external_fb()) {
        double now = monotonic_now();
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
                double nowTopo = monotonic_now();
                g_last_topo_change = nowTopo;
                g_wall_check_until = nowTopo + 15.0;
                g_burst_until = nowTopo + 6.0;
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

    /* 2. RTD3 idle cleanup after Sidecar disconnects when dGPU is awake (D0) */
    if (g_pending_avc_cleanup && !g_prev_virtual_present && !extNow &&
        (monotonic_now() - g_virtual_left_at) >= 3.0) {
        g_pending_avc_cleanup = false;
        if (access(kRtd3OnPath, F_OK) == 0 && sys_get_int("debug.legionhybrid_rtd3_state", 3) == 0) {
            dlog("rtd3: virtual display closed with dGPU in D0; recycling idle avconferenced");
            system("/usr/bin/killall -9 avconferenced SidecarDisplayAgent >/dev/null 2>&1");
        }
    }

    /* 3. Clamshell Mode & Idle OLED 0-Nit Auto-Blanking */
    bool clamshell = false;
    double idleSec = 0.0;
    if (!read_iopm_state(&clamshell, &idleSec)) {
        update_steady_timer(age, false);
        return;
    }

    const bool clamshellAllowed = (access(kClamshellOff, F_OK) != 0);
    const bool wantClamshellOffline = clamshell && clamshellAllowed && extNow;
    const bool wantClamshellBlank = clamshell && clamshellAllowed && (extNow || g_prev_virtual_present);
    const double nowPm = monotonic_now();

    /* Restore builtin display even if debug.xeintelfb_blank is absent; only clear flag on success. */
    if (!wantClamshellOffline && g_clamshell_disabled) {
        if (nowPm >= g_clamshell_reenable_next_at) {
            bool ok = (g_clamshell_builtin_id == 0) || invoke_set_display_enabled(g_clamshell_builtin_id, true);
            if (ok) {
                g_clamshell_disabled = false;
                g_clamshell_reenable_backoff = 1.0;
                g_clamshell_reenable_next_at = 0.0;
                g_last_topo_change = nowPm;
                g_wall_check_until = nowPm + 15.0;
                persist_blank_state_file();
                dlog("clamshell: restored builtin display 0x%x online [lid_closed=%d ext=%d]",
                     (unsigned)g_clamshell_builtin_id, (int)clamshell, (int)extNow);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    @autoreleasepool { check_display_modes(true); }
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1300 * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    @autoreleasepool { check_display_modes(true); }
                });
            } else {
                dlog("clamshell: restore builtin 0x%x failed; retrying in %.0fs",
                     (unsigned)g_clamshell_builtin_id, g_clamshell_reenable_backoff);
                g_clamshell_reenable_next_at = nowPm + g_clamshell_reenable_backoff;
                g_clamshell_reenable_backoff *= 2.0;
                if (g_clamshell_reenable_backoff > 16.0) g_clamshell_reenable_backoff = 16.0;
            }
        }
    } else if (!g_clamshell_disabled) {
        g_clamshell_reenable_backoff = 1.0;
        g_clamshell_reenable_next_at = 0.0;
    }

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
    if (curBlank < 0) {
        update_steady_timer(age, false);
        return;
    }

    if (wantBlank) {
        if (curBlank == 0) {
            if (sys_get_int("debug.nvaccel_xeflip", 0) == 1) {
                sys_set_int("debug.nvaccel_xeflip", 0);
                g_saved_xeflip_on_blank = true;
            }
            if (sys_set_int("debug.xeintelfb_blank", 1)) {
                g_blanked_by_daemon = true;
                persist_blank_state_file();
                dlog("oled: blanked internal panel (0 nits) [reason=%s clamshell=%d idle=%.0fs]",
                     wantClamshellBlank ? "clamshell" : "idle", (int)clamshell, idleSec);
            } else if (g_saved_xeflip_on_blank) {
                sys_set_int("debug.nvaccel_xeflip", 1);
                g_saved_xeflip_on_blank = false;
            }
        }
        if (wantClamshellOffline && !g_clamshell_disabled) {
            if (nowPm >= g_clamshell_disable_next_at) {
                CGDirectDisplayID bid = find_builtin_display_id();
                if (bid != 0 && invoke_set_display_enabled(bid, false)) {
                    g_clamshell_builtin_id = bid;
                    g_clamshell_disabled = true;
                    g_clamshell_disable_backoff = 1.0;
                    g_clamshell_disable_next_at = 0.0;
                    persist_blank_state_file();
                    dlog("clamshell: disabled builtin display 0x%x -> external promoted to sole primary", (unsigned)bid);
                } else {
                    dlog("clamshell: disable builtin failed; backing off %.0fs", g_clamshell_disable_backoff);
                    g_clamshell_disable_next_at = nowPm + g_clamshell_disable_backoff;
                    g_clamshell_disable_backoff *= 2.0;
                    if (g_clamshell_disable_backoff > 30.0) g_clamshell_disable_backoff = 30.0;
                }
            }
        } else {
            g_clamshell_disable_backoff = 1.0;
            g_clamshell_disable_next_at = 0.0;
        }
        update_steady_timer(age, true);
    } else {
        g_clamshell_disable_backoff = 1.0;
        g_clamshell_disable_next_at = 0.0;
        if (g_blanked_by_daemon || g_saved_xeflip_on_blank) {
            bool unblankOk = (curBlank == 0 || !g_blanked_by_daemon);
            if (!unblankOk) {
                unblankOk = sys_set_int("debug.xeintelfb_blank", 0);
            }
            if (unblankOk) {
                if (g_saved_xeflip_on_blank) {
                    sys_set_int("debug.nvaccel_xeflip", 1);
                    g_saved_xeflip_on_blank = false;
                }
                g_blanked_by_daemon = false;
                persist_blank_state_file();
                dlog("oled: woke internal panel [clamshell=%d idle=%.1fs curBlank=%d]", (int)clamshell, idleSec, curBlank);
            }
        }
        update_steady_timer(age, false);
    }
}

static void schedule_hotplug_burst(const char *why) {
    (void)why;
    const double now = monotonic_now();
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
        int hpdSeq = sys_get_int("debug.legionhybrid_hpd_seq", -1);
        if (hpdSeq >= 0 && g_last_hpd_seq >= 0 && hpdSeq == g_last_hpd_seq) {
            return; /* Ignore unrelated IOResources property changes */
        }
        schedule_hotplug_burst("IOResources HPD notify");
    }
}

static void on_power_source_change(void *ctx) {
    (void)ctx;
    g_power_source_dirty = true;
    g_last_promo_ac = -1;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            sync_promotion_power_policy();
        }
    });
}

static void drain_io_iterator(io_iterator_t it) {
    for (io_object_t obj; (obj = IOIteratorNext(it)); IOObjectRelease(obj)) {}
}

static void on_iokit_match(void *refcon, io_iterator_t iterator) {
    const char *why = (const char *)refcon;
    drain_io_iterator(iterator);
    schedule_hotplug_burst(why ? why : "IOKit match");
}

static bool wake_dgpu_to_d0_sync(int timeout_ms) {
    if (sys_get_int("debug.legionhybrid_rtd3_state", 0) != 3) return true;
    io_service_t nvr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVRM"));
    if (nvr) {
        io_connect_t conn = IO_OBJECT_NULL;
        if (IOServiceOpen(nvr, mach_task_self(), 0, &conn) == KERN_SUCCESS && conn != IO_OBJECT_NULL) {
            int steps = (timeout_ms + 49) / 50;
            if (steps < 1) steps = 1;
            for (int i = 0; i < steps; i++) {
                if (sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0) break;
                usleep(50000);
            }
            IOServiceClose(conn);
        }
        usleep(100000);
        IOObjectRelease(nvr);
    }
    return sys_get_int("debug.legionhybrid_rtd3_state", 0) == 0;
}

static void on_system_power_event(void *refcon, io_service_t service, natural_t messageType, void *messageArgument) {
    (void)refcon; (void)service;
    switch (messageType) {
        case kIOMessageCanSystemSleep:
            if (g_pm_root_port != IO_OBJECT_NULL) {
                IOAllowPowerChange(g_pm_root_port, (long)messageArgument);
            }
            break;
        case kIOMessageSystemWillSleep:
            g_system_sleeping = true;
            g_cg_fail_streak = 0;
            if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
                IOServiceClose(g_rtd3_wake_conn);
                g_rtd3_wake_conn = IO_OBJECT_NULL;
            }
            if (sys_get_int("debug.legionhybrid_rtd3_state", 0) == 3) {
                dlog("pm: WillSleep while dGPU in D3cold -> waking to D0 before NVRM suspend");
                bool ok = wake_dgpu_to_d0_sync(3500);
                dlog("pm: WillSleep D3cold->D0 ok=%d (rtd3_state=D%d)",
                     (int)ok, sys_get_int("debug.legionhybrid_rtd3_state", -1));
            }
            if (g_pm_root_port != IO_OBJECT_NULL) {
                IOAllowPowerChange(g_pm_root_port, (long)messageArgument);
            }
            break;
        case kIOMessageSystemHasPoweredOn: {
            const double wakeNow = monotonic_now();
            g_system_sleeping = false;
            g_last_promo_ac = -1;
            g_power_source_dirty = true;
            g_sleep_wake_grace_until = wakeNow + 6.0;
            g_wall_mismatch_heals = 0;
            g_wall_mismatch_since = 0.0;
            if (wakeNow + 25.0 > g_wall_check_until) g_wall_check_until = wakeNow + 25.0;
            g_cg_fail_streak = 0;
            dlog("pm: HasPoweredOn -> scheduling hotplug/mode burst");
            schedule_hotplug_burst("system wake");
            break;
        }
        default:
            break;
    }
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

    g_ps_notify_src = IOPSNotificationCreateRunLoopSource(on_power_source_change, NULL);
    if (g_ps_notify_src) {
        CFRunLoopAddSource(CFRunLoopGetMain(), g_ps_notify_src, kCFRunLoopCommonModes);
    }

    g_pm_root_port = IORegisterForSystemPower(NULL, &g_pm_notify_port, on_system_power_event, &g_pm_notifier);
    if (g_pm_root_port != IO_OBJECT_NULL && g_pm_notify_port) {
        CFRunLoopSourceRef pmSrc = IONotificationPortGetRunLoopSource(g_pm_notify_port);
        if (pmSrc) CFRunLoopAddSource(CFRunLoopGetMain(), pmSrc, kCFRunLoopCommonModes);
        dlog("pm: registered IORegisterForSystemPower");
    } else {
        dlog("pm: IORegisterForSystemPower FAILED");
    }
}

static void clean_exit_handler(void) {
    if (g_pm_notifier != IO_OBJECT_NULL) {
        IODeregisterForSystemPower(&g_pm_notifier);
        g_pm_notifier = IO_OBJECT_NULL;
    }
    if (g_pm_notify_port) {
        IONotificationPortDestroy(g_pm_notify_port);
        g_pm_notify_port = NULL;
    }
    if (g_pm_root_port != IO_OBJECT_NULL) {
        IOServiceClose(g_pm_root_port);
        g_pm_root_port = IO_OBJECT_NULL;
    }
    if (g_ps_notify_src) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), g_ps_notify_src, kCFRunLoopCommonModes);
        CFRelease(g_ps_notify_src);
        g_ps_notify_src = NULL;
    }
    if (g_rtd3_wake_conn != IO_OBJECT_NULL) {
        IOServiceClose(g_rtd3_wake_conn);
        g_rtd3_wake_conn = IO_OBJECT_NULL;
    }
    /* Fast sysctl unblank FIRST so ExitTimeOut cannot leave the panel dark;
       never write debug.nvaccel_xeflip=1 here to avoid racing shutdown-quiesce.sh. */
    if (g_blanked_by_daemon) {
        sys_set_int("debug.xeintelfb_blank", 0);
        g_blanked_by_daemon = false;
        g_saved_xeflip_on_blank = false;
    }
    unlink(kBlankStatePath);
    if (g_clamshell_disabled && g_clamshell_builtin_id != 0) {
        invoke_set_display_enabled(g_clamshell_builtin_id, true);
        g_clamshell_disabled = false;
    }
    dlog("daemon exiting cleanly on signal");
    _exit(0);
}

#ifndef XEGFX_DISPLAYD_UNIT_TEST
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        g_orig_argv = (char **)argv;
        if (argc >= 2 && strcmp(argv[1], "--apply") == 0) {
            return run_apply_subcommand(argc, argv, true);
        }
        if (argc >= 2 && strcmp(argv[1], "--apply-session") == 0) {
            return run_apply_subcommand(argc, argv, false);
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
                int pub = sys_get_int("debug.nvaccel_heads_published", 0);
                int want = nv_expected_fb_count();
                if (is_contiguous_head_mask(pub) &&
                    (__builtin_popcount((unsigned)pub) >= want || i >= 30)) {
                    break;
                }
                usleep(50000);
            }
            ensure_late_nvaccel_pipe_armed(true);
            IOServiceClose(g_rtd3_wake_conn);
            g_rtd3_wake_conn = IO_OBJECT_NULL;
            return 0;
        }
        trim_log_once();
        restore_state_from_env();
        const char *doneEnv = getenv("XEGFX_BOOT_PRESET_DONE");
        g_boot_preset_done = (doneEnv && doneEnv[0] == '1') || (boot_age_sec() >= 45);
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
        check_display_modes(false);
        check_hotplug_and_oled();

        /* Watch WindowServer exit via kqueue/DISPATCH_SOURCE_TYPE_PROC instead of scanning KERN_PROC_ALL every tick */
        g_ws_proc_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)g_ws_pid,
                                               DISPATCH_PROC_EXIT, dispatch_get_main_queue());
        if (g_ws_proc_src) {
            dispatch_source_set_event_handler(g_ws_proc_src, ^{
                @autoreleasepool {
                    dlog("watchdog: WindowServer pid=%d exited; waiting 2s before re-execing for fresh CGS session", (int)g_ws_pid);
                    sleep(2);
                    reexec_daemon(false);
                }
            });
            dispatch_resume(g_ws_proc_src);
        }

        g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(g_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(g_timer_ms * NSEC_PER_MSEC)),
                                  g_timer_ms * NSEC_PER_MSEC,
                                  100 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(g_timer, ^{
            @autoreleasepool {
                if (!g_ws_proc_src) {
                    pid_t curWs = find_windowserver_pid();
                    if (curWs > 0 && g_ws_pid > 0 && curWs != g_ws_pid) {
                        dlog("watchdog: WindowServer restarted (pid %d -> %d); waiting 2s before re-execing for fresh CGS session",
                             (int)g_ws_pid, (int)curWs);
                        sleep(2);
                        reexec_daemon(false);
                    }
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
#endif
