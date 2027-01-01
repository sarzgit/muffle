import AppKit
import BloodBridge
import BloodMuffle
import MuffleLink
import MuffleWire
import Observation
import SwiftUI

@MainActor @Observable
final class SceneController {
    let model: HeadsetModel
    let library: SceneLibrary
    let metrics: ListeningMetrics
    let shortcuts: ShortcutCenter
    private let markerDefaults: UserDefaults?
    let sample: Bool
    let panel = PanelVisibility()
    var sampleTheme = PanelTheme.crema
    var showHistory = false {
        didSet { if showHistory { panel.invalidateEdits() } }
    }
    var manageTab: ManageTab = .scenes
    private(set) var active: UUID?
    private(set) var applying: UUID? {
        didSet { if applying != nil { panel.invalidateEdits() } }
    }
    enum IssueToken: Hashable {
        case action(UInt32)
        case interruption(UInt32)
        case shortcut(UInt32)
    }

    @ObservationIgnored private var issueGenerationCounter: UInt32 = 0
    private var actionIssueGeneration: UInt32 = 0
    private var interruptionIssueGeneration: UInt32 = 0
    private var actionIssue: String?
    /// Dedicated Quick Listen interruption warning preserved across unrelated action failures
    /// so dismissing an unrelated error can never acknowledge an unresolved interruption (A7-S2-07).
    private var interruptionIssue: String?

    private func nextIssueGeneration() -> UInt32 {
        issueGenerationCounter &+= 1
        if issueGenerationCounter == 0 { issueGenerationCounter = 1 }
        return issueGenerationCounter
    }

    /// Currently displayed dismissible issue bound to a monotonically advancing layer token (A-S5-35).
    var displayedIssue: (text: String, token: IssueToken)? {
        if let actionIssue { return (actionIssue, .action(actionIssueGeneration)) }
        if let interruptionIssue { return (interruptionIssue, .interruption(interruptionIssueGeneration)) }
        guard shortcuts.needsAttention else { return nil }
        return (
            "A shortcut is unavailable. Change or clear it in Manage > Shortcuts.",
            .shortcut(shortcuts.attentionGeneration)
        )
    }

    var issue: String? { displayedIssue?.text }
    @ObservationIgnored private var sceneTask: Task<Void, Never>?
    private(set) var quickSource: HoldSource? {
        didSet { if quickSource != nil { panel.invalidateEdits() } }
    }
    private(set) var locked = false
    var overlay: Bool {
        didSet {
            if !sample { (markerDefaults ?? .standard).set(overlay, forKey: "SceneOverlay") }
            if !overlay { feedback.hide() }
        }
    }

    enum HoldSource { case panel, shortcut, timed }
    @ObservationIgnored private let feedback = SceneFeedback()
    @ObservationIgnored private var manageWindow: NSWindow?
    @ObservationIgnored private var deviceRevision = 0
    @ObservationIgnored private var lockRevision = 0
    @ObservationIgnored private var holdID: UUID?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var recovery: Task<Bool, Never>?
    @ObservationIgnored private var beginning: Task<Void, Never>?
    @ObservationIgnored private var starting = false
    /// Latched when an interrupted hold or persisted startup marker has not yet been acknowledged
    /// by the user. A subsequent hold cannot start or clear `QuickListenInterrupted.v1` until
    /// `dismissIssue()` explicitly acknowledges it (A6-S2-05).
    @ObservationIgnored private var unresolvedInterruption = false
    private static let interrupted = "QuickListenInterrupted.v1"

