// Realtime-safe audio plumbing for Voice Isolator.
//
// The CoreAudio callbacks run on high-priority realtime threads where Swift's
// reference counting and allocation are not safe, so they live here in plain C.
// They only move samples through lock-free single-producer/single-consumer rings:
//
//   mic AUHAL --(vi_input_render)--> in_ring --> [Swift processing thread]
//   [Swift processing thread] --> out_ring --(vi_output_render)--> virtual mic

#ifndef VI_CAUDIOIO_H
#define VI_CAUDIOIO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// Lock-free SPSC ring buffer of mono float samples.

typedef struct vi_ring vi_ring;

/// Creates a ring that holds at least `min_capacity` samples.
vi_ring *vi_ring_create(size_t min_capacity);
void vi_ring_destroy(vi_ring *ring);

/// Producer side. Writes up to `n` samples, returns how many were written.
size_t vi_ring_write(vi_ring *ring, const float *src, size_t n);

/// Consumer side. Reads up to `n` samples, returns how many were read.
size_t vi_ring_read(vi_ring *ring, float *dst, size_t n);

/// Consumer side. Drops up to `n` of the oldest samples.
size_t vi_ring_discard(vi_ring *ring, size_t n);

/// Number of samples ready to read.
size_t vi_ring_available(const vi_ring *ring);

size_t vi_ring_capacity(const vi_ring *ring);

/// Consumer side. Empties the ring.
void vi_ring_clear(vi_ring *ring);

// ---------------------------------------------------------------------------
// Shared state for the two CoreAudio callbacks.

typedef struct vi_io {
    vi_ring *in_ring;   // mic samples at the mic's sample rate
    vi_ring *out_ring;  // processed samples at 48 kHz

    void *input_unit;   // AudioUnit of the mic AUHAL
    float *scratch;     // render buffer for the mic callback
    uint32_t scratch_frames;

    void *wakeup;       // dispatch_semaphore_t signalled after each mic block (owned)

    // Output pacing, in samples at 48 kHz. Written by Swift, read by the
    // output callback.
    uint32_t prime_samples;    // wait for this much audio before playing
    uint32_t max_samples;      // drop audio above this to cap latency
    uint32_t target_samples;   // trim down to this when above max

    // Stats written by the callbacks, read by the UI. Plain 32-bit stores
    // are atomic on arm64; values are only used for display.
    float input_peak;
    float output_peak;
    uint32_t underruns;
    uint32_t overflows;
    bool primed;
} vi_io;

vi_io *vi_io_create(size_t in_capacity, size_t out_capacity, uint32_t max_frames_per_callback);
void vi_io_destroy(vi_io *io);

/// Clears both rings and stats. Call only while both units are stopped.
void vi_io_reset(vi_io *io);

/// Blocks the processing thread until the mic delivered audio or the timeout
/// passed. Returns true if woken by audio.
bool vi_io_wait(vi_io *io, uint32_t timeout_ms);

/// Reads and clears a peak value (for level meters).
float vi_io_take_input_peak(vi_io *io);
float vi_io_take_output_peak(vi_io *io);

#ifdef __APPLE__
#include <AudioToolbox/AudioToolbox.h>

// ---------------------------------------------------------------------------
// Inference thread priority (Promostrat fork).
//
// ONNX Runtime starts its own worker threads at normal priority, so on a busy
// Mac they queue behind other apps and the voice filter drops audio. Snapshot
// the app's plain (non-GCD) threads before a model loads, then raise the
// threads that appeared to the processing thread's priority band.

/// Writes the ids of the task's non-GCD threads into `ids`; returns the count.
size_t vi_threads_snapshot(uint64_t *ids, size_t max_ids);

/// Raises every non-GCD, normal-priority thread not in `before` by `importance`
/// priority levels. Returns how many threads were raised.
int vi_threads_boost_new(const uint64_t *before, size_t count, int importance);

/// Writes "priority x count, ..." for the task's non-GCD threads into `buf`.
void vi_threads_describe(char *buf, size_t len);

/// Installs vi_input_render as the input callback of a mic AUHAL and remembers
/// the unit so the callback can pull samples from it.
OSStatus vi_attach_input(vi_io *io, AudioUnit unit);

/// Installs vi_output_render as the render callback of the AUHAL that plays
/// into the virtual microphone. The unit's client format must be non-interleaved
/// float; the mono signal is copied to every channel.
OSStatus vi_attach_output(vi_io *io, AudioUnit unit);
#endif

#ifdef __cplusplus
}
#endif

#endif
