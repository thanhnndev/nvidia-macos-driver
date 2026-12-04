// CoreAnimation fixed_frag render check: one static CARenderer scene (the CA render code WindowServer composites
// with, here in a test process on a scratch NVMTLDevice) that drives QuartzCore's uber fragment shader
// (fixed_frag_lph_cph / _lpf_cpf / _lph_cpf) through many FragmentShaderConfig constant sets: rounded masked image
// layers, borders, shadows, gradients, text, blend-mode compositing filters, CA filters, nine-slice and contentsRect
// sampling, nearest / trilinear filtering, a 3D perspective transform, a mask layer, half-float contents. It renders
// the scene into a BGRA8 and an RGBA16F target and writes both as raw pixels, so two runs of the same plugin with
// different translators next to it compare pixel for pixel (tests/cafixed_cmp.py).
//   NVMTL_SPVCACHE_OFF=1 NVMTL_FCCACHE_OFF=1 NVMTL_REFLCACHE_OFF=1 NM_TEST_PLUGIN=<dir>/NVMTLDriver \
//     ./cafixed_test <outprefix>      -> <outprefix>.bgra8 (W*H*4) and <outprefix>.rgba16f (W*H*8), rc 0
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>

enum { W = 1024, H = 768 };

// Deterministic patterned contents (gradients + checker), so sampling and filtering show in the pixels.
static IOSurfaceRef pattern_bgra(int w, int h, int seed)
{
    IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)@{(id)kIOSurfaceWidth:@(w), (id)kIOSurfaceHeight:@(h),
        (id)kIOSurfaceBytesPerElement:@4, (id)kIOSurfacePixelFormat:@((uint32_t)'BGRA')});
    IOSurfaceLock(s, 0, NULL);
    uint8_t *b = IOSurfaceGetBaseAddress(s); size_t rb = IOSurfaceGetBytesPerRow(s);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        uint8_t *p = b + y * rb + x * 4; int chk = ((x >> 3) ^ (y >> 3)) & 1;
        p[0] = (uint8_t)(x * 255 / w); p[1] = (uint8_t)(y * 255 / h); p[2] = (uint8_t)(chk ? 220 : 40 + seed * 30);
        p[3] = (uint8_t)(x < w / 8 ? 128 : 255);   // a translucent strip: premultiplied alpha paths
        if (p[3] == 128) { p[0] /= 2; p[1] /= 2; p[2] /= 2; }
    }
    IOSurfaceUnlock(s, 0, NULL);
    return s;
}
static uint16_t f2h(float f) { __fp16 h = (__fp16)f; uint16_t u; memcpy(&u, &h, 2); return u; }
static IOSurfaceRef pattern_rgbah(int w, int h)
{
    IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)@{(id)kIOSurfaceWidth:@(w), (id)kIOSurfaceHeight:@(h),
        (id)kIOSurfaceBytesPerElement:@8, (id)kIOSurfacePixelFormat:@((uint32_t)'RGhA')});
    if (!s) return NULL;
    IOSurfaceLock(s, 0, NULL);
    uint8_t *b = IOSurfaceGetBaseAddress(s); size_t rb = IOSurfaceGetBytesPerRow(s);
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        uint16_t *p = (uint16_t *)(b + y * rb + x * 8);
        p[0] = f2h(1.6f * x / w); p[1] = f2h((float)y / h); p[2] = f2h(0.5f + 0.5f * sinf(x * 0.05f)); p[3] = f2h(1);
    }
    IOSurfaceUnlock(s, 0, NULL);
    return s;
}
static CGColorRef rgba(double r, double g, double b, double a) { return CGColorCreateGenericRGB(r, g, b, a); }
static id cafilter(NSString *type)
{
    Class c = NSClassFromString(@"CAFilter");
    return c ? ((id(*)(id, SEL, id))objc_msgSend)(c, NSSelectorFromString(@"filterWithType:"), type) : nil;
}

