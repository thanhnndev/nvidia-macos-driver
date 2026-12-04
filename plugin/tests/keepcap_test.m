// keep count-cap test: when only the entry count (NVMTL_KEEP_IDLE_MAX) is over, the idle cap drops small tiles
// (least recently used first), not a large surface. Before the fix the byte order (large first) was used for the count
// too: on the 2026-12-04 16:36 boot WindowServer's keep sat at 2048 idle entries of small tiles and every sweep dropped
// Chromium's 2048x1472 compositor surfaces, which came back < 250 ms (re-import, ~56k NMXGPU page records/s).
// Own process, on the 890M, nothing installed:
//   NM_TEST_PLUGIN=<built NVMTLDriver> ./keepcap_test
// Knobs set here: NVMTL_KEEP_IDLE=2, NVMTL_KEEP_IDLE_MAX=6, byte cap 1024 MB (never reached), timeouts 10 min, sweep
// on every wrap. Surfaces: L = 1024x1024 BGRA (4 MB, over the 2 MB small-tile size), t0..t7 = 64x64 tiles; each is
// wrapped and its wrapper released (idle entry), our own surface reference dropped, so a dropped entry frees it.
// A last tile is wrapped and held, which runs one more sweep: 9 idle entries, cap 6 -> 3 drops.
// Pass: L alive, t0 t1 t2 freed (the oldest tiles), t3..t7 alive. The old order freed L first.
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
static IOSurfaceRef mk(int w, int h) {
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{(id)kIOSurfaceWidth:@(w), (id)kIOSurfaceHeight:@(h),
        (id)kIOSurfaceBytesPerElement:@4, (id)kIOSurfacePixelFormat:@((uint32_t)'BGRA')}); }
static MTLTextureDescriptor *desc(int w, int h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; return td; }
static int alive(IOSurfaceID sid) { IOSurfaceRef l = IOSurfaceLookup(sid); if (l) CFRelease(l); return l != NULL; }
// wrap, touch it on the GPU (an idle entry is a host-imported one), release the wrapper and our reference
static IOSurfaceID wrap_idle(id<MTLDevice> d, id<MTLCommandQueue> q, int w, int h) {
    IOSurfaceRef s = mk(w, h); const IOSurfaceID sid = IOSurfaceGetID(s);
    @autoreleasepool {
        id<MTLTexture> t = [d newTextureWithDescriptor:desc(w, h) iosurface:s plane:0];
        MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
        p.colorAttachments[0].texture = t; p.colorAttachments[0].loadAction = MTLLoadActionClear;
        p.colorAttachments[0].storeAction = MTLStoreActionStore; p.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 1);
        id<MTLCommandBuffer> b = [q commandBuffer]; [[b renderCommandEncoderWithDescriptor:p] endEncoding]; [b commit]; [b waitUntilCompleted];
    }
    CFRelease(s);
    usleep(20000);   // distinct idle times
    return sid;
}
int main(void) { @autoreleasepool {
    setenv("NVMTL_KEEP_IDLE", "2", 1); setenv("NVMTL_KEEP_IDLE_MAX", "6", 1); setenv("NVMTL_KEEP_IDLE_MB", "1024", 1);
    setenv("NVMTL_KEEP_MS", "600000", 1); setenv("NVMTL_KEEP_TIMER_MS", "600000", 1); setenv("NVMTL_KEEP_SMALL_MS", "600000", 1);
    setenv("NVMTL_KEEP_SWEEP_MS", "0", 1); setenv("NVMTL_KEEP_DEAD", "0", 1); setenv("NVMTL_KEEP_ADAPT", "0", 1); setenv("NVMTL_KEEP_VIEW_MS", "0", 1);
    const char *plugin = getenv("NM_TEST_PLUGIN");
    if (!plugin || !dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) { fprintf(stderr, "NM_TEST_PLUGIN: %s\n", plugin ? dlerror() : "unset"); return 3; }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(getenv("NM_TEST_ACCEL") ? getenv("NM_TEST_ACCEL") : "NMXAccel")); if (!svc) return 4;
    id<MTLDevice> d = ((id(*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc],
        NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    IOObjectRelease(svc); if (!d) return 5;
    id<MTLCommandQueue> q = [d newCommandQueue];
    printf("device %s\n", d.name.UTF8String);
    const IOSurfaceID L = wrap_idle(d, q, 1024, 1024);
    IOSurfaceID t[8];
    for (int i = 0; i < 8; i++) t[i] = wrap_idle(d, q, 64, 64);
    IOSurfaceRef last = mk(64, 64);   // held: its wrap runs the final sweep
    id<MTLTexture> held = [d newTextureWithDescriptor:desc(64, 64) iosurface:last plane:0];
    for (int i = 0; i < 30; i++) usleep(100000);   // drops are released on a background queue
    int fails = 0;
    printf("L (4 MB): %s (want alive)\n", alive(L) ? "alive" : "freed"); fails += !alive(L);
    for (int i = 0; i < 8; i++) { const int want = i >= 3;
        printf("t%d: %s (want %s)\n", i, alive(t[i]) ? "alive" : "freed", want ? "alive" : "freed"); fails += alive(t[i]) != want; }
    held = nil; CFRelease(last);
    printf("%s\n", fails ? "FAIL" : "ok");
    return fails ? 1 : 0;
} }
