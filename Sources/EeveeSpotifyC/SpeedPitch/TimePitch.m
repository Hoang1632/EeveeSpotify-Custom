#import "TimePitch.h"
#import <math.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <time.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

// in place mode's FIFO: a power of two with room for a few of the largest buffers.
enum { kFifoFrames = 16384 };
// short post-reset Hann fade-in (4 ms) to prevent hard click when re-engaging after seek/switch.
static const double kResetFadeInSeconds = 0.004;

struct EeveeTimePitch {
    AudioUnit unit;
    AudioUnit vari;                   // pull mode only: Varispeed, NULL in place
    atomic_bool follows;
    _Atomic float rate, semitones;    // strictly confirmed applied AudioUnit values
    atomic_bool resampling;           // which unit renders; changed only by EeveeTimePitchReset
    atomic_bool failed;               // set if parameter rollback or AudioUnitReset fails
    double sampleRate;
    UInt32 channels;
    UInt32 formatFlags;
    EeveeTimePitchSource source;
    void *context;
    float *fifo[kEeveeTimePitchMaxChannels];
    uint64_t written, read;           // render thread only
    Float64 sampleTime;               // render thread only; increments ONLY when AudioUnitRender == noErr
    uint32_t fadeInPos, fadeInLen;    // render thread only; armed by EeveeTimePitchReset
    struct {
        AudioBufferList list;
        AudioBuffer more[kEeveeTimePitchMaxChannels - 1];
    } output;
    float *outputData[kEeveeTimePitchMaxChannels];
    bool peakLockingKnown;
    float peakLocking;
    bool overlapKnown;
    float overlap;
    atomic_uint underruns, failures, largestPull;
    atomic_uint_fast64_t consumed;
};

static void sleepMicros(unsigned int us) {
    if (us == 0) return;
    struct timespec ts = {
        .tv_sec = (time_t)(us / 1000000u),
        .tv_nsec = (long)((us % 1000000u) * 1000u),
    };
    nanosleep(&ts, NULL);
}

static OSStatus input(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp, UInt32 bus,
                      UInt32 frames, AudioBufferList *data) {
    (void)flags;
    (void)timestamp;
    (void)bus;
    EeveeTimePitch *unit = refCon;
    if (frames > atomic_load_explicit(&unit->largestPull, memory_order_relaxed)) {
        atomic_store_explicit(&unit->largestPull, frames, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&unit->consumed, frames, memory_order_relaxed);
    if (unit->source) return unit->source(unit->context, frames, data);

    uint64_t available = unit->written - unit->read;
    UInt32 served = (UInt32)(available < frames ? available : frames);
    if (served < frames) atomic_fetch_add_explicit(&unit->underruns, 1, memory_order_relaxed);
    for (UInt32 c = 0; c < data->mNumberBuffers && c < unit->channels; c++) {
        float *out = data->mBuffers[c].mData;
        if (!out) continue;
        for (UInt32 i = 0; i < served; i++) out[i] = unit->fifo[c][(unit->read + i) & (kFifoFrames - 1)];
        if (served < frames) memset(out + served, 0, (frames - served) * sizeof(float));
        data->mBuffers[c].mDataByteSize = frames * sizeof(float);
    }
    unit->read += served;
    return noErr;
}

// Queries kAudioUnitProperty_ParameterInfo dynamically before tuning optional AUNewTimePitch quality parameters,
// clamps to the platform's reported [minValue, maxValue], sets only if writable, and reads back the actual value.
static bool configureQualityParam(AudioUnit au, AudioUnitParameterID paramID, float desired, float *outActual) {
    AudioUnitParameterInfo info = {0};
    UInt32 size = sizeof info;
    if (AudioUnitGetProperty(au, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global, paramID, &info, &size) != noErr) {
        return false;
    }
    if (!(info.flags & kAudioUnitParameterFlag_IsWritable)) {
        AudioUnitParameterValue cur = 0;
        if (AudioUnitGetParameter(au, paramID, kAudioUnitScope_Global, 0, &cur) == noErr) {
            if (outActual) *outActual = cur;
            return true;
        }
        return false;
    }
    float lo = fminf(info.minValue, info.maxValue);
    float hi = fmaxf(info.minValue, info.maxValue);
    float clamped = fmaxf(lo, fminf(hi, desired));
    if (AudioUnitSetParameter(au, paramID, kAudioUnitScope_Global, 0, clamped, 0) != noErr) {
        return false;
    }
    AudioUnitParameterValue actual = clamped;
    if (AudioUnitGetParameter(au, paramID, kAudioUnitScope_Global, 0, &actual) != noErr) {
        return false;
    }
    if (outActual) *outActual = actual;
    return true;
}

// a new Apple converter of `subType` in `format`, pulling input(); NULL on failure.
static AudioUnit makeUnit(OSType subType, const AudioStreamBasicDescription *format, EeveeTimePitch *owner) {
    AudioComponentDescription description = {kAudioUnitType_FormatConverter, subType, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    AudioUnit unit = NULL;
    if (!component || AudioComponentInstanceNew(component, &unit) != noErr) return NULL;
    UInt32 maxFrames = kEeveeTimePitchMaxFrames;
    AURenderCallbackStruct callback = {input, owner};
    OSStatus status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, format, sizeof *format);
    if (!status) status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, format, sizeof *format);
    if (!status) status = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, sizeof maxFrames);
    if (!status) status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof callback);
    if (!status) status = AudioUnitInitialize(unit);
    if (!status) {
        if (subType == kAudioUnitSubType_NewTimePitch) {
            // Enable peak locking (1.0) for drum transient sharpness and moderate overlap (8.0) for vocal clarity,
            // queried dynamically from ParameterInfo and confirmed via readback.
            owner->peakLockingKnown = configureQualityParam(unit, kNewTimePitchParam_EnablePeakLocking, 1.0f, &owner->peakLocking);
            owner->overlapKnown = configureQualityParam(unit, kNewTimePitchParam_Overlap, 8.0f, &owner->overlap);
        }
        return unit;
    }
    AudioComponentInstanceDispose(unit);
    return NULL;
}

