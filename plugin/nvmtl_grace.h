/*
 * Freed-resource grace (hand port of upstream 4bfd6e2b + 105d120c, freed-buffer grace).
 *
 * A Metal resource can die while the GPU still uses it: the app made the command buffer with unretained references,
 * or reached the resource only through a heap (useHeap) or an argument buffer, and released it right after commit.
 * Apple's driver keeps the memory until the kernel retires the submission that holds it. Ours freed it at once:
 * -[NVMTLBuffer dealloc] gave a placed range back to its heap, parked or freed the VkBuffer, and called the app's
 * newBufferWithBytesNoCopy deallocator, so the GPU could still read or write pages that malloc had already handed out
 * again (dock.extra heap corruption, 2026-11-28). -[NVMTLHeap dealloc] freed the heap's memory the same way.
 *
 * Now every committed command buffer takes a sequence number (nvmtl_grace_commit) and gives it back when its GPU work is
 * done (nvmtl_grace_complete). A resource that dies while any command buffer is in flight runs its teardown only once
 * every command buffer committed before the death has completed; with nothing in flight it runs at once, as before.
 * Committed after the death cannot legally use the resource, so those are not waited for.
 *
 * A command buffer whose part was quarantined (device lost, fence wait over budget: "retaining uncertain in-flight
 * resources") never gives its number back, so everything that died after its commit stays allocated. That is the
 * same rule, applied to resources the command buffer did not list.
 *
 * Deferred teardowns run on the serial queue nvmtl.grace, never on the completing thread: the app's deallocator may
 * take its own locks or call back into Metal, and completion can run under the command buffer class lock.
 *
 * NVMTL_BUFFER_GRACE=0 (environment or nvrm610.conf): off, teardown runs at death as before.
 *
 * Backlog: a "grace: backlog" warning when the deferred bytes pass NVMTL_GRACE_WARN_MB (default 256) or the oldest
 * deferred teardown waits longer than NVMTL_GRACE_WARN_MS (default 5000): a command buffer that does not complete
 * (an event never signalled, a hung submit) holds every later death. The warning repeats at most every 30 s while the
 * backlog stays over. A 30 s "grace:" report line carries the backlog (count, KB, oldest age) and the totals.
 * Both are checked when a resource dies and when a command buffer completes.
 */
#pragma once
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>

static pthread_mutex_t nvmtl_grace_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t nvmtl_grace_issued;                       // last number handed to a commit
static uint64_t *nvmtl_grace_pend; static unsigned nvmtl_grace_npend, nvmtl_grace_cpend;   // in flight, ascending
static uint64_t *nvmtl_grace_mark; static NSMutableArray *nvmtl_grace_tail; static size_t *nvmtl_grace_bytes;
static uint64_t *nvmtl_grace_t0;                           // death time (ms, CLOCK_UPTIME_RAW) of each deferred teardown
static uint64_t nvmtl_grace_last_report_ms, nvmtl_grace_last_warn_ms, nvmtl_grace_max_age_ms, nvmtl_grace_warns;
static unsigned nvmtl_grace_nq, nvmtl_grace_cq;            // deferred teardowns, FIFO, marks ascending
static uint64_t nvmtl_grace_qbytes, nvmtl_grace_peak_n, nvmtl_grace_peak_bytes;
static uint64_t nvmtl_grace_deferred_total, nvmtl_grace_ran_total, nvmtl_grace_now_total;

