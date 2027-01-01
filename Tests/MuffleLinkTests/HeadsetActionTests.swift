import Foundation
import Testing
@testable import MuffleLink
import MuffleWire

@MainActor
private final class ActionHeadset: HeadsetControl {
    var state = HeadsetState()
    let deviceName = "Sample"
    var address = "test-device"
    var profile = DeviceProfile.wh1000xm6
    var onStateChange: ((HeadsetState) -> Void)?
    var onClose: ((HeadsetError) -> Void)?
    var isClosed = false
    lazy var transport = HeadsetCoordinator.simulated(
        state: { [unowned self] in state },
        publish: { [unowned self] in state = $0; onStateChange?($0) })
    var coordinator: HeadsetCoordinator? { transport }
    var sent: [[UInt8]] = []
    var writes: [[UInt8]] { sent.filter { OpcodeGate.setters.contains($0[0]) } }
    var background: [String] = []
    var manualAttempts: [String] = []
    var manual: CheckedContinuation<Void, Never>?
    var holdManual = false
    var pauseAt: Int?
    private var resume: (() -> Void)?
    var after: ((Int) -> Void)?
    var replace: ((Int) -> [UInt8]?)?

    init(noise: NoiseControl = .init(mode: .noiseCancelling, ambientLevel: 12)) {
        state.noise = noise
        state.battery = Battery(percent: 50, charging: false)
        state.equalizerCapability = EqualizerCapability(
            bandCount: 10, levelSteps: 13, presets: [0, 0x31, 0xA1].map { EqualizerPreset(code: $0) })
        state.equalizer = EqualizerSetting(preset: 0, bands: Array(repeating: 0, count: 10))
        state.dsee = false
        let normal = transport.send!
        transport.send = { [unowned self] request, complete in
            sent.append(request.body)
            let index = sent.count
            let deliver = { [unowned self] in
                if let replacement = replace?(index) {
                    let packet = receive(replacement, expected: true)
                    complete(.success(packet))
                } else {
                    normal(request, complete)
                }
                after?(index)
            }
            if pauseAt == index { resume = deliver } else { deliver() }
        }
    }

    @discardableResult
    func receive(_ body: [UInt8], expected: Bool = false) -> Packet {
        let packet = Packet(dataType: 0x0C, sequence: 0, body: body)
        transport.observe(packet, expected: expected)
        transport.received(packet)
        if state.apply(packet, profile: profile) { onStateChange?(state) }
        return packet
    }

    func connect() async -> HeadsetModel {
        let model = HeadsetModel(opener: { self })
        model.connect()
        await settle()
        return model
    }

    func refreshLive() async throws { background.append("panel") }
    func refreshBattery() async throws { background.append("battery") }
    func setNoise(_ target: NoiseControl) async throws { manualAttempts.append("noise"); state.noise = target }
    func selectPreset(_ code: UInt8) async throws { manualAttempts.append("preset"); state.equalizer?.preset = code }
    func setManualCurve(_ decibels: [Int]) async throws { manualAttempts.append("curve"); state.equalizer?.bands = decibels }
    func setDSEE(_ enabled: Bool) async throws {
        manualAttempts.append("dsee")
        if holdManual { await withCheckedContinuation { manual = $0 } }
        state.dsee = enabled
    }

    // Taking the callback before the next action prevents a late request from hanging the test.
    func pausedReply() async throws -> () -> Void {
        defer { pauseAt = nil; resume = nil }
        try await waitUntil { resume != nil }
        return try #require(resume)
    }

    func close() {
        isClosed = true
        transport.close()
        onClose?(.disconnected)
    }
}

