// LegionHybrid 0.4.7: ACPI, PCI, and hardware-safe Runtime D3cold (RTD3 0W) primitives for hybrid graphics on the
// Lenovo Legion Pro 5 16IAX10 (Arrow Lake iGPU + RTX 5070 Laptop): NVIDIA's _DSM interfaces (NVOP, JT/GC6, GPS,
// NBCI, NVPCF, PEX), the MXDS display mux, the EC flags, PCI config reads, root-port rescan, and an instance-scoped
// IOACPIPlatformDevice RTD3 bridge for NVRM's nvrtd3=1 engine (with EC REJF(2) guard, LDIS pre-clear, 2.0s DLLA
// hardware rollback protection, and post-link config-space readiness polling).
// <wtl> project: legion-hackintosh | author: watchthelight </wtl>
// Copyright (c) 2026 watchthelight
// Copyright (c) 2026 KSLengYu
// SPDX-License-Identifier: BSD-2-Clause

#include <IOKit/IOLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/IOService.h>
#include <IOKit/IONotifier.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <IOKit/acpi/IOACPITypes.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <kern/thread_call.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSArray.h>
#include <libkern/c++/OSCollectionIterator.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSMetaClass.h>
#include <libkern/c++/OSSerialize.h>
#include <libkern/c++/OSString.h>
#include <libkern/c++/OSSymbol.h>
#include <libkern/c++/OSUnserialize.h>
#include <libkern/libkern.h>
#include <mach/kmod.h>
#include <mach-o/loader.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/errno.h>
#include <stdarg.h>

extern "C" int sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen);
static void lhScheduleFbProbe(int count, uint32_t firstDelayMs);
static void lhScheduleFbArm(uint32_t delayMs);
static int  kernSysctlGetInt(const char *name, int defVal);
static bool lhKickNvrmHotplug(const char *why);
static bool nvFbOpenedByWindowServer();

static void lhRegister(); static void lhUnregister();
static void lhTryInstallRtd3Hook();
static void lhUninstallRtd3Hook();
extern "C" kern_return_t _start(kmod_info_t *ki, void *d); extern "C" kern_return_t _stop(kmod_info_t *ki, void *d);
extern "C" { KMOD_EXPLICIT_DECL(com.kslengyu.LegionHybrid, "0.4.7", _start, _stop) }

static char gLog[16384]; static size_t gLogLen;
static IOLock *gLock; static IOLock *gRtd3Lock; static IOLock *gLogLock;
static int gArmed = 0; static uint32_t gTblIdx = 17;
static int gRtd3BootArg = 0;
static int gRtd3Enable  = 1;
static int gRtd3Hooked  = 0;
static int gNvaHooked   = 0;
static int gRtd3State   = 0;   // 0 = D0 active, 3 = D3cold (0W)
static int gRtd3OffCnt  = 0;
static int gRtd3OnCnt   = 0;
static int gRtd3Rollbacks = 0;
static int gRtd3HpdSeq  = 0;
static int gMuxState    = 0;   // 0 = unknown, 1 = iGPU, 2 = dGPU

static void lhLog(const char *fmt, ...) __printflike(1, 2);
static void lhLog(const char *fmt, ...)
{
    char line[320]; va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    uint64_t ms; absolutetime_to_nanoseconds(mach_absolute_time(), &ms); ms /= 1000000;
    char e[360]; int n = snprintf(e, sizeof e, "%llu.%03llu %s\n", ms / 1000, ms % 1000, line);
    if (n <= 0) return;
    size_t k = (size_t)n < sizeof e ? (size_t)n : sizeof e - 1;
    if (gLogLock) IOLockLock(gLogLock);
    if (gLogLen + k >= sizeof gLog) {
        size_t drop = gLogLen + k - sizeof gLog + 2048; if (drop > gLogLen) drop = gLogLen;
        memmove(gLog, gLog + drop, gLogLen - drop); gLogLen -= drop;
    }
    memcpy(gLog + gLogLen, e, k); gLogLen += k; gLog[gLogLen] = 0;
    if (gLogLock) IOLockUnlock(gLogLock);
}

// ---- ACPI ----

static IOACPIPlatformDevice *acpiDev(const char *path)
{
    char p[200]; snprintf(p, sizeof p, "IOACPIPlane:%s", path);
    return OSDynamicCast(IOACPIPlatformDevice, IORegistryEntry::fromPath(p));
}

static void fmtResult(OSObject *res, char *rv, size_t len)
{
    if (!rv || len == 0) return;
    rv[0] = '\0';
    auto append = [&](const char *fmt, ...) __printflike(2, 3) -> bool {
        size_t cur = strnlen(rv, len);
        if (cur + 1 >= len) return false;
        va_list ap;
        va_start(ap, fmt);
        int w = vsnprintf(rv + cur, len - cur, fmt, ap);
        va_end(ap);
        if (w < 0) { rv[cur] = '\0'; return false; }
        if ((size_t)w >= len - cur) { rv[len - 1] = '\0'; return false; }
        return true;
    };
    if (OSNumber *n = OSDynamicCast(OSNumber, res)) { snprintf(rv, len, "0x%llx", n->unsigned64BitValue()); return; }
    if (OSString *s = OSDynamicCast(OSString, res)) { snprintf(rv, len, "\"%s\"", s->getCStringNoCopy() ? s->getCStringNoCopy() : ""); return; }
    if (OSData *d = OSDynamicCast(OSData, res)) {
        if (!append("buf[%u]", d->getLength())) return;
        const uint8_t *b = (const uint8_t *)d->getBytesNoCopy();
        for (unsigned i = 0; b && i < d->getLength() && i < 32; i++) {
            if (!append(" %02x", b[i])) break;
        }
        return;
    }
    if (OSArray *arr = OSDynamicCast(OSArray, res)) {
        if (!append("arr[%u:", arr->getCount())) return;
        for (unsigned i = 0; i < arr->getCount() && i < 8; i++) {
            OSObject *el = arr->getObject(i);
            bool ok = true;
            if (OSString *s = OSDynamicCast(OSString, el))
                ok = append(" \"%s\"", s->getCStringNoCopy() ? s->getCStringNoCopy() : "");
            else if (OSNumber *n = OSDynamicCast(OSNumber, el))
                ok = append(" 0x%llx", n->unsigned64BitValue());
            else if (IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, el))
                ok = append(" acpi(%s,t%u)", d->getName() ? d->getName() : "?", (unsigned)d->getDeviceType());
            else
                ok = append(" %s", el ? el->getMetaClass()->getClassName() : "null");
            if (!ok) break;
        }
        size_t cur = strnlen(rv, len);
        if (cur < len - 1) {
            rv[cur] = ']';
            rv[cur + 1] = '\0';
        } else if (len >= 2) {
            rv[len - 2] = ']';
            rv[len - 1] = '\0';
        }
        return;
    }
    snprintf(rv, len, "%s", res ? res->getMetaClass()->getClassName() : "none");
}

static IOReturn evalLog(const char *path, const char *name, OSObject **args, IOItemCount na, uint64_t *out = nullptr)
{
    IOACPIPlatformDevice *dev = acpiDev(path);
    if (!dev) { lhLog("%s: no such ACPI device", path); return kIOReturnNotFound; }
    OSObject *res = nullptr;
    IOReturn r = dev->evaluateObject(name, &res, na ? args : nullptr, na);
    char rv[160]; fmtResult(res, rv, sizeof rv);
    if (na == 1) {
        if (OSNumber *n0 = OSDynamicCast(OSNumber, args[0]))
            lhLog("%s %s(arg0=0x%llx) -> 0x%x %s", path, name, n0->unsigned64BitValue(), (unsigned)r, rv);
        else
            lhLog("%s %s(%u) -> 0x%x %s", path, name, (unsigned)na, (unsigned)r, rv);
    } else {
        lhLog("%s %s(%u) -> 0x%x %s", path, name, (unsigned)na, (unsigned)r, rv);
    }
    if (out) {
        if (OSNumber *n = OSDynamicCast(OSNumber, res)) *out = n->unsigned64BitValue();
        else if (OSData *d = OSDynamicCast(OSData, res); d && d->getLength() >= 4) *out = *(const uint32_t *)d->getBytesNoCopy();
    }
    OSSafeReleaseNULL(res);
    dev->release();
    return r;
}

static bool parseUuid(const char *s, uint8_t out[16])
{
    uint8_t b[16]; int n = 0;
    for (const char *p = s; *p && n < 32; p++) {
        if (*p == '-') continue;
        int v = (*p >= '0' && *p <= '9') ? *p - '0' : (*p >= 'a' && *p <= 'f') ? *p - 'a' + 10 : (*p >= 'A' && *p <= 'F') ? *p - 'A' + 10 : -1;
        if (v < 0) return false;
        if (n % 2 == 0) b[n / 2] = (uint8_t)(v << 4); else b[n / 2] |= (uint8_t)v;
        n++;
    }
    if (n != 32) return false;
    static const int order[16] = { 3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15 };
    for (int i = 0; i < 16; i++) out[i] = b[order[i]];
    return true;
}

static IOReturn dsm(const char *path, const char *uuid, uint32_t rev, uint32_t func, uint32_t arg, uint64_t *out = nullptr)
{
    uint8_t u[16];
    if (!parseUuid(uuid, u)) { lhLog("bad uuid %s", uuid); return kIOReturnBadArgument; }
    OSObject *args[4] = { OSData::withBytes(u, 16), OSNumber::withNumber(rev, 32), OSNumber::withNumber(func, 32),
                          OSData::withBytes(&arg, 4) };
    if (!args[0] || !args[1] || !args[2] || !args[3]) {
        lhLog("%s _DSM: arg allocation failed", path);
        for (auto *a : args) OSSafeReleaseNULL(a);
        return kIOReturnNoMemory;
    }
    char name[48]; snprintf(name, sizeof name, "_DSM %.8s f%u a0x%x", uuid, func, arg);
    IOACPIPlatformDevice *dev = acpiDev(path);
    IOReturn r = kIOReturnNotFound;
    if (dev) {
        OSObject *res = nullptr;
        r = dev->evaluateObject("_DSM", &res, args, 4);
        char rv[160]; fmtResult(res, rv, sizeof rv);
        lhLog("%s %s -> 0x%x %s", path, name, (unsigned)r, rv);
        if (out) {
            if (OSNumber *n = OSDynamicCast(OSNumber, res)) *out = n->unsigned64BitValue();
            else if (OSData *d = OSDynamicCast(OSData, res); d && d->getLength() >= 4) *out = *(const uint32_t *)d->getBytesNoCopy();
        }
        OSSafeReleaseNULL(res);
        dev->release();
    } else lhLog("%s: no such ACPI device", path);
    for (auto *a : args) OSSafeReleaseNULL(a);
    return r;
}

// ---- PCI ----

static IOPCIDevice *pciByAcpi(const char *suffix)
{
    IOPCIDevice *found = nullptr;
    if (OSDictionary *m = IOService::serviceMatching("IOPCIDevice")) {
        if (OSIterator *it = IOService::getMatchingServices(m)) {
            while (OSObject *o = it->getNextObject()) {
                IOPCIDevice *d = OSDynamicCast(IOPCIDevice, o);
                OSString *ap = d ? OSDynamicCast(OSString, d->getProperty("acpi-path")) : nullptr;
                if (ap && strnstr(ap->getCStringNoCopy(), suffix, ap->getLength() + 1)) { found = d; found->retain(); break; }
            }
            it->release();
        }
        m->release();
    }
    return found;
}

static bool nvidiaPresent()
{
    bool nv = false;
    if (OSDictionary *m = IOService::serviceMatching("IOPCIDevice")) {
        if (OSIterator *it = IOService::getMatchingServices(m)) {
            while (OSObject *o = it->getNextObject())
                if (IOPCIDevice *d = OSDynamicCast(IOPCIDevice, o))
                    if (d->configRead16(kIOPCIConfigVendorID) == 0x10de && d->configRead8(kIOPCIConfigClassCode + 2) == 0x03) { nv = true; break; }
            it->release();
        }
        m->release();
    }
    return nv;
}

static const char *const kRP01 = "/PC00/RP01@60000";
static const char *const kRP01Alt = "/PC00@0/RP01@60000";
static const char *const kPXSXPci = "/RP01@60000/PXSX@0";
static const char *const kNHDAPci = "/RP01@60000/NHDA";
static IOPCIDevice *pciRp01()
{
    IOPCIDevice *rp = pciByAcpi(kRP01);
    return rp ? rp : pciByAcpi(kRP01Alt);
}

static void rp01Link()
{
    IOPCIDevice *rp = pciRp01();
    if (!rp) { lhLog("RP01: no IOPCIDevice"); return; }
    lhLog("RP01 cmd 0x%04x linkctl 0x%04x linkstat 0x%04x slotstat 0x%04x devctl2 0x%04x secbus %u",
          rp->configRead16(0x04), rp->configRead16(0x50), rp->configRead16(0x52), rp->configRead16(0x5a),
          rp->configRead16(0x68), rp->configRead8(0x19));
    rp->release();
}

static void setLdis(bool on)
{
    IOPCIDevice *rp = pciRp01();
    if (!rp) { lhLog("RP01: no IOPCIDevice"); return; }
    uint16_t lc = rp->configRead16(0x50);
    rp->configWrite16(0x50, on ? (uint16_t)(lc | 0x10) : (uint16_t)(lc & ~0x10));
    lhLog("RP01 link disable %s: linkctl 0x%04x -> 0x%04x", on ? "set" : "cleared", lc, rp->configRead16(0x50));
    rp->release();
}

static const char *const kPC00A = "/_SB/PC00";
static const char *const kPXSX  = "/_SB/PC00/RP01@60000/PXSX@0";
static const char *const kEDP1  = "/_SB/PC00/RP01@60000/PXSX@0/EDP1@8000a450";
static const char *const kRP01A = "/_SB/PC00/RP01@60000";
static const char *const kGZFD  = "/_SB/GZFD";
static const char *const kEC0   = "/_SB/PC00/LPCB@1f0000/EC0";
static const char *const kNVOP  = "A486D8F8-0BDA-471B-A72B-6042A6B5BEE0";
static const char *const kJT    = "CBECA351-067B-4924-9CBD-B46B00B86F34";
static const char *const kGPS   = "A3132D01-8CDA-49BA-A52E-BC9D46DF6B81";
static const char *const kNBCI  = "D4A50B75-65C7-46F7-BFB7-41514CEA0244";
static const char *const kPEX   = "E5C937D0-3553-4D7A-9117-EA4D19C3434D";

// ---- Safe RTD3 (0W D3cold <-> D0) Bridge for NVRM (nvrtd3=1) ----
// NVRM's evalMethod(IOACPIPlatformDevice*, const char*) invokes virtual slot 0x8c0 (index 280) on PC00
// with objectName "<nvrtd3res>._OFF" / "<nvrtd3res>._ON". We clone PC00's IOACPIPlatformDevice vtable
// in our own data segment and replace only slot 280 on PC00 (and RP01), avoiding any __TEXT patching.

using AcpiEvalObjFn = IOReturn (*)(IOACPIPlatformDevice *self, const char *objectName,
                                   OSObject **result, OSObject *params[],
                                   IOItemCount paramCount, IOOptionBits options);

#if defined(KERNEL)
static size_t lhAcpiEvalSlot()
{
    using Fn = IOReturn (IOACPIPlatformDevice::*)(const char *, OSObject **, OSObject **, IOItemCount, IOOptionBits);
    Fn f = &IOACPIPlatformDevice::evaluateObject;
    struct { uintptr_t ptr; ptrdiff_t adj; } pmf;
    memcpy(&pmf, &f, sizeof(pmf));
    return (pmf.ptr > 0) ? ((pmf.ptr - 1) / sizeof(void *)) : 280u;
}
static size_t lhGetClientsSlot()
{
    using Fn = OSIterator *(IOService::*)() const;
    Fn f = &IOService::getClientIterator;
    struct { uintptr_t ptr; ptrdiff_t adj; } pmf;
    memcpy(&pmf, &f, sizeof(pmf));
    return (pmf.ptr > 0) ? ((pmf.ptr - 1) / sizeof(void *)) : 213u;
}
#else
static size_t lhAcpiEvalSlot()   { return 280u; }
static size_t lhGetClientsSlot() { return 213u; }
#endif
static constexpr size_t kAcpiVtEntries = 326; // exact IOACPIPlatformDevice span (never read past __DATA_CONST)
static constexpr size_t kNvaVtEntries  = 351; // exact NVAccel span (0xaf8 / 8; never read past __DATA_CONST)
using GetClientIterFn = OSIterator *(*)(const IOService *self);
static void *gHookedAcpiVt[512];
static void **gOrigAcpiVt = nullptr;
static AcpiEvalObjFn gOrigAcpiEval = nullptr;
static IOACPIPlatformDevice *gHookedDevs[2] = {};
static void *gHookedNvaVt[512];
static void **gOrigNvaVt = nullptr;
static GetClientIterFn gOrigNvaGetClients = nullptr;
static IOService *gHookedNva = nullptr;
static OSArray *gEmptyClients = nullptr;
static volatile bool gNvFbSeen = false;
static int gNvAccelPipedMask = 0;
static uint64_t gLastAgdcStartAbs = 0;
static int gAgdcStartedPubMask = 0;
static inline bool lhIsContiguousHeadMask(int pub) {
    unsigned u = (unsigned)pub;
    return u != 0 && ((u & (u + 1u)) == 0);
}
using NvrmRtd3HeadsFn = uint32_t (*)(void *ctx);
using NvrmRtd3ClientsFn = int (*)(void *ctx);
static uintptr_t *gNvrmRtd3HeadsSlot = nullptr;
static NvrmRtd3HeadsFn gOrigNvrmRtd3Heads = nullptr;
static uintptr_t *gNvrmRtd3ClientsSlot = nullptr;
static NvrmRtd3ClientsFn gOrigNvrmRtd3Clients = nullptr;
static uintptr_t *gNvrmRtd3ClientsActiveSlot = nullptr;
static NvrmRtd3ClientsFn gOrigNvrmRtd3ClientsActive = nullptr;
static volatile thread_t gRtd3ClientQueryThread = nullptr;
static int gNvrmHeadsHooked = 0;
static const volatile uint8_t *gNvPmClosedPtr = nullptr;
static const volatile int64_t *gNvPmWaitedPtr = nullptr;
static int64_t gLastNvPmWaited = 0;
static int64_t gPmGateWakeLogged = -1;
static IONotifier *gAcpiNotifiers[4] = {};
static bool gNotifiersInstalled = false;
static IONotifier *gNvFbPublishNotifier = nullptr;
static thread_call_t gHpdNotifyCall = nullptr;
static thread_call_t gFbProbeCall = nullptr;
static thread_call_t gFbArmCall = nullptr;
static int gFbProbeLeft = 0;
static int gFbArmRetries = 0;
static volatile bool gNeedsWakeReflip = false;
static IONotifier *gSleepWakeNote = nullptr;
static volatile bool gWakeForSleep = false;
static uint32_t gNhdaStdSaved[64] = {};
static uint8_t  gNhdaMsiOff = 0;
static uint8_t  gNhdaPcieOff = 0;
static uint8_t  gNhdaSnoop4e = 0;
static bool     gNhdaValid = false;
static constexpr uint32_t kLhMsgNhdaRtd3WillOff = 0xe0004c40u;
static constexpr uint32_t kLhMsgNhdaRtd3DidOn   = 0xe0004c41u;
static uint32_t gPxsxStdSaved[64] = {};
static uint16_t gPxsxRebarOff[6] = {};
static uint32_t gPxsxRebarCtrl[6] = {};
static uint8_t  gPxsxRebarCnt = 0;
static uint8_t  gPxsxMsiOff = 0;
static uint8_t  gPxsxMsixOff = 0;
static uint8_t  gPxsxPcieOff = 0;
static bool     gPxsxValid = false;
static uint16_t gSavedSlotCtl = 0;
static bool gSlotCtlMasked = false;
static bool gRpIrqDisabled = false;
static uint32_t gRpBridgeSaved[7] = {}; // cmd(0x04), 0x18..0x2c
static bool gRpBridgeValid = false;

static constexpr uint16_t kSlotCtlHpMask  = 0x103fu; // DLLSCE | CCIE | HPIE | MRLSCE | PDCE | ABPE
static constexpr uint16_t kSlotStatHpClr  = 0x011fu; // RW1C: DLLSC | CC | MRLSC | PDC | ABP

