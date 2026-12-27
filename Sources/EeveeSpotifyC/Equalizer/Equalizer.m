// Equalizer.h says what this is; README.md how the bands are designed and why.
// Gate 1 Hardened Core (Option B.1):
// - Contract A (True Bypass): 0 added latency, bit-exact pass-through in steady state.
// - Contract B (Latency-Aligned Engine): fixed latency D = kTPAlignDelay (13) + lookahead (4 ms),
//   Dual-Cascade Hann Crossfade FSM with immutable value-copied coalesced pendingDesign,
//   IRLS Equiripple 4x 96-tap (24 taps/phase) + 3-point parabolic True-Peak Limiter (-1.25 dBTP internal
//   calibrated for <= -1.0 dBTP target on published 8x/32x test fixtures including near-Nyquist multitones),
//   symmetric 10 ms V-fade on Contract A <-> B latency transitions (zero unequal-delay comb-filtering),
//   discontinuity generation reset (never crossfades invalidated audio after seek/skip),
//   and strictly atomic EqualizerWanted() with zero allocations/locks on the render thread.
#include "Equalizer.h"
#include <math.h>
#include <stdatomic.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif
#ifndef M_LN2
#define M_LN2 0.69314718055994530942
#endif

const double kEqualizerFrequencies[kEqualizerBands] = {
    25, 40, 63, 100, 160, 250, 400, 630, 1000, 1600, 2500, 4000, 6300, 10000, 16000
};
const double kEqualizerGainLimit = 12.0;
const double kEqualizerPreampMin = -24.0;
const double kEqualizerPreampMax = 6.0;

#pragma mark - design

// a band's width at half its gain, in octaves: wider than the 2/3 octave between bands, so neighbours add up flat.
static const double kBandwidth = 0.9;
// a band's own gain can go past its slider's, to make up for its neighbours.
static const double kOwnLimit = 30.0;
// the curve is met at the bands and halfway between them, those counting half.
static const double kHalfwayWeight = 0.5;
static const int kRefinements = 3;
// past this fraction of the rate a band can't be shaped; it's left out.
static const double kHighest = 0.45;

enum { kPoints = 2 * kEqualizerBands - 1, kScan = 160 };

static bool usable(double rate, int index) {
    return rate > 0 && kEqualizerFrequencies[index] < kHighest * rate;
}

static const EqualizerBiquad kPassThrough = {1.0, 0.0, 0.0, 0.0, 0.0};

