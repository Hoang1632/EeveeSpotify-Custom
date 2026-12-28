// speed and pitch done to Spotify's sound (SpeedPitch/README.md).
// main thread only, except the log sink.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Transaction state for speed/pitch parameter application. UI must never display a failed value as applied.
typedef NS_ENUM(NSInteger, EeveeSpeedPitchApplyState) {
    EeveeSpeedPitchApplyStateApplied = 0,   // Confirmed applied to AudioUnit (or normal 1x / 0 st bypass)
    EeveeSpeedPitchApplyStatePending,       // Valid request waiting for Spotify output / AudioUnit creation
    EeveeSpeedPitchApplyStateFailed,        // AudioUnit returned non-zero OSStatus; rolled back to last applied value
};

// hooks Spotify's audio output and player. call once at launch, before Spotify sets up its audio: a connection
// it made earlier is only taken over when it makes one again. `log` gets the engine's lines, on any thread but
// the render thread. NO when Spotify's output could not be reached at all.
BOOL EeveeSpeedPitchInstall(BOOL pitchFollowsSpeed, void (^log)(NSString *message));

// speed needs Spotify's mixer fed through the engine, which happens once Spotify connects its output.
BOOL EeveeSpeedPitchSpeedAvailable(void);
BOOL EeveeSpeedPitchPitchAvailable(void);

// 1 is normal (0.25...4). Returns confirmed applied speed (never a failed value).
// EeveeSpeedPitchSetSpeed returns noErr on apply/pending, or the system OSStatus on failure (with rollback).
double EeveeSpeedPitchSpeed(void);
OSStatus EeveeSpeedPitchSetSpeed(double speed);

// semitones up or down (-24...24, exact fractional cent precision). Returns confirmed applied semitones.
// EeveeSpeedPitchSetSemitones returns noErr on apply/pending, or the system OSStatus on failure (with rollback).
float EeveeSpeedPitchSemitones(void);
OSStatus EeveeSpeedPitchSetSemitones(float semitones);

// speed by resampling (faster and higher, like a record) instead of independent time stretch.
BOOL EeveeSpeedPitchPitchFollowsSpeed(void);
OSStatus EeveeSpeedPitchSetPitchFollowsSpeed(BOOL follows);

// Transaction state, last AudioUnit OSStatus (noErr when clean), and monotonic output/route generation.
EeveeSpeedPitchApplyState EeveeSpeedPitchState(void);
OSStatus EeveeSpeedPitchLastError(void);
uint64_t EeveeSpeedPitchOutputGeneration(void);

NS_ASSUME_NONNULL_END