@MainActor
@Suite("Coordinated headphone actions")
struct HeadsetActionTests {
    @Test("A 3.1.5 hold restores the stored Ambient pair before the mode, independently of app memory",
          arguments: [NoiseMode.off, .noiseCancelling], [false, true])
    func fullReturn(_ mode: NoiseMode, _ voice: Bool) async throws {
        let initial = NoiseControl(mode: mode, focusOnVoice: voice, ambientLevel: 12)
        let fake = ActionHeadset(noise: initial)
        fake.transport.useHardwareRestorePolicy()
        let model = await fake.connect()
        fake.receive([5, 2, 5] + Array("3.1.5".utf8))
        try await model.applyScene(noise: .init(mode: mode), preset: nil, dsee: nil)
        #expect(fake.writes.isEmpty)
        try await model.beginQuickListen()
        #expect(model.quickListening)
        try await model.endQuickListen()
        let bridge = NoiseControl(mode: .ambient, focusOnVoice: voice, ambientLevel: 12)
        #expect(fake.writes == [HeadsetAction.temporary.command, bridge.command, initial.command])
        #expect(model.state.noise == initial)
        #expect(!model.lastFocusOnVoice)
        #expect(!model.quickListenNeedsRecovery)
    }

    enum BridgeEvent: Sendable { case match, conflict, missing }

    @Test("Late Ambient notification must settle before the final mode write",
          arguments: [BridgeEvent.match, .conflict, .missing])
    func lateBridgeNotification(_ event: BridgeEvent) async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        try await model.beginQuickListen()
        let send = try #require(fake.transport.send)
        let saved = NoiseControl(mode: .ambient, ambientLevel: 12)
        var attempts = 0
        fake.transport.send = { [weak fake] request, complete in
            if request.body == saved.command {
                // The setting already took effect, but the 69 notification is still on its way.
                fake?.state.noise = saved
                attempts += 1
                complete(.success(nil))
            } else { send(request, complete) }
        }
        let release = Task { try await model.endQuickListen() }
        try await waitUntil { attempts > 0 }
        defer { #expect(attempts == 1) }
        #expect(fake.state.noise == saved)
        #expect(model.actionBusy)
        if event == .match {
            fake.receive([0x69] + saved.command.dropFirst())
            try await release.value
            #expect(model.state.noise?.mode == .noiseCancelling)
            #expect(!model.quickListenNeedsRecovery)
        } else {
            if event == .conflict {
                fake.receive([0x69, 0x19, 1, 1, 1, 1, 9, 0, 0])
                fake.receive([0x69] + saved.command.dropFirst())
            }
            await #expect(throws: ActionFailure.self) { try await release.value }
            // The intercepted Ambient write bypasses fake.sent. No final mode write may follow.
            #expect(fake.writes == [HeadsetAction.temporary.command])
            #expect(model.quickListenNeedsRecovery)
            #expect(!model.actionBusy)
        }
    }

