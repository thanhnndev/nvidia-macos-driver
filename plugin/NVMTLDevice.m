#include <sys/mount.h>
#include <os/lock.h>
/*
 * NullMoth NVIDIA driver for macOS
 * Copyright (c) 2026 NullMoth Systems.
 * SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <syslog.h>
#include <unistd.h>
#include <stdint.h>
#include <vulkan/vulkan_core.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include "nvmtl_sample_positions.h"
#include "nvmtl_log_failure.h"
#include <sys/sysctl.h>
#ifndef NVMTL_RELEASE
#define NVMTL_RELEASE 0
#endif
#if NVMTL_RELEASE
static inline int nvmtl_rel_devpath(const char *p) {
    return p && (!strncmp(p, "/tmp/nvmtl-", 11) || !strncmp(p, "/private/tmp/nvmtl-", 19));
}
static inline int nvmtl_rel_access(const char *p, int m) { return nvmtl_rel_devpath(p) ? -1 : access(p, m); }
static inline FILE *nvmtl_rel_fopen(const char *p, const char *m) { return nvmtl_rel_devpath(p) ? NULL : fopen(p, m); }
// Function-like on purpose: an object-like `#define access` also renamed every Objective-C `-access` method in this
// one-TU plugin, so release builds answered -[MTLBinding access] with nothing (selector nvmtl_rel_access in the
// shipped binary). Apple's OpenCL then read every image as read-only and refused write-only images (-38).
#define access(p, m) nvmtl_rel_access(p, m)
#define fopen(p, m) nvmtl_rel_fopen(p, m)
#endif
int nvmtl_vk_init(void);
uint16_t nvmtl_vk_set_accelerator(mach_port_t accelerator);
uint16_t nvmtl_vk_vendor(void);
const char *nvmtl_vk_device_name(void);
void nvmtl_vk_counts(uint64_t *bm, uint64_t *bg, uint64_t *im, uint64_t *ig, size_t *bytes);
void nvmtl_vk_cmd_counts(uint64_t *begun, uint64_t *submitted, uint64_t *abandoned);

static int nvmtl_sample_payload_abi(id value) {
    if (![value isKindOfClass:[NSDictionary class]]) return 0;
    const unsigned long long expected[] = {NVMTL_SAMPLE_POSITION_OFFSET, NVMTL_SAMPLE_POSITION_BYTES, NVMTL_MAX_SAMPLE_POSITIONS, sizeof(nvmtl_sample_position)};
    NSArray *keys = @[@"offset", @"size", @"positions", @"stride"];
    for (NSUInteger i = 0; i < keys.count; ++i) {
        id number = value[keys[i]];
        if (![number isKindOfClass:[NSNumber class]]) return 0;
        const char *type = [number objCType];
        if (!type || !type[0] || type[1] || !strchr("cCsSiIlLqQ", type[0])) return 0;
        if ([number longLongValue] < 0 || [number unsignedLongLongValue] != expected[i]) return 0;
    }
    return 1;
}

#define NVLOG_SITES    256
#define NVLOG_VERBATIM 8
#define NVLOG_EVERY    4096
static struct { const char *fmt; uint64_t n; } g_nvlog_sites[NVLOG_SITES];
static pthread_mutex_t g_nvlog_lock = PTHREAD_MUTEX_INITIALIZER;
static int nvlog_dropped(const char *fmt, uint64_t *rep) {
    *rep = 0;
    pthread_mutex_lock(&g_nvlog_lock);
    int i = 0;
    for (; i < NVLOG_SITES; i++) {
        if (g_nvlog_sites[i].fmt == fmt) break;
        if (!g_nvlog_sites[i].fmt) { g_nvlog_sites[i].fmt = fmt; break; }
    }
    if (i == NVLOG_SITES) { pthread_mutex_unlock(&g_nvlog_lock); return 0; }
    uint64_t n = ++g_nvlog_sites[i].n;
    pthread_mutex_unlock(&g_nvlog_lock);
    if (n <= NVLOG_VERBATIM) return 0;
    if (n % NVLOG_EVERY == 0) { *rep = n; return 0; }
    return 1;
}
const char *nvmtl_log_path(void) {
#if NVMTL_RELEASE
    return "/private/tmp/nvmtl-off.log";
#endif
    // A diagnostic probe needs its own file even when the system log is writable.
    // Otherwise the per-run fault watcher reads an empty file and misses GPU faults.
    const char *requested = getenv("NVMTL_LOG_PATH");
    if (requested && *requested) return requested;
    static char path[1024]; static int decided;
    if (!decided) {
        decided = 1;
        FILE *f = fopen("/tmp/nvmtl.log", "a");
        if (f) { fclose(f); snprintf(path, sizeof path, "/tmp/nvmtl.log"); }
        else { const char *t = getenv("TMPDIR"); snprintf(path, sizeof path, "%s/nvmtl.log", (t && *t) ? t : "/private/tmp"); }
    }
    return path;
}
static void nvlog_emit(uint64_t rep, int report, const char *fmt, va_list a);
void nvlog(const char *fmt, ...) {
    uint64_t rep; if (nvlog_dropped(fmt, &rep)) return;
    va_list a; va_start(a, fmt); nvlog_emit(rep, 0, fmt, a); va_end(a);
}
// Periodic reports (the 30 s surface-keep and pipelines lines) are rate-limited by their callers; through nvlog they
// stopped after 8 lines per format (2026-11-19 out-39: no surface-keep report after 4 min of uptime). Release builds
// keep them too (review of 43ccb65: the frame census, like the surface-keep and pipelines lines, was filtered out by
// nvmtl_log_failure): one line per 30 s per report per process.
void nvlog_report(const char *fmt, ...) {
    va_list a; va_start(a, fmt); nvlog_emit(0, 1, fmt, a); va_end(a);
}
// Lines whose caller caps them (not periodic, e.g. the 32 "fc cache: slow miss" lines): no 8-per-format limit, and,
// like nvlog, not in the release syslog unless they report a failure (review of fa238db)
void nvlog_capped(const char *fmt, ...) {
    va_list a; va_start(a, fmt); nvlog_emit(0, 0, fmt, a); va_end(a);
}
static void nvlog_emit(uint64_t rep, int report, const char *fmt, va_list a) {
    char b[1024]; vsnprintf(b, sizeof b, fmt, a);
    char t[1152];
    if (rep) snprintf(t, sizeof t, "%s   [logged %llu times now]", b, (unsigned long long)rep);
    else     snprintf(t, sizeof t, "%s", b);
#if NVMTL_RELEASE
    if (nvmtl_log_failure(t)) syslog(LOG_ERR, "NullMoth: %s", t);
    else if (report) syslog(LOG_NOTICE, "NullMoth: %s", t);
#else
    syslog(LOG_NOTICE, "NVMTL: %s", t);
    FILE *f = fopen(nvmtl_log_path(), "a"); if (f) { fprintf(f, "pid %d NVMTL: %s\n", getpid(), t); fclose(f); }
#endif
}

#define NVMTL_OOM_STREAK      32
#define NVMTL_OOM_COOLDOWN_NS (250ull * 1000ull * 1000ull)
static _Atomic uint64_t g_oom_streak, g_oom_until;
static int nvmtl_alloc_blocked(void) {
    if (atomic_load(&g_oom_streak) < NVMTL_OOM_STREAK) return 0;
    if (clock_gettime_nsec_np(CLOCK_MONOTONIC) >= atomic_load(&g_oom_until)) {
        atomic_store(&g_oom_streak, NVMTL_OOM_STREAK - 1);
        return 0;
    }
    return 1;
}
static void nvmtl_alloc_ok(void) { atomic_store(&g_oom_streak, 0); }
static void nvmtl_alloc_failed(const char *what) {
    uint64_t n = atomic_fetch_add(&g_oom_streak, 1) + 1;
    atomic_store(&g_oom_until, clock_gettime_nsec_np(CLOCK_MONOTONIC) + NVMTL_OOM_COOLDOWN_NS);
    if (n < NVMTL_OOM_STREAK) return;
    uint64_t bm = 0, bg = 0, im = 0, ig = 0; size_t bytes = 0;
    nvmtl_vk_counts(&bm, &bg, &im, &ig, &bytes);
    uint64_t cb = 0, cs = 0, ca = 0; nvmtl_vk_cmd_counts(&cb, &cs, &ca);
    nvlog("ALLOCATION FAILING (%s) - throttling %llu ms. buffers made %llu freed %llu LIVE %llu | "
          "images made %llu freed %llu LIVE %llu | holding %llu MB of VkDeviceMemory | cmdbufs begun %llu submitted %llu abandoned %llu",
          what, (unsigned long long)(NVMTL_OOM_COOLDOWN_NS / 1000000ull),
          (unsigned long long)bm, (unsigned long long)bg, (unsigned long long)(bm - bg),
          (unsigned long long)im, (unsigned long long)ig, (unsigned long long)(im - ig),
          (unsigned long long)(bytes >> 20), (unsigned long long)cb, (unsigned long long)cs, (unsigned long long)ca);
}
@interface MTLIOAccelDevice : NSObject
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
@end
@protocol MTLDeviceSPI <NSObject> @end
@interface NVMTLDevice : MTLIOAccelDevice <MTLDevice, MTLDeviceSPI>
@end
#import "NVMTLObjects.h"
void nvmtl_vendor_compile_airs(NSDictionary<NSString *, NSString *> *airs,
                               NSDictionary<NSString *, NSString *> *stages);
void nvmtl_vendor_attach_sass(id device, id pipelineState, id function);
int  nvmtl_vendor_dispatch_sass(id pipelineState, nvk_cmdbuf *c,
                                const uint32_t threads[3], const uint32_t tg[3]);
id   nvmtl_vendor_apple_pipeline(id device, id function);
id   nvmtl_sass_kernel_for_function(id function);
id   nvmtl_sass_kernel_for_linked(id function, NSDictionary *mods, NSDictionary *fc);
BOOL nvmtl_sass_tables_wanted(void);
int  nvmtl_sass_dispatch(id encoder, MTLSize grid, MTLSize group, uint32_t kind, BOOL hasFallback);
NSDictionary<NSString *, NSData *> *nvmtl_translate_metallib(NSData *lib, NSDictionary **stages, NSDictionary **airs);
void nvmtl_vendor_compile_airs(NSDictionary<NSString *, NSString *> *airs,
                               NSDictionary<NSString *, NSString *> *stages);
#include <sys/stat.h>
NSDictionary<NSString *, NSData *> *nvmtl_translate_metallib_k(NSData *lib, NSData *knownKey, NSDictionary **stages, NSDictionary **airs);
NSData *nvmtl_lib_sha256(NSData *lib);
NSData *nvmtl_libkey_for_file(NSString *path, NSData *lib, const struct stat *before);
int nvmtl_stat_same(const struct stat *a, const struct stat *b);
static char gNVMTLLibKeyAssoc, gNVMTLLibFileAssoc;
NSArray<NSString *> *nvmtl_externs_of_airs(NSDictionary<NSString *, NSString *> *airs);
NSSet<NSString *> *nvmtl_mtlb_extern_names(NSData *raw);
@interface NSObject (NVMTLExternSPI)
- (id)newExternFunctionWithName:(NSString *)name;
- (id)nvmtlAppleTwinOf:(id)lib;
@end
static nvk_queue *nvmtl_device_queue(void) {
    static nvk_queue q; static int made = 0;
    if (!made) { if (nvmtl_vk_queue_create(&q)) { nvlog("device queue FAILED"); return NULL; } made = 1; }
    return &q;
}
static bool nvmtl_accel_armed(void)
{
    // NMXAccel (AMD/Intel) does not register debug.nvaccelfb: beside NVIDIA's NVAccel that name is the NVIDIA one, which
    // reads 0 on a headless dGPU. Its own flag is debug.nmxaccel_armed (2026-10-25 boot: pipe armed at 10 s, "!WindowServer"
    // refused on debug.nvaccelfb 0 and CoreDisplay aborted WindowServer on every start).
    // Either armed pipe counts; the headless check above already keeps WindowServer off a GPU without a display.
    int v = 0; size_t n = sizeof v;
    if (sysctlbyname("debug.nmxaccel_armed", &v, &n, NULL, 0) == 0 && v) return true;
    v = 0; n = sizeof v;
    return sysctlbyname("debug.nvaccelfb", &v, &n, NULL, 0) == 0 && v != 0;
}
#include <dlfcn.h>
#include <libgen.h>
// The video libraries tile and untile frames in the Blackwell (GB20x) layout. Earlier GPUs' NVDEC/NVENC use the classic
// one: on an RTX 3070 Laptop (issue #65, measured against Apple's software codecs) H.264 decode showed shifted macroblock
// rows and a green stripe, and both encoders produced torn pictures. The decoder's only difference is its untiling mode
// (1 = Blackwell, 0 = classic), so earlier GPUs load libnvdec_h264_t2d.dylib, the same library with mode 0 (51 dB on
// GA104). The encoders are not registered on them, so apps use Apple's encoder until they are fixed for those GPUs.
static bool nvmtl_video_is_blackwell(void)
{
    return strstr(nvmtl_vk_device_name(), "NVK GB") != NULL;
}
static void nvmtl_nvdec_register(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *me = getprogname();
        if (getenv("NVMTL_NO_NVDEC")) { nvlog("nvdec: NVMTL_NO_NVDEC set - not registering in %s", me); return; }
        if (!strcmp(me, "WindowServer")) return;
        typedef int32_t (*RegFn)(uint32_t, CFDictionaryRef, void *);
        RegFn reg = (RegFn)dlsym(RTLD_DEFAULT, "VTRegisterVideoDecoderWithInfo");
        if (!reg) { nvlog("nvdec: VideoToolbox is not loaded in %s - not registering", me); return; }
        Dl_info di;
        if (!dladdr((const void *)nvmtl_nvdec_register, &di) || !di.dli_fname) { nvlog("nvdec: dladdr failed - not registering"); return; }
        char dir[1024], path[1200];
        strlcpy(dir, di.dli_fname, sizeof dir);
        snprintf(path, sizeof path, "%s/%s", dirname(dir), nvmtl_video_is_blackwell() ? "libnvdec_h264.dylib" : "libnvdec_h264_t2d.dylib");
        void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (!h) { nvlog("nvdec: dlopen %s FAILED: %s", path, dlerror()); return; }
        void *fac = dlsym(h, "NVDecH264_CreateInstance");
        if (!fac) { nvlog("nvdec: %s has no NVDecH264_CreateInstance", path); return; }
        NSDictionary *info = @{ @"CMClassImplementationID": @"com.nvmtl.videodecoder.avc.nvdec",
                                @"VTRating": @1000, @"VTIsHardwareAccelerated": @YES };
        int32_t st = reg('avc1', (__bridge CFDictionaryRef)info, fac);
        nvlog("nvdec: H.264 decoder %s in %s (VTRegisterVideoDecoderWithInfo -> %d, rating 1000, %s)",
              st ? "NOT registered" : "REGISTERED", me, (int)st, path);
    });
}
static void nvmtl_nvenc_register(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *me = getprogname();
        if (getenv("NVMTL_NO_NVENC")) { nvlog("nvenc: NVMTL_NO_NVENC set - not registering in %s", me); return; }
        if (!nvmtl_video_is_blackwell()) { nvlog("nvenc: %s is not Blackwell - H.264 encode stays on Apple's encoder", nvmtl_vk_device_name()); return; }
        if (!strcmp(me, "WindowServer")) return;
        typedef int32_t (*RegFn)(uint32_t, CFDictionaryRef, void *);
        RegFn reg = (RegFn)dlsym(RTLD_DEFAULT, "VTRegisterVideoEncoderWithInfo");
        if (!reg) { nvlog("nvenc: VideoToolbox is not loaded in %s - not registering", me); return; }
        Dl_info di;
        if (!dladdr((const void *)nvmtl_nvenc_register, &di) || !di.dli_fname) { nvlog("nvenc: dladdr failed - not registering"); return; }
        char dir[1024], path[1200];
        strlcpy(dir, di.dli_fname, sizeof dir);
        snprintf(path, sizeof path, "%s/libnvenc_h264.dylib", dirname(dir));
        void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (!h) { nvlog("nvenc: dlopen %s FAILED: %s", path, dlerror()); return; }
        void *fac = dlsym(h, "NVEncH264_CreateInstance");
        if (!fac) { nvlog("nvenc: %s has no NVEncH264_CreateInstance", path); return; }
        NSDictionary *info = @{ @"CMClassImplementationID": @"com.nvmtl.videoencoder.avc.nvenc",
                                @"CMClassImplementationName": @"NVIDIA NVENC H.264",
                                @"VTRating": @1000, @"VTIsHardwareAccelerated": @YES };
        int32_t st = reg('avc1', (__bridge CFDictionaryRef)info, fac);
        nvlog("nvenc: H.264 encoder %s in %s (VTRegisterVideoEncoderWithInfo -> %d, rating 1000, %s)",
              st ? "NOT registered" : "REGISTERED", me, (int)st, path);
    });
}
static void nvmtl_nvdec_hevc_register(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *me = getprogname();
        if (getenv("NVMTL_NO_NVDEC_HEVC")) { nvlog("nvdec: NVMTL_NO_NVDEC_HEVC set - not registering HEVC in %s", me); return; }
        if (!strcmp(me, "WindowServer")) return;
        typedef int32_t (*RegFn)(uint32_t, CFDictionaryRef, void *);
        RegFn reg = (RegFn)dlsym(RTLD_DEFAULT, "VTRegisterVideoDecoderWithInfo");
        if (!reg) { nvlog("nvdec: VideoToolbox is not loaded in %s - not registering HEVC", me); return; }
        Dl_info di;
        if (!dladdr((const void *)nvmtl_nvdec_hevc_register, &di) || !di.dli_fname) { nvlog("nvdec: dladdr failed - not registering HEVC"); return; }
        char dir[1024], path[1200];
        strlcpy(dir, di.dli_fname, sizeof dir);
        snprintf(path, sizeof path, "%s/libnvdec_hevc.dylib", dirname(dir));
        void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (!h) { nvlog("nvdec: dlopen %s FAILED: %s", path, dlerror()); return; }
        void *fac = dlsym(h, "NVDecHEVC_CreateInstance");
        if (!fac) { nvlog("nvdec: %s has no NVDecHEVC_CreateInstance", path); return; }
        NSDictionary *info = @{ @"CMClassImplementationID": @"com.nvmtl.videodecoder.hevc.nvdec",
                                @"VTRating": @1000, @"VTIsHardwareAccelerated": @YES };
        int32_t st = reg('hvc1', (__bridge CFDictionaryRef)info, fac);
        nvlog("nvdec: HEVC decoder %s in %s (VTRegisterVideoDecoderWithInfo -> %d, rating 1000, %s)",
              st ? "NOT registered" : "REGISTERED", me, (int)st, path);
    });
}
static void nvmtl_nvenc_hevc_register(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *me = getprogname();
        if (getenv("NVMTL_NO_NVENC_HEVC")) { nvlog("nvenc: NVMTL_NO_NVENC_HEVC set - not registering HEVC in %s", me); return; }
        if (!nvmtl_video_is_blackwell()) { nvlog("nvenc: %s is not Blackwell - HEVC encode stays on Apple's encoder", nvmtl_vk_device_name()); return; }
        if (!strcmp(me, "WindowServer")) return;
        typedef int32_t (*RegFn)(uint32_t, CFDictionaryRef, void *);
        RegFn reg = (RegFn)dlsym(RTLD_DEFAULT, "VTRegisterVideoEncoderWithInfo");
        if (!reg) { nvlog("nvenc: VideoToolbox is not loaded in %s - not registering HEVC", me); return; }
        Dl_info di;
        if (!dladdr((const void *)nvmtl_nvenc_hevc_register, &di) || !di.dli_fname) { nvlog("nvenc: dladdr failed - not registering HEVC"); return; }
        char dir[1024], path[1200];
        strlcpy(dir, di.dli_fname, sizeof dir);
        snprintf(path, sizeof path, "%s/libnvenc_hevc.dylib", dirname(dir));
        void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (!h) { nvlog("nvenc: dlopen %s FAILED: %s", path, dlerror()); return; }
        void *fac = dlsym(h, "NVEncHEVC_CreateInstance");
        if (!fac) { nvlog("nvenc: %s has no NVEncHEVC_CreateInstance", path); return; }
        NSDictionary *info = @{ @"CMClassImplementationID": @"com.nvmtl.videoencoder.hevc.nvenc",
                                @"CMClassImplementationName": @"NVIDIA NVENC HEVC",
                                @"VTRating": @1000, @"VTIsHardwareAccelerated": @YES };
        int32_t st = reg('hvc1', (__bridge CFDictionaryRef)info, fac);
        nvlog("nvenc: HEVC encoder %s in %s (VTRegisterVideoEncoderWithInfo -> %d, rating 1000, %s)",
              st ? "NOT registered" : "REGISTERED", me, (int)st, path);
    });
}
// ANGLE refuses Metal on NVIDIA (disableMetalOnNvidia), and Chromium on macOS has no other GL backend, so without this
// the GPU process exits at start-up and Chrome, Edge and Electron apps draw everything on the CPU. It is opt-in
// (NVMTL_ANGLE_METAL=1): with it on by default, Electron apps showed artifacts, stutter and lost transparency on
// several cards. An existing override is kept; no sandbox setting is changed.
__attribute__((constructor)) static void nvmtl_angle_allow_nvidia(void)
{
    const char *opt = getenv("NVMTL_ANGLE_METAL");
    if (!opt || strcmp(opt, "1")) return;
    const char *key = "ANGLE_FEATURE_OVERRIDES_DISABLED", *rule = "disableMetalOnNvidia";
    const char *cur = getenv(key);
    if (cur && strstr(cur, rule)) return;
    char v[1024];
    if (cur && *cur) snprintf(v, sizeof v, "%s:%s", cur, rule); else snprintf(v, sizeof v, "%s", rule);
    setenv(key, v, 1);
}
static bool nvmtl_process_is_allowed(void)
{
    const char *me = getprogname();
    if (!me) return false;
    // A headless NVIDIA GPU (the display is on the Intel or AMD GPU) is a Metal device for apps only: WindowServer stays
    // on the GPU that owns the display, as on Apple's two-GPU Macs. The list below cannot express this: "*" matches
    // WindowServer before its "!WindowServer" line is reached.
    // The exception is the AMD/Intel GPU that owns the display itself: once NMXAccel has armed its display pipe
    // (debug.nmxaccel_armed 1, debug.nmxaccel_headless 0) CoreDisplay builds a Metal device for that pipe's accelerator and
    // asserts "Failed to create MetalDevice (non-null)" when WindowServer has none, which kills WindowServer on every start
    // (2026-10-24 boot: pipe armed at 12 s, WindowServer aborted at 46.04 s and was not respawned: no desktop).
    { int hv = 0, armed = 0; size_t hn = sizeof hv, an = sizeof armed;
      bool ownsDisplay = sysctlbyname("debug.nmxaccel_headless", &hv, &hn, NULL, 0) == 0 && hv == 0 &&
                         sysctlbyname("debug.nmxaccel_armed", &armed, &an, NULL, 0) == 0 && armed;
      hv = 0; hn = sizeof hv;
      if (!strcmp(me, "WindowServer") && !ownsDisplay && (nvmtl_vk_vendor() != 0x10de ||
                                          (sysctlbyname("debug.nvaccel_headless", &hv, &hn, NULL, 0) == 0 && hv))) {
          nvlog("  headless GPU: no device for WindowServer (it composites on the GPU that owns the display)"); return false; }
      if (!strcmp(me, "WindowServer") && ownsDisplay) nvlog("  WindowServer: this GPU owns the display (NMX pipe armed) -- Metal device on it"); }
    if (getenv("NVMTL_ENABLE")) return true;
    if (!strcmp(me, "mtlprobe") || !strcmp(me, "nvmtltest") || !strcmp(me, "nvmtlrender")) return true;
    FILE *f = fopen("/Library/GPUBundles/nvmtl-allow.txt", "r");
    if (!f) f = fopen("/Library/Extensions/nvmtl-allow.txt", "r");
    if (!f) { nvlog("  no allow-list readable from this process: no device for %s (cannot read nvmtl-allow.txt)", me); return false; }
    char line[256]; bool ok = false;
    while (fgets(line, sizeof line, f)) {
        char *nl = strpbrk(line, "\r\n"); if (nl) *nl = 0;
        char *p = line; while (*p == ' ' || *p == '\t') p++;
        if (!*p || *p == '#') continue;
        if (*p == '-') { p++; while (*p == ' ' || *p == '\t') p++; if (!strcmp(p, me)) { nvlog("  denied by list: no device for %s", me); fclose(f); return false; } continue; }
        bool armedOnly = false;
        if (*p == '!') { armedOnly = true; p++; while (*p == ' ' || *p == '\t') p++; }
        if (strcmp(p, "*") && strcmp(p, me)) continue;
        if (armedOnly && !nvmtl_accel_armed()) {
            nvlog("  '%s' is armed-only and no display pipe is armed (debug.nmxaccel_armed / debug.nvaccelfb read 0) -- no device", me);
            break;
        }
        ok = true; break;
    }
    fclose(f);
    if (ok) nvlog("  allow-listed: %s", me);
    return ok;
}

// Surface-wrapper keys for -newTextureWithDescriptor:iosurface:plane: (see nvmtl_surface_keep).
@interface NVMTLSurfKey : NSObject <NSCopying> { @public uint32_t _sid, _plane; uint64_t _w, _h, _fmt, _ropt, _fbo, _drawable; NSUInteger _hash; }
@end
@implementation NVMTLSurfKey
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }   // immutable
- (NSUInteger)hash { return _hash; }
- (BOOL)isEqual:(id)o {
    if (o == self) return YES;
    if (!o || object_getClass(o) != object_getClass(self)) return NO;
    const NVMTLSurfKey *k = o;
    return k->_sid == _sid && k->_plane == _plane && k->_w == _w && k->_h == _h && k->_fmt == _fmt && k->_ropt == _ropt
        && k->_fbo == _fbo && k->_drawable == _drawable;
}
@end
static inline uint64_t nvmtl_mix64(uint64_t x) {   // splitmix64 finaliser
    x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull; x ^= x >> 27; x *= 0x94d049bb133111ebull; return x ^ (x >> 31); }
static NVMTLSurfKey *nvmtl_surf_key(uint32_t sid, uint32_t plane, uint64_t w, uint64_t h, uint64_t fmt, uint64_t ropt,
                                    uint64_t fbo, uint64_t drawable) {
    NVMTLSurfKey *k = [NVMTLSurfKey new];
    k->_sid = sid; k->_plane = plane; k->_w = w; k->_h = h; k->_fmt = fmt; k->_ropt = ropt; k->_fbo = fbo; k->_drawable = drawable;
    uint64_t x = nvmtl_mix64(((uint64_t)sid << 32) | plane);
    x = nvmtl_mix64(x ^ (w << 32 | (h & 0xffffffffull)));
    x = nvmtl_mix64(x ^ fmt ^ (ropt << 20) ^ (fbo << 40) ^ (drawable << 41));
    k->_hash = (NSUInteger)x;
    return k;
}
@interface NVMTLSurfKeep : NSObject { @public NVMTLTexture *_tex; uint64_t _last, _wrap; }
@end
@implementation NVMTLSurfKeep
@end
// Per keep table: the unused-plane-shadow rule's own clock and its adaptive timeout (see the sweep). effMs starts at
// NVMTL_KEEP_SHADOW_MS; a window in which dropped frames came back (a pool whose reuse period is longer than the
// timeout: each return is a full re-import and a new shadow) raises it past the measured period; it halves back toward
// the base only after a window in which nothing came back and no entry sat between the base and the raised timeout (so a
// slow pool the raise protects does not lose it every other window).
@interface NVMTLShadowState : NSObject { @public uint64_t lastSweep, winStart, winDrops, winBack, winNeed, winHeld; long effMs; }
@end
@implementation NVMTLShadowState
@end
static char nvmtl_shadow_state_key;
static NVMTLShadowState *nvmtl_shadow_state(NSDictionary *keep, long baseMs) {
    NVMTLShadowState *st = objc_getAssociatedObject(keep, &nvmtl_shadow_state_key);
    if (!st) { st = [NVMTLShadowState new]; st->effMs = baseMs; objc_setAssociatedObject(keep, &nvmtl_shadow_state_key, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    return st;
}

@implementation NVMTLDevice
+ (void)load {
    char me[1200], ts[40] = "?"; time_t now = time(NULL); struct tm tm;
    if (localtime_r(&now, &tm)) strftime(ts, sizeof ts, "%Y-%m-%dT%H:%M:%S%z", &tm);
    nvlog("NVMTLDevice +load in pid %d (static class, image-owned) image %s at %s", getpid(),
          nvmtl_image_ident((const void *)nvmtl_image_ident, me, sizeof me), ts);
}
static void nvmtl_fill_pool_args(uint8_t *a, int second)
{
    memset(a, 0, 2440);
    a[0x005] = 0x04; a[0x008] = 0x01; a[0x00a] = 0x01; a[0x00c] = 0x01; a[0x01a] = 0x01;
    a[0x020] = 0x01; a[0x021] = 0x01; a[0x023] = 0x01; a[0x024] = 0x40; a[0x05a] = 0x01;
    a[0x105] = 0x10;
    if (second) { a[0x000] = 0x40; a[0x012] = 0x01; a[0x052] = 0x01; a[0x06a] = 0x04; }
}
static void nvmtl_install_hw_resource_pools(id dev)
{
    if (!getenv("NVMTL_HWPOOL")) { nvlog("  hw resource pools: NVMTL_HWPOOL unset, leaving slot 2 NULL"); return; }
    Class POOL = objc_getClass("MTLIOAccelResourcePool");
    Class RES  = objc_getClass("MTLIOAccelPooledResource");
    if (!POOL || !RES) { nvlog("  hw resource pools: MTLIOAccelResourcePool/PooledResource missing"); return; }
    SEL init = NSSelectorFromString(@"initWithDevice:resourceClass:resourceArgs:resourceArgsSize:options:");
    id (*mk)(id, SEL, id, Class, const void *, unsigned long, unsigned long) = (void *)objc_msgSend;
    static uint8_t args[3][2440];
    __unsafe_unretained id pools[3] = {0};
    for (int i = 0; i < 3; i++) {
        nvmtl_fill_pool_args(args[i], i == 1);
        pools[i] = mk([POOL alloc], init, dev, RES, args[i], 2440, 0);
        nvlog("  pool %d -> %p", i, (__bridge void *)pools[i]);
        if (!pools[i]) { nvlog("  hw resource pools: pool %d came back nil, NOT installing", i); return; }
    }
    void (*set)(id, SEL, __unsafe_unretained id *, int) = (void *)objc_msgSend;
    set(dev, NSSelectorFromString(@"setHwResourcePool:count:"), pools, 3);
    nvlog("  hw resource pools: installed 3 (slot 2 + count)");
}
- (instancetype)initWithAcceleratorPort:(mach_port_t)port {
    nvlog("-[NVMTLDevice initWithAcceleratorPort:%u] in %s", port, getprogname());
    self = [super initWithAcceleratorPort:port];
    if (!self) { nvlog("  super initWithAcceleratorPort: returned nil"); return nil; }
    {   /* one GPU per process: the plugin runs a single Vulkan device, so a second Metal device on another vendor's
           accelerator (a PC with an NVIDIA card and an AMD or Intel GPU) is refused rather than given the wrong GPU */
        uint16_t mine = nvmtl_vk_set_accelerator(port), live = nvmtl_vk_vendor();
        if (mine && mine != live) { nvlog("  accelerator vendor %04x, but this process runs Metal on %04x: no second device", mine, live); return nil; }
        nvlog("  GPU vendor %04x (%s)", live, live == 0x1002 ? "AMD, RADV" : live == 0x8086 ? "Intel, ANV" : "NVIDIA, NVK");
    }
    if (!nvmtl_process_is_allowed()) { nvlog("  not allow-listed: no device for %s", getprogname()); return nil; }
    nvlog("MTLIOAccelDevice's initWithAcceleratorPort: -> %p", (__bridge void *)self);
    gNVMTLMainDevice = self;
    nvmtl_install_hw_resource_pools(self);
    [self nvmtlProbeGPUPass];
    if (nvmtl_vk_init()) {
        nvlog("  NVK did not come up in this process - refusing to be the Metal device for %s", getprogname());
        return nil;
    }
    if (nvmtl_vk_vendor() == 0x10de) {   /* NVDEC/NVENC are NVIDIA engines reached through NVRM */
        nvmtl_nvdec_register();
        nvmtl_nvenc_register();
        nvmtl_nvdec_hevc_register();
        nvmtl_nvenc_hevc_register();
    }
    SEL il = sel_registerName("initLimits");
    if ([self respondsToSelector:il]) {
        ((void (*)(id, SEL))objc_msgSend)(self, il);
        #define NVMTL_U(n) ((unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(self, sel_registerName(n)))
        nvlog("limits: -initLimits (featureProfile %lu) -> maxTextureWidth2D %lu, maxComputeTextures %lu, maxComputeBuffers %lu",
              NVMTL_U("featureProfile"), NVMTL_U("maxTextureWidth2D"), NVMTL_U("maxComputeTextures"), NVMTL_U("maxComputeBuffers"));
        #undef NVMTL_U
    } else nvlog("limits: -initLimits not found - every table-served limit stays 0 (CoreImage will refuse renders)");
    return self;
}

