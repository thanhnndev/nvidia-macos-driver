/*
 * NullMoth NVIDIA driver for macOS
 * Copyright (c) 2026 NullMoth Systems.
 * SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
 */

@interface NVMTLQueueReservation : NSObject { @public __weak NVMTLCommandBuffer *buffer; } @end
@implementation NVMTLQueueReservation @end
@interface NVMTLSubmissionPart : NSObject {
@public
    nvk_cmdbuf commands;
    NSSet *resources, *surfaces;
    NSArray *scratch;
    id waitEvent, signalEvent;
    uint64_t value;
    unsigned encoders;
    NSArray *signals;
    nvmtl_inflight *inflight;
    int aheadFailed;
    BOOL waitFolded;
    BOOL aheadEmpty;
    NSArray<NVMTLBuffer *> *copyInputs;
    BOOL copyInputsPrepared, hasHostCopies;
}
@end
static _Atomic unsigned gsub_inflight;
static _Atomic unsigned long long gsub_ahead, gsub_peak;
static NSMutableArray *nvmtl_quarantined_parts;
static int nvmtl_gsub_finish(NVMTLSubmissionPart *part) {
    nvmtl_inflight *const f = part->inflight;
    part->inflight = NULL;
    const int r = nvmtl_vk_submit_finish(f);
    atomic_fetch_sub(&gsub_inflight, 1);
    if (r == 0) nvmtl_vk_inflight_free(f);
    return r;
}
@interface NVMTLPendingSurfaceWrite : NSObject {
@public __weak NVMTLCommandBuffer *buffer; __weak NVMTLTexture *texture; uint32_t seed;
}
@end
@implementation NVMTLPendingSurfaceWrite @end
// Queue keys and command-buffer references are weak. An abandoned recording is
// never registered; completion removes committed entries without retaining VRAM.
static NSMapTable *nvmtl_surface_writers;
static NSString *nvmtl_surface_writer_key(NVMTLTexture *t) {
    return [NSString stringWithFormat:@"%u:%lu", (unsigned)IOSurfaceGetID(t->_surf), (unsigned long)t->_plane];
}
static BOOL nvmtl_surface_pending_write(NVMTLCommandBuffer *cb, NVMTLTexture *t) {
    if (!cb || !t || !t->_surf) return NO;
    @synchronized ([NVMTLCommandBuffer class]) {
        NSString *key = nvmtl_surface_writer_key(t);
        for (id queue in nvmtl_surface_writers.keyEnumerator) {
            NSDictionary *writes = [nvmtl_surface_writers objectForKey:queue];
            NVMTLPendingSurfaceWrite *write = writes[key];
            NVMTLCommandBuffer *writer = write ? write->buffer : nil;
            NVMTLTexture *backing = write ? write->texture : nil;
            const BOOL sameBacking = backing && (backing == t || (backing->_vramOn && t->_vramOn));
            if (writer && writer != cb && sameBacking && write->seed == IOSurfaceGetSeed(t->_surf)) return YES;
        }
        return NO;
    }
}
static void nvmtl_surface_register_writes(NVMTLCommandBuffer *cb) {
    // The same lock as pending_write and finish_writes, taken here too: the map is shared with the completion thread, and
    // its one caller holding this (recursive) lock today must not be what keeps WindowServer's heap intact.
    @synchronized ([NVMTLCommandBuffer class]) {
        if (!nvmtl_surface_writers) nvmtl_surface_writers = [NSMapTable weakToStrongObjectsMapTable];
        NSMutableDictionary *writes = [nvmtl_surface_writers objectForKey:cb->_queue];
        nvmtl_vk_surface_seed_batch_begin();    // one seed move per surface, not per plane texture
        for (NVMTLSubmissionPart *part in cb->_parts) for (NVMTLTexture *t in part->surfaces) {
            if (!t->_surf) continue;
            // review of 4b2835e, finding 2: move a host-imported multi-plane surface's seed at commit too, so a reader that
            // submits before our completion bump (nvmtlSurfaceOut) sees a new seed and copies (its watched shadow)
            if (t->_hostOn && !t->_hostRO) (void)nvmtl_vk_surface_seed_bump((void *)t->_surf);
            if (!writes) { writes = [NSMutableDictionary new]; [nvmtl_surface_writers setObject:writes forKey:cb->_queue]; }
            NVMTLPendingSurfaceWrite *write = [NVMTLPendingSurfaceWrite new];
            write->buffer = cb; write->texture = t; write->seed = IOSurfaceGetSeed(t->_surf);
            writes[nvmtl_surface_writer_key(t)] = write;
        }
        nvmtl_vk_surface_seed_batch_end();
    }
}
static void nvmtl_surface_finish_writes(NVMTLCommandBuffer *cb) {
    @synchronized ([NVMTLCommandBuffer class]) {
        NSMutableDictionary *writes = [nvmtl_surface_writers objectForKey:cb->_queue];
        for (NSString *key in [writes.allKeys copy]) {
            NVMTLPendingSurfaceWrite *write = writes[key];
            if (!write->buffer || write->buffer == cb) [writes removeObjectForKey:key];
        }
        if (!writes.count) [nvmtl_surface_writers removeObjectForKey:cb->_queue];
    }
}


