import AppKit
import Foundation
import MuffleWire
import SwiftUI
import Testing
import os
import simd
@testable import MuffleApp
@testable import MuffleLink

private final class Stage5InertAdapter: RFCOMMChannelAdapter {
    private weak var engine: SessionEngine?
    var onWrite: (([UInt8]) -> Void)?

    init(engine: SessionEngine) {
        self.engine = engine
    }

    func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32 {
        // Seed reports also generate automatic ACKs before the test installs its observer.
        let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(length)))
        engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
        onWrite?(bytes)
        return 0
    }

    @discardableResult
    func closeChannel() -> Int32 { 0 }

    func detachAndRelease(uncompletedTokens: [UInt]) {
        #expect(uncompletedTokens.isEmpty)
    }
}

@MainActor
private final class Stage5EngineBackedControl: HeadsetControl {
    let engine: SessionEngine
    let deviceName = "WH-1000XM6"
    let address = "aa:bb:cc:dd:ee:ff"
    var profile: DeviceProfile { engine.profile }
    var state: HeadsetState { engine.state }
    var isClosed: Bool { engine.closed }
    var coordinator: HeadsetCoordinator? { engine.control }
    var onStateChange: ((HeadsetState) -> Void)? {
        get { engine.onStateChange }
        set { engine.onStateChange = newValue }
    }
    var onClose: ((HeadsetError) -> Void)? {
        get { engine.onClose }
        set { engine.onClose = newValue }
    }

    init(engine: SessionEngine) { self.engine = engine }
    func refreshLive() async throws { try await engine.refreshLive() }
    func refreshBattery() async throws { try await engine.refreshBattery() }
    func setNoise(_ target: NoiseControl) async throws { try await engine.setNoise(target) }
    func captureNoiseAdmission(target: NoiseControl, inheritsLevel: Bool) -> ControlAdmissionToken? {
        engine.captureNoiseAdmission(target: target, inheritsLevel: inheritsLevel)
    }
    func setNoise(_ target: NoiseControl, inheritsLevel: Bool, admission: ControlAdmissionToken) async throws {
        try await engine.setNoise(target, inheritsLevel: inheritsLevel, admission: admission)
    }
    func captureEQAdmission(for preset: UInt8, manualCurve: [Int]?) -> EQAdmissionToken? {
        engine.captureEQAdmission(for: preset, manualCurve: manualCurve)
    }
    func selectPreset(_ code: UInt8) async throws { try await engine.selectPreset(code) }
    func selectPreset(_ code: UInt8, admission: EQAdmissionToken) async throws { try await engine.selectPreset(code, admission: admission) }
    func setManualCurve(_ decibels: [Int]) async throws { try await engine.setManualCurve(decibels) }
    func setManualCurve(_ decibels: [Int], admission: EQAdmissionToken) async throws { try await engine.setManualCurve(decibels, admission: admission) }
    func setDSEE(_ enabled: Bool) async throws { try await engine.setDSEE(enabled) }
    func captureDSEEAdmission() -> ControlAdmissionToken? { engine.captureDSEEAdmission() }
    func setDSEE(_ enabled: Bool, admission: ControlAdmissionToken) async throws { try await engine.setDSEE(enabled, admission: admission) }
    func close() { engine.finish(.disconnected, allowDetach: true) }
}

@MainActor
private final class Stage5SpyControl: HeadsetControl {
    let base: SampleHeadset
    var setManualCurveCalls = 0
    var selectPresetCalls = 0
    var refreshLiveCalls = 0
    var onRefreshLive: (() -> Void)?

    init(variant: String = "default") { self.base = SampleHeadset(variant: variant) }
    var state: HeadsetState { base.state }
    var deviceName: String { base.deviceName }
    var address: String { base.address }
    var coordinator: HeadsetCoordinator? { base.coordinator }
    var profile: DeviceProfile { base.profile }
    var onStateChange: ((HeadsetState) -> Void)? {
        get { base.onStateChange }
        set { base.onStateChange = newValue }
    }
    var onClose: ((HeadsetError) -> Void)? {
        get { base.onClose }
        set { base.onClose = newValue }
    }
    var isClosed: Bool { base.isClosed }
    func refreshLive() async throws {
        refreshLiveCalls += 1
        onRefreshLive?()
        try await base.refreshLive()
    }
    func setNoise(_ target: NoiseControl) async throws { try await base.setNoise(target) }
    func selectPreset(_ code: UInt8) async throws {
        selectPresetCalls += 1
        try await base.selectPreset(code)
    }
    func setManualCurve(_ decibels: [Int]) async throws {
        setManualCurveCalls += 1
        try await base.setManualCurve(decibels)
    }
    func setDSEE(_ enabled: Bool) async throws { try await base.setDSEE(enabled) }
    func close() { base.close() }
}

private func stage5RawFrame(dataType: UInt8, sequence: UInt8, body: [UInt8]) -> [UInt8] {
    let len = UInt32(body.count)
    var raw: [UInt8] = [
        dataType, sequence,
        UInt8((len >> 24) & 0xFF),
        UInt8((len >> 16) & 0xFF),
        UInt8((len >> 8) & 0xFF),
        UInt8(len & 0xFF),
    ] + body
    let sum = raw.reduce(UInt8(0), &+)
    raw.append(sum)
    var out: [UInt8] = [0x3E]
    for b in raw {
        if b == 0x3E || b == 0x3C || b == 0x3D {
            out.append(0x3D)
            out.append(b & ~0x10)
        } else {
            out.append(b)
        }
    }
    out.append(0x3C)
    return out
}

private func stage5DecodeOutgoing(_ frame: [UInt8]) -> (dataType: UInt8, seq: UInt8, body: [UInt8])? {
    var stream = PacketStream()
    guard let packet = stream.feed(frame).first else { return nil }
    return (packet.dataType, packet.sequence, packet.body)
}

