import AppKit
import BloodBridge
import BloodMuffle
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
        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controller = SceneController(model: model, sample: true)
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { model.isConnected }
        return controller
    }

    @Test("The actual menu window hugs the Crema panel and caps its height on small displays")
    func menuWindowSize() async throws {
        let controller = try await setup()
        defer { controller.stop() }
        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: 404, targetHeight: 1094)
        #expect(size.available == 1050)
        let panel = CremaWindowController(size: size, loginItem: .offline(), controller: controller)
        let window = PanelWindow(contentRect: NSRect(x: 0, y: 0, width: 398, height: 160),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = panel
        defer { window.close() }
        panel.prepareForDisplay()
        try await settled {
            panel.view.layoutSubtreeIfNeeded()
            return panel.fittedWindowHeight > 300
        }
        let roomy = window.frame.size
        #expect(roomy.width >= 398)
        #expect(roomy.height < 800)
        #expect(roomy.height > 300)
        #expect(roomy.height == panel.fittedWindowHeight)

        size.prepareForOpen(resetPosition: false, windowHeight: 244, targetHeight: 1094)
        #expect(size.available == 200)
        try await settled {
            panel.view.layoutSubtreeIfNeeded()
            return window.frame.height == 200
        }
        let scroll = try #require(panel.view as? NSScrollView)
        #expect(scroll.documentView?.frame.height ?? 0 >= roomy.height)

        controller.showHistory = true
        size.prepareForOpen(resetPosition: true, windowHeight: 244, targetHeight: 1094)
        #expect(size.available == 1050)
        try await settled {
            panel.view.layoutSubtreeIfNeeded()
            return window.frame.height > 200
        }
        #expect(window.frame.width >= 398)
        #expect(controller.showHistory)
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

    @Test("Quick Listen hold stepper fault injection enforces Swift invariants and never strands Ambient 20 or silently returns true (A5-S2-04, N5-S2-02)")
    func quickListenHoldStepperFaultInjection() async throws {
        let suite = "muffle.test.ql.fault.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }

        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controller = SceneController(model: model, sample: true, markerDefaults: store)
        defer { controller.stop() }
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { model.isConnected }
        let initial = controller.model.state.noise

        // 1. Corrupted Blood decision during begin (wrong timeout = 0, or Blood trap) -> refused, zero hold started
        controller.quickListenHoldStepper = { _, _, _, _, _, _, _, _, _ in
            muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 1, timeout_seconds: 0, should_end_action: 0,
                clear_interrupted_marker: 0, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        controller.begin(.panel)
        #expect(controller.quickSource == nil)
        #expect(controller.issue != nil)

        // 2. Defective allowed == 1 while locked -> Swift independently blocks begin
        controller.setLocked(true)
        controller.quickListenHoldStepper = { _, _, _, _, _, _, _, _, _ in
            muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 1, timeout_seconds: 30, should_end_action: 0,
                clear_interrupted_marker: 0, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        controller.begin(.panel)
        #expect(controller.quickSource == nil)
        controller.setLocked(false)
        controller.dismissIssue()
        controller.quickListenHoldStepper = nil

        // 3. Blood trap during active release() -> headphones STILL restore, marker preserved, issue visible, finishHold() == false!
        controller.begin(.panel)
        try await settled { controller.model.quickListening }
        #expect(controller.model.state.noise?.ambientLevel == 20)
        controller.quickListenHoldStepper = { event, _, _, _, _, _, _, _, _ in
            if event == 4 { throw BloodTrapError(code: 33, message: "release trap") }
            return muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 0, timeout_seconds: 0, should_end_action: 0,
                clear_interrupted_marker: 1, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        let trapFinish = await controller.finishHold()
        #expect(trapFinish == false)
        #expect(controller.model.state.noise == initial)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)
        controller.quickListenHoldStepper = nil
        controller.dismissIssue()

        // 4. Defective should_end_action == 0 during active release -> STILL restores, preserves marker, reports failure, returns false!
        controller.begin(.panel)
        try await settled { controller.model.quickListening }
        controller.quickListenHoldStepper = { event, _, _, _, _, _, _, _, _ in
            if event == 4 {
                return muffle_core_session_QuickListenHoldDecision(
                    allowed: 1, next_source: 1, timeout_seconds: 0, should_end_action: 0,
                    clear_interrupted_marker: 0, fail_reason: 0, pad0: 0, pad1: 0
                )
            }
            return muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 0, timeout_seconds: 0, should_end_action: 0,
                clear_interrupted_marker: 1, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        let badDecisionFinish = await controller.finishHold()
        #expect(badDecisionFinish == false)
        #expect(controller.model.state.noise == initial)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)
        controller.quickListenHoldStepper = nil
        controller.dismissIssue()

        // 5. Blood trap during timed hold timeout -> timeout STILL restores headphones, preserves marker, sets issue!
        controller.timedHoldDurationOverride = .milliseconds(40)
        controller.begin(.timed)
        try await settled { controller.model.quickListening }
        controller.quickListenHoldStepper = { _, _, _, _, _, _, _, _, _ in
            throw BloodTrapError(code: 34, message: "timeout release trap")
        }
        try await settled { !controller.busy && controller.quickSource == nil }
        #expect(controller.model.state.noise == initial)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)
        controller.quickListenHoldStepper = nil
        controller.timedHoldDurationOverride = nil
        controller.dismissIssue()

        // 6. Blood trap during setLocked(true) while holding shortcut -> STILL restores, preserves marker, sets issue!
        controller.begin(.shortcut)
        try await settled { controller.model.quickListening }
        controller.quickListenHoldStepper = { _, _, _, _, _, _, _, _, _ in
            throw BloodTrapError(code: 35, message: "lock release trap")
        }
        controller.setLocked(true)
        try await settled { !controller.busy && controller.quickSource == nil }
        #expect(controller.model.state.noise == initial)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)
        controller.setLocked(false)
        controller.quickListenHoldStepper = nil
        controller.dismissIssue()

        // 7. Blood trap on reset (event 5) -> preserves marker, reports issue, finishHold() == false!
        controller.begin(.panel)
        try await settled { controller.model.quickListening }
        controller.quickListenHoldStepper = { event, _, _, _, _, _, _, _, _ in
            if event == 5 { throw BloodTrapError(code: 36, message: "reset trap") }
            return muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 1, timeout_seconds: 0, should_end_action: 1,
                clear_interrupted_marker: 0, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        let resetTrapFinish = await controller.finishHold()
        #expect(resetTrapFinish == false)
        #expect(controller.model.state.noise == initial)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)
        controller.quickListenHoldStepper = nil
        controller.dismissIssue()

        // 8. Blood trap on shortcut("listen", down: false) -> STILL restores, preserves marker, sets issue!
        controller.begin(.shortcut)
        try await settled { controller.model.quickListening }
        controller.quickListenHoldStepper = { event, _, _, _, _, _, _, _, _ in
            if event == 3 { throw BloodTrapError(code: 37, message: "shortcut up trap") }
            return muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 2, timeout_seconds: 0, should_end_action: 1,
                clear_interrupted_marker: 1, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        controller.shortcut("listen", down: false)
        try await settled { !controller.busy && controller.quickSource == nil }
        #expect(controller.model.state.noise == initial)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)
    }

    @Test("Unacknowledged interrupted Quick Listen marker cannot be erased by a subsequent hold (no-op Ambient 20 or rejected preflight) (A6-S2-05)")
    func unresolvedInterruptionCannotBeErasedBySubsequentHold() async throws {
        let suite = "muffle.test.ql.unack.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }

        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controller = SceneController(model: model, sample: true, markerDefaults: store)
        defer { controller.stop() }
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { model.isConnected }

        // 1. Trigger an interrupted hold via Blood trap during release (leaving QuickListenInterrupted.v1 = true)
        controller.begin(.panel)
        try await settled { controller.model.quickListening }
        controller.quickListenHoldStepper = { event, _, _, _, _, _, _, _, _ in
            if event == 4 { throw BloodTrapError(code: 44, message: "release fault") }
            return muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 0, timeout_seconds: 0, should_end_action: 0,
                clear_interrupted_marker: 1, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        #expect(await controller.finishHold() == false)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        controller.quickListenHoldStepper = nil

        // 2. Put headset into Ambient 20 + Voice (a would-be no-op second hold!) and attempt a second hold WITHOUT dismissing!
        model.setNoise(NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 20))
        try await settled { model.state.noise?.ambientLevel == 20 }
        controller.begin(.panel)
        #expect(controller.quickSource == nil)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)

        // 3. Even a freshly constructed controller reading the persisted startup marker refuses unacknowledged holds!
        let restarted = SceneController(model: model, sample: true, markerDefaults: store)
        defer { restarted.stop() }
        restarted.overlay = false
        restarted.start()
        #expect(restarted.issue != nil)
        restarted.begin(.timed)
        #expect(restarted.quickSource == nil)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)

        // 4. Only after explicit user acknowledgement (dismissIssue) can a new hold start and clear cleanly!
        restarted.dismissIssue()
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == false)
        restarted.begin(.panel)
        try await settled { restarted.model.quickListening }
        #expect(await restarted.finishHold() == true)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == false)
    }

    @Test("Dismissing an unrelated action failure preserves an unresolved Quick Listen interruption warning until explicitly acknowledged (A7-S2-07)")
    func dismissingUnrelatedFailureCannotAcknowledgeInterruption() async throws {
        let suiteName = "muffle.ql.unrelated.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }

        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true, markerDefaults: store)
        defer { controller.stop() }
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { controller.supported }

        // 1. Trigger an interrupted release (leaving unresolvedInterruption = true, quickListenNeedsRecovery = false)
        controller.begin(.panel)
        try await settled { controller.model.quickListening }
        controller.quickListenHoldStepper = { event, _, _, _, _, _, _, _, _ in
            if event == 4 { throw BloodTrapError(code: 45, message: "release planner trap") }
            return muffle_core_session_QuickListenHoldDecision(
                allowed: 1, next_source: 0, timeout_seconds: 0, should_end_action: 0,
                clear_interrupted_marker: 1, fail_reason: 0, pad0: 0, pad1: 0
            )
        }
        #expect(await controller.finishHold() == false)
        controller.quickListenHoldStepper = nil
        #expect(!model.quickListenNeedsRecovery)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        let interruptionWarning = try #require(controller.issue)
        #expect(interruptionWarning.contains("Quick Listen"))

        // 2. Trigger an unrelated Scene failure (remove preset 0x31 from capability so "Coding" fails with ActionFailure.preset)
        let codingScene = try #require(controller.library.scenes.first(where: { $0.preset == 0x31 }))
        headset.state.equalizerCapability = EqualizerCapability(
            bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x00)]
        )
        controller.apply(codingScene)
        try await settled { controller.applying == nil && controller.issue != interruptionWarning }
        let unrelatedWarning = try #require(controller.issue)
        #expect(unrelatedWarning != interruptionWarning)

        // 3. Dismiss ONLY that unrelated failure -> interruption warning MUST remain active and marker MUST stay set!
        controller.dismissIssue()
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue == interruptionWarning)

        // 4. Attempt a new Quick Listen hold -> MUST still be refused!
        controller.begin(.panel)
        #expect(controller.quickSource == nil)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue?.contains("Quick Listen") == true)

        // 5. Explicit acknowledgement of the interruption warning itself clears the latch and allows a new hold!
        controller.dismissIssue()
        #expect(controller.issue == nil)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == false)
        controller.begin(.panel)
        try await settled { controller.model.quickListening }
        #expect(await controller.finishHold() == true)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == false)
    }

    @Test("Genuine interrupted Quick Listen after a real temporary setter stays blocked on the failed session, recovers after reconnect plus explicit acknowledgement, and never replays the interrupted operation (A9-S2-05)")
    func genuineInterruptedQuickListenRecoversAfterReconnectAndAcknowledge() async throws {
        let suiteName = "muffle.ql.recovery.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suiteName))
        defer { store.removePersistentDomain(forName: suiteName) }

        let firstSession = SampleHeadset(variant: "default")
        let secondSession = SampleHeadset(variant: "default")
        var connectCount = 0
        let model = HeadsetModel(opener: {
            connectCount += 1
            return connectCount == 1 ? firstSession : secondSession
        })
        let controller = SceneController(model: model, sample: true, markerDefaults: store)
        defer { controller.stop() }
        controller.overlay = false
        controller.start()
        model.connect()
        try await settled { controller.supported }
        let initialFirst = firstSession.state.noise

        // 1. Start a genuine Quick Listen hold so the real temporary Ambient 20 setter writes to session 1
        controller.begin(.panel)
        try await settled { model.quickListening }
        #expect(firstSession.state.noise == HeadsetAction.temporary)

        // 2. Fail restoration on session 1 AFTER the temporary setter ran -> quickListenNeedsRecovery = true,
        //    failed session's coordinator permanently disables restoration!
        let firstCoord = try #require(firstSession.coordinator)
        let originalSend = try #require(firstCoord.send)
        firstCoord.send = { request, completion in
            if request.body.first == 0x68 {
                completion(.failure(HeadsetError.notConfirmed))
            } else {
                originalSend(request, completion)
            }
        }
        #expect(await controller.finishHold() == false)
        #expect(model.quickListenNeedsRecovery == true)
        #expect(!model.canAcknowledgeQuickListenRecovery)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)

        // 3. On the SAME failed session, dismissing MUST NOT clear quickListenNeedsRecovery or unlock holds,
        //    and direct beginQuickListen() MUST still fail with ActionFailure.restore (restoration disabled)!
        controller.dismissIssue()
        #expect(model.quickListenNeedsRecovery == true)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)
        #expect(controller.issue != nil)
        controller.begin(.panel)
        #expect(controller.quickSource == nil)
        await #expect(throws: ActionFailure.restore) { try await model.beginQuickListen() }

        // 4. Disconnect session 1 -> while disconnected, dismissal still cannot clear recovery!
        firstSession.onClose?(.disconnected)
        try await settled { !model.isConnected }
        controller.dismissIssue()
        #expect(model.quickListenNeedsRecovery == true)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == true)

        // 5. Reconnect a newly verified WH-1000XM6 session (session 2) -> reconnect alone does NOT clear
        //    the latch or replay the interrupted operation; holds stay blocked until explicit acknowledgement!
        let initialSecond = secondSession.state.noise
        #expect(initialSecond == initialFirst)
        var secondSessionWrites = 0
        let secondCoord = try #require(secondSession.coordinator)
        let secondSend = try #require(secondCoord.send)
        secondCoord.send = { request, completion in
            if request.body.first == 0x68 { secondSessionWrites += 1 }
            secondSend(request, completion)
        }
        model.connect()
        try await settled { model.isConnected && connectCount == 2 }
        #expect(model.quickListenNeedsRecovery == true)
        #expect(model.canAcknowledgeQuickListenRecovery == true)
        #expect(secondSessionWrites == 0)
        controller.begin(.panel)
        #expect(controller.quickSource == nil)
        #expect(secondSessionWrites == 0)

        // 6. Explicit user acknowledgement on the newly verified session clears recovery cleanly!
        controller.dismissIssue()
        #expect(model.quickListenNeedsRecovery == false)
        #expect(controller.issue == nil)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == false)
        #expect(secondSessionWrites == 0)

        // 7. A fresh Quick Listen hold completes and restores cleanly without replaying the old operation!
        controller.begin(.panel)
        try await settled { model.quickListening }
        #expect(secondSession.state.noise == HeadsetAction.temporary)
        #expect(await controller.finishHold() == true)
        #expect(secondSession.state.noise == initialSecond)
        #expect(model.quickListenNeedsRecovery == false)
        #expect(store.bool(forKey: "QuickListenInterrupted.v1") == false)
        #expect(controller.issue == nil)
    }
}
