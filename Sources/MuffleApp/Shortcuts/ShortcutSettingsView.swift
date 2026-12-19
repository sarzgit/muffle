import Carbon.HIToolbox
import SwiftUI

struct ShortcutSettingsView: View {
    let center: ShortcutCenter

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.rowGap) {
            ForEach(center.actions) { action in
                if action.id != center.actions.first?.id { Divider() }
                HStack(spacing: Theme.gap) {
                    Text(action.title)
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    ShortcutRecorder(center: center, action: action)
                        .frame(width: 126, height: 26)
                    if center.bindings[action.id] != nil {
                        Button {
                            center.clear(action.id)
                        } label: {
                            Image(systemName: "xmark.circle").frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.secondary)
                        .accessibilityLabel("Clear shortcut for \(action.title)")
                        .help("Clear shortcut")
                        .disabled(center.editing != nil)
                    } else {
                        Color.clear.frame(width: 22, height: 22)
                    }
                }
                if center.unavailable.contains(action.id) {
                    Text("Saved shortcut unavailable. Record another or clear it.")
                        .foregroundStyle(Theme.warning)
                }
                if let message = center.feedback[action.id] {
                    Text(message).foregroundStyle(Theme.warning)
                } else if center.editing == action.id && center.recording {
                    Text("Press a shortcut or Esc to cancel.").foregroundStyle(Theme.secondary)
                }
            }
        }
        .font(.callout)
        .field()
        .onDisappear {
            if let editing = center.editing { center.cancel(editing) }
        }
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    let center: ShortcutCenter
    let action: ShortcutAction

    func makeNSView(context: Context) -> RecorderButton { RecorderButton() }

    func updateNSView(_ button: RecorderButton, context: Context) {
        button.center = center
        button.actionID = action.id
        let editing = center.editing == action.id
        let label = center.bindings[action.id]?.label
        button.title = editing ? (center.recording ? "Press keys…" : "Waiting…") : (label ?? "Record…")
        button.isEnabled = editing || center.editing == nil
        button.bezelColor = editing ? NSColor(Theme.accent) : nil
        button.setAccessibilityLabel("Record shortcut for \(action.title)")
        button.setAccessibilityValue(editing ? button.title : (label ?? "Unassigned"))
    }

    static func dismantleNSView(_ view: RecorderButton, coordinator: ()) { view.cancelRecording() }
}

/// The button itself is first responder. Other windows and text fields never send it key events.
private final class RecorderButton: NSButton {
    weak var center: ShortcutCenter?
    var actionID = ""
    private var pending: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .rounded
        font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        target = self
        action = #selector(toggleRecording)
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        cancelRecording()
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: window)
            if let newWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus(_:)),
                                                       name: name, object: newWindow)
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func resignFirstResponder() -> Bool {
        cancelRecording()
        return super.resignFirstResponder()
    }

    @objc private func windowLostFocus(_ notification: Notification) { cancelRecording() }

    func cancelRecording() {
        pending?.cancel()
        pending = nil
        center?.cancel(actionID)
    }

    @objc private func toggleRecording() {
        guard let center else { return }
        if center.editing == actionID {
            cancelRecording()
            return
        }
        guard window?.makeFirstResponder(self) == true else { return }
        pending?.cancel()
        pending = Task { [weak self, actionID] in
            guard !Task.isCancelled, self?.focused == true else { return }
            await center.begin(actionID)
        }
    }

    private var focused: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if capture(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if !capture(event) { super.keyDown(with: event) }
    }

    private func capture(_ event: NSEvent) -> Bool {
        guard focused, let center, center.editing == actionID, event.type == .keyDown else { return false }
        if event.isARepeat { return true }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == kVK_Escape {
            cancelRecording()
        } else if event.keyCode == kVK_Tab && flags.subtracting(.shift).isEmpty {
            cancelRecording()
            if flags.contains(.shift) { window?.selectPreviousKeyView(self) }
            else { window?.selectNextKeyView(self) }
        } else if center.recording {
            center.save(Shortcut(key: Int(event.keyCode), flags: flags), for: actionID)
        }
        return true
    }
}
