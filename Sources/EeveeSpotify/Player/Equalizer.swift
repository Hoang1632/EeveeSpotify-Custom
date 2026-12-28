import AVFoundation
import Foundation
import EeveeSpotifyC

// a 15 band equalizer on Spotify's sound, after speed and pitch, with a headphone correction from AutoEq under
// it, kept per output. the filters are C (EeveeSpotifyC/Equalizer, see its README.md); this keeps the settings
// and hands them over at launch, whenever they change, and whenever the sound moves to another output.
struct EqualizerOptions: Codable, Equatable {
    var enabled = false
    var gains = Equalizer.flat
    var preamp = 0.0
    var preventClipping = true
    var loudnessMatch = false

    init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, gains, preamp, preventClipping, loudnessMatch
    }

    // options saved before a field existed keep decoding cleanly.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        gains = try container.decodeIfPresent([Double].self, forKey: .gains) ?? Equalizer.flat
        preamp = try container.decodeIfPresent(Double.self, forKey: .preamp) ?? 0.0
        preventClipping = try container.decodeIfPresent(Bool.self, forKey: .preventClipping) ?? true
        loudnessMatch = try container.decodeIfPresent(Bool.self, forKey: .loudnessMatch) ?? false
    }
}

struct EqualizerUserPreset: Codable, Equatable {
    var name: String
    var gains: [Double]
}

// one filter of an AutoEq parametric correction.
struct ParametricFilter: Codable, Equatable {
    enum Kind: String, Codable {
        case peak, lowShelf, highShelf
    }

    var kind: Kind
    var frequency: Double
    var gain: Double
    var q: Double
}

// a headphone's correction, kept for the output it was picked on.
// `preamp` is nil for legacy profiles saved before Preamp parsing was added (semantically "unknown" -> 0 dB
// legacy-compatible, shown in UI so the user can re-download without silent level changes).
struct HeadphoneCorrection: Codable, Equatable {
    var headphone: String           // AutoEq's name for it
    var source: String              // who measured it: "oratory1990", "crinacle on 711"
    var path: String                // its folder in AutoEq's results, as the index writes it
    var filters: [ParametricFilter]
    var preamp: Double?
    var output: String              // the output's name when it was picked: "AirPods Pro"

    init(headphone: String, source: String, path: String, filters: [ParametricFilter], preamp: Double?, output: String) {
        self.headphone = headphone
        self.source = source
        self.path = path
        self.filters = filters
        self.preamp = preamp
        self.output = output
    }

    private enum CodingKeys: String, CodingKey {
        case headphone, source, path, filters, preamp, output
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        headphone = try container.decode(String.self, forKey: .headphone)
        source = try container.decode(String.self, forKey: .source)
        path = try container.decode(String.self, forKey: .path)
        filters = try container.decode([ParametricFilter].self, forKey: .filters)
        preamp = try container.decodeIfPresent(Double.self, forKey: .preamp)
        output = try container.decode(String.self, forKey: .output)
    }
}

extension UserDefaults {
    @UserDefault(key: "eeveeEqualizerOptions", defaultValue: EqualizerOptions())
    static var equalizerOptions

    @UserDefault(key: "eeveeEqualizerUserPresets", defaultValue: [EqualizerUserPreset]())
    static var equalizerUserPresets

    // by the output's port UID, which stays the same for a device across connections.
    @UserDefault(key: "eeveeHeadphoneCorrections", defaultValue: [String: HeadphoneCorrection]())
    static var headphoneCorrections
}

// the Swift side's debug log lines, prefixed like the C side's.
func equalizerLog(_ format: String, _ args: CVarArg...) {
    eeveeLog("[EeveeSpotify][Equalizer] %@", String(format: format, arguments: args))
}