// Fence-ordered swap (NMXAccel debug.nmxaccel_fence_wait). In WindowServer every IOSurface a command buffer writes gets
// IOSurfaceSetValue("NMXFencePending", n) at commit and ("NMXFenceDone", n) once its work completed and its pixels are in
// the surface. NMXAccel's display pipe waits for done >= pending before it copies the surface to the panel, so
// commitAndWaitUntilSubmitted no longer has to wait for completion. NVMTL_NMX_FENCE=0 turns it off here.
#include <sys/sysctl.h>
static BOOL nvmtl_nmx_fence_on(void) {
    static int ws = -1;
    if (ws < 0) {
        const char *e = getenv("NVMTL_NMX_FENCE");
        ws = (getprogname() && !strcmp(getprogname(), "WindowServer") && !(e && e[0] == '0')) ? 1 : 0;
        if (e && e[0] == '2') ws = 2;   // test: mark surfaces in any process, whatever the sysctl says
    }
    if (!ws) return NO;
    if (ws == 2) return YES;
    // Called on every commit (WindowServer: every frame). The sysctl is a runtime toggle, so re-read it at most once a
    // second instead of on each commit (it was ~1 % of WindowServer's main thread in __sysctl).
    static _Atomic int cachedOn = -1;
    static _Atomic uint64_t nextRead;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    BOOL on;
    if (cachedOn >= 0 && now < nextRead) {
        on = cachedOn == 1;
    } else {
        int v = 0; size_t n = sizeof v;
        on = sysctlbyname("debug.nmxaccel_fence_wait", &v, &n, NULL, 0) == 0 && v == 1;
        cachedOn = on ? 1 : 0;
        nextRead = now + 1000000000ull;   // 1 s
    }
    static int said = -1;
    if (said != on) { said = on;
        nvlog("commit: fence-ordered swap %s (debug.nmxaccel_fence_wait %s, NVMTL_NMX_FENCE=%s)",
              on ? "ON - WindowServer returns once submitted, NMXAccel waits for NMXFenceDone" : "off - WindowServer waits for completion",
              on ? "1" : "not 1", getenv("NVMTL_NMX_FENCE") ?: "unset"); }
    return on;
}
static _Atomic unsigned long long gNmxFenceSeq;
static NSMapTable *nvmtl_nmx_fence_done;   // IOSurface (weak) -> NSNumber: the highest NMXFenceDone written
static void nvmtl_nmx_fence_mark(NVMTLCommandBuffer *cb) {
    cb->_nmxFence = nil; cb->_nmxFenced = NO; cb->_nmxSubSent = NO; cb->_nmxLastSurfPart = -1;
    if (!nvmtl_nmx_fence_on()) return;
    for (NSUInteger i = 0; i < cb->_parts.count; i++) {
        NVMTLSubmissionPart *part = cb->_parts[i];
        if ([part isKindOfClass:[NVMTLSubmissionPart class]] && part->surfaces.count) cb->_nmxLastSurfPart = (NSInteger)i;
    }
    NSMutableSet *seen = [NSMutableSet new];
    for (NVMTLSubmissionPart *part in cb->_parts) for (NVMTLTexture *t in part->surfaces) {
        if (!t->_surf || [seen containsObject:(__bridge id)t->_surf]) continue;
        [seen addObject:(__bridge id)t->_surf];
        const unsigned long long n = atomic_fetch_add(&gNmxFenceSeq, 1) + 1;
        // WS-CPU 9.3: NMXFencePending is no longer written here. It goes out with NMXFenceSubmitted in ONE IOSurface call
        // when the last surface-writing part is submitted on this thread (submit-ahead, WindowServer's normal case), or
        // alone at the end of nvmtlSubmitWithEvents otherwise: either way before commit returns, so before the swap.
        // The commit time (frame-path trace, FRAME-PATH.md section 7) is taken now and written with it.
        if (!cb->_nmxFence) cb->_nmxFence = [NSMutableArray new];
        [cb->_nmxFence addObject:@[(__bridge id)t->_surf, @(n), @(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))]];
    }
    cb->_nmxFenced = cb->_nmxFence.count != 0;
    cb->_nmxPendSent = NO;
}
// WS-CPU cut 1 item 1 (NVMTL_NMX_FENCE_CALL=1, default off): the marks go to NMXAccel's fence table in ONE call on an
// NMXDrmClient connection (selector 3, kexts/NVRM/accel/nmx/nmx_fence_table.h; the ABI below must stay identical)
// instead of one IOSurfaceSetValues per surface. NMXAccel reads the table first and the properties otherwise.
// The contract: ANY pause closes the NMDR connection, and NMXAccel's clientClose then drops every row this process owns.
// While calls are paused every mark goes to the IOSurface properties, so no row may survive the pause: a surviving row
// (Pending/Done from before it) would win over the newer property values and let a frame flip before its GPU work is
// done. After the next gate read a call opens a new connection and starts from an empty set of rows.
//  - A failed call sends that publish's marks to the properties (all of them, also those of an earlier chunk the table
//    took) and pauses calls until the next gate read, whatever the error: kIOReturnNoSpace (every row in flight),
//    kIOReturnUnsupported (the gate went 0), kIOReturnNotPrivileged (not WindowServer at gate 1), kIOReturnBadArgument
//    (an NMXAccel without selector 3), or no connection. Nothing is latched.
//  - debug.nmxaccel_fence_table is read at most once a second (as debug.nmxaccel_fence_wait is): while it reads 0 (or is
//    missing) no call is made (a pause like the others), and a 0 -> 1 write is picked up within a second (that write
//    also clears the kernel table).
//  - A denied process costs one connection open and one call a second.
// After a resume, mixing is safe: rows start empty, NMXAccel falls back per key, and every seq is new (gNmxFenceSeq only
// grows), so a key read from a property is never newer than the same key written to the table afterwards.
// NVMTL_NMX_FENCE_CALL_SIM (tests only, no kernel call and no sysctl; the connection is simulated, opened on the first
// call after a pause and closed by every pause, both logged): "ok" = every call succeeds, "refuse=N" = from call N on
// every call fails with NoSpace (each pause lasts until the next attempt: there is no gate read in SIM),
// "gateoff=N:M" = calls N..M (attempts, counted while paused too) see gate 0.
#include <IOKit/IOKitLib.h>
enum { NVMTL_FCALL_SEL = 3, NVMTL_FCALL_MAX = 16 };
enum { NVMTL_FCALL_PENDING = 1, NVMTL_FCALL_SUBMITTED = 2, NVMTL_FCALL_DONE = 4 };
struct nvmtl_fcall_entry { uint32_t surfaceID, flags; uint64_t seq, tNs, gpuEndNs; };
struct nvmtl_fcall { uint32_t version, n; struct nvmtl_fcall_entry e[NVMTL_FCALL_MAX]; };
_Static_assert(sizeof(struct nvmtl_fcall_entry) == 32, "NMXAccel fence call ABI");
static int gNmxFcall = -1;            /* -1 unread, 0 off (environment), 1 on */
static io_connect_t gNmxFcallConn;
static int gNmxFcallSim;              /* 0 kernel, 1 ok, 2 refuse from call gNmxFcallSimAt, 3 gate 0 for calls At..To */
static unsigned long long gNmxFcallSimAt, gNmxFcallSimTo;
static _Atomic unsigned long long gNmxFcallCalls, gNmxFcallEntries, gNmxFcallMarks, gNmxFcallFailed, gNmxFcallPausedPub;
/* gate cache; caller holds @synchronized([NVMTLCommandBuffer class]) */
static int gNmxFcallGate = -1;        /* last debug.nmxaccel_fence_table read (0 also when missing), -1 none yet */
static uint64_t gNmxFcallNextRead;    /* CLOCK_UPTIME_RAW ns of the next read */
static const char *gNmxFcallPause;    /* why calls are paused until the next read (NULL = not paused) */
static const char *gNmxFcallSaid;     /* the pause reason last logged; cleared (and "resumed" logged) by a call that works */
static BOOL nvmtl_nmx_fcall_on(void) {
    if (gNmxFcall < 0) {
        const char *e = getenv("NVMTL_NMX_FENCE_CALL");
        gNmxFcall = (e && e[0] == '1') ? 1 : 0;
        const char *sim = getenv("NVMTL_NMX_FENCE_CALL_SIM");
        if (sim && !strcmp(sim, "ok")) gNmxFcallSim = 1;
        else if (sim && !strncmp(sim, "refuse=", 7)) { gNmxFcallSim = 2; gNmxFcallSimAt = strtoull(sim + 7, NULL, 10); }
        else if (sim && !strncmp(sim, "gateoff=", 8)) {
            char *end = NULL; gNmxFcallSim = 3; gNmxFcallSimAt = strtoull(sim + 8, &end, 10);
            gNmxFcallSimTo = (end && *end == ':') ? strtoull(end + 1, NULL, 10) : gNmxFcallSimAt;
        }
        if (gNmxFcall) nvlog("commit: fence marks through NMXAccel's fence table while debug.nmxaccel_fence_table is "
                             "on (NVMTL_NMX_FENCE_CALL=1, gate re-read once a second%s%s)", sim ? "; simulated: " : "", sim ?: "");
    }
    return gNmxFcall == 1;
}
static int gNmxFcallSimConn;          /* SIM: the simulated connection is open */
static unsigned long long gNmxFcallOpens, gNmxFcallCloses;
/* every pause: close the connection, so NMXAccel drops every row of this process (see the contract above) */
static void nvmtl_nmx_fcall_pause(const char *why, kern_return_t kr) {
    BOOL closed = NO;
    if (gNmxFcallSim) { if (gNmxFcallSimConn) { gNmxFcallSimConn = 0; closed = YES; } }
    else if (gNmxFcallConn) { IOServiceClose(gNmxFcallConn); gNmxFcallConn = 0; closed = YES; }
    if (closed) gNmxFcallCloses++;
    if (gNmxFcallSaid != why || (closed && !(gNmxFcallCloses & (gNmxFcallCloses - 1))))   /* new reason, or 1st/2nd/4th.. close */
        nvlog("commit: fence table calls paused (%s, 0x%08x)%s - marks go to IOSurface properties until the gate reads "
              "on again (%llu calls, %llu surface marks sent before; %llu opens, %llu closes)", why, kr,
              closed ? ", connection closed: NMXAccel drops this process's rows" : "", (unsigned long long)gNmxFcallCalls,
              (unsigned long long)gNmxFcallEntries, gNmxFcallOpens, gNmxFcallCloses);
    gNmxFcallSaid = gNmxFcallPause = why;
}
/* YES when a call may be made now: the gate read (cached for a second) is on and no failure paused calls since it */
static BOOL nvmtl_nmx_fcall_gate(unsigned long long attempt) {
    if (gNmxFcallSim) {
        const BOOL off = gNmxFcallSim == 3 && attempt >= gNmxFcallSimAt && attempt <= gNmxFcallSimTo;
        if (off) { nvmtl_nmx_fcall_pause("simulated gate 0", kIOReturnUnsupported); return NO; }
    } else {
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (gNmxFcallGate < 0 || now >= gNmxFcallNextRead) {
            int v = 0; size_t n = sizeof v;
            gNmxFcallGate = (sysctlbyname("debug.nmxaccel_fence_table", &v, &n, NULL, 0) == 0 && v != 0) ? 1 : 0;
            gNmxFcallNextRead = now + 1000000000ull;
            if (gNmxFcallGate) gNmxFcallPause = NULL;   /* try again; a failure pauses until the next read */
        }
        if (!gNmxFcallGate) { nvmtl_nmx_fcall_pause("debug.nmxaccel_fence_table is 0 or missing", kIOReturnUnsupported); return NO; }
        if (gNmxFcallPause) return NO;          /* a failure paused calls until the next read */
        return YES;
    }
    gNmxFcallPause = NULL;
    return YES;
}
/* caller holds @synchronized([NVMTLCommandBuffer class]); YES = the kernel has every entry */
static BOOL nvmtl_nmx_fcall_send(struct nvmtl_fcall *c) {
    if (!nvmtl_nmx_fcall_on() || !c->n) return NO;
    const unsigned long long k = atomic_fetch_add(&gNmxFcallCalls, 1) + 1;   /* attempts, paused ones included */
    if (!nvmtl_nmx_fcall_gate(k)) { atomic_fetch_add(&gNmxFcallPausedPub, 1); return NO; }
    kern_return_t kr;
    if (gNmxFcallSim) {
        if (!gNmxFcallSimConn) { gNmxFcallSimConn = 1; gNmxFcallOpens++; }
        kr = (gNmxFcallSim == 2 && k >= gNmxFcallSimAt) ? kIOReturnNoSpace : KERN_SUCCESS;
    } else {
        if (!gNmxFcallConn) {
            io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
            kr = svc ? IOServiceOpen(svc, mach_task_self(), 0x4E4D4452u /* 'NMDR' */, &gNmxFcallConn) : kIOReturnNotFound;
            if (svc) IOObjectRelease(svc);
            if (kr != KERN_SUCCESS) { gNmxFcallConn = 0; nvmtl_nmx_fcall_pause("no NMDR connection", kr); return NO; }
            gNmxFcallOpens++;
        }
        c->version = 1;
        kr = IOConnectCallStructMethod(gNmxFcallConn, NVMTL_FCALL_SEL, c, 8 + 32 * (size_t)c->n, NULL, NULL);
    }
    if (kr != KERN_SUCCESS) {
        atomic_fetch_add(&gNmxFcallFailed, 1);
        /* any failure pauses, and the pause closes the connection (all of this process's rows dropped) */
        nvmtl_nmx_fcall_pause(kr == kIOReturnNoSpace ? "table full (every row in flight)"
                              : kr == kIOReturnUnsupported ? "debug.nmxaccel_fence_table went 0"
                              : kr == kIOReturnNotPrivileged ? "not WindowServer at gate 1"
                              : kr == kIOReturnBadArgument ? "NMXAccel has no selector 3 (or refused the call)"
                              : "call failed", kr);
        if (kr == kIOReturnUnsupported) gNmxFcallGate = 0;   /* known off until the next read */
        return NO;
    }
    const unsigned long long ok = atomic_fetch_add(&gNmxFcallEntries, c->n) + c->n;
    if (gNmxFcallSaid) {
        nvlog("commit: fence table calls resumed (call %llu, new connection: open %llu; %llu publishes went to properties "
              "while paused)", k, gNmxFcallOpens, (unsigned long long)gNmxFcallPausedPub);
        gNmxFcallSaid = NULL;
    }
    if (k == 1 || !(k & (k - 1)) || !(k & 0xFFFF))
        nvlog("commit: fence table: %llu calls, %llu surface marks (%llu IOSurfaceSetValues saved), %llu failed, "
              "%llu publishes while paused", k, ok, ok, (unsigned long long)gNmxFcallFailed,
              (unsigned long long)gNmxFcallPausedPub);
    return YES;
}
/* marks = [surface, seq, time] arrays; YES when the table took all of them (else the caller writes properties) */
static BOOL nvmtl_nmx_fcall_marks(NSArray *marks, uint32_t flags, const uint64_t *tOverride, uint64_t gpuEnd) {
    if (!nvmtl_nmx_fcall_on()) return NO;
    struct nvmtl_fcall c; memset(&c, 0, sizeof c);
    for (NSArray *m in marks) {
        struct nvmtl_fcall_entry *e = &c.e[c.n++];
        e->surfaceID = IOSurfaceGetID((__bridge IOSurfaceRef)m[0]);
        e->flags = flags;
        e->seq = [m[1] unsignedLongLongValue];
        e->tNs = tOverride ? *tOverride : (flags & NVMTL_FCALL_PENDING) ? [m[2] unsignedLongLongValue] : 0;
        e->gpuEndNs = gpuEnd;
        if (!e->surfaceID) return NO;
        if (c.n == NVMTL_FCALL_MAX) { if (!nvmtl_nmx_fcall_send(&c)) return NO; c.n = 0; }
    }
    if (c.n && !nvmtl_nmx_fcall_send(&c)) return NO;
    atomic_fetch_add(&gNmxFcallMarks, marks.count);
    return YES;
}
static _Atomic unsigned long long gNmxPendMerged, gNmxPendAlone;
/* Writes NMXFencePending (once per command buffer) and, with submitted, NMXFenceSubmitted in the same call. */
static void nvmtl_nmx_fence_publish(NVMTLCommandBuffer *cb, BOOL submitted) {
    @synchronized ([NVMTLCommandBuffer class]) {
        NSArray *marks = cb->_nmxFence;
        if (!marks.count || (cb->_nmxPendSent && (!submitted || cb->_nmxSubSent))) return;
        const BOOL pend = !cb->_nmxPendSent;
        if (!nvmtl_nmx_fcall_marks(marks, (pend ? NVMTL_FCALL_PENDING : 0) | (submitted ? NVMTL_FCALL_SUBMITTED : 0), NULL, 0))
        for (NSArray *m in marks) {
            NSDictionary *v = pend && submitted ? @{ @"NMXFencePending": m[1], @"NMXFencePendingT": m[2], @"NMXFenceSubmitted": m[1] }
                            : pend ? @{ @"NMXFencePending": m[1], @"NMXFencePendingT": m[2] }
                            : @{ @"NMXFenceSubmitted": m[1] };
            IOSurfaceSetValues((__bridge IOSurfaceRef)m[0], (__bridge CFDictionaryRef)v);
        }
        cb->_nmxPendSent = YES;
        if (submitted) cb->_nmxSubSent = YES;
        if (pend) {     /* a Submitted-only publish does not move the counts: no repeated census line (review of 97e286e) */
            atomic_fetch_add(submitted ? &gNmxPendMerged : &gNmxPendAlone, 1);
            const unsigned long long k = gNmxPendMerged + gNmxPendAlone;
            if (k == 1 || !(k & (k - 1)) || !(k & 0xFFFF))
                nvlog("commit: fence marks: %llu with NMXFenceSubmitted in one call, %llu Pending alone (part not yet submitted)",
                      (unsigned long long)gNmxPendMerged, (unsigned long long)gNmxPendAlone);
        }
    }
}
// out-31 (FRAME-PATH row 1): NMXGPU records each CS job's fence against the IOSurfaces it writes, and NMXAccel lets the
// display commit wait for it in the kernel - but only for a frame whose CS is already in the kernel. "Scheduled" is
// marked before the CS ioctl and a surface may be written by a later part, so after the last part that writes a marked
// surface has passed vkQueueSubmit (the CS ioctl; RADV on amdgpu submits immediately) this writes
// NMXFenceSubmitted = n. NMXAccel flips with the kernel fence only when NMXFenceSubmitted >= NMXFencePending; otherwise
// it waits for NMXFenceDone as before. Runs on the submitting thread, not the completion thread.
static void nvmtl_nmx_fence_submitted(NVMTLCommandBuffer *cb, NSInteger partIndex) {
    if (cb->_nmxSubSent || !cb->_nmxFence.count || partIndex < cb->_nmxLastSurfPart) return;
    nvmtl_nmx_fence_publish(cb, YES);
}
static void nvmtl_nmx_fence_done_all(NVMTLCommandBuffer *cb, double gpuEndSeconds) {
    NSArray *marks;
    @synchronized ([NVMTLCommandBuffer class]) { marks = cb->_nmxFence; cb->_nmxFence = nil; }
    if (!marks.count) return;
    @synchronized ([NVMTLCommandBuffer class]) {
        if (!nvmtl_nmx_fence_done) nvmtl_nmx_fence_done = [NSMapTable weakToStrongObjectsMapTable];
        NSMutableArray *fresh = [NSMutableArray arrayWithCapacity:marks.count];
        for (NSArray *m in marks) {
            id surf = m[0]; NSNumber *n = m[1];
            NSNumber *was = [nvmtl_nmx_fence_done objectForKey:surf];
            if (was && was.unsignedLongLongValue >= n.unsignedLongLongValue) continue;
            [nvmtl_nmx_fence_done setObject:n forKey:surf];
            [fresh addObject:m];
        }
        const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (fresh.count && nvmtl_nmx_fcall_marks(fresh, NVMTL_FCALL_DONE, &nowNs,
                                                 gpuEndSeconds > 0 ? (unsigned long long)(gpuEndSeconds * 1e9) : 0ull)) return;
        for (NSArray *m in fresh) {
            id surf = m[0]; NSNumber *n = m[1];
            // frame-path trace: when this thread saw the fence, and the GPU's own end time (CLOCK_UPTIME_RAW ns, 0 = none)
            IOSurfaceSetValues((__bridge IOSurfaceRef)surf, (__bridge CFDictionaryRef)@{ @"NMXFenceDone": n,
                @"NMXFenceDoneT": @(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)),
                @"NMXFenceGpuEndT": @(gpuEndSeconds > 0 ? (unsigned long long)(gpuEndSeconds * 1e9) : 0ull) });
        }
    }
}

