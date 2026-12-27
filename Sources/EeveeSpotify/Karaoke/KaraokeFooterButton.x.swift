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
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        let button = UIButton(configuration: config)
        button.configurationUpdateHandler = { btn in
            btn.titleLabel?.numberOfLines = 1
            btn.titleLabel?.lineBreakMode = .byTruncatingTail
            btn.titleLabel?.adjustsFontSizeToFitWidth = true
            btn.titleLabel?.minimumScaleFactor = 0.78
        }
        button.titleLabel?.numberOfLines = 1
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.78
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
        let unconstrained = button.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        let naturalSize = unconstrained.width > 0 && unconstrained.height > 0 ? unconstrained : button.intrinsicContentSize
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
        let maxObstacleWidth = root.bounds.width * 0.6

        func recordObstacle(_ view: UIView) {
            let rect = view.convert(view.bounds, to: root)
            guard rect.width > 0, rect.height > 0, rect.width < maxObstacleWidth else { return }
            if rect.midX < midX {
                leftMaxX = max(leftMaxX ?? rect.maxX, rect.maxX)
            } else {
                rightMinX = min(rightMinX ?? rect.minX, rect.minX)
            }
        }

        func collectObstacles(in view: UIView) {
            guard !view.isHidden, view.alpha > 0.01, view !== button else { return }
            if view is UIControl || view is UIImageView || view is UILabel {
                recordObstacle(view)
                return
            }
            let children = (view as? UIStackView)?.arrangedSubviews ?? view.subviews
            if !children.isEmpty {
                for child in children {
                    collectObstacles(in: child)
                }
                return
            }
            if !(view is UIStackView) {
                let hasGestures = !(view.gestureRecognizers ?? []).isEmpty
                let hasSublayers = !(view.layer.sublayers ?? []).isEmpty
                let hasVisibleBg = (view.backgroundColor?.cgColor.alpha ?? 0) > 0.01
                if hasGestures || hasSublayers || hasVisibleBg || view.accessibilityIdentifier != nil {
                    recordObstacle(view)
                }
            }
        }

        collectObstacles(in: row)
        let edgePadding = max(16, rowFrame.minX)
        let iconGap: CGFloat = 8
        let leftLimit = leftMaxX.map { $0 + iconGap } ?? edgePadding
        let rightLimit = rightMinX.map { $0 - iconGap } ?? (root.bounds.width - edgePadding)
        return (leftLimit, rightLimit)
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
