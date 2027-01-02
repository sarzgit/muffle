import BloodBridge
import BloodMuffle
import Foundation
@testable import MuffleLink
import MuffleWire
import os
import Testing

/// Fake channel implementing `StableChannelTarget` with a `weak var delegate` mirroring
/// `IOBluetoothRFCOMMChannel`'s unretained delegate property so tests exercise the EXACT
/// production `StableChannelRelay` lifetime, lock release ordering, failed close, and off-main
/// owner destruction guarantees (A4-S2-06, A5-S2-05).
@MainActor
private final class FakeStableChannel: StableChannelTarget {
    final class DelegateToken {}
    weak var delegate: DelegateToken?
    let relay = StableChannelRelay()
    var closeReturnCode: Int32 = 0
    var closedCount = 0
    var delegateCleared = false
    var clearDelegateCount = 0
    var lockReleased = false
    var lockReleaseCount = 0
    var lockReleasedBeforeClose = false

    init() {
        let token = DelegateToken()
        self.delegate = token
        self.relay.attach(target: self, retaining: token)
    }

    @discardableResult
    func closeStableChannel() -> Int32 {
        closedCount += 1
        return closeReturnCode
    }

    func clearStableDelegate() {
        delegateCleared = true
        clearDelegateCount += 1
        delegate = nil
    }

    func releaseStableLock() {
        if closedCount == 0 { lockReleasedBeforeClose = true }
        lockReleased = true
        lockReleaseCount += 1
    }

    /// Simulates the genuine OS delegate callback (`rfcommChannelWriteComplete`) hitting `StableChannelRelay`.
    /// Requires the unretained `delegate` to STILL be alive (catching any dangling-delegate regression!).
    @discardableResult
    func fireGenuineWriteComplete(refcon: UnsafeMutableRawPointer) -> Bool {
        guard delegate != nil else { return false }
        let (handled, released) = relay.handleWriteComplete(token: UInt(bitPattern: refcon))
        return handled && released
    }

    /// Simulates genuine OS `rfcommChannelClosed` callback hitting `StableChannelRelay`.
    @discardableResult
    func fireGenuineChannelClosed() -> Bool {
        guard delegate != nil else { return false }
        return relay.handleChannelClosedOnMain()
    }

    /// Simulates `SessionChannelDelegate.rfcommChannelWriteComplete` hitting the `session == nil`
    /// branch during off-main owner teardown before `beginDetachedDrain` (A6-S2-03, N6-S2-01).
    @discardableResult
    func fireWriteCompleteDuringOwnerDeinit(refcon: UnsafeMutableRawPointer) -> Bool {
        guard delegate != nil else { return false }
        return relay.recordWriteCompleteDuringOwnerDeinit(token: UInt(bitPattern: refcon))
    }
}

/// Inert `RFCOMMChannelAdapter` wired directly into the EXACT production `SessionEngine`
/// so every Stage 2 test exercises the real `HeadsetSession` transport, serialization,
/// `StableChannelRelay` late-completion draining, and safety boundary code.
@MainActor
private final class InertAdapter: RFCOMMChannelAdapter {
    struct Submitted {
        let pointer: UnsafeMutableRawPointer
        let length: Int
        let refcon: UnsafeMutableRawPointer
        let bytesCopy: [UInt8]
    }
    var submitted: [Submitted] = []
    var eventsLog: [String] = []
    var closeCount = 0
    var detachCount = 0
    var closeReturnCode: Int32 {
        get { stableChannel.closeReturnCode }
        set { stableChannel.closeReturnCode = newValue }
    }
    let stableChannel = FakeStableChannel()
    var beforeRelayRegistration: (([UInt]) -> Void)?
    var onWriteAsync: ((UnsafeMutableRawPointer, UInt16, UnsafeMutableRawPointer) -> Int32)?

    func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32 {
        let copy = Array(UnsafeRawBufferPointer(start: ptr, count: Int(length)))
        submitted.append(Submitted(pointer: ptr, length: Int(length), refcon: refcon, bytesCopy: copy))
        eventsLog.append("write")
        return onWriteAsync?(ptr, length, refcon) ?? 0
    }

    @discardableResult
    func closeChannel() -> Int32 {
        closeCount += 1
        eventsLog.append("close")
        return stableChannel.closeStableChannel()
    }

    func detachAndRelease(uncompletedTokens: [UInt]) {
        detachCount += 1
        eventsLog.append("detach")
        beforeRelayRegistration?(uncompletedTokens)
        stableChannel.relay.beginDetachedDrain(uncompletedTokens: uncompletedTokens)
    }

    /// Delivers a genuine late write completion through `FakeStableChannel` -> `StableChannelRelay`.
    @discardableResult
    func deliverLateWriteCompletion(refcon: UnsafeMutableRawPointer) -> Bool {
        stableChannel.fireGenuineWriteComplete(refcon: refcon)
    }

    func readLiveBytes(at index: Int) -> [UInt8] {
        let item = submitted[index]
        return Array(UnsafeRawBufferPointer(start: item.pointer, count: item.length))
    }

    /// Deterministic test-fixture teardown delivering genuine completions for any synthetic writes
    /// and terminal close callbacks so global relay, orphan, and byte counts return cleanly to 0 (A6-S2-10).
    func tearDown(engine: SessionEngine) {
        for item in submitted {
            engine.writeCompleted(token: UInt(bitPattern: item.refcon), status: 0)
        }
        if !engine.closed {
            engine.finish(.disconnected, allowDetach: true)
        }
        if !stableChannel.relay.isDetached {
            let leftover = engine.pendingWrites.detachUncompletedForSafeLifetime()
            stableChannel.relay.beginDetachedDrain(uncompletedTokens: leftover)
        }
        for item in submitted {
            _ = deliverLateWriteCompletion(refcon: item.refcon)
        }
        if !stableChannel.delegateCleared {
            _ = stableChannel.fireGenuineChannelClosed()
        }
    }
}

/// Thin `HeadsetControl` wrapper around `SessionEngine` for testing `HeadsetModel` + `SessionEngine` together.
@MainActor
private final class EngineBackedControl: HeadsetControl {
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

private func testRawFrame(dataType: UInt8, sequence: UInt8, body: [UInt8]) -> [UInt8] {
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

private func testDecodeOutgoingBody(_ frame: [UInt8]) -> (dataType: UInt8, seq: UInt8, body: [UInt8])? {
    var stream = PacketStream()
    guard let packet = stream.feed(frame).first else { return nil }
    return (packet.dataType, packet.sequence, packet.body)
}

@MainActor
@Suite("Stage 2 Production SessionEngine Safety, Buffers (#36), Deadlines (#31), and CLI Guard", .serialized)
struct TransportSafetyTests {

    // MARK: - A3-S2-01: Earlier callback corruption & confirmation-read enqueue failure revoke queued setters

    @Test("Corrupt frame in Callback A revokes queued DSEE setter before Callback B's valid Battery reply (A3-S2-01)")
    func earlierCallbackCorruptionRevokesQueuedSetter() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        // Start in-flight Battery read, then queue DSEE setter behind it via direct transaction path.
        var batteryReply: Packet?
        var batteryErr: Error?
        engine.enqueue(.read(Battery.query), writeAuth: nil) { res in
            if case .success(let p) = res { batteryReply = p }
            if case .failure(let e) = res { batteryErr = e }
        }
        #expect(adapter.submitted.count == 1)
        engine.writeCompleted(token: UInt(bitPattern: adapter.submitted[0].refcon), status: 0)

        let dseeTask = Task { @MainActor in try await engine.setDSEE(true) }
        try await Task.sleep(for: .milliseconds(10))
        // Still only the Battery read on the wire; DSEE setter is queued behind it.
        #expect(adapter.submitted.count == 1)

        // Callback A: deliver ONLY a corrupt frame (no newly pumped setter in this callback!).
        var corrupt = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x15, 0x02, 0x01])
        corrupt[corrupt.count - 2] ^= 0xFF
        engine.received(corrupt)

