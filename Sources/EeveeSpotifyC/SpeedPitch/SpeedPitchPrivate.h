// what the speed & pitch files share. Swift only sees include/EeveeSpeedPitch.h.
#import <Foundation/Foundation.h>
#import "../include/EeveeSpeedPitch.h"

// the debug log, through the sink EeveeSpeedPitchInstall takes. never on the render thread.
void EeveeSpeedPitchLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
#define SPLog EeveeSpeedPitchLog

#pragma mark - SpeedPitchEngine.m

// whether Spotify's output can be reached; `canSpeed` whether its mixer's connection can be taken too.
BOOL SpeedPitchEngineInstall(BOOL follows, BOOL *canSpeed);
// whether the music's output is fed through the engine, so speed works.
BOOL SpeedPitchEngineTapped(void);
// any thread: confirmed applied speed (never a rejected/failed value).
float SpeedPitchEngineSpeed(void);
// seconds of song the mixer has handed over with sound (exact integer-frame sample-rate epoch clock, zero drift),
// and seconds since it last did (INFINITY before). any thread.
double SpeedPitchEnginePlayedSeconds(void);
double SpeedPitchEngineSecondsSincePlayed(void);
// bumps resetGeneration immediately (muting stale audio on render thread) and schedules off-render AudioUnitReset.
// also signals EqualizerNotifyDiscontinuity() so seek/skip starts clean across the whole chain. any thread.
void SpeedPitchEngineResetUnit(void);

// main thread from here on.
// Returns noErr when applied or cleanly pending before output starts; returns OSStatus and rolls back on failure.
OSStatus SpeedPitchEngineSetSpeed(float speed);
float SpeedPitchEngineSemitones(void);
OSStatus SpeedPitchEngineSetSemitones(float semitones);
BOOL SpeedPitchEngineFollows(void);
OSStatus SpeedPitchEngineSetFollows(BOOL follows);
EeveeSpeedPitchApplyState SpeedPitchEngineApplyState(void);
OSStatus SpeedPitchEngineLastError(void);
uint64_t SpeedPitchEngineOutputGeneration(void);

#pragma mark - MixerLimit.m

// once at launch: whether the core's limit can follow the speed.
BOOL SpeedPitchMixerLimitInstall(void);
void SpeedPitchMixerLimitSetSpeed(float speed);   // main thread

#pragma mark - SpeedPitchClock.x

// whether Spotify's clock can follow the speed; speed stays off without it.
BOOL SpeedPitchClockInstall(void);
// main thread, before the engine's speed changes, and on rollback if SpeedPitchEngineSetSpeed fails.
void SpeedPitchClockSpeedWillChange(float from, float to);
void SpeedPitchClockRevert(float confirmedSpeed);