- (void)nvmtlProbeGPUPass {
    if (access("/Library/GPUBundles/nvmtl-gpupass-probe", F_OK) != 0) return;
    static int done = 0; if (done) return; done = 1;
    if (nvmtl_vk_init()) { nvlog("gpupass probe: Vulkan is down in this process — cannot answer"); return; }
    NSString *p = @"/System/Library/Frameworks/CoreDisplay.framework/Versions/A/Resources/default.metallib";
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) { nvlog("gpupass probe: cannot read CoreDisplay's metallib"); return; }
    NSDictionary<NSString *, NSData *> *fns = nvmtl_translate_metallib(d, NULL, NULL);
    nvlog("gpupass probe: %lu functions translated from CoreDisplay's metallib", (unsigned long)fns.count);
    NSData *v = fns[@"ViewportToNDC"];
    if (!v) { nvlog("gpupass probe: NO ViewportToNDC — the vertex half is missing"); return; }
    for (NSString *fname in @[@"GPUPass", @"ColorFill", @"TextureCopy"]) {
        NSData *f = fns[fname];
        if (!f) { nvlog("gpupass probe: no %s in the translated set", fname.UTF8String); continue; }
        nvk_pipeline pipe; memset(&pipe, 0, sizeof pipe);
        int rc = nvmtl_vk_pipeline_create_depth(v.bytes, v.length, f.bytes, f.length, 1, 0, &pipe);
        nvlog("gpupass probe: ViewportToNDC + %s -> %s   (%lu + %lu bytes of SPIR-V)",
              fname.UTF8String, rc ? "*** vkCreateGraphicsPipelines FAILED ***" : "*** PIPELINE BUILT ***",
              (unsigned long)v.length, (unsigned long)f.length);
    }
}
- (NSString *)vendorName {
    static NSMutableSet *seen; static dispatch_once_t once; dispatch_once(&once, ^{ seen = [NSMutableSet new]; });
    Dl_info i = {0}; const char *who = dladdr(__builtin_return_address(0), &i) && i.dli_fname ? i.dli_fname : "?";
    NSString *v = nvmtl_vk_vendor() == 0x1002 ? @"AMD" : nvmtl_vk_vendor() == 0x8086 ? @"Intel" : @"NVIDIA";
    @synchronized(seen) { NSString *k = @(who); if (![seen containsObject:k]) { [seen addObject:k]; nvlog("vendorName -> %s (asked by %s)", v.UTF8String, who); } }
    return v;
}
- (NSString *)name {
    static int vk = 0; if (!vk) { vk = 1; nvmtl_vk_init(); }
    const char *vkname = nvmtl_vk_device_name();
    NSString *full = [NSString stringWithUTF8String:(vkname ? vkname : "NVIDIA GPU")];
    NSRange cut = [full rangeOfString:@" (NVK "];
    NSString *marketing = (cut.location != NSNotFound) ? [full substringToIndex:cut.location] : full;
    return [NSString stringWithFormat:@"%@ (NVMTL over %@)", marketing, full];
}
- (id<MTLCommandQueue>)newCommandQueue { return [self newCommandQueueWithMaxCommandBufferCount:64]; }
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n {
    if (nvmtl_vk_init()) { nvlog("newCommandQueue: Vulkan/NVK is down — no queue"); return nil; }
    NVMTLCommandQueue *q = [NVMTLCommandQueue new];
    q->_capacityCount = n ? n : 64;
    q->_dev = self;
    if (nvmtl_vk_queue_create(&q->_q)) { nvlog("newCommandQueue: command pool FAILED"); return nil; }
    nvlog("newCommandQueue -> %p (NVK command pool)", (__bridge void *)q); return q; }

static void nvmtl_zero_new_buffer(NVMTLBuffer *b, NSUInteger len);
static __thread int gZeroSkip;
// Managed buffers in one CPU-visible allocation, no VRAM copy: the default on an integrated GPU, where VRAM and system
// memory are the same DRAM and the copy only costs bandwidth. WindowServer's CoreAnimation vertex buffers are Managed:
// ~430k uploads (14 GB) in its first 4 minutes on the 890M, ~21 per submit (docs/890M-TRACE.md part 11).
// NVMTL_MANAGED_SYSMEM=0 keeps the VRAM copy, =1 forces one allocation on a discrete GPU too.
int nvmtl_managed_sysmem(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_MANAGED_SYSMEM"); const int igpu = nvmtl_vk_integrated();
        on = e ? (e[0] != '0') : igpu;
        nvlog("managed buffers: %s (NVMTL_MANAGED_SYSMEM=%s, %s GPU)", on ? "ONE CPU-visible allocation, no VRAM copy" : "VRAM copy + CPU shadow, uploaded by didModifyRange",
              e ? e : "unset", igpu ? "integrated" : "discrete"); }
    return on;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)len options:(MTLResourceOptions)opt {
    if (nvmtl_vk_init()) return nil;
    if (nvmtl_alloc_blocked()) return nil;
    NVMTLBuffer *b = [NVMTLBuffer new];
    b->_storage = (MTLStorageMode)((opt >> MTLResourceStorageModeShift) & 0xF);
    b->_ropt = opt & ((MTLResourceOptions)0xF | ((MTLResourceOptions)0x3 << MTLResourceHazardTrackingModeShift));
    const int msys = b->_storage == MTLStorageModeManaged && nvmtl_managed_sysmem();
    int hv = (b->_storage == MTLStorageModeShared) || msys;
    if (nvmtl_vk_buffer_create(len, hv ? 2 : 0, &b->_b)) {
        if (hv) { nvmtl_alloc_failed("newBufferWithLength"); nvlog("newBufferWithLength: FAILED"); return nil; }
        nvlog("newBufferWithLength:%lu private: VRAM refused - placing it in system memory", (unsigned long)len);
        if (nvmtl_vk_buffer_create(len, 1, &b->_b)) { nvmtl_alloc_failed("newBufferWithLength"); nvlog("newBufferWithLength: FAILED"); return nil; }
    }
    nvmtl_alloc_ok();
    if (b->_storage == MTLStorageModeManaged && !b->_b.map && nvmtl_vk_buffer_create(len, 1, &b->_shadow)) {
        nvlog("newBufferWithLength:%lu managed: shadow refused - placing it in system memory", (unsigned long)len);
        memset(&b->_shadow, 0, sizeof b->_shadow); nvmtl_vk_buffer_destroy(&b->_b);
        if (nvmtl_vk_buffer_create(len, 1, &b->_b)) { nvmtl_alloc_failed("newBufferWithLength"); return nil; }
    }
    if (!gZeroSkip) nvmtl_zero_new_buffer(b, len);
    nvlog("newBufferWithLength:%lu storage %d -> %p%s", (unsigned long)len, (int)b->_storage, (__bridge void *)b, b->_b.map ? "" : " VRAM"); return b; }

- (id<MTLBuffer>)newBufferWithBytes:(const void *)bytes length:(NSUInteger)len options:(MTLResourceOptions)opt {
    int priv = (((opt >> MTLResourceStorageModeShift) & 0xF) == MTLStorageModePrivate);
    MTLResourceOptions o2 = priv ? ((opt & ~(MTLResourceOptions)(0xF << MTLResourceStorageModeShift)) | MTLResourceStorageModeShared) : opt;
    gZeroSkip = bytes != NULL;
    id<MTLBuffer> b = [self newBufferWithLength:len options:o2];
    gZeroSkip = 0;
    if (b && b.contents && bytes) memcpy(b.contents, bytes, len);
    if (b && priv) ((NVMTLBuffer *)b)->_storage = MTLStorageModePrivate;
    if (b && bytes && ((NVMTLBuffer *)b)->_shadow.map) [b didModifyRange:NSMakeRange(0, len)];
    return b; }

static int nvmtl_depthfmt(MTLPixelFormat f, uint32_t *vk, uint32_t *aspect)
{
    switch (f) {
    case MTLPixelFormatDepth16Unorm: *vk = VK_FORMAT_D16_UNORM; *aspect = VK_IMAGE_ASPECT_DEPTH_BIT; return 0;
    case MTLPixelFormatDepth32Float: *vk = VK_FORMAT_D32_SFLOAT; *aspect = VK_IMAGE_ASPECT_DEPTH_BIT; return 0;
    case MTLPixelFormatStencil8: *vk = VK_FORMAT_S8_UINT; *aspect = VK_IMAGE_ASPECT_STENCIL_BIT; return 0;
    case MTLPixelFormatDepth24Unorm_Stencil8: *vk = VK_FORMAT_D24_UNORM_S8_UINT; *aspect = VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT; return 0;
    case MTLPixelFormatDepth32Float_Stencil8: *vk = VK_FORMAT_D32_SFLOAT_S8_UINT; *aspect = VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT; return 0;
    case MTLPixelFormatX32_Stencil8: *vk = VK_FORMAT_D32_SFLOAT_S8_UINT; *aspect = VK_IMAGE_ASPECT_STENCIL_BIT; return 0;
    case MTLPixelFormatX24_Stencil8: *vk = VK_FORMAT_D24_UNORM_S8_UINT; *aspect = VK_IMAGE_ASPECT_STENCIL_BIT; return 0;
    default: return -1;
    }
}
static int nvmtl_pixfmt(MTLPixelFormat f, uint32_t *vk, uint32_t *bpp, int *a8)
{
    *a8 = 0;
    switch (f) {
    case MTLPixelFormatA8Unorm:          *vk = 9  ;               *bpp = 1;  *a8 = 1; return 0;
    case MTLPixelFormatR8Unorm:          *vk = 9  ;               *bpp = 1;  return 0;
    case MTLPixelFormatR8Unorm_sRGB:     *vk = 15 ;                *bpp = 1;  return 0;
    case MTLPixelFormatR8Snorm:          *vk = 10 ;               *bpp = 1;  return 0;
    case MTLPixelFormatR8Uint:           *vk = 13 ;                *bpp = 1;  return 0;
    case MTLPixelFormatR8Sint:           *vk = 14 ;                *bpp = 1;  return 0;
    case MTLPixelFormatR16Unorm:         *vk = 70 ;              *bpp = 2;  return 0;
    case MTLPixelFormatR16Snorm:         *vk = 71 ;              *bpp = 2;  return 0;
    case MTLPixelFormatR16Uint:          *vk = 74 ;               *bpp = 2;  return 0;
    case MTLPixelFormatR16Sint:          *vk = 75 ;               *bpp = 2;  return 0;
    case MTLPixelFormatR16Float:         *vk = 76 ;             *bpp = 2;  return 0;
    case MTLPixelFormatRG8Unorm:         *vk = 16 ;             *bpp = 2;  return 0;
    case MTLPixelFormatRG8Unorm_sRGB:    *vk = 16 ;  *bpp = 2;  return 0;
    case MTLPixelFormatRG8Snorm:         *vk = 17 ;             *bpp = 2;  return 0;
    case MTLPixelFormatRG8Uint:          *vk = 20 ;              *bpp = 2;  return 0;
    case MTLPixelFormatRG8Sint:          *vk = 21 ;              *bpp = 2;  return 0;
    case MTLPixelFormatR32Uint:          *vk = 98 ;               *bpp = 4;  return 0;
    case MTLPixelFormatR32Sint:          *vk = 99 ;               *bpp = 4;  return 0;
    case MTLPixelFormatR32Float:         *vk = 100 ;            *bpp = 4;  return 0;
    case MTLPixelFormatRG16Unorm:        *vk = 77 ;           *bpp = 4;  return 0;
    case MTLPixelFormatRG16Snorm:        *vk = 78 ;           *bpp = 4;  return 0;
    case MTLPixelFormatRG16Uint:         *vk = 81 ;            *bpp = 4;  return 0;
    case MTLPixelFormatRG16Sint:         *vk = 82 ;            *bpp = 4;  return 0;
    case MTLPixelFormatRG16Float:        *vk = 83 ;          *bpp = 4;  return 0;
    case MTLPixelFormatRGBA8Unorm:       *vk = 37 ;         *bpp = 4;  return 0;
    case MTLPixelFormatRGBA8Unorm_sRGB:  *vk = 43 ;          *bpp = 4;  return 0;
    case MTLPixelFormatRGBA8Snorm:       *vk = 38 ;         *bpp = 4;  return 0;
    case MTLPixelFormatRGBA8Uint:        *vk = 41 ;          *bpp = 4;  return 0;
    case MTLPixelFormatRGBA8Sint:        *vk = 42 ;          *bpp = 4;  return 0;
    case MTLPixelFormatBGRA8Unorm:       *vk = 44 ;         *bpp = 4;  return 0;
    case MTLPixelFormatBGRA8Unorm_sRGB:  *vk = 50 ;          *bpp = 4;  return 0;
    case MTLPixelFormatRGB10A2Unorm:     *vk = 64 ; *bpp = 4; return 0;
    case MTLPixelFormatRGB10A2Uint:      *vk = 68 ; *bpp = 4; return 0;
    case MTLPixelFormatBGR10A2Unorm:     *vk = 58 ; *bpp = 4; return 0;
    case MTLPixelFormatRG11B10Float:     *vk = 122 ; *bpp = 4; return 0;
    case MTLPixelFormatRGB9E5Float:      *vk = 123 ;  *bpp = 4; return 0;
    case MTLPixelFormatRG32Uint:         *vk = 101 ;           *bpp = 8;  return 0;
    case MTLPixelFormatRG32Sint:         *vk = 102 ;           *bpp = 8;  return 0;
    case MTLPixelFormatRG32Float:        *vk = 103 ;         *bpp = 8;  return 0;
    case MTLPixelFormatRGBA16Unorm:      *vk = 91 ;     *bpp = 8;  return 0;
    case MTLPixelFormatRGBA16Snorm:      *vk = 92 ;     *bpp = 8;  return 0;
    case MTLPixelFormatRGBA16Uint:       *vk = 95 ;      *bpp = 8;  return 0;
    case MTLPixelFormatRGBA16Sint:       *vk = 96 ;      *bpp = 8;  return 0;
    case MTLPixelFormatRGBA16Float:      *vk = 97 ;    *bpp = 8;  return 0;
    case MTLPixelFormatRGBA32Uint:       *vk = 107 ;     *bpp = 16; return 0;
    case MTLPixelFormatRGBA32Sint:       *vk = 108 ;     *bpp = 16; return 0;
    case MTLPixelFormatRGBA32Float:      *vk = 109 ;   *bpp = 16; return 0;
    case MTLPixelFormatBC1_RGBA:         *vk = 133 ;   *bpp = 8;  return 0;
    case MTLPixelFormatBC1_RGBA_sRGB:    *vk = 134 ;    *bpp = 8;  return 0;
    case MTLPixelFormatBC2_RGBA:         *vk = 135 ;        *bpp = 16; return 0;
    case MTLPixelFormatBC2_RGBA_sRGB:    *vk = 136 ;         *bpp = 16; return 0;
    case MTLPixelFormatBC3_RGBA:         *vk = 137 ;        *bpp = 16; return 0;
    case MTLPixelFormatBC3_RGBA_sRGB:    *vk = 138 ;         *bpp = 16; return 0;
    case MTLPixelFormatBC4_RUnorm:       *vk = 139 ;        *bpp = 8;  return 0;
    case MTLPixelFormatBC4_RSnorm:       *vk = 140 ;        *bpp = 8;  return 0;
    case MTLPixelFormatBC5_RGUnorm:      *vk = 141 ;        *bpp = 16; return 0;
    case MTLPixelFormatBC5_RGSnorm:      *vk = 142 ;        *bpp = 16; return 0;
    case MTLPixelFormatBC6H_RGBUfloat:   *vk = 143 ;      *bpp = 16; return 0;
    case MTLPixelFormatBC6H_RGBFloat:    *vk = 144 ;      *bpp = 16; return 0;
    case MTLPixelFormatBC7_RGBAUnorm:    *vk = 145 ;        *bpp = 16; return 0;
    case MTLPixelFormatBC7_RGBAUnorm_sRGB: *vk = 146 ;       *bpp = 16; return 0;
    case MTLPixelFormatInvalid:          *vk = 37 ;         *bpp = 4;  return 0;
    default: break;
    }
    static MTLPixelFormat seen[32]; static int nseen;
    int dup = 0; for (int i = 0; i < nseen; i++) if (seen[i] == f) dup = 1;
    if (!dup) { if (nseen < 32) seen[nseen++] = f; nvlog("pixel format %lu is NOT carried by this driver yet (compressed / depth-stencil / packed YUV) — nil", (unsigned long)f); }
    return -1;
}
int nvmtl_pixfmt_public(MTLPixelFormat f, uint32_t *vk, uint32_t *bpp, int *a8) { return nvmtl_pixfmt(f, vk, bpp, a8); }
int nvmtl_depthfmt_public(MTLPixelFormat f, uint32_t *vk, uint32_t *aspect) { return nvmtl_depthfmt(f, vk, aspect); }