@implementation NVMTLSubmissionPart
- (void)dealloc {
    if (inflight) {
        nvlog("commit: G-SUB BUG - a part submitted ahead reached dealloc unfinished; finishing it now");
        if (nvmtl_gsub_finish(self) != 0) {
            (void)CFBridgingRetain(resources); (void)CFBridgingRetain(surfaces); (void)CFBridgingRetain(scratch);
            memset(&commands, 0, sizeof commands);
            return;
        }
    }
    if (commands.cb) nvmtl_vk_cmd_abandon(&commands);
}
@end

static NSMutableArray<NVMTLCommandBuffer *> *nvmtl_pending_buffers;
static BOOL nvmtl_pumping;
static void nvmtl_pump_buffers(void);
static BOOL nvmtl_async_commit_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_ASYNC_COMMIT"); on = !(e && e[0] == '0');
        nvlog("commit: %s (NVMTL_ASYNC_COMMIT=%s)", on ? "ASYNC (default) - execution worker, submit ahead, queue capacity enforced" : "synchronous (NVMTL_ASYNC_COMMIT=0)", e ? e : "unset"); }
    return on;
}
static _Atomic unsigned long long gSkipEmpty;
static int nvmtl_skip_empty_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_SKIP_EMPTY"); on = !(e && e[0] == '0');
        nvlog("commit: empty submission parts %s (NVMTL_SKIP_EMPTY=%s)", on ? "are NOT submitted" : "are submitted as before b78", e ? e : "unset"); }
    return on;
}

