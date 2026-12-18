import AppKit
import SwiftUI
import MuffleLink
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
        size.available = 1050
        let host = NSHostingController(rootView: SizedPanel(size: size, controller: controller))
        host.safeAreaRegions = []
        host.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        let roomy = host.sizeThatFits(in: CGSize(width: 320, height: 1500))
        #expect(roomy.width == 320)
        #expect(roomy.height < 800)
        #expect(roomy.height > 450)
        size.available = 360
        try await Task.sleep(for: .milliseconds(50))
        host.view.layoutSubtreeIfNeeded()
        let compact = host.sizeThatFits(in: CGSize(width: 320, height: 1500))
        #expect(compact.height == 380)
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
        controller.setLocked(true)
        try await settled { !controller.busy }
        #expect(controller.model.state.noise == initial)
        #expect(controller.selected == walking.id)
        controller.apply(controller.library.scenes[0])
        #expect(!controller.busy)
        #expect(controller.selected == walking.id)
    }
}
