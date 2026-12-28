// Equalizer.h says what this is; README.md how the bands are designed and why.
// Gate 1 v3 Hardened Core (Option B.1):
// - Pure ISO C11, compiles warning-free under GCC 14 (-std=gnu11 -O2 -Wall -Wextra -Werror) and Clang.
// - Contract A (True Bypass): 0 added latency, bit-exact pass-through in steady state (`flat == true`).
// - Contract B (Latency-Aligned Engine): fixed latency D = kTPAlignDelay (32) + lookahead (4 ms),
//   Dual-Cascade Hann Crossfade FSM with immutable value-copied `targetDesign` & coalesced `pendingDesign`,
//   Hybrid True-Peak Detector:
//     (1) Weighted IRLS 4x 192-tap (48 taps/phase, Phase 2 palindrome symmetric, ultra-flat <=0.435*Fs, accurate <=0.492*Fs)
//         + 3-point parabolic refinement,
//     (2) (-1)^n modulated 6th-order Butterworth LP (fc=0.052*Fs) + exact 90-deg Niemitalo 4+4 allpass Hilbert
//         (`y[n] = a^2*(y[n-2]-x[n]) + x[n-2]`) + envelope-step cliff guard (`||u|-|uOld|| > 0.15 -> *2.25`)
//         combined with time-aligned audible LP (fc=0.435*Fs on h[23]=x[n-24]), gated at env_hi > 0.03 (-30.5 dBFS).
//         Zero coloration (0.0000 dB) on music <= 20 kHz @ 48 kHz and <= 18 kHz @ 44.1 kHz, while catching
//         steady near-Nyquist tones, 28-sample short bursts, and steep Nyquist step cliffs <= -1.0 dBTP.
// - Continuous Hann V-fade FSM (exact `modePos = modeLen - modePos` reversal continuation + `kModeEnterPrimeHold`)
//   for Contract A <-> B latency transitions: zero envelope jumps at any reversal offset, zero unequal-delay comb-filter.
// - Truthful state contract:
//     * `EqualizerAcceptedGeneration()`: latest generation adopted into `targetDesign`.
//     * `EqualizerAppliedGeneration()`: latest generation FULLY reached in steady state (never advances on dry fade-out
//       or priming silence; monotonic).
//     * `EqualizerIsTransitionComplete()` & `EqualizerCurrentProtectionState()`: exact steady/transition/mismatch/contention state.
// - Immediate rate-mismatch pipeline invalidation + smooth Hann mute ramp to 0.0 (never sample-clamps intersample Fs/4
//   overload, never claims Protected during mismatch, and never replays stale delay if rate returns before publish).
// - Render-thread contention mutes buffer cleanly to 0.0 (`EqualizerProtectionContentionMuted`) with zero locks/allocs.
// - `silent && lanes == NULL` advances real DSP timeline with true zeros so stale audio cannot resurrect on resume.
// - Expire-before-push monotonic deque with capacity `kLimiterMax + 32` (cannot wrap/overwrite head).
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

/* === Filter Design (control thread) === */

static const double kBandwidth = 0.9;
static const double kOwnLimit = 30.0;
static const double kHalfwayWeight = 0.5;
static const int kRefinements = 3;
static const double kHighest = 0.45;

enum { kPoints = 2 * kEqualizerBands - 1, kScan = 160 };

static bool usable(double rate, int index) {
    return rate > 0 && kEqualizerFrequencies[index] < kHighest * rate;
}

static const EqualizerBiquad kPassThrough = {1.0, 0.0, 0.0, 0.0, 0.0};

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

static EqualizerBiquad band(double rate, int index, double gainDB) {
    if (!usable(rate, index) || fabs(gainDB) < 1e-12) return kPassThrough;
    double w = 2.0 * M_PI * kEqualizerFrequencies[index] / rate;
    return rbj(EqualizerPeak, w, sin(w) * sinh(M_LN2 / 2.0 * kBandwidth * w / sin(w)), gainDB);
}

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
    // Safe by default: Protected mode is enabled whenever the design is non-flat; unprotected requires explicit opt-out.
    design->limit = !design->flat;
    if (design->flat || rate <= 0) return;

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

/* === Lock-free triple buffer handoff === */

enum { kFresh = 4 };

static EqualizerDesign sg_slots[3];
static atomic_uint sg_shared = 1;
static unsigned sg_back = 2;
static atomic_uint_fast64_t sg_publishedGen = 0;
static atomic_uint_fast64_t sg_acceptedGen = 0;
static atomic_uint_fast64_t sg_appliedGen = 0;
static atomic_uint_fast64_t sg_discontinuityGen = 0;
static atomic_bool sg_wanted = false;
static atomic_bool sg_transitionComplete = true;
static atomic_int sg_protectionState = EqualizerProtectionBypass;
static atomic_bool sg_abRefActive = false;
static atomic_int sg_matchState = EqualizerLoudnessMatchOff;
static _Atomic int32_t sg_matchCentibels = 0;
static _Atomic int32_t sg_matchProgressMs = 0;
static _Atomic int32_t sg_matchResidualCentibels = 0;

static void advanceAtomicMax(atomic_uint_fast64_t *target, uint64_t value) {
    uint64_t cur = atomic_load_explicit(target, memory_order_relaxed);
    while (value > cur && !atomic_compare_exchange_weak_explicit(target, &cur, value, memory_order_release, memory_order_relaxed)) {
    }
}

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

uint64_t EqualizerAcceptedGeneration(void) {
    return atomic_load_explicit(&sg_acceptedGen, memory_order_acquire);
}

uint64_t EqualizerAppliedGeneration(void) {
    return atomic_load_explicit(&sg_appliedGen, memory_order_acquire);
}

bool EqualizerIsTransitionComplete(void) {
    if (atomic_load_explicit(&sg_shared, memory_order_acquire) & kFresh) return false;
    if (!atomic_load_explicit(&sg_transitionComplete, memory_order_acquire)) return false;
    return atomic_load_explicit(&sg_appliedGen, memory_order_acquire)
           == atomic_load_explicit(&sg_acceptedGen, memory_order_acquire);
}

EqualizerProtectionState EqualizerCurrentProtectionState(void) {
    return (EqualizerProtectionState)atomic_load_explicit(&sg_protectionState, memory_order_acquire);
}

bool EqualizerIsABReferenceActive(void) {
    return atomic_load_explicit(&sg_abRefActive, memory_order_acquire);
}

bool EqualizerIsLoudnessMatchLocked(void) {
    return atomic_load_explicit(&sg_matchState, memory_order_acquire) == (int)EqualizerLoudnessMatchLocked;
}

EqualizerLoudnessMatchState EqualizerCurrentLoudnessMatchState(void) {
    return (EqualizerLoudnessMatchState)atomic_load_explicit(&sg_matchState, memory_order_acquire);
}

double EqualizerLoudnessMatchProgressSeconds(void) {
    return atomic_load_explicit(&sg_matchProgressMs, memory_order_relaxed) / 1000.0;
}

double EqualizerLoudnessMatchResidualDB(void) {
    return atomic_load_explicit(&sg_matchResidualCentibels, memory_order_relaxed) / 100.0;
}

double EqualizerLoudnessMatchGainDB(void) {
    return atomic_load_explicit(&sg_matchCentibels, memory_order_relaxed) / 100.0;
}

/* === Hybrid True-Peak Detector: 4x48 Weighted IRLS + Modulated 6th-Order Exact Niemitalo Hilbert & Cliff Guard === */

// Branch 1: 4x 192-tap (48 taps/phase, Phase 2 palindrome symmetric) Weighted IRLS polyphase FIR
//           (weight 30x on [0..0.435*Fs], 1x on [0.435..0.492*Fs], exact DC=1) + 3-point parabolic refinement.
// Branch 2: (-1)^n modulated 6th-order Butterworth LP (fc=0.052*Fs) + exact 90-deg Niemitalo 4+4 allpass Hilbert
//           (`H(z) = (z^-2 - a^2)/(1 - a^2 z^-2)`, phase 90.0 +-0.5 deg across 0.002..0.490*Fs)
//           + envelope-step cliff guard (`||u[n]| - |u[n-16]|| > 0.15 -> *2.25`), combined with time-aligned
//           audible LP (fc=0.435*Fs on h[23]=x[n-24]), gated at env_hi > 0.03 (-30.5 dBFS).
//           Zero coloration (0.0000 dB) on music <= 20 kHz @ 48 kHz and <= 18 kHz @ 44.1 kHz, while keeping
//           steady near-Nyquist tones, 28-sample bursts, and steep Nyquist cliffs <= -1.0 dBTP.
// Alignment: push h[15] = x[n - 32] into lookahead delay ring so Branch 1 (delay 24) and Branch 2 precede the
//            sample exiting the lookahead ring (window span = length + 16).
enum {
    kTPTaps = 48,
    kTPCenterTap = 23,      // h[23] == x[n - 24]
    kTPAlignTap = 15,       // h[15] == x[n - 32]
    kTPAlignDelay = 32,     // exact detector alignment delay in samples
    kTPWindowLead = 16,     // extra lookahead window frames covering Branch 1 & Branch 2 spread
    kHilbertOrder = 4,
    kCliffLag = 16,         // power-of-two ring lag for Nyquist envelope-step cliff detection
};

static const double kTPPhase1[kTPTaps] = {
    -0.005155384840676, +0.005849007376283, -0.006587944042266, +0.007913473437363, -0.008851151743635, +0.010247207181273,
    -0.011199618103783, +0.012582035539031, -0.013528931435487, +0.014936495981862, -0.015975111595109, +0.017566606565877,
    -0.018920574794254, +0.020994604068038, -0.023056438596367, +0.026138640787987, -0.029641697580368, +0.034823673198884,
    -0.041527795897959, +0.051943602792722, -0.068197513019359, +0.099408709770939, -0.179480527019791, +0.900224345284314,
    +0.300123056285042, -0.128144508488298, +0.081332857810553, -0.059078328155887, +0.046485859668663, -0.037918900223772,
    +0.032275930050485, -0.027758834877937, +0.024697803212184, -0.021924253557998, +0.020084341705273, -0.018176102236450,
    +0.016947505163488, -0.015454992518361, +0.014494596308292, -0.013152833380165, +0.012260256074711, -0.010926634857942,
    +0.010015888357856, -0.008659008130363, +0.007754710364407, -0.006460678150407, +0.005746192517241, -0.005069636256131,
};

