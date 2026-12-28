import Foundation
import EeveeSpotifyC

// speed and pitch on Spotify's sound. the engine is C (EeveeSpotifyC/SpeedPitch, see its README.md); this
// installs it at every launch and hands the menu's values to it. speed and pitch themselves are never stored,
// so a launch always plays at normal speed.
struct SpeedPitchOptions: Codable, Equatable {
    var pitchFollowsSpeed = true
}

extension UserDefaults {
    @UserDefault(key: "eeveeSpeedPitchOptions", defaultValue: SpeedPitchOptions())
    static var speedPitchOptions
}

enum SpeedPitch {
    static let speedRange: ClosedRange<Double> = 0.5...2
    static let speedStep = 0.05
    static let pitchRange: ClosedRange<Double> = -12...12
    static let pitchStep = 0.5
    // a typed value can go past the sliders, as far as the engine goes (EeveeSpeedPitch.h).
    static let typedSpeedRange: ClosedRange<Double> = 0.25...4
    static let typedPitchRange: ClosedRange<Double> = -24...24

    private(set) static var installed = false

    static var speedAvailable: Bool { installed && EeveeSpeedPitchSpeedAvailable() }
    static var pitchAvailable: Bool { installed && EeveeSpeedPitchPitchAvailable() }
    static var pitchFollowsSpeed: Bool { installed ? EeveeSpeedPitchPitchFollowsSpeed() : UserDefaults.speedPitchOptions.pitchFollowsSpeed }
    static var applyState: EeveeSpeedPitchApplyState { installed ? EeveeSpeedPitchState() : .applied }
    static var lastError: OSStatus { installed ? EeveeSpeedPitchLastError() : 0 }
    static var outputGeneration: UInt64 { installed ? EeveeSpeedPitchOutputGeneration() : 0 }

    static var speed: Double {
        get { installed ? ValuePrompt.hundredths(EeveeSpeedPitchSpeed()) : 1 }
        set { _ = setSpeed(newValue) }
    }

    static var semitones: Double {
        get { installed ? ValuePrompt.hundredths(Double(EeveeSpeedPitchSemitones())) : 0 }
        set { _ = setSemitones(newValue) }
    }

    // Transactional setters returning actual AudioUnit OSStatus (0 == noErr).
    // On non-zero OSStatus, the engine has rolled back to the last confirmed applied value.
    @discardableResult
    static func setSpeed(_ value: Double) -> OSStatus {
        guard installed else { return -10867 }
        return EeveeSpeedPitchSetSpeed(ValuePrompt.hundredths(value))
    }

    @discardableResult
    static func setSemitones(_ value: Double) -> OSStatus {
        guard installed else { return -10867 }
        return EeveeSpeedPitchSetSemitones(Float(ValuePrompt.hundredths(value)))
    }

    // stored with the options; this hands it to the engine and returns OSStatus.
    @discardableResult
    static func applyPitchFollowsSpeed(_ follows: Bool) -> OSStatus {
        guard installed else { return -10867 }
        guard EeveeSpeedPitchPitchFollowsSpeed() != follows else { return 0 }
        return EeveeSpeedPitchSetPitchFollowsSpeed(follows)
    }

    // to the speed slider's step, exactly 1 at normal so the engine can take itself out.
    static func snapped(_ value: Double) -> Double {
        ValuePrompt.hundredths((value / speedStep).rounded() * speedStep)
    }

    // to the pitch slider's 0.5-semitone step (typed entry still allows 0.01 st precision).
    static func snappedPitch(_ value: Double) -> Double {
        ValuePrompt.hundredths((value / pitchStep).rounded() * pitchStep)
    }

    // exact musical semitone shift of resampling at `speed` (Double precision: 12 * log2(speed)).
    static func equivalentSemitones(forSpeed speed: Double) -> Double {
        guard speed > 0 else { return 0 }
        return ValuePrompt.hundredths(12.0 * log2(speed))
    }

    static func activate() {
        let reached = EeveeSpeedPitchInstall(UserDefaults.speedPitchOptions.pitchFollowsSpeed) { message in
            eeveeLog("[EeveeSpotify][SpeedPitch] %@", message)
        }
        installed = true
        SpeedPitchMenu.activate()
        eeveeLog("[EeveeSpotify][SpeedPitch] Active (output %@)", reached ? "reached" : "not reached")
    }
}

// before Spotify sets up its audio, which it does right after launch. the equalizer runs on the same engine.
func activateSpeedPitch() {
    SpeedPitch.activate()
    Equalizer.activate()
}
