// Spotify's audio output, taken over for speed, pitch and the equalizer (README.md). feed() and rendered() run
// on render threads and never wait; Output records change under sg_outputsLock, and a change waits for a
// render in progress to end.
#import <AudioToolbox/AudioToolbox.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import <stdatomic.h>
#import "../Equalizer/Equalizer.h"
#import "Rebind.h"
#import "SpeedPitchPrivate.h"
#import "TimePitch.h"

// the unit stays in this long after speed and pitch are back to normal: taking it out skips its 93 ms delay.
static const double kOffAfter = 1.5;
// an output silent this long hands the unit to one with sound, checked every kCheckEvery while two run.
static const double kSilentFor = 1, kCheckEvery = 0.5;

enum { kMaxOutputs = 8, kUnitCacheSlots = 4 };

#pragma mark - state

static float sg_requestedSpeed = 1.0f, sg_appliedSpeed = 1.0f;       // main thread
static float sg_requestedSemitones = 0.0f, sg_appliedSemitones = 0.0f; // main thread
static _Atomic float sg_anySpeed = 1.0f;                             // confirmed applied speed for any thread
static atomic_bool sg_follows;                                       // pitch follows speed
static _Atomic NSInteger sg_applyState = EeveeSpeedPitchApplyStateApplied;
static _Atomic OSStatus sg_lastError = noErr;
static atomic_uint_fast64_t sg_outputGen = 0;
static atomic_uint_fast64_t sg_resetReqGen = 0;
static atomic_uint_fast64_t sg_resetAckGen = 0;

typedef struct {
    EeveeTimePitch *unit;
    BOOL pull;
    double rate;
    UInt32 channels;
    UInt32 formatFlags;
    uint64_t lastUsed;
} CachedUnit;

static CachedUnit sg_unitCache[kUnitCacheSlots];
static uint64_t sg_cacheClock;

typedef struct {
    _Atomic double rate;
    atomic_uint flags, channels, bytes;
} Format;

// one of Spotify's RemoteIO units: it keeps a chain per sample rate, and two can run at once. slots are
// reused, never freed, since a render thread may hold one.
typedef struct {
    _Atomic(AudioUnit) unit;
    // the mixer Spotify connected; `taken` while feed() stands in for it, pulling `chunk` frames at most.
    _Atomic(AudioUnit) source;
    UInt32 sourceBus;
    atomic_bool taken;
    atomic_uint chunk;
    Float64 sourceTime;                      // its render thread only
    Format client, hardware;                 // what feed() fills, and what render notifies get
    atomic_bool running, busy;
    atomic_uint_fast64_t loudAt;             // host time of its last buffer with sound
    uint64_t order, eventAt;                 // when Spotify last started or connected it (sg_outputsLock)
    BOOL listened;
} Output;

static Output sg_outputs[kMaxOutputs];
static _Atomic(Output *) sg_music;           // the music's output, which carries the unit (see choose())
static pthread_mutex_t sg_outputsLock = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;
static dispatch_queue_t sg_outputsQueue;
static BOOL sg_reachable;                    // Spotify's AudioOutputUnitStart could be rebound or hooked

// the unit in use and whether the render thread runs it: in the music's chain (pull), else in place (pitch only).
static _Atomic(EeveeTimePitch *) sg_pull, sg_inPlace;
static atomic_bool sg_engaged;
static pthread_mutex_t sg_buildLock = PTHREAD_MUTEX_INITIALIZER;

static double sg_secondsPerTick;
// hooked inline (the jailbreak's way in), every caller comes through, and only Spotify's are handled.
static BOOL sg_inline;
// a macro, not a function: __builtin_return_address(0) has to be the hook's own.
#define NOT_SPOTIFY (sg_inline && !EeveeCalledFromSpotify(__builtin_return_address(0)))
static OSStatus (*sg_setProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);

static Output *music(void) {
    return atomic_load(&sg_music);
}

// exact integer-frame sample-rate epoch clock (C11-strict wait-free render writer, lock-free seqlock reader, zero truncation drift);
// SpeedPitchClock.x counts with PlayedSeconds and tells from SecondsSincePlayed whether the music plays here.
static atomic_uint_fast64_t sg_clockSeq = 0;
static _Atomic double sg_epochBaseSeconds = 0.0;
static _Atomic double sg_epochRate = 0.0;
static atomic_uint_fast64_t sg_epochFrames = 0;
static _Atomic uint64_t sg_playedAt;

static void advancePlayedClock(UInt32 count, double rate) {
    if (rate <= 0 || count == 0) return;
    uint64_t seq = atomic_load_explicit(&sg_clockSeq, memory_order_relaxed);
    atomic_store_explicit(&sg_clockSeq, seq + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    double prevRate = atomic_load_explicit(&sg_epochRate, memory_order_relaxed);
    uint64_t frames = atomic_load_explicit(&sg_epochFrames, memory_order_relaxed);
    if (prevRate != rate) {
        if (prevRate > 0.0 && frames > 0) {
            double base = atomic_load_explicit(&sg_epochBaseSeconds, memory_order_relaxed);
            atomic_store_explicit(&sg_epochBaseSeconds, base + (double)frames / prevRate, memory_order_relaxed);
        }
        atomic_store_explicit(&sg_epochRate, rate, memory_order_relaxed);
        frames = 0;
    }
    atomic_store_explicit(&sg_epochFrames, frames + count, memory_order_relaxed);
    atomic_store_explicit(&sg_clockSeq, seq + 2, memory_order_release);
    atomic_store_explicit(&sg_playedAt, mach_absolute_time(), memory_order_relaxed);
}

// whether the music's output is fed through feed().
static BOOL tapped(void) {
    Output *output = music();
    return output && atomic_load(&output->taken);
}

static double rateOf(Format *format) {
    return atomic_load_explicit(&format->rate, memory_order_relaxed);
}

static double seconds(uint64_t ticks) {
    return ticks * sg_secondsPerTick;
}

#pragma mark - the render thread: the chain

static void silence(AudioBufferList *data) {
    for (UInt32 b = 0; b < data->mNumberBuffers; b++) if (data->mBuffers[b].mData) memset(data->mBuffers[b].mData, 0, data->mBuffers[b].mDataByteSize);
}

// the mixer's next `frames` frames, in chunks of its largest slice at most, on a sample time of the output's
// own: an AU renders a time it has seen from cache.
static OSStatus pullSource(Output *output, AudioUnit source, const AudioTimeStamp *outputTime, UInt32 frames, AudioBufferList *data) {
    enum { kMaxBuffers = 8 };
    UInt32 chunk = atomic_load_explicit(&output->chunk, memory_order_relaxed);
    if (data->mNumberBuffers > kMaxBuffers) chunk = frames;
    for (UInt32 b = 0; b < data->mNumberBuffers; b++) if (!data->mBuffers[b].mData) chunk = frames;
    UInt32 bytesPerFrame[kMaxBuffers];
    for (UInt32 b = 0; b < data->mNumberBuffers && b < kMaxBuffers; b++) bytesPerFrame[b] = data->mBuffers[b].mDataByteSize / frames;

    for (UInt32 done = 0; done < frames;) {
        UInt32 count = MIN(chunk, frames - done);
        struct { AudioBufferList list; AudioBuffer more[kMaxBuffers - 1]; } part;
        AudioBufferList *target = data;
        if (count != frames) {
            part.list.mNumberBuffers = data->mNumberBuffers;
            for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
                part.list.mBuffers[b] = (AudioBuffer){data->mBuffers[b].mNumberChannels, count * bytesPerFrame[b],
                                                      (char *)data->mBuffers[b].mData + done * bytesPerFrame[b]};
            }
            target = &part.list;
        }
        AudioTimeStamp time = outputTime ? *outputTime : (AudioTimeStamp){0};
        time.mSampleTime = output->sourceTime;
        time.mFlags |= kAudioTimeStampSampleTimeValid;
        AudioUnitRenderActionFlags flags = 0;
        OSStatus status = AudioUnitRender(source, &flags, &time, output->sourceBus, count, target);
        output->sourceTime += count;
        if (status != noErr) return status;
        // a buffer marked silent may still hold what was in it before; nothing after this reads the mark.
        if (flags & kAudioUnitRenderAction_OutputIsSilence) {
            silence(target);
        } else if (output == music()) {
            advancePlayedClock(count, rateOf(&output->client));
        }
        done += count;
    }
    return noErr;
}