static NSString *nvmtl_varying_key(id v) {
    if (![v isKindOfClass:[NSDictionary class]]) return nil;
    id s = ((NSDictionary *)v)[@"user_semantic"]; if ([s isKindOfClass:[NSString class]]) return s;
    id n = ((NSDictionary *)v)[@"name"]; return [n isKindOfClass:[NSString class]] ? n : nil;
}
static int nvmtl_varying_one_location(id v) {
    id t = [v isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)v)[@"type_name"] : nil;
    return ![t isKindOfClass:[NSString class]] || ([(NSString *)t rangeOfString:@"x"].location == NSNotFound && [(NSString *)t rangeOfString:@"["].location == NSNotFound);
}
static NSData *nvmtl_varying_link(NVMTLFunction *vf, NVMTLFunction *ff) {
    NSDictionary *vr = nvmtl_function_reflection(vf), *fr = nvmtl_function_reflection(ff);
    NSArray *vv = [vr isKindOfClass:[NSDictionary class]] ? vr[@"varyings"] : nil, *fv = [fr isKindOfClass:[NSDictionary class]] ? fr[@"varyings"] : nil;
    if (![fv isKindOfClass:[NSArray class]] || !fv.count) return nil;
    if (![vv isKindOfClass:[NSArray class]]) { static int said; if (!said++) nvlog("varylink: %s has no reflected varyings - %s keeps its own Locations", vf->_fname.UTF8String ?: "?", ff->_fname.UTF8String ?: "?"); return nil; }
    enum { NL = 128 };
    uint8_t used[NL] = { 0 }, have[NL] = { 0 }; uint32_t remap[NL]; for (uint32_t i = 0; i < NL; i++) remap[i] = i;
    NSMutableDictionary<NSString *, NSNumber *> *out = [NSMutableDictionary new];
    for (id v in vv) {
        NSNumber *l = [v isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)v)[@"location"] : nil;
        if (![l isKindOfClass:[NSNumber class]] || l.unsignedIntValue >= NL || !nvmtl_varying_one_location(v)) { static int said; if (!said++) nvlog("varylink: a vertex varying of %s is not one Location in 0..127 - pipeline keeps its Locations", vf->_fname.UTF8String ?: "?"); return nil; }
        used[l.unsignedIntValue] = 1; NSString *k = nvmtl_varying_key(v); if (k) out[k] = l;
    }
    uint32_t next = 0; int change = 0, unmatched = 0;
    for (id f in fv) {
        NSNumber *l = [f isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)f)[@"location"] : nil;
        if (![l isKindOfClass:[NSNumber class]] || l.unsignedIntValue >= NL || !nvmtl_varying_one_location(f)) { static int said; if (!said++) nvlog("varylink: a fragment varying of %s is not one Location in 0..127 - pipeline keeps its Locations", ff->_fname.UTF8String ?: "?"); return nil; }
        uint32_t L = l.unsignedIntValue, T; NSString *k = nvmtl_varying_key(f); NSNumber *to = k ? out[k] : nil;
        if (to) T = to.unsignedIntValue;
        else { while (next < NL && used[next]) next++; if (next >= NL) return nil; T = next; used[next] = 1; unmatched++; }
        if (have[L]) return nil;
        have[L] = 1; remap[L] = T; if (T != L) change = 1;
    }
    if (!change) return nil;
    const uint32_t *w = (const uint32_t *)ff->_spirv.bytes; size_t n = ff->_spirv.length / 4;
    if (n < 5 || w[0] != 0x07230203u) return nil;
    NSMutableData *md = [ff->_spirv mutableCopy]; uint32_t *m = (uint32_t *)md.mutableBytes;
    NSMutableIndexSet *inputs = [NSMutableIndexSet indexSet]; int memberLoc = 0;
    for (size_t i = 5; i < n; ) { uint32_t op = m[i] & 0xffffu, wc = m[i] >> 16; if (!wc || i + wc > n) return nil;
        if (op == 59  && wc >= 4 && m[i + 3] == 1 ) [inputs addIndex:m[i + 2]];
        if (op == 72  && wc >= 5 && m[i + 3] == 30 ) memberLoc = 1;
        i += wc; }
    if (memberLoc) { static int said; if (!said++) nvlog("varylink: %s decorates Locations on block members - not linked (said once)", ff->_fname.UTF8String ?: "?"); return nil; }
    int moved = 0;
    for (size_t i = 5; i < n; ) { uint32_t op = m[i] & 0xffffu, wc = m[i] >> 16;
        if (op == 71  && wc >= 4 && m[i + 2] == 30  && [inputs containsIndex:m[i + 1]]) {
            uint32_t L = m[i + 3];
            if (L >= NL || !have[L]) { static int said; if (!said++) nvlog("varylink: %s reads Input Location %u that its reflection does not name - not linked", ff->_fname.UTF8String ?: "?", L); return nil; }
            if (remap[L] != L) { m[i + 3] = remap[L]; moved++; } }
        i += wc; }
    static unsigned told; if (told++ < 8 || told % 4096 == 0)
        nvlog("varylink: %s -> %s: %d fragment input(s) moved onto the vertex output of the same name, %d written by no vertex output (#%u)",
              vf->_fname.UTF8String ?: "?", ff->_fname.UTF8String ?: "?", moved, unmatched, told);
    return md;
}
// Core Image uses drawable identity to choose screen-oriented output coordinates (Photo Booth preview, upstream #471).
static BOOL nvmtl_desc_drawable(MTLTextureDescriptor *d) {
    SEL s = sel_registerName("isDrawable");
    return d && [d respondsToSelector:s] && ((BOOL (*)(id, SEL))objc_msgSend)(d, s);
}
static BOOL nvmtl_desc_fbo(MTLTextureDescriptor *d) {
    SEL s = sel_registerName("framebufferOnly");
    return d && [d respondsToSelector:s] && ((BOOL (*)(id, SEL))objc_msgSend)(d, s);
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d {
    if (nvmtl_vk_init()) return nil;
    if (d.textureType == MTLTextureTypeTextureBuffer) {
        extern int nvmtl_pixfmt_public(MTLPixelFormat f, uint32_t *vk, uint32_t *bpp, int *a8);
        uint32_t vkf = 0, bpp = 0; int a8 = 0;
        if (!nvmtl_vk_texel_on() || !d.width || nvmtl_pixfmt_public(d.pixelFormat, &vkf, &bpp, &a8) || !bpp) {
            nvlog("newTextureWithDescriptor: texture buffer %lu x fmt %lu not carried -> nil", (unsigned long)d.width, (unsigned long)d.pixelFormat); return nil; }
        id<MTLBuffer> b = [self newBufferWithLength:(NSUInteger)d.width * bpp options:d.resourceOptions];
        return b ? [b newTextureWithDescriptor:d offset:0 bytesPerRow:(NSUInteger)d.width * bpp] : nil;
    }
    if (nvmtl_alloc_blocked()) return nil;
    NVMTLTexture *t = [NVMTLTexture new];
    t->_ropt = (MTLResourceOptions)d.cpuCacheMode | ((MTLResourceOptions)d.hazardTrackingMode << MTLResourceHazardTrackingModeShift)
             | ((MTLResourceOptions)d.storageMode << MTLResourceStorageModeShift);
    t->_fbo = nvmtl_desc_fbo(d); t->_drawable = nvmtl_desc_drawable(d);
    t->_fmt = d.pixelFormat;
    uint32_t dvk = 0, dasp = 0;
    if (nvmtl_depthfmt(d.pixelFormat, &dvk, &dasp) == 0) {
        t->_q = nvmtl_device_queue();
        const uint32_t dtt = (uint32_t)d.textureType, dms = (d.textureType == MTLTextureType2DMultisample || dtt == 8) ? (uint32_t)d.sampleCount : 1u;
        if (nvmtl_vk_depth_create_full((uint32_t)d.width, (uint32_t)d.height, dvk, dasp, dms, dtt,
                                       nvmtl_vk_layers_for_desc(dtt, (uint32_t)d.arrayLength, 1u), (uint32_t)(d.mipmapLevelCount ? d.mipmapLevelCount : 1), &t->_i)) { nvlog("depth texture FAILED (format %lu)", (unsigned long)d.pixelFormat); return nil; }
        t->_usage = d.usage;
        nvlog("newTextureWithDescriptor: %lux%lu DEPTH32F type %lu layers %u mips %u -> %p", (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.textureType, t->_i.layers, t->_i.mips, (__bridge void *)t);
        return t;
    }
    uint32_t vkf = 0, bpp = 0; int a8 = 0;
    if (nvmtl_pixfmt(d.pixelFormat, &vkf, &bpp, &a8)) return nil;
    int wantStex = (d.usage & MTLTextureUsageShaderWrite) != 0;
    if (d.textureType == MTLTextureType2DMultisample || d.textureType == MTLTextureType2DMultisampleArray) {
        if (d.mipmapLevelCount != 1 || d.depth != 1) { nvlog("newTextureWithDescriptor: invalid multisample color descriptor"); return nil; }
        if (wantStex) { static _Atomic unsigned long msw; const unsigned long k = atomic_fetch_add(&msw, 1) + 1;
            if (!(k & (k - 1))) nvlog("newTextureWithDescriptor: %lu multisample texture(s) asked for ShaderWrite - created like Apple (M1/D300 create them); no storage view", k); }
        if (nvmtl_vk_image_create_ms_full((uint32_t)d.width, (uint32_t)d.height, vkf, bpp, (uint32_t)d.sampleCount, (uint32_t)d.textureType, (uint32_t)d.arrayLength, &t->_i)) { nvmtl_alloc_failed("newTextureWithDescriptor"); nvlog("newTextureWithDescriptor: FAILED (multisample)"); return nil; }
    } else {
    const uint32_t lay = nvmtl_vk_layers_for_desc((uint32_t)d.textureType, (uint32_t)d.arrayLength, (uint32_t)d.depth);
    const uint32_t key[NVMTL_IPARK_KEYN] = { 0x4950524bu, (uint32_t)d.width, (uint32_t)d.height, vkf, bpp, (uint32_t)a8,
        d.mipmapLevelCount ? (uint32_t)d.mipmapLevelCount : 1u, (uint32_t)wantStex, (uint32_t)d.textureType, lay };
    if (nvmtl_vk_image_unpark(key, &t->_i) &&
        nvmtl_vk_image_create_typed((uint32_t)d.width, (uint32_t)d.height, vkf, bpp, a8, (uint32_t)d.mipmapLevelCount, wantStex, (uint32_t)d.textureType, lay, &t->_i)) { nvmtl_alloc_failed("newTextureWithDescriptor"); nvlog("newTextureWithDescriptor: FAILED"); return nil; }
    memcpy(t->_pkey, key, sizeof key); t->_dparkable = YES;
    }
    nvmtl_alloc_ok();
    t->_q = nvmtl_device_queue();
    t->_stex = t->_i.storage != 0;
    t->_usage = d.usage;
    if (wantStex && !t->_stex) { static unsigned long lost; lost++;
        if (!(lost & (lost - 1))) nvlog("newTextureWithDescriptor: pixel format %lu asked for ShaderWrite and NVK cannot make it a storage image — shader writes to it will be LOST (%lu texture(s) so far in this process)", (unsigned long)d.pixelFormat, lost); }
    nvmtl_texture_desc_swizzle(t, d);
    nvlog("newTextureWithDescriptor: %lux%lu%s -> %p", (unsigned long)d.width, (unsigned long)d.height, t->_stex ? " +storage" : "", (__bridge void *)t); return t; }

typedef struct { uint32_t magic, seed, gen; } nvmtl_vram_tag;
#define NVMTL_VRAM_MAGIC 0x564d5634u
static unsigned long long g_surf_vram, g_surf_private, g_surfin_skip, g_surfin_copy;
static CFStringRef nvmtl_vram_tag_key(NSUInteger plane) { return CFStringCreateWithFormat(NULL, NULL, CFSTR("NVMTLVramAt:p%lu"), (unsigned long)plane); }
static int nvmtl_vram_tag_current(IOSurfaceRef surf, NSUInteger plane, uint32_t seed)
{
    CFStringRef k = nvmtl_vram_tag_key(plane); CFTypeRef v = IOSurfaceCopyValue(surf, k); CFRelease(k);
    nvmtl_vram_tag t = { 0, 0, 0 };
    int ok = v && CFGetTypeID(v) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)v) == (CFIndex)sizeof t;
    if (ok) memcpy(&t, CFDataGetBytePtr((CFDataRef)v), sizeof t);
    if (v) CFRelease(v);
    return ok && t.magic == NVMTL_VRAM_MAGIC && t.seed == seed;
}
static uint32_t nvmtl_vram_gen(IOSurfaceRef surf, NSUInteger plane)
{
    CFStringRef k = nvmtl_vram_tag_key(plane); CFTypeRef v = IOSurfaceCopyValue(surf, k); CFRelease(k);
    nvmtl_vram_tag t = { 0, 0, 0 };
    if (v && CFGetTypeID(v) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)v) == (CFIndex)sizeof t) memcpy(&t, CFDataGetBytePtr((CFDataRef)v), sizeof t);
    if (v) CFRelease(v);
    return t.magic == NVMTL_VRAM_MAGIC ? t.gen : 0;
}
static void nvmtl_vram_tag_write(IOSurfaceRef surf, NSUInteger plane, uint32_t seed, uint32_t gen)
{
    nvmtl_vram_tag t = { NVMTL_VRAM_MAGIC, seed, gen };
    CFDataRef dd = CFDataCreate(NULL, (const UInt8 *)&t, sizeof t); CFStringRef k = nvmtl_vram_tag_key(plane);
    IOSurfaceSetValue(surf, k, dd); CFRelease(k); CFRelease(dd);
}
static uint32_t nvmtl_vram_tag_bump(IOSurfaceRef surf, NSUInteger plane, uint32_t seed)
{
    const uint32_t g = nvmtl_vram_gen(surf, plane) + 1; nvmtl_vram_tag_write(surf, plane, seed, g); return g;
}
static void nvmtl_vram_tag_set(IOSurfaceRef surf, NSUInteger plane, uint32_t seed)
{
    nvmtl_vram_tag t = { NVMTL_VRAM_MAGIC, seed, nvmtl_vram_gen(surf, plane) };
    CFDataRef d = CFDataCreate(NULL, (const UInt8 *)&t, sizeof t); CFStringRef k = nvmtl_vram_tag_key(plane);
    IOSurfaceSetValue(surf, k, d); CFRelease(k); CFRelease(d);
}
// Planes of a multi-plane surface (camera and video frames: 420v/420f/x420 from CoreMediaIO and VideoToolbox) on an
// AMD APU: like the single-plane path below, the GPU reads the plane in the surface's own pages, here one host import of
// the whole surface per plane wrapper, with the image at the plane's offset. Their rows are rarely 256 B multiples
// (Photo Booth's 1920x1080 camera frames: 2884-2904 B), so the image is a shadow (nvmtl_btsh in nvmtl_vk.c): each
// command buffer that uses it copies the plane's rows into it on the GPU before it runs. Before this every plane
// wrapper was a private image filled on the CPU, a submit and a wait per copy: ~400 copies and ~600 MB/s in Photo Booth
// at 30 fps (docs/890M-TRACE.md). A wrapper whose descriptor allows writes (RenderTarget, ShaderWrite or Unknown) also
// copies its rows back at the end of each command buffer; a read-only one never touches the surface.
// On in WindowServer too (2026-11-08): it composites every app's video planes, and with private images each 1080p60
// NV12 frame was two CPU uploads (G13 surface-in, ~118 a second) with a submit and a wait each on its main thread,
// WindowServer ~66 % CPU for one local VP9 clip in Chrome. A compositor wrapper only reads, so the import is read-only
// and nothing is written back. NVMTL_PLANE_HOST=0 or NVMTL_NO_PLANE_HOST=1 keeps the private images.
static int nvmtl_plane_host_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_PLANE_HOST");
                  on = nvmtl_vk_vendor() == 0x1002 && !getenv("NVMTL_NO_SURFACE_HOST") && !getenv("NVMTL_NO_PLANE_HOST")
                       && (e ? e[0] == '1' : 1);
                  nvlog("surface planes: %s", on ? "host import of the surface's own pages, shadowed on the GPU (NVMTL_NO_PLANE_HOST=1: private copies)"
                                                   : "private images copied in and out"); }
    return on;
}
static unsigned long long g_plane_host, g_plane_host_ro;
// Whether this process may write every page of [base, base + span). A surface another process owns can be mapped
// read-only here (mediaanalysisd running Live Text on a Preview screenshot, 2026-11-07 23:18). The kernel then pins
// those pages read-only for the GPU (amdgpu userptr, fork Step96: a write pin that fails is retried read-only), so a
// writable wrapper over them made the GPU write read-only PTEs: gfxhub PERMISSION_FAULTS, a hung GFX ring, and
// WindowServer's backend gave up after 5 s (its next screen capture aborted). NVMTL_SURF_RO_CHECK=0 skips the check.
static int nvmtl_span_writable(uintptr_t base, size_t span) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_SURF_RO_CHECK"); on = !(e && e[0] == '0'); }
    if (!on) return 1;
    mach_vm_address_t a = base; const mach_vm_address_t end = base + span;
    while (a < end) {
        mach_vm_address_t ra = a; mach_vm_size_t rs = 0; vm_region_basic_info_data_64_t info; mach_port_t obj = MACH_PORT_NULL;
        mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
        if (mach_vm_region(mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &n, &obj) != KERN_SUCCESS) return 0;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (ra > a || !(info.protection & VM_PROT_WRITE)) return 0;   // a hole, or a page this process cannot write
        a = ra + rs;
    }
    return 1;
}
static unsigned long long g_surf_ro_maps, g_surf_prefault;
// Fault every page of a writable span in for writing before a writable host import, without changing a byte (lock or
// of 0). The kernel pins a userptr for writing only over resident, writable pages; a fresh IOSurface's untouched pages
// failed that pin, the kernel retried it read-only (amdgpu userptr, fork Step96: `userptr_ro_retry -> 0`, dozens per
// boot in WindowServer) and the GPU then wrote read-only PTEs: mediaanalysisd's own new 420f surface, 2026-11-08
// 12:42:49, gfxhub PERMISSION_FAULTS, GFX ring hung 3 s. Only after nvmtl_span_writable said yes (a read-only page
// would take SIGBUS here). NVMTL_PREFAULT=0 skips it.
static void nvmtl_prefault_write(uintptr_t base, size_t span) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_PREFAULT"); on = !(e && e[0] == '0'); }
    if (!on || !span) return;
    const size_t pg = (size_t)getpagesize();
    for (uintptr_t p = base & ~(uintptr_t)(pg - 1); p < base + span; p += pg)
        __asm__ volatile("lock orb $0, (%0)" :: "r"(p) : "memory");
    g_surf_prefault++;
    if (g_surf_prefault == 1 || g_surf_prefault % 5000 == 0)
        nvlog("surface prefault: %llu writable host imports faulted in for writing first (%zu KB this one)", g_surf_prefault, span >> 10);
}
// ga403wm Step137: tell NMXGPU that [base, base + span) is this IOSurface, so the userptr import that follows pins the
// surface's own memory descriptor instead of faulting the range in through this process's map (one VM fault per page
// here in the prefault and again in the kernel wire: ~7 % of a core in WindowServer while an app animates). The
// kernel checks the claim (the range's first page must be the surface's first page) and otherwise wires the range as
// before. Only that first page is faulted in here. A kernel without the ioctl (before NMXGPU out-18) answers EINVAL
// once, and the hint is then off for the process. NVMTL_SURF_HINT=0 turns it off.
#include <sys/ioctl.h>
#include <fcntl.h>
#include <errno.h>
struct nvmtl_surf_hint_args { uint64_t addr, size; uint32_t surface_id, pad; };
#define NVMTL_DRM_IOCTL_SURF_HINT _IOW('d', 0x40 + 0x5e, struct nvmtl_surf_hint_args)
static unsigned long long g_surf_hint_ok, g_surf_hint_fail;
// ga403wm video-lag: a browser GPU process's sandbox refuses /dev/dri, so the plain open() left the hint off there and
// every decoded video frame took the per-page prefault (98 of 999 Chrome GPU main-thread samples, YouTube 1080p60).
// The node is opened and the hint sent through the same wrappers RADV uses (nvmtl_drm_xnu.h, below): the real node
// where the sandbox allows it, else an NMXAccel NMDR connection whose ioctls run on the caller's thread, which is what
// the kernel's per-task hint needs.
static int nvmtl_drmx_w_open(const char *path, int flags, ...);
static int nvmtl_drmx_w_ioctl(int fd, unsigned long cmd, ...);
static int nvmtl_drmx_w_close(int fd);
static int nvmtl_surface_hint(IOSurfaceRef surf, uintptr_t base, size_t span, int write) {
    static int fd = -2;
    if (fd == -2) {
        const char *e = getenv("NVMTL_SURF_HINT");
        fd = (e && e[0] == '0') ? -1 : nvmtl_drmx_w_open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
        nvlog("surface hint: %s", fd >= 0 ? "on (NMXGPU pins the IOSurface's own memory)" : "off");
    }
    if (fd < 0 || !surf || !span) return -1;
    if (write) nvmtl_prefault_write(base, (size_t)getpagesize());   // the kernel's check wires this page for writing
    struct nvmtl_surf_hint_args a = { base, span, (uint32_t)IOSurfaceGetID(surf), 0 };
    if (nvmtl_drmx_w_ioctl(fd, NVMTL_DRM_IOCTL_SURF_HINT, &a) != 0) {
        int err = errno;
        if (++g_surf_hint_fail <= 4) nvlog("surface hint: refused (%s)%s", strerror(err), err == EINVAL || err == ENOTTY || err == ENOTSUP ? ", off for this process" : "");
        if (err == EINVAL || err == ENOTTY || err == ENOTSUP) { nvmtl_drmx_w_close(fd); fd = -1; }
        return -1;
    }
    if (++g_surf_hint_ok == 1 || g_surf_hint_ok % 5000 == 0) nvlog("surface hint: %llu imports hinted (%zu KB this one)", g_surf_hint_ok, span >> 10);
    return 0;
}
static void nvmtl_surf_ro_log(IOSurfaceRef surf, NSUInteger plane, int rw) {
    g_surf_ro_maps++;
    static unsigned said; if (said++ < 8 || g_surf_ro_maps % 1000 == 0)
        nvlog("surface %u plane %lu: mapping is read-only in this process, %s (%llu so far)", (unsigned)IOSurfaceGetID(surf),
              (unsigned long)plane, rw ? "writable wrapper uses a private image" : "read-only host import", g_surf_ro_maps);
}
static int nvmtl_plane_host_create(NVMTLTexture *t, IOSurfaceRef surf, NSUInteger plane, uint32_t w, uint32_t h,
                                   uint32_t vkf, uint32_t bpp, int a8, int stex, int rw)
{
    if (!bpp) bpp = 4;
    const size_t al = nvmtl_vk_host_import_align(), alloc = IOSurfaceGetAllocSize(surf);
    const uintptr_t base = (uintptr_t)IOSurfaceGetBaseAddress(surf), pb = (uintptr_t)IOSurfaceGetBaseAddressOfPlane(surf, (uint32_t)plane);
    const size_t row = IOSurfaceGetBytesPerRowOfPlane(surf, (uint32_t)plane);
    const char *why = NULL;
    if (!base || !pb || !al || !alloc) why = "no base address";
    else if (base & (al - 1)) why = "base not page aligned";
    else if (pb < base || pb - base >= alloc) why = "plane outside the allocation";
    else if (!row || row < (size_t)w * bpp || row % bpp || (pb - base) % bpp) why = "row pitch";
    else if (h > IOSurfaceGetHeightOfPlane(surf, (uint32_t)plane) || (size_t)w > IOSurfaceGetWidthOfPlane(surf, (uint32_t)plane)) why = "image larger than the plane";
    else if ((pb - base) + row * (h - 1) + (size_t)w * bpp > alloc) why = "rows pass the allocation";
    if (why) { static unsigned said; if (said++ < 8) nvlog("surface %u plane %lu %ux%u: no host import (%s; row %zu, offset %zu, alloc %zu)",
                   (unsigned)IOSurfaceGetID(surf), (unsigned long)plane, w, h, why, row, (size_t)(pb - base), alloc); return -1; }
    const size_t span = (alloc + al - 1) & ~(al - 1);
    // WS-CPU item 4 (2026-11-19): every refusal below says why. WindowServer's 3840x2160 two-plane 10-bit surfaces (row
    // 11524) fell to private images (two CPU uploads per frame) with none of the checks above logging a reason.
    static _Atomic unsigned nlate;
#define NVMTL_PLANE_LATE(WHY) do { if (atomic_fetch_add(&nlate, 1) < 16) nvlog("surface %u plane %lu %ux%u fmt '%.4s' vk %u bpp %u: no host import (%s; row %zu, offset %zu, alloc %zu, span %zu, rw %d)", \
        (unsigned)IOSurfaceGetID(surf), (unsigned long)plane, w, h, (const char *)&(uint32_t){ OSSwapHostToBigInt32(IOSurfaceGetPixelFormat(surf)) }, vkf, bpp, \
        (WHY), row, (size_t)(pb - base), alloc, span, rw); } while (0)
    if (!nvmtl_span_writable(base, span)) { nvmtl_surf_ro_log(surf, plane, rw); if (rw) { NVMTL_PLANE_LATE("writable wrapper over a read-only mapping"); return -1; } }
    else if (rw && nvmtl_surface_hint(surf, base, span, 1)) nvmtl_prefault_write(base, span);
    if (!rw) (void)nvmtl_surface_hint(surf, base, span, 0);
    nvk_buffer hb;
    if (nvmtl_vk_buffer_import_host((void *)base, span, &hb)) { NVMTL_PLANE_LATE("host-pointer import"); return -1; }
    if (nvmtl_vk_image_create_buffer_alias(w, h, vkf, bpp, a8, rw && stex, rw, &hb, pb - base, row, &t->_i)) {
        NVMTL_PLANE_LATE("linear alias or shadow image");
        nvmtl_vk_buffer_destroy(&hb); return -1; }
#undef NVMTL_PLANE_LATE
    t->_hostBuf = hb; t->_hostOn = YES; t->_hostRO = !rw; t->_surfSeed = IOSurfaceGetSeed(surf); t->_surfSynced = YES;
    t->_hostSL = nvmtl_vk_surface_list_mark(&t->_hostBuf) ? YES : NO;
    // a read-only shadow (plane start or pitch not on 256 B) copies only when the surface's seed moved (WS-CPU 8.6)
    if (!rw) (void)nvmtl_vk_image_btsh_watch_surface(&t->_i, (void *)surf);
    g_plane_host++; g_plane_host_ro += !rw;
    static unsigned said; if (said++ < 8 || g_plane_host % 2000 == 0)
        nvlog("surface %u plane %lu %ux%u pitch %zu at +%zu (%zu plane(s), fmt '%.4s') -> its own pages (host import, %s; %llu planes, %llu read-only)",
              (unsigned)IOSurfaceGetID(surf), (unsigned long)plane, w, h, row, (size_t)(pb - base), IOSurfaceGetPlaneCount(surf),
              (const char *)&(uint32_t){ OSSwapHostToBigInt32(IOSurfaceGetPixelFormat(surf)) }, rw ? "written back after each command buffer" : "read-only",
              g_plane_host, g_plane_host_ro);
    return 0;
}
static int nvmtl_surface_image_create(NVMTLTexture *t, IOSurfaceRef surf, NSUInteger plane, uint32_t w, uint32_t h,
                                      uint32_t vkf, uint32_t bpp, int a8, int stex, int rw)
{
    // AMD APU (Radeon 780M): the GPU renders and samples the IOSurface's own pages, a linear image over the surface's
    // allocation imported as host memory (VK_EXT_external_memory_host), so nothing is copied in or out. Without it
    // WindowServer read each composited 2560x1600 frame back with memmove: ~12 ms and ~1.3 GB/s of its CPU, and the
    // panel then copied the write-combined result again (2026-10-20). NVMTL_NO_SURFACE_HOST=1 keeps the copies.
    static int hostOn = -1;
    if (hostOn < 0) hostOn = nvmtl_vk_vendor() == 0x1002 && !getenv("NVMTL_NO_SURFACE_HOST");
    if (hostOn && surf && plane == 0 && IOSurfaceGetPlaneCount(surf) <= 1) {
        void *base = IOSurfaceGetBaseAddress(surf);
        const size_t row = IOSurfaceGetBytesPerRow(surf), sh = IOSurfaceGetHeight(surf), al = nvmtl_vk_host_import_align();
        // the surface is mapped in whole pages: its allocation rounded up to the import alignment is still its own
        const size_t alloc = IOSurfaceGetAllocSize(surf), span = al ? (alloc + al - 1) & ~(al - 1) : 0;
        if (base && al && !((uintptr_t)base & (al - 1)) && alloc && (size_t)w * (bpp ? bpp : 4) <= row
            && h <= sh && row % 32 == 0 && row * (h - 1) + (size_t)w * (bpp ? bpp : 4) <= alloc) {
            // read-only mapping: a read-only wrapper still imports (read-only, never widened), a writable one goes on
            const int wr = nvmtl_span_writable((uintptr_t)base, span);
            if (!wr) nvmtl_surf_ro_log(surf, plane, rw);
            // this path's image is always writable; a hinted import pins the surface's memory and needs no prefault
            if (nvmtl_surface_hint(surf, (uintptr_t)base, span, wr) && wr) nvmtl_prefault_write((uintptr_t)base, span);
            nvk_buffer hb;
            if ((wr || !rw) && !nvmtl_vk_buffer_import_host(base, span, &hb)) {
                if (!nvmtl_vk_image_create_buffer_alias(w, h, vkf, bpp, a8, wr ? stex : 0, wr, &hb, 0, row, &t->_i)) {
                    t->_hostBuf = hb; t->_hostOn = YES; t->_hostRO = !wr; t->_surfSeed = IOSurfaceGetSeed(surf); t->_surfSynced = YES;
                    t->_hostSL = nvmtl_vk_surface_list_mark(&t->_hostBuf) ? YES : NO;
                    static unsigned long long nh; static unsigned said;
                    if (said++ < 8 || ++nh % 2000 == 0)
                        nvlog("surface %u %ux%u pitch %zu -> its own pages (host import, no copies)", (unsigned)IOSurfaceGetID(surf), w, h, row);
                    return 0;
                }
                nvmtl_vk_buffer_destroy(&hb);
            }
        }
    }
    if (surf && (plane != 0 || IOSurfaceGetPlaneCount(surf) > 1) && nvmtl_plane_host_on()
        && !nvmtl_plane_host_create(t, surf, plane, w, h, vkf, bpp, a8, stex, rw)) return 0;
    if (surf && plane == 0 && IOSurfaceGetPlaneCount(surf) <= 1 && nvmtl_vk_surface_share_on()) {
        size_t row = IOSurfaceGetBytesPerRow(surf), sh = IOSurfaceGetHeight(surf);
        if ((size_t)w * (bpp ? bpp : 4) <= row && h <= sh && row % 32 == 0) {
            nvk_buffer vb;
            if (!nvmtl_vk_surface_vram(IOSurfaceGetID(surf), 0, row * h, &vb)) {
                if (!nvmtl_vk_image_create_buffer_alias(w, h, vkf, bpp, a8, stex, 1, &vb, 0, row, &t->_i)) {
                    t->_vramBuf = vb; t->_vramOn = YES; g_surf_vram++;
                    uint32_t seed = IOSurfaceGetSeed(surf);
                    int current = nvmtl_vram_tag_current(surf, 0, seed);
                    if (current) { t->_surfSeed = seed; t->_surfSynced = YES; }
                    static unsigned n; if (n++ < 8 || n % 2000 == 0)
                        nvlog("item 7: surface %u %ux%u pitch %zu -> the family's VRAM%s (vram %llu, private %llu)", (unsigned)IOSurfaceGetID(surf),
                              w, h, row, current ? ", already current (no upload)" : "", g_surf_vram, g_surf_private);
                    return 0;
                }
                nvmtl_vk_buffer_destroy(&vb);
            }
        }
    }
    g_surf_private++;
    // A private image stands for the whole surface: wrappers that read it and wrappers that write it must share ONE image
    // (nvmtlNewSurfaceTexture caches it), or what one writes the other never sees. So it is made writable whenever the
    // format can be, whatever the first wrapper asked for.
    if (!stex && nvmtl_vk_format_is_storage(vkf)) stex = 1;
    if (surf) {
        const size_t prow = IOSurfaceGetBytesPerRow(surf), pplanes = IOSurfaceGetPlaneCount(surf);
        nvlog("item 7: surface %u %ux%u plane %lu -> a private image, copied in and out (%s; row %zu bytes, %zu plane(s))",
              (unsigned)IOSurfaceGetID(surf), w, h, (unsigned long)plane,
              (plane != 0 || pplanes > 1) ? "more than one plane" : ((size_t)w * (bpp ? bpp : 4) > prow || h > IOSurfaceGetHeight(surf)) ? "image larger than the surface"
              : (prow % 32) ? "the row is not a multiple of 32 bytes" : "the family VRAM could not be used", prow, pplanes);
    }
    return nvmtl_vk_image_create_typed(w, h, vkf, bpp, a8, 1, stex, 2u, 1u, &t->_i);
}

static char nvmtl_surface_cache_key, nvmtl_surface_keep_key;
// A surface's backing (a private image, or the surface's own pages imported for the GPU) lives as long as the application
// keeps the surface, not just as long as one of its wrappers: CoreImage makes a new MTLTexture for every pass over a
// pooled IOSurface and lets the previous one go first, and with only the weak cache entry the next pass would get a fresh
// image uploaded from the surface's memory rather than the image the previous pass wrote. CoreAnimation's flatten cache
// does the same every frame, and each new wrapper imported 0.5-4 MB again (wired, GPU-mapped, unmapped, freed: ~2.5 per
// frame, a sixth of WindowServer's frame time, 2026-10-21). The backing holds the surface, so its ID cannot be reused
// while the entry stands; entries whose surface only the backing still holds are dropped at the next insert.
// Called under @synchronized(device).
//
// A host-imported backing (the surface's own pages, pinned and GPU-mapped by the kernel) is also kept for a while after
// the application lets the surface go. Clients render into a pool of 2-3 IOSurfaces and WindowServer only holds the
// one on screen, so dropping an entry as soon as its surface is unheld re-imported a 2880x1800 surface (5085 pages
// pinned, then put) every frame: ~20% of WindowServer's main thread on the 890M (docs/890M-TRACE.md Step93). Unheld
// host entries stay for NVMTL_KEEP_MS (default 30000) and at most NVMTL_KEEP_IDLE (default 48) of them; the backing
// still holds the surface, so its memory and ID stay valid meanwhile.
//
// The maps are keyed by NVMTLSurfKey, not by an NSArray of NSNumbers: -[NSArray hash] is the element count, so every
// 7-field key hashed to 7 and each lookup was a linear scan of isEqualToArray: compares. With the sweep below doing
// two lookups per entry on every insert, one miss cost O(n^2) NSNumber compares: 2.5 ms at 200 entries, 10.5 ms at
// 400, ~63 % of WindowServer's main thread during 60 fps Edge video (docs/890M-TRACE.md, Edge video lag part 2).
// The last-used time lives in the keep entry itself (the old separate `used` map also kept a stamp for every key
// ever touched after its keep entry went).
// Miss accounting, so a boot log says why WindowServer imports a surface again (a new surface, the same surface
// under another key, or a surface whose entry the sweep dropped, and why). Under @synchronized(device) like the rest.
enum { NVMTL_GONE_UNHELD = 1, NVMTL_GONE_EXPIRED = 2, NVMTL_GONE_CAP = 3, NVMTL_GONE_DEAD = 4, NVMTL_GONE_SHADOW = 5, NVMTL_GONE_PRESSURE = 6 };
static struct { uint64_t hits, misses, fresh, otherKey, gone[8], shadowDrops, shadowBytes, shadowBack[4], deadDrops, deadBytes, sweeps, sweepNsMax, sweepNsSum, logged, lastLogMs, drops, idleBytes, maxSweepDrops,
                expBack[4], expLogged, heldRefresh, viewRefresh, useRefresh, capBack[4], capLogged, sweepSkips, okLogged;
                // roadmap 4 F2 (2026-11-27): idle memory per distinct IOSurface (idleBytes above sums every entry: two planes or
                // two keys of one surface count it twice), its age by MB, and when expired surfaces came back, finer
                // F1: memory-pressure events and their drops
                uint64_t idleSurfaces, idleSurfBytes, idleAgeBytes[5], expBack7[7], pressWarn, pressCrit, pressNormal, pressDrops, pressBytes, pressBack[2];
                // WS-CPU 9.9 adaptive keep timeout (per 30 s report)
                uint64_t kaDrops, kaBack, kaSaved, kaRaise, kaDecay, kaPress, kaBeyondBytes;
                // WS-CPU 9.10 park-aware keep (per 30 s report): parked entries / bytes at the last sweep, hits on parked
                // entries, of them hits only the parked rule kept, and drops by the parked caps
                uint64_t pkN, pkBytes, pkHits, pkSaved, pkCapDrops;
                // idle-cap drops by cause: over the bytes (large first), over the count only (small tiles first; of them large)
                uint64_t capByteDrops, capCountDrops, capCountLarge; } nvmtl_sk;
// WS-CPU 9.9 (2026-11-27 spindump, owner load): expired entries that came back cost ~0.65 ms per present in WindowServer
// (re-import 0.30 on the main thread: pin + GPU map in the kernel; BO free 0.35 on the release queue), ~24 % of all driver
// CPU there. Most came back 10-60 s after the NVMTL_KEEP_MS (30 s) drop. The idle timeout now adapts like the plane-shadow
// one: every 10 s, if at least 4 expired surfaces came back whose reuse period (idle at the drop + gap) fits under the
// ceiling, and they are a quarter of the expired drops or more, the timeout goes past the longest such period (and at
// least doubles), up to NVMTL_KEEP_MAX_MS (120 s, a hard ceiling). A window with no such return and no hit on an entry idle
// past the base timeout (one only the raise kept) halves it back toward NVMTL_KEEP_MS. A WARN / CRITICAL memory-pressure
// event puts it back at the base at once (before its F1 sweep). NVMTL_KEEP_IDLE_MB / _MAX still bound the idle memory and
// entry count exactly as before. NVMTL_KEEP_ADAPT=0: the fixed NVMTL_KEEP_MS. Under g_sk_lock.
// F1 overrides the adaptive window at once: back to the base. Called by the pressure handler whether or not the table
// has entries (review of c53ab829 F3: an empty table skipped the sweep and kept a raised timeout). Under g_sk_lock.
static void nvmtl_ka_press_reset(uint64_t now);
// NVMTL_KEEP_SMALL_KB in bytes, at file scope: the touch path below counts only entries above it as kept by the raise
// (small tiles stay NVMTL_KEEP_SMALL_MS, 120 s, whatever the adaptive timeout; review of c53ab829 F1)
static long nvmtl_sk_smallBytes = 2048 * 1024;
// WS-CPU 9.10 park-aware keep. Since Step142 NMXGPU unwires an IOSurface userptr BO that no command buffer used for
// debug.nmx_userptr_park_ms (60 s; a 1 s kernel sweep, 32 BOs per pass) and re-wires it at its next use. A keep entry
// idle that long is parked: it still holds its BO, GPU mapping and surface retain, but no wired pages. The idle cap
// (NVMTL_KEEP_IDLE_MB, 1024 MB) and the 120 s small-tile rule counted those entries as if they were wired: on the
// 2026-11-28 21:36 boot WindowServer held ~100k parked pages (390 MB) in the keep, the cap dropped entries idle 126 ms
// (a 2880x1800 layer, re-imported on the main thread right after), and small tiles expired at 120 s came back seconds
// to minutes later (4923 parks, 99 restores: parked entries were dropped and imported again instead of restored).
// NVMTL_KEEP_PARKED=1 (default off): an entry idle for park_ms + NVMTL_KEEP_PARK_SLACK_MS (10 s) counts as parked:
// - it is left out of the idle cap's bytes and count (NVMTL_KEEP_IDLE_MB / _MAX bound wired idle memory only);
// - a small one (<= NVMTL_KEEP_SMALL_KB) is kept up to NVMTL_KEEP_PARKED_MS (600 s) instead of NVMTL_KEEP_SMALL_MS;
//   a large one keeps the base / adaptive timeout (it only parks when the adaptive raise passes park_ms);
// - parked entries have their own caps, NVMTL_KEEP_PARKED_MB (256 MB of surface memory: the keep's retain keeps a
//   surface alive) and NVMTL_KEEP_PARKED_MAX (1024 entries), oldest dropped first.
// Memory pressure (F1), dead / held / shadow rules are unchanged. park_ms is re-read every 10 s (sysctl, no root);
// 0 or no NMXGPU = nothing counts as parked (the old rules). Under g_sk_lock.
static uint64_t nvmtl_sk_parkAfter;      // ms of idle after which an entry counts as parked; 0 = off
static long nvmtl_sk_keepSmallMs = 120000, nvmtl_sk_keepParkedMs = 600000;
static void nvmtl_sk_park_refresh(int on, long slack, uint64_t now) {
    static uint64_t readAt; static long last = -1;
    if (!on) { nvmtl_sk_parkAfter = 0; return; }
    if (readAt && now - readAt < 10000) return;
    readAt = now;
    int v = 0; size_t n = sizeof v;
    // NVMTL_KEEP_PARK_MS: tests only (parkedkeep_test), stands in for the kernel's value; never set it in nvrm610.conf
    static long forced = -2; if (forced == -2) { const char *e = getenv("NVMTL_KEEP_PARK_MS"); forced = e ? atol(e) : -1; }
    const long ms = forced >= 0 ? forced
                  : sysctlbyname("debug.nmx_userptr_park_ms", &v, &n, NULL, 0) == 0 && n == sizeof v && v > 0 ? v : 0;
    nvmtl_sk_parkAfter = ms ? (uint64_t)ms + (uint64_t)MAX(0L, slack) : 0;
    if (ms != last) { last = ms; nvlog("surface keep: parked rule %s (debug.nmx_userptr_park_ms %ld, counted parked after %llu ms idle)",
                                       ms ? "ON" : "idle (the kernel does not park)", ms, (unsigned long long)nvmtl_sk_parkAfter); }
}
static struct { int on; long base, ceil, eff; uint64_t winStart, winBack, winDrops, winSaved, winNeed, lastAct; } nvmtl_ka = { .eff = 30000, .base = 30000, .ceil = 30000 };
// surface ID -> (drop time ms << 20) | idle ms at the drop (clamped), so an expired miss says how long the entry had been
// idle when it went and how soon the surface came back (expBack: < 250 ms, < 1 s, < 3 s, later)
static NSMutableDictionary<NSNumber *, NSNumber *> *nvmtl_sk_dropAt;
static NSMutableDictionary<NSNumber *, NSNumber *> *nvmtl_sk_gone;   // surface ID -> why its last entry went
static NSMutableDictionary<NSNumber *, NSNumber *> *nvmtl_sk_dropTab; // surface ID -> the keep table that dropped it (a
                                                                      // return counts toward that table's raise only)
