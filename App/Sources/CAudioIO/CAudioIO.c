#include "CAudioIO.h"

#include <math.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
#include <dispatch/dispatch.h>
#endif

// ---------------------------------------------------------------------------
// Ring buffer

struct vi_ring {
    float *data;
    size_t capacity; // power of two
    size_t mask;
    _Atomic size_t write_pos; // total samples ever written
    _Atomic size_t read_pos;  // total samples ever read
};

static size_t next_pow2(size_t v)
{
    size_t p = 1;
    while (p < v) {
        p <<= 1;
    }
    return p;
}

vi_ring *vi_ring_create(size_t min_capacity)
{
    vi_ring *r = calloc(1, sizeof(vi_ring));
    if (!r) {
        return NULL;
    }
    r->capacity = next_pow2(min_capacity < 2 ? 2 : min_capacity);
    r->mask = r->capacity - 1;
    r->data = calloc(r->capacity, sizeof(float));
    if (!r->data) {
        free(r);
        return NULL;
    }
    atomic_init(&r->write_pos, 0);
    atomic_init(&r->read_pos, 0);
    return r;
}

void vi_ring_destroy(vi_ring *r)
{
    if (r) {
        free(r->data);
        free(r);
    }
}

size_t vi_ring_capacity(const vi_ring *r)
{
    return r->capacity;
}

size_t vi_ring_available(const vi_ring *r)
{
    size_t w = atomic_load_explicit(&((vi_ring *)r)->write_pos, memory_order_acquire);
    size_t rd = atomic_load_explicit(&((vi_ring *)r)->read_pos, memory_order_acquire);
    return w - rd;
}

size_t vi_ring_write(vi_ring *r, const float *src, size_t n)
{
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_relaxed);
    size_t rd = atomic_load_explicit(&r->read_pos, memory_order_acquire);
    size_t space = r->capacity - (w - rd);
    if (n > space) {
        n = space;
    }
    size_t start = w & r->mask;
    size_t first = r->capacity - start;
    if (first > n) {
        first = n;
    }
    memcpy(r->data + start, src, first * sizeof(float));
    if (n > first) {
        memcpy(r->data, src + first, (n - first) * sizeof(float));
    }
    atomic_store_explicit(&r->write_pos, w + n, memory_order_release);
    return n;
}

size_t vi_ring_read(vi_ring *r, float *dst, size_t n)
{
    size_t rd = atomic_load_explicit(&r->read_pos, memory_order_relaxed);
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    size_t avail = w - rd;
    if (n > avail) {
        n = avail;
    }
    size_t start = rd & r->mask;
    size_t first = r->capacity - start;
    if (first > n) {
        first = n;
    }
    memcpy(dst, r->data + start, first * sizeof(float));
    if (n > first) {
        memcpy(dst + first, r->data, (n - first) * sizeof(float));
    }
    atomic_store_explicit(&r->read_pos, rd + n, memory_order_release);
    return n;
}

size_t vi_ring_discard(vi_ring *r, size_t n)
{
    size_t rd = atomic_load_explicit(&r->read_pos, memory_order_relaxed);
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    size_t avail = w - rd;
    if (n > avail) {
        n = avail;
    }
    atomic_store_explicit(&r->read_pos, rd + n, memory_order_release);
    return n;
}

void vi_ring_clear(vi_ring *r)
{
    size_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    atomic_store_explicit(&r->read_pos, w, memory_order_release);
}

// ---------------------------------------------------------------------------
// Shared IO state

vi_io *vi_io_create(size_t in_capacity, size_t out_capacity, uint32_t max_frames_per_callback)
{
    vi_io *io = calloc(1, sizeof(vi_io));
    if (!io) {
        return NULL;
    }
    io->in_ring = vi_ring_create(in_capacity);
    io->out_ring = vi_ring_create(out_capacity);
    io->scratch_frames = max_frames_per_callback;
    io->scratch = calloc(max_frames_per_callback, sizeof(float));
    if (!io->in_ring || !io->out_ring || !io->scratch) {
        vi_io_destroy(io);
        return NULL;
    }
#ifdef __APPLE__
    io->wakeup = (void *)dispatch_semaphore_create(0);
#endif
    io->prime_samples = 48000 / 20;  // 50 ms
    io->max_samples = 48000 / 5;     // 200 ms
    io->target_samples = 48000 / 10; // 100 ms
    return io;
}