// whether the time-pitch unit pulled the mixer during the render under way. the music's render thread only.
static bool sg_unitPulled;

// the time-pitch unit's input. it renders only on the music's output, and a change of music takes the unit out
// first (disengage), so the music here is the output rendering it.
static OSStatus pullForUnit(void *context, UInt32 frames, AudioBufferList *data) {
    sg_unitPulled = true;
    Output *output = music();
    AudioUnit source = output ? atomic_load(&output->source) : NULL;
    if (!source) {
        silence(data);
        return noErr;
    }
    return pullSource(output, source, NULL, frames, data);
}

static BOOL fitsUnit(const AudioBufferList *data, UInt32 frames, EeveeTimePitch *unit) {
    if (data->mNumberBuffers != EeveeTimePitchChannels(unit) || frames > kEeveeTimePitchMaxFrames) return NO;
    for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
        if (!data->mBuffers[b].mData || data->mBuffers[b].mDataByteSize < frames * sizeof(float)) return NO;
    }
    return YES;
}

// a RemoteIO unit's input, in place of Spotify's connection from its mixer. `refCon` is its Output.
static OSStatus feed(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp, UInt32 bus,
                     UInt32 frames, AudioBufferList *data) {
    Output *output = refCon;
    atomic_store_explicit(&output->busy, true, memory_order_seq_cst);
    AudioUnit source = atomic_load(&output->source);
    OSStatus status = noErr;
    if (!source) {
        silence(data);
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
    } else if (output != music()) {
        // another chain plays as Spotify made it.
        status = pullSource(output, source, timestamp, frames, data);
    } else if (atomic_load_explicit(&sg_resetReqGen, memory_order_acquire) != atomic_load_explicit(&sg_resetAckGen, memory_order_acquire)) {
        // Seek/skip reset in flight off render thread: mute immediately so stale pre-seek audio never leaks out.
        silence(data);
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
        status = noErr;
    } else {
        EeveeTimePitch *unit = atomic_load_explicit(&sg_pull, memory_order_acquire);
        // a unit made for another rate or format passes the sound as it is, until the control thread prepares one.
        BOOL tried = atomic_load_explicit(&sg_engaged, memory_order_seq_cst) && unit && !EeveeTimePitchIsFailed(unit)
                     && fitsUnit(data, frames, unit) && EeveeTimePitchSampleRate(unit) == rateOf(&output->client);
        sg_unitPulled = false;
        status = tried ? EeveeTimePitchRender(unit, frames, data) : -1;
        if (status != noErr && tried && sg_unitPulled) {
            // the failed render took the mixer's sound already; a second pull would skip it.
            silence(data);
            *flags |= kAudioUnitRenderAction_OutputIsSilence;
            status = noErr;
        } else if (status != noErr) {
            status = pullSource(output, source, timestamp, frames, data);
        }
    }
    atomic_store_explicit(&output->busy, false, memory_order_release);
    return status;
}

#pragma mark - the render thread: in place

static float sg_scratch[kEeveeTimePitchMaxChannels][kEeveeTimePitchMaxFrames];

static inline float readSample(const void *data, UInt32 index, UInt32 bytes, BOOL isFloat, UInt32 fraction) {
    if (bytes == 4) {
        if (isFloat) return ((const float *)data)[index];
        int32_t value = ((const int32_t *)data)[index];
        return fraction ? (float)((double)value / (double)(1u << fraction)) : (float)(value / 2147483648.0);
    }
    return ((const int16_t *)data)[index] / 32768.0f;
}

// readSample's scale back, rounded, so a sample nothing changed comes back exact.
static inline void writeSample(void *data, UInt32 index, float value, UInt32 bytes, BOOL isFloat, UInt32 fraction) {
    if (bytes == 4 && isFloat) {
        ((float *)data)[index] = value;
        return;
    }
    if (bytes == 4) {
        double scale = fraction ? (double)(1u << fraction) : 2147483648.0;
        ((int32_t *)data)[index] = (int32_t)llrint(fmax(-2147483648.0, fmin(value * scale, 2147483647.0)));
    } else {
        ((int16_t *)data)[index] = (int16_t)lrintf(fmaxf(-32768, fminf(value * 32768, 32767)));
    }
}