static int nvmtl_grace_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_BUFFER_GRACE"); on = !(e && e[0] == '0');
        nvlog("grace: freed buffers and heaps wait for the command buffers committed before them %s (NVMTL_BUFFER_GRACE=%s)",
              on ? "ON" : "off", e ? e : "unset"); }
    return on;
}
static dispatch_queue_t nvmtl_grace_queue(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("nvmtl.grace",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return q;
}
// A command buffer was committed. Returns its number (never 0); 0 when grace is off.
static uint64_t nvmtl_grace_commit(void) {
    if (!nvmtl_grace_on()) return 0;
    pthread_mutex_lock(&nvmtl_grace_lock);
    if (nvmtl_grace_npend == nvmtl_grace_cpend) {
        const unsigned c = nvmtl_grace_cpend ? nvmtl_grace_cpend * 2 : 64;
        uint64_t *const p = realloc(nvmtl_grace_pend, c * sizeof *p);
        if (!p) { pthread_mutex_unlock(&nvmtl_grace_lock); return 0; }   // untracked: its deaths run at once, as before
        nvmtl_grace_pend = p; nvmtl_grace_cpend = c;
    }
    const uint64_t s = ++nvmtl_grace_issued;
    nvmtl_grace_pend[nvmtl_grace_npend++] = s;
    pthread_mutex_unlock(&nvmtl_grace_lock);
    return s;
}
static uint64_t nvmtl_grace_now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ull; }
// Under nvmtl_grace_lock. Backlog warning and the 30 s report.
static void nvmtl_grace_watch(void) {
    static long warnMB = -1, warnMs = -1;
    if (warnMB < 0) { const char *e = getenv("NVMTL_GRACE_WARN_MB"); warnMB = e ? atol(e) : 256; if (warnMB < 1) warnMB = 1;
                      e = getenv("NVMTL_GRACE_WARN_MS"); warnMs = e ? atol(e) : 5000; if (warnMs < 1) warnMs = 1; }
    const uint64_t now = nvmtl_grace_now_ms();
    const uint64_t age = nvmtl_grace_nq ? now - nvmtl_grace_t0[0] : 0;
    if (age > nvmtl_grace_max_age_ms) nvmtl_grace_max_age_ms = age;
    const BOOL over = nvmtl_grace_qbytes >= ((uint64_t)warnMB << 20) || age >= (uint64_t)warnMs;
    if (over && (!nvmtl_grace_last_warn_ms || now - nvmtl_grace_last_warn_ms >= 30000)) {
        nvmtl_grace_last_warn_ms = now; nvmtl_grace_warns++;
        // nvlog_report: nvlog stops after 8 lines per format; this one is already limited to one per 30 s
        nvlog_report("grace: backlog (warning %llu) - %u teardowns (%llu MB) wait, the oldest for %llu ms, behind %u command buffers in flight (oldest #%llu); "
              "over NVMTL_GRACE_WARN_MB %ld or NVMTL_GRACE_WARN_MS %ld: a command buffer is not completing",
              (unsigned long long)nvmtl_grace_warns, nvmtl_grace_nq, (unsigned long long)(nvmtl_grace_qbytes >> 20), (unsigned long long)age, nvmtl_grace_npend,
              (unsigned long long)(nvmtl_grace_npend ? nvmtl_grace_pend[0] : 0), warnMB, warnMs);
    }
    if (!nvmtl_grace_last_report_ms) { nvmtl_grace_last_report_ms = now; return; }
    if (now - nvmtl_grace_last_report_ms < 30000) return;
    nvlog_report("grace: %llu s: %u teardowns waiting now (%llu KB, oldest %llu ms), %u command buffers in flight; "
                 "totals: %llu deferred, %llu ran later, %llu ran at once; peak %llu waiting (%llu KB); longest wait seen %llu ms; "
                 "backlog warnings %llu",
                 (unsigned long long)((now - nvmtl_grace_last_report_ms) / 1000), nvmtl_grace_nq, (unsigned long long)(nvmtl_grace_qbytes >> 10),
                 (unsigned long long)age, nvmtl_grace_npend, (unsigned long long)nvmtl_grace_deferred_total,
                 (unsigned long long)nvmtl_grace_ran_total, (unsigned long long)nvmtl_grace_now_total, (unsigned long long)nvmtl_grace_peak_n,
                 (unsigned long long)(nvmtl_grace_peak_bytes >> 10), (unsigned long long)nvmtl_grace_max_age_ms,
                 (unsigned long long)nvmtl_grace_warns);
    nvmtl_grace_last_report_ms = now;
}
static void nvmtl_grace_census(const char *why) {
    static unsigned said;
    if (said < 8 || ((nvmtl_grace_deferred_total & 0xFFFF) == 0)) {
        said++;
        nvlog_capped("grace: %s - %llu teardowns deferred so far (%llu ran later, %llu ran at once: nothing in flight), "
              "%u waiting now (%llu KB), peak %llu (%llu KB), %u command buffers in flight",
              why, (unsigned long long)nvmtl_grace_deferred_total, (unsigned long long)nvmtl_grace_ran_total,
              (unsigned long long)nvmtl_grace_now_total, nvmtl_grace_nq, (unsigned long long)(nvmtl_grace_qbytes >> 10),
              (unsigned long long)nvmtl_grace_peak_n, (unsigned long long)(nvmtl_grace_peak_bytes >> 10), nvmtl_grace_npend);
    }
}
// Teardown of a dead resource of about `bytes` bytes: now when nothing is in flight, else after every command buffer
// committed so far has completed.
static void nvmtl_grace_run(dispatch_block_t tail, size_t bytes) {
    if (!tail) return;
    if (!nvmtl_grace_on()) { tail(); return; }
    pthread_mutex_lock(&nvmtl_grace_lock);
    if (!nvmtl_grace_npend && !nvmtl_grace_nq) { nvmtl_grace_now_total++; nvmtl_grace_watch(); pthread_mutex_unlock(&nvmtl_grace_lock); tail(); return; }
    if (nvmtl_grace_nq == nvmtl_grace_cq) {
        const unsigned c = nvmtl_grace_cq ? nvmtl_grace_cq * 2 : 256;
        uint64_t *const m = realloc(nvmtl_grace_mark, c * sizeof *m);
        if (m) nvmtl_grace_mark = m;
        size_t *const b = m ? realloc(nvmtl_grace_bytes, c * sizeof *b) : NULL;
        if (b) nvmtl_grace_bytes = b;
        uint64_t *const t = b ? realloc(nvmtl_grace_t0, c * sizeof *t) : NULL;
        if (t) nvmtl_grace_t0 = t;
        if (!m || !b || !t) {   // cannot record it: keep it alive for good rather than free memory the GPU may use
            static unsigned said; if (said++ < 4) nvlog("grace: out of memory recording a teardown - the resource is kept for good");
            pthread_mutex_unlock(&nvmtl_grace_lock);
            static NSMutableArray *leak; if (!leak) leak = [NSMutableArray new]; @synchronized (leak) { [leak addObject:tail]; }
            return;
        }
        nvmtl_grace_cq = c;
    }
    if (!nvmtl_grace_tail) nvmtl_grace_tail = [NSMutableArray new];
    nvmtl_grace_mark[nvmtl_grace_nq] = nvmtl_grace_issued;
    nvmtl_grace_bytes[nvmtl_grace_nq] = bytes;
    nvmtl_grace_t0[nvmtl_grace_nq] = nvmtl_grace_now_ms();
    [nvmtl_grace_tail addObject:[tail copy]];
    nvmtl_grace_nq++; nvmtl_grace_qbytes += bytes; nvmtl_grace_deferred_total++;
    if (nvmtl_grace_nq > nvmtl_grace_peak_n) nvmtl_grace_peak_n = nvmtl_grace_nq;
    if (nvmtl_grace_qbytes > nvmtl_grace_peak_bytes) nvmtl_grace_peak_bytes = nvmtl_grace_qbytes;
    nvmtl_grace_census("deferred");
    nvmtl_grace_watch();
    pthread_mutex_unlock(&nvmtl_grace_lock);
}
// Command buffer `s` (from nvmtl_grace_commit) has finished its GPU work. Deferred teardowns whose wait is over go to
// nvmtl.grace, in death order.
static void nvmtl_grace_complete(uint64_t s) {
    if (!s) return;
    NSArray *ready = nil;
    pthread_mutex_lock(&nvmtl_grace_lock);
    nvmtl_grace_watch();   // first: the backlog as it stood while this command buffer was still in flight
    for (unsigned i = 0; i < nvmtl_grace_npend; i++)
        if (nvmtl_grace_pend[i] == s) {
            memmove(&nvmtl_grace_pend[i], &nvmtl_grace_pend[i + 1], (nvmtl_grace_npend - i - 1) * sizeof *nvmtl_grace_pend);
            nvmtl_grace_npend--; break;
        }
    // a teardown marked m waits for every number <= m; the oldest still in flight is pend[0]
    const uint64_t oldest = nvmtl_grace_npend ? nvmtl_grace_pend[0] : UINT64_MAX;
    unsigned n = 0;
    while (n < nvmtl_grace_nq && nvmtl_grace_mark[n] < oldest) { nvmtl_grace_qbytes -= nvmtl_grace_bytes[n]; n++; }
    if (n) {
        ready = [nvmtl_grace_tail subarrayWithRange:NSMakeRange(0, n)];
        [nvmtl_grace_tail removeObjectsInRange:NSMakeRange(0, n)];
        memmove(nvmtl_grace_mark, nvmtl_grace_mark + n, (nvmtl_grace_nq - n) * sizeof *nvmtl_grace_mark);
        memmove(nvmtl_grace_bytes, nvmtl_grace_bytes + n, (nvmtl_grace_nq - n) * sizeof *nvmtl_grace_bytes);
        const uint64_t now = nvmtl_grace_now_ms();
        for (unsigned i = 0; i < n; i++) if (now - nvmtl_grace_t0[i] > nvmtl_grace_max_age_ms) nvmtl_grace_max_age_ms = now - nvmtl_grace_t0[i];
        memmove(nvmtl_grace_t0, nvmtl_grace_t0 + n, (nvmtl_grace_nq - n) * sizeof *nvmtl_grace_t0);
        nvmtl_grace_nq -= n; nvmtl_grace_ran_total += n;
    }
    pthread_mutex_unlock(&nvmtl_grace_lock);
    if (ready.count) dispatch_async(nvmtl_grace_queue(), ^{ @autoreleasepool { for (dispatch_block_t t in ready) t(); } });
}
// Tests: deferred teardowns still waiting, and command buffers in flight.
__attribute__((used, visibility("default"))) void nvmtl_grace_stats(uint64_t out[6]) {
    pthread_mutex_lock(&nvmtl_grace_lock);
    out[0] = nvmtl_grace_nq; out[1] = nvmtl_grace_npend; out[2] = nvmtl_grace_deferred_total;
    out[3] = nvmtl_grace_ran_total; out[4] = nvmtl_grace_now_total; out[5] = nvmtl_grace_qbytes;
    pthread_mutex_unlock(&nvmtl_grace_lock);
}
