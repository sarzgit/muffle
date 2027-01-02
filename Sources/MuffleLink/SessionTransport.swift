import BloodBridge
import BloodMuffle
import Foundation
import MuffleWire
import os

private let transportLog = Logger(subsystem: "dev.sarzgit.muffle", category: "traffic")

/// Minimal transport adapter implemented by BOTH production `IOBluetoothRFCOMMChannel` (via
/// `HeadsetSession`) AND inert-channel safety tests so every Stage 2 test exercises the exact
/// same production `SessionEngine` safety boundary, serialization, and buffer lifetime code.
@MainActor
package protocol RFCOMMChannelAdapter: AnyObject {
    func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32
    /// Requests channel close while keeping delegate active until in-flight writes drain.
    /// Returns the actual `IOReturn` (`0` = `kIOReturnSuccess`, `kIOReturnNotOpen`, or error).
    @discardableResult
    func closeChannel() -> Int32
    /// Releases `ChannelLock` and detaches the channel. When `uncompletedTokens` is non-empty,
    /// transfers the channel to a lightweight late-completion delegate so IOBluetooth can still
    /// deliver `rfcommChannelWriteComplete` and release the orphaned pinned buffers (A3-S2-08).
    func detachAndRelease(uncompletedTokens: [UInt])
}

/// Strictly ordered external channel events admitted from `SessionChannelDelegate` (A-S5-58, A-S5-61).
package enum SessionTransportEvent: Sendable {
    case data([UInt8])
    case openComplete(Int32)
    case writeComplete(token: UInt, status: Int32)
    case channelClosed
}

/// Shared ordering coordinator between `SessionChannelDelegate` (off-main callback admission)
/// and `SessionEngine` (main-actor FIFO drain + outgoing request commit) (A-S5-58, A-S5-61, A-S5-62).
@MainActor
package protocol SessionExternalEventGate: AnyObject {
    var hasPendingTerminalEvent: Bool { get }
    /// `true` iff any main-thread or off-main data callback has reserved a FIFO slot or buffered
    /// incoming data that has not yet been drained into `SessionEngine` (A-S5-70).
    var hasPendingAdmittedData: Bool { get }
    /// Pulls the contiguous ready prefix of admitted external events along with the current
    /// admission epoch and a strong owner retention token to hold across consumption (A-S5-63, A-S5-66).
    func pullPendingTransportEvents() -> (events: [SessionTransportEvent], admissionEpoch: UInt64, ownerRetain: AnyObject?)
    func beginRequestSubmission(expectedEpoch: UInt64) -> HeadsetError?
    func endRequestSubmission() -> HeadsetError?
    /// Reconciles relay lifecycle (`channelClosed` latching, detached write/open/close ownership,
    /// and mid-teardown orphan ownership) right before `SessionEngine` consumes `event`. Returns
    /// `true` iff handled exclusively by the relay so `SessionEngine` skips owner-path handling
    /// (A-S5-60, A-S5-62, A-S5-63).
    func consumeRelayLifecycleBeforeEngine(_ event: SessionTransportEvent) -> Bool
    /// Reconciles a write completion whose active slot transferred to detached orphan storage on
    /// this instance between `consumeRelayLifecycleBeforeEngine` and `PendingChannelWrites.complete` (A-S5-63).
    func reconcileDetachedWriteCompletion(token: UInt)
}

