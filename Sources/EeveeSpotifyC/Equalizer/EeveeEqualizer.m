// what Swift calls (include/EeveeEqualizer.h). the sliders, preamp and correction are kept here and designed again
// for the music's output rate whenever any of them changes, then handed to the render thread (Equalizer.m).
#import "EeveeEqualizer.h"
#import "../Shared/LogSink.h"
#import "Equalizer.h"
#import <math.h>

_Static_assert(EeveeEqualizerBandCount == kEqualizerBands && EeveeEqualizerMaxCorrection == kEqualizerMaxCorrection
               && (int)EeveeEqualizerFilterHighShelf == (int)EqualizerHighShelf
               && (int)EeveeEqualizerProtectionContentionMuted == (int)EqualizerProtectionContentionMuted
               && (int)EeveeEqualizerLoudnessMatchStateLimited == (int)EqualizerLoudnessMatchLimited, "one size");

static const double kReportAfter = 3.0;

static BOOL sg_on, sg_set, sg_preventClipping = YES;
static BOOL sg_abReference = NO, sg_loudnessMatch = NO;
static double sg_gains[kEqualizerBands];
static double sg_manualPreamp;
static double sg_correctionPreamp;
static EqualizerFilter sg_correction[kEqualizerMaxCorrection];
static int sg_correctionCount;
static double sg_rate;          // 0 until the music's output starts
static double sg_peak;          // dB, highest static combined point of last published design
static uint64_t sg_lastPublishedGen;

void EeveeEqualizerSetLog(void (^log)(NSString *message)) {
    EeveeLogSinkSet(EeveeLogEqualizer, log);
}

static void EQLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

static void EQLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    EeveeLogSinkWrite(EeveeLogEqualizer, format, args);
    va_end(args);
}

static double totalPreampDB(double manualPreamp) {
    double corr = sg_correctionCount > 0 ? sg_correctionPreamp : 0.0;
    double sum = manualPreamp + corr;
    return isfinite(sum) ? fmax(kEqualizerPreampMin, fmin(kEqualizerPreampMax, sum)) : 0.0;
}

static NSString *protectionStateName(EqualizerProtectionState state) {
    switch (state) {
        case EqualizerProtectionBypass: return @"bypass";
        case EqualizerProtectionTransitioningDry: return @"transitioning-dry";
        case EqualizerProtectionTransitioningProtected: return @"transitioning-protected";
        case EqualizerProtectionProtected: return @"protected";
        case EqualizerProtectionUnprotected: return @"unprotected";
        case EqualizerProtectionRouteMismatch: return @"route-mismatch-muted";
        case EqualizerProtectionContentionMuted: return @"contention-muted";
    }
    return @"unknown";
}

static NSString *matchStateName(EqualizerLoudnessMatchState state) {
    switch (state) {
        case EqualizerLoudnessMatchOff: return @"off";
        case EqualizerLoudnessMatchMeasuring: return @"measuring";
        case EqualizerLoudnessMatchLocked: return @"locked";
        case EqualizerLoudnessMatchLimited: return @"limited";
    }
    return @"unknown";
}

static void report(void) {
    static EqualizerStats last;
    EqualizerStats now = EqualizerReadStats();
    NSMutableArray<NSString *> *bands = [NSMutableArray arrayWithCapacity:kEqualizerBands];
    for (int i = 0; i < kEqualizerBands; i++) [bands addObject:[NSString stringWithFormat:@"%+g", sg_gains[i]]];
    NSString *rate = sg_rate > 0 ? [NSString stringWithFormat:@"at %.0f Hz", sg_rate] : @"waiting for Spotify's output";
    double preamp = sg_on ? totalPreampDB(sg_manualPreamp) : 0.0;
    NSString *level = sg_rate <= 0          ? (sg_preventClipping ? @"true-peak limiter on" : @"clip prevention off")
                      : sg_preventClipping ? [NSString stringWithFormat:@"true-peak limiter on, preamp %+.1f dB, peaks at +%.2f dB, trim %.2f dB",
                                              preamp, sg_peak, now.trim]
                                           : [NSString stringWithFormat:@"clip prevention off, preamp %+.1f dB, peaks at +%.2f dB", preamp, sg_peak];
    EQLog(@"%@ %@, bands %@, correction %d filters (auto preamp %+.1f dB), %@; A/B=%@ match=%@ (%+.2f dB, %@, %.1fs, res %+.2f dB); state %@ (%@), gen %llu/%llu/%llu; since the last report %llu buffers run, "
          @"%llu limited, %llu for another rate, %llu refused, %llu passed over, %llu cleared after a fault",
          sg_on ? @"on" : @"off", rate, [bands componentsJoinedByString:@" "], sg_correctionCount,
          sg_correctionCount > 0 ? sg_correctionPreamp : 0.0, level,
          now.abReferenceActive ? @"A(ref)" : @"B(eq)",
          sg_loudnessMatch ? @"on" : @"off", now.loudnessMatchDB, matchStateName(now.loudnessMatchState),
          now.loudnessMatchProgressSeconds, now.loudnessMatchResidualDB,
          protectionStateName(now.protectionState), now.transitionComplete ? @"steady" : @"transitioning",
          (unsigned long long)now.appliedGeneration, (unsigned long long)now.acceptedGeneration, (unsigned long long)sg_lastPublishedGen,
          now.run - last.run, now.limited - last.limited, now.otherRate - last.otherRate, now.refused - last.refused,
          now.passedOver - last.passedOver, now.cleared - last.cleared);
    last = now;
}