static NSCountedSet<NSNumber *> *nvmtl_sk_live;                      // surface IDs with an entry in keep
static uint64_t nvmtl_keep_now_ms(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000ull; }
// roadmap 4 F1: the idle byte cap (NVMTL_KEEP_IDLE_MB) and its temporary value after a memory-pressure event. Under
// g_sk_lock. nvmtl_sk_capBase is set with the other knobs at the first keep call.
static uint64_t nvmtl_sk_capBase = 1024ull << 20, nvmtl_sk_capPress, nvmtl_sk_capUntil;
static uint64_t nvmtl_sk_pressFreed, nvmtl_sk_pressN;   // the last pressure sweep's drops (its log line)
static uint64_t nvmtl_sk_cap_now(uint64_t now) { return now < nvmtl_sk_capUntil && nvmtl_sk_capPress < nvmtl_sk_capBase ? nvmtl_sk_capPress : nvmtl_sk_capBase; }
static void nvmtl_ka_press_reset(uint64_t now) {
    if (!nvmtl_ka.on) return;
    if (nvmtl_ka.eff != nvmtl_ka.base) { nvlog_report("surface keep: idle timeout %ld -> %ld ms (memory pressure)", nvmtl_ka.eff, nvmtl_ka.base); nvmtl_sk.kaPress++; }
    nvmtl_ka.eff = nvmtl_ka.base; nvmtl_ka.winStart = now; nvmtl_ka.winBack = nvmtl_ka.winDrops = nvmtl_ka.winSaved = nvmtl_ka.winNeed = 0;
}
static void nvmtl_sk_report(NSDictionary *keep, uint64_t now) {
    if (!nvmtl_sk.lastLogMs) { nvmtl_sk.lastLogMs = now; return; }
    if (now - nvmtl_sk.lastLogMs < 30000) return;
    nvlog_report("surface keep: %llu s: hits %llu, misses %llu (new surface %llu, same surface other key %llu, after drop: "
          "unheld %llu, expired %llu, idle cap %llu, dead %llu), %lu entries, sweep avg %llu us max %llu us; %llu dropped (released off the "
          "main thread), idle %llu MB at the last sweep, slowest sweep dropped %llu; expired came back < 250 ms %llu, < 1 s %llu, "
          "< 3 s %llu, later %llu; held entries refreshed %llu (by a live wrapper %llu, by IOSurfaceIsInUse %llu); idle-cap drops came back < 250 ms %llu, "
          "< 1 s %llu, < 3 s %llu, later %llu; sweeps skipped (rate limit) %llu; dead entries dropped at once %llu (%llu MB); "
          "unused plane shadows dropped %llu (%llu MB), came back < 1 s %llu, < 3 s %llu, < 10 s %llu, later %llu; their timeout %ld ms",
          (unsigned long long)((now - nvmtl_sk.lastLogMs) / 1000), nvmtl_sk.hits, nvmtl_sk.misses, nvmtl_sk.fresh,
          nvmtl_sk.otherKey, nvmtl_sk.gone[NVMTL_GONE_UNHELD], nvmtl_sk.gone[NVMTL_GONE_EXPIRED], nvmtl_sk.gone[NVMTL_GONE_CAP], nvmtl_sk.gone[NVMTL_GONE_DEAD],
          (unsigned long)keep.count, nvmtl_sk.sweeps ? nvmtl_sk.sweepNsSum / nvmtl_sk.sweeps / 1000 : 0,
          nvmtl_sk.sweepNsMax / 1000, nvmtl_sk.drops, nvmtl_sk.idleBytes >> 20, nvmtl_sk.maxSweepDrops,
          nvmtl_sk.expBack[0], nvmtl_sk.expBack[1], nvmtl_sk.expBack[2], nvmtl_sk.expBack[3], nvmtl_sk.heldRefresh, nvmtl_sk.viewRefresh, nvmtl_sk.useRefresh,
          nvmtl_sk.capBack[0], nvmtl_sk.capBack[1], nvmtl_sk.capBack[2], nvmtl_sk.capBack[3], nvmtl_sk.sweepSkips, nvmtl_sk.deadDrops, nvmtl_sk.deadBytes >> 20,
          nvmtl_sk.shadowDrops, nvmtl_sk.shadowBytes >> 20, nvmtl_sk.shadowBack[0], nvmtl_sk.shadowBack[1], nvmtl_sk.shadowBack[2], nvmtl_sk.shadowBack[3],
          ((NVMTLShadowState *)objc_getAssociatedObject(keep, &nvmtl_shadow_state_key)) ? ((NVMTLShadowState *)objc_getAssociatedObject(keep, &nvmtl_shadow_state_key))->effMs : 0L);
    nvlog_report("surface keep: %llu s by surface: idle %llu surfaces %llu MB (the per-entry sum above: %llu MB); idle age 0-5 s %llu MB, "
          "5-15 s %llu MB, 15-30 s %llu MB, 30-120 s %llu MB, > 120 s %llu MB; expired came back < 250 ms %llu, < 1 s %llu, < 3 s %llu, "
          "< 10 s %llu, < 30 s %llu, < 60 s %llu, later %llu; memory pressure events: warn %llu, critical %llu, normal %llu; "
          "dropped by pressure %llu (%llu MB), came back < 10 s %llu, later %llu; idle cap now %llu MB; idle-cap drops over the bytes %llu, over the count only %llu (of them large %llu)",
          (unsigned long long)((now - nvmtl_sk.lastLogMs) / 1000), nvmtl_sk.idleSurfaces, nvmtl_sk.idleSurfBytes >> 20, nvmtl_sk.idleBytes >> 20,
          nvmtl_sk.idleAgeBytes[0] >> 20, nvmtl_sk.idleAgeBytes[1] >> 20, nvmtl_sk.idleAgeBytes[2] >> 20, nvmtl_sk.idleAgeBytes[3] >> 20,
          nvmtl_sk.idleAgeBytes[4] >> 20, nvmtl_sk.expBack7[0], nvmtl_sk.expBack7[1], nvmtl_sk.expBack7[2], nvmtl_sk.expBack7[3],
          nvmtl_sk.expBack7[4], nvmtl_sk.expBack7[5], nvmtl_sk.expBack7[6], nvmtl_sk.pressWarn, nvmtl_sk.pressCrit, nvmtl_sk.pressNormal,
          nvmtl_sk.pressDrops, nvmtl_sk.pressBytes >> 20, nvmtl_sk.pressBack[0], nvmtl_sk.pressBack[1], (unsigned long long)(nvmtl_sk_cap_now(now) >> 20),
          nvmtl_sk.capByteDrops, nvmtl_sk.capCountDrops, nvmtl_sk.capCountLarge);
    nvlog_report("surface keep: adaptive timeout: keep_ms %ld (base %ld, ceiling %ld, %s); last %llu s: expired drops %llu, expired returns "
          "within the ceiling %llu, hits on entries only the raise kept %llu, raises %llu, decays %llu, pressure resets %llu; idle kept %llu MB "
          "at the last sweep, of it large entries idle past the base (kept only by the raise) %llu MB",
          nvmtl_ka.eff, nvmtl_ka.base, nvmtl_ka.ceil, nvmtl_ka.on ? "adaptive" : "fixed (NVMTL_KEEP_ADAPT=0)",
          (unsigned long long)((now - nvmtl_sk.lastLogMs) / 1000), nvmtl_sk.kaDrops, nvmtl_sk.kaBack, nvmtl_sk.kaSaved, nvmtl_sk.kaRaise,
          nvmtl_sk.kaDecay, nvmtl_sk.kaPress, nvmtl_sk.idleBytes >> 20, nvmtl_sk.kaBeyondBytes >> 20);
    if (nvmtl_sk_parkAfter)
        nvlog_report("surface keep: parked rule (idle >= %llu ms): %llu entries %llu MB parked at the last sweep (not in the idle cap); last %llu s: "
              "hits on parked entries %llu (restored by the kernel, not imported), of them small tiles past the small timeout %llu; "
              "parked-cap drops %llu", (unsigned long long)nvmtl_sk_parkAfter, nvmtl_sk.pkN, nvmtl_sk.pkBytes >> 20,
              (unsigned long long)((now - nvmtl_sk.lastLogMs) / 1000), nvmtl_sk.pkHits, nvmtl_sk.pkSaved, nvmtl_sk.pkCapDrops);
    const uint64_t logged = nvmtl_sk.logged;
    memset(&nvmtl_sk, 0, sizeof nvmtl_sk); nvmtl_sk.logged = logged; nvmtl_sk.lastLogMs = now;
}
static void nvmtl_sk_miss(NSDictionary *keep, NVMTLSurfKey *key) {
    nvmtl_sk.misses++;
    NSNumber *sid = @(key->_sid);
    const char *why;
    if ([nvmtl_sk_live countForObject:sid]) { nvmtl_sk.otherKey++; why = "same surface, other key";
        if (nvmtl_sk.okLogged++ < 6)   // per 30 s report: which key field differs from the entry already kept for this surface
            for (NVMTLSurfKey *o in keep) if (o->_sid == key->_sid) {
                nvlog("surface keep: other-key miss: surface %u: new plane %u %llux%llu fmt %llu ropt 0x%llx fbo %llu drawable %llu; "
                      "kept plane %u %llux%llu fmt %llu ropt 0x%llx fbo %llu drawable %llu", key->_sid,
                      key->_plane, (unsigned long long)key->_w, (unsigned long long)key->_h, (unsigned long long)key->_fmt,
                      (unsigned long long)key->_ropt, (unsigned long long)key->_fbo, (unsigned long long)key->_drawable,
                      o->_plane, (unsigned long long)o->_w, (unsigned long long)o->_h, (unsigned long long)o->_fmt,
                      (unsigned long long)o->_ropt, (unsigned long long)o->_fbo, (unsigned long long)o->_drawable);
                break; } }
    else {
        const unsigned g = [nvmtl_sk_gone[sid] unsignedIntValue];
        if (g >= 1 && g <= 6) { nvmtl_sk.gone[g]++; why = g == NVMTL_GONE_UNHELD ? "dropped: unheld" : g == NVMTL_GONE_EXPIRED ? "dropped: expired" : g == NVMTL_GONE_DEAD ? "dropped: dead"
                                     : g == NVMTL_GONE_SHADOW ? "dropped: unused plane shadow" : g == NVMTL_GONE_PRESSURE ? "dropped: memory pressure" : "dropped: idle cap";
            const uint64_t at = [nvmtl_sk_dropAt[sid] unsignedLongLongValue], now = nvmtl_keep_now_ms();
            const uint64_t back = at ? now - (at >> 20) : 0, idleAtDrop = at & 0xfffff;
            if (g == NVMTL_GONE_SHADOW) {
                nvmtl_sk.shadowBack[back < 1000 ? 0 : back < 3000 ? 1 : back < 10000 ? 2 : 3]++;
                // A frame back within 10 s of its drop: the pool cycles slower than the timeout. Its reuse period is about
                // the timeout it was dropped at plus this gap; the sweep's window check raises the timeout past it.
                // The raise is per keep table (one per device), not per pool: every pool the table holds shares it.
                NVMTLShadowState *st = objc_getAssociatedObject(keep, &nvmtl_shadow_state_key);
                const BOOL sameTab = [nvmtl_sk_dropTab[sid] unsignedLongLongValue] == (unsigned long long)(uintptr_t)(__bridge void *)keep;
                if (st && sameTab && back < 10000) { st->winBack++; const uint64_t need = ((uint64_t)st->effMs + back) * 5 / 4 + 1000; if (need > st->winNeed) st->winNeed = need; }
            }
            if (g == NVMTL_GONE_EXPIRED) {
                const uint64_t period = idleAtDrop + back;   // the surface's reuse gap, as the keep table saw it
                // counted only when the current timeout would not have kept it (a return dropped under a lower, older
                // timeout must not raise it again) and the ceiling would
                if (nvmtl_ka.on && at && period >= (uint64_t)nvmtl_ka.eff && period < (uint64_t)nvmtl_ka.ceil) {
                    nvmtl_ka.winBack++; nvmtl_sk.kaBack++; nvmtl_ka.lastAct = now;
                    const uint64_t need = period * 5 / 4 + 1000; if (need > nvmtl_ka.winNeed) nvmtl_ka.winNeed = need; }
                nvmtl_sk.expBack[back < 250 ? 0 : back < 1000 ? 1 : back < 3000 ? 2 : 3]++;
                nvmtl_sk.expBack7[back < 250 ? 0 : back < 1000 ? 1 : back < 3000 ? 2 : back < 10000 ? 3 : back < 30000 ? 4 : back < 60000 ? 5 : 6]++;
                if (nvmtl_sk.expLogged++ < 6)   // per 30 s report: which surfaces come back after expiring
                    nvlog("surface keep: expired miss: surface %u plane %u %llux%llu fmt %llu fbo %llu, idle %llu ms at the drop, back after %llu ms",
                          key->_sid, key->_plane, (unsigned long long)key->_w, (unsigned long long)key->_h, (unsigned long long)key->_fmt,
                          (unsigned long long)key->_fbo, (unsigned long long)idleAtDrop, (unsigned long long)back);
            } else if (g == NVMTL_GONE_PRESSURE) {
                nvmtl_sk.pressBack[back < 10000 ? 0 : 1]++;
            } else if (g == NVMTL_GONE_CAP) {
                nvmtl_sk.capBack[back < 250 ? 0 : back < 1000 ? 1 : back < 3000 ? 2 : 3]++;
                if (nvmtl_sk.capLogged++ < 6)   // per 30 s report: which surfaces the idle cap pushed out and got back
                    nvlog("surface keep: idle-cap miss: surface %u plane %u %llux%llu fmt %llu fbo %llu, idle %llu ms at the drop, back after %llu ms",
                          key->_sid, key->_plane, (unsigned long long)key->_w, (unsigned long long)key->_h, (unsigned long long)key->_fmt,
                          (unsigned long long)key->_fbo, (unsigned long long)idleAtDrop, (unsigned long long)back);
            } }
        else { nvmtl_sk.fresh++; why = "new surface"; }
    }
    if (nvmtl_sk.logged < 12) { nvmtl_sk.logged++;
        nvlog("surface keep: miss (%s): surface %u plane %u %llux%llu fmt %llu ropt 0x%llx fbo %llu", why, key->_sid,
              key->_plane, (unsigned long long)key->_w, (unsigned long long)key->_h, (unsigned long long)key->_fmt,
              (unsigned long long)key->_ropt, (unsigned long long)key->_fbo); }
}
// A dropped entry's texture is released on a background queue: its dealloc unpins and unmaps the surface's pages and
// frees the BO (ioctls, tens of ms for a burst of 2880x1800 surfaces), and the sweep runs on WindowServer's main
// thread under @synchronized(device): 69-95 ms sweeps in the 30 s reports (docs/890M-TRACE.md part 10).
static NSMutableArray *nvmtl_sk_bag;
static void nvmtl_sk_drop(NSMutableDictionary *keep, NVMTLSurfKey *k, unsigned why) {
    NVMTLSurfKeep *old = keep[k];
    if (old) { if (!nvmtl_sk_bag) nvmtl_sk_bag = [NSMutableArray new]; [nvmtl_sk_bag addObject:old]; }
    nvmtl_sk.drops++;
    if (why == NVMTL_GONE_EXPIRED) { nvmtl_ka.winDrops++; nvmtl_sk.kaDrops++; }
    [keep removeObjectForKey:k];
    NSNumber *sid = @(k->_sid);
    [nvmtl_sk_live removeObject:sid];
    if (nvmtl_sk_gone.count > 4096) [nvmtl_sk_gone removeAllObjects];
    nvmtl_sk_gone[sid] = @(why);
    if (!nvmtl_sk_dropAt || nvmtl_sk_dropAt.count > 4096) nvmtl_sk_dropAt = [NSMutableDictionary new];
    const uint64_t now = nvmtl_keep_now_ms(), idle = old ? MIN(now - old->_last, (uint64_t)0xfffff) : 0;
    nvmtl_sk_dropAt[sid] = @((now << 20) | idle);
    if (!nvmtl_sk_dropTab || nvmtl_sk_dropTab.count > 4096) nvmtl_sk_dropTab = [NSMutableDictionary new];
    nvmtl_sk_dropTab[sid] = @((unsigned long long)(uintptr_t)(__bridge void *)keep);
}
// The nvmtl_sk* statistics and bookkeeping (and the sweep's statics) are process-wide while each device's table is
// guarded by @synchronized(device): two devices in one process (review of 7ceff16) would mutate them concurrently, so
// they take this lock too, always inside the device lock (device -> g_sk_lock, never the other way).
static pthread_mutex_t g_sk_lock = PTHREAD_MUTEX_INITIALIZER;
// Inserting over an existing entry would release the old texture (its Vulkan image and IOSurface) right here, under
// the device lock and g_sk_lock: the old entry goes to the bag first, released off this thread (review of 5246c6f).
static void nvmtl_sk_put(NSMutableDictionary *keep, NVMTLSurfKey *key, NVMTLSurfKeep *e) {
    NVMTLSurfKeep *old = keep[key];
    if (old) { if (!nvmtl_sk_bag) nvmtl_sk_bag = [NSMutableArray new]; [nvmtl_sk_bag addObject:old]; }
    else [nvmtl_sk_live addObject:@(key->_sid)];
    keep[key] = e;
}
static void nvmtl_sk_release_bag(void);
static void nvmtl_surface_touch(id dev, NVMTLSurfKey *key) {
    pthread_mutex_lock(&g_sk_lock);
    NSMutableDictionary *keep = objc_getAssociatedObject(dev, &nvmtl_surface_keep_key);
    NVMTLSurfKeep *e = keep[key];
    if (e) { const uint64_t tn = nvmtl_keep_now_ms();
             // only a large entry counts: a small tile idle past the base was kept by the 120 s small rule, not the raise,
             // and counting it held a raised timeout up forever (review of c53ab829 F1)
             if (nvmtl_ka.eff > nvmtl_ka.base && tn - e->_last >= (uint64_t)nvmtl_ka.base && e->_tex->_surf
                 && (long)IOSurfaceGetAllocSize(e->_tex->_surf) > nvmtl_sk_smallBytes) { nvmtl_ka.winSaved++; nvmtl_sk.kaSaved++; nvmtl_ka.lastAct = tn; }
             if (nvmtl_sk_parkAfter && tn - e->_last >= nvmtl_sk_parkAfter) {
                 nvmtl_sk.pkHits++;   // a restore in the kernel instead of an import + release here
                 if (e->_tex->_surf && (long)IOSurfaceGetAllocSize(e->_tex->_surf) <= nvmtl_sk_smallBytes
                     && tn - e->_last >= (uint64_t)MAX(nvmtl_ka.eff, nvmtl_sk_keepSmallMs)) nvmtl_sk.pkSaved++; }
             e->_last = e->_wrap = tn; }
    nvmtl_sk.hits++;
    if (keep) nvmtl_sk_report(keep, e ? e->_last : nvmtl_keep_now_ms());
    pthread_mutex_unlock(&g_sk_lock);
}
static void nvmtl_sk_release_bag(void) {
    if (!nvmtl_sk_bag.count) return;
    /* The bag moves into the block's __block storage (the only strong reference once this frame returns) and the block
       drops it itself on q: the release, and the textures' deallocs, run there, never on the caller (review of 27611e6). */
    __block NSArray *bag = nvmtl_sk_bag; nvmtl_sk_bag = nil;
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("nvmtl.surface-keep.release", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    dispatch_async(q, ^{ bag = nil; });
}
static size_t nvmtl_sk_bytes(NVMTLTexture *b) { return b->_surf ? IOSurfaceGetAllocSize(b->_surf) : 0; }
// Idle (unheld, host-imported) entries: at least NVMTL_KEEP_IDLE (48), then up to NVMTL_KEEP_IDLE_MB (1024 MB) of
// surface memory, never more than NVMTL_KEEP_IDLE_MAX (2048; was 512, which keep30 hit at 600 entries / 503 MB). With 48 flat, a desktop with many windows (each app
// rendering into a pool of 2-3 surfaces, WindowServer holding only the one on screen) evicted surfaces that came
// back a frame later: ~1000 re-imports per 30 s, each a pin + GPU map + unmap + free. NVMTL_KEEP_MS (3 s) still drops
// every idle entry the GPU has not touched for that long, so the extra room only holds surfaces in use.
// 2026-11-08 YouTube spindump: 46 % of the WS main thread was re-imports of entries idle 4-9 s at the drop (mostly
// 2880x1800 layers) that came back right after; NVMTL_KEEP_MS is now 30 s, NVMTL_KEEP_IDLE_MAX / _MB still bound it.
static void nvmtl_surface_keep_timer(id dev);
static void nvmtl_surface_keep_pressure_source(id dev);
static void nvmtl_surface_keep_locked(id dev, NVMTLSurfKey *key, NVMTLTexture *t, int press);
// key == nil: a sweep only (the idle timer below), nothing inserted and no miss counted. Called under @synchronized(dev).
static void nvmtl_surface_keep(id dev, NVMTLSurfKey *key, NVMTLTexture *t) {
    pthread_mutex_lock(&g_sk_lock);
    nvmtl_surface_keep_locked(dev, key, t, 0);
    pthread_mutex_unlock(&g_sk_lock);
}
// press: 0 = a normal insert or timer sweep; 1 / 2 = the sweep a memory-pressure WARN / CRITICAL event runs (F1 below)
static void nvmtl_surface_keep_locked(id dev, NVMTLSurfKey *key, NVMTLTexture *t, int press) {
    static long keepMs = -1, keepIdle = -1, keepIdleMax = -1, keepViewMs = -1, sweepMs = -1, keepSmallMs = -1, smallBytes = -1, keepShadowMs = 0; static uint64_t keepIdleBytes, lastSweep; static int dropDead = -1; static long keepShadowMaxMs = 0;
    static int keepParked = 0; static long keepParkedMax = 1024, parkSlackMs = 10000; static uint64_t keepParkedBytes = 256ull << 20;
    if (keepMs < 0) { const char *e = getenv("NVMTL_KEEP_MS"); keepMs = e ? atol(e) : 30000;
                      e = getenv("NVMTL_KEEP_IDLE"); keepIdle = e ? atol(e) : 48;
                      e = getenv("NVMTL_KEEP_IDLE_MAX"); keepIdleMax = e ? atol(e) : 2048; if (keepIdleMax < keepIdle) keepIdleMax = keepIdle;
                      e = getenv("NVMTL_KEEP_IDLE_MB"); keepIdleBytes = (uint64_t)(e ? atol(e) : 1024) << 20; nvmtl_sk_capBase = keepIdleBytes;
                      e = getenv("NVMTL_KEEP_VIEW_MS"); keepViewMs = e ? atol(e) : 60000;
                      e = getenv("NVMTL_KEEP_SWEEP_MS"); sweepMs = e ? atol(e) : 100;
                      e = getenv("NVMTL_KEEP_SMALL_MS"); keepSmallMs = e ? atol(e) : 120000;
                      e = getenv("NVMTL_KEEP_SMALL_KB"); smallBytes = (e ? atol(e) : 2048) * 1024; nvmtl_sk_smallBytes = smallBytes;
                      nvmtl_sk_keepSmallMs = keepSmallMs;
                      e = getenv("NVMTL_KEEP_PARKED"); keepParked = e && e[0] == '1';
                      e = getenv("NVMTL_KEEP_PARKED_MS"); nvmtl_sk_keepParkedMs = e ? atol(e) : 600000; if (nvmtl_sk_keepParkedMs > 3600000) nvmtl_sk_keepParkedMs = 3600000;
                      e = getenv("NVMTL_KEEP_PARKED_MB"); keepParkedBytes = (uint64_t)(e ? atol(e) : 256) << 20;
                      e = getenv("NVMTL_KEEP_PARKED_MAX"); keepParkedMax = e ? atol(e) : 1024;
                      e = getenv("NVMTL_KEEP_PARK_SLACK_MS"); parkSlackMs = e ? atol(e) : 10000;
                      nvlog("surface keep: parked rule %s (NVMTL_KEEP_PARKED): entries idle past the kernel's park time + %ld ms leave the idle cap; "
                            "small ones kept up to %ld ms; parked caps %llu MB / %ld entries (NVMTL_KEEP_PARKED_MS / _MB / _MAX, NVMTL_KEEP_PARK_SLACK_MS)",
                            keepParked ? "on" : "OFF", parkSlackMs, nvmtl_sk_keepParkedMs, (unsigned long long)(keepParkedBytes >> 20), keepParkedMax);
                      // Dead entries (see the sweep) go at once outside WindowServer; NVMTL_KEEP_DEAD=0/1 overrides.
                      e = getenv("NVMTL_KEEP_DEAD"); dropDead = e ? e[0] == '1' : strcmp(getprogname(), "WindowServer") != 0;
                      e = getenv("NVMTL_KEEP_SHADOW_MS"); keepShadowMs = e ? atol(e) : 3000;
                      e = getenv("NVMTL_KEEP_SHADOW_MAX_MS"); keepShadowMaxMs = e ? atol(e) : keepViewMs; if (keepShadowMaxMs < keepShadowMs) keepShadowMaxMs = keepShadowMs;
                      if (keepShadowMaxMs > 3600000) keepShadowMaxMs = 3600000;   /* 1 h: keeps old * 2 below in range (review of 84e17be) */
                      nvlog("surface keep: a read-only plane's GPU shadow (plane start or pitch off 256 B: a full copy of the plane) is dropped "
                            "%ld ms after its last use by a command buffer, held or not (NVMTL_KEEP_SHADOW_MS, 0 = never); raised up to %ld ms while dropped "
                            "frames come back (NVMTL_KEEP_SHADOW_MAX_MS)", keepShadowMs, keepShadowMaxMs);
                      nvlog("surface keep: dead entries %s (NVMTL_KEEP_DEAD)", dropDead ? "dropped at once" : "kept to the idle rules");
                      nvlog("surface keep: idle entries kept for %ld ms, at least %ld, then up to %llu MB, at most %ld "
                            "(NVMTL_KEEP_MS / NVMTL_KEEP_IDLE / NVMTL_KEEP_IDLE_MB / NVMTL_KEEP_IDLE_MAX); drops released off the main thread",
                            keepMs, keepIdle, (unsigned long long)(keepIdleBytes >> 20), keepIdleMax);
                      e = getenv("NVMTL_KEEP_MAX_MS"); long mx = e ? atol(e) : 120000; if (mx > 120000) mx = 120000;   // hard ceiling
                      e = getenv("NVMTL_KEEP_ADAPT");
                      nvmtl_ka.base = nvmtl_ka.eff = keepMs; nvmtl_ka.ceil = MAX(keepMs, mx); nvmtl_ka.on = !(e && e[0] == '0') && nvmtl_ka.ceil > keepMs;
                      if (nvmtl_ka.on) nvlog("surface keep: idle timeout adaptive: %ld ms, raised up to %ld ms while expired surfaces come back "
                                             "(NVMTL_KEEP_ADAPT, NVMTL_KEEP_MAX_MS)", keepMs, nvmtl_ka.ceil);
                      else nvlog("surface keep: idle timeout fixed: %ld ms (NVMTL_KEEP_ADAPT=0, or NVMTL_KEEP_MAX_MS not above it)", keepMs); }
    NSMutableDictionary<NVMTLSurfKey *, NVMTLSurfKeep *> *keep = objc_getAssociatedObject(dev, &nvmtl_surface_keep_key);
    if (!keep) { keep = [NSMutableDictionary new]; objc_setAssociatedObject(dev, &nvmtl_surface_keep_key, keep, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    if (!nvmtl_sk_live) { nvmtl_sk_live = [NSCountedSet new]; nvmtl_sk_gone = [NSMutableDictionary new]; }
    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), now = t0 / 1000000ull;
    nvmtl_surface_keep_timer(dev);
    nvmtl_surface_keep_pressure_source(dev);
    if (key) nvmtl_sk_miss(keep, key);
    // The sweep walks every entry (849 us average at 600 entries, YouTube 2026-11-08). Once per NVMTL_KEEP_SWEEP_MS
    // (100 ms) is enough for 30 s idle times; a table well over the cap sweeps at once.
    nvmtl_sk_park_refresh(keepParked, parkSlackMs, now);
    const long parkRoom = nvmtl_sk_parkAfter ? keepParkedMax : 0;
    if (!press && key && now - lastSweep < (uint64_t)sweepMs && (long)keep.count < keepIdleMax + keepIdleMax / 8 + parkRoom) {
        nvmtl_sk.sweepSkips++;
        NVMTLSurfKeep *e = [NVMTLSurfKeep new]; e->_tex = t; e->_last = e->_wrap = now;
        nvmtl_sk_put(keep, key, e);
        nvmtl_sk_release_bag();
        nvmtl_sk_report(keep, now);
        return;
    }
    lastSweep = now;
    if (nvmtl_ka.on) {
        if (press) nvmtl_ka_press_reset(now);   // the pressure handler already did; again here for a direct caller
        else if (!nvmtl_ka.winStart) nvmtl_ka.winStart = now;
        else if (now - nvmtl_ka.winStart >= 10000) {
            const long old = nvmtl_ka.eff;
            // no raise inside a pressure window (60 s after a WARN / CRITICAL event; review of c53ab829 F2)
            if (now >= nvmtl_sk_capUntil && nvmtl_ka.winBack >= 4 && nvmtl_ka.winBack * 4 >= nvmtl_ka.winDrops)
                nvmtl_ka.eff = (long)MIN((uint64_t)nvmtl_ka.ceil, MAX((uint64_t)old * 2, nvmtl_ka.winNeed));
            // halved once per 10 s with no counted return and no hit only the raise kept, also for time no sweep saw (an
            // empty table has no timer sweeps, so the window that held the last such event may be evaluated late)
            else if (old > nvmtl_ka.base) {
                const uint64_t quiet = (now - MAX(nvmtl_ka.winStart, nvmtl_ka.lastAct)) / 10000;
                if (quiet) nvmtl_ka.eff = MAX(nvmtl_ka.base, old >> MIN((uint64_t)8, quiet)); }
            if (nvmtl_ka.eff > old) nvmtl_sk.kaRaise++; else if (nvmtl_ka.eff < old) nvmtl_sk.kaDecay++;
            if (nvmtl_ka.eff != old) nvlog_report("surface keep: idle timeout %ld -> %ld ms (last %llu s: %llu expired drops, %llu back within %ld ms, timeout they need %llu ms, "
                                           "%llu hits only the raise kept)", old, nvmtl_ka.eff, (unsigned long long)((now - nvmtl_ka.winStart) / 1000),
                                           nvmtl_ka.winDrops, nvmtl_ka.winBack, nvmtl_ka.ceil, nvmtl_ka.winNeed, nvmtl_ka.winSaved);
            nvmtl_ka.winStart = now; nvmtl_ka.winBack = nvmtl_ka.winDrops = nvmtl_ka.winSaved = nvmtl_ka.winNeed = 0;
        }
    }
    const long effMs = nvmtl_ka.on ? nvmtl_ka.eff : keepMs;
    NSMutableArray<NVMTLSurfKey *> *idle = [NSMutableArray new], *gone = [NSMutableArray new], *dead = [NSMutableArray new], *unshadow = [NSMutableArray new],
                                  *pressed = [NSMutableArray new], *parked = [NSMutableArray new];
    const uint64_t parkAfter = nvmtl_sk_parkAfter;   // 0: nothing counts as parked (NVMTL_KEEP_PARKED off, or no park)
    // Unused plane shadows (2026-11-23, working load: Edge 4K 10-bit video): an x420 plane starts at +64 in its surface, so
    // each read-only plane texture carries a full GPU copy of the plane (nvmtl_btsh; a 4K frame's two planes = 25 MB of
    // GTT pages, wired). The entries below that a held surface keeps alive for NVMTL_KEEP_VIEW_MS after their last wrap
    // held 70 such frames in WindowServer (1.74 GB, the whole of its 1.76 GB of idle GPU memory) while the decoder cycled
    // far fewer. A frame that comes back after the drop is imported again, and its rows are copied in as they would be
    // anyway after a new decode (the seed moved). Only entries nothing else holds a texture of (retain count 1), checked
    // once a second per table (a linear scan of the plugin's shadow list for each such entry: a few hundred entries).
    // Thrash bound: a pool whose reuse period is longer than the timeout would drop and re-import every frame (a 4K
    // pool of 72+ at 24 fps: ~600 MB/s of wired allocation churn). Every 10 s: if dropped frames came back within 10 s
    // (at least 4 and a quarter of the drops), the timeout goes past the period they showed (and at least doubles), up
    // to NVMTL_KEEP_SHADOW_MAX_MS; a window with none, and with no entry idle between the base and the raised timeout,
    // halves it back toward NVMTL_KEEP_SHADOW_MS.
    NVMTLShadowState *sst = keepShadowMs > 0 ? nvmtl_shadow_state(keep, keepShadowMs) : nil;
    const int shadowSweep = sst && now - sst->lastSweep >= 1000;
    if (shadowSweep) {
        sst->lastSweep = now;
        if (!sst->winStart) sst->winStart = now;
        if (now - sst->winStart >= 10000) {
            const long old = sst->effMs;
            if (sst->winBack >= 4 && sst->winBack * 4 >= sst->winDrops) sst->effMs = (long)MIN((uint64_t)keepShadowMaxMs, MAX((uint64_t)old * 2, sst->winNeed));
            else if (!sst->winBack && !sst->winHeld && old > keepShadowMs) sst->effMs = MAX(keepShadowMs, old / 2);
            if (sst->effMs != old) nvlog("surface keep: unused-plane-shadow timeout %ld -> %ld ms (last 10 s: %llu dropped, %llu back within 10 s, "
                                         "longest reuse seen %llu ms, %llu kept only by the raise)", old, sst->effMs, sst->winDrops, sst->winBack, sst->winNeed, sst->winHeld);
            sst->winStart = now; sst->winDrops = sst->winBack = sst->winNeed = sst->winHeld = 0;
        }
    }
    const long shadowMs = sst ? sst->effMs : 0;
    // Each kept backing holds one retain on its surface (nvmtlNewSurfaceTexture). A surface can have several entries: one
    // per plane (two-plane video, 420v/x420: plane 0 and plane 1 are separate keys) or one per key variant (other-key
    // misses). Counted against "retain count > 1", those entries saw each other's retains as an outside holder and
    // refreshed each other forever: WindowServer kept every Aerial wallpaper frame it ever composited (4K 10-bit
    // two-plane, ~18 BOs / ~330 MB per clip, never released; the surfaces themselves stayed alive, which is the decoder
    // service's growing "unmapped" footprint). So the retains our own entries hold are counted first, without retaining
    // (a CFBag with NULL callbacks), and only retains beyond them mean the surface is held elsewhere.
    CFMutableBagRef own = CFBagCreateMutable(NULL, 0, NULL);
    [keep enumerateKeysAndObjectsUsingBlock:^(NVMTLSurfKey *k, NVMTLSurfKeep *e, BOOL *stop) {
        (void)k; (void)stop; __unsafe_unretained NVMTLTexture *b = e->_tex;
        if (b->_surf && b->_surfOwned) CFBagAddValue(own, b->_surf); }];
    [keep enumerateKeysAndObjectsUsingBlock:^(NVMTLSurfKey *k, NVMTLSurfKeep *e, BOOL *stop) {
        (void)stop; __unsafe_unretained NVMTLTexture *b = e->_tex;   // no extra retain: the retain count below must see only real holders
        if (shadowSweep && b->_hostRO && CFGetRetainCount((__bridge CFTypeRef)b) == 1) {
            uint64_t sb = 0; const long long ims = nvmtl_vk_image_btsh_watched_idle_ms(&b->_i, &sb);
            if (ims >= shadowMs) { nvmtl_sk.shadowDrops++; nvmtl_sk.shadowBytes += sb; sst->winDrops++; [unshadow addObject:k]; return; }
            if (ims >= keepShadowMs) sst->winHeld++;   // idle past the base timeout, kept by a raised one
        }
        // Held elsewhere (WindowServer layer contents): in use now, so its idle time starts when it is released. Without
        // this, a surface on screen for > NVMTL_KEEP_MS without a new wrap expired at the first sweep after its release.
        if (b->_surf && CFGetRetainCount(b->_surf) > MAX((CFIndex)1, CFBagGetCountOfValue(own, b->_surf))) {
            if (e->_last != now) { e->_last = now; nvmtl_sk.heldRefresh++; } return; }
        // A live wrapper (the backing itself handed out, or a view of it: views hold their parent) is in use too.
        // WindowServer keeps its MTLTexture for a surface across frames without wrapping it again or holding the
        // IOSurface: 2026-11-08 boot, ~1500 expired misses per 30 s, half back within 250 ms of the drop. Only for
        // NVMTL_KEEP_VIEW_MS (60 s) after the last wrap, so a reference that never goes cannot pin a surface forever.
        if (b->_surf && b->_hostOn && CFGetRetainCount((__bridge CFTypeRef)b) > 1 && now - e->_wrap < (uint64_t)keepViewMs) {
            if (e->_last != now) { e->_last = now; nvmtl_sk.heldRefresh++; nvmtl_sk.viewRefresh++; } return; }
        // In use by this process through another IOSurfaceRef or a mach port, or by the window server (use count).
        // IOSurfaceLookupFromMachPort returns a new IOSurfaceRef on every lookup, so the retain count above misses a
        // surface the caller keeps as a port and looks up per use (Chrome's GPU process: GpuMemoryBuffer handles).
        // IOSurfaceIsInUse sees that (a port or a second object in this process, or a non-zero use count), costs ~4 ns
        // (no kernel call) and does not see other processes' references, so WindowServer does not hold every client
        // surface through it (docs/890M-TRACE.md part 31). Same NVMTL_KEEP_VIEW_MS bound after the last wrap as above.
        if (b->_surf && b->_hostOn && IOSurfaceIsInUse(b->_surf) && now - e->_wrap < (uint64_t)keepViewMs) {
            if (e->_last != now) { e->_last = now; nvmtl_sk.heldRefresh++; nvmtl_sk.useRefresh++; } return; }
        // Dead: nothing in this process holds the surface but this entry (retain 1, IOSurfaceIsInUse 0: no port, no
        // second object, no use count) and nothing holds the texture (no wrapper). It cannot come back here except as a
        // new lookup, so keeping it only holds pinned pages. Chrome's GPU process in a maximised window makes ~10-19 new
        // 3392x1536 surfaces/s and releases them; the idle cap then held ~1 GB of them pinned (docs/890M-TRACE.md part 32).
        // Not in WindowServer: it gets client surfaces per frame without keeping them, and they do come back.
        if (dropDead && b->_surf && CFGetRetainCount((__bridge CFTypeRef)b) == 1) {
            nvmtl_sk.deadDrops++; nvmtl_sk.deadBytes += nvmtl_sk_bytes(b); [dead addObject:k]; return; }
        // Small surfaces (Electron / CoreAnimation tiles, <= NVMTL_KEEP_SMALL_KB) stay NVMTL_KEEP_SMALL_MS (120 s): on
        // 2026-11-08 1472x256 / 768x64 / 320x64 tiles came back 40-200 ms after a drop at ~28 s idle (CPU-THERMALS.md).
        const BOOL small = (long)nvmtl_sk_bytes(b) <= smallBytes;
        const uint64_t idleFor = now - e->_last;
        const BOOL isParked = parkAfter && b->_surf && b->_hostOn && idleFor >= parkAfter;   // WS-CPU 9.10
        long tmo = small ? MAX(effMs, keepSmallMs) : effMs;
        if (isParked && small) tmo = MAX(tmo, nvmtl_sk_keepParkedMs);
        if (b->_surf && b->_hostOn && idleFor < (uint64_t)tmo) {
            // F1: under memory pressure an idle entry goes now (WARN: idle >= 5 s; CRITICAL: any idle one), but only one
            // that nothing else holds: retain count 1 on the texture = no live wrapper or view, and no command buffer in
            // flight (each retains its resources until it completes), so the BO cannot go under a CS or a present.
            // Everything above this rule (held, live wrapper, in use, dead, shadow) is untouched.
            if (press && CFGetRetainCount((__bridge CFTypeRef)b) == 1 && (press >= 2 || now - e->_last >= 5000)) { [pressed addObject:k]; return; }
            [(isParked ? parked : idle) addObject:k]; return; }
        [gone addObject:k];
    }];
    CFRelease(own);
    for (NVMTLSurfKey *k in dead) nvmtl_sk_drop(keep, k, NVMTL_GONE_DEAD);
    if (pressed.count) {   // memory counted once per surface (planes / keys of one surface share its memory)
        CFMutableSetRef seen = CFSetCreateMutable(NULL, 0, NULL); uint64_t pb = 0;
        for (NVMTLSurfKey *k in pressed) { NVMTLTexture *b = keep[k]->_tex;
            if (b->_surf && !CFSetContainsValue(seen, b->_surf)) { CFSetAddValue(seen, b->_surf); pb += nvmtl_sk_bytes(b); } }
        CFRelease(seen);
        for (NVMTLSurfKey *k in pressed) nvmtl_sk_drop(keep, k, NVMTL_GONE_PRESSURE);
        nvmtl_sk.pressDrops += pressed.count; nvmtl_sk.pressBytes += pb; nvmtl_sk_pressFreed = pb; nvmtl_sk_pressN = pressed.count;
    }
    for (NVMTLSurfKey *k in unshadow) nvmtl_sk_drop(keep, k, NVMTL_GONE_SHADOW);
    for (NVMTLSurfKey *k in gone) {
        NVMTLTexture *b = keep[k]->_tex;
        nvmtl_sk_drop(keep, k, (b->_surf && b->_hostOn) ? NVMTL_GONE_EXPIRED : NVMTL_GONE_UNHELD);
    }
    const uint64_t drops0 = nvmtl_sk.drops;
    uint64_t idleBytes = 0;
    for (NVMTLSurfKey *k in idle) idleBytes += nvmtl_sk_bytes(keep[k]->_tex);
    const uint64_t capB = nvmtl_sk_cap_now(now);   // NVMTL_KEEP_IDLE_MB, or its pressure value for 60 s after an event
    NSUInteger capFrom = 0;
    if ((long)idle.count > keepIdle && ((long)idle.count > keepIdleMax || idleBytes > capB)) {
        // Drop order. Large surfaces (> NVMTL_KEEP_SMALL_KB) go before small tiles: plain LRU dropped tiles idle ~28 s (back
        // in 40-200 ms) while the byte cap was full of 20 MB display-size surfaces, and re-importing a tile costs as much
        // fixed overhead as a big one. Small tiles among themselves: idle age x bytes, costliest first.
        // Large surfaces among themselves: bytes first, then the most recently idle first (MRU). A browser compositor
        // cycles a pool larger than the cap: Chrome's GPU process on 2026-11-09, ~65 window-size 2816x1472 surfaces in
        // turn while a video plays, idle 3-4 s each at the drop and back < 1 s. Oldest-first dropped exactly the next one
        // to come back: 0 hits, ~14 re-imports/s, ~56k page records/s made and freed in NMXGPU. Dropping the newest idle
        // keeps a fixed part of the cycle resident, so only the overflow re-imports. A large surface that is really gone
        // still leaves at NVMTL_KEEP_MS.
        [idle sortUsingComparator:^NSComparisonResult(NVMTLSurfKey *a, NVMTLSurfKey *b) {
            const uint64_t ba = nvmtl_sk_bytes(keep[a]->_tex), bb = nvmtl_sk_bytes(keep[b]->_tex);
            const int la = (long)ba > smallBytes, lb = (long)bb > smallBytes;
            if (la != lb) return la ? NSOrderedAscending : NSOrderedDescending;
            if (la) {
                if (ba != bb) return ba > bb ? NSOrderedAscending : NSOrderedDescending;
                const uint64_t xa = keep[a]->_last, xb = keep[b]->_last;    // newest idle (largest _last) first
                return xa > xb ? NSOrderedAscending : xa < xb ? NSOrderedDescending : NSOrderedSame;
            }
            const double ca = (double)(now - keep[a]->_last + 1) * (double)(ba + 65536),
                         cb = (double)(now - keep[b]->_last + 1) * (double)(bb + 65536);
            return ca > cb ? NSOrderedAscending : ca < cb ? NSOrderedDescending : NSOrderedSame; }];
        NSUInteger i = 0, n = idle.count;   // costliest first, until the bytes fit (never below keepIdle)
        while (n - i > (NSUInteger)keepIdle && idleBytes > capB) {
            idleBytes -= MIN(idleBytes, (uint64_t)nvmtl_sk_bytes(keep[idle[i]]->_tex));
            nvmtl_sk_drop(keep, idle[i], NVMTL_GONE_CAP); nvmtl_sk.capByteDrops++; i++;
        }
        // Count cap (NVMTL_KEEP_IDLE_MAX) with the bytes under the cap: every drop frees one slot, whatever its size, so
        // drop small tiles first, least recently used first, and large surfaces (newest idle first, as above) only when
        // no small tile is left. The byte order above dropped large surfaces first for the count too: on the 2026-12-04
        // 16:36 boot a burst of ~1700 new small surfaces filled the 2048 slots (idle 120-500 MB, byte cap 1024 MB), and
        // each sweep dropped Chromium's 2048x1472 / 640x1728 compositor surfaces instead (~2000 idle-cap drops per 30 s,
        // ~80 % back < 250 ms): ~56k NMXGPU page records/s made and freed, WindowServer 40-61 % CPU.
        if (n - i > (NSUInteger)keepIdle && (long)(n - i) > keepIdleMax) {
            const NSRange r = NSMakeRange(i, n - i);
            NSArray<NVMTLSurfKey *> *rest = [[idle subarrayWithRange:r] sortedArrayUsingComparator:^NSComparisonResult(NVMTLSurfKey *a, NVMTLSurfKey *b) {
                const int la = (long)nvmtl_sk_bytes(keep[a]->_tex) > smallBytes, lb = (long)nvmtl_sk_bytes(keep[b]->_tex) > smallBytes;
                if (la != lb) return la ? NSOrderedDescending : NSOrderedAscending;   // small tiles first
                const uint64_t xa = keep[a]->_last, xb = keep[b]->_last;
                if (la) return xa > xb ? NSOrderedAscending : xa < xb ? NSOrderedDescending : NSOrderedSame;   // large: newest idle first
                return xa < xb ? NSOrderedAscending : xa > xb ? NSOrderedDescending : NSOrderedSame; }];      // small: oldest first
            [idle replaceObjectsInRange:r withObjectsFromArray:rest];
            while (n - i > (NSUInteger)keepIdle && (long)(n - i) > keepIdleMax) {
                const uint64_t eb = nvmtl_sk_bytes(keep[idle[i]]->_tex);
                if ((long)eb > smallBytes) nvmtl_sk.capCountLarge++;
                idleBytes -= MIN(idleBytes, eb);
                nvmtl_sk_drop(keep, idle[i], NVMTL_GONE_CAP); nvmtl_sk.capCountDrops++; i++;
            }
        }
        capFrom = i;
    }
    // WS-CPU 9.10: parked entries, own caps (surface memory the keep's retain holds, and entry count), oldest first
    if (parked.count) {
        uint64_t pb = 0;
        for (NVMTLSurfKey *k in parked) pb += nvmtl_sk_bytes(keep[k]->_tex);
        if ((long)parked.count > keepParkedMax || pb > keepParkedBytes) {
            [parked sortUsingComparator:^NSComparisonResult(NVMTLSurfKey *a, NVMTLSurfKey *b) {
                const uint64_t xa = keep[a]->_last, xb = keep[b]->_last;   // oldest (smallest _last) first
                return xa < xb ? NSOrderedAscending : xa > xb ? NSOrderedDescending : NSOrderedSame; }];
            NSUInteger i = 0, n = parked.count;
            while (i < n && ((long)(n - i) > keepParkedMax || pb > keepParkedBytes)) {
                pb -= MIN(pb, (uint64_t)nvmtl_sk_bytes(keep[parked[i]]->_tex));
                nvmtl_sk_drop(keep, parked[i], NVMTL_GONE_CAP); nvmtl_sk.pkCapDrops++; i++;
            }
            nvmtl_sk.pkN = n - i;
        } else nvmtl_sk.pkN = parked.count;
        nvmtl_sk.pkBytes = pb;
    } else { nvmtl_sk.pkN = 0; nvmtl_sk.pkBytes = 0; }
    // F2: what stays idle, per distinct surface, by age (read-only; the rules above do not use it). Only in the last 5 s
    // before a 30 s report is due (the sweep runs on WindowServer's main thread under the device lock); the 5 s timer
    // sweeps the table in that window whenever it has entries, so the report always has a recent value.
    if (!nvmtl_sk.lastLogMs || now - nvmtl_sk.lastLogMs >= 25000) {
        CFMutableSetRef seen = CFSetCreateMutable(NULL, 0, NULL); uint64_t sb = 0, age[5] = { 0 }, ns = 0;
        for (NSUInteger j = capFrom; j < idle.count; j++) { NVMTLSurfKeep *e = keep[idle[j]]; NVMTLTexture *b = e->_tex;
            if (!b->_surf || CFSetContainsValue(seen, b->_surf)) continue;
            CFSetAddValue(seen, b->_surf); ns++;
            const uint64_t by = nvmtl_sk_bytes(b), a = now - e->_last; sb += by;
            age[a < 5000 ? 0 : a < 15000 ? 1 : a < 30000 ? 2 : a < 120000 ? 3 : 4] += by; }
        CFRelease(seen);
        nvmtl_sk.idleSurfaces = ns; nvmtl_sk.idleSurfBytes = sb; memcpy(nvmtl_sk.idleAgeBytes, age, sizeof age);
    }
    // large idle entries past the base timeout that survived the cap: what only the raise keeps (review of c53ab829 F4)
    uint64_t beyondBytes = 0;
    for (NSUInteger j = capFrom; j < idle.count; j++) { NVMTLSurfKeep *e = keep[idle[j]]; if (!e) continue;
        const uint64_t by = nvmtl_sk_bytes(e->_tex);
        if ((long)by > smallBytes && now - e->_last >= (uint64_t)keepMs) beyondBytes += by; }
    nvmtl_sk.idleBytes = idleBytes; nvmtl_sk.kaBeyondBytes = beyondBytes;
    if (nvmtl_sk.drops - drops0 > nvmtl_sk.maxSweepDrops) nvmtl_sk.maxSweepDrops = nvmtl_sk.drops - drops0;
    if (key) {
        NVMTLSurfKeep *e = [NVMTLSurfKeep new]; e->_tex = t; e->_last = e->_wrap = now;
        nvmtl_sk_put(keep, key, e);
    }
    nvmtl_sk_release_bag();
    const uint64_t dt = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0;
    nvmtl_sk.sweeps++; nvmtl_sk.sweepNsSum += dt; if (dt > nvmtl_sk.sweepNsMax) nvmtl_sk.sweepNsMax = dt;
    nvmtl_sk_report(keep, now);
}
// 2026-11-22: the sweep above ran only when a new wrapper was inserted (a keep miss). With the display asleep or a static
// desktop nothing is inserted, so entries past NVMTL_KEEP_MS were never dropped: WindowServer kept 79 entries for
// 10+ minutes after the display slept (the surfaces' memory stays allocated while a backing holds it, and their GPU
// shadows stay in GTT: 810 MB gtt_resident with the screen off). A timer now sweeps every NVMTL_KEEP_TIMER_MS (5000,
// 0 = off) while the table has entries, under the same @synchronized(device) as the insert path; drops are released
// off this queue as before. Started by the first insert; it stops itself when the table is empty and the next insert
// starts it again.
// One timer per device (an associated object, tested and set under @synchronized(device) like the table): with one
// static timer a second device in the process got none while the first table had entries (review of 7ceff16).
// The handler holds the device strongly only for one sweep; if that is the last reference the device is released on
// this utility queue (dealloc is queue-agnostic).
static char nvmtl_surface_keep_timer_key;
static dispatch_queue_t nvmtl_sk_sweep_q(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("nvmtl.surface-keep.sweep", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return q;
}
// Roadmap 4 F1 (2026-11-27): memory-pressure eviction. The keep is a cache of pinned imports: under the daily load
// WindowServer holds 0.6-1 GB of idle surfaces in it (wired, so the compressor cannot take them; a large idle entry
// leaves at NVMTL_KEEP_MS 30 s, before the kernel's 60 s park would unwire it). At the normal pressure level nothing
// here changes. On a WARN event the sweep drops idle entries (the timed idle rule only) idle >= 5 s and the idle byte
// cap halves for 60 s; on CRITICAL every idle entry goes and the cap is 128 MB for 60 s. Each window restarts at the
// next event; NORMAL does not shorten it (no oscillation). Only entries nothing else holds are dropped (see the sweep),
// released off this queue's caller like every drop, so the BO is freed only when its last reference goes: no page
// table work, no window for a late GPU access (unlike parking it). One log line per WARN / CRITICAL event.
// NVMTL_KEEP_PRESSURE=0: no source (the 1.x behaviour). One source per device, created with the device's first keep
// entry, held by the device like its timer; the handler holds the device only for one sweep.
static char nvmtl_surface_keep_press_key;
// Fills msg with the event's log line (returns 1) for the caller to log after it leaves @synchronized(device).
static int nvmtl_surface_keep_pressure(id d, unsigned long ev, char *msg, size_t msgLen) {
    const int lvl = (ev & DISPATCH_MEMORYPRESSURE_CRITICAL) ? 2 : (ev & DISPATCH_MEMORYPRESSURE_WARN) ? 1 : 0;
    pthread_mutex_lock(&g_sk_lock);
    if (!lvl) { nvmtl_sk.pressNormal++; pthread_mutex_unlock(&g_sk_lock); return 0; }
    const uint64_t now = nvmtl_keep_now_ms(), before = nvmtl_sk_cap_now(now);
    if (lvl == 2) nvmtl_sk.pressCrit++; else nvmtl_sk.pressWarn++;
    nvmtl_sk_capPress = lvl == 2 ? MIN(nvmtl_sk_capBase, 128ull << 20) : nvmtl_sk_capBase / 2;
    if (lvl == 1 && now < nvmtl_sk_capUntil && before < nvmtl_sk_capPress) nvmtl_sk_capPress = before;   // a WARN inside a CRITICAL window keeps the lower cap
    nvmtl_sk_capUntil = now + 60000;
    nvmtl_ka_press_reset(now);
    nvmtl_sk_pressFreed = nvmtl_sk_pressN = 0;
    NSMutableDictionary *keep = objc_getAssociatedObject(d, &nvmtl_surface_keep_key);
    const unsigned long n0 = keep.count;
    if (n0) nvmtl_surface_keep_locked(d, nil, nil, lvl);
    snprintf(msg, msgLen, "surface keep: memory pressure %s: dropped %llu idle entries (%llu MB, counted per surface) of %lu; idle cap %llu -> %llu MB for 60 s",
             lvl == 2 ? "CRITICAL" : "WARN", nvmtl_sk_pressN, nvmtl_sk_pressFreed >> 20, n0,
             (unsigned long long)(before >> 20), (unsigned long long)(nvmtl_sk_cap_now(now) >> 20));
    pthread_mutex_unlock(&g_sk_lock);
    return 1;
}
#if !NVMTL_RELEASE
// tests/keeppress_test.m: runs the pressure handler exactly as the dispatch source does (same queue, same lock), so the
// rules can be checked in one process without putting the whole machine under memory pressure. Not in release builds.
__attribute__((visibility("default"))) void nvmtl_test_keep_pressure(id dev, unsigned long ev) {
    dispatch_sync(nvmtl_sk_sweep_q(), ^{ char m[256]; int lg; @synchronized (dev) { lg = nvmtl_surface_keep_pressure(dev, ev, m, sizeof m); }
                                         if (lg) nvlog_report("%s", m); });
}
#endif
static void nvmtl_surface_keep_pressure_source(id dev) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_KEEP_PRESSURE"); on = !(e && e[0] == '0'); }
    if (!on || objc_getAssociatedObject(dev, &nvmtl_surface_keep_press_key)) return;
    __weak id wdev = dev;
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                                                 DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
                                                 nvmtl_sk_sweep_q());
    if (!s) return;
    __weak dispatch_source_t ws = s;
    dispatch_source_set_event_handler(s, ^{
        dispatch_source_t me = ws;
        id d = wdev;
        if (!d) { if (me) dispatch_source_cancel(me); return; }
        const unsigned long ev = me ? dispatch_source_get_data(me) : 0;
        char m[256]; int lg;
        @synchronized (d) { lg = nvmtl_surface_keep_pressure(d, ev, m, sizeof m); }   // the insert path and the timer hold this lock too
        if (lg) nvlog_report("%s", m);   // logged after the device lock is dropped
    });
    objc_setAssociatedObject(dev, &nvmtl_surface_keep_press_key, s, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_resume(s);
}
static void nvmtl_surface_keep_timer(id dev) {
    static long periodMs = -1;
    if (periodMs < 0) { const char *e = getenv("NVMTL_KEEP_TIMER_MS"); periodMs = e ? atol(e) : 5000; }
    if (periodMs <= 0 || objc_getAssociatedObject(dev, &nvmtl_surface_keep_timer_key)) return;
    dispatch_queue_t q = nvmtl_sk_sweep_q();
    __weak id wdev = dev;
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(s, dispatch_time(DISPATCH_TIME_NOW, (int64_t)periodMs * NSEC_PER_MSEC), (uint64_t)periodMs * NSEC_PER_MSEC,
                              (uint64_t)periodMs * NSEC_PER_MSEC / 2);   // wide leeway: coalesced with other wakeups
    __weak dispatch_source_t ws = s;
    dispatch_source_set_event_handler(s, ^{
        dispatch_source_t me = ws;
        id d = wdev;
        if (!d) { if (me) dispatch_source_cancel(me); return; }   // the device is gone, and its timer with it
        @synchronized (d) {   // the insert path tests and sets the timer under this lock too
            NSMutableDictionary *keep = objc_getAssociatedObject(d, &nvmtl_surface_keep_key);
            if (keep.count) nvmtl_surface_keep(d, nil, nil);
            if (!keep.count) { if (me) dispatch_source_cancel(me); objc_setAssociatedObject(d, &nvmtl_surface_keep_timer_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        }
    });
    objc_setAssociatedObject(dev, &nvmtl_surface_keep_timer_key, s, OBJC_ASSOCIATION_RETAIN_NONATOMIC);   // the device keeps its timer alive
    dispatch_resume(s);
}
// Whether a shader can write this surface texture: a storage image, or one nvmtl_storage_view_for (NVMTLObjects.m) can
// write through an optimal-tiled storage twin. Same eligibility as that function, so Core Image sees what will work.
static BOOL nvmtl_surface_can_shader_write(NVMTLTexture *t) {
    if (t->_stex) return YES;
    nvk_image *im = [t nvi];
    if (t->_parent || !im || !im->img || !im->w || !im->h || (im->mips ? im->mips : 1) > 1 || (im->layers ? im->layers : 1) > 1
        || im->mtl_type != 2 || (im->samples ? im->samples : 1) > 1 || im->bw > 1) return NO;
    return nvmtl_vk_format_is_storage(im->fmt) != 0;
}
// A CAMetalLayer drawable with framebufferOnly=NO is, on real Metal, usable as a render target AND a compute/Core Image
// destination. QuartzCore hands this driver a descriptor whose usage is only ShaderRead for it, so Core Image refuses the
// texture ("texture usage must include MTLTextureUsageShaderWrite") and Photo Booth's preview stays black (upstream #433,
// #471). WindowServer keeps the usage it asked for: it wraps hundreds of surfaces a second, none of them Core Image
// targets. Unknown (0) is never narrowed to read/render-only: that would also forbid the storage twin ImageIO's linear
// RGBA16Unorm outputs are written through.
static NSUInteger nvmtl_surface_usage(NSUInteger usage, BOOL fbo, BOOL writable) {
    if (usage == MTLTextureUsageUnknown && !writable) return usage;
    static int ws = -1;
    if (ws < 0) { const char *me = getprogname(), *e = getenv("NVMTL_SURF_WIDEN");
                  ws = (me && !strcmp(me, "WindowServer")) || (e && e[0] == '0'); }   // NVMTL_SURF_WIDEN=0: old usage
    if (!fbo && !ws) {
        usage |= MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        if (writable) usage |= MTLTextureUsageShaderWrite;
    }
    return usage;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)surf plane:(NSUInteger)plane {
    @synchronized(self) {
        NSMapTable *cache = objc_getAssociatedObject(self, &nvmtl_surface_cache_key);
        if (!cache) { cache = [NSMapTable strongToWeakObjectsMapTable];
            objc_setAssociatedObject(self, &nvmtl_surface_cache_key, cache, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        return [self nvmtlNewSurfaceTexture:d surface:surf plane:plane cache:cache];
    }
}
- (id<MTLTexture>)nvmtlNewSurfaceTexture:(MTLTextureDescriptor *)d surface:(IOSurfaceRef)surf plane:(NSUInteger)plane cache:(NSMapTable *)cache {
    if (nvmtl_vk_init()) return nil;
    size_t w = d.width, h = d.height;
    if (!w || !h || w > UINT32_MAX || h > UINT32_MAX) return nil;
    if (surf && plane >= MAX((size_t)1, IOSurfaceGetPlaneCount(surf))) return nil;
    NVMTLTexture *t = [NVMTLTexture new];
    t->_ropt = (MTLResourceOptions)d.cpuCacheMode | ((MTLResourceOptions)d.hazardTrackingMode << MTLResourceHazardTrackingModeShift)
             | ((MTLResourceOptions)d.storageMode << MTLResourceStorageModeShift);
    t->_fbo = nvmtl_desc_fbo(d); t->_drawable = nvmtl_desc_drawable(d);
    uint32_t vkf = 0, bpp = 0; int a8 = 0;
    if (nvmtl_pixfmt(d.pixelFormat, &vkf, &bpp, &a8)) return nil;
    int wantStex = (d.usage & MTLTextureUsageShaderWrite) != 0;
    NVMTLSurfKey *key = surf ? nvmtl_surf_key((uint32_t)IOSurfaceGetID(surf), (uint32_t)plane, w, h, (uint64_t)d.pixelFormat,
                                            (uint64_t)t->_ropt, (uint64_t)t->_fbo, (uint64_t)t->_drawable) : nil;
    NVMTLTexture *backing = key ? [cache objectForKey:key] : nil;
    // Failed BAR imports use a private image. Repeated wrappers of the same
    // surface must share that image, just as successful family imports do,
    // whether a wrapper reads it or writes it (the image is made writable).
    // Weak entries do not pin the image after the application's last wrapper.
    const int rw = d.usage == MTLTextureUsageUnknown || (d.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite)) != 0;
    // a read-only plane import never copies its rows back: a wrapper that may write gets its own (it replaces the entry)
    if (backing && backing->_hostRO && rw) backing = nil;
    if (backing && !backing->_vramOn) {
        NVMTLTexture *alias = (NVMTLTexture *)[backing newTextureViewWithPixelFormat:d.pixelFormat];
        if (alias) {
            nvmtl_surface_touch(self, key);
            { static unsigned long long hits; if (++hits <= 4 || hits % 20000 == 0) nvlog("surface keep: hit #%llu (surface %u, %s)", hits,
                  (unsigned)IOSurfaceGetID(surf), backing->_hostOn ? "own pages" : "private image"); }
            alias->_viewParent = nil; alias->_usage = backing->_hostRO ? d.usage : nvmtl_surface_usage(d.usage, t->_fbo, nvmtl_surface_can_shader_write(alias)); alias->_ropt = t->_ropt; alias->_fbo = t->_fbo; alias->_drawable = t->_drawable;
            nvmtl_texture_desc_swizzle(alias, d);
            return alias;
        }
    }
    if (nvmtl_surface_image_create(t, surf, plane, (uint32_t)w, (uint32_t)h, vkf, bpp, a8, wantStex, rw)) {
        nvlog("newTextureWithDescriptor:iosurface:plane: image create FAILED (%zux%zu)", w, h); return nil; }
    t->_q = nvmtl_device_queue();
    t->_surf = surf; if (surf) { CFRetain(surf); t->_surfOwned = YES; }
    t->_plane = plane;
    t->_fmt = d.pixelFormat;
    t->_stex = t->_i.storage != 0;
    t->_usage = t->_hostRO ? d.usage : nvmtl_surface_usage(d.usage, t->_fbo, nvmtl_surface_can_shader_write(t));
    nvmtl_texture_desc_swizzle(t, d);
    if (key && !t->_vramOn) [cache setObject:t forKey:key];   // host-backed ones too: one image per surface
    { static int keepOff = -1; if (keepOff < 0) { const char *e = getenv("NVMTL_KEEP_OFF"); keepOff = e && e[0] == '1'; }
      if (key && !t->_vramOn && !keepOff) nvmtl_surface_keep(self, key, t); }   // NVMTL_KEEP_OFF=1: weak cache only
    nvlog("newTextureWithDescriptor:iosurface:%p plane:%lu -> %p (%zux%zu fmt %lu)",
          (void *)surf, (unsigned long)plane, (__bridge void *)t, w, h, (unsigned long)d.pixelFormat);
    return t; }

- (id<MTLLibrary>)nvmtlNewLibraryWithSPIRV:(NSDictionary<NSString *, NSData *> *)fns {
    NVMTLLibrary *lib = [NVMTLLibrary new]; lib->_fns = fns;
    nvlog("library from SPIR-V: %lu functions", (unsigned long)fns.count); return lib; }

static id nvmtl_fail(NSError **err, NSString *why) {
    nvlog("%s", why ? why.UTF8String : "(no reason given)");
    if (err) *err = [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorCompileFailure
                                    userInfo:@{ NSLocalizedDescriptionKey: why ?: @"failed" }];
    return nil;
}

- (id<MTLLibrary>)nvmtlAppleTwinOf:(NVMTLLibrary *)lib {
    if (![lib isKindOfClass:[NVMTLLibrary class]]) return nil;
    @synchronized (lib) { return [self nvmtlAppleTwinOfLocked:lib]; }
}
- (id<MTLLibrary>)nvmtlAppleTwinOfLocked:(NVMTLLibrary *)lib {
    if (lib->_twinTried) return lib->_appleTwin;
    lib->_twinTried = YES;
    static NSMapTable *twinByKey, *twinByFile; static dispatch_once_t twinOnce;
    dispatch_once(&twinOnce, ^{ twinByKey = [NSMapTable strongToWeakObjectsMapTable]; twinByFile = [NSMapTable strongToWeakObjectsMapTable]; });
    NSData *libKey = objc_getAssociatedObject(lib, &gNVMTLLibKeyAssoc), *ckey = getenv("NVMTL_NO_TWINMEMO") ? nil : libKey;
    if (ckey) {
        id t; @synchronized (twinByKey) { t = [twinByKey objectForKey:ckey]; }
        if (t) { lib->_appleTwin = t; nvlog("apple twin: shared by content key -> %s", object_getClassName(t)); return t; }
    }
    NSArray *file = getenv("NVMTL_NO_TWINURL") ? nil : objc_getAssociatedObject(lib, &gNVMTLLibFileAssoc);
    if (file.count == 2 && libKey && [file[1] length] == sizeof(struct stat)) {
        NSString *fp = file[0]; NSData *then = file[1]; struct stat now; char rp[PATH_MAX];
        Class ub = class_getSuperclass(object_getClass(self));
        NSString *byPath = [@"p:" stringByAppendingString:realpath(fp.fileSystemRepresentation, rp) ? @(rp) : fp];
        NSString *byIno = [NSString stringWithFormat:@"i:%llu:%llu", (unsigned long long)((const struct stat *)then.bytes)->st_dev,
                           (unsigned long long)((const struct stat *)then.bytes)->st_ino];
        id live = nil; NSData *liveKey = nil;
        if (!getenv("NVMTL_TWINURL_NOGUARD_TEST")) @synchronized (twinByKey) {
            for (NSString *k in @[byPath, byIno]) { id t = [twinByFile objectForKey:k]; NSData *tk = t ? objc_getAssociatedObject(t, &gNVMTLLibKeyAssoc) : nil;
                if (t && ![tk isEqual:libKey]) { live = t; liveKey = tk; break; } } }
        if (stat(fp.fileSystemRepresentation, &now) != 0 || !nvmtl_stat_same(then.bytes, &now))
            nvlog("apple twin: %s changed since it was indexed - building from the bytes instead", fp.UTF8String);
        else if (live)
            nvlog("apple twin: a live Apple library of %s holds other content (Apple's file cache would serve it) - building from the bytes instead", fp.UTF8String);
        else if (ub && class_respondsToSelector(ub, @selector(newLibraryWithURL:error:))) {
            struct objc_super usup = { self, ub }; NSError *ue = nil;
            id apple = ((id (*)(struct objc_super *, SEL, NSURL *, NSError **))objc_msgSendSuper)(
                           &usup, @selector(newLibraryWithURL:error:), [NSURL fileURLWithPath:fp], &ue);
            if (apple) {
                lib->_appleTwin = apple;
                objc_setAssociatedObject(apple, &gNVMTLLibKeyAssoc, libKey, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                @synchronized (twinByKey) { if (ckey) [twinByKey setObject:apple forKey:ckey];
                                            [twinByFile setObject:apple forKey:byPath]; [twinByFile setObject:apple forKey:byIno]; }
                nvlog("apple twin: %s via its file (no container copy or hash) -> %s", fp.lastPathComponent.UTF8String, object_getClassName(apple));
                return apple; }
            nvlog("apple twin: super refused the file %s: %s - building from the bytes instead", fp.UTF8String,
                  [ue localizedDescription].UTF8String ?: "(no reason given)");
        }
    }
    NSData *raw = lib->_raw;
    if (!raw.length && lib->_rawPath.length)
        raw = [NSData dataWithContentsOfFile:lib->_rawPath options:NSDataReadingMappedIfSafe error:NULL];
    if (!raw.length) { nvlog("apple twin: this library kept no container bytes%s - cannot build one",
                             lib->_rawPath.length ? " and its file could not be re-read" : ""); return nil; }
    Class base = class_getSuperclass(object_getClass(self));
    if (!base || !class_respondsToSelector(base, @selector(newLibraryWithData:error:))) {
        nvlog("apple twin: base class %s has no newLibraryWithData:error: - nothing to build from",
              base ? class_getName(base) : "(none)");
        return nil; }
    dispatch_block_t keep = ^{ (void)raw; };
    dispatch_data_t dd = dispatch_data_create(raw.bytes, raw.length,
                                              dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                                              getenv("NVMTL_NO_NOCOPY") ? DISPATCH_DATA_DESTRUCTOR_DEFAULT : keep);
    struct objc_super sup = { self, base };
    NSError *e = nil;
    id apple = ((id (*)(struct objc_super *, SEL, dispatch_data_t, NSError **))objc_msgSendSuper)(
                   &sup, @selector(newLibraryWithData:error:), dd, &e);
    if (!apple) {
        nvlog("apple twin: super refused the %lu B container: %s", (unsigned long)raw.length,
              [e localizedDescription].UTF8String ?: "(no reason given)");
        return nil; }
    lib->_appleTwin = apple;
    if (ckey) @synchronized (twinByKey) { [twinByKey setObject:apple forKey:ckey]; }
    nvlog("apple twin: %lu B container -> %s", (unsigned long)raw.length, object_getClassName(apple));
    return apple; }

static NSString *nvmtl_link_dump_dir(void);
static void nvmtl_stitch_dump(const char *what, NSString *dag, NSArray *fns, id apple, id<MTLLibrary> mine) {
    NSString *dir = nvmtl_link_dump_dir();
    if (!dir) return;
    static _Atomic int seq; int n = ++seq;
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray *names = mine ? [mine.functionNames sortedArrayUsingSelector:@selector(compare:)] : nil;
    NSMutableString *t = [NSMutableString stringWithFormat:@"what %s\nresult %@\n", what, names ? [names componentsJoinedByString:@","] : @"(nil)"];
    for (id f in fns) {
        if ([f isKindOfClass:[NVMTLFunction class]]) {
            NVMTLFunction *o = (NVMTLFunction *)f;
            [t appendFormat:@"fn %@ spec %@ fcv %s\n", o->_fname, o->_specName.length ? o->_specName : @"-", o->_fcv ? "yes" : "no"];
        } else [t appendFormat:@"fn foreign %s %@\n", object_getClassName(f), [f conformsToProtocol:@protocol(MTLFunction)] ? ((id<MTLFunction>)f).name : @"?"];
    }
    [t appendFormat:@"dag %lu B\n%@\n", (unsigned long)dag.length, dag ?: @"(none)"];
    NSString *base = [dir stringByAppendingFormat:@"/stitch-%03d", n];
    BOOL ok = [t writeToFile:[base stringByAppendingString:@".txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    SEL s = sel_registerName("libraryDataContents");
    NSData *c = [apple respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(apple, s) : nil;
    BOOL okc = [c isKindOfClass:[NSData class]] && [c writeToFile:[base stringByAppendingString:@".mtlb"] atomically:YES];
    nvlog("stitch dump %d (%s): %s, container %s", n, what, ok ? base.UTF8String : "text FAILED to write", okc ? "written" : "NOT written");
}
- (id<MTLLibrary>)newLibraryWithStitchedDescriptor:(id)desc error:(NSError **)err {
    if (err) *err = nil;
    NSArray *graphs = [desc respondsToSelector:@selector(functionGraphs)]
                    ? [desc performSelector:@selector(functionGraphs)] : nil;
    NSArray *fns = [desc respondsToSelector:@selector(functions)]
                 ? [desc performSelector:@selector(functions)] : nil;
    nvlog("newLibraryWithStitchedDescriptor: %lu graph(s), %lu function(s) supplied",
          (unsigned long)graphs.count, (unsigned long)fns.count);
    for (id g in graphs) {
        NSString *gn = [g respondsToSelector:@selector(functionName)]
                     ? [g performSelector:@selector(functionName)] : nil;
        NSArray *nodes = [g respondsToSelector:@selector(nodes)] ? [g performSelector:@selector(nodes)] : nil;
        id outn = [g respondsToSelector:@selector(outputNode)] ? [g performSelector:@selector(outputNode)] : nil;
        NSString *on = [outn respondsToSelector:@selector(name)] ? [outn performSelector:@selector(name)] : nil;
        nvlog("  graph \"%s\": %lu node(s), output \"%s\"", gn.UTF8String ?: "?",
              (unsigned long)nodes.count, on.UTF8String ?: "-");
        for (id n in nodes) {
            NSString *nn = [n respondsToSelector:@selector(name)] ? [n performSelector:@selector(name)] : nil;
            NSArray *args = [n respondsToSelector:@selector(arguments)]
                          ? [n performSelector:@selector(arguments)] : nil;
            NSMutableString *wiring = [NSMutableString new];
            for (id a in args) {
                id idx = [a respondsToSelector:@selector(argumentIndex)] ? [a valueForKey:@"argumentIndex"] : nil;
                NSString *an = [a respondsToSelector:@selector(name)] ? [a performSelector:@selector(name)] : nil;
                if (idx) [wiring appendFormat:@"arg%@ ", idx];
                else if (an.length) [wiring appendFormat:@"%@() ", an];
                else [wiring appendString:@"? "];
            }
            nvlog("    node \"%s\"(%s)", nn.UTF8String ?: "?", wiring.UTF8String);
        }
    }
    Class base = class_getSuperclass(object_getClass(self));
    if (!base || !class_respondsToSelector(base, @selector(newLibraryWithStitchedDescriptor:error:))) {
        nvlog("newLibraryWithStitchedDescriptor: base class %s does not implement it - nothing to bridge",
              base ? class_getName(base) : "(none)");
        return nvmtl_fail(err, @"newLibraryWithStitchedDescriptor: the base class does not implement it either");
    }
    id sendDesc = desc;
    if (fns.count) {
        NSUInteger swapped = 0;
        NSArray *subbed = [self nvmtlAppleFunctionsFor:fns what:"newLibraryWithStitchedDescriptor" swapped:&swapped error:err];
        if (!subbed) return nil;
        if (swapped) {
            id copy = [desc conformsToProtocol:@protocol(NSCopying)] ? [desc copy] : nil;
            if (!copy || ![copy respondsToSelector:@selector(setFunctions:)])
                return nvmtl_fail(err, @"newLibraryWithStitchedDescriptor: the descriptor cannot be rebuilt with Apple's functions");
            ((void (*)(id, SEL, NSArray *))objc_msgSend)(copy, @selector(setFunctions:), subbed);
            sendDesc = copy;
            nvlog("newLibraryWithStitchedDescriptor: %lu of %lu function(s) swapped for Apple's own",
                  (unsigned long)swapped, (unsigned long)fns.count);
        }
    }
    struct objc_super sup = { self, base };
    id apple = ((id (*)(struct objc_super *, SEL, id, NSError **))objc_msgSendSuper)(
                   &sup, @selector(newLibraryWithStitchedDescriptor:error:), sendDesc, err);
    if (!apple) {
        if (err && *err) { nvlog("newLibraryWithStitchedDescriptor: Apple's stitcher failed: %s",
                                 [*err localizedDescription].UTF8String ?: "(no reason)"); return nil; }
        return nvmtl_fail(err, @"newLibraryWithStitchedDescriptor: Apple's stitcher returned nothing and said nothing");
    }
    id<MTLLibrary> mine = [self nvmtlBridgeAppleLibrary:apple what:"newLibraryWithStitchedDescriptor" error:err];
    nvmtl_stitch_dump("newLibraryWithStitchedDescriptor", nil, ((MTLStitchedLibraryDescriptor *)desc).functions, apple, mine);
    return mine;
}

- (NSArray *)nvmtlAppleFunctionsFor:(NSArray *)fns what:(const char *)what swapped:(NSUInteger *)swappedOut error:(NSError **)err {
    if (err) *err = nil;
    if (swappedOut) *swappedOut = 0;
    NSMutableArray *subbed = [NSMutableArray arrayWithCapacity:fns.count];
    NSUInteger swapped = 0;
    for (id f in fns) {
        if (![f isKindOfClass:[NVMTLFunction class]]) { [subbed addObject:f]; continue; }
        NVMTLFunction *ours = (NVMTLFunction *)f;
        NSString *fname = ours->_fname ?: @"";
        id<MTLLibrary> twin = [self nvmtlAppleTwinOf:(NVMTLLibrary *)ours->_lib];
        id<MTLFunction> af = nil;
        if (twin && ours->_specName.length) {
            MTLFunctionDescriptor *fd = [MTLFunctionDescriptor functionDescriptor];
            fd.name = fname; fd.specializedName = ours->_specName;
            if (ours->_fcv) fd.constantValues = ours->_fcv;
            NSError *fe = nil;
            af = [twin newFunctionWithDescriptor:fd error:&fe];
            if (!af) nvlog("  %s: apple twin refused \"%s\" as \"%s\": %s", what, fname.UTF8String,
                           ours->_specName.UTF8String, [fe localizedDescription].UTF8String ?: "(no reason)");
        }
        if (twin && !af && ours->_fcv) {
            NSError *fe = nil;
            af = [twin newFunctionWithName:fname constantValues:ours->_fcv error:&fe];
            if (!af) nvlog("  %s: apple twin refused \"%s\" with its constant values: %s", what,
                           fname.UTF8String, [fe localizedDescription].UTF8String ?: "(no reason)");
        }
        if (twin && !af) af = [twin newFunctionWithName:fname];
        if (!af) {
            nvlog("%s: no Apple twin function for \"%s\" - refusing rather than handing Apple's compiler a function "
                  "it cannot read", what, fname.UTF8String);
            return nvmtl_fail(err, [NSString stringWithFormat:@"%s: cannot supply function \"%@\" to Apple's compiler", what, fname]);
        }
        [subbed addObject:af]; swapped++;
    }
    if (swappedOut) *swappedOut = swapped;
    return subbed;
}

- (id<MTLLibrary>)newLibraryWithDAG:(NSString *)dag functions:(NSArray *)fns error:(NSError **)err {
    if (err) *err = nil;
    Class base = class_getSuperclass(object_getClass(self));
    if (!base || !class_respondsToSelector(base, @selector(newLibraryWithDAG:functions:error:))) {
        nvlog("newLibraryWithDAG: base class %s does not implement it - nothing to bridge", base ? class_getName(base) : "(none)");
        return nvmtl_fail(err, @"newLibraryWithDAG: the base class does not implement it either");
    }
    NSUInteger swapped = 0;
    NSArray *afns = [self nvmtlAppleFunctionsFor:fns what:"newLibraryWithDAG" swapped:&swapped error:err];
    if (!afns) return nil;
    nvlog("newLibraryWithDAG: %lu B DAG, %lu of %lu function(s) swapped for Apple's own",
          (unsigned long)dag.length, (unsigned long)swapped, (unsigned long)fns.count);
    struct objc_super sup = { self, base };
    id apple = ((id (*)(struct objc_super *, SEL, id, id, NSError **))objc_msgSendSuper)(
                   &sup, @selector(newLibraryWithDAG:functions:error:), dag, afns, err);
    if (!apple) {
        if (err && *err) { nvlog("newLibraryWithDAG: Apple's stitcher failed: %s",
                                 [*err localizedDescription].UTF8String ?: "(no reason)"); return nil; }
        return nvmtl_fail(err, @"newLibraryWithDAG: Apple's stitcher returned nothing and said nothing");
    }
    id<MTLLibrary> mine = [self nvmtlBridgeAppleLibrary:apple what:"newLibraryWithDAG" error:err];
    nvmtl_stitch_dump("newLibraryWithDAG", dag, fns, apple, mine);
    return mine;
}

- (void)newLibraryWithStitchedDescriptor:(id)desc completionHandler:(void (^)(id<MTLLibrary>, NSError *))handler {
    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithStitchedDescriptor:desc error:&e];
    if (handler) handler(lib, lib ? nil : e);
}
- (id<MTLLibrary>)newLibraryWithStitchedDescriptorSPI:(id)desc error:(NSError **)err {
    nvlog("newLibraryWithStitchedDescriptorSPI: routed through the public stitcher bridge");
    return [self newLibraryWithStitchedDescriptor:desc error:err];
}
- (id<MTLLibrary>)newLibraryWithStitchedDescriptor:(id)desc destinationBinaryArchive:(id)archive error:(NSError **)err {
    nvlog("newLibraryWithStitchedDescriptor:destinationBinaryArchive: archive %p NOT written (no binary archive support)", archive);
    return [self newLibraryWithStitchedDescriptor:desc error:err];
}

- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)err {
    if (err) *err = nil;
    NSData *bytes = [NSData dataWithData:(NSData *)data];
    NSDictionary *stages = nil, *airs = nil;
    NSDictionary<NSString *, NSData *> *fns = nvmtl_translate_metallib(bytes, &stages, &airs);
    if (!fns) return nvmtl_fail(err, @"newLibraryWithData: translation produced nothing");
    NVMTLLibrary *lib = [NVMTLLibrary new]; lib->_fns = fns; lib->_stages = stages; lib->_airs = airs; lib->_externs = nvmtl_externs_of_airs(airs);
    lib->_raw = bytes;
    nvmtl_vendor_compile_airs((NSDictionary<NSString *, NSString *> *)airs,
                              (NSDictionary<NSString *, NSString *> *)stages);
    return lib; }
- (id<MTLLibrary>)nvmtlBridgeAppleLibrary:(id)apple what:(const char *)what error:(NSError **)err {
    if (!apple) return nil;
    SEL s = sel_registerName("libraryDataContents");
    if (![apple respondsToSelector:s]) return nvmtl_fail(err, [NSString stringWithFormat:@"%s: Apple's library has no libraryDataContents", what]);
    NSData *mtlb = ((id (*)(id, SEL))objc_msgSend)(apple, s);
    if (![mtlb isKindOfClass:[NSData class]] || mtlb.length < 4) return nvmtl_fail(err, [NSString stringWithFormat:@"%s: libraryDataContents is not a container", what]);
    dispatch_data_t dd = dispatch_data_create(mtlb.bytes, mtlb.length, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    id<MTLLibrary> mine = [self newLibraryWithData:dd error:err];
    nvlog("%s: Apple's %s (%lu B container) -> %s", what, object_getClassName(apple), (unsigned long)mtlb.length, mine ? "ours" : "FAILED to translate");
    return mine;
}
- (id)nvmtlLinkCI:(SEL)s functions:(id)fns info:(const void *)info error:(NSError **)err {
    struct objc_super sup = { self, class_getSuperclass(object_getClass(self)) };
    id apple = ((id (*)(struct objc_super *, SEL, id, const void *, NSError **))objc_msgSendSuper)(&sup, s, fns, info, err);
    if (!apple) {
        if (err && *err) { nvlog("%s: Apple's linker failed: %s", sel_getName(s), [*err localizedDescription].UTF8String ?: "(no reason)"); return nil; }
        return nvmtl_fail(err, [NSString stringWithFormat:@"%s: Apple's linker returned nothing and said nothing", sel_getName(s)]);
    }
    if ([apple isKindOfClass:[NVMTLLibrary class]]) return apple;
    return [self nvmtlBridgeAppleLibrary:apple what:sel_getName(s) error:err];
}
- (id)newLibraryWithImageFilterFunctionsSPI:(id)fns imageFilterFunctionInfo:(const void *)info error:(NSError **)err {
    return [self nvmtlLinkCI:_cmd functions:fns info:info error:err];
}
- (id)newLibraryWithCIFilters:(id)fns imageFilterFunctionInfo:(const void *)info error:(NSError **)err {
    return [self nvmtlLinkCI:_cmd functions:fns info:info error:err];
}
- (id<MTLLibrary>)newLibraryWithSource:(NSString *)src options:(MTLCompileOptions *)opt error:(NSError **)err {
    struct objc_super sup = { self, class_getSuperclass(object_getClass(self)) };
    id apple = ((id (*)(struct objc_super *, SEL, id, id, NSError **))objc_msgSendSuper)(&sup, @selector(newLibraryWithSource:options:error:), src, opt, err);
    id<MTLLibrary> mine = [self nvmtlBridgeAppleLibrary:apple what:"newLibraryWithSource" error:err];
    nvmtl_note_compile_dylibs(mine, opt.libraries);
    return mine;
}
- (void)newLibraryWithSource:(NSString *)src options:(MTLCompileOptions *)opt completionHandler:(MTLNewLibraryCompletionHandler)h {
    NSError *e = nil; id<MTLLibrary> lib = [self newLibraryWithSource:src options:opt error:&e];
    if (h) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ h(lib, e); });
}
- (id)targetDeviceArchitecture {
    static id arch; static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = NSClassFromString(@"MTLTargetDeviceArchitecture");
        if (!c) { nvlog("targetDeviceArchitecture: Metal has no MTLTargetDeviceArchitecture class — returning nil"); return; }
        arch = [c new];
        ((void (*)(id, SEL, unsigned))objc_msgSend)(arch, sel_registerName("setCpuType:"), 0x01000016u);
        ((void (*)(id, SEL, unsigned))objc_msgSend)(arch, sel_registerName("setSubType:"), 0u);
    });
    return arch;
}
- (id<MTLLibrary>)newDefaultLibrary {
    NSURL *u = [[NSBundle mainBundle] URLForResource:@"default" withExtension:@"metallib"];
    if (!u) { nvlog("newDefaultLibrary: the main bundle has no default.metallib"); return nil; }
    return [self newLibraryWithURL:u error:NULL];
}
- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)b error:(NSError **)err {
    NSURL *u = [b URLForResource:@"default" withExtension:@"metallib"];
    if (!u) return nvmtl_fail(err, [NSString stringWithFormat:@"newDefaultLibraryWithBundle: %@ has no default.metallib", b.bundlePath]);
    return [self newLibraryWithURL:u error:err];
}
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)err {
    if (err) *err = nil;
    NSString *fp = url.isFileURL ? url.absoluteURL.path : nil; struct stat s0; int st0 = fp ? stat(fp.fileSystemRepresentation, &s0) : -1;
    /* 2026-11-23 WindowServer memory: a library on the sealed system volume (Core Animation's QuartzCore default.metallib,
       153 MB) was read whole into malloc and kept in _raw for the library's life: 153 MB of dirty heap in every process
       that renders with CA, WindowServer's MALLOC_LARGE. A file on a read-only mount cannot change while mapped, so map
       it: clean file-backed pages the kernel can drop, not footprint. The test is the mount, not the path: statfs follows
       symlinks, ".." and firmlinks to the real volume (/System/Volumes/Data, /System/Library/Caches and AssetsV2 are
       writable), and only the booted sealed system snapshot qualifies: local, read-only, root file system, APFS
       (QuartzCore's file: apfs on / from disk1s4s1, rdonly local rootfs). A read-only DMG, network share or translocated
       app is read-only too but can vanish under a mapping (eject, drop): those keep the plain read. Anything else keeps the plain read: a file rewritten in place under a mapping is SIGBUS when _raw is
       read later (extern names, MTLB dynamic info, the Sass digest). NVMTL_LIB_NOMAP=1: always the plain read. */
    NSData *d = nil;
    struct statfs sf;
    if (fp && st0 == 0 && S_ISREG(s0.st_mode) && !getenv("NVMTL_LIB_NOMAP") && statfs(fp.fileSystemRepresentation, &sf) == 0 &&
        (sf.f_flags & (MNT_RDONLY | MNT_LOCAL | MNT_ROOTFS)) == (MNT_RDONLY | MNT_LOCAL | MNT_ROOTFS) && !strcmp(sf.f_fstypename, "apfs")) {
        d = [NSData dataWithContentsOfFile:fp options:NSDataReadingMappedIfSafe error:NULL];
        static int said; if (d && said++ < 4) nvlog("newLibraryWithURL: %s mapped (%lu bytes, not copied)", fp.lastPathComponent.UTF8String, (unsigned long)d.length);
    }
    if (!d) d = [NSData dataWithContentsOfURL:url];
    if (!d && url.path.length) {
        fp = url.path; st0 = stat(fp.fileSystemRepresentation, &s0);
        d = [NSData dataWithContentsOfFile:url.path];
        if (d) nvlog("newLibraryWithURL: %s has no scheme - read %lu bytes by path instead",
                     url.path.UTF8String, (unsigned long)d.length);
    }
    if (!d) return nvmtl_fail(err, [NSString stringWithFormat:@"newLibraryWithURL: cannot read %@", url.path ?: url.absoluteString]);
    NSDictionary *stages = nil, *airs = nil;
    NSData *ckey = (st0 == 0 ? nvmtl_libkey_for_file(fp, d, &s0) : nil) ?: nvmtl_lib_sha256(d);
    NSDictionary<NSString *, NSData *> *fns = nvmtl_translate_metallib_k(d, ckey, &stages, &airs);
    if (!fns) return nvmtl_fail(err, [NSString stringWithFormat:@"newLibraryWithURL: translation produced nothing for %@", url.path]);
    NVMTLLibrary *lib = [NVMTLLibrary new]; lib->_fns = fns; lib->_stages = stages; lib->_airs = airs; lib->_externs = nvmtl_externs_of_airs(airs);
    lib->_raw = d;
    objc_setAssociatedObject(lib, &gNVMTLLibKeyAssoc, ckey, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (st0 == 0) objc_setAssociatedObject(lib, &gNVMTLLibFileAssoc, @[[fp copy], [NSData dataWithBytes:&s0 length:sizeof s0]], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return lib; }

- (id<MTLLibrary>)nvmtlLibraryFromPath:(NSString *)path error:(NSError **)err {
    if (err) *err = nil;
    if (!path) return nvmtl_fail(err, @"newLibraryWithFile: nil path");
    struct stat s0; const int st0 = stat(path.fileSystemRepresentation, &s0);
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d) return nvmtl_fail(err, [NSString stringWithFormat:@"newLibraryWithFile: cannot read %@", path]);
    NSDictionary *stages = nil, *airs = nil;
    NSData *ckey = (st0 == 0 ? nvmtl_libkey_for_file(path, d, &s0) : nil) ?: nvmtl_lib_sha256(d);
    NSDictionary<NSString *, NSData *> *fns = nvmtl_translate_metallib_k(d, ckey, &stages, &airs);
    if (!fns.count) return nvmtl_fail(err, [NSString stringWithFormat:@"newLibraryWithFile: translation produced nothing for %@", path]);
    nvlog("newLibraryWithFile: %s -> %lu functions", path.UTF8String, (unsigned long)fns.count);
    NVMTLLibrary *lib = [NVMTLLibrary new]; lib->_fns = fns; lib->_stages = stages; lib->_airs = airs; lib->_externs = nvmtl_externs_of_airs(airs);
    lib->_rawPath = [path copy];
    objc_setAssociatedObject(lib, &gNVMTLLibKeyAssoc, ckey, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (st0 == 0) objc_setAssociatedObject(lib, &gNVMTLLibFileAssoc, @[lib->_rawPath, [NSData dataWithBytes:&s0 length:sizeof s0]], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return lib; }

- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)err {
    return [self nvmtlLibraryFromPath:path error:err]; }

enum { NVMTL_MTLBlendFactorUnspecialized = 19, NVMTL_MTLBlendOperationUnspecialized = 5 };
static int nvmtl_blend_factor(MTLBlendFactor f, uint32_t *v) {
    if ((NSUInteger)f == NVMTL_MTLBlendFactorUnspecialized) {
        nvlog("blend: factor %lu is MTLBlendFactorUnspecialized — the app expects this slot's factor at PSO specialization; not implemented",
            (unsigned long)f); return -1; }
    switch (f) {
        case MTLBlendFactorZero: *v = VK_BLEND_FACTOR_ZERO; return 0;
        case MTLBlendFactorOne: *v = VK_BLEND_FACTOR_ONE; return 0;
        case MTLBlendFactorSourceColor: *v = VK_BLEND_FACTOR_SRC_COLOR; return 0;
        case MTLBlendFactorOneMinusSourceColor: *v = VK_BLEND_FACTOR_ONE_MINUS_SRC_COLOR; return 0;
        case MTLBlendFactorSourceAlpha: *v = VK_BLEND_FACTOR_SRC_ALPHA; return 0;
        case MTLBlendFactorOneMinusSourceAlpha: *v = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA; return 0;
        case MTLBlendFactorDestinationColor: *v = VK_BLEND_FACTOR_DST_COLOR; return 0;
        case MTLBlendFactorOneMinusDestinationColor: *v = VK_BLEND_FACTOR_ONE_MINUS_DST_COLOR; return 0;
        case MTLBlendFactorDestinationAlpha: *v = VK_BLEND_FACTOR_DST_ALPHA; return 0;
        case MTLBlendFactorOneMinusDestinationAlpha: *v = VK_BLEND_FACTOR_ONE_MINUS_DST_ALPHA; return 0;
        case MTLBlendFactorSourceAlphaSaturated: *v = VK_BLEND_FACTOR_SRC_ALPHA_SATURATE; return 0;
        case MTLBlendFactorBlendColor: *v = VK_BLEND_FACTOR_CONSTANT_COLOR; return 0;
        case MTLBlendFactorOneMinusBlendColor: *v = VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_COLOR; return 0;
        case MTLBlendFactorBlendAlpha: *v = VK_BLEND_FACTOR_CONSTANT_ALPHA; return 0;
        case MTLBlendFactorOneMinusBlendAlpha: *v = VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_ALPHA; return 0;
        case MTLBlendFactorSource1Color: case MTLBlendFactorOneMinusSource1Color:
        case MTLBlendFactorSource1Alpha: case MTLBlendFactorOneMinusSource1Alpha:
            if (nvmtl_vk_dual_src()) {
                *v = f == MTLBlendFactorSource1Color ? VK_BLEND_FACTOR_SRC1_COLOR : f == MTLBlendFactorOneMinusSource1Color ? VK_BLEND_FACTOR_ONE_MINUS_SRC1_COLOR
                   : f == MTLBlendFactorSource1Alpha ? VK_BLEND_FACTOR_SRC1_ALPHA : VK_BLEND_FACTOR_ONE_MINUS_SRC1_ALPHA;
                return 0; }
            nvlog("blend: factor %lu is DUAL-SOURCE (Source1*) and this device did not enable dualSrcBlend", (unsigned long)f); return -1;
        default:
            nvlog("blend: factor %lu is not a value this driver knows (newer than its Metal enum table)", (unsigned long)f); return -1;
    }
}
static int nvmtl_blend_op(MTLBlendOperation op, uint32_t *v) {
    if ((NSUInteger)op == NVMTL_MTLBlendOperationUnspecialized) {
        nvlog("blend: operation %lu is MTLBlendOperationUnspecialized — supplied at PSO specialization; not implemented",
            (unsigned long)op); return -1; }
    switch (op) {
        case MTLBlendOperationAdd: *v = VK_BLEND_OP_ADD; return 0;
        case MTLBlendOperationSubtract: *v = VK_BLEND_OP_SUBTRACT; return 0;
        case MTLBlendOperationReverseSubtract: *v = VK_BLEND_OP_REVERSE_SUBTRACT; return 0;
        case MTLBlendOperationMin: *v = VK_BLEND_OP_MIN; return 0;
        case MTLBlendOperationMax: *v = VK_BLEND_OP_MAX; return 0;
        default:
            nvlog("blend: operation %lu is not a value this driver knows", (unsigned long)op); return -1;
    }
}
static int nvmtl_blend_from(MTLRenderPipelineColorAttachmentDescriptor *ca, int noWrite, nvk_blend_state *b) {
    *b = (nvk_blend_state){ .enabled = ca.blendingEnabled,
        .src_rgb = VK_BLEND_FACTOR_ONE, .dst_rgb = VK_BLEND_FACTOR_ZERO, .op_rgb = VK_BLEND_OP_ADD,
        .src_alpha = VK_BLEND_FACTOR_ONE, .dst_alpha = VK_BLEND_FACTOR_ZERO, .op_alpha = VK_BLEND_OP_ADD };
    if (!noWrite) {
        if (ca.writeMask & MTLColorWriteMaskRed) b->write_mask |= VK_COLOR_COMPONENT_R_BIT;
        if (ca.writeMask & MTLColorWriteMaskGreen) b->write_mask |= VK_COLOR_COMPONENT_G_BIT;
        if (ca.writeMask & MTLColorWriteMaskBlue) b->write_mask |= VK_COLOR_COMPONENT_B_BIT;
        if (ca.writeMask & MTLColorWriteMaskAlpha) b->write_mask |= VK_COLOR_COMPONENT_A_BIT;
    }
    if (b->enabled && (nvmtl_blend_factor(ca.sourceRGBBlendFactor, &b->src_rgb) ||
        nvmtl_blend_factor(ca.destinationRGBBlendFactor, &b->dst_rgb) || nvmtl_blend_op(ca.rgbBlendOperation, &b->op_rgb) ||
        nvmtl_blend_factor(ca.sourceAlphaBlendFactor, &b->src_alpha) || nvmtl_blend_factor(ca.destinationAlphaBlendFactor, &b->dst_alpha) ||
        nvmtl_blend_op(ca.alphaBlendOperation, &b->op_alpha)))
        return -1;
    return 0;
}
static NVMTLFunction *nvmtl_empty_fragment(void) {
    static NVMTLFunction *fn; static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const uint32_t w[] = { 0x07230203, 0x00010000, 0, 5, 0,
            0x00020011, 1, 0x0003000E, 0, 1,
            0x0005000F, 4, 1, 0x6E69616D, 0, 0x00030010, 1, 7,
            0x00020013, 2, 0x00030021, 3, 2,
            0x00050036, 2, 1, 0, 3, 0x000200F8, 4, 0x000100FD, 0x00010038 };
        NVMTLFunction *f = [NVMTLFunction new];
        f->_spirv = [NSData dataWithBytes:w length:sizeof w]; f->_fname = @"(no fragment function)"; f->_stage = @"fragment";
        fn = f;
    });
    return fn;
}
MTLRenderPipelineDescriptor *nvmtl_gl_rewrite_descriptor(MTLRenderPipelineDescriptor *d, NSError **err);
void nvmtl_gl_tag_reflection(id refl, MTLRenderPipelineDescriptor *d);
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)err {
    if (err) *err = nil;
    d = nvmtl_gl_rewrite_descriptor(d, err); if (!d) return nil;
    if (nvmtl_vk_init()) return nvmtl_fail(err, @"pipeline: Vulkan is not up in this process");
    id<MTLFunction> vfn = d.vertexFunction, ffn = d.fragmentFunction;
    if (!vfn) return nvmtl_fail(err, @"pipeline: descriptor is missing a vertex function");
    int noFrag = ffn == nil;
    if (noFrag) ffn = nvmtl_empty_fragment();
    if (![(id)vfn isKindOfClass:[NVMTLFunction class]] || ![(id)ffn isKindOfClass:[NVMTLFunction class]])
        return nvmtl_fail(err, [NSString stringWithFormat:
            @"pipeline: REFUSED - these functions are not ours: vertex %s, fragment %s "
             "(from a library entry point this driver does not implement)",
            object_getClassName(vfn), object_getClassName(ffn)]);
    NVMTLFunction *vf = (NVMTLFunction *)vfn, *ff = (NVMTLFunction *)ffn;
    { NSError *le = nil;
      id<MTLFunction> lv = nvmtl_link_stage(vfn, d.vertexLinkedFunctions, d.vertexPreloadedLibraries, &le);
      id<MTLFunction> lfr = lv ? (noFrag ? ffn : nvmtl_link_stage(ffn, d.fragmentLinkedFunctions, d.fragmentPreloadedLibraries, &le)) : nil;
      if (!lv || !lfr) { if (err) *err = le; return nil; }
      vf = (NVMTLFunction *)lv; ff = (NVMTLFunction *)lfr; }
    id samplePayload = nvmtl_function_reflection(ff)[@"fragment_sample_positions"];
    if (samplePayload && samplePayload != [NSNull null] && !nvmtl_sample_payload_abi(samplePayload))
        return nvmtl_fail(err, @"pipeline: fragment sample-position payload ABI mismatch");
    if ([samplePayload isKindOfClass:[NSDictionary class]] && !nvmtl_vk_sample_positions_backend())
        return nvmtl_fail(err, @"pipeline: fragment sample positions require the checked NVIDIA runtime payload contract");
    NVMTLRenderPipelineState *ps = [NVMTLRenderPipelineState new];
    nvk_rt rt; memset(&rt, 0, sizeof rt);
    for (uint32_t i = 0; i < NVMTL_NCOL; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[i];
        if (ca.pixelFormat == MTLPixelFormatInvalid) continue;
        uint32_t svk = 0, sbpp = 0; int sa8 = 0;
        if (nvmtl_pixfmt(ca.pixelFormat, &svk, &sbpp, &sa8))
            return nvmtl_fail(err, [NSString stringWithFormat:@"pipeline: colour attachment %u pixel format %lu not carried by this driver", i, (unsigned long)ca.pixelFormat]);
        if (nvmtl_blend_from(ca, noFrag, &rt.blend[i]))
            return nvmtl_fail(err, [NSString stringWithFormat:@"pipeline: colour attachment %u has a blend factor or operation this driver cannot translate (the reason is the preceding \"blend:\" log line)", i]);
        rt.cfmt[i] = svk; rt.ncol = i + 1;
    }
    for (uint32_t i = 0; i < rt.ncol; i++) {
        const nvk_blend_state *b = &rt.blend[i];
        int dual = b->enabled && ((b->src_rgb >= 15 && b->src_rgb <= 18) || (b->dst_rgb >= 15 && b->dst_rgb <= 18) ||
                                  (b->src_alpha >= 15 && b->src_alpha <= 18) || (b->dst_alpha >= 15 && b->dst_alpha <= 18));
        if (!dual) continue;
        if (i != 0) return nvmtl_fail(err, [NSString stringWithFormat:@"pipeline: colour attachment %u uses a dual-source factor; only attachment 0 may (Metal and Vulkan alike)", i]);
        if (!nvmtl_spirv_has_index1(ff->_spirv.bytes, ff->_spirv.length))
            return nvmtl_fail(err, [NSString stringWithFormat:@"pipeline: %@ uses a dual-source blend factor and its fragment SPIR-V has no Index 1 output (the translator predates dual-source)", ff->_fname]);
        static int said; if (said++ < 4) nvlog("pipeline: par2 dual-source blending on %s", ff->_fname.UTF8String);
    }
    uint32_t dvk = 0, dasp = 0;
    MTLPixelFormat dpf = d.depthAttachmentPixelFormat != MTLPixelFormatInvalid ? d.depthAttachmentPixelFormat : d.stencilAttachmentPixelFormat;
    if (dpf != MTLPixelFormatInvalid && nvmtl_depthfmt(dpf, &dvk, &dasp)) return nvmtl_fail(err, @"pipeline: depth/stencil attachment pixel format not carried by this driver");
    rt.dfmt = dvk; rt.discard = d.rasterizationEnabled ? 0u : 1u;
    rt.a2c = d.alphaToCoverageEnabled ? 1u : 0u; rt.a2one = d.alphaToOneEnabled ? 1u : 0u;
    nvk_blend_state blend = rt.blend[0]; uint32_t cvk = rt.cfmt[0];
    ps->_vname = vf->_fname; ps->_fname = ff->_fname;
    ps->_blend = [NSString stringWithFormat:@"%u rgb(%u,%u,op %u) a(%u,%u,op %u) mask %x fmt %u", blend.enabled, blend.src_rgb, blend.dst_rgb,
        blend.op_rgb, blend.src_alpha, blend.dst_alpha, blend.op_alpha, blend.write_mask, (unsigned)cvk];
    if (blend.enabled || blend.write_mask != 0xf) nvlog("pipeline: blend %u rgb(%u,%u,op %u) alpha(%u,%u,op %u) vkmask %x", blend.enabled,
        blend.src_rgb, blend.dst_rgb, blend.op_rgb, blend.src_alpha, blend.dst_alpha, blend.op_alpha, blend.write_mask);
    for (uint32_t i = 0; i < rt.ncol; i++)
        if (rt.cfmt[i]) nvlog("pipeline: rt slot %u/%u cfmt %u blend %u rgb(%u,%u,op %u) alpha(%u,%u,op %u) vkmask %x%s",
            i, rt.ncol, rt.cfmt[i], rt.blend[i].enabled, rt.blend[i].src_rgb, rt.blend[i].dst_rgb, rt.blend[i].op_rgb,
            rt.blend[i].src_alpha, rt.blend[i].dst_alpha, rt.blend[i].op_alpha, rt.blend[i].write_mask,
            rt.blend[i].write_mask ? "" : "  <- writes NO colour");
    if (rt.a2c || rt.a2one) nvlog("pipeline: alphaToCoverage %u alphaToOne %u", rt.a2c, rt.a2one);
    nvk_vertex_input vin; memset(&vin, 0, sizeof vin); NSMutableString *vdesc = [NSMutableString string];
    MTLVertexDescriptor *vd = d.vertexDescriptor;
    for (NSUInteger a = 0; vd && a < NVMTL_NVIN; a++) {
        MTLVertexAttributeDescriptor *ad = vd.attributes[a]; if (!ad || ad.format == MTLVertexFormatInvalid) continue;
        NSUInteger bi = ad.bufferIndex; if (bi >= NVMTL_NVIN) return nvmtl_fail(err, @"pipeline: vertex attribute names a buffer index outside [0,31)");
        MTLVertexBufferLayoutDescriptor *ld = vd.layouts[bi];
        vin.attr[vin.nattr].location = (uint32_t)a; vin.attr[vin.nattr].buffer = (uint32_t)bi;
        vin.attr[vin.nattr].mtlfmt = (uint32_t)ad.format; vin.attr[vin.nattr].offset = (uint32_t)ad.offset; vin.nattr++;
        vin.layout[bi].stride = ld.stride == MTLBufferLayoutStrideDynamic ? NVMTL_STRIDE_DYNAMIC : (uint32_t)ld.stride; vin.layout[bi].step = (uint32_t)ld.stepFunction; vin.layout[bi].rate = (uint32_t)ld.stepRate;
        [vdesc appendFormat:@" a%lu=fmt%lu@buf%lu+%lu(stride %lu step %lu/%lu)", (unsigned long)a, (unsigned long)ad.format, (unsigned long)bi,
            (unsigned long)ad.offset, (unsigned long)ld.stride, (unsigned long)ld.stepFunction, (unsigned long)ld.stepRate];
    }
    ps->_vdesc = vdesc; ps->_descriptor = [d copy];
    /* _descriptor keeps the caller's (unlinked) functions; a pixel-sampler variant re-translates from these, the
     * stages the pipeline was actually built from (RenderBox's custom_fn fragments only translate once linked). */
    ps->_linkedVert = vf; ps->_linkedFrag = noFrag ? nil : ff;
    if (!vf->_spirv.length || !ff->_spirv.length)
        return nvmtl_fail(err, [NSString stringWithFormat:
            @"pipeline: REFUSED — %@ is a visible function, not an entry point (vertex %lu B, fragment %lu B)",
            !vf->_spirv.length ? vf->_fname : ff->_fname,
            (unsigned long)vf->_spirv.length, (unsigned long)ff->_spirv.length]);
    uint32_t rsc = (uint32_t)([d respondsToSelector:@selector(rasterSampleCount)] ? d.rasterSampleCount : d.sampleCount); if (!rsc) rsc = 1;
    NSData *flk = nvmtl_varying_link(vf, ff); const void *fsb = flk ? flk.bytes : ff->_spirv.bytes; size_t fsl = flk ? flk.length : ff->_spirv.length;
    uint32_t tpt = 0, tcps = 0; int prc;
    if (nvmtl_spirv_tess_info(vf->_spirv.bytes, vf->_spirv.length, &tpt, &tcps)) {
        if (d.tessellationFactorFormat != MTLTessellationFactorFormatHalf)
            return nvmtl_fail(err, @"tess pipeline: REFUSED - tessellationFactorFormat is not Half");
        NSDictionary *tr = nvmtl_function_reflection(vf)[@"tessellation"]; if (![tr isKindOfClass:[NSDictionary class]]) tr = nil;
        NSNumber *rn = [tr[@"control_point_count"] isKindOfClass:[NSNumber class]] ? tr[@"control_point_count"] : nil;
        NSNumber *ra = [tr[@"amplification_count"] isKindOfClass:[NSNumber class]] ? tr[@"amplification_count"] : nil;
        NSDictionary *ri = [tr[@"instance_id"] isKindOfClass:[NSDictionary class]] ? tr[@"instance_id"] : nil;
        NSNumber *rl = [ri[@"location"] isKindOfClass:[NSNumber class]] ? ri[@"location"] : nil;
        if (ra.unsignedIntValue > 1) return nvmtl_fail(err, @"tess pipeline: REFUSED - vertex amplification with tessellation is not carried");
        uint32_t n = rn.unsignedIntValue ? rn.unsignedIntValue : tcps;
        if (rn.unsignedIntValue && tcps && rn.unsignedIntValue != tcps)
            return nvmtl_fail(err, [NSString stringWithFormat:@"tess pipeline: REFUSED - %@ reflects %u control points and its module reads %u", vf->_fname, rn.unsignedIntValue, tcps]);
        if (!n || n > 32)
            return nvmtl_fail(err, [NSString stringWithFormat:@"tess pipeline: REFUSED - %@ has no fixed control-point count in 1..32 (%u)", vf->_fname, n]);
        if (!tr) nvlog("tess pipeline: %s has no reflection - its instance_id Location is inferred from the interface", vf->_fname.UTF8String ?: "?");
        float mf = (float)d.maxTessellationFactor; if (mf > 64.0f) mf = 64.0f; if (mf < 1.0f) mf = 1.0f;
        nvk_tess_desc td = { tpt, n, (uint32_t)d.tessellationPartitionMode, (uint32_t)d.tessellationOutputWindingOrder,
            (uint32_t)d.tessellationFactorStepFunction, d.isTessellationFactorScaleEnabled ? 1u : 0u, (uint32_t)d.tessellationControlPointIndexType,
            mf, rl ? rl.intValue : -1 };
        { NVMTL_LOWER_SRC_SCOPE(vf->_spirv, flk ?: ff->_spirv); prc = nvmtl_vk_pipeline_create_rt(vf->_spirv.bytes, vf->_spirv.length, fsb, fsl, &rt, vin.nattr ? &vin : NULL, rsc, &td, &ps->_p); }
    } else
        { NVMTL_LOWER_SRC_SCOPE(vf->_spirv, flk ?: ff->_spirv); prc = nvmtl_vk_pipeline_create_rt(vf->_spirv.bytes, vf->_spirv.length, fsb, fsl, &rt, vin.nattr ? &vin : NULL, rsc, NULL, &ps->_p); }
    if (prc) {
        nvlog("pipeline FAILED: %s / %s — see the vk: line above for the VkResult", vf->_fname.UTF8String ?: "?", ff->_fname.UTF8String ?: "?");
        return nvmtl_fail(err, [NSString stringWithFormat:@"pipeline: vkCreateGraphicsPipelines FAILED (%@ / %@)", vf->_fname, ff->_fname]); }
    nvlog("newRenderPipelineStateWithDescriptor: -> %p (VkPipeline from %lu+%lu B of SPIR-V)",
          (__bridge void *)ps, (unsigned long)vf->_spirv.length, (unsigned long)ff->_spirv.length); nvmtl_render_keep_linked(ps, vf, ff); return ps; }

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)o
                                                          reflection:(MTLAutoreleasedRenderPipelineReflection *)r error:(NSError **)err {
    d = nvmtl_gl_rewrite_descriptor(d, err); if (!d) { if (r) *r = nil; return nil; }
    if (o & MTLPipelineOptionFailOnBinaryArchiveMiss) {
        NSString *why = nvmtl_archive_refusal(d.binaryArchives, nvmtl_archive_key_render(d));
        if (why) { if (r) *r = nil; return nvmtl_fail(err, why); }
    }
    id<MTLRenderPipelineState> ps = [self newRenderPipelineStateWithDescriptor:d error:err];
    if (r) *r = ps ? (MTLRenderPipelineReflection *)nvmtl_render_reflection(d) : nil;
    if (r && *r) nvmtl_gl_tag_reflection(*r, d);
    return ps;
}
// Asynchronous pipeline builds share a bounded pool. A serial queue made an app that creates its pipelines up front
// (games, a browser's GPU process) wait for them one after another on one core.
// Width: one less than the physical cores (the performance cores on a CPU with two kinds), 1 to 8, and at most half
// the memory in GB: translating a large kernel alone peaks near 300 MB. NVMTL_PIPELINE_THREADS sets it; 1 is the old
// serial behaviour.
static int nvmtl_sysctl_int(const char *name) {
    int value = 0; size_t size = sizeof value;
    return sysctlbyname(name, &value, &size, NULL, 0) == 0 && size == sizeof value ? value : 0;
}
static NSInteger nvmtl_pipeline_compile_width(void) {
    const char *e = getenv("NVMTL_PIPELINE_THREADS");
    if (e && *e) { const long v = strtol(e, NULL, 10); if (v >= 1 && v <= 64) return v; }
    int cores = nvmtl_sysctl_int("hw.nperflevels") > 1 ? nvmtl_sysctl_int("hw.perflevel0.physicalcpu") : 0;
    if (cores <= 0) cores = nvmtl_sysctl_int("hw.physicalcpu");
    if (cores <= 0) cores = (int)NSProcessInfo.processInfo.activeProcessorCount;
    NSInteger width = cores > 1 ? cores - 1 : 1;
    if (width > 8) width = 8;
    const NSInteger byMemory = (NSInteger)(NSProcessInfo.processInfo.physicalMemory >> 31);
    if (byMemory >= 1 && width > byMemory) width = byMemory;
    return width;
}
static NSOperationQueue *nvmtl_pipeline_compile_queue(void) {
    static NSOperationQueue *queue; static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.name = @"nvmtl.pipeline.compile";
        queue.qualityOfService = NSQualityOfServiceUserInitiated;   // what the completion handlers run at
        queue.maxConcurrentOperationCount = nvmtl_pipeline_compile_width();
        nvlog("pipeline compile: %ld asynchronous builds at a time", (long)queue.maxConcurrentOperationCount);
    });
    return queue;
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d completionHandler:(MTLNewRenderPipelineStateCompletionHandler)h {
    MTLRenderPipelineDescriptor *snapshot = [d copy];
    [nvmtl_pipeline_compile_queue() addOperationWithBlock:^{ @autoreleasepool {
        NSError *e = nil; id<MTLRenderPipelineState> ps = [self newRenderPipelineStateWithDescriptor:snapshot error:&e];
        if (h) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ h(ps, e); });
    }}];
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)o
                           completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)h {
    MTLRenderPipelineDescriptor *snapshot = [d copy];
    [nvmtl_pipeline_compile_queue() addOperationWithBlock:^{ @autoreleasepool {
        NSError *e = nil; MTLRenderPipelineReflection *reflection = nil;
        id<MTLRenderPipelineState> ps = [self newRenderPipelineStateWithDescriptor:snapshot options:o reflection:&reflection error:&e];
        if (h) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ h(ps, reflection, e); });
    }}];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)fn options:(MTLPipelineOption)o
                                                        reflection:(MTLAutoreleasedComputePipelineReflection *)r error:(NSError **)err {
    id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:fn error:err];
    if (r) *r = ps ? (MTLComputePipelineReflection *)nvmtl_compute_reflection(fn) : nil;
    return ps;
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)fn completionHandler:(MTLNewComputePipelineStateCompletionHandler)h {
    [nvmtl_pipeline_compile_queue() addOperationWithBlock:^{ @autoreleasepool {
        NSError *e = nil; id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:fn error:&e];
        if (h) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ h(ps, e); });
    }}];
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)fn options:(MTLPipelineOption)o
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)h {
    [nvmtl_pipeline_compile_queue() addOperationWithBlock:^{ @autoreleasepool {
        NSError *e = nil; MTLComputePipelineReflection *reflection = nil;
        id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:fn options:o reflection:&reflection error:&e];
        if (h) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ h(ps, reflection, e); });
    }}];
}