static void maskRp01HotplugAndSaveBridgeLocked()
{
    IOPCIDevice *rp = pciRp01();
    if (!rp) return;
    uint32_t busReg = rp->configRead32(0x18);
    if (((busReg >> 8) & 0xff) != 0) {
        gRpBridgeSaved[0] = rp->configRead16(0x04);
        gRpBridgeSaved[1] = busReg;
        gRpBridgeSaved[2] = rp->configRead32(0x1c);
        gRpBridgeSaved[3] = rp->configRead32(0x20);
        gRpBridgeSaved[4] = rp->configRead32(0x24);
        gRpBridgeSaved[5] = rp->configRead32(0x28);
        gRpBridgeSaved[6] = rp->configRead32(0x2c);
        gRpBridgeValid = true;
    }
    uint16_t sctl = rp->configRead16(0x58);
    if (!gSlotCtlMasked) {
        gSavedSlotCtl = sctl;
        gSlotCtlMasked = true;
    }
    if (sctl & kSlotCtlHpMask) {
        rp->configWrite16(0x58, (uint16_t)(sctl & ~kSlotCtlHpMask));
        lhLog("RP01 masked PCIe slot hotplug interrupts: slotctl 0x%04x -> 0x%04x", sctl, rp->configRead16(0x58));
    }
    if (!gRpIrqDisabled) {
        IOReturn ir = rp->disableInterrupt(0);
        gRpIrqDisabled = (ir == kIOReturnSuccess);
        lhLog("RP01 disableInterrupt(0) [mask shared GSI 16 hotpInt] -> 0x%x", (unsigned)ir);
    }
    rp->configWrite16(0x5a, kSlotStatHpClr);
    (void)rp->configRead16(0x5a);
    rp->release();
}

static void maskRp01HotplugAndSaveBridge()
{
    if (gRtd3Lock) IOLockLock(gRtd3Lock);
    maskRp01HotplugAndSaveBridgeLocked();
    if (gRtd3Lock) IOLockUnlock(gRtd3Lock);
}

static void restoreRp01BridgeAndClearSlotStat(IOPCIDevice *rp)
{
    if (!rp) return;
    uint16_t sctl = rp->configRead16(0x58);
    if (sctl & kSlotCtlHpMask) {
        rp->configWrite16(0x58, (uint16_t)(sctl & ~kSlotCtlHpMask));
    }
    if (gRpBridgeValid) {
        if (rp->configRead32(0x18) != gRpBridgeSaved[1]) rp->configWrite32(0x18, gRpBridgeSaved[1]);
        if (rp->configRead32(0x1c) != gRpBridgeSaved[2]) rp->configWrite32(0x1c, gRpBridgeSaved[2]);
        if (rp->configRead32(0x20) != gRpBridgeSaved[3]) rp->configWrite32(0x20, gRpBridgeSaved[3]);
        if (rp->configRead32(0x24) != gRpBridgeSaved[4]) rp->configWrite32(0x24, gRpBridgeSaved[4]);
        if (rp->configRead32(0x28) != gRpBridgeSaved[5]) rp->configWrite32(0x28, gRpBridgeSaved[5]);
        if (rp->configRead32(0x2c) != gRpBridgeSaved[6]) rp->configWrite32(0x2c, gRpBridgeSaved[6]);
        uint16_t wantCmd = (uint16_t)(gRpBridgeSaved[0] | 0x0007u);
        if (rp->configRead16(0x04) != wantCmd) rp->configWrite16(0x04, wantCmd);
    }
    rp->configWrite16(0x5a, kSlotStatHpClr);
    (void)rp->configRead16(0x5a);
}

static void hpdNotifyFire(thread_call_param_t, thread_call_param_t)
{
    IOService *res = IOService::getResourceService();
    if (!res) return;
    OSNumber *seq = OSNumber::withNumber((unsigned long long)(uint32_t)gRtd3HpdSeq, 32);
    if (seq) {
        res->setProperty("LegionHybridHpdSeq", seq);
        seq->release();
    }
    res->messageClients(kIOMessageServicePropertyChange);
}

static IOReturn lhAcpiNotifyHandler(void *, void *, UInt32 messageType, IOService *provider,
                                    void *messageArgument, vm_size_t)
{
    if (messageType == kIOACPIMessageDeviceNotification) {
        uint32_t code = messageArgument ? *(const uint32_t *)messageArgument : 0;
        const char *pname = (provider && provider->getName()) ? provider->getName() : "?";
        if (code == 0x0u) {
            lhLog("ACPI bus-check notify on %s: code=0x0 ignored (rtd3_state=D%d)", pname, gRtd3State);
            return kIOReturnSuccess;
        }
        if (strcmp(pname, "GZFD") == 0 && (code == 0xe3u || code == 0xe7u)) {
            return kIOReturnSuccess;
        }
        gRtd3HpdSeq++;
        lhLog("ACPI notify on %s: code=0x%x (rtd3_state=D%d hpd_seq=%d)", pname, code, gRtd3State, gRtd3HpdSeq);
        IOLog("LegionHybrid: ACPI notify on %s code=0x%x (rtd3_state=D%d hpd_seq=%d)\n",
              pname, code, gRtd3State, gRtd3HpdSeq);
        if (gHpdNotifyCall) {
            thread_call_enter(gHpdNotifyCall);
        }
        if (gArmed && gRtd3State == 0) {
            if (!nvFbOpenedByWindowServer() || kernSysctlGetInt("debug.nvaccelfb", 0) != 1 || gNeedsWakeReflip) {
                lhScheduleFbProbe(8, 15);
            } else {
                lhLog("ACPI notify in D0 with live NVRMFB/NVAccel: deferring to native NVKMS HPD");
            }
        }
    }
    return kIOReturnSuccess;
}

static int kernSysctlGetInt(const char *name, int defVal)
{
    int v = defVal;
    size_t sz = sizeof(v);
    return (sysctlbyname(name, &v, &sz, nullptr, 0) == 0) ? v : defVal;
}

static bool kernSysctlSetInt(const char *name, int val)
{
    return sysctlbyname(name, nullptr, nullptr, &val, sizeof(val)) == 0;
}

// Runtime Mach-O __TEXT,__text finder and masked pattern scanner for AuxKC kexts.
static bool lhFindKextText(uintptr_t anyCodeAddr, uintptr_t *outTextStart, size_t *outTextSize)
{
    if (!anyCodeAddr || !outTextStart || !outTextSize) return false;
    uintptr_t p = anyCodeAddr & ~(uintptr_t)0xfffu;
    const uintptr_t kMinKext = (uintptr_t)0xffffff7f00000000ULL;
    for (int page = 0; page < 64 && p >= kMinKext; page++, p -= 0x1000u) {
        const struct mach_header_64 *mh = (const struct mach_header_64 *)p;
        if (mh->magic != MH_MAGIC_64 || mh->cputype != CPU_TYPE_X86_64 ||
            mh->filetype != MH_KEXT_BUNDLE || mh->ncmds == 0 || mh->ncmds > 64 ||
            mh->sizeofcmds == 0 || mh->sizeofcmds >= 0x4000u) {
            continue;
        }
        const uint8_t *lcPtr = (const uint8_t *)(p + sizeof(struct mach_header_64));
        size_t rem = mh->sizeofcmds;
        for (uint32_t i = 0; i < mh->ncmds && rem >= sizeof(struct load_command); i++) {
            const struct load_command *lc = (const struct load_command *)lcPtr;
            if (lc->cmdsize < sizeof(struct load_command) || lc->cmdsize > rem) break;
            if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                    if (seg->vmsize < 0x1000u || anyCodeAddr < p || anyCodeAddr >= p + seg->vmsize) {
                        return false;
                    }
                    const size_t need = sizeof(struct segment_command_64) +
                                        (size_t)seg->nsects * sizeof(struct section_64);
                    if (seg->nsects > 32 || need > lc->cmdsize) return false;
                    const struct section_64 *sec = (const struct section_64 *)(lcPtr + sizeof(struct segment_command_64));
                    for (uint32_t s = 0; s < seg->nsects; s++) {
                        if (strncmp(sec[s].sectname, "__text", 16) == 0) {
                            if (sec[s].addr < seg->vmaddr || sec[s].size == 0) return false;
                            const uint64_t rel = sec[s].addr - seg->vmaddr;
                            if (rel > seg->vmsize || sec[s].size > seg->vmsize - rel) return false;
                            *outTextStart = p + (uintptr_t)rel;
                            *outTextSize  = (size_t)sec[s].size;
                            return true;
                        }
                    }
                    return false;
                }
            }
            lcPtr += lc->cmdsize;
            rem -= lc->cmdsize;
        }
    }
    return false;
}

static uintptr_t lhScanTextUnique(uintptr_t textStart, size_t textSize,
                                  const uint8_t *pat, const uint8_t *mask, size_t len,
                                  size_t *outHits)
{
    if (outHits) *outHits = 0;
    if (!textStart || textSize < len || !pat || !mask || len == 0) return 0;
    const uint8_t *buf = (const uint8_t *)textStart;
    const size_t limit = textSize - len;
    uintptr_t hit = 0;
    size_t hits = 0;
    for (size_t i = 0; i <= limit; i++) {
        if ((buf[i] & mask[0]) != (pat[0] & mask[0])) continue;
        bool ok = true;
        for (size_t j = 1; j < len; j++) {
            if ((buf[i + j] & mask[j]) != (pat[j] & mask[j])) {
                ok = false;
                break;
            }
        }
        if (ok) {
            hit = textStart + i;
            hits++;
            if (hits >= 2) break;
        }
    }
    if (outHits) *outHits = hits;
    return (hits == 1) ? hit : 0;
}

// Resolve functions inside NVRMFB's split AuxKC __TEXT segment via NVRMNVDAFramebuffer::MetaClass vtable.
enum class NvFbFuncId {
    HotplugKick = 0,
    HasDdc      = 1,
    SetDt       = 2,
    SetMode     = 3,
    Reflip      = 4,
};

struct NvFbLayout {
    const char *version;
    uintptr_t vt0, vt1, vt17;
    uintptr_t offHotplugKick;
    uintptr_t offHasDdc;
    uint8_t   sigHasDdc[20];
    uintptr_t offSetDt;
    uint8_t   sigSetDt[20];
    uintptr_t offSetMode;
    uint8_t   sigSetMode[20];
    uintptr_t offReflip;
    uint8_t   sigReflip[20];
};

static const NvFbLayout kNvFbLayouts[] = {
    {
        "3.4.1",
        0x1bf0u, 0x296a0u, 0x2450u,
        0x90d0u,
        0x29b20u,
        { 0x55, 0x48, 0x89, 0xe5, 0xf6, 0x87, 0x54, 0x55, 0x01, 0x00,
          0x01, 0x75, 0x09, 0xf6, 0x87, 0x18, 0x04, 0x00, 0x00, 0x01 },
        0x205a0u,
        { 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55,
          0x41, 0x54, 0x53, 0x48, 0x81, 0xec, 0x38, 0x01, 0x00, 0x00 },
        0x19bd0u,
        { 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55,
          0x41, 0x54, 0x53, 0x48, 0x81, 0xec, 0xa8, 0x01, 0x00, 0x00 },
        0x0f990u,
        { 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55,
          0x41, 0x54, 0x53, 0x48, 0x83, 0xec, 0x18, 0x49, 0x89, 0xfe },
    },
    {
        "3.0",
        0x1bf0u, 0x283b0u, 0x2430u,
        0x8c10u,
        0x28830u,
        { 0x55, 0x48, 0x89, 0xe5, 0xf6, 0x87, 0x3c, 0x55, 0x01, 0x00,
          0x01, 0x75, 0x09, 0xf6, 0x87, 0x10, 0x04, 0x00, 0x00, 0x01 },
        0x1f8b0u,
        { 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55,
          0x41, 0x54, 0x53, 0x48, 0x81, 0xec, 0x38, 0x01, 0x00, 0x00 },
        0x193a0u,
        { 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55,
          0x41, 0x54, 0x53, 0x48, 0x81, 0xec, 0xa8, 0x01, 0x00, 0x00 },
        0x0f260u,
        { 0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55,
          0x41, 0x54, 0x53, 0x48, 0x83, 0xec, 0x18, 0x49, 0x89, 0xfe },
    },
};

static uintptr_t lhResolveNvFbFuncDynamic(uintptr_t vt0, NvFbFuncId id, size_t *outHits)
{
    if (outHits) *outHits = 0;
    uintptr_t textStart = 0;
    size_t textSize = 0;
    if (!lhFindKextText(vt0, &textStart, &textSize)) return 0;

    static const uint8_t kPatHotplug[40] = {
        0x48,0x83,0x3d,0x00,0x00,0x00,0x00,0x00,0x74,0x38,0x55,0x48,0x89,0xe5,0x48,0x83,0xec,0x10,0x48,0xc7,
        0x45,0xf8,0x00,0x00,0x00,0x00,0x48,0x8d,0x55,0xf8,0xbf,0x00,0x00,0x00,0x00,0xbe,0x40,0x42,0x0f,0x00
    };
    static const uint8_t kMaskHotplug[40] = {
        0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff
    };
    static const uint8_t kPatHasDdc[38] = {
        0x55,0x48,0x89,0xe5,0xf6,0x87,0x00,0x00,0x00,0x00,0x01,0x75,0x09,0xf6,0x87,0x00,0x00,0x00,0x00,0x01,
        0x74,0x04,0x31,0xc0,0x5d,0xc3,0x66,0x83,0xbf,0x00,0x00,0x00,0x00,0x7f,0x0f,0x97,0xc0,0x5d,
    };
    static const uint8_t kMaskHasDdc[38] = {
        0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff
    };
    static const uint8_t kPatSetDt[60] = {
        0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x41,0x55,0x41,0x54,0x53,0x48,0x81,0xec,0x00,0x00,0x00,0x00,
        0x48,0x8b,0x05,0x00,0x00,0x00,0x00,0x48,0x8b,0x00,0x48,0x89,0x45,0xd0,0xf6,0x87,0x00,0x00,0x00,0x00,
        0x01,0x74,0x00,0x48,0x8b,0x05,0x00,0x00,0x00,0x00,0x48,0x8b,0x00,0x48,0x3b,0x45,0xd0,0x0f,0x85,0x00
    };
    static const uint8_t kMaskSetDt[60] = {
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0xff,0xff,
        0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0xff,0xff,
        0xff,0xff,0x00,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00
    };
    static const uint8_t kPatSetMode[63] = {
        0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x41,0x55,0x41,0x54,0x53,0x48,0x81,0xec,0x00,0x00,0x00,0x00,
        0x41,0x89,0xd4,0x41,0x89,0x00,0x48,0x89,0xfb,0x48,0x8b,0x05,0x00,0x00,0x00,0x00,0x48,0x8b,0x00,0x48,
        0x89,0x45,0xd0,0x8b,0xb7,0x00,0x00,0x00,0x00,0x44,0x8b,0x87,0x00,0x00,0x00,0x00,0x4c,0x8d,0x00,0x00,
        0x00,0x00,0x00
    };
    static const uint8_t kMaskSetMode[63] = {
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0xff,0xff,
        0xff,0xff,0xff,0xff,0xff,0x00,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,
        0xff,0xff,0xff,0xff,0xff,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0xff,0xff,0xff,0x00,0x00,
        0x00,0x00,0x00
    };
    static const uint8_t kPatReflip[54] = {
        0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x41,0x55,0x41,0x54,0x53,0x48,0x83,0xec,0x18,0x49,0x89,0xfe,
        0x48,0x83,0x3d,0x00,0x00,0x00,0x00,0x00,0x0f,0x84,0x00,0x00,0x00,0x00,0x48,0x8b,0x1d,0x00,0x00,0x00,
        0x00,0x48,0x85,0xdb,0x0f,0x84,0x00,0x00,0x00,0x00,0x48,0x89,0xdf,0xe8
    };
    static const uint8_t kMaskReflip[54] = {
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,
        0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,
        0x00,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0xff
    };

    const uint8_t *pat = nullptr, *mask = nullptr;
    size_t len = 0;
    switch (id) {
    case NvFbFuncId::HotplugKick: pat = kPatHotplug; mask = kMaskHotplug; len = sizeof(kPatHotplug); break;
    case NvFbFuncId::HasDdc:      pat = kPatHasDdc;  mask = kMaskHasDdc;  len = sizeof(kPatHasDdc);  break;
    case NvFbFuncId::SetDt:       pat = kPatSetDt;   mask = kMaskSetDt;   len = sizeof(kPatSetDt);   break;
    case NvFbFuncId::SetMode:     pat = kPatSetMode; mask = kMaskSetMode; len = sizeof(kPatSetMode); break;
    case NvFbFuncId::Reflip:      pat = kPatReflip;  mask = kMaskReflip;  len = sizeof(kPatReflip);  break;
    }
    return lhScanTextUnique(textStart, textSize, pat, mask, len, outHits);
}

static uintptr_t lhResolveNvFbFunc(NvFbFuncId id, const char *tag)
{
    const OSSymbol *sym = OSSymbol::withCStringNoCopy("NVRMNVDAFramebuffer");
    if (!sym) return 0;
    const OSMetaClass *meta = OSMetaClass::getMetaClassWithName(sym);
    sym->release();
    if (!meta) return 0;

    const uintptr_t *vt = *(const uintptr_t *const *)meta;
    if (!vt || !vt[0] || !vt[1] || !vt[17]) return 0;

    static uintptr_t sCacheVt0 = 0;
    static uintptr_t sCacheFn[5] = {};
    static bool sCacheDone[5] = {};
    const size_t idx = (size_t)id;
    if (vt[0] != sCacheVt0) {
        sCacheVt0 = vt[0];
        for (size_t i = 0; i < 5; i++) { sCacheFn[i] = 0; sCacheDone[i] = false; }
    }
    if (idx < 5 && sCacheDone[idx]) return sCacheFn[idx];

    for (const NvFbLayout &ly : kNvFbLayouts) {
        uintptr_t targetOff = 0;
        const uint8_t *sig = nullptr;
        size_t sigLen = 0;
        switch (id) {
        case NvFbFuncId::HotplugKick: targetOff = ly.offHotplugKick; break;
        case NvFbFuncId::HasDdc:      targetOff = ly.offHasDdc;   sig = ly.sigHasDdc;   sigLen = sizeof(ly.sigHasDdc);   break;
        case NvFbFuncId::SetDt:       targetOff = ly.offSetDt;    sig = ly.sigSetDt;    sigLen = sizeof(ly.sigSetDt);    break;
        case NvFbFuncId::SetMode:     targetOff = ly.offSetMode;  sig = ly.sigSetMode;  sigLen = sizeof(ly.sigSetMode);  break;
        case NvFbFuncId::Reflip:      targetOff = ly.offReflip;   sig = ly.sigReflip;   sigLen = sizeof(ly.sigReflip);   break;
        }
        const uintptr_t a0  = (uintptr_t)((intptr_t)vt[0]  + ((intptr_t)targetOff - (intptr_t)ly.vt0));
        const uintptr_t a1  = (uintptr_t)((intptr_t)vt[1]  + ((intptr_t)targetOff - (intptr_t)ly.vt1));
        const uintptr_t a17 = (uintptr_t)((intptr_t)vt[17] + ((intptr_t)targetOff - (intptr_t)ly.vt17));
        if (a0 != a1 || a0 != a17) continue;

        if (id == NvFbFuncId::HotplugKick) {
            const uint8_t *b = (const uint8_t *)a0;
            // Relocation-invariant prologue: cmpq $0, gHotplug(%rip) [48 83 3d .. .. .. .. 00]; je +0x38 [74 38]; push %rbp; mov %rsp,%rbp
            if (b[0] == 0x48 && b[1] == 0x83 && b[2] == 0x3d && b[7] == 0x00 &&
                b[8] == 0x74 && b[9] == 0x38 && b[10] == 0x55 && b[11] == 0x48 && b[12] == 0x89 && b[13] == 0xe5) {
                if (idx < 5) { sCacheFn[idx] = a0; sCacheDone[idx] = true; }
                return a0;
            }
            continue;
        }
        if (sig && sigLen > 0 && memcmp((const void *)a0, sig, sigLen) == 0) {
            if (idx < 5) { sCacheFn[idx] = a0; sCacheDone[idx] = true; }
            return a0;
        }
    }
    size_t hits = 0;
    if (const uintptr_t dyn = lhResolveNvFbFuncDynamic(vt[0], id, &hits)) {
        lhLog("%s: NVRMFB resolved via dynamic scan (0x%lx)", tag, (unsigned long)dyn);
        if (idx < 5) { sCacheFn[idx] = dyn; sCacheDone[idx] = true; }
        return dyn;
    }
    lhLog("%s: NVRMFB layout+dynamic scan mismatch (hits=%zu)", tag, hits);
    if (idx < 5) { sCacheFn[idx] = 0; sCacheDone[idx] = true; }
    return 0;
}

