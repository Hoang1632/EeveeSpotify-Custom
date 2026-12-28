// a 15 band equalizer on Spotify's sound, after speed and pitch, with a headphone correction under it
// (Equalizer/README.md). main thread only.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

enum { EeveeEqualizerBandCount = 15, EeveeEqualizerMaxCorrection = 16 };

// a correction filter's kind, as AutoEq's parametric files name them: PK, LSC and HSC.
typedef NS_ENUM(NSInteger, EeveeEqualizerFilter) {
    EeveeEqualizerFilterPeak,
    EeveeEqualizerFilterLowShelf,
    EeveeEqualizerFilterHighShelf,
};

// Truthful real-time protection status of the render engine's most recent buffer.
typedef NS_ENUM(NSInteger, EeveeEqualizerProtectionState) {
    EeveeEqualizerProtectionBypass = 0,
    EeveeEqualizerProtectionTransitioningDry,
    EeveeEqualizerProtectionTransitioningProtected,
    EeveeEqualizerProtectionProtected,
    EeveeEqualizerProtectionUnprotected,
    EeveeEqualizerProtectionRouteMismatch,
    EeveeEqualizerProtectionContentionMuted,
};

// Truthful status of the optional 3.0s ITU-R BS.1770-4 K-weighted loudness matcher.
typedef NS_ENUM(NSInteger, EeveeEqualizerLoudnessMatchState) {
    EeveeEqualizerLoudnessMatchStateOff = 0,
    EeveeEqualizerLoudnessMatchStateMeasuring,
    EeveeEqualizerLoudnessMatchStateLocked,
    EeveeEqualizerLoudnessMatchStateLimited,
};

// where the equalizer's log lines go, set once at launch; any thread but the render thread calls it.
void EeveeEqualizerSetLog(void (^log)(NSString *message));

// a band's centre in Hz, lowest first.
double EeveeEqualizerFrequency(NSInteger band);

// Current negotiated hardware sample rate in Hz (0 until Spotify's audio output starts).
double EeveeEqualizerSampleRate(void);

// Latest design generation accepted into targetDesign by the render thread (may still be transitioning).
uint64_t EeveeEqualizerAcceptedGeneration(void);

// Latest design generation fully reached in steady state by the render thread (monotonic, never rolls back).
uint64_t EeveeEqualizerAppliedGeneration(void);

// YES iff no fresh design awaits, no transition/invalidation is in progress, and applied == accepted.
BOOL EeveeEqualizerIsTransitionComplete(void);

// Truthful protection state of the render engine's most recent buffer.
EeveeEqualizerProtectionState EeveeEqualizerCurrentProtectionState(void);

// YES iff latency-aligned A/B is auditioning Original Reference A inside Contract B.
BOOL EeveeEqualizerIsABReferenceActive(void);

// YES iff the optional 3.0s K-weighted loudness matcher has achieved a verified linear match (state == Locked).
BOOL EeveeEqualizerIsLoudnessMatchLocked(void);

// Truthful 4-state loudness match status (Off / Measuring / Locked / Limited).
EeveeEqualizerLoudnessMatchState EeveeEqualizerCurrentLoudnessMatchState(void);

// Valid gated calibration progress in seconds (0.0 .. 3.0 s).
double EeveeEqualizerLoudnessMatchProgressSeconds(void);

// Measured post-limiter latency-aligned residual (LUFS_B - LUFS_A_dry) in dB after settling.
double EeveeEqualizerLoudnessMatchResidualDB(void);

// Currently applied K-weighted loudness match gain in dB (0.0 when off).
double EeveeEqualizerLoudnessMatchGainDB(void);

// Signal a seek/skip/route discontinuity so the render thread drops stale audio rather than fading across it.
void EeveeEqualizerNotifyDiscontinuity(void);

// on, the sound goes through `gains` (EeveeEqualizerBandCount in dB, +-12), static `preampDB` (-12..+6, combined
// with correction preamp), and the headphone correction; off, returns to Contract A True Bypass (0 latency).
// With `preventClipping`, a final Hybrid True-Peak Limiter protects the output. Returns published generation.
uint64_t EeveeEqualizerSet(BOOL on, const double *gains, double preampDB, BOOL preventClipping);

// Configure latency-aligned A/B auditioning (`abReference` auditions Original Reference A inside Contract B;
// `loudnessMatch` enables optional 3.0s K-weighted locked loudness matching, OFF by default). Returns published generation.
uint64_t EeveeEqualizerSetAB(BOOL abReference, BOOL loudnessMatch);

// the headphone correction under the bands, `count` filters (0 for none; past EeveeEqualizerMaxCorrection the rest
// are left out), each a kind, a frequency in Hz, a gain in dB and a Q, plus `preampDB` parsed from AutoEq (0 if none).
// Returns published generation.
uint64_t EeveeEqualizerSetCorrection(const EeveeEqualizerFilter *kinds, const double *frequencies, const double *gains, const double *qs,
                                     NSInteger count, double preampDB);

// what `gains`, `preampDB` and the correction do at the negotiated sample rate (or 48 kHz preview if output has not
// started yet; `*outSampleRate` receives the negotiated rate in Hz or 0 when previewing at 48 kHz): `count` points
// from 20 Hz up to min(20 kHz, 0.49 * rate) into `frequencies`, the bands' response into `decibels`, the
// correction's into `correction`, and the combined static response (preamp + bands + correction) into `total`.
// Returns the highest combined static boost in dB (>= 0).
double EeveeEqualizerCurve(const double *gains, double preampDB, NSInteger count, double *frequencies,
                           double *decibels, double *correction, double *total, double * _Nullable outSampleRate);

NS_ASSUME_NONNULL_END
