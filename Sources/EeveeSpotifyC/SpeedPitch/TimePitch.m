#import "TimePitch.h"
#import <math.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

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