static bool lhKickNvrmHotplug(const char *why)
{
    if (!gArmed || gRtd3State != 0) return false;
    const uintptr_t a0 = lhResolveNvFbFunc(NvFbFuncId::HotplugKick, "fbprobe");
    if (!a0) return false;
    using HotplugKickFn = void (*)(void);
    ((HotplugKickFn)a0)();
    lhLog("fbprobe(%s): kicked NVRMNVDAFramebuffer::hotplugKick()", why);
    return true;
}

static void lhScheduleFbProbe(int count, uint32_t firstDelayMs)
{
    if (!gFbProbeCall) return;
    gFbProbeLeft = count;
    uint64_t dl = 0;
    clock_interval_to_deadline(firstDelayMs, kMillisecondScale, &dl);
    thread_call_enter_delayed(gFbProbeCall, dl);
}

static void lhScheduleFbArm(uint32_t delayMs)
{
    if (!gFbArmCall) return;
    uint64_t dl = 0;
    clock_interval_to_deadline(delayMs, kMillisecondScale, &dl);
    thread_call_enter_delayed(gFbArmCall, dl);
}

static bool nvFbOpenedByWindowServer();
static bool nvFbHasActiveDisplay();

struct AtomicRunGuard {
    int32_t *flag;
    bool acquired;
    explicit AtomicRunGuard(int32_t *f) : flag(f), acquired(__atomic_exchange_n(f, 1, __ATOMIC_ACQ_REL) == 0) {}
    ~AtomicRunGuard() { if (acquired) __atomic_store_n(flag, 0, __ATOMIC_RELEASE); }
};
static int32_t gFbProbeRunning = 0;
static int32_t gFbArmRunning = 0;

static void fbProbeFire(thread_call_param_t, thread_call_param_t)
{
    AtomicRunGuard guard(&gFbProbeRunning);
    if (!guard.acquired) return;
    if (gArmed && gRtd3State == 0) {
        lhKickNvrmHotplug("timer");
        const bool hasDisplay = nvFbHasActiveDisplay() ||
                                lhIsContiguousHeadMask(kernSysctlGetInt("debug.nvaccel_heads_published", 0));
        if (hasDisplay) {
            gFbProbeLeft = 0;
            gFbArmRetries = gNeedsWakeReflip ? 10 : 8;
            lhScheduleFbArm(150);
            return;
        }
        if (--gFbProbeLeft > 0 && gRtd3State == 0) {
            uint64_t dl = 0;
            clock_interval_to_deadline(100, kMillisecondScale, &dl);
            thread_call_enter_delayed(gFbProbeCall, dl);
        } else if (gNeedsWakeReflip || !nvFbOpenedByWindowServer()) {
            gFbArmRetries = gNeedsWakeReflip ? 10 : 8;
            lhScheduleFbArm(80);
        }
    } else {
        gFbProbeLeft = 0;
    }
}

static bool nvFbHasChildClass(IOService *fb, const char *className)
{
    if (!fb) return false;
    bool found = false;
    if (OSIterator *cit = fb->getChildIterator(gIOServicePlane)) {
        while (OSObject *co = cit->getNextObject()) {
            if (co->metaCast(className)) {
                found = true;
                break;
            }
        }
        cit->release();
    }
    return found;
}

static bool nvFbHasDdcConnect(IOService *fb)
{
    if (!fb) return false;
    const uintptr_t fn = lhResolveNvFbFunc(NvFbFuncId::HasDdc, "hasDDC");
    if (!fn) return true; // safe fallback if NVRMFB differs
    using HasDdcFn = bool (*)(IOService *self, int32_t connectIndex);
    return ((HasDdcFn)fn)(fb, 0);
}

static bool nvFbIsWedgedZeroHz(IOService *fb)
{
    if (!fb) return false;
    bool wedged = false;
    if (OSObject *cfgObj = fb->copyProperty("IOFBConfig")) {
        if (OSDictionary *cfg = OSDynamicCast(OSDictionary, cfgObj)) {
            if (cfg->getObject("IOFB0Hz") == kOSBooleanTrue) wedged = true;
        }
        cfgObj->release();
    }
    if (!wedged) {
        if (OSObject *rmObj = fb->copyProperty("NVRMRefreshModesAdded")) {
            if (OSNumber *rm = OSDynamicCast(OSNumber, rmObj)) {
                if (rm->unsigned32BitValue() == 0) wedged = true;
            }
            rmObj->release();
        }
    }
    return wedged;
}

static bool nvFbOpenedByWindowServer()
{
    OSDictionary *m = IOService::serviceMatching("NVRMNVDAFramebuffer");
    if (!m) return false;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return false;
    unsigned activeCount = 0;
    unsigned openedActive = 0;
    while (OSObject *o = it->getNextObject()) {
        IOService *fb = OSDynamicCast(IOService, o);
        if (!fb || !nvFbHasDdcConnect(fb)) continue;
        activeCount++;
        if ((nvFbHasChildClass(fb, "IOFramebufferSharedUserClient") ||
             nvFbHasChildClass(fb, "IOFramebufferUserClient")) &&
            !nvFbIsWedgedZeroHz(fb)) {
            openedActive++;
        }
    }
    it->release();
    return (activeCount > 0 && openedActive == activeCount);
}

static bool nvAnyFbOpenedByWindowServer()
{
    OSDictionary *m = IOService::serviceMatching("NVRMNVDAFramebuffer");
    if (!m) return false;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return false;
    bool anyOpen = false;
    while (OSObject *o = it->getNextObject()) {
        IOService *fb = OSDynamicCast(IOService, o);
        if (!fb) continue;
        if (nvFbHasChildClass(fb, "IOFramebufferSharedUserClient") ||
            nvFbHasChildClass(fb, "IOFramebufferUserClient")) {
            anyOpen = true;
            break;
        }
    }
    it->release();
    return anyOpen;
}

static uint32_t lhExpectedNvFbCount()
{
    uint32_t best = 1;
    OSDictionary *m = IOService::serviceMatching("NVRMDisplay");
    if (!m) return best;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return best;
    while (OSObject *o = it->getNextObject()) {
        IOService *nub = OSDynamicCast(IOService, o);
        if (!nub) continue;
        OSObject *cdObj = nub->copyProperty("connected-displays");
        if (OSNumber *cd = OSDynamicCast(OSNumber, cdObj)) {
            uint32_t v = cd->unsigned32BitValue();
            if (v >= 1 && v <= 4 && v > best) best = v;
        }
        OSSafeReleaseNULL(cdObj);
    }
    it->release();
    return best;
}

static bool nvFbHasAnyWedgedZeroHz()
{
    OSDictionary *m = IOService::serviceMatching("NVRMNVDAFramebuffer");
    if (!m) return false;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return false;
    bool wedged = false;
    while (OSObject *o = it->getNextObject()) {
        IOService *fb = OSDynamicCast(IOService, o);
        if (fb && nvFbHasDdcConnect(fb) && nvFbIsWedgedZeroHz(fb)) {
            wedged = true;
            break;
        }
    }
    it->release();
    return wedged;
}

static bool nvFbHasActiveDisplay()
{
    OSDictionary *m = IOService::serviceMatching("NVRMNVDAFramebuffer");
    if (!m) return false;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return false;
    bool active = false;
    while (OSObject *o = it->getNextObject()) {
        IOService *fb = OSDynamicCast(IOService, o);
        if (nvFbHasDdcConnect(fb)) {
            active = true;
            break;
        }
    }
    it->release();
    return active;
}

// Clear NVRMFB's stale 0x80002060 / forceEmptyModes (+0x14fbc) and IOGraphics' cached IOFB0Hz=Yes config
// left behind when display X went away -> setDetailedTimings ran while disconnected -> display X is back.
static bool lhResetWedgedNvFbIfNeeded()
{
    if (!gArmed || gRtd3State != 0) return false;
    const uintptr_t pSetDt   = lhResolveNvFbFunc(NvFbFuncId::SetDt, "recover-dt");
    const uintptr_t pSetMode = lhResolveNvFbFunc(NvFbFuncId::SetMode, "recover-mode");

    OSDictionary *m = IOService::serviceMatching("NVRMNVDAFramebuffer");
    if (!m) return false;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return false;

    bool resetAny = false;
    while (OSObject *o = it->getNextObject()) {
        IOService *fb = OSDynamicCast(IOService, o);
        if (!fb) continue;
        if (!nvFbHasDdcConnect(fb)) continue;
        if (!nvFbIsWedgedZeroHz(fb)) continue;

        lhLog("fbprobe: resetting wedged NVRMFramebuffer (IOFB0Hz / 0 NVKMS refresh modes)");
        IOLog("LegionHybrid: resetting wedged NVRMFramebuffer before Wrangler republish\n");
        if (pSetDt) {
            using SetDetailedTimingsFn = IOReturn (*)(IOService *self, OSArray *arr);
            ((SetDetailedTimingsFn)pSetDt)(fb, nullptr);
        }
        if (pSetMode) {
            using SetDisplayModeFn = IOReturn (*)(IOService *self, int modeId, int depth);
            ((SetDisplayModeFn)pSetMode)(fb, 1, 0);
        }
        fb->removeProperty("IOFBConfig");
        fb->removeProperty("NVRMRefreshModesAdded");
        fb->requestProbe(0);
        resetAny = true;
    }
    it->release();
    return resetAny;
}

static bool lhReflipNvFbIfNeeded()
{
    if (!gArmed || gRtd3State != 0 || !gNeedsWakeReflip) return false;
    const uintptr_t pReflip = lhResolveNvFbFunc(NvFbFuncId::Reflip, "reflip");
    if (!pReflip) return false;

    OSDictionary *m = IOService::serviceMatching("NVRMNVDAFramebuffer");
    if (!m) return false;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return false;

    using ReflipFn = bool (*)(IOService *self);
    bool reflit = false;
    while (OSObject *o = it->getNextObject()) {
        IOService *fb = OSDynamicCast(IOService, o);
        if (!fb) continue;
        if (!nvFbHasChildClass(fb, "IODisplayConnect") || !nvFbHasDdcConnect(fb)) continue;
        if (!(nvFbHasChildClass(fb, "IOFramebufferSharedUserClient") ||
              nvFbHasChildClass(fb, "IOFramebufferUserClient"))) continue;
        if (nvFbIsWedgedZeroHz(fb)) continue;

        bool ok = ((ReflipFn)pReflip)(fb);
        lhLog("fbprobe: post-wake NVRMNVDAFramebuffer::reflip() -> ok=%d", (int)ok);
        IOLog("LegionHybrid: post-wake NVRMNVDAFramebuffer::reflip() -> ok=%d\n", (int)ok);
        if (ok) reflit = true;
    }
    it->release();
    return reflit;
}

static bool lhFindWranglerNvGpu(IOService **outWrangler, uint16_t *outGpuId, uint32_t *outFbCount)
{
    if (outWrangler) *outWrangler = nullptr;
    if (outGpuId) *outGpuId = 0;
    if (outFbCount) *outFbCount = 0;

    IOPCIDevice *px = pciByAcpi(kPXSXPci);
    if (!px) return false;
    const uint64_t pxId = px->getRegistryEntryID();
    px->release();

    OSDictionary *m = IOService::serviceMatching("AppleGPUWrangler");
    if (!m) return false;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return false;
    IOService *wr = OSDynamicCast(IOService, it->getNextObject());
    if (wr) wr->retain();
    it->release();
    if (!wr) return false;

    bool found = false;
    // "debug-gpus" holds AppleGPUWrangler_GPU* OSObjects whose serialize() emits OSDictionary XML.
    OSObject *prop = wr->copyProperty("debug-gpus");
    OSObject *parsed = nullptr;
    if (prop) {
        if (OSSerialize *s = OSSerialize::withCapacity(4096)) {
            if (prop->serialize(s) && s->text()) {
                parsed = OSUnserializeXML(s->text());
            }
            s->release();
        }
        prop->release();
    }
    if (OSArray *arr = OSDynamicCast(OSArray, parsed)) {
        const unsigned cnt = arr->getCount();
        for (unsigned i = 0; i < cnt; i++) {
            OSDictionary *d = OSDynamicCast(OSDictionary, arr->getObject(i));
            if (!d) continue;
            OSNumber *pciNum = OSDynamicCast(OSNumber, d->getObject("pci"));
            if (!pciNum || pciNum->unsigned64BitValue() != pxId) continue;
            OSNumber *idNum = OSDynamicCast(OSNumber, d->getObject("id"));
            OSArray *fbs = OSDynamicCast(OSArray, d->getObject("fbs"));
            if (idNum) {
                if (outGpuId) *outGpuId = (uint16_t)idNum->unsigned16BitValue();
                if (outFbCount) *outFbCount = fbs ? fbs->getCount() : 0;
                found = true;
                break;
            }
        }
    }
    OSSafeReleaseNULL(parsed);
    if (found && outWrangler) {
        *outWrangler = wr;
    } else {
        wr->release();
    }
    return found;
}

// When RTX 5070 boots headless (0 FBs), AppleGPUWrangler emits GpuAdded(0x1) once when NVAccel registers,
// and CoreDisplay caches a 0-FB GPU entry. When NVRMNVDAFramebuffer + NVDADeviceControl publish later on
// cable hot-plug, AppleGPUWrangler only emits internal 0x10000003, which WindowServer ignores.
// Re-cycle gpuId via AppleGPUWrangler's own control methods (Detach=2 + GpuTerminated=7 -> Attach=1)
// so CoreDisplay erases the stale 0-FB GPU entry and constructs FB 1 of 1 live without restarting WindowServer.
static uint64_t gLastWranglerRepublishAbs = 0;
static uint32_t gLastWranglerRepublishFbs = 0;

static bool lhRepublishWranglerGpu(const char *why, uint16_t overrideGpuId = 0)
{
    if (!gArmed || gRtd3State != 0) return false;
    if (!overrideGpuId && nvAnyFbOpenedByWindowServer()) {
        lhLog("wrangler(%s): WindowServer already holds open NVRMNVDAFramebuffer(s) -- refusing GpuTerminated to prevent CoreDisplay UAF", why);
        return false;
    }

    IOService *wrangler = nullptr;
    uint16_t gpuId = overrideGpuId;
    uint32_t fbCount = 0;
    if (gpuId != 0) {
        if (OSDictionary *m = IOService::serviceMatching("AppleGPUWrangler")) {
            if (OSIterator *it = IOService::getMatchingServices(m)) {
                wrangler = OSDynamicCast(IOService, it->getNextObject());
                if (wrangler) wrangler->retain();
                it->release();
            }
            m->release();
        }
        fbCount = 1;
    } else {
        const uint32_t wantFbs = lhExpectedNvFbCount();
        IOService *bestWr = nullptr;
        uint16_t bestGpuId = 0;
        uint32_t bestFbCount = 0;
        for (int i = 0; i < 40; i++) {
            IOService *candWr = nullptr;
            uint16_t candGpuId = 0;
            uint32_t candFbCount = 0;
            if (lhFindWranglerNvGpu(&candWr, &candGpuId, &candFbCount) && candGpuId != 0 && candFbCount > 0) {
                if (bestWr) bestWr->release();
                bestWr = candWr;
                bestGpuId = candGpuId;
                bestFbCount = candFbCount;
                if (candFbCount >= wantFbs) break;
            } else if (candWr) {
                candWr->release();
            }
            IOSleep(50);
        }
        wrangler = bestWr;
        gpuId = bestGpuId;
        fbCount = bestFbCount;
        if (fbCount > 0 && fbCount < wantFbs) {
            lhLog("wrangler(%s): timed out waiting for %u fbs, proceeding with %u", why, wantFbs, fbCount);
        }
    }
    if (!wrangler || gpuId == 0 || fbCount == 0) {
        if (wrangler) wrangler->release();
        lhLog("wrangler(%s): GPU entry with live fbs not ready (gpuId=0x%x fbs=%u)", why, gpuId, fbCount);
        return false;
    }
    if (!overrideGpuId) {
        uint64_t lastAbs = 0;
        uint32_t lastFbs = 0;
        if (gLock) IOLockLock(gLock);
        lastAbs = gLastWranglerRepublishAbs;
        lastFbs = gLastWranglerRepublishFbs;
        if (gLock) IOLockUnlock(gLock);
        if (lastAbs != 0) {
            uint64_t nowAbs = mach_absolute_time();
            uint64_t elapsedNs = 0;
            absolutetime_to_nanoseconds(nowAbs - lastAbs, &elapsedNs);
            uint64_t elapsedMs = elapsedNs / 1000000ULL;
            uint64_t cooldownMs = (fbCount == lastFbs) ? 8000ULL : 3000ULL;
            if (elapsedMs < cooldownMs) {
                wrangler->release();
                lhLog("wrangler(%s): cooldown active (%llu ms < %llu ms, fbs=%u), skipping duplicate republish",
                      why, (unsigned long long)elapsedMs, (unsigned long long)cooldownMs, fbCount);
                return false;
            }
        }
    }

    const OSSymbol *sym = OSSymbol::withCStringNoCopy("AppleGPUWrangler");
    const OSMetaClass *meta = sym ? OSMetaClass::getMetaClassWithName(sym) : nullptr;
    if (sym) sym->release();
    if (!meta) {
        wrangler->release();
        lhLog("wrangler(%s): AppleGPUWrangler MetaClass not found", why);
        return false;
    }

    const uintptr_t *vt = *(const uintptr_t *const *)meta;
    if (!vt || !vt[0] || !vt[1] || !vt[17]) {
        wrangler->release();
        return false;
    }
    // Triple-anchor inside com.apple.AppleGPUWrangler __TEXT:
    // vt[0]=~MetaClass(0x50ae), vt[1]=~MetaClass_del(0x8542), vt[17]=alloc(0x50fc)
    // setGpuPublish @ 0x5fc0, sendEvent @ 0x60ba
    const uintptr_t pub0  = vt[0]  + (0x5fc0u - 0x50aeu);
    const uintptr_t pub1  = vt[1]  - (0x8542u - 0x5fc0u);
    const uintptr_t pub17 = vt[17] + (0x5fc0u - 0x50fcu);
    const uintptr_t evt0  = vt[0]  + (0x60bau - 0x50aeu);
    const uintptr_t evt1  = vt[1]  - (0x8542u - 0x60bau);
    const uintptr_t evt17 = vt[17] + (0x60bau - 0x50fcu);
    if (pub0 != pub1 || pub0 != pub17 || evt0 != evt1 || evt0 != evt17) {
        wrangler->release();
        lhLog("wrangler(%s): AppleGPUWrangler MetaClass offset mismatch (0x%lx/0x%lx/0x%lx)",
              why, (unsigned long)pub0, (unsigned long)pub1, (unsigned long)pub17);
        return false;
    }

    static const uint8_t kPubSig[17] = {
        0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56,
        0x41, 0x54, 0x53, 0x49, 0x89, 0xf6, 0x48, 0x89, 0xfb
    };
    static const uint8_t kEvtSig[23] = {
        0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56,
        0x41, 0x55, 0x41, 0x54, 0x53, 0x48, 0x81, 0xec,
        0xa8, 0x00, 0x00, 0x00, 0x41, 0x89, 0xcc
    };
    if (memcmp((const void *)pub0, kPubSig, sizeof(kPubSig)) != 0 ||
        memcmp((const void *)evt0, kEvtSig, sizeof(kEvtSig)) != 0) {
        wrangler->release();
        lhLog("wrangler(%s): AppleGPUWrangler prologue signature mismatch", why);
        return false;
    }

    using WranglerPubFn = IOReturn (*)(IOService *self, void *req38);
    using WranglerEvtFn = void (*)(IOService *self, uint32_t eventType, uint32_t id, uint32_t flags);
    WranglerPubFn fnPub = (WranglerPubFn)pub0;
    WranglerEvtFn fnEvt = (WranglerEvtFn)evt0;

    if (gLock) IOLockLock(gLock);
    gLastWranglerRepublishAbs = mach_absolute_time();
    gLastWranglerRepublishFbs = fbCount;
    if (gLock) IOLockUnlock(gLock);

    uint8_t req[40] = {};
    *(uint16_t *)(req + 0) = gpuId;
    *(uint32_t *)(req + 2) = 6u;

    *(uint64_t *)(req + 6) = 2ULL; // Detach -> GpuRemoved (0x2), clears bit 31
    IOReturn rDet = fnPub(wrangler, req);
    fnEvt(wrangler, 7u, gpuId, 0u); // GpuTerminated (0x7) -> CoreDisplay erases stale 0-FB GPU entry
    IOSleep(50);
    *(uint64_t *)(req + 6) = 1ULL; // Attach -> GpuAdded (0x1), sets bit 31 with new fbs + agdc
    IOReturn rAtt = fnPub(wrangler, req);

    wrangler->release();
    lhLog("wrangler(%s): republished gpuId=0x%04x (fbs=%u det=0x%x att=0x%x)",
          why, gpuId, fbCount, (unsigned)rDet, (unsigned)rAtt);
    IOLog("LegionHybrid: AppleGPUWrangler republished gpu 0x%04x (fbs=%u det=0x%x att=0x%x)\n",
          gpuId, fbCount, (unsigned)rDet, (unsigned)rAtt);
    return (rDet == kIOReturnSuccess && rAtt == kIOReturnSuccess);
}