// Surface list: the command buffer holds every resource it uses until it completes (that is what keeps them alive),
// so its resource set names every IOSurface texture its commands read or write. Each one's imported allocation is added
// to this part's command buffer, which is then marked exact: its submit no longer carries every live surface.
static void nvmtl_part_list_surfaces(nvk_cmdbuf *c, NVMTLResSet *res, NSSet *surfaces, NVMTLTexture *present)
{
    if (!c || !c->cb) return;
    const int aud = nvmtl_bl_audit_on();
    void (^buf)(NVMTLBuffer *) = ^(NVMTLBuffer *b) { if (!b) return; if (aud) nvmtl_vk_audit_listed(c, &b->_b);
                                                     if (b->_hostSL) nvmtl_vk_cmd_use_surface(c, &b->_b); };
    void (^use)(id) = ^(id o) {
        if ([o isKindOfClass:[NVMTLBuffer class]]) { buf((NVMTLBuffer *)o); return; }
        if (![o isKindOfClass:[NVMTLTexture class]]) return;
        NVMTLTexture *r = (NVMTLTexture *)o;
        for (NVMTLTexture *v = r; v; v = v->_parent) if (v->_backBuf) buf(v->_backBuf);   // a texture on a buffer's pages
        while (r->_parent) r = r->_parent;
        if (r->_hostOn && r->_hostSL) { if (aud) nvmtl_vk_audit_listed(c, &r->_hostBuf); nvmtl_vk_cmd_use_surface(c, &r->_hostBuf); }
    };
    for (id o in res) use(o);
    for (id o in surfaces) use(o);
    if (present) use(present);
    if (aud) nvmtl_vk_audit_check(c, "seal");
    nvmtl_vk_cmd_exact(c);
}