/// Shared production protocol, serialization, and safety engine owned by `HeadsetSession`
/// (and tested directly through an inert `RFCOMMChannelAdapter` with zero hardware access).
@MainActor
package final class SessionEngine {
    package private(set) var state = HeadsetState()
    /// Live EQ capability verified strictly from a valid profile-conforming `0x51` packet received
    /// on THIS connection (NEVER populated from `StaticHeadsetCache`, and cleared to `nil` on any
    /// malformed/incompatible `0x51` received on this connection) (A2-S2-03, A3-S2-02).
    package private(set) var verifiedLiveEqualizerCapability: EqualizerCapability?
    package let control = HeadsetCoordinator()
    package private(set) var conversation: Conversation
    package func setStreamAdvanceForTest(_ fn: @escaping PacketStream.StreamAdvanceFn) {
        conversation.setStreamAdvanceForTest(fn)
    }
    package let pendingWrites: PendingChannelWrites
    package private(set) var deadlineDriver: DeadlineDriver?
    package private(set) var closed = false
    package private(set) var closeReason: HeadsetError?
    package private(set) var lastGuardRejection: OutgoingFrameRejection?

    package var profile: DeviceProfile {
        get { conversation.profile }
        set { conversation.profile = newValue }
    }

    package var onStateChange: ((HeadsetState) -> Void)?
    package var onClose: ((HeadsetError) -> Void)?
    package var onBeginWriteDrain: (() -> Void)?
    /// Invoked when `finish` completes draining/detaching.
    package var onDrainedClose: (() -> Void)?

    // Optional test-only fault-injection hooks (strictly nil / default Blood impl in production).
    package var corruptOutgoingFrame: (([UInt8], Conversation.RequestID?) -> [UInt8])?
    package var corruptULTCommand: (([UInt8]) -> [UInt8])?
    package var confirmReadBodyOverride: (([UInt8]) -> [UInt8])?
    package var refreshReadsPlanner: DeviceProfile.RefreshReadsBloodPlanner = DeviceProfile.bloodPlanRefreshReads
    package var profileResolver: (String) -> DeviceProfile? = DeviceProfile.profile(forModel:)
    package typealias HandshakeStepper = @Sendable (UInt8, [UInt8]?) throws -> (step: muffle_core_session_HandshakeStep, query: [UInt8])
    nonisolated package static let bloodHandshakeStepper: HandshakeStepper = { stage, reply in
        let body = reply ?? []
        let hasReply: UInt8 = reply != nil ? 1 : 0
        var outQuery = [UInt8](repeating: 0, count: 4)
        let step = try BloodRuntime.call {
            BloodRuntime.withNonNullInput(body) { inPtr, inLen in
                BloodRuntime.withNonNullOutput(&outQuery) { outPtr, outLen in
                    precondition(UnsafeRawPointer(inPtr) != UnsafeRawPointer(outPtr))
                    return muffle_session_step_handshake(stage, hasReply, inPtr, inLen, outPtr, outLen)
                }
            }
        }
        let qLen = min(Int(step.query_len), outQuery.count)
        return (step, Array(outQuery.prefix(qLen)))
    }
    package var handshakeStepper: HandshakeStepper = SessionEngine.bloodHandshakeStepper
    package var panelReadClassifier: (UInt8, UInt8, UInt8, UInt8) throws -> UInt8 = { profCode, op, sub, hasCache in
        try BloodRuntime.call {
            muffle_session_classify_panel_read(profCode, op, sub, hasCache)
        }
    }

    private struct DeferredSettlement {
        let result: Result<Packet?, Error>
        let completion: (Result<Packet?, Error>) -> Void
        let allowIncompleteDefer: Bool
        var deadline: Double?
    }

    /// Maximum time a confirmation read or ULT preflight read waits for an already-started,
    /// non-corrupt trailing frame split across RFCOMM chunks to finish arriving before failing closed.
    package var incompleteFrameSettlementTimeout: Double = 0.5

    private weak var channel: (any RFCOMMChannelAdapter)?
    private var waiting: [Conversation.RequestID: (Result<Packet?, Error>) -> Void] = [:]
    /// Request IDs whose settlement should wait briefly when a non-corrupt trailing frame is
    /// mid-arrival across RFCOMM chunks (confirmation reads and ULT preflight reads).
    private var incompleteFrameDeferredIDs: Set<Conversation.RequestID> = []
    /// Successful request settlements deferred until all already-admitted incoming data callbacks
    /// (both local `pendingTransportEvents` and unpublished reserved slots in `externalEventGate`)
    /// have drained and updated raw verification state (A-S5-70).
    private var deferredSettlements: [DeferredSettlement] = []
    private var hasUnsettledIncomingData: Bool {
        !pendingTransportEvents.isEmpty || (externalEventGate?.hasPendingAdmittedData ?? false)
    }
    private var writeAuthorizations: [Conversation.RequestID: WriteAuthorization] = [:]
    private var writeAuthMalformedEpoch: [Conversation.RequestID: UInt64] = [:]
    private var writeAuthIntegrityToken: [Conversation.RequestID: ControlAdmissionToken] = [:]
    private var writeAuthInheritedNoiseLevel: [Conversation.RequestID: Int] = [:]
    private var writeAuthEQRevocation: [Conversation.RequestID: (preset: UInt8, all: UInt64, presetEpoch: UInt64)] = [:]
    private var pairedConfirmReadIDs: [Conversation.RequestID: Conversation.RequestID] = [:]
    private var seenAuthorizationOperationIDs: Set<UUID> = []

    // Per-preset EQ revocation generations tracked from initial operation admission across
    // `setterWaiters` and ULT `56 03` preflight suspensions (A8-S2-01, A9-S2-01).
    private var eqAllRevocationEpoch: UInt64 = 0
    private var eqPresetRevocationEpoch: [UInt8: UInt64] = [:]

    // Monotonic transport integrity and noise invalidation epochs carried across model coalescing
    // and setter queues so intervening corruption or noise invalidation always rejects stale edits
    // (A10-S2-01, A10-S2-02, A10-S2-05).
    private var transportIntegrityEpoch: UInt64 = 0
    private var noiseInvalidationEpoch: UInt64 = 0

    // Serializes direct manual setter+confirm transactions with atomic ownership handoff (A2-S2-04, N2-S2-01).
    private var activeSetter = false
    private var setterWaiters: [CheckedContinuation<Void, Error>] = []

    // Full-transaction ULT conflict detector covering BOTH the preflight read AND the write/confirm
    // phases with complete preset + gain validation (A2-S2-02, A3-S2-03).
    private var ultEditObserving = false
    private var ultObservedMode: UInt8?
    private var ultObservedConflict = false

    // Independent raw latest-observation tracking decoupled from display-normalized HeadsetState (A3-S2-04).
    private var latestRawDSEE: (valid: Bool, enabled: Bool)?
    private var latestRawEQ: (valid: Bool, setting: EqualizerSetting?)?
    private var latestRawNoise: (valid: Bool, body: [UInt8])?
    // Monotonic per-malformed-packet epoch scoped to each owning transaction (A5-S2-06):
    // a failed manual transaction can never poison a newly initiated Scene or Quick Listen action.
    private var malformedEpoch: UInt64 = 0

    // Independent model identity consistency tracking (A5-S2-03).
    private var observedModelIdentity: String?
    private var modelIdentityContradicted = false

    // Invocation-local batch safety stack preserved across synchronous reentrant callbacks (A5-S2-01):
    // every `run(_:)` pushes its own `BatchSafetyScope` and pops only its own frame on exit, while
    // `effectiveLiveCapabilityForWrite()` and malformed/identity checks combine ALL active frames.
    private struct BatchSafetyScope {
        var revokedEQCapability = false
        var allowedPresetCeiling: Set<UInt8>?
        var revokedMalformed = false
        var revokedIdentity = false
    }
    private var activeBatchSafetyStack: [BatchSafetyScope] = []

    // Strict FIFO serialization for incoming events + deferred post-drain pumping (A6-S2-01, A6-S2-02, A-S5-58, A-S5-61):
    // synchronous nested callbacks arriving during `writeAsync` append to `pendingTransportEvents`
    // instead of absorbing out of order ahead of outer events, and `conversation.pumpNextTracked`
    // runs ONLY after all already-arrived events (data, write failures, closures) have drained.
    private var isDrainingTransport = false
    private var pendingTransportEvents: [SessionTransportEvent] = []
    private var currentPumpAdmissionEpoch: UInt64 = 0

    private var waitingForWriteDrain = false
    private let drainTimeout: Duration
    private let clock: () -> Double
    private let logFrames: Bool
    private var channelAttached = false

    package init(
        profile: DeviceProfile = .discovery,
        maxInFlightWrites: Int = PendingChannelWrites.defaultMaxInFlight,
        maxRetainedOrphans: Int = PendingChannelWrites.defaultMaxRetainedOrphans,
        maxRetainedOrphanBytes: Int = PendingChannelWrites.defaultMaxRetainedOrphanBytes,
        drainTimeout: Duration = .seconds(3),
        logFrames: Bool = true,
        clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
        deadlineEvaluator: @escaping DeadlineDriver.DeadlineEvaluator = DeadlineDriver.bloodEvaluateDeadline
    ) {
        self.conversation = Conversation(profile: profile, requireLiveEQCapability: true, manualPump: true)
        self.pendingWrites = PendingChannelWrites(
            maxInFlight: maxInFlightWrites,
            maxRetainedOrphans: maxRetainedOrphans,
            maxRetainedOrphanBytes: maxRetainedOrphanBytes
        )
        self.drainTimeout = drainTimeout
        self.logFrames = logFrames
        self.clock = clock
        control.useHardwareRestorePolicy()
        control.idle = { [weak self] in
            guard let self else { return false }
            return !closed && !activeSetter && !conversation.isBroken
                && waiting.isEmpty && deferredSettlements.isEmpty
                && !hasUnsettledIncomingData
                && conversation.pendingCount == 0
        }
        control.incompleteFrame = { [weak self] in self?.conversation.incompleteFrame ?? true }
        control.sendAuthorized = { [weak self] request, auth, completion in
            guard let self, !closed else { return completion(.failure(HeadsetError.disconnected)) }
            enqueue(request, writeAuth: auth, completion: completion)
        }
        self.deadlineDriver = DeadlineDriver(
            evaluateDeadline: deadlineEvaluator,
            onTrap: { [weak self] _ in
                self?.finish(.refused(.malformedCommand(0)), allowDetach: true)
            },
            onFire: { [weak self] in
                self?.tick()
            }
        )
    }

    package func attachChannel(_ adapter: any RFCOMMChannelAdapter) {
        self.channel = adapter
        self.channelAttached = true
        syncDeadline()
    }

    package func setAckEncoder(_ encoder: @escaping @Sendable (Packet) throws -> [UInt8]) {
        conversation.ackEncoder = encoder
    }

    package func setCommandEncoder(_ encoder: @escaping @Sendable ([UInt8], UInt8, DeviceProfile) throws(WireError) -> [UInt8]) {
        conversation.commandEncoder = encoder
    }

    /// True iff a verified, non-malformed, live raw noise observation from this connection backs
    /// `state.noise` with an unclipped ambient level in `1...20` and (on XM6) reproducible
    /// non-adaptive metadata (`raw[7] == 0, raw[8] == 0`), with no active stream corruption
    /// (A8-S2-02, A9-S2-02, A10-S2-03, N10-S2-01).
    package var hasVerifiedLiveNoise: Bool {
        guard !closed, !modelIdentityContradicted,
              !conversation.isBroken, !conversation.incompleteFrame, !conversation.currentFrameCorrupt,
              let sub = profile.noiseSubType,
              let raw = latestRawNoise, raw.valid,
              let current = state.noise else { return false }
        let expectedLen = sub == 0x19 ? 9 : 7
        guard raw.body.count == expectedLen,
              (raw.body[0] == 0x67 || raw.body[0] == 0x69),
              raw.body[1] == sub,
              raw.body[2] == 0x01,
              raw.body[3] <= 1, raw.body[4] <= 1, raw.body[5] <= 1,
              (1...20).contains(raw.body[6]),
              Int(raw.body[6]) == current.ambientLevel else { return false }
        if sub == 0x19 {
            // XM6 firmware 3.1.5 retains the last Ambient Focus on Voice bit inside Cancel/Off
            // reports (`NoiseControl(body:)` preserves it verbatim while `XM6Noise.reproducible`
            // masks it outside Ambient); require reproducibility and match raw fields (A10-S2-03, N10-S2-01).
            guard raw.body[3] == 1 || raw.body[4] == 0,
                  raw.body[7] == 0x00, raw.body[8] == 0x00,
                  let xm6 = XM6Noise(body: raw.body),
                  xm6.reproducible != nil,
                  current.mode == xm6.mode,
                  current.ambientLevel == xm6.level,
                  current.focusOnVoice == xm6.voice else { return false }
        } else {
            let expectedMode: NoiseMode = raw.body[3] == 0 ? .off : (raw.body[4] == 1 ? .ambient : .noiseCancelling)
            guard current.mode == expectedMode,
                  current.focusOnVoice == (raw.body[5] == 1) else { return false }
        }
        return true
    }

    package var latestRawNoiseBody: [UInt8]? {
        hasVerifiedLiveNoise ? latestRawNoise?.body : nil
    }

    private func captureControlAdmission() -> ControlAdmissionToken? {
        guard !closed, !modelIdentityContradicted,
              !conversation.isBroken, !conversation.incompleteFrame, !conversation.currentFrameCorrupt else {
            return nil
        }
        return ControlAdmissionToken(
            integrityEpoch: transportIntegrityEpoch,
            droppedFrames: conversation.droppedFrames,
            malformedEpoch: malformedEpoch,
            noiseInvalidationEpoch: noiseInvalidationEpoch
        )
    }

    private func isIntegrityIntact(since token: ControlAdmissionToken) -> Bool {
        !closed && !modelIdentityContradicted
            && !conversation.isBroken && !conversation.incompleteFrame && !conversation.currentFrameCorrupt
            && transportIntegrityEpoch == token.integrityEpoch
            && conversation.droppedFrames == token.droppedFrames
            && malformedEpoch == token.malformedEpoch
    }

    private func isInheritedNoiseValid(level: Int, since token: ControlAdmissionToken) -> Bool {
        hasVerifiedLiveNoise
            && noiseInvalidationEpoch == token.noiseInvalidationEpoch
            && latestRawNoiseBody.map { Int($0[6]) == level } == true
    }

    private func isULTNoiseValid(since token: ControlAdmissionToken) -> Bool {
        state.noise != nil
            && latestRawNoise?.valid == true
            && noiseInvalidationEpoch == token.noiseInvalidationEpoch
    }

    package func captureNoiseAdmission(target: NoiseControl, inheritsLevel: Bool) -> ControlAdmissionToken? {
        guard let token = captureControlAdmission(),
              let subType = profile.noiseSubType,
              (try? target.checkedCommand(subType: subType)) != nil else {
            return nil
        }
        if profile == .ultWear, !isULTNoiseValid(since: token) {
            return nil
        }
        if inheritsLevel, !isInheritedNoiseValid(level: target.ambientLevel, since: token) {
            return nil
        }
        return token
    }

    package func captureEQAdmission(for presetCode: UInt8, manualCurve: [Int]? = nil) -> EQAdmissionToken? {
        guard let token = captureControlAdmission(),
              OutgoingFrameGuard.isLiveCapabilityCompatible(
                  presetCode: presetCode,
                  profile: profile,
                  capability: effectiveLiveCapabilityForWrite()
              ) else {
            return nil
        }
        if let manualCurve {
            if profile == .ultWear {
                guard manualCurve.count == 6, manualCurve.allSatisfy({ (-10...10).contains($0) }) else {
                    return nil
                }
            } else {
                guard let layout = profile.equalizer,
                      manualCurve.count == layout.bandCount,
                      Equalizer.manualCurve(manualCurve, layout: layout) != nil else {
                    return nil
                }
            }
        }
        let snap = eqRevocationSnapshot(for: presetCode)
        return EQAdmissionToken(
            preset: presetCode,
            allEpoch: snap.all,
            presetEpoch: snap.preset,
            integrity: token
        )
    }

    package func captureDSEEAdmission() -> ControlAdmissionToken? {
        guard profile.hasDSEE else { return nil }
        return captureControlAdmission()
    }

    private func eqRevocationSnapshot(for presetCode: UInt8) -> (all: UInt64, preset: UInt64) {
        (eqAllRevocationEpoch, eqPresetRevocationEpoch[presetCode, default: 0])
    }

    private func wasEQPresetRevoked(_ presetCode: UInt8, since snapshot: (all: UInt64, preset: UInt64)) -> Bool {
        eqAllRevocationEpoch != snapshot.all || eqPresetRevocationEpoch[presetCode, default: 0] != snapshot.preset
    }

    private static func profileFromBloodID(_ id: UInt8) -> DeviceProfile? {
        switch id {
        case 1: .wh1000xm6
        case 2: .wh1000xm5
        case 3: .wf1000xm5
        case 4: .ultWear
        default: nil
        }
    }

    // MARK: - Identification and Refresh

    private static func independentParseModelName(_ body: [UInt8]) -> String? {
        guard body.count >= 3, body[0] == 0x05, body[1] == 0x01 else { return nil }
        let length = Int(body[2])
        guard length > 0, body.count == 3 + length else { return nil }
        let bytes = body[3...]
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func normalizedModel(_ model: String) -> String {
        String(model.uppercased().drop(while: { $0 == " " }).reversed().drop(while: { $0 == " " }).reversed())
    }

    package func verifiedRefreshReads() throws -> [Request] {
        guard !closed, !modelIdentityContradicted else {
            throw HeadsetError.handshakeFailed
        }
        do {
            return try profile.verifiedRefreshReads(bloodPlanner: refreshReadsPlanner)
        } catch {
            throw HeadsetError.refused(error)
        }
    }

    package func identify() async throws {
        // Stage 0 -> Stage 1: Blood handshake stepper emits Handshake.query (`00 00`), cross-checked in Swift (A8-S2-08).
        let (step0, q0): (muffle_core_session_HandshakeStep, [UInt8])
        do {
            (step0, q0) = try handshakeStepper(0, nil)
        } catch {
            throw HeadsetError.handshakeFailed
        }
        guard step0.action == 1, step0.next_stage == 1, q0 == DeviceProfile.identifySequence[0] else {
            throw HeadsetError.handshakeFailed
        }
        let hello = try await performRead(.read(q0))
        guard !closed, !modelIdentityContradicted, let hello, Handshake.isV2Reply(hello.body) else {
            throw HeadsetError.handshakeFailed
        }

        // Stage 1 -> Stage 2: Blood handshake stepper verifies v2 hello and emits ModelName.query (`04 01`).
        let (step1, q1): (muffle_core_session_HandshakeStep, [UInt8])
        do {
            (step1, q1) = try handshakeStepper(1, hello.body)
        } catch {
            throw HeadsetError.handshakeFailed
        }
        guard step1.action == 1, step1.next_stage == 2, q1 == DeviceProfile.identifySequence[1] else {
            throw HeadsetError.handshakeFailed
        }
        let reply = try await performRead(.read(q1))
        guard !closed, !modelIdentityContradicted,
              let reply,
              let model = Self.independentParseModelName(reply.body),
              ModelName.parse(body: reply.body) == model,
              let latestModel = state.model,
              Self.normalizedModel(latestModel) == Self.normalizedModel(model),
              observedModelIdentity == Self.normalizedModel(model) else {
            throw HeadsetError.handshakeFailed
        }

        // Stage 2 -> Complete: Blood handshake stepper validates model and resolves profile ID,
        // cross-checked independently against `profileResolver` and `detected.matches(model:)` (A5-S2-03, A8-S2-08).
        let (step2, _): (muffle_core_session_HandshakeStep, [UInt8])
        do {
            (step2, _) = try handshakeStepper(2, reply.body)
        } catch {
            throw HeadsetError.handshakeFailed
        }
        let detected = profileResolver(model)
        if step2.action == 4 {
            if detected == nil { throw HeadsetError.notSupported(model) }
            throw HeadsetError.handshakeFailed
        }
        guard step2.action == 2,
              let bloodProfile = Self.profileFromBloodID(step2.profile_id),
              let detected,
              detected == bloodProfile,
              detected != .discovery,
              detected.matches(model: model),
              !closed, !modelIdentityContradicted else {
            throw HeadsetError.handshakeFailed
        }
        conversation.profile = detected
    }

    package func refresh() async throws {
        let reads = try verifiedRefreshReads()
        try await performBatch(reads)
    }

    package func refreshForPanel(address: String, defaults: UserDefaults = .standard) async throws {
        if profile == .ultWear { return try await refresh() }
        let reads = try verifiedRefreshReads()
        let needsFrequencies = reads.contains { $0.body == Equalizer.frequencyQuery }
        let cached = StaticHeadsetCache.load(address: address, profile: profile, needsFrequencies: needsFrequencies, defaults: defaults)
        if let cached {
            // Populate display-only metadata from cache; NEVER grant write authority until a live 0x51 arrives (A2-S2-03).
            state.equalizerCapability = cached.equalizerCapability
            state.bandFrequencies = cached.bandFrequencies
            state.firmware = cached.firmware
        }

        let profCode = Self.profileCode(profile)
        let hasCache: UInt8 = cached != nil ? 1 : 0
        var primary: [Request] = []
        var deferred: [Request] = []
        for request in reads {
            let op = request.body.first ?? 0
            let sub = request.body.count > 1 ? request.body[1] : 0
            let bucket: UInt8
            do {
                // Propagate classifier traps/errors fail-closed BEFORE submitting any reads (A3-S2-07).
                bucket = try panelReadClassifier(profCode, op, sub, hasCache)
            } catch {
                throw HeadsetError.refused(.malformedCommand(op))
            }
            guard bucket <= 2 else {
                throw HeadsetError.refused(.malformedCommand(op))
            }
            if bucket == 0 { continue }
            if bucket == 2 { deferred.append(request) } else { primary.append(request) }
        }
        try await performBatch(primary)
        if cached == nil {
            StaticHeadsetCache.save(state: state, address: address, profile: profile, defaults: defaults)
        }
        if !deferred.isEmpty {
            control.refresh(.metadata) { [weak self] in
                guard let self, !self.closed else { return }
                try? await self.performBatch(deferred)
                if !self.closed {
                    StaticHeadsetCache.save(state: self.state, address: address, profile: self.profile, defaults: defaults)
                }
            }
        }
    }

    package func refreshLive() async throws {
        let live = try verifiedRefreshReads().filter { [0x22, 0x12].contains($0.body[0]) }
        try await performBatch(live)
    }

    package func refreshBattery() async throws {
        guard profile == .wh1000xm6 else { return }
        try await performRead(.read(Battery.query))
    }

    // MARK: - Read Requests

    @discardableResult
    package func performRead(_ request: Request, deferOnIncompleteFrame: Bool = false) async throws -> Packet? {
        if closed { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        guard request.reply != nil else {
            throw HeadsetError.refused(.malformedCommand(request.body.first ?? 0))
        }
        return try await withCheckedThrowingContinuation { continuation in
            enqueue(request, writeAuth: nil, deferOnIncompleteFrame: deferOnIncompleteFrame) { continuation.resume(with: $0) }
        }
    }

    package func performBatch(_ requests: [Request]) async throws {
        guard !requests.isEmpty else { return }
        if closed || modelIdentityContradicted { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        for req in requests {
            guard req.reply != nil else {
                throw HeadsetError.refused(.malformedCommand(req.body.first ?? 0))
            }
        }
        // Atomically validate ALL requests in the batch BEFORE committing any to `queue` (A7-S2-04).
        conversation.liveEqualizerCapability = verifiedLiveEqualizerCapability
        let batchResult = conversation.enqueueBatchTracked(requests, now: clock())
        let accepted: (ids: [Conversation.RequestID], events: [Conversation.TrackedEvent])
        switch batchResult {
        case .success(let value):
            accepted = value
        case .failure(.refused(let wireErr)):
            throw HeadsetError.refused(wireErr)
        case .failure(.timedOut):
            throw HeadsetError.timedOut
        case .failure(.disconnected):
            throw HeadsetError.disconnected
        }
        let batchIDs = Set(accepted.ids)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var remaining = accepted.ids.count
            var settled = false
            for id in accepted.ids {
                waiting[id] = { [weak self] result in
                    if settled { return }
                    switch result {
                    case .success:
                        remaining -= 1
                        if remaining == 0 {
                            settled = true
                            continuation.resume()
                        }
                    case .failure(let error):
                        settled = true
                        if let self {
                            _ = self.conversation.cancelQueued(ids: batchIDs)
                            for otherID in batchIDs { self.waiting.removeValue(forKey: otherID) }
                        }
                        continuation.resume(throwing: error)
                    }
                }
            }
            if !accepted.events.isEmpty { runEvents(accepted.events) }
            drainTransportLoop()
        }
    }

    // MARK: - Serialized Direct Setters (atomic ownership handoff; A2-S2-04, N2-S2-01, A3-S2-05)

    private func withSerializedSetter(_ body: @MainActor () async throws -> Void) async throws {
        if closed { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        if activeSetter {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                setterWaiters.append(cont)
            }
            if closed {
                releaseSetterOwnership(failedWith: HeadsetError.disconnected)
                throw HeadsetError.disconnected
            }
            guard !control.reserved else {
                releaseSetterOwnership(failedWith: ActionFailure.busy)
                throw ActionFailure.busy
            }
        } else {
            activeSetter = true
        }

        do {
            try await body()
            releaseSetterOwnership(failedWith: nil)
        } catch {
            releaseSetterOwnership(failedWith: error)
            throw error
        }
    }

    private func releaseSetterOwnership(failedWith error: Error?) {
        if let error {
            // Failure: cancel EVERY waiting setter AND fail any Scene/Quick Listen waiting
            // for manual transactions to settle before clearing activeSetter (A2-S2-04, A3-S2-05).
            activeSetter = false
            cancelAllSetterWaiters(with: error)
            let actionError: ActionFailure = switch error as? HeadsetError {
            case .disconnected, .timedOut: .disconnected
            default: .malformed
            }
            control.failWaiting(with: actionError)
            control.didSettle()
            return
        }
        if !setterWaiters.isEmpty {
            let next = setterWaiters.removeFirst()
            next.resume()
        } else {
            activeSetter = false
            control.didSettle()
        }
    }

    private func cancelAllSetterWaiters(with error: Error) {
        let pending = setterWaiters
        setterWaiters.removeAll()
        for waiter in pending {
            waiter.resume(throwing: error)
        }
    }

    private func performWriteAndRead(
        _ writeBody: [UInt8],
        intent: WriteIntent,
        confirm readBody: [UInt8],
        integrityGuard: ControlAdmissionToken,
        inheritedNoiseLevel: Int? = nil,
        eqRevocationGuard: (preset: UInt8, all: UInt64, presetEpoch: UInt64)? = nil,
        confirmCheck: @escaping @MainActor (SessionEngine, Packet?, Int, UInt64) -> Bool
    ) async throws {
        if closed || modelIdentityContradicted { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        guard isIntegrityIntact(since: integrityGuard) else {
            throw HeadsetError.notConfirmed
        }
        if let inheritedNoiseLevel, !isInheritedNoiseValid(level: inheritedNoiseLevel, since: integrityGuard) {
            throw HeadsetError.notConfirmed
        }
        if profile == .ultWear, case .noise = intent, !isULTNoiseValid(since: integrityGuard) {
            throw HeadsetError.notConfirmed
        }
        if let rev = eqRevocationGuard,
           wasEQPresetRevoked(rev.preset, since: (all: rev.all, preset: rev.presetEpoch)) {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        guard let opcode = writeBody.first, OpcodeGate.setters.contains(opcode) else {
            throw HeadsetError.refused(.malformedCommand(writeBody.first ?? 0))
        }
        let effectiveReadBody = confirmReadBodyOverride?(readBody) ?? readBody
        guard let readOp = effectiveReadBody.first, !OpcodeGate.setters.contains(readOp) else {
            throw HeadsetError.refused(.malformedCommand(effectiveReadBody.first ?? 0))
        }
        let droppedBefore = integrityGuard.droppedFrames
        let txMalformedEpoch = integrityGuard.malformedEpoch
        conversation.liveEqualizerCapability = verifiedLiveEqualizerCapability
        let writeRequest = Request.write(writeBody)
        let readRequest = Request.read(effectiveReadBody)

        // Atomically validate and enqueue BOTH write and confirm read BEFORE minting authorization
        // or pumping bytes, so confirmation-enqueue failure leaves ZERO authorized setters (A3-S2-01).
        let txResult = conversation.enqueueTransaction(write: writeRequest, confirm: readRequest, now: clock())
        let tx: (writeID: Conversation.RequestID, readID: Conversation.RequestID, events: [Conversation.TrackedEvent])
        switch txResult {
        case .success(let accepted):
            tx = accepted
        case .failure(.refused(let wireErr)):
            throw HeadsetError.refused(wireErr)
        case .failure(.timedOut):
            throw HeadsetError.timedOut
        case .failure(.disconnected):
            throw HeadsetError.disconnected
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var settled = false
            let auth = WriteAuthorization(profile: profile, intent: intent)
            seenAuthorizationOperationIDs.insert(auth.operationID)
            writeAuthorizations[tx.writeID] = auth
            writeAuthMalformedEpoch[tx.writeID] = txMalformedEpoch
            writeAuthIntegrityToken[tx.writeID] = integrityGuard
            if let inheritedNoiseLevel {
                writeAuthInheritedNoiseLevel[tx.writeID] = inheritedNoiseLevel
            }
            if let eqRevocationGuard {
                writeAuthEQRevocation[tx.writeID] = eqRevocationGuard
            }
            pairedConfirmReadIDs[tx.writeID] = tx.readID
            incompleteFrameDeferredIDs.insert(tx.readID)
            waiting[tx.writeID] = { result in
                if settled { return }
                if case .failure(let error) = result {
                    settled = true
                    continuation.resume(throwing: error)
                }
            }
            // Evaluate confirmation synchronously at settlement time (inside `drainTransportLoop`,
            // right after all already-admitted incoming data and split trailing frames have drained)
            // so a subsequent Bluetooth notification arriving during the async MainActor hop cannot
            // cause a false `.notConfirmed` while preserving A-S5-70 fail-closed ordering.
            waiting[tx.readID] = { [weak self] result in
                if settled { return }
                settled = true
                switch result {
                case .success(let packet):
                    guard let self else {
                        continuation.resume(throwing: HeadsetError.disconnected)
                        return
                    }
                    if confirmCheck(self, packet, droppedBefore, txMalformedEpoch) {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: HeadsetError.notConfirmed)
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            if !tx.events.isEmpty { runEvents(tx.events) }
            drainTransportLoop()
        }
    }

    private var center: Int {
        verifiedLiveEqualizerCapability?.center
            ?? profile.equalizer.map { Int($0.maxLevel) / 2 }
            ?? 6
    }

    private static func eqLayoutCode(_ layout: DeviceProfile.EqualizerLayout?) -> UInt8 {
        switch layout {
        case nil: 0
        case .tenBand: 1
        case .clearBassSixBand: 2
        case .ultSixBand: 3
        }
    }

    /// Strict pure-Swift ULT `0x57`/`0x59` setting validator covering length, subtype, valid ULT
    /// preset membership, ULT mode `0...2`, exact 6 bands, and gain range `0...20` (A3-S2-03).
    private static func isValidRawULTSetting(_ body: [UInt8]) -> Bool {
        guard body.count == 11,
              (body[0] == 0x57 || body[0] == 0x59),
              body[1] == 0x03,
              DeviceProfile.ultWear.presets.contains(body[2]),
              body[3] <= 2,
              body[4] == 6,
              body[5..<11].allSatisfy({ $0 <= 20 }) else {
            return false
        }
        return EqualizerSetting(body: body, center: 10, layout: .ultSixBand) != nil
    }

    package func setNoise(
        _ target: NoiseControl,
        inheritsLevel: Bool = false,
        admission: ControlAdmissionToken? = nil
    ) async throws {
        if closed || modelIdentityContradicted { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        guard let token = admission ?? captureControlAdmission(), isIntegrityIntact(since: token) else {
            throw HeadsetError.notConfirmed
        }
        guard let initialSubType = profile.noiseSubType else { throw HeadsetError.refused(.malformedCommand(0x68)) }
        do throws(WireError) {
            _ = try target.checkedCommand(subType: initialSubType)
        } catch {
            throw HeadsetError.refused(error)
        }
        // Reject unavailable ULT noise OR unverified inherited levels BEFORE suspending in `setterWaiters` (A10-S2-02, A10-S2-05).
        if profile == .ultWear, !isULTNoiseValid(since: token) { throw HeadsetError.notConfirmed }
        if inheritsLevel, !isInheritedNoiseValid(level: target.ambientLevel, since: token) {
            throw HeadsetError.notConfirmed
        }
        try await withSerializedSetter {
            guard isIntegrityIntact(since: token) else { throw HeadsetError.notConfirmed }
            guard let subType = profile.noiseSubType else { throw HeadsetError.refused(.malformedCommand(0x68)) }
            if profile == .ultWear, !isULTNoiseValid(since: token) { throw HeadsetError.notConfirmed }
            if inheritsLevel, !isInheritedNoiseValid(level: target.ambientLevel, since: token) {
                throw HeadsetError.notConfirmed
            }
            let command: [UInt8]
            do throws(WireError) {
                command = try target.checkedCommand(subType: subType)
            } catch {
                throw HeadsetError.refused(error)
            }
            let intent = WriteIntent.noise(
                mode: target.mode,
                focusOnVoice: target.focusOnVoice,
                ambientLevel: target.ambientLevel
            )
            try await performWriteAndRead(
                command,
                intent: intent,
                confirm: [0x66, subType],
                integrityGuard: token,
                inheritedNoiseLevel: inheritsLevel ? target.ambientLevel : nil
            ) { engine, reply, droppedBefore, txMalformedEpoch in
                guard engine.isIntegrityIntact(since: token),
                      engine.malformedEpoch == txMalformedEpoch,
                      engine.conversation.droppedFrames == droppedBefore,
                      let reply,
                      let rawLatest = engine.latestRawNoise, rawLatest.valid
                else { return false }
                return Self.confirmsNoise(
                    reply.body,
                    target: target,
                    profile: engine.profile,
                    latest: engine.state,
                    latestRawBody: rawLatest.body,
                    latestRawValid: rawLatest.valid
                )
            }
        }
    }

    package func selectPreset(_ code: UInt8, admission: EQAdmissionToken? = nil) async throws {
        if profile == .ultWear { return try await setULTEqualizer(preset: code, bands: nil, admission: admission) }
        if closed || modelIdentityContradicted { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        // Validate captured model admission (capability + transport integrity) OR capture baseline AND
        // reject initially unsupported edits BEFORE suspending in `setterWaiters` (A8-S2-01, A9-S2-01, A10-S2-01).
        let token: ControlAdmissionToken
        let revSnap: (all: UInt64, preset: UInt64)
        if let admission {
            guard isIntegrityIntact(since: admission.integrity) else {
                throw HeadsetError.notConfirmed
            }
            guard admission.preset == code,
                  !wasEQPresetRevoked(code, since: (all: admission.allEpoch, preset: admission.presetEpoch)) else {
                throw HeadsetError.refused(.malformedCommand(0x58))
            }
            token = admission.integrity
            revSnap = (all: admission.allEpoch, preset: admission.presetEpoch)
        } else {
            guard let captured = captureControlAdmission() else { throw HeadsetError.notConfirmed }
            token = captured
            revSnap = eqRevocationSnapshot(for: code)
        }
        guard profile.equalizer != nil,
              OutgoingFrameGuard.isLiveCapabilityCompatible(
                  presetCode: code,
                  profile: profile,
                  capability: effectiveLiveCapabilityForWrite()
              ) else {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        try await withSerializedSetter {
            guard isIntegrityIntact(since: token) else { throw HeadsetError.notConfirmed }
            guard !wasEQPresetRevoked(code, since: revSnap),
                  let layout = profile.equalizer,
                  OutgoingFrameGuard.isLiveCapabilityCompatible(
                      presetCode: code,
                      profile: profile,
                      capability: verifiedLiveEqualizerCapability
                  ) else {
                throw HeadsetError.refused(.malformedCommand(0x58))
            }
            try await performWriteAndRead(
                Equalizer.selectPreset(code),
                intent: .eqPreset(code: code, ultMode: nil),
                confirm: Equalizer.query,
                integrityGuard: token,
                eqRevocationGuard: (preset: code, all: revSnap.all, presetEpoch: revSnap.preset)
            ) { engine, reply, droppedBefore, txMalformedEpoch in
                guard engine.isIntegrityIntact(since: token),
                      !engine.wasEQPresetRevoked(code, since: revSnap),
                      engine.malformedEpoch == txMalformedEpoch,
                      engine.conversation.droppedFrames == droppedBefore,
                      let reply,
                      let rawLatest = engine.latestRawEQ, rawLatest.valid, let latestSetting = rawLatest.setting
                else { return false }
                return Self.confirmsEQ(
                    reply.body,
                    layout: layout,
                    center: engine.center,
                    expectedPreset: code,
                    expectedBands: nil,
                    latest: latestSetting
                )
            }
        }
    }

    package func setManualCurve(_ decibels: [Int], admission: EQAdmissionToken? = nil) async throws {
        if profile == .ultWear { return try await setULTEqualizer(preset: Equalizer.manualPreset, bands: decibels, admission: admission) }
        if closed || modelIdentityContradicted { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        let token: ControlAdmissionToken
        let revSnap: (all: UInt64, preset: UInt64)
        if let admission {
            guard isIntegrityIntact(since: admission.integrity) else {
                throw HeadsetError.notConfirmed
            }
            guard admission.preset == Equalizer.manualPreset,
                  !wasEQPresetRevoked(Equalizer.manualPreset, since: (all: admission.allEpoch, preset: admission.presetEpoch)) else {
                throw HeadsetError.refused(.malformedCommand(0x58))
            }
            token = admission.integrity
            revSnap = (all: admission.allEpoch, preset: admission.presetEpoch)
        } else {
            guard let captured = captureControlAdmission() else { throw HeadsetError.notConfirmed }
            token = captured
            revSnap = eqRevocationSnapshot(for: Equalizer.manualPreset)
        }
        guard let initialLayout = profile.equalizer,
              OutgoingFrameGuard.isLiveCapabilityCompatible(
                  presetCode: Equalizer.manualPreset,
                  profile: profile,
                  capability: effectiveLiveCapabilityForWrite()
              ),
              decibels.count == initialLayout.bandCount,
              Equalizer.manualCurve(decibels, layout: initialLayout) != nil else {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        try await withSerializedSetter {
            guard isIntegrityIntact(since: token) else { throw HeadsetError.notConfirmed }
            guard !wasEQPresetRevoked(Equalizer.manualPreset, since: revSnap),
                  let layout = profile.equalizer,
                  OutgoingFrameGuard.isLiveCapabilityCompatible(
                      presetCode: Equalizer.manualPreset,
                      profile: profile,
                      capability: verifiedLiveEqualizerCapability
                  ),
                  decibels.count == layout.bandCount,
                  let command = Equalizer.manualCurve(decibels, layout: layout) else {
                throw HeadsetError.refused(.malformedCommand(0x58))
            }
            let expected = decibels.map { min(max($0, -center), center) }
            try await performWriteAndRead(
                command,
                intent: .eqManualCurve(decibels: decibels, ultMode: nil),
                confirm: Equalizer.query,
                integrityGuard: token,
                eqRevocationGuard: (preset: Equalizer.manualPreset, all: revSnap.all, presetEpoch: revSnap.preset)
            ) { engine, reply, droppedBefore, txMalformedEpoch in
                guard engine.isIntegrityIntact(since: token),
                      !engine.wasEQPresetRevoked(Equalizer.manualPreset, since: revSnap),
                      engine.malformedEpoch == txMalformedEpoch,
                      engine.conversation.droppedFrames == droppedBefore,
                      let reply,
                      let rawLatest = engine.latestRawEQ, rawLatest.valid, let latestSetting = rawLatest.setting
                else { return false }
                return Self.confirmsEQ(
                    reply.body,
                    layout: layout,
                    center: engine.center,
                    expectedPreset: Equalizer.manualPreset,
                    expectedBands: expected,
                    latest: latestSetting
                )
            }
        }
    }

    package func setULTEqualizer(preset: UInt8, bands: [Int]?, admission: EQAdmissionToken? = nil) async throws {
        if closed || modelIdentityContradicted { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        // Validate captured model admission (capability + transport integrity) AND reject unsupported
        // presets or out-of-range 6-band curves BEFORE BOTH `setterWaiters` AND `56 03` preflight
        // (A8-S2-01, A9-S2-01, A10-S2-01, A10-S2-05).
        let token: ControlAdmissionToken
        let revSnap: (all: UInt64, preset: UInt64)
        if let admission {
            guard isIntegrityIntact(since: admission.integrity) else {
                throw HeadsetError.notConfirmed
            }
            guard admission.preset == preset,
                  !wasEQPresetRevoked(preset, since: (all: admission.allEpoch, preset: admission.presetEpoch)) else {
                throw HeadsetError.refused(.malformedCommand(0x58))
            }
            token = admission.integrity
            revSnap = (all: admission.allEpoch, preset: admission.presetEpoch)
        } else {
            guard let captured = captureControlAdmission() else { throw HeadsetError.notConfirmed }
            token = captured
            revSnap = eqRevocationSnapshot(for: preset)
        }
        let bandsValid = bands.map { $0.count == 6 && $0.allSatisfy({ (-10...10).contains($0) }) } ?? true
        guard OutgoingFrameGuard.isLiveCapabilityCompatible(
                  presetCode: preset,
                  profile: profile,
                  capability: effectiveLiveCapabilityForWrite()
              ),
              bandsValid else {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        try await withSerializedSetter {
            guard isIntegrityIntact(since: token) else { throw HeadsetError.notConfirmed }
            guard !wasEQPresetRevoked(preset, since: revSnap),
                  OutgoingFrameGuard.isLiveCapabilityCompatible(
                      presetCode: preset,
                      profile: profile,
                      capability: verifiedLiveEqualizerCapability
                  ) else {
                throw HeadsetError.refused(.malformedCommand(0x58))
            }
            let edit = ULTEqualizerEdit(preset: preset, bands: bands, droppedFrames: token.droppedFrames)

            ultEditObserving = true
            ultObservedMode = nil
            ultObservedConflict = false
            defer {
                ultEditObserving = false
                ultObservedMode = nil
                ultObservedConflict = false
            }

            let current = try await performRead(.read(Equalizer.ultQuery), deferOnIncompleteFrame: true)
            guard isIntegrityIntact(since: token) else { throw HeadsetError.notConfirmed }
            // Recheck per-preset revocation epoch AFTER `56 03` preflight read returns (A8-S2-01).
            guard !wasEQPresetRevoked(preset, since: revSnap),
                  OutgoingFrameGuard.isLiveCapabilityCompatible(
                      presetCode: preset,
                      profile: profile,
                      capability: verifiedLiveEqualizerCapability
                  ) else {
                throw HeadsetError.refused(.malformedCommand(0x58))
            }
            guard !ultObservedConflict,
                  let current, current.kind == .command, current.body.first == 0x57,
                  Self.isValidRawULTSetting(current.body) else {
                throw HeadsetError.notConfirmed
            }
            let verifiedMode = current.body[3]
            guard ultObservedMode == verifiedMode, state.equalizer?.ultMode == verifiedMode else {
                throw HeadsetError.notConfirmed
            }

            var command = try edit.command(after: current, state: state, link: conversation)
            if let corruptULTCommand { command = corruptULTCommand(command) }

            let intent: WriteIntent = if let bands {
                .eqManualCurve(decibels: bands, ultMode: verifiedMode)
            } else {
                .eqPreset(code: preset, ultMode: verifiedMode)
            }
            try await performWriteAndRead(
                command,
                intent: intent,
                confirm: Equalizer.ultQuery,
                integrityGuard: token,
                eqRevocationGuard: (preset: preset, all: revSnap.all, presetEpoch: revSnap.preset)
            ) { engine, reply, droppedBefore, txMalformedEpoch in
                engine.isIntegrityIntact(since: token)
                    && !engine.wasEQPresetRevoked(preset, since: revSnap)
                    && engine.malformedEpoch == txMalformedEpoch
                    && !engine.ultObservedConflict
                    && engine.conversation.droppedFrames == droppedBefore
                    && engine.latestRawEQ?.valid == true
                    && edit.confirmed(reply, state: engine.state, mode: verifiedMode, link: engine.conversation)
            }
        }
    }

    package func setDSEE(_ enabled: Bool, admission: ControlAdmissionToken? = nil) async throws {
        if closed || modelIdentityContradicted { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        guard profile.hasDSEE else { throw HeadsetError.refused(.malformedCommand(0xE8)) }
        guard let token = admission ?? captureControlAdmission(), isIntegrityIntact(since: token) else {
            throw HeadsetError.notConfirmed
        }
        try await withSerializedSetter {
            guard isIntegrityIntact(since: token) else { throw HeadsetError.notConfirmed }
            guard profile.hasDSEE else { throw HeadsetError.refused(.malformedCommand(0xE8)) }
            try await performWriteAndRead(
                DSEE.command(enabled: enabled),
                intent: .dsee(enabled: enabled),
                confirm: DSEE.query,
                integrityGuard: token
            ) { engine, reply, droppedBefore, txMalformedEpoch in
                guard engine.isIntegrityIntact(since: token),
                      engine.malformedEpoch == txMalformedEpoch,
                      engine.conversation.droppedFrames == droppedBefore,
                      let reply,
                      let rawLatest = engine.latestRawDSEE, rawLatest.valid
                else { return false }
                return Self.confirmsDSEE(reply.body, expected: enabled, latest: rawLatest.enabled)
            }
        }
    }

    // MARK: - Frame I/O and Teardown

    package func enqueue(
        _ request: Request,
        writeAuth: WriteAuthorization? = nil,
        deferOnIncompleteFrame: Bool = false,
        completion: @escaping HeadsetCoordinator.Completion
    ) {
        if closed || modelIdentityContradicted {
            completion(.failure(HeadsetError.disconnected))
            return
        }
        if let writeAuth {
            // Enforce single-use operation identity at enqueue AND again at OutgoingFrameGuard (A7-S2-08).
            guard !writeAuth.isConsumed,
                  seenAuthorizationOperationIDs.insert(writeAuth.operationID).inserted else {
                lastGuardRejection = .authorizationAlreadyConsumed(writeAuth.operationID)
                completion(.failure(HeadsetError.refused(.malformedCommand(request.body.first ?? 0))))
                return
            }
            // Defense-in-depth for coordinator-owned shortcut/Scene/Quick Listen noise writes:
            // never enqueue a noise setter if transport corruption/malformed notifications have
            // invalidated `latestRawNoise` since the action's preflight read.
            if control.reserved, case .noise = writeAuth.intent, latestRawNoise?.valid != true {
                completion(.failure(HeadsetError.notConfirmed))
                return
            }
        }
        conversation.liveEqualizerCapability = verifiedLiveEqualizerCapability
        let (id, events) = conversation.enqueueTracked(request, now: clock())
        if let writeAuth {
            writeAuthorizations[id] = writeAuth
            writeAuthMalformedEpoch[id] = malformedEpoch
        }
        if deferOnIncompleteFrame {
            incompleteFrameDeferredIDs.insert(id)
        }
        waiting[id] = completion
        if !events.isEmpty { runEvents(events) }
        drainTransportLoop()
    }

    /// Shared ordering coordinator wired by `HeadsetSession` so incoming data, open completions,
    /// write failures, channel closes, and outgoing request commitments share one FIFO (A-S5-58, A-S5-61, A-S5-62).
    package var externalEventGate: (any SessionExternalEventGate)?
    /// Invoked in strict FIFO order when an `.openComplete` event is popped from `pendingTransportEvents` (A-S5-61).
    package var onChannelOpenComplete: ((Int32) -> Void)?
    /// Invoked in strict FIFO order right before `channelDidClose()` runs; returns `true` iff handled by open-drain teardown.
    package var onBeforeChannelClosed: (() -> Bool)?

    package func received(_ bytes: [UInt8]) {
        guard !closed else { return }
        pendingTransportEvents.append(.data(bytes))
        drainTransportLoop()
    }

    package func enqueueExternalEvents(_ events: [SessionTransportEvent]) {
        guard !events.isEmpty else { return }
        if closed {
            drainClosedTerminalEvents(events)
            return
        }
        pendingTransportEvents.append(contentsOf: events)
        drainTransportLoop()
    }

    private func drainClosedTerminalEvents(_ events: [SessionTransportEvent]) {
        for event in events {
            if externalEventGate?.consumeRelayLifecycleBeforeEngine(event) == true {
                continue
            }
            switch event {
            case .data:
                break
            case .openComplete(let status):
                onChannelOpenComplete?(status)
            case .writeComplete(let token, let status):
                writeCompleted(token: token, status: status)
            case .channelClosed:
                if onBeforeChannelClosed?() != true {
                    channelDidClose()
                }
            }
        }
    }

    private func hasPendingTerminalLocalEvent() -> Bool {
        var consumedTokens: Set<UInt> = []
        for event in pendingTransportEvents {
            switch event {
            case .channelClosed:
                return true
            case .writeComplete(let token, let status):
                guard token != 0, !consumedTokens.contains(token) else { continue }
                guard pendingWrites.containsActiveToken(token) else { continue }
                consumedTokens.insert(token)
                if status != 0 { return true }
            case .data, .openComplete:
                break
            }
        }
        return false
    }

    /// Strict FIFO transport event drain + deferred single-request pump (A6-S2-01, A6-S2-02, A-S5-58, A-S5-61, A-S5-62, A-S5-63).
    private func drainTransportLoop() {
        guard !isDrainingTransport else { return }
        isDrainingTransport = true
        var retainedOwners: [AnyObject] = []
        defer {
            isDrainingTransport = false
            syncDeadline()
            control.didSettle()
            retainedOwners.removeAll()
        }
        while !closed {
            let prePumpEpoch: UInt64
            if let gate = externalEventGate {
                let (external, epoch, ownerRetain) = gate.pullPendingTransportEvents()
                if let ownerRetain {
                    retainedOwners.append(ownerRetain)
                }
                if !external.isEmpty {
                    pendingTransportEvents.append(contentsOf: external)
                }
                prePumpEpoch = epoch
            } else {
                prePumpEpoch = 0
            }
            if !pendingTransportEvents.isEmpty {
                let event = pendingTransportEvents.removeFirst()
                if externalEventGate?.consumeRelayLifecycleBeforeEngine(event) == true {
                    continue
                }
                switch event {
                case .data(let chunk):
                    processReceivedChunk(chunk)
                case .openComplete(let status):
                    onChannelOpenComplete?(status)
                case .writeComplete(let token, let status):
                    writeCompleted(token: token, status: status)
                case .channelClosed:
                    if onBeforeChannelClosed?() != true {
                        channelDidClose()
                    }
                }
                continue
            }
            if !deferredSettlements.isEmpty {
                if externalEventGate?.hasPendingAdmittedData == true {
                    // Hold deferred confirmations until already-admitted data callbacks finish
                    // publishing and update confirmation state (A-S5-70).
                    break
                }
                let now = clock()
                let stillSplitting = conversation.incompleteFrame
                    && !conversation.currentFrameCorrupt
                    && !conversation.isBroken
                var ready: [DeferredSettlement] = []
                var remaining: [DeferredSettlement] = []
                for var item in deferredSettlements {
                    if item.allowIncompleteDefer, stillSplitting {
                        let deadline = item.deadline ?? (now + incompleteFrameSettlementTimeout)
                        if now < deadline {
                            item.deadline = deadline
                            remaining.append(item)
                            continue
                        }
                    }
                    ready.append(item)
                }
                deferredSettlements = remaining
                if ready.isEmpty { break }
                for item in ready {
                    if closed {
                        item.completion(.failure(closeReason ?? HeadsetError.disconnected))
                    } else {
                        item.completion(item.result)
                    }
                }
                continue
            }
            currentPumpAdmissionEpoch = prePumpEpoch
            conversation.liveEqualizerCapability = verifiedLiveEqualizerCapability
            let pumped = conversation.pumpNextTracked(now: clock())
            if pumped.isEmpty { break }
            runEvents(pumped)
        }
        if closed && !pendingTransportEvents.isEmpty {
            let leftover = pendingTransportEvents
            pendingTransportEvents.removeAll()
            drainClosedTerminalEvents(leftover)
        }
    }

    private func processReceivedChunk(_ bytes: [UInt8]) {
        guard !closed else { return }
        if logFrames { logTraffic("in ", bytes) }
        let dropped = conversation.droppedFrames
        let events = conversation.receiveObservedTracked(bytes, now: clock(), observe: control.observe)
        // Treat BOTH completed dropped frames AND an in-progress corrupt escape (`currentFrameCorrupt`)
        // immediately as transport corruption before any queued setter can pump (A7-S2-02, A9-S2-02).
        // Invalidate any previously observed raw noise across wire corruption until a fresh clean report arrives.
        let batchCorrupt = (conversation.droppedFrames != dropped) || conversation.currentFrameCorrupt
        if batchCorrupt {
            transportIntegrityEpoch &+= 1
            noiseInvalidationEpoch &+= 1
            latestRawNoise = nil
            control.corruptFrame()
            let revoked = revokeAllUnsentSetters(reason: .notConfirmed)
            var filtered: [Conversation.TrackedEvent] = []
            for tracked in events {
                if case .write = tracked.event, let reqID = tracked.requestID, revoked.revokedIDs.contains(reqID) {
                    finish(.notConfirmed, allowDetach: true)
                    return
                }
                filtered.append(tracked)
            }
            runEvents(filtered + revoked.cancelledEvents)
            latestRawNoise = nil
        } else {
            runEvents(events)
        }
    }

    package func writeCompleted(token: UInt, status: Int32) {
        let consumed = token != 0 ? pendingWrites.complete(token: token) : false
        if !consumed, token != 0, pendingWrites.tokenOwnership(token) == .detachedFromInstance {
            externalEventGate?.reconcileDetachedWriteCompletion(token: token)
            return
        }
        if waitingForWriteDrain {
            if pendingWrites.inFlightCount == 0 {
                completeDrainedClose(confirmedTerminal: true)
            }
            return
        }
        guard consumed else { return }
        guard status != 0 else { return }
        transportLog.error("async write failed: \(String(format: "0x%08X", status), privacy: .public)")
        finish(.disconnected, allowDetach: true)
    }

    package func channelDidClose() {
        if waitingForWriteDrain {
            completeDrainedClose(confirmedTerminal: pendingWrites.inFlightCount == 0)
            return
        }
        finish(.disconnected, allowDetach: true)
    }

    package func tick() {
        guard !closed else { return }
        var retainedOwner: AnyObject?
        if let gate = externalEventGate {
            let (external, epoch, ownerRetain) = gate.pullPendingTransportEvents()
            retainedOwner = ownerRetain
            if !external.isEmpty {
                pendingTransportEvents.append(contentsOf: external)
                drainTransportLoop()
                _ = retainedOwner
                guard !closed else { return }
            } else {
                currentPumpAdmissionEpoch = epoch
            }
        }
        _ = retainedOwner
        let events = conversation.tickTracked(now: clock())
        if !events.isEmpty {
            runEvents(events)
            drainTransportLoop()
        } else if !deferredSettlements.isEmpty {
            drainTransportLoop()
        } else {
            // Always resynchronize the parked deadline driver even when an early timer fire saw
            // clock < deadline, preventing an active request from staying permanently parked (A7-S2-05).
            syncDeadline()
        }
    }

    package func finish(_ reason: HeadsetError, allowDetach: Bool) {
        guard !closed else { return }
        closed = true
        closeReason = reason
        transportIntegrityEpoch &+= 1
        noiseInvalidationEpoch &+= 1
        pendingTransportEvents.removeAll { event in
            if case .data = event { return true }
            return false
        }
        writeAuthorizations.removeAll()
        writeAuthMalformedEpoch.removeAll()
        writeAuthIntegrityToken.removeAll()
        writeAuthInheritedNoiseLevel.removeAll()
        writeAuthEQRevocation.removeAll()
        pairedConfirmReadIDs.removeAll()
        incompleteFrameDeferredIDs.removeAll()
        seenAuthorizationOperationIDs.removeAll()
        deadlineDriver?.stop()
        deadlineDriver = nil
        pendingWrites.beginClose()
        control.close()
        activeSetter = false
        cancelAllSetterWaiters(with: reason)

        let pending = conversation.disconnect()
        if allowDetach && channelAttached {
            let snap = pendingWrites.teardownSnapshot()
            if snap.detached {
                // Off-main `HeadsetSession.deinit` already transferred active slots to orphan storage;
                // pass its exact transferred tokens (never `[]`) so the relay never finalizes prematurely (N-S5-18-01).
                channel?.detachAndRelease(uncompletedTokens: snap.transferredTokens)
                _ = pendingWrites.finalizeAfterChannelClosed()
                onDrainedClose?()
            } else if snap.inFlight == 0 {
                let orphaned = pendingWrites.finalizeAfterChannelClosed()
                channel?.detachAndRelease(uncompletedTokens: orphaned)
                onDrainedClose?()
            } else {
                waitingForWriteDrain = true
                onBeginWriteDrain?()
                _ = channel?.closeChannel()
                let timeout = drainTimeout
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.completeDrainedClose(confirmedTerminal: false)
                }
            }
        } else if !channelAttached {
            _ = pendingWrites.finalizeAfterChannelClosed()
        }

        for event in pending {
            if case .finished(let id, _) = event { waiting.removeValue(forKey: id)?(.failure(reason)) }
        }
        for completion in waiting.values { completion(.failure(reason)) }
        waiting.removeAll()
        if !deferredSettlements.isEmpty {
            let failedDeferred = deferredSettlements
            deferredSettlements.removeAll()
            for item in failedDeferred {
                item.completion(.failure(reason))
            }
        }
        onClose?(reason)
    }

    package func completeDrainedClose(confirmedTerminal: Bool) {
        guard waitingForWriteDrain else { return }
        waitingForWriteDrain = false
        let snap = pendingWrites.teardownSnapshot()
        if confirmedTerminal && !snap.detached && snap.inFlight == 0 {
            let orphaned = pendingWrites.finalizeAfterChannelClosed()
            channel?.detachAndRelease(uncompletedTokens: orphaned)
        } else {
            // Transfer uncompleted buffers to orphanLock AND hand their exact tokens to the
            // adapter so genuine late completions drain them cleanly back to zero (A2-S2-01, A3-S2-08, N-S5-18-01).
            let orphanedTokens = pendingWrites.detachUncompletedForSafeLifetime()
            channel?.detachAndRelease(uncompletedTokens: orphanedTokens)
        }
        onDrainedClose?()
    }

    // MARK: - Internals

    private func syncDeadline() {
        let deferredDeadline = deferredSettlements.compactMap(\.deadline).min()
        let deadline: Double? = switch (conversation.nextDeadline, deferredDeadline) {
        case (let a?, let b?): min(a, b)
        case (let a?, nil): a
        case (nil, let b?): b
        case (nil, nil): nil
        }
        deadlineDriver?.sync(
            hasInFlight: deadline != nil,
            isBroken: conversation.isBroken,
            deadline: deadline,
            now: clock()
        )
    }

    /// Relevance predicate for `0x51` capability packets: on ULT WEAR, ignore only non-0x03
    /// subtypes when present (`body.count >= 2 && body[1] != 0x03`); a truncated 1-byte `[0x51]`
    /// IS relevant and revokes authority (N4-S2-01).
    private func isRelevantCapabilityPacket(_ packet: Packet, layout: DeviceProfile.EqualizerLayout) -> Bool {
        !(layout == .ultSixBand && packet.body.count >= 2 && packet.body[1] != 0x03)
    }

    /// Checks whether a decoded `.received` packet is a malformed relevant noise/EQ/DSEE report
    /// that invalidates queued setter preconditions (A4-S2-03).
    private func isMalformedRelevantFieldPacket(_ packet: Packet) -> Bool {
        guard packet.kind == .command, let opcode = packet.opcode else { return false }
        switch opcode {
        case 0x67, 0x69:
            guard let sub = profile.noiseSubType else { return false }
            if profile == .ultWear && packet.body.count >= 2 && packet.body[1] != sub { return false }
            if sub == 0x19 { return XM6Noise(body: packet.body) == nil }
            return !(packet.body.count == 7
                && packet.body[1] == sub
                && packet.body[2] == 0x01
                && packet.body[3] <= 1
                && packet.body[4] <= 1
                && packet.body[5] <= 1
                && packet.body[6] <= 20)
        case 0x57, 0x59:
            guard let layout = profile.equalizer else { return false }
            if layout == .ultSixBand && packet.body.count >= 2 && packet.body[1] != 0x03 { return false }
            if layout == .ultSixBand { return !Self.isValidRawULTSetting(packet.body) }
            guard let setting = EqualizerSetting(body: packet.body, center: center, layout: layout) else { return true }
            return !profile.presets.contains(setting.preset)
        case 0xE7, 0xE9:
            guard profile.hasDSEE else { return false }
            return !(packet.body.count == 3 && packet.body[1] == 0x01 && packet.body[2] <= 1)
        default:
            return false
        }
    }

    /// Revokes all currently unsent setter authorizations matching `predicate` and removes their
    /// queued setters + paired confirmation reads from `conversation.queue` (A3-S2-01, A4-S2-03, A7-S2-01).
    private func revokeUnsentSetters(
        where predicate: (WriteAuthorization) -> Bool,
        reason: HeadsetError
    ) -> (revokedIDs: Set<Conversation.RequestID>, cancelledEvents: [Conversation.TrackedEvent]) {
        let revokedIDs = Set(writeAuthorizations.compactMap { id, auth in
            predicate(auth) ? id : nil
        })
        guard !revokedIDs.isEmpty else { return ([], []) }
        for id in revokedIDs {
            writeAuthorizations.removeValue(forKey: id)
            writeAuthMalformedEpoch.removeValue(forKey: id)
            writeAuthIntegrityToken.removeValue(forKey: id)
            writeAuthInheritedNoiseLevel.removeValue(forKey: id)
            writeAuthEQRevocation.removeValue(forKey: id)
        }
        let pairedReads = Set(revokedIDs.compactMap { pairedConfirmReadIDs.removeValue(forKey: $0) })
        let allCancelledIDs = revokedIDs.union(pairedReads)
        let cancelledQueued = conversation.cancelQueued(ids: allCancelledIDs)
        for id in revokedIDs {
            if let completion = waiting.removeValue(forKey: id) {
                completion(.failure(reason))
            }
        }
        for id in pairedReads {
            waiting.removeValue(forKey: id)
            incompleteFrameDeferredIDs.remove(id)
        }
        return (revokedIDs, cancelledQueued)
    }

    private func revokeAllUnsentSetters(reason: HeadsetError) -> (revokedIDs: Set<Conversation.RequestID>, cancelledEvents: [Conversation.TrackedEvent]) {
        revokeUnsentSetters(where: { _ in true }, reason: reason)
    }

    /// Immediately revokes any currently unsent EQ setter whose preset is not supported by
    /// `capability` (`nil` revokes ALL unsent EQ setters), along with its paired confirmation read,
    /// so an intervening revocation can never be forgotten by a subsequent regrant (A7-S2-01).
    @discardableResult
    private func revokeIncompatibleUnsentEQSetters(
        against capability: EqualizerCapability?
    ) -> (revokedIDs: Set<Conversation.RequestID>, cancelledEvents: [Conversation.TrackedEvent]) {
        revokeUnsentSetters(where: { auth in
            switch auth.intent {
            case .eqPreset(let code, _):
                return !OutgoingFrameGuard.isLiveCapabilityCompatible(
                    presetCode: code,
                    profile: profile,
                    capability: capability
                )
            case .eqManualCurve:
                return !OutgoingFrameGuard.isLiveCapabilityCompatible(
                    presetCode: Equalizer.manualPreset,
                    profile: profile,
                    capability: capability
                )
            default:
                return false
            }
        }, reason: .refused(.malformedCommand(0x58)))
    }

    /// Computes an invocation-local `BatchSafetyScope` BEFORE any `.write` executes in `run(_:)`
    /// AND immediately invalidates affected unsent EQ transactions whenever a `0x51` revokes or
    /// narrows their authority, so a later valid `0x51` in the same batch or nested callback can
    /// NEVER revive a previously revoked queued setter (A4-S2-01, A5-S2-01, A5-S2-03, A7-S2-01).
    private func preScanBatchSafety(
        in events: [Conversation.TrackedEvent]
    ) -> (scope: BatchSafetyScope, revokedIDs: Set<Conversation.RequestID>, cancelledEvents: [Conversation.TrackedEvent]) {
        var scope = BatchSafetyScope()
        var sawMalformed = false
        var sawIdentityContradiction = false
        var batchObservedModel = observedModelIdentity
        var eqRevokedIDs: Set<Conversation.RequestID> = []
        var eqCancelledEvents: [Conversation.TrackedEvent] = []

        for tracked in events {
            guard case .received(let packet) = tracked.event, packet.kind == .command else { continue }
            if packet.body == [0x05] || (packet.body.count >= 2 && packet.body[0] == 0x05 && packet.body[1] == 0x01) {
                if let name = Self.independentParseModelName(packet.body) {
                    let norm = Self.normalizedModel(name)
                    if let prev = batchObservedModel, prev != norm {
                        sawIdentityContradiction = true
                    } else if profile != .discovery, !profile.matches(model: name) {
                        sawIdentityContradiction = true
                    } else {
                        batchObservedModel = norm
                    }
                } else {
                    sawIdentityContradiction = true
                }
            }
            if packet.opcode == 0x51, let layout = profile.equalizer, isRelevantCapabilityPacket(packet, layout: layout) {
                guard let nextCap = EqualizerCapability.verifiedLive(body: packet.body, profile: profile) else {
                    scope.revokedEQCapability = true
                    let rev = revokeIncompatibleUnsentEQSetters(against: nil)
                    eqRevokedIDs.formUnion(rev.revokedIDs)
                    eqCancelledEvents.append(contentsOf: rev.cancelledEvents)
                    continue
                }
                let nextCodes = Set(nextCap.presets.map(\.code))
                if scope.allowedPresetCeiling == nil {
                    scope.allowedPresetCeiling = nextCodes
                } else {
                    scope.allowedPresetCeiling?.formIntersection(nextCodes)
                }
                let rev = revokeIncompatibleUnsentEQSetters(against: nextCap)
                eqRevokedIDs.formUnion(rev.revokedIDs)
                eqCancelledEvents.append(contentsOf: rev.cancelledEvents)
            }
            if isMalformedRelevantFieldPacket(packet) {
                sawMalformed = true
            }
        }

        if sawIdentityContradiction {
            scope.revokedIdentity = true
            transportIntegrityEpoch &+= 1
            noiseInvalidationEpoch &+= 1
            modelIdentityContradicted = true
            profile = .discovery
            verifiedLiveEqualizerCapability = nil
            conversation.liveEqualizerCapability = nil
            control.corruptFrame()
            let revoked = revokeAllUnsentSetters(reason: .handshakeFailed)
            return (scope, eqRevokedIDs.union(revoked.revokedIDs), eqCancelledEvents + revoked.cancelledEvents)
        }
        if sawMalformed {
            scope.revokedMalformed = true
            transportIntegrityEpoch &+= 1
            noiseInvalidationEpoch &+= 1
            malformedEpoch &+= 1
            control.corruptFrame()
            let revoked = revokeAllUnsentSetters(reason: .notConfirmed)
            return (scope, eqRevokedIDs.union(revoked.revokedIDs), eqCancelledEvents + revoked.cancelledEvents)
        }
        if scope.revokedEQCapability {
            control.corruptFrame()
        }
        return (scope, eqRevokedIDs, eqCancelledEvents)
    }

    private func runEvents(_ events: [Conversation.TrackedEvent]) {
        let (scope, revokedIDs, cancelledEvents) = preScanBatchSafety(in: events)
        // Propagate any nested revocation upward into enclosing scopes too, and pop ONLY our own
        // invocation-local scope on exit so a nested empty callback can NEVER erase outer restrictions (A5-S2-01).
        if !activeBatchSafetyStack.isEmpty {
            for idx in activeBatchSafetyStack.indices {
                if scope.revokedEQCapability { activeBatchSafetyStack[idx].revokedEQCapability = true }
                if scope.revokedMalformed { activeBatchSafetyStack[idx].revokedMalformed = true }
                if scope.revokedIdentity { activeBatchSafetyStack[idx].revokedIdentity = true }
                if let ceiling = scope.allowedPresetCeiling {
                    if activeBatchSafetyStack[idx].allowedPresetCeiling == nil {
                        activeBatchSafetyStack[idx].allowedPresetCeiling = ceiling
                    } else {
                        activeBatchSafetyStack[idx].allowedPresetCeiling?.formIntersection(ceiling)
                    }
                }
            }
        }
        activeBatchSafetyStack.append(scope)
        defer {
            _ = activeBatchSafetyStack.popLast()
            if !isDrainingTransport {
                syncDeadline()
                control.didSettle()
            }
        }
        for tracked in events {
            if closed { return }
            switch tracked.event {
            case .write(let rawBytes):
                if let reqID = tracked.requestID, revokedIDs.contains(reqID) {
                    finish(scope.revokedIdentity ? .handshakeFailed : .notConfirmed, allowDetach: true)
                    return
                }
                write(rawBytes, requestID: tracked.requestID)
            case .finished(let id, let result):
                writeAuthorizations.removeValue(forKey: id)
                writeAuthMalformedEpoch.removeValue(forKey: id)
                writeAuthIntegrityToken.removeValue(forKey: id)
                writeAuthInheritedNoiseLevel.removeValue(forKey: id)
                writeAuthEQRevocation.removeValue(forKey: id)
                if let pairedRead = pairedConfirmReadIDs.removeValue(forKey: id), case .failure = result {
                    waiting.removeValue(forKey: pairedRead)
                    incompleteFrameDeferredIDs.remove(pairedRead)
                }
                let allowIncompleteDefer = incompleteFrameDeferredIDs.remove(id) != nil
                guard let completion = waiting.removeValue(forKey: id) else { continue }
                if tracked.incompleteFrameRefusal {
                    completion(.failure(HeadsetError.notConfirmed))
                    continue
                }
                switch result {
                case .success(let packet):
                    if packet != nil {
                        let deferForIncompleteFrame = allowIncompleteDefer
                            && conversation.incompleteFrame
                            && !conversation.currentFrameCorrupt
                            && !conversation.isBroken
                        // Always defer non-nil read/confirmation settlements to `drainTransportLoop`
                        // so every remaining `.received` packet in the same decoded chunk (N4-S2-02),
                        // every already-admitted incoming data callback (A-S5-70), and any non-corrupt
                        // split trailing RFCOMM frame are absorbed before synchronous confirmation runs,
                        // while letting write-ACK completions proceed immediately (A-S5-58).
                        deferredSettlements.append(DeferredSettlement(
                            result: .success(packet),
                            completion: completion,
                            allowIncompleteDefer: allowIncompleteDefer,
                            deadline: deferForIncompleteFrame ? clock() + incompleteFrameSettlementTimeout : nil
                        ))
                    } else {
                        completion(.success(packet))
                    }
                case .failure(.refused(let error)): completion(.failure(HeadsetError.refused(error)))
                case .failure(.timedOut): completion(.failure(HeadsetError.timedOut))
                case .failure(.disconnected): completion(.failure(HeadsetError.disconnected))
                }
            case .received(let packet):
                absorb(packet)
            case .broken:
                finish(.timedOut, allowDetach: true)
            }
        }
        for tracked in cancelledEvents where !closed {
            if case .finished(let id, _) = tracked.event {
                writeAuthorizations.removeValue(forKey: id)
                writeAuthMalformedEpoch.removeValue(forKey: id)
                writeAuthIntegrityToken.removeValue(forKey: id)
                writeAuthInheritedNoiseLevel.removeValue(forKey: id)
                writeAuthEQRevocation.removeValue(forKey: id)
                pairedConfirmReadIDs.removeValue(forKey: id)
                incompleteFrameDeferredIDs.remove(id)
            }
        }
        // Invalidate inherited raw noise observation when a batch contains malformed/corrupt field
        // packets, invalid capability tables, or identity contradictions until a fresh clean report arrives (A9-S2-02).
        if scope.revokedMalformed || scope.revokedEQCapability || scope.revokedIdentity {
            noiseInvalidationEpoch &+= 1
            latestRawNoise = nil
        }
    }

    private func absorb(_ packet: Packet) {
        if packet.kind == .command, let opcode = packet.opcode {
            // 0. Independent model identity consistency enforcement (A5-S2-03).
            if packet.body == [0x05] || (packet.body.count >= 2 && packet.body[0] == 0x05 && packet.body[1] == 0x01) {
                if let name = Self.independentParseModelName(packet.body) {
                    let norm = Self.normalizedModel(name)
                    if let prev = observedModelIdentity, prev != norm {
                        modelIdentityContradicted = true
                        profile = .discovery
                        verifiedLiveEqualizerCapability = nil
                        conversation.liveEqualizerCapability = nil
                        finish(.handshakeFailed, allowDetach: true)
                        return
                    }
                    if profile != .discovery, !profile.matches(model: name) {
                        modelIdentityContradicted = true
                        profile = .discovery
                        verifiedLiveEqualizerCapability = nil
                        conversation.liveEqualizerCapability = nil
                        finish(.handshakeFailed, allowDetach: true)
                        return
                    }
                    observedModelIdentity = norm
                } else {
                    modelIdentityContradicted = true
                    profile = .discovery
                    verifiedLiveEqualizerCapability = nil
                    conversation.liveEqualizerCapability = nil
                    finish(.handshakeFailed, allowDetach: true)
                    return
                }
            }

            // 1. Strict profile-specific live EQ capability verification from live `0x51` (A2-S2-03, A3-S2-02, N4-S2-01, A5-S2-09, A7-S2-01, A8-S2-01).
            if opcode == 0x51, let layout = profile.equalizer, isRelevantCapabilityPacket(packet, layout: layout) {
                verifiedLiveEqualizerCapability = EqualizerCapability.verifiedLive(
                    body: packet.body,
                    profile: profile
                )
                conversation.liveEqualizerCapability = verifiedLiveEqualizerCapability
                if let nextCap = verifiedLiveEqualizerCapability {
                    let allowedCodes = Set(nextCap.presets.map(\.code))
                    for code in profile.presets where !allowedCodes.contains(code) {
                        eqPresetRevocationEpoch[code, default: 0] &+= 1
                    }
                } else {
                    eqAllRevocationEpoch &+= 1
                    noiseInvalidationEpoch &+= 1
                    latestRawNoise = nil
                    control.corruptFrame()
                }
                _ = revokeIncompatibleUnsentEQSetters(against: verifiedLiveEqualizerCapability)
            }

            // 2. Full-transaction sticky ULT conflict observation with complete preset & gain validation (A2-S2-02, A3-S2-03, A10-S2-06).
            // Exclude unrelated non-0x03 EQ subtypes (e.g. `59 00 ...`) matching `UltWearTests`, while
            // still latching missing-subtype `[0x57]`/`[0x59]` and malformed `0x03` reports.
            if ultEditObserving, (opcode == 0x57 || opcode == 0x59) {
                let unrelatedULT = packet.body.count >= 2 && packet.body[1] != 0x03
                if !unrelatedULT {
                    if !Self.isValidRawULTSetting(packet.body) {
                        ultObservedConflict = true
                    } else if let expected = ultObservedMode {
                        if packet.body[3] != expected {
                            ultObservedConflict = true
                        }
                    } else {
                        ultObservedMode = packet.body[3]
                    }
                }
            }

            // 3. Independent raw latest-observation tracking decoupled from display HeadsetState (A3-S2-04, A5-S2-06).
            switch opcode {
            case 0xE7, 0xE9:
                guard profile.hasDSEE else { break }
                if packet.body.count == 3, packet.body[1] == 0x01, packet.body[2] <= 1 {
                    latestRawDSEE = (valid: true, enabled: packet.body[2] == 1)
                } else {
                    latestRawDSEE = (valid: false, enabled: false)
                    latestRawNoise = nil
                    transportIntegrityEpoch &+= 1
                    noiseInvalidationEpoch &+= 1
                    malformedEpoch &+= 1
                    control.corruptFrame()
                }
            case 0x57, 0x59:
                if let layout = profile.equalizer {
                    let unrelatedULT = layout == .ultSixBand && packet.body.count >= 2 && packet.body[1] != 0x03
                    if !unrelatedULT {
                        if let setting = EqualizerSetting(body: packet.body, center: center, layout: layout),
                           profile.presets.contains(setting.preset) {
                            latestRawEQ = (valid: true, setting: setting)
                        } else {
                            latestRawEQ = (valid: false, setting: nil)
                            latestRawNoise = nil
                            transportIntegrityEpoch &+= 1
                            noiseInvalidationEpoch &+= 1
                            malformedEpoch &+= 1
                            control.corruptFrame()
                        }
                    }
                }
            case 0x67, 0x69:
                if let sub = profile.noiseSubType {
                    let unrelatedULT = profile == .ultWear && packet.body.count >= 2 && packet.body[1] != sub
                    if !unrelatedULT {
                        let valid: Bool
                        if sub == 0x19 {
                            valid = XM6Noise(body: packet.body) != nil && NoiseControl(body: packet.body, subType: sub) != nil
                        } else {
                            valid = packet.body.count == 7
                                && packet.body[1] == sub
                                && packet.body[2] == 0x01
                                && packet.body[3] <= 1
                                && packet.body[4] <= 1
                                && packet.body[5] <= 1
                                && packet.body[6] <= 20
                                && NoiseControl(body: packet.body, subType: sub) != nil
                        }
                        latestRawNoise = (valid: valid, body: packet.body)
                        let reproducibleRaw: Bool = if !valid {
                            false
                        } else if sub == 0x19 {
                            XM6Noise(body: packet.body)?.reproducible != nil
                        } else {
                            packet.body[6] >= 1 && packet.body[6] <= 20
                        }
                        if !reproducibleRaw {
                            noiseInvalidationEpoch &+= 1
                        }
                        if !valid {
                            transportIntegrityEpoch &+= 1
                            malformedEpoch &+= 1
                            control.corruptFrame()
                        }
                    }
                }
            default:
                break
            }
        }

        if profile == .wh1000xm6 { control.received(packet) }
        if state.apply(packet, profile: profile) { onStateChange?(state) }
    }

    private func effectiveLiveCapabilityForWrite() -> EqualizerCapability? {
        if activeBatchSafetyStack.contains(where: { $0.revokedEQCapability }) {
            return nil
        }
        guard let base = verifiedLiveEqualizerCapability else {
            return nil
        }
        var combinedCeiling: Set<UInt8>?
        for frame in activeBatchSafetyStack {
            if let ceiling = frame.allowedPresetCeiling {
                if combinedCeiling == nil {
                    combinedCeiling = ceiling
                } else {
                    combinedCeiling?.formIntersection(ceiling)
                }
            }
        }
        guard let ceiling = combinedCeiling else { return base }
        let allowed = base.presets.filter { ceiling.contains($0.code) }
        guard !allowed.isEmpty else { return nil }
        return EqualizerCapability(bandCount: base.bandCount, levelSteps: base.levelSteps, presets: allowed)
    }

    private func write(_ rawBytes: [UInt8], requestID: Conversation.RequestID?) {
        guard let channel, !closed else { return }
        let bytes = corruptOutgoingFrame?(rawBytes, requestID) ?? rawBytes
        var auth: WriteAuthorization? = requestID.flatMap { writeAuthorizations.removeValue(forKey: $0) }
        let authEpoch: UInt64? = requestID.flatMap { writeAuthMalformedEpoch.removeValue(forKey: $0) }
        let authToken: ControlAdmissionToken? = requestID.flatMap { writeAuthIntegrityToken.removeValue(forKey: $0) }
        let authInheritedNoiseLevel: Int? = requestID.flatMap { writeAuthInheritedNoiseLevel.removeValue(forKey: $0) }
        let authEQRev: (preset: UInt8, all: UInt64, presetEpoch: UInt64)? = requestID.flatMap { writeAuthEQRevocation.removeValue(forKey: $0) }
        let expectedKind: ExpectedFrameKind = if requestID == nil {
            .ack
        } else if auth != nil {
            .setter
        } else {
            .read
        }
        // Fail closed immediately on contradictory model identity before any read or setter escapes (A5-S2-03).
        if expectedKind != .ack,
           modelIdentityContradicted || activeBatchSafetyStack.contains(where: { $0.revokedIdentity }) {
            finish(.handshakeFailed, allowDetach: true)
            return
        }
        // Revalidate transaction-scoped live setter preconditions immediately before submission
        // (A4-S2-03, A5-S2-06, A7-S2-02, A8-S2-01, A10-S2-01, A10-S2-02, A10-S2-05).
        if expectedKind == .setter {
            if let authEQRev, wasEQPresetRevoked(authEQRev.preset, since: (all: authEQRev.all, preset: authEQRev.presetEpoch)) {
                finish(.refused(.malformedCommand(0x58)), allowDetach: true)
                return
            }
            let integrityBroken = authToken.map { !isIntegrityIntact(since: $0) } ?? false
            let batchMalformed = activeBatchSafetyStack.contains(where: { $0.revokedMalformed })
            let malformedTripped = batchMalformed || (authEpoch != nil && authEpoch != malformedEpoch)
            let streamUnsafe = conversation.incompleteFrame || conversation.currentFrameCorrupt
            let inheritedNoiseInvalid: Bool = {
                guard let inheritedLevel = authInheritedNoiseLevel else { return false }
                guard let authToken else { return !hasVerifiedLiveNoise || latestRawNoiseBody.map { Int($0[6]) == inheritedLevel } != true }
                return !isInheritedNoiseValid(level: inheritedLevel, since: authToken)
            }()
            let ultNoiseMissing: Bool = {
                guard profile == .ultWear, case .noise = auth?.intent else { return false }
                if let authToken { return !isULTNoiseValid(since: authToken) }
                return state.noise == nil || latestRawNoise?.valid != true
            }()
            let ultEqConflict: Bool = {
                guard profile == .ultWear else { return false }
                switch auth?.intent {
                case .eqPreset, .eqManualCurve: return ultObservedConflict
                default: return false
                }
            }()
            let actionNoiseInvalid: Bool = {
                guard control.reserved, case .noise = auth?.intent else { return false }
                return latestRawNoise?.valid != true
            }()
            if integrityBroken || malformedTripped || streamUnsafe || inheritedNoiseInvalid || ultNoiseMissing || ultEqConflict || actionNoiseInvalid {
                finish(.notConfirmed, allowDetach: true)
                return
            }
        }
        do {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: bytes,
                profile: profile,
                expectedKind: expectedKind,
                liveCapability: effectiveLiveCapabilityForWrite(),
                requireLiveCapabilityForEQ: true,
                authorization: &auth
            )
        } catch {
            lastGuardRejection = error
            transportLog.error("outgoing frame guard rejected frame: \(String(describing: error), privacy: .public)")
            finish(.refused(.malformedCommand(0)), allowDetach: true)
            return
        }
        // Coordinate outgoing request commitment against intervening off-main data, owned write failures,
        // and channel closures while preserving genuine synchronous inline main-thread replies and ignoring
        // stale/duplicate write failures (A2-S2-10, A-S5-58, A-S5-61, A-S5-64).
        if expectedKind == .ack {
            if hasPendingTerminalLocalEvent() || externalEventGate?.hasPendingTerminalEvent == true {
                finish(.disconnected, allowDetach: true)
                return
            }
        } else {
            let hasTerminal = hasPendingTerminalLocalEvent()
            let hasData = pendingTransportEvents.contains { event in
                if case .data = event { return true }
                return false
            }
            if hasTerminal || hasData {
                finish(hasTerminal ? .disconnected : .notConfirmed, allowDetach: true)
                return
            }
            if let gate = externalEventGate,
               let rejection = gate.beginRequestSubmission(expectedEpoch: currentPumpAdmissionEpoch) {
                finish(rejection, allowDetach: true)
                return
            }
        }
        let submittedGate: (any SessionExternalEventGate)? = (expectedKind != .ack) ? externalEventGate : nil
        if logFrames { logTraffic("out", bytes) }
        var submitThrew = false
        do {
            try pendingWrites.submit(bytes) { ptr, len, refcon in
                channel.writeAsync(ptr, length: len, refcon: refcon)
            }
        } catch {
            submitThrew = true
            if let submittedGate { _ = submittedGate.endRequestSubmission() }
            transportLog.error("write failed: \(String(format: "%@", String(describing: error)), privacy: .public)")
            if waitingForWriteDrain && pendingWrites.inFlightCount == 0 {
                // Reentrant close entered write-drain while this send was on the stack; now that
                // the send synchronously failed and released its slot, finalize immediately (A8-S2-04).
                completeDrainedClose(confirmedTerminal: true)
            } else {
                finish(.disconnected, allowDetach: true)
            }
        }
        if !submitThrew, let submittedGate, let raceError = submittedGate.endRequestSubmission() {
            if !closed {
                finish(raceError, allowDetach: true)
            }
        }
    }

    // MARK: - Blood-backed Session Helpers

    private static func noiseModeCode(_ mode: NoiseMode) -> UInt8 {
        switch mode {
        case .off: 0
        case .noiseCancelling: 1
        case .ambient: 2
        }
    }

    package static func profileCode(_ profile: DeviceProfile) -> UInt8 {
        if profile == .wh1000xm6 { return 1 }
        if profile == .wh1000xm5 { return 2 }
        if profile == .wf1000xm5 { return 3 }
        if profile == .ultWear { return 4 }
        return 0
    }

    package static func confirmsNoise(
        _ body: [UInt8],
        target: NoiseControl,
        profile: DeviceProfile,
        latest: HeadsetState,
        latestRawBody: [UInt8]? = nil,
        latestRawValid: Bool = true
    ) -> Bool {
        guard latestRawValid, let sub = profile.noiseSubType, let now = latest.noise else { return false }
        // Guarantee pairwise disjoint storage from `body` across C-ABI (A4-S2-08) even if Swift
        // Copy-on-Write shared the same backing array between `reply.body` and `latestRawNoise.body`.
        let hasRaw: UInt8 = latestRawBody != nil ? 1 : 0
        var rawOwned: [UInt8] = []
        if let latestRawBody {
            rawOwned.reserveCapacity(latestRawBody.count)
            rawOwned.append(contentsOf: latestRawBody)
        }
        return (try? BloodRuntime.call {
            BloodRuntime.withNonNullInput(body) { ptr, len in
                BloodRuntime.withNonNullInput(rawOwned) { rawPtr, rawLen in
                    precondition(UnsafeRawPointer(ptr) != UnsafeRawPointer(rawPtr))
                    return muffle_session_confirms_noise(
                        ptr, len,
                        profileCode(profile),
                        sub,
                        noiseModeCode(target.mode),
                        target.focusOnVoice ? 1 : 0,
                        UInt8(clamping: target.ambientLevel),
                        1,
                        noiseModeCode(now.mode),
                        now.focusOnVoice ? 1 : 0,
                        UInt8(clamping: now.ambientLevel),
                        hasRaw,
                        rawPtr, rawLen,
                        latest.ultAmbientLevel != nil ? 1 : 0,
                        latest.ultAmbientLevel ?? 0
                    ) == 1
                }
            }
        }) ?? false
    }

    package static func confirmsDSEE(_ body: [UInt8], expected: Bool, latest: Bool?) -> Bool {
        guard let latest else { return false }
        return (try? BloodRuntime.call {
            BloodRuntime.withNonNullInput(body) { ptr, len in
                muffle_session_confirm_dsee(ptr, len, expected ? 1 : 0, 1, latest ? 1 : 0) == 1
            }
        }) ?? false
    }

    package static func confirmsEQ(
        _ body: [UInt8],
        layout: DeviceProfile.EqualizerLayout,
        center: Int,
        expectedPreset: UInt8,
        expectedBands: [Int]?,
        latest: EqualizerSetting?
    ) -> Bool {
        guard (1...127).contains(center), let latest else { return false }
        let checkBands: UInt8 = expectedBands != nil ? 1 : 0
        let intBands = expectedBands?.map { Int32(clamping: $0) } ?? []
        let latestBandsMatch: UInt8 = (expectedBands == nil || latest.bands == expectedBands) ? 1 : 0
        return (try? BloodRuntime.call {
            BloodRuntime.withNonNullInput(body) { ptr, len in
                BloodRuntime.withNonNullInt32Input(intBands) { bPtr, bLen in
                    muffle_session_confirm_eq(
                        ptr, len,
                        eqLayoutCode(layout),
                        Int32(center),
                        expectedPreset,
                        checkBands,
                        bPtr, bLen,
                        1,
                        latest.preset,
                        latestBandsMatch
                    ) == 1
                }
            }
        }) ?? false
    }

    package static func matches(_ actual: NoiseControl, _ target: NoiseControl) -> Bool {
        (try? BloodRuntime.call {
            muffle_session_matches_noise(
                noiseModeCode(actual.mode), actual.focusOnVoice ? 1 : 0, UInt8(clamping: actual.ambientLevel),
                noiseModeCode(target.mode), target.focusOnVoice ? 1 : 0, UInt8(clamping: target.ambientLevel)
            ) == 1
        }) ?? false
    }
}