    init(model: HeadsetModel, sample: Bool = false, shortcuts: ShortcutCenter? = nil,
         markerDefaults: UserDefaults? = nil, sampleMetrics: ListeningMetrics? = nil,
         library: SceneLibrary? = nil, metrics: ListeningMetrics? = nil) {
        self.shortcuts = shortcuts ?? ShortcutCenter(sample: sample)
        self.markerDefaults = markerDefaults ?? (sample ? nil : .standard)
        self.model = model
        self.sample = sample
        self.library = library ?? SceneLibrary(file: sample ? nil : SceneLibrary.location)
        self.metrics = metrics ?? (sample ? (sampleMetrics ?? ListeningMetrics(sample: true)) : ListeningMetrics())
        let overlayDefaults = markerDefaults ?? .standard
        overlay = sample || overlayDefaults.object(forKey: "SceneOverlay") as? Bool ?? true
        if self.markerDefaults?.bool(forKey: Self.interrupted) == true {
            unresolvedInterruption = true
            interruptionIssueGeneration = nextIssueGeneration()
            interruptionIssue = "Quick Listen was interrupted. Check the noise setting before continuing."
        }
    }

    var supported: Bool { model.isConnected && model.profile == .wh1000xm6 }
    var busy: Bool { applying != nil || quickSource != nil || model.actionBusy }

    var selected: UUID? {
        let controlState = model.liveControlState
        guard supported, !busy, let scene = library.scenes.first(where: { $0.id == active }),
              scene.matches(controlState) else { return nil }
        let pending = scene.diff(against: controlState)
        guard pending.noise == nil, pending.preset == nil, pending.dsee == nil else { return nil }
        return scene.id
    }

    func start() {
        watchConfirmation()
        guard !sample else { return }
        model.onDeviceChange = { [weak self] address in
            guard let self else { return }
            deviceRevision += 1
            active = nil
            metrics.connect(address: supported ? address : nil)
            if address != nil && supported { metrics.updateConnectedDeviceLabel(model.profile.id) }
            if quickSource != nil { release() }
        }
        model.onBatterySample = { [weak self] battery in
            guard let self, supported else { return }
            metrics.sampleBattery(battery)
        }
        model.onInvalidBatterySample = { [weak self] in self?.metrics.invalidateBatterySample() }
        metrics.onInvalidateBatteryReads = { [weak self] in self?.model.invalidateBatteryReads() }
        metrics.onCancelBatteryRefresh = { [weak self] in self?.model.cancelBatteryRefresh() }
        metrics.onRefreshBattery = { [weak self] in
            guard let self, supported else { return }
            model.refreshBattery()
        }
        shortcuts.onEvent = { [weak self] id, down in self?.shortcut(id, down: down) }
        shortcuts.beforeRecording = { [weak self] in
            guard let self else { return false }
            guard await finishHold() else { return false }
            return !busy && !locked
        }
        updateShortcuts()
    }

    private func watchConfirmation() {
        withObservationTracking {
            if let active, quickSource == nil, applying == nil,
               let scene = library.scenes.first(where: { $0.id == active }),
               !scene.matches(model.liveControlState) {
                self.active = nil
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.watchConfirmation() }
        }
    }

    func setLocked(_ value: Bool) {
        if value {
            lockRevision += 1
            panel.invalidateEdits()
        }
        locked = value
        if value {
            sceneTask?.cancel()
            feedback.hide()
            release()
        }
        if !sample { shortcuts.setLocked(value) }
    }

    func stop() {
        sceneTask?.cancel()
        feedback.hide()
        if !sample { shortcuts.stop() }
        metrics.stop()
    }

    func save(_ scenes: [ListeningScene]) -> Bool {
        guard !busy else { return false }
        let prior = library.scenes.first { $0.id == active }
        guard library.save(scenes) else { return false }
        if scenes.first(where: { $0.id == active }) != prior { active = nil }
        if !sample {
            let ids = Set(scenes.map(\.shortcutID))
            for key in shortcuts.bindings.keys where key.hasPrefix("scene.") && !ids.contains(key) {
                shortcuts.clear(key)
            }
            updateShortcuts()
        }
        return true
    }

    private func updateShortcuts() {
        let actions = library.scenes.map { ShortcutAction(id: $0.shortcutID, title: $0.name) }
        shortcuts.update(actions: actions + [
            ShortcutAction(id: "noise.off", title: "Noise control off"),
            ShortcutAction(id: "noise.cancel", title: "Noise cancelling"),
            ShortcutAction(id: "noise.ambient", title: "Ambient Sound"),
            ShortcutAction(id: "listen", title: "Quick Listen (hold)")
        ])
    }