void EeveeTimePitchDispose(EeveeTimePitch *unit) {
    if (!unit) return;
    if (unit->unit) {
        AudioUnitUninitialize(unit->unit);
        AudioComponentInstanceDispose(unit->unit);
        unit->unit = NULL;
    }
    if (unit->vari) {
        AudioUnitUninitialize(unit->vari);
        AudioComponentInstanceDispose(unit->vari);
        unit->vari = NULL;
    }
    for (UInt32 c = 0; c < (UInt32)kEeveeTimePitchMaxChannels; c++) {
        free(unit->fifo[c]);
        unit->fifo[c] = NULL;
        free(unit->outputData[c]);
        unit->outputData[c] = NULL;
    }
    free(unit);
}

EeveeTimePitch *EeveeTimePitchCreate(double sampleRate, UInt32 channels, UInt32 formatFlags,
                                     EeveeTimePitchSource source, void *context) {
    if (!isfinite(sampleRate) || sampleRate <= 0 || channels < 1 || channels > (UInt32)kEeveeTimePitchMaxChannels) return NULL;
    EeveeTimePitch *unit = calloc(1, sizeof *unit);
    if (!unit) return NULL;
    unit->sampleRate = sampleRate;
    unit->channels = channels;
    unit->formatFlags = formatFlags;
    unit->source = source;
    unit->context = context;
    atomic_store(&unit->rate, 1.0f);
    atomic_store(&unit->semitones, 0.0f);
    atomic_store(&unit->failed, false);
    AudioStreamBasicDescription format = {
        .mSampleRate = sampleRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(float), .mFramesPerPacket = 1, .mBytesPerFrame = sizeof(float),
        .mChannelsPerFrame = channels, .mBitsPerChannel = 32,
    };
    unit->unit = makeUnit(kAudioUnitSubType_NewTimePitch, &format, unit);
    if (!unit->unit) {
        EeveeTimePitchDispose(unit);
        return NULL;
    }
    // Varispeed pulls the same source; resampling moves speed and pitch together.
    if (source) unit->vari = makeUnit(kAudioUnitSubType_Varispeed, &format, unit);
    unit->output.list.mNumberBuffers = channels;
    for (UInt32 c = 0; c < channels; c++) {
        if (!source) {
            unit->fifo[c] = calloc(kFifoFrames, sizeof(float));
            if (!unit->fifo[c]) {
                EeveeTimePitchDispose(unit);
                return NULL;
            }
        }
        unit->outputData[c] = calloc(kEeveeTimePitchMaxFrames, sizeof(float));
        if (!unit->outputData[c]) {
            EeveeTimePitchDispose(unit);
            return NULL;
        }
    }
    unit->fadeInLen = (uint32_t)fmax(1.0, round(kResetFadeInSeconds * sampleRate));
    unit->fadeInPos = unit->fadeInLen;
    return unit;
}

double EeveeTimePitchSampleRate(const EeveeTimePitch *unit) {
    return unit ? unit->sampleRate : 0.0;
}

UInt32 EeveeTimePitchChannels(const EeveeTimePitch *unit) {
    return unit ? unit->channels : 0;
}

UInt32 EeveeTimePitchFormatFlags(const EeveeTimePitch *unit) {
    return unit ? unit->formatFlags : 0;
}

bool EeveeTimePitchCanResample(const EeveeTimePitch *unit) {
    return unit && unit->vari != NULL;
}

bool EeveeTimePitchIsFailed(const EeveeTimePitch *unit) {
    return !unit || atomic_load_explicit(&unit->failed, memory_order_acquire);
}

void EeveeTimePitchMarkFailed(EeveeTimePitch *unit) {
    if (!unit) return;
    atomic_store_explicit(&unit->failed, true, memory_order_release);
}

float EeveeTimePitchAppliedRate(const EeveeTimePitch *unit) {
    return unit ? atomic_load_explicit(&unit->rate, memory_order_acquire) : 1.0f;
}

float EeveeTimePitchAppliedSemitones(const EeveeTimePitch *unit) {
    return unit ? atomic_load_explicit(&unit->semitones, memory_order_acquire) : 0.0f;
}

OSStatus EeveeTimePitchSetRate(EeveeTimePitch *unit, float rate) {
    if (!unit || !isfinite(rate) || rate < 0.25f || rate > 4.0f) return kAudioUnitErr_InvalidParameter;
    if (atomic_load_explicit(&unit->failed, memory_order_acquire)) return kAudioUnitErr_Uninitialized;
    float prevRate = atomic_load_explicit(&unit->rate, memory_order_acquire);

    OSStatus s1 = AudioUnitSetParameter(unit->unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, rate, 0);
    if (s1 != noErr) return s1;

    if (unit->vari) {
        OSStatus s2 = AudioUnitSetParameter(unit->vari, kVarispeedParam_PlaybackRate, kAudioUnitScope_Global, 0, rate, 0);
        if (s2 != noErr) {
            // Partial failure rollback: restore AUNewTimePitch to prevRate so units never diverge.
            OSStatus rb = AudioUnitSetParameter(unit->unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, prevRate, 0);
            if (rb != noErr) {
                atomic_store_explicit(&unit->failed, true, memory_order_release);
            }
            return s2;
        }
    }
    atomic_store_explicit(&unit->rate, rate, memory_order_release);
    return noErr;
}

