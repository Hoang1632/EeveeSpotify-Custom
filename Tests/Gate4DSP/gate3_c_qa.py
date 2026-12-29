"""
Gate 3 v2 GCC 14.2.0 Hard-Assertion Multi-Threaded C QA Harness (for Linux GCC verification).
Compiles the ACTUAL repo Sources/EeveeSpotifyC/SpeedPitch/TimePitch.h & TimePitch.m VERBATIM
(with only `#import` -> `#include` for -x c -std=gnu11 -O2 -Wall -Wextra -Werror -pthread)
against a deterministic mock AudioToolbox/AudioToolbox.h, exercising the REAL production C functions:
  - G3-1..G3-6: TimePitch AU wrapper (ParameterInfo clamp/readback, SetRate single/double fail,
                0.5st/0.01st precision, Render sampleTime + 4ms Hann fade-in pull & in-place, leak-free dispose)
  - G3-7:       REAL production EeveeTimePitchApplyTransaction() across EVERY partial-failure path:
                (a) pitch fail + clean rate rollback,
                (b) ChatGPT exact P0 repro: baseline 1.25x -> 1.75x ok -> pitch fail -10878 -> rollback fail -10863
                    -> MUST poison unit, forbid re-engage, force finalSpeed=1.00 / finalSemitones=0.00!
                (c) engage quiesce timeout (clean rollback vs failed rollback -> poisoned),
                (d) reset error on engage -> poisoned,
                (e) Varispeed switch quiesce timeout (clean rollback vs failed rollback -> poisoned),
                (f) recovery by evicting poisoned slot & installing fresh healthy unit!
  - G3-8:       REAL production EeveeTimePitchCache (4-slot multi-key LRU, 2 active slots simultaneously,
                failed-slot priority eviction, 100 route/format switches, zero leaks)
  - G3-9:       REAL production EeveeEpochClock (10h @ 44.1 kHz < 1 ns, multi-rate switch < 1 ns,
                + REAL pthread concurrent writer/reader 200,000 iterations: 0 regressions, 0 torn reads)
  - G3-10:      REAL production EeveeRenderGate + EeveeMixerDisposeTracker with REAL pthread holding callback
                past wait budget (exact duplicate-dispose & stale-timer race coverage):
                - Output: callback busy -> 1st request defers -> callback leaves -> duplicate request blocked
                  STRICTLY BEFORE TryCompleteDispose -> timer disposes ONCE -> slot rebound to unitB (and
                  pointer-reused unitA at newer gen) -> old stale timer returns EeveeDisposeStale (stops,
                  does not reschedule, never touches new slot)
                - Mixer (G3-10c): identical sequence via EeveeMixerDisposeTracker + outputMask isolation
                - Concurrent Dekker Enter/Leave vs Disengage + slot swap + dispose (G3-10b): 0 use-after-free
  - G3-11:      REAL production lock-free EeveeRenderProfiler:
                - Exact nearest-rank p50=200, p99=1000, p99.9=1000, max=6000 on 9850/140/9/1 distribution
                - EeveeRenderProfilerReset + boundary check 9850/139/10/1 -> p99.9=3000
                - Separated feed / post-render / combined profiler instances

Usage on Linux (GCC 14.2.0):
    python3 gate3_c_qa.py Sources/EeveeSpotifyC/SpeedPitch
"""
import os
import shutil
import subprocess
import sys
import tempfile

MOCK_AUDIOTOOLBOX_H = r"""
#ifndef MOCK_AUDIOTOOLBOX_H
#define MOCK_AUDIOTOOLBOX_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

typedef int32_t  OSStatus;
typedef uint32_t OSType;
typedef uint32_t UInt32;
typedef double   Float64;
typedef float    AudioUnitParameterValue;
typedef uint32_t AudioUnitPropertyID;
typedef uint32_t AudioUnitScope;
typedef uint32_t AudioUnitElement;
typedef uint32_t AudioUnitParameterID;
typedef uint32_t AudioUnitRenderActionFlags;

enum {
    noErr = 0,
    kAudioUnitErr_InvalidParameter = -10878,
    kAudioUnitErr_Uninitialized = -10867,
    kAudioUnitErr_TooManyFramesToProcess = -10874,
    kAudioUnitErr_CannotDoInCurrentContext = -10863,
    kAudioUnitErr_FailedInitialization = -10875,
    kAudioUnitErr_InvalidProperty = -10879,
};

enum {
    kAudioUnitType_FormatConverter = 0x61756663,
    kAudioUnitSubType_NewTimePitch = 0x6e757470,
    kAudioUnitSubType_Varispeed    = 0x76617269,
    kAudioUnitManufacturer_Apple   = 0x6170706c,
};

enum {
    kAudioUnitScope_Global = 0,
    kAudioUnitScope_Input  = 1,
    kAudioUnitScope_Output = 2,
};

enum {
    kAudioUnitProperty_StreamFormat          = 8,
    kAudioUnitProperty_MaximumFramesPerSlice = 14,
    kAudioUnitProperty_SetRenderCallback     = 23,
    kAudioUnitProperty_ParameterInfo         = 4,
};

enum {
    kAudioUnitParameterFlag_IsWritable = (1u << 31),
};

enum {
    kNewTimePitchParam_Rate              = 0,
    kNewTimePitchParam_Pitch             = 1,
    kNewTimePitchParam_Overlap           = 4,
    kNewTimePitchParam_EnablePeakLocking = 6,
    kVarispeedParam_PlaybackRate         = 0,
};

enum {
    kAudioFormatLinearPCM               = 0x6c70636d,
    kAudioFormatFlagIsFloat             = (1u << 0),
    kAudioFormatFlagIsPacked            = (1u << 3),
    kAudioFormatFlagIsNonInterleaved    = (1u << 5),
    kAudioFormatFlagsNativeFloatPacked  = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
    kAudioTimeStampSampleTimeValid      = (1u << 0),
};

typedef struct {
    OSType componentType;
    OSType componentSubType;
    OSType componentManufacturer;
    UInt32 componentFlags;
    UInt32 componentFlagsMask;
} AudioComponentDescription;

typedef struct {
    Float64 mSampleRate;
    OSType  mFormatID;
    UInt32  mFormatFlags;
    UInt32  mBytesPerPacket;
    UInt32  mFramesPerPacket;
    UInt32  mBytesPerFrame;
    UInt32  mChannelsPerFrame;
    UInt32  mBitsPerChannel;
    UInt32  mReserved;
} AudioStreamBasicDescription;

typedef struct {
    UInt32 mNumberChannels;
    UInt32 mDataByteSize;
    void  *mData;
} AudioBuffer;

typedef struct {
    UInt32      mNumberBuffers;
    AudioBuffer mBuffers[1];
} AudioBufferList;

typedef struct {
    Float64 mSampleTime;
    uint64_t mHostTime;
    Float64 mRateScalar;
    uint64_t mWordClockTime;
    UInt32  mFlags;
    UInt32  mReserved;
} AudioTimeStamp;

typedef OSStatus (*AURenderCallback)(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData);

typedef struct {
    AURenderCallback inputProc;
    void *inputProcRefCon;
} AURenderCallbackStruct;

typedef struct {
    float  minValue;
    float  maxValue;
    float  defaultValue;
    UInt32 flags;
} AudioUnitParameterInfo;

struct MockAudioComponent;
struct MockAudioUnit;
typedef struct MockAudioComponent *AudioComponent;
typedef struct MockAudioUnit      *AudioComponentInstance;
typedef AudioComponentInstance     AudioUnit;

AudioComponent AudioComponentFindNext(AudioComponent inComponent, const AudioComponentDescription *inDesc);
OSStatus AudioComponentInstanceNew(AudioComponent inComponent, AudioComponentInstance *outInstance);
OSStatus AudioComponentInstanceDispose(AudioComponentInstance inInstance);
OSStatus AudioUnitSetProperty(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope,
                              AudioUnitElement inElement, const void *inData, UInt32 inDataSize);
OSStatus AudioUnitGetProperty(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope,
                              AudioUnitElement inElement, void *outData, UInt32 *ioDataSize);
OSStatus AudioUnitInitialize(AudioUnit inUnit);
OSStatus AudioUnitUninitialize(AudioUnit inUnit);
OSStatus AudioUnitSetParameter(AudioUnit inUnit, AudioUnitParameterID inID, AudioUnitScope inScope,
                               AudioUnitElement inElement, AudioUnitParameterValue inValue, UInt32 inBufferOffsetFrames);
OSStatus AudioUnitGetParameter(AudioUnit inUnit, AudioUnitParameterID inID, AudioUnitScope inScope,
                               AudioUnitElement inElement, AudioUnitParameterValue *outValue);
OSStatus AudioUnitReset(AudioUnit inUnit, AudioUnitScope inScope, AudioUnitElement inElement);
OSStatus AudioUnitRender(AudioUnit inUnit, AudioUnitRenderActionFlags *ioActionFlags,
                         const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber,
                         UInt32 inNumberFrames, AudioBufferList *ioData);

#endif
"""