static const double kTPPhase2[kTPTaps / 2] = {
    -0.007229437550800, +0.008197985979530, -0.009225382528921, +0.011077255225887, -0.012379258649560, +0.014325287740925,
    -0.015642115811571, +0.017561830203525, -0.018861591918057, +0.020804396431762, -0.022216342143842, +0.024394931765582,
    -0.026218224234228, +0.029029980644537, -0.031782968169404, +0.035914430457162, -0.040541213392657, +0.047374151875329,
    -0.056057645445921, +0.069381302057643, -0.089531388992405, +0.126517598975724, -0.211460793730083, +0.636567211209845,
};

// Normalized-frequency biquads (rate-independent):
// 6th-order Butterworth LP (fc = 0.052*Fs) on modulated u = (-1)^n * x; 2nd-order Butterworth audible LP (fc = 0.435*Fs).
static const EqualizerBiquad kNyqLP1 = {+0.020191367629831, +0.040382735259663, +0.020191367629831, -1.445943087898351, +0.526708558417676};
static const EqualizerBiquad kNyqLP2 = {+0.021558362478181, +0.043116724956362, +0.021558362478181, -1.543836246420399, +0.630069696333123};
static const EqualizerBiquad kNyqLP3 = {+0.024422186386777, +0.048844372773553, +0.024422186386777, -1.748920243775468, +0.846608989322574};
static const EqualizerBiquad kAudLP  = {+0.748639813561891, +1.497279627123782, +0.748639813561891, +1.433066864062593, +0.561492390184971};

// Exact Niemitalo (2001) squared-pole coefficients (a^2): H(z) = (z^-2 - a^2) / (1 - a^2 z^-2).
static const double kHilbA2[kHilbertOrder] = {0.479400865588840, 0.876218493539310, 0.976597589508199, 0.997499255935549};
static const double kHilbB2[kHilbertOrder] = {0.161758498367701, 0.733028932341490, 0.945349700329113, 0.990599156684529};
static const double kNyqGateThreshold = 0.030;   // -30.5 dBFS: suppresses ultrasonic guard completely on music <= 20 kHz
static const double kCliffStepThreshold = 0.15;  // envelope-step cliff threshold on |u|
static const double kCliffStepScale = 2.25;      // logarithmic Gibbs step-cliff bound factor

/* === Render thread constants & state === */

static const double kXfadeNormalSeconds = 0.035;
static const double kXfadeRapidSeconds = 0.020;
static const double kVFadeHalfSeconds = 0.005;
static const double kMismatchMuteSeconds = 0.004;
static const double kABXfadeSeconds = 0.015;
static const double kMatchRampSeconds = 0.035;
static const double kMatchSettleSeconds = 0.150;
static const double kMatchBlockSeconds = 0.100;
static const double kMatchGateLUFS = -70.0;
static const double kMatchMinDB = -15.0;
static const double kMatchMaxDB = 3.0;
static const double kMatchResidualTolDB = 0.50;
static const double kSilenceDrainSeconds = 0.150;
static const double kTailFloorAmp = 1e-6;        // -120 dBFS tail decay threshold
enum {
    kStep = 32,
    kMatchMaxBlocks = 30,                        // 30 * 100 ms = full 3.0 s ITU-R BS.1770-4 short-term window
    kDryAlignCap = 2048,                         // power-of-2 > kTPAlignTap (32) + kLimiterMax (1024)
};

static const double kLookahead = 0.004;
static const double kRelease = 0.120;
static const double kCeilingTP = 0.86596432336006535;     // -1.25 dBTP internal ceiling
enum {
    kLimiterMax = 1024,
    kDequeExtra = 32,                            // capacity = length + 32 > length + 17 max live span
};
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
    kModeEnterFadeOut,      // Leaving A -> B: Hann fade-out on dry while priming Contract B pipeline
    kModeEnterPrimeHold,    // At 0.000 between A and B if reversal left < D samples to prime Contract B
    kModeEnterFadeIn,       // Entering B: Hann fade-in from 0 on primed D-delayed output
    kModeActive,            // Contract B: Steady latency-aligned engine (D samples)
    kModeExitFadeOut,       // Leaving B -> A: Hann fade-out on D-delayed output
    kModeExitFadeIn,        // Returning to A: Hann fade-in from 0 on 0-latency dry -> then kModeIdle
    kModeResetFadeIn,       // Post-discontinuity: silence for D priming samples, then Hann fade-in -> kModeActive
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
    uint32_t primeRemaining;        // remaining samples needed before D-delayed output is 100% primed
    uint64_t silentQuietFrames;     // consecutive frames of silent && |tail| < -120 dBFS
    bool pipelineInvalidated;       // set immediately on rate mismatch; forces clean discontinuity re-prime on return
    double lastOut[kEqualizerMaxChannels];
    double mismatchMuteStart[kEqualizerMaxChannels];
    uint32_t mismatchMutePos, mismatchMuteLen;

    // Immutable latest target design (independent of cur/prev fade banks: guarantees discontinuity uses latest target!).
    EqualizerDesign targetDesign;

    // Dual-Cascade FSM: all designs stored BY VALUE (never pointers into sg_slots).
    FilterBank cur;
    FilterBank prev;
    bool xfadeActive;
    uint32_t xfadePos, xfadeLen;
    EqualizerDesign pendingDesign;  // immutable coalesced value copy while xfadeActive
    bool hasPending;
} sg_run;

static struct {
    bool initialized;
    uint32_t length;                                // look-ahead frames at sg_run.rate
    uint64_t frame;                                 // monotonic sample counter since init/reset
    uint32_t protectTailFrames;                     // holds limiter active until D samples exit after limit turns OFF
    double delay[kEqualizerMaxChannels][kLimiterMax];
    double tpHist[kEqualizerMaxChannels][kTPTaps * 2];
    uint32_t tpPos;
    double tpPrev2[kEqualizerMaxChannels];
    double tpPrev1[kEqualizerMaxChannels];
    bool tpPrevValid;
    // Hybrid near-Nyquist guard states (zero allocation, per-channel)
    double nyqLP1[kEqualizerMaxChannels][2];
    double nyqLP2[kEqualizerMaxChannels][2];
    double nyqLP3[kEqualizerMaxChannels][2];
    double audLP[kEqualizerMaxChannels][2];
    double hilbA_x1[kEqualizerMaxChannels][kHilbertOrder];
    double hilbA_x2[kEqualizerMaxChannels][kHilbertOrder];
    double hilbA_y1[kEqualizerMaxChannels][kHilbertOrder];
    double hilbA_y2[kEqualizerMaxChannels][kHilbertOrder];
    double hilbA_z1[kEqualizerMaxChannels];
    double hilbB_x1[kEqualizerMaxChannels][kHilbertOrder];
    double hilbB_x2[kEqualizerMaxChannels][kHilbertOrder];
    double hilbB_y1[kEqualizerMaxChannels][kHilbertOrder];
    double hilbB_y2[kEqualizerMaxChannels][kHilbertOrder];
    double uRing[kEqualizerMaxChannels][kCliffLag];
    uint32_t uPos;
    // Monotonic deque (capacity = length + kDequeExtra, expire BEFORE push -> cannot wrap onto head)
    uint64_t windowFrame[kLimiterMax + kDequeExtra];
    double windowNeed[kLimiterMax + kDequeExtra];
    uint64_t head, tail;
    double envelope;
    double envelopes[kLimiterMax + 1];
    double trim;
    double busy;
} sg_limit;

// Gate 2: Latency-Aligned Protected A/B & Optional K-Weighted ITU-R BS.1770-4 3.0s Locked Loudness Matcher.
// Runs strictly BEFORE the final Hybrid True-Peak Limiter so A/B transitions and matched gain are 100% TP-protected.
// Coordinates smooth dB handoff with sg_limit.trim (zero double-counting), requires the full 3.0 s calibration window,
// freezes static gain (zero AGC pumping), and verifies actual post-limiter latency-aligned residual honestly.
static struct {
    bool abTargetRef;
    double abMix;                                   // 1.0 = Path B (EQ), 0.0 = Path A (Dry Reference)
    bool abXfadeActive;
    uint32_t abXfadePos, abXfadeLen;
    double abXfadeFrom, abXfadeTo;

    double rate;
    EqualizerBiquad kw1, kw2;                       // rate-accurate BS.1770-4 K-weighting biquads
    double kwRef1[kEqualizerMaxChannels][2];
    double kwRef2[kEqualizerMaxChannels][2];
    double kwEq1[kEqualizerMaxChannels][2];
    double kwEq2[kEqualizerMaxChannels][2];
    uint32_t blockLen, blockPos;
    double blockRefSq, blockEqSq;
    double ringRef[kMatchMaxBlocks];
    double ringEq[kMatchMaxBlocks];
    uint32_t ringIdx, validBlocks;

    // Latency-aligned dry delay ring (exact lag D) + read-only post-limiter residual verification monitor (NEVER adjusts gain).
    double dryRing[kEqualizerMaxChannels][kDryAlignCap];
    uint32_t dryPos;
    double kwMonRef1[kEqualizerMaxChannels][2];
    double kwMonRef2[kEqualizerMaxChannels][2];
    double kwMonOut1[kEqualizerMaxChannels][2];
    double kwMonOut2[kEqualizerMaxChannels][2];
    uint32_t settleRemaining;
    uint32_t monPos;
    double monRefSq, monOutSq;
    bool residualKnown;
    double residualDB;