void EeveeTimePitchSetFollows(EeveeTimePitch *unit, bool follows) {
    if (!unit) return;
    atomic_store_explicit(&unit->follows, follows, memory_order_release);
}

OSStatus EeveeTimePitchSetSemitones(EeveeTimePitch *unit, float semitones) {
    if (!unit || !isfinite(semitones) || semitones < -24.0f || semitones > 24.0f) return kAudioUnitErr_InvalidParameter;
    if (atomic_load_explicit(&unit->failed, memory_order_acquire)) return kAudioUnitErr_Uninitialized;
    OSStatus status = AudioUnitSetParameter(unit->unit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, semitones * 100.0f, 0);
    if (status != noErr) return status;
    atomic_store_explicit(&unit->semitones, semitones, memory_order_release);
    return noErr;
}

// Varispeed while following (at 1x too, so going back to normal never switches units); the time-pitch unit
// for independent tempo/pitch stretch, and for pitch alone at normal speed.
static bool wantsVarispeed(const EeveeTimePitch *unit) {
    return unit && unit->vari && atomic_load_explicit(&unit->follows, memory_order_acquire)
           && (atomic_load_explicit(&unit->rate, memory_order_acquire) != 1.0f
               || atomic_load_explicit(&unit->semitones, memory_order_acquire) == 0.0f);
}

bool EeveeTimePitchSwitchPending(const EeveeTimePitch *unit) {
    return unit && (wantsVarispeed(unit) != atomic_load_explicit(&unit->resampling, memory_order_acquire));
}

OSStatus EeveeTimePitchReset(EeveeTimePitch *unit) {
    if (!unit) return kAudioUnitErr_InvalidParameter;
    if (atomic_load_explicit(&unit->failed, memory_order_acquire)) return kAudioUnitErr_Uninitialized;
    OSStatus s1 = AudioUnitReset(unit->unit, kAudioUnitScope_Global, 0);
    OSStatus s2 = unit->vari ? AudioUnitReset(unit->vari, kAudioUnitScope_Global, 0) : noErr;
    for (UInt32 c = 0; c < unit->channels; c++) {
        if (unit->fifo[c]) memset(unit->fifo[c], 0, kFifoFrames * sizeof(float));
    }
    unit->written = unit->read = 0;
    unit->sampleTime = 0;
    unit->fadeInLen = (uint32_t)fmax(1.0, round(kResetFadeInSeconds * unit->sampleRate));
    unit->fadeInPos = 0;
    OSStatus status = (s1 != noErr) ? s1 : s2;
    if (status != noErr) atomic_store_explicit(&unit->failed, true, memory_order_release);
    atomic_store_explicit(&unit->resampling, wantsVarispeed(unit), memory_order_release);
    return status;
}

static void applyPostResetFadeIn(EeveeTimePitch *unit, UInt32 frames, AudioBufferList *data) {
    if (unit->fadeInPos >= unit->fadeInLen) return;
    for (UInt32 i = 0; i < frames && unit->fadeInPos < unit->fadeInLen; i++) {
        unit->fadeInPos++;
        float g = (float)(0.5 * (1.0 - cos(M_PI * (double)unit->fadeInPos / (double)unit->fadeInLen)));
        for (UInt32 b = 0; b < data->mNumberBuffers && b < unit->channels; b++) {
            float *buf = data->mBuffers[b].mData;
            if (buf) buf[i] *= g;
        }
    }
}

OSStatus EeveeTimePitchRender(EeveeTimePitch *unit, UInt32 frames, AudioBufferList *data) {
    if (!unit || atomic_load_explicit(&unit->failed, memory_order_acquire)) return kAudioUnitErr_Uninitialized;
    if (!frames || frames > (UInt32)kEeveeTimePitchMaxFrames) return kAudioUnitErr_TooManyFramesToProcess;
    AudioTimeStamp timestamp = {.mSampleTime = unit->sampleTime, .mFlags = kAudioTimeStampSampleTimeValid};
    AudioUnitRenderActionFlags flags = 0;
    AudioUnit target = atomic_load_explicit(&unit->resampling, memory_order_acquire) ? unit->vari : unit->unit;
    OSStatus status = AudioUnitRender(target, &flags, &timestamp, 0, frames, data);
    if (status == noErr) {
        unit->sampleTime += frames;
        applyPostResetFadeIn(unit, frames, data);
    } else {
        atomic_fetch_add_explicit(&unit->failures, 1, memory_order_relaxed);
    }
    return status;
}

bool EeveeTimePitchProcess(EeveeTimePitch *unit, float *const *channels, UInt32 frames) {
    if (!unit || unit->source || !frames || frames > (UInt32)kEeveeTimePitchMaxFrames) return false;
    if (atomic_load_explicit(&unit->failed, memory_order_acquire)) return false;
    // a FIFO about to overflow (the unit stopped pulling) starts over instead of wrapping onto itself.
    if (unit->written - unit->read + frames > (uint64_t)kFifoFrames) {
        unit->written = unit->read = 0;
        atomic_fetch_add_explicit(&unit->failures, 1, memory_order_relaxed);
        return false;
    }
    for (UInt32 c = 0; c < unit->channels; c++) {
        const float *in = channels[c];
        for (UInt32 i = 0; i < frames; i++) unit->fifo[c][(unit->written + i) & (kFifoFrames - 1)] = in[i];
        unit->output.list.mBuffers[c] = (AudioBuffer){1, frames * (UInt32)sizeof(float), unit->outputData[c]};
    }
    unit->written += frames;
    if (EeveeTimePitchRender(unit, frames, &unit->output.list) != noErr) return false;
    for (UInt32 c = 0; c < unit->channels; c++) {
        const float *out = unit->output.list.mBuffers[c].mData;
        if (out) memcpy(channels[c], out, frames * sizeof(float));
    }
    return true;
}

