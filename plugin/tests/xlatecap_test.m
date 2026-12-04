// translate wall-clock cap test (NVMTL_XLATE_TIMEOUT_MS): a kernel and a function-constant variant, each source
// unique (nonce) and NVMTL_SPVCACHE_OFF=1, so every pipeline really translates. Build and run:
//   xcrun clang -fobjc-arc -framework Foundation -framework Metal -framework IOKit tests/xlatecap_test.m -o /tmp/xlatecap_test
//   NVMTL_SPVCACHE_OFF=1 NVMTL_LOG_PATH=<log> NM_TEST_PLUGIN=<out>/NVMTLDriver /tmp/xlatecap_test        -> "ok 2/2", rc 0
//   NVMTL_XLATE_TIMEOUT_MS=1 (same)  -> both pipelines nil, "translate FAILED: ... timed out" in the log, rc 0
//   (the test then waits 3 s so the abandoned workers finish and free their state: no crash)
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
int main(void) { @autoreleasepool {
    const char *plugin = getenv("NM_TEST_PLUGIN");
    if (!plugin || !dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) return 3;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel")); if (!svc) return 4;
    id<MTLDevice> d = ((id(*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    if (!d) return 5;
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