@implementation NVMTLCommandBuffer (EventSubmission)
- (void)nvmtlReserveQueue {
    if (_reservation) return;
    NVMTLQueueReservation *r = [NVMTLQueueReservation new]; r->buffer = self;
    _reservation = r;
    if (!_queue->_reservations) _queue->_reservations = [NSMutableArray new];
    [_queue->_reservations addObject:r];
}
- (void)nvmtlReleaseReservation {
    if (_reservation) [_queue->_reservations removeObjectIdenticalTo:_reservation];
    _reservation = nil;
}
- (void)nvmtlSealPartWithSignal:(id)event value:(uint64_t)value restart:(BOOL)restart {
    if (!_parts) _parts = [NSMutableArray new];
    nvmtl_g79_flush(self);
    NVMTLSubmissionPart *part = [NVMTLSubmissionPart new];
    part->commands = _c;
    memset(&_c, 0, sizeof(_c));
    part->resources = [(NVMTLResSet *)_resources nvmtlTakeAll]; part->surfaces = [_surfDirty copy];
    nvmtl_part_list_surfaces(&part->commands, part->resources, part->surfaces, _present);
    // Another process may read an IOSurface once its writer is scheduled, and nothing orders its queue after ours.
    static int after = -1; if (after < 0) { const char *e = getenv("NVMTL_SCHEDULE_AFTER_SURFACE_WRITES"); after = e && e[0] == '1'; }
    NVMTLTexture *drawable = _present ? (_present->_parent ?: _present) : nil;
    for (NVMTLTexture *s in part->surfaces) if (after && s != drawable) _scheduleAfterPublish = YES;
    part->scratch = [_scratch copy]; part->signalEvent = event; part->value = value;
    part->encoders = _nEnc - _nEncSealed; _nEncSealed = _nEnc;
    if (_g79Sig.count) { part->signals = [_g79Sig copy]; [_g79Sig removeAllObjects]; }
    [_parts addObject:part];
    [_surfDirty removeAllObjects]; [_scratch removeAllObjects];
    // The repeated-setBytes cache points at ring chunks without owning them; the part now owns those chunks and frees
    // them when it completes, which can happen while this command buffer is still being encoded. A cache entry that
    // outlived its chunk was bound and retained again by the next identical setBytes, and the compute encoder's binding
    // table later released a freed object (mediaanalysisd under MPS convolution, endEncoding / .cxx_destruct).
    memset(_g79BRing, 0, sizeof _g79BRing); memset(_g79BLen, 0, sizeof _g79BLen);
    // Recording goes on after this seal, and the encoders' binding tables still name these resources by raw Vulkan
    // handle: a later dispatch snapshots them again without rebinding. The command buffer keeps holding them until it
    // completes, as Metal's do. WAS: only the part held them, so a texture the app had released died when that part
    // completed and the next dispatch wrote its destroyed image view (NVK abort in get_sampled_image_view_desc under
    // nvk_UpdateDescriptorSets: mediaanalysisd, Safari, wallpapers).
    if (restart) for (id o in (NVMTLResSet *)part->resources) [(NVMTLResSet *)_resources addObject:o];
    if (restart && nvmtl_vk_cmd_begin(&_queue->_q, &_c)) {
        _cbError = [NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorOutOfMemory
            userInfo:@{NSLocalizedDescriptionKey:@"Could not allocate recording after event boundary"}];
    }
}
- (void)nvmtlRecordWait:(id)event value:(uint64_t)value {
    if (!event || _committed) return;
    if (nvmtl_g79_on(NVMTL_G79_EV)) {
        BOOL self_ = NO;
        for (NSArray *p in _g79Promised) if (p[0] == event && [p[1] unsignedLongLongValue] >= value) { self_ = YES; break; }
        BOOL held = !self_ && [event respondsToSelector:@selector(signaledValue)]
            && ((uint64_t(*)(id,SEL))objc_msgSend)(event, @selector(signaledValue)) >= value;
        if (self_ || held) {
            if (_g79C2C && nvmtl_g79_on(NVMTL_G79_WFOLD)) { _g79Owed = YES; nvmtl_g79_count(G79C_WAITFOLD); }
            else if (_c.cb) { nvmtl_vk_cmd_barrier(&_c); _g79Owed = NO; _g79C2C = NO; }
            nvmtl_g79_count(self_ ? G79C_WAITSELF : G79C_WAITHELD);
            return;
        }
        nvmtl_g79_count(G79C_WAITSPLIT);
    }
    [self nvmtlSealPartWithSignal:nil value:0 restart:YES];
    NVMTLSubmissionPart *part = [NVMTLSubmissionPart new];
    part->waitEvent = event; part->value = value; [_parts addObject:part];
}
- (void)nvmtlRecordSignal:(id)event value:(uint64_t)value {
    if (!event || _committed) return;
    if (nvmtl_g79_on(NVMTL_G79_EV)) {
        if (!_g79Sig) _g79Sig = [NSMutableArray new];
        if (!_g79Promised) _g79Promised = [NSMutableArray new];
        [_g79Sig addObject:@[event, @(value)]]; [_g79Promised addObject:@[event, @(value)]];
        nvmtl_g79_count(G79C_SIGRIDE);
        return;
    }
    [self nvmtlSealPartWithSignal:event value:value restart:YES];
}
- (void)nvmtlDispatchHandlers:(NSArray *)handlers scheduled:(BOOL)scheduled {
    if (!handlers.count) return;
    dispatch_queue_t order;
    dispatch_queue_t target;
    // the class, not the queue: apps may hold @synchronized(queue) while they wait for this command buffer
    @synchronized ([NVMTLCommandQueue class]) {
        if (!_queue->_callbackOrderQueue)
            _queue->_callbackOrderQueue = dispatch_queue_create("com.nvmtl.command-callbacks", DISPATCH_QUEUE_SERIAL);
        order = _queue->_callbackOrderQueue;
        target = _queue->_completionQueue ?: dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    }
    for (NSUInteger i = 0; i < handlers.count; ++i) {
        dispatch_group_enter(_callbackGroup);
        if (scheduled) dispatch_group_enter(_scheduledGroup);
    }
    dispatch_async(order, ^{
        dispatch_sync(target, ^{
            for (MTLCommandBufferHandler handler in handlers) {
                handler(self);
                if (scheduled) dispatch_group_leave(self->_scheduledGroup);
                dispatch_group_leave(self->_callbackGroup);
            }
        });
    });
}
- (void)nvmtlMarkScheduled {
    if (_scheduleAfterPublish) return;
    [_completionCondition lock];
    if (!_wasScheduled) {
        _wasScheduled = YES; _cbstatus = MTLCommandBufferStatusScheduled;
        NSArray *handlers = [_scheduledHandlers copy]; [_scheduledHandlers removeAllObjects];
        [self nvmtlDispatchHandlers:handlers scheduled:YES];
        [_completionCondition broadcast];
    }
    [_completionCondition unlock];
}
- (void)nvmtlCollectDeviceTiming:(nvk_cmdbuf *)commands {
    if (!commands->timing.valid) { _gpuTimingInvalid = YES; return; }
    if (!_gpuTimingSeen) { _gpuTiming = commands->timing; _gpuTimingSeen = YES; }
    else {
        _gpuTiming.end_tick = commands->timing.end_tick;
        _gpuTiming.host_after_ns = commands->timing.host_after_ns;
    }
}
- (void)nvmtlFinishExecution:(NSError *)error {
    if (_scheduleAfterPublish) { _scheduleAfterPublish = NO; [self nvmtlMarkScheduled]; }
    for (NSUInteger i = _nextPart; i < _parts.count; i++) {
        NVMTLSubmissionPart *p = _parts[i];
        if (![p isKindOfClass:[NVMTLSubmissionPart class]] || !p->inflight) continue;
        int result = nvmtl_gsub_finish(p);
        if (!result) [self nvmtlCollectDeviceTiming:&p->commands];
        else _gpuTimingInvalid = YES;
        if (result == -2) {
            if (!nvmtl_quarantined_parts) nvmtl_quarantined_parts = [NSMutableArray new];
            [nvmtl_quarantined_parts addObject:p];
            _graceHold = YES;   // uncertain: whatever died after this commit stays allocated (nvmtl_grace.h)
        }
    }
    if (!error) {
        for (dispatch_block_t action in _presentations) action();
    }
    [_presentations removeAllObjects]; _present = nil;
    double deviceStart = 0, deviceEnd = 0;
    if (!error && _gpuTimingSeen && !_gpuTimingInvalid)
        (void)nvmtl_vk_interval_seconds(&_gpuTiming, &deviceStart, &deviceEnd);
    nvmtl_surface_finish_writes(self);
    nvmtl_nmx_fence_done_all(self, deviceEnd);   // after the surfaces hold the pixels (host import, or nvmtlSurfaceOut above)
    [_completionCondition lock];
    _gpuStart = deviceStart; _gpuEnd = deviceEnd;
    _legacyKernelEnd = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    _cbError = error; _cbstatus = error ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted;
    _executionDone = YES;
    [_completionCondition unlock];
    if (_fsCommitNs) nvmtl_frame_stats_cb(_fsCommitNs, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    // Its GPU work is done: resources that died after this commit may go once nothing older is in flight. Before the
    // resource list below is let go, so those deaths do not wait for this command buffer.
    if (!_graceHold) { const uint64_t g = _graceSeq; _graceSeq = 0; nvmtl_grace_complete(g); }
    [_parts removeAllObjects];
    // A finished command buffer lets go of everything only its GPU work needed: the setBytes ring and the scratch
    // buffers it filled, and any resources still listed on it. Apple's command buffers do the same. An app's
    // autorelease pool can keep thousands of finished command buffers alive during a long loop (Geekbench 7 does),
    // and holding these until the command buffer itself died filled VRAM until allocations were refused.
    [_scratch removeAllObjects]; _e78Ring = nil; _e78RingOff = 0; memset(_g79BRing, 0, sizeof _g79BRing);
    [(NVMTLResSet *)_resources removeAllObjects]; [_stTwins removeAllObjects];
    // Applications may retain completed command buffers. Pending overwrite
    // bookkeeping must not keep their IOSurfaces and VRAM alive indefinitely.
    [_surfOverwrites removeAllObjects]; _surfOverwrites = nil;
    if (!error) nvmtl_res2_cb_done(self);
    [self nvmtlReleaseCapacity];
}
- (void)nvmtlFinishCallbacks {
    [_completionCondition lock];
    NSArray *handlers = [_handlers copy]; [_handlers removeAllObjects];
    [self nvmtlDispatchHandlers:handlers scheduled:NO];
    _completionReady = YES;
    [_completionCondition broadcast]; [_completionCondition unlock];
}
static unsigned nvmtl_gsub_cap(void) {
    static int cap = -1;
    if (cap < 0) { const char *e = getenv("NVMTL_GSUB_INFLIGHT"); int v = e ? atoi(e) : 16;
        cap = v < 1 ? 1 : v > 32 ? 32 : v;
        nvlog("commit: G-SUB submit-ahead %s, at most %d parts in flight (NVMTL_GSUB_INFLIGHT=%s)",
              nvmtl_async_commit_on() && nvmtl_g79_on(NVMTL_G79_SUB) ? "ON" : "off", cap, e ? e : "unset"); }
    return (unsigned)cap;
}
static BOOL nvmtl_gsub_ahead_on(void) { return nvmtl_async_commit_on() && nvmtl_g79_on(NVMTL_G79_SUB) && nvmtl_gsub_cap(); }
static NSMapTable *nvmtl_evfold_submitted;
static _Atomic unsigned long long gEvFold, gEvFoldEmpty;
static BOOL nvmtl_evfold_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_EVFOLD"); on = !(e && e[0] == '0');
        nvlog("commit: sub1 EVFOLD %s - an event wait whose signal is already in the channel %s (NVMTL_EVFOLD=%s)",
              on ? "ON" : "off", on ? "is ordered by the channel, no CPU hold" : "is held until the CPU reads the signal", e ? e : "unset"); }
    return on;
}
static uint64_t nvmtl_evfold_promised(id event) {
    return event ? [[nvmtl_evfold_submitted objectForKey:event] unsignedLongLongValue] : 0;
}
static void nvmtl_evfold_promise(id event, uint64_t value) {
    if (!event || !nvmtl_evfold_on()) return;
    if (!nvmtl_evfold_submitted) nvmtl_evfold_submitted = [NSMapTable weakToStrongObjectsMapTable];
    if (value > nvmtl_evfold_promised(event)) [nvmtl_evfold_submitted setObject:@(value) forKey:event];
}
static void nvmtl_evfold_promise_part(NVMTLSubmissionPart *part) {
    if (part->signalEvent) nvmtl_evfold_promise(part->signalEvent, part->value);
    for (NSArray *s in part->signals) nvmtl_evfold_promise(s[0], [s[1] unsignedLongLongValue]);
}
static void nvmtl_evfold_census(_Atomic unsigned long long *c, const char *what) {
    const unsigned long long k = atomic_fetch_add(c, 1) + 1;
    if (!(k & (k - 1))) nvlog("commit: sub1 EVFOLD %llu %s", k, what);
}
static void nvmtl_gsub_census(void) {
    const unsigned long long k = atomic_load(&gsub_ahead);
    if (k & (k - 1)) return;
    uint64_t s[9]; nvmtl_vk_gsub_nvk_stats(s, 9);
    nvlog("commit: G-SUB %llu parts submitted ahead, peak %llu in flight | NVK %s submits %llu acquires %llu cpuwaits %llu slotwaits %llu fifowaits %llu deferred %llu reaped %llu waits %llu",
          k, (unsigned long long)atomic_load(&gsub_peak), s[0] == ~0ull ? "G-SUB ABSENT" : s[0] ? "async" : "SYNC (NVRM_ASYNC=0)",
          (unsigned long long)s[1], (unsigned long long)s[2], (unsigned long long)s[3], (unsigned long long)s[4],
          (unsigned long long)s[5], (unsigned long long)s[6], (unsigned long long)s[7], (unsigned long long)s[8]);
}
// A texture over a copy-backed buffer must refresh the same bytes as a direct
// buffer binding. Keep direct managed-buffer writeback and copy each backing once.
static NSArray<NVMTLBuffer *> *nvmtl_submission_copies(NSSet *resources, BOOL writtenOnly) {
    NSMutableSet<NVMTLBuffer *> *copies = nil;
    for (id resource in resources) {
        NVMTLBuffer *buffer = nil;
        if ([resource isKindOfClass:[NVMTLBuffer class]]) buffer = resource;
        else if ([resource isKindOfClass:[NVMTLTexture class]]) {
            NVMTLTexture *texture = resource;
            if (writtenOnly && texture->_usage != MTLTextureUsageUnknown &&
                !(texture->_usage & (MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget))) continue;
            buffer = texture->_backBuf ?: (texture->_parent ? texture->_parent->_backBuf : nil);
        }
        if (!buffer || (!buffer->_hostPtr && !buffer->_shadow.map)) continue;
        if (!copies) copies = [NSMutableSet new];
        [copies addObject:buffer];
    }
    return copies.allObjects;
}
static void nvmtl_prepare_submission_copies(NVMTLSubmissionPart *part) {
    if (part->copyInputsPrepared) return;
    // A sealed part's membership and its buffers' backing modes do not change.
    // The ahead pass can retry a held part many times: discover its upload
    // backings once, but refresh their bytes only when it actually submits.
    part->copyInputs = nvmtl_submission_copies(part->resources, NO);
    for (NVMTLBuffer *buffer in part->copyInputs) {
        if (buffer->_hostPtr) { part->hasHostCopies = YES; break; }
    }
    part->copyInputsPrepared = YES;
}
- (BOOL)nvmtlSubmitAhead {
    if (_executionDone || _cbError || !_committed || _syncHold) return NO;
    if (_nextSubmit < _nextPart) _nextSubmit = _nextPart;
    while (_nextSubmit < _parts.count) {
        if (atomic_load(&gsub_inflight) >= nvmtl_gsub_cap()) return NO;
        NVMTLSubmissionPart *part = _parts[_nextSubmit];
        if (![part isKindOfClass:[NVMTLSubmissionPart class]]) return NO;
        if (part->waitEvent) {
            if (!nvmtl_evfold_on() || nvmtl_evfold_promised(part->waitEvent) < part->value) return NO;
            part->waitFolded = YES; _nextSubmit++; nvmtl_evfold_census(&gEvFold, "event waits ordered by the channel (no CPU hold)");
            continue;
        }
        if (!part->commands.cb) return NO;
        if (!part->encoders && !part->resources.count && !part->surfaces.count && !part->scratch.count && nvmtl_skip_empty_on()) {
            if (!nvmtl_evfold_on() || _nextSubmit + 1 >= _parts.count) return NO;
            [self nvmtlMarkScheduled];
        if (!_legacyKernelStart) _legacyKernelStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
            nvmtl_vk_cmd_abandon(&part->commands);
            part->aheadEmpty = YES; _nextSubmit++;
            nvmtl_evfold_promise_part(part);
            nvmtl_evfold_census(&gEvFoldEmpty, "empty split parts retired by the ahead pass");
            continue;
        }
        nvmtl_prepare_submission_copies(part);
        {
            static int hold = -1;
            if (hold < 0) { const char *e = getenv("NVMTL_GSUB_HOSTPTR_LIFT"); hold = (e && *e && *e != '0') ? 0 : 1; }
            if (hold && part->hasHostCopies) return NO;
        }
        nvmtl_inflight *f = nvmtl_vk_inflight_new();
        if (!f) return NO;
        for (NVMTLBuffer *buffer in part->copyInputs) nvmtl_buffer_sync_in(buffer);
        [self nvmtlMarkScheduled];
        if (!_legacyKernelStart) _legacyKernelStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        const int r = nvmtl_vk_submit_begin(&part->commands, f);
        _nextSubmit++;
        if (r) {
            nvmtl_vk_inflight_free(f);
            part->aheadFailed = r;
            return NO;
        }
        nvmtl_nmx_fence_submitted(self, (NSInteger)_nextSubmit - 1);
        part->inflight = f;
        nvmtl_evfold_promise_part(part);
        const unsigned long long n = atomic_fetch_add(&gsub_inflight, 1) + 1;
        if (n > atomic_load(&gsub_peak)) atomic_store(&gsub_peak, n);
        atomic_fetch_add(&gsub_ahead, 1);
        nvmtl_gsub_census();
    }
    return YES;
}
static void nvmtl_gsub_ahead_pass1(void);
static void nvmtl_gsub_ahead_pass(void) {
    for (int round = 0; round < 64; round++) {
        const unsigned long long before = atomic_load(&gEvFold);
        nvmtl_gsub_ahead_pass1();
        if (atomic_load(&gEvFold) == before) break;
    }
}
static void nvmtl_gsub_ahead_pass1(void) {
    NSMutableSet *queues = [NSMutableSet new];
    for (NVMTLCommandBuffer *cb in nvmtl_pending_buffers) {
        id q = cb->_queue;
        if (!q || [queues containsObject:q]) continue;
        [queues addObject:q];
        for (NVMTLQueueReservation *r in [cb->_queue->_reservations copy]) {
            NVMTLCommandBuffer *b = r->buffer;
            if (!b) continue;
            if (![b nvmtlSubmitAhead]) break;
        }
    }
}
// The commit thread may now run the ahead pass while the worker is inside nvmtlAdvancePart. A part the worker submits
// itself (not submitted ahead) is held: the ahead pass must neither submit it twice nor submit a later part before it.
- (BOOL)nvmtlAdvancePart {
    BOOL hold = NO;
    @synchronized ([NVMTLCommandBuffer class]) {
        if (!_executionDone && !_cbError && _nextPart < _parts.count) {
            NVMTLSubmissionPart *p = _parts[_nextPart];
            if ([p isKindOfClass:[NVMTLSubmissionPart class]] && !p->inflight && !p->aheadFailed && !p->aheadEmpty && !p->waitFolded)
                hold = _syncHold = YES;
        }
    }
    const BOOL r = [self nvmtlAdvancePart0];
    if (hold) @synchronized ([NVMTLCommandBuffer class]) { _syncHold = NO; }
    return r;
}
- (BOOL)nvmtlAdvancePart0 {
    if (_executionDone) return NO;
    if (_cbError) { [self nvmtlFinishExecution:_cbError]; return YES; }
    if (_nextPart >= _parts.count) { [self nvmtlFinishExecution:nil]; return YES; }
    NVMTLSubmissionPart *part = _parts[_nextPart];
    const BOOL ahead = part->inflight || part->aheadFailed;
    if (part->waitEvent && !ahead && !part->waitFolded) {
        if (![part->waitEvent respondsToSelector:@selector(signaledValue)]) {
            [self nvmtlFinishExecution:[NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorInternal
                userInfo:@{NSLocalizedDescriptionKey:@"Cannot wait on an event from another backend"}]];
            return YES;
        }
        uint64_t have = ((uint64_t(*)(id,SEL))objc_msgSend)(part->waitEvent,@selector(signaledValue));
        if (have < part->value) return NO;
    }
    if (!ahead && part->commands.cb && !part->encoders && !part->resources.count && !part->surfaces.count && !part->scratch.count && nvmtl_skip_empty_on()) {
        [self nvmtlMarkScheduled];
        if (!_legacyKernelStart) _legacyKernelStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        nvmtl_vk_cmd_abandon(&part->commands);
        const unsigned long long k = atomic_fetch_add(&gSkipEmpty, 1);
        if (!k || ((k + 1) & 0xFFF) == 0) nvlog("commit: %llu empty submission parts NOT submitted (no encoder, no resources) - each WAS a full submit + wait", k + 1);
    }
    if (part->commands.cb || ahead) {
        [self nvmtlMarkScheduled];
        if (!_legacyKernelStart) _legacyKernelStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        int result;
        if (part->inflight) result = nvmtl_gsub_finish(part);
        else if (part->aheadFailed) result = part->aheadFailed;
        else {
            nvmtl_prepare_submission_copies(part);
            for (NVMTLBuffer *buffer in part->copyInputs) nvmtl_buffer_sync_in(buffer);
            result = nvmtl_vk_submit_wait(&part->commands);
        }
        if (result == 0) nvmtl_nmx_fence_submitted(self, (NSInteger)_nextPart);
        if (result == -2) {
            if (!nvmtl_quarantined_parts) nvmtl_quarantined_parts = [NSMutableArray new];
            [nvmtl_quarantined_parts addObject:part];
            _graceHold = YES;
        }
        if (result == 0) [self nvmtlCollectDeviceTiming:&part->commands];
        BOOL published = result == 0;
        if (published) {
            nvmtl_vk_surface_seed_batch_begin();    // one seed move per surface, not per plane texture
            for (NVMTLTexture *texture in part->surfaces) if (![texture nvmtlSurfaceOut]) published = NO;
            nvmtl_vk_surface_seed_batch_end();
            for (NVMTLBuffer *buffer in nvmtl_submission_copies(part->resources, YES)) nvmtl_buffer_sync_out(buffer);
        }
        if (!published) {
            [self nvmtlFinishExecution:[NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorInternal
                userInfo:@{NSLocalizedDescriptionKey:result ? @"GPU event segment submission failed" : @"Could not publish event segment writes"}]];
            return YES;
        }
    }
    if (part->signalEvent) {
        if (![part->signalEvent respondsToSelector:@selector(setSignaledValue:)]) {
            [self nvmtlFinishExecution:[NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorInternal
                userInfo:@{NSLocalizedDescriptionKey:@"Cannot signal an event from another backend"}]];
            return YES;
        }
        ((void(*)(id,SEL,uint64_t))objc_msgSend)(part->signalEvent,@selector(setSignaledValue:),part->value);
    }
    for (NSArray *s in part->signals) {
        id event = s[0];
        if (![event respondsToSelector:@selector(setSignaledValue:)]) {
            [self nvmtlFinishExecution:[NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorInternal
                userInfo:@{NSLocalizedDescriptionKey:@"Cannot signal an event from another backend"}]];
            return YES;
        }
        ((void(*)(id,SEL,uint64_t))objc_msgSend)(event, @selector(setSignaledValue:), [s[1] unsignedLongLongValue]);
    }
    _parts[_nextPart++] = [NSNull null];
    if (_nextPart == _parts.count) [self nvmtlFinishExecution:nil];
    return YES;
}
- (void)nvmtlSubmitWithEvents {
    @synchronized ([NVMTLCommandBuffer class]) {
        if (_committed) return;
        [self nvmtlReserveQueue];
        _committed = YES;
        { NSArray *sets; @synchronized (_queue) { sets = [_queue->_resSets copy]; }
          for (id<MTLResidencySet> r in sets) nvmtl_retain_residency(self, r); }
        _graceSeq = nvmtl_grace_commit();
        if (!__atomic_load_n(&_rep, __ATOMIC_ACQUIRE)) __atomic_store_n(&_rep, nvmtl_ep_enter(), __ATOMIC_RELEASE);
        [_completionCondition lock]; _cbstatus = MTLCommandBufferStatusCommitted; [_completionCondition unlock];
        if (nvmtl_frame_stats_on()) _fsCommitNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        [self nvmtlSealPartWithSignal:nil value:0 restart:NO];
        nvmtl_surface_register_writes(self);
        nvmtl_nmx_fence_mark(self);
        if (!nvmtl_pending_buffers) nvmtl_pending_buffers = [NSMutableArray new];
        [nvmtl_pending_buffers addObject:self];
        nvmtl_pump_buffers();
        nvmtl_nmx_fence_publish(self, NO);   // NMXFencePending, if submit-ahead did not already send it with Submitted
    }
}
@end