    /// Injectable Blood hold-transition stepper for fault-injection tests (A5-S2-04, N5-S2-02).
    package typealias QuickListenHoldStepper = (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) throws -> muffle_core_session_QuickListenHoldDecision
    @ObservationIgnored package var quickListenHoldStepper: QuickListenHoldStepper?
    @ObservationIgnored package var timedHoldDurationOverride: Duration?

    private static func holdSourceCode(_ source: HoldSource?) -> UInt8 {
        switch source {
        case nil: 0
        case .panel: 1
        case .shortcut: 2
        case .timed: 3
        }
    }

    private func stepQuickListenHold(event: UInt8) throws -> muffle_core_session_QuickListenHoldDecision {
        let src = Self.holdSourceCode(quickSource)
        let hasHold: UInt8 = holdID != nil ? 1 : 0
        let isStarting: UInt8 = starting ? 1 : 0
        let isRecovering: UInt8 = recovery != nil ? 1 : 0
        let isLocked: UInt8 = locked ? 1 : 0
        let isSupported: UInt8 = supported ? 1 : 0
        let isBusy: UInt8 = busy ? 1 : 0
        let needsRec: UInt8 = model.quickListenNeedsRecovery ? 1 : 0
        if let stepper = quickListenHoldStepper {
            return try stepper(event, src, hasHold, isStarting, isRecovering, isLocked, isSupported, isBusy, needsRec)
        }
        return try BloodRuntime.call {
            muffle_session_step_quick_listen_hold(
                event, src, hasHold, isStarting, isRecovering, isLocked, isSupported, isBusy, needsRec
            )
        }
    }

    /// Injectable Blood shortcut router for fault-injection tests (A-S3-03).
    @ObservationIgnored package var shortcutRouter: ((String) throws -> BloodScenesBridge.ShortcutRoute)?
    /// Injectable SceneApplication launcher for non-sample fault-injection tests (A-S3-10).
    @ObservationIgnored package var applicationLauncher: (@MainActor (SceneApplication, @MainActor () -> Bool) async throws -> Void)?

    private static func independentSwiftRoute(for id: String) -> BloodScenesBridge.ShortcutRoute {
        switch id {
        case "listen": return .listen
        case "noise.off": return .noiseMode(.off, title: "Noise control off")
        case "noise.cancel": return .noiseMode(.noiseCancelling, title: "Noise cancelling")
        case "noise.ambient": return .noiseMode(.ambient, title: "Ambient Sound")
        default:
            if id.hasPrefix("scene."), id.count > 6 { return .scene }
            return .unknown
        }
    }

    func shortcut(_ id: String, down: Bool) {
        let expectedRoute = Self.independentSwiftRoute(for: id)
        let bloodRoute = try? (shortcutRouter?(id) ?? BloodScenesBridge.routeShortcutChecked(id))

        if !down {
            // Independent Swift ownership check for Quick Listen release (A-S3-03):
            // NEVER let a Blood routing trap or mismatched route strand an active "listen" shortcut hold!
            guard expectedRoute == .listen else { return }
            guard quickSource == .shortcut, holdID != nil, recovery == nil else { return }
            let routeAgreed = bloodRoute == .listen
            let decision = try? stepQuickListenHold(event: 3)
            let expectedShouldEnd = !starting
            let stepAgreed = decision != nil
                && decision?.allowed == 1
                && (decision?.should_end_action == 1) == expectedShouldEnd
            release(plannerAlreadyFailed: !(routeAgreed && stepAgreed))
            return
        }
        guard !locked else { return }
        // Key-down MUST match both Blood router and independent Swift expectation (A-S3-03).
        guard let bloodRoute, bloodRoute == expectedRoute else { return }
        switch bloodRoute {
        case .listen:
            begin(.shortcut)
        case .scene:
            if let scene = library.scenes.first(where: { $0.shortcutID == id }) { apply(scene) }
        case .noiseMode(let mode, let title):
            let setting = ListeningScene(name: title, glyph: .focus, mode: mode, voice: model.lastFocusOnVoice)
            apply(setting, isShortcutMode: true)
        case .unknown:
            return
        }
    }

