import Combine
import EeveeSpotifyC
import SwiftUI

// the equalizer's page, in Listening. it applies as it changes. the dots on the curve drag up and down, a double
// tap puts one back to 0; a tap on a band's value resets it and holding it opens a box to type one.
struct EqualizerSettingsView: View {
    @State private var options = UserDefaults.equalizerOptions
    @State private var userPresets = UserDefaults.equalizerUserPresets
    @State private var corrections = UserDefaults.headphoneCorrections
    @State private var output = Equalizer.output
    @State private var confirmingClipping = false
    @State private var auditionReference = false
    @State private var matchState: EeveeEqualizerLoudnessMatchState = .off
    @State private var matchProgressSeconds = 0.0
    @State private var matchGainDB = 0.0
    @State private var matchResidualDB = 0.0
    private let matchPollTimer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
    private let feedback = UISelectionFeedbackGenerator()

    private var gains: [Double] { Equalizer.normalized(options.gains) }
    private var currentCorrection: HeadphoneCorrection? { output.flatMap { corrections[$0.id] } }
    private var isFlatBypass: Bool { gains == Equalizer.flat && currentCorrection == nil && options.preamp == 0 }

    private struct Remembered: Identifiable {
        let id: String
        let correction: HeadphoneCorrection
    }

    private var others: [Remembered] {
        corrections.filter { $0.key != output?.id }.map { Remembered(id: $0.key, correction: $0.value) }
            .sorted { $0.correction.output.localizedStandardCompare($1.correction.output) == .orderedAscending }
    }

    private var presetName: String {
        if let preset = Equalizer.presets.first(where: { $0.gains == gains }) { return preset.name }
        if let preset = userPresets.first(where: { $0.gains == gains }) { return preset.name }
        return "equalizer_custom".localized
    }

    private func gain(_ band: Int) -> Binding<Double> {
        Binding(get: { gains[band] }, set: { set(band, $0) })
    }

    private var preampBinding: Binding<Double> {
        Binding(
            get: { Equalizer.clampedPreamp(options.preamp) },
            set: { options.preamp = ValuePrompt.hundredths(Equalizer.clampedPreamp($0)) }
        )
    }

    // turning it off asks first, every time; the toggle stays on until it's confirmed.
    private var clipping: Binding<Bool> {
        Binding(get: { options.preventClipping }, set: { on in
            if on { options.preventClipping = true } else { confirmingClipping = true }
        })
    }

    private func set(_ band: Int, _ value: Double) {
        var next = gains
        next[band] = ValuePrompt.hundredths(value)
        options.gains = next
    }

    private func refresh() {
        options = UserDefaults.equalizerOptions
        userPresets = UserDefaults.equalizerUserPresets
        corrections = UserDefaults.headphoneCorrections
        output = Equalizer.output
        auditionReference = options.enabled && !isFlatBypass && Equalizer.isABReferenceActive
        refreshMatchStatus()
    }

    private func refreshMatchStatus() {
        matchState = Equalizer.loudnessMatchState
        matchProgressSeconds = Equalizer.loudnessMatchProgressSeconds
        matchGainDB = Equalizer.loudnessMatchGainDB
        matchResidualDB = Equalizer.loudnessMatchResidualDB
    }

