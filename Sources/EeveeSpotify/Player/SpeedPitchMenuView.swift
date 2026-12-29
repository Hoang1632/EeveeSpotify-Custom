import CoreText
import EeveeSpotifyC
import UIKit

// the Speed & pitch row in the player's ⋯ menu, which opens in place onto the sliders. it's the menu table's
// header (or footer), so opening it resizes that view inside a table update.
final class SpeedPitchMenuView: UIView {
    private static let panelBottom: CGFloat = 12
    private static let margin: CGFloat = 16
    private static let gap: CGFloat = 8
    // speed goes to the engine at most this often while the slider moves.
    private static let speedInterval: CFTimeInterval = 0.05

    // open or closed for the rest of the session.
    private static var isOpen = false

    static func height() -> CGFloat {
        rowHeight + (isOpen ? 2 * sliderHeight + switchHeight + statusHeight + panelBottom : 0)
    }

    // the face and size of Spotify's own rows in this menu, so the row follows the iOS text size as they do.
    // set from a row of theirs when there's one to copy (SpeedPitchMenu.install), else scaled here.
    static var rowFont = UIFontMetrics(forTextStyle: .body).scaledFont(for: UIFont(name: "SpotifyMixUI-Bold", size: 16)
                                                                        ?? .systemFont(ofSize: 16, weight: .semibold))
    // where their titles start, copied with the font; 0 until then, for the icon's width and a margin past it.
    static var titleX: CGFloat = 0

    // the measures below grow with the text and are the old fixed ones at the default size.
    private static var panelFont: UIFont { rowFont.withSize(rowFont.pointSize - 1) }
    private static var rowHeight: CGFloat { max(56, ceil(rowFont.lineHeight) + 35) }
    private static var labelHeight: CGFloat { max(24, ceil(panelFont.lineHeight) + 4) }
    private static var sliderHeight: CGFloat { labelHeight + 48 }
    private static var switchHeight: CGFloat { max(44, ceil(panelFont.lineHeight) + 20) }
    private static var statusHeight: CGFloat { max(20, ceil(statusFont.lineHeight) + 6) }
    private static var statusFont: UIFont { rowFont.withSize(max(11, rowFont.pointSize - 4)) }

    weak var table: UITableView?
    var inFooter = false

