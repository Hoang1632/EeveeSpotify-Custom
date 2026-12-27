// the equalizer's core (README.md): the filters designed from the sliders and the headphone correction on the
// main thread, and run on the render thread. plain ISO C11, so it can be compiled and verified off the phone.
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
// - Contract A (True Bypass): flat == true && !limit -> 0 added latency, bit-exact pass-through in steady state.
// - Contract B (Latency-Aligned Engine): active EQ/preamp/correction -> fixed latency D = detector align + lookahead,
//   limiter at end of chain protects steady state and internal transitions without changing latency.
typedef struct {
    EqualizerBiquad sections[kEqualizerSections];  // the bands, then the correction's filters, then pass-throughs
    int count;                  // sections in use
    double rate;
    double preampDB;            // static gain staging before EQ (AutoEq preamp + manual preamp), clamped [-24, +6]
    double peak;                // dB, at least 0: highest combined gain (preamp + sections), limiter trim floor
    bool limit;                 // Protected mode: final 4x+parabolic True-Peak Limiter active
    bool flat;                  // every slider 0, no correction, and preampDB == 0
    uint64_t generation;        // monotonic design generation
    uint64_t resetGeneration;   // monotonic discontinuity generation (seek/skip/route reset; never fade old audio)
} EqualizerDesign;

#pragma mark - the config side, one thread (the main one)

// Legacy wrapper (preampDB = 0).
void EqualizerDesignFor(double rate, const double gains[kEqualizerBands], const EqualizerFilter *correction, int correctionCount,
                        EqualizerDesign *design);
// Full design with static preamp staging (AutoEq preamp + manual preamp).
void EqualizerDesignForPreamp(double rate, const double gains[kEqualizerBands], double preampDB,
                              const EqualizerFilter *correction, int correctionCount, EqualizerDesign *design);
// the response in dB at `frequency` of `count` sections from `first`, without preamp or turn-down.
double EqualizerResponse(const EqualizerDesign *design, int first, int count, double frequency);
// hands a design to the render thread via lock-free triple buffer. returns its assigned monotonic generation.
uint64_t EqualizerPublish(const EqualizerDesign *design);
// bumps discontinuity generation so the render thread drops stale audio instead of crossfading across a seek/skip.
void EqualizerNotifyDiscontinuity(void);
// latest design generation actually adopted by the render thread.
uint64_t EqualizerAppliedGeneration(void);
// total latency in samples of Contract B at `rate` (detector alignment + look-ahead), 0 if rate <= 0.
uint32_t EqualizerActiveLatencyFrames(double rate);

#pragma mark - the render thread

// atomic check whether EqualizerRun needs to run (either a fresh design awaits or engine is not idle).
bool EqualizerWanted(void);
// `lanes` through the published design, if it was made for `rate`. `owner` is the stream: another one starts
// the filters empty. `silent` is a buffer of silence (lanes may be NULL). returns whether lanes changed.
// never allocates, locks or waits.
bool EqualizerRun(const void *owner, double rate, float *const *lanes, uint32_t channels, uint32_t frames, bool silent);
// a buffer it wanted but the in-place path couldn't read: its format, its size, or its channels.
void EqualizerCountRefused(void);

#pragma mark - for the log, any thread

typedef struct {
    uint64_t run, otherRate, refused, passedOver, cleared, limited;
    double trim;
    uint64_t appliedGeneration;
} EqualizerStats;

EqualizerStats EqualizerReadStats(void);

#pragma mark - EeveeEqualizer.m

// the music's output now plays at `rate` (SpeedPitchEngine.m). main thread.
void EeveeEqualizerFollowOutput(double rate);

#endif
