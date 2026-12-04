// Freed-resource grace test (nvmtl_grace.h): resources released by the app while the GPU still uses them.
//   xcrun clang -fobjc-arc -framework Foundation -framework Metal -framework IOKit tests/heapgrace_test.m -o /tmp/heapgrace_test
//   NVMTL_LOG_PATH=<log> NM_TEST_PLUGIN=<out>/NVMTLDriver /tmp/heapgrace_test          -> "ok 7/7", rc 0
//   NVMTL_BUFFER_GRACE=0 (same)                                                         -> the old behaviour, FAILs
// A slow kernel (HEAPGRACE_ITERS loop rounds per thread, default 400000) writes through a pointer it reads from an
// argument buffer, so the command buffer itself does not list the target. While it runs the test:
//  1 no-copy: releases a newBufferWithBytesNoCopy buffer over its own pages. The deallocator must run only after the
//    command buffer completed (it frees the pages; before, the GPU wrote into freed malloc memory).
//  2 heap: releases a placed buffer A (heap reached by useHeap) and allocates B from the same heap, filled with 0xAA
//    by the CPU. B must not land on A's range while the GPU still writes there: after completion B is still all 0xAA
//    and A's writes are not in it.
//  3 heap lifetime: releases the heap itself right after commit (useHeap keeps it); the command buffer completes
//    without error and nothing faults.
//  4 texture park: a plain texture A (reached through its gpuResourceID in an argument buffer) is released while the
//    kernel writes it; texture B with the same descriptor is made at once and filled with 0xAA. The image park must not
//    hand B A's image before the GPU is done: after completion B is still all 0xAA.
//  5 heap texture: the same with A and B placed in one heap (heap park and range give-back).
//  6 tight heap, makeAliasable: a heap sized for exactly one buffer; A (in use by the kernel) is made aliasable and B is
//    made from the heap at once. B must not be nil (the space is free at once, Metal), and must not be A's range while
//    the GPU still writes it (it takes fresh memory until then): after completion B is still all 0xAA.
//  7 tight heap, release: the same with A released instead of made aliasable.
//  "ok 7/7". NVMTL_BUFFER_GRACE=0 fails 1, 2, 6 and 7 (B lands on A's range). 4 and 5 pass either way on this plugin: a texture reached through its
//  gpuResourceID is already held by the plugin until the command buffer completes (case 4 prints "still alive"), so
//  texture grace covers the paths without that hold (heap-only reach, unretained bindings); 4a checks the kernel writes.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static double now_s(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }
static NSString *kSrc = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct A { device uint *o; };\n"
    "kernel void k(device const A &a [[buffer(0)]], constant uint &n [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
    "  uint v = i * 2654435761u + 1u;\n"
    "  for (uint r = 0; r < n; r++) v = v * 1664525u + 1013904223u;\n"
    "  a.o[i] = (v | 1u) & 0x7fffffffu;\n"   // never 0xAAAAAAAA, never 0
    "}\n"
    "struct T { texture2d<uint, access::write> t; };\n"
    "kernel void kt(device const T &a [[buffer(0)]], constant uint &n [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  uint v = p.x * 2654435761u + p.y + 1u;\n"
    "  for (uint r = 0; r < n; r++) v = v * 1664525u + 1013904223u;\n"
    "  a.t.write(uint4((v | 1u) & 0x7fffffffu, 0u, 0u, 0u), p);\n"
    "}\n";