enum Equalizer {
    static let bandCount = Int(EeveeEqualizerBandCount)
    static let flat = [Double](repeating: 0, count: bandCount)
    static let gainRange: ClosedRange<Double> = -12...12
    static let preampRange: ClosedRange<Double> = -12...6
    static let frequencies = (0..<bandCount).map { EeveeEqualizerFrequency($0) }
    static let routeChanged = Notification.Name("EeveeEqualizerRouteChanged")

    struct Preset {
        let key: String
        let gains: [Double]

        var name: String { "equalizer_preset_\(key)".localized }
    }

    // spoti.pw's, at the same bands.
    static let presets = [
        Preset(key: "flat", gains: flat),
        Preset(key: "bass", gains: [6, 6, 5, 4, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        Preset(key: "loudness", gains: [5, 5, 4, 2, 1, 0, 0, 0, 0, 0, 1, 2, 3, 4, 4]),
        Preset(key: "treble", gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 5]),
        Preset(key: "vocal", gains: [-2, -2, -2, -1, -1, 0, 1, 2, 3, 3, 2, 1, 0, -1, -1]),
        Preset(key: "warm", gains: [2, 2, 2, 2, 1, 1, 0, 0, 0, -1, -1, -2, -2, -2, -2]),
        Preset(key: "bright", gains: [-1, -1, -1, 0, 0, 0, 0, 0, 1, 2, 3, 3, 3, 3, 3]),
        Preset(key: "rock", gains: [4, 4, 3, 1, -1, -2, -2, -1, 0, 1, 2, 3, 3, 3, 2]),
        Preset(key: "electronic", gains: [5, 5, 4, 2, 0, -1, -2, -1, 0, 1, 1, 2, 3, 4, 4]),
        Preset(key: "acoustic", gains: [2, 2, 2, 1, 1, 0, 0, 1, 1, 2, 2, 2, 2, 1, 1]),
        Preset(key: "classical", gains: [3, 3, 2, 1, 0, 0, 0, 0, 0, 0, 0, 1, 2, 2, 3]),
        Preset(key: "podcast", gains: [-6, -6, -4, -2, -1, 0, 1, 2, 2, 2, 1, 0, -1, -2, -3]),
    ]

    static func normalized(_ gains: [Double]) -> [Double] {
        Array((gains + flat).prefix(bandCount))
    }

    static func clampedPreamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(preampRange.lowerBound, min(preampRange.upperBound, value))
    }

    @discardableResult
    static func apply(_ options: EqualizerOptions = UserDefaults.equalizerOptions, abReference: Bool = false) -> UInt64 {
        let gen = EeveeEqualizerSet(options.enabled, normalized(options.gains), clampedPreamp(options.preamp), options.preventClipping)
        let abGen = EeveeEqualizerSetAB(options.enabled && abReference, options.loudnessMatch)
        return max(gen, abGen)
    }

    @discardableResult
    static func setAB(reference: Bool, loudnessMatch: Bool) -> UInt64 {
        EeveeEqualizerSetAB(reference, loudnessMatch)
    }

    static var isABReferenceActive: Bool {
        EeveeEqualizerIsABReferenceActive()
    }

    static var isLoudnessMatchLocked: Bool {
        EeveeEqualizerIsLoudnessMatchLocked()
    }

    static var loudnessMatchState: EeveeEqualizerLoudnessMatchState {
        EeveeEqualizerCurrentLoudnessMatchState()
    }

    static var loudnessMatchProgressSeconds: Double {
        EeveeEqualizerLoudnessMatchProgressSeconds()
    }

    static var loudnessMatchResidualDB: Double {
        EeveeEqualizerLoudnessMatchResidualDB()
    }

    static var loudnessMatchGainDB: Double {
        EeveeEqualizerLoudnessMatchGainDB()
    }

    // MARK: - your presets

    static func save(_ name: String, gains: [Double]) {
        var presets = UserDefaults.equalizerUserPresets.filter { $0.name != name }
        presets.append(EqualizerUserPreset(name: name, gains: normalized(gains)))
        UserDefaults.equalizerUserPresets = presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - the output and its correction

    struct Output: Equatable {
        let id: String
        let name: String
    }

    static var output: Output? {
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return nil }
        return Output(id: port.uid, name: port.portName)
    }