    func apply(_ scene: ListeningScene, isShortcutMode: Bool = false) {
        guard canStart() else { return }
        guard isShortcutMode || library.scenes.contains(scene) else { return }
        // Plan target and diff through Blood and reconcile independently against the Swift scene BEFORE starting;
        // fail closed with zero setters and zero app launches (A-S3-10, A-S3-11).
        guard let plan = try? BloodScenesBridge.planApplicationChecked(
            scene, state: model.state, isShortcutMode: isShortcutMode
        ), plan.targetNoise == BloodScenesBridge.independentExpectedTarget(scene, current: model.state.noise) else {
            fail("Couldn't plan scene settings. Check your headphones and try again.")
            return
        }
        let token = deviceRevision
        let lock = lockRevision
        let glyph = isShortcutMode ? nil : scene.glyph
        let symbol: String
        switch scene.mode {
        case .off: symbol = "circle.slash"
        case .noiseCancelling: symbol = "waveform.slash"
        default: symbol = "ear"
        }
        applying = scene.id
        if !isShortcutMode { active = nil }
        feedback.show(scene.name, detail: "Applying…", glyph: glyph, symbol: symbol, persistent: true,
                      visible: overlay, announce: false)
        sceneTask = Task {
            defer { applying = nil; sceneTask = nil }
            guard token == deviceRevision, lock == lockRevision, !locked else { feedback.hide(); return }
            do {
                // Pass Blood's validated target noise plus requested Scene fields to HeadsetAction, which retains
                // independent Stage 2 fresh hardware preflight reads, capability gating, and full combination confirmation.
                try await model.applyScene(noise: plan.targetNoise, preset: scene.preset,
                                           dsee: scene.dsee, useStoredLevel: isShortcutMode)
                let matched = isShortcutMode
                    ? model.state.noise?.mode == scene.mode
                    : (scene.matches(model.state) && BloodScenesBridge.independentMatches(scene, state: model.state))
                guard token == deviceRevision, lock == lockRevision, !locked, supported, matched else {
                    fail("Settings changed. Check your headphones and try again.")
                    return
                }
                if !isShortcutMode { active = scene.id }
                if !sample, let application = scene.application {
                    do {
                        let whileCurrent: @MainActor () -> Bool = { [self] in
                            token == deviceRevision && lock == lockRevision && !locked
                                && supported && scene.matches(model.state)
                                && BloodScenesBridge.independentMatches(scene, state: model.state)
                        }
                        if let launcher = applicationLauncher {
                            try await launcher(application, whileCurrent)
                        } else {
                            try await application.launch(whileCurrent: whileCurrent)
                        }
                    } catch is CancellationError {
                        fail("Scene interrupted. Check the current settings before opening the app.")
                        return
                    } catch { fail("Headphones updated. \(error.localizedDescription)"); return }
                }
                guard token == deviceRevision, lock == lockRevision, !locked else { return }
                feedback.show(scene.name, detail: "Settings applied", glyph: glyph, symbol: symbol, visible: overlay)
            } catch { fail(error.localizedDescription) }
        }
    }

    private func canStart() -> Bool {
        guard !locked else { return false }
        guard supported else { fail("Connect your WH-1000XM6 to use this control."); return false }
        guard !busy else { fail("Another change is in progress. Try again when it finishes."); return false }
        return true
    }

    /// Validates that the dismissal target still matches the currently displayed issue token so a press
    /// started on an unrelated error cannot acknowledge a replacement Quick Listen warning (A-S5-35).
    @discardableResult
    func dismissIssue(expected token: IssueToken) -> Bool {
        guard let current = displayedIssue, current.token == token else { return false }
        dismissIssue()
        return true
    }

