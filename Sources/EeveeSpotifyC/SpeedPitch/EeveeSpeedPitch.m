// the calls Swift makes (include/EeveeSpeedPitch.h). SpeedPitchEngine.m changes the sound and
// SpeedPitchClock.x keeps Spotify's progress bar in step with it.
#import "EeveeSpeedPitch.h"
#import "../Shared/LogSink.h"
#import "SpeedPitchPrivate.h"
#import <AudioToolbox/AudioToolbox.h>
#import <math.h>

static BOOL sg_reachable, sg_clockHooked;

void EeveeSpeedPitchLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    EeveeLogSinkWrite(EeveeLogSpeedPitch, format, args);
    va_end(args);
}

BOOL EeveeSpeedPitchInstall(BOOL pitchFollowsSpeed, void (^log)(NSString *message)) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        EeveeLogSinkSet(EeveeLogSpeedPitch, log);
        BOOL canSpeed = NO;
        sg_reachable = SpeedPitchEngineInstall(pitchFollowsSpeed, &canSpeed);
        sg_clockHooked = SpeedPitchClockInstall();
        SPLog(@"installed: output %@, speed %@", sg_reachable ? @"reached" : @"not reached",
              canSpeed && sg_clockHooked ? @"possible once Spotify connects its output" : @"off");
    });
    return sg_reachable;
}

BOOL EeveeSpeedPitchSpeedAvailable(void) {
    return sg_clockHooked && SpeedPitchEngineTapped();
}

BOOL EeveeSpeedPitchPitchAvailable(void) {
    return sg_reachable || SpeedPitchEngineTapped();
}

double EeveeSpeedPitchSpeed(void) {
    return SpeedPitchEngineSpeed();
}

OSStatus EeveeSpeedPitchSetSpeed(double speed) {
    if (!isfinite(speed)) return kAudioUnitErr_InvalidParameter;
    float next = (float)fmax(0.25, fmin(speed, 4.0));
    // a speed set before the engine lost Spotify's output waits for it to come back; 1x can always be put back.
    if (!EeveeSpeedPitchSpeedAvailable() && next != 1.0f) return kAudioUnitErr_Uninitialized;
    float prev = SpeedPitchEngineSpeed();
    SpeedPitchClockSpeedWillChange(prev, next);
    OSStatus status = SpeedPitchEngineSetSpeed(next);
    if (status != noErr) {
        // Roll back clock announcement to confirmed applied speed so progress bar never diverges.
        SpeedPitchClockRevert(SpeedPitchEngineSpeed());
    }
    return status;
}

float EeveeSpeedPitchSemitones(void) {
    return SpeedPitchEngineSemitones();
}

OSStatus EeveeSpeedPitchSetSemitones(float semitones) {
    if (!isfinite(semitones)) return kAudioUnitErr_InvalidParameter;
    if (!EeveeSpeedPitchPitchAvailable()) return kAudioUnitErr_Uninitialized;
    return SpeedPitchEngineSetSemitones(fmaxf(-24.0f, fminf(semitones, 24.0f)));
}

BOOL EeveeSpeedPitchPitchFollowsSpeed(void) {
    return SpeedPitchEngineFollows();
}

OSStatus EeveeSpeedPitchSetPitchFollowsSpeed(BOOL follows) {
    return SpeedPitchEngineSetFollows(follows);
}

EeveeSpeedPitchApplyState EeveeSpeedPitchState(void) {
    return SpeedPitchEngineApplyState();
}

OSStatus EeveeSpeedPitchLastError(void) {
    return SpeedPitchEngineLastError();
}

uint64_t EeveeSpeedPitchOutputGeneration(void) {
    return SpeedPitchEngineOutputGeneration();
}
