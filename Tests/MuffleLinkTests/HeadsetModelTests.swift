import Foundation
import Testing
@testable import MuffleLink
import MuffleWire

/// A headset in memory. Setters can be held open to test what the model does mid-write.
@MainActor
final class FakeControl: HeadsetControl {
    var state = HeadsetState()
    let deviceName = "Test Headphones"
    var profile = DeviceProfile.wh1000xm6
    var onStateChange: ((HeadsetState) -> Void)?
    var onClose: ((HeadsetError) -> Void)?
    var isClosed = false

    var sentNoise: [NoiseControl] = []
    var sentCurves: [[Int]] = []
    var sentPresets: [UInt8] = []
    var sentDSEE: [Bool] = []
    var refreshLiveCalls = 0
    var failNext: HeadsetError?
    var holdWrites = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init() {
        state.noise = NoiseControl(mode: .noiseCancelling, ambientLevel: 20)
        state.equalizer = EqualizerSetting(preset: 0xA1, bands: [6, 6, 6, 4, 0, -4, -3, -2, -1, -2])
        state.dsee = false
        state.battery = Battery(percent: 50, charging: false)
    }

    func releaseOne() { if !held.isEmpty { held.removeFirst().resume() } }
    func releaseLast() { if !held.isEmpty { held.removeLast().resume() } }

    private func gate() async throws {
        if holdWrites { await withCheckedContinuation { held.append($0) } }
        if let failure = failNext {
            failNext = nil
            throw failure
        }
    }

    func refreshLive() async throws { refreshLiveCalls += 1 }

    func setNoise(_ target: NoiseControl) async throws {
        sentNoise.append(target)
        try await gate()
        state.noise = target
    }

    func selectPreset(_ code: UInt8) async throws {
        sentPresets.append(code)
        try await gate()
        state.equalizer?.preset = code
    }

    func setManualCurve(_ decibels: [Int]) async throws {
        sentCurves.append(decibels)
        try await gate()
        state.equalizer = EqualizerSetting(preset: 0xA0, bands: decibels)
    }

    func setDSEE(_ enabled: Bool) async throws {
        sentDSEE.append(enabled)
        try await gate()
        state.dsee = enabled
    }

    func close() {
        isClosed = true
        onClose?(.disconnected)
    }
}

@MainActor
func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

/// Wait for an observable transition before advancing the simulated headset.
@MainActor
func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(condition(), sourceLocation: sourceLocation)
}

@MainActor
@Suite("Panel model")
struct HeadsetModelTests {
    func connected() async -> (HeadsetModel, FakeControl) {
        let fake = FakeControl()
        let model = HeadsetModel(opener: { fake })
        model.connect()
        await settle()
        return (model, fake)
    }

    @Test("Connecting copies the headset's state")
    func connects() async {
        let (model, _) = await connected()
        #expect(model.connection == .connected)
        #expect(model.deviceName == "Test Headphones")
        #expect(model.state.battery?.percent == 50)
    }