static void fbArmFire(thread_call_param_t, thread_call_param_t)
{
    AtomicRunGuard guard(&gFbArmRunning);
    if (!guard.acquired) return;
    if (!gArmed || gRtd3State != 0) {
        gFbArmRetries = 0;
        return;
    }
    unsigned wantHeads = lhExpectedNvFbCount();
    int pub = 0;
    int stablePub = 0;
    int stableTicks = 0;
    const int maxPolls = (gNvAccelPipedMask == 0) ? 80 : 40;
    const unsigned pollMs = 25u;
    for (int i = 0; i < maxPolls; i++) {
        wantHeads = lhExpectedNvFbCount();
        pub = kernSysctlGetInt("debug.nvaccel_heads_published", 0);
        if (pub != 0) {
            if (gNvAccelPipedMask != 0) break;
            if (lhIsContiguousHeadMask(pub) &&
                (unsigned)__builtin_popcount((unsigned)pub) >= wantHeads &&
                nvFbHasActiveDisplay()) {
                if (pub == stablePub) {
                    if (++stableTicks >= 2) break;
                } else {
                    stablePub = pub;
                    stableTicks = 1;
                }
            } else {
                stablePub = 0;
                stableTicks = 0;
            }
        }
        IOSleep(pollMs);
    }
    if (gNvAccelPipedMask == 0 && pub != 0 && (unsigned)__builtin_popcount((unsigned)pub) < wantHeads) {
        lhLog("fbprobe: timed out waiting for %u heads (pub=0x%x), proceeding", wantHeads, pub);
    }
    const bool hasActive = nvFbHasActiveDisplay();
    if ((pub & 1) == 0 || !hasActive) {
        if (gNvFbSeen && gFbArmRetries-- > 0) {
            lhLog("fbprobe: waiting for contiguous slot 0 (pub=0x%x want=%u active=%d), deferring AGDC/Wrangler",
                  pub, wantHeads, (int)hasActive);
            lhScheduleFbArm(250);
        } else {
            if (gNvFbSeen && (gNeedsWakeReflip || !nvFbOpenedByWindowServer())) {
                lhLog("fbprobe: no active DDC display after retries (pub=0x%x)", pub);
            }
            gNeedsWakeReflip = false;
            gFbArmRetries = 0;
        }
        return;
    }
    static int sHoleDeferPub = 0;
    if (!lhIsContiguousHeadMask(pub)) {
        if (sHoleDeferPub != pub && gFbArmRetries-- > 0) {
            sHoleDeferPub = pub;
            lhLog("fbprobe: holey head mask (pub=0x%x want=%u), deferring AGDC/Wrangler once", pub, wantHeads);
            lhScheduleFbArm(200);
            return;
        }
    } else {
        sHoleDeferPub = 0;
    }

    // Note: NVAccel's debug.nvaccel_heads_piped lacks CTLFLAG_KERN, so kernel sysctlbyname() always fails on it.
    // debug.nvaccelfb has CTLFLAG_KERN and reads 1 once registerFramebufferLocked() has armed a scanout pipe.
    const int accelfb = kernSysctlGetInt("debug.nvaccelfb", 0);
    if (accelfb == 1 && gNvAccelPipedMask == 0) {
        gNvAccelPipedMask = pub;
    }
    const bool needAccelPipe = (accelfb != 1) || ((pub & ~gNvAccelPipedMask) != 0);
    bool didArm = false;
    if (needAccelPipe) {
        didArm = true;
        // Never call debug.nvaccelfb=4 when already piped: nvaccelfb_sysctl calls deliverModeChange()
        // while holding gAccel+0x10f8, deadlocking against WindowServer's IOGraphicsFamily lock on hotplug.
        kernSysctlSetInt("debug.nvaccelfb", 4);
        gNvAccelPipedMask |= pub;
    }
    if (kernSysctlGetInt("debug.nvrmfb_agdc", 0) != 1) {
        didArm = true;
        kernSysctlSetInt("debug.nvrmfb_agdc_k5", 1);
        kernSysctlSetInt("debug.nvrmfb_agdc", 1);
        for (int i = 0; i < 50; i++) {
            if (kernSysctlGetInt("debug.nvrmfb_agdc", 0) == 1) break;
            IOSleep(20);
        }
        gLastAgdcStartAbs = mach_absolute_time();
        gAgdcStartedPubMask = pub;
    }
    if (kernSysctlGetInt("debug.nvaccel_iop", 0) != 1) {
        didArm = true;
        kernSysctlSetInt("debug.nvaccel_iop", 1);
    }
    if (gHookedNva) {
        gHookedNva->removeProperty("NVAccelHeadless");
    }
    if (didArm || !nvFbOpenedByWindowServer()) {
        lhLog("fbprobe: armed NVRMNVDAFramebuffer (pub=0x%x piped_mask=0x%x accelfb=%d agdc=%d iop=%d)",
              pub, gNvAccelPipedMask, kernSysctlGetInt("debug.nvaccelfb", 0),
              kernSysctlGetInt("debug.nvrmfb_agdc", 0), kernSysctlGetInt("debug.nvaccel_iop", 0));
    }

    if (kernSysctlGetInt("debug.nvaccel_headless", 0) != 1 && !nvFbHasAnyWedgedZeroHz()) {
        const int waitSteps = didArm ? 12 : 8;
        for (int i = 0; i < waitSteps; i++) {
            if (nvFbOpenedByWindowServer() || nvFbHasAnyWedgedZeroHz()) break;
            IOSleep(25);
        }
    }

    if (!nvFbOpenedByWindowServer()) {
        if (gLastAgdcStartAbs != 0 && gAgdcStartedPubMask != 0 && pub != gAgdcStartedPubMask) {
            uint64_t elapsedNs = 0;
            absolutetime_to_nanoseconds(mach_absolute_time() - gLastAgdcStartAbs, &elapsedNs);
            uint64_t elapsedMs = elapsedNs / 1000000ULL;
            if (elapsedMs < 1150ULL) {
                uint32_t waitMs = (uint32_t)(1150ULL - elapsedMs);
                lhLog("fbprobe: waiting %u ms for NVRMAGDC 1.0s rescan throttle (agdc_pub=0x%x -> pub=0x%x)",
                      waitMs, gAgdcStartedPubMask, pub);
                IOSleep(waitMs);
            }
            gAgdcStartedPubMask = pub;
        }
        bool didReset = lhResetWedgedNvFbIfNeeded();
        IOSleep(didReset ? 40 : 25); // allow AppleGPUWrangler / IOFB state to settle before republish
        bool didRepub = lhRepublishWranglerGpu(didReset ? "recover" : "hotplug");
        bool opened = false;
        for (int i = 0; i < 100; i++) {
            if (nvFbOpenedByWindowServer()) { opened = true; break; }
            IOSleep(50);
        }
        lhLog("fbprobe: WindowServer display connect status after republish: opened=%d repub=%d", (int)opened, (int)didRepub);
        IOLog("LegionHybrid: WindowServer display connect status after republish: opened=%d repub=%d\n", (int)opened, (int)didRepub);
        if (!opened && didRepub && gFbArmRetries-- > 0) {
            lhScheduleFbArm(4000);
            return;
        }
    }
    if (gNeedsWakeReflip) {
        if (nvFbHasActiveDisplay() && nvFbOpenedByWindowServer() && lhReflipNvFbIfNeeded()) {
            gNeedsWakeReflip = false;
        } else if (gFbArmRetries-- > 0) {
            lhScheduleFbArm(120);
            return;
        }
    }
    gFbArmRetries = 0;
}

static bool lhOnNvFbPublished(void *, void *, IOService *newService, IONotifier *)
{
    if (!newService || !gArmed) return true;
    gNvFbSeen = true;
    if (IOService *nub = newService->getProvider()) {
        OSNumber *cur = OSDynamicCast(OSNumber, nub->getProperty("connected-displays"));
        if (!cur || cur->unsigned32BitValue() == 0) {
            nub->setProperty("connected-displays", 1ULL, 32);
        }
    }
    const bool headless = (kernSysctlGetInt("debug.nvaccel_headless", 0) == 1);
    gFbArmRetries = 2;
    if (headless) {
        if (gNvAccelPipedMask != 0) {
            lhLog("fbprobe: secondary NVRMNVDAFramebuffer published -> arming in 350ms");
            lhScheduleFbArm(350);
        } else {
            lhLog("fbprobe: NVRMNVDAFramebuffer published after headless boot -> arming NVAccel pipe in 200ms");
            lhScheduleFbArm(200);
        }
    } else if (gNeedsWakeReflip || gRtd3OnCnt > 0 || gRtd3HpdSeq > 0) {
        lhLog("fbprobe: NVRMNVDAFramebuffer published on hotplug/wake -> arming in 250ms");
        lhScheduleFbArm(250);
    } else {
        // Initial non-headless D0 bring-up is owned by NVRM::autoGo; give it 1.8s before checking for wedged state.
        lhLog("fbprobe: NVRMNVDAFramebuffer published (non-headless boot) -> scheduling 1.8s settle check");
        lhScheduleFbArm(1800);
    }
    return true;
}

static void lhTryInstallAcpiNotifiers()
{
    if (gNotifiersInstalled) return;
    const char *const paths[4] = { kPXSX, kRP01A, kEDP1, kGZFD };
    int armed = 0;
    for (int i = 0; i < 4; i++) {
        if (IOACPIPlatformDevice *dev = acpiDev(paths[i])) {
            gAcpiNotifiers[i] = dev->registerInterest(gIOGeneralInterest, &lhAcpiNotifyHandler, nullptr, nullptr);
            if (gAcpiNotifiers[i]) armed++;
            dev->release();
        }
    }
    if (armed >= 2) {
        gNotifiersInstalled = true;
        lhLog("ACPI HPD GPE notifiers armed on %d nodes (PXSX/RP01/EDP1/GZFD)", armed);
    } else {
        for (int i = 0; i < 4; i++) {
            if (gAcpiNotifiers[i]) { gAcpiNotifiers[i]->remove(); gAcpiNotifiers[i] = nullptr; }
        }
    }
}

static void savePxsxConfig()
{
    IOPCIDevice *px = pciByAcpi(kPXSXPci);
    if (!px) return;
    if (px->extendedConfigRead16(0x00) != 0x10de) {
        px->release();
        return;
    }
    px->saveDeviceState();
    const uint16_t cmd = px->extendedConfigRead16(0x04);
    // Only overwrite our golden snapshot when BusMaster/MemorySpace (and MSI if armed) are intact in D0.
    if (!gPxsxValid || ((cmd & 0x0006u) == 0x0006u && (cmd & 0x0400u))) {
        for (unsigned i = 0; i < 64; i++) {
            gPxsxStdSaved[i] = px->extendedConfigRead32(i * 4);
        }
        UInt8 off = 0;
        gPxsxMsiOff  = px->findPCICapability(0x05, &off) ? off : 0;
        off = 0;
        gPxsxMsixOff = px->findPCICapability(0x11, &off) ? off : 0;
        off = 0;
        gPxsxPcieOff = px->findPCICapability(0x10, &off) ? off : 0;

        gPxsxRebarCnt = 0;
        uint16_t eoff = 0x100;
        for (int guard = 0; guard < 48 && eoff >= 0x100 && eoff <= 0xff0; guard++) {
            uint32_t hdr = px->extendedConfigRead32(eoff);
            if (hdr == 0 || hdr == 0xffffffffu) break;
            if ((hdr & 0xffffu) == 0x0015u) {
                uint32_t ctrl0 = px->extendedConfigRead32(eoff + 0x08);
                unsigned n = (ctrl0 >> 5) & 0x7u;
                if (n > 6) n = 6;
                for (unsigned i = 0; i < n; i++) {
                    gPxsxRebarOff[i]  = (uint16_t)(eoff + 0x08 + i * 8);
                    gPxsxRebarCtrl[i] = px->extendedConfigRead32(gPxsxRebarOff[i]);
                }
                gPxsxRebarCnt = (uint8_t)n;
                break;
            }
            eoff = (uint16_t)((hdr >> 20) & 0xffcu);
        }
        gPxsxValid = true;
        uint16_t msiCtl = gPxsxMsiOff ? (uint16_t)(gPxsxStdSaved[gPxsxMsiOff / 4] >> 16) : 0;
        lhLog("PXSX saved D0 state: cmd=0x%04x msi@0x%02x(ctl=0x%04x) pcie@0x%02x rebar=%u",
              cmd, gPxsxMsiOff, msiCtl, gPxsxPcieOff, gPxsxRebarCnt);
    }
    px->release();
}

static void restorePxsxConfig()
{
    IOPCIDevice *px = pciByAcpi(kPXSXPci);
    if (!px) return;
    if (px->extendedConfigRead16(0x00) != 0x10de) {
        px->release();
        return;
    }
    if (!gPxsxValid) {
        px->restoreDeviceState();
        px->release();
        return;
    }

    // 1. Program Resizable BAR sizes while memory decoding is disabled so 64-bit 8GB BAR1 is not truncated.
    uint16_t preCmd = px->extendedConfigRead16(0x04);
    if (preCmd & 0x0007u) {
        px->extendedConfigWrite16(0x04, (uint16_t)(preCmd & ~0x0007u));
    }
    for (unsigned i = 0; i < gPxsxRebarCnt; i++) {
        px->extendedConfigWrite32(gPxsxRebarOff[i], gPxsxRebarCtrl[i]);
    }

    // 2. Run IOPCIFamily's native restoreDeviceState() (restores extended caps, AER/LTR/L1SS, BARs, MSI shadow).
    px->restoreDeviceState();

    // 3. Enforce BAR0..BAR5, CacheLine/Lat, IntLine, PCIe DevCtl/DevCtl2, MSI/MSI-X, and full Command (0x0406).
    px->extendedConfigWrite16(0x04, (uint16_t)(gPxsxStdSaved[1] & ~0x0007u));
    for (unsigned i = 0; i < gPxsxRebarCnt; i++) {
        if ((px->extendedConfigRead32(gPxsxRebarOff[i]) ^ gPxsxRebarCtrl[i]) & 0x3f00u) {
            px->extendedConfigWrite32(gPxsxRebarOff[i], gPxsxRebarCtrl[i]);
        }
    }
    px->extendedConfigWrite32(0x0c, gPxsxStdSaved[3]);
    for (unsigned reg = 0x10; reg <= 0x24; reg += 4) {
        px->extendedConfigWrite32(reg, gPxsxStdSaved[reg / 4]);
    }
    px->extendedConfigWrite32(0x3c, gPxsxStdSaved[0x3c / 4]);

    if (gPxsxPcieOff && (unsigned)gPxsxPcieOff + 0x2cu <= 256u) {
        uint16_t devCtlSaved  = (uint16_t)(gPxsxStdSaved[(gPxsxPcieOff + 0x08) / 4] & 0xffffu);
        uint16_t devCtl2Saved = (uint16_t)(gPxsxStdSaved[(gPxsxPcieOff + 0x28) / 4] & 0xffffu);
        px->extendedConfigWrite16(gPxsxPcieOff + 0x08, devCtlSaved);
        px->extendedConfigWrite16(gPxsxPcieOff + 0x28, devCtl2Saved);
    }

    if (gPxsxMsiOff && (unsigned)gPxsxMsiOff + 0x14u <= 256u) {
        uint16_t msiCtl = (uint16_t)(gPxsxStdSaved[gPxsxMsiOff / 4] >> 16);
        px->extendedConfigWrite32(gPxsxMsiOff + 0x04, gPxsxStdSaved[(gPxsxMsiOff + 0x04) / 4]);
        if (msiCtl & 0x0080u) {
            px->extendedConfigWrite32(gPxsxMsiOff + 0x08, gPxsxStdSaved[(gPxsxMsiOff + 0x08) / 4]);
            px->extendedConfigWrite32(gPxsxMsiOff + 0x0c, gPxsxStdSaved[(gPxsxMsiOff + 0x0c) / 4]);
            if (msiCtl & 0x0100u) {
                px->extendedConfigWrite32(gPxsxMsiOff + 0x10, gPxsxStdSaved[(gPxsxMsiOff + 0x10) / 4]);
            }
        } else {
            px->extendedConfigWrite32(gPxsxMsiOff + 0x08, gPxsxStdSaved[(gPxsxMsiOff + 0x08) / 4]);
            if (msiCtl & 0x0100u) {
                px->extendedConfigWrite32(gPxsxMsiOff + 0x0c, gPxsxStdSaved[(gPxsxMsiOff + 0x0c) / 4]);
            }
        }
        px->extendedConfigWrite16(gPxsxMsiOff + 0x02, msiCtl);
    }

    if (gPxsxMsixOff && (unsigned)gPxsxMsixOff + 4u <= 256u) {
        uint16_t msixCtl = (uint16_t)(gPxsxStdSaved[gPxsxMsixOff / 4] >> 16);
        if (msixCtl & 0x8000u) {
            px->extendedConfigWrite16(gPxsxMsixOff + 0x02, msixCtl);
        }
    }

    uint16_t wantCmd = (uint16_t)(gPxsxStdSaved[1] & 0xffffu);
    px->extendedConfigWrite16(0x04, wantCmd);

    uint16_t cmdNow = px->extendedConfigRead16(0x04);
    uint16_t msiNow = gPxsxMsiOff ? px->extendedConfigRead16(gPxsxMsiOff + 0x02) : 0;
    lhLog("PXSX restored D0 state: cmd=0x%04x msi_ctl=0x%04x bar0=0x%08x bar1_hi=0x%08x",
          cmdNow, msiNow, px->extendedConfigRead32(0x10), px->extendedConfigRead32(0x1c));
    px->release();
}

static void notifyNhdaDriver(uint32_t msg)
{
    IOPCIDevice *nhda = pciByAcpi(kNHDAPci);
    if (!nhda) return;
    OSIterator *it = nhda->getClientIterator();
    if (it) {
        while (OSObject *obj = it->getNextObject()) {
            if (IOService *client = OSDynamicCast(IOService, obj)) {
                IOReturn r = client->message(msg, nhda, nullptr);
                lhLog("NHDA RTD3 notify 0x%x -> 0x%x", (unsigned)msg, (unsigned)r);
            }
        }
        it->release();
    }
    nhda->release();
}

static void saveNhdaConfig()
{
    IOPCIDevice *nhda = pciByAcpi(kNHDAPci);
    if (!nhda) return;
    uint16_t vid = nhda->extendedConfigRead16(0x00);
    if (vid == 0x10de) {
        nhda->saveDeviceState();
        const uint16_t cmd = nhda->extendedConfigRead16(0x04);
        if (!gNhdaValid || ((cmd & 0x0006u) == 0x0006u)) {
            for (unsigned i = 0; i < 64; i++) {
                gNhdaStdSaved[i] = nhda->extendedConfigRead32(i * 4);
            }
            UInt8 off = 0;
            gNhdaMsiOff  = nhda->findPCICapability(0x05, &off) ? off : 0;
            off = 0;
            gNhdaPcieOff = nhda->findPCICapability(0x10, &off) ? off : 0;
            gNhdaSnoop4e = nhda->extendedConfigRead8(0x4e);
            gNhdaValid = true;
            lhLog("NHDA saved D0 state: cmd=0x%04x msi@0x%02x pcie@0x%02x",
                  cmd, gNhdaMsiOff, gNhdaPcieOff);
        }
    }
    nhda->release();
}

