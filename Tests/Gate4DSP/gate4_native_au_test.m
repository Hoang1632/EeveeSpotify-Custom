// Gate 4 Native macOS / Xcode Apple AudioToolbox + Equalizer.m + TimePitch.m End-to-End Verification
// Compiles directly against REAL Apple AudioToolbox.framework (AUNewTimePitch + AUVarispeed),
// REAL Sources/EeveeSpotifyC/Equalizer/Equalizer.m, and REAL Sources/EeveeSpotifyC/SpeedPitch/TimePitch.m.
//
// IMPORTANT: Host/Mac CPU timing at the end is a desktop sanity check ONLY and MUST NOT be used
// to conclude real iPhone CPU headroom (real iPhone hardware measurement is required separately).
//
// Build & Run on macOS (Xcode):
//   clang -std=gnu11 -O2 -Wall -Wextra -Werror -fobjc-arc \
//     -ISources/EeveeSpotifyC/Equalizer -ISources/EeveeSpotifyC/SpeedPitch \
//     gate4_native_au_test.m \
//     Sources/EeveeSpotifyC/Equalizer/Equalizer.m \
//     Sources/EeveeSpotifyC/SpeedPitch/TimePitch.m \
//     -framework Foundation -framework AudioToolbox -lm -o /tmp/gate4_native_au_test
//   /tmp/gate4_native_au_test

#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import "Equalizer.h"
#import "TimePitch.h"

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "[FAIL] %s (line %d)\n", msg, __LINE__); return 1; } \
} while (0)

typedef struct {
    const float *srcL;
    const float *srcR;
    uint32_t totalFrames;
    uint32_t cursor;
} BufferSource;

typedef struct {
    double freqHz;
    double durSec;
    double durRatio;
} AcousticResult;

static OSStatus bufferPullSource(void *ctx, UInt32 frames, AudioBufferList *data) {
    BufferSource *s = (BufferSource *)ctx;
    for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
        float *out = (float *)data->mBuffers[b].mData;
        const float *in = (b == 0) ? s->srcL : s->srcR;
        for (UInt32 i = 0; i < frames; i++) {
            uint32_t idx = s->cursor + i;
            out[i] = (idx < s->totalFrames) ? in[idx] : 0.0f;
        }
        data->mBuffers[b].mDataByteSize = frames * (UInt32)sizeof(float);
    }
    s->cursor += frames;
    return noErr;
}

