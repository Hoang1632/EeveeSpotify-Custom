// the equalizer's core (README.md): the filters designed from the sliders and the headphone correction on the
// main thread, and run on the render thread. plain ISO C11, compiles warning-free under GCC (-Wall -Wextra) and Clang.
#ifndef EEVEE_EQUALIZER_CORE_H
#define EEVEE_EQUALIZER_CORE_H

#include <stdbool.h>
#include <stdint.h>

enum {
    kEqualizerBands = 15,
    kEqualizerMaxCorrection = 16,
    kEqualizerSections = kEqualizerBands + kEqualizerMaxCorrection,
    kEqualizerMaxChannels = 2,
};

extern const double kEqualizerFrequencies[kEqualizerBands];   // Hz, 25 ... 16000
extern const double kEqualizerGainLimit;                      // +-12 dB
extern const double kEqualizerPreampMin;                      // -24 dB (combined static preamp floor)
extern const double kEqualizerPreampMax;                      // +6 dB (combined static preamp ceiling)

typedef struct {
    double b0, b1, b2, a1, a2;
} EqualizerBiquad;

// one of a headphone correction's filters, as AutoEq's parametric files give them (RBJ's, with a Q).
typedef enum { EqualizerPeak, EqualizerLowShelf, EqualizerHighShelf } EqualizerFilterType;

typedef struct {
    EqualizerFilterType type;
    double frequency, gain, q;
} EqualizerFilter;

// Immutable value published across the triple buffer from control thread to render thread.
// Two explicit contracts:
// - Contract A (True Bypass): flat == true -> 0 added latency, bit-exact pass-through in steady state.
// - Contract B (Latency-Aligned Engine): active EQ/preamp/correction -> fixed latency D = detector align (32) + lookahead (4 ms).
//   Protected mode (`limit == true`, default for non-flat designs) runs the final Hybrid 4x48 Weighted IRLS +
//   Modulated Near-Nyquist Analytic/Cliff True-Peak Limiter (-1.25 dBTP internal ceiling).
//   Unprotected mode requires explicitly setting `design->limit = false`.
typedef struct {
    EqualizerBiquad sections[kEqualizerSections];  // the bands, then the correction's filters, then pass-throughs
    int count;                  // sections in use
    double rate;
    double preampDB;            // static gain staging before EQ (AutoEq preamp + manual preamp), clamped [-24, +6]
    double peak;                // dB, at least 0: highest combined gain (preamp + sections), limiter trim floor
    bool limit;                 // Protected mode (defaults to !flat in EqualizerDesignFor*); explicit false = unprotected
    bool flat;                  // every slider 0, no correction, and preampDB == 0
    uint64_t generation;        // monotonic design generation assigned by EqualizerPublish
    uint64_t resetGeneration;   // monotonic discontinuity generation (seek/skip/route reset; never fade old audio)
    // Gate 2: Latency-Aligned Protected A/B & Optional K-Weighted 3s Locked Loudness Matcher (both default false).
    bool abReference;           // when true (and !flat), auditions dry Reference A latency-aligned inside Contract B
    bool loudnessMatch;         // when true (and !flat), measures 3s BS.1770-4 K-weighted loudness & locks gain [-15,+3] dB
} EqualizerDesign;

// Truthful real-time protection status of the render engine's most recent buffer.
// Never reports Protected during dry fade-out, rate-mismatch mute, or render-thread contention.
typedef enum {
    EqualizerProtectionBypass = 0,               // Contract A: bit-exact True Bypass (0 latency)
    EqualizerProtectionTransitioningDry,         // V-fade on 0-latency dry leg (NOT True-Peak protected)
    EqualizerProtectionTransitioningProtected,   // Priming / fading on Contract B Protected leg (TP limiter active)
    EqualizerProtectionProtected,                // Steady Contract B with final Hybrid True-Peak Limiter active
    EqualizerProtectionUnprotected,              // Contract B with explicit opt-out (limit == false)
    EqualizerProtectionRouteMismatch,            // Transient sample-rate mismatch: pipeline invalidated, ramped mute to 0
    EqualizerProtectionContentionMuted,          // Unexpected render-thread contention: buffer muted to 0
} EqualizerProtectionState;

// Truthful status of the optional 3.0s ITU-R BS.1770-4 K-weighted loudness matcher.
// Never claims Locked prematurely (< 3.0 s) or when clamp / limiter / trim prevents accurate parity.
typedef enum {
    EqualizerLoudnessMatchOff = 0,         // Disabled or in Contract A True Bypass
    EqualizerLoudnessMatchMeasuring = 1,   // Collecting full 3.0 s (-70 LUFS gated) calibration window
    EqualizerLoudnessMatchLocked = 2,      // Full 3.0 s calibrated, settled, and matched within tolerance
    EqualizerLoudnessMatchLimited = 3,     // Static gain frozen (no AGC), but clamp/limiter/trim leaves residual delta
} EqualizerLoudnessMatchState;