// the music's finished buffer, in the hardware's format, through the time-pitch unit when it shifts the pitch
// here (`unit`, NULL when not) and then the equalizer: the buffers themselves when they are float split, else
// read into float lanes and written back.
static void processInPlace(Output *output, EeveeTimePitch *unit, AudioUnitRenderActionFlags *flags, UInt32 frames, AudioBufferList *data) {
    Format *hardware = &output->hardware;
    UInt32 formatFlags = atomic_load_explicit(&hardware->flags, memory_order_relaxed);
    UInt32 bytes = atomic_load_explicit(&hardware->bytes, memory_order_relaxed);
    UInt32 channels = atomic_load_explicit(&hardware->channels, memory_order_relaxed);
    BOOL isFloat = (formatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL split = (formatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 fraction = (formatFlags & kLinearPCMFormatFlagsSampleFractionMask) >> kLinearPCMFormatFlagsSampleFractionShift;
    BOOL fits = frames <= kEeveeTimePitchMaxFrames && (bytes == 2 || bytes == 4) && channels >= 1 && channels <= kEeveeTimePitchMaxChannels
                && (split ? data->mNumberBuffers == channels : data->mNumberBuffers == 1 && data->mBuffers[0].mNumberChannels == channels);
    for (UInt32 b = 0; fits && b < data->mNumberBuffers; b++) {
        fits = data->mBuffers[b].mData && data->mBuffers[b].mDataByteSize >= frames * bytes * (split ? 1 : channels);
    }
    if (!fits) {
        // counted for the equalizer's log; the speed & pitch log has the hardware's format to tell why.
        EqualizerCountRefused();
        return;
    }
    if (unit && EeveeTimePitchChannels(unit) != channels) unit = NULL;
    double rate = rateOf(hardware);
    // silence still goes through the unit, so the sound it holds plays out rather than coming back later.
    BOOL silent = (*flags & kAudioUnitRenderAction_OutputIsSilence) != 0;
    if (silent && !unit) {
        EqualizerRun(output, rate, NULL, channels, frames, true);
        return;
    }

    float *lanes[kEeveeTimePitchMaxChannels];
    BOOL direct = split && isFloat && bytes == 4 && !silent;
    for (UInt32 c = 0; c < channels; c++) {
        if (direct) {
            lanes[c] = data->mBuffers[c].mData;
            continue;
        }
        lanes[c] = sg_scratch[c];
        const void *source = data->mBuffers[split ? c : 0].mData;
        for (UInt32 i = 0; i < frames; i++) {
            lanes[c][i] = silent ? 0 : readSample(source, split ? i : i * channels + c, bytes, isFloat, fraction);
        }
    }
    BOOL shifted = unit && EeveeTimePitchProcess(unit, lanes, frames);
    BOOL equalized = EqualizerRun(output, rate, lanes, channels, frames, silent && !shifted);
    if ((!shifted && !equalized) || direct) return;
    for (UInt32 c = 0; c < channels; c++) {
        void *target = data->mBuffers[split ? c : 0].mData;
        for (UInt32 i = 0; i < frames; i++) writeSample(target, split ? i : i * channels + c, lanes[c][i], bytes, isFloat, fraction);
    }
    *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
}

// whether a buffer in `format` holds sound: float over -80 dB, so a mixer's noise floor is not taken for
// music, and in any other format anything but zeros.
static BOOL hasSound(Format *format, AudioUnitRenderActionFlags flags, const AudioBufferList *data) {
    if (flags & kAudioUnitRenderAction_OutputIsSilence) return NO;
    BOOL floats = (atomic_load_explicit(&format->flags, memory_order_relaxed) & kAudioFormatFlagIsFloat)
                  && atomic_load_explicit(&format->bytes, memory_order_relaxed) == 4;
    for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
        const uint32_t *words = data->mBuffers[b].mData;
        UInt32 count = words ? data->mBuffers[b].mDataByteSize / sizeof *words : 0;
        for (UInt32 i = 0; i < count; i++) {
            if (floats ? fabsf(((const float *)words)[i]) > 1e-4f : words[i] != 0) return YES;
        }
    }
    return NO;
}

// on every started output, `refCon` its Output: notes when it has sound, and on the music's shifts the pitch
// when feed() doesn't feed it, and runs the equalizer.
static OSStatus rendered(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp, UInt32 bus,
                         UInt32 frames, AudioBufferList *data) {
    if (!(*flags & kAudioUnitRenderAction_PostRender) || bus != 0 || !data || !data->mNumberBuffers || !frames) return noErr;
    Output *output = refCon;
    if (hasSound(&output->hardware, *flags, data)) atomic_store_explicit(&output->loudAt, mach_absolute_time(), memory_order_relaxed);
    if (output != music()) return noErr;
    atomic_store_explicit(&output->busy, true, memory_order_seq_cst);
    EeveeTimePitch *unit = NULL;
    BOOL resetPending = atomic_load_explicit(&sg_resetReqGen, memory_order_acquire) != atomic_load_explicit(&sg_resetAckGen, memory_order_acquire);
    if (!resetPending && !atomic_load(&output->taken) && atomic_load_explicit(&sg_engaged, memory_order_seq_cst)) {
        unit = atomic_load_explicit(&sg_inPlace, memory_order_acquire);
        if (unit && (EeveeTimePitchIsFailed(unit) || EeveeTimePitchSampleRate(unit) != rateOf(&output->hardware))) unit = NULL;
    }
    // checked again now that busy is set: reselect() only waits for outputs that are busy, so the music may have
    // moved since the check above.
    if (output == music() && (unit || EqualizerWanted())) processInPlace(output, unit, flags, frames, data);
    atomic_store_explicit(&output->busy, false, memory_order_release);
    return noErr;
}

#pragma mark - the outputs (sg_outputsLock)

static BOOL isRemoteIO(AudioUnit unit) {
    AudioComponentDescription description = {0};
    if (!unit || AudioComponentGetDescription(AudioComponentInstanceGetComponent(unit), &description) != noErr) return NO;
    return description.componentType == kAudioUnitType_Output && description.componentSubType == kAudioUnitSubType_RemoteIO;
}

static Output *outputOf(AudioUnit unit) {
    for (int i = 0; unit && i < kMaxOutputs; i++) if (atomic_load(&sg_outputs[i].unit) == unit) return &sg_outputs[i];
    return NULL;
}

static Output *outputFor(AudioUnit unit) {
    Output *output = outputOf(unit);
    for (int i = 0; !output && i < kMaxOutputs; i++) {
        if (atomic_load(&sg_outputs[i].unit)) continue;
        output = &sg_outputs[i];
        atomic_store(&output->source, NULL);
        atomic_store(&output->taken, false);
        atomic_store(&output->running, false);
        atomic_store(&output->chunk, 1024);
        atomic_store(&output->loudAt, 0);
        output->sourceTime = 0;
        output->order = output->eventAt = 0;
        output->listened = NO;
        atomic_store(&output->unit, unit);
    }
    if (!output) {
        static int logged;
        if (logged++ < 3) SPLog(@"audio: more than %d outputs at once, %p is left as Spotify made it", kMaxOutputs, unit);
    }
    return output;
}

// waits for the output's render in progress, if any, to end. returns YES iff confirmed idle.
static BOOL waitFor(Output *output) {
    for (int i = 0; i < 400 && atomic_load_explicit(&output->busy, memory_order_seq_cst); i++) usleep(250);
    return !atomic_load_explicit(&output->busy, memory_order_seq_cst);
}

// stops the render threads using the unit, and returns YES iff every output is confirmed not busy.
// Dekker seq_cst fence with feed()/rendered() guarantees no render thread can enter the unit after YES.
static BOOL disengage(void) {
    atomic_store_explicit(&sg_engaged, false, memory_order_seq_cst);
    BOOL allIdle = YES;
    for (int i = 0; i < kMaxOutputs; i++) {
        if (!waitFor(&sg_outputs[i])) allIdle = NO;
    }
    return allIdle;
}

static void readScope(AudioUnit unit, AudioUnitScope scope, Format *into, AudioStreamBasicDescription *format) {
    UInt32 size = sizeof *format;
    OSStatus status = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0, format, &size);
    if (status != noErr || format->mFormatID != kAudioFormatLinearPCM || format->mSampleRate <= 0) {
        *format = (AudioStreamBasicDescription){0};
    }
    atomic_store(&into->rate, format->mSampleRate);
    atomic_store(&into->flags, format->mFormatFlags);
    atomic_store(&into->channels, format->mChannelsPerFrame);
    atomic_store(&into->bytes, format->mBitsPerChannel / 8);
}