@MainActor
@Suite("Stage 5 Variant B Host Safety, Lifecycle, and ABI")
struct Stage5HostAndReleaseTests {
    private func settled(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test("MuffleHostHeaderC layout matches exact 104-byte Blood HostHeaderC C ABI")
    func hostHeaderABIOffsets() {
        #expect(MemoryLayout<MuffleHostHeaderC>.size == 104)
        #expect(MemoryLayout<MuffleHostHeaderC>.stride == 104)
        #expect(MemoryLayout<MuffleHostHeaderC>.alignment == 4)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.calCompletedChecks) == 0)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.calLearningDone) == 4)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.calLearningTotal) == 8)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.historyTotalSeconds) == 12)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.stateRevision) == 16)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.controlEpoch) == 20)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.allSceneTotal) == 24)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.historyDeviceCount) == 28)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.historyDeviceIndex) == 32)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.issueGeneration) == 36)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.panelMaxHeight) == 40)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.connectionState) == 44)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.hasModelMessage) == 77)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.eqHasGraph) == 78)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.eqPresetCount) == 84)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.pinnedSceneCount) == 85)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.historySupported) == 90)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.battHistBolt) == 97)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.selectedHistoryBar) == 98)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.panelKeyFocused) == 99)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.issueDismissable) == 100)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.initialVisible) == 101)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.pad1) == 102)
        #expect(MemoryLayout<MuffleHostHeaderC>.offset(of: \.pad2) == 103)
    }

    @Test("Only a validated live Blood host offers installation and exits on scheduled relaunch")
    func bloodHostMoveOffer() throws {
        var calls: [String] = []
        func host(mode: UInt8, allowed: Bool) -> MuffleHostEngine? {
            MuffleHostEngine(mode: mode, variant: "default", begin: {
                calls.append("startup")
                return allowed
            }, offerMove: {
                calls.append("move")
                return true
            })
        }

        #expect(host(mode: 0, allowed: false) == nil)
        #expect(calls == ["startup"])
        calls.removeAll()
        #expect(host(mode: 0, allowed: true) == nil)
        #expect(calls == ["startup", "move"])
        calls.removeAll()
        let sample = try #require(host(mode: 1, allowed: true))
        defer { sample.destroy() }
        #expect(calls.isEmpty)
    }

    @Test("Live host fails closed without dev.sarzgit.muffle bundle ID and on wake-pipe failure (A-S5-01, N-S5-01, A-S5-04)")
    func liveHostStartupAndPipeFailureFailClosed() {
        // Under swift test, Bundle.main.bundleIdentifier != "dev.sarzgit.muffle";
        // live init MUST fail closed and return nil without touching Bluetooth or user data.
        #expect(MuffleHostEngine(mode: 0, variant: "default") == nil)

        // Failed wakeup pipe setup must fail initialization cleanly instead of silently disabling wakeups.
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        let failed = MuffleHostEngine(
            sample: true,
            model: model,
            controls: controls,
            wakePipeFactory: { nil }
        )
        #expect(failed == nil)
    }

    @Test("ABI boundary rejects oversized expectedSize, negative slice lengths, non-finite dt, and preserves UTF-8 boundaries (N-S5-02, A-S5-05, N-S5-05)")
    func abiBoundsAndUTF8Truncation() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        var hdr = MuffleHostHeaderC()
        var bands = [Int32](repeating: 0, count: 10)
        var freqs = [Int32](repeating: 0, count: 10)
        var presets = [UInt8](repeating: 0, count: 32)
        var hist = [Double](repeating: 0, count: 32)

        // Oversized UInt64.max must reject cleanly without trapping Int(expectedSize).
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64.max,
            eqBands: &bands, eqBandsLen: bands.count,
            eqFreqs: &freqs, eqFreqsLen: freqs.count,
            eqPresets: &presets, eqPresetsLen: presets.count,
            historyBars: &hist, historyBarsLen: hist.count
        ) == 0)

        // Negative slice lengths with non-null pointers must reject cleanly without range trap.
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: &bands, eqBandsLen: -1,
            eqFreqs: &freqs, eqFreqsLen: freqs.count,
            eqPresets: &presets, eqPresetsLen: presets.count,
            historyBars: &hist, historyBarsLen: hist.count
        ) == 0)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: &bands, eqBandsLen: bands.count,
            eqFreqs: &freqs, eqFreqsLen: freqs.count,
            eqPresets: &presets, eqPresetsLen: presets.count,
            historyBars: &hist, historyBarsLen: Int.min
        ) == 0)

        // Valid poll succeeds and exposes all 9 XM6 presets (A-S5-07).
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: &bands, eqBandsLen: bands.count,
            eqFreqs: &freqs, eqFreqsLen: freqs.count,
            eqPresets: &presets, eqPresetsLen: presets.count,
            historyBars: &hist, historyBarsLen: hist.count
        ) == 1)
        #expect(hdr.eqPresetCount == 9)

        // Non-finite dt (.infinity / .nan) and short buffer must not poison renderer or crash.
        var shortBuf = [UInt8](repeating: 0, count: 16)
        #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: 0.016, into: &shortBuf, byteCount: shortBuf.count) == 0)
        var fullBuf = [UInt8](repeating: 0, count: 264 * 184 * 4)
        #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: .infinity, into: &fullBuf, byteCount: fullBuf.count) == 1)
        #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: .nan, into: &fullBuf, byteCount: fullBuf.count) == 1)
        #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: 0.016, into: &fullBuf, byteCount: fullBuf.count) == 1)

        // UTF-8 scalar boundary truncation (N-S5-05): "A·B" has '·' as 2 bytes (0xC2 0xB7).
        // Truncating to 2 bytes must yield "A" (1 byte), never splitting '·' into invalid UTF-8.
        var smallOut = [UInt8](repeating: 0, count: 2)
        let n = MuffleHostEngine.copyUTF8Safe("A·B", into: &smallOut, maxLen: 2)
        #expect(n == 1)
        #expect(String(bytes: smallOut.prefix(Int(n)), encoding: .utf8) == "A")

        // 4-byte emoji truncated to 3 bytes yields empty valid UTF-8, not partial bytes.
        var emojiOut = [UInt8](repeating: 0, count: 3)
        let en = MuffleHostEngine.copyUTF8Safe("🎧XM6", into: &emojiOut, maxLen: 3)
        #expect(en == 0)
    }

    @Test("Stale edit epoch rejects EQ/noise setters, preserves Focus on Voice, and stable scene UUID avoids reorder mismatch (A-S5-03, A-S5-07)")
    func staleEditsVoicePreservationAndStableSceneIDs() async throws {
        // Start in Ambient (focusOnVoice = true) so adopt() records lastFocusOnVoice = true,
        // then switch externally to Noise Cancelling (clearing current voice flag) and verify
        // stale EQ is rejected AND re-entering Ambient with inheritsLevel=1 restores remembered Focus on Voice.
        let sample = SampleHeadset(variant: "ambient")
        let model = HeadsetModel(opener: { sample })
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-s5-scenes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let library = SceneLibrary(file: tempDir.appendingPathComponent("Scenes-v1.json"))
        let unpinned = ListeningScene(
            id: UUID(), name: "Deep Focus", glyph: .focus, pinned: false,
            mode: .ambient, level: 12, voice: true, preset: 0x30, dsee: true
        )
        #expect(library.save(library.scenes + [unpinned]))

        let controls = SceneController(model: model, sample: true, library: library)
        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected && model.lastFocusOnVoice == true }

        var hdr = MuffleHostHeaderC()
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        let oldEpoch = hdr.controlEpoch
        #expect(hdr.allSceneTotal == 4)

        // Simulate external switch to Noise Cancelling -> controlEpoch advances; stale EQ curve under oldEpoch MUST be ignored.
        let beforeBands = sample.state.equalizer?.bands
        var extState = sample.state
        extState.noise = NoiseControl(mode: .noiseCancelling, focusOnVoice: false, ambientLevel: 14)
        sample.state = extState
        sample.onStateChange?(extState)
        try await settled { host.currentControlEpoch != oldEpoch }

        host.setEQCurve(bands: [5, 5, 5, 0, 0, 0, 0, 0, 0, 0], expectedEpoch: oldEpoch)
        try await Task.sleep(for: .milliseconds(30))
        #expect(sample.state.equalizer?.bands == beforeBands)

        // Switching to Ambient with inheritsLevel=1 preserves remembered Focus on Voice (true),
        // even if caller passes voice=0 (A-S5-03).
        let currentEpoch = host.currentControlEpoch
        host.setNoise(modeCode: 2, level: 5, voice: 0, inheritsLevel: 1, expectedEpoch: currentEpoch)
        try await settled { sample.state.noise?.mode == .ambient }
        #expect(sample.state.noise?.mode == .ambient)
        #expect(sample.state.noise?.focusOnVoice == true)

        // Stale scene apply under oldEpoch MUST be rejected; fresh epoch activates unpinned 4th scene by stable UUID (A-S5-03, A-S5-07).
        host.applyScene(idString: unpinned.id.uuidString, expectedEpoch: oldEpoch)
        try await Task.sleep(for: .milliseconds(30))
        #expect(controls.active == nil && controls.applying == nil)

        host.applyScene(idString: unpinned.id.uuidString, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.active == unpinned.id || controls.applying == unpinned.id }
        #expect(controls.active == unpinned.id || controls.applying == unpinned.id)
    }

    @Test("Workspace lock/sleep, resign-key hold release, and destroy Quick Listen drain (A-S5-02, N-S5-03)")
    func workspaceLifecycleAndQuickListenTerminationDrain() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let defaultsSuite = "dev.sarzgit.muffle.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let controls = SceneController(model: model, sample: true, markerDefaults: defaults)
        controls.overlay = false

        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false, holdDrainTimeout: 1.5
        ))
        model.connect()
        try await settled { model.isConnected }

        // Workspace sleep locks controls; wake unlocks controls.
        host.handleWorkspaceEvent(NSWorkspace.willSleepNotification)
        #expect(controls.locked)
        host.handleWorkspaceEvent(NSWorkspace.didWakeNotification)
        #expect(!controls.locked)

        // Screen lock locks controls; unlock restores.
        host.handleWorkspaceEvent(Notification.Name("com.apple.screenIsLocked"))
        #expect(controls.locked)
        host.handleWorkspaceEvent(Notification.Name("com.apple.screenIsUnlocked"))
        #expect(!controls.locked)

        // Session switch and app resign-active also lock/release cleanly.
        host.handleWorkspaceEvent(NSWorkspace.sessionDidResignActiveNotification)
        #expect(controls.locked)
        host.handleWorkspaceEvent(NSWorkspace.sessionDidBecomeActiveNotification)
        #expect(!controls.locked)

        // Panel Quick Listen hold releases on window resign-key AND app resign-active.
        host.quickListenAction(0, expectedEpoch: host.currentControlEpoch) // .panel hold
        try await settled { controls.quickSource == .panel }
        host.handleWindowKeyChange(isKey: false)
        try await settled { controls.quickSource == nil }

        host.handleWindowKeyChange(isKey: true)
        host.quickListenAction(0, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.quickSource == .panel }
        host.handleAppActiveChange(active: false)
        try await settled { controls.quickSource == nil }
        host.handleAppActiveChange(active: true)

        // Timed Quick Listen hold: wait until Ambient 20 + Focus on Voice is ACTUALLY applied on the headset,
        // then drain cleanly on destroyAsync() before disconnecting (A-S5-02, N-S5-03).
        host.quickListenAction(1, expectedEpoch: host.currentControlEpoch) // .timed
        try await settled {
            controls.quickSource == .timed
                && sample.state.noise == NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 20)
        }
        await host.destroyAsync()
        #expect(controls.locked)
        #expect(controls.quickSource == nil)
        #expect(sample.state.noise?.mode == .noiseCancelling)
        #expect(defaults.bool(forKey: "QuickListenInterrupted.v1") == false)
    }

    @Test("Blood UI bridge failures fail closed with zero EQ setters in both Variant A and Variant B (A-S5-17)")
    func bloodUITrapFailsClosedWithZeroSetters() async throws {
        BloodUIStateBridge.forceWriteFailureForTesting = true
        defer { BloodUIStateBridge.forceWriteFailureForTesting = false }

        let spy = Stage5SpyControl(variant: "default")
        let model = HeadsetModel(opener: { spy })
        let controls = SceneController(model: model, sample: true)
        controls.panel.presented = true
        controls.panel.update(visible: true, key: true, appActive: true)
        controls.start()
        defer { controls.stop() }
        model.connect()
        try await settled { model.isConnected }

        let originalBands = try #require(spy.state.equalizer?.bands)
        let source = try #require(EqualizerInput(controls))

        // Variant A EqualizerEditor: drag cancels (preview == nil) and adjust commits zero setters.
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        editor.drag(0, y: 68.0, source: source)
        #expect(editor.preview == nil)
        editor.release(model)
        editor.adjust(.decrement, index: 0, source: source, model: model)
        try await Task.sleep(for: .milliseconds(30))
        #expect(spy.setManualCurveCalls == 0)
        #expect(spy.selectPresetCalls == 0)
        #expect(spy.state.equalizer?.bands == originalBands)

        // Variant B MuffleHostEngine.setEQCurve: fails closed with zero setters.
        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false
        ))
        defer { host.destroy() }
        host.setEQCurve(bands: [-6, -6, 0, 0, 0, 0, 0, 0, 0, 0], expectedEpoch: host.currentControlEpoch)
        try await Task.sleep(for: .milliseconds(30))
        #expect(spy.setManualCurveCalls == 0)
        #expect(spy.selectPresetCalls == 0)
        #expect(spy.state.equalizer?.bands == originalBands)
    }

    @Test("Batched host dispatch, 70-scene library access, external history device reset, and 3D double-tap reset (A-S5-04, A-S5-07, A-S5-08, A-S5-10)")
    func batchedHostDispatch70ScenesExternalResetAnd3DDoubleTap() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-s5-70-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build a valid library exceeding 64 scenes (70 scenes) and verify Scene #70 is readable and executable (A-S5-07).
        let lib = SceneLibrary(file: tempDir.appendingPathComponent("Scenes-v1.json"))
        var scenes: [ListeningScene] = []
        scenes.reserveCapacity(70)
        for i in 0..<70 {
            let hex = String(format: "%08X-0000-4000-8000-%012X", i + 1, i + 1)
            let uid = try #require(UUID(uuidString: hex))
            scenes.append(ListeningScene(
                id: uid, name: "Scene \(i)", glyph: .focus, pinned: i < 3,
                mode: .ambient, level: (i % 20) + 1, voice: i % 2 == 0, preset: 0x30, dsee: true
            ))
        }
        #expect(lib.save(scenes))

        // Build a 2-device MetricsStore so external active-device switch resets selectedHistoryBar (A-S5-08).
        let mStore = MetricsStore(baseDirectory: tempDir.appendingPathComponent("Metrics"))
        let tz = TimeZone(identifier: "America/New_York") ?? .current
        let clock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), timeZone: tz)
        let devA = try mStore.deviceID(forRawAddress: "aa:bb:cc:dd:ee:11")
        let devB = try mStore.deviceID(forRawAddress: "aa:bb:cc:dd:ee:22")
        let recA = MetricsDeviceRecord(
            id: devA, alias: "XM6-A", historyEnabled: true, historyPaused: false,
            batteryEnabled: true, batteryPaused: false, createdAt: clock.now, lastSeenAt: clock.now
        )
        let recB = MetricsDeviceRecord(
            id: devB, alias: "XM6-B", historyEnabled: true, historyPaused: false,
            batteryEnabled: true, batteryPaused: false, createdAt: clock.now, lastSeenAt: clock.now
        )
        try mStore.saveIndex(MetricsIndexFile(devices: [recA, recB]))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let c = cal.dateComponents([.year, .month, .day, .hour], from: clock.now)
        let key = HourBucketKey(year: c.year ?? 2026, month: c.month ?? 1, day: c.day ?? 1, hour: c.hour ?? 0, utcOffsetSeconds: tz.secondsFromGMT(for: clock.now))
        try mStore.saveHistory(HistoryStoreFile(buckets: [HourBucket(key: key, seconds: 1200)]), deviceID: devA)
        try mStore.saveHistory(HistoryStoreFile(buckets: [HourBucket(key: key, seconds: 2400)]), deviceID: devB)
        let metrics = ListeningMetrics(store: mStore, clock: clock, audioBackend: FakeCoreAudioBackend())
        defer { metrics.stop() }
        metrics.selectedDeviceID = devA

        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true, sampleMetrics: metrics, library: lib)
        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        var hdr = MuffleHostHeaderC()
        var bars = [Double](repeating: 0, count: 32)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.allSceneTotal == 70)

        var nameBuf = [UInt8](repeating: 0, count: 64)
        let nameLen = host.readText(slot: 19, index: 69, into: &nameBuf, len: nameBuf.count)
        #expect(String(decoding: nameBuf.prefix(Int(nameLen)), as: UTF8.self) == "Scene 69")
        var idBuf = [UInt8](repeating: 0, count: 64)
        let idLen = host.readText(slot: 20, index: 69, into: &idBuf, len: idBuf.count)
        let id69 = String(decoding: idBuf.prefix(Int(idLen)), as: UTF8.self)
        #expect(id69 == scenes[69].id.uuidString)

        // A-S5-04: Non-conflicting UI actions + one hardware edit succeed in FIFO order;
        // a second hardware edit sharing the pre-mutation epoch is explicitly rejected until refreshed.
        let batchEpoch = hdr.controlEpoch
        host.toggleTheme(optionDown: 0)
        host.selectHistoryBar(0)
        host.selectPreset(0x30, expectedEpoch: batchEpoch)
        host.setDSEE(true, expectedEpoch: batchEpoch) // stale because selectPreset advanced epoch
        try await settled { sample.state.equalizer?.preset == 0x30 }
        #expect(sample.state.dsee == false)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.themeCode == 1)
        #expect(hdr.selectedHistoryBar == 0)

        // Fresh epoch accepts DSEE toggle and Scene #70 activation cleanly.
        host.setDSEE(true, expectedEpoch: hdr.controlEpoch)
        try await settled { sample.state.dsee == true }
        host.applyScene(idString: id69, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.active == scenes[69].id || controls.applying == scenes[69].id }

        // A-S5-08: External active-device switch resets selectedHistoryBar to -1 on next poll.
        metrics.selectedDeviceID = devB
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.selectedHistoryBar == -1)

        // A-S5-10: Two stationary 3D pointer taps (phase 4) within 350ms trigger resetPose().
        let resetsBefore = host.resetPoseCountForTesting
        host.drag3D(phase: 4, dx: 0, dy: 0, shift: 0)
        #expect(host.resetPoseCountForTesting == resetsBefore)
        host.drag3D(phase: 4, dx: 0, dy: 0, shift: 0)
        #expect(host.resetPoseCountForTesting == resetsBefore + 1)
    }

    @Test("Calibration notice skips hidden panel and disconnected headset before claiming (A-S5-06)")
    func calibrationNoticeSkipsHiddenAndDisconnected() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-s5-cal-skip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MetricsStore(baseDirectory: tempDir)
        let tz = TimeZone(identifier: "America/New_York") ?? .current
        let clock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), timeZone: tz)
        let sample = SampleHeadset(variant: "default")
        let rawAddr = sample.address
        let devID = try store.deviceID(forRawAddress: rawAddr)
        let record = MetricsDeviceRecord(
            id: devID, alias: "WH-1000XM6",
            historyEnabled: true, historyPaused: false,
            batteryEnabled: true, batteryPaused: false,
            calibrationNoticeShown: false,
            createdAt: clock.now.addingTimeInterval(-86400 * 10),
            lastSeenAt: clock.now
        )
        try store.saveIndex(MetricsIndexFile(devices: [record]))
        let segments: [DischargeSegment] = (0..<5).map { idx in
            let check = BatteryHeldOutRun(predictedLowHours: 3, predictedHighHours: 4, actualHoursToEndpoint: 3.5)
            return DischargeSegment(
                recordedAt: clock.now.addingTimeInterval(Double(idx - 6) * 12_000),
                durationSeconds: 12_000, dropPercent: 10, calibrationCheck: check
            )
        }
        try store.saveBattery(BatteryStoreFile(segments: segments), deviceID: devID)
        let metrics = ListeningMetrics(store: store, clock: clock, audioBackend: FakeCoreAudioBackend())
        defer { metrics.stop() }
        metrics.connect(address: rawAddr)
        metrics.sampleBattery(Battery(percent: 62, charging: false))

        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true, sampleMetrics: metrics)
        let host = try #require(MuffleHostEngine(
            sample: true,
            model: model,
            controls: controls,
            autoConnect: false,
            noticeSettleDuration: .milliseconds(25),
            noticeDisplayDuration: .milliseconds(120)
        ))
        defer { host.destroy() }

        // While disconnected, calibration notice must NOT claim receipt.
        try await Task.sleep(for: .milliseconds(60))
        #expect(!host.isCalibrationNoticeShowing)
        #expect(metrics.devices.first(where: { $0.id == devID })?.calibrationNoticeShown == false)

        // Hide panel BEFORE connecting; even after connecting, hidden panel must NOT claim receipt.
        host.setPanelVisible(false)
        model.connect()
        try await settled { model.isConnected }
        try await Task.sleep(for: .milliseconds(60))
        #expect(!host.isCalibrationNoticeShowing)
        #expect(metrics.devices.first(where: { $0.id == devID })?.calibrationNoticeShown == false)

        // Showing the panel now claims once and persists receipt.
        host.setPanelVisible(true)
        try await settled { host.isCalibrationNoticeShowing }
        #expect(metrics.devices.first(where: { $0.id == devID })?.calibrationNoticeShown == true)
    }

    @Test("Calibration notice claims receipt once, expires after display window, and skips hidden/previously shown (A-S5-06)")
    func calibrationNoticeLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-s5-cal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MetricsStore(baseDirectory: tempDir)
        let tz = TimeZone(identifier: "America/New_York") ?? .current
        let clock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), timeZone: tz)
        let sample = SampleHeadset(variant: "default")
        let rawAddr = sample.address
        let devID = try store.deviceID(forRawAddress: rawAddr)
        let record = MetricsDeviceRecord(
            id: devID, alias: "WH-1000XM6",
            historyEnabled: true, historyPaused: false,
            batteryEnabled: true, batteryPaused: false,
            calibrationNoticeShown: false,
            createdAt: clock.now.addingTimeInterval(-86400 * 10),
            lastSeenAt: clock.now
        )
        try store.saveIndex(MetricsIndexFile(devices: [record]))
        // 5 accurate calibration checks -> calibration complete and notice eligible!
        let segments: [DischargeSegment] = (0..<5).map { idx in
            let check = BatteryHeldOutRun(predictedLowHours: 3, predictedHighHours: 4, actualHoursToEndpoint: 3.5)
            return DischargeSegment(
                recordedAt: clock.now.addingTimeInterval(Double(idx - 6) * 12_000),
                durationSeconds: 12_000, dropPercent: 10, calibrationCheck: check
            )
        }
        try store.saveBattery(BatteryStoreFile(segments: segments), deviceID: devID)
        let metrics = ListeningMetrics(store: store, clock: clock, audioBackend: FakeCoreAudioBackend())
        defer { metrics.stop() }
        metrics.connect(address: rawAddr)
        metrics.sampleBattery(Battery(percent: 62, charging: false))

        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true, sampleMetrics: metrics)
        let host = try #require(MuffleHostEngine(
            sample: true,
            model: model,
            controls: controls,
            autoConnect: false,
            noticeSettleDuration: .milliseconds(20),
            noticeDisplayDuration: .milliseconds(120)
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }
        metrics.connect(address: rawAddr)

        // Wait for claim & display, then verify expiry AND persisted receipt prevents re-showing.
        try await settled { host.isCalibrationNoticeShowing }
        #expect(metrics.devices.first(where: { $0.id == devID })?.calibrationNoticeShown == true)
        try await settled { !host.isCalibrationNoticeShowing }

        // Polling after expiry stays 0 even while panel remains visible.
        var hdr = MuffleHostHeaderC()
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.calNoticeActive == 0)
    }

    @Test("Selected history bar updates primary duration readout and resets on deselection or period switch (A-S5-08)")
    func historyBarSelectionUpdatesDuration() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        func readSlot(_ slot: UInt32) -> String {
            var buf = [UInt8](repeating: 0, count: 256)
            let n = host.readText(slot: slot, index: 0, into: &buf, len: buf.count)
            return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
        }

        var hdr = MuffleHostHeaderC()
        var bars = [Double](repeating: 0, count: 32)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        let fullPrimary = readSlot(10)
        let barCount = Int(hdr.historyBarCount)
        try #require(barCount > 1)

        // Pick a non-zero bar whose individual duration differs from the full period total.
        let pickIdx = try #require((0..<barCount).first(where: { bars[$0] > 0 && Int(bars[$0]) < Int(hdr.historyTotalSeconds) }))
        host.selectHistoryBar(Int32(pickIdx))
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        let barPrimary = readSlot(10)
        #expect(hdr.selectedHistoryBar == Int8(pickIdx))
        #expect(barPrimary != fullPrimary)
        #expect(!readSlot(21).isEmpty)

        // Deselect returns to full period total.
        host.selectHistoryBar(Int32(pickIdx))
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.selectedHistoryBar == -1)
        #expect(readSlot(10) == fullPrimary)
    }

    @Test("Option-click theme toggle unlocks Blood Moon and syncs with sampleTheme (A-S5-09)")
    func optionClickThemeAndToggleSync() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        var hdr = MuffleHostHeaderC()
        host.toggleTheme(optionDown: 1)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.themeCode == 2) // Blood Moon

        host.toggleTheme(optionDown: 0)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.themeCode == 0) // Crema
    }

    @Test("BloodUI Voice toggle enforces Stage 2 inherited-level verification across all inert-transport cases (A-S5-20)")
    func bloodUIVoiceToggleEnforcesInheritedLevelVerification() async throws {
        let invalidCases: [(name: String, seedValidAmbientFirst: Bool, body: [UInt8], invalidateAfter: Bool)] = [
            ("raw_zero_ambient_rounded_to_1", false, [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00], false),
            ("adaptive_nonzero", false, [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 0x0F, 0x01, 0x00], false),
            ("malformed_adaptive_ff", true, [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 0x0F, 0xFF, 0xFF], false),
            ("truncated_7byte_xm6", true, [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 0x0F], false),
            ("invalidated_after_valid", false, [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 0x0F, 0x00, 0x00], true),
        ]

        for tc in invalidCases {
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let adapter = Stage5InertAdapter(engine: engine)
            engine.attachChannel(adapter)
            defer { engine.finish(.disconnected, allowDetach: true) }

            var rxSeq: UInt8 = 0
            if tc.seedValidAmbientFirst {
                engine.received(stage5RawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 0x0F, 0x00, 0x00]))
                rxSeq = 1 - rxSeq
            }
            engine.received(stage5RawFrame(dataType: 0x0C, sequence: rxSeq, body: tc.body)); rxSeq = 1 - rxSeq
            if tc.invalidateAfter {
                // Corrupt frame invalidates verified raw noise provenance while displayed state.noise stays populated.
                engine.received([0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x23, 0x00, 0xFF, 0x3C])
            }

            #expect(engine.pendingWrites.inFlightCount == 0, "Outstanding seed ACK for \(tc.name)")
            let control = Stage5EngineBackedControl(engine: engine)
            let model = HeadsetModel(opener: { control })
            let controls = SceneController(model: model, sample: true)
            let host = try #require(MuffleHostEngine(sample: true, model: model, controls: controls, autoConnect: false))
            defer { host.destroy() }
            model.connect()
            try await settled { model.isConnected && model.liveNoise?.mode == .ambient }

            var noiseSetters: [[UInt8]] = []
            var noiseConfirms = 0
            adapter.onWrite = { [weak engine] bytes in
                guard let dec = stage5DecodeOutgoing(bytes), dec.dataType == 0x0C else { return }
                let ack = stage5RawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0x68 {
                    noiseSetters.append(dec.body)
                    engine?.received(ack)
                } else if dec.body == NoiseControl.query {
                    noiseConfirms += 1
                    engine?.received(ack)
                }
            }

            // BloodUI Msg.ToggleVoice sends modeCode=2, voice=1, inheritsLevel=2 -> MUST fail closed with 0 setters and 0 confirm reads.
            host.setNoise(
                modeCode: 2,
                level: Int32(model.liveNoise?.ambientLevel ?? 1),
                voice: 1,
                inheritsLevel: 2,
                expectedEpoch: host.currentControlEpoch
            )
            try await Task.sleep(for: .milliseconds(25))
            #expect(noiseSetters.isEmpty, "Expected zero noise setters for \(tc.name)")
            #expect(noiseConfirms == 0, "Expected zero confirm reads for \(tc.name)")
        }

        // Verified XM6 Ambient report (level 15, voice 0): BloodUI Voice toggle (inheritsLevel=2) submits exact
        // verified Voice toggle preserving level 15 even if caller supplies a different level argument.
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        let adapter = Stage5InertAdapter(engine: engine)
        engine.attachChannel(adapter)
        defer { engine.finish(.disconnected, allowDetach: true) }

        var rxSeq: UInt8 = 0
        engine.received(stage5RawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 0x0F, 0x00, 0x00]))
        rxSeq = 1 - rxSeq

        #expect(engine.pendingWrites.inFlightCount == 0)
        let control = Stage5EngineBackedControl(engine: engine)
        let model = HeadsetModel(opener: { control })
        let controls = SceneController(model: model, sample: true)
        let host = try #require(MuffleHostEngine(sample: true, model: model, controls: controls, autoConnect: false))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected && model.liveNoise == NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15) }

        var noiseSetters: [[UInt8]] = []
        adapter.onWrite = { [weak engine] bytes in
            guard let dec = stage5DecodeOutgoing(bytes), dec.dataType == 0x0C else { return }
            let ack = stage5RawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0x68 {
                noiseSetters.append(dec.body)
                engine?.received(ack)
            } else if dec.body == NoiseControl.query {
                let rep = stage5RawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x01, 0x01, 0x0F, 0x00, 0x00])
                rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
            }
        }

        host.setNoise(modeCode: 2, level: 3, voice: 1, inheritsLevel: 2, expectedEpoch: host.currentControlEpoch)
        try await settled { !noiseSetters.isEmpty && engine.state.noise?.focusOnVoice == true }
        #expect(noiseSetters == [[0x68, 0x19, 0x01, 0x01, 0x01, 0x01, 0x0F, 0x00, 0x00]])
        #expect(model.liveNoise == NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 15))
    }

    @Test("Quick Listen binds epoch and panel session, enforces release ownership, and same-preset re-pick consumes epoch (A-S5-04)")
    func quickListenEpochSessionOwnershipAndSamePresetEpochBump() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        controls.overlay = false
        let host = try #require(MuffleHostEngine(sample: true, model: model, controls: controls, autoConnect: false))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        // 1. Same-preset re-selection MUST advance controlEpoch so a batched edit sharing the prior epoch is rejected.
        let activePreset = try #require(model.liveEqualizer?.preset)
        let beforePresetEpoch = host.currentControlEpoch
        host.selectPreset(activePreset, expectedEpoch: beforePresetEpoch)
        #expect(host.currentControlEpoch != beforePresetEpoch)
        host.setDSEE(true, expectedEpoch: beforePresetEpoch)
        try await Task.sleep(for: .milliseconds(25))
        #expect(sample.state.dsee == false)

        // 2. Stale epoch rejects Quick Listen panel and timed starts.
        host.quickListenAction(0, expectedEpoch: beforePresetEpoch)
        host.quickListenAction(1, expectedEpoch: beforePresetEpoch)
        #expect(controls.quickSource == nil)

        // 3. Hidden panel, unfocused window, and inactive app reject Quick Listen starts even with matching epoch.
        host.setPanelVisible(false)
        host.quickListenAction(1, expectedEpoch: host.currentControlEpoch)
        #expect(controls.quickSource == nil)
        host.setPanelVisible(true)

        host.handleWindowKeyChange(isKey: false)
        host.quickListenAction(1, expectedEpoch: host.currentControlEpoch)
        #expect(controls.quickSource == nil)
        host.handleWindowKeyChange(isKey: true)

        host.handleAppActiveChange(active: false)
        host.quickListenAction(0, expectedEpoch: host.currentControlEpoch)
        #expect(controls.quickSource == nil)
        host.handleAppActiveChange(active: true)

        // 4. Shortcut-owned Quick Listen MUST NOT be released by panel (2) or timed (3) releases.
        controls.begin(.shortcut)
        try await settled { controls.quickSource == .shortcut }
        host.quickListenAction(2, expectedEpoch: host.currentControlEpoch)
        host.quickListenAction(3, expectedEpoch: host.currentControlEpoch)
        try await Task.sleep(for: .milliseconds(25))
        #expect(controls.quickSource == .shortcut)
        _ = await controls.finishHold()
        try await settled { controls.quickSource == nil }

        // 5. Timed hold MUST ignore panel release (2) and release only on timed stop (3).
        host.quickListenAction(1, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.quickSource == .timed }
        host.quickListenAction(2, expectedEpoch: host.currentControlEpoch)
        try await Task.sleep(for: .milliseconds(25))
        #expect(controls.quickSource == .timed)
        host.quickListenAction(3, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.quickSource == nil }

        // 6. Panel hold MUST ignore timed stop (3) and release only on panel release (2).
        host.quickListenAction(0, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.quickSource == .panel }
        host.quickListenAction(3, expectedEpoch: host.currentControlEpoch)
        try await Task.sleep(for: .milliseconds(25))
        #expect(controls.quickSource == .panel)
        host.quickListenAction(2, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.quickSource == nil }
    }

    @Test("Single stationary 3D click ends drag, Reduce Motion toggle wakes UI, and disconnect cancels drag (A-S5-10, N-S5-R3-01, A-S5-28, A-S5-29)")
    func singleStationary3DTapEndsDragAndResumesAutoSpin() async throws {
        var fakeReduceMotion = false
        var fakeUptime: TimeInterval = 100.0
        var sessionIndex = 0
        var currentSample: SampleHeadset?
        let model = HeadsetModel(opener: {
            sessionIndex += 1
            let s = SampleHeadset(variant: "default")
            currentSample = s
            return s
        })
        let controls = SceneController(model: model, sample: true)
        let host = try #require(MuffleHostEngine(
            sample: true,
            model: model,
            controls: controls,
            autoConnect: false,
            reduceMotionProvider: { fakeReduceMotion },
            uptimeProvider: { fakeUptime }
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        var rgba = [UInt8](repeating: 0, count: 264 * 184 * 4)
        #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: 0.0, into: &rgba, byteCount: rgba.count) == 1)

        // 1. Single stationary tap emits phase 0 (beginDrag) then phase 4 (stationary End).
        host.drag3D(phase: 0, dx: 0, dy: 0, shift: 0)
        #expect(host.isDragging3DForTesting == true)
        host.drag3D(phase: 4, dx: 0, dy: 0, shift: 0)
        #expect(host.isDragging3DForTesting == false)

        // Automatic turntable rotation MUST resume after the 2.4s post-drag cooldown (deterministic with fakeReduceMotion == false).
        let orientBefore = host.orientation3DForTesting
        for _ in 0..<4 {
            #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: 1.0, into: &rgba, byteCount: rgba.count) == 1)
        }
        let orientAfter = host.orientation3DForTesting
        let delta = simd_length(orientAfter.vector - orientBefore.vector)
        #expect(delta > 1e-4, "Expected automatic 3D rotation to resume after single stationary click")

        // 2. Tap spacing uses injected clock: >0.35s does NOT reset; <=0.35s DOES reset (A-S5-29).
        let resetsBefore = host.resetPoseCountForTesting
        fakeUptime += 0.50
        host.drag3D(phase: 0, dx: 0, dy: 0, shift: 0)
        host.drag3D(phase: 4, dx: 0, dy: 0, shift: 0)
        #expect(host.resetPoseCountForTesting == resetsBefore)
        #expect(host.isDragging3DForTesting == false)

        fakeUptime += 0.15
        host.drag3D(phase: 0, dx: 0, dy: 0, shift: 0)
        host.drag3D(phase: 4, dx: 0, dy: 0, shift: 0)
        #expect(host.resetPoseCountForTesting == resetsBefore + 1)
        #expect(host.isDragging3DForTesting == false)

        // 3. Reduce Motion change observer wakes UI, updates reducedMotion flag, and stops auto-spin (A-S5-29).
        host.drainWake()
        fakeReduceMotion = true
        host.handleAccessibilityDisplayOptionsChange()
        var wakeByte: UInt8 = 0
        #expect(Darwin.read(host.wakeFD, &wakeByte, 1) == 1)
        var hdr = MuffleHostHeaderC()
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.reducedMotion == 1)
        let rmBefore = host.orientation3DForTesting
        for _ in 0..<4 {
            #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: 1.0, into: &rgba, byteCount: rgba.count) == 1)
        }
        #expect(simd_length(host.orientation3DForTesting.vector - rmBefore.vector) < 1e-6)

        // 4. Disconnecting mid-3D-drag cancels Swift renderer drag so same-model reconnect resumes auto-spin (A-S5-28).
        fakeReduceMotion = false
        host.handleAccessibilityDisplayOptionsChange()
        host.drag3D(phase: 0, dx: 0, dy: 0, shift: 0)
        #expect(host.isDragging3DForTesting == true)
        currentSample?.onClose?(.disconnected)
        try await settled { !model.isConnected && !host.isDragging3DForTesting }
        #expect(host.isDragging3DForTesting == false)

        model.connect()
        try await settled { model.isConnected && sessionIndex == 2 }
        let reconBefore = host.orientation3DForTesting
        for _ in 0..<4 {
            #expect(host.render3D(hardwareCode: 0, noiseMode: 1, bloodMoon: 0, dt: 1.0, into: &rgba, byteCount: rgba.count) == 1)
        }
        #expect(simd_length(host.orientation3DForTesting.vector - reconBefore.vector) > 1e-4)
    }

    @Test("History supports 9+ devices without cap, surfaces unreadable history warning, and handles reopen refresh (A-S5-08, A-S5-23, A-S5-24)")
    func nineHistoryDevicesStorageWarningAndReopenRefresh() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-s5-9dev-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Nine devices with distinct aliases and history totals (A-S5-08).
        let store9 = MetricsStore(baseDirectory: tempDir.appendingPathComponent("Metrics9"))
        let tz = TimeZone(identifier: "America/New_York") ?? .current
        let baseDate = Date(timeIntervalSince1970: 1_797_595_200) // midday local
        let clock = FakeMetricsClock(now: baseDate, timeZone: tz)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let dc = cal.dateComponents([.year, .month, .day, .hour], from: clock.now)
        let key1 = HourBucketKey(
            year: dc.year ?? 2026, month: dc.month ?? 1, day: dc.day ?? 1, hour: dc.hour ?? 12,
            utcOffsetSeconds: tz.secondsFromGMT(for: clock.now)
        )
        let key2 = HourBucketKey(
            year: dc.year ?? 2026, month: dc.month ?? 1, day: dc.day ?? 1, hour: max(0, (dc.hour ?? 12) - 1),
            utcOffsetSeconds: tz.secondsFromGMT(for: clock.now)
        )

        var records: [MetricsDeviceRecord] = []
        var deviceIDs: [String] = []
        for idx in 1...9 {
            let devID = try store9.deviceID(forRawAddress: String(format: "aa:bb:cc:dd:ee:%02x", idx))
            deviceIDs.append(devID)
            records.append(MetricsDeviceRecord(
                id: devID, alias: "Device-\(idx)", historyEnabled: true, historyPaused: false,
                batteryEnabled: true, batteryPaused: false, createdAt: clock.now, lastSeenAt: clock.now
            ))
            // Split across 2 hour buckets (each <= 2700s < 3600s cap) so Device-1..Device-9 have exact totals 600s..5400s.
            try store9.saveHistory(HistoryStoreFile(buckets: [
                HourBucket(key: key1, seconds: Double(idx * 300)),
                HourBucket(key: key2, seconds: Double(idx * 300)),
            ]), deviceID: devID)
        }
        try store9.saveIndex(MetricsIndexFile(devices: records))

        let metrics9 = ListeningMetrics(store: store9, clock: clock, audioBackend: FakeCoreAudioBackend())
        defer { metrics9.stop() }
        metrics9.selectedDeviceID = deviceIDs[8] // Select 9th device externally!

        let spy = Stage5SpyControl(variant: "default")
        spy.onRefreshLive = {
            var next = spy.base.state
            next.battery = Battery(percent: 49, charging: false)
            next.codec = .ldac
            spy.base.state = next
            spy.base.onStateChange?(next)
        }
        let model = HeadsetModel(opener: { spy })
        let controls = SceneController(model: model, sample: true, sampleMetrics: metrics9)
        let host = try #require(MuffleHostEngine(sample: true, model: model, controls: controls, autoConnect: false))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        func readSlot(_ slot: UInt32, index: UInt32 = 0) -> String {
            var buf = [UInt8](repeating: 0, count: 256)
            let n = host.readText(slot: slot, index: index, into: &buf, len: buf.count)
            return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
        }

        var hdr = MuffleHostHeaderC()
        var bars = [Double](repeating: 0, count: 32)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.historyDeviceCount == 9)
        #expect(hdr.historyDeviceIndex == 8)
        #expect(readSlot(14, index: hdr.historyDeviceIndex) == "Device-9")
        #expect(hdr.historyTotalSeconds == 5400)
        let todayBeforeClockAdvance = readSlot(6)
        #expect(todayBeforeClockAdvance == "1h 30m")

        // Switching to device 0 and back to device 8 via selectHistoryDevice works cleanly.
        host.selectHistoryDevice(0)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.historyDeviceIndex == 0)
        #expect(readSlot(14, index: hdr.historyDeviceIndex) == "Device-1")
        #expect(hdr.historyTotalSeconds == 600)

        host.selectHistoryDevice(8)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.historyDeviceIndex == 8)
        #expect(readSlot(14, index: hdr.historyDeviceIndex) == "Device-9")
        #expect(hdr.historyTotalSeconds == 5400)

        // 2. Finder/Spotlight reopen + hidden reopen refreshes metrics clock rollover and throttled live headset state (A-S5-23).
        host.setPanelVisible(false)
        clock.now = baseDate.addingTimeInterval(86_400) // Advance clock to next calendar day while panel is hidden!
        host.handleApplicationReopen()
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.toggleRequested == 2) // showIfHidden, never toggles off

        // Wait past HeadsetModel.minRefreshInterval (5s) so reopen triggers a real throttled refreshLive() for stale battery/codec.
        try await Task.sleep(for: .milliseconds(5100))
        let refreshesBefore = host.reopenRefreshCountForTesting
        host.setPanelVisible(true)
        try await settled { spy.refreshLiveCalls == 1 && model.liveBattery?.percent == 49 && model.liveCodec == .ldac }
        #expect(host.reopenRefreshCountForTesting == refreshesBefore + 1)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.batteryPercent == 49)
        #expect(readSlot(1).contains("LDAC"))
        #expect(readSlot(6).isEmpty) // Clock rollover into empty next day clears todayLabel ("1h 30m" -> "") on reopen!

        // Reopen when already visible still requests showIfHidden (2) and refreshes without hiding.
        host.handleApplicationReopen()
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        #expect(hdr.toggleRequested == 2)
        #expect(host.reopenRefreshCountForTesting == refreshesBefore + 2)

        // 3. Unreadable history JSON surfaces ListeningMetrics.storageError in text slot 22 (A-S5-24).
        let corruptBase = tempDir.appendingPathComponent("MetricsCorrupt")
        let corruptStore = MetricsStore(baseDirectory: corruptBase)
        let corruptDev = try corruptStore.deviceID(forRawAddress: "aa:bb:cc:dd:ee:99")
        try corruptStore.saveIndex(MetricsIndexFile(devices: [
            MetricsDeviceRecord(
                id: corruptDev, alias: "Corrupt-XM6", historyEnabled: true, historyPaused: false,
                batteryEnabled: true, batteryPaused: false, createdAt: baseDate, lastSeenAt: baseDate
            ),
        ]))
        let corruptHistoryURL = corruptStore.historyURL(for: corruptDev)
        try FileManager.default.createDirectory(at: corruptHistoryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{corrupt-json".utf8).write(to: corruptHistoryURL)

        let corruptMetrics = ListeningMetrics(store: corruptStore, clock: clock, audioBackend: FakeCoreAudioBackend())
        defer { corruptMetrics.stop() }
        corruptMetrics.selectedDeviceID = corruptDev
        let cModel = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let cControls = SceneController(model: cModel, sample: true, sampleMetrics: corruptMetrics)
        let cHost = try #require(MuffleHostEngine(sample: true, model: cModel, controls: cControls, autoConnect: false))
        defer { cHost.destroy() }
        cModel.connect()
        try await settled { cModel.isConnected }

        #expect(cHost.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: &bars, historyBarsLen: bars.count
        ) == 1)
        var errBuf = [UInt8](repeating: 0, count: 512)
        let errLen = cHost.readText(slot: 22, index: 0, into: &errBuf, len: errBuf.count)
        let errText = String(decoding: errBuf.prefix(Int(errLen)), as: UTF8.self)
        #expect(!errText.isEmpty)
        #expect(errText == corruptMetrics.storageError)
    }

    @Test("Layered issue dismissal binds generation, preserves Quick Listen interruption across duplicate dismiss, and hides dismiss on library storage error (A-S5-25)")
    func layeredIssueDismissalPreservesQuickListenInterruptionAndLibraryErrorIsNonDismissable() async throws {
        // 1. Persisted Quick Listen interruption layered beneath an unrelated action error.
        let suite = "dev.sarzgit.muffle.s5.issue.\(UUID().uuidString)"
        let defs = try #require(UserDefaults(suiteName: suite))
        defer { defs.removePersistentDomain(forName: suite) }
        defs.set(true, forKey: "QuickListenInterrupted.v1")

        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controls = SceneController(model: model, sample: true, markerDefaults: defs)
        controls.overlay = false
        let host = try #require(MuffleHostEngine(sample: true, model: model, controls: controls, autoConnect: false))
        defer { host.destroy() }

        // While disconnected, applying a scene produces an unrelated actionIssue layered over interruptionIssue.
        let firstScene = try #require(controls.library.scenes.first)
        controls.apply(firstScene)
        #expect(controls.issue?.contains("Connect your WH-1000XM6") == true)

        var hdr = MuffleHostHeaderC()
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.hasIssue == 1)
        #expect(hdr.issueDismissable == 1)
        let gen1 = hdr.issueGeneration
        #expect(gen1 > 0)

        // Two pre-sync dismissals carrying gen1 MUST clear only the top action error and preserve interruptionIssue!
        host.dismissIssue(expectedGeneration: gen1)
        host.dismissIssue(expectedGeneration: gen1)
        #expect(controls.issue?.contains("Quick Listen was interrupted") == true)
        #expect(defs.bool(forKey: "QuickListenInterrupted.v1") == true)

        // Next poll exposes the newly uncovered interruption under a fresh generation gen2 != gen1.
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        let gen2 = hdr.issueGeneration
        #expect(gen2 > 0 && gen2 != gen1)
        #expect(hdr.issueDismissable == 1)

        // Explicit dismissal bound to gen2 acknowledges and clears the interruption marker.
        host.dismissIssue(expectedGeneration: gen2)
        #expect(controls.issue == nil)
        #expect(defs.bool(forKey: "QuickListenInterrupted.v1") == false)

        // When no dismissible issue exists, host exposes generation 0 while retaining a monotonic counter (A-S5-25).
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.issueDismissable == 0)
        #expect(hdr.issueGeneration == 0)

        // Triggering a subsequent issue after clearing MUST advance monotonically (gen3 > gen2 > gen1) and
        // reject old-generation replays (gen1 and gen2) cleanly (A-S5-25).
        controls.apply(firstScene)
        #expect(controls.issue != nil)
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        let gen3 = hdr.issueGeneration
        #expect(gen3 > gen2 && gen3 > gen1)
        host.dismissIssue(expectedGeneration: gen1)
        host.dismissIssue(expectedGeneration: gen2)
        #expect(controls.issue != nil)
        host.dismissIssue(expectedGeneration: gen3)
        #expect(controls.issue == nil)

        // 2. Library-only storage error sets hasIssue=1, issueDismissable=0, issueGeneration=0.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-s5-corrupt-scenes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let badScenesURL = tempDir.appendingPathComponent("Scenes-v1.json")
        try Data("{not-valid-json".utf8).write(to: badScenesURL)
        let badLibrary = SceneLibrary(file: badScenesURL)
        #expect(badLibrary.storageError != nil)

        let libModel = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let libControls = SceneController(model: libModel, sample: true, library: badLibrary)
        let libHost = try #require(MuffleHostEngine(sample: true, model: libModel, controls: libControls, autoConnect: false))
        defer { libHost.destroy() }
        #expect(libHost.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.hasIssue == 1)
        #expect(hdr.issueDismissable == 0)
        #expect(hdr.issueGeneration == 0)
        var issueBuf = [UInt8](repeating: 0, count: 256)
        let issueLen = libHost.readText(slot: 4, index: 0, into: &issueBuf, len: issueBuf.count)
        #expect(!String(decoding: issueBuf.prefix(Int(issueLen)), as: UTF8.self).isEmpty)
        libHost.dismissIssue(expectedGeneration: 0)
        #expect(badLibrary.storageError != nil)
    }

    @Test("Panel focus tracks only the BloodUI panel across Settings, sheets, and updater windows, and reopen clamps and orders front (A-S5-27, A-S5-30)")
    func panelFocusIsolationAndReopenClampAndOrderFront() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        controls.overlay = false
        let smallScreen = NSRect(x: 0, y: 0, width: 1280, height: 500)
        let host = try #require(MuffleHostEngine(
            sample: true,
            model: model,
            controls: controls,
            autoConnect: false,
            screenVisibleFrameProvider: { _ in smallScreen }
        ))
        defer { host.destroy() }
        model.connect()
        try await settled { model.isConnected }

        let panelWin = NSPanel(
            contentRect: NSRect(x: 100, y: -120, width: 398, height: 620),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panelWin.title = "Muffle · Blood UI Demo"
        panelWin.isReleasedWhenClosed = false
        defer { panelWin.close() }
        host.registerPanelWindowForTesting(panelWin)

        let settingsWin = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 560, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWin.title = "Muffle Settings"
        settingsWin.isReleasedWhenClosed = false
        defer { settingsWin.close() }

        let sheetWin = NSWindow(
            contentRect: NSRect(x: 240, y: 240, width: 320, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheetWin.title = ""
        sheetWin.isReleasedWhenClosed = false
        defer { sheetWin.close() }

        let updaterWin = NSWindow(
            contentRect: NSRect(x: 260, y: 260, width: 420, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        updaterWin.title = "Software Update"
        updaterWin.isReleasedWhenClosed = false
        defer { updaterWin.close() }

        // 1. Poll exposes display-clamped panelMaxHeight = floor(500 - 44) = 456 (A-S5-30).
        var hdr = MuffleHostHeaderC()
        #expect(host.pollState(
            header: &hdr, expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
            eqBands: nil, eqBandsLen: 0, eqFreqs: nil, eqFreqsLen: 0,
            eqPresets: nil, eqPresetsLen: 0, historyBars: nil, historyBarsLen: 0
        ) == 1)
        #expect(hdr.panelMaxHeight == 456)

        // 2. Becoming key on Settings, a sheet, or a Sparkle updater window revokes panel focus and releases panel Quick Listen (A-S5-27).
        host.handleWindowBecameKey(panelWin)
        #expect(host.isPanelKeyFocusedForTesting == true)
        host.quickListenAction(0, expectedEpoch: host.currentControlEpoch)
        try await settled { controls.quickSource == .panel }

        host.handleWindowBecameKey(settingsWin)
        #expect(host.isPanelKeyFocusedForTesting == false)
        try await settled { controls.quickSource == nil }

        host.handleWindowBecameKey(sheetWin)
        #expect(host.isPanelKeyFocusedForTesting == false)

        host.handleWindowBecameKey(updaterWin)
        #expect(host.isPanelKeyFocusedForTesting == false)

        // Resigning key on an unrelated window does not spoof panel state, while panel becoming key restores focus.
        host.handleWindowResignedKey(updaterWin)
        #expect(host.isPanelKeyFocusedForTesting == false)
        host.handleWindowBecameKey(panelWin)
        #expect(host.isPanelKeyFocusedForTesting == true)

        // 3. Reopen while visible explicitly orders the panel window front AND clamps frame strictly inside visible screen (A-S5-27, A-S5-30).
        let ordersBefore = host.panelOrderFrontCountForTesting
        host.handleApplicationReopen()
        #expect(host.panelOrderFrontCountForTesting == ordersBefore + 1)
        #expect(panelWin.frame.minY >= smallScreen.minY + 8 - 0.5)
        #expect(panelWin.frame.maxY <= smallScreen.maxY - 8 + 0.5)
        #expect(panelWin.frame.height <= smallScreen.height - 16 + 0.5)
    }

    @Test("SwiftUI CremaPanel binds Dismiss to monotonic issue token so replacement Quick Listen warning survives an in-flight press (A-S5-35)")
    func swiftUIDismissTokenBlocksReplacementQuickListenAcknowledgement() async throws {
        let suite = "dev.sarzgit.muffle.s5.swiftui.issue.\(UUID().uuidString)"
        let defs = try #require(UserDefaults(suiteName: suite))
        defer { defs.removePersistentDomain(forName: suite) }
        defs.set(true, forKey: "QuickListenInterrupted.v1")

        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controls = SceneController(model: model, sample: true, markerDefaults: defs)
        controls.overlay = false

        // Trigger an unrelated action error layered over the persisted Quick Listen interruption.
        let firstScene = try #require(controls.library.scenes.first)
        controls.apply(firstScene)
        let actionDisplayed = try #require(controls.displayedIssue)
        #expect(actionDisplayed.text.contains("Connect your WH-1000XM6"))

        // Render CremaPanel inside a real NSHostingView while the action error is displayed.
        let hosting = NSHostingView(rootView: CremaPanel(controls: controls, login: .offline(), updates: nil, snapshot: false, close: {}))
        hosting.frame = NSRect(x: 0, y: 0, width: 398, height: 340)
        hosting.layoutSubtreeIfNeeded()

        // Capture the Dismiss token as a SwiftUI button press would at mouse-down, then trigger a
        // Quick Listen shortcut mid-press that replaces actionIssue with interruptionIssue (SceneController.swift:371).
        let capturedActionToken = actionDisplayed.token
        controls.shortcut("listen", down: true)
        let replacementDisplayed = try #require(controls.displayedIssue)
        #expect(replacementDisplayed.text.contains("Quick Listen was interrupted"))
        #expect(replacementDisplayed.token != capturedActionToken)
        hosting.layoutSubtreeIfNeeded()

        // Releasing the stale Dismiss action bound to capturedActionToken MUST be rejected and MUST NOT
        // acknowledge or clear the replacement Quick Listen interruption or its persisted marker!
        #expect(controls.dismissIssue(expected: capturedActionToken) == false)
        #expect(controls.displayedIssue?.token == replacementDisplayed.token)
        #expect(defs.bool(forKey: "QuickListenInterrupted.v1") == true)

        // Genuine dismissal bound to the replacement token succeeds and clears the marker.
        #expect(controls.dismissIssue(expected: replacementDisplayed.token) == true)
        #expect(controls.displayedIssue == nil)
        #expect(defs.bool(forKey: "QuickListenInterrupted.v1") == false)

        // A subsequent error gets a strictly distinct monotonic token; replaying older tokens fails.
        controls.apply(firstScene)
        let thirdDisplayed = try #require(controls.displayedIssue)
        #expect(thirdDisplayed.token != capturedActionToken && thirdDisplayed.token != replacementDisplayed.token)
        #expect(controls.dismissIssue(expected: capturedActionToken) == false)
        #expect(controls.dismissIssue(expected: replacementDisplayed.token) == false)
        #expect(controls.displayedIssue?.token == thirdDisplayed.token)
    }

    @Test("SwiftUI QuickListenControls splits Start/Stop actions and latches physical holds across expiry and disabled presses (A-S5-36)")
    func swiftUIQuickListenSplitTimerAndPhysicalHoldLatch() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        controls.overlay = false
        controls.timedHoldDurationOverride = .milliseconds(80)
        model.connect()
        try await settled { model.isConnected }

        // 1. Stop button action crossing timer expiry MUST NOT restart a fresh timed hold.
        QuickListenControls.performTimedStart(controls: controls, disabled: false)
        try await settled { controls.quickSource == .timed }

        let viewDuringTimed = NSHostingView(rootView: QuickListenControls(controls: controls, busy: controls.busy, source: controls.quickSource))
        viewDuringTimed.frame = NSRect(x: 0, y: 0, width: 380, height: 32)
        viewDuringTimed.layoutSubtreeIfNeeded()

        // Wait for the short timed hold to expire naturally while Stop action is still in flight.
        try await settled { controls.quickSource == nil && !controls.busy }
        QuickListenControls.performTimedStop(controls: controls)
        try await Task.sleep(for: .milliseconds(30))
        #expect(controls.quickSource == nil)

        // 2. Physical pointer hold latch: after 30s expiry or external end, continued pointer movement
        // MUST NOT rearm a new hold until physical release (pointerEnded).
        var latch = QuickListenGestureLatch()
        #expect(latch.pointerChanged(canStart: true) == true)
        controls.begin(.panel)
        try await settled { controls.quickSource == .panel }

        // Continued pointer movement while holding emits zero extra starts.
        #expect(latch.pointerChanged(canStart: true) == false)

        // Hold expires / ends externally while pointer is STILL held down.
        controls.release()
        try await settled { controls.quickSource == nil && !controls.busy }
        latch.activeHoldEndedExternally()

        // Continued pointer movement after expiry MUST NOT rearm a hold!
        #expect(latch.pointerChanged(canStart: true) == false)
        #expect(latch.pointerChanged(canStart: true) == false)
        #expect(controls.quickSource == nil)

        // Physical release clears the latch without emitting a stray release, allowing a fresh deliberate press later.
        #expect(latch.pointerEnded() == false)
        #expect(latch.pointerChanged(canStart: true) == true)
        #expect(latch.pointerEnded() == true)

        // 3. Disabled press latch: pressing while busy/disabled latches the physical press so transitioning
        // to idle while still dragging cannot start a hold until release.
        #expect(latch.pointerChanged(canStart: false) == false)
        #expect(latch.pointerChanged(canStart: true) == false)
        #expect(latch.pointerEnded() == false)
        #expect(latch.pointerChanged(canStart: true) == true)
        #expect(latch.pointerEnded() == true)

        // 4. Keyboard hold latch obeys the same non-rearming invariant across expiry, repeats, and overlapping Space/Return keys (A-S5-36, A-S5-42).
        #expect(latch.keyDown(.space, canStart: true) == true)
        #expect(latch.keyDown(.space, canStart: true) == false)
        // Overlapping Return press + release while Space owns the hold MUST NOT prematurely release!
        #expect(latch.keyDown(.enter, canStart: true) == false)
        #expect(latch.keyUp(.enter) == false)
        #expect(latch.latchedKey == .space)
        #expect(latch.keyboardStartedKey == .space)
        #expect(latch.keyUp(.space) == true)
        #expect(latch.latchedKey == nil)

        // Symmetric: Return owns hold; overlapping Space press + release does not release early.
        #expect(latch.keyDown(.enter, canStart: true) == true)
        #expect(latch.keyDown(.space, canStart: true) == false)
        #expect(latch.keyUp(.space) == false)
        #expect(latch.latchedKey == .enter)
        #expect(latch.keyUp(.enter) == true)

        // External expiry while Space is held blocks both Space repeats and overlapping Return until Space releases.
        #expect(latch.keyDown(.space, canStart: true) == true)
        latch.activeHoldEndedExternally()
        #expect(latch.keyDown(.space, canStart: true) == false)
        #expect(latch.keyDown(.enter, canStart: true) == false)
        #expect(latch.keyUp(.enter) == false)
        #expect(latch.keyUp(.space) == false)
        #expect(latch.keyDown(.space, canStart: true) == true)
        #expect(latch.keyUp(.space) == true)
    }

    @Test("Startup.begin initializes NSApplication.shared before live recovery and isolates recoveryDomain for file, defaults-only, and unreadable markers (A-S5-37, A-S5-43)")
    func startupBeginInitializesNSAppForPendingAndUnreadableMarkers() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("muffle-s5-startup-\(UUID().uuidString)")
        let supportDir = tempRoot.appendingPathComponent("Support", isDirectory: true)
        let prefsDir = tempRoot.appendingPathComponent("Preferences", isDirectory: true)
        let cremaDir = supportDir.appendingPathComponent(Startup.folder, isDirectory: true)
        try fm.createDirectory(at: cremaDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: prefsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
        defer { try? fm.removeItem(at: tempRoot) }

        let suite = "dev.sarzgit.muffle.s5.startup.\(UUID().uuidString)"
        let defs = try #require(UserDefaults(suiteName: suite))
        defer { defs.removePersistentDomain(forName: suite) }

        // 1. Isolated file-marker launch path: cancel keeps marker intact and fails closed; confirm clears marker.
        let markerFile = cremaDir.appendingPathComponent("QuickListen.v1")
        let seededMarker = Interruption(file: markerFile)
        try seededMarker.mark()
        seededMarker.abandon()

        var confirmCalls = 0
        var errorCalls = 0
        var nsAppPresentDuringAlert = false
        let cancelledResult = Startup.begin(
            bundleIdentifier: Startup.bundleID,
            supportDirectory: supportDir,
            preferencesDirectory: prefsDir,
            defaults: defs,
            recoveryDomain: suite,
            retainLock: false,
            presentConfirmAlert: {
                confirmCalls += 1
                nsAppPresentDuringAlert = (NSApp != nil)
                return false
            },
            presentErrorAlert: { errorCalls += 1 }
        )
        #expect(cancelledResult == false)
        #expect(confirmCalls == 1)
        #expect(errorCalls == 0)
        #expect(nsAppPresentDuringAlert == true)
        #expect(fm.fileExists(atPath: markerFile.path) == true)

        confirmCalls = 0
        errorCalls = 0
        nsAppPresentDuringAlert = false
        let confirmedResult = Startup.begin(
            bundleIdentifier: Startup.bundleID,
            supportDirectory: supportDir,
            preferencesDirectory: prefsDir,
            defaults: defs,
            recoveryDomain: suite,
            retainLock: false,
            presentConfirmAlert: {
                confirmCalls += 1
                nsAppPresentDuringAlert = (NSApp != nil)
                return true
            },
            presentErrorAlert: { errorCalls += 1 }
        )
        #expect(confirmedResult == true)
        #expect(confirmCalls == 1)
        #expect(errorCalls == 0)
        #expect(nsAppPresentDuringAlert == true)
        #expect(fm.fileExists(atPath: markerFile.path) == false)

        // 2. Isolated defaults-only pending marker (no QuickListen.v1 file): cancel preserves warning, confirm clears isolated domain.
        defs.set(true, forKey: Startup.warning)
        defs.synchronize()
        confirmCalls = 0
        errorCalls = 0
        let defaultsCancelled = Startup.begin(
            bundleIdentifier: Startup.bundleID,
            supportDirectory: supportDir,
            preferencesDirectory: prefsDir,
            defaults: defs,
            recoveryDomain: suite,
            retainLock: false,
            presentConfirmAlert: {
                confirmCalls += 1
                return false
            },
            presentErrorAlert: { errorCalls += 1 }
        )
        #expect(defaultsCancelled == false)
        #expect(confirmCalls == 1)
        #expect(errorCalls == 0)
        #expect(defs.bool(forKey: Startup.warning) == true)

        confirmCalls = 0
        errorCalls = 0
        let defaultsConfirmed = Startup.begin(
            bundleIdentifier: Startup.bundleID,
            supportDirectory: supportDir,
            preferencesDirectory: prefsDir,
            defaults: defs,
            recoveryDomain: suite,
            retainLock: false,
            presentConfirmAlert: {
                confirmCalls += 1
                return true
            },
            presentErrorAlert: { errorCalls += 1 }
        )
        #expect(defaultsConfirmed == true)
        #expect(confirmCalls == 1)
        #expect(errorCalls == 0)
        #expect(defs.bool(forKey: Startup.warning) == false)

        // Clean launch with zero pending markers succeeds without prompting.
        confirmCalls = 0
        errorCalls = 0
        let cleanResult = Startup.begin(
            bundleIdentifier: Startup.bundleID,
            supportDirectory: supportDir,
            preferencesDirectory: prefsDir,
            defaults: defs,
            recoveryDomain: suite,
            retainLock: false,
            presentConfirmAlert: {
                confirmCalls += 1
                return true
            },
            presentErrorAlert: { errorCalls += 1 }
        )
        #expect(cleanResult == true)
        #expect(confirmCalls == 0)
        #expect(errorCalls == 0)

        // 3. Isolated unreadable-marker launch path: corrupt Preferences plist for recoveryDomain fails closed and invokes error alert with NSApp initialized.
        let corruptPlist = prefsDir.appendingPathComponent(suite + ".plist")
        try Data("{corrupt-plist".utf8).write(to: corruptPlist)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: corruptPlist.path)

        confirmCalls = 0
        errorCalls = 0
        var nsAppPresentDuringError = false
        let unreadableResult = Startup.begin(
            bundleIdentifier: Startup.bundleID,
            supportDirectory: supportDir,
            preferencesDirectory: prefsDir,
            defaults: defs,
            recoveryDomain: suite,
            retainLock: false,
            presentConfirmAlert: {
                confirmCalls += 1
                return true
            },
            presentErrorAlert: {
                errorCalls += 1
                nsAppPresentDuringError = (NSApp != nil)
            }
        )
        #expect(unreadableResult == false)
        #expect(confirmCalls == 0)
        #expect(errorCalls == 1)
        #expect(nsAppPresentDuringError == true)
    }

    @Test("Variant B shares quiet login-launch decision and hidden-status-item fallback with Variant A (A-S5-44)")
    func loginLaunchQuietStartAndHiddenStatusItemFallback() async throws {
        // 1. Shared AppleEvent detector distinguishes Login Item open from manual open.
        let loginEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        loginEvent.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        let manualEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        #expect(LaunchBehavior.isLaunchedAtLogin(event: loginEvent) == true)
        #expect(LaunchBehavior.isLaunchedAtLogin(event: manualEvent) == false)
        #expect(LaunchBehavior.isLaunchedAtLogin(event: nil) == false)

        func pollHeader(_ host: MuffleHostEngine) -> MuffleHostHeaderC {
            var h = MuffleHostHeaderC()
            _ = host.pollState(
                header: &h,
                expectedSize: UInt64(MemoryLayout<MuffleHostHeaderC>.size),
                eqBands: nil, eqBandsLen: 0,
                eqFreqs: nil, eqFreqsLen: 0,
                eqPresets: nil, eqPresetsLen: 0,
                historyBars: nil, historyBarsLen: 0
            )
            return h
        }

        // 2. Manual launch starts visible (initialVisible == 1, panel presented).
        do {
            let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
            let controls = SceneController(model: model, sample: true)
            let host = try #require(MuffleHostEngine(
                sample: false, model: model, controls: controls, autoConnect: false, launchedAtLogin: false
            ))
            defer { host.destroy() }
            let h = pollHeader(host)
            #expect(h.initialVisible == 1)
            #expect(h.toggleRequested == 0)
            #expect(controls.panel.presented == true)
        }

        // 3. Deferred live resolution on willFinishLaunching(launchedAtLogin: false) starts hidden to avoid flash, then requests show (toggleRequested == 2).
        do {
            let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
            let controls = SceneController(model: model, sample: true)
            let host = try #require(MuffleHostEngine(
                sample: false, model: model, controls: controls, autoConnect: false, launchedAtLogin: nil
            ))
            defer { host.destroy() }
            let initial = pollHeader(host)
            #expect(initial.initialVisible == 0)
            #expect(initial.toggleRequested == 0)
            host.handleWillFinishLaunching(launchedAtLogin: false)
            let afterLaunch = pollHeader(host)
            #expect(afterLaunch.toggleRequested == 2)
        }

        // 4. Login launch with visible status item starts hidden (initialVisible == 0) and stays quiet in menu bar.
        do {
            let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
            let controls = SceneController(model: model, sample: true)
            let host = try #require(MuffleHostEngine(
                sample: false,
                model: model,
                controls: controls,
                autoConnect: false,
                launchedAtLogin: true,
                statusItemVisibleProvider: { true },
                loginFallbackChecks: 3,
                loginFallbackInterval: .milliseconds(5)
            ))
            defer { host.destroy() }
            let initial = pollHeader(host)
            #expect(initial.initialVisible == 0)
            #expect(initial.toggleRequested == 0)
            #expect(controls.panel.presented == false)
            try await Task.sleep(for: .milliseconds(40))
            let settledHdr = pollHeader(host)
            #expect(settledHdr.toggleRequested == 0)
            #expect(controls.panel.presented == false)
        }

        // 5. Login launch with hidden/notch-obscured status item triggers fallback show request (toggleRequested == 2).
        do {
            let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
            let controls = SceneController(model: model, sample: true)
            let host = try #require(MuffleHostEngine(
                sample: false,
                model: model,
                controls: controls,
                autoConnect: false,
                launchedAtLogin: true,
                statusItemVisibleProvider: { false },
                loginFallbackChecks: 3,
                loginFallbackInterval: .milliseconds(5)
            ))
            defer { host.destroy() }
            let initial = pollHeader(host)
            #expect(initial.initialVisible == 0)
            #expect(initial.toggleRequested == 0)
            var requestedShow = false
            try await settled {
                if pollHeader(host).toggleRequested == 2 {
                    requestedShow = true
                }
                return requestedShow
            }
            #expect(requestedShow == true)
        }
    }

    @Test("MuffleHostEngine observes controls.overlay and updates the status icon warning in both toggle directions (A-S5-45)")
    func overlayToggleUpdatesStatusIconInBothDirections() async throws {
        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controls = SceneController(model: model, sample: true)
        controls.overlay = true

        // Seed an active issue while overlay is enabled (suppresses status-bar warning triangle).
        let firstScene = try #require(controls.library.scenes.first)
        controls.apply(firstScene)
        try #require(controls.issue != nil)

        let host = try #require(MuffleHostEngine(
            sample: true, model: model, controls: controls, autoConnect: false
        ))
        defer { host.destroy() }

        #expect(host.statusIconSymbolForTesting != "exclamationmark.triangle")
        #expect(host.statusIconLabelForTesting == "Muffle, not connected")

        // Turning overlay OFF with an active issue MUST automatically switch the status icon to warning.
        controls.overlay = false
        try await settled { host.statusIconSymbolForTesting == "exclamationmark.triangle" }
        #expect(host.statusIconLabelForTesting == "Muffle needs attention")

        // Turning overlay back ON MUST automatically restore the normal status icon.
        controls.overlay = true
        try await settled { host.statusIconSymbolForTesting != "exclamationmark.triangle" }
        #expect(host.statusIconLabelForTesting == "Muffle, not connected")
    }

    @Test("SwiftUI QuickListenControls accessibility activation and semantics match BloodUI across all four states and preserve physical latches (A-S5-49, A-S5-51, A-S5-52)")
    func swiftUIQuickListenAccessibilityActivationParityAcrossAllFourStates() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true)
        controls.overlay = false
        model.connect()
        try await settled { model.isConnected }

        // 0. Verify exposed accessibility semantics across all four ownership states (A-S5-52).
        let idleSem = QuickListenControls.holdAccessibilitySemantics(busy: false, source: nil)
        #expect(idleSem.label == "Quick Listen")
        #expect(idleSem.hint == "Activate for ten seconds, or hold Space while focused.")
        #expect(idleSem.isButton == true)
        #expect(idleSem.isEnabled == true)
        #expect(idleSem.exposesActivateAction == true)

        let panelSem = QuickListenControls.holdAccessibilitySemantics(busy: true, source: .panel)
        #expect(panelSem.label == "Release Quick Listen")
        #expect(panelSem.hint == "Activate to release Quick Listen.")
        #expect(panelSem.isButton == true)
        #expect(panelSem.isEnabled == true)
        #expect(panelSem.exposesActivateAction == true)

        let shortcutSem = QuickListenControls.holdAccessibilitySemantics(busy: true, source: .shortcut)
        #expect(shortcutSem.label == "Quick Listen")
        #expect(shortcutSem.hint == "Quick Listen is active from your keyboard shortcut.")
        #expect(shortcutSem.isButton == false)
        #expect(shortcutSem.isEnabled == false)
        #expect(shortcutSem.exposesActivateAction == false)

        let timedSem = QuickListenControls.holdAccessibilitySemantics(busy: true, source: .timed)
        #expect(timedSem.label == "Quick Listen")
        #expect(timedSem.hint == "Timed Quick Listen is active. Use Stop to end it.")
        #expect(timedSem.isButton == false)
        #expect(timedSem.isEnabled == false)
        #expect(timedSem.exposesActivateAction == false)

        // Render SwiftUI QuickListenControls across all four states in NSHostingView.
        for (b, src) in [(false, nil), (true, SceneController.HoldSource.panel), (true, .shortcut), (true, .timed)] as [(Bool, SceneController.HoldSource?)] {
            let hosting = NSHostingView(rootView: QuickListenControls(controls: controls, busy: b, source: src))
            hosting.frame = NSRect(x: 0, y: 0, width: 380, height: 32)
            hosting.layoutSubtreeIfNeeded()
        }

        var latch = QuickListenGestureLatch()

        // 1. Idle: accessibility activation starts a 10-second timed hold.
        QuickListenControls.performHoldAccessibilityActivate(
            controls: controls,
            latch: &latch,
            holdDisabled: false,
            timerDisabled: false
        )
        try await settled { controls.quickSource == .timed }
        #expect(controls.quickSource == .timed)

        // 2. Timed-held: accessibility activation on hold pill is a strict no-op, preserving timed ownership.
        QuickListenControls.performHoldAccessibilityActivate(
            controls: controls,
            latch: &latch,
            holdDisabled: true,
            timerDisabled: false
        )
        try await Task.sleep(for: .milliseconds(25))
        #expect(controls.quickSource == .timed)
        QuickListenControls.performTimedStop(controls: controls)
        try await settled { controls.quickSource == nil && !controls.busy }

        // 3. Panel-held with active physical pointer press: accessibility release ends panel hold
        // WITHOUT clearing pointerLatched, so continued movement cannot rearm before physical release (A-S5-51).
        #expect(latch.pointerChanged(canStart: true) == true)
        controls.begin(.panel)
        try await settled { controls.quickSource == .panel }
        QuickListenControls.performHoldAccessibilityActivate(
            controls: controls,
            latch: &latch,
            holdDisabled: false,
            timerDisabled: true
        )
        try await settled { controls.quickSource == nil && !controls.busy }
        #expect(controls.quickSource == nil)
        #expect(latch.pointerLatched == true)
        #expect(latch.pointerStartedHold == false)
        // Continued pointer movement MUST NOT rearm a new hold!
        #expect(latch.pointerChanged(canStart: true) == false)
        #expect(controls.quickSource == nil)
        // Physical release clears the latch without emitting a stray release; fresh press then works.
        #expect(latch.pointerEnded() == false)
        #expect(latch.pointerLatched == false)
        #expect(latch.pointerChanged(canStart: true) == true)
        #expect(latch.pointerEnded() == true)

        // 3b. Panel-held with active physical keyboard Space hold: accessibility release preserves latchedKey.
        #expect(latch.keyDown(.space, canStart: true) == true)
        controls.begin(.panel)
        try await settled { controls.quickSource == .panel }
        QuickListenControls.performHoldAccessibilityActivate(
            controls: controls,
            latch: &latch,
            holdDisabled: false,
            timerDisabled: true
        )
        try await settled { controls.quickSource == nil && !controls.busy }
        #expect(latch.latchedKey == .space)
        #expect(latch.keyboardStartedKey == nil)
        #expect(latch.keyDown(.space, canStart: true) == false)
        #expect(latch.keyUp(.space) == false)
        #expect(latch.latchedKey == nil)
        #expect(latch.keyDown(.space, canStart: true) == true)
        #expect(latch.keyUp(.space) == true)

        // 4. Shortcut-held: accessibility activation is a strict no-op, preserving shortcut ownership.
        controls.begin(.shortcut)
        try await settled { controls.quickSource == .shortcut }
        QuickListenControls.performHoldAccessibilityActivate(
            controls: controls,
            latch: &latch,
            holdDisabled: true,
            timerDisabled: true
        )
        try await Task.sleep(for: .milliseconds(25))
        #expect(controls.quickSource == .shortcut)
        controls.release()
        try await settled { controls.quickSource == nil && !controls.busy }
    }
}