    @Test("A conflicting intermediate confirmation never queues the return to Cancel")
    func interruptedBridge() async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        try await model.beginQuickListen()
        fake.after = { [weak fake] index in
            guard index == 6 else { return }
            fake?.receive([0x69, 0x19, 1, 1, 1, 1, 9, 0, 0])
            fake?.receive([0x69, 0x19, 1, 1, 1, 0, 12, 0, 0])
        }
        await #expect(throws: ActionFailure.self) { try await model.endQuickListen() }
        #expect(fake.writes == [HeadsetAction.temporary.command, NoiseControl(mode: .ambient, ambientLevel: 12).command])
        #expect(model.quickListenNeedsRecovery)
        #expect(!model.actionBusy)
    }

    @Test("A matching stored pair only needs the original mode command")
    func unchangedPair() async throws {
        let initial = NoiseControl(mode: .off, focusOnVoice: true, ambientLevel: 20)
        let fake = ActionHeadset(noise: initial)
        let model = await fake.connect()
        try await model.beginQuickListen()
        try await model.endQuickListen()
        #expect(fake.writes == [HeadsetAction.temporary.command, initial.command])
        #expect(model.state.noise == initial)
    }

    @Test("Malformed or unverified firmware never enables a hold", arguments: [
        [UInt8](arrayLiteral: 5, 2, 5) + Array("3.1.5x".utf8),
        [5, 2, 6] + Array("3.1.5".utf8),
        [5, 2, 5] + Array("3.1.6".utf8),
        [5, 2, 5, 51, 46, 49, 46, 255]
    ])
    func malformedFirmware(_ body: [UInt8]) async {
        let fake = ActionHeadset()
        fake.transport.useHardwareRestorePolicy()
        let model = await fake.connect()
        fake.receive([5, 2, 5] + Array("3.1.5".utf8))
        fake.receive(body)
        await #expect(throws: ActionFailure.restore) { try await model.beginQuickListen() }
        #expect(fake.writes.isEmpty)
    }

    @Test("Quick Listen requires a live 3.1.5 firmware reply and restores Ambient with full voice and level")
    func verifiedAmbient() async throws {
        let initial = NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 12)
        let fake = ActionHeadset(noise: initial)
        fake.state.firmware = "3.1.5"
        fake.transport.useHardwareRestorePolicy()
        let model = await fake.connect()
        await #expect(throws: ActionFailure.restore) { try await model.beginQuickListen() }
        fake.receive([5, 2, 5] + Array("3.1.6".utf8))
        await #expect(throws: ActionFailure.restore) { try await model.beginQuickListen() }
        #expect(fake.writes.isEmpty)
        fake.receive([5, 2, 5] + Array("3.1.5".utf8))
        try await model.beginQuickListen()
        #expect(model.state.noise == HeadsetAction.temporary)
        try await model.endQuickListen()
        #expect(model.state.noise == initial)
        #expect(fake.writes == [HeadsetAction.temporary.command, initial.command])
    }

    private let ambient = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 16)
    private let temporary: [UInt8] = [0x69, 0x19, 1, 1, 1, 1, 20, 0, 0]

    @Test("Read selected settings first, skip unchanged values, never overwrite custom slots, verify combined readback")
    func scene() async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        try await model.applyScene(noise: ambient, preset: 0xA1, dsee: false)
        #expect(fake.sent == [
            NoiseControl.query, Equalizer.describeQuery, Equalizer.query, DSEE.query,
            ambient.command, NoiseControl.query, [0x58, 0, 0xA1, 0], Equalizer.query,
            NoiseControl.query, Equalizer.query, DSEE.query,
        ])
        #expect(model.state.noise == ambient)
        #expect(model.state.equalizer?.preset == 0xA1)
        #expect(model.lastFocusOnVoice)
        #expect(!model.actionBusy)
        fake.sent = []
        try await model.applyScene(noise: nil, preset: 0xA1, dsee: nil)
        #expect(fake.sent == [Equalizer.describeQuery, Equalizer.query])
        await #expect(throws: ActionFailure.preset) {
            try await model.applyScene(noise: .init(mode: .off), preset: 0x30, dsee: true)
        }
        await #expect(throws: ActionFailure.self) {
            try await model.applyScene(noise: nil, preset: nil, dsee: nil)
        }
        #expect(fake.writes.isEmpty)
    }

    @Test("Only verified XM6 sessions with a stable device identity can send", arguments: [0, 1, 2])
    func identity(_ scenario: Int) async {
        let fake = ActionHeadset()
        if scenario == 0 { fake.profile = .wh1000xm5 }
        if scenario == 1 { fake.address = "" }
        if scenario == 2 { fake.after = { [weak fake] _ in fake?.address = "other-device" } }
        let model = await fake.connect()
        await #expect(throws: ActionFailure.self) { try await model.applyScene(noise: ambient, preset: nil, dsee: nil) }
        #expect(fake.writes.isEmpty)
    }

    @Test("Adaptive, incomplete, invalid voice and ambiguous reports block every write", arguments: [
        [UInt8](arrayLiteral: 0x67, 0x19, 1, 1, 0, 0, 12, 0, 1),
        [0x67, 0x19, 1, 1, 0, 0, 12, 1, 0],
        [0x67, 0x19, 1, 1, 0, 0, 12],
        [0x67, 0x19, 1, 1, 0, 2, 12, 0, 0],
        [0x67, 0x19, 1, 1, 1, 2, 12, 0, 0],
        [0x67, 0x19, 1, 0, 1, 0, 12, 0, 0],
        [0x67, 0x19, 1, 1, 0, 0, 21, 0, 0],
        [0x67, 0x19, 1, 1, 0, 0, 12, 0, 0, 0],
    ] as [[UInt8]])
    func unsafe(_ body: [UInt8]) async {
        let fake = ActionHeadset()
        fake.replace = { $0 == 1 ? body : nil }
        let model = await fake.connect()
        let expected = body.count == 9 && body.suffix(2).contains(1) ? ActionFailure.adaptive : .malformed
        await #expect(throws: expected) { try await model.applyScene(noise: ambient, preset: 0x31, dsee: true) }
        #expect(fake.writes.isEmpty)
        #expect(!model.actionBusy)
        if expected == .adaptive { #expect(expected.localizedDescription.contains("Sound Connect")) }
    }

    @Test("Ambient shortcuts preserve fresh unrounded levels", arguments: [UInt8(0), UInt8(7)])
    func ambientShortcut(_ reported: UInt8) async throws {
        let fake = ActionHeadset()
        fake.replace = { $0 == 1 ? [0x67, 0x19, 1, 1, 0, 0, reported, 0, 0] : nil }
        let model = await fake.connect()
        let cached = NoiseControl(mode: .ambient, ambientLevel: 12)
        if reported == 0 {
            await #expect(throws: ActionFailure.level) {
                try await model.applyScene(noise: cached, preset: nil, dsee: nil, useStoredLevel: true)
            }
            #expect(fake.writes.isEmpty)
        } else {
            try await model.applyScene(noise: cached, preset: nil, dsee: nil, useStoredLevel: true)
            #expect(fake.writes == [NoiseControl(mode: .ambient, ambientLevel: 7).command])
        }
    }

    @Test("Stored zero is never rounded up for restore or Off, explicit Ambient can replace it")
    func storedZero() async throws {
        let fake = ActionHeadset()
        fake.replace = { $0 == 1 ? [0x67, 0x19, 1, 1, 0, 0, 0, 0, 0] : nil }
        let model = await fake.connect()
        await #expect(throws: ActionFailure.level) { try await model.beginQuickListen() }
        fake.sent = []
        await #expect(throws: ActionFailure.level) { try await model.applyScene(noise: .init(mode: .off), preset: nil, dsee: nil) }
        #expect(fake.writes.isEmpty)
        fake.sent = []
        try await model.applyScene(noise: ambient, preset: nil, dsee: nil)
        try await model.applyScene(noise: .init(mode: .off), preset: nil, dsee: nil)
        #expect(fake.writes == [ambient.command, [0x68, 0x19, 1, 0, 0, 0, 16, 0, 0]])
    }

    @Test("Partial failure stops subsequent writes and reports fresh results")
    func partial() async {
        let fake = ActionHeadset()
        fake.replace = { $0 == 6 ? [0x67, 0x19, 1, 1, 1, 1, 12, 0, 0] : nil }
        let model = await fake.connect()
        do {
            try await model.applyScene(noise: ambient, preset: 0x31, dsee: true)
            Issue.record("Mismatching stored level incorrectly succeeded")
        } catch {
            #expect(error.localizedDescription.contains("Noise control doesn't match"))
            #expect(error.localizedDescription.contains("Equalizer doesn't match"))
            #expect(error.localizedDescription.contains("DSEE doesn't match"))
        }
        #expect(fake.writes == [ambient.command])
        #expect(!model.actionBusy)
    }

    @Test("Manual edits drain and unrelated work coalesces until the Scene finishes")
    func queue() async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        fake.pauseAt = 1
        fake.holdManual = true
        defer {
            fake.holdManual = false
            fake.manual?.resume()
        }
        model.setDSEE(true)
        let scene = Task { try await model.applyScene(noise: ambient, preset: nil, dsee: true) }
        try await waitUntil { fake.manual != nil && model.actionBusy }
        #expect(model.actionBusy && model.controlRevision == 1)
        #expect(fake.sent.isEmpty)
        try #require(fake.manual).resume()
        fake.manual = nil
        fake.holdManual = false
        let reply = try await fake.pausedReply()
        #expect(fake.sent == [NoiseControl.query])
        model.setNoise(.init(mode: .off))
        model.selectPreset(0x31)
        model.setCurve([1, 2])
        model.setDSEE(false)
        await #expect(throws: ActionFailure.busy) { try await model.beginQuickListen() }
        for _ in 0..<4 {
            model.refreshBattery()
            fake.transport.refresh(.metadata) { [weak fake] in fake?.background.append("metadata") }
            model.refresh(force: true)
        }
        await settle()
        #expect(fake.background.isEmpty)
        reply()
        try await scene.value
        try await waitUntil { fake.background.count >= 2 }
        #expect(fake.background == ["panel", "metadata"])
        #expect(fake.manualAttempts == ["dsee"])
        #expect(fake.writes == [ambient.command])
        #expect(model.state.dsee == true)
        #expect(model.state.equalizer?.preset == 0)
    }

    private func releaseWhilePaused(_ model: HeadsetModel, requests: Int, reply: () -> Void) async throws {
        var entered = 0
        let releases = (0..<requests).map { _ in
            Task { @MainActor in
                // The waiter shares this actor. It can observe entry only once the release suspends.
                entered += 1
                try await model.endQuickListen()
            }
        }
        do {
            defer { reply() }
            try await waitUntil { entered == requests }
            #expect(model.actionBusy)
        }
        for release in releases { try await release.value }
    }

    @Test("Releasing during preflight cancels. Releasing during the setter confirms then restores once",
          arguments: [1, 2, 3])
    func earlyRelease(_ step: Int) async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        fake.pauseAt = step
        let start = Task { try await model.beginQuickListen() }
        let reply = try await fake.pausedReply()
        try await releaseWhilePaused(model, requests: 2, reply: reply)
        try await start.value
        #expect(fake.writes.count == (step == 1 ? 0 : 3))
        #expect(!model.quickListening && !model.actionBusy && !model.quickListenNeedsRecovery)
        #expect(model.state.noise?.mode == .noiseCancelling)
    }

    @Test("Off and Cancel keep stored level and independent voice preference", arguments: [NoiseMode.off, .noiseCancelling], [false, true])
    func voice(_ mode: NoiseMode, _ remembered: Bool) async throws {
        let fake = ActionHeadset(noise: NoiseControl(mode: .ambient, focusOnVoice: remembered, ambientLevel: 12))
        let model = await fake.connect()
        let original = NoiseControl(mode: mode, ambientLevel: 12)
        fake.receive([0x69] + original.command.dropFirst())
        try await model.beginQuickListen()
        #expect(model.quickListening && model.lastFocusOnVoice == remembered)
        fake.receive(temporary)
        fake.pauseAt = 4
        let end = Task { try await model.endQuickListen() }
        let reply = try await fake.pausedReply()
        model.refreshBattery()
        model.refreshBattery()
        await settle()
        #expect(fake.background.isEmpty)
        reply()
        try await end.value
        try await waitUntil { !fake.background.isEmpty }
        #expect(fake.background == ["battery"])
        #expect(fake.writes == [HeadsetAction.temporary.command, NoiseControl(mode: .ambient, ambientLevel: 12).command, original.command])
        #expect(model.state.noise == original)
        fake.receive([0x67] + temporary.dropFirst())
        fake.receive(temporary)
        #expect(model.lastFocusOnVoice == remembered)
        model.setNoise(NoiseControl(mode: .ambient, focusOnVoice: model.lastFocusOnVoice, ambientLevel: 12))
        await settle()
        #expect(fake.state.noise?.focusOnVoice == remembered)
    }

    @Test("No restore if unsupported. Already at target needs no write.")
    func fallback() async throws {
        let fake = ActionHeadset()
        fake.transport.supportsRestore = HeadsetCoordinator().supportsRestore
        let model = await fake.connect()
        await #expect(throws: ActionFailure.restore) { try await model.beginQuickListen() }
        #expect(!model.quickListenNeedsRecovery)
        fake.receive(temporary)
        try await model.beginQuickListen()
        try await model.endQuickListen()
        #expect(fake.writes.isEmpty)
    }

    @Test("An adaptive-only change, duplicate reply or away-and-back permanently blocks restoration",
          arguments: [0, 1, 2, 3, 4])
    func conflict(_ scenario: Int) async {
        let fake = ActionHeadset()
        let target = temporary
        fake.after = { [weak fake] index in
            guard index == (scenario == 3 ? 2 : 4), let fake else { return }
            switch scenario {
            case 0: fake.receive([0x69, 0x19, 1, 1, 1, 1, 20, 1, 0])
            case 1: fake.receive([0x67] + target.dropFirst())
            case 2, 3: fake.receive([0x69, 0x19, 1, 1, 1, 0, 12, 0, 0])
            default: fake.transport.corruptFrame()
            }
            fake.receive(target)
        }
        let model = await fake.connect()
        if scenario == 3 {
            await #expect(throws: ActionFailure.self) { try await model.beginQuickListen() }
        } else {
            do { try await model.beginQuickListen() } catch { Issue.record(error) }
        }
        await #expect(throws: ActionFailure.self) { try await model.endQuickListen() }
        await #expect(throws: ActionFailure.self) { try await model.endQuickListen() }
        #expect(fake.writes.count == 1)
        #expect(!model.actionBusy && model.quickListenNeedsRecovery)
    }

    @Test("Independent Ambient choice supersedes memory, conflict during restoration disables the path")
    func externalChange() async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        try await model.beginQuickListen()
        fake.after = { [weak fake] index in
            if index == 6 { fake?.receive([0x69, 0x19, 1, 1, 1, 1, 9, 0, 0]) }
        }
        await #expect(throws: ActionFailure.self) { try await model.endQuickListen() }
        #expect(model.lastFocusOnVoice)
        #expect(model.state.noise?.ambientLevel == 9)
        await #expect(throws: ActionFailure.restore) { try await model.beginQuickListen() }
        #expect(fake.writes.count == 2)
    }

    @Test("Wake always gets a fresh sample after a pre-sleep read on the same session",
          arguments: [false, true])
    func wakeDuringBatteryRead(panel: Bool) async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        var samples: [Int] = []
        model.onBatterySample = { samples.append($0.percent) }
        var resume: CheckedContinuation<Void, Never>?
        fake.transport.refresh(panel ? .live : .battery) {
            await withCheckedContinuation { resume = $0 }
            fake.receive([0x23, 0, 50, 0])
        }
        try await waitUntil { resume != nil }
        let pending = try #require(resume)
        model.invalidateBatteryReads()
        model.refreshBattery()
        model.refreshBattery()
        #expect(fake.background.isEmpty)
        pending.resume()
        try await waitUntil { !fake.background.isEmpty }
        #expect(samples.isEmpty)
        #expect(fake.background == ["battery"])
        fake.receive([0x23, 0, 50, 0])
        #expect(samples == [50])
    }

    @Test("A connection opened across sleep requests new live data before crediting battery")
    func wakeWhileOpening() async throws {
        let fake = ActionHeadset()
        var resume: CheckedContinuation<Void, Never>?
        let model = HeadsetModel(opener: {
            await withCheckedContinuation { resume = $0 }
            return fake
        })
        var samples: [Int] = []
        model.onBatterySample = { samples.append($0.percent) }
        model.connect()
        try await waitUntil { resume != nil }
        let pending = try #require(resume)
        model.invalidateBatteryReads()
        pending.resume()
        try await waitUntil { !fake.background.isEmpty }
        #expect(samples.isEmpty)
        #expect(fake.background == ["panel"])
        fake.receive([0x23, 0, 50, 0])
        #expect(samples == [50])
    }

    @Test("Device callbacks include valid unchanged samples, reject invalid flags and ignore stale sessions")
    func reconnect() async throws {
        let first = ActionHeadset(), second = ActionHeadset()
        second.address = "next"
        var devices = [first, second]
        let model = HeadsetModel(opener: { devices.removeFirst() })
        var changes: [String?] = []
        var samples: [Int] = []
        var invalid = 0
        model.onDeviceChange = { changes.append($0) }
        model.onBatterySample = { samples.append($0.percent) }
        model.onInvalidBatterySample = { invalid += 1 }
        model.connect()
        await settle()
        first.receive([0x23, 0, 50, 0])
        first.receive([0x25, 0, 50, 0])
        first.receive([0x25, 0, 51, 2])
        first.receive([0x25, 0, 101, 0])
        #expect(invalid == 2)
        try await model.beginQuickListen()
        model.refreshBattery()
        first.close()
        model.connect()
        await settle()
        first.receive([0x25, 0, 30, 0])
        first.onClose?(.disconnected)
        await #expect(throws: ActionFailure.disconnected) { try await model.endQuickListen() }
        #expect(changes == ["test-device", nil, "next"])
        #expect(samples == [50, 50, 50, 50])
        #expect(first.background.isEmpty && second.background.isEmpty)
        #expect(second.sent.isEmpty && model.deviceAddress == "next")
        #expect(!model.lastFocusOnVoice && !model.actionBusy)
    }

    @Test("An intervening change during a failure refresh leaves the affected status unknown")
    func reportConflict() async {
        let fake = ActionHeadset()
        let model = await fake.connect()
        fake.after = { [weak fake] index in
            if index == 4 { fake?.receive([0xE9, 1, 1]) }
            if index == 5 { fake?.receive([0x69, 0x19, 1, 1, 0, 0, 7, 0, 0]) }
        }
        do {
            try await model.applyScene(noise: ambient, preset: nil, dsee: false)
            Issue.record("A failed scene should throw")
        } catch {
            #expect(error.localizedDescription.contains("Noise control unknown"))
        }
        #expect(fake.writes.count == 1)
    }

    @Test("A release before the production preflight reply cancels without attempting restoration")
    func productionRelease() async throws {
        let fake = ActionHeadset()
        fake.transport.supportsRestore = { _ in false }
        let model = await fake.connect()
        fake.pauseAt = 1
        let begin = Task { try await model.beginQuickListen() }
        let reply = try await fake.pausedReply()
        try await releaseWhilePaused(model, requests: 1, reply: reply)
        try await begin.value
        #expect(fake.writes.isEmpty)
    }
}

