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
    let shortcuts = ShortcutCenter()
    let sample: Bool
    var showHistory = false
    private(set) var active: UUID?
    private(set) var applying: UUID?
    private(set) var issue: String?
    private(set) var quickSource: HoldSource?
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

    init(model: HeadsetModel, sample: Bool = false) {
        self.model = model
        self.sample = sample
        library = SceneLibrary(file: sample ? nil : SceneLibrary.location)
        metrics = ListeningMetrics(sample: sample)
        overlay = sample || UserDefaults.standard.object(forKey: "SceneOverlay") as? Bool ?? true
        if !sample && UserDefaults.standard.bool(forKey: Self.interrupted) {
            issue = "Quick Listen was interrupted. Check the noise setting before continuing."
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
            if quickSource != nil { release() }
        }
        model.onBatterySample = { [weak self] battery in
            guard let self, supported else { return }
            metrics.sampleBattery(battery)
        }
        model.onInvalidBatterySample = { [weak self] in self?.metrics.invalidateBatterySample() }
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
        if value { lockRevision += 1 }
        locked = value
        if value {
            feedback.hide()
            release()
        }
        if !sample { shortcuts.setLocked(value) }
    }

    func stop() {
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

    private func shortcut(_ id: String, down: Bool) {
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
        let setting = ListeningScene(name: title, glyph: .focus, mode: mode,
                                     level: model.state.noise?.ambientLevel ?? 12, voice: model.lastFocusOnVoice)
        apply(setting, isShortcutMode: true)
    }

    func apply(_ scene: ListeningScene, isShortcutMode: Bool = false) {
        guard canStart(), scene.valid else { return }
        guard isShortcutMode || library.scenes.contains(scene) else { return }
        let token = deviceRevision
        let lock = lockRevision
        let glyph = isShortcutMode ? nil : scene.glyph
        applying = scene.id
        active = nil
        feedback.show(scene.name, detail: "Applying…", glyph: glyph, persistent: true,
                      visible: overlay, announce: false)
        Task {
            defer { applying = nil }
            guard token == deviceRevision, lock == lockRevision, !locked else { feedback.hide(); return }
            do {
                try await model.applyScene(noise: scene.target(current: model.state.noise), preset: scene.preset, dsee: scene.dsee)
                guard token == deviceRevision, lock == lockRevision, !locked, supported, scene.matches(model.state) else {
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
                feedback.show(scene.name, detail: "Settings applied", glyph: glyph, visible: overlay)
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
        issue = nil
        if !sample && quickSource == nil { UserDefaults.standard.removeObject(forKey: Self.interrupted) }
    }

    private func fail(_ message: String) {
        issue = message
        guard !locked else { return }
        feedback.show("Check Muffle", detail: message, error: true, visible: overlay)
    }

    func begin(_ source: HoldSource) {
        guard canStart() else { return }
        let id = UUID()
        holdID = id
        quickSource = source
        starting = true
        let revision = deviceRevision
        if !sample { UserDefaults.standard.set(true, forKey: Self.interrupted) }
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
                if !sample && !model.quickListenNeedsRecovery {
                    UserDefaults.standard.removeObject(forKey: Self.interrupted)
                }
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
                if !sample { UserDefaults.standard.removeObject(forKey: Self.interrupted) }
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

    func manage() {
        if manageWindow == nil {
            let root = ManageView(controller: self)
            let window = NSWindow(contentViewController: NSHostingController(rootView: root))
            window.title = "Manage Muffle"
            window.appearance = NSAppearance(named: .darkAqua)
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            manageWindow = window
        }
        manageWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