static void scheduleReport(void) {
    static NSUInteger generation;
    NSUInteger mine = ++generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kReportAfter * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (mine == generation) report();
    });
}

static uint64_t publish(void) {
    scheduleReport();
    if (sg_rate <= 0) return sg_lastPublishedGen;
    static const double flat[kEqualizerBands];
    EqualizerDesign design;
    double preamp = sg_on ? totalPreampDB(sg_manualPreamp) : 0.0;
    EqualizerDesignForPreamp(sg_rate, sg_on ? sg_gains : flat, preamp, sg_correction, sg_on ? sg_correctionCount : 0, &design);
    sg_peak = design.peak;
    design.limit = sg_on && sg_preventClipping && !design.flat;
    design.abReference = sg_on && sg_abReference && !design.flat;
    design.loudnessMatch = sg_on && sg_loudnessMatch && !design.flat;
    sg_lastPublishedGen = EqualizerPublish(&design);
    return sg_lastPublishedGen;
}

double EeveeEqualizerFrequency(NSInteger band) {
    return band >= 0 && band < kEqualizerBands ? kEqualizerFrequencies[band] : 0.0;
}

double EeveeEqualizerSampleRate(void) {
    return sg_rate;
}

uint64_t EeveeEqualizerAcceptedGeneration(void) {
    return EqualizerAcceptedGeneration();
}

uint64_t EeveeEqualizerAppliedGeneration(void) {
    return EqualizerAppliedGeneration();
}

BOOL EeveeEqualizerIsTransitionComplete(void) {
    return EqualizerIsTransitionComplete();
}

EeveeEqualizerProtectionState EeveeEqualizerCurrentProtectionState(void) {
    return (EeveeEqualizerProtectionState)EqualizerCurrentProtectionState();
}

BOOL EeveeEqualizerIsABReferenceActive(void) {
    return EqualizerIsABReferenceActive();
}

BOOL EeveeEqualizerIsLoudnessMatchLocked(void) {
    return EqualizerIsLoudnessMatchLocked();
}

EeveeEqualizerLoudnessMatchState EeveeEqualizerCurrentLoudnessMatchState(void) {
    return (EeveeEqualizerLoudnessMatchState)EqualizerCurrentLoudnessMatchState();
}

double EeveeEqualizerLoudnessMatchProgressSeconds(void) {
    return EqualizerLoudnessMatchProgressSeconds();
}

double EeveeEqualizerLoudnessMatchResidualDB(void) {
    return EqualizerLoudnessMatchResidualDB();
}

double EeveeEqualizerLoudnessMatchGainDB(void) {
    return EqualizerLoudnessMatchGainDB();
}

void EeveeEqualizerNotifyDiscontinuity(void) {
    EqualizerNotifyDiscontinuity();
}