    bool enabled;
    bool calibrated;                                // full 3.0 s completed; static gain frozen
    bool clamped;                                   // raw delta exceeded [-15, +3] dB clamp
    double targetDB;
    double gainDB;
    bool rampActive;
    uint32_t rampPos, rampLen;
    double rampFromDB, rampToDB;
    bool trimHandoffActive;
    double trimHandoffFromDB, trimHandoffToDB;
} sg_ab = { .abMix = 1.0 };

static void designKWeighting(double rate) {
    sg_ab.rate = rate;
    if (rate <= 4000.0) {
        sg_ab.kw1 = kPassThrough;
        sg_ab.kw2 = kPassThrough;
        sg_ab.blockLen = 1;
        return;
    }
    // Stage 1: ITU-R BS.1770-4 pre-filter high-shelf (+4 dB around 1681.97 Hz) via exact bilinear transform.
    const double f0_1 = 1681.974450955533;
    const double g1 = 3.999843853973347;
    const double q1 = 0.7071752369554196;
    double K1 = tan(M_PI * f0_1 / rate);
    double Vh = pow(10.0, g1 / 20.0);
    double Vb = pow(Vh, 0.4996667741545416);
    double a0_1 = 1.0 + K1 / q1 + K1 * K1;
    sg_ab.kw1 = (EqualizerBiquad){
        (Vh + Vb * K1 / q1 + K1 * K1) / a0_1,
        2.0 * (K1 * K1 - Vh) / a0_1,
        (Vh - Vb * K1 / q1 + K1 * K1) / a0_1,
        2.0 * (K1 * K1 - 1.0) / a0_1,
        (1.0 - K1 / q1 + K1 * K1) / a0_1,
    };

    // Stage 2: ITU-R BS.1770-4 RLB high-pass (38.14 Hz) via exact bilinear transform.
    const double f0_2 = 38.13547087602444;
    const double q2 = 0.5003270373238773;
    double K2 = tan(M_PI * f0_2 / rate);
    double a0_2 = 1.0 + K2 / q2 + K2 * K2;
    sg_ab.kw2 = (EqualizerBiquad){
        1.0 / a0_2,
        -2.0 / a0_2,
        1.0 / a0_2,
        2.0 * (K2 * K2 - 1.0) / a0_2,
        (1.0 - K2 / q2 + K2 * K2) / a0_2,
    };
    sg_ab.blockLen = (uint32_t)fmax(1.0, round(kMatchBlockSeconds * rate));
}

static void clearKWeightStates(void) {
    memset(sg_ab.kwRef1, 0, sizeof sg_ab.kwRef1);
    memset(sg_ab.kwRef2, 0, sizeof sg_ab.kwRef2);
    memset(sg_ab.kwEq1, 0, sizeof sg_ab.kwEq1);
    memset(sg_ab.kwEq2, 0, sizeof sg_ab.kwEq2);
    memset(sg_ab.kwMonRef1, 0, sizeof sg_ab.kwMonRef1);
    memset(sg_ab.kwMonRef2, 0, sizeof sg_ab.kwMonRef2);
    memset(sg_ab.kwMonOut1, 0, sizeof sg_ab.kwMonOut1);
    memset(sg_ab.kwMonOut2, 0, sizeof sg_ab.kwMonOut2);
}

static void clearMatchAccumulators(void) {
    clearKWeightStates();
    sg_ab.blockPos = 0;
    sg_ab.blockRefSq = 0.0;
    sg_ab.blockEqSq = 0.0;
    memset(sg_ab.ringRef, 0, sizeof sg_ab.ringRef);
    memset(sg_ab.ringEq, 0, sizeof sg_ab.ringEq);
    sg_ab.ringIdx = 0;
    sg_ab.validBlocks = 0;
    sg_ab.settleRemaining = 0;
    sg_ab.monPos = 0;
    sg_ab.monRefSq = 0.0;
    sg_ab.monOutSq = 0.0;
    sg_ab.residualKnown = false;
    sg_ab.residualDB = 0.0;
    sg_ab.calibrated = false;
    sg_ab.clamped = false;
    sg_ab.trimHandoffActive = false;
}

static void startABXfade(bool toReference, double rate) {
    double target = toReference ? 0.0 : 1.0;
    sg_ab.abTargetRef = toReference;
    if (!sg_ab.abXfadeActive && fabs(sg_ab.abMix - target) <= 1e-12) return;
    sg_ab.abXfadeFrom = sg_ab.abMix;
    sg_ab.abXfadeTo = target;
    sg_ab.abXfadePos = 0;
    sg_ab.abXfadeLen = (uint32_t)fmax(1.0, round(kABXfadeSeconds * rate));
    sg_ab.abXfadeActive = true;
}

static void startMatchGainRamp(double targetDB, double rate) {
    double clamped = isfinite(targetDB) ? fmax(kMatchMinDB, fmin(kMatchMaxDB, targetDB)) : 0.0;
    sg_ab.targetDB = clamped;
    sg_ab.trimHandoffActive = false;
    if (!sg_ab.rampActive && fabs(sg_ab.gainDB - clamped) <= 1e-9) {
        sg_ab.gainDB = clamped;
        return;
    }
    sg_ab.rampFromDB = sg_ab.gainDB;
    sg_ab.rampToDB = clamped;
    sg_ab.rampPos = 0;
    sg_ab.rampLen = (uint32_t)fmax(1.0, round(kMatchRampSeconds * rate));
    sg_ab.rampActive = true;
}

static void lockLoudnessMatchFromRing(double rate) {
    if (sg_ab.validBlocks < (uint32_t)kMatchMaxBlocks) return;
    double sumRef = 0.0, sumEq = 0.0;
    for (uint32_t i = 0; i < (uint32_t)kMatchMaxBlocks; i++) {
        sumRef += sg_ab.ringRef[i];
        sumEq += sg_ab.ringEq[i];
    }
    double rawDeltaDB = 10.0 * log10(fmax(sumRef, 1e-30) / fmax(sumEq, 1e-30));
    double clampedDB = isfinite(rawDeltaDB) ? fmax(kMatchMinDB, fmin(kMatchMaxDB, rawDeltaDB)) : 0.0;
    sg_ab.clamped = fabs(rawDeltaDB - clampedDB) > 0.05;
    sg_ab.calibrated = true;
    sg_ab.residualKnown = false;
    // Initial honest residual estimate when clamped (refined after post-limiter settling on Path B).
    sg_ab.residualDB = sg_ab.clamped ? (clampedDB - rawDeltaDB) : 0.0;
    sg_ab.settleRemaining = (uint32_t)fmax(1.0, round(kMatchSettleSeconds * rate));
    sg_ab.monPos = 0;
    sg_ab.monRefSq = 0.0;
    sg_ab.monOutSq = 0.0;
    memset(sg_ab.kwMonRef1, 0, sizeof sg_ab.kwMonRef1);
    memset(sg_ab.kwMonRef2, 0, sizeof sg_ab.kwMonRef2);
    memset(sg_ab.kwMonOut1, 0, sizeof sg_ab.kwMonOut1);
    memset(sg_ab.kwMonOut2, 0, sizeof sg_ab.kwMonOut2);

    startMatchGainRamp(clampedDB, rate);
    // Coordinated dB handoff with sg_limit.trim: pre-lock safety trim absorbed attenuation while matchGain was 0 dB.
    // Handing off up to (-clampedDB) from sg_limit.trim over the exact same 35 ms Hann ramp in dB prevents
    // double-attenuation (e.g. -12 dB match + -10 dB trim = -22 dB) while keeping total dB strictly monotonic!
    if (sg_ab.rampActive && sg_limit.trim < 0.0 && clampedDB < 0.0) {
        double newTrim = fmin(0.0, sg_limit.trim - clampedDB);
        sg_ab.trimHandoffFromDB = sg_limit.trim;
        sg_ab.trimHandoffToDB = newTrim;
        sg_ab.trimHandoffActive = true;
        sg_limit.busy = 0.0;
    }
}

static void invalidateLoudnessMatch(bool keepEnabled, double rate) {
    clearMatchAccumulators();
    if (rate > 0 && rate != sg_ab.rate) designKWeighting(rate);
    sg_ab.enabled = keepEnabled;
    startMatchGainRamp(0.0, rate > 0 ? rate : 48000.0);
}

static void resetABAndMatch(double rate, bool abReference, bool loudnessMatch, bool flat) {
    if (rate > 0) designKWeighting(rate);
    clearMatchAccumulators();
    memset(sg_ab.dryRing, 0, sizeof sg_ab.dryRing);
    sg_ab.dryPos = 0;
    sg_ab.enabled = loudnessMatch && !flat;
    sg_ab.targetDB = 0.0;
    sg_ab.gainDB = 0.0;
    sg_ab.rampActive = false;
    sg_ab.rampPos = sg_ab.rampLen = 0;
    sg_ab.rampFromDB = sg_ab.rampToDB = 0.0;
    sg_ab.trimHandoffActive = false;
    sg_ab.trimHandoffFromDB = sg_ab.trimHandoffToDB = 0.0;
    sg_ab.abTargetRef = abReference && !flat;
    sg_ab.abMix = sg_ab.abTargetRef ? 0.0 : 1.0;
    sg_ab.abXfadeActive = false;
    sg_ab.abXfadePos = sg_ab.abXfadeLen = 0;
    sg_ab.abXfadeFrom = sg_ab.abXfadeTo = sg_ab.abMix;
}

static bool eqCurveIdentical(const EqualizerDesign *a, const EqualizerDesign *b) {
    if (a->count != b->count || a->rate != b->rate || a->flat != b->flat || a->limit != b->limit) return false;
    if (fabs(a->preampDB - b->preampDB) > 1e-12) return false;
    return memcmp(a->sections, b->sections, (size_t)a->count * sizeof(EqualizerBiquad)) == 0;
}