    func dismissIssue() {
        // Dismiss ONLY the currently displayed issue layer (A7-S2-07):
        // 1. An unrelated action error clears only itself while preserving any unresolved interruption.
        // 2. The Quick Listen interruption warning is acknowledged only when it is the active issue,
        //    and when `model.quickListenNeedsRecovery` is set, only after a newly verified WH-1000XM6
        //    session connects so the failed session's restoration prohibition stays intact (A9-S2-05).
        if actionIssue != nil {
            actionIssue = nil
            return
        }
        if interruptionIssue != nil {
            guard quickSource == nil else { return }
            if model.quickListenNeedsRecovery {
                guard model.acknowledgeQuickListenRecovery() else {
                    interruptionIssueGeneration = nextIssueGeneration()
                    interruptionIssue = "Quick Listen was interrupted. Reconnect your WH-1000XM6 and check the noise setting before dismissing."
                    return
                }
            }
            interruptionIssue = nil
            unresolvedInterruption = false
            markerDefaults?.removeObject(forKey: Self.interrupted)
            return
        }
        shortcuts.dismissUnavailable()
    }

    private func fail(_ message: String) {
        actionIssueGeneration = nextIssueGeneration()
        actionIssue = message
        guard !locked else { return }
        feedback.show("Check Muffle", detail: message, error: true, visible: overlay)
    }

    private func failInterruption(_ message: String) {
        interruptionIssueGeneration = nextIssueGeneration()
        interruptionIssue = message
        actionIssue = nil
        guard !locked else { return }
        feedback.show("Check Muffle", detail: message, error: true, visible: overlay)
    }