static NSString *nvmtl_tg_mismatch(id fn, NSUInteger ask, const char *who) {
    if (!ask || ![(id)fn isKindOfClass:[NVMTLFunction class]]) return nil;
    NSUInteger attr = nvmtl_air_max_tg((NVMTLFunction *)fn);
    if (!attr || attr == ask) return nil;
    return [NSString stringWithFormat:@"Kernel specified max total threads per threadgroup (%lu) must match %s specified max total threads "
            "per threadgroup (%lu) - \"%@\" REFUSED, as both real drivers refuse it", (unsigned long)attr, who, (unsigned long)ask, ((NVMTLFunction *)fn)->_fname];
}
static void nvmtl_log_compute_descriptor(MTLComputePipelineDescriptor *d) {
    if (!d) return;
    MTLLinkedFunctions *lf = d.linkedFunctions;
    unsigned long f = 0, p = 0, b = 0, g = 0;
    if (lf) {
        f = (unsigned long)lf.functions.count;
        b = (unsigned long)lf.binaryFunctions.count;
        g = (unsigned long)lf.groups.count;
        if ([lf respondsToSelector:@selector(privateFunctions)])
            p = (unsigned long)[(NSArray *)[lf valueForKey:@"privateFunctions"] count];
    }
    nvlog("computePipelineDescriptor: \"%s\" linked=%s functions=%lu private=%lu binary=%lu groups=%lu maxTG=%lu multWidth=%d",
          d.computeFunction.name.UTF8String ?: "(nil)", lf ? "YES" : "no", f, p, b, g,
          (unsigned long)d.maxTotalThreadsPerThreadgroup,
          (int)d.threadGroupSizeIsMultipleOfThreadExecutionWidth);
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)o
                                                          reflection:(MTLAutoreleasedComputePipelineReflection *)r error:(NSError **)err {
    nvmtl_log_compute_descriptor(d);
    if (o & MTLPipelineOptionFailOnBinaryArchiveMiss) {
        NSString *why = nvmtl_archive_refusal(d.binaryArchives, nvmtl_archive_key_compute(d.computeFunction));
        if (why) { if (r) *r = nil; return nvmtl_fail(err, why); }
    }
    NSError *le = nil; id<MTLFunction> kfn = nvmtl_link_kernel(d, &le);
    if (!kfn) { if (err) *err = le; if (r) *r = nil; return nil; }
    NSString *tgWhy = nvmtl_tg_mismatch(kfn, d.maxTotalThreadsPerThreadgroup, "compute pipeline");
    if (tgWhy) { if (r) *r = nil; return nvmtl_fail(err, tgWhy); }
    id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:kfn error:err];
    if ([(id)ps isKindOfClass:[NVMTLComputePipelineState class]]) { ((NVMTLComputePipelineState *)ps)->_icb = d.supportIndirectCommandBuffers;
        ((NVMTLComputePipelineState *)ps)->_askT = d.maxTotalThreadsPerThreadgroup;
        ((NVMTLComputePipelineState *)ps)->_label = [d.label copy]; }
    if (r) *r = ps ? (MTLComputePipelineReflection *)nvmtl_compute_reflection(kfn) : nil;
    return ps;
}
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)o
                            completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)h {
    MTLComputePipelineDescriptor *snapshot = [d copy];
    [nvmtl_pipeline_compile_queue() addOperationWithBlock:^{ @autoreleasepool {
        NSError *e = nil; MTLComputePipelineReflection *reflection = nil;
        id<MTLComputePipelineState> ps = [self newComputePipelineStateWithDescriptor:snapshot options:o reflection:&reflection error:&e];
        if (h) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ h(ps, reflection, e); });
    }}];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d error:(NSError **)err {
    nvlog("cpdesc: withDescriptor:error: -> options route");
    return [self newComputePipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:nil error:err];
}
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d
                            completionHandler:(MTLNewComputePipelineStateCompletionHandler)h {
    MTLComputePipelineDescriptor *snapshot = [d copy];
    [nvmtl_pipeline_compile_queue() addOperationWithBlock:^{ @autoreleasepool {
        NSError *e = nil; id<MTLComputePipelineState> ps = [self newComputePipelineStateWithDescriptor:snapshot options:MTLPipelineOptionNone reflection:nil error:&e];
        if (h) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ h(ps, e); });
    }}];
}
- (BOOL)supportsFunctionPointers { return YES; }
- (BOOL)supportsFunctionPointersFromRender { return YES; }
- (BOOL)supportsDynamicLibraries { return YES; }
- (BOOL)supportsRenderDynamicLibraries { return YES; }
- (id<MTLDynamicLibrary>)newDynamicLibrary:(id<MTLLibrary>)lib error:(NSError **)err { return nvmtl_new_dylib(lib, err); }
- (id<MTLDynamicLibrary>)newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)err { return nvmtl_new_dylib_url(url, err); }
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)d error:(NSError **)err { return nvmtl_new_binary_archive(d, err); }
- (BOOL)supportsShaderBarycentricCoordinates { return YES; }
- (BOOL)areBarycentricCoordsSupported { return YES; }
- (BOOL)supportsPrimitiveMotionBlur { return NO; }
- (NSMutableDictionary *)copyIOSurfaceSharedTextureProperties:(MTLTextureDescriptor *)d {
    const char *why = NULL; uint32_t vkf = 0, bpp = 0; int a8 = 0; MTLPixelFormat f = d ? d.pixelFormat : MTLPixelFormatInvalid;
    if (!d) why = "no descriptor";
    else if (d.textureType != MTLTextureType2D) why = "not a 2D texture";
    else if (d.mipmapLevelCount != 1) why = "mipmapped";
    else if (d.sampleCount > 1 || d.arrayLength != 1 || d.depth != 1) why = "multisampled, arrayed or deep";
    else if (!d.width || !d.height || d.width > 16384 || d.height > 16384) why = "size out of range";
    else if (f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float || f == MTLPixelFormatStencil8 || f == MTLPixelFormatDepth24Unorm_Stencil8
             || f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatX32_Stencil8 || f == MTLPixelFormatX24_Stencil8) why = "a depth/stencil format";
    else if (f >= 130 && f < 250) why = "a block-compressed or subsampled format";
    else if (nvmtl_pixfmt(f, &vkf, &bpp, &a8) || !bpp) why = "a pixel format this driver cannot make";
    if (why) {
        nvlog("copyIOSurfaceSharedTextureProperties: fmt %lu %lux%lu type %lu mips %lu -> nil (%s; apps3)", (unsigned long)f,
              (unsigned long)(d ? d.width : 0), (unsigned long)(d ? d.height : 0), (unsigned long)(d ? d.textureType : 0), (unsigned long)(d ? d.mipmapLevelCount : 0), why);
        return nil; }
    size_t row = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, (size_t)d.width * bpp);
    size_t alloc = IOSurfaceAlignProperty(kIOSurfaceAllocSize, row * (size_t)d.height);
    NSMutableDictionary *p = [@{ (__bridge NSString *)kIOSurfaceWidth: @(d.width), (__bridge NSString *)kIOSurfaceHeight: @(d.height),
                                 (__bridge NSString *)kIOSurfaceBytesPerElement: @(bpp), (__bridge NSString *)kIOSurfaceBytesPerRow: @(row),
                                 (__bridge NSString *)kIOSurfaceAllocSize: @(alloc) } mutableCopy];
    nvlog("copyIOSurfaceSharedTextureProperties: fmt %lu %lux%lu -> %zu B/row, %zu B (apps1)", (unsigned long)f, (unsigned long)d.width, (unsigned long)d.height, row, alloc);
    return p;
}
- (id<MTLTexture>)newSharedTextureWithHandle:(MTLSharedTextureHandle *)h {
    id<MTLTexture> t = [super newSharedTextureWithHandle:h];
    BOOL ours = [(id)t isKindOfClass:[NVMTLTexture class]];
    if (ours) ((NVMTLTexture *)t)->_shareable = YES;
    nvlog("newSharedTextureWithHandle: %p -> %p%s", (__bridge void *)h, (__bridge void *)t, !t ? " (nil)" : ours ? " shareable" : " NOT ours - left as it is");
    return t;
}
- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)h {
    nvlog("newSharedEventWithHandle: %p -> nil (cross-process shared events are not built; apps3)", (__bridge void *)h);
    return nil;
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)dd {
    NVMTLDepthStencilState *s = [NVMTLDepthStencilState new];
    s->_label = [dd.label copy];
    s->_write = dd.isDepthWriteEnabled ? 1 : 0;
    s->_compare = (int)dd.depthCompareFunction;
    MTLStencilDescriptor *sd[2] = { dd.frontFaceStencil, dd.backFaceStencil }; uint32_t *o[2] = { s->_sf, s->_sb };
    for (int f = 0; f < 2; f++) {
        MTLStencilDescriptor *x = sd[f];
        o[f][0] = x ? (uint32_t)x.stencilCompareFunction : 7u;   o[f][1] = x ? (uint32_t)x.stencilFailureOperation : 0u;
        o[f][2] = x ? (uint32_t)x.depthFailureOperation : 0u;    o[f][3] = x ? (uint32_t)x.depthStencilPassOperation : 0u;
        o[f][4] = x ? (uint32_t)(x.readMask & 0xffu) : 0xffu;   o[f][5] = x ? (uint32_t)(x.writeMask & 0xffu) : 0xffu;
        if (o[f][0] != 7u || o[f][1] || o[f][2] || o[f][3]) s->_stencil = 1;
    }
    nvlog("newDepthStencilStateWithDescriptor: -> %p (write %d, compare %d, stencil %d f{%u %u %u %u %x %x} b{%u %u %u %u %x %x})",
          (__bridge void *)s, s->_write, s->_compare, s->_stencil, s->_sf[0], s->_sf[1], s->_sf[2], s->_sf[3], s->_sf[4], s->_sf[5],
          s->_sb[0], s->_sb[1], s->_sb[2], s->_sb[3], s->_sb[4], s->_sb[5]);
    return s; }

