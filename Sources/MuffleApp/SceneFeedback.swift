import AppKit

/// A result belongs to a specific action. An old dismissal must never close a newer HUD.
@MainActor
final class SceneFeedback {
    private var window: NSPanel?
    private var content: FeedbackContentView?
    private var dismissal: Task<Void, Never>?

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        window?.orderOut(nil)
    }

    func show(_ title: String, detail: String = "", glyph: SceneGlyph? = nil, symbol: String = "ear", error: Bool = false,
              persistent: Bool = false, visible: Bool, announce: Bool = true) {
        hide()
        if announce {
            let info: [NSAccessibility.NotificationUserInfoKey: Any] = [
                .announcement: [title, detail].filter { !$0.isEmpty }.joined(separator: ". "),
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: info)
        }
        guard visible, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main else { return }
        let panel: NSPanel
        let view: FeedbackContentView
        if let existing = window, let existingView = content {
            panel = existing
            view = existingView
        } else {
            let created = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = true
            created.level = .popUpMenu
            created.ignoresMouseEvents = true
            created.hidesOnDeactivate = false
            created.animationBehavior = .none
            created.appearance = NSAppearance(named: .darkAqua)
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            let createdView = FeedbackContentView()
            created.contentView = createdView
            window = created
            content = createdView
            panel = created
            view = createdView
        }
        let size = view.configure(title: title, detail: detail, glyph: glyph, symbol: symbol, error: error)
        let area = screen.visibleFrame
        panel.setFrame(NSRect(x: area.midX - size.width / 2, y: area.minY + 48,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        if !persistent {
            dismissal = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(error ? 3500 : 1500))
                guard !Task.isCancelled else { return }
                self?.window?.orderOut(nil)
            }
        }
    }
}

@MainActor
private final class FeedbackContentView: NSView {
    private let iconView = SceneIconView(glyph: .focus, size: 26, color: Theme.nsAccent)
    private let symbolView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = Theme.nsFieldRaised.cgColor
        layer?.cornerRadius = 14
        layer?.masksToBounds = true

        symbolView.imageScaling = .scaleProportionallyDown

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = Theme.nsText
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = .systemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = Theme.nsSecondary
        detailLabel.maximumNumberOfLines = 3
        detailLabel.lineBreakMode = .byTruncatingTail

        addSubview(iconView)
        addSubview(symbolView)
        addSubview(titleLabel)
        addSubview(detailLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, detail: String, glyph: SceneGlyph?, symbol: String, error: Bool) -> NSSize {
        let width: CGFloat = 282
        let pad: CGFloat = 15
        let iconSide: CGFloat = 26
        let spacing: CGFloat = 12
        let textX = pad + iconSide + spacing
        let textWidth = width - textX - pad

        if let glyph {
            iconView.glyph = glyph
            iconView.isHidden = false
            symbolView.isHidden = true
        } else {
            iconView.isHidden = true
            symbolView.isHidden = false
            let symName = error ? "exclamationmark.triangle" : symbol
            let config = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
            symbolView.image = NSImage(systemSymbolName: symName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            symbolView.contentTintColor = error ? Theme.nsWarning : Theme.nsAccent
        }

        titleLabel.stringValue = title
        let titleHeight = ceil(titleLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: 60)).height ?? 17)

        let hasDetail = !detail.isEmpty
        detailLabel.isHidden = !hasDetail
        let detailHeight: CGFloat
        if hasDetail {
            detailLabel.stringValue = detail
            detailHeight = ceil(detailLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: 60)).height ?? 14)
        } else {
            detailHeight = 0
        }

        let textBlockHeight = hasDetail ? titleHeight + 3 + detailHeight : titleHeight
        let contentHeight = max(iconSide, textBlockHeight)
        let totalHeight = pad * 2 + contentHeight

        let iconY = pad + (contentHeight - iconSide) / 2
        iconView.frame = NSRect(x: pad, y: iconY, width: iconSide, height: iconSide)
        symbolView.frame = NSRect(x: pad, y: iconY, width: iconSide, height: iconSide)

        let textStartY = pad + (contentHeight - textBlockHeight) / 2
        titleLabel.frame = NSRect(x: textX, y: textStartY, width: textWidth, height: titleHeight)
        if hasDetail {
            detailLabel.frame = NSRect(x: textX, y: textStartY + titleHeight + 3, width: textWidth, height: detailHeight)
        }

        frame = NSRect(x: 0, y: 0, width: width, height: totalHeight)
        return NSSize(width: width, height: totalHeight)
    }
}