void vi_io_destroy(vi_io *io)
{
    if (!io) {
        return;
    }
    vi_ring_destroy(io->in_ring);
    vi_ring_destroy(io->out_ring);
    free(io->scratch);
#ifdef __APPLE__
    if (io->wakeup) {
        dispatch_release((dispatch_semaphore_t)io->wakeup);
    }
#endif
    free(io);
}

bool vi_io_wait(vi_io *io, uint32_t timeout_ms)
{
#ifdef __APPLE__
    if (io->wakeup) {
        dispatch_time_t t = dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeout_ms * 1000000LL);
        return dispatch_semaphore_wait((dispatch_semaphore_t)io->wakeup, t) == 0;
    }
#endif
    (void)io;
    (void)timeout_ms;
    return false;
}

void vi_io_reset(vi_io *io)
{
    vi_ring_clear(io->in_ring);
    vi_ring_clear(io->out_ring);
    io->input_peak = 0;
    io->output_peak = 0;
    io->underruns = 0;
    io->overflows = 0;
    io->primed = false;
}

static float take_peak(float *p)
{
    uint32_t zero = 0;
    uint32_t bits = __atomic_exchange_n((uint32_t *)p, zero, __ATOMIC_RELAXED);
    float v;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static void raise_peak(float *p, float v)
{
    float cur;
    uint32_t bits = __atomic_load_n((uint32_t *)p, __ATOMIC_RELAXED);
    memcpy(&cur, &bits, sizeof(cur));
    if (v > cur) {
        memcpy(&bits, &v, sizeof(v));
        __atomic_store_n((uint32_t *)p, bits, __ATOMIC_RELAXED);
    }
}

float vi_io_take_input_peak(vi_io *io)
{
    return take_peak(&io->input_peak);
}

float vi_io_take_output_peak(vi_io *io)
{
    return take_peak(&io->output_peak);
}

static float block_peak(const float *x, size_t n)
{
    float m = 0;
    for (size_t i = 0; i < n; i++) {
        float a = fabsf(x[i]);
        if (a > m) {
            m = a;
        }
    }
    return m;
}

#ifdef __APPLE__

static OSStatus vi_input_render(void *inRefCon,
                         AudioUnitRenderActionFlags *ioActionFlags,
                         const AudioTimeStamp *inTimeStamp,
                         UInt32 inBusNumber,
                         UInt32 inNumberFrames,
                         AudioBufferList *ioData)
{
    vi_io *io = (vi_io *)inRefCon;
    if (!io || !io->input_unit || inNumberFrames > io->scratch_frames) {
        return noErr;
    }

    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = 1;
    abl.mBuffers[0].mDataByteSize = inNumberFrames * sizeof(float);
    abl.mBuffers[0].mData = io->scratch;

    OSStatus err = AudioUnitRender((AudioUnit)io->input_unit, ioActionFlags, inTimeStamp,
                                   inBusNumber, inNumberFrames, &abl);
    if (err != noErr) {
        return err;
    }

    raise_peak(&io->input_peak, block_peak(io->scratch, inNumberFrames));

    size_t written = vi_ring_write(io->in_ring, io->scratch, inNumberFrames);
    if (written < inNumberFrames) {
        __atomic_add_fetch(&io->overflows, 1, __ATOMIC_RELAXED);
    }

    if (io->wakeup) {
        dispatch_semaphore_signal((dispatch_semaphore_t)io->wakeup);
    }
    return noErr;
}

static OSStatus vi_output_render(void *inRefCon,
                          AudioUnitRenderActionFlags *ioActionFlags,
                          const AudioTimeStamp *inTimeStamp,
                          UInt32 inBusNumber,
                          UInt32 inNumberFrames,
                          AudioBufferList *ioData)
{
    vi_io *io = (vi_io *)inRefCon;
    if (!ioData || ioData->mNumberBuffers == 0) {
        return noErr;
    }

    float *first = (float *)ioData->mBuffers[0].mData;
    size_t frames = inNumberFrames;
    size_t avail = vi_ring_available(io->out_ring);

    // Keep latency bounded when the mic clock runs a bit faster than ours.
    if (avail > io->max_samples) {
        vi_ring_discard(io->out_ring, avail - io->target_samples);
        avail = io->target_samples;
    }

    if (!io->primed && avail >= io->prime_samples) {
        io->primed = true;
    }

    size_t got = 0;
    if (io->primed) {
        got = vi_ring_read(io->out_ring, first, frames);
        if (got < frames) {
            // Ran dry: play silence and wait for a fresh cushion.
            io->primed = false;
            __atomic_add_fetch(&io->underruns, 1, __ATOMIC_RELAXED);
        }
    }
    if (got < frames) {
        memset(first + got, 0, (frames - got) * sizeof(float));
    }

    raise_peak(&io->output_peak, block_peak(first, frames));

    for (UInt32 b = 1; b < ioData->mNumberBuffers; b++) {
        memcpy(ioData->mBuffers[b].mData, first, frames * sizeof(float));
    }
    return noErr;
}

#include <mach/mach.h>

/// Calls fn for each thread of this task that GCD doesn't manage.
static void for_each_plain_thread(void (*fn)(thread_act_t, uint64_t, void *), void *ctx)
{
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &threads, &n) != KERN_SUCCESS) {
        return;
    }
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_identifier_info_data_t info;
        mach_msg_type_number_t count = THREAD_IDENTIFIER_INFO_COUNT;
        if (thread_info(threads[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&info, &count) == KERN_SUCCESS
            && info.dispatch_qaddr == 0) {
            fn(threads[i], info.thread_id, ctx);
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, n * sizeof(thread_act_t));
}