static void restoreNhdaConfig()
{
    IOPCIDevice *nhda = pciByAcpi(kNHDAPci);
    if (!nhda) return;
    if (nhda->extendedConfigRead16(0x00) != 0x10de) {
        nhda->release();
        return;
    }
    if (!gNhdaValid) {
        nhda->restoreDeviceState();
        nhda->release();
        return;
    }
    nhda->restoreDeviceState();
    nhda->extendedConfigWrite16(0x04, (uint16_t)(gNhdaStdSaved[1] & ~0x0007u));
    nhda->extendedConfigWrite32(0x0c, gNhdaStdSaved[0x0c / 4]);
    nhda->extendedConfigWrite32(0x10, gNhdaStdSaved[0x10 / 4]);
    nhda->extendedConfigWrite32(0x14, gNhdaStdSaved[0x14 / 4]);
    nhda->extendedConfigWrite32(0x3c, gNhdaStdSaved[0x3c / 4]);
    nhda->extendedConfigWrite8(0x4e, gNhdaSnoop4e);
    if (gNhdaPcieOff && (unsigned)gNhdaPcieOff + 0x2cu <= 256u) {
        uint16_t devCtl  = (uint16_t)(gNhdaStdSaved[(gNhdaPcieOff + 0x08) / 4] & 0xffffu);
        uint16_t devCtl2 = (uint16_t)(gNhdaStdSaved[(gNhdaPcieOff + 0x28) / 4] & 0xffffu);
        nhda->extendedConfigWrite16(gNhdaPcieOff + 0x08, devCtl);
        nhda->extendedConfigWrite16(gNhdaPcieOff + 0x28, devCtl2);
    }
    if (gNhdaMsiOff && (unsigned)gNhdaMsiOff + 0x14u <= 256u) {
        uint16_t msiCtl = (uint16_t)(gNhdaStdSaved[gNhdaMsiOff / 4] >> 16);
        nhda->extendedConfigWrite32(gNhdaMsiOff + 0x04, gNhdaStdSaved[(gNhdaMsiOff + 0x04) / 4]);
        if (msiCtl & 0x0080u) {
            nhda->extendedConfigWrite32(gNhdaMsiOff + 0x08, gNhdaStdSaved[(gNhdaMsiOff + 0x08) / 4]);
            nhda->extendedConfigWrite32(gNhdaMsiOff + 0x0c, gNhdaStdSaved[(gNhdaMsiOff + 0x0c) / 4]);
            if (msiCtl & 0x0100u) {
                nhda->extendedConfigWrite32(gNhdaMsiOff + 0x10, gNhdaStdSaved[(gNhdaMsiOff + 0x10) / 4]);
            }
        } else {
            nhda->extendedConfigWrite32(gNhdaMsiOff + 0x08, gNhdaStdSaved[(gNhdaMsiOff + 0x08) / 4]);
            if (msiCtl & 0x0100u) {
                nhda->extendedConfigWrite32(gNhdaMsiOff + 0x0c, gNhdaStdSaved[(gNhdaMsiOff + 0x0c) / 4]);
            }
        }
        nhda->extendedConfigWrite16(gNhdaMsiOff + 0x02, msiCtl);
    }
    nhda->extendedConfigWrite16(0x04, (uint16_t)(gNhdaStdSaved[1] & 0xffffu));
    uint16_t cmdNow = nhda->extendedConfigRead16(0x04);
    uint16_t msiNow = gNhdaMsiOff ? nhda->extendedConfigRead16(gNhdaMsiOff + 0x02) : 0;
    lhLog("NHDA restored D0 state: cmd=0x%04x msi_ctl=0x%04x bar0=0x%08x",
          cmdNow, msiNow, nhda->extendedConfigRead32(0x10));
    nhda->release();
}

static bool matchRtd3Suffix(const char *name, const char *suffix)
{
    if (!name || !suffix) return false;
    if (!strnstr(name, "RP01", strlen(name)) && !strnstr(name, "NVRTD3", strlen(name))) return false;
    size_t nl = strlen(name), sl = strlen(suffix);
    return nl >= sl && !strcmp(name + nl - sl, suffix);
}

static IOReturn lhRtd3PowerOff()
{
    IOLockLock(gRtd3Lock);
    if (!gArmed || !gRtd3Enable) {
        lhLog("RTD3 _OFF refused (armed=%d enable=%d)", (int)gArmed, gRtd3Enable);
        IOLockUnlock(gRtd3Lock);
        return kIOReturnBusy;
    }
    maskRp01HotplugAndSaveBridgeLocked();
    savePxsxConfig();
    notifyNhdaDriver(kLhMsgNhdaRtd3WillOff);
    saveNhdaConfig();
    // Arm RP01 D3 wake enable (WKEN=1) so POFF sets WAKG to ACPI GPE mode (ssdt17 _DSW/POFF)
    OSObject *dswArgs[3] = {
        OSNumber::withNumber(1ull, 32),
        OSNumber::withNumber(0ull, 32),
        OSNumber::withNumber(3ull, 32),
    };
    evalLog(kRP01A, "_DSW", dswArgs, 3);
    for (int i = 0; i < 3; i++) OSSafeReleaseNULL(dswArgs[i]);

    evalLog(kEC0, "GATY", nullptr, 0);
    // Run firmware RP01.MEJ0() (acquires EC0.LFCM, clears EC0.GATY=0 so EC stops polling dGPU temp over SMBus,
    // saves LREN->LTRE, then runs DL23 + POFF). Fall back to DL23 + POFF if MEJ0 is unavailable.
    IOReturn rOff = evalLog(kRP01A, "MEJ0", nullptr, 0);
    if (rOff != kIOReturnSuccess) {
        lhLog("RTD3 _OFF: MEJ0 returned 0x%x -> fallback DL23 + POFF", (unsigned)rOff);
        evalLog(kRP01A, "DL23", nullptr, 0);
        IOSleep(10);
        rOff = evalLog(kRP01A, "POFF", nullptr, 0);
    }
    if (rOff != kIOReturnSuccess) {
        lhLog("RTD3 _OFF: POFF/MEJ0 returned 0x%x -> rolling back link to D0", (unsigned)rOff);
        evalLog(kRP01A, "L23D", nullptr, 0);
        if (IOPCIDevice *rp = pciRp01()) {
            restoreRp01BridgeAndClearSlotStat(rp);
            rp->release();
        }
        evalLog(kEC0, "GATY", nullptr, 0);
        gRtd3State = 0;
        notifyNhdaDriver(kLhMsgNhdaRtd3DidOn);
        IOLockUnlock(gRtd3Lock);
        return rOff;
    }
    setLdis(true);
    evalLog(kEC0, "GATY", nullptr, 0);
    // Arm Lenovo PCH HDMI (_E02) & USB-C DP (_E03) hotplug GPEs while RTX 5070 is in 0W D3cold (ssdt17 PXP_._OFF)
    evalLog(kGZFD, "HTPL", nullptr, 0);

    if (gNvPmWaitedPtr) gLastNvPmWaited = *gNvPmWaitedPtr;
    gPmGateWakeLogged = -1;
    gRtd3State = 3;
    gRtd3OffCnt++;
    gNeedsWakeReflip = false;
    lhLog("RTD3 -> D3cold (0W): _DSW + MEJ0(GATY=0+DL23+POFF) + LDIS=1 + GZFD.HTPL complete (off_count=%d)", gRtd3OffCnt);
    IOLog("LegionHybrid: RTD3 -> D3cold (0W) complete (off_count=%d, HPD GPE armed)\n", gRtd3OffCnt);
    IOLockUnlock(gRtd3Lock);
    return kIOReturnSuccess;
}

static IOReturn lhRtd3PowerOn()
{
    IOLockLock(gRtd3Lock);
    if (!gArmed) {
        lhLog("RTD3 _ON refused (not armed)");
        IOLockUnlock(gRtd3Lock);
        return kIOReturnNotPermitted;
    }

    IOPCIDevice *rp = pciRp01();
    if (!rp) {
        lhLog("RTD3 _ON: RP01 IOPCIDevice missing");
        IOLockUnlock(gRtd3Lock);
        return kIOReturnNotFound;
    }

    uint16_t lctl0 = rp->configRead16(0x50);
    uint16_t lsts0 = rp->configRead16(0x52);
    if (gRtd3State == 0 && !(lctl0 & 0x0010) && (lsts0 & 0x2000)) {
        IOPCIDevice *px0 = pciByAcpi(kPXSXPci);
        uint16_t vid0 = px0 ? px0->extendedConfigRead16(0x00) : 0xffff;
        if (px0) px0->release();
        if (vid0 == 0x10de) {
            rp->release();
            if (gNvPmWaitedPtr) gLastNvPmWaited = *gNvPmWaitedPtr;
            gPmGateWakeLogged = -1;
            gRtd3OnCnt++;
            lhLog("RTD3 _ON: link & 0x10de already active (LSTS=0x%04x)", lsts0);
            IOLockUnlock(gRtd3Lock);
            return kIOReturnSuccess;
        }
    }

    // 1. Verify Lenovo EC HPFF latch REJF(2) == 0 before applying dGPU power
    uint64_t rejf2 = ~0ULL;
    OSObject *arg2[1] = { OSNumber::withNumber(2ull, 32) };
    IOReturn rEc = evalLog(kEC0, "REJF", arg2, 1, &rejf2);
    OSSafeReleaseNULL(arg2[0]);
    if (rEc != kIOReturnSuccess || rejf2 != 0) {
        rp->release();
        lhLog("RTD3 _ON ABORT: EC0 REJF(2)=0x%llx (r=0x%x)", rejf2, (unsigned)rEc);
        IOLog("LegionHybrid: RTD3 _ON ABORT: EC0 REJF(2)=0x%llx\n", rejf2);
        IOLockUnlock(gRtd3Lock);
        return kIOReturnAborted;
    }

    // 2. Mask RP01 slot hotplug interrupts & clear LDIS=0 BEFORE PON_ + L23D so IOPCIBridge never sees surprise removal
    uint64_t t0_ns = 0;
    absolutetime_to_nanoseconds(mach_absolute_time(), &t0_ns);
    uint16_t sctlPre = rp->configRead16(0x58);
    if (sctlPre & kSlotCtlHpMask) {
        rp->configWrite16(0x58, (uint16_t)(sctlPre & ~kSlotCtlHpMask));
    }
    rp->configWrite16(0x5a, kSlotStatHpClr);
    setLdis(false);
    if (rp->configRead16(0x50) & 0x0010) {
        rp->release();
        lhLog("RTD3 _ON ABORT: failed to clear RP01 LDIS");
        IOLockUnlock(gRtd3Lock);
        return kIOReturnIOError;
    }
    IOSleep(5);

    evalLog(kRP01A, "PON_", nullptr, 0);
    evalLog(kRP01A, "L23D", nullptr, 0);

    // 3. Poll DLLA=1 (Link Status bit 13) up to 2000 ms; rollback immediately on failure so EC 12s cutoff never fires
    bool dllaOk = false;
    uint16_t lsts = 0;
    for (int i = 0; i < 200; i++) {
        lsts = rp->configRead16(0x52);
        if (lsts & 0x2000) {
            dllaOk = true;
            break;
        }
        IOSleep(10);
    }
    if (dllaOk) {
        restoreRp01BridgeAndClearSlotStat(rp);
    } else {
        rp->configWrite16(0x5a, kSlotStatHpClr);
    }
    rp->release();

    if (!dllaOk) {
        gRtd3Rollbacks++;
        lhLog("RTD3 _ON ROLLBACK: DLLA=0 after 2000ms (LSTS=0x%04x) -> immediate DL23+POFF+LDIS=1", lsts);
        IOLog("LegionHybrid: RTD3 _ON ROLLBACK: DLLA=0 after 2000ms -> immediate DL23+POFF+LDIS=1\n");
        if (evalLog(kRP01A, "MEJ0", nullptr, 0) != kIOReturnSuccess) {
            evalLog(kRP01A, "DL23", nullptr, 0);
            evalLog(kRP01A, "POFF", nullptr, 0);
        }
        setLdis(true);
        if (gNvPmWaitedPtr) gLastNvPmWaited = *gNvPmWaitedPtr;
        gPmGateWakeLogged = -1;
        gRtd3State = 3;
        IOLockUnlock(gRtd3Lock);
        return kIOReturnNotResponding;
    }

    // 4. Wait PCIe post-DLLA Trhfa settle and verify 3:0:0 config space answers vendor 0x10de before NVRM::pciRestoreAfterWake
    IOSleep(10);
    IOPCIDevice *pxsx = pciByAcpi(kPXSXPci);
    uint16_t vid = 0xffff;
    for (int i = 0; i < 120; i++) {
        if (!pxsx) pxsx = pciByAcpi(kPXSXPci);
        if (pxsx) {
            vid = pxsx->extendedConfigRead16(0x00);
            if (vid == 0x10de) break;
        }
        IOSleep(5);
    }
    if (pxsx) pxsx->release();
    if (vid != 0x10de) {
        gRtd3Rollbacks++;
        lhLog("RTD3 _ON ROLLBACK: LSTS=0x%04x but 3:0:0 vid=0x%04x != 0x10de -> DL23+POFF+LDIS=1", lsts, vid);
        IOLog("LegionHybrid: RTD3 _ON ROLLBACK: 3:0:0 vid=0x%04x -> DL23+POFF+LDIS=1\n", vid);
        if (evalLog(kRP01A, "MEJ0", nullptr, 0) != kIOReturnSuccess) {
            evalLog(kRP01A, "DL23", nullptr, 0);
            evalLog(kRP01A, "POFF", nullptr, 0);
        }
        setLdis(true);
        evalLog(kGZFD, "HTPL", nullptr, 0);
        if (gNvPmWaitedPtr) gLastNvPmWaited = *gNvPmWaitedPtr;
        gPmGateWakeLogged = -1;
        gRtd3State = 3;
        IOLockUnlock(gRtd3Lock);
        return kIOReturnDeviceError;
    }
    restorePxsxConfig();
    restoreNhdaConfig();
    notifyNhdaDriver(kLhMsgNhdaRtd3DidOn);

    uint64_t t1_ns = 0;
    absolutetime_to_nanoseconds(mach_absolute_time(), &t1_ns);
    unsigned wakeMs = (unsigned)((t1_ns > t0_ns) ? ((t1_ns - t0_ns) / 1000000ULL) : 0);

    if (gNvPmWaitedPtr) gLastNvPmWaited = *gNvPmWaitedPtr;
    gPmGateWakeLogged = -1;
    gRtd3State = 0;
    gRtd3OnCnt++;
    gNeedsWakeReflip = true;
    gFbArmRetries = 10;
    lhLog("RTD3 -> D0 awake: LSTS=0x%04x vid=0x%04x in %u ms (on_count=%d)", lsts, vid, wakeMs, gRtd3OnCnt);
    IOLog("LegionHybrid: RTD3 -> D0 awake: LSTS=0x%04x vid=0x%04x in %u ms (on_count=%d)\n", lsts, vid, wakeMs, gRtd3OnCnt);
    lhScheduleFbProbe(10, 40);
    IOLockUnlock(gRtd3Lock);
    return (vid == 0x10de) ? kIOReturnSuccess : kIOReturnDeviceError;
}

static IOReturn lhHookedEvaluateObject(IOACPIPlatformDevice *self, const char *objectName,
                                       OSObject **result, OSObject *params[],
                                       IOItemCount paramCount, IOOptionBits options)
{
    if (objectName) {
        if (matchRtd3Suffix(objectName, "._OFF")) {
            if (result) *result = nullptr;
            return lhRtd3PowerOff();
        }
        if (matchRtd3Suffix(objectName, "._ON")) {
            if (result) *result = nullptr;
            return lhRtd3PowerOn();
        }
    }
    return gOrigAcpiEval(self, objectName, result, params, paramCount, options);
}

static bool lhCreatorIsWindowServer(const char *c)
{
    if (!c) return false;
    for (const char *p = c; *p; ++p) {
        if (p[0] == ',' && p[1] == ' ') {
            return strcmp(p + 2, "WindowServer") == 0;
        }
    }
    return false;
}

static bool lhIsWindowServerClient(const IORegistryEntry *uc)
{
    if (!uc) return false;
    bool isWs = false;
    if (OSObject *prop = uc->copyProperty("IOUserClientCreator")) {
        if (OSString *s = OSDynamicCast(OSString, prop)) {
            isWs = lhCreatorIsWindowServer(s->getCStringNoCopy());
        }
        prop->release();
    }
    return isWs;
}

static OSIterator *lhHookedNvaGetClients(const IOService *self)
{
    if (gRtd3Enable && (!gNvFbSeen || !nvFbHasActiveDisplay()) && gEmptyClients) {
        // NVK opens NVRMUserClient (IOAccelNVRMBridge) via NVAccel, which attaches it to IOAccelNVRMCarrier
        // children rather than NVAccel/NVRM directly. Expose non-WindowServer NVRMUserClients only during
        // NVRM RTD3 client polls; Apple IOAcceleratorFamily2 callers still receive gEmptyClients.
        if (self && current_thread() == gRtd3ClientQueryThread) {
            OSArray *rmClients = nullptr;
            if (OSIterator *cit = self->getChildIterator(gIOServicePlane)) {
                while (OSObject *co = cit->getNextObject()) {
                    if (!co->metaCast("IOAccelNVRMCarrier")) continue;
                    IOService *carrier = OSDynamicCast(IOService, co);
                    if (!carrier) continue;
                    if (OSIterator *uit = carrier->getClientIterator()) {
                        while (OSObject *uo = uit->getNextObject()) {
                            if (!uo->metaCast("NVRMUserClient")) continue;
                            if (lhIsWindowServerClient(OSDynamicCast(IORegistryEntry, uo))) continue;
                            if (!rmClients) rmClients = OSArray::withCapacity(4);
                            if (rmClients) rmClients->setObject(uo);
                        }
                        uit->release();
                    }
                }
                cit->release();
            }
            if (rmClients) {
                OSIterator *it = OSCollectionIterator::withCollection(rmClients);
                rmClients->release();
                if (it) return it;
            }
        }
        if (OSIterator *empty = OSCollectionIterator::withCollection(gEmptyClients)) {
            return empty;
        }
    }
    return gOrigNvaGetClients ? gOrigNvaGetClients(self) : nullptr;
}

static int lhHookedNvrmRtd3Clients(void *ctx)
{
    if (!gOrigNvrmRtd3Clients) return 0;
    gRtd3ClientQueryThread = current_thread();
    int r = gOrigNvrmRtd3Clients(ctx);
    gRtd3ClientQueryThread = nullptr;
    return r;
}

static int lhHookedNvrmRtd3ClientsActive(void *ctx)
{
    if (!gOrigNvrmRtd3ClientsActive) return 0;
    gRtd3ClientQueryThread = current_thread();
    int r = gOrigNvrmRtd3ClientsActive(ctx);
    gRtd3ClientQueryThread = nullptr;
    return r;
}

static uint32_t lhHookedNvrmRtd3Heads(void *ctx)
{
    const volatile uint8_t *pmClosed = gNvPmClosedPtr;
    const volatile int64_t *pmWaited = gNvPmWaitedPtr;
    NvrmRtd3HeadsFn origHeads = gOrigNvrmRtd3Heads;
    if (gArmed) {
        // Never gate wake paths on gRtd3Enable: clearing debug.legionhybrid_rtd3_enable while
        // in D3cold must still allow S3-sleep wake and PM-gate deadlock recovery.
        if (gRtd3State == 3 && gWakeForSleep) {
            lhLog("RTD3 S3-sleep wake: waking dGPU D3cold -> D0 before NVRM suspend");
            return 1;
        }
        if (gRtd3State == 3 && pmClosed && pmWaited && *pmClosed) {
            int64_t w = *pmWaited;
            if (w != gLastNvPmWaited) {
                if (gPmGateWakeLogged != w) {
                    gPmGateWakeLogged = w;
                    lhLog("RTD3 PM-gate wake: nv_xnu_pm_enter waited=%lld while in D3cold", (long long)w);
                }
                return 1;
            }
        }
        if (gRtd3Enable && !nvFbHasActiveDisplay()) {
            // Ignore empty NVRMNVDAFramebuffer shell left in IORegistry after external monitor unplug.
            return 0;
        }
    }
    return origHeads ? origHeads(ctx) : 0;
}

struct NvrmLayout {
    const char *version;
    uintptr_t vt0, vt1, vt17;
    uintptr_t rtd3ArmOff;
    uint8_t   armSig[15];
    size_t    dispHeadsOff;
    size_t    dispHeadsNext;
    size_t    armCallOff;
    size_t    nvArmSlotOff;
    uintptr_t pmEnterOff;
    size_t    pmClosedCheckOff;
    size_t    pmWaitedLeaOff;
};