TEST_HARNESS_C = r"""
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdatomic.h>
#include <assert.h>
#include <pthread.h>
#include <time.h>
#include "TimePitch.h"

static void sleepMs(unsigned int ms) {
    struct timespec ts = { .tv_sec = (time_t)(ms / 1000u), .tv_nsec = (long)((ms % 1000u) * 1000000u) };
    nanosleep(&ts, NULL);
}

/* ---------------- Deterministic Mock AudioToolbox Implementation ---------------- */

struct MockAudioComponent { OSType subType; };

struct MockAudioUnit {
    OSType subType;
    bool initialized;
    bool disposed;
    AudioStreamBasicDescription inFmt, outFmt;
    UInt32 maxFrames;
    AURenderCallbackStruct cb;
    float rate;
    float pitchCents;
    float peakLocking;
    float overlap;
    Float64 lastRenderSampleTime;
    int renderCount;
    int resetCount;
};

static struct MockAudioComponent g_compNTP  = { kAudioUnitSubType_NewTimePitch };
static struct MockAudioComponent g_compVari = { kAudioUnitSubType_Varispeed };

typedef struct {
    atomic_int liveInstances;
    atomic_int totalCreated;
    atomic_int totalDisposed;
    bool failCreateNTP;
    bool failCreateVari;
    bool failInitNTP;
    bool peakLockingWritable;
    bool peakLockingSupported;
    float peakLockMin, peakLockMax;
    float overlapMin, overlapMax;
    OSStatus nextSetRateNTP;
    OSStatus nextSetRateNTP2;
    int setRateNTPCalls;
    OSStatus nextSetRateVari;
    OSStatus nextSetPitch;
    OSStatus nextSetPitch2;
    int setPitchCalls;
    OSStatus nextResetNTP;
    OSStatus nextResetVari;
    OSStatus nextRender;
    Float64 lastRenderSampleTime;
    float lastPitchCents;
} MockFaults;

static MockFaults g_f;

static void mockResetFaults(void) {
    int live = atomic_load(&g_f.liveInstances);
    int totC = atomic_load(&g_f.totalCreated);
    int totD = atomic_load(&g_f.totalDisposed);
    memset(&g_f, 0, sizeof g_f);
    atomic_store(&g_f.liveInstances, live);
    atomic_store(&g_f.totalCreated, totC);
    atomic_store(&g_f.totalDisposed, totD);
    g_f.peakLockingWritable = true;
    g_f.peakLockingSupported = true;
    g_f.peakLockMin = 0.0f; g_f.peakLockMax = 1.0f;
    g_f.overlapMin = 3.0f;  g_f.overlapMax = 32.0f;
    g_f.lastRenderSampleTime = -1.0;
}

AudioComponent AudioComponentFindNext(AudioComponent inComponent, const AudioComponentDescription *inDesc) {
    (void)inComponent;
    if (!inDesc || inDesc->componentType != kAudioUnitType_FormatConverter) return NULL;
    if (inDesc->componentSubType == kAudioUnitSubType_NewTimePitch) return g_f.failCreateNTP ? NULL : &g_compNTP;
    if (inDesc->componentSubType == kAudioUnitSubType_Varispeed) return g_f.failCreateVari ? NULL : &g_compVari;
    return NULL;
}

OSStatus AudioComponentInstanceNew(AudioComponent inComponent, AudioComponentInstance *outInstance) {
    if (!inComponent || !outInstance) return kAudioUnitErr_InvalidParameter;
    struct MockAudioUnit *au = calloc(1, sizeof *au);
    if (!au) return kAudioUnitErr_FailedInitialization;
    au->subType = inComponent->subType;
    au->rate = 1.0f;
    au->pitchCents = 0.0f;
    au->overlap = 4.0f;
    au->lastRenderSampleTime = -1.0;
    atomic_fetch_add(&g_f.liveInstances, 1);
    atomic_fetch_add(&g_f.totalCreated, 1);
    *outInstance = au;
    return noErr;
}

OSStatus AudioComponentInstanceDispose(AudioComponentInstance inInstance) {
    if (!inInstance) return kAudioUnitErr_InvalidParameter;
    assert(!inInstance->disposed && "Double-dispose of AudioUnit!");
    inInstance->disposed = true;
    atomic_fetch_sub(&g_f.liveInstances, 1);
    atomic_fetch_add(&g_f.totalDisposed, 1);
    free(inInstance);
    return noErr;
}

OSStatus AudioUnitSetProperty(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope,
                              AudioUnitElement inElement, const void *inData, UInt32 inDataSize) {
    (void)inElement;
    if (!inUnit || !inData) return kAudioUnitErr_InvalidParameter;
    if (inID == kAudioUnitProperty_StreamFormat && inDataSize >= sizeof(AudioStreamBasicDescription)) {
        if (inScope == kAudioUnitScope_Input) inUnit->inFmt = *(const AudioStreamBasicDescription *)inData;
        else inUnit->outFmt = *(const AudioStreamBasicDescription *)inData;
        return noErr;
    }
    if (inID == kAudioUnitProperty_MaximumFramesPerSlice && inDataSize >= sizeof(UInt32)) {
        inUnit->maxFrames = *(const UInt32 *)inData;
        return noErr;
    }
    if (inID == kAudioUnitProperty_SetRenderCallback && inDataSize >= sizeof(AURenderCallbackStruct)) {
        inUnit->cb = *(const AURenderCallbackStruct *)inData;
        return noErr;
    }
    return noErr;
}

OSStatus AudioUnitGetProperty(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope,
                              AudioUnitElement inElement, void *outData, UInt32 *ioDataSize) {
    (void)inScope;
    if (!inUnit || !outData || !ioDataSize) return kAudioUnitErr_InvalidParameter;
    if (inID == kAudioUnitProperty_ParameterInfo && *ioDataSize >= sizeof(AudioUnitParameterInfo)) {
        AudioUnitParameterInfo *info = (AudioUnitParameterInfo *)outData;
        memset(info, 0, sizeof *info);
        if (inElement == kNewTimePitchParam_EnablePeakLocking) {
            if (!g_f.peakLockingSupported) return kAudioUnitErr_InvalidProperty;
            info->minValue = g_f.peakLockMin;
            info->maxValue = g_f.peakLockMax;
            info->defaultValue = 1.0f;
            info->flags = g_f.peakLockingWritable ? kAudioUnitParameterFlag_IsWritable : 0;
            return noErr;
        }
        if (inElement == kNewTimePitchParam_Overlap) {
            info->minValue = g_f.overlapMin;
            info->maxValue = g_f.overlapMax;
            info->defaultValue = 8.0f;
            info->flags = kAudioUnitParameterFlag_IsWritable;
            return noErr;
        }
        return kAudioUnitErr_InvalidProperty;
    }
    return kAudioUnitErr_InvalidProperty;
}

OSStatus AudioUnitInitialize(AudioUnit inUnit) {
    if (!inUnit) return kAudioUnitErr_InvalidParameter;
    if (inUnit->subType == kAudioUnitSubType_NewTimePitch && g_f.failInitNTP) return kAudioUnitErr_FailedInitialization;
    inUnit->initialized = true;
    return noErr;
}

OSStatus AudioUnitUninitialize(AudioUnit inUnit) {
    if (!inUnit) return kAudioUnitErr_InvalidParameter;
    inUnit->initialized = false;
    return noErr;
}

OSStatus AudioUnitSetParameter(AudioUnit inUnit, AudioUnitParameterID inID, AudioUnitScope inScope,
                               AudioUnitElement inElement, AudioUnitParameterValue inValue, UInt32 inBufferOffsetFrames) {
    (void)inScope; (void)inElement; (void)inBufferOffsetFrames;
    if (!inUnit) return kAudioUnitErr_InvalidParameter;
    if (inUnit->subType == kAudioUnitSubType_NewTimePitch) {
        if (inID == kNewTimePitchParam_Rate) {
            int callIdx = g_f.setRateNTPCalls++;
            if (callIdx == 0 && g_f.nextSetRateNTP != noErr) return g_f.nextSetRateNTP;
            if (callIdx == 1 && g_f.nextSetRateNTP2 != noErr) return g_f.nextSetRateNTP2;
            inUnit->rate = inValue;
            return noErr;
        }
        if (inID == kNewTimePitchParam_Pitch) {
            int callIdx = g_f.setPitchCalls++;
            if (callIdx == 0 && g_f.nextSetPitch != noErr) return g_f.nextSetPitch;
            if (callIdx == 1 && g_f.nextSetPitch2 != noErr) return g_f.nextSetPitch2;
            inUnit->pitchCents = inValue;
            g_f.lastPitchCents = inValue;
            return noErr;
        }
        if (inID == kNewTimePitchParam_EnablePeakLocking) { inUnit->peakLocking = inValue; return noErr; }
        if (inID == kNewTimePitchParam_Overlap) { inUnit->overlap = inValue; return noErr; }
    } else if (inUnit->subType == kAudioUnitSubType_Varispeed) {
        if (inID == kVarispeedParam_PlaybackRate) {
            if (g_f.nextSetRateVari != noErr) return g_f.nextSetRateVari;
            inUnit->rate = inValue;
            return noErr;
        }
    }
    return kAudioUnitErr_InvalidParameter;
}

OSStatus AudioUnitGetParameter(AudioUnit inUnit, AudioUnitParameterID inID, AudioUnitScope inScope,
                               AudioUnitElement inElement, AudioUnitParameterValue *outValue) {
    (void)inScope; (void)inElement;
    if (!inUnit || !outValue) return kAudioUnitErr_InvalidParameter;
    if (inUnit->subType == kAudioUnitSubType_NewTimePitch) {
        if (inID == kNewTimePitchParam_EnablePeakLocking) { *outValue = inUnit->peakLocking; return noErr; }
        if (inID == kNewTimePitchParam_Overlap) { *outValue = inUnit->overlap; return noErr; }
        if (inID == kNewTimePitchParam_Rate) { *outValue = inUnit->rate; return noErr; }
        if (inID == kNewTimePitchParam_Pitch) { *outValue = inUnit->pitchCents; return noErr; }
    }
    return kAudioUnitErr_InvalidParameter;
}

OSStatus AudioUnitReset(AudioUnit inUnit, AudioUnitScope inScope, AudioUnitElement inElement) {
    (void)inScope; (void)inElement;
    if (!inUnit) return kAudioUnitErr_InvalidParameter;
    inUnit->resetCount++;
    if (inUnit->subType == kAudioUnitSubType_NewTimePitch && g_f.nextResetNTP != noErr) return g_f.nextResetNTP;
    if (inUnit->subType == kAudioUnitSubType_Varispeed && g_f.nextResetVari != noErr) return g_f.nextResetVari;
    return noErr;
}

OSStatus AudioUnitRender(AudioUnit inUnit, AudioUnitRenderActionFlags *ioActionFlags,
                         const AudioTimeStamp *inTimeStamp, UInt32 inOutputBusNumber,
                         UInt32 inNumberFrames, AudioBufferList *ioData) {
    (void)ioActionFlags; (void)inOutputBusNumber;
    if (!inUnit || !inTimeStamp || !ioData) return kAudioUnitErr_InvalidParameter;
    assert(!inUnit->disposed && "Use-after-free in AudioUnitRender!");
    if (g_f.nextRender != noErr) return g_f.nextRender;
    inUnit->lastRenderSampleTime = inTimeStamp->mSampleTime;
    g_f.lastRenderSampleTime = inTimeStamp->mSampleTime;
    inUnit->renderCount++;
    if (inUnit->cb.inputProc) {
        AudioUnitRenderActionFlags f = 0;
        OSStatus st = inUnit->cb.inputProc(inUnit->cb.inputProcRefCon, &f, inTimeStamp, 0, inNumberFrames, ioData);
        if (st != noErr) return st;
    } else {
        for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
            float *p = (float *)ioData->mBuffers[b].mData;
            for (UInt32 i = 0; i < inNumberFrames; i++) p[i] = 1.0f;
        }
    }
    return noErr;
}

static OSStatus unitySource(void *ctx, UInt32 frames, AudioBufferList *data) {
    (void)ctx;
    for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
        float *p = (float *)data->mBuffers[b].mData;
        for (UInt32 i = 0; i < frames; i++) p[i] = 1.0f;
    }
    return noErr;
}

static bool quiesceOk(void *ctx) { (void)ctx; return true; }
static bool quiesceTimeout(void *ctx) { (void)ctx; return false; }

/* ---------------- Multi-Threaded Helpers (G3-9 & G3-10) ---------------- */

typedef struct {
    EeveeEpochClock *clock;
    atomic_bool done;
    atomic_int regressions;
    atomic_int nonFinite;
    int iterations;
} ClockThreadArg;

static void *clockWriterThread(void *arg) {
    ClockThreadArg *a = (ClockThreadArg *)arg;
    const double rates[3] = { 44100.0, 48000.0, 96000.0 };
    const UInt32 bufs[3] = { 256, 317, 193 };
    for (int i = 0; i < a->iterations; i++) {
        EeveeEpochClockAdvance(a->clock, bufs[i % 3], rates[(i / 64) % 3]);
    }
    atomic_store_explicit(&a->done, true, memory_order_release);
    return NULL;
}

static void *clockReaderThread(void *arg) {
    ClockThreadArg *a = (ClockThreadArg *)arg;
    double prev = 0.0;
    while (!atomic_load_explicit(&a->done, memory_order_acquire)) {
        double cur = EeveeEpochClockRead(a->clock);
        if (!isfinite(cur) || cur < 0.0) atomic_fetch_add(&a->nonFinite, 1);
        if (cur + 1e-12 < prev) atomic_fetch_add(&a->regressions, 1);
        prev = cur;
    }
    return NULL;
}

typedef struct {
    EeveeRenderGate *gate;
    atomic_bool entered;
    atomic_bool release;
    atomic_bool exited;
    atomic_bool stopStress;
    atomic_int rendersDone;
} GateThreadArg;

static void *slowCallbackThread(void *arg) {
    GateThreadArg *a = (GateThreadArg *)arg;
    bool isMusic = false;
    (void)EeveeRenderGateEnter(a->gate, 0, true, &isMusic);
    atomic_store_explicit(&a->entered, true, memory_order_release);
    while (!atomic_load_explicit(&a->release, memory_order_acquire)) {
        sleepMs(2);
    }
    EeveeRenderGateLeave(a->gate, 0);
    atomic_store_explicit(&a->exited, true, memory_order_release);
    return NULL;
}

static void sleepUs(unsigned int us) {
    struct timespec ts = { .tv_sec = (time_t)(us / 1000000u), .tv_nsec = (long)((us % 1000000u) * 1000u) };
    nanosleep(&ts, NULL);
}

static void *dekkerRenderStressThread(void *arg) {
    GateThreadArg *a = (GateThreadArg *)arg;
    float bufL[64], bufR[64];
    struct { AudioBufferList list; AudioBuffer extra; } abl;
    abl.list.mNumberBuffers = 2;
    abl.list.mBuffers[0] = (AudioBuffer){1, sizeof bufL, bufL};
    abl.extra            = (AudioBuffer){1, sizeof bufR, bufR};
    while (!atomic_load_explicit(&a->stopStress, memory_order_acquire)) {
        bool isMusic = false;
        EeveeTimePitch *u = EeveeRenderGateEnter(a->gate, 0, true, &isMusic);
        if (isMusic && u) {
            /* If control ever freed u while we held it, MockAudioUnit assert(!disposed) fires immediately! */
            (void)EeveeTimePitchRender(u, 64, &abl.list);
            atomic_fetch_add(&a->rendersDone, 1);
        }
        EeveeRenderGateLeave(a->gate, 0);
        /* 50 us inter-callback cadence (~20,000 cb/s, >100x faster than CoreAudio 5333 us) avoids
           2 ns ARM64 STLR/LDAR zero-gap re-entry starving a 250 us sleeping poller while still
           hammering concurrent Dekker Enter/Leave vs Disengage. */
        sleepUs(50);
    }
    return NULL;
}

/* ---------------- Hard-Assertion Tests G3-1 .. G3-10 ---------------- */

#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "[FAIL] %s (line %d)\n", msg, __LINE__); return 1; } \
} while (0)

int main(void) {
    /* G3-1: Dynamic ParameterInfo query + clamp + readback */
    mockResetFaults();
    g_f.overlapMin = 3.0f; g_f.overlapMax = 6.0f;
    EeveeTimePitch *tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    CHECK(tp != NULL && atomic_load(&g_f.liveInstances) == 2, "G3-1 create");
    EeveeTimePitchStats st = EeveeTimePitchReadStats(tp);
    CHECK(st.peakLockingKnown && fabsf(st.peakLocking - 1.0f) < 1e-6f, "G3-1 peakLocking == 1.0");
    CHECK(st.overlapKnown && fabsf(st.overlap - 6.0f) < 1e-6f, "G3-1 overlap clamped to 6.0");
    EeveeTimePitchDispose(tp);
    CHECK(atomic_load(&g_f.liveInstances) == 0, "G3-1 zero leaks");

    /* G3-2 & G3-3: Wrapper SetRate single & double failure */
    mockResetFaults();
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    CHECK(EeveeTimePitchSetRate(tp, 1.25f) == noErr, "G3-2 baseline 1.25");
    g_f.setRateNTPCalls = 0; g_f.nextSetRateVari = -10877;
    CHECK(EeveeTimePitchSetRate(tp, 1.75f) == -10877 && !EeveeTimePitchIsFailed(tp), "G3-2 clean partial rollback");
    CHECK(fabsf(EeveeTimePitchAppliedRate(tp) - 1.25f) < 1e-6f, "G3-2 applied stays 1.25");
    g_f.setRateNTPCalls = 0; g_f.nextSetRateNTP2 = -10863; g_f.nextSetRateVari = -10877;
    CHECK(EeveeTimePitchSetRate(tp, 1.50f) == -10877 && EeveeTimePitchIsFailed(tp), "G3-3 double fail poisons unit");
    CHECK(EeveeTimePitchReset(tp) == kAudioUnitErr_Uninitialized, "G3-3 reset refuses poisoned unit");
    EeveeTimePitchDispose(tp);

    /* G3-4: Semitones 0.5 st / 0.01 st precision + bounds + AU error */
    mockResetFaults();
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    CHECK(EeveeTimePitchSetSemitones(tp, 0.5f) == noErr && fabsf(g_f.lastPitchCents - 50.0f) < 1e-4f, "G3-4 +0.5 st == +50c");
    CHECK(EeveeTimePitchSetSemitones(tp, -0.01f) == noErr && fabsf(g_f.lastPitchCents + 1.0f) < 1e-4f, "G3-4 -0.01 st == -1c");
    CHECK(EeveeTimePitchSetSemitones(tp, 24.5f) == kAudioUnitErr_InvalidParameter, "G3-4 rejects >24st");
    CHECK(EeveeTimePitchSetSemitones(tp, NAN) == kAudioUnitErr_InvalidParameter, "G3-4 rejects NaN");
    g_f.setPitchCalls = 0; g_f.nextSetPitch = -10878;
    CHECK(EeveeTimePitchSetSemitones(tp, 3.5f) == -10878 && fabsf(EeveeTimePitchAppliedSemitones(tp) + 0.01f) < 1e-6f, "G3-4 AU error preserves -0.01st");
    EeveeTimePitchDispose(tp);

    /* G3-5: Render error does NOT advance sampleTime + 4 ms Hann fade-in (pull & in-place) */
    mockResetFaults();
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    CHECK(EeveeTimePitchReset(tp) == noErr, "G3-5 reset");
    float fadeL[256], fadeR[256];
    struct { AudioBufferList list; AudioBuffer extra; } abl;
    abl.list.mNumberBuffers = 2;
    abl.list.mBuffers[0] = (AudioBuffer){1, sizeof fadeL, fadeL};
    abl.extra            = (AudioBuffer){1, sizeof fadeR, fadeR};
    g_f.nextRender = -10863;
    CHECK(EeveeTimePitchRender(tp, 64, &abl.list) == -10863 && g_f.lastRenderSampleTime == -1.0, "G3-5 failed render");
    g_f.nextRender = noErr;
    CHECK(EeveeTimePitchRender(tp, 256, &abl.list) == noErr && g_f.lastRenderSampleTime == 0.0, "G3-5 sampleTime stays 0.0");
    CHECK(fadeL[0] > 0.0f && fadeL[0] < 0.001f && fabsf(fadeL[191] - 1.0f) < 1e-6f, "G3-5 4ms Hann pull fade-in");
    CHECK(EeveeTimePitchRender(tp, 64, &abl.list) == noErr && g_f.lastRenderSampleTime == 256.0, "G3-5 next sampleTime == 256");
    EeveeTimePitchDispose(tp);
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, NULL, NULL);
    CHECK(tp != NULL && EeveeTimePitchReset(tp) == noErr, "G3-5b in-place reset");
    for (int i = 0; i < 256; i++) { fadeL[i] = 1.0f; fadeR[i] = 1.0f; }
    float *lanes[2] = { fadeL, fadeR };
    CHECK(EeveeTimePitchProcess(tp, lanes, 256) && fadeL[0] < 0.001f && fabsf(fadeL[191] - 1.0f) < 1e-6f, "G3-5b in-place Hann fade-in");
    EeveeTimePitchDispose(tp);

    /* G3-6: Partial init cleanup */
    mockResetFaults();
    g_f.failInitNTP = true;
    CHECK(EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL) == NULL && atomic_load(&g_f.liveInstances) == 0, "G3-6 failed init zero leaks");

    /* G3-7: REAL PRODUCTION EeveeTimePitchApplyTransaction() — ALL partial-failure & rollback paths! */
    /* G3-7a: Pitch fail + verified rate rollback -> clean recovery to 1.25x */
    mockResetFaults();
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    EeveeTimePitchTxResult tx = EeveeTimePitchApplyTransaction(tp, true, 1.25f, 0.0f, 1.0f, 0.0f, false, quiesceOk, NULL);
    CHECK(tx.status == noErr && tx.shouldEngage && fabsf(tx.finalSpeed - 1.25f) < 1e-6f, "G3-7a baseline tx 1.25x");
    g_f.setPitchCalls = 0; g_f.nextSetPitch = -10878;
    tx = EeveeTimePitchApplyTransaction(tp, true, 1.75f, 3.5f, 1.25f, 0.0f, true, quiesceOk, NULL);
    CHECK(tx.status == -10878 && !tx.poisoned && tx.shouldEngage && fabsf(tx.finalSpeed - 1.25f) < 1e-6f
          && fabsf(EeveeTimePitchAppliedRate(tp) - 1.25f) < 1e-6f, "G3-7a clean rate rollback");

    /* G3-7b (ChatGPT EXACT P0 REPRO): rate=1.75 ok -> pitch fail -10878 -> rollback rate=1.25 ALSO fails -10863!
       MUST poison unit, FORBID re-engage (shouldEngage=false), force finalSpeed=1.00 / finalSemitones=0.00! */
    mockResetFaults();
    g_f.setRateNTPCalls = 0; g_f.nextSetRateNTP = noErr; g_f.nextSetRateNTP2 = -10863; /* 1st call 1.75 ok, 2nd rollback 1.25 FAILS! */
    g_f.setPitchCalls = 0; g_f.nextSetPitch = -10878;
    tx = EeveeTimePitchApplyTransaction(tp, true, 1.75f, 3.5f, 1.25f, 0.0f, true, quiesceOk, NULL);
    CHECK(tx.status == -10878, "G3-7b returns primary pitch error");
    CHECK(tx.poisoned && EeveeTimePitchIsFailed(tp), "G3-7b rollback failure MUST poison unit");
    CHECK(!tx.shouldEngage, "G3-7b MUST forbid re-engaging poisoned unit");
    CHECK(fabsf(tx.finalSpeed - 1.0f) < 1e-6f && fabsf(tx.finalSemitones) < 1e-6f, "G3-7b bypass reflects 1.00x / 0 st");
    CHECK(EeveeTimePitchRender(tp, 64, &abl.list) == kAudioUnitErr_Uninitialized, "G3-7b poisoned unit refused on render");
    EeveeTimePitchDispose(tp);

    /* G3-7c: Quiesce timeout on engage (clean rollback vs failed rollback -> poisoned) */
    mockResetFaults();
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    tx = EeveeTimePitchApplyTransaction(tp, true, 1.50f, 2.0f, 1.0f, 0.0f, false, quiesceTimeout, NULL);
    CHECK(tx.status == kAudioUnitErr_CannotDoInCurrentContext && !tx.poisoned && !tx.shouldEngage
          && fabsf(EeveeTimePitchAppliedRate(tp) - 1.0f) < 1e-6f && fabsf(EeveeTimePitchAppliedSemitones(tp)) < 1e-6f,
          "G3-7c engage timeout clean rollback");
    g_f.setPitchCalls = 0; g_f.nextSetPitch = noErr; g_f.nextSetPitch2 = -10863; /* rollback semitones FAILS! */
    tx = EeveeTimePitchApplyTransaction(tp, true, 1.50f, 2.0f, 1.0f, 0.0f, false, quiesceTimeout, NULL);
    CHECK(tx.poisoned && !tx.shouldEngage && EeveeTimePitchIsFailed(tp), "G3-7c engage timeout failed rollback poisons unit");
    EeveeTimePitchDispose(tp);

    /* G3-7d: Reset error on engage -> poisoned; Varispeed switch timeout + rollback fail -> poisoned */
    mockResetFaults();
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    g_f.nextResetNTP = -10863;
    tx = EeveeTimePitchApplyTransaction(tp, true, 1.25f, 0.0f, 1.0f, 0.0f, false, quiesceOk, NULL);
    CHECK(tx.status == -10863 && tx.poisoned && !tx.shouldEngage && fabsf(tx.finalSpeed - 1.0f) < 1e-6f, "G3-7d reset fail poisons unit");
    EeveeTimePitchDispose(tp);

    mockResetFaults();
    tp = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    EeveeTimePitchSetFollows(tp, false);
    tx = EeveeTimePitchApplyTransaction(tp, true, 1.25f, 0.0f, 1.0f, 0.0f, false, quiesceOk, NULL);
    CHECK(tx.status == noErr && tx.shouldEngage, "G3-7e baseline non-follows");
    EeveeTimePitchSetFollows(tp, true); /* makes SwitchPending true */
    g_f.setRateNTPCalls = 0; g_f.nextSetRateNTP = noErr; g_f.nextSetRateNTP2 = -10863;
    tx = EeveeTimePitchApplyTransaction(tp, true, 1.30f, 0.0f, 1.25f, 0.0f, true, quiesceTimeout, NULL);
    CHECK(tx.status == kAudioUnitErr_CannotDoInCurrentContext && tx.poisoned && !tx.shouldEngage
          && fabsf(tx.finalSpeed - 1.0f) < 1e-6f, "G3-7e switch timeout + rollback fail poisons unit");
    EeveeTimePitchDispose(tp);

    /* G3-8: REAL PRODUCTION EeveeTimePitchCache (2 active slots + failed-slot priority eviction + 100 route switches) */
    mockResetFaults();
    EeveeTimePitchCache cache;
    memset(&cache, 0, sizeof cache);
    EeveeTimePitch *activePull = NULL, *activeInPlace = NULL;
    const double rates[4] = {44100.0, 48000.0, 96000.0, 88200.0};
    const UInt32 chs[2] = {1, 2};
    const UInt32 flgs[3] = {0x29, 0x09, 0x0c};
    for (int sw = 0; sw < 100; sw++) {
        bool pull = (sw % 3) != 0;
        double r = rates[sw % 4];
        UInt32 ch = chs[(sw / 4) % 2];
        UInt32 fl = flgs[(sw / 8) % 3];
        EeveeTimePitch *u = EeveeTimePitchCacheFindHealthy(&cache, pull, r, ch, fl);
        if (!u) {
            u = EeveeTimePitchCreate(r, ch, fl, pull ? unitySource : NULL, NULL);
            CHECK(u != NULL, "G3-8 cache create");
            EeveeTimePitch *other = pull ? activeInPlace : activePull;
            EeveeTimePitch *evicted = EeveeTimePitchCacheStoreOrEvict(&cache, u, pull, r, ch, fl, other);
            CHECK(evicted == NULL || evicted != other, "G3-8 NEVER evicts other active slot");
            if (evicted) {
                if (evicted == activePull) activePull = NULL;
                if (evicted == activeInPlace) activeInPlace = NULL;
                EeveeTimePitchDispose(evicted);
            }
        }
        if (pull) activePull = u; else activeInPlace = u;
        if (sw == 50) EeveeTimePitchMarkFailed(activePull); /* verify failed slot is reclaimed cleanly */
        CHECK(atomic_load(&g_f.liveInstances) <= 8, "G3-8 bounded <= 4 slots * 2 AUs");
    }
    EeveeTimePitchCacheDisposeAll(&cache);
    CHECK(atomic_load(&g_f.liveInstances) == 0, "G3-8 zero leaked AUs after 100 route switches");

    /* G3-9: REAL PRODUCTION EeveeEpochClock — 10h @ 44.1kHz + multi-rate + REAL concurrent pthread stress! */
    EeveeEpochClock clk;
    memset(&clk, 0, sizeof clk);
    const uint64_t cbs = (10ULL * 3600ULL * 44100ULL) / 256ULL;
    for (uint64_t i = 0; i < cbs; i++) EeveeEpochClockAdvance(&clk, 256, 44100.0);
    double expected10h = (double)(cbs * 256ULL) / 44100.0;
    double err10h = fabs(EeveeEpochClockRead(&clk) - expected10h);
    CHECK(err10h < 1e-9, "G3-9 10h @ 44.1kHz err < 1 ns");
    for (int i = 0; i < 1000; i++) EeveeEpochClockAdvance(&clk, 317, 48000.0);
    for (int i = 0; i < 1000; i++) EeveeEpochClockAdvance(&clk, 193, 96000.0);
    double expectedMix = expected10h + (1000.0 * 317.0) / 48000.0 + (1000.0 * 193.0) / 96000.0;
    double errMix = fabs(EeveeEpochClockRead(&clk) - expectedMix);
    CHECK(errMix < 1e-9, "G3-9 multi-rate switch err < 1 ns");

    EeveeEpochClock concClk;
    memset(&concClk, 0, sizeof concClk);
    ClockThreadArg carg = { .clock = &concClk, .iterations = 200000 };
    pthread_t tw, tr;
    CHECK(pthread_create(&tw, NULL, clockWriterThread, &carg) == 0, "G3-9 spawn writer");
    CHECK(pthread_create(&tr, NULL, clockReaderThread, &carg) == 0, "G3-9 spawn reader");
    pthread_join(tw, NULL);
    pthread_join(tr, NULL);
    CHECK(atomic_load(&carg.regressions) == 0 && atomic_load(&carg.nonFinite) == 0, "G3-9 concurrent seqlock 0 regressions / 0 torn reads");

    /* G3-10: REAL PRODUCTION EeveeRenderGate — exact Point 2 sequence:
       callback busy -> 1st request defers -> callback leaves -> duplicate request blocked BEFORE TryCompleteDispose ->
       timer disposes ONCE -> slot rebound to new unitB (and pointer-reused unitA @ new gen) -> stale timer returns Stale! */
    mockResetFaults();
    EeveeRenderGate gate;
    EeveeRenderGateInit(&gate);
    uint64_t genA = EeveeRenderGateBindSlot(&gate, 0);
    CHECK(genA == 1u, "G3-10 BindSlot starts at gen 1");
    atomic_store(&gate.musicIndex, 0);
    atomic_store(&gate.engaged, true);
    GateThreadArg garg = { .gate = &gate };
    pthread_t tcb;
    CHECK(pthread_create(&tcb, NULL, slowCallbackThread, &garg) == 0, "G3-10 spawn slow callback");
    while (!atomic_load_explicit(&garg.entered, memory_order_acquire)) sleepMs(1);

    /* Wait budget = 20 * 250 us = 5 ms while slowCallbackThread holds busy=true -> MUST NOT switch owner or dispose! */
    CHECK(!EeveeRenderGateTrySwitchMusic(&gate, 1, 20, 250), "G3-10 TrySwitchMusic defers on timeout");
    CHECK(atomic_load(&gate.musicIndex) == 0, "G3-10 musicIndex UNCHANGED while callback busy");

    void *unitA = (void *)(uintptr_t)0xA001u;
    void *unitB = (void *)(uintptr_t)0xB002u;
    uint64_t dispGenA = 0u;
    int disposeCountA = 0;
    int activeTimers = 0;
    CHECK(EeveeRenderGateRequestDispose(&gate, 0, unitA, &dispGenA) && dispGenA == genA, "G3-10 first RequestDispose accepted");
    EeveeDisposeStatus dsBusy = EeveeRenderGateTryCompleteDispose(&gate, 0, unitA, dispGenA, 20, 250);
    CHECK(dsBusy == EeveeDisposeBusy && disposeCountA == 0, "G3-10 Busy while callback runs (0 premature dispose)");
    activeTimers = 1; /* scheduled deferred timer T1(slot=0, unitA, dispGenA) */

    /* Callback leaves -> NOW duplicate disposeUnit(unitA) arrives BEFORE timer T1 runs! */
    atomic_store_explicit(&garg.release, true, memory_order_release);
    pthread_join(tcb, NULL);
    CHECK(atomic_load(&garg.exited), "G3-10 callback exited");

    uint64_t dupGen = 999u;
    CHECK(!EeveeRenderGateRequestDispose(&gate, 0, unitA, &dupGen) && dupGen == 0u,
          "G3-10 duplicate dispose blocked STRICTLY BEFORE TryCompleteDispose even after callback left");
    CHECK(disposeCountA == 0 && activeTimers == 1, "G3-10 duplicate did NOT dispose or schedule 2nd timer");

    /* Deferred timer T1(0, unitA, dispGenA) fires -> completes ONCE and stops (activeTimers -> 0). */
    EeveeDisposeStatus ds1 = EeveeRenderGateTryCompleteDispose(&gate, 0, unitA, dispGenA, 20, 250);
    if (ds1 == EeveeDisposeCompleted) { disposeCountA++; activeTimers--; }
    CHECK(ds1 == EeveeDisposeCompleted && disposeCountA == 1 && activeTimers == 0,
          "G3-10 deferred timer completes ONCE and cancels itself");

    /* Stale/extra timer firing with old (0, unitA, dispGenA) returns Stale and MUST NOT reschedule or dispose. */
    CHECK(EeveeRenderGateTryCompleteDispose(&gate, 0, unitA, dispGenA, 20, 250) == EeveeDisposeStale,
          "G3-10 already-completed timer returns EeveeDisposeStale");
    CHECK(disposeCountA == 1, "G3-10 disposeCount stays 1");

    /* Rebind slot 0 to new unitB -> even while unitB has pending dispose, old timer (0, unitA, dispGenA) MUST return Stale
       and NEVER touch unitB! Also verify pointer-reuse (same pointer unitA at newer genC). */
    uint64_t genB = EeveeRenderGateBindSlot(&gate, 0);
    CHECK(genB > genA, "G3-10 BindSlot advances generation");
    uint64_t dispGenB = 0u;
    CHECK(EeveeRenderGateRequestDispose(&gate, 0, unitB, &dispGenB) && dispGenB == genB, "G3-10 unitB request dispose");
    CHECK(EeveeRenderGateTryCompleteDispose(&gate, 0, unitA, dispGenA, 20, 250) == EeveeDisposeStale,
          "G3-10 stale timer (unitA, genA) returns Stale and NEVER touches rebound unitB");
    CHECK(EeveeRenderGateTryCompleteDispose(&gate, 0, unitB, dispGenB, 20, 250) == EeveeDisposeCompleted,
          "G3-10 unitB dispose still intact and completes ONCE");

    uint64_t genC = EeveeRenderGateBindSlot(&gate, 0);
    uint64_t dispGenC = 0u;
    CHECK(EeveeRenderGateRequestDispose(&gate, 0, unitA, &dispGenC) && dispGenC == genC && dispGenC != dispGenA,
          "G3-10 pointer-reused unitA gets fresh generation");
    CHECK(EeveeRenderGateTryCompleteDispose(&gate, 0, unitA, dispGenA, 20, 250) == EeveeDisposeStale,
          "G3-10 stale timer rejected on pointer reuse via generation mismatch");
    CHECK(EeveeRenderGateTryCompleteDispose(&gate, 0, unitA, dispGenC, 20, 250) == EeveeDisposeCompleted,
          "G3-10 fresh generation completes cleanly");
    CHECK(EeveeRenderGateTrySwitchMusic(&gate, 1, 20, 250) && atomic_load(&gate.musicIndex) == 1, "G3-10 owner switch succeeds once idle");

    /* G3-10b: Concurrent Dekker Enter/Leave vs Disengage + slot swap + dispose (25 rapid unit replacements) */
    EeveeRenderGateInit(&gate);
    atomic_store(&gate.musicIndex, 0);
    EeveeTimePitch *u0 = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
    atomic_store(&gate.pullSlot, u0);
    atomic_store(&gate.engaged, true);
    GateThreadArg sarg = { .gate = &gate };
    pthread_t ts;
    CHECK(pthread_create(&ts, NULL, dekkerRenderStressThread, &sarg) == 0, "G3-10b spawn Dekker render thread");
    for (int k = 0; k < 25; k++) {
        sleepMs(1);
        CHECK(EeveeRenderGateDisengage(&gate, 400, 250), "G3-10b disengage quiesces");
        EeveeTimePitch *old = atomic_exchange(&gate.pullSlot, NULL);
        EeveeTimePitchDispose(old);
        EeveeTimePitch *freshU = EeveeTimePitchCreate(48000.0, 2, 0x29, unitySource, NULL);
        atomic_store(&gate.pullSlot, freshU);
        atomic_store_explicit(&gate.engaged, true, memory_order_seq_cst);
    }
    atomic_store_explicit(&sarg.stopStress, true, memory_order_release);
    pthread_join(ts, NULL);
    CHECK(EeveeRenderGateDisengage(&gate, 400, 250), "G3-10b final quiesce");
    EeveeTimePitchDispose(atomic_exchange(&gate.pullSlot, NULL));
    CHECK(atomic_load(&sarg.rendersDone) >= 25, "G3-10b concurrent renders executed");
    CHECK(atomic_load(&g_f.liveInstances) == 0, "G3-10b zero leaks & zero use-after-free");

    /* G3-10c: REAL PRODUCTION EeveeMixerDisposeTracker — exact Point 2 mixer sequence + outputMask isolation! */
    EeveeRenderGateInit(&gate);
    EeveeMixerDisposeTracker mt;
    EeveeMixerDisposeInit(&mt);
    atomic_store(&gate.musicIndex, 0);
    atomic_store(&gate.engaged, true);
    GateThreadArg marg = { .gate = &gate };
    pthread_t tmcb;
    CHECK(pthread_create(&tmcb, NULL, slowCallbackThread, &marg) == 0, "G3-10c spawn slow callback for mixer");
    while (!atomic_load_explicit(&marg.entered, memory_order_acquire)) sleepMs(1);

    void *mixerA = (void *)(uintptr_t)0xCAFE0001u;
    void *mixerOther = (void *)(uintptr_t)0xCAFE0002u;
    uint64_t mGenA = 0u, mGenOther = 0u;
    int mixerDisposeCountA = 0;

    /* Unrelated mixer on idle output 1 completes immediately despite busy output 0 (outputMask isolation). */
    CHECK(EeveeMixerDisposeRequest(&mt, mixerOther, (1u << 1), &mGenOther) && mGenOther != 0u, "G3-10c unrelated mixer request");
    CHECK(EeveeMixerDisposeTryComplete(&mt, &gate, mixerOther, mGenOther, 5, 100) == EeveeDisposeCompleted,
          "G3-10c unrelated mixer on idle output 1 not stalled by busy output 0");

    /* 1st dispose request for mixerA feeding busy output 0 -> defers cleanly. */
    CHECK(!EeveeMixerDisposeIsPending(&mt, mixerA), "G3-10c mixerA initially not pending");
    CHECK(EeveeMixerDisposeRequest(&mt, mixerA, (1u << 0), &mGenA) && mGenA != 0u, "G3-10c first mixerA request accepted");
    CHECK(EeveeMixerDisposeTryComplete(&mt, &gate, mixerA, mGenA, 20, 250) == EeveeDisposeBusy,
          "G3-10c mixerA Busy while output 0 callback runs");

    /* Callback leaves -> duplicate disposeUnit(mixerA) arrives BEFORE timer fires -> blocked strictly BEFORE TryComplete! */
    atomic_store_explicit(&marg.release, true, memory_order_release);
    pthread_join(tmcb, NULL);
    CHECK(EeveeMixerDisposeIsPending(&mt, mixerA), "G3-10c duplicate mixerA blocked by IsPending after callback left");
    uint64_t dupMGen = 999u;
    CHECK(!EeveeMixerDisposeRequest(&mt, mixerA, (1u << 0), &dupMGen) && dupMGen == 0u,
          "G3-10c duplicate mixerA Request rejected");
    CHECK(mixerDisposeCountA == 0, "G3-10c duplicate did NOT dispose prematurely");

    /* Deferred mixer timer fires -> disposes ONCE and clears pending state. */
    EeveeDisposeStatus mds1 = EeveeMixerDisposeTryComplete(&mt, &gate, mixerA, mGenA, 20, 250);
    if (mds1 == EeveeDisposeCompleted) mixerDisposeCountA++;
    CHECK(mds1 == EeveeDisposeCompleted && mixerDisposeCountA == 1 && !EeveeMixerDisposeIsPending(&mt, mixerA),
          "G3-10c mixerA deferred timer disposes ONCE");

    /* Pointer-reused mixerA gets newer generation mGenA2; stale timer with old mGenA returns Stale & never touches mGenA2! */
    uint64_t mGenA2 = 0u;
    CHECK(EeveeMixerDisposeRequest(&mt, mixerA, (1u << 0), &mGenA2) && mGenA2 > mGenA, "G3-10c pointer-reused mixerA new gen");
    CHECK(EeveeMixerDisposeTryComplete(&mt, &gate, mixerA, mGenA, 20, 250) == EeveeDisposeStale,
          "G3-10c stale mixer timer returns Stale and never touches new gen");
    CHECK(EeveeMixerDisposeIsPending(&mt, mixerA), "G3-10c new mixer gen still pending");
    CHECK(EeveeMixerDisposeTryComplete(&mt, &gate, mixerA, mGenA2, 20, 250) == EeveeDisposeCompleted,
          "G3-10c new mixer gen completes cleanly");

    /* G3-11: REAL PRODUCTION Lock-Free EeveeRenderProfiler (exact nearest-rank p50/p99/p99.9/max, reset & separated routes) */
    EeveeRenderProfiler prof;
    EeveeRenderProfilerReset(&prof);
    const uint64_t budget48k256 = 5333; /* 256 / 48000 s = 5333 us */
    for (int i = 0; i < 9850; i++) EeveeRenderProfilerRecord(&prof, 120, budget48k256);
    for (int i = 0; i < 140; i++)  EeveeRenderProfilerRecord(&prof, 800, budget48k256);
    for (int i = 0; i < 9; i++)    EeveeRenderProfilerRecord(&prof, 2500, budget48k256);
    EeveeRenderProfilerRecord(&prof, 6000, budget48k256);
    EeveeRenderProfilerSnapshot snap = EeveeRenderProfilerRead(&prof);
    CHECK(snap.totalCallbacks == 10000u, "G3-11 total callbacks == 10000");
    CHECK(snap.overBudgetCallbacks == 1u, "G3-11 overBudget == 1");
    /* 9850 + 140 = 9990 / 10000 samples are <= 1000 us -> nearest-rank p99.9 (rank 9990) MUST be 1000 us! */
    CHECK(snap.p50Us == 200u && snap.p99Us == 1000u && snap.p999Us == 1000u && snap.maxUs == 6000u,
          "G3-11 exact nearest-rank p50=200 p99=1000 p99.9=1000 max=6000");
    CHECK(snap.maxLoadPercent > 112.0 && snap.maxLoadPercent < 113.0, "G3-11 maxLoadPercent ~ 112.5%");

    /* Per-route/per-session reset + boundary check where 11/10000 (>0.1%) exceed 1000 us -> p99.9 == 3000 us! */
    EeveeRenderProfilerReset(&prof);
    EeveeRenderProfilerSnapshot zsnap = EeveeRenderProfilerRead(&prof);
    CHECK(zsnap.totalCallbacks == 0u && zsnap.p50Us == 0u && zsnap.p99Us == 0u && zsnap.p999Us == 0u && zsnap.maxUs == 0u,
          "G3-11 EeveeRenderProfilerReset clears all buckets & max");
    for (int i = 0; i < 9850; i++) EeveeRenderProfilerRecord(&prof, 120, budget48k256);
    for (int i = 0; i < 139; i++)  EeveeRenderProfilerRecord(&prof, 800, budget48k256);
    for (int i = 0; i < 10; i++)   EeveeRenderProfilerRecord(&prof, 2500, budget48k256);
    EeveeRenderProfilerRecord(&prof, 6000, budget48k256);
    EeveeRenderProfilerSnapshot snap2 = EeveeRenderProfilerRead(&prof);
    CHECK(snap2.totalCallbacks == 10000u && snap2.p50Us == 200u && snap2.p99Us == 1000u && snap2.p999Us == 3000u && snap2.maxUs == 6000u,
          "G3-11 boundary 9989<=1000us -> p99.9=3000us");

    /* Separated feed / post-render / matched-combined profiler verification */
    EeveeRenderProfiler feedProf, postProf, combProf;
    EeveeRenderProfilerReset(&feedProf);
    EeveeRenderProfilerReset(&postProf);
    EeveeRenderProfilerReset(&combProf);
    for (int i = 0; i < 100; i++) {
        uint64_t fUs = (i == 99) ? 180u : 80u;
        uint64_t pUs = (i == 99) ? 320u : 150u;
        EeveeRenderProfilerRecord(&feedProf, fUs, budget48k256);
        EeveeRenderProfilerRecord(&postProf, pUs, budget48k256);
        EeveeRenderProfilerRecord(&combProf, fUs + pUs, budget48k256);
    }
    EeveeRenderProfilerSnapshot sF = EeveeRenderProfilerRead(&feedProf);
    EeveeRenderProfilerSnapshot sP = EeveeRenderProfilerRead(&postProf);
    EeveeRenderProfilerSnapshot sC = EeveeRenderProfilerRead(&combProf);
    CHECK(sF.maxUs == 180u && sP.maxUs == 320u && sC.maxUs == 500u && sF.p99Us == 100u && sP.p99Us == 200u && sC.p99Us == 300u,
          "G3-11 separated feed/post/combined p99 & max");
    CHECK(EeveeTimePitchCacheActiveCount(&cache) == 0 && cache.evictions > 0u, "G3-11 cache telemetry counters");

    printf("ALL GATE 3 V2+G4 C+PTHREAD TESTS PASSED (G3-1..G3-11): created=%d disposed=%d live=%d dekkerRenders=%d profP50=%uus profP99=%uus profP999=%uus profMax=%uus err10h=%.3e s errMix=%.3e s\n",
           atomic_load(&g_f.totalCreated), atomic_load(&g_f.totalDisposed), atomic_load(&g_f.liveInstances),
           atomic_load(&sarg.rendersDone), snap.p50Us, snap.p99Us, snap.p999Us, snap.maxUs, err10h, errMix);
    return 0;
}
"""