@Suite("Stage 5 Variant B Synchronous Production Teardown")
struct Stage5SynchronousTeardownTests {
    @Test("Production synchronous destroy() drains applied Quick Listen hold and records failed restoration (A-S5-02, N-S5-03)")
    func productionSynchronousDestroyDrainsAppliedQuickListenHold() throws {
        // Execute directly on the OS main CFRunLoop outside any DispatchQueue.main / MainActor task,
        // matching the exact C-ABI invocation context of `muffle_host_destroy` from Blood `main()`.
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
            MainActor.assumeIsolated {
                defer { done.signal() }
                do {
                    func spinUntil(_ condition: () -> Bool) throws {
                        let deadline = Date().addingTimeInterval(2.5)
                        while !condition(), Date() < deadline {
                            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
                        }
                        try #require(condition())
                    }

                    // 1. Successful synchronous teardown via production MuffleHostEngine.destroy()
                    do {
                        let sample = SampleHeadset(variant: "default")
                        let model = HeadsetModel(opener: { sample })
                        let suite = "dev.sarzgit.muffle.syncdestroy.ok.\(UUID().uuidString)"
                        let defs = try #require(UserDefaults(suiteName: suite))
                        defer { defs.removePersistentDomain(forName: suite) }
                        let controls = SceneController(model: model, sample: true, markerDefaults: defs)
                        controls.overlay = false
                        let host = try #require(MuffleHostEngine(
                            sample: true, model: model, controls: controls, autoConnect: true, holdDrainTimeout: 2.0
                        ))
                        try spinUntil { model.isConnected }

                        host.quickListenAction(1, expectedEpoch: host.currentControlEpoch)
                        try spinUntil {
                            controls.quickSource == .timed
                                && sample.state.noise == NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 20)
                        }
                        host.destroy()
                        #expect(controls.locked)
                        #expect(controls.quickSource == nil)
                        #expect(sample.state.noise?.mode == .noiseCancelling)
                        #expect(defs.bool(forKey: "QuickListenInterrupted.v1") == false)
                    }

