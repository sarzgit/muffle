import MuffleLink
import SwiftUI

package enum QuickListenHoldKey: Equatable, Sendable {
    case space
    case enter
}

/// Pure latch for physical Quick Listen pointer and keyboard holds (A-S5-36, A-S5-42).
/// Once a physical press begins (whether accepted or rejected while disabled), subsequent
/// pointer movement, overlapping secondary keys, or key-down repeats cannot start, steal,
/// or prematurely release a hold until the initiating key or pointer releases or cancels.
package struct QuickListenGestureLatch: Equatable {
    package private(set) var pointerLatched = false
    package private(set) var pointerStartedHold = false
    package private(set) var latchedKey: QuickListenHoldKey? = nil
    package private(set) var keyboardStartedKey: QuickListenHoldKey? = nil

    package var keyboardLatched: Bool { latchedKey != nil }
    package var keyboardStartedHold: Bool { keyboardStartedKey != nil }

    package init() {}

    package mutating func pointerChanged(canStart: Bool) -> Bool {
        guard !pointerLatched else { return false }
        pointerLatched = true
        guard canStart else { return false }
        pointerStartedHold = true
        return true
    }

    package mutating func pointerEnded() -> Bool {
        let shouldRelease = pointerStartedHold && keyboardStartedKey == nil
        pointerLatched = false
        pointerStartedHold = false
        return shouldRelease
    }

    package mutating func keyDown(_ key: QuickListenHoldKey, canStart: Bool) -> Bool {
        guard latchedKey == nil else { return false }
        latchedKey = key
        guard canStart else { return false }
        keyboardStartedKey = key
        return true
    }

    package mutating func keyUp(_ key: QuickListenHoldKey) -> Bool {
        guard latchedKey == key else { return false }
        let shouldRelease = (keyboardStartedKey == key) && !pointerStartedHold
        latchedKey = nil
        keyboardStartedKey = nil
        return shouldRelease
    }

    package mutating func keyboardFocusLost() -> Bool {
        let shouldRelease = (keyboardStartedKey != nil) && !pointerStartedHold
        latchedKey = nil
        keyboardStartedKey = nil
        return shouldRelease
    }

    /// Clears active hold ownership when a hold expires or ends externally without clearing physical
    /// latches, so continued pointer movement or key repeats cannot rearm a fresh hold.
    package mutating func activeHoldEndedExternally() {
        pointerStartedHold = false
        keyboardStartedKey = nil
    }

    package mutating func cancelActiveHold(clearLatches: Bool) -> Bool {
        let shouldRelease = pointerStartedHold || keyboardStartedKey != nil
        pointerStartedHold = false
        keyboardStartedKey = nil
        if clearLatches {
            pointerLatched = false
            latchedKey = nil
        }
        return shouldRelease
    }
}

struct QuickListenControls: View {
    let controls: SceneController
    let busy: Bool
    let source: SceneController.HoldSource?

    @Environment(\.panelTheme) private var theme
    @State private var latch = QuickListenGestureLatch()
    @GestureState private var pointerGestureActive = false
    @FocusState private var holdFocused: Bool

    private var held: Bool { source == .panel }
    private var timed: Bool { source == .timed }
    private var holdDisabled: Bool { busy && !held }
    private var timerDisabled: Bool { busy && !timed }

    private var holdTitle: String {
        if held { return "Release to return" }
        return timed ? "Quick Listen" : "Hold for Quick Listen"
    }

    var body: some View {
        HStack(spacing: 6) {
            holdPill
            timerPill
        }
        .frame(height: 32)
        .onChange(of: held) { _, active in
            // Clear active ownership on expiry or external stop without clearing physical latches
            // so continued pointer movement cannot rearm an expired hold (A-S5-36).
            if !active {
                latch.activeHoldEndedExternally()
            }
        }
        .onChange(of: pointerGestureActive) { _, active in
            // Reset pointer latch on system gesture cancellation where DragGesture.onEnded does not run.
            if !active && latch.pointerLatched {
                if latch.pointerEnded() { releasePanelHold() }
            }
        }
        .onChange(of: holdFocused) { _, focused in
            if !focused && latch.keyboardLatched {
                if latch.keyboardFocusLost() { releasePanelHold() }
            }
        }
        .onChange(of: controls.panel.presented) { _, presented in
            if !presented {
                if latch.cancelActiveHold(clearLatches: true) || held { releasePanelHold() }
            }
        }
        .onChange(of: controls.panel.focused) { _, focused in
            if !focused && (latch.pointerStartedHold || latch.keyboardStartedHold || held) {
                _ = latch.cancelActiveHold(clearLatches: false)
                releasePanelHold()
            }
        }
        .onDisappear {
            _ = latch.cancelActiveHold(clearLatches: true)
            releasePanelHold()
        }
    }

    package struct HoldAccessibilitySemantics: Equatable, Sendable {
        package let label: String
        package let hint: String
        package let isButton: Bool
        package let isEnabled: Bool
        package let exposesActivateAction: Bool
    }

    package static func holdAccessibilitySemantics(
        busy: Bool,
        source: SceneController.HoldSource?
    ) -> HoldAccessibilitySemantics {
        let held = (source == .panel)
        let disabled = busy && !held
        if held {
            return HoldAccessibilitySemantics(
                label: "Release Quick Listen",
                hint: "Activate to release Quick Listen.",
                isButton: true,
                isEnabled: true,
                exposesActivateAction: true
            )
        }
        if disabled {
            let hint: String = switch source {
            case .shortcut: "Quick Listen is active from your keyboard shortcut."
            case .timed: "Timed Quick Listen is active. Use Stop to end it."
            default: "Quick Listen is temporarily unavailable."
            }
            return HoldAccessibilitySemantics(
                label: "Quick Listen",
                hint: hint,
                isButton: false,
                isEnabled: false,
                exposesActivateAction: false
            )
        }
        return HoldAccessibilitySemantics(
            label: "Quick Listen",
            hint: "Activate for ten seconds, or hold Space while focused.",
            isButton: true,
            isEnabled: true,
            exposesActivateAction: true
        )
    }