static void nvmtl_pump_buffers_sync(void) {
    @synchronized ([NVMTLCommandBuffer class]) {
        if (nvmtl_pumping) return;
        nvmtl_pumping = YES;
        BOOL progress;
        do {
            progress = NO;
            for (NVMTLCommandBuffer *cb in [nvmtl_pending_buffers copy]) {
                NSMutableArray *reservations = cb->_queue->_reservations;
                while (reservations.count && !((NVMTLQueueReservation *)reservations.firstObject)->buffer)
                    [reservations removeObjectAtIndex:0];
                if (reservations.firstObject != cb->_reservation) continue;
                if ([cb nvmtlAdvancePart]) progress = YES;
                if (cb->_executionDone) {
                    [cb nvmtlReleaseReservation];
                    [nvmtl_pending_buffers removeObjectIdenticalTo:cb];
                    [cb nvmtlFinishCallbacks];
                }
            }
        } while (progress);
        nvmtl_pumping = NO;
    }
}

static uint64_t nvmtl_pump_generation;
static int nvmtl_commit_ahead_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_COMMIT_AHEAD"); on = !(e && e[0] == '0');
        nvlog("commit: submit-ahead on the committing thread %s (NVMTL_COMMIT_AHEAD=%s)", on ? "ON" : "off", e ? e : "unset"); }
    return on;
}
static void nvmtl_pump_buffers(void) {
    static dispatch_once_t once; static dispatch_queue_t worker;
    const BOOL async = nvmtl_async_commit_on();
    // FRAME-PATH.md row 1: in WindowServer this queue carries "the frame's GPU work is done" to the display pipe, but a queue
    // made without a QoS runs at the default priority, behind the owner's apps. The file below (A/B only, default off)
    // makes it USER_INTERACTIVE; the real fix moves the fence wait into the kernel.
    if (async) dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = DISPATCH_QUEUE_SERIAL;
        if (access("/Library/GPUBundles/nvmtl-exec-qos-ui", F_OK) == 0) {
            attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
            nvlog("commit: nvmtl.execution at USER_INTERACTIVE (/Library/GPUBundles/nvmtl-exec-qos-ui)");
        }
        worker = dispatch_queue_create("nvmtl.execution", attr);
    });
    if (!async) { nvmtl_vk_clock_refresh(); nvmtl_pump_buffers_sync(); return; }
    @synchronized ([NVMTLCommandBuffer class]) {
        if (!nvmtl_pending_buffers.count) return;
        ++nvmtl_pump_generation;
        // Submit (and mark scheduled) on the committing thread. WAS: only the worker ran the ahead pass, between its
        // blocking fence waits, so a buffer committed while the worker waited for the previous one was scheduled only
        // when that one completed: CoreDisplay's waitUntilScheduled was a wait for the previous composite (Step96 trace).
        if (nvmtl_commit_ahead_on() && nvmtl_gsub_ahead_on()) nvmtl_gsub_ahead_pass();
        if (nvmtl_pumping) return;
        nvmtl_pumping = YES;
        dispatch_async(worker, ^{
            for (;;) { @autoreleasepool {
                nvmtl_vk_clock_refresh();
                NSArray *batch; uint64_t generation;
                @synchronized ([NVMTLCommandBuffer class]) {
                    if (nvmtl_gsub_ahead_on()) nvmtl_gsub_ahead_pass();
                    batch = [nvmtl_pending_buffers copy]; generation = nvmtl_pump_generation;
                }
                BOOL progress = NO;
                for (NVMTLCommandBuffer *cb in batch) {
                    BOOL eligible;
                    @synchronized ([NVMTLCommandBuffer class]) {
                        NSMutableArray *reservations = cb->_queue->_reservations;
                        while (reservations.count && !((NVMTLQueueReservation *)reservations.firstObject)->buffer)
                            [reservations removeObjectAtIndex:0];
                        eligible = reservations.firstObject == cb->_reservation;
                    }
                    if (!eligible) continue;
                    if ([cb nvmtlAdvancePart]) progress = YES;
                    @synchronized ([NVMTLCommandBuffer class]) {
                        if (cb->_executionDone) {
                            [cb nvmtlReleaseReservation];
                            [nvmtl_pending_buffers removeObjectIdenticalTo:cb];
                            [cb nvmtlFinishCallbacks];
                        }
                    }
                }
                @synchronized ([NVMTLCommandBuffer class]) {
                    if (!progress && generation == nvmtl_pump_generation) {
                        nvmtl_pumping = NO; return;
                    }
                }
            } }
        });
    }
}