static NSString *formatText(const AudioStreamBasicDescription *format) {
    if (format->mFormatID != kAudioFormatLinearPCM) return @"not linear PCM";
    return [NSString stringWithFormat:@"%.0f Hz, %u ch, %u-bit %@%@", format->mSampleRate, (unsigned)format->mChannelsPerFrame,
            (unsigned)format->mBitsPerChannel, (format->mFormatFlags & kAudioFormatFlagIsFloat) ? @"float" : @"integer",
            (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? @" split" : @" interleaved"];
}

// why feed() can't stand in for the connection to the client format `client`, nil when it can.
static NSString *refusal(Output *output, const AudioStreamBasicDescription *client) {
    BOOL canonical = client->mFormatID == kAudioFormatLinearPCM && (client->mFormatFlags & kAudioFormatFlagIsFloat)
                     && (client->mFormatFlags & kAudioFormatFlagIsNonInterleaved) && client->mBitsPerChannel == 32
                     && client->mChannelsPerFrame >= 1 && client->mChannelsPerFrame <= kEeveeTimePitchMaxChannels;
    if (!canonical) return [NSString stringWithFormat:@"Spotify's side is %@, not float split 1 or 2 ch", formatText(client)];
    AudioStreamBasicDescription mixer = {0};
    UInt32 size = sizeof mixer;
    AudioUnit source = atomic_load(&output->source);
    if (AudioUnitGetProperty(source, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, output->sourceBus, &mixer, &size) != noErr) return nil;
    UInt32 layout = kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved;
    if (mixer.mSampleRate != client->mSampleRate || (mixer.mFormatFlags & layout) != (client->mFormatFlags & layout)
        || mixer.mChannelsPerFrame != client->mChannelsPerFrame || mixer.mBitsPerChannel != client->mBitsPerChannel) {
        return [NSString stringWithFormat:@"its mixer gives %@ for %@", formatText(&mixer), formatText(client)];
    }
    return nil;
}

// reads the formats and puts in feed() or Spotify's own connection, as they allow: why it's Spotify's, or nil.
static NSString *settle(Output *output, AudioStreamBasicDescription *client, AudioStreamBasicDescription *hardware) {
    AudioUnit unit = atomic_load(&output->unit);
    readScope(unit, kAudioUnitScope_Input, &output->client, client);
    readScope(unit, kAudioUnitScope_Output, &output->hardware, hardware);
    AudioUnit source = atomic_load(&output->source);
    if (!source) return @"not connected";
    UInt32 slice = 0, size = sizeof slice;
    if (AudioUnitGetProperty(source, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &slice, &size) == noErr && slice >= 256) {
        atomic_store(&output->chunk, slice);
    }
    NSString *why = refusal(output, client);
    BOOL take = !why;
    if (take == atomic_load(&output->taken)) return why;
    OSStatus status;
    if (take) {
        AURenderCallbackStruct callback = {feed, output};
        status = sg_setProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof callback);
    } else {
        // its sound passes as Spotify made it; feed()'s render in progress, if any, ends first.
        AudioUnitConnection connection = {source, output->sourceBus, 0};
        status = sg_setProperty(unit, kAudioUnitProperty_MakeConnection, kAudioUnitScope_Input, 0, &connection, sizeof connection);
        waitFor(output);
    }
    if (status == noErr) atomic_store(&output->taken, take);
    SPLog(@"audio: output %p %@ (status %d)%@", unit, take ? @"fed through the engine's callback" : @"given Spotify's own connection back",
          (int)status, why ? [@": " stringByAppendingString:why] : @"");
    return atomic_load(&output->taken) ? nil : why ?: @"the callback could not be set";
}

static void markEvent(Output *output) {
    static uint64_t order;
    output->order = ++order;
    output->eventAt = mach_absolute_time();
}

static NSString *describe(Output *output) {
    if (!output) return @"none";
    return [NSString stringWithFormat:@"%p (%.0f Hz)", atomic_load(&output->unit), rateOf(&output->client)];
}

static void applyToFormat(void);

// the output to carry the unit, Spotify's newest of the best kind: running, connected and with sound, then
// running and connected, then running, then connected but not started.
static Output *choose(void) {
    uint64_t now = mach_absolute_time();
    Output *best = NULL;
    int bestRank = -1;
    for (int i = 0; i < kMaxOutputs; i++) {
        Output *output = &sg_outputs[i];
        if (!atomic_load(&output->unit)) continue;
        BOOL connected = atomic_load(&output->source) != NULL, running = atomic_load(&output->running);
        if (!running && !connected) continue;
        // loudAt can be stamped after `now` was read: that is sound just now, not a difference to wrap around.
        uint64_t last = MAX(atomic_load(&output->loudAt), output->eventAt);
        BOOL sounds = last >= now || seconds(now - last) < kSilentFor;
        int rank = running * 4 + connected * 2 + (running && connected && sounds);
        if (rank > bestRank || (rank == bestRank && output->order > best->order)) {
            best = output;
            bestRank = rank;
        }
    }
    return best;
}

// hands the unit to choose()'s output; applied again when it moved, or `always`.
static void reselect(BOOL always, NSString *why) {
    Output *previous = music(), *next = choose();
    if (next != previous) {
        disengage();
        EqualizerNotifyDiscontinuity();
        atomic_fetch_add_explicit(&sg_outputGen, 1, memory_order_acq_rel);
        // the newest now, so it keeps the unit through a tie with the one it took it from.
        if (next) markEvent(next);
        atomic_store(&sg_music, next);
        SPLog(@"audio: the unit moves from %@ to %@%@", describe(previous), describe(next), why ? [@", " stringByAppendingString:why] : @"");
    }
    if (next != previous || always) applyToFormat();
}

static void checkSilence(void) {
    pthread_mutex_lock(&sg_outputsLock);
    int running = 0;
    for (int i = 0; i < kMaxOutputs; i++) running += atomic_load(&sg_outputs[i].unit) && atomic_load(&sg_outputs[i].running);
    if (running > 1) reselect(NO, [NSString stringWithFormat:@"its output silent for %.0f s while another has sound", kSilentFor]);
    pthread_mutex_unlock(&sg_outputsLock);
}

static void formatChanged(void *refCon, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element) {
    if (property != kAudioUnitProperty_StreamFormat || element != 0) return;
    if (scope != kAudioUnitScope_Input && scope != kAudioUnitScope_Output) return;
    // not from inside the unit's own listener: settling may set its connection.
    Output *output = refCon;
    dispatch_async(sg_outputsQueue, ^{
        pthread_mutex_lock(&sg_outputsLock);
        if (atomic_load(&output->unit) == unit) {
            AudioStreamBasicDescription client, hardware;
            settle(output, &client, &hardware);
            SPLog(@"audio: output %p's format changed: Spotify's side %@, the hardware's %@", unit, formatText(&client), formatText(&hardware));
            reselect(output == music(), nil);
        }
        pthread_mutex_unlock(&sg_outputsLock);
    });
}

#pragma mark - Spotify's audio thread

// a format or slice set on a mixer feeding an output settles that output again.
static void sourceChanged(AudioUnit unit) {
    pthread_mutex_lock(&sg_outputsLock);
    for (int i = 0; i < kMaxOutputs; i++) {
        Output *output = &sg_outputs[i];
        AudioUnit outputUnit = atomic_load(&output->unit);
        if (!outputUnit || atomic_load(&output->source) != unit) continue;
        dispatch_async(sg_outputsQueue, ^{
            pthread_mutex_lock(&sg_outputsLock);
            AudioStreamBasicDescription client, hardware;
            if (atomic_load(&output->unit) == outputUnit && atomic_load(&output->source) == unit) {
                settle(output, &client, &hardware);
                if (output == music()) applyToFormat();
            }
            pthread_mutex_unlock(&sg_outputsLock);
        });
    }
    pthread_mutex_unlock(&sg_outputsLock);
}