    @Test("A failed connect shows why, in plain words")
    func connectFails() async {
        let model = HeadsetModel(opener: { throw HeadsetError.openFailed(-536_870_212) })
        model.connect()
        await settle()
        #expect(model.connection == .unavailable(
            "Can't reach the controls. Close Sound Connect on your phone, and check Muffle's Bluetooth permission"))
    }

    @Test("Switching to Ambient sends it and shows it straight away")
    func switchMode() async {
        let (model, fake) = await connected()
        let target = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 12)
        model.setNoise(target)
        #expect(model.state.noise == target)  // optimistic, before the write lands
        await settle()
        #expect(fake.sentNoise == [target])
        #expect(model.state.noise == target)
        #expect(model.message == nil)
    }

    @Test("Rapid changes send the first and the latest, nothing in between")
    func coalesces() async {
        let (model, fake) = await connected()
        fake.holdWrites = true
        for level in [5, 6, 7, 8] {
            model.setNoise(NoiseControl(mode: .ambient, ambientLevel: level))
            await settle()
        }
        fake.releaseOne()
        await settle()
        fake.releaseOne()
        await settle()
        #expect(fake.sentNoise.map(\.ambientLevel) == [5, 8])
        #expect(model.state.noise?.ambientLevel == 8)
    }

    @Test("A rejected change shows a message and falls back to the real value")
    func failureReverts() async {
        let (model, fake) = await connected()
        fake.failNext = .notConfirmed
        model.setDSEE(true)
        #expect(model.state.dsee == true)
        await settle()
        #expect(model.state.dsee == false)
        #expect(model.message == "The headphones didn't apply that change")
    }

    @Test("A notification during a write doesn't undo the value being sent")
    func notificationDuringWrite() async {
        let (model, fake) = await connected()
        fake.holdWrites = true
        let target = NoiseControl(mode: .off, ambientLevel: 20)
        model.setNoise(target)
        await settle()
        var stale = fake.state
        stale.battery = Battery(percent: 49, charging: false)
        fake.onStateChange?(stale)  // still says Noise Cancelling
        #expect(model.state.noise == target)
        #expect(model.state.battery?.percent == 49)
        fake.releaseOne()
        await settle()
        #expect(model.state.noise == target)
    }

    @Test("An incoming noise update from the headphones never triggers a write back")
    func incomingNoiseNeverResends() async {
        let (model, fake) = await connected()
        var incoming = fake.state
        incoming.noise = NoiseControl(mode: .off, ambientLevel: 20)
        fake.state = incoming
        fake.onStateChange?(incoming)
        await settle()
        #expect(model.state.noise == NoiseControl(mode: .off, ambientLevel: 20))
        #expect(fake.sentNoise.isEmpty)
    }

    @Test("One control settling doesn't undo another still being sent")
    func independentControls() async {
        let (model, fake) = await connected()
        fake.holdWrites = true
        let ambient = NoiseControl(mode: .ambient, ambientLevel: 9)
        model.setNoise(ambient)
        await settle()
        model.setDSEE(true)
        await settle()
        // DSEE's write lands while noise is still held: Ambient must stay on screen.
        fake.releaseLast()
        await settle()
        #expect(model.state.dsee == true)
        #expect(model.state.noise == ambient)
        fake.releaseOne()
        await settle()
        #expect(model.state.noise == ambient)
    }

    @Test("A session that closed before the model attached is treated as closed")
    func closedBeforeAdopt() async throws {
        let fake = FakeControl()
        fake.isClosed = true
        var attempts = 0
        let model = HeadsetModel(opener: {
            attempts += 1
            return attempts == 1 ? fake : FakeControl()
        })
        model.connect()
        try await waitUntil { model.connection == .unavailable("Disconnected") }
        model.connect()
        try await waitUntil { model.isConnected }
        #expect(attempts == 2)
    }

    @Test("A write still finishing on an old session never runs on the next one")
    func drainBoundToSession() async {
        let first = FakeControl()
        let second = FakeControl()
        var sessions = [first, second]
        let model = HeadsetModel(opener: { sessions.removeFirst() })
        model.connect()
        await settle()
        first.holdWrites = true
        model.setDSEE(true)
        await settle()
        first.close()           // drops while the DSEE write is held
        model.connect()         // new session
        await settle()
        model.setNoise(NoiseControl(mode: .off, ambientLevel: 20))
        await settle()
        first.releaseOne()      // old write finishes late
        await settle()
        #expect(first.sentNoise.isEmpty)
        #expect(second.sentDSEE.isEmpty)
        #expect(second.sentNoise.map(\.mode) == [.off])
        #expect(model.state.noise?.mode == .off)
    }

    @Test("Other open failures keep their code")
    func otherOpenFailure() async {
        let model = HeadsetModel(opener: { throw HeadsetError.openFailed(-536_870_206) })
        model.connect()
        await settle()
        #expect(model.connection == .unavailable("Couldn't open the headphone controls (0xE00002C2)"))
    }

    @Test("EQ curve and preset go to the headset")
    func equalizer() async {
        let (model, fake) = await connected()
        model.setCurve([1, 2, 3, 4, 5, 6, -1, -2, -3, -4])
        await settle()
        model.selectPreset(0x00)
        await settle()
        #expect(fake.sentCurves == [[1, 2, 3, 4, 5, 6, -1, -2, -3, -4]])
        #expect(fake.sentPresets == [0x00])
        #expect(model.state.equalizer?.preset == 0x00)
    }

    @Test("Disconnect clears the panel and reports it")
    func disconnects() async {
        let (model, fake) = await connected()
        fake.close()
        #expect(model.connection == .unavailable("Disconnected"))
        #expect(model.state == HeadsetState())
        model.setDSEE(true)  // ignored while disconnected
        await settle()
        #expect(fake.sentDSEE.isEmpty)
    }

    @Test("Noise confirmation ignores fields the mode doesn't use")
    func noiseMatching() {
        let off = NoiseControl(mode: .off, ambientLevel: 3)
        #expect(HeadsetSession.matches(NoiseControl(mode: .off, ambientLevel: 20), off))
        let nc = NoiseControl(mode: .noiseCancelling, focusOnVoice: false, ambientLevel: 20)
        #expect(HeadsetSession.matches(NoiseControl(mode: .noiseCancelling, focusOnVoice: true, ambientLevel: 5), nc))
        #expect(!HeadsetSession.matches(NoiseControl(mode: .ambient, ambientLevel: 20), nc))
        let ambient = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 10)
        #expect(!HeadsetSession.matches(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 10), ambient))
        #expect(!HeadsetSession.matches(NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 11), ambient))
    }

    @Test("Periodic background retry skips notSupported and Bluetooth denied")
    func backgroundRetrySkipsTerminalStates() async {
        @MainActor final class Stub {
            var attempts = 0
            var error: HeadsetError = .notSupported("WH-1000XM4")
        }
        let stub = Stub()
        let model = HeadsetModel(opener: {
            stub.attempts += 1
            throw stub.error
        })

        model.connect()
        await settle()
        #expect(model.connection == .notSupported("WH-1000XM4"))
        #expect(stub.attempts == 1)

        // Periodic fallback does nothing while unsupported.
        model.retryInBackground()
        await settle()
        #expect(stub.attempts == 1)

        // Explicit retry still runs (e.g. user clicked "Try again").
        stub.error = .bluetoothDenied
        model.connect()
        await settle()
        #expect(stub.attempts == 2)
        #expect(model.connection == .unavailable("Allow Bluetooth for Muffle in System Settings > Privacy & Security"))

        // Periodic fallback does nothing while Bluetooth is denied.
        model.retryInBackground()
        await settle()
        #expect(stub.attempts == 2)

        // A transient error such as noHeadphones does retry in the background.
        stub.error = .noHeadphones
        model.connect()
        await settle()
        #expect(stub.attempts == 3)

        model.retryInBackground()
        await settle()
        #expect(stub.attempts == 4)
    }

    @Test("Background connect does not flash Connecting over notSupported")
    func backgroundConnectDoesNotFlashNotSupported() async throws {
        @MainActor final class Stub {
            var attempts = 0
            var resumeSecond: CheckedContinuation<any HeadsetControl, Error>?
        }
        let stub = Stub()
        let supported = FakeControl()
        let model = HeadsetModel(opener: {
            stub.attempts += 1
            if stub.attempts == 1 { throw HeadsetError.notSupported("WH-1000XM4") }
            return try await withCheckedThrowingContinuation { stub.resumeSecond = $0 }
        })

        model.connect()
        try await waitUntil { model.connection == .notSupported("WH-1000XM4") }

        // A new device-connect notification retries in the background without flashing Connecting.
        model.connect(background: true)
        try await waitUntil { stub.resumeSecond != nil }
        #expect(stub.attempts == 2)
        #expect(model.connection == .notSupported("WH-1000XM4"))

        try #require(stub.resumeSecond).resume(returning: supported)
        try await waitUntil { model.isConnected }
    }

    @Test("A device connecting mid-attempt gets one follow-up attempt if that attempt fails")
    func connectDuringAttemptFollowsUp() async throws {
        @MainActor final class Stub {
            var attempts = 0
            var resumeFirst: CheckedContinuation<any HeadsetControl, Error>?
        }
        let stub = Stub()
        let supported = FakeControl()
        let model = HeadsetModel(opener: {
            stub.attempts += 1
            if stub.attempts == 1 { return try await withCheckedThrowingContinuation { stub.resumeFirst = $0 } }
            return supported
        })

        model.connect()
        try await waitUntil { stub.resumeFirst != nil }
        #expect(stub.attempts == 1)

        // A headset connects while the first attempt is still looking.
        model.connect(background: true)
        await settle()
        #expect(stub.attempts == 1)

        // The first attempt only saw an unsupported headset; the follow-up finds the new one.
        try #require(stub.resumeFirst).resume(throwing: HeadsetError.notSupported("WH-1000XM4"))
        try await waitUntil { model.isConnected }
        #expect(stub.attempts == 2)
    }

    @Test("No follow-up attempt when nothing connected mid-attempt")
    func noFollowUpWithoutNotification() async {
        @MainActor final class Stub { var attempts = 0 }
        let stub = Stub()
        let model = HeadsetModel(opener: {
            stub.attempts += 1
            throw HeadsetError.notSupported("WH-1000XM4")
        })
        model.connect()
        await settle()
        await settle()
        #expect(stub.attempts == 1)
    }

    @Test("Warm-open refresh skips redundant reads right after connecting")
    func refreshThrottlesImmediatelyAfterConnect() async {
        let (model, fake) = await connected()
        model.refresh()
        await settle()
        #expect(fake.refreshLiveCalls == 0)

        model.refresh(force: true)
        await settle()
        #expect(fake.refreshLiveCalls == 1)
    }

    @Test("Static headset cache round-trips valid metadata and rejects mismatched profiles")
    func staticHeadsetCache() throws {
        let suite = "dev.sarzgit.muffle.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var state = HeadsetState()
        state.firmware = "3.1.5"
        state.equalizerCapability = EqualizerCapability(
            bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x00), EqualizerPreset(code: 0xA1)])
        state.bandFrequencies = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

        StaticHeadsetCache.save(state: state, address: "aa-bb-cc-dd-ee-ff", profile: .wh1000xm6, defaults: defaults)

        let loaded = StaticHeadsetCache.load(
            address: "aa-bb-cc-dd-ee-ff", profile: .wh1000xm6, needsFrequencies: true, defaults: defaults)
        #expect(loaded?.equalizerCapability == state.equalizerCapability)
        #expect(loaded?.bandFrequencies == state.bandFrequencies)
        #expect(loaded?.firmware == "3.1.5")

        let address = "same-address"
        var six = state
        six.equalizerCapability = EqualizerCapability(bandCount: 6, levelSteps: 21, presets: [])
        StaticHeadsetCache.save(state: six, address: address, profile: .wh1000xm5, defaults: defaults)
        #expect(StaticHeadsetCache.load(address: address, profile: .wh1000xm5, needsFrequencies: false, defaults: defaults) != nil)
        #expect(StaticHeadsetCache.load(address: address, profile: .wf1000xm5, needsFrequencies: false, defaults: defaults) == nil)
        for (bands, steps) in [(6, 13), (10, 21)] {
            var invalid = state
            invalid.equalizerCapability = EqualizerCapability(bandCount: bands, levelSteps: steps, presets: [])
            StaticHeadsetCache.save(state: invalid, address: address, profile: .wh1000xm6, defaults: defaults)
            #expect(StaticHeadsetCache.load(address: address, profile: .wh1000xm6, needsFrequencies: true, defaults: defaults) == nil)
        }

        // Missing band frequencies fails when the profile requires them.
        var noFreq = state
        noFreq.bandFrequencies = nil
        StaticHeadsetCache.save(state: noFreq, address: "11-22-33-44-55-66", profile: .wh1000xm6, defaults: defaults)
        #expect(StaticHeadsetCache.load(
            address: "11-22-33-44-55-66", profile: .wh1000xm6, needsFrequencies: true, defaults: defaults) == nil)
        #expect(StaticHeadsetCache.load(
            address: "11-22-33-44-55-66", profile: .wh1000xm6, needsFrequencies: false, defaults: defaults) != nil)
    }
}