EeveeTimePitchStats EeveeTimePitchReadStats(EeveeTimePitch *unit) {
    if (!unit) return (EeveeTimePitchStats){0};
    return (EeveeTimePitchStats){
        atomic_load_explicit(&unit->underruns, memory_order_relaxed),
        atomic_load_explicit(&unit->failures, memory_order_relaxed),
        atomic_load_explicit(&unit->largestPull, memory_order_relaxed),
        unit->sampleRate > 0 ? (double)atomic_load_explicit(&unit->consumed, memory_order_relaxed) / unit->sampleRate : 0.0,
        unit->peakLockingKnown,
        unit->peakLocking,
        unit->overlapKnown,
        unit->overlap,
    };
}

/* === Production Engine Core Primitives === */

static EeveeTimePitchTxResult txFailResult(EeveeTimePitch *unit, OSStatus primaryErr,
                                           float prevAppliedSpeed, float prevAppliedSemitones,
                                           bool allowReengageIfHealthy) {
    bool poisoned = !unit || EeveeTimePitchIsFailed(unit);
    if (poisoned) {
        return (EeveeTimePitchTxResult){
            .status = primaryErr,
            .poisoned = true,
            .shouldEngage = false,
            .finalSpeed = 1.0f,
            .finalSemitones = 0.0f,
        };
    }
    bool prevActive = (prevAppliedSpeed != 1.0f || prevAppliedSemitones != 0.0f);
    return (EeveeTimePitchTxResult){
        .status = primaryErr,
        .poisoned = false,
        .shouldEngage = allowReengageIfHealthy && prevActive,
        .finalSpeed = prevAppliedSpeed,
        .finalSemitones = prevAppliedSemitones,
    };
}

static void rollbackOrPoison(EeveeTimePitch *unit, float prevRate, float prevSemi, bool restoreRate, bool restoreSemi) {
    if (!unit) return;
    OSStatus rb1 = restoreRate ? EeveeTimePitchSetRate(unit, prevRate) : noErr;
    OSStatus rb2 = restoreSemi ? EeveeTimePitchSetSemitones(unit, prevSemi) : noErr;
    if (rb1 != noErr || rb2 != noErr) {
        EeveeTimePitchMarkFailed(unit);
    }
}

EeveeTimePitchTxResult EeveeTimePitchApplyTransaction(
    EeveeTimePitch *unit,
    bool tapped,
    float attemptedSpeed,
    float attemptedSemitones,
    float prevAppliedSpeed,
    float prevAppliedSemitones,
    bool currentlyEngaged,
    EeveeTimePitchQuiesceFn quiesceFn,
    void *quiesceCtx) {
    if (!unit || EeveeTimePitchIsFailed(unit)) {
        return txFailResult(unit, kAudioUnitErr_Uninitialized, prevAppliedSpeed, prevAppliedSemitones, false);
    }
    float prevRate = EeveeTimePitchAppliedRate(unit);
    float prevSemi = EeveeTimePitchAppliedSemitones(unit);
    bool normal = (attemptedSpeed == 1.0f && attemptedSemitones == 0.0f);

    OSStatus sr = EeveeTimePitchSetRate(unit, tapped ? attemptedSpeed : 1.0f);
    if (sr != noErr) {
        return txFailResult(unit, sr, prevAppliedSpeed, prevAppliedSemitones, true);
    }

    OSStatus sp = EeveeTimePitchSetSemitones(unit, attemptedSemitones);
    if (sp != noErr) {
        rollbackOrPoison(unit, prevRate, prevSemi, true, false);
        return txFailResult(unit, sp, prevAppliedSpeed, prevAppliedSemitones, true);
    }

    bool engagedNow = currentlyEngaged;
    if (!normal && !engagedNow) {
        if (!quiesceFn || !quiesceFn(quiesceCtx)) {
            rollbackOrPoison(unit, prevRate, prevSemi, true, true);
            return txFailResult(unit, kAudioUnitErr_CannotDoInCurrentContext, prevAppliedSpeed, prevAppliedSemitones, false);
        }
        OSStatus sres = EeveeTimePitchReset(unit);
        if (sres != noErr) {
            EeveeTimePitchMarkFailed(unit);
            return txFailResult(unit, sres, prevAppliedSpeed, prevAppliedSemitones, false);
        }
        engagedNow = true;
    }

    if (engagedNow && EeveeTimePitchSwitchPending(unit)) {
        if (!quiesceFn || !quiesceFn(quiesceCtx)) {
            rollbackOrPoison(unit, prevRate, prevSemi, true, true);
            return txFailResult(unit, kAudioUnitErr_CannotDoInCurrentContext, prevAppliedSpeed, prevAppliedSemitones, true);
        }
        OSStatus sw = EeveeTimePitchReset(unit);
        if (sw != noErr) {
            EeveeTimePitchMarkFailed(unit);
            return txFailResult(unit, sw, prevAppliedSpeed, prevAppliedSemitones, false);
        }
        engagedNow = true;
    }

    return (EeveeTimePitchTxResult){
        .status = noErr,
        .poisoned = false,
        .shouldEngage = engagedNow,
        .finalSpeed = attemptedSpeed,
        .finalSemitones = attemptedSemitones,
    };
}