struct snapshot_ctx { uint64_t *ids; size_t max, count; };

static void snapshot_one(thread_act_t t, uint64_t id, void *p)
{
    (void)t;
    struct snapshot_ctx *c = p;
    if (c->count < c->max) {
        c->ids[c->count++] = id;
    }
}

size_t vi_threads_snapshot(uint64_t *ids, size_t max_ids)
{
    struct snapshot_ctx c = {ids, max_ids, 0};
    for_each_plain_thread(snapshot_one, &c);
    return c.count;
}

struct boost_ctx { const uint64_t *before; size_t count; int importance; int boosted; };

static void boost_one(thread_act_t t, uint64_t id, void *p)
{
    struct boost_ctx *c = p;
    for (size_t i = 0; i < c->count; i++) {
        if (c->before[i] == id) {
            return;
        }
    }
    // Leave realtime and already-raised threads (audio I/O, UI) alone.
    thread_extended_info_data_t ext;
    mach_msg_type_number_t count = THREAD_EXTENDED_INFO_COUNT;
    if (thread_info(t, THREAD_EXTENDED_INFO, (thread_info_t)&ext, &count) != KERN_SUCCESS
        || ext.pth_priority > 37) {
        return;
    }
    thread_precedence_policy_data_t policy = {.importance = c->importance};
    if (thread_policy_set(t, THREAD_PRECEDENCE_POLICY, (thread_policy_t)&policy,
                          THREAD_PRECEDENCE_POLICY_COUNT) == KERN_SUCCESS) {
        c->boosted++;
    }
}

int vi_threads_boost_new(const uint64_t *before, size_t count, int importance)
{
    struct boost_ctx c = {before, count, importance, 0};
    for_each_plain_thread(boost_one, &c);
    return c.boosted;
}

struct describe_ctx { int counts[128]; };

static void describe_one(thread_act_t t, uint64_t id, void *p)
{
    (void)id;
    struct describe_ctx *c = p;
    thread_extended_info_data_t ext;
    mach_msg_type_number_t count = THREAD_EXTENDED_INFO_COUNT;
    if (thread_info(t, THREAD_EXTENDED_INFO, (thread_info_t)&ext, &count) == KERN_SUCCESS
        && ext.pth_priority >= 0 && ext.pth_priority < 128) {
        c->counts[ext.pth_priority]++;
    }
}

void vi_threads_describe(char *buf, size_t len)
{
    struct describe_ctx c = {{0}};
    for_each_plain_thread(describe_one, &c);
    size_t used = 0;
    buf[0] = 0;
    for (int pri = 0; pri < 128 && used + 1 < len; pri++) {
        if (c.counts[pri]) {
            int n = snprintf(buf + used, len - used, "%s%d x%d", used ? ", " : "", pri, c.counts[pri]);
            if (n < 0) break;
            used += (size_t)n;
        }
    }
}

OSStatus vi_attach_input(vi_io *io, AudioUnit unit)
{
    io->input_unit = (void *)unit;
    AURenderCallbackStruct cb = {.inputProc = vi_input_render, .inputProcRefCon = io};
    return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback,
                                kAudioUnitScope_Global, 0, &cb, sizeof(cb));
}

OSStatus vi_attach_output(vi_io *io, AudioUnit unit)
{
    AURenderCallbackStruct cb = {.inputProc = vi_output_render, .inputProcRefCon = io};
    return AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                kAudioUnitScope_Input, 0, &cb, sizeof(cb));
}

#endif
