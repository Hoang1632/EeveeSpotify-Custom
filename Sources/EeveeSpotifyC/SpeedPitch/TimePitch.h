// Apple's time-pitch unit (AUNewTimePitch) with Varispeed beside it, plus the pure-C real-time engine primitives
// (atomic transaction/rollback, C11 seqlock epoch clock, 4-slot multi-key LRU cache, and Dekker render gate).
// Plain ISO C11/GNU11 compatible so both iOS Clang and Linux GCC (-Wall -Wextra -Werror) compile the exact same
// production logic verbatim. Render and Process never allocate, lock or log; the rest is for control threads only.
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>

enum {
    kEeveeTimePitchMaxChannels = 2,
    kEeveeTimePitchMaxFrames = 4096,
    kEeveeUnitCacheSlots = 4,
    kEeveeMaxOutputs = 8,
};

typedef struct EeveeTimePitch EeveeTimePitch;

// fills `data` (one buffer per channel) with the next `frames` frames of input.
typedef OSStatus (*EeveeTimePitchSource)(void *context, UInt32 frames, AudioBufferList *data);

// float, non-interleaved, 1 or 2 channels. pull mode with a source, in place without. NULL on failure.
// `formatFlags` is recorded as part of the cache key for multi-format audio routes.
EeveeTimePitch *EeveeTimePitchCreate(double sampleRate, UInt32 channels, UInt32 formatFlags,
                                     EeveeTimePitchSource source, void *context);
// disposes AudioUnits and frees buffers. ONLY call after verifying zero render threads hold `unit`.
void EeveeTimePitchDispose(EeveeTimePitch *unit);

double EeveeTimePitchSampleRate(const EeveeTimePitch *unit);
UInt32 EeveeTimePitchChannels(const EeveeTimePitch *unit);
UInt32 EeveeTimePitchFormatFlags(const EeveeTimePitch *unit);
// whether pitch can follow speed: pull mode, with Varispeed made.
bool EeveeTimePitchCanResample(const EeveeTimePitch *unit);
// true if a critical AudioUnit parameter rollback or reset failed; render thread skips failed units cleanly.
bool EeveeTimePitchIsFailed(const EeveeTimePitch *unit);
// explicitly poisons a unit (e.g. when a multi-step engine rollback fails) so it can NEVER be re-engaged or rendered.
void EeveeTimePitchMarkFailed(EeveeTimePitch *unit);

// control thread: returns noErr on success. Never updates confirmed applied state on non-zero OSStatus;
// on partial failure (e.g. unit ok, vari fail), rolls back to the previous applied value (or marks failed).
OSStatus EeveeTimePitchSetRate(EeveeTimePitch *unit, float rate);
OSStatus EeveeTimePitchSetSemitones(EeveeTimePitch *unit, float semitones);
float EeveeTimePitchAppliedRate(const EeveeTimePitch *unit);
float EeveeTimePitchAppliedSemitones(const EeveeTimePitch *unit);

// pull mode: speed by resampling (Varispeed), so pitch rises with speed like a record. Varispeed plays 1x too
// while following, and the semitones only apply at 1x.
void EeveeTimePitchSetFollows(EeveeTimePitch *unit, bool follows);

// which unit renders only changes in EeveeTimePitchReset, never mid-sound: true when the settings want the
// other, and the caller stops rendering, resets and starts again.
bool EeveeTimePitchSwitchPending(const EeveeTimePitch *unit);
// drops the sound held, zeroes FIFOs, arms short click-free fade-in, and picks the unit to render.
// NEVER call on the render thread; only call while nothing renders. Refuses to revive poisoned units.
OSStatus EeveeTimePitchReset(EeveeTimePitch *unit);

// pull mode: `frames` frames of output into `data`.
OSStatus EeveeTimePitchRender(EeveeTimePitch *unit, UInt32 frames, AudioBufferList *data);
// in place mode: pitch-shifts each channel's `frames` samples; false, leaving them, when it can't.
bool EeveeTimePitchProcess(EeveeTimePitch *unit, float *const *channels, UInt32 frames);

// for the log: FIFO pulls it couldn't fully answer, failed renders, the most input asked for at once,
// the seconds of input used, and confirmed PeakLocking / Overlap parameters queried from AUNewTimePitch.
typedef struct {
    UInt32 underruns, failures, largestPull;
    double consumed;
    bool peakLockingKnown;
    float peakLocking;
    bool overlapKnown;
    float overlap;
} EeveeTimePitchStats;
EeveeTimePitchStats EeveeTimePitchReadStats(EeveeTimePitch *unit);

/* === Production Engine Core Primitives (shared verbatim between SpeedPitchEngine.m & C QA) === */

// 1. Atomic Multi-Step Speed + Pitch + Engage + Varispeed-Switch Transaction with strict rollback verification.
typedef bool (*EeveeTimePitchQuiesceFn)(void *context);

