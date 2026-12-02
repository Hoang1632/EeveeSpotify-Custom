import Orion
import UIKit

struct KaraokeFooterGroup: HookGroup {}

extension Notification.Name {
    static let eeveeKaraokeLyricsChanged = Notification.Name("EeveeKaraokeLyricsChanged")
}

class KaraokeFooterUnitHook: ClassHook<UIViewController> {
    typealias Group = KaraokeFooterGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl18FooterElementsUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard #available(iOS 15.0, *), let root = target.viewIfLoaded else { return }
        KaraokeFooterButton.meter.measure { KaraokeFooterButton.attach(to: root) }
    }
}

@available(iOS 15.0, *)
enum KaraokeFooterButton {
    static let meter = PerfMeter("Karaoke][FooterButton")

    private static let button: UIButton = {
        var config: UIButton.Configuration
        if #available(iOS 26.0, *), KaraokeGlass.isEnabled {
            config = .glass()
        } else {
            config = .plain()
            config.background.backgroundColor = UIColor(white: 1, alpha: 0.15)
        }
        config.title = "karaoke_word_synced_button".localized
        config.titleLineBreakMode = .byTruncatingTail
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 13, weight: .semibold)
            return attributes
        }
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        let button = UIButton(configuration: config)
        button.titleLabel?.numberOfLines = 1
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.8
        button.overrideUserInterfaceStyle = .dark
        button.addAction(UIAction { _ in KaraokeOverlayPresenter.present() }, for: .primaryActionTriggered)
        return button
    }()

    private static let observer = NotificationCenter.default.addObserver(
        forName: .eeveeKaraokeLyricsChanged, object: nil, queue: .main
    ) { _ in update() }

    private static weak var row: UIStackView?

    static func attach(to root: UIView) {
        _ = observer
        if row?.isDescendant(of: root) != true {
            row = root.eeveeFirst(UIStackView.self, where: { $0.arrangedSubviews.count >= 2 })
        }
        guard let row else { return }
        let rowFrame = row.convert(row.bounds, to: root)
        if button.superview !== root { root.addSubview(button) }
        else if root.subviews.last !== button { root.bringSubviewToFront(button) }

        let (leftLimit, rightLimit) = horizontalSlot(in: row, rowFrame: rowFrame, root: root)
        let availableWidth = max(0, rightLimit - leftLimit)
        let naturalSize = button.intrinsicContentSize
        let width = availableWidth > 0 ? min(naturalSize.width, availableWidth) : 0
        let centeredX = root.bounds.midX - width / 2
        let x: CGFloat
        if centeredX >= leftLimit && (centeredX + width) <= rightLimit {
            x = centeredX
        } else {
            x = leftLimit + max(0, (availableWidth - width) / 2)
        }

        let frame = CGRect(x: x, y: rowFrame.midY - naturalSize.height / 2, width: width, height: naturalSize.height)
        if button.frame != frame { button.frame = frame }
        update()
    }

    private static func horizontalSlot(in row: UIStackView, rowFrame: CGRect, root: UIView) -> (CGFloat, CGFloat) {
        var leftMaxX: CGFloat?
        var rightMinX: CGFloat?
        let midX = root.bounds.midX

        func collectVisibleItems(from stack: UIStackView) {
            for item in stack.arrangedSubviews {
                guard !item.isHidden, item.alpha > 0.01, item !== button else { continue }
                if let nested = item as? UIStackView {
                    collectVisibleItems(from: nested)
                    continue
                }
                guard !isSpacerView(item) else { continue }
                let rect = item.convert(item.bounds, to: root)
                guard rect.width > 0, rect.height > 0 else { continue }
                if rect.midX < midX {
                    leftMaxX = max(leftMaxX ?? rect.maxX, rect.maxX)
                } else {
                    rightMinX = min(rightMinX ?? rect.minX, rect.minX)
                }
            }
        }

        collectVisibleItems(from: row)
        let edgePadding = max(16, rowFrame.minX)
        let iconGap: CGFloat = 8
        let leftLimit = leftMaxX.map { $0 + iconGap } ?? edgePadding
        let rightLimit = rightMinX.map { $0 - iconGap } ?? (root.bounds.width - edgePadding)
        return (leftLimit, rightLimit)
    }

    private static func isSpacerView(_ view: UIView) -> Bool {
        if view is UIControl || view is UIImageView || view is UILabel { return false }
        if view.accessibilityIdentifier != nil { return false }
        return !view.subviews.contains { !$0.isHidden && $0.alpha > 0.01 }
    }

    private static func update() {
        button.isHidden = !KaraokeOverlayPresenter.isAvailableForCurrentTrack() || button.bounds.width < 24
    }
}

func activateKaraokeFooterButton() {
    guard #available(iOS 15.0, *), UserDefaults.lyricsSource.supportsCustomLyricsView else { return }
    let start = CFAbsoluteTimeGetCurrent()
    guard NSClassFromString(KaraokeFooterUnitHook.targetName) != nil else {
        eeveeLog("[EeveeSpotify][Karaoke] Footer button skipped: footer unit missing")
        return
    }
    KaraokeFooterGroup().activate()
    eeveeLog("[EeveeSpotify][Karaoke] Footer button active (%.2f ms)", (CFAbsoluteTimeGetCurrent() - start) * 1000)
}