static uint64_t nvmtl_event_read(NSCondition *condition, uint64_t *storage) {
    [condition lock]; uint64_t value = *storage; [condition unlock]; return value;
}
static void nvmtl_event_signal(id event, NSCondition *condition, uint64_t *storage,
                              NSMutableArray *notifications, uint64_t value) {
    NSMutableArray *ready = [NSMutableArray new];
    [condition lock];
    if (value > *storage) *storage = value;
    value = *storage;
    for (NSArray *notification in notifications)
        if ([notification[1] unsignedLongLongValue] <= value) [ready addObject:notification];
    [notifications removeObjectsInArray:ready];
    [condition broadcast]; [condition unlock];
    for (NSArray *notification in ready) {
        MTLSharedEventListener *listener = notification[0];
        MTLSharedEventNotificationBlock block = notification[2];
        dispatch_async(listener.dispatchQueue, ^{ block(event, value); });
    }
    nvmtl_pump_buffers();
}
static void nvmtl_event_notify(id event, NSCondition *condition, uint64_t *storage,
                              NSMutableArray *notifications, MTLSharedEventListener *listener,
                              uint64_t wanted, MTLSharedEventNotificationBlock block) {
    if (!listener || !block) return;
    [condition lock]; uint64_t value = *storage;
    if (value < wanted) [notifications addObject:@[listener, @(wanted), [block copy]]];
    [condition unlock];
    if (value >= wanted) dispatch_async(listener.dispatchQueue, ^{ block(event, value); });
}
static BOOL nvmtl_event_wait(NSCondition *condition, uint64_t *storage, uint64_t wanted, uint64_t milliseconds) {
    NSDate *deadline = milliseconds == UINT64_MAX ? nil : [NSDate dateWithTimeIntervalSinceNow:(double)milliseconds / 1000.0];
    [condition lock];
    while (*storage < wanted) {
        if (!milliseconds) break;
        if (deadline) { if (![condition waitUntilDate:deadline]) break; }
        else [condition wait];
    }
    BOOL done = *storage >= wanted; [condition unlock]; return done;
}