static bool take(EqualizerDesign *out) {
    if (!(atomic_load_explicit(&sg_shared, memory_order_acquire) & kFresh)) return false;
    sg_run.front = atomic_exchange_explicit(&sg_shared, sg_run.front, memory_order_acq_rel) & 3;
    *out = sg_slots[sg_run.front];  // copy BY VALUE immediately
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

static void resetHybridGuard(void) {
    memset(sg_limit.nyqLP1, 0, sizeof sg_limit.nyqLP1);
    memset(sg_limit.nyqLP2, 0, sizeof sg_limit.nyqLP2);
    memset(sg_limit.nyqLP3, 0, sizeof sg_limit.nyqLP3);
    memset(sg_limit.audLP, 0, sizeof sg_limit.audLP);
    memset(sg_limit.hilbA_x1, 0, sizeof sg_limit.hilbA_x1);
    memset(sg_limit.hilbA_x2, 0, sizeof sg_limit.hilbA_x2);
    memset(sg_limit.hilbA_y1, 0, sizeof sg_limit.hilbA_y1);
    memset(sg_limit.hilbA_y2, 0, sizeof sg_limit.hilbA_y2);
    memset(sg_limit.hilbA_z1, 0, sizeof sg_limit.hilbA_z1);
    memset(sg_limit.hilbB_x1, 0, sizeof sg_limit.hilbB_x1);
    memset(sg_limit.hilbB_x2, 0, sizeof sg_limit.hilbB_x2);
    memset(sg_limit.hilbB_y1, 0, sizeof sg_limit.hilbB_y1);
    memset(sg_limit.hilbB_y2, 0, sizeof sg_limit.hilbB_y2);
    memset(sg_limit.uRing, 0, sizeof sg_limit.uRing);
    sg_limit.uPos = 0;
}

static void resetLimiter(double rate, bool preserveTrim) {
    double savedTrim = preserveTrim ? sg_limit.trim : 0.0;
    double savedBusy = preserveTrim ? sg_limit.busy : 0.0;
    uint32_t len = lookaheadForRate(rate);
    sg_limit.initialized = len > 0;
    sg_limit.length = len;
    sg_limit.frame = 0;
    sg_limit.protectTailFrames = 0;
    memset(sg_limit.delay, 0, sizeof sg_limit.delay);
    memset(sg_limit.tpHist, 0, sizeof sg_limit.tpHist);
    sg_limit.tpPos = 0;
    memset(sg_limit.tpPrev2, 0, sizeof sg_limit.tpPrev2);
    memset(sg_limit.tpPrev1, 0, sizeof sg_limit.tpPrev1);
    sg_limit.tpPrevValid = false;
    resetHybridGuard();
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
    if (half < activeLatency) half = activeLatency;
    return half;
}

// Single source of truth for atomic state readbacks (`AppliedGeneration`, `TransitionComplete`, `ProtectionState`).
// Guarantees `AppliedGeneration` NEVER advances while fading dry or priming silence, and `ProtectionState` NEVER
// claims Protected during dry fade-out, rate mismatch, or contention.
static void publishRuntimeState(void) {
    EqualizerProtectionState pState = EqualizerProtectionBypass;
    bool complete = false;
    if (!sg_run.ready || sg_run.mode == kModeIdle) {
        pState = EqualizerProtectionBypass;
        complete = !sg_run.pipelineInvalidated;
        if (sg_run.ready && complete) {
            advanceAtomicMax(&sg_appliedGen, sg_run.targetDesign.generation);
        }
    } else if (sg_run.pipelineInvalidated) {
        pState = EqualizerProtectionRouteMismatch;
        complete = false;
    } else {
        switch (sg_run.mode) {
            case kModeEnterFadeOut:
            case kModeExitFadeIn:
                pState = EqualizerProtectionTransitioningDry;
                complete = false;
                break;
            case kModeEnterPrimeHold:
            case kModeEnterFadeIn:
            case kModeResetFadeIn:
            case kModeExitFadeOut:
                pState = sg_run.cur.design.limit ? EqualizerProtectionTransitioningProtected : EqualizerProtectionUnprotected;
                complete = false;
                break;
            case kModeActive:
            default:
                if (sg_run.xfadeActive || sg_run.hasPending || sg_ab.abXfadeActive) {
                    bool lim = sg_run.cur.design.limit && (!sg_run.xfadeActive || sg_run.prev.design.limit);
                    pState = lim ? EqualizerProtectionTransitioningProtected : EqualizerProtectionUnprotected;
                    complete = false;
                } else {
                    pState = sg_run.cur.design.limit ? EqualizerProtectionProtected : EqualizerProtectionUnprotected;
                    complete = true;
                    advanceAtomicMax(&sg_appliedGen, sg_run.cur.design.generation);
                }
                break;
        }
    }
    atomic_store_explicit(&sg_protectionState, (int)pState, memory_order_release);
    atomic_store_explicit(&sg_transitionComplete, complete, memory_order_release);
    bool activeB = sg_run.ready && sg_run.mode != kModeIdle && !sg_run.pipelineInvalidated;
    atomic_store_explicit(&sg_abRefActive, activeB && sg_ab.abTargetRef, memory_order_release);
    EqualizerLoudnessMatchState mState = EqualizerLoudnessMatchOff;
    int32_t progMs = 0;
    double resDB = 0.0;
    if (activeB && sg_ab.enabled) {
        progMs = (int32_t)(sg_ab.validBlocks * 100u);
        if (!sg_ab.calibrated) {
            mState = EqualizerLoudnessMatchMeasuring;
        } else if (sg_ab.clamped || sg_limit.trim <= -0.15) {
            mState = EqualizerLoudnessMatchLimited;
            resDB = sg_ab.residualDB;
        } else if (!sg_ab.residualKnown || sg_ab.rampActive) {
            // Still settling/verifying post-limiter output on Path B before claiming verified Locked.
            mState = EqualizerLoudnessMatchMeasuring;
        } else {
            resDB = sg_ab.residualDB;
            mState = (fabs(resDB) > kMatchResidualTolDB) ? EqualizerLoudnessMatchLimited : EqualizerLoudnessMatchLocked;
        }
    }
    atomic_store_explicit(&sg_matchState, (int)mState, memory_order_release);
    atomic_store_explicit(&sg_matchProgressMs, progMs, memory_order_relaxed);
    atomic_store_explicit(&sg_matchResidualCentibels, (int32_t)lround(resDB * 100.0), memory_order_relaxed);
    double matchDB = activeB ? sg_ab.gainDB : 0.0;
    atomic_store_explicit(&sg_matchCentibels, (int32_t)lround(matchDB * 100.0), memory_order_relaxed);
}

static void enterIdleClean(void) {
    sg_run.mode = kModeIdle;
    sg_run.modePos = sg_run.modeLen = 0;
    sg_run.primeRemaining = 0;
    sg_run.xfadeActive = false;
    sg_run.xfadePos = sg_run.xfadeLen = 0;
    sg_run.hasPending = false;
    sg_run.silentQuietFrames = 0;
    sg_run.pipelineInvalidated = false;
    sg_run.mismatchMutePos = sg_run.mismatchMuteLen = 0;
    memset(sg_run.lastOut, 0, sizeof sg_run.lastOut);
    memset(sg_run.mismatchMuteStart, 0, sizeof sg_run.mismatchMuteStart);
    clearBankState(&sg_run.cur);
    clearBankState(&sg_run.prev);
    resetABAndMatch(sg_run.rate, false, false, true);
    sg_limit.initialized = false;
    sg_limit.protectTailFrames = 0;
    sg_limit.trim = 0.0;
    sg_limit.busy = 0.0;
    atomic_store_explicit(&sg_trimCentibels, 0, memory_order_relaxed);
    publishRuntimeState();
    atomic_store_explicit(&sg_wanted, false, memory_order_release);
}

// Hard discontinuity reset (seek/skip/route/rate/channel change or recovery after rate-mismatch invalidation):
// ALWAYS uses `design` (typically `sg_run.targetDesign`) so a pending Flat bypass is honored and old presets never resurrect.
static void adoptDiscontinuity(const EqualizerDesign *design) {
    sg_run.targetDesign = *design;
    advanceAtomicMax(&sg_acceptedGen, design->generation);
    loadBank(&sg_run.cur, design);
    clearBankState(&sg_run.prev);
    sg_run.xfadeActive = false;
    sg_run.xfadePos = sg_run.xfadeLen = 0;
    sg_run.hasPending = false;
    sg_run.silentQuietFrames = 0;
    sg_run.pipelineInvalidated = false;
    sg_run.mismatchMutePos = sg_run.mismatchMuteLen = 0;
    memset(sg_run.lastOut, 0, sizeof sg_run.lastOut);
    memset(sg_run.mismatchMuteStart, 0, sizeof sg_run.mismatchMuteStart);
    sg_run.rate = design->rate;
    sg_run.resetGen = design->resetGeneration;

    if (design->flat) {
        enterIdleClean();
        return;
    }
    resetABAndMatch(design->rate, design->abReference, design->loudnessMatch, false);
    resetLimiter(design->rate, false);
    if (design->limit) sg_limit.protectTailFrames = EqualizerActiveLatencyFrames(design->rate);
    sg_run.mode = kModeResetFadeIn;
    sg_run.primeRemaining = EqualizerActiveLatencyFrames(design->rate);
    sg_run.modePos = 0;
    sg_run.modeLen = (uint32_t)fmax(1.0, round(kVFadeHalfSeconds * design->rate));
    publishRuntimeState();
    atomic_store_explicit(&sg_wanted, true, memory_order_release);
}

static void startDualCascadeXfade(const EqualizerDesign *target, bool rapid) {
    sg_run.prev = sg_run.cur;   // immutable value copy
    loadBank(&sg_run.cur, target);
    sg_run.xfadeActive = true;
    sg_run.xfadePos = 0;
    double sec = rapid ? kXfadeRapidSeconds : kXfadeNormalSeconds;
    sg_run.xfadeLen = (uint32_t)fmax(1.0, round(sec * target->rate));
    double maxPeak = fmax(sg_run.prev.design.peak, sg_run.cur.design.peak);
    if (sg_limit.trim < -maxPeak) sg_limit.trim = -maxPeak;
    if (sg_run.cur.design.limit || sg_run.prev.design.limit) {
        sg_limit.protectTailFrames = EqualizerActiveLatencyFrames(target->rate);
    }
    // EQ curve changed: invalidate any previous loudness lock so the new curve re-measures cleanly.
    invalidateLoudnessMatch(target->loudnessMatch && !target->flat, target->rate);
    if (target->abReference != sg_ab.abTargetRef) {
        startABXfade(target->abReference && !target->flat, target->rate);
    }
    publishRuntimeState();
}

// Reverses a Hann ramp position smoothly so the instantaneous gain is C0-continuous:
// g_fadeIn(pos) == 0.5*(1 - cos(pi*pos/len)) == 0.5*(1 + cos(pi*(len-pos)/len)) == g_fadeOut(len - pos).
static uint32_t reversedRampPos(uint32_t pos, uint32_t len) {
    return pos >= len ? 0 : (len - pos);
}

static void adoptSmooth(const EqualizerDesign *design) {
    sg_run.targetDesign = *design;
    advanceAtomicMax(&sg_acceptedGen, design->generation);
    sg_run.rate = design->rate;
    sg_run.resetGen = design->resetGeneration;

    uint32_t halfLen = vfadeHalfForRate(design->rate);
    uint32_t fullPrime = EqualizerActiveLatencyFrames(design->rate);

    // 1. Currently in Contract A (True Bypass)
    if (sg_run.mode == kModeIdle) {
        loadBank(&sg_run.cur, design);
        if (design->flat) {
            publishRuntimeState();
            atomic_store_explicit(&sg_wanted, false, memory_order_release);
            return;
        }
        resetABAndMatch(design->rate, design->abReference, design->loudnessMatch, false);
        resetLimiter(design->rate, false);
        if (design->limit) sg_limit.protectTailFrames = fullPrime;
        sg_run.mode = kModeEnterFadeOut;
        sg_run.modePos = 0;
        sg_run.modeLen = halfLen;
        sg_run.primeRemaining = fullPrime;
        sg_run.xfadeActive = false;
        sg_run.hasPending = false;
        // Note: AppliedGeneration does NOT advance here; output is still on dry fade-out leg!
        publishRuntimeState();
        atomic_store_explicit(&sg_wanted, true, memory_order_release);
        return;
    }

    // 2. Target is Contract A (True Bypass / Flat) while currently active or transitioning
    if (design->flat) {
        sg_run.hasPending = false;
        switch (sg_run.mode) {
            case kModeExitFadeOut:
            case kModeExitFadeIn:
                publishRuntimeState();
                return;
            case kModeEnterFadeOut: {
                // Reversing on dry leg: fade smoothly back UP from current Hann gain to 1.0 -> Idle.
                uint32_t contPos = reversedRampPos(sg_run.modePos, sg_run.modeLen);
                if (contPos >= sg_run.modeLen) {
                    enterIdleClean();
                } else {
                    sg_run.modePos = contPos;
                    sg_run.mode = kModeExitFadeIn;
                    publishRuntimeState();
                }
                return;
            }
            case kModeEnterPrimeHold:
                // Currently at 0.000: fade smoothly UP from 0.0 -> 1.0 on dry leg.
                sg_run.mode = kModeExitFadeIn;
                sg_run.modePos = 0;
                sg_run.modeLen = halfLen;
                publishRuntimeState();
                return;
            case kModeEnterFadeIn: {
                // Reversing on Protected leg: fade smoothly back DOWN from current Hann gain to 0.0 -> ExitFadeIn.
                uint32_t contPos = reversedRampPos(sg_run.modePos, sg_run.modeLen);
                if (contPos >= sg_run.modeLen) {
                    sg_run.mode = kModeExitFadeIn;
                    sg_run.modePos = 0;
                    sg_run.modeLen = halfLen;
                } else {
                    sg_run.modePos = contPos;
                    sg_run.mode = kModeExitFadeOut;
                }
                publishRuntimeState();
                return;
            }
            case kModeResetFadeIn:
                if (sg_run.primeRemaining > 0 || sg_run.modePos == 0) {
                    // Currently outputting 0.000 silence -> fade UP smoothly on dry from 0.0.
                    sg_run.mode = kModeExitFadeIn;
                    sg_run.modePos = 0;
                    sg_run.modeLen = halfLen;
                    sg_run.primeRemaining = 0;
                } else {
                    sg_run.modePos = reversedRampPos(sg_run.modePos, sg_run.modeLen);
                    sg_run.mode = kModeExitFadeOut;
                }
                publishRuntimeState();
                return;
            case kModeActive:
            default:
                sg_run.mode = kModeExitFadeOut;
                sg_run.modePos = 0;
                sg_run.modeLen = halfLen;
                publishRuntimeState();
                return;
        }
    }

    // 3. Target is non-flat Contract B while exiting back to A
    if (sg_run.mode == kModeExitFadeOut) {
        // Still on Protected D-delayed leg: reverse smoothly back UP from current Hann gain!
        uint32_t contPos = reversedRampPos(sg_run.modePos, sg_run.modeLen);
        if (contPos >= sg_run.modeLen) {
            sg_run.mode = kModeActive;
            sg_run.modePos = 0;
        } else {
            sg_run.modePos = contPos;
            sg_run.mode = kModeEnterFadeIn;
        }
        if (sg_run.xfadeActive) {
            sg_run.pendingDesign = *design;
            sg_run.hasPending = true;
            publishRuntimeState();
        } else {
            startDualCascadeXfade(design, false);
        }
        return;
    }

    if (sg_run.mode == kModeExitFadeIn) {
        // Reversing mid ExitFadeIn on 0-latency dry leg:
        // Continue smoothly DOWN from current Hann gain (`modePos = modeLen - modePos`), ZERO jump!
        // Reset Contract B pipeline cleanly and hold at 0.000 (`kModeEnterPrimeHold`) if fewer than D samples remain!
        uint32_t contPos = reversedRampPos(sg_run.modePos, sg_run.modeLen);
        loadBank(&sg_run.cur, design);
        clearBankState(&sg_run.prev);
        resetABAndMatch(design->rate, design->abReference, design->loudnessMatch, false);
        resetLimiter(design->rate, false);
        if (design->limit) sg_limit.protectTailFrames = fullPrime;
        sg_run.xfadeActive = false;
        sg_run.hasPending = false;
        sg_run.primeRemaining = fullPrime;
        if (contPos >= sg_run.modeLen) {
            sg_run.mode = kModeEnterPrimeHold;
            sg_run.modePos = 0;
        } else {
            sg_run.mode = kModeEnterFadeOut;
            sg_run.modePos = contPos;
        }
        publishRuntimeState();
        return;
    }

    // 4. Already in Contract B (kModeActive / kModeEnterFadeOut / kModeEnterPrimeHold / kModeEnterFadeIn / kModeResetFadeIn)
    if ((sg_run.mode == kModeResetFadeIn && sg_run.primeRemaining > 0) || sg_run.mode == kModeEnterPrimeHold) {
        // Output is still 0.000 silence; adopt directly without creating unnecessary xfade.
        loadBank(&sg_run.cur, design);
        resetABAndMatch(design->rate, design->abReference, design->loudnessMatch, false);
        if (design->limit) sg_limit.protectTailFrames = fullPrime;
        publishRuntimeState();
        return;
    }

    // Fast-path: ONLY A/B reference or loudness-match toggled (EQ sections, preamp, limit, flat identical!).
    // Do NOT restart Dual-Cascade EQ banks or wipe an existing loudness lock!
    if (!sg_run.xfadeActive && !sg_run.hasPending && eqCurveIdentical(&sg_run.cur.design, design)) {
        sg_run.cur.design.generation = design->generation;
        sg_run.cur.design.abReference = design->abReference;
        sg_run.cur.design.loudnessMatch = design->loudnessMatch;
        if (design->loudnessMatch != sg_ab.enabled) {
            invalidateLoudnessMatch(design->loudnessMatch, design->rate);
        }
        if (design->abReference != sg_ab.abTargetRef) {
            // Require full 3.0 s calibration window before locking (no premature quick-lock).
            startABXfade(design->abReference, design->rate);
        }
        publishRuntimeState();
        return;
    }

    if (sg_run.xfadeActive) {
        // Coalesce: immutable value copy into pendingDesign without touching either active bank.
        sg_run.pendingDesign = *design;
        sg_run.hasPending = true;
        if (design->abReference != sg_ab.abTargetRef) startABXfade(design->abReference, design->rate);
        publishRuntimeState();
    } else {
        startDualCascadeXfade(design, false);
    }
}

/* === Per-sample DSP helpers (render thread) === */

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

static inline double stepBiquad(double x, const EqualizerBiquad *q, double st[2]) {
    double y = q->b0 * x + st[0];
    st[0] = q->b1 * x - q->a1 * y + st[1];
    st[1] = q->b2 * x - q->a2 * y;
    return y;
}

static inline double runBankSample(FilterBank *bank, uint32_t c, double x) {
    double y = x * bank->preampLin;
    int count = bank->design.count;
    for (int i = 0; i < count; i++) {
        y = stepBiquad(y, &bank->design.sections[i], bank->state[c][i]);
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

// Advances Contract B (Dual-Cascade EQ + Final Hybrid True-Peak Limiter) for `count` <= kStep samples.
// Returns maximum absolute output sample magnitude in this sub-block (for tail-decay detection).
static double runContractBBlock(const double inDry[kEqualizerMaxChannels][kStep],
                                double outProtected[kEqualizerMaxChannels][kStep],
                                uint32_t channels, uint32_t count, double rate) {
    // Capture protection & peakFloor BEFORE stepping EQ crossfade so sub-block boundary cannot drop protection early.
    bool activeLimitBefore = sg_run.cur.design.limit || (sg_run.xfadeActive && sg_run.prev.design.limit);
    double peakFloor = sg_run.xfadeActive
                           ? fmax(sg_run.prev.design.peak, sg_run.cur.design.peak)
                           : sg_run.cur.design.peak;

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

    bool activeLimitAfter = sg_run.cur.design.limit || (sg_run.xfadeActive && sg_run.prev.design.limit);
    bool wantLimit = activeLimitBefore || activeLimitAfter;
    if (wantLimit) {
        sg_limit.protectTailFrames = EqualizerActiveLatencyFrames(rate);
    }
    bool limiting = wantLimit || (sg_limit.protectTailFrames > 0);
    if (sg_run.xfadeActive) peakFloor = fmax(peakFloor, fmax(sg_run.prev.design.peak, sg_run.cur.design.peak));
    else peakFloor = fmax(peakFloor, sg_run.cur.design.peak);
    if (sg_ab.targetDB > 0.0) peakFloor += sg_ab.targetDB;

    double seconds = (double)count / rate;
    double trimFromDB = sg_limit.trim;
    bool pureRefA = sg_ab.abTargetRef && !sg_ab.abXfadeActive;
    if (wantLimit) {
        if (!pureRefA && !sg_ab.trimHandoffActive) {
            if (sg_limit.busy > kBusy) sg_limit.trim -= kTrimDown * seconds;
            else if (sg_limit.busy < kIdle) sg_limit.trim += kTrimUp * seconds;
            sg_limit.trim = fmax(-peakFloor, fmin(0.0, sg_limit.trim));
        }
    } else if (!sg_ab.trimHandoffActive) {
        sg_limit.trim = fmin(0.0, sg_limit.trim + kTrimDown * 2.0 * seconds);
        sg_limit.busy *= exp(-seconds / 0.1);
    }
    double trimToDB = sg_limit.trim;

    // 1.5. Gate 2: Pre-Limiter K-Weighted BS.1770-4 3.0s Locked Loudness Matcher + Latency-Aligned A/B Mix
    // Runs strictly BEFORE the final Hybrid True-Peak Limiter so A/B crossfade and matched gain are 100% TP-protected.
    // Auto-trim applies ONLY to Path B (EQ) so Reference (A) always plays at true 0.00 dB dry reference level.
    // When `loudnessMatch == false && abReference == false` (default), mixOut[c][n] == eqOut[c][n] * trim bit-identically.
    double mixOut[kEqualizerMaxChannels][kStep];
    bool measureNow = sg_ab.enabled && !sg_ab.calibrated && !sg_run.xfadeActive && sg_run.mode == kModeActive;
    for (uint32_t n = 0; n < count; n++) {
        if (measureNow) {
            for (uint32_t c = 0; c < channels; c++) {
                double kr = stepBiquad(stepBiquad(inDry[c][n], &sg_ab.kw1, sg_ab.kwRef1[c]), &sg_ab.kw2, sg_ab.kwRef2[c]);
                double ke = stepBiquad(stepBiquad(eqOut[c][n], &sg_ab.kw1, sg_ab.kwEq1[c]), &sg_ab.kw2, sg_ab.kwEq2[c]);
                sg_ab.blockRefSq += kr * kr;
                sg_ab.blockEqSq += ke * ke;
            }
            sg_ab.blockPos++;
            if (sg_ab.blockPos >= sg_ab.blockLen) {
                double invN = 1.0 / (double)sg_ab.blockLen;
                double msRef = sg_ab.blockRefSq * invN;
                double msEq = sg_ab.blockEqSq * invN;
                sg_ab.blockPos = 0;
                sg_ab.blockRefSq = 0.0;
                sg_ab.blockEqSq = 0.0;
                double lufsRef = -0.691 + 10.0 * log10(fmax(msRef, 1e-30));
                double lufsEq = -0.691 + 10.0 * log10(fmax(msEq, 1e-30));
                if (lufsRef >= kMatchGateLUFS && lufsEq >= kMatchGateLUFS) {
                    sg_ab.ringRef[sg_ab.ringIdx] = msRef;
                    sg_ab.ringEq[sg_ab.ringIdx] = msEq;
                    sg_ab.ringIdx = (sg_ab.ringIdx + 1u) % (uint32_t)kMatchMaxBlocks;
                    if (sg_ab.validBlocks < (uint32_t)kMatchMaxBlocks) sg_ab.validBlocks++;
                    if (sg_ab.validBlocks >= (uint32_t)kMatchMaxBlocks) {
                        lockLoudnessMatchFromRing(rate);
                        measureNow = false;
                    }
                }
            }
        }

        double sampleTrimDB;
        if (sg_ab.rampActive) {
            sg_ab.rampPos++;
            double w = 0.5 * (1.0 - cos(M_PI * (double)sg_ab.rampPos / (double)sg_ab.rampLen));
            sg_ab.gainDB = sg_ab.rampFromDB + (sg_ab.rampToDB - sg_ab.rampFromDB) * w;
            if (sg_ab.trimHandoffActive) {
                sampleTrimDB = sg_ab.trimHandoffFromDB + (sg_ab.trimHandoffToDB - sg_ab.trimHandoffFromDB) * w;
                sg_limit.trim = sampleTrimDB;
                trimFromDB = trimToDB = sampleTrimDB;
            } else {
                sampleTrimDB = trimFromDB + (trimToDB - trimFromDB) * (double)(n + 1) / (double)count;
            }
            if (sg_ab.rampPos >= sg_ab.rampLen) {
                sg_ab.gainDB = sg_ab.rampToDB;
                if (sg_ab.trimHandoffActive) {
                    sg_limit.trim = sg_ab.trimHandoffToDB;
                    trimFromDB = trimToDB = sg_limit.trim;
                    sg_limit.busy = 0.0;
                    sg_ab.trimHandoffActive = false;
                }
                sg_ab.rampActive = false;
            }
        } else {
            sampleTrimDB = trimFromDB + (trimToDB - trimFromDB) * (double)(n + 1) / (double)count;
        }

        if (sg_ab.abXfadeActive) {
            sg_ab.abXfadePos++;
            double w = 0.5 * (1.0 - cos(M_PI * (double)sg_ab.abXfadePos / (double)sg_ab.abXfadeLen));
            sg_ab.abMix = sg_ab.abXfadeFrom + (sg_ab.abXfadeTo - sg_ab.abXfadeFrom) * w;
            if (sg_ab.abXfadePos >= sg_ab.abXfadeLen) {
                sg_ab.abMix = sg_ab.abXfadeTo;
                sg_ab.abXfadeActive = false;
            }
        }

        double wB = sg_ab.abMix;
        double wA = 1.0 - wB;
        if (wA == 0.0 && sg_ab.gainDB == 0.0) {
            double trimLin = pow(10.0, sampleTrimDB / 20.0);
            for (uint32_t c = 0; c < channels; c++) mixOut[c][n] = eqOut[c][n] * trimLin;
        } else {
            // Apply combined (gainDB + sampleTrimDB) in dB so coordinated handoff is algebraically monotonic!
            double bGainLin = pow(10.0, (sg_ab.gainDB + sampleTrimDB) / 20.0);
            for (uint32_t c = 0; c < channels; c++) {
                mixOut[c][n] = inDry[c][n] * wA + (eqOut[c][n] * bGainLin) * wB;
            }
        }
    }

    // 2. Final Hybrid True-Peak Limiter (constant latency D = 32 + length)
    uint32_t length = sg_limit.length;
    uint32_t slots = length + 1;
    uint32_t winMod = length + kDequeExtra;
    uint64_t winSpan = (uint64_t)(length + kTPWindowLead);

    double rise = 1.0 - exp(-1.0 / (kRelease * rate));

    double sum = 0.0;
    for (uint32_t i = 0; i < slots; i++) sum += sg_limit.envelopes[i];

    double reduction = 0.0;
    double lowest = 1.0;
    double maxOutAbs = 0.0;

    for (uint32_t n = 0; n < count; n++) {
        bool sampleLimit = wantLimit || (sg_limit.protectTailFrames > 0);
        if (!wantLimit && sg_limit.protectTailFrames > 0) sg_limit.protectTailFrames--;

        uint32_t pos = sg_limit.tpPos;
        uint32_t hStart = (pos + 1) % kTPTaps;
        uint64_t frame = sg_limit.frame;
        double altSign = (frame & 1u) == 0u ? 1.0 : -1.0;
        double peak = 0.0;
        double aligned[kEqualizerMaxChannels];

        for (uint32_t c = 0; c < channels; c++) {
            double val = mixOut[c][n];
            sg_limit.tpHist[c][pos] = val;
            sg_limit.tpHist[c][pos + kTPTaps] = val;
            const double *h = &sg_limit.tpHist[c][hStart];

            aligned[c] = h[kTPAlignTap];  // x[n - 32]

            if (sampleLimit) {
                // Branch 1: 4x48 Weighted IRLS + 3-point parabolic refinement ([0..0.492*Fs])
                double s0 = h[kTPCenterTap];  // x[n - 24]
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
                sg_limit.tpPrev2[c] = s2;
                sg_limit.tpPrev1[c] = s3;

                // Branch 2: (-1)^n Modulated 6th-order Butterworth (fc=0.052*Fs) + Exact 90-deg Niemitalo 4+4 Hilbert
                //           + envelope-step cliff guard (||u|-|uOld|| > 0.15 -> *2.25), gated at -30.5 dBFS.
                double u = stepBiquad(val * altSign, &kNyqLP1, sg_limit.nyqLP1[c]);
                u = stepBiquad(u, &kNyqLP2, sg_limit.nyqLP2[c]);
                u = stepBiquad(u, &kNyqLP3, sg_limit.nyqLP3[c]);

                double za = u;
                for (int k = 0; k < kHilbertOrder; k++) {
                    double yn = kHilbA2[k] * (sg_limit.hilbA_y2[c][k] - za) + sg_limit.hilbA_x2[c][k];
                    sg_limit.hilbA_x2[c][k] = sg_limit.hilbA_x1[c][k];
                    sg_limit.hilbA_x1[c][k] = za;
                    sg_limit.hilbA_y2[c][k] = sg_limit.hilbA_y1[c][k];
                    sg_limit.hilbA_y1[c][k] = yn;
                    za = yn;
                }
                double zaDelayed = sg_limit.hilbA_z1[c];
                sg_limit.hilbA_z1[c] = za;

                double zb = u;
                for (int k = 0; k < kHilbertOrder; k++) {
                    double yn = kHilbB2[k] * (sg_limit.hilbB_y2[c][k] - zb) + sg_limit.hilbB_x2[c][k];
                    sg_limit.hilbB_x2[c][k] = sg_limit.hilbB_x1[c][k];
                    sg_limit.hilbB_x1[c][k] = zb;
                    sg_limit.hilbB_y2[c][k] = sg_limit.hilbB_y1[c][k];
                    sg_limit.hilbB_y1[c][k] = yn;
                    zb = yn;
                }
                double envH = hypot(zaDelayed, zb);
                double uOld = sg_limit.uRing[c][sg_limit.uPos];
                sg_limit.uRing[c][sg_limit.uPos] = u;
                double au = fabs(u);
                double envHi = envH > au ? envH : au;
                double du = fabs(au - fabs(uOld));
                if (du > kCliffStepThreshold) {
                    double cliffBound = du * kCliffStepScale;
                    if (cliffBound > envHi) envHi = cliffBound;
                }
                double xLo = stepBiquad(s0, &kAudLP, sg_limit.audLP[c]);
                if (envHi > kNyqGateThreshold) {
                    double nyqBound = fabs(xLo) + envHi;
                    if (nyqBound > chPk) chPk = nyqBound;
                }
                if (chPk > peak) peak = chPk;
            } else {
                sg_limit.tpPrev2[c] = 0.0;
                sg_limit.tpPrev1[c] = 0.0;
            }
        }
        if (!sampleLimit && sg_limit.tpPrevValid) resetHybridGuard();
        sg_limit.tpPrevValid = sampleLimit;
        sg_limit.tpPos = hStart;
        if (sampleLimit) sg_limit.uPos = (sg_limit.uPos + 1u) & (kCliffLag - 1u);

        double need = (!sampleLimit || peak <= kCeilingTP) ? 1.0 : (kCeilingTP / peak);

        // Expire old head entries BEFORE pushing so the monotonic deque can never wrap onto live head.
        while (sg_limit.head < sg_limit.tail && sg_limit.windowFrame[sg_limit.head % winMod] + winSpan < frame) {
            sg_limit.head++;
        }
        while (sg_limit.tail > sg_limit.head && sg_limit.windowNeed[(sg_limit.tail - 1) % winMod] >= need) {
            sg_limit.tail--;
        }
        sg_limit.windowFrame[sg_limit.tail % winMod] = frame;
        sg_limit.windowNeed[sg_limit.tail % winMod] = need;
        sg_limit.tail++;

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
            double y = delayed * gain;
            outProtected[c][n] = y;
            double ay = fabs(y);
            if (ay > maxOutAbs) maxOutAbs = ay;
        }

        sg_limit.frame++;
        if (sampleLimit) {
            reduction += -20.0 * log10(fmax(gain, 1e-12));
            if (gain < lowest) lowest = gain;
        }
    }

    // 2.5. Read-only Post-Limiter Latency-Aligned Residual Verification Monitor (NEVER modifies gainLin / zero AGC!)
    uint32_t alignLag = EqualizerActiveLatencyFrames(rate);
    if (sg_ab.enabled && alignLag > 0 && alignLag < (uint32_t)kDryAlignCap) {
        bool monitorNow = sg_ab.calibrated && !sg_ab.rampActive && !sg_ab.abXfadeActive
                          && !sg_ab.abTargetRef && !sg_run.xfadeActive && sg_run.mode == kModeActive;
        for (uint32_t n = 0; n < count; n++) {
            uint32_t dPos = sg_ab.dryPos;
            uint32_t rPos = (dPos + (uint32_t)kDryAlignCap - alignLag) & ((uint32_t)kDryAlignCap - 1u);
            double refSq = 0.0, outSq = 0.0;
            for (uint32_t c = 0; c < channels; c++) {
                sg_ab.dryRing[c][dPos] = inDry[c][n];
                double dryDel = sg_ab.dryRing[c][rPos];
                if (monitorNow) {
                    double kr = stepBiquad(stepBiquad(dryDel, &sg_ab.kw1, sg_ab.kwMonRef1[c]), &sg_ab.kw2, sg_ab.kwMonRef2[c]);
                    double ko = stepBiquad(stepBiquad(outProtected[c][n], &sg_ab.kw1, sg_ab.kwMonOut1[c]), &sg_ab.kw2, sg_ab.kwMonOut2[c]);
                    refSq += kr * kr;
                    outSq += ko * ko;
                }
            }
            sg_ab.dryPos = (dPos + 1u) & ((uint32_t)kDryAlignCap - 1u);
            if (!monitorNow) continue;
            if (sg_ab.settleRemaining > 0) {
                sg_ab.settleRemaining--;
            } else {
                sg_ab.monRefSq += refSq;
                sg_ab.monOutSq += outSq;
                sg_ab.monPos++;
                if (sg_ab.monPos >= sg_ab.blockLen) {
                    double invN = 1.0 / (double)sg_ab.blockLen;
                    double msRef = sg_ab.monRefSq * invN;
                    double msOut = sg_ab.monOutSq * invN;
                    sg_ab.monPos = 0;
                    sg_ab.monRefSq = 0.0;
                    sg_ab.monOutSq = 0.0;
                    double lufsRef = -0.691 + 10.0 * log10(fmax(msRef, 1e-30));
                    double lufsOut = -0.691 + 10.0 * log10(fmax(msOut, 1e-30));
                    if (lufsRef >= kMatchGateLUFS && lufsOut >= kMatchGateLUFS) {
                        sg_ab.residualDB = 10.0 * log10(fmax(msOut, 1e-30) / fmax(msRef, 1e-30));
                        sg_ab.residualKnown = true;
                    }
                }
            }
        }
    }

    if (limiting) {
        if (!sg_ab.trimHandoffActive) {
            sg_limit.busy += (reduction / (double)count - sg_limit.busy) * (1.0 - exp(-seconds / kBusyAverage));
        }
        if (lowest < 0.98855309465693886) tally(&sg_limited);  // -0.1 dB
    }
    atomic_store_explicit(&sg_trimCentibels, (int32_t)lround(sg_limit.trim * 100.0), memory_order_relaxed);
    return maxOutAbs;
}

// Immediately invalidates stale pipeline state on transient rate mismatch and smoothly ramps output from
// `lastOut` (stereo-linked <= kCeilingTP) to exact 0.0 over kMismatchMuteSeconds (never passes raw or sample-clamped
// intersample overload, never claims Protected, and guarantees clean discontinuity re-prime when valid rate returns).
static bool handleRateMismatch(double rate, float *const *lanes, uint32_t channels, uint32_t frames, bool silent) {
    tally(&sg_otherRate);
    if (!sg_run.pipelineInvalidated) {
        double maxLast = 0.0;
        for (uint32_t c = 0; c < channels; c++) {
            double v = isfinite(sg_run.lastOut[c]) ? sg_run.lastOut[c] : 0.0;
            sg_run.mismatchMuteStart[c] = v;
            double av = fabs(v);
            if (av > maxLast) maxLast = av;
        }
        if (maxLast > kCeilingTP) {
            double s = kCeilingTP / maxLast;
            for (uint32_t c = 0; c < channels; c++) sg_run.mismatchMuteStart[c] *= s;
        }
        uint32_t rampLen = (uint32_t)fmax(1.0, round(kMismatchMuteSeconds * rate));
        sg_run.mismatchMuteLen = rampLen;
        sg_run.mismatchMutePos = (maxLast <= 1e-9) ? rampLen : 0;

        clearBankState(&sg_run.cur);
        clearBankState(&sg_run.prev);
        resetABAndMatch(sg_run.rate, false, false, true);
        if (sg_run.rate > 0) resetLimiter(sg_run.rate, false);
        sg_run.xfadeActive = false;
        sg_run.xfadePos = sg_run.xfadeLen = 0;
        sg_run.hasPending = false;
        sg_run.silentQuietFrames = 0;
        sg_run.pipelineInvalidated = true;
    }

    publishRuntimeState();
    atomic_store_explicit(&sg_wanted, true, memory_order_release);

    if (silent || !lanes) {
        sg_run.mismatchMutePos = sg_run.mismatchMuteLen;
        memset(sg_run.lastOut, 0, sizeof sg_run.lastOut);
        return false;
    }

    for (uint32_t n = 0; n < frames; n++) {
        if (sg_run.mismatchMutePos < sg_run.mismatchMuteLen) {
            sg_run.mismatchMutePos++;
            double g = 0.5 * (1.0 + cos(M_PI * (double)sg_run.mismatchMutePos / (double)sg_run.mismatchMuteLen));
            for (uint32_t c = 0; c < channels; c++) {
                double y = sg_run.mismatchMuteStart[c] * g;
                lanes[c][n] = (float)y;
                sg_run.lastOut[c] = y;
            }
        } else {
            for (uint32_t c = 0; c < channels; c++) {
                lanes[c][n] = 0.0f;
                sg_run.lastOut[c] = 0.0;
            }
        }
    }
    return true;
}

static bool run(const void *owner, double rate, float *const *lanes, uint32_t channels, uint32_t frames, bool silent) {
    if (channels < 1 || channels > kEqualizerMaxChannels || frames == 0 || rate <= 0) return false;

    bool another = sg_run.ready && (owner != sg_run.owner || channels != sg_run.channels);
    uint64_t liveDiscontinuity = atomic_load_explicit(&sg_discontinuityGen, memory_order_acquire);
    EqualizerDesign fresh;
    bool gotFresh = take(&fresh);

    if (gotFresh) {
        bool rateChanged = sg_run.ready && fresh.rate != sg_run.rate;
        bool discont = !sg_run.ready || another || rateChanged || sg_run.pipelineInvalidated
                       || (fresh.resetGeneration != sg_run.resetGen)
                       || (liveDiscontinuity != sg_run.resetGen);
        if (discont) {
            fresh.resetGeneration = liveDiscontinuity;
            adoptDiscontinuity(&fresh);
        } else {
            adoptSmooth(&fresh);
        }
        sg_run.ready = true;
    } else if (sg_run.ready && (another || liveDiscontinuity != sg_run.resetGen
                                || (sg_run.pipelineInvalidated && sg_run.rate == rate))) {
        // Always reset to immutable `targetDesign` (never `cur.design`, which may be an outgoing preset during exit fade).
        // Also cleanly re-primes if returning to `sg_run.rate` after a temporary rate mismatch without a new publish.
        EqualizerDesign target = sg_run.targetDesign;
        target.resetGeneration = liveDiscontinuity;
        adoptDiscontinuity(&target);
    }

    sg_run.owner = owner;
    sg_run.channels = channels;

    if (!sg_run.ready || sg_run.mode == kModeIdle) {
        publishRuntimeState();
        atomic_store_explicit(&sg_wanted, false, memory_order_release);
        return false;
    }

    // Transient rate mismatch before EeveeEqualizerFollowOutput(rate) publishes the new-rate design:
    // immediately invalidate stale delay/filter state and ramp smoothly to silence.
    if (sg_run.rate != rate) {
        return handleRateMismatch(rate, lanes, channels, frames, silent);
    }

    if (!sg_limit.initialized) resetLimiter(rate, false);

    bool hasOutput = (lanes != NULL);
    if (!silent) sg_run.silentQuietFrames = 0;

    // Advance real DSP timeline in kStep blocks for BOTH live audio and `silent && lanes == NULL`,
    // so filter states, 24-tap FIR history, delay ring, limiter envelopes, and transitions never freeze!
    for (uint32_t start = 0; start < frames; start += kStep) {
        uint32_t count = (frames - start) < kStep ? (frames - start) : kStep;
        double inDry[kEqualizerMaxChannels][kStep];
        double outProt[kEqualizerMaxChannels][kStep];

        if (silent || !hasOutput) {
            for (uint32_t c = 0; c < channels; c++) {
                memset(inDry[c], 0, count * sizeof(double));
            }
        } else {
            for (uint32_t c = 0; c < channels; c++) {
                const float *src = lanes[c] + start;
                for (uint32_t n = 0; n < count; n++) inDry[c][n] = (double)src[n];
            }
        }

        double blockMaxAbs = 0.0;
        if (sg_run.mode != kModeExitFadeIn && sg_run.mode != kModeIdle) {
            blockMaxAbs = runContractBBlock(inDry, outProt, channels, count, rate);
        }

        if (silent) {
            if (blockMaxAbs < kTailFloorAmp) sg_run.silentQuietFrames += count;
            else sg_run.silentQuietFrames = 0;
        }

        for (uint32_t n = 0; n < count; n++) {
            double outSample[kEqualizerMaxChannels] = {0.0, 0.0};
            switch (sg_run.mode) {
                case kModeActive:
                    for (uint32_t c = 0; c < channels; c++) outSample[c] = outProt[c][n];
                    break;

                case kModeEnterFadeOut: {
                    // Leaving Contract A (True Bypass): Hann fade-out on dry while Contract B pipeline primes.
                    if (sg_run.primeRemaining > 0) sg_run.primeRemaining--;
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 + cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) outSample[c] = inDry[c][n] * g;
                    if (sg_run.modePos >= sg_run.modeLen) {
                        sg_run.modePos = 0;
                        sg_run.mode = (sg_run.primeRemaining > 0) ? kModeEnterPrimeHold : kModeEnterFadeIn;
                    }
                    break;
                }

                case kModeEnterPrimeHold:
                    // Reversal left fewer than D samples in fade-out: hold smoothly at 0.000 until D-delayed path is primed.
                    if (sg_run.primeRemaining > 0) sg_run.primeRemaining--;
                    for (uint32_t c = 0; c < channels; c++) outSample[c] = 0.0;
                    if (sg_run.primeRemaining == 0) {
                        sg_run.mode = kModeEnterFadeIn;
                        sg_run.modePos = 0;
                    }
                    break;

                case kModeEnterFadeIn: {
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 - cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) outSample[c] = outProt[c][n] * g;
                    if (sg_run.modePos >= sg_run.modeLen) {
                        sg_run.mode = kModeActive;
                        sg_run.modePos = 0;
                    }
                    break;
                }

                case kModeResetFadeIn:
                    if (sg_run.primeRemaining > 0) {
                        sg_run.primeRemaining--;
                        for (uint32_t c = 0; c < channels; c++) outSample[c] = 0.0;
                    } else {
                        sg_run.modePos++;
                        double g = 0.5 * (1.0 - cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                        for (uint32_t c = 0; c < channels; c++) outSample[c] = outProt[c][n] * g;
                        if (sg_run.modePos >= sg_run.modeLen) {
                            sg_run.mode = kModeActive;
                            sg_run.modePos = 0;
                        }
                    }
                    break;

                case kModeExitFadeOut: {
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 + cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) outSample[c] = outProt[c][n] * g;
                    if (sg_run.modePos >= sg_run.modeLen) {
                        sg_run.mode = kModeExitFadeIn;
                        sg_run.modePos = 0;
                    }
                    break;
                }

                case kModeExitFadeIn: {
                    sg_run.modePos++;
                    double g = 0.5 * (1.0 - cos(M_PI * (double)sg_run.modePos / (double)sg_run.modeLen));
                    for (uint32_t c = 0; c < channels; c++) outSample[c] = inDry[c][n] * g;
                    if (sg_run.modePos >= sg_run.modeLen) {
                        enterIdleClean();
                    }
                    break;
                }

                case kModeIdle:
                default:
                    for (uint32_t c = 0; c < channels; c++) outSample[c] = inDry[c][n];
                    break;
            }
            if (hasOutput) {
                for (uint32_t c = 0; c < channels; c++) {
                    lanes[c][start + n] = (float)outSample[c];
                    sg_run.lastOut[c] = outSample[c];
                }
            } else {
                for (uint32_t c = 0; c < channels; c++) sg_run.lastOut[c] = 0.0;
            }
        }
    }

    // If sustained silence has decayed genuine IIR tails below -120 dBFS for >= 150 ms, clear denormal/residual state cleanly.
    if (silent && sg_run.mode == kModeActive && sg_run.silentQuietFrames >= (uint64_t)(kSilenceDrainSeconds * rate)) {
        clearBankState(&sg_run.cur);
        clearBankState(&sg_run.prev);
        clearKWeightStates();
        resetHybridGuard();
    }

    // Guard against NaN/Inf poisoning the DF2T states or limiter delay line.
    if (sg_run.mode != kModeIdle) {
        bool ok = bankStateFinite(&sg_run.cur, channels) && (!sg_run.xfadeActive || bankStateFinite(&sg_run.prev, channels));
        if (!ok) {
            EqualizerDesign target = sg_run.targetDesign;
            adoptDiscontinuity(&target);
            if (hasOutput) {
                for (uint32_t c = 0; c < channels; c++) memset(lanes[c], 0, frames * sizeof(float));
            }
            tally(&sg_cleared);
        }
    }

    publishRuntimeState();
    tally(&sg_ran);
    return hasOutput;
}