/* Sampler-state cache (Step101b). WindowServer asks for new sampler states every frame (equal descriptors); each was a
   new VkSampler, and its destroy bumped the desc-cache image epoch (retiring every cached set holding an image) and
   gave the sampler-variant fast path a new pointer to miss on. A sampler state is immutable: equal unlabelled
   descriptors now get the same object. Held for the process lifetime, at most 1024. Off: NVMTL_NO_SAMPCACHE=1. */
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)sd {
    static int off = -1; if (off < 0) off = getenv("NVMTL_NO_SAMPCACHE") != NULL;
    if (off || !sd || sd.label.length) return [self nvmtlNewSamplerStateUncached:sd];
    struct { uint32_t f[12]; float lo, hi, bias; } k;
    memset(&k, 0, sizeof k);
    k.f[0] = (uint32_t)sd.minFilter; k.f[1] = (uint32_t)sd.magFilter; k.f[2] = (uint32_t)sd.mipFilter; k.f[3] = (uint32_t)sd.maxAnisotropy;
    k.f[4] = (uint32_t)sd.sAddressMode; k.f[5] = (uint32_t)sd.tAddressMode; k.f[6] = (uint32_t)sd.rAddressMode; k.f[7] = (uint32_t)sd.borderColor;
    k.f[8] = (uint32_t)sd.reductionMode; k.f[9] = (uint32_t)sd.normalizedCoordinates | (uint32_t)sd.lodAverage << 1 | (uint32_t)sd.supportArgumentBuffers << 2;
    k.f[10] = (uint32_t)sd.compareFunction; k.lo = sd.lodMinClamp; k.hi = sd.lodMaxClamp; k.bias = sd.lodBias;
    NSData *kd = [NSData dataWithBytes:&k length:sizeof k];
    static NSMutableDictionary *cache; static os_unfair_lock cl = OS_UNFAIR_LOCK_INIT; static _Atomic uint64_t hit, made;
    os_unfair_lock_lock(&cl); id<MTLSamplerState> got = cache[kd]; os_unfair_lock_unlock(&cl);
    if (got) { const uint64_t h = atomic_fetch_add(&hit, 1) + 1;
        if (!(h & (h - 1))) nvlog("sampler cache: hit %llu, %llu made", (unsigned long long)h, (unsigned long long)atomic_load(&made));
        return got; }
    got = [self nvmtlNewSamplerStateUncached:sd];
    if (!got) return nil;
    os_unfair_lock_lock(&cl);
    if (!cache) cache = [NSMutableDictionary new];
    id<MTLSamplerState> raced = cache[kd];
    if (raced) got = raced; else if (cache.count < 1024) { cache[kd] = got; atomic_fetch_add(&made, 1); }
    os_unfair_lock_unlock(&cl);
    return got;
}
- (id<MTLSamplerState>)nvmtlNewSamplerStateUncached:(MTLSamplerDescriptor *)sd {
    if (nvmtl_vk_init()) return nil;
    // WindowServer: every sampler filters linearly. Liquid Glass came out in 4-pixel blocks - its quarter-resolution
    // backdrop reached the panel through a nearest sampler in CoreAnimation's fixed_frag_lpf_cpf (the uber shader reads
    // its textures through the bindless heap; which binding goes wrong is not pinned down yet). For the compositor's
    // 1:1 copies linear and nearest sample the same texel centres (menu text compared pixel for pixel), and scaled
    // content (glass, Mission Control) comes out smooth as on Apple's GPUs. Apps keep nearest (pixel art).
    // NVMTL_WS_NEAREST=1 keeps WindowServer's own filters; NVMTL_FORCE_LINEAR_DYN=1 forces linear in any process.
    static int forceLinear = -1;
    if (forceLinear < 0) { const char *me = getprogname();
        forceLinear = getenv("NVMTL_FORCE_LINEAR_DYN") || (me && !strcmp(me, "WindowServer") && !getenv("NVMTL_WS_NEAREST"));
        if (forceLinear) nvlog("samplers: nearest filters made linear in %s (compositor; NVMTL_WS_NEAREST=1 keeps them)", me ?: "?"); }
    if (forceLinear && (sd.minFilter != MTLSamplerMinMagFilterLinear || sd.magFilter != MTLSamplerMinMagFilterLinear)) {
        sd = [sd copy]; sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear; }
    NVMTLSamplerState *s = [NVMTLSamplerState new];
    s->_label = [sd.label copy];
    if (!sd.normalizedCoordinates) {
        NSArray *addresses=@[@"ClampToEdge",@"MirrorClampToEdge",@"Repeat",@"MirroredRepeat",@"ClampToZero",@"ClampToBorder"];
        NSArray *compare=@[@"None",@"Less",@"Equal",@"LessEqual",@"Greater",@"NotEqual",@"GreaterEqual",@"Always"];
        if(sd.sAddressMode>=addresses.count || sd.tAddressMode>=addresses.count || sd.rAddressMode>=addresses.count || sd.compareFunction>=compare.count) return nil;
        s->_pixelState=@{@"min_filter":sd.minFilter==MTLSamplerMinMagFilterLinear?@"Linear":@"Nearest",
            @"mag_filter":sd.magFilter==MTLSamplerMinMagFilterLinear?@"Linear":@"Nearest",
            @"mip_filter":(@[@"None",@"Nearest",@"Linear"])[MIN((NSUInteger)sd.mipFilter,2u)],
            @"address_mode_s":addresses[sd.sAddressMode],@"address_mode_t":addresses[sd.tAddressMode],@"address_mode_r":addresses[sd.rAddressMode],
            @"coordinates":@"Pixel",@"compare_function":compare[sd.compareFunction],@"max_anisotropy":@(sd.maxAnisotropy),
            @"lod_min_clamp":@(sd.lodMinClamp),@"lod_max_clamp":@(sd.lodMaxClamp),
            @"border_color":(@[@"TransparentBlack",@"OpaqueBlack",@"OpaqueWhite"])[MIN((NSUInteger)sd.borderColor,2u)],
            @"reduction":@"WeightedAverage",@"lod_bias":@0};
        /* Intern (Step101b): WindowServer makes new sampler states every frame; equal descriptors now share one
           _pixelState object, so the sampler-variant fast path (keyed by these pointers) hits across frames. */
        { struct { uint32_t f[8]; float lo, hi; } k = { { (uint32_t)sd.minFilter, (uint32_t)sd.magFilter, (uint32_t)sd.mipFilter,
              (uint32_t)sd.sAddressMode, (uint32_t)sd.tAddressMode, (uint32_t)sd.rAddressMode, (uint32_t)sd.compareFunction,
              (uint32_t)sd.maxAnisotropy | (uint32_t)sd.borderColor << 16 }, sd.lodMinClamp, sd.lodMaxClamp };
          static NSMutableDictionary *intern; static os_unfair_lock il = OS_UNFAIR_LOCK_INIT;
          NSData *kd = [NSData dataWithBytes:&k length:sizeof k]; NSDictionary *was = nil; BOOL fresh = NO;
          os_unfair_lock_lock(&il);
          if (!intern) intern = [NSMutableDictionary new];
          was = intern[kd];
          if (!was && intern.count < 4096) { intern[kd] = s->_pixelState; fresh = YES; }
          os_unfair_lock_unlock(&il);
          if (was) s->_pixelState = was;
          else if (fresh) nvlog("pixel sampler: %s",s->_pixelState.description.UTF8String); }
    }
    int linear = (sd.minFilter == MTLSamplerMinMagFilterLinear || sd.magFilter == MTLSamplerMinMagFilterLinear);
    int repeat = (sd.sAddressMode == MTLSamplerAddressModeRepeat);
    int failed;
    if (sd.normalizedCoordinates && !getenv("NVMTL_NO_SAMPLER_CONTRACT")) {
        if ((NSUInteger)sd.minFilter > 1 || (NSUInteger)sd.magFilter > 1 || (NSUInteger)sd.mipFilter > 2 ||
            (NSUInteger)sd.sAddressMode > 5 || (NSUInteger)sd.tAddressMode > 5 || (NSUInteger)sd.rAddressMode > 5 ||
            (NSUInteger)sd.compareFunction > 7 || (NSUInteger)sd.borderColor > 2 || sd.maxAnisotropy < 1 || sd.maxAnisotropy > 16) return nil;
        nvmtl_sampler_desc request = { .min_filter = (uint32_t)sd.minFilter, .mag_filter = (uint32_t)sd.magFilter,
            .mip_filter = (uint32_t)sd.mipFilter, .address_s = (uint32_t)sd.sAddressMode, .address_t = (uint32_t)sd.tAddressMode,
            .address_r = (uint32_t)sd.rAddressMode, .compare_function = (uint32_t)sd.compareFunction,
            .max_anisotropy = (uint32_t)sd.maxAnisotropy, .border_color = (uint32_t)sd.borderColor,
            .lod_min = sd.lodMinClamp, .lod_max = sd.lodMaxClamp };
        failed = nvmtl_vk_sampler_create_desc(&request, &s->_s);
    } else
        failed = nvmtl_vk_sampler_create(linear, repeat, &s->_s);
    if (failed) { nvlog("newSamplerStateWithDescriptor: FAILED"); return nil; }
    nvlog("newSamplerStateWithDescriptor: -> %p (%s, %s)", (__bridge void *)s,
          linear ? "linear" : "nearest", repeat ? "repeat" : "clamp");
    return s; }

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)fn error:(NSError **)err {
    if (err) *err = nil;
    if (nvmtl_vk_init()) return nvmtl_fail(err, @"newComputePipelineState: Vulkan is not up in this process");
    if (fn && ![(id)fn isKindOfClass:[NVMTLFunction class]])
        return nvmtl_fail(err, [NSString stringWithFormat:
            @"newComputePipelineState: REFUSED - this function is not ours: %s", object_getClassName(fn)]);
    NVMTLFunction *f = (NVMTLFunction *)fn;
    if (f && f->_needsLink) { NSError *le = nil; id<MTLFunction> lk = nvmtl_link_stage(fn, nil, nil, &le); if (!lk) { if (err) *err = le; return nil; } f = (NVMTLFunction *)lk; fn = lk; }
    // Machine code compiled ahead of time (NVMTLSass.m), from the linker or looked up for this function, runs
    // instead of a Vulkan pipeline, which is then never built for it.
    id sass = f ? (f->_sassKernel ?: nvmtl_sass_kernel_for_function(f)) : nil;
    if (sass && f.functionType == MTLFunctionTypeKernel) {
        NVMTLComputePipelineState *ps = [NVMTLComputePipelineState new];
        ps->_function = f; ps->_attrT = nvmtl_air_max_tg(f); ps->_sassKernel = sass; ps->_sassOnly = YES;
        nvlog("newComputePipelineStateWithFunction: %s -> %p from compiled machine code",
              f->_fname.UTF8String, (__bridge void *)ps);
        return ps;
    }
    if (!f || !f->_spirv) return nvmtl_fail(err, @"newComputePipelineState: function has no SPIR-V");
    if (f.functionType != MTLFunctionTypeKernel) {
        nvlog("newComputePipelineState: \"%s\" is a %s, not a kernel — REFUSED",
              f->_fname.UTF8String, f->_stage.length ? f->_stage.UTF8String : "non-kernel");
        if (err) *err = [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorCompileFailure
                                        userInfo:@{ NSLocalizedDescriptionKey: @"function is not a kernel" }];
        return nil;
    }
    NVMTLComputePipelineState *ps = [NVMTLComputePipelineState new];
    ps->_function = f;
    ps->_attrT = nvmtl_air_max_tg(f);
    if (nvmtl_vk_compute_pipeline_create(f->_spirv.bytes, f->_spirv.length, &ps->_p)) {
        return nvmtl_fail(err, @"newComputePipelineState: vkCreateComputePipelines FAILED"); }
    nvlog("newComputePipelineStateWithFunction: %s -> %p (%lu B of SPIR-V)",
          f->_fname.UTF8String, (__bridge void *)ps, (unsigned long)f->_spirv.length);
    nvmtl_vendor_attach_sass(self, ps, f);
    { id apple = nvmtl_vendor_apple_pipeline(self, f); if (apple) return apple; }
    return ps; }

