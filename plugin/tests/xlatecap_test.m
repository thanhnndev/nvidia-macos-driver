// translate wall-clock cap test (NVMTL_XLATE_TIMEOUT_MS): a kernel and a function-constant variant, each source
// unique (nonce) and NVMTL_SPVCACHE_OFF=1, so every pipeline really translates. Build and run:
//   xcrun clang -fobjc-arc -framework Foundation -framework Metal -framework IOKit tests/xlatecap_test.m -o /tmp/xlatecap_test
//   NVMTL_SPVCACHE_OFF=1 NVMTL_LOG_PATH=<log> NM_TEST_PLUGIN=<out>/NVMTLDriver /tmp/xlatecap_test        -> "ok 2/2", rc 0
//   NVMTL_XLATE_TIMEOUT_MS=1 (same)  -> both pipelines nil, "translate FAILED: ... timed out" in the log, rc 0
//   (the test then waits 3 s so the abandoned workers finish and free their state: no crash)
//   XLATECAP_MODE=stuck NVMTL_XLATE_TIMEOUT_MS=1 NVMTL_XLATE_STUCK_MAX=2 (same): the stuck-worker limit, run from a
//   USER_INTERACTIVE thread. Source A times out; A again right away fails at once ("still running after a timeout");
//   B and C (big branchy kernels, XLATECAP_BIG branches, 120) time out and leave 2 stuck workers, so D fails at once ("too many stuck workers"). After 5 s every worker
//   has returned ("returned after", stuck 0) and A translates (times out) again instead of failing fast.
//   Every timed-out worker drops to QOS_CLASS_BACKGROUND ("dropped to", priority 4 in the log). XLATECAP_NOQOS=1 runs
//   the same from a plain priority-40 thread (no QoS class): the worker runs at 40 and drops to priority 4.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <pthread.h>
static id<MTLDevice> gDev;
static NSString *gSrc(unsigned nonce) {
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void k(device const uint *s [[buffer(0)]], device uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = s[i] * %uu + 1u; }\n", nonce];
}
// A kernel with `n` nested data-dependent branches inside a loop: seconds of structurizer work, so a timed-out worker
// is still running when the next call comes.
static NSString *gBigSrc(unsigned nonce, int n) {
    NSMutableString *b = [NSMutableString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void k(device const uint *s [[buffer(0)]], device uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
        "  uint v = s[i] + %uu;\n  for (uint r = 0; r < s[0]; r++) {\n", nonce];
    for (int j = 0; j < n; j++)
        [b appendFormat:@"    if ((v >> %d) & 1u) { v = v * %du + %du; if (v & %du) { o[(v + %d) & 63u] = v; continue; } } else { v ^= %du; if (v > %du) break; }\n",
            j % 31, 3 + j, j, 1u << (j % 30), j, 0x9e3779b9u + (unsigned)j, 1000u * (unsigned)j];
    [b appendString:@"  }\n  o[i] = v;\n}\n"];
    return b;
}
static double now_s(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }
static void (^gStuckBody)(void);
static void *stuck_thread(void *arg) { gStuckBody(); return NULL; }
static int stuck_mode(void) {
    __block int rc = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    gStuckBody = ^{ @autoreleasepool {
        const unsigned base = (unsigned)clock_gettime_nsec_np(CLOCK_REALTIME);
        const int big = getenv("XLATECAP_BIG") ? atoi(getenv("XLATECAP_BIG")) : 120;
        NSString *a = gSrc(base), *b = gBigSrc(base + 1, big), *c = gBigSrc(base + 2, big), *dd = gSrc(base + 3);
        NSError *err = nil; double t;
        #define TRY(label, src) (t = now_s(), err = nil, \
            [gDev newComputePipelineStateWithFunction:[[gDev newLibraryWithSource:src options:nil error:&err] newFunctionWithName:@"k"] error:&err], \
            printf("%-28s %6.1f ms  %s\n", label, (now_s() - t) * 1e3, (err.localizedDescription ?: @"(pipeline made)").UTF8String))
        TRY("A (times out)", a);
        TRY("A again (fail fast)", a);
        TRY("B (times out)", b);
        TRY("C (times out)", c);
        TRY("D (too many stuck)", dd);
        struct timespec ts = { 5, 0 }; nanosleep(&ts, NULL);
        TRY("A after 5 s (translates)", a);
        nanosleep(&ts, NULL);
        #undef TRY
        dispatch_semaphore_signal(done);
    } };
    if (getenv("XLATECAP_NOQOS")) {   // a plain priority thread (no QoS class), like WindowServer's own threads
        pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setinheritsched(&at, PTHREAD_EXPLICIT_SCHED);
        pthread_attr_setschedpolicy(&at, SCHED_OTHER); struct sched_param sp = { .sched_priority = 40 }; pthread_attr_setschedparam(&at, &sp);
        pthread_t t; pthread_create(&t, &at, stuck_thread, NULL);
    } else dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), gStuckBody);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    printf("stuck mode done (check the log)\n");
    return rc;
}
int main(void) { @autoreleasepool {
    const char *plugin = getenv("NM_TEST_PLUGIN");
    if (!plugin || !dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) return 3;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel")); if (!svc) return 4;
    id<MTLDevice> d = ((id(*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    if (!d) return 5;
    gDev = d;
    if (getenv("XLATECAP_MODE") && !strcmp(getenv("XLATECAP_MODE"), "stuck")) return stuck_mode();
    const char *t = getenv("NVMTL_XLATE_TIMEOUT_MS");
    const BOOL expectFail = t && atol(t) > 0 && atol(t) < 50;
    unsigned nonce = (unsigned)clock_gettime_nsec_np(CLOCK_REALTIME);
    NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "constant uint kAdd [[function_constant(0)]];\n"
        "kernel void k(device const uint *s [[buffer(0)]], device uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = s[i] * %uu + 1u; }\n"
        "kernel void kc(device const uint *s [[buffer(0)]], device uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = s[i] + kAdd + %uu; }\n",
        nonce, nonce ^ 0x5a5a5a5au];
    NSError *err = nil;
    id<MTLLibrary> lib = [d newLibraryWithSource:src options:nil error:&err];
    if (!lib) { printf("no library: %s\n", err.description.UTF8String); return expectFail ? 0 : 6; }
    int ok = 0;
    id<MTLComputePipelineState> ps = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
    printf("plain pipeline: %s%s\n", ps ? "ok" : "nil", ps ? "" : [@" " stringByAppendingString:err.localizedDescription ?: @"?"].UTF8String); ok += ps != nil;
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new]; uint32_t add = 7;
    [cv setConstantValue:&add type:MTLDataTypeUInt atIndex:0];
    id<MTLFunction> fc = [lib newFunctionWithName:@"kc" constantValues:cv error:&err];
    id<MTLComputePipelineState> pc = fc ? [d newComputePipelineStateWithFunction:fc error:&err] : nil;
    printf("constant pipeline: %s%s\n", pc ? "ok" : "nil", pc ? "" : [@" " stringByAppendingString:err.localizedDescription ?: @"?"].UTF8String); ok += pc != nil;
    if (expectFail) {
        struct timespec ts = { 3, 0 }; nanosleep(&ts, NULL);    // abandoned workers finish and free their contexts
        printf("%s %d/2 (timeouts expected)\n", ok == 0 ? "ok" : "FAIL", 2 - ok);
        return ok == 0 ? 0 : 8;
    }
    printf("%s %d/2\n", ok == 2 ? "ok" : "FAIL", ok);
    return ok == 2 ? 0 : 7;
} }