static const NvrmLayout kNvrmLayouts[] = {
    {
        "3.4.1",
        0x000010c0u, 0x000128b0u, 0x000019e0u,
        0x0000bba0u,
        { 0x55, 0x48, 0x89, 0xe5, 0x48, 0x83, 0xec, 0x40,
          0x48, 0x89, 0x7d, 0xc0, 0x48, 0x8d, 0x05 },
        0x0fu, 0x13u, 0x5du, 0x12au,
        0x00000730u, 0x2bu, 0x34u,
    },
    {
        "3.0",
        0x000010c0u, 0x00010b50u, 0x000019a0u,
        0x0000aef0u,
        { 0x55, 0x48, 0x89, 0xe5, 0x48, 0x83, 0xec, 0x40,
          0x48, 0x89, 0x7d, 0xc8, 0x48, 0x8d, 0x05 },
        0x0fu, 0x13u, 0x52u, 0x11fu,
        0x00000730u, 0x2bu, 0x34u,
    },
};

struct NvrmResolved {
    const char *tag;
    uintptr_t arm0;
    size_t    dispHeadsOff;
    size_t    dispHeadsNext;
    size_t    armCallOff;
    size_t    nvArmSlotOff;
    uintptr_t pmEnter;
    size_t    pmClosedOff;
    size_t    pmWaitedOff;
};

static bool lhResolveNvrmDynamic(uintptr_t vt0, NvrmResolved *out)
{
    if (!vt0 || !out) return false;
    uintptr_t textStart = 0;
    size_t textSize = 0;
    if (!lhFindKextText(vt0, &textStart, &textSize)) return false;

    static const uint8_t kPatArm[67] = {
        0x55,0x48,0x89,0xe5,0x48,0x83,0xec,0x40,0x48,0x89,0x7d,0x00,0x48,0x8d,0x05,0x00,0x00,0x00,0x00,0x48,
        0x89,0x45,0x00,0x48,0x8d,0x05,0x00,0x00,0x00,0x00,0x48,0x89,0x45,0x00,0x48,0x8d,0x05,0x00,0x00,0x00,
        0x00,0x48,0x89,0x45,0x00,0x48,0x8d,0x05,0x00,0x00,0x00,0x00,0x48,0x89,0x45,0x00,0x48,0x8d,0x05,0x00,
        0x00,0x00,0x00,0x48,0x89,0x45,0x00
    };
    static const uint8_t kMaskArm[67] = {
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,
        0xff,0xff,0x00,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0x00,0xff,0xff,0xff,0x00,0x00,0x00,
        0x00,0xff,0xff,0xff,0x00,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0x00,0xff,0xff,0xff,0x00,
        0x00,0x00,0x00,0xff,0xff,0xff,0x00
    };
    size_t armHits = 0;
    const uintptr_t arm0 = lhScanTextUnique(textStart, textSize, kPatArm, kMaskArm, sizeof(kPatArm), &armHits);
    if (!arm0 || arm0 + 0x90u > textStart + textSize) return false;

    static const uint8_t kPatArmCall[15] = {
        0x48,0x8d,0x7d,0x00,0xe8,0x00,0x00,0x00,0x00,0x48,0x83,0xc4,0x40,0x5d,0xc3
    };
    static const uint8_t kMaskArmCall[15] = {
        0xff,0xff,0xff,0x00,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0xff
    };
    size_t callHits = 0;
    const uintptr_t callSite = lhScanTextUnique(arm0 + 0x40u, 0x40u, kPatArmCall, kMaskArmCall, sizeof(kPatArmCall), &callHits);
    if (!callSite) return false;
    const size_t armCallOff = (size_t)((callSite + 4u) - arm0);

    int32_t dispArmCall = 0;
    memcpy(&dispArmCall, (const uint8_t *)arm0 + armCallOff + 1u, sizeof(dispArmCall));
    const uintptr_t nvRtd3Arm = (uintptr_t)((intptr_t)(arm0 + armCallOff + 5u) + dispArmCall);
    if (nvRtd3Arm < textStart || nvRtd3Arm + 0x200u > textStart + textSize) return false;

    static const uint8_t kNvArmSlotSig[10] = {
        0x48, 0x8b, 0x03, 0x48, 0x8b, 0x4b, 0x08, 0x48, 0x89, 0x0d
    };
    static const uint8_t kNvArmSlotMask[10] = {
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff
    };
    size_t slotHits = 0;
    const uintptr_t slotSite = lhScanTextUnique(nvRtd3Arm, 0x200u, kNvArmSlotSig, kNvArmSlotMask, sizeof(kNvArmSlotSig), &slotHits);
    if (!slotSite) return false;

    static const uint8_t kPatPm[64] = {
        0x55,0x48,0x89,0xe5,0x41,0x56,0x53,0x4c,0x8b,0x35,0x00,0x00,0x00,0x00,0x31,0xdb,
        0x4d,0x85,0xf6,0x74,0x00,0xe8,0x00,0x00,0x00,0x00,0x48,0x3b,0x05,0x00,0x00,0x00,
        0x00,0x74,0x00,0x4c,0x89,0xf7,0xe8,0x00,0x00,0x00,0x00,0xf6,0x05,0x00,0x00,0x00,
        0x00,0x01,0x74,0x00,0x48,0x8d,0x35,0x00,0x00,0x00,0x00,0xbf,0x01,0x00,0x00,0x00
    };
    static const uint8_t kMaskPm[64] = {
        0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,
        0xff,0xff,0xff,0xff,0x00,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0x00,0x00,0x00,
        0x00,0xff,0x00,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0x00,0x00,0x00,
        0x00,0xff,0xff,0x00,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff
    };
    size_t pmHits = 0;
    const uintptr_t pmEnter = lhScanTextUnique(textStart, textSize, kPatPm, kMaskPm, sizeof(kPatPm), &pmHits);
    if (!pmEnter) return false;

    out->tag = "dynamic";
    out->arm0 = arm0;
    out->dispHeadsOff = 0x0fu;
    out->dispHeadsNext = 0x13u;
    out->armCallOff = armCallOff;
    out->nvArmSlotOff = (size_t)(slotSite - nvRtd3Arm);
    out->pmEnter = pmEnter;
    out->pmClosedOff = 0x2bu;
    out->pmWaitedOff = 0x34u;
    return true;
}

static bool lhResolveNvrmFast(const uintptr_t *vt, NvrmResolved *out)
{
    for (const NvrmLayout &ly : kNvrmLayouts) {
        const uintptr_t a0  = vt[0]  + (ly.rtd3ArmOff - ly.vt0);
        const uintptr_t a1  = vt[1]  - (ly.vt1 - ly.rtd3ArmOff);
        const uintptr_t a17 = vt[17] + (ly.rtd3ArmOff - ly.vt17);
        if (a0 != a1 || a0 != a17) continue;
        const uint8_t *ab = (const uint8_t *)a0;
        if (memcmp(ab, ly.armSig, sizeof(ly.armSig)) == 0 && ab[ly.armCallOff] == 0xe8) {
            const uintptr_t pm0  = vt[0]  - (ly.vt0  - ly.pmEnterOff);
            const uintptr_t pm1  = vt[1]  - (ly.vt1  - ly.pmEnterOff);
            const uintptr_t pm17 = vt[17] - (ly.vt17 - ly.pmEnterOff);
            out->tag = ly.version;
            out->arm0 = a0;
            out->dispHeadsOff = ly.dispHeadsOff;
            out->dispHeadsNext = ly.dispHeadsNext;
            out->armCallOff = ly.armCallOff;
            out->nvArmSlotOff = ly.nvArmSlotOff;
            out->pmEnter = (pm0 == pm1 && pm0 == pm17) ? pm0 : 0;
            out->pmClosedOff = ly.pmClosedCheckOff;
            out->pmWaitedOff = ly.pmWaitedLeaOff;
            return true;
        }
    }
    return false;
}

static void lhTryHookNvrmRtd3Heads()
{
    if (!gArmed || !gRtd3BootArg || gNvrmHeadsHooked) return;
    const OSSymbol *sym = OSSymbol::withCStringNoCopy("NVRM");
    const OSMetaClass *meta = sym ? OSMetaClass::getMetaClassWithName(sym) : nullptr;
    if (sym) sym->release();
    if (!meta) return;

    const uintptr_t *vt = *(const uintptr_t *const *)meta;
    if (!vt || !vt[0] || !vt[1] || !vt[17]) return;

    static uintptr_t sNvrmFailVt0 = 0;
    if (vt[0] == sNvrmFailVt0) return;
    NvrmResolved res = {};
    if (!lhResolveNvrmFast(vt, &res)) {
        if (!lhResolveNvrmDynamic(vt[0], &res)) {
            sNvrmFailVt0 = vt[0];
            lhLog("RTD3 NVRM rtd3Arm layout+dynamic scan mismatch (cached for vt0=0x%lx)", (unsigned long)vt[0]);
            return;
        }
        lhLog("RTD3 NVRM resolved via dynamic scan (arm=0x%lx pm=0x%lx)",
              (unsigned long)res.arm0, (unsigned long)res.pmEnter);
    }

    const uintptr_t arm0 = res.arm0;
    const uint8_t *ab = (const uint8_t *)arm0;
    int32_t dispHeads = 0, dispArmCall = 0;
    memcpy(&dispHeads, ab + res.dispHeadsOff, sizeof(dispHeads));
    memcpy(&dispArmCall, ab + res.armCallOff + 1u, sizeof(dispArmCall));
    const uintptr_t origHeads = (uintptr_t)((intptr_t)(arm0 + res.dispHeadsNext) + dispHeads);
    const uintptr_t nvRtd3Arm = (uintptr_t)((intptr_t)(arm0 + res.armCallOff + 5u) + dispArmCall);

    const uint8_t *nb = (const uint8_t *)nvRtd3Arm;
    static const uint8_t kNvArmSlotSig[10] = {
        0x48, 0x8b, 0x03, 0x48, 0x8b, 0x4b, 0x08, 0x48, 0x89, 0x0d
    };
    if (memcmp(nb + res.nvArmSlotOff, kNvArmSlotSig, sizeof(kNvArmSlotSig)) != 0) {
        lhLog("RTD3 NVRM %s _nv_rtd3_arm g_ops+8 signature mismatch", res.tag);
        return;
    }
    int32_t dispSlot = 0;
    memcpy(&dispSlot, nb + res.nvArmSlotOff + sizeof(kNvArmSlotSig), sizeof(dispSlot));
    uintptr_t *slot = (uintptr_t *)((intptr_t)(nvRtd3Arm + res.nvArmSlotOff + sizeof(kNvArmSlotSig) + 4u) + dispSlot);
    if (*slot != origHeads) {
        lhLog("RTD3 NVRM %s g_ops+8 not armed yet or unexpected (*slot=0x%lx vs 0x%lx)",
              res.tag, (unsigned long)*slot, (unsigned long)origHeads);
        return;
    }
    gNvrmRtd3HeadsSlot = slot;
    gOrigNvrmRtd3Heads = (NvrmRtd3HeadsFn)origHeads;
    *gNvrmRtd3HeadsSlot = (uintptr_t)&lhHookedNvrmRtd3Heads;
    uintptr_t nvTextStart = 0;
    size_t nvTextSize = 0;
    if (lhFindKextText(vt[0], &nvTextStart, &nvTextSize)) {
        if (slot[1] >= nvTextStart && slot[1] < nvTextStart + nvTextSize) {
            gNvrmRtd3ClientsSlot = &slot[1];
            gOrigNvrmRtd3Clients = (NvrmRtd3ClientsFn)slot[1];
            *gNvrmRtd3ClientsSlot = (uintptr_t)&lhHookedNvrmRtd3Clients;
        }
        if (slot[6] >= nvTextStart && slot[6] < nvTextStart + nvTextSize) {
            gNvrmRtd3ClientsActiveSlot = &slot[6];
            gOrigNvrmRtd3ClientsActive = (NvrmRtd3ClientsFn)slot[6];
            *gNvrmRtd3ClientsActiveSlot = (uintptr_t)&lhHookedNvrmRtd3ClientsActive;
        }
    }
    gNvrmHeadsHooked = 1;
    lhLog("RTD3 NVRM %s g_ops hooked (slot=%p heads=0x%lx clients=0x%lx active=0x%lx)",
          res.tag, (void *)slot, (unsigned long)origHeads,
          (unsigned long)gOrigNvrmRtd3Clients, (unsigned long)gOrigNvrmRtd3ClientsActive);
    IOLog("LegionHybrid: RTD3 NVRM %s rtd3Heads+clients filter armed\n", res.tag);

    const uint8_t *pb = (const uint8_t *)res.pmEnter;
    const size_t cOff = res.pmClosedOff;
    const size_t wOff = res.pmWaitedOff;
    if (pb &&
        pb[0] == 0x55 && pb[1] == 0x48 && pb[2] == 0x89 && pb[3] == 0xe5 &&
        pb[4] == 0x41 && pb[5] == 0x56 && pb[6] == 0x53 &&
        pb[cOff] == 0xf6 && pb[cOff + 1] == 0x05 && pb[cOff + 6] == 0x01 &&
        pb[wOff] == 0x48 && pb[wOff + 1] == 0x8d && pb[wOff + 2] == 0x35) {
        int32_t dispClosed = 0, dispWaited = 0;
        memcpy(&dispClosed, pb + cOff + 2u, sizeof(dispClosed));
        memcpy(&dispWaited, pb + wOff + 3u, sizeof(dispWaited));
        gNvPmClosedPtr = (const volatile uint8_t *)((intptr_t)(res.pmEnter + cOff + 7u) + dispClosed);
        gNvPmWaitedPtr = (const volatile int64_t *)((intptr_t)(res.pmEnter + wOff + 7u) + dispWaited);
        gLastNvPmWaited = *gNvPmWaitedPtr;
        lhLog("RTD3 NVRM %s PM-gate tracked (closed=%p waited=%p init=%lld)",
              res.tag, (const void *)gNvPmClosedPtr, (const void *)gNvPmWaitedPtr, (long long)gLastNvPmWaited);
    } else {
        lhLog("RTD3 NVRM %s PM-gate signature mismatch", res.tag);
    }
}

static void lhTryHookNvAccel()
{
    if (!gArmed || !gRtd3BootArg || gNvaHooked) return;
    if (kernSysctlGetInt("debug.nvaccel_heads_published", 0) != 0) {
        gNvFbSeen = true;
    }
    OSDictionary *m = IOService::serviceMatching("NVAccel");
    if (!m) return;
    OSIterator *it = IOService::getMatchingServices(m);
    m->release();
    if (!it) return;
    IOService *nva = OSDynamicCast(IOService, it->getNextObject());
    if (nva) nva->retain();
    it->release();
    if (!nva) return;
    if (!nva->getMetaClass() || strcmp(nva->getMetaClass()->getClassName(), "NVAccel") != 0) {
        lhLog("RTD3 NVAccel hook skipped: unexpected class %s",
              nva->getMetaClass() ? nva->getMetaClass()->getClassName() : "null");
        nva->release();
        return;
    }

    const size_t clientsSlot = lhGetClientsSlot();
    void **vtNva = *(void ***)nva;
    if (!vtNva || clientsSlot >= kNvaVtEntries || !vtNva[clientsSlot]) {
        nva->release();
        return;
    }
    gOrigNvaVt = vtNva;
    gOrigNvaGetClients = (GetClientIterFn)vtNva[clientsSlot];
    memcpy(gHookedNvaVt, vtNva, kNvaVtEntries * sizeof(void *));
    gHookedNvaVt[clientsSlot] = (void *)&lhHookedNvaGetClients;
    *(void ***)nva = gHookedNvaVt;
    gHookedNva = nva; // retained for clean restore on _stop
    gNvaHooked = 1;
    maskRp01HotplugAndSaveBridge();
    lhLog("RTD3 NVAccel dummy-client filter hooked (slot 0x%zx)", clientsSlot * sizeof(void *));
    IOLog("LegionHybrid: RTD3 NVAccel dummy-client filter armed\n");
}

static void lhTryInstallRtd3Hook()
{
    lhTryInstallAcpiNotifiers();
    if (gArmed && !gNvFbPublishNotifier) {
        if (OSDictionary *m = IOService::serviceMatching("NVRMNVDAFramebuffer")) {
            gNvFbPublishNotifier = IOService::addMatchingNotification(
                gIOFirstPublishNotification, m, &lhOnNvFbPublished, nullptr, nullptr, 0);
            m->release();
        }
    }
    lhTryHookNvrmRtd3Heads();
    lhTryHookNvAccel();
    if (!gArmed || !gRtd3BootArg || gRtd3Hooked) return;
    IOACPIPlatformDevice *pc00 = acpiDev(kPC00A);
    IOACPIPlatformDevice *rp01 = acpiDev(kRP01A);
    if (!pc00 || !rp01) {
        if (pc00) pc00->release();
        if (rp01) rp01->release();
        return;
    }
    const size_t acpiEvalSlot = lhAcpiEvalSlot();
    void **vtPc = *(void ***)pc00;
    void **vtRp = *(void ***)rp01;
    if (!pc00->metaCast("IOACPIPlatformDevice") || !rp01->metaCast("IOACPIPlatformDevice") ||
        !vtPc || vtPc != vtRp || acpiEvalSlot >= kAcpiVtEntries || !vtPc[acpiEvalSlot]) {
        lhLog("RTD3 hook skipped: unexpected vtable (%p vs %p, slot=%zu)", vtPc, vtRp, acpiEvalSlot);
        pc00->release();
        rp01->release();
        return;
    }
    gOrigAcpiVt = vtPc;
    gOrigAcpiEval = (AcpiEvalObjFn)vtPc[acpiEvalSlot];
    memcpy(gHookedAcpiVt, vtPc, kAcpiVtEntries * sizeof(void *));
    gHookedAcpiVt[acpiEvalSlot] = (void *)&lhHookedEvaluateObject;

    *(void ***)pc00 = gHookedAcpiVt;
    *(void ***)rp01 = gHookedAcpiVt;
    gHookedDevs[0] = pc00; // retained for clean restore on _stop
    gHookedDevs[1] = rp01;
    gRtd3Hooked = 1;
    lhLog("RTD3 ACPI bridge hooked on PC00 & RP01 (slot 0x%zx)", acpiEvalSlot * sizeof(void *));
    IOLog("LegionHybrid: RTD3 0W ACPI bridge armed on PC00 & RP01\n");
}

static void lhUninstallRtd3Hook()
{
    for (int i = 0; i < 4; i++) {
        if (gAcpiNotifiers[i]) {
            gAcpiNotifiers[i]->remove();
            gAcpiNotifiers[i] = nullptr;
        }
    }
    gNotifiersInstalled = false;
    if (gNvFbPublishNotifier) {
        gNvFbPublishNotifier->remove();
        gNvFbPublishNotifier = nullptr;
    }
    if (gSlotCtlMasked || gRpIrqDisabled) {
        if (IOPCIDevice *rp = pciRp01()) {
            rp->configWrite16(0x5a, kSlotStatHpClr);
            if (gSlotCtlMasked) rp->configWrite16(0x58, gSavedSlotCtl);
            if (gRpIrqDisabled) rp->enableInterrupt(0);
            rp->release();
        }
        gSlotCtlMasked = false;
        gRpIrqDisabled = false;
    }
    if (gNvrmHeadsHooked && gNvrmRtd3HeadsSlot && gOrigNvrmRtd3Heads) {
        if (*gNvrmRtd3HeadsSlot == (uintptr_t)&lhHookedNvrmRtd3Heads) {
            *gNvrmRtd3HeadsSlot = (uintptr_t)gOrigNvrmRtd3Heads;
        }
        if (gNvrmRtd3ClientsSlot && gOrigNvrmRtd3Clients &&
            *gNvrmRtd3ClientsSlot == (uintptr_t)&lhHookedNvrmRtd3Clients) {
            *gNvrmRtd3ClientsSlot = (uintptr_t)gOrigNvrmRtd3Clients;
        }
        if (gNvrmRtd3ClientsActiveSlot && gOrigNvrmRtd3ClientsActive &&
            *gNvrmRtd3ClientsActiveSlot == (uintptr_t)&lhHookedNvrmRtd3ClientsActive) {
            *gNvrmRtd3ClientsActiveSlot = (uintptr_t)gOrigNvrmRtd3ClientsActive;
        }
        gNvrmRtd3HeadsSlot = nullptr;
        gOrigNvrmRtd3Heads = nullptr;
        gNvrmRtd3ClientsSlot = nullptr;
        gOrigNvrmRtd3Clients = nullptr;
        gNvrmRtd3ClientsActiveSlot = nullptr;
        gOrigNvrmRtd3ClientsActive = nullptr;
        gRtd3ClientQueryThread = nullptr;
        gNvPmClosedPtr = nullptr;
        gNvPmWaitedPtr = nullptr;
        gNvrmHeadsHooked = 0;
    }
    if (gNvaHooked && gHookedNva && gOrigNvaVt) {
        if (*(void ***)gHookedNva == gHookedNvaVt) {
            *(void ***)gHookedNva = gOrigNvaVt;
        }
        gHookedNva->release();
        gHookedNva = nullptr;
        gNvaHooked = 0;
    }
    if (!gRtd3Hooked || !gOrigAcpiVt) return;
    for (int i = 0; i < 2; i++) {
        if (gHookedDevs[i]) {
            if (*(void ***)gHookedDevs[i] == gHookedAcpiVt) {
                *(void ***)gHookedDevs[i] = gOrigAcpiVt;
            }
            gHookedDevs[i]->release();
            gHookedDevs[i] = nullptr;
        }
    }
    gRtd3Hooked = 0;
}