enum { N = 16384, LEN = N * 4, TW = 128 };
static id<MTLComputePipelineState> gPST;
static MTLTextureDescriptor *texDesc(void) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:TW height:TW mipmapped:NO];
    td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeManaged;
    return td;
}
static id<MTLCommandBuffer> launchTex(id<MTLCommandQueue> q, id<MTLDevice> d, id<MTLTexture> t, uint32_t iters, id<MTLHeap> heap) {
    id<MTLBuffer> args = [d newBufferWithLength:16 options:MTLResourceStorageModeShared];
    *(MTLResourceID *)args.contents = t.gpuResourceID;
    id<MTLCommandBuffer> cb = [q commandBufferWithUnretainedReferences];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:gPST];
    [e setBuffer:args offset:0 atIndex:0];
    [e setBytes:&iters length:4 atIndex:1];
    if (heap) [e useHeap:heap];
    [e dispatchThreads:MTLSizeMake(TW, TW, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    [cb commit];
    return cb;
}
// B filled with 0xAA by the CPU, then (after A's kernel is done) read back: words that are not 0xAAAAAAAA
static unsigned texCheck(id<MTLCommandQueue> q, id<MTLTexture> b, id<MTLCommandBuffer> cbA) {
    [cbA waitUntilCompleted];
    id<MTLCommandBuffer> s = [q commandBuffer]; id<MTLBlitCommandEncoder> be = [s blitCommandEncoder];
    [be synchronizeResource:b]; [be endEncoding]; [s commit]; [s waitUntilCompleted];
    uint32_t *w = calloc(TW * TW, 4);
    [b getBytes:w bytesPerRow:TW * 4 fromRegion:MTLRegionMake2D(0, 0, TW, TW) mipmapLevel:0];
    unsigned bad = 0; for (unsigned i = 0; i < TW * TW; i++) if (w[i] != 0xAAAAAAAAu) bad++;
    free(w); return bad;
}
static void texFill(id<MTLTexture> b) {
    uint32_t *w = malloc(TW * TW * 4); memset(w, 0xAA, TW * TW * 4);
    [b replaceRegion:MTLRegionMake2D(0, 0, TW, TW) mipmapLevel:0 withBytes:w bytesPerRow:TW * 4]; free(w);
}
static id<MTLComputePipelineState> gPS;
static id<MTLBuffer> argsFor(id<MTLDevice> d, id<MTLBuffer> target) {
    id<MTLBuffer> a = [d newBufferWithLength:16 options:MTLResourceStorageModeShared];
    *(uint64_t *)a.contents = target.gpuAddress;
    return a;
}
static id<MTLCommandBuffer> launch(id<MTLCommandQueue> q, id<MTLBuffer> args, uint32_t iters, id<MTLHeap> heap) {
    id<MTLCommandBuffer> cb = [q commandBufferWithUnretainedReferences];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:gPS];
    [e setBuffer:args offset:0 atIndex:0];
    [e setBytes:&iters length:4 atIndex:1];
    if (heap) [e useHeap:heap];
    [e dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e endEncoding];
    [cb commit];
    return cb;
}
int main(void) { @autoreleasepool {
    const char *plugin = getenv("NM_TEST_PLUGIN");
    void *const h = plugin ? dlopen(plugin, RTLD_NOW | RTLD_LOCAL) : NULL;
    if (!h) return 3;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel")); if (!svc) return 4;
    id<MTLDevice> d = ((id(*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    if (!d) return 5;
    NSError *err = nil;
    id<MTLLibrary> lib = [d newLibraryWithSource:kSrc options:nil error:&err];
    gPS = lib ? [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err] : nil;
    if (!gPS) { printf("no pipeline: %s\n", err.description.UTF8String); return 6; }
    gPST = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"kt"] error:&err];
    if (!gPST) { printf("no texture pipeline: %s\n", err.description.UTF8String); return 6; }
    id<MTLCommandQueue> q = [d newCommandQueue];
    const uint32_t iters = getenv("HEAPGRACE_ITERS") ? (uint32_t)atoi(getenv("HEAPGRACE_ITERS")) : 400000;
    int ok = 0;

    // warm-up: how long one launch takes (the release below must land while it runs)
    { id<MTLBuffer> t = [d newBufferWithLength:LEN options:MTLResourceStorageModeShared];
      const double t0 = now_s(); id<MTLCommandBuffer> cb = launch(q, argsFor(d, t), iters, nil); [cb waitUntilCompleted];
      printf("one launch: %.1f ms, status %ld, first word 0x%08x\n", (now_s() - t0) * 1e3, (long)cb.status, ((uint32_t *)t.contents)[0]); }

    // 1 no-copy
    {
        void *pages = NULL; posix_memalign(&pages, 16384, LEN); memset(pages, 0, LEN);
        __block long statusAtFree = -1; __block double freedAt = 0;
        __block id<MTLCommandBuffer> cbRef = nil;
        id<MTLCommandBuffer> cb;
        double released;
        @autoreleasepool {
            id<MTLBuffer> nc = [d newBufferWithBytesNoCopy:pages length:LEN options:MTLResourceStorageModeShared
                deallocator:^(void *p, NSUInteger l) { statusAtFree = cbRef ? (long)cbRef.status : -2; freedAt = now_s(); free(p); }];
            if (!nc) { printf("1 no-copy: newBufferWithBytesNoCopy refused\n"); return 7; }
            id<MTLBuffer> args = argsFor(d, nc);
            cb = launch(q, args, iters, nil); cbRef = cb;
            nc = nil;   // the app lets go while the kernel runs
            released = now_s();
            [cb waitUntilCompleted];
            const double done = now_s();
            for (int w = 0; w < 200 && !freedAt; w++) { struct timespec ts = { 0, 10 * 1000 * 1000 }; nanosleep(&ts, NULL); }
            const BOOL pass = freedAt && statusAtFree == MTLCommandBufferStatusCompleted && freedAt >= done - 0.05;
            printf("1 no-copy: released %.1f ms before completion, deallocator %s (cb status at free %ld) -> %s\n",
                   (done - released) * 1e3, freedAt ? (freedAt < done ? "ran BEFORE completion" : "ran after completion") : "never ran",
                   statusAtFree, pass ? "ok" : "FAIL");
            ok += pass;
            (void)args;
        }
    }
    // 2 heap range reuse
    {
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.storageMode = MTLStorageModeShared; hd.size = 2 * (LEN + 65536); hd.type = MTLHeapTypeAutomatic;
        id<MTLHeap> heap = [d newHeapWithDescriptor:hd];
        if (!heap) { printf("2 heap: no heap\n"); return 8; }
        id<MTLBuffer> b; id<MTLCommandBuffer> cb; uint64_t aAddr = 0, bAddr = 0;
        @autoreleasepool {
            id<MTLBuffer> a = [heap newBufferWithLength:LEN options:MTLResourceStorageModeShared];
            if (!a) { printf("2 heap: no buffer A\n"); return 9; }
            aAddr = a.gpuAddress;
            id<MTLBuffer> args = argsFor(d, a);
            cb = launch(q, args, iters, heap);
            a = nil;   // gone while the kernel still writes it
            b = [heap newBufferWithLength:LEN options:MTLResourceStorageModeShared];
            if (!b) { printf("2 heap: no buffer B\n"); return 10; }
            bAddr = b.gpuAddress;
            memset(b.contents, 0xAA, LEN);
            [cb waitUntilCompleted];
            (void)args;
        }
        unsigned bad = 0; const uint32_t *w = b.contents;
        for (unsigned i = 0; i < N; i++) if (w[i] != 0xAAAAAAAAu) bad++;
        const BOOL pass = bad == 0 && cb.status == MTLCommandBufferStatusCompleted;
        printf("2 heap: A at 0x%llx, B at 0x%llx (%s), %u of %u words of B overwritten by the GPU, cb status %ld -> %s\n",
               (unsigned long long)aAddr, (unsigned long long)bAddr, aAddr == bAddr ? "SAME range" : "other range",
               bad, N, (long)cb.status, pass ? "ok" : "FAIL");
        ok += pass;
    }
    // 3 heap released right after commit
    {
        id<MTLCommandBuffer> cb; id<MTLBuffer> keepArgs; __weak id<MTLHeap> weakHeap;
        @autoreleasepool {
            MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
            hd.storageMode = MTLStorageModeShared; hd.size = LEN + 65536; hd.type = MTLHeapTypeAutomatic;
            id<MTLHeap> heap = [d newHeapWithDescriptor:hd];
            id<MTLBuffer> a = [heap newBufferWithLength:LEN options:MTLResourceStorageModeShared];
            keepArgs = argsFor(d, a);
            weakHeap = heap;
            cb = launch(q, keepArgs, iters, heap);
            a = nil; heap = nil;
        }
        const BOOL heldDuring = weakHeap != nil && cb.status < MTLCommandBufferStatusCompleted;
        [cb waitUntilCompleted];
        const BOOL pass = cb.status == MTLCommandBufferStatusCompleted;
        printf("3 heap lifetime: heap %s while in flight, cb status %ld -> %s\n",
               heldDuring ? "alive" : "already gone or work already done", (long)cb.status, pass ? "ok" : "FAIL");
        ok += pass;
    }
    // 4a sanity: the kernel really writes a texture reached through its gpuResourceID (else 4 and 5 prove nothing)
    {
        id<MTLTexture> a = [d newTextureWithDescriptor:texDesc()]; texFill(a);
        id<MTLCommandBuffer> cb = launchTex(q, d, a, 1, nil);
        const unsigned w = texCheck(q, a, cb);
        printf("4a sanity: the kernel wrote %u of %u texels of a live texture%s\n", w, TW * TW, w == TW * TW ? "" : " - cases 4 and 5 cannot see a reuse");
    }
    // 4 texture park
    {
        id<MTLCommandBuffer> cb; id<MTLTexture> b; void *aImg = NULL, *bImg = NULL; __weak id<MTLTexture> wa; BOOL aliveAfter = NO;
        @autoreleasepool {
            id<MTLTexture> a = [d newTextureWithDescriptor:texDesc()];
            aImg = (__bridge void *)a; wa = a;
            cb = launchTex(q, d, a, iters / 4, nil);
            a = nil;
            aliveAfter = wa != nil && cb.status < MTLCommandBufferStatusCompleted;
            b = [d newTextureWithDescriptor:texDesc()];
            bImg = (__bridge void *)b;
            texFill(b);
        }
        const unsigned bad = texCheck(q, b, cb);
        const BOOL pass = bad == 0 && cb.status == MTLCommandBufferStatusCompleted;
        printf("4 texture park: A %s after release while in flight; %u of %u texels of B overwritten by A's kernel, cb status %ld -> %s\n",
               aliveAfter ? "still alive (the plugin holds it)" : "dealloc'd", bad, TW * TW, (long)cb.status, pass ? "ok" : "FAIL");
        ok += pass; (void)aImg; (void)bImg;
    }
    // 5 heap texture
    {
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        MTLSizeAndAlign sa = [d heapTextureSizeAndAlignWithDescriptor:texDesc()];
        hd.storageMode = MTLStorageModeManaged; hd.size = 2 * (sa.size + sa.align); hd.type = MTLHeapTypeAutomatic;
        id<MTLHeap> heap = [d newHeapWithDescriptor:hd];
        id<MTLCommandBuffer> cb; id<MTLTexture> b;
        @autoreleasepool {
            id<MTLTexture> a = [heap newTextureWithDescriptor:texDesc()];
            if (!a) { printf("5 heap texture: no texture A\n"); return 12; }
            cb = launchTex(q, d, a, iters / 4, heap);
            a = nil;
            b = [heap newTextureWithDescriptor:texDesc()];
            if (!b) { printf("5 heap texture: no texture B\n"); return 13; }
            texFill(b);
        }
        const unsigned bad = texCheck(q, b, cb);
        const BOOL pass = bad == 0 && cb.status == MTLCommandBufferStatusCompleted;
        printf("5 heap texture: %u of %u texels of B overwritten by A's kernel, cb status %ld -> %s\n", bad, TW * TW, (long)cb.status, pass ? "ok" : "FAIL");
        ok += pass;
    }
    // 6 and 7: tight heap
    for (int mode = 0; mode < 2; mode++) {
        const MTLSizeAndAlign sa = [d heapBufferSizeAndAlignWithLength:LEN options:MTLResourceStorageModeShared];
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.storageMode = MTLStorageModeShared; hd.size = sa.size; hd.type = MTLHeapTypeAutomatic;
        id<MTLHeap> heap = [d newHeapWithDescriptor:hd];
        id<MTLBuffer> b = nil, a2 = nil; id<MTLCommandBuffer> cb; uint64_t aAddr = 0;
        @autoreleasepool {
            id<MTLBuffer> a = [heap newBufferWithLength:LEN options:MTLResourceStorageModeShared];
            if (!a) { printf("%d tight heap: no buffer A\n", 6 + mode); return 14; }
            aAddr = a.gpuAddress;
            cb = launch(q, argsFor(d, a), iters, heap);
            if (mode == 0) { [a makeAliasable]; a2 = a; } else a = nil;   // 6 keeps the object, 7 lets go of it
            b = [heap newBufferWithLength:LEN options:MTLResourceStorageModeShared];
            if (b) memset(b.contents, 0xAA, LEN);
        }
        [cb waitUntilCompleted];
        unsigned bad = 0;
        if (b) { const uint32_t *w = b.contents; for (unsigned i = 0; i < N; i++) if (w[i] != 0xAAAAAAAAu) bad++; }
        const BOOL pass = b && bad == 0 && cb.status == MTLCommandBufferStatusCompleted;
        printf("%d tight heap, %s: B %s%s, %u of %u words of B overwritten by the GPU, cb status %ld -> %s\n", 6 + mode,
               mode == 0 ? "makeAliasable" : "release", b ? "made" : "NIL", b ? (b.gpuAddress == aAddr ? " on A's range" : " elsewhere") : "",
               bad, N, (long)cb.status, pass ? "ok" : "FAIL");
        ok += pass; (void)a2;
    }
    struct timespec ts = { 1, 0 }; nanosleep(&ts, NULL);   // deferred teardowns run on nvmtl.grace
    void (*stats)(uint64_t *) = (void (*)(uint64_t *))dlsym(h, "nvmtl_grace_stats");
    if (stats) { uint64_t s[6]; stats(s);
        printf("grace: %llu waiting, %llu cbs in flight, %llu deferred, %llu ran later, %llu ran at once\n",
               s[0], s[1], s[2], s[3], s[4]); }
    printf("%s %d/7\n", ok == 7 ? "ok" : "FAIL", ok);
    return ok == 7 ? 0 : 11;
} }