    func begin(_ source: HoldSource) {
        // Independent pure-Swift preconditions checked BEFORE consulting Blood (A5-S2-04, N5-S2-02, A6-S2-05).
        guard quickSource == nil, holdID == nil else { return }
        guard !locked else { return }
        if unresolvedInterruption || model.quickListenNeedsRecovery || markerDefaults?.bool(forKey: Self.interrupted) == true {
            unresolvedInterruption = true
            markerDefaults?.set(true, forKey: Self.interrupted)
            failInterruption("Quick Listen was interrupted. Check the noise setting before continuing.")
            return
        }
        guard supported else { fail("Connect your WH-1000XM6 to use this control."); return }
        guard !busy else { fail("Another change is in progress. Try again when it finishes."); return }

        let beginEvent: UInt8 = switch source {
        case .panel: 0
        case .shortcut: 1
        case .timed: 2
        }
        let expectedSource = Self.holdSourceCode(source)
        let expectedTimeout = source == .timed ? 10 : 30
        guard let decision = try? stepQuickListenHold(event: beginEvent),
              decision.allowed == 1,
              decision.next_source == expectedSource,
              Int(decision.timeout_seconds) == expectedTimeout,
              decision.fail_reason == 0 else {
            fail("Quick Listen couldn't start. Check your headphones and try again.")
            return
        }

        let id = UUID()
        holdID = id
        quickSource = source
        starting = true
        let revision = deviceRevision
        let sleepDuration: Duration = (source == .timed ? timedHoldDurationOverride : nil) ?? .seconds(expectedTimeout)
        markerDefaults?.set(true, forKey: Self.interrupted)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: sleepDuration)
            guard !Task.isCancelled, self?.holdID == id else { return }
            self?.release()
        }
        beginning = Task {
            guard holdID == id, recovery == nil, !locked, revision == deviceRevision else {
                starting = false
                return
            }
            starting = false
            do {
                try await model.beginQuickListen()
                guard holdID == id, recovery == nil, !locked, revision == deviceRevision else { return }
                feedback.show("Quick Listen", detail: "Ambient 20 · Focus on Voice", persistent: true, visible: overlay)
            } catch {
                guard holdID == id, recovery == nil else { return }
                active = nil
                _ = resetHold(preserveInterruptedMarker: model.quickListenNeedsRecovery)
                if model.quickListenNeedsRecovery {
                    failInterruption(error.localizedDescription)
                } else {
                    fail(error.localizedDescription)
                }
            }
        }
    }

    func release() {
        release(plannerAlreadyFailed: false)
    }

    private func release(plannerAlreadyFailed: Bool) {
        // Independent Swift ownership guard: never act without an active hold, and NEVER skip
        // restoration or silently succeed if Blood traps or returns a defective decision (A5-S2-04, N5-S2-02).
        guard holdID != nil, recovery == nil else { return }
        let expectedShouldEnd = !starting
        let decision = try? stepQuickListenHold(event: 4)
        let bloodAgreed = !plannerAlreadyFailed
            && decision != nil
            && decision?.allowed == 1
            && (decision?.should_end_action == 1) == expectedShouldEnd
        let revision = deviceRevision
        timeout?.cancel()
        feedback.hide()
        recovery = Task {
            var restoredOK = false
            var reportedFailure = false
            do {
                if expectedShouldEnd { try await model.endQuickListen() }
                await beginning?.value
                if revision == deviceRevision && supported {
                    restoredOK = true
                } else {
                    failInterruption("Quick Listen interrupted. Check your headphones’ noise setting.")
                    reportedFailure = true
                }
            } catch {
                active = nil
                failInterruption(error.localizedDescription)
                reportedFailure = true
            }
            let resetOK = resetHold(preserveInterruptedMarker: !bloodAgreed)
            if !bloodAgreed || !resetOK || model.quickListenNeedsRecovery {
                unresolvedInterruption = true
                markerDefaults?.set(true, forKey: Self.interrupted)
                if !reportedFailure {
                    failInterruption("Quick Listen interrupted. Check your headphones’ noise setting.")
                }
                return false
            }
            if restoredOK && !locked && expectedShouldEnd {
                feedback.show("Quick Listen ended", visible: overlay)
            }
            return restoredOK
        }
    }

    @discardableResult
    private func resetHold(preserveInterruptedMarker: Bool = false) -> Bool {
        let decision = try? stepQuickListenHold(event: 5)
        let expectedClear = !model.quickListenNeedsRecovery
        let bloodResetAgreed = decision != nil
            && decision?.allowed == 1
            && ((decision?.clear_interrupted_marker == 1) == expectedClear)
        if preserveInterruptedMarker || !expectedClear || !bloodResetAgreed {
            unresolvedInterruption = true
            markerDefaults?.set(true, forKey: Self.interrupted)
        } else if !unresolvedInterruption {
            markerDefaults?.removeObject(forKey: Self.interrupted)
        }
        timeout?.cancel()
        timeout = nil
        recovery = nil
        beginning = nil
        holdID = nil
        quickSource = nil
        return bloodResetAgreed
    }

    func finishHold() async -> Bool {
        let hadHold = holdID != nil
        let existingRecovery = recovery
        release()
        if let task = recovery ?? existingRecovery {
            return await task.value
        }
        return !hadHold
    }

    func closeManage() {
        guard let window = manageWindow, window.attachedSheet == nil else { return }
        window.performClose(nil)
    }

    package func isManageWindow(_ window: NSWindow) -> Bool {
        manageWindow === window
    }

    func manage(
        _ destination: ManageTab? = nil,
        loginItem: LoginItem? = nil,
        updates: UpdateController? = nil
    ) {
        if manageWindow?.attachedSheet == nil {
            manageTab.open(destination, metrics: metrics)
        }
        if manageWindow == nil {
            let root = ManageView(
                controller: self,
                loginItem: loginItem ?? AppDelegate.loginItem,
                updates: updates ?? AppDelegate.updates
            )
            let host = NSHostingController(rootView: root)
            host.sizingOptions = [.minSize]
            let window = NSWindow(contentViewController: host)
            window.title = "Muffle Settings"
            window.backgroundColor = Theme.nsGround
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.appearance = NSAppearance(named: .darkAqua)
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.isReleasedWhenClosed = false
            let available = NSScreen.main?.visibleFrame.height ?? 540
            window.setContentSize(NSSize(width: 560, height: min(470, max(360, available - 70))))
            window.center()
            manageWindow = window
        }
        if manageWindow?.isMiniaturized == true { manageWindow?.deminiaturize(nil) }
        manageWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