static thread_call_t gWatch;
static int gWatchLeft;
static uint64_t gWatchLast = ~0ULL;
static void watchFire(thread_call_param_t, thread_call_param_t)
{
    if (!gNotifiersInstalled || ((!gRtd3Hooked || !gNvaHooked || !gNvrmHeadsHooked) && gArmed && gRtd3BootArg)) {
        IOLockLock(gLock);
        lhTryInstallRtd3Hook();
        IOLockUnlock(gLock);
    }
    if (IOPCIDevice *rp = pciRp01()) {
        uint16_t lc = rp->configRead16(0x50), ls = rp->configRead16(0x52), ss = rp->configRead16(0x5a);
        uint64_t v = (uint64_t)lc | ((uint64_t)ls << 16) | ((uint64_t)ss << 32);
        if (v != gWatchLast) {
            lhLog("watch RP01 linkctl 0x%04x (LDIS %u) linkstat 0x%04x (DLLA %u) slotstat 0x%04x",
                  lc, (lc >> 4) & 1, ls, (ls >> 13) & 1, ss);
            gWatchLast = v;
        }
        rp->release();
    }
    if (--gWatchLeft > 0) {
        uint64_t dl; clock_interval_to_deadline(500, kMillisecondScale, &dl);
        thread_call_enter_delayed(gWatch, dl);
    }
}

static IOReturn rescanRp01()
{
    IOPCIDevice *rp = pciRp01();
    if (!rp) { lhLog("RP01: no IOPCIDevice"); return kIOReturnNotFound; }
    IOReturn r = rp->requestProbe(kIOPCIProbeOptionNeedsScan | kIOPCIProbeOptionDone);
    lhLog("RP01 rescan -> 0x%x (link status 0x%x)", (unsigned)r, (unsigned)rp->configRead16(0x52));
    rp->release();
    return r;
}

// ---- the read-only probe ----

static IOACPIPlatformDevice *rp01PowerResource(IOACPIPlatformDevice *rp01)
{
    if (!rp01) return nullptr;
    OSObject *res = nullptr;
    if (rp01->evaluateObject("_PR0", &res, nullptr, 0) != kIOReturnSuccess || !res) return nullptr;
    IOACPIPlatformDevice *found = nullptr;
    if (OSArray *arr = OSDynamicCast(OSArray, res)) {
        for (unsigned i = 0; i < arr->getCount(); i++) {
            OSObject *el = arr->getObject(i);
            if (IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, el)) {
                found = d; found->retain(); break;
            }
            if (OSString *s = OSDynamicCast(OSString, el)) {
                const char *p = s->getCStringNoCopy();
                if (p) found = strncmp(p, "IOACPIPlane:", 12) ? acpiDev(p)
                               : OSDynamicCast(IOACPIPlatformDevice, IORegistryEntry::fromPath(p));
                if (found) break;
            }
        }
    } else if (IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, res)) {
        found = d; found->retain();
    }
    OSSafeReleaseNULL(res);
    return found;
}

static void validateList(const char *path, const char *const *names, size_t n)
{
    IOACPIPlatformDevice *dev = acpiDev(path);
    if (!dev) { lhLog("%s: no such ACPI device", path); return; }
    char okbuf[240]; int o = 0; okbuf[0] = 0;
    for (size_t i = 0; i < n; i++) {
        if (dev->validateObject(names[i]) == kIOReturnSuccess && o < (int)sizeof okbuf - 16)
            o += snprintf(okbuf + o, sizeof okbuf - (size_t)o, "%s%s", o ? " " : "", names[i]);
    }
    lhLog("%s valid(%zu): %s", path, n, o ? okbuf : "(none)");
    dev->release();
}

static ssize_t findBytes(const uint8_t *buf, size_t len, const char *needle, size_t nlen, size_t start)
{
    if (!buf || !nlen || len < nlen || start > len - nlen) return -1;
    for (size_t i = start; i <= len - nlen; i++) {
        if (buf[i] == (uint8_t)needle[0] && !memcmp(buf + i, needle, nlen)) return (ssize_t)i;
    }
    return -1;
}

static unsigned countBytes(const uint8_t *buf, size_t len, const char *needle)
{
    size_t nlen = strlen(needle);
    unsigned cnt = 0;
    for (ssize_t pos = 0; (pos = findBytes(buf, len, needle, nlen, (size_t)pos)) >= 0; pos += (ssize_t)nlen) cnt++;
    return cnt;
}

static void logTableMatches(const char *tname, unsigned idx, const OSData *td)
{
    const uint8_t *b = td ? (const uint8_t *)td->getBytesNoCopy() : nullptr;
    size_t len = td ? td->getLength() : 0;
    if (!b || !len) return;
    static const char *const syms[] = { "PXP_", "MXDS", "GC6O", "PON_", "POFF", "L23D" };
    unsigned c[6] = {};
    bool any = false;
    for (int k = 0; k < 6; k++) { c[k] = countBytes(b, len, syms[k]); if (c[k]) any = true; }
    if (!any) return;
    lhLog("%s[%u] %zuB: PXP_=%u MXDS=%u GC6O=%u PON_=%u POFF=%u L23D=%u",
          tname, idx, len, c[0], c[1], c[2], c[3], c[4], c[5]);
    for (int k = 0; k < 2; k++) {
        ssize_t pos = findBytes(b, len, syms[k], 4, 0);
        if (pos < 0) continue;
        size_t s = pos > 16 ? (size_t)pos - 16 : 0;
        size_t e = (size_t)pos + 48 < len ? (size_t)pos + 48 : len;
        char hex[192], asc[80];
        int ho = 0, ao = 0;
        for (size_t i = s; i < e && ho < (int)sizeof hex - 3 && ao < (int)sizeof asc - 2; i++) {
            ho += snprintf(hex + ho, sizeof hex - (size_t)ho, "%02x", b[i]);
            asc[ao++] = (b[i] >= 32 && b[i] < 127) ? (char)b[i] : '.';
        }
        asc[ao] = 0;
        lhLog("  %s[%u]@0x%zx %s: %s |%s|", tname, idx, (size_t)pos, syms[k], hex, asc);
    }
}

static void scanFirmwareTables()
{
    IOACPIPlatformDevice *rp = acpiDev(kRP01A);
    if (!rp) { lhLog("ssdt: no RP01 ACPI device"); return; }
    lhLog("---- acpi table scan (read only) ----");
    if (const OSData *dsdt = rp->getACPITableData("DSDT", 0)) logTableMatches("DSDT", 0, dsdt);
    for (unsigned i = 0; i < 32; i++) {
        const OSData *sd = rp->getACPITableData("SSDT", i);
        if (!sd) break;
        logTableMatches("SSDT", i, sd);
    }
    lhLog("---- acpi scan done ----");
    rp->release();
}

static void probeAll()
{
    lhLog("---- probe (read only) ----");
    OSObject *a0[1] = { OSNumber::withNumber(0ull, 32) };
    evalLog(kEDP1, "MXDS", a0, 1);
    evalLog(kEDP1, "MXDM", a0, 1);
    evalLog(kEDP1, "MXID", a0, 1);
    evalLog(kEDP1, "LRST", a0, 1);
    OSSafeReleaseNULL(a0[0]);
    dsm(kPXSX, kNVOP, 0x100, 0, 0);
    dsm(kPXSX, kJT, 0x103, 0, 0);
    dsm(kPXSX, kJT, 0x103, 1, 0);
    dsm(kPXSX, kJT, 0x103, 3, 0);
    dsm(kPXSX, kGPS, 0x200, 0, 0);
    dsm(kPXSX, kNBCI, 0x102, 0, 0);
    dsm(kRP01A, kPEX, 4, 0, 0);
    static const uint32_t kRejf[] = { 1, 2 };
    for (uint32_t f : kRejf) {
        OSObject *a[1] = { OSNumber::withNumber(f, 32) };
        evalLog(kEC0, "REJF", a, 1);
        OSSafeReleaseNULL(a[0]);
    }
    evalLog(kPXSX, "\\DSMF", nullptr, 0);
    evalLog(kRP01A, "LDIS", nullptr, 0);
    evalLog(kRP01A, "PSTA", nullptr, 0);
    evalLog(kPXSX, "_STA", nullptr, 0);
    evalLog(kPXSX, "\\_SB.PC00.RP01.PXP._STA", nullptr, 0);
    evalLog(kRP01A, "PXP._STA", nullptr, 0);
    evalLog(kRP01A, "_PR0", nullptr, 0);
    evalLog(kRP01A, "_PR3", nullptr, 0);
    evalLog(kRP01A, "_PSC", nullptr, 0);
    evalLog(kRP01A, "_STA", nullptr, 0);
    evalLog(kPXSX, "_PR0", nullptr, 0);
    evalLog(kPXSX, "_PR3", nullptr, 0);
    evalLog(kPXSX, "_PSC", nullptr, 0);
    evalLog(kPXSX, "DSMF", nullptr, 0);
    static const char *const kRpObjs[] = { "PON_", "POFF", "DL23", "L23D", "_ON_", "_OFF", "_PS0", "_PS3",
                                           "_PR0", "_PR3", "MEJ0", "PSTA", "LDIS", "HPME", "PXP_", "PXP" };
    static const char *const kPxObjs[] = { "GC6I", "GC6O", "NVJT", "NVOP", "PGON", "PGOF", "_ON_", "_OFF",
                                           "_PS0", "_PS3", "NVID" };
    validateList(kRP01A, kRpObjs, sizeof kRpObjs / sizeof kRpObjs[0]);
    validateList(kPXSX, kPxObjs, sizeof kPxObjs / sizeof kPxObjs[0]);
    if (IOACPIPlatformDevice *rp = acpiDev(kRP01A)) {
        lhLog("RP01 ACPI D-states D0=%d D1=%d D2=%d D3=%d",
              rp->hasACPIPowerStateSupport(kIOACPIDevicePowerStateD0),
              rp->hasACPIPowerStateSupport(kIOACPIDevicePowerStateD1),
              rp->hasACPIPowerStateSupport(kIOACPIDevicePowerStateD2),
              rp->hasACPIPowerStateSupport(kIOACPIDevicePowerStateD3));
        if (IOACPIPlatformDevice *pr = rp01PowerResource(rp)) {
            OSObject *res = nullptr;
            IOReturn sr = pr->evaluateObject("_STA", &res, nullptr, 0);
            char rv[160]; fmtResult(res, rv, sizeof rv);
            lhLog("RP01 _PR0[0] name=%s type=%u _STA -> 0x%x %s",
                  pr->getName() ? pr->getName() : "?", (unsigned)pr->getDeviceType(), (unsigned)sr, rv);
            OSSafeReleaseNULL(res);
            pr->release();
        } else {
            lhLog("RP01 _PR0[0]: none");
        }
        rp->release();
    }
    rp01Link();
    lhLog("NVIDIA GPU on PCI: %s", nvidiaPresent() ? "yes" : "no");
    lhLog("---- probe done ----");
}

static bool readOnly(const char *name, IOItemCount na, uint64_t a0)
{
    static const char *const free_[] = { "MXID", "_STA", "_ADR", "\\DSMF", "DSMF", "LDIS", "PSTA", "REJF", "GGOV", "EDGP",
                                         "\\_SB.PC00.RP01.PXP._STA", "PXP._STA", "_PR0", "_PR3", "_PSC" };
    if ((!strcmp(name, "MXDS") || !strcmp(name, "MXDM") || !strcmp(name, "LRST")) && na == 1 && a0 == 0) return true;
    for (const char *f : free_) if (!strcmp(name, f)) return true;
    return false;
}

static bool readOnlyDsm(const char *uuid, uint32_t func, uint32_t arg)
{
    if (func == 0) return true;
    if (!strcasecmp(uuid, kJT) && (func == 1 || (func == 3 && (arg & 7) == 0))) return true;
    return false;
}

static void command(char *cmd)
{
    lhTryInstallRtd3Hook();
    char *tok[12]; int nt = 0;
    for (char *p = cmd; *p && nt < 12; ) {
        while (*p == ' ' || *p == '\n') *p++ = 0;
        if (!*p) break;
        tok[nt++] = p;
        while (*p && *p != ' ' && *p != '\n') p++;
    }
    if (nt == 0) return;
    if (!strcmp(tok[0], "probe")) { probeAll(); return; }
    if (!strcmp(tok[0], "mux") && nt >= 2) {
        auto readMuxVal = [&](const char *m, uint64_t arg, uint64_t *outVal) {
            OSObject *a[1] = { OSNumber::withNumber(arg, 32) };
            IOReturn r = evalLog(kEDP1, m, a, 1, outVal);
            OSSafeReleaseNULL(a[0]);
            return r;
        };
        if (!strcmp(tok[1], "status")) {
            uint64_t mxds = 0, mxdm = 0, mxid = 0, lrst = 0;
            readMuxVal("MXDS", 0, &mxds);
            readMuxVal("MXDM", 0, &mxdm);
            readMuxVal("MXID", 0, &mxid);
            readMuxVal("LRST", 0, &lrst);
            if (mxds == 1 || mxds == 2) gMuxState = (int)mxds;
            lhLog("mux status: mxds=0x%llx mxdm=0x%llx mxid=0x%llx lrst=0x%llx", mxds, mxdm, mxid, lrst);
        } else if (!strcmp(tok[1], "igpu")) {
            if (!gArmed) lhLog("refused: mux igpu changes hardware state; boot with legionhybrid=arm");
            else {
                uint64_t rc = 0, rb = 0;
                readMuxVal("MXDS", 0x01, &rc);
                readMuxVal("MXDS", 0x00, &rb);
                if (rb == 1 || rb == 2) gMuxState = (int)rb;
                lhLog("mux igpu: set=0x%llx readback=0x%llx", rc, rb);
            }
        } else if (!strcmp(tok[1], "dgpu")) {
            if (!gArmed) lhLog("refused: mux dgpu changes hardware state; boot with legionhybrid=arm");
            else if (!nvidiaPresent()) lhLog("refused: mux dgpu aborted (NVIDIA GPU absent on PCI)");
            else if (gRtd3State != 0) lhLog("refused: mux dgpu aborted (dGPU in RTD3 D%d)", gRtd3State);
            else {
                uint64_t rc = 0, rb = 0;
                readMuxVal("MXDS", 0x11, &rc);
                readMuxVal("MXDS", 0x00, &rb);
                if (rb == 1 || rb == 2) gMuxState = (int)rb;
                lhLog("mux dgpu: set=0x%llx readback=0x%llx", rc, rb);
            }
        } else if (!strcmp(tok[1], "lrst") && nt == 3) {
            uint64_t v = strtouq(tok[2], nullptr, 0);
            if (v > 2) lhLog("usage: mux lrst 0|1|2");
            else if (v != 0 && !gArmed) lhLog("refused: mux lrst %llu changes EC panel reset; boot with legionhybrid=arm", v);
            else {
                uint64_t out = 0;
                readMuxVal("LRST", v, &out);
                lhLog("mux lrst %llu -> 0x%llx", v, out);
            }
        } else lhLog("usage: mux status|igpu|dgpu|lrst 0|1|2");
        return;
    }
    if (!strcmp(tok[0], "ssdt")) { scanFirmwareTables(); return; }
    if (!strcmp(tok[0], "pxp") && nt == 2) {
        if (!strcmp(tok[1], "sta")) {
            IOACPIPlatformDevice *rp = acpiDev(kRP01A);
            IOACPIPlatformDevice *pr = rp01PowerResource(rp);
            if (!pr) lhLog("pxp sta: no _PR0 PowerResource");
            else {
                OSObject *res = nullptr; IOReturn r = pr->evaluateObject("_STA", &res, nullptr, 0);
                char rv[160]; fmtResult(res, rv, sizeof rv);
                lhLog("pxp(%s) _STA -> 0x%x %s", pr->getName() ? pr->getName() : "?", (unsigned)r, rv);
                OSSafeReleaseNULL(res); pr->release();
            }
            if (rp) rp->release();
        } else if (!strcmp(tok[1], "on") || !strcmp(tok[1], "off")) {
            if (!gArmed) lhLog("refused: pxp %s changes power; boot with legionhybrid=arm", tok[1]);
            else {
                IOACPIPlatformDevice *rp = acpiDev(kRP01A);
                IOACPIPlatformDevice *pr = rp01PowerResource(rp);
                if (!pr) lhLog("pxp %s: no _PR0 PowerResource", tok[1]);
                else {
                    const char *m = !strcmp(tok[1], "on") ? "_ON" : "_OFF";
                    OSObject *res = nullptr; IOReturn r = pr->evaluateObject(m, &res, nullptr, 0);
                    char rv[160]; fmtResult(res, rv, sizeof rv);
                    lhLog("pxp(%s) %s -> 0x%x %s", pr->getName() ? pr->getName() : "?", m, (unsigned)r, rv);
                    OSSafeReleaseNULL(res); pr->release();
                }
                if (rp) rp->release();
            }
        } else lhLog("usage: pxp sta|on|off");
        return;
    }
    if (!strcmp(tok[0], "tbl") && nt == 2) {
        gTblIdx = (uint32_t)strtoul(tok[1], nullptr, 0);
        if (IOACPIPlatformDevice *rp = acpiDev(kRP01A)) {
            const OSData *td = rp->getACPITableData("SSDT", gTblIdx);
            lhLog("tbl: selected SSDT[%u] (%u B)", (unsigned)gTblIdx, td ? (unsigned)td->getLength() : 0u);
            rp->release();
        }
        return;
    }
    if ((!strcmp(tok[0], "d0") || !strcmp(tok[0], "d3")) && nt == 1) {
        if (!gArmed) lhLog("refused: %s changes ACPI power state; boot with legionhybrid=arm", tok[0]);
        else if (IOACPIPlatformDevice *rp = acpiDev(kRP01A)) {
            unsigned long st = !strcmp(tok[0], "d0") ? 2ul : 0ul;
            IOReturn r = rp->setPowerState(st, rp);
            lhLog("RP01 setPowerState(%s=%lu) -> 0x%x", tok[0], st, (unsigned)r);
            rp->release();
        } else lhLog("RP01: no ACPI device");
        return;
    }
    if (!strcmp(tok[0], "nv")) { lhLog("NVIDIA GPU on PCI: %s", nvidiaPresent() ? "yes" : "no"); return; }
    if (!strcmp(tok[0], "scantest")) {
        int passed = 0;
        const OSSymbol *fbSym = OSSymbol::withCStringNoCopy("NVRMNVDAFramebuffer");
        const OSMetaClass *fbMeta = fbSym ? OSMetaClass::getMetaClassWithName(fbSym) : nullptr;
        if (fbSym) fbSym->release();
        if (fbMeta) {
            const uintptr_t *fvt = *(const uintptr_t *const *)fbMeta;
            struct { NvFbFuncId id; const char *name; } fbList[5] = {
                { NvFbFuncId::HotplugKick, "NVRMFB::HotplugKick" },
                { NvFbFuncId::HasDdc,      "NVRMFB::HasDdc" },
                { NvFbFuncId::SetDt,       "NVRMFB::SetDt" },
                { NvFbFuncId::SetMode,     "NVRMFB::SetMode" },
                { NvFbFuncId::Reflip,      "NVRMFB::Reflip" },
            };
            for (const auto &it : fbList) {
                const uintptr_t tbl = lhResolveNvFbFunc(it.id, "scantest");
                size_t hits = 0;
                const uintptr_t dyn = (fvt && fvt[0]) ? lhResolveNvFbFuncDynamic(fvt[0], it.id, &hits) : 0;
                const bool ok = (tbl != 0 && dyn == tbl);
                if (ok) passed++;
                lhLog("scantest %s: %s (dyn=0x%lx tbl=0x%lx hits=%zu)",
                      it.name, ok ? "MATCH" : "MISMATCH",
                      (unsigned long)dyn, (unsigned long)tbl, hits);
            }
        } else {
            lhLog("scantest NVRMFB: metaclass not loaded");
        }
        const OSSymbol *rmSym = OSSymbol::withCStringNoCopy("NVRM");
        const OSMetaClass *rmMeta = rmSym ? OSMetaClass::getMetaClassWithName(rmSym) : nullptr;
        if (rmSym) rmSym->release();
        if (rmMeta) {
            const uintptr_t *rvt = *(const uintptr_t *const *)rmMeta;
            NvrmResolved tblRes = {}, dynRes = {};
            const bool haveTbl = (rvt && rvt[0] && rvt[1] && rvt[17]) && lhResolveNvrmFast(rvt, &tblRes);
            const bool haveDyn = (rvt && rvt[0]) && lhResolveNvrmDynamic(rvt[0], &dynRes);
            const bool okArm = haveTbl && haveDyn &&
                               dynRes.arm0 == tblRes.arm0 &&
                               dynRes.armCallOff == tblRes.armCallOff &&
                               dynRes.nvArmSlotOff == tblRes.nvArmSlotOff;
            if (okArm) passed++;
            lhLog("scantest NVRM::rtd3Arm: %s (dyn=0x%lx tbl=0x%lx call=0x%zx slot=0x%zx)",
                  okArm ? "MATCH" : "MISMATCH", (unsigned long)dynRes.arm0,
                  (unsigned long)tblRes.arm0, dynRes.armCallOff, dynRes.nvArmSlotOff);
            const bool okPm = haveTbl && haveDyn && dynRes.pmEnter == tblRes.pmEnter;
            if (okPm) passed++;
            lhLog("scantest NVRM::pmEnter: %s (dyn=0x%lx tbl=0x%lx)",
                  okPm ? "MATCH" : "MISMATCH", (unsigned long)dynRes.pmEnter,
                  (unsigned long)tblRes.pmEnter);
        } else {
            lhLog("scantest NVRM: metaclass not loaded");
        }
        lhLog("scantest: passed %d/7", passed);
        return;
    }
    if (!strcmp(tok[0], "fbprobe")) {
        if (!gArmed) lhLog("refused: fbprobe requires legionhybrid=arm");
        else {
            lhKickNvrmHotplug("sysctl");
            gFbArmRetries = 2;
            lhScheduleFbArm(50);
        }
        return;
    }
    if (!strcmp(tok[0], "recover")) {
        if (!gArmed) lhLog("refused: recover requires legionhybrid=arm");
        else {
            lhKickNvrmHotplug("recover");
            gFbArmRetries = 2;
            lhScheduleFbArm(200);
        }
        return;
    }
    if (!strcmp(tok[0], "wrangler")) {
        if (!gArmed) lhLog("refused: wrangler requires legionhybrid=arm");
        else {
            uint16_t gid = (nt >= 2) ? (uint16_t)strtoul(tok[1], nullptr, 0) : 0;
            lhRepublishWranglerGpu("sysctl", gid);
        }
        return;
    }
    if (!strcmp(tok[0], "link")) { rp01Link(); return; }
    if (!strcmp(tok[0], "nhdamsg") && nt == 2) {
        if (!gArmed) {
            lhLog("refused: nhdamsg requires legionhybrid=arm");
        } else if (!strcmp(tok[1], "off")) {
            notifyNhdaDriver(kLhMsgNhdaRtd3WillOff);
        } else if (!strcmp(tok[1], "on")) {
            notifyNhdaDriver(kLhMsgNhdaRtd3DidOn);
        } else {
            lhLog("usage: nhdamsg off|on");
        }
        return;
    }
    if (!strcmp(tok[0], "rescan")) { rescanRp01(); return; }
    if (!strcmp(tok[0], "ldis") && nt == 2) {
        if (!gArmed) lhLog("refused: ldis changes the root port; boot with legionhybrid=arm");
        else setLdis(tok[1][0] == '1');
        return;
    }
    if (!strcmp(tok[0], "cfg") && nt >= 3) {
        IOPCIDevice *d = pciByAcpi(tok[1]);
        if (!d) { lhLog("cfg: no IOPCIDevice with acpi-path containing %s", tok[1]); return; }
        uint32_t off = (uint32_t)strtoul(tok[2], nullptr, 0), w = nt > 3 ? (uint32_t)strtoul(tok[3], nullptr, 0) : 4;
        uint32_t v = w == 1 ? d->configRead8(off) : w == 2 ? d->configRead16(off) : d->configRead32(off);
        lhLog("cfg %s +0x%x/%u = 0x%x", tok[1], off, w, v);
        d->release();
        return;
    }
    if (!strcmp(tok[0], "eval") && nt >= 3) {
        OSObject *args[8] = {}; IOItemCount na = 0;
        bool oom = false;
        for (int i = 3; i < nt && na < 8; i++) {
            OSNumber *n = OSNumber::withNumber(strtouq(tok[i], nullptr, 0), 64);
            if (!n) { oom = true; break; }
            args[na++] = n;
        }
        if (oom) {
            lhLog("eval: arg allocation failed");
            for (IOItemCount i = 0; i < na; i++) OSSafeReleaseNULL(args[i]);
            return;
        }
        OSNumber *n0 = na ? OSDynamicCast(OSNumber, args[0]) : nullptr;
        uint64_t a0 = n0 ? n0->unsigned64BitValue() : 0;
        if (!gArmed && !readOnly(tok[2], na, a0)) lhLog("refused: %s can change state; boot with legionhybrid=arm", tok[2]);
        else evalLog(tok[1], tok[2], args, na);
        for (IOItemCount i = 0; i < na; i++) OSSafeReleaseNULL(args[i]);
        return;
    }
    if (!strcmp(tok[0], "dsm") && nt >= 5) {
        uint32_t rev = (uint32_t)strtoul(tok[3], nullptr, 0), func = (uint32_t)strtoul(tok[4], nullptr, 0);
        uint32_t arg = nt > 5 ? (uint32_t)strtoul(tok[5], nullptr, 0) : 0;
        if (!gArmed && !readOnlyDsm(tok[2], func, arg)) lhLog("refused: _DSM func %u can change state; boot with legionhybrid=arm", func);
        else dsm(tok[1], tok[2], rev, func, arg);
        return;
    }
    lhLog("usage: probe | nv | link | rescan | ldis 0|1 | cfg <acpi suffix> <off> [w] | eval <path> <name> [ints] | "
          "dsm <path> <uuid> <rev> <func> [arg]");
}