        // Callback B: deliver valid ACK + Battery reply (no new drop in Callback B!).
        let ackBat = testRawFrame(dataType: 0x01, sequence: 1, body: [])
        let batRep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 88, 0])
        engine.received(ackBat + batRep)

        await #expect(throws: HeadsetError.notConfirmed) { try await dseeTask.value }
        #expect(batteryErr == nil && batteryReply?.body == [0x23, 0x00, 88, 0])

        // ZERO DSEE setters ever submitted to writeAsync, and ZERO orphaned confirm reads left queued!
        let dseeSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0xE8 }
        #expect(dseeSetters.isEmpty)
        #expect(engine.conversation.pendingCount == 0)
    }

    @Test("Failed confirmation-read enqueue leaves ZERO queued setters and ZERO writeAsync submissions (A3-S2-01)")
    func failedConfirmationReadEnqueueSubmitsZeroSetters() async throws {
        // Case 1: Idle transport -> invalid confirmation read body rejected BEFORE setter is enqueued or sent.
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            engine.confirmReadBodyOverride = { _ in [0x99, 0x00] } // disallowed read opcode
            await #expect(throws: HeadsetError.refused(.opcodeNotAllowed(0x99))) {
                try await engine.setDSEE(true)
            }
            #expect(adapter.submitted.isEmpty)
        }

        // Case 2: Setter behind in-flight Battery read -> invalid confirmation read rejected,
        // so valid Battery reply afterward pumps ZERO DSEE setters!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.writeCompleted(token: UInt(bitPattern: adapter.submitted[0].refcon), status: 0)
            engine.confirmReadBodyOverride = { _ in [0x99, 0x00] }

            await #expect(throws: HeadsetError.refused(.opcodeNotAllowed(0x99))) {
                try await engine.setDSEE(true)
            }

            // Finish in-flight Battery read and verify NO setter was left behind in Conversation.queue!
            let ackBat = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 88, 0])
            engine.received(ackBat + batRep)

            let dseeSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0xE8 }
            #expect(dseeSetters.isEmpty)
        }
    }

    // MARK: - A3-S2-02: Strict profile-specific EQ capability validation & same-batch revocation

    @Test("Malformed XM6 0x51 tables (unexpected subtype, duplicate presets, trailing bytes) grant ZERO EQ authority (A3-S2-02)")
    func malformedCapabilityTablesGrantZeroAuthority() async {
        let malformedTables: [[UInt8]] = [
            [0x51, 0xFF, 0x0A, 0x0D, 0x01, 0x30, 0x00],                   // unexpected subtype 0xFF
            [0x51, 0x00, 0x0A, 0x0D, 0x01, 0x30, 0x00],                   // non-XM6 subtype 0x00
            [0x51, 0x04, 0x0A, 0x0D, 0x02, 0x30, 0x00, 0x30, 0x00],       // duplicate preset 0x30
            [0x51, 0x04, 0x0A, 0x0D, 0x01, 0x30, 0x00, 0xFF],             // trailing byte
            [0x51, 0x04, 0x0A, 0x0D, 0x01, 0x10, 0x00],                   // out-of-profile XM5 preset on XM6
        ]
        for body in malformedTables {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: body))
            #expect(engine.verifiedLiveEqualizerCapability == nil)
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await engine.selectPreset(0x30)
            }
            let eqSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x58 }
            #expect(eqSetters.isEmpty)
        }
    }

    @Test("Same-batch Battery reply + malformed or revoking 0x51 blocks queued EQ setter with ZERO EQ submissions (A3-S2-02)")
    func sameBatchCapabilityRevocationBlocksQueuedEQSetter() async throws {
        let validCap: [UInt8] = [0x51, 0x04, 0x0A, 0x0D, 0x02, 0x00, 0x00, 0x30, 0x00]
        let revokingTables: [[UInt8]] = [
            [0x51, 0xFF, 0x0A, 0x0D, 0x01, 0x30, 0x00], // malformed subtype
            [0x51, 0x04, 0x0A, 0x0D, 0x01, 0x00, 0x00], // valid 0x51 removing preset 0x30
        ]
        for badOrNarrowCap in revokingTables {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: validCap))
            #expect(engine.verifiedLiveEqualizerCapability != nil)

            // Queue Battery read in flight, then queue EQ preset 0x30 behind it.
            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.writeCompleted(token: UInt(bitPattern: adapter.submitted.last!.refcon), status: 0)
            let eqTask = Task { @MainActor in try await engine.selectPreset(0x30) }
            try await Task.sleep(for: .milliseconds(10))

            // Single receive callback: ACK + Battery reply (pumps EQ setter) + revoking 0x51!
            let ackBat = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x23, 0x00, 80, 0])
            let capRevoke = testRawFrame(dataType: 0x0C, sequence: 0, body: badOrNarrowCap)
            engine.received(ackBat + batRep + capRevoke)

            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await eqTask.value
            }

            let eqSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x58 }
            #expect(eqSetters.isEmpty)
        }
    }

    // MARK: - A3-S2-03: Malformed ULT observations (invalid gain 0xFF & invalid preset) cannot be erased

    @Test("ULT sticky observer latches invalid gain 0xFF and invalid preset even when followed by valid matching notification (A3-S2-03)")
    func ultMalformedGainAndPresetNotErasedByLaterValidNotification() async {
        let capBody: [UInt8] = [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0x10, 0]
        let preflightMode1: [UInt8] = [0x57, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]
        let restoredMode1: [UInt8] = [0x59, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]
        let malformedNotifs: [[UInt8]] = [
            [0x59, 0x03, 0x00, 1, 6, 0xFF, 10, 10, 10, 10, 10], // out-of-range gain 0xFF
            [0x59, 0x03, 0x30, 1, 6, 10, 10, 10, 10, 10, 10],   // invalid XM6 preset 0x30 on ULT WEAR
        ]

        for badNotif in malformedNotifs {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: capBody))

            var eqSetters = 0
            var rxSeq: UInt8 = 1
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Equalizer.ultQuery {
                    let f1 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: preflightMode1); rxSeq = 1 - rxSeq
                    let f2 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: badNotif); rxSeq = 1 - rxSeq
                    let f3 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: restoredMode1); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + f1 + f2 + f3) }
                } else if dec.body.first == 0x58 {
                    eqSetters += 1
                }
                return 0
            }

            await #expect(throws: HeadsetError.notConfirmed) {
                try await engine.selectPreset(0x10)
            }
            #expect(eqSetters == 0)
        }
    }

    // MARK: - A3-S2-04: Independent raw latest observations & exact XM6 Ambient confirmation

    @Test("Malformed trailing E9 01 02 after valid E7 01 01 fails DSEE confirmation and cancels second queued setter (A3-S2-04)")
    func malformedTrailingDSEENotificationFailsConfirmationAndCancelsSecondSetter() async {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var setters: [[UInt8]] = []
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 || dec.body.first == 0x68 {
                setters.append(dec.body)
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                // Valid confirmation followed by malformed E9 01 02 in same callback!
                let good = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
                let badTrail = testRawFrame(dataType: 0x0C, sequence: 1, body: [0xE9, 0x01, 0x02])
                Task { @MainActor in engine?.received(ack + good + badTrail) }
            }
            return 0
        }

        let t1 = Task { @MainActor in try await engine.setDSEE(true) }
        let t2 = Task { @MainActor in try await engine.setNoise(NoiseControl(mode: .noiseCancelling)) }
        await #expect(throws: HeadsetError.notConfirmed) { try await t1.value }
        await #expect(throws: HeadsetError.notConfirmed) { try await t2.value }
        #expect(setters.count == 1 && setters[0] == DSEE.command(enabled: true))
    }

    @Test("XM6 Ambient level 1 rejects raw-zero level and non-zero adaptive readback and cancels second queued setter (A3-S2-04)")
    func xm6AmbientRejectsRawZeroAndAdaptiveReadback() async {
        let badReplies: [[UInt8]] = [
            [0x67, 0x19, 0x01, 1, 1, 0, 0, 0, 0], // raw level 0 (must NOT confirm level 1!)
            [0x67, 0x19, 0x01, 1, 1, 0, 1, 1, 0], // non-zero autoAmbient adaptive byte
            [0x67, 0x19, 0x01, 1, 1, 0, 1, 0, 2], // non-zero sensitivity adaptive byte
        ]
        for badReply in badReplies {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setters: [[UInt8]] = []
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0x68 || dec.body.first == 0xE8 {
                    setters.append(dec.body)
                    Task { @MainActor in engine?.received(ack) }
                } else if dec.body == NoiseControl.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: 0, body: badReply)
                    Task { @MainActor in engine?.received(ack + rep) }
                }
                return 0
            }

            let t1 = Task { @MainActor in try await engine.setNoise(NoiseControl(mode: .ambient, ambientLevel: 1)) }
            let t2 = Task { @MainActor in try await engine.setDSEE(true) }
            await #expect(throws: HeadsetError.notConfirmed) { try await t1.value }
            await #expect(throws: HeadsetError.notConfirmed) { try await t2.value }
            #expect(setters.count == 1 && setters[0].first == 0x68)
        }
    }

    // MARK: - A3-S2-05: Waiting Scenes AND waiting Quick Listen fail when manual confirmation fails

    @Test("Waiting Scene fails immediately with ZERO subsequent setters when manual DSEE fails confirmation (A3-S2-05)")
    func waitingSceneAbortsOnFailedManualConfirmation() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        let control = EngineBackedControl(engine: engine)
        let model = HeadsetModel(opener: { control })
        model.connect()
        for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)

        var setters: [[UInt8]] = []
        var releaseConfirm: (@MainActor () -> Void)?
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 || dec.body.first == 0x68 || dec.body.first == 0x58 {
                setters.append(dec.body)
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                let bad = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x02])
                releaseConfirm = { engine?.received(ack + bad) }
            }
            return 0
        }

        model.setDSEE(true)
        try await Task.sleep(for: .milliseconds(15))
        let sceneTask = Task { @MainActor in
            try await model.applyScene(noise: NoiseControl(mode: .noiseCancelling), preset: nil, dsee: false)
        }
        try await Task.sleep(for: .milliseconds(15))
        releaseConfirm?()

        await #expect(throws: ActionFailure.malformed) { try await sceneTask.value }
        try await Task.sleep(for: .milliseconds(20))
        #expect(setters.count == 1 && setters[0] == DSEE.command(enabled: true))
    }

    @Test("Waiting Quick Listen fails immediately with ZERO subsequent setters when manual DSEE fails confirmation (A3-S2-05)")
    func waitingQuickListenAbortsOnFailedManualConfirmation() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x05, 0x02, 5, 51, 46, 49, 46, 53]))
        let control = EngineBackedControl(engine: engine)
        let model = HeadsetModel(opener: { control })
        model.connect()
        for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)

        var setters: [[UInt8]] = []
        var releaseConfirm: (@MainActor () -> Void)?
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 || dec.body.first == 0x68 {
                setters.append(dec.body)
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                let bad = testRawFrame(dataType: 0x0C, sequence: 1, body: [0xE7, 0x01, 0x02])
                releaseConfirm = { engine?.received(ack + bad) }
            }
            return 0
        }

        model.setDSEE(true)
        try await Task.sleep(for: .milliseconds(15))
        let qlTask = Task { @MainActor in try await model.beginQuickListen() }
        try await Task.sleep(for: .milliseconds(15))
        releaseConfirm?()

        await #expect(throws: ActionFailure.malformed) { try await qlTask.value }
        try await Task.sleep(for: .milliseconds(20))
        #expect(setters.count == 1 && setters[0] == DSEE.command(enabled: true))
    }

    // MARK: - A3-S2-06: Exact step1_voice byte check (rejects 2 and 255 at BOTH admission and restoration)

    @Test("Quick Listen rejects non-boolean step1_voice bytes (2 and 255) at BOTH admission and restoration (A3-S2-06)")
    func quickListenRejectsNonBooleanVoiceByteAtAdmissionAndRestore() async throws {
        let cancelVoiceOff: [UInt8] = [0x67, 0x19, 0x01, 1, 0, 0, 12, 0, 0] // Cancel, voice=false, level=12
        for badVoice: UInt8 in [2, 255] {
            let badPlan = muffle_core_session_QuickListenRestorePlan(
                kind: 6, step1_mode: 2, step1_voice: badVoice, step1_level: 12,
                step2_mode: 1, step2_voice: 0, step2_level: 12, step_count: 2
            )
            // 1. Admission check -> ZERO setters!
            do {
                let adapter = InertAdapter()
                let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
                engine.attachChannel(adapter)
                defer { adapter.tearDown(engine: engine) }
                engine.control.bloodRestorePlanner = { _, _ in badPlan }
                engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x05, 0x02, 5, 51, 46, 49, 46, 53]))

                var setters = 0
                adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                    let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                    engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                    guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    if dec.body == NoiseControl.query {
                        let rep = testRawFrame(dataType: 0x0C, sequence: 1, body: cancelVoiceOff)
                        Task { @MainActor in engine?.received(ack + rep) }
                    } else if dec.body.first == 0x68 {
                        setters += 1
                    }
                    return 0
                }

                let action = HeadsetAction(
                    coordinator: engine.control, noise: HeadsetAction.temporary,
                    preset: nil, dsee: nil, hold: true, isCurrent: { true }
                )
                await #expect(throws: ActionFailure.restore) { try await action.start() }
                engine.control.release(action)
                #expect(setters == 0)
            }

            // 2. Restoration check (valid plan at admission, corrupted voice byte at restore!) -> ZERO restore setters!
            do {
                let adapter = InertAdapter()
                let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
                engine.attachChannel(adapter)
                defer { adapter.tearDown(engine: engine) }
                engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x05, 0x02, 5, 51, 46, 49, 46, 53]))

                var currentNoise = cancelVoiceOff
                var rxSeq: UInt8 = 1
                var setters = 0
                adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                    let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                    engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                    guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    if dec.body == NoiseControl.query {
                        let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: currentNoise); rxSeq = 1 - rxSeq
                        Task { @MainActor in engine?.received(ack + rep) }
                    } else if dec.body.first == 0x68 {
                        setters += 1
                        var u = dec.body; u[0] = 0x67; currentNoise = u
                        var n = dec.body; n[0] = 0x69
                        let nf = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: n); rxSeq = 1 - rxSeq
                        Task { @MainActor in engine?.received(ack + nf) }
                    }
                    return 0
                }

                let action = HeadsetAction(
                    coordinator: engine.control, noise: HeadsetAction.temporary,
                    preset: nil, dsee: nil, hold: true, isCurrent: { true }
                )
                try await action.start()
                #expect(setters == 1) // activation write only
                // Inject corrupted step1_voice right before restore!
                engine.control.bloodRestorePlanner = { _, _ in badPlan }
                await #expect(throws: ActionFailure.restore) { try await action.restore() }
                engine.control.release(action)
                #expect(setters == 1) // ZERO restoration setters!
            }
        }
    }

    // MARK: - A3-S2-07: Trapped panel read classifier submits ZERO reads

    @Test("Trapped Blood panelReadClassifier propagates failure and submits ZERO reads (A3-S2-07)")
    func trappedPanelReadClassifierSubmitsZeroReads() async {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        engine.panelReadClassifier = { _, _, _, _ in
            throw BloodTrapError(code: 17, message: "injected classifier trap")
        }

        await #expect(throws: HeadsetError.refused(.malformedCommand(0x04))) {
            try await engine.refreshForPanel(address: "aa:bb:cc:dd:ee:ff")
        }
        #expect(adapter.submitted.isEmpty)
    }

    // MARK: - A2-S2-01 + A3-S2-08: Genuine late-completion orphan drain & bounded unresolved storage

    @Test("Repeated teardown drains orphans via genuine late-completion route and enforces bounded orphan cap without manual completeDetached (A2-S2-01, A3-S2-08)")
    func boundedOrphanRetentionAndGenuineLateCompletionDrain() async throws {
        let baselineOrphans = PendingChannelWrites.retainedOrphanCount
        var adapters: [InertAdapter] = []

        // 1. Trigger two unresolved disconnects (cap = 2) -> both buffers remain readable past drain timeout!
        for _ in 0..<2 {
            let adapter = InertAdapter()
            adapter.closeReturnCode = -536870212
            let engine = SessionEngine(
                profile: .wh1000xm6,
                maxRetainedOrphans: baselineOrphans + 2,
                drainTimeout: .milliseconds(25),
                logFrames: false
            )
            engine.attachChannel(adapter)
            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            #expect(adapter.submitted.count == 1)
            engine.finish(.disconnected, allowDetach: true)
            for _ in 0..<40 where adapter.detachCount == 0 {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(adapter.detachCount == 1)
            #expect(adapter.readLiveBytes(at: 0) == adapter.submitted[0].bytesCopy)
            adapters.append(adapter)
        }
        #expect(PendingChannelWrites.retainedOrphanCount == baselineOrphans + 2)

        // 2. Third pool with cap == current retained count MUST fail closed with `.orphanLimitExceeded`!
        let cappedPool = PendingChannelWrites(maxInFlight: 4, maxRetainedOrphans: baselineOrphans + 2)
        #expect(throws: PendingChannelWrites.SubmitError.orphanLimitExceeded) {
            try cappedPool.submit([0x3E, 0x0C, 0x01, 0x3C]) { _, _, _ in 0 }
        }

        // 3. Deliver genuine late write completions through detached adapters (no manual completeDetached!).
        // Because closeReturnCode failed (-536870212), the stable delegate stays alive across failed close
        // until genuine channel-closed arrives too (A5-S2-05).
        for adapter in adapters {
            #expect(adapter.stableChannel.delegate != nil)
            #expect(adapter.deliverLateWriteCompletion(refcon: adapter.submitted[0].refcon))
            #expect(adapter.stableChannel.delegate != nil)
            #expect(adapter.stableChannel.fireGenuineChannelClosed())
        }
        #expect(PendingChannelWrites.retainedOrphanCount == baselineOrphans)

        // 4. After late completions AND terminal close drain, cappedPool accepts writes again cleanly!
        #expect(adapters.allSatisfy { $0.stableChannel.delegateCleared && $0.stableChannel.delegate == nil })
        let tok = try cappedPool.submit([0x3E, 0x0C, 0x01, 0x3C]) { _, _, _ in 0 }
        #expect(cappedPool.complete(token: tok))
    }

    // MARK: - Round 5 Proving Tests (A4-S2-01..09, N4-S2-01..03)

    @Test("Earlier valid 0x51 in the same callback CANNOT undo trailing malformed or narrowing 0x51 revocation; truncated 1-byte [0x51] revokes ULT authority (A4-S2-01, N4-S2-01)")
    func sameBatchEarlierValidCapabilityCannotUndoTrailingRevocation() async throws {
        let validWith30: [UInt8] = [0x51, 0x04, 0x0A, 0x0D, 0x02, 0x00, 0x00, 0x30, 0x00]
        let trailingRevocations: [[UInt8]] = [
            [0x51, 0xFF, 0x0A, 0x0D, 0x01, 0x30, 0x00], // malformed trailing 0x51
            [0x51, 0x04, 0x0A, 0x0D, 0x01, 0x00, 0x00], // valid narrowing 0x51 removing 0x30
        ]

        for trailing in trailingRevocations {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: validWith30))
            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.writeCompleted(token: UInt(bitPattern: adapter.submitted.last!.refcon), status: 0)

            let eqTask = Task { @MainActor in try await engine.selectPreset(0x30) }
            try await Task.sleep(for: .milliseconds(10))

            // Single callback: valid 0x51 advertising 0x30 -> ACK + Battery reply (pumps EQ 0x30) -> trailing revoking 0x51!
            let fValid = testRawFrame(dataType: 0x0C, sequence: 1, body: validWith30)
            let ackBat = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 80, 0])
            let fRevoke = testRawFrame(dataType: 0x0C, sequence: 1, body: trailing)
            engine.received(fValid + ackBat + batRep + fRevoke)

            do {
                try await eqTask.value
                Issue.record("Expected EQ setter blocked despite earlier valid 0x51 in same batch")
            } catch {}

            let eqSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x58 }
            #expect(eqSetters.isEmpty)
        }

        // Truncated 1-byte [0x51] on ULT WEAR MUST revoke live capability!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0x10, 0]))
            #expect(engine.verifiedLiveEqualizerCapability != nil)
            engine.received(testRawFrame(dataType: 0x0C, sequence: 1, body: [0x51]))
            #expect(engine.verifiedLiveEqualizerCapability == nil)
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await engine.selectPreset(0x10)
            }
            let eqSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x58 }
            #expect(eqSetters.isEmpty)
        }
    }

    @Test("Mixed-invalid XM6 0x51 table (valid 0x30 + out-of-profile 0x10) blocks multi-field Scene preflight with ZERO partial setters (A4-S2-02)")
    func mixedInvalidCapabilityBlocksMultiFieldSceneWithZeroSetters() async {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        let mixedInvalidCap: [UInt8] = [0x51, 0x04, 0x0A, 0x0D, 0x02, 0x30, 0x00, 0x10, 0x00]
        let noiseBody: [UInt8] = [0x67, 0x19, 0x01, 1, 0, 0, 10, 0, 0]
        let eqBody: [UInt8] = [0x57, 0x00, 0x00, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]
        let dseeBody: [UInt8] = [0xE7, 0x01, 0x00]

        var rxSeq: UInt8 = 0
        var setterCount = 0
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            switch dec.body[0] {
            case 0x66:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: noiseBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0x50:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: mixedInvalidCap); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0x56:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: eqBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0xE6:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: dseeBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0x68, 0x58, 0xE8:
                setterCount += 1
            default: break
            }
            return 0
        }

        let action = HeadsetAction(
            coordinator: engine.control,
            noise: NoiseControl(mode: .ambient, ambientLevel: 15),
            preset: 0x30,
            dsee: true,
            hold: false,
            isCurrent: { true }
        )
        await #expect(throws: ActionFailure.malformed) { try await action.start() }
        engine.control.release(action)
        #expect(setterCount == 0)
    }

    @Test("Queued ULT noise setter behind Battery read is blocked when malformed 69 17 ... FF arrives in separate callback OR combined batch (A4-S2-03)")
    func queuedULTNoiseSetterRevokedOnMalformedNotification() async throws {
        let validNoise: [UInt8] = [0x67, 0x17, 0x01, 1, 1, 0, 10]
        let malformedNotif: [UInt8] = [0x69, 0x17, 0x01, 1, 1, 0, 0xFF]

        for mode in ["separate", "combinedAfter", "combinedBefore"] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: validNoise))
            #expect(engine.state.noise != nil)

            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.writeCompleted(token: UInt(bitPattern: adapter.submitted.last!.refcon), status: 0)

            let noiseTask = Task { @MainActor in
                try await engine.setNoise(NoiseControl(mode: .ambient, ambientLevel: 12))
            }
            try await Task.sleep(for: .milliseconds(10))

            let ackBat = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x23, 0x00, 80, 0])
            let badFrame = testRawFrame(dataType: 0x0C, sequence: 0, body: malformedNotif)

            if mode == "separate" {
                engine.received(badFrame)
                engine.received(ackBat + batRep)
            } else if mode == "combinedAfter" {
                engine.received(ackBat + batRep + badFrame)
            } else {
                engine.received(badFrame + ackBat + batRep)
            }

            await #expect(throws: HeadsetError.self) { try await noiseTask.value }
            let noiseSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x68 }
            #expect(noiseSetters.isEmpty)
        }
    }

    @Test("ACK encoder trap after a matching DSEE confirmation in the same callback fails the transaction (A4-S2-04)")
    func ackTrapAfterMatchingConfirmationFailsTransaction() async {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        let ackCalls = OSAllocatedUnfairLock(initialState: 0)
        engine.setAckEncoder { pkt in
            let n = ackCalls.withLock { c -> Int in c += 1; return c }
            if n == 2 { throw BloodTrapError(code: 19, message: "ack trap after confirm") }
            return try PacketEncoder.ack(for: pkt)
        }

        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 {
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                let goodConfirm = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
                let trailingTrigger = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x15, 0x02, 0x01])
                Task { @MainActor in engine?.received(ack + goodConfirm + trailingTrigger) }
            }
            return 0
        }

        await #expect(throws: HeadsetError.self) {
            try await engine.setDSEE(true)
        }
        #expect(engine.closed)
    }

    @Test("PendingChannelWrites reserves count AND actual recycled slot capacity across combined active + detached writes (A4-S2-05)")
    func pendingWritesCombinedCountAndActualSlotCapacityReservation() throws {
        let baseCount = PendingChannelWrites.reservedTotalCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        // 1. Combined count cap: 2 detached + 1 simultaneous active fills cap (base + 3); 2nd simultaneous active fails!
        do {
            let p1 = PendingChannelWrites(maxInFlight: 8, maxRetainedOrphans: baseCount + 3, maxRetainedOrphanBytes: baseBytes + 4096)
            let t1 = try p1.submit([0x3E, 0x01, 0x3C]) { _, _, _ in 0 }
            let t2 = try p1.submit([0x3E, 0x02, 0x3C]) { _, _, _ in 0 }
            let detached = p1.detachUncompletedForSafeLifetime()
            #expect(detached.count == 2)

            let p2 = PendingChannelWrites(maxInFlight: 8, maxRetainedOrphans: baseCount + 3, maxRetainedOrphanBytes: baseBytes + 4096)
            let t3 = try p2.submit([0x3E, 0x03, 0x3C]) { _, _, _ in 0 }
            #expect(throws: PendingChannelWrites.SubmitError.orphanLimitExceeded) {
                try p2.submit([0x3E, 0x04, 0x3C]) { _, _, _ in 0 }
            }
            #expect(p2.complete(token: t3))
            #expect(PendingChannelWrites.completeDetached(token: t1))
            #expect(PendingChannelWrites.completeDetached(token: t2))
        }

        // 2. Actual recycled slot capacity: grow a slot to 256 bytes, recycle it, then verify a 4-byte write
        // against a 128-byte cap is REJECTED because the recycled slot's real retained capacity is 256 bytes!
        do {
            let capLimit = baseBytes + 256
            let pool = PendingChannelWrites(maxInFlight: 4, maxRetainedOrphans: baseCount + 10, maxRetainedOrphanBytes: capLimit)
            let bigTok = try pool.submit([UInt8](repeating: 0x11, count: 256)) { _, _, _ in 0 }
            #expect(pool.complete(token: bigTok)) // 256-byte slot is now top of freePool!
            // Fill 128 bytes in another active slot? Even simpler: keep pool with tight cap after recycling:
            // Submit a 64-byte write in a second pool so only 192 bytes remain in capLimit, then submitting
            // a 4-byte write into `pool` (which recycles its 256-byte slot!) MUST fail with `.orphanLimitExceeded`!
            let sidePool = PendingChannelWrites(maxInFlight: 2, maxRetainedOrphans: baseCount + 10, maxRetainedOrphanBytes: capLimit)
            let sideTok = try sidePool.submit([0x3E, 0x01, 0x3C]) { _, _, _ in 0 } // reserves 64 bytes -> 192 left
            #expect(throws: PendingChannelWrites.SubmitError.orphanLimitExceeded) {
                try pool.submit([0x3E, 0x02, 0x3C]) { _, _, _ in 0 } // recycled slot is 256 > 192!
            }
            #expect(sidePool.complete(token: sideTok))
        }
    }

    @Test("Unsolicited pre-detach close, real off-main barrier deinit race, and failed close lock retention preserve stable delegate and pinned buffers (A4-S2-06, A5-S2-05, A6-S2-03, A6-S2-04, N6-S2-01)")
    func unsolicitedCloseAndAbruptDeinitWithCoordinatorBookkeeping() throws {
        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        // 1. Pre-detach unsolicited rfcommChannelClosed + failed closeStableChannel() + late writeComplete
        // MUST preserve terminal closure across attach -> detach and drain cleanly to zero (A6-S2-04, N6-S2-01)!
        do {
            let adapter = InertAdapter()
            adapter.closeReturnCode = -536870212
            let engine = SessionEngine(profile: .wh1000xm6, drainTimeout: .seconds(5), logFrames: false)
            engine.attachChannel(adapter)
            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            // Unsolicited OS rfcommChannelClosed fires BEFORE detach: relay latches channelClosed = true!
            #expect(adapter.stableChannel.fireGenuineChannelClosed() == false)
            engine.channelDidClose()
            #expect(engine.closed)
            engine.channelDidClose() // detach while write still uncompleted
            #expect(adapter.stableChannel.delegate != nil)
            #expect(adapter.stableChannel.lockReleased)
            #expect(adapter.readLiveBytes(at: 0) == adapter.submitted[0].bytesCopy)
            #expect(adapter.deliverLateWriteCompletion(refcon: adapter.submitted[0].refcon))
            #expect(adapter.stableChannel.delegateCleared)
            #expect(adapter.stableChannel.delegate == nil)
        }

        // 2. Deterministic real off-main thread deinit barrier race (A6-S2-03, N6-S2-01):
        // Owner deinitializes on a dedicated background Thread (verified !Thread.isMainThread).
        // The completion arrives after the weak reference clears and before beginDetachedDrain runs.
        do {
            final class BarrierOwner: @unchecked Sendable {
                let pool: PendingChannelWrites
                let relay: StableChannelRelay
                let entered: DispatchSemaphore
                let allowDetach: DispatchSemaphore
                let wasOffMain: OSAllocatedUnfairLock<Bool>
                init(
                    pool: PendingChannelWrites,
                    relay: StableChannelRelay,
                    entered: DispatchSemaphore,
                    allowDetach: DispatchSemaphore,
                    wasOffMain: OSAllocatedUnfairLock<Bool>
                ) {
                    self.pool = pool
                    self.relay = relay
                    self.entered = entered
                    self.allowDetach = allowDetach
                    self.wasOffMain = wasOffMain
                }
                deinit {
                    wasOffMain.withLock { $0 = !Thread.isMainThread }
                    entered.signal()
                    allowDetach.wait()
                    let orphaned = pool.detachUncompletedForDeinit()
                    relay.beginDetachedDrain(uncompletedTokens: orphaned, scheduleMainClose: false)
                }
            }

            let fakeCh = FakeStableChannel()
            let entered = DispatchSemaphore(value: 0)
            let allowDetach = DispatchSemaphore(value: 0)
            let threadDone = DispatchSemaphore(value: 0)
            let wasOffMain = OSAllocatedUnfairLock(initialState: false)
            var leakedPtr: UnsafeMutableRawPointer?
            var leakedRefcon: UnsafeMutableRawPointer?
            let leakedBytes: [UInt8] = [0x3E, 0x0C, 0x42, 0x43, 0x3C]

            var strongOwner: BarrierOwner? = BarrierOwner(
                pool: PendingChannelWrites(maxInFlight: 2),
                relay: fakeCh.relay,
                entered: entered,
                allowDetach: allowDetach,
                wasOffMain: wasOffMain
            )
            let ownerReleased = { [weak owner = strongOwner] in owner == nil }
            _ = try strongOwner!.pool.submit(leakedBytes) { ptr, _, refcon in
                leakedPtr = ptr
                leakedRefcon = refcon
                return 0
            }

            nonisolated(unsafe) var transferredOwner = strongOwner
            strongOwner = nil
            let bgThread = Thread {
                _ = transferredOwner
                transferredOwner = nil
                threadDone.signal()
            }
            bgThread.start()

            // Wait until deinit has ACTUALLY started on the real off-main thread!
            entered.wait()
            #expect(wasOffMain.withLock { $0 } == true)
            #expect(ownerReleased())
            #expect(!fakeCh.relay.isDetached)
            #expect(fakeCh.delegate != nil)
            #expect(!fakeCh.lockReleased)
            let ptr = try #require(leakedPtr)
            let ref = try #require(leakedRefcon)
            #expect(Array(UnsafeRawBufferPointer(start: ptr, count: leakedBytes.count)) == leakedBytes)

            // Deliver writeComplete right inside the weak-nil-before-detach race window!
            #expect(fakeCh.fireWriteCompleteDuringOwnerDeinit(refcon: ref))

            // Now allow deinit to complete detachUncompletedForDeinit() + beginDetachedDrain()!
            allowDetach.signal()
            threadDone.wait()
            #expect(fakeCh.relay.isDetached)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)

            // Complete close on main actor: closes channel, releases lock once, clears delegate!
            fakeCh.relay.finishDetachedCloseOnMain()
            #expect(fakeCh.closedCount == 1)
            #expect(fakeCh.lockReleased)
            #expect(!fakeCh.lockReleasedBeforeClose)
            #expect(fakeCh.delegateCleared)
            #expect(fakeCh.delegate == nil)
        }

        // 3. Failed closeStableChannel() MUST NOT release ChannelLock until genuine rfcommChannelClosed arrives (A6-S2-04)!
        do {
            let fakeCh = FakeStableChannel()
            fakeCh.closeReturnCode = -536870212
            var ref: UnsafeMutableRawPointer?
            let pool = PendingChannelWrites(maxInFlight: 2)
            _ = try pool.submit([0x3E, 0x0C, 0x10, 0x3C]) { _, _, r in ref = r; return 0 }
            let orphaned = pool.detachUncompletedForDeinit()
            fakeCh.relay.beginDetachedDrain(uncompletedTokens: orphaned)
            #expect(fakeCh.closedCount == 1)
            #expect(!fakeCh.lockReleased) // MUST remain locked while close failed!
            #expect(fakeCh.delegate != nil && !fakeCh.delegateCleared)
            #expect(fakeCh.fireGenuineWriteComplete(refcon: try #require(ref)))
            #expect(!fakeCh.lockReleased) // STILL locked until real close callback arrives!
            #expect(fakeCh.delegate != nil && !fakeCh.delegateCleared)
            #expect(fakeCh.fireGenuineChannelClosed())
            #expect(fakeCh.lockReleased && !fakeCh.lockReleasedBeforeClose)
            #expect(fakeCh.delegateCleared && fakeCh.delegate == nil)
        }

        #expect(StableChannelRelay.activeRelayCount == baseRelays)
        #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
        #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
    }

    @Test("Deferred refresh queued during a failed manual confirmation with a waiting Scene still runs afterward (A4-S2-07, N4-S2-03)")
    func deferredRefreshRunsAfterFailedManualAndWaitingScene() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        let control = EngineBackedControl(engine: engine)
        let model = HeadsetModel(opener: { control })
        model.connect()
        for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)

        var releaseConfirm: (@MainActor () -> Void)?
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 {
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                let bad = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x02])
                releaseConfirm = { engine?.received(ack + bad) }
            }
            return 0
        }

        model.setDSEE(true)
        try await Task.sleep(for: .milliseconds(15))
        let sceneTask = Task { @MainActor in
            try await model.applyScene(noise: NoiseControl(mode: .noiseCancelling), preset: nil, dsee: false)
        }
        try await Task.sleep(for: .milliseconds(15))

        // Queue a deferred refresh while the Scene is waiting in `waitingForIdle`.
        var refreshRan = false
        engine.control.refresh(.battery) {
            refreshRan = true
        }

        releaseConfirm?()
        await #expect(throws: ActionFailure.malformed) { try await sceneTask.value }
        for _ in 0..<40 where !refreshRan { try await Task.sleep(for: .milliseconds(5)) }
        #expect(refreshRan)
    }

    @Test("Live SessionEngine.setNoise on WH-1000XM5 and WF-1000XM5 rejects raw-zero Ambient replies and trailing notifications (N4-S2-02)")
    func liveXM5AndWFXM5RejectRawZeroAmbientConfirmation() async {
        for profile in [DeviceProfile.wh1000xm5, DeviceProfile.wf1000xm5] {
            for trailingZero in [false, true] {
                let adapter = InertAdapter()
                let engine = SessionEngine(profile: profile, logFrames: false)
                engine.attachChannel(adapter)
                defer { adapter.tearDown(engine: engine) }
                adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                    let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                    engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                    guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    if dec.body.first == 0x68 {
                        Task { @MainActor in engine?.received(ack) }
                    } else if dec.body == [0x66, 0x17] {
                        if trailingZero {
                            let one = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x67, 0x17, 0x01, 1, 1, 0, 1])
                            let zero = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x69, 0x17, 0x01, 1, 1, 0, 0])
                            Task { @MainActor in engine?.received(ack + one + zero) }
                        } else {
                            let zero = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x67, 0x17, 0x01, 1, 1, 0, 0])
                            Task { @MainActor in engine?.received(ack + zero) }
                        }
                    }
                    return 0
                }
                await #expect(throws: HeadsetError.notConfirmed) {
                    try await engine.setNoise(NoiseControl(mode: .ambient, ambientLevel: 1))
                }
            }
        }
    }

    @Test("Blood refreshReads planner, Quick Listen hold state machine, and CLI target planner + preset resolver parity and fault rejection (A4-S2-09)")
    func bloodPlannersDifferentialParityAndFaultInjection() {
        // 1. DeviceProfile.refreshReads differential parity across all 5 built-in profiles
        #expect(DeviceProfile.discovery.refreshReads.map(\.body) == [[0x04, 0x02]])
        #expect(DeviceProfile.wh1000xm6.refreshReads.map(\.body) == [
            [0x04, 0x02], [0x22, 0x00], [0x12, 0x02], [0x66, 0x19],
            [0x50, 0x00, 0x01], [0x5A, 0x00], [0x56, 0x00], [0xE6, 0x01], [0xF6, 0x0C],
        ])
        #expect(DeviceProfile.wh1000xm6.refreshReads[4].reply?.subType == nil) // matchSubType: false for 50 00 01
        #expect(DeviceProfile.wf1000xm5.refreshReads.map(\.body) == [
            [0x04, 0x02], [0x22, 0x09], [0x22, 0x0A], [0x12, 0x02], [0x66, 0x17],
            [0x50, 0x00, 0x01], [0x56, 0x00], [0xE6, 0x01], [0xF6, 0x0C],
        ])
        #expect(DeviceProfile.ultWear.refreshReads.map(\.body) == [
            [0x04, 0x02], [0x22, 0x00], [0x12, 0x02], [0x66, 0x17], [0x50, 0x03, 0x01], [0x56, 0x03],
        ])
        #expect(DeviceProfile.ultWear.refreshReads[4].reply?.subType == 0x03) // matchSubType: true for ULT 50 03 01

        // 2. CLI preset resolver & model-specific target planner parity
        let xm6Cap = EqualizerCapability(
            bandCount: 10, levelSteps: 13,
            presets: [EqualizerPreset(code: 0x00), EqualizerPreset(code: 0x30), EqualizerPreset(code: 0xA1)]
        )
        #expect(CLICommandGuard.resolvePreset("heavy", capability: xm6Cap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("0xA1", capability: xm6Cap) == 0xA1)
        #expect(CLICommandGuard.resolvePreset("FF", capability: xm6Cap) == nil)
        // Corrupted Blood preset resolver returning wrong code -> rejected by independent Swift cross-check!
        #expect(CLICommandGuard.resolvePreset("heavy", capability: xm6Cap) { _, _, _ in 0x00 } == nil)

        var st = HeadsetState()
        st.noise = NoiseControl(mode: .noiseCancelling, focusOnVoice: false, ambientLevel: 14)
        st.equalizerCapability = xm6Cap
        let validXM6NoiseRaw: [UInt8] = [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 14, 0x00, 0x00]
        #expect(CLICommandGuard.planExecution(
            action: .noise(.ambient, level: nil, voice: true),
            profile: .wh1000xm6,
            state: st,
            hasVerifiedRawNoise: true,
            rawNoiseBody: validXM6NoiseRaw
        ) == .setNoise(NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 14)))
        #expect(CLICommandGuard.planExecution(action: .preset("heavy"), profile: .wh1000xm6, state: st) == .setPreset(0x30))
        #expect(CLICommandGuard.planExecution(action: .dsee(true), profile: .wh1000xm6, state: st) == .setDSEE(true))
        // Exact v0.3.0 CLI parity for unsupported DSEE on ULT WEAR, unsupported noise, and advertised-but-disallowed preset 0xA3 (A7-S2-11, A8-S2-09)
        #expect(CLICommandGuard.planExecution(action: .dsee(true), profile: .ultWear, state: st) == .refused(.malformedCommand(0xE8)))
        #expect(CLICommandGuard.planExecution(action: .dsee(false), profile: .ultWear, state: st) == .refused(.malformedCommand(0xE8)))
        #expect(CLICommandGuard.planExecution(action: .noise(.off, level: nil, voice: false), profile: .discovery, state: st)
            == .refused(.malformedCommand(0x68)))
        var stWithDisallowedPreset = st
        stWithDisallowedPreset.equalizerCapability = EqualizerCapability(
            bandCount: 10, levelSteps: 13,
            presets: [EqualizerPreset(code: 0x00), EqualizerPreset(code: 0x30), EqualizerPreset(code: 0xA3)]
        )
        #expect(CLICommandGuard.resolvePreset("Custom 3", capability: stWithDisallowedPreset.equalizerCapability) == 0xA3)
        #expect(CLICommandGuard.planExecution(action: .preset("Custom 3"), profile: .wh1000xm6, state: stWithDisallowedPreset)
            == .refused(.malformedCommand(0x58)))
        #expect("muffle: \(HeadsetError.refused(.malformedCommand(0x58)))"
            == "muffle: Refused by the safety gate: \(WireError.malformedCommand(0x58))")
        #expect(CLICommandGuard.exitCode(for: .refused) == 1)
        #expect("muffle: \(HeadsetError.refused(.malformedCommand(0xE8)))"
            == "muffle: Refused by the safety gate: \(WireError.malformedCommand(0xE8))")
        // Corrupted Blood execution planner flipping DSEE on -> off -> rejected!
        let badPlan = CLICommandGuard.planExecution(
            action: .dsee(true),
            profile: .wh1000xm6,
            state: st,
            bloodPlanner: { _, _, _, _, _ in
                muffle_core_cli_CliExecutionPlan(
                    action_kind: 6, noise_mode: 0, noise_voice: 0, noise_level: 10, preset_code: 0,
                    dsee_enabled: 0, band_count: 0, pad0: 0,
                    b0: 0, b1: 0, b2: 0, b3: 0, b4: 0, b5: 0, b6: 0, b7: 0, b8: 0, b9: 0, pad1: 0, pad2: 0
                )
            }
        )
        if case .error = badPlan {} else { Issue.record("Expected rejection of corrupted CLI execution planner") }
    }

    @Test("PendingChannelWrites handles inline, late, duplicate, reversed completions and reentrant teardown safely (A-S2-01, A3-S2-09)")
    func pendingWritesReversedDuplicateAndReentrantCompletions() throws {
        // 1. Reversed + duplicate completions
        do {
            let pool = PendingChannelWrites(maxInFlight: 4)
            var refcons: [UnsafeMutableRawPointer] = []
            for b: UInt8 in [1, 2, 3] {
                _ = try pool.submit([0x3E, b, 0x3C]) { _, _, refcon in
                    refcons.append(refcon)
                    return 0
                }
            }
            #expect(pool.inFlightCount == 3)
            #expect(pool.complete(refcon: refcons[2]))
            #expect(!pool.complete(refcon: refcons[2])) // duplicate ignored
            #expect(pool.complete(refcon: refcons[0]))
            #expect(pool.complete(refcon: refcons[1]))
            #expect(pool.inFlightCount == 0)
        }

        // 2. Inline completion during submit + reentrant teardown while another write is still active
        do {
            let pool = PendingChannelWrites(maxInFlight: 4)
            var firstPtr: UnsafeMutableRawPointer?
            let firstBytes: [UInt8] = [0x3E, 0x11, 0x22, 0x3C]
            let tok1 = try pool.submit(firstBytes) { ptr, _, _ in
                firstPtr = ptr
                return 0
            }
            var orphanedFromTeardown: [UInt] = []
            _ = try pool.submit([0x3E, 0x33, 0x44, 0x3C]) { _, _, refcon in
                // Inline completion for write 2 AND reentrant teardown while write 1 is STILL in flight!
                _ = pool.complete(refcon: refcon)
                orphanedFromTeardown = pool.detachUncompletedForSafeLifetime()
                return 0
            }
            // Write 1's pointer MUST STILL BE PINNED AND INTACT after reentrant teardown!
            #expect(orphanedFromTeardown == [tok1])
            #expect(Array(UnsafeRawBufferPointer(start: try #require(firstPtr), count: firstBytes.count)) == firstBytes)
            #expect(PendingChannelWrites.completeDetached(token: tok1))
        }
    }

    // MARK: - A2-S2-02: ULT preflight conflict + corrupted Blood ULT mode

    @Test("ULT WEAR preflight conflict (mode 1 -> mode 2 -> mode 1 in first read batch) rejects with ZERO EQ setters (A2-S2-02)")
    func ultPreflightConflictInFirstReadBatchBlocksSetter() async {
        let capBody: [UInt8] = [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0x10, 0]
        let preflightMode1: [UInt8] = [0x57, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]
        let conflictMode2: [UInt8] = [0x59, 0x03, 0x00, 2, 6, 10, 10, 10, 10, 10, 10]
        let restoredMode1: [UInt8] = [0x59, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]

        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .ultWear, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: capBody))

        var eqSetters = 0
        var rxSeq: UInt8 = 1
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body == Equalizer.ultQuery {
                let f1 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: preflightMode1); rxSeq = 1 - rxSeq
                let f2 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: conflictMode2); rxSeq = 1 - rxSeq
                let f3 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: restoredMode1); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + f1 + f2 + f3) }
            } else if dec.body.first == 0x58 {
                eqSetters += 1
            }
            return 0
        }

        await #expect(throws: HeadsetError.notConfirmed) {
            try await engine.selectPreset(0x10)
        }
        #expect(eqSetters == 0)
    }

    @Test("ULT WEAR preset and manual curve reject corrupted Blood ULT mode byte with ZERO writeAsync calls (A-S2-02)")
    func ultCorruptedModeRejectedZeroWrites() async {
        let capBody: [UInt8] = [0x51, 0x03, 6, 21, 10, 3, 0x00, 0, 0x10, 0, 0xA0, 0]
        let preflightBody: [UInt8] = [0x57, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]

        for isManual in [false, true] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: capBody))

            engine.corruptULTCommand = { cmd in
                var bad = cmd
                if bad.count >= 4 { bad[3] = 2 }
                return bad
            }

            var setterWrites = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                if let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C {
                    if dec.body == Equalizer.ultQuery {
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        let rep = testRawFrame(dataType: 0x0C, sequence: 1, body: preflightBody)
                        Task { @MainActor in engine?.received(ack + rep) }
                    } else if dec.body.first == 0x58 {
                        setterWrites += 1
                    }
                }
                return 0
            }

            do {
                if isManual { try await engine.setManualCurve([1, 0, 0, 0, 0, 0]) }
                else { try await engine.selectPreset(0x10) }
                Issue.record("Expected guard rejection for corrupted ULT mode")
            } catch {}
            #expect(setterWrites == 0)
            #expect(engine.lastGuardRejection != nil)
        }
    }

    // MARK: - A2-S2-03 + A3-S2-09: Real cached refreshForPanel startup populates display state ONLY (0 EQ write auth)

    @Test("Real refreshForPanel cached startup populates display state without granting EQ write authority until live 0x51 arrives (A2-S2-03, A3-S2-09)")
    func cachedPanelStartupNeverGrantsWriteAuthority() async throws {
        let suiteName = "muffle.test.cache.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var cachedState = HeadsetState()
        cachedState.equalizerCapability = EqualizerCapability(
            bandCount: 10, levelSteps: 13,
            presets: [EqualizerPreset(code: 0x00), EqualizerPreset(code: 0x30), EqualizerPreset(code: 0xA0)]
        )
        cachedState.bandFrequencies = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        cachedState.firmware = "3.1.5"
        StaticHeadsetCache.save(state: cachedState, address: "11:22:33:44:55:66", profile: .wh1000xm6, defaults: defaults)

        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            let replyBody: [UInt8]? = switch dec.body.first {
            case 0x22: [0x23, 0x00, 85, 0]
            case 0x12: [0x13, 0x02, 0x02]
            case 0x66: [0x67, 0x19, 0x01, 1, 0, 0, 12, 0, 0]
            case 0x56: [0x57, 0x00, 0x00, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]
            case 0xE6: [0xE7, 0x01, 0x01]
            default: nil
            }
            if let replyBody {
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: replyBody)
                rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            }
            return 0
        }

        // Exercise the REAL refreshForPanel path with cached metadata!
        try await engine.refreshForPanel(address: "11:22:33:44:55:66", defaults: defaults)
        #expect(engine.state.equalizerCapability != nil) // display cache populated!
        #expect(engine.state.firmware == "3.1.5")
        #expect(engine.verifiedLiveEqualizerCapability == nil) // ZERO write authority!

        await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
            try await engine.selectPreset(0x30)
        }
        await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
            try await engine.setManualCurve(Array(repeating: 0, count: 10))
        }
        let eqSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x58 }
        #expect(eqSetters.isEmpty)

        // Valid live 0x51 then grants authority; malformed 0x51 immediately revokes it again.
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]))
        rxSeq = 1 - rxSeq
        #expect(engine.verifiedLiveEqualizerCapability != nil)
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x51, 0x04, 10, 13, 1, 0x30, 99]))
        #expect(engine.verifiedLiveEqualizerCapability == nil)
    }

    // MARK: - A3-S2-09: Restored Round 2 production regressions (Quick Listen 2-step + zero-level, Multi-field Scene, dropped confirm)

    @Test("Production Quick Listen refuses zero stored Ambient level with ZERO setters, and succeeds 2-step restore with exact readback (A3-S2-09)")
    func productionQuickListenZeroLevelAndTwoStepRestore() async throws {
        // 1. Zero stored Ambient level on firmware 3.1.5 with adaptive 0, 0 -> ZERO setters!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x05, 0x02, 5, 51, 46, 49, 46, 53]))
            var setters = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x67, 0x19, 0x01, 1, 0, 0, 0, 0, 0])
                    Task { @MainActor in engine?.received(ack + rep) }
                } else if dec.body.first == 0x68 {
                    setters += 1
                }
                return 0
            }
            let action = HeadsetAction(coordinator: engine.control, noise: HeadsetAction.temporary, preset: nil, dsee: nil, hold: true, isCurrent: { true })
            await #expect(throws: ActionFailure.level) { try await action.start() }
            engine.control.release(action)
            #expect(setters == 0)
        }

        // 2. Successful 2-step Quick Listen restoration: Cancel (stored level 12, voice 1) -> Temp Ambient (20, voice 1) -> Ambient (12, voice 1) -> Cancel (12)
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x05, 0x02, 5, 51, 46, 49, 46, 53]))

            var currentNoise: [UInt8] = [0x67, 0x19, 0x01, 1, 0, 1, 12, 0, 0]
            var rxSeq: UInt8 = 1
            var noiseWrites: [[UInt8]] = []
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: currentNoise); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + rep) }
                } else if dec.body.first == 0x68 {
                    noiseWrites.append(dec.body)
                    var updated = dec.body; updated[0] = 0x67
                    if updated[4] == 0 { updated[5] = currentNoise[5] } // XM6 retains stored voice bit on Cancel/Off
                    currentNoise = updated
                    var notif = updated; notif[0] = 0x69
                    let nf = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: notif); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + nf) }
                }
                return 0
            }

            let action = HeadsetAction(coordinator: engine.control, noise: HeadsetAction.temporary, preset: nil, dsee: nil, hold: true, isCurrent: { true })
            try await action.start()
            try await action.restore()
            engine.control.release(action)

            #expect(noiseWrites.count == 3)
            #expect(noiseWrites[0] == [0x68, 0x19, 0x01, 1, 1, 1, 20, 0, 0]) // Temp Quick Listen
            #expect(noiseWrites[1] == [0x68, 0x19, 0x01, 1, 1, 1, 12, 0, 0]) // Restore Step 1: Ambient 12 voice 1
            #expect(noiseWrites[2] == [0x68, 0x19, 0x01, 1, 0, 0, 12, 0, 0]) // Restore Step 2: Cancel 12
        }
    }

    @Test("Production multi-field Scene mints distinct single-use tokens per field and verifies full combination (A3-S2-09)")
    func productionMultiFieldScene() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        let capBody: [UInt8] = [0x51, 0x04, 10, 13, 3, 0x00, 0, 0x30, 0, 0xA0, 0]
        var noiseBody: [UInt8] = [0x67, 0x19, 0x01, 1, 0, 0, 10, 0, 0]
        var eqBody: [UInt8] = [0x57, 0x00, 0x00, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]
        var dseeBody: [UInt8] = [0xE7, 0x01, 0x00]

        var rxSeq: UInt8 = 0
        var setterOpcodes: [UInt8] = []
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            switch dec.body[0] {
            case 0x66:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: noiseBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0x50:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: capBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0x56:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: eqBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0xE6:
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: dseeBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            case 0x68:
                setterOpcodes.append(0x68)
                var u = dec.body; u[0] = 0x67; noiseBody = u
                Task { @MainActor in engine?.received(ack) }
            case 0x58:
                setterOpcodes.append(0x58)
                eqBody[2] = dec.body[2]
                Task { @MainActor in engine?.received(ack) }
            case 0xE8:
                setterOpcodes.append(0xE8)
                dseeBody[2] = dec.body[2]
                Task { @MainActor in engine?.received(ack) }
            default: break
            }
            return 0
        }

        let action = HeadsetAction(
            coordinator: engine.control,
            noise: NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 14),
            preset: 0x30,
            dsee: true,
            hold: false,
            isCurrent: { true }
        )
        try await action.start()
        engine.control.release(action)
        #expect(setterOpcodes == [0x68, 0x58, 0xE8])
    }

    @Test("Dropped frame during confirmation fails first setter and cancels queued second setter, even if Blood suppresses dropped_frames (A3-S2-09, A13-S2-01)")
    func droppedFrameDuringConfirmationCancelsSecondSetter() async {
        for suppressDropCount in [false, true] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            if suppressDropCount {
                engine.setStreamAdvanceForTest { inPtr, inLen, inF, pendEsc, corrupt, bLen, dropped, starts, bufPtr, bufCap in
                    var res = try PacketStream.bloodStreamAdvance(
                        inPtr, inLen, inF, pendEsc, corrupt, bLen, dropped, starts, bufPtr, bufCap
                    )
                    // Inject suppressed dropped_frames delta while leaving starts_seen + valid frame intact (A13-S2-01)
                    if res.dropped_frames > dropped {
                        res.dropped_frames = dropped
                    }
                    return res
                }
            }

            var setters = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0xE8 || dec.body.first == 0x68 {
                    setters += 1
                    Task { @MainActor in engine?.received(ack) }
                } else if dec.body == DSEE.query {
                    // Corrupt frame (`3E 3D 2F 3C` for suppressed-drop injection, bad checksum for normal)
                    // + valid confirmation in same read -> MUST fail confirmation & cancel queued setter!
                    let corrupt: [UInt8]
                    if suppressDropCount {
                        corrupt = [0x3E, 0x3D, 0x2F, 0x3C]
                    } else {
                        var bad = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x15, 0x02, 0x01])
                        bad[bad.count - 2] ^= 0xFF
                        corrupt = bad
                    }
                    let good = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
                    Task { @MainActor in
                        engine?.received(ack + corrupt + good)
                        if suppressDropCount {
                            // PacketStream caught the suppressed drop, refused the untrusted `good` reply,
                            // and incremented `droppedFrames` + `currentFrameCorrupt`. Even a subsequent
                            // genuine confirmation MUST still fail confirmation & cancel the queued setter!
                            #expect(engine?.conversation.droppedFrames == 1)
                            #expect(engine?.conversation.currentFrameCorrupt == true)
                            engine?.setStreamAdvanceForTest(PacketStream.bloodStreamAdvance)
                            engine?.received(good)
                        }
                    }
                }
                return 0
            }

            let t1 = Task { @MainActor in try await engine.setDSEE(true) }
            let t2 = Task { @MainActor in try await engine.setNoise(NoiseControl(mode: .noiseCancelling)) }
            await #expect(throws: HeadsetError.notConfirmed) { try await t1.value }
            await #expect(throws: HeadsetError.notConfirmed) { try await t2.value }
            #expect(setters == 1)
        }
    }

    // MARK: - A2-S2-04 + N2-S2-01 + A2-S2-05 + A2-S2-06 + A2-S2-07 + A2-S2-08 + A2-S2-09 + A2-S2-10

    @Test("Three competing setters transfer ownership atomically without barge-in; malformed second confirmation cancels third (A2-S2-04, N2-S2-01)")
    func threeCompetingSettersAtomicHandoffNoBargeIn() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        var setterBodies: [[UInt8]] = []
        var dseeConfirmCount = 0
        var pauseConfirmA: (@MainActor () -> Void)?

        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 || dec.body.first == 0x68 {
                setterBodies.append(dec.body)
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                dseeConfirmCount += 1
                if dseeConfirmCount == 1 {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01])
                    rxSeq = 1 - rxSeq
                    pauseConfirmA = { engine?.received(ack + rep) }
                } else {
                    let bad = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x02])
                    rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + bad) }
                }
            }
            return 0
        }

        let taskA = Task { @MainActor in try await engine.setDSEE(true) }
        try await Task.sleep(for: .milliseconds(10))
        let taskB = Task { @MainActor in try await engine.setDSEE(false) }
        try await Task.sleep(for: .milliseconds(10))

        pauseConfirmA?()
        let taskC = Task { @MainActor in try await engine.setNoise(NoiseControl(mode: .ambient, ambientLevel: 12)) }

        try await taskA.value
        await #expect(throws: HeadsetError.notConfirmed) { try await taskB.value }
        await #expect(throws: HeadsetError.notConfirmed) { try await taskC.value }

        #expect(setterBodies.count == 2)
        #expect(setterBodies[0] == DSEE.command(enabled: true))
        #expect(setterBodies[1] == DSEE.command(enabled: false))
    }

    @Test("HeadsetModel invalidates pending coalesced edits on malformed first confirmation (A2-S2-04)")
    func headsetModelDropsPendingEditsOnConfirmationFailure() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }
        let control = EngineBackedControl(engine: engine)
        let model = HeadsetModel(opener: { control })
        model.connect()
        for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)

        var rxSeq: UInt8 = 0
        var dseeSetters = 0
        var releaseConfirm: (@MainActor () -> Void)?
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 {
                dseeSetters += 1
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                let bad = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x02])
                rxSeq = 1 - rxSeq
                releaseConfirm = { engine?.received(ack + bad) }
            }
            return 0
        }

        model.setDSEE(true)
        try await Task.sleep(for: .milliseconds(15))
        model.setDSEE(false)
        model.setDSEE(true)
        releaseConfirm?()
        try await Task.sleep(for: .milliseconds(30))
        #expect(dseeSetters == 1)
    }

    @Test("HeadsetCoordinator.acquire wakes cleanly after a direct SessionEngine setter finishes (N2-S2-01)")
    func coordinatorAcquireWakesAfterDirectSetter() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        var releaseConfirm: (@MainActor () -> Void)?
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 {
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                let ok = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01])
                rxSeq = 1 - rxSeq
                releaseConfirm = { engine?.received(ack + ok) }
            }
            return 0
        }

        let setterTask = Task { @MainActor in try await engine.setDSEE(true) }
        try await Task.sleep(for: .milliseconds(15))
        let action = HeadsetAction(coordinator: engine.control, noise: nil, preset: nil, dsee: false, hold: false, isCurrent: { true })
        let acquireTask = Task { @MainActor in
            try await engine.control.acquire(action)
            engine.control.release(action)
        }
        try await Task.sleep(for: .milliseconds(15))
        releaseConfirm?()
        try await setterTask.value
        try await acquireTask.value
    }

    @Test("Broken receive batch (ACK trap or corrupt frame in same callback) suppresses queued setter (A2-S2-05)")
    func brokenReceiveBatchSuppressesQueuedSetter() {
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let ackCalls = OSAllocatedUnfairLock(initialState: 0)
            engine.setAckEncoder { pkt in
                let count = ackCalls.withLock { c -> Int in c += 1; return c }
                if count == 2 { throw BloodTrapError(code: 9, message: "ack trap on frame 2") }
                return try PacketEncoder.ack(for: pkt)
            }

            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.enqueue(
                .write(DSEE.command(enabled: true)),
                writeAuth: WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))
            ) { _ in }
            #expect(adapter.submitted.count == 1)

            let ack1 = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 80, 0])
            let extra = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x15, 0x02, 0x01])
            engine.received(ack1 + batRep + extra)

            let dseeSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0xE8 }
            #expect(dseeSetters.isEmpty)
            #expect(engine.closed)
        }

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var dseeError: Error?
            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.enqueue(
                .write(DSEE.command(enabled: true)),
                writeAuth: WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))
            ) { result in
                if case .failure(let err) = result { dseeError = err }
            }

            let ack1 = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 80, 0])
            var corrupt = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x15, 0x02, 0x01])
            corrupt[corrupt.count - 2] ^= 0xFF
            engine.received(ack1 + batRep + corrupt)

            let dseeSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0xE8 }
            #expect(dseeSetters.isEmpty)
            #expect(dseeError as? HeadsetError == .notConfirmed)
        }
    }

    @Test("Direct confirmations reject trailing-byte DSEE, 7-byte XM6 noise, 0-band EQ, and contradictory fresh reply (A2-S2-06)")
    func directConfirmationsRejectMalformedAndContradictoryReplies() async {
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            var setters = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0xE8 || dec.body.first == 0x68 {
                    setters += 1
                    Task { @MainActor in engine?.received(ack) }
                } else if dec.body == DSEE.query {
                    let extended = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01, 0x00])
                    Task { @MainActor in engine?.received(ack + extended) }
                }
                return 0
            }
            let t1 = Task { @MainActor in try await engine.setDSEE(true) }
            let t2 = Task { @MainActor in try await engine.setNoise(NoiseControl(mode: .noiseCancelling)) }
            await #expect(throws: HeadsetError.notConfirmed) { try await t1.value }
            await #expect(throws: HeadsetError.notConfirmed) { try await t2.value }
            #expect(setters == 1)
        }

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0xE8 {
                    Task { @MainActor in engine?.received(ack) }
                } else if dec.body == DSEE.query {
                    let contradictory = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x00])
                    let laterMatch = testRawFrame(dataType: 0x0C, sequence: 1, body: [0xE9, 0x01, 0x01])
                    Task { @MainActor in engine?.received(ack + contradictory + laterMatch) }
                }
                return 0
            }
            await #expect(throws: HeadsetError.notConfirmed) { try await engine.setDSEE(true) }
        }

        #expect(!SessionEngine.confirmsNoise(
            [0x67, 0x19, 0x01, 1, 0, 0, 10],
            target: NoiseControl(mode: .noiseCancelling),
            profile: .wh1000xm6,
            latest: { var s = HeadsetState(); s.noise = NoiseControl(mode: .noiseCancelling); return s }()
        ))
        #expect(!SessionEngine.confirmsEQ(
            [0x57, 0x00, 0x30, 0],
            layout: .tenBand,
            center: 6,
            expectedPreset: 0x30,
            expectedBands: nil,
            latest: EqualizerSetting(preset: 0x30, bands: Array(repeating: 0, count: 10))
        ))
    }

    @Test("Defective Blood restoration plan and encoder failures fail closed with zero traps (A2-S2-07, A2-S2-08, N2-S2-02)")
    func defectiveBloodRestorePlanAndEncoderFailure() async throws {
        let cancelRep: [UInt8] = [0x67, 0x19, 0x01, 1, 0, 1, 12, 0, 0]
        let defectivePlans: [muffle_core_session_QuickListenRestorePlan] = [
            .init(kind: 6, step1_mode: 1, step1_voice: 1, step1_level: 12, step2_mode: 1, step2_voice: 0, step2_level: 12, step_count: 2),
            .init(kind: 6, step1_mode: 2, step1_voice: 0, step1_level: 12, step2_mode: 1, step2_voice: 0, step2_level: 12, step_count: 2),
            .init(kind: 5, step1_mode: 2, step1_voice: 1, step1_level: 12, step2_mode: 0, step2_voice: 0, step2_level: 1, step_count: 1),
            .init(kind: 4, step1_mode: 2, step1_voice: 1, step1_level: 12, step2_mode: 1, step2_voice: 0, step2_level: 12, step_count: 2),
        ]
        for badPlan in defectivePlans {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.control.bloodRestorePlanner = { _, _ in badPlan }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x05, 0x02, 5, 51, 46, 49, 46, 53]))

            var setterCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: 1, body: cancelRep)
                    Task { @MainActor in engine?.received(ack + rep) }
                } else if dec.body.first == 0x68 {
                    setterCount += 1
                }
                return 0
            }

            let action = HeadsetAction(coordinator: engine.control, noise: HeadsetAction.temporary, preset: nil, dsee: nil, hold: true, isCurrent: { true })
            await #expect(throws: ActionFailure.restore) { try await action.start() }
            engine.control.release(action)
            #expect(setterCount == 0)
        }

        for failOnCall in [1, 2, 3] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x05, 0x02, 5, 51, 46, 49, 46, 53]))

            var currentNoise: [UInt8] = [0x67, 0x19, 0x01, 1, 0, 0, 12, 0, 0]
            var rxSeq: UInt8 = 1
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: currentNoise); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + rep) }
                } else if dec.body.first == 0x68 {
                    var u = dec.body; u[0] = 0x67; currentNoise = u
                    var n = dec.body; n[0] = 0x69
                    let nf = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: n); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + nf) }
                }
                return 0
            }

            let action = HeadsetAction(coordinator: engine.control, noise: HeadsetAction.temporary, preset: nil, dsee: nil, hold: true, isCurrent: { true })
            var encodeCalls = 0
            action.noiseCommandBuilder = { noise in
                encodeCalls += 1
                if encodeCalls == failOnCall {
                    if failOnCall == 1 { return [] }
                    throw WireError.malformedCommand(0x68)
                }
                return try noise.checkedCommand(subType: NoiseControl.subType)
            }

            if failOnCall == 1 {
                await #expect(throws: ActionFailure.malformed) { try await action.start() }
            } else {
                try await action.start()
                await #expect(throws: ActionFailure.malformed) { try await action.restore() }
            }
            engine.control.release(action)
        }
    }

    @Test("Production SessionEngine blocks opposite-value setter, duplicate setter on confirm, read-only setter, and ACK/read cross-kind substitution (A2-S2-09, A2-S2-11)")
    func productionSessionEngineFaultInjection() throws {
        let dseeOnFrame0 = try PacketEncoder.command(DSEE.command(enabled: true), sequence: 0, profile: .wh1000xm6)
        let dseeOnFrame1 = try PacketEncoder.command(DSEE.command(enabled: true), sequence: 1, profile: .wh1000xm6)
        let dseeOffFrame0 = try PacketEncoder.command(DSEE.command(enabled: false), sequence: 0, profile: .wh1000xm6)
        let ackFrame = try PacketEncoder.ack(for: Packet(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 80, 0]))
        let readFrame = try PacketEncoder.command(Battery.query, sequence: 0, profile: .wh1000xm6)

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.corruptOutgoingFrame = { _, _ in dseeOffFrame0 }
            engine.enqueue(.write(DSEE.command(enabled: true)), writeAuth: WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))) { _ in }
            #expect(adapter.submitted.isEmpty && engine.closed)
        }

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.enqueue(.write(DSEE.command(enabled: true)), writeAuth: WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))) { _ in }
            engine.enqueue(.read(DSEE.query), writeAuth: nil) { _ in }
            #expect(adapter.submitted.count == 1 && adapter.submitted[0].bytesCopy == dseeOnFrame0)

            engine.corruptOutgoingFrame = { _, reqID in reqID != nil ? dseeOnFrame1 : ackFrame }
            engine.received(testRawFrame(dataType: 0x01, sequence: 1, body: []))
            #expect(adapter.submitted.count == 1 && engine.closed && engine.lastGuardRejection == .missingSetterAuthorization(0xE8))
        }

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.corruptOutgoingFrame = { _, _ in dseeOnFrame0 }
            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            #expect(adapter.submitted.isEmpty && engine.closed)
        }

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.corruptOutgoingFrame = { _, _ in ackFrame }
            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            #expect(adapter.submitted.isEmpty && engine.closed && engine.lastGuardRejection == .unsupportedDataType(0x01))
        }

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }
            engine.corruptOutgoingFrame = { _, _ in readFrame }
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x25, 0x00, 80, 0]))
            #expect(adapter.submitted.isEmpty && engine.closed && engine.lastGuardRejection == .unsupportedDataType(0x0C))
        }
    }

    @Test("Unknown and duplicate failed writeCompleted callbacks never disconnect a healthy SessionEngine (A2-S2-10)")
    func staleFailedCompletionCannotDisconnectHealthySession() {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
        let liveToken = UInt(bitPattern: adapter.submitted[0].refcon)

        engine.writeCompleted(token: 999_999_999, status: -536870212)
        #expect(!engine.closed)
        engine.writeCompleted(token: liveToken, status: 0)
        #expect(!engine.closed)
        engine.writeCompleted(token: liveToken, status: -536870212)
        #expect(!engine.closed)
    }

    // MARK: - A-S2-05 + A2-S2-16 + A3-S2-11: CLI Guard, Blood describe formatter, and Blood SimulatedHeadset

    @Test("CLICommandGuard, Blood describe formatters, and Blood SimulatedHeadset match v0.3.0 parity (A-S2-05, A2-S2-16, A3-S2-11)")
    func cliGuardDescribeAndSimulatedReplayParity() async throws {
        #expect(CLICommandGuard.parseAndVerify(["status"]) == .status)
        #expect(CLICommandGuard.parseAndVerify(["probe"]) == .probe)
        #expect(CLICommandGuard.parseAndVerify(["noise", "ambient", "+5", "voice"]) == .noise(.ambient, level: 5, voice: true))
        #expect(CLICommandGuard.parseAndVerify(["noise", "ambient", "0000000000000005"]) == .noise(.ambient, level: 5, voice: false))
        #expect(CLICommandGuard.parseAndVerify(["eq", "bands", "-0000000000000006", "0", "0", "0", "0", "0"]) == .bands([-6, 0, 0, 0, 0, 0]))
        #expect(CLICommandGuard.parseAndVerify(["status", "--json"]) == nil)

        #expect(CLICommandGuard.parseAndVerify(["status"]) { _ in
            muffle_core_cli_CliCommand(
                kind: 7, is_read_only: 0, noise_mode: 0, has_level: 0, level: 0,
                focus_on_voice: 0, dsee_enabled: 1, band_count: 0,
                b0: 0, b1: 0, b2: 0, b3: 0, b4: 0, b5: 0, b6: 0, b7: 0, b8: 0, b9: 0, pad0: 0, pad1: 0
            )
        } == nil)
        #expect(CLICommandGuard.parseAndVerify(["dsee", "on"]) { _ in
            muffle_core_cli_CliCommand(
                kind: 7, is_read_only: 0, noise_mode: 0, has_level: 0, level: 0,
                focus_on_voice: 0, dsee_enabled: 0, band_count: 0,
                b0: 0, b1: 0, b2: 0, b3: 0, b4: 0, b5: 0, b6: 0, b7: 0, b8: 0, b9: 0, pad0: 0, pad1: 0
            )
        } == nil)

        // Full Blood describe parity on WH-1000XM6 + WF-1000XM5 earbuds
        var xm6State = HeadsetState()
        xm6State.model = "WH-1000XM6"
        xm6State.battery = Battery(percent: 85, charging: true)
        xm6State.codec = .aac
        xm6State.firmware = "3.1.5"
        xm6State.noise = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 15)
        xm6State.equalizerCapability = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x30)])
        xm6State.bandFrequencies = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        xm6State.equalizer = EqualizerSetting(preset: 0x30, bands: [2, 1, 0, 0, 0, 0, 0, 0, -1, -2])
        xm6State.dsee = true
        xm6State.speakToChat = false

        let described = CLICommandGuard.describe(xm6State, name: "Fallback", profile: .wh1000xm6)
        #expect(described == [
            "WH-1000XM6",
            "  battery        85% (charging)",
            "  codec          AAC",
            "  firmware       3.1.5",
            "  noise control  ambient sound, level 15, focus on voice",
            "  equalizer      Heavy  31:+2 63:+1 125:0 250:0 500:0 1k:0 2k:0 4k:0 8k:-1 16k:-2",
            "  DSEE Extreme   on",
            "  Speak-to-Chat  off (read-only)",
        ].joined(separator: "\n"))
        #expect(CLICommandGuard.formatHex([0x66, 0x19]) == "66 19")

        // Untested WF-1000XM5 earbuds + Clear Bass EQ describe parity
        var budsState = HeadsetState()
        budsState.model = "WF-1000XM5"
        budsState.earbuds = EarbudBattery(
            left: Battery(percent: 90, charging: false),
            right: Battery(percent: 85, charging: false),
            chargingCase: Battery(percent: 50, charging: true)
        )
        budsState.equalizer = EqualizerSetting(preset: 0xA0, bands: [4, 0, -1, 2, 0, -2])
        #expect(CLICommandGuard.describe(budsState, name: "Fallback", profile: .wf1000xm5) == [
            "WF-1000XM5 (untested with Muffle)",
            "  battery        L 90%, R 85%, case 50% (charging)",
            "  equalizer      Manual  Bass:+4 400:0 1k:-1 2.5k:+2 6.3k:0 16k:-2",
        ].joined(separator: "\n"))

        // Blood-backed SimulatedHeadset replay verification
        var simState = xm6State
        let simCoord = HeadsetCoordinator.simulated(state: { simState }, publish: { simState = $0 })
        let action = HeadsetAction(
            coordinator: simCoord,
            noise: NoiseControl(mode: .noiseCancelling),
            preset: nil,
            dsee: false,
            hold: false,
            isCurrent: { true }
        )
        try await action.start()
        simCoord.release(action)
        #expect(simState.noise?.mode == .noiseCancelling)
        #expect(simState.dsee == false)
    }

    // MARK: - Traps, Pre-Open, Legacy, and Real Timeout

    @Test("DeadlineDriver Blood trap, real BloodTrapError, pre-open mismatch, legacy zero-open, and real timeout expiry")
    func coreSafetyInvariants() async throws {
        let a1 = InertAdapter()
        let e1 = SessionEngine(
            profile: .wh1000xm6, logFrames: false,
            deadlineEvaluator: { _, _, _, _ in throw BloodTrapError(code: 42, message: "injected trap") }
        )
        e1.attachChannel(a1)
        defer { a1.tearDown(engine: e1) }
        #expect(e1.closed && e1.closeReason == HeadsetError.refused(.malformedCommand(0)))

        let badPtr: UnsafePointer<UInt8>? = nil
        do {
            _ = try BloodRuntime.call { muffle_wire_checksum(badPtr, 4) }
            Issue.record("Expected BloodTrapError")
        } catch let err as BloodTrapError {
            #expect(err.code != 0 && !err.message.isEmpty)
        }
        #expect((try? BloodRuntime.call { muffle_wire_version() }) == 1)

        #expect(HeadsetSession.validatePreOpen(family: .v2(channel: 9), expectedChannel: 9))
        #expect(!HeadsetSession.validatePreOpen(family: .v2(channel: 12), expectedChannel: 9))
        #expect(!HeadsetSession.validatePreOpen(family: .legacy, expectedChannel: 9))

        var openCount = 0
        do {
            let _: Int = try await HeadphoneFinder.firstAvailable(
                [("WH-1000XM4", .legacy)], name: { $0 }, resolve: { _ in .legacy },
                open: { _, _ in openCount += 1; return 1 }
            )
            Issue.record("Expected notSupported")
        } catch let e as HeadsetError {
            #expect(e == .notSupported("WH-1000XM4"))
        }
        #expect(openCount == 0)

        let a4 = InertAdapter()
        let e4 = SessionEngine(profile: .wh1000xm6, logFrames: false)
        e4.attachChannel(a4)
        defer { a4.tearDown(engine: e4) }
        e4.enqueue(.read(Battery.query, timeout: 0.05), writeAuth: nil) { _ in }
        e4.writeCompleted(token: UInt(bitPattern: a4.submitted[0].refcon), status: 0)
        try await Task.sleep(for: .milliseconds(150))
        #expect(e4.closed && e4.closeReason == .timedOut)
    }

    // MARK: - Round 6 Proving Tests (A5-S2-01..10, N5-S2-01..04)

    @Test("Synchronous reentrant received() during Battery auto-ACK CANNOT erase outer trailing EQ revocation (A5-S2-01)")
    func reentrantReceivedDuringAckCannotEraseOuterEQRevocation() async throws {
        let validCap: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]
        let trailingCases: [[UInt8]] = [
            [0x51, 0xFF, 10, 13, 1, 0x30, 0], // malformed subtype revoking all EQ
            [0x51, 0x04, 10, 13, 1, 0x00, 0], // narrowing table dropping 0x30
        ]

        for trailingCap in trailingCases {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: validCap))
            #expect(engine.verifiedLiveEqualizerCapability?.presets.map(\.code) == [0x00, 0x30])

            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.writeCompleted(token: UInt(bitPattern: adapter.submitted.last!.refcon), status: 0)

            let presetTask = Task { @MainActor in try await engine.selectPreset(0x30) }
            try await Task.sleep(for: .milliseconds(10))

            var reentered = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                if !reentered, let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x01 {
                    // Synchronous reentrant received() producing zero events right during Battery reply's auto-ACK!
                    reentered = true
                    engine?.received([])
                }
                return 0
            }

            let ackBat = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x23, 0x00, 90, 0])
            let revoke = testRawFrame(dataType: 0x0C, sequence: 0, body: trailingCap)
            engine.received(ackBat + batRep + revoke)

            await #expect(throws: HeadsetError.self) { try await presetTask.value }
            #expect(reentered)
            let eqSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x58 }
            #expect(eqSetters.isEmpty)
        }
    }

    @Test("Refresh planner fails closed on traps, truncation, forbidden/setter substitutions, wrong-profile reads; OutgoingFrameGuard enforces zero-Blood read allowlists (A5-S2-02, N5-S2-01)")
    func refreshPlannerFailClosedAndZeroBloodOutgoingFrameGuard() async {
        let corruptedPlanners: [DeviceProfile.RefreshReadsBloodPlanner] = [
            { _ in throw BloodTrapError(code: 77, message: "refresh trap") },
            { _ in [] },
            { _ in [1, 2, 1, 0x04] }, // truncated
            { _ in [1, 2, 1, 0x04, 0x02, 0xFF] }, // trailing garbage
            { _ in [6, 2, 1, 0x04, 0x02, 2, 1, 0x22, 0x00, 2, 1, 0x12, 0x02, 2, 1, 0x66, 0x17, 3, 1, 0x50, 0x03, 0x01, 2, 1, 0xF8, 0x00] }, // forbidden opcode
            { _ in [6, 2, 1, 0x04, 0x02, 2, 1, 0x22, 0x00, 2, 1, 0x12, 0x02, 2, 1, 0x66, 0x17, 3, 1, 0x50, 0x03, 0x01, 3, 1, 0xE8, 0x01, 0x01] }, // setter opcode (must NOT crash Request.read precondition!)
            { _ in [6, 2, 1, 0x04, 0x02, 2, 1, 0x22, 0x00, 2, 1, 0x12, 0x02, 2, 1, 0x66, 0x17, 3, 1, 0x50, 0x03, 0x01, 2, 1, 0xE6, 0x01] }, // wrong-profile DSEE read on ULT WEAR
            { _ in [6, 2, 1, 0x04, 0x02, 2, 1, 0x22, 0x00, 2, 1, 0x12, 0x02, 2, 1, 0x66, 0x17, 3, 0, 0x50, 0x03, 0x01, 2, 1, 0x56, 0x03] }, // wrong matchSubType on ULT 50 03 01
        ]

        for planner in corruptedPlanners {
            #expect(throws: WireError.self) {
                _ = try DeviceProfile.ultWear.verifiedRefreshReads(bloodPlanner: planner)
            }

            // Propagates through production refresh(), refreshForPanel(), refreshLive(), and probe (verifiedRefreshReads) with ZERO wire submissions!
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.refreshReadsPlanner = planner
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            await #expect(throws: HeadsetError.self) { try await engine.refresh() }
            await #expect(throws: HeadsetError.self) { try await engine.refreshForPanel(address: "AA:BB:CC:DD:EE:FF") }
            await #expect(throws: HeadsetError.self) { try await engine.refreshLive() }
            #expect(throws: HeadsetError.self) { _ = try engine.verifiedRefreshReads() }
            #expect(adapter.submitted.isEmpty)
        }

        // Independent OutgoingFrameGuard pure-Swift read allowlist rejects wrong-profile reads directly
        var noAuth: WriteAuthorization? = nil
        let dseeReadFrame = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE6, 0x01])
        #expect(throws: OutgoingFrameRejection.profileRuleViolation(0xE6)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: dseeReadFrame, profile: .ultWear, expectedKind: .read, authorization: &noAuth
            )
        }
        let freqReadFrame = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x5A, 0x00])
        #expect(throws: OutgoingFrameRejection.profileRuleViolation(0x5A)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: freqReadFrame, profile: .wh1000xm5, expectedKind: .read, authorization: &noAuth
            )
        }
    }

    @Test("Contradictory or malformed model reports during or after identify() disable control authority with zero feature reads or setters (A5-S2-03)")
    func contradictoryModelReportsDisableControls() async throws {
        let helloV2: [UInt8] = [0x01, 0x00, 0x03, 0x00, 0x30, 0x32, 0x00, 0x00]
        let xm6Model: [UInt8] = [0x05, 0x01, 10] + Array("WH-1000XM6".utf8)
        let xm4Model: [UInt8] = [0x05, 0x01, 10] + Array("WH-1000XM4".utf8)
        let badModel: [UInt8] = [0x05, 0x01, 10, 0x41] // truncated length

        // 1. Same-batch contradictory model reports (XM6 followed by XM4 or malformed) during identify()
        for trailing in [xm4Model, badModel] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .discovery, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Handshake.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: helloV2); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + rep) }
                } else if dec.body == ModelName.query {
                    let f1 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: xm6Model); rxSeq = 1 - rxSeq
                    let f2 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: trailing); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + f1 + f2) }
                }
                return 0
            }

            await #expect(throws: HeadsetError.handshakeFailed) { try await engine.identify() }
            #expect(engine.profile == .discovery)
            await #expect(throws: HeadsetError.self) { try await engine.refresh() }
            await #expect(throws: HeadsetError.self) { try await engine.setDSEE(true) }
            let cmdBodies = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.dataType == 0x0C }.map(\.body)
            #expect(cmdBodies == [Handshake.query, ModelName.query])
        }

        // 2. Post-identification conflicting model report revokes queued setter with ZERO setter submissions
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            engine.enqueue(.read(Battery.query), writeAuth: nil) { _ in }
            engine.writeCompleted(token: UInt(bitPattern: adapter.submitted.last!.refcon), status: 0)
            let dseeTask = Task { @MainActor in try await engine.setDSEE(true) }
            try await Task.sleep(for: .milliseconds(10))

            let ackBat = testRawFrame(dataType: 0x01, sequence: 1, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 80, 0])
            let conflict = testRawFrame(dataType: 0x0C, sequence: 1, body: xm4Model)
            engine.received(ackBat + batRep + conflict)

            await #expect(throws: HeadsetError.self) { try await dseeTask.value }
            #expect(engine.profile == .discovery)
            let setters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0xE8 }
            #expect(setters.isEmpty)
        }

        // 3. Corrupted Blood profileResolver claiming XM6 for XM4 rejected by independent pure-Swift matches(model:)
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .discovery, logFrames: false)
            engine.profileResolver = { _ in .wh1000xm6 }
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Handshake.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: helloV2); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + rep) }
                } else if dec.body == ModelName.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: xm4Model); rxSeq = 1 - rxSeq
                    Task { @MainActor in engine?.received(ack + rep) }
                }
                return 0
            }

            await #expect(throws: HeadsetError.handshakeFailed) { try await engine.identify() }
            #expect(engine.profile == .discovery)
        }
    }

    @Test("Fresh Scene and Quick Listen succeed after a prior malformed manual confirmation (transaction-scoped malformedEpoch, A5-S2-06)")
    func freshCoordinatorActionSucceedsAfterFailedManualConfirmation() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var failFirstDSEEConfirm = true
        var dseeVal: UInt8 = 0
        var noiseBody: [UInt8] = [0x67, 0x19, 0x01, 1, 0, 0, 12, 0, 0]
        var rxSeq: UInt8 = 0
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body.first == 0xE8 {
                dseeVal = dec.body[2]
                Task { @MainActor in engine?.received(ack) }
            } else if dec.body == DSEE.query {
                let repBody: [UInt8] = failFirstDSEEConfirm ? [0xE7, 0x01, 0x02] : [0xE7, 0x01, dseeVal]
                failFirstDSEEConfirm = false
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: repBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            } else if dec.body.first == 0x68 {
                noiseBody = [0x67] + Array(dec.body.dropFirst())
                let notif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x69] + Array(dec.body.dropFirst())); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + notif) }
            } else if dec.body == NoiseControl.query {
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: noiseBody); rxSeq = 1 - rxSeq
                Task { @MainActor in engine?.received(ack + rep) }
            }
            return 0
        }

        // 1. Trigger a malformed manual DSEE confirmation -> must fail!
        await #expect(throws: HeadsetError.notConfirmed) { try await engine.setDSEE(true) }
        #expect(!engine.closed)

        // 2. Initiate a BRAND-NEW Scene through HeadsetModel + coordinator -> fresh preflight + setter MUST succeed!
        let control = EngineBackedControl(engine: engine)
        let model = HeadsetModel(opener: { control })
        model.connect()
        for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)
        try await model.applyScene(noise: NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15), preset: nil, dsee: false)
        #expect(engine.state.noise?.mode == .ambient)
        #expect(engine.state.noise?.ambientLevel == 15)
        #expect(engine.state.dsee == false)

        // 3. Also initiate a BRAND-NEW Quick Listen hold + restore after a second malformed manual confirmation!
        let fw315: [UInt8] = [0x05, 0x02, 5] + Array("3.1.5".utf8)
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fw315)); rxSeq = 1 - rxSeq
        failFirstDSEEConfirm = true
        await #expect(throws: HeadsetError.notConfirmed) { try await engine.setDSEE(true) }
        #expect(!engine.closed)
        try await model.beginQuickListen()
        #expect(engine.state.noise?.ambientLevel == 20)
        #expect(engine.state.noise?.focusOnVoice == true)
        try await model.endQuickListen()
        #expect(engine.state.noise?.mode == .ambient)
        #expect(engine.state.noise?.ambientLevel == 15)
    }

    @Test("Blood live EQ capability validation and enqueue_check differential tests + CLI zero-padded hex/Unicode/Int.min safety (A5-S2-08, A5-S2-09, A5-S2-10, N5-S2-04)")
    func liveEQCapabilityBloodDifferentialAndCLIEdgeParity() {
        // 1. Differential live EQ capability tests (A5-S2-09)
        let validXM6: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]
        #expect(EqualizerCapability.verifiedLive(body: validXM6, profile: .wh1000xm6) != nil)
        // Blood trap or refusal must reject even a valid table
        #expect(EqualizerCapability.verifiedLive(body: validXM6, profile: .wh1000xm6) { _, _ in
            throw BloodTrapError(code: 9, message: "cap trap")
        } == nil)
        #expect(EqualizerCapability.verifiedLive(body: validXM6, profile: .wh1000xm6) { _, _ in 0 } == nil)
        // Malformed tables rejected by BOTH Blood and Swift (even if Blood is faulted to return 1)
        let badTables: [([UInt8], DeviceProfile)] = [
            ([0x51, 0xFF, 10, 13, 1, 0x30, 0], .wh1000xm6),
            ([0x51, 0x04, 10, 13, 2, 0x30, 0, 0x30, 0], .wh1000xm6),
            ([0x51, 0x04, 10, 13, 2, 0x30, 0, 0x10, 0], .wh1000xm6),
            ([0x51, 0x04, 10, 13, 1, 0x30, 0, 0x00], .wh1000xm6),
            ([0x51, 0x03, 6, 21, 10, 1, 0x30, 0], .ultWear),
            ([0x51], .ultWear),
        ]
        for (body, prof) in badTables {
            #expect(EqualizerCapability.verifiedLive(body: body, profile: prof) == nil)
            #expect(EqualizerCapability.verifiedLive(body: body, profile: prof) { _, _ in 1 } == nil)
        }

        // Blood muffle_session_enqueue_check enforces live advertised EQ capability at enqueue time!
        var conv = Conversation(profile: .wh1000xm6, requireLiveEQCapability: true)
        let (_, missingCapEvents) = conv.enqueueTracked(.write(Equalizer.selectPreset(0x30)), now: 0)
        if case .finished(_, .failure(.refused(.malformedCommand(0x58)))) = missingCapEvents.first?.event {}
        else { Issue.record("Expected Blood enqueue_check refusal when live EQ capability is missing") }

        conv.liveEqualizerCapability = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x00)])
        let (_, unadvertisedEvents) = conv.enqueueTracked(.write(Equalizer.selectPreset(0x30)), now: 0)
        if case .finished(_, .failure(.refused(.malformedCommand(0x58)))) = unadvertisedEvents.first?.event {}
        else { Issue.record("Expected Blood enqueue_check refusal for unadvertised preset") }

        conv.liveEqualizerCapability = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x00), EqualizerPreset(code: 0x30)])
        let (_, okEvents) = conv.enqueueTracked(.write(Equalizer.selectPreset(0x30)), now: 0)
        if case .write = okEvents.first?.event {}
        else { Issue.record("Expected Blood enqueue_check acceptance when live capability matches") }

        // 2. CLI zero-padded hex & Unicode preset resolution parity (A5-S2-08)
        let uniCap = EqualizerCapability(
            bandCount: 10, levelSteps: 13,
            presets: [
                EqualizerPreset(code: 0x30, name: "Café"),
                EqualizerPreset(code: 0x31, name: "ÉQ"),
                EqualizerPreset(code: 0xA1, name: "Custom 1"),
            ]
        )
        #expect(CLICommandGuard.resolvePreset("0x0030", capability: uniCap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("0030", capability: uniCap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("000000A1", capability: uniCap) == 0xA1)
        #expect(CLICommandGuard.resolvePreset("0x100", capability: uniCap) == nil)
        #expect(CLICommandGuard.resolvePreset("CAFÉ", capability: uniCap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("éq", capability: uniCap) == 0x31)

        // 3. Direct CLICommandGuard.planExecution with Int.min band value returns .error without overflow trap (A5-S2-10, N5-S2-04)
        let minRes = CLICommandGuard.planExecution(
            action: .bands([Int.min, 0, 0, 0, 0, 0]),
            profile: .wh1000xm5,
            state: HeadsetState()
        )
        if case .error = minRes {} else { Issue.record("Expected .error for Int.min band gain") }
    }

    // MARK: - Round 7 Proving Tests (A6-S2-01..10, N6-S2-01)

    @Test("Nested narrowing/malformed 0x51 during outer valid 0x51 auto-ACK cannot be overwritten; nested opposing E9 fails DSEE confirmation (A6-S2-01)")
    func nestedRevokingCapabilityAndOpposingDSEECannotBeOverwritten() async throws {
        let validCap: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]
        let nestedCases: [[UInt8]] = [
            [0x51, 0x04, 10, 13, 1, 0x00, 0], // narrowing removing 0x30
            [0x51, 0xFF, 10, 13, 1, 0x30, 0], // malformed revoking all EQ
        ]

        // 1. Nested 0x51 arriving synchronously during outer valid 0x51's auto-ACK MUST win permanently!
        for nestedCap in nestedCases {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var injected = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                if !injected, let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x01 {
                    injected = true
                    engine?.received(testRawFrame(dataType: 0x0C, sequence: 1, body: nestedCap))
                }
                return 0
            }

            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: validCap))
            #expect(injected)

            // Fresh selectPreset(0x30) AFTER both callbacks unwound MUST fail with ZERO EQ submissions!
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await engine.selectPreset(0x30)
            }
            let eqSetters = adapter.submitted.compactMap { testDecodeOutgoingBody($0.bytesCopy) }.filter { $0.body.first == 0x58 }
            #expect(eqSetters.isEmpty)
        }

        // 2. Nested opposing 0xE9 01 00 arriving synchronously during 0xE7 01 01 confirm's auto-ACK MUST fail DSEE confirm!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var sawConfirmRead = false
            var injectedOpposing = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C {
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    if dec.body.first == 0xE8 {
                        Task { @MainActor in engine?.received(ack) }
                    } else if dec.body == DSEE.query {
                        sawConfirmRead = true
                        let rep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
                        Task { @MainActor in engine?.received(ack + rep) }
                    }
                } else if dec.dataType == 0x01 && sawConfirmRead && !injectedOpposing {
                    // Synchronous nested opposing E9 01 00 during E7 01 01's auto-ACK!
                    injectedOpposing = true
                    engine?.received(testRawFrame(dataType: 0x0C, sequence: 1, body: [0xE9, 0x01, 0x00]))
                }
                return 0
            }

            await #expect(throws: HeadsetError.notConfirmed) {
                try await engine.setDSEE(true)
            }
            #expect(injectedOpposing)
            #expect(engine.state.dsee == false)
        }
    }

    @Test("Stale ACK + E7 reply injected during preceding notification auto-ACK CANNOT satisfy unsubmitted confirmation read; legitimate inline reply still succeeds (A6-S2-02)")
    func staleConfirmDuringPrecedingAutoAckCannotCompleteUnsubmittedRead() async throws {
        // 1. Stale ACK + E7 01 01 during preceding notification's auto-ACK MUST NOT satisfy unsubmitted confirm read!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var injectedStale = false
            var confirmReadSubmitted = false
            var setter2Submitted = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x01] {
                    // Respond with a notification (requiring auto-ACK) + setter ACK in ONE batch!
                    let notif = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x25, 0x00, 88, 0])
                    let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    Task { @MainActor in engine?.received(notif + setterAck) }
                } else if dec.dataType == 0x01 && !injectedStale {
                    // During the notification's auto-ACK (BEFORE confirm read reaches writeAsync!),
                    // synchronously inject stale seq-0 ACK + matching E7 01 01!
                    injectedStale = true
                    let staleAck = testRawFrame(dataType: 0x01, sequence: 0, body: [])
                    let staleReply = testRawFrame(dataType: 0x0C, sequence: 1, body: [0xE7, 0x01, 0x01])
                    engine?.received(staleAck + staleReply)
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    // Withhold ALL responses to the actual confirmation read!
                    confirmReadSubmitted = true
                } else if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x00] {
                    setter2Submitted = true
                }
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.setDSEE(true) }
            let tx2 = Task { @MainActor in try await engine.setDSEE(false) }
            for _ in 0..<40 where !confirmReadSubmitted { try await Task.sleep(for: .milliseconds(5)) }
            #expect(injectedStale)
            #expect(confirmReadSubmitted)
            // Wait briefly to prove tx1 did NOT complete from the stale pre-submission reply and tx2 did NOT advance!
            try await Task.sleep(for: .milliseconds(30))
            #expect(!setter2Submitted)

            // Disconnect/timeout cleanly and confirm NEITHER transaction succeeded!
            engine.finish(.timedOut, allowDetach: true)
            await #expect(throws: HeadsetError.self) { try await tx1.value }
            await #expect(throws: HeadsetError.self) { try await tx2.value }
            #expect(!setter2Submitted)
        }

        // 2. Legitimate synchronous inline response arriving INSIDE writeAsync(confirmRead) MUST still succeed!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0xE8 {
                    engine?.received(ack) // synchronous inline ACK
                } else if dec.body == DSEE.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep) // synchronous inline ACK + reply
                }
                return 0
            }

            try await engine.setDSEE(true)
            #expect(engine.state.dsee == true)
        }
    }

    @Test("CLI preset resolver matches signed hex & canonical Unicode parity and guarantees pairwise-disjoint bridge slices (A6-S2-06, A6-S2-07)")
    func cliSignedHexCanonicalUnicodeAndDisjointBridgeSlices() throws {
        let cap = EqualizerCapability(
            bandCount: 10, levelSteps: 13,
            presets: [
                EqualizerPreset(code: 0x00, name: "Off"),
                EqualizerPreset(code: 0x30, name: "Café"),
                EqualizerPreset(code: 0x31, name: "E\u{0301}Q"), // decomposed NFD
                EqualizerPreset(code: 0x32, name: "Ångström"),
                EqualizerPreset(code: 0x33, name: "J\u{030C}azz"), // uppercase J + combining caron
                EqualizerPreset(code: 0x20, name: "A\u{030A}rt"), // decomposed A + ring above
                EqualizerPreset(code: 0xA1, name: "\u{01F0}am"), // precomposed ǰ
            ]
        )

        // Signed representable hex & invalid negative parity with Swift UInt8(digits, radix: 16)
        #expect(CLICommandGuard.resolvePreset("+30", capability: cap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("0x+30", capability: cap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("-0", capability: cap) == 0x00)
        #expect(CLICommandGuard.resolvePreset("0x-00", capability: cap) == 0x00)
        #expect(CLICommandGuard.resolvePreset("-1", capability: cap) == nil)
        #expect(CLICommandGuard.resolvePreset("-30", capability: cap) == nil)
        #expect(CLICommandGuard.resolvePreset("+0x30", capability: cap) == nil)
        #expect(CLICommandGuard.resolvePreset("0x+", capability: cap) == nil)

        // Composed NFC vs decomposed NFD Unicode parity in both directions, including ring-above & caron (A6-S2-06, A7-S2-10)
        #expect(CLICommandGuard.resolvePreset("Cafe\u{0301}", capability: cap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("CAFE\u{0301}", capability: cap) == 0x30)
        #expect(CLICommandGuard.resolvePreset("ÉQ", capability: cap) == 0x31)
        #expect(CLICommandGuard.resolvePreset("éq", capability: cap) == 0x31)
        #expect(CLICommandGuard.resolvePreset("A\u{030A}ngstro\u{0308}m", capability: cap) == 0x32)
        #expect(CLICommandGuard.resolvePreset("a\u{030A}ngstro\u{0308}m", capability: cap) == 0x32)
        #expect(CLICommandGuard.resolvePreset("Årt", capability: cap) == 0x20)
        #expect(CLICommandGuard.resolvePreset("årt", capability: cap) == 0x20)
        #expect(CLICommandGuard.resolvePreset("\u{01F0}azz", capability: cap) == 0x33)
        #expect(CLICommandGuard.resolvePreset("j\u{030C}azz", capability: cap) == 0x33)
        #expect(CLICommandGuard.resolvePreset("J\u{030C}am", capability: cap) == 0xA1)
        #expect(CLICommandGuard.resolvePreset("j\u{030C}am", capability: cap) == 0xA1)

        // Raw Blood ABI resolver directly matches ring-above and caron in both directions using length-prefixed names (A12-S2-03)
        func packNames(_ names: [String]) -> [UInt8] {
            var out: [UInt8] = []
            for s in names {
                let bytes = Array(s.utf8)
                out.append(UInt8((bytes.count >> 8) & 0xFF))
                out.append(UInt8(bytes.count & 0xFF))
                out.append(contentsOf: bytes)
            }
            return out
        }
        #expect(try CLICommandGuard.bloodResolvePreset(Array("A\u{030A}".utf8), [0x32], packNames(["Å"])) == 0x32)
        #expect(try CLICommandGuard.bloodResolvePreset(Array("Å".utf8), [0x32], packNames(["A\u{030A}"])) == 0x32)
        #expect(try CLICommandGuard.bloodResolvePreset(Array("J\u{030C}".utf8), [0x33], packNames(["\u{01F0}"])) == 0x33)
        #expect(try CLICommandGuard.bloodResolvePreset(Array("\u{01F0}".utf8), [0x33], packNames(["J\u{030C}"])) == 0x33)

        // Public bloodResolvePreset with shared non-empty Swift CoW array AND empty arrays guarantees disjoint pointers
        let sharedHex: [UInt8] = [0x33, 0x30] // ASCII "30" == hex 0x30, also contains code 0x30
        let rSharedHex = try CLICommandGuard.bloodResolvePreset(sharedHex, sharedHex, packNames(["", ""]))
        #expect(rSharedHex == 0x30)
        let rSharedAllThree = try CLICommandGuard.bloodResolvePreset(sharedHex, sharedHex, sharedHex)
        #expect(rSharedAllThree == -1) // malformed length-prefixed table fails closed without aliasing trap
        let rEmpty = try CLICommandGuard.bloodResolvePreset([], [], [])
        #expect(rEmpty == -1)
    }

    @Test("Intervening EQ revocation followed by regrant cancels queued setter in same batch and reentrant auto-ACK (A7-S2-01)")
    func interveningEQRevocationThenRegrantCancelsQueuedSetter() async throws {
        // Test both malformed-then-regrant AND narrowing-then-regrant in same batch, plus reentrant regrant
        for mode in ["malformed_same_batch", "narrowing_same_batch", "reentrant_auto_ack_regrant"] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let fullCapBody: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]
            let narrowedCapBody: [UInt8] = [0x51, 0x04, 10, 13, 1, 0x00, 0]
            let malformedCapBody: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x30, 0, 0x10, 0] // invalid preset 0x10 for XM6

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullCapBody)); rxSeq = 1 - rxSeq
            #expect(engine.verifiedLiveEqualizerCapability != nil)

            var batteryReqSeq: UInt8?
            var eqSetterSubmissions = 0
            var eqConfirmSubmissions = 0
            var phase = "first_queued"
            var injectedReentrantRegrant = false

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == Battery.query {
                    batteryReqSeq = dec.seq
                } else if dec.dataType == 0x01 && mode == "reentrant_auto_ack_regrant" && !injectedReentrantRegrant && batteryReqSeq != nil {
                    // Synchronous reentrant valid 0x51 regrant arriving during Battery reply's auto-ACK!
                    injectedReentrantRegrant = true
                    let regrant = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullCapBody); rxSeq = 1 - rxSeq
                    engine?.received(regrant)
                } else if dec.dataType == 0x0C && dec.body.first == 0x58 {
                    if phase == "first_queued" {
                        eqSetterSubmissions += 1
                    } else {
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        engine?.received(ack)
                    }
                } else if dec.dataType == 0x0C && dec.body == Equalizer.query {
                    if phase == "first_queued" {
                        eqConfirmSubmissions += 1
                    } else {
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        let eqRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x00, 0x30, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]); rxSeq = 1 - rxSeq
                        engine?.received(ack + eqRep)
                    }
                }
                return 0
            }

            let batTask = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            for _ in 0..<40 where batteryReqSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let bSeq = try #require(batteryReqSeq)

            let eqTask = Task { @MainActor in try await engine.selectPreset(0x30) }
            for _ in 0..<40 where engine.conversation.pendingCount < 3 { try await Task.sleep(for: .milliseconds(2)) }
            #expect(engine.conversation.pendingCount == 3)

            let batAck = testRawFrame(dataType: 0x01, sequence: 1 - bSeq, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 80, 0]); rxSeq = 1 - rxSeq
            let revoking: [UInt8]
            switch mode {
            case "malformed_same_batch":
                let rev = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: malformedCapBody); rxSeq = 1 - rxSeq
                let regrant = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullCapBody); rxSeq = 1 - rxSeq
                revoking = rev + regrant
            case "narrowing_same_batch":
                let rev = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: narrowedCapBody); rxSeq = 1 - rxSeq
                let regrant = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullCapBody); rxSeq = 1 - rxSeq
                revoking = rev + regrant
            default:
                let rev = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: malformedCapBody); rxSeq = 1 - rxSeq
                revoking = rev
            }

            engine.received(batAck + batRep + revoking)
            _ = try await batTask.value
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await eqTask.value
            }
            #expect(eqSetterSubmissions == 0)
            #expect(eqConfirmSubmissions == 0)
            #expect(engine.conversation.pendingCount == 0)
            #expect(engine.verifiedLiveEqualizerCapability?.presets.contains(where: { $0.code == 0x30 }) == true)

            // A brand-new EQ request AFTER the regrant is authorized and succeeds cleanly!
            phase = "fresh_after_regrant"
            try await engine.selectPreset(0x30)
            #expect(engine.state.equalizer?.preset == 0x30)
        }
    }

    @Test("Incomplete or corrupt buffered frame refuses pending setters before and after frame completion while preserving reads and ACKs (A7-S2-02)")
    func incompleteOrCorruptFrameRefusesPendingSetters() async throws {
        // 1. Split corrupt escape (`3E 3D 2F`, later terminated by `3C`)
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            var batSeq: UInt8?
            var dseeSetters = 0
            var dseeConfirmReads = 0
            var ackCount = 0
            var codecReplied = false

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x01 {
                    ackCount += 1
                } else if dec.dataType == 0x0C && dec.body == Battery.query {
                    batSeq = dec.seq
                } else if dec.dataType == 0x0C && dec.body.first == 0xE8 {
                    dseeSetters += 1
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    dseeConfirmReads += 1
                } else if dec.dataType == 0x0C && dec.body == Codec.query {
                    codecReplied = true
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x13, 0x02, 0x02]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }

            let batTask = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            for _ in 0..<40 where batSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let bSeq = try #require(batSeq)

            let dseeTask = Task { @MainActor in try await engine.setDSEE(true) }
            for _ in 0..<40 where engine.conversation.pendingCount < 3 { try await Task.sleep(for: .milliseconds(2)) }

            let batAck = testRawFrame(dataType: 0x01, sequence: 1 - bSeq, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 82, 0]); rxSeq = 1 - rxSeq
            // Trailing incomplete corrupt escape (`3E 3D 2F`) sets `currentFrameCorrupt == true` before `3C`
            engine.received(batAck + batRep + [0x3E, 0x3D, 0x2F])
            _ = try await batTask.value
            await #expect(throws: HeadsetError.notConfirmed) { try await dseeTask.value }
            #expect(dseeSetters == 0)
            #expect(dseeConfirmReads == 0)
            #expect(ackCount >= 1)

            // Completing the invalidating frame still emits ZERO setters, and ordinary reads still work!
            engine.received([0x3C])
            #expect(dseeSetters == 0)
            #expect(dseeConfirmReads == 0)
            #expect(engine.conversation.pendingCount == 0)
            _ = try await engine.performRead(.read(Codec.query))
            #expect(codecReplied)
        }

        // 2. Split revoking capability (`3E ...` first half, then second half completing narrowed `0x51`)
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]))
            rxSeq = 1 - rxSeq

            var batSeq: UInt8?
            var eqSetters = 0
            var eqConfirmReads = 0
            var codecReplied = false

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == Battery.query {
                    batSeq = dec.seq
                } else if dec.dataType == 0x0C && dec.body.first == 0x58 {
                    eqSetters += 1
                } else if dec.dataType == 0x0C && dec.body == Equalizer.query {
                    eqConfirmReads += 1
                } else if dec.dataType == 0x0C && dec.body == Codec.query {
                    codecReplied = true
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x13, 0x02, 0x02]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }

            let batTask = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            for _ in 0..<40 where batSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let bSeq = try #require(batSeq)

            let eqTask = Task { @MainActor in try await engine.selectPreset(0x30) }
            for _ in 0..<40 where engine.conversation.pendingCount < 3 { try await Task.sleep(for: .milliseconds(2)) }

            let batAck = testRawFrame(dataType: 0x01, sequence: 1 - bSeq, body: [])
            let batRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 82, 0]); rxSeq = 1 - rxSeq
            let revCapFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x51, 0x04, 10, 13, 1, 0x00, 0]); rxSeq = 1 - rxSeq
            let splitAt = revCapFrame.count / 2

            // Deliver Battery ACK + reply + FIRST HALF of revoking 0x51
            engine.received(batAck + batRep + Array(revCapFrame.prefix(splitAt)))
            _ = try await batTask.value
            await #expect(throws: HeadsetError.notConfirmed) { try await eqTask.value }
            #expect(eqSetters == 0)
            #expect(eqConfirmReads == 0)

            // Deliver SECOND HALF of revoking 0x51 -> still ZERO setters, capability narrowed, ordinary reads work!
            engine.received(Array(revCapFrame.dropFirst(splitAt)))
            #expect(eqSetters == 0)
            #expect(eqConfirmReads == 0)
            #expect(engine.conversation.pendingCount == 0)
            #expect(engine.verifiedLiveEqualizerCapability?.presets.map(\.code) == [0x00])
            _ = try await engine.performRead(.read(Codec.query))
            #expect(codecReplied)
        }
    }

    @Test("Pump-time capability refusal cancels paired confirmation read atomically and keeps session healthy (A7-S2-03)")
    func pumpTimeRefusalCancelsPairedConfirmationReadAtomically() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]))
        rxSeq = 1 - rxSeq

        var eqSetters = 0
        var eqConfirmReads = 0
        var batSeq: UInt8?
        var dseeReplied = false

        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            if dec.body == Battery.query {
                batSeq = dec.seq
            } else if dec.body.first == 0x58 {
                eqSetters += 1
            } else if dec.body == Equalizer.query {
                eqConfirmReads += 1
            } else if dec.body == [0xE8, 0x01, 0x01] {
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                engine?.received(ack)
            } else if dec.body == DSEE.query {
                dseeReplied = true
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01]); rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
            }
            return 0
        }

        // Queue EQ setter + confirm read behind Battery, then revoke capability via a narrowing 0x51
        let batTask = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
        for _ in 0..<40 where batSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
        let bSeq = try #require(batSeq)

        let eqTask = Task { @MainActor in try await engine.selectPreset(0x30) }
        for _ in 0..<40 where engine.conversation.pendingCount < 3 { try await Task.sleep(for: .milliseconds(2)) }

        let batAck = testRawFrame(dataType: 0x01, sequence: 1 - bSeq, body: [])
        let batRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 75, 0]); rxSeq = 1 - rxSeq
        let narrow = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x51, 0x04, 10, 13, 1, 0x00, 0]); rxSeq = 1 - rxSeq
        engine.received(batAck + batRep + narrow)

        _ = try await batTask.value
        await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) { try await eqTask.value }
        #expect(eqSetters == 0)
        #expect(eqConfirmReads == 0)
        #expect(engine.conversation.pendingCount == 0)
        #expect(engine.control.idle())

        // Also directly test Conversation pump-time refusal cancelling paired confirm read atomically
        var conv = Conversation(profile: .wh1000xm6, requireLiveEQCapability: true, manualPump: true)
        conv.liveEqualizerCapability = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x00), EqualizerPreset(code: 0x30)])
        let tx = try conv.enqueueTransaction(write: .write(Equalizer.selectPreset(0x30)), confirm: .read(Equalizer.query), now: 0).get()
        #expect(conv.pendingCount == 2)
        conv.liveEqualizerCapability = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x00)])
        let pumped = conv.pumpNextTracked(now: 1)
        #expect(pumped.allSatisfy { if case .write = $0.event { false } else { true } })
        #expect(pumped.contains { if case .finished(tx.writeID, .failure(.refused)) = $0.event { true } else { false } })
        #expect(pumped.contains { if case .finished(tx.readID, .failure(.refused)) = $0.event { true } else { false } })
        #expect(conv.pendingCount == 0)

        // Independent subsequent operation succeeds cleanly on the same healthy SessionEngine!
        try await engine.setDSEE(true)
        #expect(dseeReplied)
        #expect(engine.state.dsee == true)
    }

    @Test("Failed performBatch leaves ZERO stranded requests or partial submissions for first, middle, and last failures (A7-S2-04)")
    func failedBatchLeavesZeroStrandedRequests() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        var writeCount = 0
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            writeCount += 1
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C, dec.body == Battery.query else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 91, 0]); rxSeq = 1 - rxSeq
            engine?.received(ack + rep)
            return 0
        }

        let invalidRead = Request.read([0x99, 0x00])
        let batches: [[Request]] = [
            [invalidRead, .read(Battery.query), .read(Codec.query)],
            [.read(Battery.query), invalidRead, .read(Codec.query)],
            [.read(Battery.query), .read(Codec.query), invalidRead],
        ]
        for batch in batches {
            await #expect(throws: HeadsetError.refused(.opcodeNotAllowed(0x99))) {
                try await engine.performBatch(batch)
            }
            #expect(writeCount == 0)
            #expect(engine.conversation.pendingCount == 0)
            #expect(engine.control.idle())
        }

        // Subsequent valid read succeeds cleanly with zero stranded requests ahead of it
        let reply = try await engine.performRead(.read(Battery.query))
        #expect(reply?.body == [0x23, 0x00, 91, 0])
        #expect(engine.conversation.pendingCount == 0)
    }

    @Test("Early deadline timer callback resynchronizes and closes unanswered request on second fire (A7-S2-05)")
    func earlyDeadlineCallbackResynchronizesAndTimesOut() async throws {
        var fakeNow: Double = 100.0
        let adapter = InertAdapter()
        let engine = SessionEngine(
            profile: .wh1000xm6,
            logFrames: false,
            clock: { fakeNow }
        )
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        adapter.onWriteAsync = { [weak engine] _, _, refcon in
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            return 0 // never reply
        }

        let driver = try #require(engine.deadlineDriver)
        let readTask = Task { @MainActor in
            try await engine.performRead(.read(Battery.query, timeout: 0.04))
        }
        for _ in 0..<40 where engine.conversation.pendingCount == 0 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!driver.isParked)

        // Wait for the REAL RunLoop timer to fire while `fakeNow` is still 10ms BEFORE the deadline (100.03 < 100.04)
        fakeNow = 100.03
        for _ in 0..<80 where driver.fireCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(driver.fireCount >= 1)
        #expect(!engine.closed)
        // Must NOT remain permanently parked after an early fire!
        #expect(!driver.isParked)

        // Now advance clock past deadline (100.05 > 100.04) and confirm the next fire closes the unanswered request!
        let firesBeforeAdvance = driver.fireCount
        fakeNow = 100.05
        for _ in 0..<80 where !engine.closed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(driver.fireCount > firesBeforeAdvance)
        #expect(engine.closed)
        await #expect(throws: HeadsetError.timedOut) { try await readTask.value }
    }

    @Test("Pre-detach channel close combined with late completion before main close releases lock exactly once (A7-S2-06)")
    func preDetachCloseWithEarlyLateCompletionReleasesLockOnce() async throws {
        let fake = FakeStableChannel()
        let relay = fake.relay
        let pool = PendingChannelWrites(maxInFlight: 2)
        let tok = try pool.submit([0x3E, 0x01, 0x3C]) { _, _, _ in 0 }
        #expect(StableChannelRelay.activeRelayCount == 1)

        // 1. Channel closes while still attached (latches channelClosed = true without releasing lock yet)
        #expect(relay.handleChannelClosedOnMain() == false)
        #expect(fake.lockReleaseCount == 0)

        // 2. Owner detaches off-main with 1 outstanding token BEFORE finishDetachedCloseOnMain() executes
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                let orphaned = pool.detachUncompletedForDeinit()
                relay.beginDetachedDrain(uncompletedTokens: orphaned, scheduleMainClose: false)
                cont.resume()
            }
        }
        #expect(PendingChannelWrites.retainedOrphanCount == 1)

        // 3. Final write completion arrives on main BEFORE scheduled finishDetachedCloseOnMain() runs!
        let (handled, released) = relay.handleWriteComplete(token: tok)
        #expect(handled && released)
        #expect(fake.lockReleaseCount == 1)
        #expect(fake.clearDelegateCount == 1)
        #expect(StableChannelRelay.activeRelayCount == 0)
        #expect(PendingChannelWrites.retainedOrphanCount == 0)

        // 4. Subsequent finishDetachedCloseOnMain() is an idempotent no-op (still exactly 1 lock release!)
        relay.finishDetachedCloseOnMain()
        #expect(fake.lockReleaseCount == 1)
        #expect(fake.clearDelegateCount == 1)
    }

    @Test("Single-use WriteAuthorization enforces operation identity across direct guard and inert transport replays (A7-S2-08)")
    func singleUseWriteAuthorizationBlocksReplay() async throws {
        let dseeOnBody = DSEE.command(enabled: true)
        let framed = try PacketEncoder.command(dseeOnBody, sequence: 0, profile: .wh1000xm6)

        // 1. Direct OutgoingFrameGuard boundary rejects copied WriteAuthorization replay
        let directAuth = WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))
        var copy1: WriteAuthorization? = directAuth
        var copy2: WriteAuthorization? = directAuth
        try OutgoingFrameGuard.validateAndConsume(
            framedBytes: framed, profile: .wh1000xm6, expectedKind: .setter, authorization: &copy1
        )
        #expect(copy1 == nil)
        #expect(throws: OutgoingFrameRejection.authorizationAlreadyConsumed(directAuth.operationID)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: framed, profile: .wh1000xm6, expectedKind: .setter, authorization: &copy2
            )
        }

        // 2. Production inert SessionEngine transport submits EXACTLY ONE setter when same authorization is passed twice
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var submittedSetters = 0
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C, dec.body.first == 0xE8 else { return 0 }
            submittedSetters += 1
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            engine?.received(ack)
            return 0
        }

        let sharedAuth = WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))
        var firstResult: Result<Packet?, Error>?
        var secondResult: Result<Packet?, Error>?
        engine.enqueue(.write(dseeOnBody), writeAuth: sharedAuth) { firstResult = $0 }
        engine.enqueue(.write(dseeOnBody), writeAuth: sharedAuth) { secondResult = $0 }

        #expect(submittedSetters == 1)
        if case .success = firstResult {} else { Issue.record("Expected first authorized submission to succeed") }
        if case .failure = secondResult {} else { Issue.record("Expected duplicate authorization replay to fail") }
    }

    @Test("EQ revocation followed by regrant during setterWaiters or ULT 56 03 preflight blocks original edit while fresh request succeeds (A8-S2-01)")
    func eqRevocationDuringSetterWaitersAndULTPreflightBlocksOriginalEdit() async throws {
        // 1. XM6 preset edit waiting in `setterWaiters` behind active DSEE transaction while narrowing/malformed 0x51 + regrant arrive
        for revBody in [[0x51, 0x04, 10, 13, 1, 0x00, 0] as [UInt8], [0x51, 0x04, 10, 13, 2, 0x30, 0, 0x10, 0] as [UInt8]] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let fullCap: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]
            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullCap)); rxSeq = 1 - rxSeq

            var dseeConfirmSeq: UInt8?
            var eqSetters = 0
            var eqConfirms = 0
            var phase = "pending"

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == [0xE8, 0x01, 0x01] {
                    engine?.received(testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: []))
                } else if dec.body == DSEE.query {
                    dseeConfirmSeq = dec.seq
                } else if dec.body.first == 0x58 {
                    if phase == "pending" { eqSetters += 1 }
                    else { engine?.received(testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])) }
                } else if dec.body == Equalizer.query {
                    if phase == "pending" { eqConfirms += 1 }
                    else {
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x00, 0x30, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]); rxSeq = 1 - rxSeq
                        engine?.received(ack + rep)
                    }
                }
                return 0
            }

            let dseeTask = Task { @MainActor in try await engine.setDSEE(true) }
            for _ in 0..<40 where dseeConfirmSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let dSeq = try #require(dseeConfirmSeq)

            // Queue selectPreset(0x30) while DSEE owns activeSetter -> suspends in `setterWaiters` with NO WriteAuthorization yet!
            let pendingEqTask = Task { @MainActor in try await engine.selectPreset(0x30) }
            try await Task.sleep(for: .milliseconds(10))

            // Deliver revoking 0x51 + regranting 0x51 + DSEE confirmation reply
            let revFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: revBody); rxSeq = 1 - rxSeq
            let regrantFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullCap); rxSeq = 1 - rxSeq
            let dAck = testRawFrame(dataType: 0x01, sequence: 1 - dSeq, body: [])
            let dRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01]); rxSeq = 1 - rxSeq
            engine.received(revFrame + regrantFrame + dAck + dRep)

            try await dseeTask.value
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) { try await pendingEqTask.value }
            #expect(eqSetters == 0)
            #expect(eqConfirms == 0)
            #expect(engine.conversation.pendingCount == 0)

            // A genuinely new request after regrant succeeds cleanly!
            phase = "fresh"
            try await engine.selectPreset(0x30)
            #expect(engine.state.equalizer?.preset == 0x30)
        }

        // 2. ULT WEAR edit awaiting its `56 03` preflight reply while narrowing/malformed 0x51 + regrant arrive
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let fullUltCap: [UInt8] = [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0x10, 0]
            let narrowUltCap: [UInt8] = [0x51, 0x03, 6, 21, 10, 1, 0x00, 0]
            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullUltCap)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var eqSetters = 0
            var eqConfirmReads = 0
            var phase = "pending"

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    if phase == "pending" {
                        if preflightSeq == nil { preflightSeq = dec.seq } else { eqConfirmReads += 1 }
                    } else {
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        let presetCode: UInt8 = eqSetters > 0 ? 0x10 : 0x00
                        let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x03, presetCode, 1, 6, 10, 10, 10, 10, 10, 10]); rxSeq = 1 - rxSeq
                        engine?.received(ack + rep)
                    }
                } else if dec.body.first == 0x58 {
                    eqSetters += 1
                    if phase == "fresh" {
                        engine?.received(testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: []))
                    }
                }
                return 0
            }

            let ultTask = Task { @MainActor in try await engine.selectPreset(0x10) }
            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let pSeq = try #require(preflightSeq)

            // Narrowing 0x51 + regranting 0x51 arrive during `56 03` preflight!
            let narrowFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: narrowUltCap); rxSeq = 1 - rxSeq
            let regrantFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fullUltCap); rxSeq = 1 - rxSeq
            let pAck = testRawFrame(dataType: 0x01, sequence: 1 - pSeq, body: [])
            let pRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]); rxSeq = 1 - rxSeq
            engine.received(narrowFrame + regrantFrame + pAck + pRep)

            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) { try await ultTask.value }
            #expect(eqSetters == 0)
            #expect(eqConfirmReads == 0)
            #expect(engine.conversation.pendingCount == 0)

            // Fresh post-regrant ULT preset edit succeeds cleanly!
            phase = "fresh"
            try await engine.selectPreset(0x10)
            #expect(eqSetters == 1)
            #expect(engine.state.equalizer?.preset == 0x10)
        }
    }

    @Test("CLI noise inheritance refuses truncated, malformed, trapped, and stale noise metadata with zero inferred setters while preserving explicit levels (A8-S2-02)")
    func cliNoiseInheritanceRequiresVerifiedLiveRawNoise() async throws {
        // 1. Truncated 7-byte XM6 `67 19 01 01 00 00 0F` through refresh + CLI planning -> ZERO inferred level-10 setters!
        let badPayloads: [(name: String, body: [UInt8])] = [
            ("truncated_7byte_xm6", [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0F]),
            ("malformed_off_ambient", [0x67, 0x19, 0x01, 0x00, 0x01, 0x00, 0x0F, 0x00, 0x00]),
            ("raw_zero_level", [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00]),
        ]
        for tc in badPayloads {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            var setterWrites = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body.first == 0x68 { setterWrites += 1 }
                if dec.body == NoiseControl.query {
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: tc.body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }

            _ = try await engine.performRead(.read(NoiseControl.query))
            #expect(!engine.hasVerifiedLiveNoise, "Expected unverified noise for \(tc.name)")
            #expect(engine.latestRawNoiseBody == nil)

            for inheritAction in [
                CLIAction.noise(.ambient, level: nil, voice: false),
                CLIAction.noise(.noiseCancelling, level: nil, voice: false),
                CLIAction.noise(.off, level: nil, voice: false),
            ] {
                let plan = CLICommandGuard.planExecution(
                    action: inheritAction,
                    profile: .wh1000xm6,
                    state: engine.state,
                    hasVerifiedRawNoise: engine.hasVerifiedLiveNoise,
                    rawNoiseBody: engine.latestRawNoiseBody
                )
                if case .error = plan {} else { Issue.record("Expected error for \(tc.name) inheriting \(inheritAction), got \(plan)") }
            }
            #expect(setterWrites == 0)

            // Explicit level (`muffle noise ambient 15`) is intentionally preserved!
            let explicitPlan = CLICommandGuard.planExecution(
                action: .noise(.ambient, level: 15, voice: true),
                profile: .wh1000xm6,
                state: engine.state,
                hasVerifiedRawNoise: engine.hasVerifiedLiveNoise,
                rawNoiseBody: engine.latestRawNoiseBody
            )
            #expect(explicitPlan == .setNoise(NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 15)))
        }

        // 2. Stale/mismatched state (state.noise present without verified live raw report) AND trapped planner -> refused!
        var staleState = HeadsetState()
        staleState.noise = NoiseControl(mode: .noiseCancelling, focusOnVoice: false, ambientLevel: 15)
        if case .error = CLICommandGuard.planExecution(
            action: .noise(.ambient, level: nil, voice: false),
            profile: .wh1000xm6,
            state: staleState,
            hasVerifiedRawNoise: false,
            rawNoiseBody: nil
        ) {} else { Issue.record("Expected refusal on stale unverified noise") }

        // 3. Valid 9-byte XM6 refresh (`67 19 01 01 00 00 0F 00 00`) -> inherits exact level 15 and submits exact setter!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            var writtenNoiseBody: [UInt8]?
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    let body: [UInt8] = writtenNoiseBody == nil
                        ? [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x00, 0x00]
                        : [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00]
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                } else if dec.body.first == 0x68 {
                    writtenNoiseBody = dec.body
                    engine?.received(ack)
                }
                return 0
            }

            _ = try await engine.performRead(.read(NoiseControl.query))
            #expect(engine.hasVerifiedLiveNoise)
            let plan = CLICommandGuard.planExecution(
                action: .noise(.ambient, level: nil, voice: false),
                profile: .wh1000xm6,
                state: engine.state,
                hasVerifiedRawNoise: engine.hasVerifiedLiveNoise,
                rawNoiseBody: engine.latestRawNoiseBody
            )
            guard case .setNoise(let target) = plan else {
                Issue.record("Expected valid inherited noise plan, got \(plan)")
                return
            }
            #expect(target == NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15))
            try await engine.setNoise(target)
            #expect(writtenNoiseBody == [0x68, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00])
        }
    }

    @Test("Mid-batch pump/encoding failure cancels trailing batch reads without submission and allows independent recovery (A8-S2-03)")
    func midBatchPumpFailureCancelsTrailingReadWithoutSubmission() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        var sentBodies: [[UInt8]] = []
        let failCodecEncode = OSAllocatedUnfairLock<Bool>(initialState: true)
        engine.setCommandEncoder { body, seq, prof throws(WireError) in
            if failCodecEncode.withLock({ $0 }) && body == Codec.query {
                throw .malformedCommand(0x12)
            }
            return try PacketEncoder.command(body, sequence: seq, profile: prof)
        }

        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
            sentBodies.append(dec.body)
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if dec.body == Battery.query {
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 88, 0]); rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
            } else if dec.body == DSEE.query {
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01]); rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
            }
            return 0
        }

        await #expect(throws: HeadsetError.refused(.malformedCommand(0x12))) {
            try await engine.performBatch([.read(Battery.query), .read(Codec.query), .read(DSEE.query)])
        }
        // Trailing DSEE.query MUST NOT have been promoted or submitted!
        #expect(sentBodies == [Battery.query])
        #expect(engine.conversation.pendingCount == 0)
        #expect(engine.control.idle())

        // Subsequent independent read succeeds cleanly!
        failCodecEncode.withLock { $0 = false }
        let reply = try await engine.performRead(.read(DSEE.query))
        #expect(reply?.body == [0xE7, 0x01, 0x01])
        #expect(engine.conversation.pendingCount == 0)
    }

    @Test("Owner teardown registers first after the engine transfers the pending write")
    func engineFirstTransferOwnerFirstRegistration() throws {
        let relayCount = StableChannelRelay.activeRelayCount
        let orphanCount = PendingChannelWrites.retainedOrphanCount
        let orphanBytes = PendingChannelWrites.retainedOrphanBytes
        let reservedCount = PendingChannelWrites.reservedTotalCount
        let reservedBytes = PendingChannelWrites.reservedTotalBytes
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        let pool = engine.pendingWrites
        let token = try pool.submit([0x3E, 0x01, 0x3C]) { ptr, len, refcon in
            adapter.writeAsync(ptr, length: len, refcon: refcon)
        }
        defer {
            adapter.tearDown(engine: engine)
            _ = PendingChannelWrites.completeDetached(token: token)
        }
        let refcon = try #require(adapter.submitted.first?.refcon)
        let relay = adapter.stableChannel.relay
        adapter.beforeRelayRegistration = { engineTokens in
            // The engine has already moved the slot. Replay the owner's teardown before
            // the engine can register its own snapshot with the same relay.
            #expect(engineTokens == [token])
            #expect(PendingChannelWrites.containsDetachedOrphan(token: token))
            let ownerTokens = pool.detachUncompletedForDeinit()
            #expect(ownerTokens == engineTokens)
            relay.beginDetachedDrain(uncompletedTokens: ownerTokens, channelAlreadyClosed: true)
        }
        engine.finish(.disconnected, allowDetach: true)
        engine.completeDrainedClose(confirmedTerminal: false)
        #expect(adapter.detachCount == 1)
        #expect(adapter.stableChannel.clearDelegateCount == 0)
        #expect(StableChannelRelay.activeRelayCount == relayCount + 1)
        #expect(adapter.deliverLateWriteCompletion(refcon: refcon))
        #expect(adapter.stableChannel.clearDelegateCount == 1)
        #expect(adapter.stableChannel.lockReleaseCount == 1)
        #expect(StableChannelRelay.activeRelayCount == relayCount)
        #expect(PendingChannelWrites.retainedOrphanCount == orphanCount)
        #expect(PendingChannelWrites.retainedOrphanBytes == orphanBytes)
        #expect(PendingChannelWrites.reservedTotalCount == reservedCount)
        #expect(PendingChannelWrites.reservedTotalBytes == reservedBytes)
    }

    @Test("A rejected write cannot keep a relay alive when teardown registers its tokens late")
    func synchronousRejectionBeforeRelayRegistration() throws {
        let relayCount = StableChannelRelay.activeRelayCount
        let reservedCount = PendingChannelWrites.reservedTotalCount
        let reservedBytes = PendingChannelWrites.reservedTotalBytes
        let orphanCount = PendingChannelWrites.retainedOrphanCount
        let channel = FakeStableChannel()
        let pool = PendingChannelWrites()
        var transferred: [UInt] = []
        #expect(throws: PendingChannelWrites.SubmitError.writeFailed(-1)) {
            _ = try pool.submit([0x3E, 0x01, 0x3C]) { _, _, _ in
                transferred = pool.detachUncompletedForDeinit()
                return -1
            }
        }
        // Resume owner teardown with the earlier snapshot. No completion will follow a rejected write.
        channel.relay.beginDetachedDrain(uncompletedTokens: transferred, channelAlreadyClosed: true)
        #expect(transferred.count == 1)
        #expect(channel.lockReleaseCount == 1)
        #expect(channel.clearDelegateCount == 1)
        #expect(StableChannelRelay.activeRelayCount == relayCount)
        #expect(PendingChannelWrites.reservedTotalCount == reservedCount)
        #expect(PendingChannelWrites.reservedTotalBytes == reservedBytes)
        #expect(PendingChannelWrites.retainedOrphanCount == orphanCount)
    }

    @Test("Reentrant close and detach followed by synchronous writeAsync error returns all counters and relay ownership to baseline without synthetic completion (A8-S2-04)")
    func reentrantCloseDetachWithSyncWriteRejectionReconcilesBaseline() async throws {
        // 1. Reentrant close + immediate detach inside `send` followed by non-zero synchronous `IOReturn`
        do {
            let fake = FakeStableChannel()
            let relay = fake.relay
            let pool = PendingChannelWrites(maxInFlight: 2)
            #expect(StableChannelRelay.activeRelayCount == 1)

            #expect(throws: PendingChannelWrites.SubmitError.writeFailed(-536_870_195)) {
                _ = try pool.submit([0x3E, 0x01, 0x3C]) { _, _, _ in
                    // Reentrantly close and detach while `submit` is on the stack!
                    let orphaned = pool.detachUncompletedForSafeLifetime()
                    relay.beginDetachedDrain(uncompletedTokens: orphaned, channelAlreadyClosed: true)
                    // Synchronous failure: IOBluetooth guarantees NO `rfcommChannelWriteComplete` will fire.
                    return -536_870_195 // kIOReturnNotOpen
                }
            }
            // Zero synthetic completion delivered; ALL counters and relay ownership MUST return to baseline!
            #expect(PendingChannelWrites.retainedOrphanCount == 0)
            #expect(PendingChannelWrites.reservedTotalCount == 0)
            #expect(PendingChannelWrites.reservedTotalBytes == 0)
            #expect(StableChannelRelay.activeRelayCount == 0)
            #expect(fake.lockReleaseCount == 1)
            #expect(fake.clearDelegateCount == 1)
        }

        // 2. Through production SessionEngine: reentrant `channelDidClose()` inside `writeAsync` + synchronous failure
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)

            var drained = false
            engine.onDrainedClose = { drained = true }
            adapter.onWriteAsync = { [weak engine] _, _, _ in
                engine?.channelDidClose() // triggers finish -> waitingForWriteDrain while writeAsync is active
                return -536_870_195       // synchronous failure: no completion will ever arrive!
            }

            await #expect(throws: HeadsetError.disconnected) {
                try await engine.performRead(.read(Battery.query))
            }
            #expect(drained)
            #expect(engine.pendingWrites.inFlightCount == 0)
            #expect(PendingChannelWrites.retainedOrphanCount == 0)
            #expect(PendingChannelWrites.reservedTotalCount == 0)
            #expect(PendingChannelWrites.reservedTotalBytes == 0)
        }
    }

    @Test("Blood handshake progression stepper and CLI exit-code classifier enforce parity and reject faults (A8-S2-08)")
    func bloodHandshakeProgressionAndCLIExitCodes() async throws {
        // 1. Valid XM6 handshake via production Blood handshake stepper
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .discovery, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Handshake.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x01, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                } else if dec.body == ModelName.query {
                    let body = [UInt8]([0x05, 0x01, 10]) + Array("WH-1000XM6".utf8)
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }
            try await engine.identify()
            #expect(engine.profile == .wh1000xm6)
        }

        // 2. Unsupported model (`WH-1000XM4`) fails with .notSupported; corrupted stepper returning wrong profile fails closed!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .discovery, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Handshake.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x01, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                } else if dec.body == ModelName.query {
                    let body = [UInt8]([0x05, 0x01, 10]) + Array("WH-1000XM4".utf8)
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }
            await #expect(throws: HeadsetError.notSupported("WH-1000XM4")) { try await engine.identify() }
            #expect(engine.profile == .discovery)
        }

        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .discovery, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            // Corrupted handshake stepper tries to promote stage 2 WH-1000XM6 into ULT WEAR (4) -> rejected!
            engine.handshakeStepper = { stage, reply in
                if stage == 2 {
                    return (muffle_core_session_HandshakeStep(action: 2, next_stage: 3, profile_id: 4, query_len: 0, pad0: 0), [])
                }
                return try SessionEngine.bloodHandshakeStepper(stage, reply)
            }
            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Handshake.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x01, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                } else if dec.body == ModelName.query {
                    let body = [UInt8]([0x05, 0x01, 10]) + Array("WH-1000XM6".utf8)
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }
            await #expect(throws: HeadsetError.handshakeFailed) { try await engine.identify() }
            #expect(engine.profile == .discovery)
        }

        // 3. Blood CLI exit-code classifier parity & fail-closed fault check
        #expect(CLICommandGuard.exitCode(for: .ok) == 0)
        #expect(CLICommandGuard.exitCode(for: .help) == 0)
        #expect(CLICommandGuard.exitCode(for: .runtimeError) == 1)
        #expect(CLICommandGuard.exitCode(for: .refused) == 1)
        #expect(CLICommandGuard.exitCode(for: .usageError) == 2)
        // Corrupted classifier trying to turn `.refused` into exit 0 fails closed to 1!
        #expect(CLICommandGuard.exitCode(for: .refused, bloodClassifier: { _ in 0 }) == 1)
        #expect(CLICommandGuard.exitCode(for: .ok, bloodClassifier: { _ in 99 }) == 1)
    }

    @Test("Model coalescing queue captures EQ admission and rejects revoked-then-regranted edits while direct unsupported edits fail before setterWaiters (A9-S2-01)")
    func modelCoalescedEQRevocationAndDirectAdmissionGuard() async throws {
        // 1. Exact A9-S2-01 sequence through HeadsetModel + EngineBackedControl:
        //    advertise [0x30, 0x31] -> start 0x30 (withhold confirm) -> model.selectPreset(0x31) waits in
        //    pending[.equalizer] -> narrow to [0x30] -> regrant [0x30, 0x31] -> confirm 0x30 ->
        //    ZERO stale 0x31 setter or confirm read; fresh model.selectPreset(0x31) succeeds!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let bothCap: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x30, 0, 0x31, 0]
            let only30Cap: [UInt8] = [0x51, 0x04, 10, 13, 1, 0x30, 0]
            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bothCap)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x00, 0x00, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6])); rxSeq = 1 - rxSeq

            let control = EngineBackedControl(engine: engine)
            let model = HeadsetModel(opener: { control })
            model.connect()
            for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(2)) }
            #expect(model.isConnected)

            var phase = "first"
            var eqSettersSent: [UInt8] = []
            var eqConfirmsSent = 0
            var confirm30Seq: UInt8?

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body.first == 0x58, dec.body.count >= 3 {
                    eqSettersSent.append(dec.body[2])
                    engine?.received(testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: []))
                } else if dec.body == Equalizer.query {
                    eqConfirmsSent += 1
                    if phase == "first" {
                        confirm30Seq = dec.seq
                    } else {
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x00, 0x31, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]); rxSeq = 1 - rxSeq
                        engine?.received(ack + rep)
                    }
                }
                return 0
            }

            // Step 2: start 0x30 and withhold its confirmation
            model.selectPreset(0x30)
            for _ in 0..<40 where confirm30Seq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let seq30 = try #require(confirm30Seq)

            // Step 3: queue 0x31 through HeadsetModel (waits in `pending[.equalizer]` with captured admission token)
            model.selectPreset(0x31)

            // Step 4: narrow to [0x30], then regrant [0x30, 0x31]
            let narrowFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: only30Cap); rxSeq = 1 - rxSeq
            let regrantFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bothCap); rxSeq = 1 - rxSeq
            engine.received(narrowFrame + regrantFrame)

            // Step 5: confirm 0x30 successfully -> pending 0x31 MUST be rejected with ZERO setter or confirm read!
            let ack30 = testRawFrame(dataType: 0x01, sequence: 1 - seq30, body: [])
            let rep30 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x00, 0x30, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]); rxSeq = 1 - rxSeq
            engine.received(ack30 + rep30)

            for _ in 0..<40 where model.message == nil { try await Task.sleep(for: .milliseconds(2)) }
            try await Task.sleep(for: .milliseconds(10))
            #expect(eqSettersSent == [0x30])
            #expect(eqConfirmsSent == 1)
            #expect(model.state.equalizer?.preset == 0x30)
            #expect(model.message == "Blocked by the safety check")

            // Fresh selection after regrant succeeds cleanly!
            phase = "fresh"
            model.selectPreset(0x31)
            for _ in 0..<40 where model.state.equalizer?.preset != 0x31 || model.message != nil {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(eqSettersSent == [0x30, 0x31])
            #expect(eqConfirmsSent == 2)
            #expect(model.state.equalizer?.preset == 0x31)
            #expect(model.message == nil)
        }

        // 2. Initially unsupported direct edit fails IMMEDIATELY before suspending in `setterWaiters`
        //    even if a later `0x51` grants the preset while the active setter is still in flight!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let only30Cap: [UInt8] = [0x51, 0x04, 10, 13, 1, 0x30, 0]
            let bothCap: [UInt8] = [0x51, 0x04, 10, 13, 2, 0x30, 0, 0x31, 0]
            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: only30Cap)); rxSeq = 1 - rxSeq

            var dseeConfirmSeq: UInt8?
            var eqSetters = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == [0xE8, 0x01, 0x01] {
                    engine?.received(testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: []))
                } else if dec.body == DSEE.query {
                    dseeConfirmSeq = dec.seq
                } else if dec.body.first == 0x58 {
                    eqSetters += 1
                }
                return 0
            }

            let dseeTask = Task { @MainActor in try await engine.setDSEE(true) }
            for _ in 0..<40 where dseeConfirmSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let dSeq = try #require(dseeConfirmSeq)

            // 0x31 is NOT currently advertised -> MUST reject immediately without suspending in `setterWaiters`!
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await engine.selectPreset(0x31)
            }
            // Now advertise 0x31 and complete DSEE -> still zero EQ setters!
            let grant = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bothCap); rxSeq = 1 - rxSeq
            let dAck = testRawFrame(dataType: 0x01, sequence: 1 - dSeq, body: [])
            let dRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01]); rxSeq = 1 - rxSeq
            engine.received(grant + dAck + dRep)
            try await dseeTask.value
            #expect(eqSetters == 0)
        }
    }

    @Test("CLI noise inheritance rejects malformed adaptive bytes and invalidates observations across refresh corruption until fresh clean recovery (A9-S2-02)")
    func cliNoiseInheritanceRejectsAdaptiveBytesAndInvalidatesOnCorruption() async throws {
        // 1. Malformed adaptive bytes `67 19 01 01 00 00 0F FF FF` AND non-zero adaptive `01 00` -> ZERO inherited setters, explicit preserved
        for badBody in [
            [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0F, 0xFF, 0xFF] as [UInt8],
            [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0F, 0x01, 0x00] as [UInt8],
        ] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            var setterWrites = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body.first == 0x68 { setterWrites += 1 }
                if dec.body == NoiseControl.query {
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: badBody); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }

            _ = try await engine.performRead(.read(NoiseControl.query))
            #expect(!engine.hasVerifiedLiveNoise)
            #expect(engine.latestRawNoiseBody == nil)
            // Even if raw bytes are passed directly to CLICommandGuard, independent validation rejects them!
            if case .error = CLICommandGuard.planExecution(
                action: .noise(.ambient, level: nil, voice: false),
                profile: .wh1000xm6,
                state: engine.state,
                hasVerifiedRawNoise: true,
                rawNoiseBody: badBody
            ) {} else { Issue.record("Expected refusal for malformed/adaptive bytes \(badBody)") }
            #expect(setterWrites == 0)

            // Explicit level remains intentionally allowed
            let explicit = CLICommandGuard.planExecution(
                action: .noise(.ambient, level: 15, voice: false),
                profile: .wh1000xm6,
                state: engine.state,
                hasVerifiedRawNoise: engine.hasVerifiedLiveNoise,
                rawNoiseBody: engine.latestRawNoiseBody
            )
            #expect(explicit == .setNoise(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15)))
        }

        // 2. Valid noise during refresh followed by (a) wire-corrupt notification OR (b) malformed field notification
        //    invalidates inheritance -> ZERO inherited setters, then fresh valid 0x67 recovers inheritance!
        for mode in ["wire_corrupt", "malformed_dsee_notification"] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            var writtenNoiseBody: [UInt8]?
            var noiseReadCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    noiseReadCount += 1
                    let body: [UInt8] = writtenNoiseBody == nil
                        ? [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x00, 0x00]
                        : [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00]
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                } else if dec.body == Battery.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 90, 0]); rxSeq = 1 - rxSeq
                    if mode == "wire_corrupt" {
                        // Bad checksum frame right after battery reply during refresh!
                        let corruptFrame: [UInt8] = [0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x23, 0x00, 0xFF, 0x3C]
                        engine?.received(ack + rep + corruptFrame)
                    } else {
                        // Checksum-valid damaged DSEE notification during refresh!
                        let badNotif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE9, 0x01, 0xFF]); rxSeq = 1 - rxSeq
                        engine?.received(ack + rep + badNotif)
                    }
                } else if dec.body.first == 0x68 {
                    writtenNoiseBody = dec.body
                    engine?.received(ack)
                }
                return 0
            }

            try await engine.performBatch([.read(NoiseControl.query), .read(Battery.query)])
            #expect(!engine.hasVerifiedLiveNoise, "Expected noise invalidated after \(mode)")
            #expect(engine.latestRawNoiseBody == nil)
            if case .error = CLICommandGuard.planExecution(
                action: .noise(.ambient, level: nil, voice: false),
                profile: .wh1000xm6,
                state: engine.state,
                hasVerifiedRawNoise: engine.hasVerifiedLiveNoise,
                rawNoiseBody: engine.latestRawNoiseBody
            ) {} else { Issue.record("Expected refusal after \(mode)") }
            #expect(writtenNoiseBody == nil)

            // Fresh clean noise read restores inheritance and submits exact level 15!
            _ = try await engine.performRead(.read(NoiseControl.query))
            #expect(engine.hasVerifiedLiveNoise)
            guard case .setNoise(let target) = CLICommandGuard.planExecution(
                action: .noise(.ambient, level: nil, voice: false),
                profile: .wh1000xm6,
                state: engine.state,
                hasVerifiedRawNoise: engine.hasVerifiedLiveNoise,
                rawNoiseBody: engine.latestRawNoiseBody
            ) else {
                Issue.record("Expected fresh recovery after \(mode)")
                return
            }
            #expect(target == NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15))
            try await engine.setNoise(target)
            #expect(writtenNoiseBody == [0x68, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00])
        }
    }

    @Test("Cold ACK Blood failure through SessionEngine submits ZERO ACK bytes (A9-S2-04)")
    func coldAckFailureThroughSessionEngineSubmitsZeroAckBytes() {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        engine.setAckEncoder { packet in
            try PacketEncoder.ack(for: packet) { _, _, _, _ in
                throw BloodTrapError(code: 93, message: "cold ack failure")
            }
        }
        var writes = 0
        adapter.onWriteAsync = { _, _, _ in
            writes += 1
            return 0
        }
        engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 80, 0]))
        #expect(writes == 0)
        #expect(engine.closed)
    }

    @Test("Pending model EQ, noise, and DSEE edits are rejected if transport corruption arrives before the first task yield, while fresh edits succeed (A10-S2-01)")
    func pendingModelEditsRejectInterveningCorruptionBeforeDrain() async throws {
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0])); rxSeq = 1 - rxSeq
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x00, 0x00, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6])); rxSeq = 1 - rxSeq
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x00, 0x00])); rxSeq = 1 - rxSeq
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x00])); rxSeq = 1 - rxSeq

        let control = EngineBackedControl(engine: engine)
        let model = HeadsetModel(opener: { control })
        model.connect()
        for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(2)) }
        #expect(model.isConnected)

        var phase = "corrupted"
        var staleSetters = 0
        var staleConfirms = 0
        var freshSetters: [UInt8] = []
        let badChecksumFrame: [UInt8] = [0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x23, 0x00, 0xFF, 0x3C]

        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
            guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C, let op = dec.body.first else { return 0 }
            let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
            if phase == "corrupted" {
                if OpcodeGate.setters.contains(op) { staleSetters += 1 }
                else if [0x56, 0x66, 0xE6].contains(op) { staleConfirms += 1 }
                return 0
            }
            if OpcodeGate.setters.contains(op) {
                freshSetters.append(op)
                engine?.received(ack)
            } else if dec.body == Equalizer.query {
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x00, 0x30, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]); rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
            } else if dec.body == NoiseControl.query {
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00]); rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
            } else if dec.body == DSEE.query {
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01]); rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
            }
            return 0
        }

        // Queue ALL THREE controls synchronously, then deliver a checksum-invalid frame BEFORE any Task.yield()!
        model.selectPreset(0x30)
        model.setNoise(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15), inheritsLevel: false)
        model.setDSEE(true)
        engine.received(badChecksumFrame)

        try await Task.sleep(for: .milliseconds(25))
        #expect(staleSetters == 0)
        #expect(staleConfirms == 0)
        #expect(model.state.equalizer?.preset == 0x00)
        #expect(model.state.noise?.mode == .noiseCancelling)
        #expect(model.state.dsee == false)
        #expect(model.message != nil)

        // Fresh edits after the corruption event succeed cleanly on the real transport!
        phase = "fresh"
        model.selectPreset(0x30)
        model.setNoise(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15), inheritsLevel: false)
        model.setDSEE(true)
        for _ in 0..<80 where !(Set(freshSetters) == Set([0x58, 0x68, 0xE8])
            && engine.state.equalizer?.preset == 0x30
            && engine.state.noise == NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15)
            && engine.state.dsee == true
            && model.message == nil) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(Set(freshSetters) == Set([0x58, 0x68, 0xE8]))
        #expect(engine.state.equalizer?.preset == 0x30)
        #expect(engine.state.noise == NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15))
        #expect(engine.state.dsee == true)
        #expect(model.state.equalizer?.preset == 0x30)
        #expect(model.state.noise == NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15))
        #expect(model.state.dsee == true)
        #expect(model.message == nil)
    }

    @Test("Panel inherited noise edits reject raw-zero, adaptive, malformed, and invalidated observations while preserving explicit levels (A10-S2-02)")
    func panelInheritedNoiseEditsRequireVerifiedRawProvenance() async throws {
        let cases: [(name: String, body: [UInt8], invalidateAfter: Bool)] = [
            ("raw_zero_cancel_rounded_to_1", [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00], false),
            ("adaptive_nonzero", [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0F, 0x01, 0x00], false),
            ("malformed_adaptive_ff", [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0F, 0xFF, 0xFF], false),
            ("truncated_7byte_xm6", [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0F], false),
            ("invalidated_after_valid", [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0F, 0x00, 0x00], true),
        ]

        for tc in cases {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: tc.body)); rxSeq = 1 - rxSeq
            if tc.invalidateAfter {
                // Wire-corrupt frame invalidates `latestRawNoise` while display `state.noise` stays populated!
                engine.received([0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x23, 0x00, 0xFF, 0x3C])
            }

            let control = EngineBackedControl(engine: engine)
            let model = HeadsetModel(opener: { control })
            model.connect()
            for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(2)) }

            var noiseSetters: [[UInt8]] = []
            var noiseConfirms = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0x68 {
                    noiseSetters.append(dec.body)
                    engine?.received(ack)
                } else if dec.body == NoiseControl.query {
                    noiseConfirms += 1
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }

            // Inherited mode-rail / voice-toggle edit MUST be rejected at model acceptance AND direct engine admission!
            let inheritedTarget = NoiseControl(
                mode: .ambient,
                focusOnVoice: false,
                ambientLevel: model.state.noise?.ambientLevel ?? 1
            )
            model.setNoise(inheritedTarget, inheritsLevel: true)
            await #expect(throws: HeadsetError.notConfirmed) {
                try await engine.setNoise(inheritedTarget, inheritsLevel: true)
            }
            try await Task.sleep(for: .milliseconds(10))
            #expect(noiseSetters.isEmpty, "Expected zero inherited setters for \(tc.name)")
            #expect(noiseConfirms == 0, "Expected zero confirm reads for \(tc.name)")

            // Intentional explicit-level edit (`inheritsLevel: false`, e.g. Ambient slider commit) is preserved!
            try await engine.setNoise(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15), inheritsLevel: false)
            #expect(noiseSetters == [[0x68, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00]])
        }
    }

    @Test("Valid XM6 3.1.5 and 0x17 Cancel/Off reports retaining voice=0 or voice=1 pass verification and all omitted-level CLI commands (A10-S2-03, N10-S2-01)")
    func retainedVoiceBitInCancelAndOffPassesCLIInheritance() async throws {
        let fixtures: [(profile: DeviceProfile, query: [UInt8], body: [UInt8], expectedLevel: Int)] = [
            (.wh1000xm6, NoiseControl.query, [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 0x0C, 0x00, 0x00], 12),
            (.wh1000xm6, NoiseControl.query, [0x67, 0x19, 0x01, 0x01, 0x00, 0x01, 0x0C, 0x00, 0x00], 12),
            (.wh1000xm6, NoiseControl.query, [0x67, 0x19, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x00], 12),
            (.wh1000xm6, NoiseControl.query, [0x67, 0x19, 0x01, 0x00, 0x00, 0x01, 0x0C, 0x00, 0x00], 12),
            (.wh1000xm5, [0x66, 0x17], [0x67, 0x17, 0x01, 0x01, 0x00, 0x00, 0x0C], 12),
            (.wh1000xm5, [0x66, 0x17], [0x67, 0x17, 0x01, 0x01, 0x00, 0x01, 0x0C], 12),
            (.ultWear, [0x66, 0x17], [0x67, 0x17, 0x01, 0x00, 0x00, 0x00, 0x0C], 12),
            (.ultWear, [0x66, 0x17], [0x67, 0x17, 0x01, 0x00, 0x00, 0x01, 0x0C], 12),
        ]

        for fx in fixtures {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: fx.profile, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == fx.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fx.body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }

            _ = try await engine.performRead(.read(fx.query))
            #expect(engine.hasVerifiedLiveNoise, "Expected verified noise for \(fx.profile.id) \(fx.body)")
            #expect(engine.latestRawNoiseBody == fx.body)

            let expectedPlans: [(CLIAction, NoiseControl)] = [
                (.noise(.off, level: nil, voice: false), NoiseControl(mode: .off, focusOnVoice: false, ambientLevel: fx.expectedLevel)),
                (.noise(.noiseCancelling, level: nil, voice: false), NoiseControl(mode: .noiseCancelling, focusOnVoice: false, ambientLevel: fx.expectedLevel)),
                (.noise(.ambient, level: nil, voice: false), NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: fx.expectedLevel)),
                (.noise(.ambient, level: nil, voice: true), NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: fx.expectedLevel)),
            ]
            for (action, expectedTarget) in expectedPlans {
                let planned = CLICommandGuard.planExecution(
                    action: action,
                    profile: fx.profile,
                    state: engine.state,
                    hasVerifiedRawNoise: engine.hasVerifiedLiveNoise,
                    rawNoiseBody: engine.latestRawNoiseBody
                )
                #expect(planned == .setNoise(expectedTarget), "Mismatch for \(fx.profile.id) \(fx.body) action \(action)")
            }
        }
    }

    @Test("ULT WEAR rejects unavailable noise and out-of-range 6-band curves BEFORE setterWaiters or 56 03 preflight, and ignores unrelated 59 00 EQ notifications (A10-S2-05, A10-S2-06)")
    func ultAdmissionBeforeSuspensionAndUnrelatedEQSubtypes() async throws {
        // 1. Unavailable ULT noise edit fails IMMEDIATELY before setterWaiters even if valid noise arrives while active EQ setter runs!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let ultCap: [UInt8] = [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0x10, 0]
            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCap)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var noiseSetters = 0
            var eqSetterDone = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0x68 {
                    noiseSetters += 1
                } else if dec.body == Equalizer.ultQuery {
                    if preflightSeq == nil {
                        preflightSeq = dec.seq
                    } else {
                        let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x03, 0x10, 1, 6, 10, 10, 10, 10, 10, 10]); rxSeq = 1 - rxSeq
                        engine?.received(ack + rep)
                    }
                } else if dec.body.first == 0x58 {
                    eqSetterDone = true
                    engine?.received(ack)
                }
                return 0
            }

            let eqTask = Task { @MainActor in try await engine.selectPreset(0x10) }
            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let pSeq = try #require(preflightSeq)

            // Noise is currently unavailable -> MUST throw IMMEDIATELY before suspending in `setterWaiters`!
            await #expect(throws: HeadsetError.notConfirmed) {
                try await engine.setNoise(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 10))
            }
            // Deliver valid ULT noise notification + complete active EQ edit -> still ZERO noise setters!
            let validNoise = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x69, 0x17, 0x01, 0x01, 0x00, 0x00, 10]); rxSeq = 1 - rxSeq
            let pAck = testRawFrame(dataType: 0x01, sequence: 1 - pSeq, body: [])
            let pRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]); rxSeq = 1 - rxSeq
            engine.received(validNoise + pAck + pRep)
            try await eqTask.value
            #expect(eqSetterDone)
            #expect(noiseSetters == 0)
        }

        // 2. ULT out-of-range 6-band curve rejected BEFORE `setterWaiters` and BEFORE any `56 03` preflight read!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let ultCap: [UInt8] = [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0xA0, 0]
            engine.received(testRawFrame(dataType: 0x0C, sequence: 0, body: ultCap))

            var writes = 0
            adapter.onWriteAsync = { _, _, _ in writes += 1; return 0 }

            for badCurve in [[11, 0, 0, 0, 0, 0], [-11, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0]] {
                await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                    try await engine.setManualCurve(badCurve)
                }
            }
            #expect(writes == 0)
        }

        // 3. Unrelated `59 00` EQ notification during ULT preflight AND confirmation causes ZERO false conflict (A10-S2-06)
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let ultCap: [UInt8] = [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0x10, 0]
            let unrelated59: [UInt8] = [0x59, 0x00, 0xA1, 0x01, 0x06, 0x0A, 0x0A, 0x0D, 0x10, 0x0C, 0x0A]
            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCap)); rxSeq = 1 - rxSeq

            var queryCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Equalizer.ultQuery {
                    queryCount += 1
                    let unrelatedFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: unrelated59); rxSeq = 1 - rxSeq
                    let preset: UInt8 = queryCount == 1 ? 0x00 : 0x10
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x03, preset, 1, 6, 10, 10, 10, 10, 10, 10]); rxSeq = 1 - rxSeq
                    engine?.received(ack + unrelatedFrame + rep)
                } else if dec.body.first == 0x58 {
                    let unrelatedFrame = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: unrelated59); rxSeq = 1 - rxSeq
                    engine?.received(ack + unrelatedFrame)
                }
                return 0
            }

            try await engine.selectPreset(0x10)
            #expect(queryCount == 2)
            #expect(engine.state.equalizer?.preset == 0x10)
            #expect(engine.state.equalizer?.ultMode == 1)
        }

        // 4. Missing-subtype 1-byte `[0x59]` during ULT preflight STILL latches conflict with ZERO setter submissions (A10-S2-06)
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let ultCap: [UInt8] = [0x51, 0x03, 6, 21, 10, 2, 0x00, 0, 0x10, 0]
            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCap)); rxSeq = 1 - rxSeq

            var eqSetters = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == Equalizer.ultQuery {
                    let truncated59 = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x59]); rxSeq = 1 - rxSeq
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x57, 0x03, 0x00, 1, 6, 10, 10, 10, 10, 10, 10]); rxSeq = 1 - rxSeq
                    engine?.received(ack + truncated59 + rep)
                } else if dec.body.first == 0x58 {
                    eqSetters += 1
                }
                return 0
            }

            await #expect(throws: HeadsetError.notConfirmed) { try await engine.selectPreset(0x10) }
            #expect(eqSetters == 0)
        }
    }

    @Test("Read-only XM6 full refresh (status) and verified probe read loop reject valid same-profile setter substitutions at read #1 and mid-batch with ZERO setter submissions (A10-S2-07)")
    func readOnlyRefreshAndProbeRejectMidBatchSetterSubstitution() async throws {
        func xm6Reply(for query: [UInt8]) -> [UInt8] {
            switch query {
            case Battery.query: return [0x23, 0x00, 88, 0]
            case Codec.query: return [0x13, 0x02, 0x02]
            case Firmware.query: return [0x05, 0x02, 5] + Array("3.1.5".utf8)
            case NoiseControl.query: return [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x00, 0x00]
            case Equalizer.describeQuery: return [0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0]
            case Equalizer.frequencyQuery: return [0x5B, 0x00, 10, 1, 0, 31, 1, 0, 63, 1, 0, 125, 1, 0, 250, 1, 1, 244, 1, 3, 232, 1, 7, 208, 1, 15, 160, 1, 31, 64, 1, 62, 128]
            case Equalizer.query: return [0x57, 0x00, 0x00, 10, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]
            case DSEE.query: return [0xE7, 0x01, 0x01]
            case SpeakToChat.query: return [0xF7, 0x0C, 0x00]
            default: return [0x23, 0x00, 88, 0]
            }
        }

        for mode in ["refresh_first", "refresh_mid", "probe_first", "probe_mid"] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let corruptAt = mode.hasSuffix("_first") ? 1 : 4
            var outgoingReadCount = 0
            var setterWrites = 0
            var rxSeq: UInt8 = 0

            engine.corruptOutgoingFrame = { rawBytes, reqID in
                guard reqID != nil, let dec = testDecodeOutgoingBody(rawBytes), dec.dataType == 0x0C else { return rawBytes }
                outgoingReadCount += 1
                if outgoingReadCount == corruptAt {
                    // Valid checksummed same-profile XM6 DSEE setter substituted at the final boundary!
                    return testRawFrame(dataType: 0x0C, sequence: dec.seq, body: DSEE.command(enabled: true))
                }
                return rawBytes
            }

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if let op = dec.body.first, OpcodeGate.setters.contains(op) {
                    setterWrites += 1
                    return 0
                }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: xm6Reply(for: dec.body)); rxSeq = 1 - rxSeq
                engine?.received(ack + rep)
                return 0
            }

            if mode.hasPrefix("refresh_") {
                await #expect(throws: HeadsetError.refused(.malformedCommand(0))) {
                    try await engine.refresh()
                }
            } else {
                let reads = try engine.verifiedRefreshReads()
                #expect(reads.count == 9)
                await #expect(throws: HeadsetError.refused(.malformedCommand(0))) {
                    for read in reads {
                        _ = try await engine.performRead(read)
                    }
                }
            }
            #expect(setterWrites == 0, "Expected ZERO setter writes for \(mode)")
            #expect(engine.lastGuardRejection != nil, "Expected guard rejection recorded for \(mode)")
            #expect(engine.closed)
        }
    }

    @Test("Malformed unrelated notifications during shortcut or Quick Listen invalidate the active action and submit ZERO setters (A11-S2-01)")
    func malformedNotificationInvalidatesShortcutAndQuickListenActions() async throws {
        // 1. Shortcut (`useStoredLevel: true`, fields = [.noise]): malformed `0xE9` DSEE notification arriving
        //    with or after the preflight `0x67` noise reply invalidates `HeadsetAction` -> ZERO `0x68` setters!
        for isQuickListen in [false, true] {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            // Establish fresh firmware 3.1.5 so Quick Listen restore policy is enabled
            let fwBody: [UInt8] = [0x05, 0x02, 5] + Array("3.1.5".utf8)
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fwBody)); rxSeq = 1 - rxSeq

            let control = EngineBackedControl(engine: engine)
            let model = HeadsetModel(opener: { control })
            model.connect()
            for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(2)) }
            #expect(model.isConnected)

            var noiseSetters = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    // Valid noise reply followed in the same batch by a malformed unrelated `0xE9 0x01 0xFF` DSEE notification!
                    let validNoise = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x00, 0x00]); rxSeq = 1 - rxSeq
                    let badDSEE = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE9, 0x01, 0xFF]); rxSeq = 1 - rxSeq
                    engine?.received(ack + validNoise + badDSEE)
                } else if dec.body.first == 0x68 {
                    noiseSetters += 1
                    engine?.received(ack)
                }
                return 0
            }

            if isQuickListen {
                await #expect(throws: ActionFailure.malformed) { try await model.beginQuickListen() }
            } else {
                await #expect(throws: ActionFailure.malformed) {
                    try await model.applyScene(
                        noise: NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 10),
                        preset: nil,
                        dsee: nil,
                        useStoredLevel: true
                    )
                }
            }
            #expect(noiseSetters == 0)
            #expect(!engine.hasVerifiedLiveNoise)
        }

        // 2. Quick Listen hold already active (`changed == true`): malformed `0xE9` arriving BEFORE `endQuickListen()`
        //    invalidates restoration -> ZERO restoration `0x68` setters submitted!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            let fwBody: [UInt8] = [0x05, 0x02, 5] + Array("3.1.5".utf8)
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: fwBody)); rxSeq = 1 - rxSeq

            let control = EngineBackedControl(engine: engine)
            let model = HeadsetModel(opener: { control })
            model.connect()
            for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(2)) }

            var noiseWrites: [[UInt8]] = []
            var phase = "start"
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    let body: [UInt8] = noiseWrites.isEmpty
                        ? [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 12, 0x00, 0x00]
                        : [0x67, 0x19, 0x01, 0x01, 0x01, 0x01, 20, 0x00, 0x00]
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: body); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                } else if dec.body.first == 0x68 {
                    noiseWrites.append(dec.body)
                    engine?.received(ack)
                    if phase == "start" {
                        let notif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x69, 0x19, 0x01, 0x01, 0x01, 0x01, 20, 0x00, 0x00]); rxSeq = 1 - rxSeq
                        engine?.received(notif)
                    }
                }
                return 0
            }

            try await model.beginQuickListen()
            #expect(model.quickListening)
            #expect(noiseWrites.count == 1)

            // Deliver malformed unrelated `0xE9` while hold is active -> restoration MUST fail with ZERO restoration writes!
            phase = "restore"
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE9, 0x01, 0xFF])); rxSeq = 1 - rxSeq
            do {
                try await model.endQuickListen()
                Issue.record("Expected ActionFailure on malformed notification during Quick Listen")
            } catch let failure as ActionFailure {
                #expect(failure.reason.contains(ActionFailure.malformed.reason))
            }
            #expect(noiseWrites.count == 1)
            #expect(model.quickListenNeedsRecovery)
        }
    }

    @Test("DeadlineDriver invalidates NSTimer strictly on the main run loop even when deallocated off-main (A11-S2-02)")
    func deadlineDriverOffMainDeinitInvalidatesTimerOnMainThread() async throws {
        var fires = 0
        var driver: DeadlineDriver? = DeadlineDriver(onFire: { fires += 1 })
        driver?.sync(hasInFlight: true, isBroken: false, deadline: 100.05, now: 100.0)
        let timerIsValid = { [weak timer = driver?.timerForTest] in timer?.isValid == true }
        #expect(timerIsValid())

        final class UncheckedDriverBox: @unchecked Sendable {
            var driver: DeadlineDriver?
            init(_ driver: DeadlineDriver) { self.driver = driver }
        }
        let box = UncheckedDriverBox(try #require(driver))
        driver = nil

        // Drop the last strong reference on a background queue (non-main thread!).
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                box.driver = nil
                cont.resume()
            }
        }
        // Drain main queue and wait past the 50ms deadline: timer must be invalidated on main thread with 0 fires!
        try await Task.sleep(for: .milliseconds(100))
        #expect(fires == 0)
        #expect(!timerIsValid())
    }

    @Test("Malformed XM6 adaptive bytes FF FF latch transaction integrity, fail confirmation, cancel waiting DSEE setters, and invalidate DSEE-only Scenes while preserving explicit edits and legitimate adaptive refusal (A12-S2-01)")
    func malformedAdaptiveBytesLatchIntegrityAcrossManualAndScenePaths() async throws {
        // 1. Noise setter + valid confirmation followed by malformed `69 19 ... FF FF` and then clean `69 19 ... 00 00`
        //    MUST fail confirmation AND cancel a waiting DSEE setter with ZERO DSEE submissions!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            var noiseConfirmSeq: UInt8?
            var dseeSetters = 0
            var dseeConfirms = 0

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0x68 {
                    engine?.received(ack)
                } else if dec.body == NoiseControl.query {
                    noiseConfirmSeq = dec.seq
                } else if dec.body.first == 0xE8 {
                    dseeSetters += 1
                    engine?.received(ack)
                } else if dec.body == DSEE.query {
                    dseeConfirms += 1
                }
                return 0
            }

            let noiseTask = Task { @MainActor in
                try await engine.setNoise(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 15), inheritsLevel: false)
            }
            for _ in 0..<40 where noiseConfirmSeq == nil { try await Task.sleep(for: .milliseconds(2)) }
            let nSeq = try #require(noiseConfirmSeq)

            // Queue a waiting DSEE setter while noise confirmation is in flight!
            let waitingDSEE = Task { @MainActor in try await engine.setDSEE(true) }
            try await Task.sleep(for: .milliseconds(10))

            // Deliver valid confirmation reply + malformed `69 19 ... FF FF` + clean matching `69 19 ... 00 00`!
            let nAck = testRawFrame(dataType: 0x01, sequence: 1 - nSeq, body: [])
            let nRep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00]); rxSeq = 1 - rxSeq
            let badNotif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x69, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0xFF, 0xFF]); rxSeq = 1 - rxSeq
            let cleanNotif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x69, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0x00, 0x00]); rxSeq = 1 - rxSeq
            engine.received(nAck + nRep + badNotif + cleanNotif)

            await #expect(throws: HeadsetError.notConfirmed) { try await noiseTask.value }
            await #expect(throws: HeadsetError.notConfirmed) { try await waitingDSEE.value }
            #expect(dseeSetters == 0)
            #expect(dseeConfirms == 0)

            // Intentional fresh explicit-level edit AFTER recovery still works cleanly!
            var freshConfirm = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body.first == 0x68 {
                    engine?.received(ack)
                } else if dec.body == NoiseControl.query {
                    freshConfirm = true
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x67, 0x19, 0x01, 0x01, 0x01, 0x00, 12, 0x00, 0x00]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep)
                }
                return 0
            }
            try await engine.setNoise(NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 12), inheritsLevel: false)
            #expect(freshConfirm)
        }

        // 2. DSEE-only Scene receiving malformed `69 19 ... FF FF` during preflight MUST fail with ActionFailure.malformed and 0 DSEE setters!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let control = EngineBackedControl(engine: engine)
            let model = HeadsetModel(opener: { control })
            model.connect()
            for _ in 0..<40 where !model.isConnected { try await Task.sleep(for: .milliseconds(2)) }

            var rxSeq: UInt8 = 0
            var dseeSetters = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == DSEE.query {
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x00]); rxSeq = 1 - rxSeq
                    let badNoise = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x69, 0x19, 0x01, 0x01, 0x01, 0x00, 15, 0xFF, 0xFF]); rxSeq = 1 - rxSeq
                    engine?.received(ack + rep + badNoise)
                } else if dec.body.first == 0xE8 {
                    dseeSetters += 1
                    engine?.received(ack)
                }
                return 0
            }

            await #expect(throws: ActionFailure.malformed) {
                try await model.applyScene(noise: nil, preset: nil, dsee: true)
            }
            #expect(dseeSetters == 0)
        }

        // 3. Legitimate adaptive setting (`01 00`) remains distinguished from malformed `FF FF` in XM6Noise & NoiseControl!
        #expect(XM6Noise(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x01, 0x00]) != nil)
        #expect(XM6Noise(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x01, 0x00])?.reproducible == nil)
        #expect(XM6Noise(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x00, 0x02]) != nil)
        #expect(NoiseControl(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x01, 0x02]) != nil)
        #expect(XM6Noise(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0xFF, 0xFF]) == nil)
        #expect(NoiseControl(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0xFF, 0xFF]) == nil)
        #expect(XM6Noise(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x02, 0x00]) == nil)
        #expect(XM6Noise(body: [0x67, 0x19, 0x01, 0x01, 0x00, 0x00, 15, 0x00, 0x03]) == nil)
    }

    @Test("CLI preset resolver preserves exact 1-to-1 name slots when an advertised preset name contains embedded NUL bytes (A12-S2-03)")
    func cliPresetResolverPreservesSlotsWithEmbeddedNULNames() throws {
        // Real 6-band `0x51` capability packet with preset 0x00 named "X\0" (length 2) and preset 0x10 named "Bright" (length 6)
        let capBody: [UInt8] = [
            0x51, 0x00, 6, 21, 2,
            0x00, 2, 0x58, 0x00,
            0x10, 6, 0x42, 0x72, 0x69, 0x67, 0x68, 0x74,
        ]
        let cap = try #require(EqualizerCapability(body: capBody, layout: .clearBassSixBand))
        #expect(cap.presets.count == 2)
        #expect(cap.presets[0].code == 0x00 && cap.presets[0].name == "X\0")
        #expect(cap.presets[1].code == 0x10 && cap.presets[1].name == "Bright")

        #expect(CLICommandGuard.resolvePreset("Bright", capability: cap) == 0x10)
        #expect(CLICommandGuard.resolvePreset("bright", capability: cap) == 0x10)
        #expect(CLICommandGuard.resolvePreset("X\0", capability: cap) == 0x00)

        var state = HeadsetState()
        state.equalizerCapability = cap
        let plan = CLICommandGuard.planExecution(action: .preset("Bright"), profile: .wh1000xm5, state: state)
        #expect(plan == .setPreset(0x10))
    }

    @Test("Live WH-1000XM6 59 04 unsolicited EQ notifications confirm preset and manual curve writes without corrupting integrity, while malformed 59 04 and 57 04 still fail closed (W8)")
    func liveXM6NotificationSubtype04ConfirmsEQWrites() async throws {
        let validCap: [UInt8] = [0x51, 0x04, 0x0A, 0x0D, 0x09, 0x00, 0x00, 0x30, 0x00, 0x31, 0x00, 0x32, 0x00, 0x33, 0x00, 0x20, 0x00, 0xA0, 0x00, 0xA1, 0x00, 0xA2, 0x00]
        let heavyNotify: [UInt8] = [0x59, 0x04, 0x30, 0x0A, 0x0A, 0x0A, 0x05, 0x05, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06]
        let heavyReply: [UInt8]  = [0x57, 0x00, 0x30, 0x0A, 0x0A, 0x0A, 0x05, 0x05, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06]
        let manualNotify: [UInt8] = [0x59, 0x04, 0xA0, 0x0A, 0x0C, 0x0C, 0x0C, 0x03, 0x03, 0x06, 0x08, 0x08, 0x07, 0x08]
        let manualReply: [UInt8]  = [0x57, 0x00, 0xA0, 0x0A, 0x0C, 0x0C, 0x0C, 0x03, 0x03, 0x06, 0x08, 0x08, 0x07, 0x08]

        // 1. Preset select (Heavy 0x30) + manual curve write with exact live WH-1000XM6 59 04 -> 57 00 wire sequence.
        let adapter = InertAdapter()
        let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
        engine.attachChannel(adapter)
        defer { adapter.tearDown(engine: engine) }

        var rxSeq: UInt8 = 0
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: validCap)); rxSeq = 1 - rxSeq
        #expect(engine.verifiedLiveEqualizerCapability != nil)

        var pendingNotify: [UInt8] = heavyNotify
        var pendingReply: [UInt8] = heavyReply
        adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
            let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
            let token = UInt(bitPattern: refcon)
            Task { @MainActor in
                guard let engine else { return }
                engine.writeCompleted(token: token, status: 0)
                guard let decoded = testDecodeOutgoingBody(bytes), decoded.dataType == 0x0C else { return }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - decoded.seq, body: [])
                if decoded.body.first == 0x58 {
                    engine.received(ack)
                } else if decoded.body == [0x56, 0x00] {
                    let n = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: pendingNotify); rxSeq = 1 - rxSeq
                    let r = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: pendingReply); rxSeq = 1 - rxSeq
                    engine.received(n)
                    engine.received(ack + r)
                }
            }
            return 0
        }

        try await engine.selectPreset(0x30)
        #expect(engine.state.equalizer == EqualizerSetting(preset: 0x30, bands: [4, 4, -1, -1, 0, 0, 0, 0, 0, 0]))

        pendingNotify = manualNotify
        pendingReply = manualReply
        try await engine.setManualCurve([6, 6, 6, -3, -3, 0, 2, 2, 1, 2])
        #expect(engine.state.equalizer == EqualizerSetting(preset: 0xA0, bands: [6, 6, 6, -3, -3, 0, 2, 2, 1, 2]))

        // 2. Unsolicited malformed 59 04 (invalid out-of-profile preset 0x16) MUST leave previously valid editable
        // EQ state completely unchanged, and both malformed 59 04 and intervening 57 04 replies during selectPreset
        // MUST poison integrity and fail closed (W8-01, A-S5-59).
        let previousManual = EqualizerSetting(preset: 0xA0, bands: [6, 6, 6, -3, -3, 0, 2, 2, 1, 2])
        let invalidPresetNotify: [UInt8] = [0x59, 0x04, 0x16, 0x0A, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06]
        #expect(engine.state.equalizer == previousManual)
        engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: invalidPresetNotify)); rxSeq = 1 - rxSeq
        #expect(engine.state.equalizer == previousManual)

        pendingNotify = invalidPresetNotify
        pendingReply = heavyReply
        await #expect(throws: HeadsetError.notConfirmed) {
            try await engine.selectPreset(0x30)
        }
        #expect(engine.state.equalizer?.preset != 0x16)

        pendingNotify = [0x57, 0x04, 0x30, 0x0A, 0x0A, 0x0A, 0x05, 0x05, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06]
        pendingReply = heavyReply
        await #expect(throws: HeadsetError.notConfirmed) {
            try await engine.selectPreset(0x30)
        }
    }

    @Test("Off-main RFCOMM delegate coordinates FIFO admission and outgoing request commit so stale callbacks before or during submission cannot falsely confirm; genuine inline replies still succeed (A-S5-58)")
    func offMainDelegateTwoQueuedCallbacksCannotFalselyConfirm() async throws {
        @MainActor
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }

        // 1. Two off-main rfcommChannelData callbacks queued before MainActor drains:
        //    chunk 1 = setter ACK, chunk 2 = stale matching confirm ACK + E7 01 01.
        //    Real confirm read response is withheld -> MUST NOT confirm tx1 or submit tx2.
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setter1Seq: UInt8?
            var confirmReadSubmitted = false
            var setter2Submitted = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x01] {
                    setter1Seq = dec.seq
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    confirmReadSubmitted = true
                } else if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x00] {
                    setter2Submitted = true
                }
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.setDSEE(true) }
            let tx2 = Task { @MainActor in try await engine.setDSEE(false) }
            for _ in 0..<40 where setter1Seq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let seq1 = try #require(setter1Seq)

            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - seq1, body: [])
            let staleConfirmAck = testRawFrame(dataType: 0x01, sequence: seq1, body: [])
            let staleConfirmReply = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
            let staleChunk = staleConfirmAck + staleConfirmReply

            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(!Thread.isMainThread)
                    var c1 = setterAck
                    c1.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    var c2 = staleChunk
                    c2.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }

            #expect(confirmReadSubmitted)
            try await Task.sleep(for: .milliseconds(30))
            #expect(!setter2Submitted)

            engine.finish(.timedOut, allowDetach: true)
            await #expect(throws: HeadsetError.self) { try await tx1.value }
            await #expect(throws: HeadsetError.self) { try await tx2.value }
            #expect(!setter2Submitted)
            _ = owner
        }

        // 2. Stale off-main callback injected deterministically during corruptOutgoingFrame for the
        //    confirmation read (after empty FIFO check, before writeAsync): MUST fail closed before
        //    writeAsync with ZERO false confirmations and ZERO subsequent setters (A-S5-58).
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setter1Seq: UInt8?
            var injectedDuringCorruptHook = false
            var confirmReadWriteAsyncCount = 0
            var setter2Submitted = false

            engine.corruptOutgoingFrame = { rawBytes, reqID in
                guard reqID != nil,
                      let dec = testDecodeOutgoingBody(rawBytes),
                      dec.dataType == 0x0C,
                      dec.body == DSEE.query else {
                    return rawBytes
                }
                injectedDuringCorruptHook = true
                let staleAck = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                let staleReply = testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
                let staleBytes = staleAck + staleReply
                // Inject from a real background thread synchronously before writeAsync commits.
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = staleBytes
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 2.0)
                return rawBytes
            }

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x01] {
                    setter1Seq = dec.seq
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    confirmReadWriteAsyncCount += 1
                } else if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x00] {
                    setter2Submitted = true
                }
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.setDSEE(true) }
            let tx2 = Task { @MainActor in try await engine.setDSEE(false) }
            for _ in 0..<40 where setter1Seq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let seq1 = try #require(setter1Seq)

            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - seq1, body: [])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = setterAck
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            // Release the held setter-ACK drain: engine pumps confirmRead -> corruptOutgoingFrame injects
            // stale off-main callback -> beginRequestSubmission rejects commit and fails closed!
            while true {
                let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                    let copy = list
                    list.removeAll()
                    return copy
                }
                if blocks.isEmpty { break }
                for block in blocks { block() }
            }

            #expect(injectedDuringCorruptHook)
            #expect(confirmReadWriteAsyncCount == 0)
            #expect(!setter2Submitted)
            #expect(engine.closed)
            await #expect(throws: HeadsetError.notConfirmed) { try await tx1.value }
            await #expect(throws: HeadsetError.self) { try await tx2.value }
            #expect(!setter2Submitted)
            _ = owner
        }

        // 3. Off-main stale callback racing CONCURRENTLY inside writeAsync(confirmRead) while
        //    inSyncWriteSubmission is active: endRequestSubmission catches it and fails closed!
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setter1Seq: UInt8?
            var racedInsideWriteAsync = false
            var setter2Submitted = false

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x01] {
                    setter1Seq = dec.seq
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    racedInsideWriteAsync = true
                    let staleBytes = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        + testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
                    let sem = DispatchSemaphore(value: 0)
                    DispatchQueue.global(qos: .userInitiated).async {
                        var buf = staleBytes
                        buf.withUnsafeMutableBytes { raw in
                            delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                        }
                        sem.signal()
                    }
                    _ = sem.wait(timeout: .now() + 2.0)
                } else if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x00] {
                    setter2Submitted = true
                }
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.setDSEE(true) }
            let tx2 = Task { @MainActor in try await engine.setDSEE(false) }
            for _ in 0..<40 where setter1Seq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let seq1 = try #require(setter1Seq)

            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - seq1, body: [])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = setterAck
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            while true {
                let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                    let copy = list
                    list.removeAll()
                    return copy
                }
                if blocks.isEmpty { break }
                for block in blocks { block() }
            }

            #expect(racedInsideWriteAsync)
            #expect(!setter2Submitted)
            #expect(engine.closed)
            await #expect(throws: HeadsetError.notConfirmed) { try await tx1.value }
            await #expect(throws: HeadsetError.self) { try await tx2.value }
            _ = owner
        }

        // 4. Deterministic barrier between off-main callback entry and payload publication:
        //    background callback reserves admission BEFORE copying, pauses at barrier while MainActor
        //    attempts to commit confirmRead -> MUST reject before writeAsync with ZERO false confirmation
        //    and ZERO subsequent setters (A-S5-58).
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            let enteredBarrier = DispatchSemaphore(value: 0)
            let releaseBarrier = DispatchSemaphore(value: 0)
            let bgFinished = DispatchSemaphore(value: 0)
            var setter1Seq: UInt8?
            var confirmReadWriteAsyncCount = 0
            var setter2Submitted = false

            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x01] {
                    setter1Seq = dec.seq
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    confirmReadWriteAsyncCount += 1
                } else if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x00] {
                    setter2Submitted = true
                }
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.setDSEE(true) }
            let tx2 = Task { @MainActor in try await engine.setDSEE(false) }
            for _ in 0..<40 where setter1Seq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let seq1 = try #require(setter1Seq)

            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - seq1, body: [])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = setterAck
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            let staleBytes = testRawFrame(dataType: 0x01, sequence: seq1, body: [])
                + testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
            delegate.beforePublishOffMainDataForTest = {
                enteredBarrier.signal()
                _ = releaseBarrier.wait(timeout: .now() + 2.0)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var buf = staleBytes
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                bgFinished.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let ok = (enteredBarrier.wait(timeout: .now() + 2.0) == .success)
                    #expect(ok)
                    continuation.resume()
                }
            }

            // While the stale callback is paused AFTER reserving admission and BEFORE publishing bytes,
            // drain setter ACK -> engine pumps confirmRead -> beginRequestSubmission sees pendingOffMainDataCount > 0
            // and fails closed BEFORE writeAsync!
            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in blocks { block() }

            releaseBarrier.signal()
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let ok = (bgFinished.wait(timeout: .now() + 2.0) == .success)
                    #expect(ok)
                    continuation.resume()
                }
            }
            delegate.beforePublishOffMainDataForTest = nil
            let tailBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in tailBlocks { block() }

            #expect(confirmReadWriteAsyncCount == 0)
            #expect(!setter2Submitted)
            #expect(engine.closed)
            await #expect(throws: HeadsetError.notConfirmed) { try await tx1.value }
            await #expect(throws: HeadsetError.self) { try await tx2.value }
            #expect(!setter2Submitted)
            _ = owner
        }

        // 5. Genuine inline synchronous reply arriving on MainActor INSIDE writeAsync(confirmRead)
        //    through the actual SessionChannelDelegate MUST still succeed (setter ACK delivered
        //    strictly AFTER setter writeAsync returns so no scheduling race exists, A-S5-65).
        do {
            let delegate = SessionChannelDelegate()
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setterSeq: UInt8?
            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == [0xE8, 0x01, 0x01] {
                    setterSeq = dec.seq
                } else if dec.body == DSEE.query {
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    var inlineBuf = ack + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01])
                    rxSeq = 1 - rxSeq
                    inlineBuf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                }
                return 0
            }

            let tx = Task { @MainActor in try await engine.setDSEE(true) }
            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let seq = try #require(setterSeq)
            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - seq, body: [])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = setterAck
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            try await tx.value
            #expect(engine.state.dsee == true)
            _ = owner
        }
    }

    @Test("Off-main data batching and intervening openComplete cannot split the FIFO, overtake write failures, or falsely confirm; resources reconcile cleanly (A-S5-61, A-S5-65)")
    func offMainDataBatchingCannotOvertakeWriteFailure() async throws {
        @MainActor
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }

        @MainActor
        final class DelegateBackedAdapter: RFCOMMChannelAdapter {
            let delegate: SessionChannelDelegate
            var onWriteAsync: ((UnsafeMutableRawPointer, UInt16, UnsafeMutableRawPointer) -> Int32)?
            init(delegate: SessionChannelDelegate) { self.delegate = delegate }
            func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32 {
                onWriteAsync?(ptr, length, refcon) ?? 0
            }
            @discardableResult
            func closeChannel() -> Int32 { 0 }
            func detachAndRelease(uncompletedTokens: [UInt]) {
                delegate.detach(uncompletedTokens: uncompletedTokens, channelAlreadyClosed: true)
            }
        }

        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        // 1. Intervening openComplete between setter ACK and stale matching confirmation MUST NOT split
        //    the FIFO or allow premature pumping before the stale reply is drained (A-S5-61).
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            var openCompleteCount = 0
            engine.onChannelOpenComplete = { _ in openCompleteCount += 1 }
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setter1Seq: UInt8?
            var confirmReadSubmitted = false
            var setter2Submitted = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x01] {
                    setter1Seq = dec.seq
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    confirmReadSubmitted = true
                } else if dec.dataType == 0x0C && dec.body == [0xE8, 0x01, 0x00] {
                    setter2Submitted = true
                }
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.setDSEE(true) }
            let tx2 = Task { @MainActor in try await engine.setDSEE(false) }
            for _ in 0..<40 where setter1Seq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let seq1 = try #require(setter1Seq)

            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - seq1, body: [])
            let staleChunk = testRawFrame(dataType: 0x01, sequence: seq1, body: [])
                + testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])

            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var c1 = setterAck
                    c1.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    delegate.rfcommChannelOpenComplete(nil, status: 0)
                    var c2 = staleChunk
                    c2.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }

            #expect(openCompleteCount == 1)
            #expect(confirmReadSubmitted)
            try await Task.sleep(for: .milliseconds(30))
            #expect(!setter2Submitted)
            engine.finish(.timedOut, allowDetach: true)
            await #expect(throws: HeadsetError.self) { try await tx1.value }
            await #expect(throws: HeadsetError.self) { try await tx2.value }
            #expect(!setter2Submitted)
            _ = owner
        }

        // 2. [Battery ACK, openComplete(0), failed write completion for Battery token, valid Battery reply]
        //    with DSEE setter genuinely queued (`pendingCount == 3`, A-S5-61, A-S5-65): MUST disconnect
        //    with ZERO DSEE setter submissions and balanced relay/orphan/byte counts.
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            delegate.attachToActiveLifecycle()
            let adapter = DelegateBackedAdapter(delegate: delegate)
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            var openCompleteCount = 0
            engine.onChannelOpenComplete = { _ in openCompleteCount += 1 }
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)

            var batterySeq: UInt8?
            var batteryRefconBits: UInt?
            var dseeSetterSubmitted = false

            adapter.onWriteAsync = { ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Battery.query {
                    batterySeq = dec.seq
                    batteryRefconBits = UInt(bitPattern: refcon)
                } else if dec.body == [0xE8, 0x01, 0x01] {
                    dseeSetterSubmitted = true
                }
                return 0
            }

            let txBattery = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            let txDSEE = Task { @MainActor in try await engine.setDSEE(true) }
            for _ in 0..<40 where batterySeq == nil || engine.conversation.pendingCount < 3 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(engine.conversation.pendingCount == 3)
            let seq = try #require(batterySeq)
            let refBits = try #require(batteryRefconBits)

            let batteryAck = testRawFrame(dataType: 0x01, sequence: 1 - seq, body: [])
            let batteryReply = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 0x50, 0x00])

            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(!Thread.isMainThread)
                    var ackBuf = batteryAck
                    ackBuf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    delegate.rfcommChannelOpenComplete(nil, status: 0)
                    delegate.rfcommChannelWriteComplete(
                        nil,
                        refcon: UnsafeMutableRawPointer(bitPattern: refBits),
                        status: -536870212
                    )
                    var repBuf = batteryReply
                    repBuf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }

            #expect(openCompleteCount == 1)
            #expect(engine.closed)
            #expect(!dseeSetterSubmitted)
            #expect(engine.state.battery == nil)
            await #expect(throws: HeadsetError.disconnected) { _ = try await txBattery.value }
            await #expect(throws: HeadsetError.disconnected) { try await txDSEE.value }
            #expect(StableChannelRelay.activeRelayCount == baseRelays)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
            #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
            _ = owner
        }
    }

    @Test("Coalesced [closed, writeComplete] during an existing write drain reconciles detached relay bookkeeping cleanly to baseline (A-S5-62)")
    func coalescedClosedThenWriteCompleteDuringWriteDrainFinalizesRelay() async throws {
        @MainActor
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }

        @MainActor
        final class DelegateBackedAdapter: RFCOMMChannelAdapter {
            let delegate: SessionChannelDelegate
            var onWriteAsync: ((UnsafeMutableRawPointer, UInt16, UnsafeMutableRawPointer) -> Int32)?
            init(delegate: SessionChannelDelegate) { self.delegate = delegate }
            func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32 {
                onWriteAsync?(ptr, length, refcon) ?? 0
            }
            @discardableResult
            func closeChannel() -> Int32 { 0 }
            func detachAndRelease(uncompletedTokens: [UInt]) {
                delegate.detach(uncompletedTokens: uncompletedTokens, channelAlreadyClosed: true)
            }
        }

        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
        let delegate = SessionChannelDelegate { block in
            heldBlocks.withLock { $0.append(block) }
        }
        delegate.attachToActiveLifecycle()
        let adapter = DelegateBackedAdapter(delegate: delegate)
        let engine = SessionEngine(profile: .wh1000xm6, drainTimeout: .seconds(10), logFrames: false)
        let owner = EngineOwner(engine: engine)
        delegate.session = owner
        delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
        engine.externalEventGate = delegate
        engine.attachChannel(adapter)

        var refconBits: UInt?
        adapter.onWriteAsync = { _, _, refcon in
            refconBits = UInt(bitPattern: refcon)
            return 0
        }

        let tx = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
        for _ in 0..<40 where refconBits == nil { try await Task.sleep(for: .milliseconds(5)) }
        let refBits = try #require(refconBits)

        // Enter an existing write drain while the Battery write token is still uncompleted!
        engine.finish(.disconnected, allowDetach: true)
        #expect(engine.closed)
        #expect(StableChannelRelay.activeRelayCount == baseRelays + 1)
        #expect(engine.pendingWrites.inFlightCount == 1)

        // Deliver coalesced off-main [closed, writeComplete(token, 0)] while still in write drain.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                delegate.rfcommChannelClosed(nil)
                delegate.rfcommChannelWriteComplete(
                    nil,
                    refcon: UnsafeMutableRawPointer(bitPattern: refBits),
                    status: 0
                )
                continuation.resume()
            }
        }

        let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
            let copy = list
            list.removeAll()
            return copy
        }
        #expect(blocks.count == 1)
        for block in blocks { block() }

        await #expect(throws: HeadsetError.disconnected) { _ = try await tx.value }
        #expect(StableChannelRelay.activeRelayCount == baseRelays)
        #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
        #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
        _ = owner
    }

    @Test("Controlled owner release before held drain reconciles queued write completion via relay without stranding buffers (A-S5-63)")
    func ownerReleaseBeforeHeldDrainReconcilesWriteCompletion() async throws {
        @MainActor
        final class ReleasableOwner: SessionChannelOwner {
            func handleChannelEvents(_ events: [SessionTransportEvent]) {}
        }

        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
        let delegate = SessionChannelDelegate { block in
            heldBlocks.withLock { $0.append(block) }
        }
        var owner: ReleasableOwner? = ReleasableOwner()
        delegate.session = owner
        delegate.attachToActiveLifecycle()

        let writes = PendingChannelWrites()
        delegate.writeTokenOwnership = { [writes] in writes.tokenOwnership($0) }
        var capturedRefcon: UnsafeMutableRawPointer?
        let token = try writes.submit([0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x56, 0x00, 0x62, 0x3C]) { _, _, refcon in
            capturedRefcon = refcon
            return 0
        }
        let refBits = capturedRefcon.map { UInt(bitPattern: $0) } ?? 0

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                delegate.rfcommChannelWriteComplete(
                    nil,
                    refcon: UnsafeMutableRawPointer(bitPattern: refBits),
                    status: 0
                )
                continuation.resume()
            }
        }

        owner = nil
        #expect(delegate.session == nil)

        let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
            let copy = list
            list.removeAll()
            return copy
        }
        #expect(blocks.count == 1)
        for block in blocks { block() }

        let orphaned = writes.detachUncompletedForDeinit()
        #expect(orphaned == [token])
        delegate.detach(uncompletedTokens: orphaned, channelAlreadyClosed: true)

        #expect(StableChannelRelay.activeRelayCount == baseRelays)
        #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
        #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)

        // 2. Pulled-event owner release paused between orphan transfer and relay registration:
        //    pullPendingTransportEvents returns a strong ownerRetain while alive, and even if the
        //    owner is released after pull and teardown pauses between detachUncompletedForDeinit()
        //    and delegate.detach(...), consuming the pulled completion reconciles atomically so all
        //    counters return cleanly to baseline once detach resumes (A-S5-63).
        do {
            @MainActor
            final class EngineOwner: SessionChannelOwner {
                let engine: SessionEngine
                init(engine: SessionEngine) { self.engine = engine }
                func handleChannelEvents(_ events: [SessionTransportEvent]) {
                    engine.enqueueExternalEvents(events)
                }
            }

            @MainActor
            final class DelegateBackedAdapter: RFCOMMChannelAdapter {
                let delegate: SessionChannelDelegate
                var onWriteAsync: ((UnsafeMutableRawPointer, UInt16, UnsafeMutableRawPointer) -> Int32)?
                init(delegate: SessionChannelDelegate) { self.delegate = delegate }
                func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32 {
                    onWriteAsync?(ptr, length, refcon) ?? 0
                }
                @discardableResult
                func closeChannel() -> Int32 { 0 }
                func detachAndRelease(uncompletedTokens: [UInt]) {
                    delegate.detach(uncompletedTokens: uncompletedTokens, channelAlreadyClosed: true)
                }
            }

            let held2 = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate2 = SessionChannelDelegate { block in
                held2.withLock { $0.append(block) }
            }
            let adapter2 = DelegateBackedAdapter(delegate: delegate2)
            let engine2 = SessionEngine(profile: .wh1000xm6, logFrames: false)
            var owner2: EngineOwner? = EngineOwner(engine: engine2)
            delegate2.session = owner2
            delegate2.writeTokenOwnership = { [writes = engine2.pendingWrites] in writes.tokenOwnership($0) }
            delegate2.attachToActiveLifecycle()
            engine2.externalEventGate = delegate2
            engine2.attachChannel(adapter2)

            var refBits2: UInt?
            adapter2.onWriteAsync = { _, _, refcon in
                refBits2 = UInt(bitPattern: refcon)
                return 0
            }

            let tx = Task { @MainActor in try await engine2.performRead(.read(Battery.query)) }
            for _ in 0..<40 where refBits2 == nil { try await Task.sleep(for: .milliseconds(5)) }
            let tok2 = try #require(refBits2)

            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    delegate2.rfcommChannelWriteComplete(
                        nil,
                        refcon: UnsafeMutableRawPointer(bitPattern: tok2),
                        status: 0
                    )
                    continuation.resume()
                }
            }

            // Pull the queued write completion while owner2 is alive; verify ownerRetain is returned,
            // then intentionally release both ownerRetain and owner2 before consumption.
            let pulled: [SessionTransportEvent]
            do {
                let result = delegate2.pullPendingTransportEvents()
                #expect(result.ownerRetain === owner2)
                pulled = result.events
            }
            #expect(pulled.count == 1)
            owner2 = nil
            #expect(delegate2.session == nil)

            // Pause teardown between orphan transfer (detachUncompletedForDeinit) and relay registration (detach)!
            let orphaned2 = engine2.pendingWrites.detachUncompletedForDeinit()
            #expect(orphaned2 == [tok2])
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans + 1)
            #expect(StableChannelRelay.activeRelayCount == baseRelays + 1)

            // Consume the pulled event while teardown is paused: MUST record pre-detached completion
            // on the relay instead of silently consuming the orphan without relay coordination!
            engine2.enqueueExternalEvents(pulled)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans + 1)
            #expect(StableChannelRelay.activeRelayCount == baseRelays + 1)

            // Now resume teardown: beginDetachedDrain reconciles tok2 and releases orphan + relay cleanly.
            delegate2.detach(uncompletedTokens: orphaned2, channelAlreadyClosed: true)
            let leftoverBlocks = held2.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in leftoverBlocks { block() }
            engine2.finish(.disconnected, allowDetach: false)
            await #expect(throws: HeadsetError.self) { _ = try await tx.value }

            #expect(StableChannelRelay.activeRelayCount == baseRelays)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
            #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
        }
    }

    @Test("Unknown, zero-refcon, retired, and active-token duplicate failed write completions (coalesced, split-queue, and in-submission) never disconnect a healthy session (A2-S2-10, A-S5-64, N-S5-17-01, N-S5-17-02)")
    func unknownAndDuplicateFailedWriteCompletionsDoNotDisconnectHealthySession() async throws {
        @MainActor
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }

        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        // 1. Retired token, unknown token (0xDEAD_BEEF), and zero-refcon (nil) nonzero failures queued
        //    behind a notification requiring auto-ACK MUST all be ignored on a healthy session.
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var firstRefconBits: UInt?
            var autoAckCount = 0
            var rxSeq: UInt8 = 0
            var replyBatteryOnNext = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                let tok = UInt(bitPattern: refcon)
                if firstRefconBits == nil { firstRefconBits = tok }
                engine?.writeCompleted(token: tok, status: 0)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x01 {
                    autoAckCount += 1
                } else if dec.dataType == 0x0C && dec.body == Battery.query {
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, replyBatteryOnNext ? 0x42 : 0x55, 0x00])
                    rxSeq = 1 - rxSeq
                    var inlineBuf = ack + rep
                    inlineBuf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                }
                return 0
            }

            _ = try await engine.performRead(.read(Battery.query))
            let retiredTok = try #require(firstRefconBits)
            #expect(engine.state.battery?.percent == 85)

            let notif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x25, 0x00, 0x54, 0x00])
            rxSeq = 1 - rxSeq
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = notif
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    delegate.rfcommChannelWriteComplete(
                        nil,
                        refcon: UnsafeMutableRawPointer(bitPattern: retiredTok),
                        status: -536870212
                    )
                    delegate.rfcommChannelWriteComplete(
                        nil,
                        refcon: UnsafeMutableRawPointer(bitPattern: 0xDEAD_BEEF),
                        status: -536870212
                    )
                    delegate.rfcommChannelWriteComplete(
                        nil,
                        refcon: nil,
                        status: -536870212
                    )
                    continuation.resume()
                }
            }

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }

            #expect(!engine.closed)
            #expect(autoAckCount >= 1)
            #expect(engine.state.battery?.percent == 84)

            replyBatteryOnNext = true
            _ = try await engine.performRead(.read(Battery.query))
            #expect(!engine.closed)
            #expect(engine.state.battery?.percent == 66)
            _ = owner
        }

        // 2. Active-token COALESCED [notif, success(T), duplicateFailure(T)] queued together off-main
        //    while T is still active in PendingChannelWrites MUST keep the session healthy.
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var activeTok: UInt?
            var querySeq: UInt8?
            var autoAckCount = 0
            var rxSeq: UInt8 = 0
            var completeNextReadsInline = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                let tok = UInt(bitPattern: refcon)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x01 {
                    autoAckCount += 1
                    engine?.writeCompleted(token: tok, status: 0)
                } else if dec.dataType == 0x0C && dec.body == Battery.query {
                    if completeNextReadsInline {
                        engine?.writeCompleted(token: tok, status: 0)
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 0x4A, 0x00])
                        rxSeq = 1 - rxSeq
                        var inlineBuf = ack + rep
                        inlineBuf.withUnsafeMutableBytes { raw in
                            delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                        }
                    } else {
                        // Leave activeTok UNCOMPLETED so it remains `.active` when coalesced batch arrives!
                        activeTok = tok
                        querySeq = dec.seq
                    }
                }
                return 0
            }

            let tx = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            for _ in 0..<40 where activeTok == nil { try await Task.sleep(for: .milliseconds(5)) }
            let tok = try #require(activeTok)
            let seq = try #require(querySeq)
            #expect(engine.pendingWrites.containsActiveToken(tok))

            let replyChunk = testRawFrame(dataType: 0x01, sequence: 1 - seq, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 0x51, 0x00])
            rxSeq = 1 - rxSeq
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = replyChunk
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    delegate.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tok), status: 0)
                    delegate.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tok), status: -536870212)
                    continuation.resume()
                }
            }

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }

            _ = try await tx.value
            #expect(!engine.closed)
            #expect(autoAckCount == 1)
            #expect(!engine.pendingWrites.containsActiveToken(tok))
            #expect(engine.state.battery?.percent == 81)

            completeNextReadsInline = true
            _ = try await engine.performRead(.read(Battery.query))
            #expect(!engine.closed)
            #expect(engine.state.battery?.percent == 74)
            _ = owner
        }

        // 3. Active-token SPLIT-QUEUE (N-S5-17-01): [notif1 + notif2, success(T)] pulled into
        //    engine.pendingTransportEvents; while T is STILL active and success(T) sits unpopped in
        //    pendingTransportEvents, an off-main duplicate failure(T) arrives inside autoAck1 BEFORE
        //    autoAck2 checks hasPendingTerminalEvent -> MUST stay connected and send BOTH auto-ACKs!
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var activeTok: UInt?
            var querySeq: UInt8?
            var autoAckCount = 0
            var duplicateInjectedWhileActive = false
            var rxSeq: UInt8 = 0
            var completeNextReadsInline = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                let tok = UInt(bitPattern: refcon)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x01 {
                    autoAckCount += 1
                    engine?.writeCompleted(token: tok, status: 0)
                    if autoAckCount == 1, let liveTok = activeTok, let engine {
                        // Prove liveTok is STILL active while its success(T) sits unpopped in engine.pendingTransportEvents!
                        #expect(engine.pendingWrites.containsActiveToken(liveTok))
                        let done = DispatchSemaphore(value: 0)
                        DispatchQueue.global(qos: .userInitiated).async {
                            delegate.rfcommChannelWriteComplete(
                                nil,
                                refcon: UnsafeMutableRawPointer(bitPattern: liveTok),
                                status: -536870212
                            )
                            done.signal()
                        }
                        #expect(done.wait(timeout: .now() + 2.0) == .success)
                        duplicateInjectedWhileActive = true
                    }
                } else if dec.dataType == 0x0C && dec.body == Battery.query {
                    if completeNextReadsInline {
                        engine?.writeCompleted(token: tok, status: 0)
                        let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                        let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 0x4C, 0x00])
                        rxSeq = 1 - rxSeq
                        var inlineBuf = ack + rep
                        inlineBuf.withUnsafeMutableBytes { raw in
                            delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                        }
                    } else {
                        activeTok = tok
                        querySeq = dec.seq
                    }
                }
                return 0
            }

            let tx = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            for _ in 0..<40 where activeTok == nil { try await Task.sleep(for: .milliseconds(5)) }
            let tok = try #require(activeTok)
            let seq = try #require(querySeq)

            // Two valid command frames in the first data chunk so autoAck1 injects off-main duplicate
            // failure(tok) strictly BEFORE autoAck2 checks hasPendingTerminalEvent!
            let twoNotifChunk = testRawFrame(dataType: 0x01, sequence: 1 - seq, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 0x52, 0x00])
                + testRawFrame(dataType: 0x0C, sequence: 1 - rxSeq, body: [0x25, 0x00, 0x53, 0x00])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = twoNotifChunk
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    delegate.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tok), status: 0)
                    continuation.resume()
                }
            }

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }
            let extraBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in extraBlocks { block() }

            _ = try await tx.value
            #expect(duplicateInjectedWhileActive)
            #expect(!engine.closed)
            #expect(autoAckCount == 2)
            #expect(!engine.pendingWrites.containsActiveToken(tok))
            #expect(engine.state.battery?.percent == 83)

            completeNextReadsInline = true
            _ = try await engine.performRead(.read(Battery.query))
            #expect(!engine.closed)
            #expect(engine.state.battery?.percent == 76)
            _ = owner
        }

        // 4. Active-token IN-SUBMISSION split-queue (A-S5-64): during writeAsync of a pumped request
        //    (inSyncWriteSubmission == true && isDrainingTransport == true), deliver inline success(T)
        //    through the actual SessionChannelDelegate (moving success(T) into engine.pendingTransportEvents
        //    while T stays active), then deliver off-main duplicate failure(T) BEFORE writeAsync returns
        //    -> endRequestSubmission() MUST remain nil and the session MUST stay healthy!
        do {
            let delegate = SessionChannelDelegate()
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var firstTok: UInt?
            var firstSeq: UInt8?
            var injectedDuringSubmission = false
            var rxSeq: UInt8 = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                let tok = UInt(bitPattern: refcon)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x01 {
                    engine?.writeCompleted(token: tok, status: 0)
                } else if dec.dataType == 0x0C && dec.body == Battery.query {
                    // Leave firstTok uncompleted until request 2's writeAsync runs!
                    firstTok = tok
                    firstSeq = dec.seq
                } else if dec.dataType == 0x0C && dec.body == DSEE.query {
                    // Request 2 is pumped inside drainTransportLoop while inSyncWriteSubmission == true!
                    if let activeT = firstTok, let engine {
                        // Deliver success(activeT) inline through the ACTUAL delegate on MainActor ->
                        // moves into engine.pendingTransportEvents while activeT stays `.active`!
                        delegate.rfcommChannelWriteComplete(
                            nil,
                            refcon: UnsafeMutableRawPointer(bitPattern: activeT),
                            status: 0
                        )
                        #expect(engine.pendingWrites.containsActiveToken(activeT))
                        // Now deliver off-main duplicate failure(activeT) BEFORE writeAsync returns!
                        let done = DispatchSemaphore(value: 0)
                        DispatchQueue.global(qos: .userInitiated).async {
                            delegate.rfcommChannelWriteComplete(
                                nil,
                                refcon: UnsafeMutableRawPointer(bitPattern: activeT),
                                status: -536870212
                            )
                            done.signal()
                        }
                        #expect(done.wait(timeout: .now() + 2.0) == .success)
                        injectedDuringSubmission = true
                    }
                    engine?.writeCompleted(token: tok, status: 0)
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    let rep = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0xE7, 0x01, 0x01])
                    rxSeq = 1 - rxSeq
                    var inlineBuf = ack + rep
                    inlineBuf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                }
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            let tx2 = Task { @MainActor in try await engine.performRead(.read(DSEE.query)) }
            for _ in 0..<40 where firstSeq == nil || engine.conversation.pendingCount < 2 {
                try await Task.sleep(for: .milliseconds(5))
            }
            let seq1 = try #require(firstSeq)
            let reply1 = testRawFrame(dataType: 0x01, sequence: 1 - seq1, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x23, 0x00, 0x57, 0x00])
            rxSeq = 1 - rxSeq
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = reply1
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            _ = try await tx1.value
            _ = try await tx2.value
            #expect(injectedDuringSubmission)
            #expect(!engine.closed)
            #expect(engine.state.battery?.percent == 87)
            #expect(engine.state.dsee == true)
            if let tok1 = firstTok {
                #expect(!engine.pendingWrites.containsActiveToken(tok1))
            }
            _ = owner
        }

        #expect(StableChannelRelay.activeRelayCount == baseRelays)
        #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
        #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
    }

    @Test("Overlapping off-main data callbacks preserve exact arrival order for narrowing EQ capability and contradictory DSEE notifications (A-S5-66)")
    func overlappingOffMainDataCallbacksPreserveArrivalOrderForEQAndDSEE() async throws {
        @MainActor
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }

        // 1. Narrowing EQ capability: older callback (slot 1) allows preset 0x30 and pauses at barrier;
        //    newer callback (slot 2) removes preset 0x30 and publishes FIRST. Ordered slot draining
        //    MUST deliver [slot 1, slot 2] so the narrowed restriction wins with ZERO unauthorized setters!
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var eqSetterWriteCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                if let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C, dec.body.first == 0x58 {
                    eqSetterWriteCount += 1
                }
                return 0
            }

            let broaderCap = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x51, 0x04, 0x0A, 0x0D, 0x02, 0x00, 0x00, 0x30, 0x00])
            let narrowedCap = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x51, 0x04, 0x0A, 0x0D, 0x01, 0x00, 0x00])

            let slot1Entered = DispatchSemaphore(value: 0)
            let slot1Release = DispatchSemaphore(value: 0)
            let slot1Done = DispatchSemaphore(value: 0)
            let slot2Done = DispatchSemaphore(value: 0)

            delegate.beforePublishOffMainDataSlotForTest = { slotID in
                if slotID == 1 {
                    slot1Entered.signal()
                    _ = slot1Release.wait(timeout: .now() + 2.0)
                }
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var buf = broaderCap
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                slot1Done.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(slot1Entered.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }

            // Callback 2 (narrower capability removing preset 0x30) reserves slot 2 and publishes BEFORE slot 1!
            DispatchQueue.global(qos: .userInitiated).async {
                var buf = narrowedCap
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                slot2Done.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(slot2Done.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }

            // While slot 1 is still unpublished, NOTHING may drain ahead of it!
            let prematureCount = heldBlocks.withLock { $0.count }
            #expect(prematureCount == 0)

            // Release slot 1 -> contiguous ready prefix [broaderCap, narrowedCap] drains in arrival order!
            slot1Release.signal()
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(slot1Done.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }
            delegate.beforePublishOffMainDataSlotForTest = nil

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }

            let liveCap = try #require(engine.verifiedLiveEqualizerCapability)
            #expect(!liveCap.presets.contains { $0.code == 0x30 })
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await engine.selectPreset(0x30)
            }
            #expect(eqSetterWriteCount == 0)
            _ = owner
        }

        // 1b. Mixed-thread EQ capability (A-S5-69): older MAIN-THREAD callback (slot 1, allowing 0x30)
        //     reserves its ordered FIFO slot before copying and pauses at the per-slot barrier while
        //     a newer OFF-MAIN callback (slot 2, removing 0x30) publishes first. Ordered slot draining
        //     MUST deliver [slot 1, slot 2] so the narrowed capability wins with ZERO 0x58 setters!
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var eqSetterWriteCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                if let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C, dec.body.first == 0x58 {
                    eqSetterWriteCount += 1
                }
                return 0
            }

            let broaderCap = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x51, 0x04, 0x0A, 0x0D, 0x02, 0x00, 0x00, 0x30, 0x00])
            let narrowedCap = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x51, 0x04, 0x0A, 0x0D, 0x01, 0x00, 0x00])
            let offMainPublished = DispatchSemaphore(value: 0)

            delegate.beforePublishOffMainDataSlotForTest = { slotID in
                if slotID == 1 {
                    #expect(Thread.isMainThread)
                    // While main-thread slot 1 is paused after reserving slot 1 and copying,
                    // run newer off-main slot 2 to completion so it publishes BEFORE slot 1!
                    DispatchQueue.global(qos: .userInitiated).async {
                        #expect(!Thread.isMainThread)
                        var buf = narrowedCap
                        buf.withUnsafeMutableBytes { raw in
                            delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                        }
                        offMainPublished.signal()
                    }
                    #expect(offMainPublished.wait(timeout: .now() + 2.0) == .success)
                    // Slot 2 MUST NOT have scheduled a drain ahead of unpublished slot 1!
                    #expect(heldBlocks.withLock { $0.count } == 0)
                }
            }

            var mainBuf = broaderCap
            mainBuf.withUnsafeMutableBytes { raw in
                delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
            }
            delegate.beforePublishOffMainDataSlotForTest = nil

            let liveCap = try #require(engine.verifiedLiveEqualizerCapability)
            #expect(!liveCap.presets.contains { $0.code == 0x30 })
            await #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
                try await engine.selectPreset(0x30)
            }
            #expect(eqSetterWriteCount == 0)
            _ = owner
        }

        // 2. Contradictory DSEE notifications: callback 1 (slot 1) carries matching confirmation
        //    (confirmAck + E7 01 01) and pauses at barrier; callback 2 (slot 2) carries opposing
        //    notification (E9 01 00) and publishes FIRST. Ordered draining MUST process matching
        //    confirmation FIRST and opposing E9 01 00 SECOND, causing setDSEE(true) to fail .notConfirmed!
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == [0xE8, 0x01, 0x01] {
                    setterSeq = dec.seq
                } else if dec.body == DSEE.query {
                    confirmSeq = dec.seq
                }
                return 0
            }

            let tx = Task { @MainActor in try await engine.setDSEE(true) }
            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let sSeq = try #require(setterSeq)
            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - sSeq, body: [])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = setterAck
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }
            let ackBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in ackBlocks { block() }
            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let cSeq = try #require(confirmSeq)

            let confirmMatchChunk = testRawFrame(dataType: 0x01, sequence: 1 - cSeq, body: [])
                + testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
            let opposingNotifChunk = testRawFrame(dataType: 0x0C, sequence: 1, body: [0xE9, 0x01, 0x00])

            let firstConfirmSlotEntered = DispatchSemaphore(value: 0)
            let firstConfirmSlotRelease = DispatchSemaphore(value: 0)
            let firstConfirmDone = DispatchSemaphore(value: 0)
            let opposingDone = DispatchSemaphore(value: 0)
            let targetSlot = OSAllocatedUnfairLock<UInt64>(initialState: 0)

            delegate.beforePublishOffMainDataSlotForTest = { slotID in
                let shouldHold = targetSlot.withLock { held -> Bool in
                    if held == 0 {
                        held = slotID
                        return true
                    }
                    return false
                }
                if shouldHold {
                    firstConfirmSlotEntered.signal()
                    _ = firstConfirmSlotRelease.wait(timeout: .now() + 2.0)
                }
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var buf = confirmMatchChunk
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                firstConfirmDone.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(firstConfirmSlotEntered.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var buf = opposingNotifChunk
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                opposingDone.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(opposingDone.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }

            #expect(heldBlocks.withLock { $0.count } == 0)
            firstConfirmSlotRelease.signal()
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(firstConfirmDone.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }
            delegate.beforePublishOffMainDataSlotForTest = nil

            let finalBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(finalBlocks.count == 1)
            for block in finalBlocks { block() }

            await #expect(throws: HeadsetError.notConfirmed) { try await tx.value }
            #expect(engine.state.dsee == false)
            _ = owner
        }

        // 3. Inverse DSEE scheduling (A-S5-70): callback 1 (matching confirmAck + E7 01 01) publishes
        //    ready and DRAINS while callback 2 (opposing E9 01 00) has reserved its slot and stays
        //    unpublished at the barrier! Settlement MUST defer until callback 2 publishes, with NO
        //    premature success, NO subsequent setter submitted, and final DSEE state == false!
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            var setter2Submitted = false
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == [0xE8, 0x01, 0x01] {
                    setterSeq = dec.seq
                } else if dec.body == DSEE.query {
                    confirmSeq = dec.seq
                } else if dec.body == [0xE8, 0x01, 0x00] {
                    setter2Submitted = true
                }
                return 0
            }

            var tx1Settled = false
            let tx1 = Task { @MainActor in
                defer { tx1Settled = true }
                try await engine.setDSEE(true)
            }
            let tx2 = Task { @MainActor in try await engine.setDSEE(false) }
            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let sSeq = try #require(setterSeq)
            let setterAck = testRawFrame(dataType: 0x01, sequence: 1 - sSeq, body: [])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = setterAck
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }
            let ackBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in ackBlocks { block() }
            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let cSeq = try #require(confirmSeq)

            let confirmMatchChunk = testRawFrame(dataType: 0x01, sequence: 1 - cSeq, body: [])
                + testRawFrame(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01])
            let opposingNotifChunk = testRawFrame(dataType: 0x0C, sequence: 1, body: [0xE9, 0x01, 0x00])

            // Callback 1 (matching confirmation) publishes ready first (held in heldBlocks).
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = confirmMatchChunk
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            // Callback 2 (opposing E9 01 00) reserves its slot and PAUSES BEFORE PUBLISHING!
            let opposingEntered = DispatchSemaphore(value: 0)
            let opposingRelease = DispatchSemaphore(value: 0)
            let opposingDone = DispatchSemaphore(value: 0)
            delegate.beforePublishOffMainDataSlotForTest = { _ in
                opposingEntered.signal()
                _ = opposingRelease.wait(timeout: .now() + 2.0)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var buf = opposingNotifChunk
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                opposingDone.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(opposingEntered.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }

            // Drain Callback 1's ready matching confirmation WHILE Callback 2 remains unpublished!
            let matchBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(matchBlocks.count == 1)
            for block in matchBlocks { block() }

            try await Task.sleep(for: .milliseconds(30))
            // Confirmation MUST stay deferred (not settled!), coordinator MUST NOT report idle, and ZERO tx2 setter!
            #expect(!tx1Settled)
            #expect(!setter2Submitted)
            #expect(!engine.control.idle())

            // Release Callback 2 -> opposing E9 01 00 drains, updates state.dsee = false, then flushes deferred settlement -> .notConfirmed!
            opposingRelease.signal()
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(opposingDone.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }
            delegate.beforePublishOffMainDataSlotForTest = nil
            let opposingBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(opposingBlocks.count == 1)
            for block in opposingBlocks { block() }

            await #expect(throws: HeadsetError.notConfirmed) { try await tx1.value }
            await #expect(throws: HeadsetError.notConfirmed) { try await tx2.value }
            #expect(!setter2Submitted)
            #expect(engine.state.dsee == false)
            _ = owner
        }

        // 4. Coordinated action confirmation (HeadsetCoordinator, A-S5-70): an unpublished opposing
        //    noise notification holds coordinated confirmation settlement until it drains so
        //    HeadsetCoordinator cannot treat the read as settled before seeing the contradiction!
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var querySeq: UInt8?
            var noiseWrites: [[UInt8]] = []
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                if dec.body == NoiseControl.query {
                    if noiseWrites.isEmpty {
                        // Start in noise cancelling so action.start() must issue a real setter.
                        let nc = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x67, 0x19, 1, 1, 0, 0, 12, 0, 0])
                        Task { @MainActor in engine?.received(ack + nc) }
                    } else {
                        querySeq = dec.seq
                    }
                } else if dec.body.first == 0x68 {
                    noiseWrites.append(dec.body)
                    Task { @MainActor in engine?.received(ack) }
                }
                return 0
            }

            let action = HeadsetAction(
                coordinator: engine.control,
                noise: NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 12),
                preset: nil,
                dsee: nil,
                hold: false,
                isCurrent: { true }
            )
            defer { engine.control.release(action) }
            var actionSettled = false
            let actionTask = Task { @MainActor in
                defer { actionSettled = true }
                try await action.start()
            }
            for _ in 0..<40 where querySeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let qSeq = try #require(querySeq)
            try #require(noiseWrites == [[0x68, 0x19, 1, 1, 1, 0, 12, 0, 0]])
            try #require(action.changed && action.failure == nil)

            let ambientReply = testRawFrame(dataType: 0x01, sequence: 1 - qSeq, body: [])
                + testRawFrame(dataType: 0x0C, sequence: 1, body: [0x67, 0x19, 1, 1, 1, 0, 12, 0, 0])
            let opposingNCNotif = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x69, 0x19, 1, 1, 0, 0, 12, 0, 0])

            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = ambientReply
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }

            let opposingEntered = DispatchSemaphore(value: 0)
            let opposingRelease = DispatchSemaphore(value: 0)
            let opposingDone = DispatchSemaphore(value: 0)
            delegate.beforePublishOffMainDataSlotForTest = { _ in
                opposingEntered.signal()
                _ = opposingRelease.wait(timeout: .now() + 2.0)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var buf = opposingNCNotif
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                opposingDone.signal()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(opposingEntered.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }

            let replyBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in replyBlocks { block() }
            try await Task.sleep(for: .milliseconds(30))
            // Coordinated confirmation read MUST stay deferred and `control.idle()` MUST stay false while opposing NC is unpublished!
            #expect(!actionSettled)
            #expect(action.failure == nil)
            #expect(!action.ready)
            #expect(engine.state.noise?.mode == .ambient)
            #expect(!engine.control.idle())

            opposingRelease.signal()
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    #expect(opposingDone.wait(timeout: .now() + 2.0) == .success)
                    continuation.resume()
                }
            }
            delegate.beforePublishOffMainDataSlotForTest = nil
            let tailBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in tailBlocks { block() }

            await #expect(throws: ActionFailure.conflict) { try await actionTask.value }
            #expect(actionSettled)
            #expect(action.failure == .conflict)
            #expect(!action.ready)
            #expect(noiseWrites.count == 1)
            #expect(engine.state.noise?.mode == .noiseCancelling)
            _ = owner
        }
    }

    @Test("Unowned future tokens behind auto-ACK and cross-relay detached write completions never release unrelated pinned buffers (A-S5-67, A-S5-72)")
    func unownedAndCrossRelayWriteCompletionsNeverReleaseUnrelatedBuffers() async throws {
        @MainActor
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }

        enum PinnedOwnershipError: Error, Equatable {
            case unowned, stillOwned
        }

        // Terminating ownership guard before any raw pointer dereference (A-S5-72).
        func verifiedPinnedBytes(
            isOwned: Bool,
            ptr: UnsafeMutableRawPointer?,
            count: Int
        ) throws -> [UInt8] {
            guard isOwned else { throw PinnedOwnershipError.unowned }
            let livePtr = try #require(ptr)
            return Array(UnsafeRawBufferPointer(start: livePtr, count: count))
        }

        func requireReleasedBuffer(isOwned: Bool) throws {
            guard !isOwned else { throw PinnedOwnershipError.stillOwned }
            // Even if the guard regresses, a read here is safe and fails the throws assertion.
            var sentinel: UInt64 = 0
            _ = withUnsafeMutableBytes(of: &sentinel) { bytes in
                #expect(throws: PinnedOwnershipError.unowned) {
                    _ = try verifiedPinnedBytes(isOwned: isOwned, ptr: bytes.baseAddress, count: bytes.count)
                }
            }
        }

        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        // 1. Future unallocated token queued behind a notification whose auto-ACK subsequently receives
        //    that exact token MUST be dropped at admission so the auto-ACK buffer stays pinned until genuine completion.
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)

            var probeTok: UInt?
            var captureNextAck = false
            var ackTok: UInt?
            var ackPtr: UnsafeMutableRawPointer?
            var ackBytes: [UInt8] = []
            defer {
                if let tok = ackTok, engine.pendingWrites.containsActiveToken(tok) {
                    engine.writeCompleted(token: tok, status: 0)
                }
                adapter.tearDown(engine: engine)
            }
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                let tok = UInt(bitPattern: refcon)
                guard let dec = testDecodeOutgoingBody(bytes) else { return 0 }
                if dec.dataType == 0x0C && dec.body == Battery.query {
                    probeTok = tok
                    engine?.writeCompleted(token: tok, status: 0)
                    let ack = testRawFrame(dataType: 0x01, sequence: 1 - dec.seq, body: [])
                    let rep = testRawFrame(dataType: 0x0C, sequence: 0, body: [0x23, 0x00, 0x50, 0x00])
                    var inlineBuf = ack + rep
                    inlineBuf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                } else if dec.dataType == 0x01 {
                    if captureNextAck && ackTok == nil {
                        // Do NOT complete the notification's auto-ACK yet! Keep its buffer pinned!
                        ackTok = tok
                        ackPtr = ptr
                        ackBytes = bytes
                    } else {
                        engine?.writeCompleted(token: tok, status: 0)
                    }
                }
                return 0
            }

            _ = try await engine.performRead(.read(Battery.query))
            let lastCompletedTok = try #require(probeTok)
            captureNextAck = true
            // One Battery query + one reply auto-ACK were allocated; the very next allocation is lastCompletedTok + 2!
            let futureTok = lastCompletedTok &+ 2
            let notif = testRawFrame(dataType: 0x0C, sequence: 1, body: [0x25, 0x00, 0x55, 0x00])
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = notif
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    // Queue a bogus completion bearing the exact future token that the auto-ACK will receive!
                    delegate.rfcommChannelWriteComplete(
                        nil,
                        refcon: UnsafeMutableRawPointer(bitPattern: futureTok),
                        status: 0
                    )
                    continuation.resume()
                }
            }

            let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            #expect(blocks.count == 1)
            for block in blocks { block() }

            let allocatedAckTok = try #require(ackTok)
            #expect(allocatedAckTok == futureTok)
            try #require(engine.pendingWrites.inFlightCount == 1)
            let observedAckBytes = try verifiedPinnedBytes(
                isOwned: engine.pendingWrites.containsActiveToken(allocatedAckTok),
                ptr: ackPtr,
                count: ackBytes.count
            )
            #expect(observedAckBytes == ackBytes)

            // Genuine completion now releases the auto-ACK buffer cleanly.
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    delegate.rfcommChannelWriteComplete(
                        nil,
                        refcon: UnsafeMutableRawPointer(bitPattern: allocatedAckTok),
                        status: 0
                    )
                    continuation.resume()
                }
            }
            let genuineBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list
                list.removeAll()
                return copy
            }
            for block in genuineBlocks { block() }
            #expect(engine.pendingWrites.inFlightCount == 0)
            // Prove that once released, the ownership guard throws BEFORE dereferencing raw memory (A-S5-72).
            try requireReleasedBuffer(isOwned: engine.pendingWrites.containsActiveToken(allocatedAckTok))
            _ = owner
        }

        // 2. Two independent detached relays (A and B) plus an unrelated live PendingChannelWrites (C):
        //    delivering Relay A's detached token to Relay B or calling C.complete(token: tokA) MUST
        //    leave Relay A's pinned orphan buffer intact until Relay A itself receives tokA!
        do {
            let writesA = PendingChannelWrites()
            let writesB = PendingChannelWrites()
            let writesC = PendingChannelWrites()
            let delegateA = SessionChannelDelegate()
            let delegateB = SessionChannelDelegate()
            delegateA.writeTokenOwnership = { [writesA] in writesA.tokenOwnership($0) }
            delegateB.writeTokenOwnership = { [writesB] in writesB.tokenOwnership($0) }
            delegateA.attachToActiveLifecycle()
            delegateB.attachToActiveLifecycle()

            let bytesA: [UInt8] = [0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x56, 0x00, 0x62, 0x3C]
            let bytesB: [UInt8] = [0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0xE6, 0x01, 0xF3, 0x3C]
            var ptrA: UnsafeMutableRawPointer?
            var ptrB: UnsafeMutableRawPointer?
            let tokA = try writesA.submit(bytesA) { ptr, _, _ in ptrA = ptr; return 0 }
            let tokB = try writesB.submit(bytesB) { ptr, _, _ in ptrB = ptr; return 0 }

            let orphanedA = writesA.detachUncompletedForDeinit()
            let orphanedB = writesB.detachUncompletedForDeinit()
            #expect(orphanedA == [tokA])
            #expect(orphanedB == [tokB])
            delegateA.detach(uncompletedTokens: orphanedA, channelAlreadyClosed: true)
            delegateB.detach(uncompletedTokens: orphanedB, channelAlreadyClosed: true)
            defer {
                if PendingChannelWrites.containsDetachedOrphan(token: tokA) {
                    delegateA.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tokA), status: 0)
                }
                if PendingChannelWrites.containsDetachedOrphan(token: tokB) {
                    delegateB.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tokB), status: 0)
                }
            }

            try #require(StableChannelRelay.activeRelayCount == baseRelays + 2)
            try #require(PendingChannelWrites.retainedOrphanCount == baseOrphans + 2)

            // Cross-relay detached completion + unrelated live pool complete() + deinit-window cross-relay call:
            delegateB.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tokA), status: 0)
            #expect(!delegateB.relay.recordWriteCompleteDuringOwnerDeinit(token: tokA))
            #expect(!writesC.complete(token: tokA))

            // Require exact relay and orphan ownership BEFORE dereferencing either captured raw pointer (A-S5-72).
            try #require(StableChannelRelay.activeRelayCount == baseRelays + 2)
            try #require(PendingChannelWrites.retainedOrphanCount == baseOrphans + 2)
            let observedA = try verifiedPinnedBytes(
                isOwned: PendingChannelWrites.containsDetachedOrphan(token: tokA),
                ptr: ptrA,
                count: bytesA.count
            )
            let observedB = try verifiedPinnedBytes(
                isOwned: PendingChannelWrites.containsDetachedOrphan(token: tokB),
                ptr: ptrB,
                count: bytesB.count
            )
            #expect(observedA == bytesA)
            #expect(observedB == bytesB)

            // Genuine completions on each owning relay finalize both cleanly to baseline.
            delegateA.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tokA), status: 0)
            delegateB.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tokB), status: 0)
            #expect(StableChannelRelay.activeRelayCount == baseRelays)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
            #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
            // Prove that premature/completed orphan ownership fails BEFORE any raw-memory read (A-S5-72).
            try requireReleasedBuffer(isOwned: PendingChannelWrites.containsDetachedOrphan(token: tokA))
        }
    }

    @Test("Off-main deinit pause between detachUncompletedForDeinit and delegate.detach blocks post-deinit writes and prevents premature relay finalization (N-S5-18-01)")
    func offMainDeinitPauseBlocksPostDeinitWritesAndPreventsPrematureRelayFinalization() async throws {
        @MainActor
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }

        @MainActor
        final class DelegateBackedAdapter: RFCOMMChannelAdapter {
            let delegate: SessionChannelDelegate
            var onWriteAsync: ((UnsafeMutableRawPointer, UInt16, UnsafeMutableRawPointer) -> Int32)?
            init(delegate: SessionChannelDelegate) { self.delegate = delegate }
            func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32 {
                onWriteAsync?(ptr, length, refcon) ?? 0
            }
            @discardableResult
            func closeChannel() -> Int32 { 0 }
            func detachAndRelease(uncompletedTokens: [UInt]) {
                delegate.detach(uncompletedTokens: uncompletedTokens, channelAlreadyClosed: true)
            }
        }

        let baselineCount = PendingChannelWrites.reservedTotalCount
        let baselineOrphanBytes = PendingChannelWrites.retainedOrphanBytes
        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        // 1. Trigger A: engine.finish(.timedOut, allowDetach: true) runs during pause between
        //    detachUncompletedForDeinit() and delegate.detach(uncompletedTokens:) -> relay MUST stay
        //    attached with tok1 retained until genuine writeComplete(tok1) arrives!
        do {
            let delegate = SessionChannelDelegate()
            delegate.attachToActiveLifecycle()
            let adapter = DelegateBackedAdapter(delegate: delegate)
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)

            var refBits: UInt?
            adapter.onWriteAsync = { _, _, refcon in
                refBits = UInt(bitPattern: refcon)
                return 0
            }

            let tx = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            for _ in 0..<40 where refBits == nil { try await Task.sleep(for: .milliseconds(5)) }
            let tok1 = try #require(refBits)

            let writes = engine.pendingWrites
            let transferring = DispatchSemaphore(value: 0)
            let resumeTransfer = DispatchSemaphore(value: 0)
            let transfer = Task.detached {
                writes.detachUncompletedForDeinit {
                    transferring.signal()
                    #expect(resumeTransfer.wait(timeout: .now() + 5) == .success)
                }
            }
            let entered = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: transferring.wait(timeout: .now() + 5) == .success)
                }
            }
            // A finish at this boundary must be unable to publish the relay before storage exists.
            let canSnapshot = writes.canReadTeardownSnapshotForTest
            resumeTransfer.signal()
            let orphaned = await transfer.value
            #expect(entered)
            #expect(!canSnapshot)
            #expect(writes.canReadTeardownSnapshotForTest)
            #expect(orphaned == [tok1])
            #expect(engine.pendingWrites.inFlightCount == 0)
            #expect(engine.pendingWrites.isDetachedForTeardown)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans + 1)
            #expect(StableChannelRelay.activeRelayCount == baseRelays + 1)

            // Concurrent @MainActor timeout/finish during the pause MUST pass [tok1] (never [])!
            engine.finish(.timedOut, allowDetach: true)
            #expect(StableChannelRelay.activeRelayCount == baseRelays + 1)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans + 1)
            #expect(PendingChannelWrites.containsDetachedOrphan(token: tok1))

            // Off-main deinit resumes delegate.detach(uncompletedTokens: [tok1]): idempotent!
            delegate.detach(uncompletedTokens: orphaned, channelAlreadyClosed: true)
            #expect(StableChannelRelay.activeRelayCount == baseRelays + 1)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans + 1)

            // Genuine late completion now releases tok1 and finalizes the relay cleanly.
            delegate.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tok1), status: 0)
            await #expect(throws: HeadsetError.timedOut) { _ = try await tx.value }
            #expect(StableChannelRelay.activeRelayCount == baseRelays)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
            #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
            #expect(PendingChannelWrites.reservedTotalCount == baselineCount)
            #expect(PendingChannelWrites.retainedOrphanBytes == baselineOrphanBytes)
            _ = owner
        }

        // 2. Trigger B: pendingWrites.submit and engine.performRead during the pause between
        //    detachUncompletedForDeinit() and delegate.detach(uncompletedTokens:) MUST fail closed
        //    with .tornDown / .disconnected and ZERO post-deinit writeAsync transmissions!
        do {
            let delegate = SessionChannelDelegate()
            delegate.attachToActiveLifecycle()
            let adapter = DelegateBackedAdapter(delegate: delegate)
            let engine = SessionEngine(profile: .wh1000xm6, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)

            var refBits: UInt?
            var postDeinitWriteCount = 0
            var pauseActive = false
            adapter.onWriteAsync = { _, _, refcon in
                if pauseActive {
                    postDeinitWriteCount += 1
                    return 0
                }
                refBits = UInt(bitPattern: refcon)
                return 0
            }

            let tx1 = Task { @MainActor in try await engine.performRead(.read(Battery.query)) }
            for _ in 0..<40 where refBits == nil { try await Task.sleep(for: .milliseconds(5)) }
            let tok1 = try #require(refBits)

            let orphaned = engine.pendingWrites.detachUncompletedForDeinit()
            #expect(orphaned == [tok1])
            pauseActive = true

            // Direct submit during pause MUST throw .tornDown with zero send() calls!
            var directSendCalled = false
            #expect(throws: PendingChannelWrites.SubmitError.tornDown) {
                _ = try engine.pendingWrites.submit([0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x56, 0x00, 0x62, 0x3C]) { _, _, _ in
                    directSendCalled = true
                    return 0
                }
            }
            #expect(!directSendCalled)

            // Engine request during pause MUST fail closed with ZERO post-deinit writeAsync transmissions!
            let tx2 = Task { @MainActor in try await engine.performRead(.read(DSEE.query)) }
            engine.finish(.disconnected, allowDetach: true)
            await #expect(throws: HeadsetError.self) { _ = try await tx1.value }
            await #expect(throws: HeadsetError.self) { _ = try await tx2.value }
            #expect(postDeinitWriteCount == 0)

            // Resuming detach + genuine tok1 completion returns all counters cleanly to baseline.
            delegate.detach(uncompletedTokens: orphaned, channelAlreadyClosed: true)
            delegate.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: tok1), status: 0)
            #expect(StableChannelRelay.activeRelayCount == baseRelays)
            #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
            #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
            _ = owner
        }
    }

    @Test("Off-main RFCOMM callbacks deterministically held across detachment bypass live owner and reconcile orphan, relay, and bytes exactly once (W8-03, A-S5-60)")
    func offMainRFCOMMDelegateCallbacksHopSafelyToMainActor() async throws {
        @MainActor
        final class LiveCountingOwner: SessionChannelOwner {
            var eventCount = 0
            func handleChannelEvents(_ events: [SessionTransportEvent]) { eventCount += events.count }
        }

        let baseRelays = StableChannelRelay.activeRelayCount
        let baseOrphans = PendingChannelWrites.retainedOrphanCount
        let baseBytes = PendingChannelWrites.reservedTotalBytes

        let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
        let delegate = SessionChannelDelegate { block in
            heldBlocks.withLock { $0.append(block) }
        }
        // Keep a LIVE owner attached through the entire race so owner-deinit fallback CANNOT mask a missing re-check.
        let liveOwner = LiveCountingOwner()
        delegate.session = liveOwner
        delegate.attachToActiveLifecycle()

        let writes = PendingChannelWrites()
        delegate.writeTokenOwnership = { [writes] in writes.tokenOwnership($0) }
        var capturedRefcon: UnsafeMutableRawPointer?
        let token = try writes.submit([0x3E, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x02, 0x56, 0x00, 0x62, 0x3C]) { _, _, refcon in
            capturedRefcon = refcon
            return 0
        }

        // Fire all 4 RFCOMM callbacks on a real background queue BEFORE detach; scheduleOffMain holds their
        // unified MainActor drain deterministically so NONE execute before detach completes.
        let refconBits = capturedRefcon.map { UInt(bitPattern: $0) } ?? 0
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                #expect(!Thread.isMainThread)
                var sampleByte: UInt8 = 0x3E
                withUnsafeMutableBytes(of: &sampleByte) { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: 1)
                }
                delegate.rfcommChannelOpenComplete(nil, status: -536870212)
                delegate.rfcommChannelWriteComplete(nil, refcon: UnsafeMutableRawPointer(bitPattern: refconBits), status: 0)
                delegate.rfcommChannelClosed(nil)
                continuation.resume()
            }
        }

        // Detach on MainActor while the off-main drain is still held and liveOwner is STILL alive!
        let orphaned = writes.detachUncompletedForDeinit()
        #expect(orphaned == [token])
        delegate.detach(uncompletedTokens: orphaned, channelAlreadyClosed: true)

        // Before releasing held drain: orphan and relay MUST still be active, and liveOwner untouched.
        #expect(StableChannelRelay.activeRelayCount == baseRelays + 1)
        #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans + 1)
        #expect(liveOwner.eventCount == 0)

        // Release held drain on MainActor: detached-state reconciliation MUST bypass liveOwner,
        // release the orphan and reserved bytes exactly once, and finalize the relay.
        let blocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
            let copy = list
            list.removeAll()
            return copy
        }
        #expect(blocks.count == 1)
        for block in blocks { block() }

        #expect(liveOwner.eventCount == 0)
        #expect(StableChannelRelay.activeRelayCount == baseRelays)
        #expect(PendingChannelWrites.retainedOrphanCount == baseOrphans)
        #expect(PendingChannelWrites.reservedTotalBytes == baseBytes)
        _ = liveOwner
    }

    @Test("ULT WEAR confirmation survives post-settlement notifications and benign split frames while failing closed on opposing or stalled split frames")
    func ultConfirmationRacesAndSplitFrames() async throws {
        final class EngineOwner: SessionChannelOwner {
            let engine: SessionEngine
            init(engine: SessionEngine) { self.engine = engine }
            func handleChannelEvents(_ events: [SessionTransportEvent]) {
                engine.enqueueExternalEvents(events)
            }
        }
        let ultCapBody: [UInt8] = [
            0x51, 0x03, 0x06, 0x15, 0x0A, 0x0C,
            0x00, 0x00, 0x10, 0x00, 0x11, 0x00, 0x12, 0x00, 0x13, 0x00, 0x14, 0x00,
            0x15, 0x00, 0x16, 0x00, 0x17, 0x00, 0xA0, 0x00, 0xA1, 0x00, 0xA2, 0x00,
        ]
        let initialSetting: [UInt8] = [0x57, 0x03, 0x00, 0x01, 0x06, 10, 10, 10, 10, 10, 10]
        let bassBoostReply: [UInt8] = [0x57, 0x03, 0x16, 0x01, 0x06, 15, 8, 10, 10, 10, 10]
        let bassBoostNotif: [UInt8] = [0x59, 0x03, 0x16, 0x01, 0x06, 15, 8, 10, 10, 10, 10]
        let opposingModeNotif: [UInt8] = [0x59, 0x03, 0x16, 0x02, 0x06, 15, 8, 10, 10, 10, 10]

        // 1. Post-settlement incoming RFCOMM notification during MainActor hop MUST NOT cause false .notConfirmed.
        do {
            let heldBlocks = OSAllocatedUnfairLock<[@MainActor @Sendable () -> Void]>(initialState: [])
            let delegate = SessionChannelDelegate { block in
                heldBlocks.withLock { $0.append(block) }
            }
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            let owner = EngineOwner(engine: engine)
            delegate.session = owner
            delegate.writeTokenOwnership = { [writes = engine.pendingWrites] in writes.tokenOwnership($0) }
            engine.externalEventGate = delegate
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCapBody)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            var readCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    readCount += 1
                    if readCount == 1 { preflightSeq = dec.seq } else { confirmSeq = dec.seq }
                } else if dec.body.first == 0x58 {
                    setterSeq = dec.seq
                }
                return 0
            }

            var txSettled = false
            let tx = Task { @MainActor in
                defer { txSettled = true }
                try await engine.selectPreset(0x16)
            }

            // Answer preflight 56 03.
            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let pSeq = try #require(preflightSeq)
            engine.received(
                testRawFrame(dataType: 0x01, sequence: 1 - pSeq, body: [])
                    + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)
            )
            rxSeq = 1 - rxSeq

            // Answer 58 03 setter ACK.
            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let sSeq = try #require(setterSeq)
            engine.received(testRawFrame(dataType: 0x01, sequence: 1 - sSeq, body: []))

            // Deliver 57 03 confirm reply via off-main delegate, drain it, then immediately inject a
            // follow-up 59 03 notification on the off-main delegate BEFORE the resumed Task runs!
            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let cSeq = try #require(confirmSeq)
            let confirmChunk = testRawFrame(dataType: 0x01, sequence: 1 - cSeq, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostReply)
            rxSeq = 1 - rxSeq
            let followUpNotif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostNotif)
            rxSeq = 1 - rxSeq

            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buf = confirmChunk
                    buf.withUnsafeMutableBytes { raw in
                        delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                    }
                    continuation.resume()
                }
            }
            let confirmBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list; list.removeAll(); return copy
            }
            #expect(confirmBlocks.count == 1)
            for block in confirmBlocks { block() }

            // Inject follow-up 59 03 synchronously via semaphore (NO MainActor await before injection)
            // so `tx` is still waiting on the MainActor ready queue while hasPendingAdmittedData == true!
            let injected = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                var buf = followUpNotif
                buf.withUnsafeMutableBytes { raw in
                    delegate.rfcommChannelData(nil, data: raw.baseAddress, length: raw.count)
                }
                injected.signal()
            }
            let waitSync: (DispatchSemaphore) -> DispatchTimeoutResult = { $0.wait(timeout: .now() + 2.0) }
            #expect(waitSync(injected) == .success)
            #expect(!txSettled)
            #expect(delegate.hasPendingAdmittedData)

            try await tx.value
            #expect(txSettled)
            #expect(engine.state.equalizer?.preset == 0x16)

            // Drain remaining held notification cleanly.
            let tailBlocks = heldBlocks.withLock { list -> [@MainActor @Sendable () -> Void] in
                let copy = list; list.removeAll(); return copy
            }
            for block in tailBlocks { block() }
            _ = owner
        }

        // 2. Benign split trailing frame behind 57 03 confirm reply defers settlement and SUCCEEDS once completed.
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCapBody)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            var readCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    readCount += 1
                    if readCount == 1 { preflightSeq = dec.seq } else { confirmSeq = dec.seq }
                } else if dec.body.first == 0x58 {
                    setterSeq = dec.seq
                }
                return 0
            }

            var settled = false
            let tx = Task { @MainActor in
                defer { settled = true }
                try await engine.selectPreset(0x16)
            }

            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(
                testRawFrame(dataType: 0x01, sequence: 1 - preflightSeq!, body: [])
                    + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)
            )
            rxSeq = 1 - rxSeq

            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(testRawFrame(dataType: 0x01, sequence: 1 - setterSeq!, body: []))

            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let confirmFrame = testRawFrame(dataType: 0x01, sequence: 1 - confirmSeq!, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostReply)
            rxSeq = 1 - rxSeq
            let trailingNotif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostNotif)
            rxSeq = 1 - rxSeq
            let split = trailingNotif.count / 2

            // Deliver complete 57 03 reply + first half of trailing 59 03 notification.
            engine.received(confirmFrame + Array(trailingNotif[..<split]))
            try await Task.sleep(for: .milliseconds(20))
            #expect(engine.conversation.incompleteFrame)
            #expect(!settled)
            #expect(!engine.control.idle())

            // Complete the trailing 59 03 notification -> confirmation MUST succeed!
            engine.received(Array(trailingNotif[split...]))
            try await tx.value
            #expect(engine.state.equalizer?.preset == 0x16)
            #expect(!engine.conversation.incompleteFrame)
        }

        // 3. Opposing split trailing frame behind 57 03 confirm reply (ULT mode flipped) MUST still fail closed!
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCapBody)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            var readCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    readCount += 1
                    if readCount == 1 { preflightSeq = dec.seq } else { confirmSeq = dec.seq }
                } else if dec.body.first == 0x58 {
                    setterSeq = dec.seq
                }
                return 0
            }

            let tx = Task { @MainActor in try await engine.selectPreset(0x16) }

            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(
                testRawFrame(dataType: 0x01, sequence: 1 - preflightSeq!, body: [])
                    + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)
            )
            rxSeq = 1 - rxSeq

            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(testRawFrame(dataType: 0x01, sequence: 1 - setterSeq!, body: []))

            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let confirmFrame = testRawFrame(dataType: 0x01, sequence: 1 - confirmSeq!, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostReply)
            rxSeq = 1 - rxSeq
            let opposingNotif = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: opposingModeNotif)
            rxSeq = 1 - rxSeq
            let split = opposingNotif.count / 2

            engine.received(confirmFrame + Array(opposingNotif[..<split]))
            engine.received(Array(opposingNotif[split...]))
            await #expect(throws: HeadsetError.notConfirmed) { try await tx.value }
            #expect(engine.state.equalizer?.ultMode == 2)
        }

        // 4. Abandoned split trailing frame behind 57 03 confirm reply expires via tick() and fails closed (.notConfirmed).
        do {
            var fakeNow: Double = 100.0
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false, clock: { fakeNow })
            engine.incompleteFrameSettlementTimeout = 0.25
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCapBody)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            var readCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    readCount += 1
                    if readCount == 1 { preflightSeq = dec.seq } else { confirmSeq = dec.seq }
                } else if dec.body.first == 0x58 {
                    setterSeq = dec.seq
                }
                return 0
            }

            var settled = false
            let tx = Task { @MainActor in
                defer { settled = true }
                try await engine.selectPreset(0x16)
            }

            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(
                testRawFrame(dataType: 0x01, sequence: 1 - preflightSeq!, body: [])
                    + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)
            )
            rxSeq = 1 - rxSeq

            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(testRawFrame(dataType: 0x01, sequence: 1 - setterSeq!, body: []))

            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let confirmFrame = testRawFrame(dataType: 0x01, sequence: 1 - confirmSeq!, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostReply)
            rxSeq = 1 - rxSeq

            // Deliver complete 57 03 reply + abandoned partial frame header (never terminated with 0x3C).
            engine.received(confirmFrame + [0x3E, 0x0C, rxSeq])
            #expect(engine.conversation.incompleteFrame)
            #expect(engine.deadlineDriver?.isParked == false)

            // Early tick before deadline must keep settlement deferred and DeadlineDriver armed.
            fakeNow += 0.10
            engine.tick()
            try await Task.sleep(for: .milliseconds(10))
            #expect(!settled)
            #expect(engine.deadlineDriver?.isParked == false)

            // Advancing past deadline expires settlement -> fail closed (.notConfirmed) and re-park driver.
            fakeNow += 0.20
            engine.tick()
            await #expect(throws: HeadsetError.notConfirmed) { try await tx.value }
            #expect(engine.deadlineDriver?.isParked == true)
        }

        // 5. Split trailing frame behind 57 03 confirm reply that turns corrupt (invalid escape)
        //    MUST fail closed immediately WITHOUT waiting for incompleteFrameSettlementTimeout or tick().
        do {
            let fakeNow: Double = 200.0
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false, clock: { fakeNow })
            engine.incompleteFrameSettlementTimeout = 10.0
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCapBody)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            var readCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    readCount += 1
                    if readCount == 1 { preflightSeq = dec.seq } else { confirmSeq = dec.seq }
                } else if dec.body.first == 0x58 {
                    setterSeq = dec.seq
                }
                return 0
            }

            var settled = false
            let tx = Task { @MainActor in
                defer { settled = true }
                try await engine.selectPreset(0x16)
            }

            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(
                testRawFrame(dataType: 0x01, sequence: 1 - preflightSeq!, body: [])
                    + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)
            )
            rxSeq = 1 - rxSeq

            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(testRawFrame(dataType: 0x01, sequence: 1 - setterSeq!, body: []))

            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let confirmFrame = testRawFrame(dataType: 0x01, sequence: 1 - confirmSeq!, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostReply)
            rxSeq = 1 - rxSeq

            // Start a clean split trailing frame -> held.
            engine.received(confirmFrame + [0x3E, 0x0C, rxSeq])
            try await Task.sleep(for: .milliseconds(10))
            #expect(!settled)

            // Feed corrupt escape `[0x3D, 0x2F]` (still no 0x3C) -> currentFrameCorrupt flips true
            // and settlement MUST flush and fail closed immediately with ZERO clock advance!
            engine.received([0x3D, 0x2F])
            await #expect(throws: HeadsetError.notConfirmed) { try await tx.value }
            #expect(engine.deadlineDriver?.isParked == true)
        }

        // 6a. ULT preflight 56 03 with benign split trailing frame defers until completed, then proceeds to 58 03 and succeeds.
        do {
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false)
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCapBody)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var setterSeq: UInt8?
            var confirmSeq: UInt8?
            var readCount = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    readCount += 1
                    if readCount == 1 { preflightSeq = dec.seq } else { confirmSeq = dec.seq }
                } else if dec.body.first == 0x58 {
                    setterSeq = dec.seq
                }
                return 0
            }

            let tx = Task { @MainActor in try await engine.selectPreset(0x16) }

            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let preflightFrame = testRawFrame(dataType: 0x01, sequence: 1 - preflightSeq!, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)
            rxSeq = 1 - rxSeq
            let benignBattery = testRawFrame(dataType: 0x0C, sequence: rxSeq, body: [0x25, 0x00, 80, 0])
            rxSeq = 1 - rxSeq
            let split = benignBattery.count / 2

            // Split trailing battery notification behind preflight 57 03 holds preflight (zero 58 03 sent yet).
            engine.received(preflightFrame + Array(benignBattery[..<split]))
            try await Task.sleep(for: .milliseconds(15))
            #expect(setterSeq == nil)

            // Completing the split frame lets preflight settle and proceed to 58 03 + confirm 56 03!
            engine.received(Array(benignBattery[split...]))
            for _ in 0..<40 where setterSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(testRawFrame(dataType: 0x01, sequence: 1 - setterSeq!, body: []))

            for _ in 0..<40 where confirmSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            engine.received(
                testRawFrame(dataType: 0x01, sequence: 1 - confirmSeq!, body: [])
                    + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: bassBoostReply)
            )
            try await tx.value
            #expect(engine.state.equalizer?.preset == 0x16)
        }

        // 6b. ULT preflight 56 03 with abandoned split trailing frame expires via tick() and fails .notConfirmed with ZERO 58 03 writes.
        do {
            var fakeNow: Double = 300.0
            let adapter = InertAdapter()
            let engine = SessionEngine(profile: .ultWear, logFrames: false, clock: { fakeNow })
            engine.incompleteFrameSettlementTimeout = 0.25
            engine.attachChannel(adapter)
            defer { adapter.tearDown(engine: engine) }

            var rxSeq: UInt8 = 0
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: ultCapBody)); rxSeq = 1 - rxSeq
            engine.received(testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)); rxSeq = 1 - rxSeq

            var preflightSeq: UInt8?
            var setterWrites = 0
            adapter.onWriteAsync = { [weak engine] ptr, len, refcon in
                let bytes = Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
                engine?.writeCompleted(token: UInt(bitPattern: refcon), status: 0)
                guard let dec = testDecodeOutgoingBody(bytes), dec.dataType == 0x0C else { return 0 }
                if dec.body == Equalizer.ultQuery {
                    preflightSeq = dec.seq
                } else if dec.body.first == 0x58 {
                    setterWrites += 1
                }
                return 0
            }

            let tx = Task { @MainActor in try await engine.selectPreset(0x16) }

            for _ in 0..<40 where preflightSeq == nil { try await Task.sleep(for: .milliseconds(5)) }
            let preflightFrame = testRawFrame(dataType: 0x01, sequence: 1 - preflightSeq!, body: [])
                + testRawFrame(dataType: 0x0C, sequence: rxSeq, body: initialSetting)
            rxSeq = 1 - rxSeq

            engine.received(preflightFrame + [0x3E, 0x0C, rxSeq])
            #expect(engine.conversation.incompleteFrame)
            #expect(engine.deadlineDriver?.isParked == false)

            fakeNow += 0.30
            engine.tick()
            await #expect(throws: HeadsetError.notConfirmed) { try await tx.value }
            #expect(setterWrites == 0)
            #expect(engine.deadlineDriver?.isParked == true)
        }
    }

    @Test("ZZZ_Complete transport suite leaves ZERO leaked global relays, orphans, or reserved bytes (A6-S2-10)")
    func completeSuiteLeavesZeroLeakedGlobalState() {
        #expect(StableChannelRelay.activeRelayCount == 0)
        #expect(PendingChannelWrites.retainedOrphanCount == 0)
        #expect(PendingChannelWrites.reservedTotalCount == 0)
        #expect(PendingChannelWrites.reservedTotalBytes == 0)
    }
}