- (BOOL)supportsRaytracing { return nvmtl_vk_rt_available() != 0; }
- (BOOL)supportsRaytracingFromRender { return nvmtl_vk_rt_available() != 0; }
- (MTLAccelerationStructureSizes)accelerationStructureSizesWithDescriptor:(MTLAccelerationStructureDescriptor *)desc {
    MTLAccelerationStructureSizes s = { 0, 0, 0 };
    static nvmtl_geom geoms[NVMTL_MAX_GEOMS]; int instance = 0; uint32_t icount = 0;
    uint32_t n = nvmtl_geoms_from_descriptor(desc, geoms, NVMTL_MAX_GEOMS, &instance, &icount, nil);
    size_t as = 0, sc = 0;
    if (nvmtl_vk_accel_sizes(geoms, n, instance, icount, &as, &sc)) {
        nvlog("accelerationStructureSizesWithDescriptor: FAILED (%s)", nvmtl_vk_rt_available() ? "sizes" : "no ray tracing on this NVK"); return s; }
    s.accelerationStructureSize = as; s.buildScratchBufferSize = sc + 256; s.refitScratchBufferSize = sc + 256;
    nvlog("accelerationStructureSizesWithDescriptor: %s -> %zu bytes, scratch %zu", instance ? "instances" : "primitives", as, sc);
    return s;
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size {
    if (nvmtl_vk_init() || !nvmtl_vk_rt_available()) { nvlog("newAccelerationStructureWithSize: no ray tracing on this NVK"); return nil; }
    NVMTLAccelerationStructure *a = [NVMTLAccelerationStructure new];
    a->_storage = MTLStorageModePrivate;
    if (nvmtl_vk_buffer_create(size < 256 ? 256 : size, 0, &a->_b)) { nvlog("newAccelerationStructureWithSize: FAILED"); return nil; }
    nvlog("newAccelerationStructureWithSize:%lu -> %p", (unsigned long)size, (__bridge void *)a); return a;
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)desc {
    MTLAccelerationStructureSizes s = [self accelerationStructureSizesWithDescriptor:desc];
    return s.accelerationStructureSize ? [self newAccelerationStructureWithSize:s.accelerationStructureSize] : nil;
}
- (MTLSizeAndAlign)heapAccelerationStructureSizeAndAlignWithSize:(NSUInteger)size {
    size_t want = size < 256 ? 256 : size, sz = want, al = 256;
    if (nvmtl_vk_buffer_size_align(want, &sz, &al)) { sz = want; al = 256; }
    if (sz < want) sz = want;
    if (al < 256) al = 256;
    MTLSizeAndAlign r = { sz, al }; return r;
}
- (MTLSizeAndAlign)heapAccelerationStructureSizeAndAlignWithDescriptor:(MTLAccelerationStructureDescriptor *)desc {
    MTLAccelerationStructureSizes s = [self accelerationStructureSizesWithDescriptor:desc];
    if (!s.accelerationStructureSize) { MTLSizeAndAlign r = { 0, 256 }; return r; }
    return [self heapAccelerationStructureSizeAndAlignWithSize:s.accelerationStructureSize];
}
- (BOOL)supportsBCTextureCompression { return YES; }
- (BOOL)supportsInt64 { return YES; }
- (BOOL)isQuadDataSharingSupported { return YES; }
- (BOOL)supportsCounterSampling:(MTLCounterSamplingPoint)p {
    return p == MTLCounterSamplingPointAtDrawBoundary || p == MTLCounterSamplingPointAtDispatchBoundary || p == MTLCounterSamplingPointAtBlitBoundary;
}
- (NSArray *)counterSets { return @[nvmtl_timestamp_counter_set()]; }
- (id<MTLCounterSampleBuffer>)newCounterSampleBufferWithDescriptor:(MTLCounterSampleBufferDescriptor *)desc error:(NSError **)err {
    const NSUInteger n = desc.sampleCount;
    NSInteger code = MTLCounterSampleBufferErrorInvalid;
    const char *why = !desc ? "no descriptor"
                    : ![desc.counterSet.name isEqualToString:MTLCommonCounterSetTimestamp] ? "a counter set this device does not offer"
                    : (!n || n > 32768) ? "a sample count outside 1..32768" : NULL;
    void *pool = why ? NULL : nvmtl_vk_ts_pool_create((uint32_t)n);
    if (!why && !pool) { why = "the query pool could not be made"; code = MTLCounterSampleBufferErrorInternal; }
    if (why) {
        nvlog("newCounterSampleBuffer: refused - %s (set %s, %lu samples)", why, desc.counterSet.name.UTF8String ?: "nil", (unsigned long)n);
        if (err) *err = [NSError errorWithDomain:MTLCounterErrorDomain code:code
                                        userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"counter sample buffer refused: %s", why]}];
        return nil;
    }
    NVMTLCounterSampleBuffer *b = [NVMTLCounterSampleBuffer new];
    b->_pool = pool; b->_count = n; b->_storage = desc.storageMode; b->_label = [desc.label copy]; b->_dev = self;
    if (err) *err = nil;
    return b;
}
- (void)sampleTimestamps:(MTLTimestamp *)cpu gpuTimestamp:(MTLTimestamp *)gpu {
    uint64_t c = 0, g = 0;
    if (nvmtl_vk_gpu_timestamp(&c, &g)) {
        static int said; if (!said++) nvlog("sampleTimestamps: the GPU clock could not be read - gpu answers 0 (said once)");
    }
    if (cpu) *cpu = c;
    if (gpu) *gpu = g;
}
- (id<MTLResidencySet>)newResidencySetWithDescriptor:(MTLResidencySetDescriptor *)d error:(NSError **)err {
    if (err) *err = nil;
    NVMTLResidencySet *r = [NVMTLResidencySet new]; r->_dev = self; r->_label = d.label; r->_allocs = [NSMutableArray new];
    nvlog("newResidencySetWithDescriptor: -> %p (residency is implicit here)", (__bridge void *)r); return r;
}
- (id<MTLEvent>)newEvent { NVMTLEvent *e = [NVMTLEvent new]; e->_dev = self; return e; }
- (id<MTLSharedEvent>)newSharedEvent { NVMTLSharedEvent *e = [NVMTLSharedEvent new]; e->_dev = self; return e; }
- (MTLArgumentBuffersTier)argumentBuffersSupport { return MTLArgumentBuffersTier2; }
- (BOOL)supportsFamily:(MTLGPUFamily)f {
    switch ((NSInteger)f) {
        case MTLGPUFamilyMac2: case MTLGPUFamilyCommon1: case MTLGPUFamilyCommon2: case MTLGPUFamilyCommon3: return YES;
        case 2001 : return YES;
        case 5001 : return YES;
        default: return NO;
    }
}
- (BOOL)supportsFeatureSet:(MTLFeatureSet)fs { return fs >= 10000 && fs <= 10005; }
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)hd {
    if (!hd || !hd.size) { nvlog("newHeapWithDescriptor: no size"); return nil; }
    NVMTLHeap *h = [NVMTLHeap new];
    h->_dev = self; h->_size = hd.size; h->_used = 0; h->_storage = hd.storageMode; h->_cache = hd.cpuCacheMode; h->_type = hd.type;
    h->_hazard = hd.hazardTrackingMode;
    if (hd.type == MTLHeapTypePlacement) {
        if (nvmtl_vk_heap_create(hd.size, hd.storageMode == MTLStorageModeShared, &h->_hm)) { nvlog("newHeapWithDescriptor: PLACEMENT %lu bytes FAILED", (unsigned long)hd.size); return nil; }
        nvlog("newHeapWithDescriptor: PLACEMENT %lu bytes (%s) -> %p", (unsigned long)hd.size, hd.storageMode == MTLStorageModeShared ? "shared" : "private", (__bridge void *)h);
        return h;
    }
    if (!getenv("NVMTL_NO_HEAP_ALIAS") && (hd.storageMode == MTLStorageModePrivate || hd.storageMode == MTLStorageModeShared))
        nvmtl_heap_back(h, hd.size, hd.storageMode == MTLStorageModeShared);
    nvlog("newHeapWithDescriptor: %lu bytes -> %p", (unsigned long)hd.size, (__bridge void *)h);
    return h;
}
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)len options:(MTLResourceOptions)opt {
    size_t sz = len, al = 256;
    if (nvmtl_vk_buffer_size_align(len, &sz, &al)) { sz = len; al = 256; }
    MTLSizeAndAlign r = { sz, al }; return r;
}
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)d {
    uint32_t dvk = 0, dasp = 0, vkf = 0, bpp = 0; int a8 = 0; size_t sz = 0, al = 256;
    int depth = d && nvmtl_depthfmt(d.pixelFormat, &dvk, &dasp) == 0;
    if (!d || (!depth && nvmtl_pixfmt(d.pixelFormat, &vkf, &bpp, &a8))) { MTLSizeAndAlign r = { 0, 256 }; return r; }
    uint32_t mtl_type = (uint32_t)d.textureType;
    uint32_t layers = nvmtl_vk_layers_for_desc(mtl_type, (uint32_t)d.arrayLength, (uint32_t)d.depth);
    if (nvmtl_vk_image_size_align((uint32_t)d.width, (uint32_t)d.height, depth ? dvk : vkf, (uint32_t)d.mipmapLevelCount, mtl_type, layers, depth,
                                  (d.usage & MTLTextureUsageShaderWrite) != 0 && !a8, &sz, &al)) { sz = d.width * d.height * (bpp ? bpp : 4); al = 256; }
    MTLSizeAndAlign r = { sz, al }; return r;
}
- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)d
                                                       maxCommandCount:(NSUInteger)n options:(MTLResourceOptions)o {
    if (!n) { nvlog("newIndirectCommandBufferWithDescriptor: maxCommandCount 0"); return nil; }
    NVMTLIndirectCommandBuffer *icb = [NVMTLIndirectCommandBuffer new];
    icb->_dev = self; icb->_cmds = [NSMutableArray arrayWithCapacity:n];
    icb->_opts = o;
    for (NSUInteger i = 0; i < n; i++) [icb->_cmds addObject:[NVMTLIndirectCommand new]];
    nvlog("newIndirectCommandBufferWithDescriptor: %lu slots -> %p", (unsigned long)n, (__bridge void *)icb);
    return icb;
}
- (id<MTLFence>)newFence {
    NVMTLFence *f = [NVMTLFence new]; f->_dev = self; return f;
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)args {
    if (!args.count) { nvlog("newArgumentEncoderWithArguments: 0 argument(s) -> nil"); return nil; }
    NSMutableArray *fields = [NSMutableArray new]; NSUInteger off = 0;
    for (MTLArgumentDescriptor *a in args) {
        NSUInteger sz = 8;
        switch (a.dataType) {
            case MTLDataTypeFloat: case MTLDataTypeInt: case MTLDataTypeUInt: sz = 4; break;
            case MTLDataTypeFloat2: case MTLDataTypeInt2: case MTLDataTypeUInt2: sz = 8; break;
            case MTLDataTypeFloat3: case MTLDataTypeFloat4: case MTLDataTypeInt4: case MTLDataTypeUInt4: case MTLDataTypeInt3: case MTLDataTypeUInt3: sz = 16; break;
            case MTLDataTypeFloat4x4: sz = 64; break; case MTLDataTypeFloat3x3: sz = 48; break;
            case MTLDataTypeHalf: case MTLDataTypeShort: case MTLDataTypeUShort: sz = 2; break;
            case MTLDataTypeChar: case MTLDataTypeUChar: case MTLDataTypeBool: sz = 1; break;
            default: sz = 8; break;
        }
        NSUInteger align = sz >= 16 ? 16 : sz, n = a.arrayLength ? a.arrayLength : 1;
        off = (off + align - 1) / align * align;
        for (NSUInteger k = 0; k < n; k++)
            [fields addObject:@{ @"argument_index": @(a.index + k), @"field_offset": @(off + k * sz), @"buffer_index": @(NSUIntegerMax), @"descriptor_built": @YES }];
        off += n * sz;
    }
    NVMTLArgumentEncoder *e = [NVMTLArgumentEncoder new];
    e->_fields = fields; e->_fieldByIndex = nvmtl_index_argument_fields(fields);
    nvlog("newArgumentEncoderWithArguments: %lu descriptor(s) -> %lu field(s), %lu bytes", (unsigned long)args.count, (unsigned long)fields.count, (unsigned long)off);
    return e;
}
- (NSUInteger)currentAllocatedSize { return (NSUInteger)nvmtl_vk_allocated_bytes(); }
- (uint64_t)recommendedMaxWorkingSetSize {
    uint64_t ws = nvmtl_vk_working_set();
    nvlog("recommendedMaxWorkingSetSize -> %llu MB", (unsigned long long)(ws >> 20));
    return ws;
}
- (BOOL)hasUnifiedMemory { return NO; }
- (uint64_t)dedicatedMemorySize { return nvmtl_vk_vram_bytes(); }