void EeveeEpochClockAdvance(EeveeEpochClock *clock, UInt32 count, double rate) {
    if (!clock || rate <= 0.0 || count == 0) return;
    uint64_t seq = atomic_load_explicit(&clock->seq, memory_order_relaxed);
    atomic_store_explicit(&clock->seq, seq + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    double prevRate = atomic_load_explicit(&clock->rate, memory_order_relaxed);
    uint64_t frames = atomic_load_explicit(&clock->frames, memory_order_relaxed);
    double base = atomic_load_explicit(&clock->baseSeconds, memory_order_relaxed);
    if (prevRate != rate) {
        if (prevRate > 0.0 && frames > 0) {
            base += (double)frames / prevRate;
            atomic_store_explicit(&clock->baseSeconds, base, memory_order_relaxed);
        }
        atomic_store_explicit(&clock->rate, rate, memory_order_relaxed);
        frames = 0;
    }
    frames += count;
    atomic_store_explicit(&clock->frames, frames, memory_order_relaxed);
    double coherent = base + (double)frames / rate;
    atomic_store_explicit(&clock->lastCoherentSeconds, coherent, memory_order_relaxed);
    atomic_store_explicit(&clock->seq, seq + 2u, memory_order_release);
}

double EeveeEpochClockRead(EeveeEpochClock *clock) {
    if (!clock) return 0.0;
    for (int attempt = 0; attempt < 32; attempt++) {
        uint64_t s1 = atomic_load_explicit(&clock->seq, memory_order_acquire);
        if (s1 & 1u) continue;
        double base = atomic_load_explicit(&clock->baseSeconds, memory_order_relaxed);
        double rate = atomic_load_explicit(&clock->rate, memory_order_relaxed);
        uint64_t frames = atomic_load_explicit(&clock->frames, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        uint64_t s2 = atomic_load_explicit(&clock->seq, memory_order_relaxed);
        if (s1 == s2) {
            return base + (rate > 0.0 ? (double)frames / rate : 0.0);
        }
    }
    // Contention fallback: return single atomic coherent snapshot (NEVER a torn cross-epoch tuple!).
    return atomic_load_explicit(&clock->lastCoherentSeconds, memory_order_acquire);
}

EeveeTimePitch *EeveeTimePitchCacheFindHealthy(EeveeTimePitchCache *cache, bool pull, double rate,
                                               UInt32 channels, UInt32 formatFlags) {
    if (!cache) return NULL;
    for (int i = 0; i < kEeveeUnitCacheSlots; i++) {
        EeveeCachedUnit *e = &cache->slots[i];
        if (e->unit && !EeveeTimePitchIsFailed(e->unit) && e->pull == pull && e->rate == rate
            && e->channels == channels && e->formatFlags == formatFlags) {
            e->lastUsed = ++cache->clock;
            cache->hits++;
            return e->unit;
        }
    }
    cache->misses++;
    return NULL;
}

void EeveeTimePitchCacheTouch(EeveeTimePitchCache *cache, const EeveeTimePitch *unit) {
    if (!cache || !unit) return;
    for (int i = 0; i < kEeveeUnitCacheSlots; i++) {
        if (cache->slots[i].unit == unit) {
            cache->slots[i].lastUsed = ++cache->clock;
            return;
        }
    }
}

EeveeTimePitch *EeveeTimePitchCacheStoreOrEvict(EeveeTimePitchCache *cache, EeveeTimePitch *newUnit,
                                                bool pull, double rate, UInt32 channels, UInt32 formatFlags,
                                                const EeveeTimePitch *otherActive) {
    if (!cache || !newUnit) return NULL;
    int targetIdx = -1;
    for (int i = 0; i < kEeveeUnitCacheSlots; i++) {
        if (!cache->slots[i].unit) {
            targetIdx = i;
            break;
        }
    }
    if (targetIdx < 0) {
        // Priority 2: reclaim failed/poisoned slots not held by otherActive.
        for (int i = 0; i < kEeveeUnitCacheSlots; i++) {
            if (cache->slots[i].unit != otherActive && EeveeTimePitchIsFailed(cache->slots[i].unit)) {
                targetIdx = i;
                break;
            }
        }
    }
    if (targetIdx < 0) {
        // Priority 3: LRU eviction excluding otherActive.
        uint64_t oldest = UINT64_MAX;
        for (int i = 0; i < kEeveeUnitCacheSlots; i++) {
            if (cache->slots[i].unit == otherActive) continue;
            if (cache->slots[i].lastUsed < oldest) {
                oldest = cache->slots[i].lastUsed;
                targetIdx = i;
            }
        }
    }
    if (targetIdx < 0) return NULL;
    EeveeTimePitch *evicted = cache->slots[targetIdx].unit;
    if (evicted) cache->evictions++;
    cache->slots[targetIdx] = (EeveeCachedUnit){newUnit, pull, rate, channels, formatFlags, ++cache->clock};
    return evicted;
}

int EeveeTimePitchCacheActiveCount(const EeveeTimePitchCache *cache) {
    if (!cache) return 0;
    int count = 0;
    for (int i = 0; i < kEeveeUnitCacheSlots; i++) {
        if (cache->slots[i].unit) count++;
    }
    return count;
}

void EeveeTimePitchCacheDisposeAll(EeveeTimePitchCache *cache) {
    if (!cache) return;
    for (int i = 0; i < kEeveeUnitCacheSlots; i++) {
        if (cache->slots[i].unit) {
            EeveeTimePitchDispose(cache->slots[i].unit);
            cache->slots[i] = (EeveeCachedUnit){0};
        }
    }
}

void EeveeRenderGateInit(EeveeRenderGate *gate) {
    if (!gate) return;
    atomic_store_explicit(&gate->engaged, false, memory_order_relaxed);
    atomic_store_explicit(&gate->musicIndex, -1, memory_order_relaxed);
    atomic_store_explicit(&gate->pullSlot, NULL, memory_order_relaxed);
    atomic_store_explicit(&gate->inPlaceSlot, NULL, memory_order_relaxed);
    for (int i = 0; i < kEeveeMaxOutputs; i++) {
        atomic_store_explicit(&gate->busy[i], false, memory_order_relaxed);
        atomic_store_explicit(&gate->pendingDispose[i], false, memory_order_relaxed);
        atomic_store_explicit(&gate->slotGen[i], 0u, memory_order_relaxed);
        atomic_store_explicit(&gate->pendingUnit[i], NULL, memory_order_relaxed);
        atomic_store_explicit(&gate->pendingGen[i], 0u, memory_order_relaxed);
    }
}

uint64_t EeveeRenderGateBindSlot(EeveeRenderGate *gate, int outputIndex) {
    if (!gate || outputIndex < 0 || outputIndex >= kEeveeMaxOutputs) return 0u;
    atomic_store_explicit(&gate->pendingDispose[outputIndex], false, memory_order_release);
    atomic_store_explicit(&gate->pendingUnit[outputIndex], NULL, memory_order_release);
    atomic_store_explicit(&gate->pendingGen[outputIndex], 0u, memory_order_release);
    return atomic_fetch_add_explicit(&gate->slotGen[outputIndex], 1u, memory_order_acq_rel) + 1u;
}

EeveeTimePitch *EeveeRenderGateEnter(EeveeRenderGate *gate, int outputIndex, bool pull, bool *outIsMusic) {
    if (!gate || outputIndex < 0 || outputIndex >= kEeveeMaxOutputs) {
        if (outIsMusic) *outIsMusic = false;
        return NULL;
    }
    // Dekker half 1: publish busy=true (seq_cst) BEFORE reading pendingDispose, musicIndex, engaged, or any unit pointer.
    atomic_store_explicit(&gate->busy[outputIndex], true, memory_order_seq_cst);
    if (atomic_load_explicit(&gate->pendingDispose[outputIndex], memory_order_acquire)) {
        if (outIsMusic) *outIsMusic = false;
        return NULL;
    }
    bool isMusic = (atomic_load_explicit(&gate->musicIndex, memory_order_seq_cst) == outputIndex);
    if (outIsMusic) *outIsMusic = isMusic;
    if (!isMusic) return NULL;
    if (!atomic_load_explicit(&gate->engaged, memory_order_seq_cst)) return NULL;
    EeveeTimePitch *unit = atomic_load_explicit(pull ? &gate->pullSlot : &gate->inPlaceSlot, memory_order_acquire);
    if (unit && EeveeTimePitchIsFailed(unit)) return NULL;
    return unit;
}

void EeveeRenderGateLeave(EeveeRenderGate *gate, int outputIndex) {
    if (!gate || outputIndex < 0 || outputIndex >= kEeveeMaxOutputs) return;
    atomic_store_explicit(&gate->busy[outputIndex], false, memory_order_release);
}

bool EeveeRenderGateWaitOutput(EeveeRenderGate *gate, int outputIndex, int maxPolls, unsigned int pollUs) {
    if (!gate || outputIndex < 0 || outputIndex >= kEeveeMaxOutputs) return true;
    for (int i = 0; i < maxPolls && atomic_load_explicit(&gate->busy[outputIndex], memory_order_seq_cst); i++) {
        sleepMicros(pollUs);
    }
    return !atomic_load_explicit(&gate->busy[outputIndex], memory_order_seq_cst);
}

bool EeveeRenderGateDisengage(EeveeRenderGate *gate, int maxPolls, unsigned int pollUs) {
    if (!gate) return true;
    // Dekker half 2: publish engaged=false (seq_cst) BEFORE observing busy[i] across all outputs.
    atomic_store_explicit(&gate->engaged, false, memory_order_seq_cst);
    bool allIdle = true;
    for (int i = 0; i < kEeveeMaxOutputs; i++) {
        if (!EeveeRenderGateWaitOutput(gate, i, maxPolls, pollUs)) allIdle = false;
    }
    return allIdle;
}

bool EeveeRenderGateTrySwitchMusic(EeveeRenderGate *gate, int nextIndex, int maxPolls, unsigned int pollUs) {
    if (!gate) return false;
    int cur = atomic_load_explicit(&gate->musicIndex, memory_order_acquire);
    if (cur == nextIndex) return true;
    if (!EeveeRenderGateDisengage(gate, maxPolls, pollUs)) {
        // Quiesce timed out: DO NOT switch musicIndex while a callback may still be reading the previous owner!
        return false;
    }
    atomic_store_explicit(&gate->musicIndex, nextIndex, memory_order_seq_cst);
    return true;
}

bool EeveeRenderGateRequestDispose(EeveeRenderGate *gate, int outputIndex, void *unit, uint64_t *outGen) {
    if (outGen) *outGen = 0u;
    if (!gate || !unit || outputIndex < 0 || outputIndex >= kEeveeMaxOutputs) return false;
    // Block duplicate dispose requests BEFORE any TryCompleteDispose call or deferred timer scheduling.
    if (atomic_exchange_explicit(&gate->pendingDispose[outputIndex], true, memory_order_acq_rel)) {
        return false;
    }
    uint64_t gen = atomic_load_explicit(&gate->slotGen[outputIndex], memory_order_acquire);
    if (gen == 0u) {
        gen = atomic_fetch_add_explicit(&gate->slotGen[outputIndex], 1u, memory_order_acq_rel) + 1u;
    }
    atomic_store_explicit(&gate->pendingUnit[outputIndex], unit, memory_order_release);
    atomic_store_explicit(&gate->pendingGen[outputIndex], gen, memory_order_release);
    if (outGen) *outGen = gen;
    return true;
}

EeveeDisposeStatus EeveeRenderGateTryCompleteDispose(EeveeRenderGate *gate, int outputIndex, void *unit, uint64_t gen,
                                                     int maxPolls, unsigned int pollUs) {
    if (!gate || !unit || gen == 0u || outputIndex < 0 || outputIndex >= kEeveeMaxOutputs) return EeveeDisposeStale;
    if (!atomic_load_explicit(&gate->pendingDispose[outputIndex], memory_order_acquire)) return EeveeDisposeStale;
    if (atomic_load_explicit(&gate->pendingUnit[outputIndex], memory_order_acquire) != unit
        || atomic_load_explicit(&gate->pendingGen[outputIndex], memory_order_acquire) != gen
        || atomic_load_explicit(&gate->slotGen[outputIndex], memory_order_acquire) != gen) {
        // Already completed or slot was rebound to a newer unit/generation -> caller MUST stop retrying.
        return EeveeDisposeStale;
    }
    bool isMusic = (atomic_load_explicit(&gate->musicIndex, memory_order_acquire) == outputIndex);
    bool idle = isMusic ? EeveeRenderGateDisengage(gate, maxPolls, pollUs)
                        : EeveeRenderGateWaitOutput(gate, outputIndex, maxPolls, pollUs);
    if (!idle) return EeveeDisposeBusy;
    // Re-verify exact (unit, gen) and atomically claim completion ONCE via pendingGen CAS (gen -> 0).
    if (atomic_load_explicit(&gate->pendingUnit[outputIndex], memory_order_acquire) != unit
        || atomic_load_explicit(&gate->slotGen[outputIndex], memory_order_acquire) != (uint_fast64_t)gen) {
        return EeveeDisposeStale;
    }
    uint_fast64_t expectedGen = (uint_fast64_t)gen;
    if (!atomic_compare_exchange_strong_explicit(&gate->pendingGen[outputIndex], &expectedGen, (uint_fast64_t)0u,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return EeveeDisposeStale;
    }
    if (isMusic) atomic_store_explicit(&gate->musicIndex, -1, memory_order_seq_cst);
    atomic_fetch_add_explicit(&gate->slotGen[outputIndex], 1u, memory_order_acq_rel);
    atomic_store_explicit(&gate->pendingUnit[outputIndex], NULL, memory_order_release);
    atomic_store_explicit(&gate->pendingDispose[outputIndex], false, memory_order_release);
    return EeveeDisposeCompleted;
}

void EeveeMixerDisposeInit(EeveeMixerDisposeTracker *tracker) {
    if (!tracker) return;
    atomic_store_explicit(&tracker->nextGen, 0u, memory_order_relaxed);
    for (int i = 0; i < kEeveeMaxPendingMixers; i++) {
        atomic_store_explicit(&tracker->unit[i], NULL, memory_order_relaxed);
        atomic_store_explicit(&tracker->gen[i], 0u, memory_order_relaxed);
        atomic_store_explicit(&tracker->outputMask[i], 0u, memory_order_relaxed);
    }
}

bool EeveeMixerDisposeIsPending(const EeveeMixerDisposeTracker *tracker, const void *mixerUnit) {
    if (!tracker || !mixerUnit) return false;
    for (int i = 0; i < kEeveeMaxPendingMixers; i++) {
        if (atomic_load_explicit(&tracker->unit[i], memory_order_acquire) == mixerUnit) {
            return true;
        }
    }
    return false;
}

bool EeveeMixerDisposeRequest(EeveeMixerDisposeTracker *tracker, void *mixerUnit, uint32_t outputMask, uint64_t *outGen) {
    if (outGen) *outGen = 0u;
    if (!tracker || !mixerUnit) return false;
    // Reject duplicate requests for the same mixerUnit while already pending.
    for (int i = 0; i < kEeveeMaxPendingMixers; i++) {
        if (atomic_load_explicit(&tracker->unit[i], memory_order_acquire) == mixerUnit) {
            return false;
        }
    }
    for (int i = 0; i < kEeveeMaxPendingMixers; i++) {
        void *expected = NULL;
        if (atomic_compare_exchange_strong_explicit(&tracker->unit[i], &expected, mixerUnit,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            uint64_t g = atomic_fetch_add_explicit(&tracker->nextGen, 1u, memory_order_acq_rel) + 1u;
            atomic_store_explicit(&tracker->outputMask[i], outputMask, memory_order_relaxed);
            atomic_store_explicit(&tracker->gen[i], g, memory_order_release);
            if (outGen) *outGen = g;
            return true;
        }
    }
    return false;
}

EeveeDisposeStatus EeveeMixerDisposeTryComplete(EeveeMixerDisposeTracker *tracker, EeveeRenderGate *gate,
                                                void *mixerUnit, uint64_t gen, int maxPolls, unsigned int pollUs) {
    if (!tracker || !gate || !mixerUnit || gen == 0u) return EeveeDisposeStale;
    int slot = -1;
    uint32_t mask = 0u;
    for (int i = 0; i < kEeveeMaxPendingMixers; i++) {
        if (atomic_load_explicit(&tracker->gen[i], memory_order_acquire) == gen
            && atomic_load_explicit(&tracker->unit[i], memory_order_acquire) == mixerUnit) {
            mask = atomic_load_explicit(&tracker->outputMask[i], memory_order_relaxed);
            slot = i;
            break;
        }
    }
    if (slot < 0) return EeveeDisposeStale;
    for (int i = 0; i < kEeveeMaxOutputs; i++) {
        if (mask != 0u && !(mask & (1u << i))) continue;
        if (!EeveeRenderGateWaitOutput(gate, i, maxPolls, pollUs)) return EeveeDisposeBusy;
    }
    // Claim gen exclusively FIRST (gen -> 0) while unit[slot] still holds slot ownership, then clear unit[slot] LAST.
    uint_fast64_t expectedGen = (uint_fast64_t)gen;
    if (!atomic_compare_exchange_strong_explicit(&tracker->gen[slot], &expectedGen, (uint_fast64_t)0u,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return EeveeDisposeStale;
    }
    atomic_store_explicit(&tracker->outputMask[slot], 0u, memory_order_relaxed);
    atomic_store_explicit(&tracker->unit[slot], NULL, memory_order_release);
    return EeveeDisposeCompleted;
}

static const uint32_t kProfilerUpperUs[kEeveeProfilerBuckets] = {
    50, 100, 200, 300, 400, 500, 750, 1000, 1500,
    2000, 3000, 4000, 5000, 7500, 10000, 15000, 20000, UINT32_MAX,
};

// Lock-free atomic max via CAS retry loop (guaranteed system-wide progress, zero mutex/blocking).
static void atomicMaxU64(atomic_uint_fast64_t *target, uint64_t value) {
    uint_fast64_t val = (uint_fast64_t)value;
    uint_fast64_t cur = atomic_load_explicit(target, memory_order_relaxed);
    while (val > cur && !atomic_compare_exchange_weak_explicit(target, &cur, val, memory_order_relaxed, memory_order_relaxed)) {
    }
}

void EeveeRenderProfilerReset(EeveeRenderProfiler *prof) {
    if (!prof) return;
    for (int i = 0; i < kEeveeProfilerBuckets; i++) {
        atomic_store_explicit(&prof->buckets[i], 0u, memory_order_relaxed);
    }
    atomic_store_explicit(&prof->totalCallbacks, 0u, memory_order_relaxed);
    atomic_store_explicit(&prof->overBudgetCallbacks, 0u, memory_order_relaxed);
    atomic_store_explicit(&prof->maxElapsedUs, 0u, memory_order_relaxed);
    atomic_store_explicit(&prof->maxLoadPermille, 0u, memory_order_relaxed);
}

void EeveeRenderProfilerRecord(EeveeRenderProfiler *prof, uint64_t elapsedUs, uint64_t budgetUs) {
    if (!prof) return;
    int b = kEeveeProfilerBuckets - 1;
    for (int i = 0; i < kEeveeProfilerBuckets - 1; i++) {
        if (elapsedUs <= (uint64_t)kProfilerUpperUs[i]) {
            b = i;
            break;
        }
    }
    atomic_fetch_add_explicit(&prof->buckets[b], 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&prof->totalCallbacks, 1u, memory_order_relaxed);
    atomicMaxU64(&prof->maxElapsedUs, elapsedUs);
    if (budgetUs > 0) {
        if (elapsedUs > budgetUs) atomic_fetch_add_explicit(&prof->overBudgetCallbacks, 1u, memory_order_relaxed);
        uint64_t permille = (elapsedUs * 1000u) / budgetUs;
        atomicMaxU64(&prof->maxLoadPermille, permille);
    }
}

static uint32_t percentileFromBuckets(const uint64_t counts[kEeveeProfilerBuckets], uint64_t total, uint64_t num, uint64_t den, uint32_t maxUs) {
    if (total == 0) return 0;
    uint64_t target = (total * num + den - 1u) / den;
    if (target == 0) target = 1;
    uint64_t acc = 0;
    for (int i = 0; i < kEeveeProfilerBuckets; i++) {
        acc += counts[i];
        if (acc >= target) {
            uint32_t upper = kProfilerUpperUs[i];
            return upper > maxUs ? maxUs : upper;
        }
    }
    return maxUs;
}

EeveeRenderProfilerSnapshot EeveeRenderProfilerRead(const EeveeRenderProfiler *prof) {
    EeveeRenderProfilerSnapshot snap = {0};
    if (!prof) return snap;
    uint64_t counts[kEeveeProfilerBuckets];
    uint64_t sum = 0;
    for (int i = 0; i < kEeveeProfilerBuckets; i++) {
        counts[i] = atomic_load_explicit(&prof->buckets[i], memory_order_relaxed);
        sum += counts[i];
    }
    uint64_t maxUs64 = atomic_load_explicit(&prof->maxElapsedUs, memory_order_relaxed);
    uint32_t maxUs = maxUs64 > (uint64_t)UINT32_MAX ? UINT32_MAX : (uint32_t)maxUs64;
    snap.totalCallbacks = sum;
    snap.overBudgetCallbacks = atomic_load_explicit(&prof->overBudgetCallbacks, memory_order_relaxed);
    snap.maxUs = maxUs;
    snap.p50Us = percentileFromBuckets(counts, sum, 50, 100, maxUs);
    snap.p99Us = percentileFromBuckets(counts, sum, 99, 100, maxUs);
    snap.p999Us = percentileFromBuckets(counts, sum, 999, 1000, maxUs);
    snap.maxLoadPercent = (double)atomic_load_explicit(&prof->maxLoadPermille, memory_order_relaxed) / 10.0;
    return snap;
}