    static var correction: HeadphoneCorrection? {
        output.flatMap { UserDefaults.headphoneCorrections[$0.id] }
    }

    static func setCorrection(_ correction: HeadphoneCorrection?, for output: Output) {
        UserDefaults.headphoneCorrections[output.id] = correction
        applyCorrection()
    }

    static func forgetCorrection(for id: String) {
        UserDefaults.headphoneCorrections[id] = nil
        applyCorrection()
    }

    @discardableResult
    static func applyCorrection() -> UInt64 {
        let correction = correction
        let preamp = correction?.preamp ?? 0.0
        let filters = correction?.filters ?? []
        let rate = EeveeEqualizerSampleRate()
        if rate > 0 {
            let skipped = filters.filter { $0.frequency >= 0.45 * rate }.count
            if skipped > 0 {
                equalizerLog("warning: %d AutoEq filter(s) exceed 0.45 * %.0f Hz Nyquist margin and will pass through", skipped, rate)
            }
        }
        equalizerLog("output %@, correction %@ (preamp %@)",
                     output?.name ?? "none",
                     correction?.headphone ?? "none",
                     correction?.preamp.map { String(format: "%+.1f dB", $0) } ?? (correction == nil ? "none" : "unknown/legacy 0 dB"))
        let kinds = filters.map { filter -> EeveeEqualizerFilter in
            switch filter.kind {
            case .peak: return .peak
            case .lowShelf: return .lowShelf
            case .highShelf: return .highShelf
            }
        }
        return EeveeEqualizerSetCorrection(kinds, filters.map(\.frequency), filters.map(\.gain), filters.map(\.q), filters.count, preamp)
    }

    // MARK: - drawing and text

    struct Curve {
        var frequencies: [Double]   // log spaced from 20 Hz to min(20 kHz, 0.49 * sampleRate)
        var bands: [Double]         // 15-band EQ biquad response
        var correction: [Double]    // current output's AutoEq biquad response
        var total: [Double]         // combined static response (Preamp + EQ + AutoEq)
        var peak: Double            // dB, highest combined static boost (>= 0)
        var sampleRate: Double      // negotiated rate or 48000 preview
        var isActualRate: Bool
    }

    static func curve(_ gains: [Double], preamp: Double = 0.0, points: Int = 128) -> Curve {
        var frequencies = [Double](repeating: 0, count: points)
        var bands = frequencies
        var correction = frequencies
        var total = frequencies
        var outRate = 0.0
        let peak = EeveeEqualizerCurve(normalized(gains), clampedPreamp(preamp), points, &frequencies, &bands, &correction, &total, &outRate)
        let isActual = outRate > 0
        return Curve(frequencies: frequencies, bands: bands, correction: correction, total: total,
                     peak: max(0, peak), sampleRate: isActual ? outRate : 48000.0, isActualRate: isActual)
    }

    static func frequencyText(_ frequency: Double) -> String {
        frequency < 1000
            ? "equalizer_hz".localizeWithFormat(ValuePrompt.plain(frequency))
            : "equalizer_khz".localizeWithFormat(ValuePrompt.plain(frequency / 1000))
    }

    static func gainText(_ gain: Double) -> String {
        gain == 0 ? "0" : (gain < 0 ? "" : "+") + ValuePrompt.plain(gain)
    }

    // MARK: - launch

    static func activate() {
        EeveeEqualizerSetLog { message in
            equalizerLog("%@", message)
        }
        apply()
        applyCorrection()
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { _ in
            DispatchQueue.main.async {
                EeveeEqualizerNotifyDiscontinuity()
                applyCorrection()
                NotificationCenter.default.post(name: routeChanged, object: nil)
            }
        }
    }
}