typedef struct {
    OSStatus status;             // noErr on success, else primary OSStatus
    bool poisoned;               // true iff unit failed or ANY rollback failed -> caller MUST bypass to 1x/0st & revert UI/clock
    bool shouldEngage;           // true iff unit is confirmed healthy and should be engaged
    float finalSpeed;            // confirmed speed (attempted on ok; prevApplied on verified rollback; 1.0f on poisoned)
    float finalSemitones;        // confirmed semitones (attempted on ok; prevApplied on verified rollback; 0.0f on poisoned)
} EeveeTimePitchTxResult;

EeveeTimePitchTxResult EeveeTimePitchApplyTransaction(
    EeveeTimePitch *unit,
    bool tapped,
    float attemptedSpeed,
    float attemptedSemitones,
    float prevAppliedSpeed,
    float prevAppliedSemitones,
    bool currentlyEngaged,
    EeveeTimePitchQuiesceFn quiesceFn,
    void *quiesceCtx);

// 2. Exact Integer-Frame Sample-Rate Epoch Clock (C11 seqlock with coherent fallback; 0.000 ms/hr truncation drift).
typedef struct {
    atomic_uint_fast64_t seq;
    _Atomic double baseSeconds;
    _Atomic double rate;
    atomic_uint_fast64_t frames;
    _Atomic double lastCoherentSeconds;
} EeveeEpochClock;

void EeveeEpochClockAdvance(EeveeEpochClock *clock, UInt32 count, double rate);
double EeveeEpochClockRead(EeveeEpochClock *clock);

// 3. Bounded 4-Slot Multi-Key (pull, rate, channels, formatFlags) LRU Cache with failed-unit priority eviction.
typedef struct {
    EeveeTimePitch *unit;
    bool pull;
    double rate;
    UInt32 channels;
    UInt32 formatFlags;
    uint64_t lastUsed;
} EeveeCachedUnit;

typedef struct {
    EeveeCachedUnit slots[kEeveeUnitCacheSlots];
    uint64_t clock;
    uint64_t hits, misses, evictions;
} EeveeTimePitchCache;

// Returns a healthy cached unit matching (pull, rate, channels, formatFlags) and updates its LRU timestamp, or NULL.
EeveeTimePitch *EeveeTimePitchCacheFindHealthy(EeveeTimePitchCache *cache, bool pull, double rate,
                                               UInt32 channels, UInt32 formatFlags);
// Marks an already-active unit as most recently used.
void EeveeTimePitchCacheTouch(EeveeTimePitchCache *cache, const EeveeTimePitch *unit);
// Inserts `newUnit` into an empty slot, else a failed slot (!= otherActive), else LRU slot (!= otherActive).
// Returns any evicted unit (caller must clear active atomic slot BEFORE calling EeveeTimePitchDispose).
EeveeTimePitch *EeveeTimePitchCacheStoreOrEvict(EeveeTimePitchCache *cache, EeveeTimePitch *newUnit,
                                                bool pull, double rate, UInt32 channels, UInt32 formatFlags,
                                                const EeveeTimePitch *otherActive);
// Returns number of currently occupied AudioUnit cache slots (0..kEeveeUnitCacheSlots).
int EeveeTimePitchCacheActiveCount(const EeveeTimePitchCache *cache);
// Disposes all cached units (control thread only after confirming zero active renders).
void EeveeTimePitchCacheDisposeAll(EeveeTimePitchCache *cache);

// 4. Dekker seq_cst Render Admission Gate, Quiesce Timeout, Deferred Owner Switch & Generation-Verified Dispose-Once.
typedef enum {
    EeveeDisposeBusy = 0,          // Callback still active past wait budget; caller may retry this exact (slot, unit, gen)
    EeveeDisposeCompleted = 1,     // Exclusively claimed ONCE -> caller clears slot and calls underlying dispose
    EeveeDisposeStale = 2,         // Already completed, duplicate, or slot rebound to a newer generation -> STOP timer
} EeveeDisposeStatus;

typedef struct {
    atomic_bool engaged;
    atomic_bool busy[kEeveeMaxOutputs];
    atomic_int musicIndex;                       // -1 when none, else [0..kEeveeMaxOutputs-1]
    atomic_bool pendingDispose[kEeveeMaxOutputs];
    atomic_uint_fast64_t slotGen[kEeveeMaxOutputs];
    _Atomic(void *) pendingUnit[kEeveeMaxOutputs];
    atomic_uint_fast64_t pendingGen[kEeveeMaxOutputs];
    _Atomic(EeveeTimePitch *) pullSlot;
    _Atomic(EeveeTimePitch *) inPlaceSlot;
} EeveeRenderGate;