static CALayer *scene(NSMutableArray *keep)
{
    CALayer *root = [CALayer layer]; root.frame = CGRectMake(0, 0, W, H); root.backgroundColor = rgba(0.15, 0.2, 0.3, 1);
    // 1: image windows, corner radius + masksToBounds, border, opacity, shadow (path and alpha-derived)
    for (int i = 0; i < 4; i++) {
        IOSurfaceRef s = pattern_bgra(300, 200, i); [keep addObject:(__bridge id)s]; CFRelease(s);
        CALayer *l = [CALayer layer]; l.frame = CGRectMake(20 + i * 240, 520 - i * 30, 300, 200);
        l.contents = (__bridge id)s; l.cornerRadius = 6 + i * 6; l.masksToBounds = YES;
        l.borderWidth = i; l.borderColor = rgba(1, 1, 0, 0.8); l.opacity = i == 2 ? 0.6f : 1;
        l.shadowOpacity = 0.5f; l.shadowRadius = 4 + i * 4; l.shadowOffset = CGSizeMake(0, -6);
        if (i & 1) l.shadowPath = CGPathCreateWithRect(CGRectMake(0, 0, 300, 200), NULL);
        if (i == 3) { l.magnificationFilter = kCAFilterNearest; l.contentsRect = CGRectMake(0.1, 0.2, 0.3, 0.3); }
        if (i == 1) { l.minificationFilter = kCAFilterTrilinear; l.bounds = CGRectMake(0, 0, 120, 80); }
        [root addSublayer:l];
    }
    // 2: gradients
    CAGradientLayer *g = [CAGradientLayer layer]; g.frame = CGRectMake(20, 20, 300, 160);
    g.colors = @[(__bridge id)rgba(1, 0, 0, 1), (__bridge id)rgba(0, 1, 0, 0.5), (__bridge id)rgba(0, 0, 1, 1)];
    g.locations = @[@0, @0.4, @1]; g.startPoint = CGPointMake(0, 0); g.endPoint = CGPointMake(1, 1); g.cornerRadius = 20;
    [root addSublayer:g];
    CAGradientLayer *rg = [CAGradientLayer layer]; rg.frame = CGRectMake(340, 20, 200, 160); rg.type = kCAGradientLayerRadial;
    rg.colors = @[(__bridge id)rgba(1, 1, 1, 1), (__bridge id)rgba(0.2, 0, 0.4, 0)]; rg.startPoint = CGPointMake(0.5, 0.5); rg.endPoint = CGPointMake(1, 1);
    [root addSublayer:rg];
    // 3: text
    CATextLayer *t = [CATextLayer layer]; t.frame = CGRectMake(560, 20, 440, 40); t.string = @"fixed_frag render check 0123 AaBb";
    t.fontSize = 22; t.foregroundColor = rgba(1, 1, 1, 1); t.contentsScale = 2; [root addSublayer:t];
    // 4: blend-mode compositing filters over a patterned layer
    IOSurfaceRef bs = pattern_bgra(460, 180, 3); [keep addObject:(__bridge id)bs]; CFRelease(bs);
    CALayer *base = [CALayer layer]; base.frame = CGRectMake(560, 80, 460, 180); base.contents = (__bridge id)bs; [root addSublayer:base];
    NSArray *modes = @[@"multiplyBlendMode", @"screenBlendMode", @"overlayBlendMode", @"colorDodgeBlendMode",
                       @"differenceBlendMode", @"plusL", @"plusD", @"luminosityBlendMode"];
    for (NSUInteger i = 0; i < modes.count; i++) {
        CALayer *m = [CALayer layer]; m.frame = CGRectMake(570 + (i % 4) * 110, 90 + (i / 4) * 85, 100, 75);
        m.backgroundColor = rgba(0.9 - 0.1 * i, 0.3 + 0.08 * i, 0.5, 0.8); m.cornerRadius = 8;
        id f = cafilter(modes[i]); if (f) m.compositingFilter = f;
        [base addSublayer:m];
    }
    // 5: CA filters on layers (blur, colour matrix, invert, vibrant-ish), each over its own image
    NSArray *fl = @[@"gaussianBlur", @"colorInvert", @"colorMonochrome", @"colorSaturate"];
    for (NSUInteger i = 0; i < fl.count; i++) {
        IOSurfaceRef s = pattern_bgra(110, 90, (int)i); [keep addObject:(__bridge id)s]; CFRelease(s);
        CALayer *l = [CALayer layer]; l.frame = CGRectMake(560 + i * 115, 280, 110, 90); l.contents = (__bridge id)s;
        id f = cafilter(fl[i]);
        if (f && i == 0) [f setValue:@4 forKey:@"inputRadius"];
        if (f && i == 3) [f setValue:@1.8 forKey:@"inputAmount"];
        if (f) l.filters = @[f];
        [root addSublayer:l];
    }
    // 6: nine-slice (contentsCenter) stretched, and a mask layer
    IOSurfaceRef ns = pattern_bgra(64, 64, 2); [keep addObject:(__bridge id)ns]; CFRelease(ns);
    CALayer *nine = [CALayer layer]; nine.frame = CGRectMake(20, 200, 300, 120); nine.contents = (__bridge id)ns;
    nine.contentsCenter = CGRectMake(0.25, 0.25, 0.5, 0.5); [root addSublayer:nine];
    CALayer *masked = [CALayer layer]; masked.frame = CGRectMake(340, 200, 200, 120); masked.backgroundColor = rgba(0, 0.8, 0.6, 1);
    CAGradientLayer *mask = [CAGradientLayer layer]; mask.frame = masked.bounds;
    mask.colors = @[(__bridge id)rgba(0, 0, 0, 1), (__bridge id)rgba(0, 0, 0, 0)]; masked.mask = mask; [root addSublayer:masked];
    // 7: 3D perspective (sublayerTransform m34) with a rotated image
    CALayer *p3 = [CALayer layer]; p3.frame = CGRectMake(20, 330, 520, 170);
    CATransform3D persp = CATransform3DIdentity; persp.m34 = -1.0 / 500; p3.sublayerTransform = persp;
    IOSurfaceRef ps = pattern_bgra(220, 140, 1); [keep addObject:(__bridge id)ps]; CFRelease(ps);
    CALayer *rot = [CALayer layer]; rot.frame = CGRectMake(150, 15, 220, 140); rot.contents = (__bridge id)ps;
    rot.transform = CATransform3DMakeRotation(0.7, 0.3, 1, 0); rot.edgeAntialiasingMask = kCALayerLeftEdge | kCALayerRightEdge | kCALayerTopEdge | kCALayerBottomEdge;
    rot.allowsEdgeAntialiasing = YES; [p3 addSublayer:rot]; [root addSublayer:p3];
    // 8: half-float (extended range) contents
    IOSurfaceRef hs = pattern_rgbah(200, 120);
    if (hs) { [keep addObject:(__bridge id)hs]; CFRelease(hs);
        CALayer *hl = [CALayer layer]; hl.frame = CGRectMake(560, 390, 200, 120); hl.contents = (__bridge id)hs; hl.cornerRadius = 12; hl.masksToBounds = YES;
        [root addSublayer:hl]; }
    return root;
}