                    // 2. Failed restoration during production synchronous destroy() retains QuickListenInterrupted.v1
                    do {
                        let sample = SampleHeadset(variant: "default")
                        let model = HeadsetModel(opener: { sample })
                        let suite = "dev.sarzgit.muffle.syncdestroy.fail.\(UUID().uuidString)"
                        let defs = try #require(UserDefaults(suiteName: suite))
                        defer { defs.removePersistentDomain(forName: suite) }
                        let controls = SceneController(model: model, sample: true, markerDefaults: defs)
                        controls.overlay = false
                        let host = try #require(MuffleHostEngine(
                            sample: true, model: model, controls: controls, autoConnect: true, holdDrainTimeout: 2.0
                        ))
                        try spinUntil { model.isConnected }

                        host.quickListenAction(1, expectedEpoch: host.currentControlEpoch)
                        try spinUntil {
                            controls.quickSource == .timed
                                && sample.state.noise == NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 20)
                        }
                        sample.coordinator?.send = { _, complete in
                            complete(.failure(HeadsetError.disconnected))
                        }
                        host.destroy()
                        #expect(controls.locked)
                        #expect(defs.bool(forKey: "QuickListenInterrupted.v1") == true)

                        let reopenedModel = HeadsetModel(opener: { SampleHeadset(variant: "default") })
                        let reopenedControls = SceneController(model: reopenedModel, sample: true, markerDefaults: defs)
                        #expect(reopenedControls.issue?.contains("Quick Listen was interrupted") == true)
                    }
                } catch {
                    failure = error
                }
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        let waitResult = done.wait(timeout: .now() + 8.0)
        #expect(waitResult == .success)
        if let failure { throw failure }
    }

    @Test("Live BloodUI panel anchors beneath menu bar status item on initial show and toggle reopen, preserves dragged position, and falls back to top-right when hidden under notch (W8)")
    @MainActor
    func bloodUILivePanelAnchorsUnderStatusItem() throws {
        let visibleArea = NSRect(x: 0, y: 0, width: 1710, height: 1035)
        let iconFrame = NSRect(x: 1480, y: 1035, width: 28, height: 38)
        var currentPlacement: (frame: NSRect, visibleFrame: NSRect)? = (iconFrame, visibleArea)

        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controls = SceneController(model: model, sample: true)
        controls.overlay = false
        let host = try #require(MuffleHostEngine(
            sample: false,
            model: model,
            controls: controls,
            autoConnect: false,
            installStatusItem: false,
            observeSystemEvents: false,
            launchedAtLogin: false,
            statusItemPlacementProvider: { currentPlacement },
            screenVisibleFrameProvider: { _ in visibleArea }
        ))
        defer { host.destroy() }

        let panel = NSPanel(
            contentRect: NSRect(x: 656, y: 245, width: 398, height: 392),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        host.registerPanelWindowForTesting(panel)

        // 1. Initial show anchors beneath status item (clamped to 12pt right margin, 8pt below menu bar).
        #expect(host.anchorPanelUnderStatusItemIfNeeded())
        #expect(abs(panel.frame.minX - 1295.0) <= 1.0)
        #expect(abs(panel.frame.maxY - (visibleArea.maxY - 8.0)) <= 1.0)

        // 2. User drags panel elsewhere: ordinary key/poll calls preserve user-dragged position.
        panel.setFrameOrigin(NSPoint(x: 420, y: 310))
        #expect(!host.anchorPanelUnderStatusItemIfNeeded())
        #expect(abs(panel.frame.minX - 420.0) <= 1.0)

        // 3. Closing panel and toggling open from menu bar re-anchors under status item.
        host.setPanelVisible(false)
        host.handleStatusClick()
        host.setPanelVisible(true)
        #expect(abs(panel.frame.minX - 1295.0) <= 1.0)
        #expect(abs(panel.frame.maxY - (visibleArea.maxY - 8.0)) <= 1.0)

        // 4. Hidden status item (notch fallback) anchors cleanly to top-right visible frame edge.
        currentPlacement = nil
        panel.setFrameOrigin(NSPoint(x: 300, y: 200))
        host.setPanelVisible(false)
        host.handleStatusClick()
        host.setPanelVisible(true)
        #expect(abs(panel.frame.minX - (visibleArea.maxX - 398.0 - 12.0)) <= 1.0)
        #expect(abs(panel.frame.maxY - (visibleArea.maxY - 8.0)) <= 1.0)
    }

    @Test("BluetoothWatcher, HeadphoneSCNView, and MuffleHostEngine safely hop off-main Objective-C and notification callbacks onto MainActor without SIGTRAP, and stop cleanly on teardown (W8)")
    @MainActor
    func offMainBluetoothAndNotificationCallbacksHopSafelyToMainActor() async throws {
        // 1. BluetoothWatcher: invoke the exact Objective-C selector (`deviceConnected:device:`) from a background queue
        // just like macOS 27.2 IOBluetoothCoreBluetoothCoordinator does. Must never SIGTRAP and must deliver coalesced
        // main-thread connect retries, then suppress all further callbacks after `stop()`.
        let watcher = BluetoothWatcher(
            connectDelays: [0.02, 0.05],
            fallbackInterval: 60,
            registerConnectNotifications: false
        )
        var connectCount = 0
        var connectThreadsAllMain = true
        watcher.start(
            onConnect: {
                connectCount += 1
                if !Thread.isMainThread { connectThreadsAllMain = false }
            },
            onFallback: {}
        )

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                #expect(!Thread.isMainThread)
                // Fire two bursty notifications via Objective-C selector dispatch off the main thread.
                _ = watcher.perform(#selector(BluetoothWatcher.deviceConnected(_:device:)), with: nil, with: nil)
                watcher.deviceConnected(nil, device: nil)
                continuation.resume()
            }
        }

        let deadline = ContinuousClock.now + .seconds(2)
        while connectCount < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(connectCount == 2)
        #expect(connectThreadsAllMain)

        // Stop watcher and verify late off-main notifications neither crash nor schedule retries.
        watcher.stop()
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                watcher.deviceConnected(nil, device: nil)
                continuation.resume()
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(connectCount == 2)

        // 2. MuffleHostEngine + HeadphoneSCNView: off-main UserDefaults + NSWorkspace notifications hop cleanly
        // without SIGTRAP, update lock state on sleep/wake, and `host.destroy()` stops its BluetoothWatcher cleanly.
        let scnView = HeadphoneSCNView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let hostWatcher = BluetoothWatcher(
            connectDelays: [0.02],
            fallbackInterval: 60,
            registerConnectNotifications: false
        )
        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controls = SceneController(model: model, sample: true)
        controls.overlay = false
        let host = try #require(MuffleHostEngine(
            sample: false,
            model: model,
            controls: controls,
            watcher: hostWatcher,
            autoConnect: false,
            installStatusItem: false,
            observeSystemEvents: true,
            launchedAtLogin: false
        ))

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: nil)
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
                continuation.resume()
            }
        }

        let lockDeadline = ContinuousClock.now + .seconds(2)
        while !controls.locked, ContinuousClock.now < lockDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controls.locked)

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
                continuation.resume()
            }
        }

        let unlockDeadline = ContinuousClock.now + .seconds(2)
        while controls.locked, ContinuousClock.now < unlockDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controls.locked)

        // Destroy stops watcher and unregisters observers cleanly; late off-main callback is a safe no-op.
        host.destroy()
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                hostWatcher.deviceConnected(nil, device: nil)
                continuation.resume()
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        _ = scnView
    }

    @Test("Overlapping off-main and main-thread workspace/session notifications preserve arrival order and shortcut eligibility in BOTH Variant A and Variant B (A-S5-71)")
    @MainActor
    func overlappingOffMainAndMainWorkspaceNotificationsPreserveOrderInBothVariants() async throws {
        // Shared verification helper for both Variant A (AppDelegate) and Variant B (MuffleHostEngine).
        @MainActor
        func runTransitionMatrix(
            controls: SceneController,
            heldBlocks: OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>,
            deliverOffMain: @escaping @Sendable (Notification.Name) -> Void,
            deliverOnMain: @MainActor (Notification.Name) -> Void
        ) async throws {
            let drainHeld: @MainActor () -> Void = {
                let pending = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                    let copy = list
                    list.removeAll()
                    return copy
                }
                for block in pending { block() }
            }

            // 1. Off-main willSleep queued -> immediate main-thread didWake WITHOUT waiting -> MUST end unlocked!
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    deliverOffMain(NSWorkspace.willSleepNotification)
                    continuation.resume()
                }
            }
            #expect(heldBlocks.withLock { $0.count } == 1)
            deliverOnMain(NSWorkspace.didWakeNotification)
            drainHeld()
            #expect(!controls.locked)
            let canRecordAfterWake = await (controls.shortcuts.beforeRecording?() ?? false)
            #expect(canRecordAfterWake)

            // 2. Reverse: start sleeping, off-main didWake queued -> immediate main-thread willSleep WITHOUT waiting -> MUST end locked!
            deliverOnMain(NSWorkspace.willSleepNotification)
            #expect(controls.locked)
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    deliverOffMain(NSWorkspace.didWakeNotification)
                    continuation.resume()
                }
            }
            #expect(heldBlocks.withLock { $0.count } == 1)
            deliverOnMain(NSWorkspace.willSleepNotification)
            drainHeld()
            #expect(controls.locked)
            let canRecordWhileAsleep = await (controls.shortcuts.beforeRecording?() ?? true)
            #expect(!canRecordWhileAsleep)
            deliverOnMain(NSWorkspace.didWakeNotification)
            #expect(!controls.locked)

            // 3. Session resign off-main -> immediate main-thread session become-active -> MUST end unlocked!
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    deliverOffMain(NSWorkspace.sessionDidResignActiveNotification)
                    continuation.resume()
                }
            }
            #expect(heldBlocks.withLock { $0.count } == 1)
            deliverOnMain(NSWorkspace.sessionDidBecomeActiveNotification)
            drainHeld()
            #expect(!controls.locked)
            let canRecordAfterActive = await (controls.shortcuts.beforeRecording?() ?? false)
            #expect(canRecordAfterActive)

            // 4. Reverse session transition: start inactive, off-main become-active -> immediate main-thread resign -> MUST end locked!
            deliverOnMain(NSWorkspace.sessionDidResignActiveNotification)
            #expect(controls.locked)
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    deliverOffMain(NSWorkspace.sessionDidBecomeActiveNotification)
                    continuation.resume()
                }
            }
            #expect(heldBlocks.withLock { $0.count } == 1)
            deliverOnMain(NSWorkspace.sessionDidResignActiveNotification)
            drainHeld()
            #expect(controls.locked)
            let canRecordWhileInactive = await (controls.shortcuts.beforeRecording?() ?? true)
            #expect(!canRecordWhileInactive)
            deliverOnMain(NSWorkspace.sessionDidBecomeActiveNotification)
            #expect(!controls.locked)

            // 5. Screen lock off-main -> immediate main-thread unlock -> MUST end unlocked!
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    deliverOffMain(Notification.Name("com.apple.screenIsLocked"))
                    continuation.resume()
                }
            }
            #expect(heldBlocks.withLock { $0.count } == 1)
            deliverOnMain(Notification.Name("com.apple.screenIsUnlocked"))
            drainHeld()
            #expect(!controls.locked)
        }

        // Variant A (AppDelegate)
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-ws-a-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suite = "dev.sarzgit.muffle.test.wsa.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
            let controls = SceneController(
                model: model,
                sample: false,
                shortcuts: ShortcutCenter(sample: true),
                markerDefaults: defaults,
                library: SceneLibrary(file: tempDir.appendingPathComponent("scenes.json")),
                metrics: ListeningMetrics(sample: true)
            )
            controls.overlay = false
            controls.start()
            defer { controls.stop() }
            let appDelegate = AppDelegate(controls: controls) { block in
                heldBlocks.withLock { $0.append(block) }
            }
            try await runTransitionMatrix(
                controls: controls,
                heldBlocks: heldBlocks,
                deliverOffMain: { name in
                    appDelegate.workspaceChanged(Notification(name: name))
                },
                deliverOnMain: { name in
                    appDelegate.workspaceChanged(Notification(name: name))
                }
            )
        }

        // Variant B (MuffleHostEngine)
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("muffle-ws-b-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suite = "dev.sarzgit.muffle.test.wsb.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
            let controls = SceneController(
                model: model,
                sample: false,
                shortcuts: ShortcutCenter(sample: true),
                markerDefaults: defaults,
                library: SceneLibrary(file: tempDir.appendingPathComponent("scenes.json")),
                metrics: ListeningMetrics(sample: true)
            )
            controls.overlay = false
            let maybeHost = MuffleHostEngine(
                sample: false,
                model: model,
                controls: controls,
                autoConnect: false,
                installStatusItem: false,
                observeSystemEvents: false,
                launchedAtLogin: false,
                workspaceScheduler: { block in
                    heldBlocks.withLock { $0.append(block) }
                }
            )
            let host = try #require(maybeHost)
            defer { host.destroy() }
            try await runTransitionMatrix(
                controls: controls,
                heldBlocks: heldBlocks,
                deliverOffMain: { name in
                    host.workspaceNotification(Notification(name: name))
                },
                deliverOnMain: { name in
                    host.workspaceNotification(Notification(name: name))
                }
            )
        }
    }
}