static int lh_sysctl(struct sysctl_oid *, void *, int, struct sysctl_req *req)
{
    char cmd[256] = {};
    int err = sysctl_handle_string(nullptr, cmd, sizeof cmd, req);
    if (err || !req->newptr) return err;
    IOLockLock(gLock);
    command(cmd);
    IOLockUnlock(gLock);
    return 0;
}
static int lh_log_sysctl(struct sysctl_oid *, void *, int, struct sysctl_req *req)
{
    if (gLogLock) IOLockLock(gLogLock);
    int err = SYSCTL_OUT(req, gLog, gLogLen + 1);
    if (gLogLock) IOLockUnlock(gLogLock);
    return err;
}
static int lh_tbl_sysctl(struct sysctl_oid *, void *, int, struct sysctl_req *req)
{
    IOLockLock(gLock);
    uint32_t idx = gTblIdx;
    IOLockUnlock(gLock);
    IOACPIPlatformDevice *rp = acpiDev(kRP01A);
    if (!rp) return ENOENT;
    const OSData *td = rp->getACPITableData("SSDT", idx);
    int err = td ? SYSCTL_OUT(req, td->getBytesNoCopy(), td->getLength()) : ENOENT;
    rp->release();
    return err;
}
static int lh_edgp_sysctl(struct sysctl_oid *, void *, int, struct sysctl_req *req)
{
    int val = -1;
    if (IOACPIPlatformDevice *dev = acpiDev(kGZFD)) {
        OSObject *res = nullptr;
        if (dev->evaluateObject("EDGP", &res, nullptr, 0) == kIOReturnSuccess) {
            if (OSNumber *n = OSDynamicCast(OSNumber, res))
                val = n->unsigned64BitValue() ? 1 : 0;
            else if (OSData *d = OSDynamicCast(OSData, res); d && d->getLength() >= 4)
                val = (*(const uint32_t *)d->getBytesNoCopy()) ? 1 : 0;
        }
        OSSafeReleaseNULL(res);
        dev->release();
    }
    return SYSCTL_OUT(req, &val, sizeof val);
}

SYSCTL_PROC(_debug, OID_AUTO, legionhybrid, CTLTYPE_STRING | CTLFLAG_RW | CTLFLAG_LOCKED, nullptr, 0, lh_sysctl, "A",
            "LegionHybrid command: probe | ssdt | tbl | nv | link | rescan | cfg | eval | dsm");
SYSCTL_PROC(_debug, OID_AUTO, legionhybrid_log, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED, nullptr, 0, lh_log_sysctl, "A",
            "LegionHybrid log");
SYSCTL_PROC(_debug, OID_AUTO, legionhybrid_tbl, CTLTYPE_OPAQUE | CTLFLAG_RD | CTLFLAG_LOCKED, nullptr, 0, lh_tbl_sysctl, "O",
            "LegionHybrid raw SSDT dump");
SYSCTL_PROC(_debug, OID_AUTO, legionhybrid_edgp, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED, nullptr, 0, lh_edgp_sysctl, "I",
            "1 when ACPI GZFD.EDGP sees external display attached, 0 when detached, -1 unknown");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_armed, CTLFLAG_RD | CTLFLAG_LOCKED, &gArmed, 0, "1 when state-changing commands are allowed");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_rtd3_enable, CTLFLAG_RW | CTLFLAG_LOCKED, &gRtd3Enable, 0, "1 = allow RTD3 D3cold 0W transitions");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_rtd3_hooked, CTLFLAG_RD | CTLFLAG_LOCKED, &gRtd3Hooked, 0, "1 = RTD3 ACPI _OFF/_ON bridge active");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_rtd3_state, CTLFLAG_RD | CTLFLAG_LOCKED, &gRtd3State, 0, "0 = D0 active, 3 = D3cold (0W)");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_rtd3_off_count, CTLFLAG_RD | CTLFLAG_LOCKED, &gRtd3OffCnt, 0, "RTD3 D0->D3cold count");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_rtd3_on_count, CTLFLAG_RD | CTLFLAG_LOCKED, &gRtd3OnCnt, 0, "RTD3 D3cold->D0 wake count");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_rtd3_rollbacks, CTLFLAG_RD | CTLFLAG_LOCKED, &gRtd3Rollbacks, 0, "RTD3 DLLA timeout rollbacks");
SYSCTL_INT(_debug, OID_AUTO, legionhybrid_hpd_seq, CTLFLAG_RD | CTLFLAG_LOCKED, &gRtd3HpdSeq, 0, "ACPI _E02/_E03 display hotplug event counter");
static void lhRefreshMuxStateReadOnly()
{
    IOACPIPlatformDevice *dev = acpiDev(kEDP1);
    if (!dev) return;
    OSObject *arg = OSNumber::withNumber((uint64_t)0, 32);
    OSObject *res = nullptr;
    if (arg && dev->evaluateObject("MXDS", &res, &arg, 1) == kIOReturnSuccess) {
        if (OSNumber *n = OSDynamicCast(OSNumber, res)) {
            const uint64_t v = n->unsigned64BitValue();
            if (v == 1 || v == 2) gMuxState = (int)v;
        }
    }
    OSSafeReleaseNULL(res);
    OSSafeReleaseNULL(arg);
    dev->release();
}
static int lh_mux_state_sysctl(struct sysctl_oid *, void *, int, struct sysctl_req *req)
{
    if (gMuxState == 0) lhRefreshMuxStateReadOnly();
    int val = gMuxState;
    return SYSCTL_OUT(req, &val, sizeof val);
}
SYSCTL_PROC(_debug, OID_AUTO, legionhybrid_mux_state, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED, nullptr, 0,
            lh_mux_state_sysctl, "I", "MXDS mux state: 0=unknown 1=iGPU 2=dGPU (auto-reads read-only MXDS(0))");

static void lhRegister()
{
    sysctl_register_oid(&sysctl__debug_legionhybrid);
    sysctl_register_oid(&sysctl__debug_legionhybrid_log);
    sysctl_register_oid(&sysctl__debug_legionhybrid_tbl);
    sysctl_register_oid(&sysctl__debug_legionhybrid_armed);
    sysctl_register_oid(&sysctl__debug_legionhybrid_rtd3_enable);
    sysctl_register_oid(&sysctl__debug_legionhybrid_rtd3_hooked);
    sysctl_register_oid(&sysctl__debug_legionhybrid_rtd3_state);
    sysctl_register_oid(&sysctl__debug_legionhybrid_rtd3_off_count);
    sysctl_register_oid(&sysctl__debug_legionhybrid_rtd3_on_count);
    sysctl_register_oid(&sysctl__debug_legionhybrid_rtd3_rollbacks);
    sysctl_register_oid(&sysctl__debug_legionhybrid_hpd_seq);
    sysctl_register_oid(&sysctl__debug_legionhybrid_edgp);
    sysctl_register_oid(&sysctl__debug_legionhybrid_mux_state);
}
static void lhUnregister()
{
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_mux_state);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_edgp);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_hpd_seq);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_rtd3_rollbacks);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_rtd3_on_count);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_rtd3_off_count);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_rtd3_state);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_rtd3_hooked);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_rtd3_enable);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_log);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_tbl);
    sysctl_unregister_oid(&sysctl__debug_legionhybrid_armed);
}

static IOReturn lhSleepWakeHandler(void *, void *, UInt32 messageType, IOService *, void *, vm_size_t)
{
    if (!gArmed) return kIOReturnSuccess;
    if (messageType == kIOMessageSystemWillSleep) {
        if (gRtd3State == 3) {
            gWakeForSleep = true;
            lhLog("pm: WillSleep with rtd3_state=D3 -> waiting for D0");
            for (int i = 0; i < 70 && gRtd3State == 3; i++) IOSleep(50);
            gWakeForSleep = false;
            lhLog("pm: WillSleep settle -> rtd3_state=D%d", gRtd3State);
        }
    } else if (messageType == kIOMessageSystemHasPoweredOn) {
        gWakeForSleep = false;
        if (gNvPmWaitedPtr) gLastNvPmWaited = *gNvPmWaitedPtr;
        gPmGateWakeLogged = -1;
        // BIOS S3 resume re-enables RP01 slotctl (0x1029) & shared GSI 16 hotpInt; re-mask immediately.
        if (gRtd3Lock) IOLockLock(gRtd3Lock);
        gRpIrqDisabled = false;
        maskRp01HotplugAndSaveBridgeLocked();
        if (gRtd3Lock) IOLockUnlock(gRtd3Lock);
        evalLog(kEC0, "GATY", nullptr, 0);
        if (gRtd3State == 0) {
            gNeedsWakeReflip = true;
            gFbArmRetries = 10;
            lhLog("pm: HasPoweredOn -> scheduling hotplug/display probe (1800 ms)");
            lhScheduleFbProbe(12, 1800);
        }
    }
    return kIOReturnSuccess;
}

static void lhCleanupStartResources()
{
    if (gWatch) { thread_call_free(gWatch); gWatch = nullptr; }
    if (gFbArmCall) { thread_call_free(gFbArmCall); gFbArmCall = nullptr; }
    if (gFbProbeCall) { thread_call_free(gFbProbeCall); gFbProbeCall = nullptr; }
    if (gHpdNotifyCall) { thread_call_free(gHpdNotifyCall); gHpdNotifyCall = nullptr; }
    OSSafeReleaseNULL(gEmptyClients);
    if (gLogLock) { IOLockFree(gLogLock); gLogLock = nullptr; }
    if (gRtd3Lock) { IOLockFree(gRtd3Lock); gRtd3Lock = nullptr; }
    if (gLock) { IOLockFree(gLock); gLock = nullptr; }
}

extern "C" kern_return_t _start(kmod_info_t *, void *)
{
    char v[8] = {};
    gLock = IOLockAlloc();
    gRtd3Lock = IOLockAlloc();
    gLogLock = IOLockAlloc();
    if (!gLock || !gRtd3Lock || !gLogLock) { lhCleanupStartResources(); return KERN_FAILURE; }
    gArmed = (PE_parse_boot_argn("legionhybrid", v, sizeof v) && !strncmp(v, "arm", 3)) ? 1 : 0;
    int rtd3Val = 0;
    gRtd3BootArg = (PE_parse_boot_argn("nvrtd3", &rtd3Val, sizeof rtd3Val) && rtd3Val == 1) ? 1 : 0;
    gHpdNotifyCall = thread_call_allocate_with_options(hpdNotifyFire, nullptr, THREAD_CALL_PRIORITY_KERNEL, THREAD_CALL_OPTIONS_ONCE);
    gFbProbeCall = thread_call_allocate_with_options(fbProbeFire, nullptr, THREAD_CALL_PRIORITY_KERNEL, THREAD_CALL_OPTIONS_ONCE);
    gFbArmCall = thread_call_allocate_with_options(fbArmFire, nullptr, THREAD_CALL_PRIORITY_KERNEL, THREAD_CALL_OPTIONS_ONCE);
    gEmptyClients = OSArray::withCapacity(0);
    if (!gHpdNotifyCall || !gFbProbeCall || !gFbArmCall || !gEmptyClients) {
        lhCleanupStartResources();
        return KERN_FAILURE;
    }
    lhRegister();
    if ((gWatch = thread_call_allocate_with_options(watchFire, nullptr, THREAD_CALL_PRIORITY_KERNEL, THREAD_CALL_OPTIONS_ONCE)) != nullptr) {
        gWatchLeft = 600;
        thread_call_enter(gWatch);
    }
    lhLog("LegionHybrid 0.4.7 loaded, %s (nvrtd3=%d)", gArmed ? "ARMED" : "read-only", gRtd3BootArg);
    return KERN_SUCCESS;
}
extern "C" kern_return_t _stop(kmod_info_t *, void *)
{
    lhUnregister();
    if (gSleepWakeNote) { gSleepWakeNote->remove(); gSleepWakeNote = nullptr; }
    // Remove all notifiers and hooks BEFORE cancelling/freeing thread calls so callbacks
    // cannot enter a freed thread_call_t.
    if (gLock) {
        IOLockLock(gLock);
        lhUninstallRtd3Hook();
        IOLockUnlock(gLock);
    }
    if (gRtd3Lock) {
        IOLockLock(gRtd3Lock);
        IOLockUnlock(gRtd3Lock);
    }
    if (gWatch) { gWatchLeft = 0; thread_call_cancel_wait(gWatch); thread_call_free(gWatch); gWatch = nullptr; }
    if (gHpdNotifyCall) { thread_call_cancel_wait(gHpdNotifyCall); thread_call_free(gHpdNotifyCall); gHpdNotifyCall = nullptr; }
    if (gFbProbeCall) { gFbProbeLeft = 0; thread_call_cancel_wait(gFbProbeCall); thread_call_free(gFbProbeCall); gFbProbeCall = nullptr; }
    if (gFbArmCall) { thread_call_cancel_wait(gFbArmCall); thread_call_free(gFbArmCall); gFbArmCall = nullptr; }
    OSSafeReleaseNULL(gEmptyClients);
    if (gLogLock) { IOLockFree(gLogLock); gLogLock = nullptr; }
    if (gRtd3Lock) { IOLockFree(gRtd3Lock); gRtd3Lock = nullptr; }
    if (gLock) { IOLockFree(gLock); gLock = nullptr; }
    return KERN_SUCCESS;
}

class LegionHybrid : public IOService {
    OSDeclareDefaultStructors(LegionHybrid)
public:
    bool start(IOService *provider) override {
        if (!IOService::start(provider)) return false;
        lhRefreshMuxStateReadOnly();
        IOLockLock(gLock);
        lhTryInstallRtd3Hook();
        IOLockUnlock(gLock);
        if (!gSleepWakeNote) {
            gSleepWakeNote = registerPrioritySleepWakeInterest(&lhSleepWakeHandler, nullptr, nullptr);
            lhLog("pm: sleep/wake notifier %p", gSleepWakeNote);
        }
        registerService();
        return true;
    }
};
OSDefineMetaClassAndStructors(LegionHybrid, IOService)