- (BOOL)nvmtlSampleCountOK:(NSUInteger)n {
    if (n == 0 || (n & (n - 1)) != 0 || n > 64) return NO;
    uint32_t col = 0, dep = 0; nvmtl_vk_pubcaps(&col, &dep, NULL, NULL);
    if (!col) { static int said; if (!said++) nvlog("supportsTextureSampleCount:%lu: NVK reported no sample-count mask (Vulkan down) - answering NO (UNKNOWN)", (unsigned long)n); return NO; }
    return ((col & dep) & (uint32_t)n) != 0;
}
- (BOOL)supportsTextureSampleCount:(NSUInteger)n { return [self nvmtlSampleCountOK:n]; }
- (BOOL)supportsSampleCount:(NSUInteger)n { return [self nvmtlSampleCountOK:n]; }

- (NSUInteger)maxBufferLength {
    uint64_t range = 0; nvmtl_vk_pubcaps(NULL, NULL, &range, NULL);
    if (!range) { static int said; if (!said++) nvlog("maxBufferLength: NVK limits unavailable - answering 0 (UNKNOWN)"); return 0; }
    uint64_t three_q = nvmtl_vk_working_set() / 4 * 3;
    uint64_t v = range < three_q ? range : three_q;
    static int said;
    if (!said++) nvlog("maxBufferLength -> %llu MB (NVK maxStorageBufferRange %llu MB, 3/4 of working set %llu MB)",
                       (unsigned long long)(v >> 20), (unsigned long long)(range >> 20), (unsigned long long)(three_q >> 20));
    return (NSUInteger)v;
}

- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)fmt {
    (void)fmt;
    uint64_t a = 0; nvmtl_vk_pubcaps(NULL, NULL, NULL, &a);
    uint64_t v = a > 256 ? a : 256;
    static int said;
    if (!said++) nvlog("minimumLinearTextureAlignmentForPixelFormat: -> %llu (NVK asked %llu, Apple's D300 ruler 256)",
                       (unsigned long long)v, (unsigned long long)a);
    return (NSUInteger)v;
}

- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTier2; }

- (BOOL)areRasterOrderGroupsSupported { return NO; }
- (BOOL)areProgrammableSamplePositionsSupported { return nvmtl_vk_sample_positions_backend() != 0; }
- (void)getDefaultSamplePositions:(MTLSamplePosition *)positions count:(NSUInteger)count {
    nvmtl_sample_pattern p;
    if (!positions || count > UINT32_MAX || nvmtl_vk_sample_positions_default((uint32_t)count, &p)) return;
    for (NSUInteger i = 0; i < count; ++i) positions[i] = (MTLSamplePosition){ p.position[i].x, p.position[i].y };
}

- (BOOL)shouldMaximizeConcurrentCompilation { return [objc_getAssociatedObject(self, _cmd) boolValue]; }
- (void)setShouldMaximizeConcurrentCompilation:(BOOL)v {
    objc_setAssociatedObject(self, @selector(shouldMaximizeConcurrentCompilation), @(v ? YES : NO), OBJC_ASSOCIATION_RETAIN);
    nvlog("setShouldMaximizeConcurrentCompilation:%d - recorded; the translator path is still serialised", v ? 1 : 0);
}

- (id<MTLCommandQueue>)newCommandQueueWithDescriptor:(MTLCommandQueueDescriptor *)d {
    NSUInteger n = d ? d.maxCommandBufferCount : 0;
    if (d && [d respondsToSelector:@selector(logState)] && [d logState]) {
        static int said;
        if (!said++) nvlog("newCommandQueueWithDescriptor: an MTLLogState was set - shader logging is not implemented; the queue is created without it");
    }
    return [self newCommandQueueWithMaxCommandBufferCount:n ? n : 64];
}

- (MTLArchitecture *)architecture {
    id cached = objc_getAssociatedObject(self, _cmd);
    if (cached) return cached;
    Class ac = objc_getClass("MTLArchitecture");
    Ivar nv = ac ? class_getInstanceVariable(ac, "_name") : NULL;
    if (!ac || !nv) {
        static int said;
        if (!said++) nvlog("architecture: MTLArchitecture%s unavailable on this macOS - answering nil (UNKNOWN)", ac ? "'s _name ivar" : "");
        return nil;
    }
    NSMutableString *s = [NSMutableString stringWithString:@"nvk_"];
    int gap = 1;
    for (const char *p = nvmtl_vk_device_name(); *p; p++) {
        char c = *p;
        int alnum = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        if (alnum) { if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a'); [s appendFormat:@"%c", c]; gap = 0; }
        else if (!gap) { [s appendString:@"_"]; gap = 1; }
    }
    id a = [[ac alloc] init];
    if (!a) { static int said; if (!said++) nvlog("architecture: [MTLArchitecture alloc] init failed - answering nil (UNKNOWN)"); return nil; }
    object_setIvar(a, nv, (__bridge id)CFBridgingRetain([s copy]));
    objc_setAssociatedObject(self, _cmd, a, OBJC_ASSOCIATION_RETAIN);
    nvlog("architecture -> %s", [s UTF8String]);
    return a;
}

- (NSUInteger)maxTextureLayers { uint32_t l = 0; nvmtl_vk_limits(&l, NULL, NULL, NULL, NULL); return l; }
- (NSUInteger)maxComputeThreadgroupMemory { uint32_t b = 0; nvmtl_vk_limits(NULL, &b, NULL, NULL, NULL); return b; }
- (NSUInteger)maxThreadgroupMemoryLength { return [self maxComputeThreadgroupMemory]; }
- (MTLSize)maxThreadsPerThreadgroup { uint32_t wg[3] = { 0, 0, 0 }; nvmtl_vk_limits(NULL, NULL, wg, NULL, NULL); return MTLSizeMake(wg[0], wg[1], wg[2]); }
- (NSUInteger)gpuCoreCount { uint32_t sm = 0; nvmtl_vk_limits(NULL, NULL, NULL, NULL, &sm);
    if (!sm) { static int said; if (!said++) nvlog("gpuCoreCount: NVK reported no SM count; answering 1 so MPS divides by something real"); return 1; }
    return sm; }

@end

#import "NVMTLDevice_contract.m"

#import "NVMTLObjects.m"
#import "NVMTLForward.m"
#import "NVMTLLibraryLoad.m"
#import "NVMTLGL.m"
#import "NVMTLEmbedded.m"
#import "NVMTLVendorCompiler.m"
#include "nvmtl_vk.c"
#import "NVMTLSass.m"