    private var holdPill: some View {
        let p = theme.palette
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let semantics = Self.holdAccessibilitySemantics(busy: busy, source: source)
        return Text(holdTitle)
            .consoleFont(12, weight: .medium)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(held ? p.slabInk : p.accent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 6)
            .background(held ? p.slab : p.bay, in: shape)
            .overlay {
                shape.strokeBorder(holdFocused ? p.accent.opacity(0.6) : p.bayBorder, lineWidth: 1)
            }
            .opacity(holdDisabled ? 0.55 : 1)
            .contentShape(shape)
            .gesture(holdGesture)
            .focusable(!holdDisabled)
            .focusEffectDisabled()
            .focused($holdFocused)
            .onKeyPress(keys: [.space, .return], phases: [.down, .up]) { press in
                handleHoldKey(press)
            }
            .modifier(HoldPillAccessibilityModifier(semantics: semantics) {
                Self.performHoldAccessibilityActivate(
                    controls: controls,
                    latch: &latch,
                    holdDisabled: holdDisabled,
                    timerDisabled: timerDisabled
                )
            })
    }

    /// Separate Start and Stop button identities with explicit non-toggling actions so a Stop press
    /// crossing timer expiry can never restart a fresh timed hold (A-S5-36).
    @ViewBuilder
    private var timerPill: some View {
        let p = theme.palette
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if timed {
            Button(action: { Self.performTimedStop(controls: controls) }) {
                Text("Stop")
                    .consoleFont(12, weight: .medium)
                    .foregroundStyle(p.slabInk)
                    .frame(width: 60, height: 32)
                    .background(p.slab, in: shape)
                    .overlay {
                        shape.strokeBorder(p.bayBorder, lineWidth: 1)
                    }
                    .opacity(timerDisabled ? 0.55 : 1)
                    .contentShape(shape)
            }
            .id("ql-timer-stop")
            .buttonStyle(.plain)
            .disabled(timerDisabled)
            .accessibilityLabel("Stop Quick Listen")
        } else {
            Button(action: { Self.performTimedStart(controls: controls, disabled: timerDisabled) }) {
                Text("10 sec")
                    .consoleFont(12, weight: .medium)
                    .foregroundStyle(p.accent)
                    .frame(width: 60, height: 32)
                    .background(p.bay, in: shape)
                    .overlay {
                        shape.strokeBorder(p.bayBorder, lineWidth: 1)
                    }
                    .opacity(timerDisabled ? 0.55 : 1)
                    .contentShape(shape)
            }
            .id("ql-timer-start")
            .buttonStyle(.plain)
            .disabled(timerDisabled)
            .accessibilityLabel("Quick Listen for ten seconds")
        }
    }

    private var holdGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($pointerGestureActive) { _, state, _ in
                state = true
            }
            .onChanged { _ in
                let canStart = !holdDisabled && !controls.busy && controls.quickSource == nil
                if latch.pointerChanged(canStart: canStart) {
                    controls.begin(.panel)
                }
            }
            .onEnded { _ in
                if latch.pointerEnded() {
                    releasePanelHold()
                }
            }
    }

    private func handleHoldKey(_ press: KeyPress) -> KeyPress.Result {
        let key: QuickListenHoldKey
        if press.key == .space {
            key = .space
        } else if press.key == .return {
            key = .enter
        } else {
            return .ignored
        }
        if press.phase == .down {
            let canStart = !holdDisabled && !controls.busy && controls.quickSource == nil
            if latch.keyDown(key, canStart: canStart) {
                controls.begin(.panel)
            }
            return .handled
        }
        if press.phase == .up && latch.keyboardLatched {
            if latch.keyUp(key) {
                releasePanelHold()
            }
            return .handled
        }
        return .ignored
    }

    @MainActor
    package static func performTimedStop(controls: SceneController) {
        if controls.quickSource == .timed {
            controls.release()
        }
    }

    @MainActor
    package static func performHoldAccessibilityActivate(
        controls: SceneController,
        latch: inout QuickListenGestureLatch,
        holdDisabled: Bool,
        timerDisabled: Bool
    ) {
        if controls.quickSource == .panel {
            // Preserve physical pointer/keyboard latches so continued movement or key repeats
            // cannot rearm a fresh hold before physical release (A-S5-51).
            _ = latch.cancelActiveHold(clearLatches: false)
            controls.release()
        } else if controls.quickSource == nil && !holdDisabled && !timerDisabled {
            performTimedStart(controls: controls, disabled: timerDisabled)
        }
    }

    @MainActor
    package static func performTimedStart(controls: SceneController, disabled: Bool) {
        guard !disabled, !controls.busy, controls.quickSource == nil else { return }
        controls.begin(.timed)
    }

    private func releasePanelHold() {
        if controls.quickSource == .panel { controls.release() }
    }
}

private struct HoldPillAccessibilityModifier: ViewModifier {
    let semantics: QuickListenControls.HoldAccessibilitySemantics
    let activate: () -> Void

    func body(content: Content) -> some View {
        if semantics.exposesActivateAction {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(semantics.label)
                .accessibilityHint(semantics.hint)
                .accessibilityAction(.default, activate)
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(semantics.label)
                .accessibilityHint(semantics.hint)
        }
    }
}
