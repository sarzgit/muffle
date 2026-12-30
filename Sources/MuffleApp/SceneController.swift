import AppKit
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
    private var actionIssue: String?
    var issue: String? {
        if let actionIssue { return actionIssue }
        guard shortcuts.needsAttention else { return nil }
        return "A shortcut is unavailable. Change or clear it in Manage > Shortcuts."
    }
    @ObservationIgnored private var sceneTask: Task<Void, Never>?
    private(set) var quickSource: HoldSource? {
        didSet { if quickSource != nil { panel.invalidateEdits() } }
    }
    private(set) var locked = false
    var overlay: Bool {
        didSet {
            if !sample { UserDefaults.standard.set(overlay, forKey: "SceneOverlay") }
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
    private static let interrupted = "QuickListenInterrupted.v1"

    init(model: HeadsetModel, sample: Bool = false, shortcuts: ShortcutCenter? = nil,
         markerDefaults: UserDefaults? = nil, sampleMetrics: ListeningMetrics? = nil) {
        self.shortcuts = shortcuts ?? ShortcutCenter(sample: sample)
        self.markerDefaults = sample ? markerDefaults : .standard
        self.model = model
        self.sample = sample
        library = SceneLibrary(file: sample ? nil : SceneLibrary.location)
        metrics = sample ? (sampleMetrics ?? ListeningMetrics(sample: true)) : ListeningMetrics()
        overlay = sample || UserDefaults.standard.object(forKey: "SceneOverlay") as? Bool ?? true
        if self.markerDefaults?.bool(forKey: Self.interrupted) == true {
            actionIssue = "Quick Listen was interrupted. Check the noise setting before continuing."
        }
    }

    var supported: Bool { model.isConnected && model.profile == .wh1000xm6 }
    var busy: Bool { applying != nil || quickSource != nil || model.actionBusy }

    var selected: UUID? {
        guard supported, !busy, let scene = library.scenes.first(where: { $0.id == active }),
              scene.matches(model.state) else { return nil }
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
               !scene.matches(model.state) {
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

    func shortcut(_ id: String, down: Bool) {
        if !down {
            if id == "listen" && quickSource == .shortcut { release() }
            return
        }
        guard !locked else { return }
        if id == "listen" { begin(.shortcut); return }
        if let scene = library.scenes.first(where: { $0.shortcutID == id }) { apply(scene); return }
        let mode: NoiseMode
        let title: String
        switch id {
        case "noise.off": mode = .off; title = "Noise control off"
        case "noise.cancel": mode = .noiseCancelling; title = "Noise cancelling"
        case "noise.ambient": mode = .ambient; title = "Ambient Sound"
        default: return
        }
        let setting = ListeningScene(name: title, glyph: .focus, mode: mode, voice: model.lastFocusOnVoice)
        apply(setting, isShortcutMode: true)
    }

    func apply(_ scene: ListeningScene, isShortcutMode: Bool = false) {
        guard canStart(), scene.valid else { return }
        guard isShortcutMode || library.scenes.contains(scene) else { return }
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
                try await model.applyScene(noise: scene.target(current: model.state.noise), preset: scene.preset,
                                           dsee: scene.dsee, useStoredLevel: isShortcutMode)
                let matched = isShortcutMode ? model.state.noise?.mode == scene.mode : scene.matches(model.state)
                guard token == deviceRevision, lock == lockRevision, !locked, supported, matched else {
                    fail("Settings changed. Check your headphones and try again.")
                    return
                }
                if !isShortcutMode { active = scene.id }
                if !sample, let application = scene.application {
                    do {
                        try await application.launch {
                            token == deviceRevision && lock == lockRevision && !locked
                                && supported && scene.matches(model.state)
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

    func dismissIssue() {
        if actionIssue == nil { shortcuts.dismissUnavailable() }
        actionIssue = nil
        if quickSource == nil { markerDefaults?.removeObject(forKey: Self.interrupted) }
    }

    private func fail(_ message: String) {
        actionIssue = message
        guard !locked else { return }
        feedback.show("Check Muffle", detail: message, error: true, visible: overlay)
    }

    func begin(_ source: HoldSource) {
        guard quickSource == nil, canStart() else { return }
        let id = UUID()
        holdID = id
        quickSource = source
        starting = true
        let revision = deviceRevision
        markerDefaults?.set(true, forKey: Self.interrupted)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(source == .timed ? 10 : 30))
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
                resetHold()
                fail(error.localizedDescription)
            }
        }
    }

    func release() {
        guard holdID != nil, recovery == nil else { return }
        let early = starting
        let revision = deviceRevision
        timeout?.cancel()
        feedback.hide()
        recovery = Task {
            defer { resetHold() }
            do {
                if !early { try await model.endQuickListen() }
                await beginning?.value
                guard revision == deviceRevision && supported else {
                    fail("Quick Listen interrupted. Check your headphones’ noise setting.")
                    return false
                }
                if !locked && !early { feedback.show("Quick Listen ended", visible: overlay) }
                return true
            } catch {
                active = nil
                fail(error.localizedDescription)
                return false
            }
        }
    }

    private func resetHold() {
        if !model.quickListenNeedsRecovery { markerDefaults?.removeObject(forKey: Self.interrupted) }
        timeout?.cancel()
        timeout = nil
        recovery = nil
        beginning = nil
        holdID = nil
        quickSource = nil
    }

    func finishHold() async -> Bool {
        release()
        return await recovery?.value ?? true
    }

    func closeManage() {
        guard let window = manageWindow, window.attachedSheet == nil else { return }
        window.performClose(nil)
    }

    func manage(_ destination: ManageTab? = nil) {
        if manageWindow?.attachedSheet == nil {
            manageTab.open(destination, metrics: metrics)
        }
        if manageWindow == nil {
            let root = ManageView(controller: self)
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