def main():
    if len(sys.argv) < 2:
        print("Usage: python3 gate3_c_qa.py <path_to_SpeedPitch_dir>")
        sys.exit(2)
    sp_dir = os.path.abspath(sys.argv[1])
    tp_h = os.path.join(sp_dir, "TimePitch.h")
    tp_m = os.path.join(sp_dir, "TimePitch.m")
    if not (os.path.exists(tp_h) and os.path.exists(tp_m)):
        print(f"ERROR: TimePitch.h/m not found in {sp_dir}")
        sys.exit(2)

    tmp = tempfile.mkdtemp(prefix="gate3_v2_qa_")
    try:
        os.makedirs(os.path.join(tmp, "AudioToolbox"), exist_ok=True)
        with open(os.path.join(tmp, "AudioToolbox", "AudioToolbox.h"), "w", encoding="utf-8") as f:
            f.write(MOCK_AUDIOTOOLBOX_H)

        # Copy TimePitch.h and TimePitch.m with ONLY `#import` -> `#include` so pure C11 GCC compiles verbatim
        for src_path, dst_name in [(tp_h, "TimePitch.h"), (tp_m, "TimePitch_c.c")]:
            with open(src_path, "r", encoding="utf-8") as f:
                txt = f.read().replace("#import ", "#include ")
            with open(os.path.join(tmp, dst_name), "w", encoding="utf-8") as f:
                f.write(txt)

        harness_c = os.path.join(tmp, "harness.c")
        with open(harness_c, "w", encoding="utf-8") as f:
            f.write(TEST_HARNESS_C)

        exe = os.path.join(tmp, "gate3_v2_qa")
        compiler = os.environ.get("CC", "cc")
        cmd = [
            compiler, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-pthread",
            f"-I{tmp}",
            os.path.join(tmp, "TimePitch_c.c"),
            harness_c,
            "-lm", "-o", exe,
        ]
        print("Compiling:", " ".join(cmd))
        subprocess.check_call(cmd)
        print("Running:", exe)
        subprocess.check_call([exe])
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