// Exact fractional-frequency Hann-windowed Goertzel power evaluation (zero inner-loop trig calls).
static double goertzelPower(const double *winX, uint32_t n, double fs, double f) {
    double w = 2.0 * M_PI * f / fs;
    double coeff = 2.0 * cos(w);
    double s1 = 0.0, s2 = 0.0;
    for (uint32_t i = 0; i < n; i++) {
        double s0 = winX[i] + coeff * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    return s1 * s1 + s2 * s2 - coeff * s1 * s2;
}

// Two-stage coarse (0.25 Hz) + fine (0.01 Hz) Hann-windowed Goertzel peak finder over a long steady window
// (>= 2.0 s), achieving < 0.01 Hz precision so +0.01 st (+0.578 Hz @ 1 kHz) is unambiguously resolved.
static double measureDominantFreqHz(const float *x, uint32_t n, double fs, double fLo, double fHi) {
    double *winX = calloc(n, sizeof(double));
    if (!winX) return 0.0;
    for (uint32_t i = 0; i < n; i++) {
        double hann = 0.5 * (1.0 - cos(2.0 * M_PI * (double)i / (double)(n - 1)));
        winX[i] = (double)x[i] * hann;
    }
    double bestF = fLo, bestP = -1.0;
    for (double f = fLo; f <= fHi; f += 0.25) {
        double p = goertzelPower(winX, n, fs, f);
        if (p > bestP) { bestP = p; bestF = f; }
    }
    double fineLo = fmax(fLo, bestF - 1.0);
    double fineHi = fmin(fHi, bestF + 1.0);
    bestP = -1.0;
    for (double f = fineLo; f <= fineHi; f += 0.01) {
        double p = goertzelPower(winX, n, fs, f);
        if (p > bestP) { bestP = p; bestF = f; }
    }
    free(winX);
    return bestF;
}

// Measures active signal duration (time between first and last sample exceeding 10% peak envelope).
static double measureActiveDurationSec(const float *x, uint32_t n, double fs) {
    float pk = 0.0f;
    for (uint32_t i = 0; i < n; i++) {
        float a = fabsf(x[i]);
        if (a > pk) pk = a;
    }
    float thr = pk * 0.10f;
    uint32_t first = n, last = 0;
    for (uint32_t i = 0; i < n; i++) {
        if (fabsf(x[i]) >= thr) {
            if (first == n) first = i;
            last = i;
        }
    }
    return (last > first) ? (double)(last - first) / fs : 0.0;
}

static int runTimePitchAcousticCase(const char *label, double fs, float speed, float semi, bool follows,
                                    double expectedFreqHz, double freqTolHz, double expectedDurRatio, double durTol,
                                    AcousticResult *outRes) {
    // 4.0 s source with 2.0-2.5 s steady analysis window -> < 0.01 Hz frequency resolution.
    const double srcSec = 4.0;
    const double outSec = 5.5;
    const uint32_t srcFrames = (uint32_t)(srcSec * fs);
    const uint32_t outFrames = (uint32_t)(outSec * fs);
    float *srcL = calloc(srcFrames, sizeof(float));
    float *srcR = calloc(srcFrames, sizeof(float));
    float *outL = calloc(outFrames, sizeof(float));
    float *outR = calloc(outFrames, sizeof(float));
    CHECK(srcL && srcR && outL && outR, "alloc buffers");

    // 4.0 s 1000 Hz sine @ -6 dBFS with 10 ms Hann edges
    const uint32_t edge = (uint32_t)(0.010 * fs);
    for (uint32_t i = 0; i < srcFrames; i++) {
        double env = 1.0;
        if (i < edge) env = 0.5 * (1.0 - cos(M_PI * (double)i / (double)edge));
        else if (i >= srcFrames - edge) env = 0.5 * (1.0 - cos(M_PI * (double)(srcFrames - 1 - i) / (double)edge));
        float v = (float)(0.5 * env * sin(2.0 * M_PI * 1000.0 * (double)i / fs));
        srcL[i] = v;
        srcR[i] = v;
    }

    BufferSource bs = { srcL, srcR, srcFrames, 0 };
    EeveeTimePitch *tp = EeveeTimePitchCreate(fs, 2, kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                              bufferPullSource, &bs);
    CHECK(tp != NULL, "real Apple TimePitch create");
    EeveeTimePitchSetFollows(tp, follows);
    CHECK(EeveeTimePitchSetRate(tp, speed) == noErr, "real Apple SetRate");
    CHECK(EeveeTimePitchSetSemitones(tp, semi) == noErr, "real Apple SetSemitones");
    CHECK(EeveeTimePitchReset(tp) == noErr, "real Apple Reset");

    EeveeTimePitchStats st = EeveeTimePitchReadStats(tp);
    const uint32_t block = 256;
    struct { AudioBufferList list; AudioBuffer extra; } abl;
    abl.list.mNumberBuffers = 2;
    for (uint32_t pos = 0; pos + block <= outFrames; pos += block) {
        abl.list.mBuffers[0] = (AudioBuffer){1, block * (UInt32)sizeof(float), outL + pos};
        abl.extra            = (AudioBuffer){1, block * (UInt32)sizeof(float), outR + pos};
        CHECK(EeveeTimePitchRender(tp, block, &abl.list) == noErr, "real Apple Render");
    }

    // Long steady mid-window strictly inside active output (avoids AU startup & fade-out tail)
    double expectedOutSec = srcSec * expectedDurRatio;
    double winStartSec = fmin(0.75, expectedOutSec * 0.18);
    double winLenSec = fmin(2.50, expectedOutSec - 2.0 * winStartSec);
    uint32_t midStart = (uint32_t)(winStartSec * fs);
    uint32_t midLen = (uint32_t)(winLenSec * fs);
    double measuredFreq = measureDominantFreqHz(outL + midStart, midLen, fs, expectedFreqHz - 60.0, expectedFreqHz + 60.0);
    double measuredDur = measureActiveDurationSec(outL, outFrames, fs);
    double durRatio = measuredDur / srcSec;

    printf("  [%s] freq=%.3f Hz (exp %.3f +-%.2f) | dur=%.3f s (ratio %.4f, exp %.3f +-%.2f) | win=%.2fs | peakLock=%s(%.1f) overlap=%s(%.1f)\n",
           label, measuredFreq, expectedFreqHz, freqTolHz, measuredDur, durRatio, expectedDurRatio, durTol, winLenSec,
           st.peakLockingKnown ? "yes" : "no", st.peakLocking, st.overlapKnown ? "yes" : "no", st.overlap);

    CHECK(fabs(measuredFreq - expectedFreqHz) <= freqTolHz, label);
    CHECK(fabs(durRatio - expectedDurRatio) <= durTol, label);
    if (outRes) {
        outRes->freqHz = measuredFreq;
        outRes->durSec = measuredDur;
        outRes->durRatio = durRatio;
    }

    EeveeTimePitchDispose(tp);
    free(srcL); free(srcR); free(outL); free(outR);
    return 0;
}

int main(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double nsPerTick = (double)tb.numer / (double)tb.denom;
    const double fs = 48000.0;

    printf("=== GATE 4 NATIVE APPLE AUDIOTOOLBOX + DSP VERIFICATION ===\n");

    // 1. Real Apple AUNewTimePitch & AUVarispeed acoustic verification (with explicit 0.00 st control!)
    AcousticResult ref0 = {0}, fine001 = {0};
    if (runTimePitchAcousticCase("Control Reference 0.00 st (1.0x)", fs, 1.0f, 0.0f, false,
                                 1000.0, 0.25, 1.00, 0.03, &ref0) != 0) return 1;

    const double expPlus001Hz = 1000.0 * pow(2.0, 0.01 / 12.0); /* 1000.5777895 Hz (+0.578 Hz) */
    if (runTimePitchAcousticCase("Fine Typed Pitch +0.01 st (1.0x)", fs, 1.0f, 0.01f, false,
                                 expPlus001Hz, 0.20, 1.00, 0.03, &fine001) != 0) return 1;

    // Differential discrimination vs 0.00 st control: MUST clearly resolve +0.578 Hz shift (rejects unchanged 0 Hz!).
    double deltaFreqHz = fine001.freqHz - ref0.freqHz;
    double deltaDurSec = fabs(fine001.durSec - ref0.durSec);
    printf("  [+0.01 st vs 0.00 st Control] deltaFreq=%+.3f Hz (exp +0.578 Hz, req [+0.35, +0.80] Hz) | |deltaDur|=%.3f s (req <= 0.08 s)\n",
           deltaFreqHz, deltaDurSec);
    CHECK(deltaFreqHz >= 0.35 && deltaFreqHz <= 0.80, "+0.01 st clearly discriminated from 0.00 st control");
    CHECK(deltaDurSec <= 0.08, "+0.01 st preserves duration relative to 0.00 st control");

    if (runTimePitchAcousticCase("Independent Tempo 1.25x (0 st)", fs, 1.25f, 0.0f, false,
                                 1000.0, 1.50, 0.80, 0.04, NULL) != 0) return 1;
    if (runTimePitchAcousticCase("Independent Pitch +0.5 st (1.0x)", fs, 1.0f, 0.5f, false,
                                 1000.0 * pow(2.0, 0.5 / 12.0), 1.50, 1.00, 0.03, NULL) != 0) return 1;
    if (runTimePitchAcousticCase("Varispeed Follows 1.25x (+3.86 st)", fs, 1.25f, 0.0f, true,
                                 1250.0, 1.50, 0.80, 0.04, NULL) != 0) return 1;

    // 2. Real Apple AudioUnit route-rate switching stress via EeveeTimePitchCache (44.1 <-> 48 <-> 96 kHz)
    EeveeTimePitchCache cache;
    memset(&cache, 0, sizeof cache);
    const double rates[3] = { 44100.0, 48000.0, 96000.0 };
    BufferSource dummy = { NULL, NULL, 0, 0 };
    for (int i = 0; i < 30; i++) {
        double r = rates[i % 3];
        EeveeTimePitch *u = EeveeTimePitchCacheFindHealthy(&cache, true, r, 2, 0x29);
        if (!u) {
            u = EeveeTimePitchCreate(r, 2, 0x29, bufferPullSource, &dummy);
            CHECK(u != NULL, "route switch real AU create");
            EeveeTimePitch *ev = EeveeTimePitchCacheStoreOrEvict(&cache, u, true, r, 2, 0x29, NULL);
            if (ev) EeveeTimePitchDispose(ev);
        }
        CHECK(EeveeTimePitchCacheActiveCount(&cache) <= kEeveeUnitCacheSlots, "cache bounded <= 4");
    }
    printf("  [Cache 30 route switches] active=%d/%d hits=%llu misses=%llu evictions=%llu\n",
           EeveeTimePitchCacheActiveCount(&cache), kEeveeUnitCacheSlots,
           (unsigned long long)cache.hits, (unsigned long long)cache.misses, (unsigned long long)cache.evictions);
    EeveeTimePitchCacheDisposeAll(&cache);

    // 3. [HOST/MAC BENCHMARK ONLY — NOT iPHONE CPU] Equalizer.m profiler sanity check (256-frame @ 48 kHz = 5333 us budget)
    EqualizerDesign d;
    double gains[15] = { 4, 3, 2, 1, 0, -1, 0, 1, 3, 2, 1, 2, 3, 2, 1 };
    EqualizerDesignForPreamp(fs, gains, -2.0, NULL, 0, &d);
    d.loudnessMatch = true;
    EqualizerNotifyDiscontinuity();
    EqualizerPublish(&d);

    EeveeRenderProfiler prof;
    EeveeRenderProfilerReset(&prof);
    const uint32_t block = 256;
    const uint64_t budgetUs = (uint64_t)(((double)block / fs) * 1e6);
    float bL[256], bR[256];
    float *lanes[2] = { bL, bR };
    double phase = 0.0;
    for (int iter = 0; iter < 1500; iter++) {
        for (uint32_t i = 0; i < block; i++) {
            float v = (float)(0.25 * sin(phase));
            phase += 2.0 * M_PI * 1000.0 / fs;
            bL[i] = v; bR[i] = v;
        }
        uint64_t t0 = mach_absolute_time();
        EqualizerRun((const void *)(uintptr_t)1, fs, lanes, 2, block, false);
        uint64_t dtUs = (uint64_t)(((double)(mach_absolute_time() - t0) * nsPerTick) / 1000.0);
        EeveeRenderProfilerRecord(&prof, dtUs, budgetUs);
    }
    EeveeRenderProfilerSnapshot snap = EeveeRenderProfilerRead(&prof);
    printf("  [HOST/MAC BENCHMARK ONLY — NOT iPHONE CPU] Equalizer.m 1500x256@48k: p50=%uus p99=%uus p99.9=%uus max=%uus maxLoad=%.1f%% overBudget=%llu\n",
           snap.p50Us, snap.p99Us, snap.p999Us, snap.maxUs, snap.maxLoadPercent, (unsigned long long)snap.overBudgetCallbacks);
    EeveeRenderProfilerReset(&prof);
    CHECK(EeveeRenderProfilerRead(&prof).totalCallbacks == 0u, "EeveeRenderProfilerReset zeroes profiler");

    printf("ALL GATE 4 NATIVE APPLE AUDIOTOOLBOX TESTS PASSED (iPhone real-device CPU/acoustic verification still required separately).\n");
    return 0;
}