void EeveeRenderGateInit(EeveeRenderGate *gate);
// Control thread: binds a newly allocated output slot, bumping its monotonic slotGen and clearing stale dispose state.
uint64_t EeveeRenderGateBindSlot(EeveeRenderGate *gate, int outputIndex);
// Render thread (zero locks/allocs): publishes busy[idx]=true (seq_cst), verifies pendingDispose/musicIndex/engaged,
// and ONLY THEN loads pullSlot/inPlaceSlot (acquire). Caller MUST pair with EeveeRenderGateLeave.
EeveeTimePitch *EeveeRenderGateEnter(EeveeRenderGate *gate, int outputIndex, bool pull, bool *outIsMusic);
void EeveeRenderGateLeave(EeveeRenderGate *gate, int outputIndex);
// Control thread: sets engaged=false (seq_cst) and waits up to maxPolls * pollUs for all busy[i]==false.
bool EeveeRenderGateDisengage(EeveeRenderGate *gate, int maxPolls, unsigned int pollUs);
bool EeveeRenderGateWaitOutput(EeveeRenderGate *gate, int outputIndex, int maxPolls, unsigned int pollUs);
// Control thread: switches musicIndex ONLY if disengage confirms all outputs idle; returns false leaving owner unchanged on timeout.
bool EeveeRenderGateTrySwitchMusic(EeveeRenderGate *gate, int nextIndex, int maxPolls, unsigned int pollUs);
// Control thread: requests disposal for (outputIndex, unit). Returns true ONLY on the first request for the active slot,
// recording its exact (unit, generation) into *outGen. Duplicate requests return false and MUST NOT call TryCompleteDispose.
bool EeveeRenderGateRequestDispose(EeveeRenderGate *gate, int outputIndex, void *unit, uint64_t *outGen);
// Control thread: checks (outputIndex, unit, gen) match. Returns Completed ONCE when idle (bumping slotGen and clearing pending),
// Busy if callback still holds busy[outputIndex], or Stale if already completed / rebound to another unit (caller MUST stop timer).
EeveeDisposeStatus EeveeRenderGateTryCompleteDispose(EeveeRenderGate *gate, int outputIndex, void *unit, uint64_t gen,
                                                     int maxPolls, unsigned int pollUs);

// 4b. Generation-verified deferred mixer disposal tracker (deduplicates duplicate dispose calls & halts stale timers).
enum { kEeveeMaxPendingMixers = 16 };

typedef struct {
    _Atomic(void *) unit[kEeveeMaxPendingMixers];
    atomic_uint_fast64_t gen[kEeveeMaxPendingMixers];
    atomic_uint_fast32_t outputMask[kEeveeMaxPendingMixers];
    atomic_uint_fast64_t nextGen;
} EeveeMixerDisposeTracker;

void EeveeMixerDisposeInit(EeveeMixerDisposeTracker *tracker);
// Returns true iff `mixerUnit` already has a deferred disposal in flight (blocks duplicate dispose before sg_dispose).
bool EeveeMixerDisposeIsPending(const EeveeMixerDisposeTracker *tracker, const void *mixerUnit);
// Returns true ONLY on first pending dispose for `mixerUnit` (writing its unique generation to *outGen).
// `outputMask` is a bitmask of output indices that were fed by `mixerUnit` (0 = wait all outputs).
// Duplicate calls while already pending return false and MUST NOT invoke TryComplete or schedule another timer.
bool EeveeMixerDisposeRequest(EeveeMixerDisposeTracker *tracker, void *mixerUnit, uint32_t outputMask, uint64_t *outGen);
// Checks (mixerUnit, gen): returns Completed ONCE when target outputs are idle, Busy if still active, or Stale (stop timer).
EeveeDisposeStatus EeveeMixerDisposeTryComplete(EeveeMixerDisposeTracker *tracker, EeveeRenderGate *gate,
                                                void *mixerUnit, uint64_t gen, int maxPolls, unsigned int pollUs);

// 5. Lock-Free Render Callback Latency Profiler (zero alloc, zero mutex; atomic bucket add + lock-free CAS max;
// computes nearest-rank p50/p99/p99.9/max off render thread). Separate instances track feed, post-render, and combined.
enum { kEeveeProfilerBuckets = 18 };

typedef struct {
    atomic_uint_fast64_t buckets[kEeveeProfilerBuckets];
    atomic_uint_fast64_t totalCallbacks;
    atomic_uint_fast64_t overBudgetCallbacks;
    atomic_uint_fast64_t maxElapsedUs;
    atomic_uint_fast64_t maxLoadPermille;        // 1000 = 100.0% of buffer deadline budget
} EeveeRenderProfiler;

typedef struct {
    uint64_t totalCallbacks;
    uint64_t overBudgetCallbacks;
    uint32_t p50Us, p99Us, p999Us, maxUs;
    double maxLoadPercent;
} EeveeRenderProfilerSnapshot;

void EeveeRenderProfilerReset(EeveeRenderProfiler *prof);
void EeveeRenderProfilerRecord(EeveeRenderProfiler *prof, uint64_t elapsedUs, uint64_t budgetUs);
EeveeRenderProfilerSnapshot EeveeRenderProfilerRead(const EeveeRenderProfiler *prof);