static OSStatus setProperty(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element,
                            const void *data, UInt32 size) {
    if (NOT_SPOTIFY) return sg_setProperty(unit, property, scope, element, data, size);
    if (property != kAudioUnitProperty_MakeConnection || scope != kAudioUnitScope_Input || element != 0 || !data
        || size < sizeof(AudioUnitConnection) || !isRemoteIO(unit)) {
        OSStatus status = sg_setProperty(unit, property, scope, element, data, size);
        if (status == noErr && (property == kAudioUnitProperty_StreamFormat || property == kAudioUnitProperty_MaximumFramesPerSlice)) sourceChanged(unit);
        return status;
    }
    const AudioUnitConnection *connection = data;
    pthread_mutex_lock(&sg_outputsLock);
    Output *output = outputFor(unit);
    if (!output) {
        pthread_mutex_unlock(&sg_outputsLock);
        return sg_setProperty(unit, property, scope, element, data, size);
    }
    if (!connection->sourceAudioUnit) {
        BOOL wasTaken = atomic_exchange(&output->taken, false);
        atomic_store(&output->source, NULL);
        waitFor(output);
        if (wasTaken) {
            AURenderCallbackStruct none = {0};
            sg_setProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &none, sizeof none);
        }
        SPLog(@"audio: Spotify disconnected output %p", unit);
        OSStatus status = sg_setProperty(unit, property, scope, element, data, size);
        reselect(NO, @"its output disconnected");
        pthread_mutex_unlock(&sg_outputsLock);
        return status;
    }
    // a new mixer: the old one's render, if any, ends first, and the new one's time starts at 0.
    atomic_store(&output->taken, false);
    atomic_store(&output->source, NULL);
    waitFor(output);
    output->sourceBus = connection->sourceOutputNumber;
    output->sourceTime = 0;
    atomic_store(&output->source, connection->sourceAudioUnit);
    markEvent(output);
    AudioStreamBasicDescription client, hardware;
    // Spotify's own connection is only made when feed() can't stand in for it.
    NSString *why = settle(output, &client, &hardware);
    OSStatus status = why ? sg_setProperty(unit, property, scope, element, data, size) : noErr;
    SPLog(@"audio: Spotify connects mixer %p (bus %u) to output %p, %@%@", connection->sourceAudioUnit, (unsigned)connection->sourceOutputNumber,
          unit, formatText(&client), why ? [@"; its own connection kept: " stringByAppendingString:why] : @"; fed through the engine's callback");
    reselect(NO, @"Spotify connected it last");
    pthread_mutex_unlock(&sg_outputsLock);
    return status;
}

static OSStatus (*sg_startOutput)(AudioUnit unit);

// runs checkSilence() while two outputs run. under sg_outputsLock.
static void updateChecking(void) {
    static dispatch_source_t timer;   // kept for good: a source must not be released while suspended
    static BOOL checking;
    if (!timer) {
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sg_outputsQueue);
        dispatch_source_set_event_handler(timer, ^{ checkSilence(); });
    }
    int running = 0;
    for (int i = 0; i < kMaxOutputs; i++) running += atomic_load(&sg_outputs[i].unit) && atomic_load(&sg_outputs[i].running);
    if ((running > 1) == checking) return;
    checking = running > 1;
    if (!checking) {
        dispatch_suspend(timer);
        return;
    }
    uint64_t every = (uint64_t)(kCheckEvery * NSEC_PER_SEC);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)every), every, NSEC_PER_SEC / 10);
    dispatch_resume(timer);
}

static OSStatus startOutput(AudioUnit unit) {
    if (NOT_SPOTIFY || !isRemoteIO(unit)) return sg_startOutput(unit);
    pthread_mutex_lock(&sg_outputsLock);
    Output *output = outputFor(unit);
    if (output) {
        AudioStreamBasicDescription client, hardware;
        NSString *why = settle(output, &client, &hardware);
        markEvent(output);
        atomic_store(&output->running, true);
        updateChecking();
        if (!output->listened) {
            output->listened = YES;
            AudioUnitAddRenderNotify(unit, rendered, output);
            AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, formatChanged, output);
        }
        // every start of the music's output applies again, so what the unit held from before the pause starts over.
        reselect(music() == output, @"Spotify started it last");
        AudioUnit source = atomic_load(&output->source);
        SPLog(@"audio: output %p started: Spotify's side %@, the hardware's %@, %@; the unit is on %@", unit, formatText(&client),
              formatText(&hardware), !source ? @"fed by Spotify itself" : why ? [NSString stringWithFormat:@"mixer %p through Spotify's connection (%@)", source, why]
              : [NSString stringWithFormat:@"mixer %p through the engine's callback", source], music() == output ? @"this one" : describe(music()));
    }
    pthread_mutex_unlock(&sg_outputsLock);
    return sg_startOutput(unit);
}

static OSStatus (*sg_stopOutput)(AudioUnit unit);

static OSStatus stopOutput(AudioUnit unit) {
    OSStatus status = sg_stopOutput(unit);
    if (NOT_SPOTIFY) return status;
    pthread_mutex_lock(&sg_outputsLock);
    Output *output = outputOf(unit);
    if (output && atomic_exchange(&output->running, false)) {
        updateChecking();
        reselect(NO, @"its output stopped");
        SPLog(@"audio: output %p stopped (Spotify's side %.0f Hz); the unit is on %@", unit, rateOf(&output->client), describe(music()));
    }
    pthread_mutex_unlock(&sg_outputsLock);
    return status;
}

static OSStatus (*sg_dispose)(AudioComponentInstance unit);

// outputs fed by the unit lose it, and its own output is forgotten, before it goes.
static OSStatus disposeUnit(AudioComponentInstance unit) {
    if (NOT_SPOTIFY) return sg_dispose(unit);
    pthread_mutex_lock(&sg_outputsLock);
    BOOL changed = NO;
    for (int i = 0; i < kMaxOutputs; i++) {
        Output *output = &sg_outputs[i];
        AudioUnit outputUnit = atomic_load(&output->unit);
        if (!outputUnit) continue;
        if (outputUnit == unit) {
            if (output == music()) disengage();
            atomic_store(&output->running, false);
            atomic_store(&output->source, NULL);
            waitFor(output);
            atomic_store(&output->unit, NULL);
            SPLog(@"audio: output %p disposed (Spotify's side %.0f Hz)", unit, rateOf(&output->client));
            changed = YES;
        } else if (atomic_load(&output->source) == unit) {
            atomic_store(&output->source, NULL);
            waitFor(output);
            SPLog(@"audio: mixer %p disposed, output %p plays silence until Spotify connects another", unit, outputUnit);
            changed = YES;
        }
    }
    if (changed) {
        updateChecking();
        reselect(NO, @"a unit disposed");
    }
    // under the lock, so its slot is not used again while its last render may still be running.
    OSStatus status = sg_dispose(unit);
    pthread_mutex_unlock(&sg_outputsLock);
    return status;
}

#pragma mark - engaging the unit