uint64_t EeveeEqualizerSet(BOOL on, const double *gains, double preampDB, BOOL preventClipping) {
    double next[kEqualizerBands];
    for (int i = 0; i < kEqualizerBands; i++) {
        next[i] = isfinite(gains[i]) ? fmax(-kEqualizerGainLimit, fmin(kEqualizerGainLimit, gains[i])) : 0.0;
    }
    double nextPreamp = isfinite(preampDB) ? fmax(-12.0, fmin(6.0, preampDB)) : 0.0;
    preventClipping = !!preventClipping;
    if (sg_set && on == sg_on && preventClipping == sg_preventClipping && nextPreamp == sg_manualPreamp
        && memcmp(next, sg_gains, sizeof next) == 0) {
        return sg_lastPublishedGen;
    }
    if (!sg_set || on != sg_on) EQLog(@"%@", on ? @"on" : @"off");
    if (sg_set ? preventClipping != sg_preventClipping : !preventClipping) {
        EQLog(@"clip prevention %@", preventClipping ? @"on" : @"off");
    }
    sg_set = YES;
    sg_on = on;
    if (!on) sg_abReference = NO;
    sg_manualPreamp = nextPreamp;
    sg_preventClipping = preventClipping;
    memcpy(sg_gains, next, sizeof next);
    return publish();
}

uint64_t EeveeEqualizerSetAB(BOOL abReference, BOOL loudnessMatch) {
    abReference = !!abReference;
    loudnessMatch = !!loudnessMatch;
    if (abReference == sg_abReference && loudnessMatch == sg_loudnessMatch) {
        return sg_lastPublishedGen;
    }
    sg_abReference = abReference;
    sg_loudnessMatch = loudnessMatch;
    return publish();
}

uint64_t EeveeEqualizerSetCorrection(const EeveeEqualizerFilter *kinds, const double *frequencies, const double *gains, const double *qs,
                                     NSInteger count, double preampDB) {
    EqualizerFilter next[kEqualizerMaxCorrection] = {0};
    int filters = (int)MAX(0, MIN(count, kEqualizerMaxCorrection));
    for (int i = 0; i < filters; i++) {
        EqualizerFilterType type = (kinds[i] >= EeveeEqualizerFilterPeak && kinds[i] <= EeveeEqualizerFilterHighShelf)
                                       ? (EqualizerFilterType)kinds[i]
                                       : EqualizerPeak;
        next[i] = (EqualizerFilter){type, frequencies[i], gains[i], qs[i]};
    }
    double nextPreamp = (filters > 0 && isfinite(preampDB)) ? fmax(-30.0, fmin(12.0, preampDB)) : 0.0;
    BOOL same = filters == sg_correctionCount && nextPreamp == sg_correctionPreamp;
    for (int i = 0; same && i < filters; i++) {
        same = next[i].type == sg_correction[i].type && next[i].frequency == sg_correction[i].frequency
               && next[i].gain == sg_correction[i].gain && next[i].q == sg_correction[i].q;
    }
    if (same) return sg_lastPublishedGen;
    memcpy(sg_correction, next, sizeof next);
    sg_correctionCount = filters;
    sg_correctionPreamp = nextPreamp;
    return publish();
}

void EeveeEqualizerFollowOutput(double rate) {
    if (rate <= 0 || rate == sg_rate) return;
    EQLog(@"the music's output plays at %.0f Hz%@", rate, sg_rate > 0 ? [NSString stringWithFormat:@", was %.0f Hz", sg_rate] : @"");
    sg_rate = rate;
    publish();
}

double EeveeEqualizerCurve(const double *gains, double preampDB, NSInteger count, double *frequencies,
                           double *decibels, double *correction, double *total, double * _Nullable outSampleRate) {
    if (outSampleRate) *outSampleRate = sg_rate;
    double rate = sg_rate > 0 ? sg_rate : 48000.0;
    double combinedPreamp = totalPreampDB(isfinite(preampDB) ? fmax(-12.0, fmin(6.0, preampDB)) : 0.0);
    EqualizerDesign design;
    EqualizerDesignForPreamp(rate, gains, combinedPreamp, sg_correction, sg_correctionCount, &design);

    // Never plot past Nyquist (cap at min(20 kHz, 0.49 * rate)).
    double maxFreq = fmin(20000.0, 0.49 * rate);
    double ratio = maxFreq / 20.0;
    for (NSInteger n = 0; n < count; n++) {
        double f = count > 1 ? 20.0 * pow(ratio, (double)n / (double)(count - 1)) : 1000.0;
        frequencies[n] = f;
        double bandDB = EqualizerResponse(&design, 0, kEqualizerBands, f);
        double corrDB = EqualizerResponse(&design, kEqualizerBands, design.count - kEqualizerBands, f);
        decibels[n] = bandDB;
        correction[n] = corrDB;
        total[n] = combinedPreamp + bandDB + corrDB;
    }
    return design.peak;
}