    private let row = UIControl()
    private let icon = UIImageView()
    private let title = UILabel()
    private let summary = UILabel()
    private let chevron = UIImageView()
    private let panel = UIView()
    private let speedName = UILabel()
    private let pitchName = UILabel()
    private let followsName = UILabel()
    private lazy var speedValue = valueButton(#selector(resetSpeed))
    private lazy var pitchValue = valueButton(#selector(resetPitch))
    private lazy var pitchDownButton = stepButton("minus", action: #selector(nudgePitchDown), label: "speed_pitch_step_down".localized)
    private lazy var pitchUpButton = stepButton("plus", action: #selector(nudgePitchUp), label: "speed_pitch_step_up".localized)
    private lazy var speedSlider = slider(range: SpeedPitch.speedRange, normal: 1, low: "tortoise.fill", high: "hare.fill")
    private lazy var pitchSlider = slider(range: SpeedPitch.pitchRange, normal: 0, low: "arrow.down", high: "arrow.up")
    private let follows = UISwitch()
    private let statusLabel = UILabel()
    private let feedback = UISelectionFeedbackGenerator()

    private var shownSpeed = 1.0
    private var shownPitch = 0.0
    private var lastApplyError: OSStatus = 0
    private var speedSentAt: CFTimeInterval = 0
    private var speedPending = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .clear
        // every color is set where it's drawn, so nothing flashes the system blue as the sheet appears.
        tintColor = Self.primary

        row.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        row.addTarget(self, action: #selector(highlightRow), for: [.touchDown, .touchDragEnter])
        row.addTarget(self, action: #selector(unhighlightRow), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
        row.isAccessibilityElement = true
        row.accessibilityTraits = .button
        addSubview(row)

        icon.image = Self.symbol("speedometer", size: 20, color: Self.secondary)
        icon.contentMode = .center
        Self.style(title, color: Self.primary)
        title.text = "speed_pitch".localized
        Self.style(summary, color: Self.secondary)
        summary.textAlignment = .right
        chevron.image = Self.symbol("chevron.down", size: 13, weight: .semibold, color: Self.secondary)
        chevron.contentMode = .center
        for view in [icon, title, summary, chevron] as [UIView] {
            view.isUserInteractionEnabled = false
            row.addSubview(view)
        }

        addSubview(panel)
        Self.style(speedName, color: Self.secondary)
        speedName.text = "speed_pitch_speed".localized
        Self.style(pitchName, color: Self.secondary)
        pitchName.text = "speed_pitch_pitch".localized
        Self.style(followsName, color: Self.primary)
        followsName.text = "speed_pitch_follows".localized
        speedSlider.accessibilityLabel = "speed_pitch_speed".localized
        pitchSlider.accessibilityLabel = "speed_pitch_pitch".localized
        follows.accessibilityLabel = "speed_pitch_follows".localized
        follows.addTarget(self, action: #selector(followsChanged), for: .valueChanged)
        Self.style(statusLabel, color: Self.secondary)
        statusLabel.numberOfLines = 1
        statusLabel.lineBreakMode = .byTruncatingTail
        for view in [speedName, speedValue, speedSlider, pitchName, pitchDownButton, pitchValue, pitchUpButton, pitchSlider, followsName, follows, statusLabel] as [UIView] {
            panel.addSubview(view)
        }

        applyFonts()
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width, margin = Self.margin, rowHeight = Self.rowHeight, labelHeight = Self.labelHeight
        row.frame = CGRect(x: 0, y: 0, width: width, height: rowHeight)
        icon.frame = CGRect(x: margin, y: (rowHeight - 24) / 2, width: 24, height: 24)
        chevron.frame = CGRect(x: width - margin - 20, y: (rowHeight - 20) / 2, width: 20, height: 20)
        let titleX = Self.titleX > margin + 24 ? Self.titleX : margin + 24 + margin
        let titleWidth = min(title.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: rowHeight)).width,
                             chevron.frame.minX - titleX - Self.gap)
        title.frame = CGRect(x: titleX, y: 0, width: max(0, titleWidth), height: rowHeight)
        let summaryX = title.frame.maxX + Self.gap
        summary.frame = CGRect(x: summaryX, y: 0, width: max(0, chevron.frame.minX - Self.gap - summaryX), height: rowHeight)

        panel.frame = CGRect(x: 0, y: rowHeight, width: width, height: 2 * Self.sliderHeight + Self.switchHeight + Self.statusHeight + Self.panelBottom)
        var y: CGFloat = 0

        // Speed row
        speedName.frame = CGRect(x: margin, y: y + 4, width: width / 2 - margin, height: labelHeight)
        speedValue.frame = CGRect(x: width / 2, y: y + 4, width: width / 2 - margin, height: labelHeight)
        speedSlider.frame = CGRect(x: margin, y: y + labelHeight + 6, width: width - 2 * margin, height: 36)
        speedSlider.layoutIfNeeded()
        Self.placeTick(on: speedSlider)
        y += Self.sliderHeight

        // Pitch row with ±0.5 st fine-step buttons beside pitchValue
        let stepSize: CGFloat = max(26, labelHeight)
        let stepGap: CGFloat = 6
        let pitchNameWidth = min(pitchName.sizeThatFits(CGSize(width: width * 0.35, height: labelHeight)).width, width * 0.35)
        pitchName.frame = CGRect(x: margin, y: y + 4, width: pitchNameWidth, height: labelHeight)
        let upX = width - margin - stepSize
        pitchUpButton.frame = CGRect(x: upX, y: y + 4 + (labelHeight - stepSize) / 2, width: stepSize, height: stepSize)
        pitchUpButton.layer.cornerRadius = stepSize / 2
        let maxValueWidth = max(0, upX - (margin + pitchNameWidth + stepSize + 3 * stepGap))
        let fittedValueWidth = max(44, pitchValue.sizeThatFits(CGSize(width: width * 0.45, height: labelHeight)).width + 6)
        let valueTextWidth = min(fittedValueWidth, maxValueWidth)
        let valueX = upX - stepGap - valueTextWidth
        pitchValue.frame = CGRect(x: valueX, y: y + 4, width: valueTextWidth, height: labelHeight)
        pitchDownButton.frame = CGRect(x: max(margin + pitchNameWidth + stepGap, valueX - stepGap - stepSize),
                                       y: y + 4 + (labelHeight - stepSize) / 2, width: stepSize, height: stepSize)
        pitchDownButton.layer.cornerRadius = stepSize / 2
        pitchSlider.frame = CGRect(x: margin, y: y + labelHeight + 6, width: width - 2 * margin, height: 36)
        pitchSlider.layoutIfNeeded()
        Self.placeTick(on: pitchSlider)
        y += Self.sliderHeight

        let size = follows.sizeThatFits(.zero)
        follows.frame = CGRect(x: width - margin - size.width, y: y + (Self.switchHeight - size.height) / 2, width: size.width, height: size.height)
        followsName.frame = CGRect(x: margin, y: y, width: max(0, follows.frame.minX - margin - Self.gap), height: Self.switchHeight)
        y += Self.switchHeight
        statusLabel.frame = CGRect(x: margin, y: y, width: width - 2 * margin, height: Self.statusHeight)
    }

    // Spotify's rows changed size under it (their font, copied after this was made).
    func fontChanged() {
        applyFonts()
        setNeedsLayout()
    }

    // MARK: - state

    // what the engine has now, onto the controls (not while a finger is on one).
    func refresh() {
        let speedAvailable = SpeedPitch.speedAvailable
        if !speedSlider.isTracking { shownSpeed = SpeedPitch.speed }
        if !pitchSlider.isTracking && SpeedPitch.applyState != .pending { shownPitch = SpeedPitch.semitones }
        if SpeedPitch.applyState == .failed && SpeedPitch.lastError != 0 {
            lastApplyError = SpeedPitch.lastError
        }
        speedSlider.value = Float(shownSpeed)
        pitchSlider.value = Float(shownPitch)
        speedSlider.isEnabled = speedAvailable
        speedSlider.alpha = speedAvailable ? 1 : 0.4
        // following needs the engine in Spotify's chain, which the pitch-only fallback isn't.
        follows.isOn = SpeedPitch.pitchFollowsSpeed
        follows.isEnabled = speedAvailable
        follows.alpha = speedAvailable ? 1 : 0.4
        followsName.alpha = follows.alpha
        showValues()
    }

    private func showValues() {
        let speedAvailable = SpeedPitch.speedAvailable, pitchAvailable = SpeedPitch.pitchAvailable
        // while pitch follows a speed off normal, the speed sets the pitch and the semitones aren't played.
        let following = speedAvailable && follows.isOn && shownSpeed != 1
        let pitch = following ? 0 : shownPitch
        let followsSemitones = SpeedPitch.equivalentSemitones(forSpeed: shownSpeed)
        let followsDisplay = "speed_pitch_follows_semitones".localizeWithFormat(Self.pitchText(followsSemitones))
        let unavailable = "speed_pitch_unavailable".localized
        // a speed set before the engine lost Spotify's output still shows, so a tap can put it back to 1x.
        let kept = !speedAvailable && shownSpeed != 1
        UIView.performWithoutAnimation {
            speedValue.setTitle(speedAvailable || kept ? Self.speedText(shownSpeed) : unavailable, for: .normal)
            pitchValue.setTitle(!pitchAvailable ? unavailable : following ? followsDisplay : Self.pitchText(pitch), for: .normal)
            speedValue.layoutIfNeeded()
            pitchValue.layoutIfNeeded()
        }
        let pitchFree = pitchAvailable && !following
        if following && !pitchSlider.isTracking {
            let clamped = min(max(followsSemitones, SpeedPitch.pitchRange.lowerBound), SpeedPitch.pitchRange.upperBound)
            pitchSlider.value = Float(clamped)
        } else if !pitchSlider.isTracking {
            pitchSlider.value = Float(min(max(shownPitch, SpeedPitch.pitchRange.lowerBound), SpeedPitch.pitchRange.upperBound))
        }
        pitchSlider.isEnabled = pitchFree
        pitchSlider.alpha = pitchFree ? 1 : 0.4
        let canStepDown = pitchFree && shownPitch > SpeedPitch.typedPitchRange.lowerBound
        let canStepUp = pitchFree && shownPitch < SpeedPitch.typedPitchRange.upperBound
        pitchDownButton.isEnabled = canStepDown
        pitchDownButton.alpha = canStepDown ? 1 : 0.35
        pitchUpButton.isEnabled = canStepUp
        pitchUpButton.alpha = canStepUp ? 1 : 0.35
        // on at normal too, for holding.
        speedValue.isEnabled = speedAvailable || kept
        pitchValue.isEnabled = pitchFree
        speedValue.accessibilityHint = shownSpeed != 1 ? "speed_pitch_reset_hint".localized : nil
        pitchValue.accessibilityHint = pitch != 0 ? "speed_pitch_reset_hint".localized : nil
        speedSlider.accessibilityValue = speedAvailable ? Self.speedText(shownSpeed) : unavailable
        pitchSlider.accessibilityValue = following ? followsDisplay : Self.pitchText(pitch)

        if lastApplyError != 0 {
            statusLabel.text = "speed_pitch_apply_error".localizeWithFormat(Int32(lastApplyError))
            statusLabel.textColor = Self.errorColor
        } else if SpeedPitch.applyState == .pending {
            statusLabel.text = "speed_pitch_pending".localized
            statusLabel.textColor = Self.secondary
        } else {
            statusLabel.text = "speed_pitch_precision_hint".localized
            statusLabel.textColor = Self.secondary
        }

        var changed: [String] = []
        if shownSpeed != 1 { changed.append(Self.speedText(shownSpeed)) }
        if pitch != 0 { changed.append(Self.pitchText(pitch)) }
        summary.text = Self.isOpen ? nil : changed.joined(separator: "  ")
        row.accessibilityLabel = (["speed_pitch".localized] + changed).joined(separator: ", ")
        row.accessibilityValue = (Self.isOpen ? "speed_pitch_expanded" : "speed_pitch_collapsed").localized
        chevron.transform = Self.isOpen ? CGAffineTransform(rotationAngle: .pi) : .identity
        panel.alpha = Self.isOpen ? 1 : 0
        panel.accessibilityElementsHidden = !Self.isOpen
        setNeedsLayout()
    }

    // MARK: - actions

    @objc private func highlightRow() {
        row.backgroundColor = UIColor(white: 1, alpha: 0.08)
    }

    @objc private func unhighlightRow() {
        UIView.animate(withDuration: 0.2) { self.row.backgroundColor = .clear }
    }

    @objc private func toggle() {
        Self.isOpen.toggle()
        if Self.isOpen { refresh() }
        guard let table else { return }
        var frame = self.frame
        frame.size.height = Self.height()
        let animations = {
            table.beginUpdates()
            self.frame = frame
            if self.inFooter { table.tableFooterView = self } else { table.tableHeaderView = self }
            self.showValues()
            self.layoutIfNeeded()
            table.endUpdates()
        }
        let completion = { (_: Bool) in
            if Self.isOpen { table.scrollRectToVisible(table.convert(self.bounds, from: self), animated: true) }
        }
        if UIAccessibility.isReduceMotionEnabled {
            UIView.performWithoutAnimation(animations)
            completion(true)
        } else {
            UIView.animate(withDuration: 0.45, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState], animations: animations, completion: completion)
        }
        // the sheet sizes itself to the table, so it has to measure again.
        table.invalidateIntrinsicContentSize()
        var sheet = table.superview
        for _ in 0..<4 {
            sheet?.setNeedsLayout()
            sheet = sheet?.superview
        }
        UIAccessibility.post(notification: .layoutChanged, argument: Self.isOpen ? speedSlider : nil)
    }

    @objc private func sliderMoved(_ slider: UISlider) {
        if slider === speedSlider {
            let speed = SpeedPitch.snapped(Double(slider.value))
            guard speed != shownSpeed else { return }
            if speed == 1 || shownSpeed == 1 { feedback.selectionChanged() }
            shownSpeed = speed
            let wait = Self.speedInterval - (CACurrentMediaTime() - speedSentAt)
            if wait <= 0 {
                sendSpeed()
            } else if !speedPending {
                speedPending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    if let self, self.speedPending { self.sendSpeed() }
                }
            }
        } else {
            let pitch = SpeedPitch.snappedPitch(Double(slider.value))
            guard pitch != shownPitch else { return }
            if pitch == 0 || shownPitch == 0 { feedback.selectionChanged() }
            let status = SpeedPitch.setSemitones(pitch)
            if status == 0 {
                lastApplyError = 0
                shownPitch = pitch
            } else {
                lastApplyError = status
                shownPitch = SpeedPitch.semitones
                slider.value = Float(shownPitch)
            }
        }
        showValues()
    }

    @objc private func sliderReleased(_ slider: UISlider) {
        if slider === speedSlider {
            if speedPending || SpeedPitch.speed != shownSpeed { sendSpeed() }
            slider.value = Float(shownSpeed)
        } else {
            slider.value = Float(min(max(shownPitch, SpeedPitch.pitchRange.lowerBound), SpeedPitch.pitchRange.upperBound))
        }
    }

    private func sendSpeed() {
        speedPending = false
        speedSentAt = CACurrentMediaTime()
        let status = SpeedPitch.setSpeed(shownSpeed)
        if status == 0 {
            lastApplyError = 0
        } else {
            lastApplyError = status
            shownSpeed = SpeedPitch.speed
            speedSlider.setValue(Float(shownSpeed), animated: true)
            showValues()
        }
    }

    private func setSpeed(_ speed: Double) {
        shownSpeed = speed
        sendSpeed()
        speedSlider.setValue(Float(min(max(shownSpeed, SpeedPitch.speedRange.lowerBound), SpeedPitch.speedRange.upperBound)), animated: true)
        showValues()
    }

    private func setPitch(_ pitch: Double) {
        let clamped = min(max(ValuePrompt.hundredths(pitch), SpeedPitch.typedPitchRange.lowerBound), SpeedPitch.typedPitchRange.upperBound)
        let status = SpeedPitch.setSemitones(clamped)
        if status == 0 {
            lastApplyError = 0
            shownPitch = clamped
        } else {
            lastApplyError = status
            shownPitch = SpeedPitch.semitones
        }
        pitchSlider.setValue(Float(min(max(shownPitch, SpeedPitch.pitchRange.lowerBound), SpeedPitch.pitchRange.upperBound)), animated: true)
        showValues()
    }

    @objc private func nudgePitchDown() {
        feedback.selectionChanged()
        setPitch(shownPitch - SpeedPitch.pitchStep)
    }

    @objc private func nudgePitchUp() {
        feedback.selectionChanged()
        setPitch(shownPitch + SpeedPitch.pitchStep)
    }

    @objc private func resetSpeed() {
        if shownSpeed != 1 { setSpeed(1) }
    }

    @objc private func resetPitch() {
        if shownPitch != 0 { setPitch(0) }
    }

    @objc private func held(_ press: UILongPressGestureRecognizer) {
        // while speed is unavailable only a tap's reset is taken, so there's nothing to type.
        guard press.state == .began, let value = press.view, value !== speedValue || SpeedPitch.speedAvailable else { return }
        feedback.selectionChanged()
        askValue(for: value)
    }

    // dark like the sheet it opens over.
    private func askValue(for value: UIView) {
        let speed = value === speedValue
        ValuePrompt.present(ValuePrompt.make(
            title: (speed ? "speed_pitch_speed" : "speed_pitch_pitch").localized, value: speed ? shownSpeed : shownPitch,
            range: speed ? SpeedPitch.typedSpeedRange : SpeedPitch.typedPitchRange, text: speed ? Self.speedText : Self.pitchText,
            keyboard: speed ? .decimalPad : .numbersAndPunctuation, dark: true
        ) { [weak self] in speed ? self?.setSpeed($0) : self?.setPitch($0) })
    }

    @objc private func followsChanged() {
        let desired = follows.isOn
        let status = SpeedPitch.applyPitchFollowsSpeed(desired)
        if status == 0 {
            lastApplyError = 0
            UserDefaults.speedPitchOptions.pitchFollowsSpeed = desired
        } else {
            lastApplyError = status
            let actual = SpeedPitch.pitchFollowsSpeed
            UserDefaults.speedPitchOptions.pitchFollowsSpeed = actual
            follows.setOn(actual, animated: true)
        }
        feedback.selectionChanged()
        refresh()
    }

    private func stepButton(_ symbolName: String, action: Selector, label: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(Self.symbol(symbolName, size: 11, weight: .bold, color: Self.primary), for: .normal)
        button.backgroundColor = UIColor(white: 1, alpha: 0.14)
        button.layer.cornerRadius = 13
        button.accessibilityLabel = label
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    // MARK: - parts

    // a tap resets the value; holding it, or VoiceOver's action, opens the box to type one.
    private func valueButton(_ reset: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.tintColor = Self.primary
        button.setTitleColor(Self.primary, for: .normal)
        button.setTitleColor(Self.primary.withAlphaComponent(0.4), for: .highlighted)
        button.setTitleColor(Self.primary, for: .disabled)
        button.contentHorizontalAlignment = .right
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.75
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.addTarget(self, action: reset, for: .touchUpInside)
        button.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(held(_:))))
        button.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "speed_pitch_type".localized) { [weak self, weak button] _ in
            guard let self, let button, button.isEnabled else { return false }
            self.askValue(for: button)
            return true
        }]
        return button
    }

    // normal sits mid-track rather than at an end, so neither side fills; a tick marks where normal is.
    private func slider(range: ClosedRange<Double>, normal: Float, low: String, high: String) -> UISlider {
        let slider = UISlider()
        slider.minimumValue = Float(range.lowerBound)
        slider.maximumValue = Float(range.upperBound)
        let track = UIColor(white: 1, alpha: 0.2)
        slider.minimumTrackTintColor = track
        slider.maximumTrackTintColor = track
        slider.minimumValueImage = Self.endImage(low, size: 13)
        slider.maximumValueImage = Self.endImage(high, size: 17)
        let tick = TickView()
        tick.backgroundColor = Self.secondary
        tick.layer.cornerRadius = 1
        tick.isUserInteractionEnabled = false
        tick.normal = normal
        slider.insertSubview(tick, at: 0)
        slider.addTarget(self, action: #selector(sliderMoved(_:)), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderReleased(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return slider
    }

    private final class TickView: UIView {
        var normal: Float = 0
    }

    // the tick at normal's x on the track, found the way the thumb is placed.
    private static func placeTick(on slider: UISlider) {
        guard let tick = slider.subviews.first(where: { $0 is TickView }) as? TickView else { return }
        let track = slider.trackRect(forBounds: slider.bounds)
        let thumb = slider.thumbRect(forBounds: slider.bounds, trackRect: track, value: tick.normal)
        tick.frame = CGRect(x: thumb.midX.rounded() - 1, y: track.midY - 6, width: 2, height: 12)
        slider.sendSubviewToBack(tick)
    }

    private static func speedText(_ speed: Double) -> String {
        String(format: "%.2f×", speed)
    }

    // whole semitones without decimals, a typed fraction with them.
    private static func pitchText(_ pitch: Double) -> String {
        pitch == 0 ? "0" : "speed_pitch_semitones".localizeWithFormat((pitch < 0 ? "" : "+") + ValuePrompt.plain(pitch))
    }

    // MARK: - look, drawn from its own measures so it fits Spotify's sheet in any eevee appearance

    private static let primary = UIColor.white
    private static let errorColor = UIColor(red: 1.0, green: 0.45, blue: 0.42, alpha: 1.0)

    private static var secondary: UIColor {
        UIColor(white: 1, alpha: UIAccessibility.isDarkerSystemColorsEnabled ? 0.8 : 0.65)
    }

    private func applyFonts() {
        let name = Self.panelFont
        title.font = Self.rowFont
        summary.font = Self.digits(name)
        statusLabel.font = Self.statusFont
        for label in [speedName, pitchName, followsName] { label.font = name }
        for button in [speedValue, pitchValue] { button.titleLabel?.font = Self.digits(name) }
    }

    // digits of one width where the face has them, so a value doesn't shuffle as it counts.
    private static func digits(_ font: UIFont) -> UIFont {
        let tabular: [UIFontDescriptor.FeatureKey: Any] = [
            UIFontDescriptor.FeatureKey(kCTFontOpenTypeFeatureTag as String): "tnum",
            UIFontDescriptor.FeatureKey(kCTFontOpenTypeFeatureValue as String): 1,
        ]
        return UIFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: [tabular]]), size: font.pointSize)
    }

    private static func style(_ label: UILabel, color: UIColor) {
        label.textColor = color
        label.adjustsFontForContentSizeCategory = false
    }

    // a glyph with its color drawn in, so it never passes through a tint.
    private static func symbol(_ name: String, size: CGFloat, weight: UIImage.SymbolWeight = .regular, color: UIColor) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))?
            .withTintColor(color, renderingMode: .alwaysOriginal)
    }

    // a glyph centered in a box of one size, so both sliders' tracks start and end at the same x.
    private static func endImage(_ name: String, size: CGFloat) -> UIImage? {
        guard let glyph = symbol(name, size: size, weight: .medium, color: secondary) else { return nil }
        let box = CGSize(width: 24, height: 24)
        return UIGraphicsImageRenderer(size: box).image { _ in
            glyph.draw(at: CGPoint(x: (box.width - glyph.size.width) / 2, y: (box.height - glyph.size.height) / 2))
        }
    }
}