// RBJ's cookbook filter at w, with alpha from its bandwidth or Q.
static EqualizerBiquad rbj(EqualizerFilterType type, double w, double alpha, double gainDB) {
    double c = cos(w), a = pow(10.0, fmax(-30.0, fmin(30.0, gainDB)) / 40.0);
    double b0, b1, b2, a0, a1, a2, root = 2.0 * sqrt(a) * alpha;
    switch (type) {
        case EqualizerLowShelf:
            b0 = a * ((a + 1) - (a - 1) * c + root), b1 = 2 * a * ((a - 1) - (a + 1) * c), b2 = a * ((a + 1) - (a - 1) * c - root);
            a0 = (a + 1) + (a - 1) * c + root, a1 = -2 * ((a - 1) + (a + 1) * c), a2 = (a + 1) + (a - 1) * c - root;
            break;
        case EqualizerHighShelf:
            b0 = a * ((a + 1) + (a - 1) * c + root), b1 = -2 * a * ((a - 1) + (a + 1) * c), b2 = a * ((a + 1) + (a - 1) * c - root);
            a0 = (a + 1) - (a - 1) * c + root, a1 = 2 * ((a - 1) - (a + 1) * c), a2 = (a + 1) - (a - 1) * c - root;
            break;
        default:
            b0 = 1 + alpha * a, b1 = -2 * c, b2 = 1 - alpha * a;
            a0 = 1 + alpha / a, a1 = -2 * c, a2 = 1 - alpha / a;
            break;
    }
    return (EqualizerBiquad){b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
}

// a band: a peak with its bandwidth prewarped, so the 16 kHz band is as wide as the others.
static EqualizerBiquad band(double rate, int index, double gainDB) {
    if (!usable(rate, index) || fabs(gainDB) < 1e-12) return kPassThrough;
    double w = 2.0 * M_PI * kEqualizerFrequencies[index] / rate;
    return rbj(EqualizerPeak, w, sin(w) * sinh(M_LN2 / 2.0 * kBandwidth * w / sin(w)), gainDB);
}

// a correction's filter with a plain Q, as AutoEq fits them and Equalizer APO runs them.
static EqualizerBiquad filter(double rate, EqualizerFilter f) {
    if (!(rate > 0 && f.frequency > 0 && f.frequency < kHighest * rate) || !(f.q > 0) || !isfinite(f.gain)) return kPassThrough;
    if (fabs(f.gain) < 1e-12) return kPassThrough;
    double w = 2.0 * M_PI * f.frequency / rate;
    return rbj(f.type, w, sin(w) / (2.0 * f.q), f.gain);
}

typedef struct {
    double c1, s1, c2, s2;
} Phase;

static Phase phaseAt(double rate, double frequency) {
    double w = 2.0 * M_PI * frequency / rate;
    return (Phase){cos(w), sin(w), cos(2.0 * w), sin(2.0 * w)};
}

static double biquadDB(const EqualizerBiquad *q, Phase p) {
    double nr = q->b0 + q->b1 * p.c1 + q->b2 * p.c2, ni = -(q->b1 * p.s1 + q->b2 * p.s2);
    double dr = 1.0 + q->a1 * p.c1 + q->a2 * p.c2, di = -(q->a1 * p.s1 + q->a2 * p.s2);
    return 10.0 * log10(fmax(nr * nr + ni * ni, 1e-30) / fmax(dr * dr + di * di, 1e-30));
}

static double cascadeDB(const EqualizerBiquad *sections, int count, Phase p) {
    double total = 0.0;
    for (int i = 0; i < count; i++) total += biquadDB(&sections[i], p);
    return total;
}

// Weighted least-squares graphic EQ solver (Valimaki & Liski accurate cascade graphic EQ).
typedef struct {
    double rate;
    int count;
    Phase phases[kPoints];
    double weights[kPoints];
    double interaction[kPoints][kEqualizerBands];
    double factor[kEqualizerBands][kEqualizerBands];
} Solver;

static Solver sg_solvers[2];
static int sg_lastSolver;

static double pointFrequency(int k) {
    int i = k / 2;
    return k % 2 ? sqrt(kEqualizerFrequencies[i] * kEqualizerFrequencies[i + 1]) : kEqualizerFrequencies[i];
}

static void prepare(Solver *solver, double rate) {
    memset(solver, 0, sizeof *solver);
    solver->rate = rate;
    for (int k = 0; k < kPoints && pointFrequency(k) < kHighest * rate; k++) {
        solver->phases[k] = phaseAt(rate, pointFrequency(k));
        solver->weights[k] = k % 2 ? kHalfwayWeight : 1.0;
        solver->count = k + 1;
    }
    const double prototype = 12.0;
    for (int i = 0; i < kEqualizerBands; i++) {
        if (!usable(rate, i)) continue;
        EqualizerBiquad q = band(rate, i, prototype);
        for (int k = 0; k < solver->count; k++) solver->interaction[k][i] = biquadDB(&q, solver->phases[k]) / prototype;
    }
    double normal[kEqualizerBands][kEqualizerBands];
    for (int i = 0; i < kEqualizerBands; i++) {
        for (int j = 0; j <= i; j++) {
            double sum = i == j ? 1e-6 : 0.0;
            for (int k = 0; k < solver->count; k++) sum += solver->weights[k] * solver->interaction[k][i] * solver->interaction[k][j];
            normal[i][j] = sum;
        }
    }
    for (int i = 0; i < kEqualizerBands; i++) {
        for (int j = 0; j <= i; j++) {
            double sum = normal[i][j];
            for (int k = 0; k < j; k++) sum -= solver->factor[i][k] * solver->factor[j][k];
            solver->factor[i][j] = i == j ? sqrt(fmax(sum, 1e-12)) : sum / solver->factor[j][j];
        }
    }
}

static const Solver *solverFor(double rate) {
    for (int s = 0; s < 2; s++) {
        if (sg_solvers[s].rate == rate) {
            sg_lastSolver = s;
            return &sg_solvers[s];
        }
    }
    sg_lastSolver = 1 - sg_lastSolver;
    prepare(&sg_solvers[sg_lastSolver], rate);
    return &sg_solvers[sg_lastSolver];
}

static void solve(const Solver *solver, const double error[kPoints], double gains[kEqualizerBands]) {
    double y[kEqualizerBands];
    for (int i = 0; i < kEqualizerBands; i++) {
        double sum = 0.0;
        for (int k = 0; k < solver->count; k++) sum += solver->weights[k] * solver->interaction[k][i] * error[k];
        for (int j = 0; j < i; j++) sum -= solver->factor[i][j] * y[j];
        y[i] = sum / solver->factor[i][i];
    }
    for (int i = kEqualizerBands - 1; i >= 0; i--) {
        double sum = y[i];
        for (int j = i + 1; j < kEqualizerBands; j++) sum -= solver->factor[j][i] * gains[j];
        gains[i] = sum / solver->factor[i][i];
    }
}

void EqualizerDesignForPreamp(double rate, const double gains[kEqualizerBands], double preampDB,
                              const EqualizerFilter *correction, int correctionCount, EqualizerDesign *design) {
    memset(design, 0, sizeof *design);
    double clampedPreamp = isfinite(preampDB) ? fmax(kEqualizerPreampMin, fmin(kEqualizerPreampMax, preampDB)) : 0.0;
    double sliders[kEqualizerBands], own[kEqualizerBands] = {0};
    bool bandsFlat = true;
    for (int i = 0; i < kEqualizerBands; i++) {
        sliders[i] = (gains && isfinite(gains[i])) ? fmax(-kEqualizerGainLimit, fmin(kEqualizerGainLimit, gains[i])) : 0.0;
        bandsFlat = bandsFlat && sliders[i] == 0.0;
    }
    EqualizerBiquad *sections = design->sections;
    if (!bandsFlat && rate > 0) {
        const Solver *solver = solverFor(rate);
        double wanted[kPoints], error[kPoints], change[kEqualizerBands];
        for (int k = 0; k < solver->count; k++) wanted[k] = k % 2 ? (sliders[k / 2] + sliders[k / 2 + 1]) / 2.0 : sliders[k / 2];
        solve(solver, wanted, own);
        for (int pass = 0; pass < kRefinements; pass++) {
            for (int i = 0; i < kEqualizerBands; i++) sections[i] = band(rate, i, own[i]);
            for (int k = 0; k < solver->count; k++) error[k] = wanted[k] - cascadeDB(sections, kEqualizerBands, solver->phases[k]);
            solve(solver, error, change);
            for (int i = 0; i < kEqualizerBands; i++) own[i] = fmax(-kOwnLimit, fmin(kOwnLimit, own[i] + change[i]));
        }
    }
    for (int i = 0; i < kEqualizerBands; i++) sections[i] = band(rate, i, own[i]);
    int filters = (correction && correctionCount > 0)
                      ? (correctionCount < kEqualizerMaxCorrection ? correctionCount : kEqualizerMaxCorrection)
                      : 0;
    int activeCorrection = 0;
    for (int i = 0; i < kEqualizerMaxCorrection; i++) {
        if (i < filters) {
            sections[kEqualizerBands + i] = filter(rate, correction[i]);
            if (correction[i].frequency > 0 && correction[i].frequency < kHighest * rate && correction[i].q > 0
                && isfinite(correction[i].gain) && fabs(correction[i].gain) >= 1e-12) {
                activeCorrection++;
            }
        } else {
            sections[kEqualizerBands + i] = kPassThrough;
        }
    }
    design->count = kEqualizerBands + filters;
    design->rate = rate;
    design->preampDB = clampedPreamp;
    design->flat = bandsFlat && activeCorrection == 0 && fabs(clampedPreamp) < 1e-9;
    design->peak = 0.0;
    design->limit = false;
    if (design->flat || rate <= 0) return;

    // Highest static gain including preamp, up to just under Nyquist.
    double loudest = 0.0;
    for (int n = 0; n < kScan; n++) {
        double f = 20.0 * pow(0.49 * rate / 20.0, (double)n / (kScan - 1));
        loudest = fmax(loudest, clampedPreamp + cascadeDB(sections, design->count, phaseAt(rate, f)));
    }
    for (int i = 0; i < kEqualizerBands; i++) {
        if (usable(rate, i)) {
            loudest = fmax(loudest, clampedPreamp + cascadeDB(sections, design->count, phaseAt(rate, kEqualizerFrequencies[i])));
        }
    }
    for (int i = 0; i < filters; i++) {
        double f = correction[i].frequency;
        if (f > 0 && f < kHighest * rate) {
            loudest = fmax(loudest, clampedPreamp + cascadeDB(sections, design->count, phaseAt(rate, f)));
        }
    }
    design->peak = loudest;
}

void EqualizerDesignFor(double rate, const double gains[kEqualizerBands], const EqualizerFilter *correction, int correctionCount,
                        EqualizerDesign *design) {
    EqualizerDesignForPreamp(rate, gains, 0.0, correction, correctionCount, design);
}

double EqualizerResponse(const EqualizerDesign *design, int first, int count, double frequency) {
    if (!design || design->rate <= 0 || first < 0 || count <= 0 || first + count > kEqualizerSections) return 0.0;
    if (frequency <= 0 || frequency >= 0.5 * design->rate) return 0.0;
    return cascadeDB(design->sections + first, count, phaseAt(design->rate, frequency));
}

#pragma mark - lock-free triple buffer handoff

enum { kFresh = 4 };

static EqualizerDesign sg_slots[3];
static atomic_uint sg_shared = 1;
static unsigned sg_back = 2;
static atomic_uint_fast64_t sg_publishedGen = 0;
static atomic_uint_fast64_t sg_appliedGen = 0;
static atomic_uint_fast64_t sg_discontinuityGen = 0;
static atomic_bool sg_wanted = false;

uint64_t EqualizerPublish(const EqualizerDesign *design) {
    if (!design) return atomic_load_explicit(&sg_publishedGen, memory_order_relaxed);
    EqualizerDesign copy = *design;
    uint64_t gen = atomic_fetch_add_explicit(&sg_publishedGen, 1, memory_order_relaxed) + 1;
    copy.generation = gen;
    copy.resetGeneration = atomic_load_explicit(&sg_discontinuityGen, memory_order_acquire);
    sg_slots[sg_back] = copy;
    sg_back = atomic_exchange_explicit(&sg_shared, sg_back | kFresh, memory_order_acq_rel) & 3;
    return gen;
}

void EqualizerNotifyDiscontinuity(void) {
    atomic_fetch_add_explicit(&sg_discontinuityGen, 1, memory_order_acq_rel);
}

uint64_t EqualizerAppliedGeneration(void) {
    return atomic_load_explicit(&sg_appliedGen, memory_order_acquire);
}

#pragma mark - True-Peak 4x 96-tap (24 taps/phase) IRLS Equiripple Polyphase Detector

// Designed via IRLS equiripple complex fractional-delay approximation on [0, 0.460*Fs] with exact KKT DC=1 constraint:
// - Phase 0 (offset 0.00): exact unit impulse at tap[11] (x[n - 12]).
// - Phase 1 (offset 0.25): kTPPhase1[0..23]
// - Phase 2 (offset 0.50): kTPPhase2[0..23] (palindrome symmetric: kTPPhase2[k] == kTPPhase2[23 - k])
// - Phase 3 (offset 0.75): exact mirror reverse of Phase 1 (kTPPhase1[23 - k])
// Combined with 3-point parabolic extremum refinement:
// - Adversarial 3-cosine fixture (16687.5 / 18750 / 21562.5 Hz @ 48 kHz): +0.0975 dB vs 32x FFT ref (0 under-read).
// - 500 random 4-tone near-Nyquist signals (<= 0.457*Fs): [-0.1457, +0.1637] dB vs 32x FFT ref.
// - Two-sample [+1, +1] Nyquist impulse: -0.0050 dB vs 32x FFT ref.
// - Max passband gain anywhere in [0, 0.50*Fs]: +0.2038 dB.
enum {
    kTPTaps = 24,
    kTPCenterTap = 11,      // h[11] == x[n - 12] when newest x[n] is at h[23]
    kTPAlignTap = 10,       // h[10] == x[n - 13], guarantees both [n-12.25..n-11.50] and [n-13.25..n-12.50] are covered
    kTPAlignDelay = 13,     // exact sample delay from newest input x[n] to aligned sample pushed into lookahead ring
};

static const double kTPPhase1[kTPTaps] = {
    -0.011071653176815, +0.009194711412407, -0.010470952908602, +0.015621935679876, -0.018860579149214, +0.026280245473955,
    -0.033036860433683, +0.045795243206128, -0.062314011374282, +0.095932274865957, -0.176394299721979, +0.899577961469430,
    +0.300332035809404, -0.125909026408934, +0.078688539208887, -0.054014295970296, +0.041121632257056, -0.030194784133293,
    +0.024450112167632, -0.017677300897197, +0.014819534860600, -0.009960530669916, +0.008826704744981, -0.010736636312103,
};

static const double kTPPhase2[kTPTaps / 2] = {
    -0.015408844670262, +0.012730581123944, -0.014430237300472, +0.021497523019992, -0.025794628748932, +0.035803115766122,
    -0.044596373748699, +0.061243307831639, -0.081793501732212, +0.122190849717189, -0.207699506645565, +0.636257715387256,
};

#pragma mark - render thread constants & state

// Dual-Cascade Hann crossfade durations (seconds).
static const double kXfadeNormalSeconds = 0.035;
static const double kXfadeRapidSeconds = 0.020;
// Symmetric V-fade half-duration (seconds) for Contract A (0 latency) <-> Contract B (D latency).
// 5 ms >= 4.27 ms active latency at 48 kHz (and clamped >= D for any rate), so delay ring is 100% primed at midpoint.
static const double kVFadeHalfSeconds = 0.005;
// Silence duration (seconds) before draining/resetting an inactive stream when lanes == NULL.
static const double kSilenceDrainSeconds = 0.150;
enum { kStep = 32 };

// Look-ahead limiter parameters:
// - kLookahead = 4.0 ms (192 samples @ 48 kHz, 176 @ 44.1 kHz); kLimiterMax = 1024 covers 4 ms up to 256 kHz.
// - kCeilingTP = -1.25 dBTP (0.86596432336): empirical 0.25 dB margin for <= -1.00 dBTP target on 8x/32x test fixtures.
static const double kLookahead = 0.004;
static const double kRelease = 0.120;
static const double kCeilingTP = 0.86596432336006535;     // -1.25 dBTP internal ceiling
enum { kLimiterMax = 1024 };
// Slow dynamic trim (prevents continuous heavy limiting on loud masters when user boosts heavily without manual preamp).
static const double kBusy = 1.0, kIdle = 0.3, kTrimDown = 3.0, kTrimUp = 1.0, kBusyAverage = 1.0;

static atomic_flag sg_busy = ATOMIC_FLAG_INIT;
static atomic_uint_fast64_t sg_ran, sg_otherRate, sg_refused, sg_passedOver, sg_cleared, sg_limited;
static _Atomic int32_t sg_trimCentibels;

static void tally(atomic_uint_fast64_t *counter) {
    atomic_fetch_add_explicit(counter, 1, memory_order_relaxed);
}

static uint32_t lookaheadForRate(double rate) {
    if (rate <= 0) return 0;
    double frames = round(kLookahead * rate);
    if (frames < 1.0) frames = 1.0;
    if (frames > (double)(kLimiterMax - 2)) frames = (double)(kLimiterMax - 2);
    return (uint32_t)frames;
}

uint32_t EqualizerActiveLatencyFrames(double rate) {
    uint32_t la = lookaheadForRate(rate);
    return la > 0 ? (kTPAlignDelay + la) : 0;
}

typedef enum {
    kModeIdle = 0,          // Contract A: True Bypass (0 added latency, bit-exact)
    kModeEnterFadeOut,      // Leaving A -> B: 5 ms Hann fade-out on dry while priming Contract B pipeline
    kModeEnterFadeIn,       // Entering B: 5 ms Hann fade-in from 0 on D-delayed Protected output
    kModeActive,            // Contract B: Steady latency-aligned engine (D samples)
    kModeExitFadeOut,       // Leaving B -> A: 5 ms Hann fade-out on D-delayed Protected output
    kModeExitFadeIn,        // Returning to A: 5 ms Hann fade-in from 0 on 0-latency dry -> then kModeIdle
    kModeResetFadeIn,       // Post-discontinuity: silence while priming D samples, then 5 ms Hann fade-in -> kModeActive
} EqualizerMode;

typedef struct {
    EqualizerDesign design;                                     // immutable value copy
    double preampLin;
    double state[kEqualizerMaxChannels][kEqualizerSections][2];
} FilterBank;

static struct {
    unsigned front;                 // triple buffer front slot index
    bool ready;                     // at least one design adopted
    const void *owner;
    uint32_t channels;
    double rate;
    uint64_t resetGen;              // last discontinuity generation seen

    EqualizerMode mode;
    uint32_t modePos, modeLen;      // sample progress within current V-fade / reset ramp
    uint32_t primeRemaining;        // for kModeResetFadeIn: D samples of delay fill before fade-in
    uint64_t silentFrames;          // consecutive frames with silent == true

    // Dual-Cascade FSM: all designs stored BY VALUE (never pointers into sg_slots).
    FilterBank cur;
    FilterBank prev;
    bool xfadeActive;
    uint32_t xfadePos, xfadeLen;
    EqualizerDesign pendingDesign;  // immutable coalesced value copy while xfadeActive
    bool hasPending;
} sg_run;

// Final True-Peak Limiter & Fixed Latency-Aligned Delay Engine (Contract B).
// Always runs at constant latency D = kTPAlignDelay (13) + length while in Contract B so toggling
// limit ON/OFF never changes latency and never causes unequal-delay comb-filtering.
static struct {
    bool initialized;
    uint32_t length;                                // look-ahead frames at sg_run.rate
    uint64_t frame;                                 // monotonic sample counter since init/reset
    double delay[kEqualizerMaxChannels][kLimiterMax];
    // Doubled 48-element circular history buffer for zero-memmove contiguous 24-tap FIR reads.
    double tpHist[kEqualizerMaxChannels][kTPTaps * 2];
    uint32_t tpPos;                                 // points to oldest tap in [0..kTPTaps-1]
    double tpPrev2[kEqualizerMaxChannels];          // s2 of previous input step
    double tpPrev1[kEqualizerMaxChannels];          // s3 of previous input step
    bool tpPrevValid;                               // false until 1 limiting sample populates tpPrev1/2
    // Sliding minimum over length + 1 frames to cover both [n-12.25..n-11.50] and [n-13.25..n-12.50].
    uint64_t windowFrame[kLimiterMax + 2];
    double windowNeed[kLimiterMax + 2];
    uint64_t head, tail;
    double envelope;
    double envelopes[kLimiterMax + 1];
    double trim;                                    // slow dynamic trim in dB (<= 0)
    double busy;                                    // EMA of gain reduction in dB
} sg_limit;

static bool take(EqualizerDesign *out) {
    if (!(atomic_load_explicit(&sg_shared, memory_order_acquire) & kFresh)) return false;
    sg_run.front = atomic_exchange_explicit(&sg_shared, sg_run.front, memory_order_acq_rel) & 3;
    // Immediately copy BY VALUE so the triple-buffer slot is never held by pointer across calls.
    *out = sg_slots[sg_run.front];
    return true;
}

static void clearBankState(FilterBank *bank) {
    memset(bank->state, 0, sizeof bank->state);
}

static void loadBank(FilterBank *bank, const EqualizerDesign *design) {
    bank->design = *design;
    bank->preampLin = pow(10.0, design->preampDB / 20.0);
    clearBankState(bank);
}

static void resetLimiter(double rate, bool preserveTrim) {
    double savedTrim = preserveTrim ? sg_limit.trim : 0.0;
    double savedBusy = preserveTrim ? sg_limit.busy : 0.0;
    uint32_t len = lookaheadForRate(rate);
    sg_limit.initialized = len > 0;
    sg_limit.length = len;
    sg_limit.frame = 0;
    memset(sg_limit.delay, 0, sizeof sg_limit.delay);
    memset(sg_limit.tpHist, 0, sizeof sg_limit.tpHist);
    sg_limit.tpPos = 0;
    memset(sg_limit.tpPrev2, 0, sizeof sg_limit.tpPrev2);
    memset(sg_limit.tpPrev1, 0, sizeof sg_limit.tpPrev1);
    sg_limit.tpPrevValid = false;
    sg_limit.head = sg_limit.tail = 0;
    sg_limit.envelope = 1.0;
    uint32_t slots = len + 1;
    for (uint32_t i = 0; i < slots && i < (kLimiterMax + 1); i++) sg_limit.envelopes[i] = 1.0;
    sg_limit.trim = savedTrim;
    sg_limit.busy = savedBusy;
    atomic_store_explicit(&sg_trimCentibels, (int32_t)lround(sg_limit.trim * 100.0), memory_order_relaxed);
}

static uint32_t vfadeHalfForRate(double rate) {
    uint32_t half = (uint32_t)fmax(1.0, round(kVFadeHalfSeconds * rate));
    uint32_t activeLatency = EqualizerActiveLatencyFrames(rate);
    // Ironclad invariant: fade-out half >= total Contract B latency D so delay ring + 24-tap FIR are 100% primed at midpoint.
    if (half < activeLatency) half = activeLatency;
    return half;
}

static void enterIdleClean(void) {
    sg_run.mode = kModeIdle;
    sg_run.modePos = sg_run.modeLen = 0;
    sg_run.primeRemaining = 0;
    sg_run.xfadeActive = false;
    sg_run.xfadePos = sg_run.xfadeLen = 0;
    sg_run.hasPending = false;
    sg_run.silentFrames = 0;
    clearBankState(&sg_run.cur);
    clearBankState(&sg_run.prev);
    sg_limit.initialized = false;
    sg_limit.trim = 0.0;
    sg_limit.busy = 0.0;
    atomic_store_explicit(&sg_trimCentibels, 0, memory_order_relaxed);
    atomic_store_explicit(&sg_wanted, false, memory_order_release);
}

// Hard discontinuity reset (seek/skip/route/rate/channel change): NEVER crossfade invalidated audio.
static void adoptDiscontinuity(const EqualizerDesign *design) {
    loadBank(&sg_run.cur, design);
    clearBankState(&sg_run.prev);
    sg_run.xfadeActive = false;
    sg_run.xfadePos = sg_run.xfadeLen = 0;
    sg_run.hasPending = false;
    sg_run.silentFrames = 0;
    sg_run.rate = design->rate;
    sg_run.resetGen = design->resetGeneration;
    atomic_store_explicit(&sg_appliedGen, design->generation, memory_order_release);

    if (design->flat) {
        enterIdleClean();
        return;
    }
    resetLimiter(design->rate, false);
    sg_run.mode = kModeResetFadeIn;
    sg_run.primeRemaining = EqualizerActiveLatencyFrames(design->rate);
    sg_run.modePos = 0;
    sg_run.modeLen = (uint32_t)fmax(1.0, round(kVFadeHalfSeconds * design->rate));
    atomic_store_explicit(&sg_wanted, true, memory_order_release);
}

static void startDualCascadeXfade(const EqualizerDesign *target, bool rapid) {
    sg_run.prev = sg_run.cur;   // value copy of active bank (coefficients + DF2T states + preampLin)
    loadBank(&sg_run.cur, target);
    sg_run.xfadeActive = true;
    sg_run.xfadePos = 0;
    double sec = rapid ? kXfadeRapidSeconds : kXfadeNormalSeconds;
    sg_run.xfadeLen = (uint32_t)fmax(1.0, round(sec * target->rate));
    // Re-clamp limiter trim immediately so moving from a heavy boost preset to a gentle one doesn't hold stale negative trim.
    double maxPeak = fmax(sg_run.prev.design.peak, sg_run.cur.design.peak);
    if (sg_limit.trim < -maxPeak) sg_limit.trim = -maxPeak;
    if (!sg_run.cur.design.limit && !sg_run.prev.design.limit) {
        sg_limit.trim = 0.0;
        sg_limit.busy = 0.0;
    }
    atomic_store_explicit(&sg_appliedGen, target->generation, memory_order_release);
}

static void adoptSmooth(const EqualizerDesign *design) {
    sg_run.rate = design->rate;
    sg_run.resetGen = design->resetGeneration;

    // 1. Currently in Contract A (True Bypass)
    if (sg_run.mode == kModeIdle) {
        loadBank(&sg_run.cur, design);
        atomic_store_explicit(&sg_appliedGen, design->generation, memory_order_release);
        if (design->flat) {
            atomic_store_explicit(&sg_wanted, false, memory_order_release);
            return;
        }
        resetLimiter(design->rate, false);
        sg_run.mode = kModeEnterFadeOut;
        sg_run.modePos = 0;
        sg_run.modeLen = vfadeHalfForRate(design->rate);
        sg_run.xfadeActive = false;
        sg_run.hasPending = false;
        atomic_store_explicit(&sg_wanted, true, memory_order_release);
        return;
    }

    // 2. Target is Contract A (True Bypass / Flat) while currently active or transitioning
    if (design->flat) {
        sg_run.hasPending = false;
        atomic_store_explicit(&sg_appliedGen, design->generation, memory_order_release);
        if (sg_run.mode == kModeExitFadeOut || sg_run.mode == kModeExitFadeIn) {
            return;
        }
        if (sg_run.mode == kModeEnterFadeOut) {
            // Still fading dry out -> reverse back up smoothly on dry without ever switching latency!
            uint32_t remaining = sg_run.modeLen > sg_run.modePos ? (sg_run.modeLen - sg_run.modePos) : 0;
            sg_run.mode = kModeExitFadeIn;
            sg_run.modePos = remaining;
            sg_run.cur.design = *design;
            return;
        }
        sg_run.mode = kModeExitFadeOut;
        sg_run.modePos = 0;
        sg_run.modeLen = vfadeHalfForRate(design->rate);
        return;
    }

    // 3. Target is non-flat Contract B while exiting back to A
    if (sg_run.mode == kModeExitFadeOut || sg_run.mode == kModeExitFadeIn) {
        // Queue smoothly or re-enter Contract B cleanly
        if (sg_run.mode == kModeExitFadeOut) {
            // Still on D-delayed Protected output: fade back in from current attenuation and start EQ xfade
            uint32_t remaining = sg_run.modeLen > sg_run.modePos ? (sg_run.modeLen - sg_run.modePos) : 0;
            sg_run.mode = kModeEnterFadeIn;
            sg_run.modePos = remaining;
            if (sg_run.xfadeActive) {
                sg_run.pendingDesign = *design;
                sg_run.hasPending = true;
            } else {
                startDualCascadeXfade(design, false);
            }
            return;
        }
        // In kModeExitFadeIn (already on 0-latency dry): restart enter fade-out cleanly
        loadBank(&sg_run.cur, design);
        resetLimiter(design->rate, false);
        sg_run.mode = kModeEnterFadeOut;
        sg_run.modePos = 0;
        sg_run.modeLen = vfadeHalfForRate(design->rate);
        sg_run.xfadeActive = false;
        sg_run.hasPending = false;
        atomic_store_explicit(&sg_appliedGen, design->generation, memory_order_release);
        return;
    }

    // 4. Already in Contract B (kModeActive / kModeEnterFadeOut / kModeEnterFadeIn / kModeResetFadeIn)
    if (sg_run.xfadeActive) {
        // Coalesce: copy BY VALUE into pendingDesign without mutating either active bank!
        sg_run.pendingDesign = *design;
        sg_run.hasPending = true;
    } else {
        startDualCascadeXfade(design, false);
    }
}

#pragma mark - per-sample DSP helpers (render thread)

static inline double parabolicPeak(double ym1, double y0, double yp1) {
    double a = fabs(y0);
    bool isMax = (y0 >= ym1 && y0 >= yp1);
    bool isMin = (y0 <= ym1 && y0 <= yp1);
    if (!isMax && !isMin) return a;
    double denom = ym1 - 2.0 * y0 + yp1;
    if (fabs(denom) <= 1e-12) return a;
    double delta = 0.5 * (ym1 - yp1) / denom;
    if (delta < -0.5) delta = -0.5;
    else if (delta > 0.5) delta = 0.5;
    double est = fabs(y0 - 0.25 * (ym1 - yp1) * delta);
    return est > a ? est : a;
}

static inline double runBankSample(FilterBank *bank, uint32_t c, double x) {
    double y = x * bank->preampLin;
    int count = bank->design.count;
    for (int i = 0; i < count; i++) {
        const EqualizerBiquad *q = &bank->design.sections[i];
        double s1 = bank->state[c][i][0];
        double s2 = bank->state[c][i][1];
        double out = q->b0 * y + s1;
        s1 = q->b1 * y - q->a1 * out + s2;
        s2 = q->b2 * y - q->a2 * out;
        bank->state[c][i][0] = s1;
        bank->state[c][i][1] = s2;
        y = out;
    }
    return y;
}

static bool bankStateFinite(const FilterBank *bank, uint32_t channels) {
    int count = bank->design.count;
    for (uint32_t c = 0; c < channels; c++) {
        for (int i = 0; i < count; i++) {
            if (!isfinite(bank->state[c][i][0]) || !isfinite(bank->state[c][i][1])) return false;
        }
    }
    return true;
}

// Advances the entire Contract B pipeline (Dual-Cascade EQ + Final 4x+parabolic True-Peak Limiter)
// for a sub-block of `count` samples (<= kStep). Produces `outProtected[c][n]` at constant latency D.
static void runContractBBlock(const double inDry[kEqualizerMaxChannels][kStep],
                              double outProtected[kEqualizerMaxChannels][kStep],
                              uint32_t channels, uint32_t count, double rate) {
    // 1. Run Dual-Cascade EQ (with Hann crossfade if transitioning)
    double eqOut[kEqualizerMaxChannels][kStep];
    for (uint32_t n = 0; n < count; n++) {
        if (sg_run.xfadeActive) {
            sg_run.xfadePos++;
            double w = 0.5 * (1.0 - cos(M_PI * (double)sg_run.xfadePos / (double)sg_run.xfadeLen));
            double invW = 1.0 - w;
            for (uint32_t c = 0; c < channels; c++) {
                double yPrev = runBankSample(&sg_run.prev, c, inDry[c][n]);
                double yCur = runBankSample(&sg_run.cur, c, inDry[c][n]);
                eqOut[c][n] = yPrev * invW + yCur * w;
            }
            if (sg_run.xfadePos >= sg_run.xfadeLen) {
                sg_run.xfadeActive = false;
                clearBankState(&sg_run.prev);
                if (sg_run.hasPending) {
                    EqualizerDesign next = sg_run.pendingDesign;  // immutable value copy
                    sg_run.hasPending = false;
                    startDualCascadeXfade(&next, true);
                }
            }
        } else {
            for (uint32_t c = 0; c < channels; c++) {
                eqOut[c][n] = runBankSample(&sg_run.cur, c, inDry[c][n]);
            }
        }
    }

    // 2. Final True-Peak Limiter (constant latency D = 13 + length even when limit == false)
    bool limiting = sg_run.cur.design.limit || (sg_run.xfadeActive && sg_run.prev.design.limit);
    uint32_t length = sg_limit.length;
    uint32_t slots = length + 1;
    uint32_t winMod = length + 2;

    double peakFloor = sg_run.xfadeActive
                           ? fmax(sg_run.prev.design.peak, sg_run.cur.design.peak)
                           : sg_run.cur.design.peak;
    double seconds = (double)count / rate;
    double trimFrom = pow(10.0, sg_limit.trim / 20.0);
    if (limiting) {
        if (sg_limit.busy > kBusy) sg_limit.trim -= kTrimDown * seconds;
        else if (sg_limit.busy < kIdle) sg_limit.trim += kTrimUp * seconds;
        sg_limit.trim = fmax(-peakFloor, fmin(0.0, sg_limit.trim));
    } else {
        // Smoothly release any previous trim back to 0 dB when limiter is turned off inside Contract B.
        sg_limit.trim = fmin(0.0, sg_limit.trim + kTrimDown * 2.0 * seconds);
        sg_limit.busy *= exp(-seconds / 0.1);
    }
    double trimTo = pow(10.0, sg_limit.trim / 20.0);
    double rise = 1.0 - exp(-1.0 / (kRelease * rate));

    double sum = 0.0;
    for (uint32_t i = 0; i < slots; i++) sum += sg_limit.envelopes[i];

    double reduction = 0.0;
    double lowest = 1.0;

    for (uint32_t n = 0; n < count; n++) {
        double trim = trimFrom + (trimTo - trimFrom) * (double)(n + 1) / (double)count;
        uint32_t pos = sg_limit.tpPos;
        double peak = 0.0;
        double aligned[kEqualizerMaxChannels];

        for (uint32_t c = 0; c < channels; c++) {
            double val = eqOut[c][n] * trim;
            // Write into doubled circular history buffer: oldest sits at pos+1, newest at pos+24 (after pos advance).
            sg_limit.tpHist[c][pos] = val;
            sg_limit.tpHist[c][pos + kTPTaps] = val;
            const double *h = &sg_limit.tpHist[c][(pos + 1) % kTPTaps];

            aligned[c] = h[kTPAlignTap];  // x[n - 13]

            if (limiting) {
                double s0 = h[kTPCenterTap];  // x[n - 12]
                double s1 = 0.0, s2 = 0.0, s3 = 0.0;
                for (int k = 0; k < kTPTaps / 2; k++) {
                    s2 += kTPPhase2[k] * (h[k] + h[kTPTaps - 1 - k]);
                }
                for (int k = 0; k < kTPTaps; k++) {
                    s1 += kTPPhase1[k] * h[k];
                    s3 += kTPPhase1[kTPTaps - 1 - k] * h[k];
                }
                double chPk = fabs(s0);
                if (sg_limit.tpPrevValid) {
                    double p2 = sg_limit.tpPrev2[c];
                    double p1 = sg_limit.tpPrev1[c];
                    double t0 = parabolicPeak(p2, p1, s0);
                    double t1 = parabolicPeak(p1, s0, s1);
                    if (t0 > chPk) chPk = t0;
                    if (t1 > chPk) chPk = t1;
                }
                double t2 = parabolicPeak(s0, s1, s2);
                double t3 = parabolicPeak(s1, s2, s3);
                double t4 = fabs(s3);
                double t5 = fabs(val);
                if (t2 > chPk) chPk = t2;
                if (t3 > chPk) chPk = t3;
                if (t4 > chPk) chPk = t4;
                if (t5 > chPk) chPk = t5;
                if (chPk > peak) peak = chPk;
                sg_limit.tpPrev2[c] = s2;
                sg_limit.tpPrev1[c] = s3;
            } else {
                sg_limit.tpPrev2[c] = 0.0;
                sg_limit.tpPrev1[c] = 0.0;
            }
        }
        sg_limit.tpPrevValid = limiting;
        sg_limit.tpPos = (pos + 1) % kTPTaps;

        double need = (!limiting || peak <= kCeilingTP) ? 1.0 : (kCeilingTP / peak);
        uint64_t frame = sg_limit.frame;

        while (sg_limit.tail > sg_limit.head && sg_limit.windowNeed[(sg_limit.tail - 1) % winMod] >= need) {
            sg_limit.tail--;
        }
        sg_limit.windowFrame[sg_limit.tail % winMod] = frame;
        sg_limit.windowNeed[sg_limit.tail % winMod] = need;
        sg_limit.tail++;
        // Window span = length + 1 frames to guarantee both adjacent parabolic intervals around x[n-13] are held.
        while (sg_limit.windowFrame[sg_limit.head % winMod] + (uint64_t)(length + 1) < frame) {
            sg_limit.head++;
        }

        double hold = sg_limit.windowNeed[sg_limit.head % winMod];
        if (hold < sg_limit.envelope) {
            sg_limit.envelope = hold;
        } else if (sg_limit.envelope < 1.0) {
            sg_limit.envelope += (hold - sg_limit.envelope) * rise;
            if (sg_limit.envelope > 0.999999) sg_limit.envelope = 1.0;
        }

        double *slot = &sg_limit.envelopes[frame % slots];
        sum += sg_limit.envelope - *slot;
        *slot = sg_limit.envelope;
        double gain = sum / (double)slots;

        uint32_t ring = (uint32_t)(frame % length);
        for (uint32_t c = 0; c < channels; c++) {
            double delayed = sg_limit.delay[c][ring];
            sg_limit.delay[c][ring] = aligned[c];
            outProtected[c][n] = delayed * gain;
        }

        sg_limit.frame++;
        if (limiting) {
            reduction += -20.0 * log10(fmax(gain, 1e-12));
            if (gain < lowest) lowest = gain;
        }
    }

    if (limiting) {
        sg_limit.busy += (reduction / (double)count - sg_limit.busy) * (1.0 - exp(-seconds / kBusyAverage));
        if (lowest < 0.98855309465693886) tally(&sg_limited);  // -0.1 dB
    }
    atomic_store_explicit(&sg_trimCentibels, (int32_t)lround(sg_limit.trim * 100.0), memory_order_relaxed);
}

static bool run(const void *owner, double rate, float *const *lanes, uint32_t channels, uint32_t frames, bool silent) {
    if (channels < 1 || channels > kEqualizerMaxChannels || frames == 0 || rate <= 0) return false;

    bool another = sg_run.ready && (owner != sg_run.owner || channels != sg_run.channels);
    uint64_t liveDiscontinuity = atomic_load_explicit(&sg_discontinuityGen, memory_order_acquire);
    EqualizerDesign fresh;
    bool gotFresh = take(&fresh);

    if (gotFresh) {
        bool rateChanged = sg_run.ready && fresh.rate != sg_run.rate;
        bool discont = !sg_run.ready || another || rateChanged
                       || (fresh.resetGeneration != sg_run.resetGen)
                       || (liveDiscontinuity != sg_run.resetGen);
        if (discont) {
            fresh.resetGeneration = liveDiscontinuity;
            adoptDiscontinuity(&fresh);
        } else {
            adoptSmooth(&fresh);
        }
        sg_run.ready = true;
    } else if (sg_run.ready && (another || liveDiscontinuity != sg_run.resetGen)) {
        EqualizerDesign target = sg_run.hasPending ? sg_run.pendingDesign : sg_run.cur.design;
        target.resetGeneration = liveDiscontinuity;
        adoptDiscontinuity(&target);
    }

    sg_run.owner = owner;
    sg_run.channels = channels;

    if (!sg_run.ready || sg_run.mode == kModeIdle) {
        atomic_store_explicit(&sg_wanted, false, memory_order_release);
        return false;
    }

    if (sg_run.rate != rate) {
        tally(&sg_otherRate);
        return false;
    }

    // Handle silent buffers safely:
    // If caller passed lanes == NULL (CoreAudio OutputIsSilence optimization), do NOT drop filters on 1 glitch frame;
    // drain to discontinuity-ready state only after sustained silence (>= 150 ms).
    if (silent && !lanes) {
        sg_run.silentFrames += frames;
        if (sg_run.silentFrames >= (uint64_t)(kSilenceDrainSeconds * rate)) {
            EqualizerDesign target = sg_run.hasPending ? sg_run.pendingDesign : sg_run.cur.design;
            adoptDiscontinuity(&target);
        }
        return false;
    }
    if (!lanes) return false;
    if (!silent) sg_run.silentFrames = 0;

    // Ensure limiter matches rate
    if (!sg_limit.initialized) resetLimiter(rate, false);

    for (uint32_t start = 0; start < frames; start += kStep) {
        uint32_t count = (frames - start) < kStep ? (frames - start) : kStep;
        double inDry[kEqualizerMaxChannels][kStep];
        double outProt[kEqualizerMaxChannels][kStep];

        for (uint32_t c = 0; c < channels; c++) {
            const float *src = lanes[c] + start;
            for (uint32_t n = 0; n < count; n++) inDry[c][n] = silent ? 0.0 : (double)src[n];
        }

        // Advance Contract B pipeline unless already in kModeExitFadeIn (0-latency dry fade back to A)
        if (sg_run.mode != kModeExitFadeIn && sg_run.mode != kModeIdle) {
            runContractBBlock(inDry, outProt, channels, count, rate);
        }

        // Apply contract transition envelope per sample
        for (uint32_t n = 0; n < count; n++) {
            switch (sg_run.mode) {
                case kModeActive:
                    for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = (float)outProt[c][n];
                    break;

                case kModeEnterFadeOut: {
                    // Leaving Contract A (True Bypass): smooth 5 ms Hann fade-out on dry while Contract B delay ring fills.
                    // Explicitly NOT yet Protected during this 5 ms fade-out; zero unequal-delay comb-filtering.
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 + cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = (float)(inDry[c][n] * g);
                    if (sg_run.modePos >= sg_run.modeLen) {
                        sg_run.mode = kModeEnterFadeIn;
                        sg_run.modePos = 0;
                    }
                    break;
                }

                case kModeEnterFadeIn: {
                    // Delay ring & 24-tap FIR are 100% primed: smooth 5 ms Hann fade-in on Protected D-delayed output.
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 - cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = (float)(outProt[c][n] * g);
                    if (sg_run.modePos >= sg_run.modeLen) {
                        sg_run.mode = kModeActive;
                        sg_run.modePos = 0;
                    }
                    break;
                }

                case kModeResetFadeIn: {
                    // Post-seek/skip reset: output silence for exact D priming samples, then 5 ms Hann fade-in on new generation.
                    if (sg_run.primeRemaining > 0) {
                        sg_run.primeRemaining--;
                        for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = 0.0f;
                    } else {
                        sg_run.modePos++;
                        double g = 0.5 * (1.0 - cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                        for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = (float)(outProt[c][n] * g);
                        if (sg_run.modePos >= sg_run.modeLen) {
                            sg_run.mode = kModeActive;
                            sg_run.modePos = 0;
                        }
                    }
                    break;
                }

                case kModeExitFadeOut: {
                    // Leaving Contract B -> A: 5 ms Hann fade-out on Protected D-delayed output (100% Protected).
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 + cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = (float)(outProt[c][n] * g);
                    if (sg_run.modePos >= sg_run.modeLen) {
                        sg_run.mode = kModeExitFadeIn;
                        sg_run.modePos = 0;
                    }
                    break;
                }

                case kModeExitFadeIn: {
                    // Entering Contract A (True Bypass): 5 ms Hann fade-in on 0-latency dry, then kModeIdle.
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 - cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = (float)(inDry[c][n] * g);
                    if (sg_run.modePos >= sg_run.modeLen) {
                        enterIdleClean();
                    }
                    break;
                }

                case kModeIdle:
                default:
                    // Remainder of sub-block after finishing kModeExitFadeIn passes untouched dry.
                    for (uint32_t c = 0; c < channels; c++) lanes[c][start + n] = (float)inDry[c][n];
                    break;
            }
        }
    }

    // Guard against NaN/Inf poisoning the DF2T states or limiter delay line.
    if (sg_run.mode != kModeIdle) {
        bool ok = bankStateFinite(&sg_run.cur, channels) && (!sg_run.xfadeActive || bankStateFinite(&sg_run.prev, channels));
        if (!ok) {
            EqualizerDesign target = sg_run.hasPending ? sg_run.pendingDesign : sg_run.cur.design;
            adoptDiscontinuity(&target);
            for (uint32_t c = 0; c < channels; c++) memset(lanes[c], 0, frames * sizeof(float));
            tally(&sg_cleared);
        }
    }

    tally(&sg_ran);
    return true;
}

bool EqualizerWanted(void) {
    return (atomic_load_explicit(&sg_shared, memory_order_acquire) & kFresh) != 0
           || atomic_load_explicit(&sg_wanted, memory_order_acquire);
}

bool EqualizerRun(const void *owner, double rate, float *const *lanes, uint32_t channels, uint32_t frames, bool silent) {
    if (atomic_flag_test_and_set_explicit(&sg_busy, memory_order_acquire)) {
        tally(&sg_passedOver);
        return false;
    }
    bool changed = run(owner, rate, lanes, channels, frames, silent);
    atomic_flag_clear_explicit(&sg_busy, memory_order_release);
    return changed;
}

void EqualizerCountRefused(void) {
    tally(&sg_refused);
}

EqualizerStats EqualizerReadStats(void) {
    return (EqualizerStats){
        atomic_load_explicit(&sg_ran, memory_order_relaxed),
        atomic_load_explicit(&sg_otherRate, memory_order_relaxed),
        atomic_load_explicit(&sg_refused, memory_order_relaxed),
        atomic_load_explicit(&sg_passedOver, memory_order_relaxed),
        atomic_load_explicit(&sg_cleared, memory_order_relaxed),
        atomic_load_explicit(&sg_limited, memory_order_relaxed),
        atomic_load_explicit(&sg_trimCentibels, memory_order_relaxed) / 100.0,
        atomic_load_explicit(&sg_appliedGen, memory_order_acquire),
    };
}