// Multi-key 4-slot AudioUnit cache keyed by (pull, rate, channels, formatFlags) with safe off-render LRU disposal.
// Never disposes any unit unless disengage() confirms ALL outputs are idle and no active atomic slot points to it.
// Sets *outError = noErr when no active compatible output exists yet (Pending), or a non-zero OSStatus on real failure.
static EeveeTimePitch *unitForFormat(OSStatus *outError) {
    if (outError) *outError = noErr;
    Output *output = music();
    if (!output) return NULL;
    BOOL pull = atomic_load(&output->taken);
    Format *format = pull ? &output->client : &output->hardware;
    double rate = rateOf(format);
    UInt32 channels = atomic_load(&format->channels);
    UInt32 formatFlags = atomic_load(&format->flags);
    if (rate <= 0 || channels < 1 || channels > kEeveeTimePitchMaxChannels) return NULL;
    _Atomic(EeveeTimePitch *) *slot = pull ? &sg_pull : &sg_inPlace;
    pthread_mutex_lock(&sg_buildLock);
    EeveeTimePitch *cur = atomic_load_explicit(slot, memory_order_acquire);
    if (cur && !EeveeTimePitchIsFailed(cur) && EeveeTimePitchSampleRate(cur) == rate
        && EeveeTimePitchChannels(cur) == channels && EeveeTimePitchFormatFlags(cur) == formatFlags) {
        for (int i = 0; i < kUnitCacheSlots; i++) {
            if (sg_unitCache[i].unit == cur) {
                sg_unitCache[i].lastUsed = ++sg_cacheClock;
                break;
            }
        }
        pthread_mutex_unlock(&sg_buildLock);
        return cur;
    }

    // Look for an existing healthy cached unit for (pull, rate, channels, formatFlags) before allocating.
    int hit = -1;
    for (int i = 0; i < kUnitCacheSlots; i++) {
        CachedUnit *e = &sg_unitCache[i];
        if (e->unit && !EeveeTimePitchIsFailed(e->unit) && e->pull == pull && e->rate == rate
            && e->channels == channels && e->formatFlags == formatFlags) {
            hit = i;
            break;
        }
    }

    if (!disengage()) {
        SPLog(@"audio: render callback did not quiesce before unit switch; deferring safely");
        if (outError) *outError = kAudioUnitErr_CannotDoInCurrentContext;
        pthread_mutex_unlock(&sg_buildLock);
        return NULL;
    }

    EeveeTimePitch *unit = NULL;
    if (hit >= 0) {
        unit = sg_unitCache[hit].unit;
        sg_unitCache[hit].lastUsed = ++sg_cacheClock;
    } else {
        unit = EeveeTimePitchCreate(rate, channels, formatFlags, pull ? pullForUnit : NULL, NULL);
        if (!unit) {
            if (outError) *outError = kAudioUnitErr_FailedInitialization;
        } else {
            // Find an empty slot, else any failed slot, else LRU evictable slot not referenced by the OTHER active slot.
            EeveeTimePitch *otherActive = atomic_load_explicit(pull ? &sg_inPlace : &sg_pull, memory_order_acquire);
            int targetIdx = -1;
            for (int i = 0; i < kUnitCacheSlots; i++) {
                if (!sg_unitCache[i].unit) { targetIdx = i; break; }
            }
            if (targetIdx < 0) {
                for (int i = 0; i < kUnitCacheSlots; i++) {
                    if (sg_unitCache[i].unit != otherActive && EeveeTimePitchIsFailed(sg_unitCache[i].unit)) {
                        targetIdx = i;
                        break;
                    }
                }
            }
            if (targetIdx < 0) {
                uint64_t oldest = UINT64_MAX;
                for (int i = 0; i < kUnitCacheSlots; i++) {
                    if (sg_unitCache[i].unit == otherActive) continue;
                    if (sg_unitCache[i].lastUsed < oldest) {
                        oldest = sg_unitCache[i].lastUsed;
                        targetIdx = i;
                    }
                }
            }
            if (targetIdx >= 0) {
                EeveeTimePitch *evicted = sg_unitCache[targetIdx].unit;
                // Clear *slot BEFORE disposing evicted so no atomic slot ever points to freed memory.
                if (evicted && evicted == cur) atomic_store_explicit(slot, NULL, memory_order_release);
                if (evicted) EeveeTimePitchDispose(evicted);
                sg_unitCache[targetIdx] = (CachedUnit){unit, pull, rate, channels, formatFlags, ++sg_cacheClock};
            }
        }
    }

    if (unit) {
        // Sync switched/new unit to confirmed applied values first; apply() then executes the requested transaction.
        EeveeTimePitchSetFollows(unit, atomic_load(&sg_follows));
        OSStatus sr = EeveeTimePitchSetRate(unit, pull ? sg_appliedSpeed : 1.0f);
        OSStatus sp = EeveeTimePitchSetSemitones(unit, sg_appliedSemitones);
        OSStatus sres = EeveeTimePitchReset(unit);
        OSStatus st = (sr != noErr) ? sr : ((sp != noErr) ? sp : sres);
        if (st != noErr) {
            if (outError) *outError = st;
            SPLog(@"audio: parameter sync failed on unit setup (OSStatus %d)", (int)st);
            atomic_store_explicit(slot, NULL, memory_order_release);
            pthread_mutex_unlock(&sg_buildLock);
            return NULL;
        }
    }
    atomic_store_explicit(slot, unit, memory_order_release);
    if (hit < 0) {
        EeveeTimePitchStats stats = unit ? EeveeTimePitchReadStats(unit) : (EeveeTimePitchStats){0};
        SPLog(@"%@ %@ for %.0f Hz, %u ch (flags 0x%x)%@%@", unit ? @"a unit" : @"no unit", pull ? @"in the chain" : @"in place",
              rate, (unsigned)channels, (unsigned)formatFlags,
              unit && pull && !EeveeTimePitchCanResample(unit) ? @", without Varispeed: pitch can't follow speed" : @"",
              unit ? [NSString stringWithFormat:@" [peakLock=%@, overlap=%@]",
                      stats.peakLockingKnown ? [NSString stringWithFormat:@"%.0f", stats.peakLocking] : @"n/a",
                      stats.overlapKnown ? [NSString stringWithFormat:@"%.1f", stats.overlap] : @"n/a"] : @"");
    }
    // Caller apply() owns re-engaging after requested parameters are applied cleanly.
    pthread_mutex_unlock(&sg_buildLock);
    return unit;
}

static void report(void) {
    EeveeTimePitch *unit = atomic_load_explicit(tapped() ? &sg_pull : &sg_inPlace, memory_order_acquire);
    if (!unit) return;
    EeveeTimePitchStats stats = EeveeTimePitchReadStats(unit);
    SPLog(@"%.2fx, %+.2f st, %u underruns, %u failures, largest pull %u, %.1f s of input [peakLock=%@, overlap=%@]",
          sg_appliedSpeed, sg_appliedSemitones, stats.underruns, stats.failures, stats.largestPull, stats.consumed,
          stats.peakLockingKnown ? [NSString stringWithFormat:@"%.0f", stats.peakLocking] : @"n/a",
          stats.overlapKnown ? [NSString stringWithFormat:@"%.1f", stats.overlap] : @"n/a");
}

// moves the unit, reset, between stretching and resampling when the settings now call for the other.
static OSStatus switchIfAsked(EeveeTimePitch *unit) {
    if (!atomic_load_explicit(&sg_engaged, memory_order_acquire) || !EeveeTimePitchSwitchPending(unit)) return noErr;
    if (!disengage()) return kAudioUnitErr_CannotDoInCurrentContext;
    OSStatus status = EeveeTimePitchReset(unit);
    if (status == noErr) atomic_store_explicit(&sg_engaged, true, memory_order_seq_cst);
    return status;
}

// Reconciles engine/UI/clock truth whenever a parameter apply or unit reset fails.
static OSStatus handleApplyFailure(EeveeTimePitch *unit, OSStatus err) {
    if (unit && EeveeTimePitchIsFailed(unit)) {
        // Double failure poisoned the AudioUnit; render thread bypasses failed units, so reflect true 1x / 0 st bypass.
        atomic_store_explicit(&sg_engaged, false, memory_order_seq_cst);
        sg_requestedSpeed = 1.0f;
        sg_appliedSpeed = 1.0f;
        sg_requestedSemitones = 0.0f;
        sg_appliedSemitones = 0.0f;
        atomic_store_explicit(&sg_anySpeed, 1.0f, memory_order_release);
        SpeedPitchMixerLimitSetSpeed(1.0f);
        SpeedPitchClockRevert(1.0f);
    } else {
        sg_requestedSpeed = sg_appliedSpeed;
        sg_requestedSemitones = sg_appliedSemitones;
        if (unit && (sg_appliedSpeed != 1.0f || sg_appliedSemitones != 0.0f)
            && !atomic_load_explicit(&sg_engaged, memory_order_acquire)) {
            atomic_store_explicit(&sg_engaged, true, memory_order_seq_cst);
        }
    }
    atomic_store_explicit(&sg_applyState, EeveeSpeedPitchApplyStateFailed, memory_order_release);
    atomic_store_explicit(&sg_lastError, err, memory_order_release);
    return err;
}