    var body: some View {
        let curve = Equalizer.curve(gains, preamp: options.preamp)
        List {
            Section(footer: availability) {
                SettingsToggle(title: "equalizer".localized, icon: "slider.vertical.3", color: Color(hex: "#BF5AF2"), isOn: $options.enabled)
            }

            Section(footer: level(curve)) {
                EqualizerCurveView(curve: curve, gains: gains, active: options.enabled, set: set)
                    .frame(height: 170)
                    .padding(.vertical, 8)
                presetMenu
                EqualizerPreampRow(preamp: preampBinding, autoPreamp: currentCorrection?.preamp, hasCorrection: currentCorrection != nil) {
                    askPreamp()
                }
                SettingsToggle(title: "equalizer_prevent_clipping".localized, icon: "waveform", color: .orange, isOn: clipping)
            }
            .disabled(!options.enabled)

            Section(header: Text("equalizer_ab_section".localized), footer: abFooter) {
                Picker("equalizer_ab_section".localized, selection: $auditionReference) {
                    Text("equalizer_ab_processed".localized).tag(false)
                    Text("equalizer_ab_reference".localized).tag(true)
                }
                .pickerStyle(SegmentedPickerStyle())
                .disabled(!options.enabled || isFlatBypass)

                SettingsToggle(title: "equalizer_loudness_match".localized, icon: "gauge", color: Color(hex: "#30B0C7"), isOn: $options.loudnessMatch)
                if options.enabled && options.loudnessMatch && !isFlatBypass {
                    HStack {
                        Text(matchStatusTitle)
                            .font(.footnote)
                            .foregroundColor(matchState == .limited ? .orange : .secondary)
                        Spacer()
                        if matchState == .locked || matchState == .limited {
                            Text(matchStatusValue)
                                .font(.footnote.monospacedDigit().weight(.semibold))
                                .foregroundColor(.primary)
                        }
                    }
                }
            }
            .disabled(!options.enabled)

            Section(header: Text("equalizer_headphones".localized), footer: headphonesFooter) {
                if let output {
                    Button {
                        SettingsNavigator.push(EqualizerHeadphonesView(output: output), title: "equalizer_headphones".localized)
                    } label: {
                        SettingsLabel(title: output.name, subtitle: corrections[output.id]?.headphone ?? "equalizer_no_correction".localized,
                                      icon: "headphones", color: .blue, chevron: true)
                    }
                }
                ForEach(others) { other in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(other.correction.output)
                        Text(other.correction.headphone).font(.footnote).foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .onDelete { rows in
                    let gone = rows.map { others[$0].id }
                    gone.forEach(Equalizer.forgetCorrection)
                    corrections = UserDefaults.headphoneCorrections
                }
            }

            Group {
                Section(header: Text("equalizer_bands".localized)) {
                    ForEach(0..<Equalizer.bandCount, id: \.self) { band in
                        EqualizerBandRow(frequency: Equalizer.frequencies[band], gain: gain(band)) { ask(band) }
                    }
                }

                Section(header: Text("equalizer_your_presets".localized)) {
                    ForEach(userPresets, id: \.name) { preset in
                        Button { options.gains = preset.gains } label: {
                            HStack {
                                Text(preset.name).foregroundColor(.primary)
                                Spacer()
                                if preset.gains == gains {
                                    Image(systemName: "checkmark").foregroundColor(EeveeTheme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    .onDelete { rows in
                        let names = Set(rows.map { userPresets[$0].name })
                        UserDefaults.equalizerUserPresets = userPresets.filter { !names.contains($0.name) }
                        userPresets = UserDefaults.equalizerUserPresets
                    }
                    Button(action: savePreset) {
                        SettingsLabel(title: "equalizer_save_preset".localized, icon: "plus", color: .green)
                    }
                }
            }
            .disabled(!options.enabled)

            SettingsResetSection(visible: gains != Equalizer.flat || options.preamp != 0) {
                options.gains = Equalizer.flat
                options.preamp = 0
            }

            SpacerView()
        }
        .eeveeSettingsStyle()
        .onAppear(perform: refresh)
        .onDisappear {
            if auditionReference {
                auditionReference = false
                Equalizer.setAB(reference: false, loudnessMatch: options.loudnessMatch)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Equalizer.routeChanged)) { _ in
            output = Equalizer.output
            corrections = UserDefaults.headphoneCorrections
            refreshMatchStatus()
        }
        .onReceive(matchPollTimer) { _ in
            if options.enabled && options.loudnessMatch {
                refreshMatchStatus()
            }
        }
        .onChange(of: options) {
            if !$0.enabled || isFlatBypass { auditionReference = false }
            UserDefaults.equalizerOptions = $0
            Equalizer.apply($0, abReference: auditionReference)
            refreshMatchStatus()
        }
        .onChange(of: auditionReference) { ref in
            Equalizer.setAB(reference: options.enabled && !isFlatBypass && ref, loudnessMatch: options.loudnessMatch)
            refreshMatchStatus()
        }
        .alert(isPresented: $confirmingClipping) {
            Alert(
                title: Text("equalizer_clipping_warning_title".localized),
                message: Text("equalizer_clipping_warning_message".localized),
                primaryButton: .destructive(Text("equalizer_clipping_warning_confirm".localized)) { options.preventClipping = false },
                secondaryButton: .cancel()
            )
        }
    }

    private var presetMenu: some View {
        Menu {
            ForEach(Equalizer.presets.indices, id: \.self) { index in
                let preset = Equalizer.presets[index]
                Button { options.gains = preset.gains } label: { checked(preset.name, preset.gains == gains) }
            }
            if !userPresets.isEmpty {
                Divider()
                ForEach(userPresets, id: \.name) { preset in
                    Button { options.gains = preset.gains } label: { checked(preset.name, preset.gains == gains) }
                }
            }
        } label: {
            HStack {
                SettingsLabel(title: "equalizer_preset".localized, icon: "music.note.list", color: .pink)
                Text(presetName).foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder private func checked(_ name: String, _ on: Bool) -> some View {
        if on {
            Label(name, systemImage: "checkmark")
        } else {
            Text(name)
        }
    }

    @ViewBuilder private var availability: some View {
        if !SpeedPitch.pitchAvailable {
            Text("equalizer_unavailable".localized)
        }
    }

    private var matchStatusTitle: String {
        switch matchState {
        case .locked:
            return "equalizer_loudness_match_locked".localized
        case .limited:
            return "equalizer_loudness_match_limited".localized
        case .measuring, .off:
            return "equalizer_loudness_match_measuring_progress".localizeWithFormat(String(format: "%.1f", matchProgressSeconds))
        @unknown default:
            return "equalizer_loudness_match_measuring".localized
        }
    }

    private var matchStatusValue: String {
        let gainStr = "equalizer_db".localizeWithFormat(Equalizer.gainText(ValuePrompt.hundredths(matchGainDB)))
        if matchState == .limited && abs(matchResidualDB) >= 0.1 {
            let resStr = Equalizer.gainText(ValuePrompt.hundredths(matchResidualDB))
            return "equalizer_loudness_match_residual".localizeWithFormat(gainStr, resStr)
        }
        return gainStr
    }

    @ViewBuilder private var abFooter: some View {
        Text("equalizer_ab_footer".localized)
    }

    @ViewBuilder private var headphonesFooter: some View {
        if let currentCorrection, currentCorrection.preamp == nil {
            Text("equalizer_headphones_legacy_preamp".localized)
        } else {
            Text("equalizer_headphones_footer".localized)
        }
    }

    @ViewBuilder private func level(_ curve: Equalizer.Curve) -> some View {
        if options.enabled {
            if curve.peak >= 0.05 {
                let decibels = String(format: "%.1f", curve.peak)
                Text((options.preventClipping ? "equalizer_headroom" : "equalizer_clipping").localizeWithFormat(decibels))
            } else if gains == Equalizer.flat && currentCorrection == nil && options.preamp == 0 {
                Text("equalizer_neutral_bypass".localized)
            }
        }
    }

    private func ask(_ band: Int) {
        feedback.selectionChanged()
        ValuePrompt.present(ValuePrompt.make(title: Equalizer.frequencyText(Equalizer.frequencies[band]), value: gains[band],
                                             range: Equalizer.gainRange, text: { "equalizer_db".localizeWithFormat(Equalizer.gainText($0)) },
                                             keyboard: .numbersAndPunctuation) { set(band, $0) })
    }

    private func askPreamp() {
        feedback.selectionChanged()
        ValuePrompt.present(ValuePrompt.make(title: "equalizer_preamp".localized, value: options.preamp,
                                             range: Equalizer.preampRange, text: { "equalizer_db".localizeWithFormat(Equalizer.gainText($0)) },
                                             keyboard: .numbersAndPunctuation) { options.preamp = ValuePrompt.hundredths($0) })
    }

    private func savePreset() {
        let gains = gains
        ValuePrompt.present(ValuePrompt.name(title: "equalizer_save_preset".localized, message: "equalizer_save_preset_message".localized,
                                             placeholder: "equalizer_preset_name".localized) { name in
            Equalizer.save(name, gains: gains)
            userPresets = UserDefaults.equalizerUserPresets
        })
    }
}

private struct EqualizerPreampRow: View {
    @Binding var preamp: Double
    let autoPreamp: Double?
    let hasCorrection: Bool
    let ask: () -> Void

    private var value: String { "equalizer_db".localizeWithFormat(Equalizer.gainText(preamp)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("equalizer_preamp".localized)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(width: 54, alignment: .leading)
                Slider(value: $preamp, in: Equalizer.preampRange, step: 0.5)
                    .accessibility(label: Text("equalizer_preamp".localized))
                    .accessibility(value: Text(value))
                Text(Equalizer.gainText(preamp))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .frame(width: 46, alignment: .trailing)
                    .contentShape(Rectangle())
                    .onTapGesture { if preamp != 0 { preamp = 0 } }
                    .onLongPressGesture(perform: ask)
                    .accessibility(label: Text("equalizer_preamp".localized))
                    .accessibility(value: Text(value))
                    .accessibility(hint: Text(preamp != 0 ? "speed_pitch_reset_hint".localized : ""))
                    .accessibility(addTraits: .isButton)
                    .accessibilityAction(named: Text("speed_pitch_type".localized), ask)
            }
            if hasCorrection {
                let subtitle = autoPreamp.map {
                    "equalizer_autoeq_preamp".localizeWithFormat(Equalizer.gainText(ValuePrompt.hundredths($0)))
                } ?? "equalizer_autoeq_preamp_unknown".localized
                Text(subtitle)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct EqualizerBandRow: View {
    let frequency: Double
    @Binding var gain: Double
    let ask: () -> Void

    private var name: String { Equalizer.frequencyText(frequency) }
    private var value: String { "equalizer_db".localizeWithFormat(Equalizer.gainText(gain)) }

    var body: some View {
        HStack(spacing: 10) {
            Text(name)
                .font(.footnote.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 54, alignment: .leading)
                .accessibility(hidden: true)
            Slider(value: $gain, in: Equalizer.gainRange, step: 0.5)
                .accessibility(label: Text(name))
                .accessibility(value: Text(value))
            Text(Equalizer.gainText(gain))
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .frame(width: 46, alignment: .trailing)
                .contentShape(Rectangle())
                .onTapGesture { if gain != 0 { gain = 0 } }
                .onLongPressGesture(perform: ask)
                .accessibility(label: Text(name))
                .accessibility(value: Text(value))
                .accessibility(hint: Text(gain != 0 ? "speed_pitch_reset_hint".localized : ""))
                .accessibility(addTraits: .isButton)
                .accessibilityAction(named: Text("speed_pitch_type".localized), ask)
        }
    }
}

// Plots actual biquad frequency responses at the negotiated hardware sample rate (or 48 kHz preview before
// playback starts), never past Nyquist:
// - Primary solid curve: combined static response (Preamp + 15-band EQ + AutoEq)
// - Secondary subtle line (when AutoEq/preamp active): 15-band EQ response alone
// - Dashed line (when AutoEq active): headphone correction alone
// Dots mark each band's slider target and can be dragged up/down or double-tapped to reset.
private struct EqualizerCurveView: View {
    let curve: Equalizer.Curve
    let gains: [Double]
    let active: Bool
    let set: (Int, Double) -> Void

    @State private var grabbed: Int?
    @State private var dragging = false
    @State private var offset: CGFloat = 0
    @State private var lastTap: (band: Int, at: Date)?
    private let feedback = UISelectionFeedbackGenerator()

    private static let range = 15.0
    private static let inset: CGFloat = 6
    private static let grab: CGFloat = 30
    private static let tapSlop: CGFloat = 6
    private static let marks: [(Double, String)] = [(100, "100"), (1000, "1k"), (10000, "10k")]

    private var maxFreq: Double {
        max(1000.0, curve.frequencies.last ?? 20000.0)
    }

    private func x(_ frequency: Double, _ width: CGFloat) -> CGFloat {
        let clamped = max(20.0, min(maxFreq, frequency))
        return CGFloat(log(clamped / 20.0) / log(maxFreq / 20.0)) * width
    }

    private static func y(_ decibels: Double, _ height: CGFloat) -> CGFloat {
        height / 2 - CGFloat(max(-range, min(range, decibels)) / range) * (height / 2 - inset)
    }

    private static func gain(_ y: CGFloat, _ height: CGFloat) -> Double {
        let decibels = Double((height / 2 - y) / (height / 2 - inset)) * range
        return (max(Equalizer.gainRange.lowerBound, min(Equalizer.gainRange.upperBound, decibels)) * 2).rounded() / 2
    }

    private func line(_ values: [Double], _ width: CGFloat, _ height: CGFloat) -> [CGPoint] {
        zip(curve.frequencies, values).map { CGPoint(x: x($0, width), y: Self.y($1, height)) }
    }

    private func nearest(_ point: CGPoint, _ width: CGFloat, _ height: CGFloat) -> Int? {
        let band = gains.indices.min { abs(x(Equalizer.frequencies[$0], width) - point.x) < abs(x(Equalizer.frequencies[$1], width) - point.x) }
        guard let band, abs(Self.y(gains[band], height) - point.y) <= Self.grab else { return nil }
        return band
    }

    private func drag(_ width: CGFloat, _ height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if grabbed == nil, let band = nearest(value.startLocation, width, height) {
                    grabbed = band
                    offset = Self.y(gains[band], height) - value.startLocation.y
                    feedback.selectionChanged()
                }
                guard let band = grabbed else { return }
                if !dragging && abs(value.translation.height) >= Self.tapSlop { dragging = true }
                guard dragging else { return }
                let next = Self.gain(value.location.y + offset, height)
                guard next != gains[band] else { return }
                if next == 0 || next == Equalizer.gainRange.lowerBound || next == Equalizer.gainRange.upperBound { feedback.selectionChanged() }
                set(band, next)
            }
            .onEnded { value in
                defer { grabbed = nil; dragging = false }
                guard let band = grabbed, abs(value.translation.width) < Self.tapSlop,
                      abs(value.translation.height) < Self.tapSlop else { return }
                if let last = lastTap, last.band == band, Date().timeIntervalSince(last.at) < 0.4 {
                    lastTap = nil
                    if gains[band] != 0 {
                        feedback.selectionChanged()
                        set(band, 0)
                    }
                } else {
                    lastTap = (band, Date())
                }
            }
    }

    private var rateBadge: String {
        let khz = ValuePrompt.plain(curve.sampleRate / 1000.0)
        return curve.isActualRate
            ? "equalizer_rate_actual".localizeWithFormat(khz)
            : "equalizer_rate_preview".localizeWithFormat(khz)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width, height = geometry.size.height
            let accent = EeveeTheme.accent.opacity(active ? 1 : 0.35)
            let hasCorrection = curve.correction.contains(where: { abs($0) > 0.01 })
            let totalPts = line(curve.total, width, height)
            let bandsPts = line(curve.bands, width, height)
            let differsFromBands = zip(curve.total, curve.bands).contains(where: { abs($0 - $1) > 0.05 })

            ZStack(alignment: .topLeading) {
                Path { path in
                    for (frequency, _) in Self.marks where frequency < maxFreq {
                        path.move(to: CGPoint(x: x(frequency, width), y: 0))
                        path.addLine(to: CGPoint(x: x(frequency, width), y: height))
                    }
                    for level in [-12.0, 12] {
                        path.move(to: CGPoint(x: 0, y: Self.y(level, height)))
                        path.addLine(to: CGPoint(x: width, y: Self.y(level, height)))
                    }
                }
                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)

                Path { path in
                    path.move(to: CGPoint(x: 0, y: height / 2))
                    path.addLine(to: CGPoint(x: width, y: height / 2))
                }
                .stroke(Color.secondary.opacity(0.4), lineWidth: 1)

                ForEach(Self.marks.indices, id: \.self) { index in
                    if Self.marks[index].0 < maxFreq {
                        Text(Self.marks[index].1)
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundColor(.secondary)
                            .position(x: x(Self.marks[index].0, width) + 12, y: height - 6)
                    }
                }

                Text(rateBadge)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.top, 2)

                if hasCorrection {
                    Path { path in path.addLines(line(curve.correction, width, height)) }
                        .stroke(Color.secondary.opacity(active ? 0.75 : 0.3), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 3]))
                }

                if differsFromBands && !bandsPts.isEmpty {
                    Path { path in path.addLines(bandsPts) }
                        .stroke(accent.opacity(0.45), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
                }

                if let first = totalPts.first, let last = totalPts.last {
                    Path { path in
                        path.move(to: CGPoint(x: first.x, y: height / 2))
                        path.addLines(totalPts)
                        path.addLine(to: CGPoint(x: last.x, y: height / 2))
                        path.closeSubpath()
                    }
                    .fill(accent.opacity(0.15))

                    Path { path in path.addLines(totalPts) }
                        .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }

                ForEach(gains.indices, id: \.self) { band in
                    if Equalizer.frequencies[band] < maxFreq {
                        Circle()
                            .fill(accent)
                            .frame(width: grabbed == band ? 12 : 7, height: grabbed == band ? 12 : 7)
                            .position(x: x(Equalizer.frequencies[band], width), y: Self.y(gains[band], height))
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(drag(width, height))
        }
        .accessibility(hidden: true)
    }
}
