import AppKit
@testable import MuffleLink
import MuffleWire
import Testing
@testable import MuffleApp

@MainActor
@Suite("Scene and Quick Listen integration")
struct SceneInteractionTests {
    private func settled(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    private func setup() async throws -> SceneController {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { model.isConnected }
        return controller
    }

    @Test("The actual menu window hugs the panel and caps its height on small displays")
    func menuWindowSize() async throws {
        let controller = try await setup()
        defer { controller.stop() }
        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: 404, targetHeight: 1094)
        #expect(size.available == 1050)
        let panel = NativePanelViewController(size: size, model: controller.model, loginItem: .offline(),
                                              controller: controller, showWindowChrome: true)
        let window = PanelWindow(contentRect: panel.view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = panel
        defer { window.close() }
        panel.prepareForDisplay()
        let roomy = window.frame.size
        #expect(roomy.width == 320)
        #expect(roomy.height < 800)
        #expect(roomy.height > 450)
        #expect(roomy.height == panel.naturalHeight + 20)
        #expect(panel.snapshotContentView.enclosingScrollView == nil)

        size.prepareForOpen(resetPosition: false, windowHeight: 404, targetHeight: 1094)
        #expect(size.available == 360)
        try await settled { window.frame.height == 380 }
        let scroll = try #require(panel.snapshotContentView.enclosingScrollView)
        #expect(scroll.frame == NSRect(x: 0, y: 20, width: 320, height: 360))
        #expect(scroll.documentView?.frame.height == roomy.height - 20)

        controller.showHistory = true
        size.prepareForOpen(resetPosition: true, windowHeight: 404, targetHeight: 1094)
        #expect(size.available == 1050)
        try await settled { window.frame.height > 380 && window.frame.height < roomy.height }
        #expect(window.frame.width == 320)
        #expect(panel.snapshotContentView.enclosingScrollView == nil)
        #expect(panel.snapshotContentView.subviews.contains { $0 is NativeHistoryPanelView && !$0.isHidden })
    }

    @Test("A global hold reports a competing Scene without starting a second operation")
    func busyShortcut() async throws {
        let headset = SampleHeadset(variant: "default")
        let transport = try #require(headset.coordinator)
        let send = try #require(transport.send)
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { model.isConnected }
        var resume: (() -> Void)?
        transport.send = { request, complete in resume = { send(request, complete) } }
        controller.apply(controller.library.scenes[2])
        try await settled { resume != nil }
        transport.send = send
        controller.shortcut("listen", down: true)
        #expect(controller.issue?.contains("in progress") == true)
        #expect(controller.quickSource == nil)
        resume?()
        try await settled { !controller.busy }
        #expect(controller.selected == controller.library.scenes[2].id)
    }

    @Test("Locking while applying a Scene suppresses every remaining setter", arguments: [0, 1])
    func lockDuringScene(_ allowed: Int) async throws {
        let headset = SampleHeadset(variant: "default")
        let transport = try #require(headset.coordinator)
        let send = try #require(transport.send)
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { model.isConnected }
        var setters = 0
        transport.send = { [weak controller] request, complete in
            if request.reply == nil { setters += 1 }
            send(request, complete)
            if setters == allowed { controller?.setLocked(true) }
        }
        controller.apply(controller.library.scenes[2])
        try await settled { !controller.busy }
        #expect(controller.locked)
        #expect(setters == allowed)
        #expect(controller.active == nil)
        #expect(model.state.equalizer?.preset == 0xA1)
    }

    @Test("Mode-only shortcuts preserve an unrelated Scene and clear a mismatched one")
    func shortcutSceneSelection() async throws {
        let controller = try await setup()
        defer { controller.stop() }
        let eq = ListeningScene(name: "Bass", glyph: .music, preset: 0x30)
        try #require(controller.save(controller.library.scenes + [eq]))
        controller.apply(eq)
        try await settled { controller.selected == eq.id }
        controller.shortcut("noise.ambient", down: true)
        try await settled { !controller.busy }
        #expect(controller.selected == eq.id)
        #expect(controller.model.state.noise?.mode == .ambient)
        controller.apply(controller.library.scenes[2])
        try await settled { !controller.busy }
        controller.shortcut("noise.cancel", down: true)
        try await settled { !controller.busy }
        #expect(controller.selected == nil)
    }

    @Test("Refusing preflight during release leaves no pending recovery marker")
    func releaseDuringRejectedPreflight() async throws {
        let suite = UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let headset = SampleHeadset(variant: "default")
        let transport = try #require(headset.coordinator)
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true, markerDefaults: store)
        defer { controller.stop() }
        controller.start()
        controller.overlay = false
        model.connect()
        try await settled { model.isConnected }
        var resume: HeadsetCoordinator.Completion?
        transport.send = { _, completion in resume = completion }
        controller.begin(.panel)
        try await settled { resume != nil }
        #expect(store.bool(forKey: "QuickListenInterrupted.v1"))
        controller.release()
        await Task.yield()
        resume?(.failure(HeadsetError.notConfirmed))
        try await settled { !controller.busy }
        #expect(!store.bool(forKey: "QuickListenInterrupted.v1"))
        #expect(!model.quickListenNeedsRecovery)
    }

    @Test func sharedModeAndManualDivergence() async throws {
        let controller = try await setup()
        defer { controller.stop() }
        let scenes = controller.library.scenes
        #expect(controller.selected == nil)
        for scene in scenes.prefix(2) {
            controller.apply(scene)
            try await settled { !controller.busy }
            #expect(controller.selected == scene.id)
            #expect(controller.model.state.noise?.mode == .noiseCancelling)
            #expect(controller.model.state.equalizer?.preset == scene.preset)
        }
        controller.model.selectPreset(0)
        try await settled { controller.active == nil }
        controller.model.selectPreset(0x30)
        try await settled { controller.model.state.equalizer?.preset == 0x30 }
        #expect(controller.selected == nil)
    }

    @Test func holdReleaseAndLock() async throws {
        let controller = try await setup()
        defer { controller.stop() }
        let walking = controller.library.scenes[2]
        controller.apply(walking)
        try await settled { controller.selected == walking.id }
        let initial = controller.model.state.noise
        controller.begin(.panel)
        controller.release()
        try await settled { !controller.busy }
        #expect(controller.model.state.noise == initial)
        controller.begin(.timed)
        try await settled { controller.model.quickListening }
        #expect(controller.selected == nil)
        #expect(controller.model.state.noise?.ambientLevel == 20)
        controller.begin(.panel)
        #expect(controller.issue == nil)
        #expect(controller.quickSource == .timed)
        controller.setLocked(true)
        try await settled { !controller.busy }
        #expect(controller.model.state.noise == initial)
        #expect(controller.selected == walking.id)
        controller.apply(controller.library.scenes[0])
        #expect(!controller.busy)
        #expect(controller.selected == walking.id)
    }
}