// puts the unit in or takes it out for the requested speed and pitch; returns OSStatus and rolls back on error.
static OSStatus apply(void) {
    float attemptedSpeed = sg_requestedSpeed;
    float attemptedSemi = sg_requestedSemitones;
    BOOL normal = attemptedSpeed == 1.0f && attemptedSemi == 0.0f;
    static NSUInteger change;
    NSUInteger thisChange = ++change;
    if (normal) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kOffAfter * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (thisChange != change || sg_appliedSpeed != 1.0f || sg_appliedSemitones != 0.0f || !atomic_load(&sg_engaged)) return;
            report();
            disengage();
        });
    }
    OSStatus unitErr = noErr;
    EeveeTimePitch *unit = unitForFormat(&unitErr);
    if (!unit) {
        if (unitErr != noErr) {
            // Active compatible output exists, but AudioUnit creation/quiesce/sync failed: never pretend applied.
            SPLog(@"AudioUnit unavailable for %.2fx / %+.2f st (OSStatus %d), kept %.2fx / %+.2f st",
                  attemptedSpeed, attemptedSemi, (int)unitErr, sg_appliedSpeed, sg_appliedSemitones);
            return handleApplyFailure(NULL, unitErr);
        }
        static int logged;
        if (!normal && logged++ < 3) SPLog(@"Spotify's output has not started, or is in a format the unit does not take; pending until output starts");
        if (normal) {
            sg_appliedSpeed = 1.0f;
            sg_appliedSemitones = 0.0f;
            atomic_store_explicit(&sg_anySpeed, 1.0f, memory_order_release);
            atomic_store_explicit(&sg_applyState, EeveeSpeedPitchApplyStateApplied, memory_order_release);
        } else {
            // Keep sg_applied* at last confirmed hardware values while waiting for Spotify output to start.
            atomic_store_explicit(&sg_applyState, EeveeSpeedPitchApplyStatePending, memory_order_release);
        }
        atomic_store_explicit(&sg_lastError, noErr, memory_order_release);
        return noErr;
    }

    float prevRate = EeveeTimePitchAppliedRate(unit);
    float prevSemi = EeveeTimePitchAppliedSemitones(unit);
    OSStatus sr = EeveeTimePitchSetRate(unit, tapped() ? attemptedSpeed : 1.0f);
    if (sr != noErr) {
        SPLog(@"AudioUnit rejected rate %.2fx (OSStatus %d), rolled back to %.2fx", attemptedSpeed, (int)sr, sg_appliedSpeed);
        return handleApplyFailure(unit, sr);
    }
    OSStatus sp = EeveeTimePitchSetSemitones(unit, attemptedSemi);
    if (sp != noErr) {
        // Roll back rate if it changed in this transaction so applied state remains consistent.
        EeveeTimePitchSetRate(unit, prevRate);
        SPLog(@"AudioUnit rejected pitch %+.2f st (OSStatus %d), rolled back to %+.2f st", attemptedSemi, (int)sp, sg_appliedSemitones);
        return handleApplyFailure(unit, sp);
    }

    if (!normal && !atomic_load_explicit(&sg_engaged, memory_order_acquire)) {
        if (!disengage()) {
            EeveeTimePitchSetRate(unit, prevRate);
            EeveeTimePitchSetSemitones(unit, prevSemi);
            return handleApplyFailure(unit, kAudioUnitErr_CannotDoInCurrentContext);
        }
        OSStatus sres = EeveeTimePitchReset(unit);
        if (sres != noErr) {
            return handleApplyFailure(unit, sres);
        }
        atomic_store_explicit(&sg_engaged, true, memory_order_seq_cst);
    }
    OSStatus sw = switchIfAsked(unit);
    if (sw != noErr) {
        EeveeTimePitchSetRate(unit, prevRate);
        EeveeTimePitchSetSemitones(unit, prevSemi);
        return handleApplyFailure(unit, sw);
    }

    sg_appliedSpeed = attemptedSpeed;
    sg_appliedSemitones = attemptedSemi;
    atomic_store_explicit(&sg_anySpeed, sg_appliedSpeed, memory_order_release);
    atomic_store_explicit(&sg_applyState, EeveeSpeedPitchApplyStateApplied, memory_order_release);
    atomic_store_explicit(&sg_lastError, noErr, memory_order_release);
    return noErr;
}

// a new output or format: the unit and the equalizer are made again for it.
static void applyToFormat(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Output *output = music();
        if (output) EeveeEqualizerFollowOutput(rateOf(&output->hardware));
        if (sg_requestedSpeed != 1.0f || sg_requestedSemitones != 0.0f) apply();
    });
}

#pragma mark - reaching Spotify's output

// start, stop and dispose all or none: a start seen without its stop would leave an output the engine thinks
// runs. a hook can't be undone, so start goes after the others, and the speed hook last.
static BOOL hookInline(void) {
    sg_inline = YES;
    if (!EeveeHookFunctionInline((void *)AudioOutputUnitStop, (void *)stopOutput, (void **)&sg_stopOutput)) return NO;
    if (!EeveeHookFunctionInline((void *)AudioComponentInstanceDispose, (void *)disposeUnit, (void **)&sg_dispose)) return NO;
    if (!EeveeHookFunctionInline((void *)AudioOutputUnitStart, (void *)startOutput, (void **)&sg_startOutput)) return NO;
    if (!sg_setProperty) EeveeHookFunctionInline((void *)AudioUnitSetProperty, (void *)setProperty, (void **)&sg_setProperty);
    SPLog(@"audio: Spotify's output reached through the jailbreak's hooks (speed %@)", sg_setProperty ? @"too" : @"not");
    return YES;
}

// the same order. NO, with the slots as they were, when start or stop can't be rebound; a missing dispose only
// leaves a disposed output unseen.
static BOOL rebindOutputCalls(void) {
    if (!EeveeRebindImport("AudioOutputUnitStop", stopOutput, (void **)&sg_stopOutput) || !sg_stopOutput) {
        sg_stopOutput = NULL;
        return NO;
    }
    BOOL dispose = EeveeRebindImport("AudioComponentInstanceDispose", disposeUnit, (void **)&sg_dispose) && sg_dispose;
    if (EeveeRebindImport("AudioOutputUnitStart", startOutput, (void **)&sg_startOutput) && sg_startOutput) {
        if (!dispose) {
            sg_dispose = AudioComponentInstanceDispose;
            SPLog(@"audio: Spotify does not import AudioComponentInstanceDispose, a disposed output is not seen");
        }
        return YES;
    }
    EeveeRebindImport("AudioOutputUnitStop", (void *)sg_stopOutput, NULL);
    if (dispose) EeveeRebindImport("AudioComponentInstanceDispose", (void *)sg_dispose, NULL);
    sg_startOutput = NULL;
    sg_stopOutput = NULL;
    sg_dispose = NULL;
    return NO;
}