/* === Config side (control/main thread) === */

// Legacy wrapper (preampDB = 0). Defaults `design->limit = !design->flat`.
void EqualizerDesignFor(double rate, const double gains[kEqualizerBands], const EqualizerFilter *correction, int correctionCount,
                        EqualizerDesign *design);
// Full design with static preamp staging (AutoEq preamp + manual preamp). Defaults `design->limit = !design->flat`.
void EqualizerDesignForPreamp(double rate, const double gains[kEqualizerBands], double preampDB,
                              const EqualizerFilter *correction, int correctionCount, EqualizerDesign *design);
// the response in dB at `frequency` of `count` sections from `first`, without preamp or turn-down.
double EqualizerResponse(const EqualizerDesign *design, int first, int count, double frequency);
// hands a design to the render thread via lock-free triple buffer. returns its assigned monotonic generation.
uint64_t EqualizerPublish(const EqualizerDesign *design);
// bumps discontinuity generation so the render thread drops stale audio instead of crossfading across a seek/skip.
void EqualizerNotifyDiscontinuity(void);
// latest design generation accepted into targetDesign by the render thread (may still be transitioning or rate-mismatched).
uint64_t EqualizerAcceptedGeneration(void);
// latest design generation FULLY reached in steady state by the render thread (monotonic, never rolls back;
// does NOT advance while still fading out dry or priming silence).
uint64_t EqualizerAppliedGeneration(void);
// true iff no fresh design awaits, no V-fade / reset / crossfade / route-mismatch invalidation is active,
// and AppliedGeneration == AcceptedGeneration.
bool EqualizerIsTransitionComplete(void);
// truthful protection state of the render engine's most recent buffer.
EqualizerProtectionState EqualizerCurrentProtectionState(void);
// true iff engine is in Contract B and actively auditioning dry Reference A (latency-aligned, TP-protected).
bool EqualizerIsABReferenceActive(void);
// true iff the 3.0s K-weighted BS.1770-4 loudness matcher has achieved a verified linear match (state == Locked).
bool EqualizerIsLoudnessMatchLocked(void);
// truthful 4-state loudness match status (Off / Measuring / Locked / Limited).
EqualizerLoudnessMatchState EqualizerCurrentLoudnessMatchState(void);
// valid gated calibration progress in seconds (0.0 .. 3.0 s).
double EqualizerLoudnessMatchProgressSeconds(void);
// measured post-limiter latency-aligned loudness residual (LUFS_B - LUFS_A_dry) in dB after settling (0.0 until settled).
double EqualizerLoudnessMatchResidualDB(void);
// currently applied K-weighted loudness match gain in dB (0.0 when loudnessMatch is off or in Bypass).
double EqualizerLoudnessMatchGainDB(void);
// total latency in samples of Contract B at `rate` (detector alignment + look-ahead), 0 if rate <= 0.
uint32_t EqualizerActiveLatencyFrames(double rate);

/* === Render thread (real-time, zero allocation/locks/logging) === */

// atomic check whether EqualizerRun needs to run (either a fresh design awaits or engine is not idle).
bool EqualizerWanted(void);
// `lanes` through the published design, if it was made for `rate`. `owner` is the stream: another one resets
// cleanly on targetDesign. On rate mismatch while active, immediately invalidates the stale pipeline (so returning
// to the previous rate re-primes cleanly instead of replaying old delay) and ramps smoothly to silence.
// `silent` is a buffer of silence (lanes may be NULL; timeline still advances cleanly).
// returns whether `lanes` were modified. never allocates, locks or waits.
bool EqualizerRun(const void *owner, double rate, float *const *lanes, uint32_t channels, uint32_t frames, bool silent);
// a buffer it wanted but the in-place path couldn't read: its format, its size, or its channels.
void EqualizerCountRefused(void);

/* === Diagnostics (any thread) === */

typedef struct {
    uint64_t run, otherRate, refused, passedOver, cleared, limited;
    double trim;
    uint64_t acceptedGeneration;
    uint64_t appliedGeneration;
    bool transitionComplete;
    EqualizerProtectionState protectionState;
    double loudnessMatchDB;
    bool loudnessMatchLocked;
    EqualizerLoudnessMatchState loudnessMatchState;
    double loudnessMatchProgressSeconds;
    double loudnessMatchResidualDB;
    bool abReferenceActive;
} EqualizerStats;

EqualizerStats EqualizerReadStats(void);

/* === EeveeEqualizer.m === */

// the music's output now plays at `rate` (SpeedPitchEngine.m). main thread.
void EeveeEqualizerFollowOutput(double rate);

#endif
