import AppKit
import SwiftUI

/// A result belongs to a specific action. An old dismissal must never close a newer HUD.
@MainActor
final class SceneFeedback {
    private var window: NSPanel?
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
        let panel = window ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
        window = panel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let view = NSHostingView(rootView: HStack(spacing: 12) {
            if let glyph {
                SceneIcon(glyph: glyph, size: 26).foregroundStyle(Theme.accent)
            } else {
                Image(systemName: error ? "exclamationmark.triangle" : symbol)
                    .font(.title2).foregroundStyle(error ? Theme.warning : Theme.accent)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).foregroundStyle(Theme.text).lineLimit(2)
                if !detail.isEmpty {
                    Text(detail).font(.subheadline).foregroundStyle(Theme.secondary).lineLimit(3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(15).frame(width: 282).fixedSize(horizontal: false, vertical: true)
        .background(Theme.fieldRaised, in: RoundedRectangle(cornerRadius: 14)))
        panel.contentView = view
        let size = view.fittingSize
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