static int render_to(id<MTLDevice> d, id<MTLCommandQueue> q, CALayer *root, MTLPixelFormat fmt, size_t bpp, const char *path)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> tex = [d newTextureWithDescriptor:td];
    CARenderer *r = [CARenderer rendererWithMTLTexture:tex options:@{kCARendererMetalCommandQueue: q}];
    if (!r) return 6;
    r.layer = root; r.bounds = root.frame;
    [CATransaction flush];   // the layer tree reaches the renderer's context (as carender_test does)
    for (int f = 0; f < 3; f++) {   // the scene has no animations, so the frame time does not change the pixels
        [CATransaction flush];
        [r beginFrameAtTime:CACurrentMediaTime() timeStamp:NULL];
        [r addUpdateRect:r.bounds];
        [r render];
        [r endFrame];
    }
    id<MTLBuffer> rb = [d newBufferWithLength:(NSUInteger)W * H * bpp options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
               toBuffer:rb destinationOffset:0 destinationBytesPerRow:W * bpp destinationBytesPerImage:(NSUInteger)W * H * bpp];
    [bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) { fprintf(stderr, "readback failed: %s\n", cb.error.description.UTF8String); return 7; }
    FILE *o = fopen(path, "wb"); if (!o) return 8;
    fwrite(rb.contents, 1, (size_t)W * H * bpp, o); fclose(o);
    // non-blank check: the scene covers the frame with non-background colours
    size_t nonzero = 0; const uint8_t *px = rb.contents;
    for (size_t i = 0; i < (size_t)W * H * bpp; i++) nonzero += px[i] != 0;
    printf("%s: %zu of %zu bytes non-zero\n", path, nonzero, (size_t)W * H * bpp);
    return nonzero ? 0 : 9;
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: cafixed_test <outprefix>\n"); return 2; }
    const char *plugin = getenv("NM_TEST_PLUGIN");
    void *h = plugin ? dlopen(plugin, RTLD_NOW | RTLD_LOCAL) : NULL;
    if (!h) { fprintf(stderr, "no plugin: %s\n", dlerror()); return 3; }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel")); if (!svc) return 4;
    id<MTLDevice> d = ((id(*)(id, SEL, mach_port_t))objc_msgSend)([NSClassFromString(@"NVMTLDevice") alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    if (!d) return 5;
    id<MTLCommandQueue> q = [d newCommandQueue];
    NSMutableArray *keep = [NSMutableArray array];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    CALayer *root = scene(keep);
    [CATransaction commit]; [CATransaction flush];
    char p[1024]; int rc;
    snprintf(p, sizeof p, "%s.bgra8", argv[1]);
    if ((rc = render_to(d, q, root, MTLPixelFormatBGRA8Unorm, 4, p))) return rc;
    snprintf(p, sizeof p, "%s.rgba16f", argv[1]);
    if ((rc = render_to(d, q, root, MTLPixelFormatRGBA16Float, 8, p))) return rc;
    printf("ok\n");
    return 0;
} }