static void rebind(void) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    sg_secondsPerTick = (double)timebase.numer / timebase.denom / 1e9;
    sg_outputsQueue = dispatch_queue_create("EeveeSpotify.speedpitch.outputs", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    if (!EeveeRebindImport("AudioUnitSetProperty", setProperty, (void **)&sg_setProperty) || !sg_setProperty) sg_setProperty = NULL;
    sg_reachable = rebindOutputCalls();
    if (!sg_reachable) {
        sg_reachable = hookInline();
        if (!sg_reachable) SPLog(@"audio: Spotify's AudioOutputUnitStart and Stop could be neither rebound nor hooked, its output cannot be reached");
    }
    if (!sg_setProperty) SPLog(@"Spotify's AudioUnitSetProperty could be neither rebound nor hooked, pitch only");
}

#pragma mark - SpeedPitchPrivate.h

BOOL SpeedPitchEngineInstall(BOOL follows, BOOL *canSpeed) {
    atomic_store(&sg_follows, follows);
    rebind();
    *canSpeed = sg_setProperty != NULL;
    // before Spotify's core starts: it copies the clock once.
    if (*canSpeed) SpeedPitchMixerLimitInstall();
    return sg_reachable;
}

BOOL SpeedPitchEngineTapped(void) {
    return tapped();
}

float SpeedPitchEngineSpeed(void) {
    return atomic_load_explicit(&sg_anySpeed, memory_order_acquire);
}

double SpeedPitchEnginePlayedSeconds(void) {
    for (int attempt = 0; attempt < 32; attempt++) {
        uint64_t s1 = atomic_load_explicit(&sg_clockSeq, memory_order_acquire);
        if (s1 & 1u) continue;
        double base = atomic_load_explicit(&sg_epochBaseSeconds, memory_order_relaxed);
        double rate = atomic_load_explicit(&sg_epochRate, memory_order_relaxed);
        uint64_t frames = atomic_load_explicit(&sg_epochFrames, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        uint64_t s2 = atomic_load_explicit(&sg_clockSeq, memory_order_relaxed);
        if (s1 == s2) {
            return base + (rate > 0.0 ? (double)frames / rate : 0.0);
        }
    }
    double base = atomic_load_explicit(&sg_epochBaseSeconds, memory_order_relaxed);
    double rate = atomic_load_explicit(&sg_epochRate, memory_order_relaxed);
    uint64_t frames = atomic_load_explicit(&sg_epochFrames, memory_order_relaxed);
    return base + (rate > 0.0 ? (double)frames / rate : 0.0);
}

double SpeedPitchEngineSecondsSincePlayed(void) {
    uint64_t at = atomic_load_explicit(&sg_playedAt, memory_order_relaxed);
    return at ? seconds(mach_absolute_time() - at) : INFINITY;
}

static void performPendingUnitReset(void) {
    pthread_mutex_lock(&sg_buildLock);
    uint64_t req = atomic_load_explicit(&sg_resetReqGen, memory_order_acquire);
    if (req != atomic_load_explicit(&sg_resetAckGen, memory_order_acquire)) {
        if (disengage()) {
            EeveeTimePitch *p = atomic_load_explicit(&sg_pull, memory_order_acquire);
            EeveeTimePitch *ip = atomic_load_explicit(&sg_inPlace, memory_order_acquire);
            OSStatus sp = p ? EeveeTimePitchReset(p) : noErr;
            OSStatus sip = ip ? EeveeTimePitchReset(ip) : noErr;
            atomic_store_explicit(&sg_resetAckGen, req, memory_order_release);
            BOOL active = (sg_appliedSpeed != 1.0f || sg_appliedSemitones != 0.0f);
            EeveeTimePitch *cur = tapped() ? p : ip;
            OSStatus curErr = tapped() ? sp : sip;
            if (active && cur && curErr == noErr && !EeveeTimePitchIsFailed(cur)) {
                atomic_store_explicit(&sg_engaged, true, memory_order_seq_cst);
            } else if (active && curErr != noErr) {
                sg_requestedSpeed = 1.0f;
                sg_appliedSpeed = 1.0f;
                sg_requestedSemitones = 0.0f;
                sg_appliedSemitones = 0.0f;
                atomic_store_explicit(&sg_anySpeed, 1.0f, memory_order_release);
                SpeedPitchMixerLimitSetSpeed(1.0f);
                SpeedPitchClockRevert(1.0f);
                atomic_store_explicit(&sg_applyState, EeveeSpeedPitchApplyStateFailed, memory_order_release);
                atomic_store_explicit(&sg_lastError, curErr, memory_order_release);
                SPLog(@"AudioUnit reset failed on seek/skip (OSStatus %d); bypassed to 1.00x / 0 st", (int)curErr);
            }
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.01 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                performPendingUnitReset();
            });
        }
    }
    pthread_mutex_unlock(&sg_buildLock);
}

void SpeedPitchEngineResetUnit(void) {
    // Always notify EQ of seek/skip discontinuity.
    EqualizerNotifyDiscontinuity();
    BOOL hasTimePitch = atomic_load_explicit(&sg_engaged, memory_order_acquire)
                        || atomic_load_explicit(&sg_pull, memory_order_acquire) != NULL
                        || atomic_load_explicit(&sg_inPlace, memory_order_acquire) != NULL;
    if (!hasTimePitch) return;
    // Immediate generation bump mutes stale audio on render thread on the very next callback,
    // while AudioUnitReset executes strictly off the render thread on main queue.
    atomic_fetch_add_explicit(&sg_resetReqGen, 1, memory_order_acq_rel);
    if (NSThread.isMainThread) {
        performPendingUnitReset();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ performPendingUnitReset(); });
    }
}

OSStatus SpeedPitchEngineSetSpeed(float speed) {
    sg_requestedSpeed = speed;
    SpeedPitchMixerLimitSetSpeed(speed);
    OSStatus status = apply();
    if (status != noErr) {
        sg_requestedSpeed = sg_appliedSpeed;
        SpeedPitchMixerLimitSetSpeed(sg_appliedSpeed);
    }
    return status;
}

float SpeedPitchEngineSemitones(void) {
    return sg_appliedSemitones;
}

OSStatus SpeedPitchEngineSetSemitones(float semitones) {
    sg_requestedSemitones = semitones;
    OSStatus status = apply();
    if (status != noErr) {
        sg_requestedSemitones = sg_appliedSemitones;
    }
    return status;
}

BOOL SpeedPitchEngineFollows(void) {
    return atomic_load_explicit(&sg_follows, memory_order_acquire);
}

OSStatus SpeedPitchEngineSetFollows(BOOL follows) {
    BOOL prev = atomic_load_explicit(&sg_follows, memory_order_acquire);
    atomic_store_explicit(&sg_follows, follows, memory_order_release);
    EeveeTimePitch *unit = atomic_load_explicit(&sg_pull, memory_order_acquire);
    if (unit) EeveeTimePitchSetFollows(unit, follows);
    OSStatus status = apply();
    if (status != noErr) {
        atomic_store_explicit(&sg_follows, prev, memory_order_release);
        EeveeTimePitch *cur = atomic_load_explicit(&sg_pull, memory_order_acquire);
        if (cur) EeveeTimePitchSetFollows(cur, prev);
    }
    return status;
}

EeveeSpeedPitchApplyState SpeedPitchEngineApplyState(void) {
    return (EeveeSpeedPitchApplyState)atomic_load_explicit(&sg_applyState, memory_order_acquire);
}

OSStatus SpeedPitchEngineLastError(void) {
    return atomic_load_explicit(&sg_lastError, memory_order_acquire);
}

uint64_t SpeedPitchEngineOutputGeneration(void) {
    return atomic_load_explicit(&sg_outputGen, memory_order_acquire);
}