bool EqualizerWanted(void) {
    return (atomic_load_explicit(&sg_shared, memory_order_acquire) & kFresh) != 0
           || atomic_load_explicit(&sg_wanted, memory_order_acquire);
}

bool EqualizerRun(const void *owner, double rate, float *const *lanes, uint32_t channels, uint32_t frames, bool silent) {
    if (atomic_flag_test_and_set_explicit(&sg_busy, memory_order_acquire)) {
        tally(&sg_passedOver);
        // Never allow raw >0 dBFS or Fs/4 intersample overload through on unexpected contention while engine is active.
        // Do NOT claim Protected (report ContentionMuted) and do NOT use sample-only clamp.
        EqualizerProtectionState prev = (EqualizerProtectionState)atomic_load_explicit(&sg_protectionState, memory_order_acquire);
        if (!silent && lanes && channels >= 1 && channels <= kEqualizerMaxChannels && prev != EqualizerProtectionBypass) {
            for (uint32_t c = 0; c < channels; c++) {
                if (lanes[c]) memset(lanes[c], 0, frames * sizeof(float));
            }
            atomic_store_explicit(&sg_protectionState, (int)EqualizerProtectionContentionMuted, memory_order_release);
            atomic_store_explicit(&sg_transitionComplete, false, memory_order_release);
            return true;
        }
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
        atomic_load_explicit(&sg_acceptedGen, memory_order_acquire),
        atomic_load_explicit(&sg_appliedGen, memory_order_acquire),
        EqualizerIsTransitionComplete(),
        EqualizerCurrentProtectionState(),
        EqualizerLoudnessMatchGainDB(),
        EqualizerIsLoudnessMatchLocked(),
        EqualizerCurrentLoudnessMatchState(),
        EqualizerLoudnessMatchProgressSeconds(),
        EqualizerLoudnessMatchResidualDB(),
        EqualizerIsABReferenceActive(),
    };
}