extension HeadsetActionTests {
    @Test("Wait for the whole session queue and fail closed on an incomplete frame before restoration")
    func idleAdmission() async throws {
        let fake = ActionHeadset()
        fake.transport.idle = { false }
        let model = await fake.connect()
        let start = Task { try await model.beginQuickListen() }
        await settle()
        #expect(model.actionBusy && !fake.transport.reserved && fake.sent.isEmpty)
        fake.transport.idle = { true }
        fake.transport.didSettle()
        try await start.value
        #expect(fake.transport.reserved)
        fake.after = { [weak fake] index in
            if index == 4 { fake?.transport.incompleteFrame = { true } }
        }
        await #expect(throws: ActionFailure.self) { try await model.endQuickListen() }
        #expect(fake.writes == [HeadsetAction.temporary.command])
        #expect(!fake.transport.reserved && !model.actionBusy)
    }

    @Test("Cancellation during a hold write recovers once and a cancelled battery poll stays cancelled")
    func cancelHold() async throws {
        let fake = ActionHeadset()
        fake.pauseAt = 2
        let model = await fake.connect()
        let task = Task { try await model.beginQuickListen() }
        let reply = try await fake.pausedReply()
        task.cancel()
        model.refreshBattery()
        model.cancelBatteryRefresh()
        reply()
        try await task.value
        await settle()
        #expect(fake.background.isEmpty)
        #expect(fake.writes == [HeadsetAction.temporary.command, NoiseControl(mode: .ambient, ambientLevel: 12).command,
                                NoiseControl(mode: .noiseCancelling, ambientLevel: 12).command])
        #expect(!model.actionBusy && !model.quickListening && !model.quickListenNeedsRecovery)
    }

    @Test("A closed session's late completion cannot write to or release the next reservation")
    func inFlightReconnect() async throws {
        let first = ActionHeadset(), second = ActionHeadset()
        first.pauseAt = 1
        var sessions = [first, second]
        let model = HeadsetModel(opener: { sessions.removeFirst() })
        model.connect()
        try await waitUntil { model.isConnected }
        let action = Task { try await model.applyScene(noise: ambient, preset: nil, dsee: nil) }
        let reply = try await first.pausedReply()
        first.close()
        model.connect()
        do {
            defer { reply() }
            try await waitUntil { model.isConnected }
            try await model.beginQuickListen()
        }
        await #expect(throws: ActionFailure.disconnected) { try await action.value }
        #expect(model.quickListening && model.actionBusy && second.transport.reserved)
        try await model.endQuickListen()
        #expect(first.writes.isEmpty && second.writes.count == 3)
    }

    @Test("Panel refresh, metadata and polling resume only after verified restoration")
    func holdRefresh() async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        try await model.beginQuickListen()
        fake.pauseAt = 4
        let end = Task { try await model.endQuickListen() }
        let reply = try await fake.pausedReply()
        model.refresh(force: true)
        fake.transport.refresh(.metadata) { [weak fake] in fake?.background.append("metadata") }
        model.refreshBattery()
        await settle()
        #expect(fake.background.isEmpty && fake.writes.count == 1)
        fake.after = { [weak fake] _ in #expect(fake?.background.isEmpty == true) }
        reply()
        try await end.value
        try await waitUntil { fake.background.count >= 2 }
        #expect(fake.background == ["panel", "metadata"])
        #expect(fake.manualAttempts.isEmpty)
        #expect(fake.writes.count == 3)
    }
}

extension HeadsetActionTests {
    @Test("A final combined read that contradicts the individual confirmations fails without rollback")
    func combinedRead() async {
        let fake = ActionHeadset()
        let model = await fake.connect()
        fake.replace = { $0 == 7 ? [0x67, 0x19, 1, 1, 1, 1, 15, 0, 0] : nil }
        do {
            try await model.applyScene(noise: ambient, preset: nil, dsee: true)
            Issue.record("Stale individual confirmations were accepted")
        } catch {
            #expect(error.localizedDescription.contains("Noise control doesn't match"))
            #expect(error.localizedDescription.contains("DSEE confirmed"))
        }
        #expect(fake.writes == [ambient.command, DSEE.command(enabled: true)])
        #expect(!model.actionBusy && model.state.noise?.ambientLevel == 15)
    }

    @Test("DSEE-only actions ignore unrelated noise changes and confirm once")
    func dseeOnly() async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        fake.after = { [weak fake] _ in fake?.receive([0x69, 0x19, 1, 1, 0, 0, 12, 1, 1]) }
        try await model.applyScene(noise: nil, preset: nil, dsee: true)
        #expect(fake.sent == [DSEE.query, DSEE.command(enabled: true), DSEE.query])
        #expect(model.state.dsee == true && !model.actionBusy)
    }

    @Test("A channel timeout during a write leaves unknown status, drops deferred work and never retries")
    func timeout() async {
        let fake = ActionHeadset()
        let model = await fake.connect()
        let normal = fake.transport.send!
        fake.transport.send = { [weak fake, weak model] request, complete in
            guard request.reply == nil else { return normal(request, complete) }
            fake?.sent.append(request.body)
            model?.refreshBattery()
            fake?.isClosed = true
            fake?.transport.close()
            complete(.failure(HeadsetError.timedOut))
            fake?.onClose?(.timedOut)
        }
        do {
            try await model.applyScene(noise: ambient, preset: nil, dsee: true)
            Issue.record("A timeout should fail")
        } catch {
            #expect(error.localizedDescription.contains("Noise control unknown"))
            #expect(error.localizedDescription.contains("DSEE unknown"))
        }
        await settle()
        #expect(fake.writes == [ambient.command])
        #expect(fake.background.isEmpty && !model.isConnected && !model.actionBusy && !fake.transport.reserved)
    }

    @Test("Scene EQ preset confirms cleanly when live WH-1000XM6 emits a 59 04 unsolicited notification before 57 00 (W8)")
    func scenePresetWithXM6NotificationSubtype04() async throws {
        let fake = ActionHeadset()
        let model = await fake.connect()
        fake.after = { [weak fake] index in
            if let fake, index > 0, fake.sent[index - 1].first == 0x58 {
                fake.receive([0x59, 0x04, 0x31, 0x0A, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06])
            }
        }
        try await model.applyScene(noise: nil, preset: 0x31, dsee: nil)
        #expect(model.state.equalizer?.preset == 0x31)
        #expect(!model.actionBusy && !fake.transport.reserved)
    }
}
