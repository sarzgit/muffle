import BloodBridge
import BloodMuffle

/// What a request waits for after its ACK.
public struct ReplyPattern: Equatable, Sendable {
    public var opcode: UInt8
    /// When set, the reply's second byte must match. The EQ describe reply (51) uses a different
    /// sub-type from its request, so it matches on opcode alone.
    public var subType: UInt8?

    public init(opcode: UInt8, subType: UInt8?) {
        self.opcode = opcode
        self.subType = subType
    }

    func matches(_ packet: Packet) -> Bool {
        // Table 1 only: a table 2 frame with the same opcode means something else.
        guard packet.kind == .command, packet.opcode == opcode else { return false }
        guard let subType else { return true }
        return packet.body.count > 1 && packet.body[1] == subType
    }
}

public struct Request: Equatable, Sendable {
    public let body: [UInt8]
    /// nil: done when the headphones ACK it (setters). Otherwise: done when the matching reply arrives.
    public let reply: ReplyPattern?
    public let timeout: Double

    /// Internal so callers can't pair a body with the wrong completion rule; use `read` or `write`.
    init(body: [UInt8], reply: ReplyPattern?, timeout: Double) {
        self.body = body
        self.reply = reply
        self.timeout = timeout
    }

    public static let defaultTimeout = 3.0

    /// A read. Its reply is opcode + 1 with the same sub-type. A setter's notification is opcode + 3
    /// (69, 59, E9), so a notification can never be mistaken for a read's reply.
    public static func read(_ body: [UInt8], matchSubType: Bool = true, timeout: Double = defaultTimeout) -> Request {
        precondition(!body.isEmpty && !OpcodeGate.setters.contains(body[0]), "not a read")
        let subType = matchSubType && body.count > 1 ? body[1] : nil
        return Request(body: body, reply: ReplyPattern(opcode: body[0] &+ 1, subType: subType), timeout: timeout)
    }

    /// A setter. It completes on ACK; callers confirm the new state with a fresh read.
    public static func write(_ body: [UInt8], timeout: Double = defaultTimeout) -> Request {
        precondition(!body.isEmpty && OpcodeGate.setters.contains(body[0]), "not a setter")
        return Request(body: body, reply: nil, timeout: timeout)
    }
}

/// The link protocol as a pure value-copy state machine backed by Blood `muffle_core.session`
/// (`muffle_session_enqueue_check`, `muffle_session_step_receive`, `muffle_session_check_timeout`).
/// It never touches Bluetooth; callers retain true Swift value-copy semantics across copies.
public struct Conversation: Sendable {
    public typealias RequestID = UInt64

    public enum Failure: Error, Equatable, Sendable {
        /// The safety gate refused the command. Nothing was sent.
        case refused(WireError)
        /// No ACK or reply in time. The channel can't be trusted any more and must be reopened.
        case timedOut
        /// The channel closed or was already broken.
        case disconnected
    }

    public enum Event: Equatable, Sendable {
        /// Bytes to write to the channel.
        case write([UInt8])
        case finished(RequestID, Result<Packet?, Failure>)
        /// Every new non-ACK frame, in the order it arrived, including replies. Apply state from
        /// these, never from `finished`, so an older reply can't overwrite a newer notification.
        case received(Packet)
        /// A request timed out. Every pending request has failed; close and reopen the channel.
        case broken
    }

    package struct TrackedEvent: Equatable, Sendable {
        package let event: Event
        /// For `.write` events originating from a queued `Request`, carries that request's exact ID.
        /// For auto-ACK `.write` events and non-write events, this is `nil`.
        package let requestID: RequestID?
        /// True when a hardware setter (and any paired confirmation read) was refused at pump time
        /// because an incoming frame was incomplete or corrupt (A7-S2-02).
        package let incompleteFrameRefusal: Bool

        package init(_ event: Event, requestID: RequestID? = nil, incompleteFrameRefusal: Bool = false) {
            self.event = event
            self.requestID = requestID
            self.incompleteFrameRefusal = incompleteFrameRefusal
        }
    }

    private struct QueueEntry: Sendable {
        let id: RequestID
        let request: Request
        let pairedConfirmID: RequestID?
    }

    private struct InFlight {
        let id: RequestID
        let request: Request
        let sequence: UInt8
        let deadline: Double
        var acked = false
        /// A matching reply that arrived before our ACK. Delivered once the ACK lands.
        var earlyReply: Packet?
        /// Frames whose start delimiter arrived before the request went out (including one half-received
        /// at that moment, or later in the same read) can't be its ACK or reply.
        let startsSeenAtSend: UInt64
    }

    private var queue: [QueueEntry] = []
    private var inFlight: InFlight?
    private var nextSequence: UInt8 = 0
    private var nextID: RequestID = 1
    private var stream = PacketStream()
    /// Last non-ACK frame handed on. The headphones resend a frame when our ACK is lost, with the same
    /// sequence; a genuinely new frame always flips it.
    private var lastDelivered: Packet?

    public private(set) var isBroken = false

    /// The model's command profile. Every request is checked against it when queued and again when
    /// encoded. Starts as `discovery` (hello, model and firmware only) until the model is identified.
    public var profile: DeviceProfile
    /// When true (production `SessionEngine`), Blood's `muffle_session_enqueue_check` enforces the
    /// live advertised `liveEqualizerCapability` table at enqueue and pump time (A5-S2-09).
    package var requireLiveEQCapability: Bool
    /// When true (production `SessionEngine`), `Conversation` does NOT auto-pump queued requests
    /// inside `enqueue` or `receive`; `SessionEngine` explicitly calls `pumpNextTracked(now:)` only
    /// after draining all already-received bytes so `startsSeenAtSend` binds directly to physical
    /// `writeAsync` submission (A6-S2-01, A6-S2-02).
    package var manualPump: Bool
    /// Live advertised EQ capability synced by `SessionEngine` from validated `0x51` frames.
    package var liveEqualizerCapability: EqualizerCapability?
    /// Injectable ACK encoder hook (defaults to `PacketEncoder.ack(for:)`) for fault-injection tests.
    package var ackEncoder: @Sendable (Packet) throws -> [UInt8] = { try PacketEncoder.ack(for: $0) }
    /// Injectable command encoder hook (defaults to `PacketEncoder.command`) for mid-batch pump fault tests (A8-S2-03).
    package var commandEncoder: @Sendable ([UInt8], UInt8, DeviceProfile) throws(WireError) -> [UInt8] = {
        try PacketEncoder.command($0, sequence: $1, profile: $2)
    }

    public init(profile: DeviceProfile = .discovery) {
        self.profile = profile
        self.requireLiveEQCapability = false
        self.manualPump = false
        self.liveEqualizerCapability = nil
    }

    package init(profile: DeviceProfile = .discovery, requireLiveEQCapability: Bool, manualPump: Bool = false) {
        self.profile = profile
        self.requireLiveEQCapability = requireLiveEQCapability
        self.manualPump = manualPump
        self.liveEqualizerCapability = nil
    }

    public var pendingCount: Int { queue.count + (inFlight == nil ? 0 : 1) }

    private func validateEnqueue(_ request: Request) -> Failure? {
        var spec = BloodWire.profileSpec(for: profile)
        let reqLive: UInt8 = requireLiveEQCapability ? 1 : 0
        let hasCap: UInt8 = liveEqualizerCapability != nil ? 1 : 0
        let capBands: UInt8 = UInt8(clamping: liveEqualizerCapability?.bandCount ?? 0)
        let capSteps: UInt8 = UInt8(clamping: liveEqualizerCapability?.levelSteps ?? 0)
        let capPresets: [UInt8] = liveEqualizerCapability?.presets.map(\.code) ?? []
        let res: muffle_core_wire_WireResult
        do {
            res = try BloodRuntime.call {
                BloodRuntime.withNonNullInput(request.body) { ptr, len in
                    BloodRuntime.withNonNullInput(capPresets) { capPtr, capLen in
                        precondition(UnsafeRawPointer(ptr) != UnsafeRawPointer(capPtr))
                        return muffle_session_enqueue_check(
                            isBroken ? 1 : 0,
                            ptr, len,
                            &spec,
                            request.reply == nil ? 1 : 0,
                            reqLive,
                            hasCap,
                            capBands,
                            capSteps,
                            capPtr, capLen
                        )
                    }
                }
            }
        } catch {
            return .refused(request.body.first.map(WireError.malformedCommand) ?? .emptyCommand)
        }
        if res.status == 0 { return nil }
        if res.status == 9 { return .disconnected }
        return .refused(BloodWire.mapError(res, bodyCount: request.body.count))
    }

    /// Queues a request. Commands the gate refuses fail at once and never reach the queue.
    public mutating func enqueue(_ request: Request, now: Double) -> (RequestID, [Event]) {
        let (id, tracked) = enqueueTracked(request, now: now)
        return (id, tracked.map(\.event))
    }

    package mutating func enqueueTracked(_ request: Request, now: Double) -> (RequestID, [TrackedEvent]) {
        let id = nextID
        nextID += 1
        if let failure = validateEnqueue(request) {
            return (id, [TrackedEvent(.finished(id, .failure(failure)))])
        }
        queue.append(QueueEntry(id: id, request: request, pairedConfirmID: nil))
        return (id, manualPump ? [] : pumpTracked(now: now))
    }

    /// Atomically validates ALL requests in `requests` BEFORE appending any to `queue` (A7-S2-04).
    /// If any request (first, middle, or last) fails validation, ZERO requests enter `queue` and
    /// ZERO bytes are pumped or transmitted.
    package mutating func enqueueBatchTracked(
        _ requests: [Request],
        now: Double
    ) -> Result<(ids: [RequestID], events: [TrackedEvent]), Failure> {
        guard !requests.isEmpty else { return .success(([], [])) }
        for request in requests {
            if let failure = validateEnqueue(request) {
                return .failure(failure)
            }
        }
        var ids: [RequestID] = []
        ids.reserveCapacity(requests.count)
        for request in requests {
            let id = nextID
            nextID += 1
            ids.append(id)
            queue.append(QueueEntry(id: id, request: request, pairedConfirmID: nil))
        }
        return .success((ids, manualPump ? [] : pumpTracked(now: now)))
    }

    /// Atomically validates BOTH a setter and its confirmation read BEFORE enqueueing either (A3-S2-01).
    /// Stores `pairedConfirmID: readID` on the write entry so pump-time refusal atomically cancels
    /// the paired confirmation read without ever pumping an orphan read (A7-S2-03).
    package mutating func enqueueTransaction(
        write: Request,
        confirm: Request,
        now: Double
    ) -> Result<(writeID: RequestID, readID: RequestID, events: [TrackedEvent]), Failure> {
        if let failure = validateEnqueue(write) { return .failure(failure) }
        if let failure = validateEnqueue(confirm) { return .failure(failure) }
        let writeID = nextID
        nextID += 1
        let readID = nextID
        nextID += 1
        queue.append(QueueEntry(id: writeID, request: write, pairedConfirmID: readID))
        queue.append(QueueEntry(id: readID, request: confirm, pairedConfirmID: nil))
        return .success((writeID, readID, manualPump ? [] : pumpTracked(now: now)))
    }

    /// Pumps the next single queued request into `inFlight` (re-validating live capabilities in Blood
    /// right before encoding and binding `startsSeenAtSend` immediately prior to `writeAsync`) (A6-S2-02).
    package mutating func pumpNextTracked(now: Double) -> [TrackedEvent] {
        guard !isBroken else { return [] }
        return pumpTracked(now: now)
    }

    /// Removes any still-queued (unsent) requests matching `ids`, returning `.finished(..., .failure(.disconnected))`
    /// so transport corruption immediately prevents queued setters from ever pumping (A3-S2-01).
    package mutating func cancelQueued(ids: Set<RequestID>) -> [TrackedEvent] {
        guard !ids.isEmpty else { return [] }
        var removed: [TrackedEvent] = []
        queue.removeAll { item in
            if ids.contains(item.id) {
                removed.append(TrackedEvent(.finished(item.id, .failure(.disconnected))))
                return true
            }
            return false
        }
        return removed
    }

    private func isTimedOut(now: Double) -> Bool {
        guard let current = inFlight else { return false }
        let expired = (try? BloodRuntime.call {
            muffle_session_check_timeout(1, current.deadline, now)
        }) ?? 1
        return expired != 0
    }

    /// The observer sees every decoded non-ACK before retransmission filtering. The flag is
    /// true only for the first fresh reply eligible to satisfy the request in flight.
    package mutating func receiveObserved<S: Sequence<UInt8>>(
        _ bytes: S, now: Double, observe: (Packet, Bool) -> Void
    ) -> [Event] {
        receiveObservedTracked(bytes, now: now, observe: observe).map(\.event)
    }

    package mutating func receiveObservedTracked<S: Sequence<UInt8>>(
        _ bytes: S, now: Double, observe: (Packet, Bool) -> Void
    ) -> [TrackedEvent] {
        if isTimedOut(now: now) {
            return breakDownTracked(.timedOut) + [TrackedEvent(.broken)]
        }
        // The whole read is decoded before any of it is handled, so a request sent while handling it
        // sees every frame of this read as older than itself.
        var events: [TrackedEvent] = []
        for (packet, start) in stream.feedWithStarts(bytes) {
            events += handleTracked(packet, start: start, now: now, observe: observe)
            if isBroken {
                // Strip every queued write AND convert any earlier `.finished(.success)` in this
                // same broken receive batch into `.failure(.disconnected)` so a broken callback
                // can never confirm a transaction before failing (A2-S2-05, A4-S2-04).
                return events.compactMap { tracked in
                    switch tracked.event {
                    case .write:
                        return nil
                    case .finished(let id, .success):
                        return TrackedEvent(.finished(id, .failure(.disconnected)), requestID: tracked.requestID)
                    default:
                        return tracked
                    }
                }
            }
        }
        return events
    }

    public mutating func receive<S: Sequence<UInt8>>(_ bytes: S, now: Double) -> [Event] {
        receiveObserved(bytes, now: now) { _, _ in }
    }

    package var droppedFrames: Int { stream.droppedFrames }
    package var incompleteFrame: Bool { stream.inFrame }
    package var currentFrameCorrupt: Bool { stream.currentIsCorrupt }
    package mutating func setStreamAdvanceForTest(_ fn: @escaping PacketStream.StreamAdvanceFn) {
        stream.streamAdvance = fn
    }
    package var nextDeadline: Double? { isBroken ? nil : inFlight?.deadline }

    /// Call regularly. Fails the in-flight request once its deadline passes.
    public mutating func tick(now: Double) -> [Event] {
        tickTracked(now: now).map(\.event)
    }

    package mutating func tickTracked(now: Double) -> [TrackedEvent] {
        guard isTimedOut(now: now) else { return [] }
        return breakDownTracked(.timedOut) + [TrackedEvent(.broken)]
    }

    /// The channel closed. Fails everything pending.
    public mutating func disconnect() -> [Event] {
        breakDownTracked(.disconnected).map(\.event)
    }

    // MARK: - Internals

    private mutating func handleTracked(
        _ packet: Packet,
        start: UInt64,
        now: Double,
        observe: (Packet, Bool) -> Void
    ) -> [TrackedEvent] {
        if isBroken { return [] }
        let isDuplicate = packet == lastDelivered
        let step: muffle_core_session_ReceiveStep
        do {
            let hasInFlight: UInt8 = inFlight != nil ? 1 : 0
            let acked: UInt8 = inFlight?.acked == true ? 1 : 0
            let seq: UInt8 = inFlight?.sequence ?? 0
            let isSetter: UInt8 = inFlight?.request.reply == nil ? 1 : 0
            let hasEarly: UInt8 = inFlight?.earlyReply != nil ? 1 : 0
            let startsAtSend: UInt64 = inFlight?.startsSeenAtSend ?? 0
            let replyOp: UInt8 = inFlight?.request.reply?.opcode ?? 0
            let hasReplySub: UInt8 = inFlight?.request.reply?.subType != nil ? 1 : 0
            let replySub: UInt8 = inFlight?.request.reply?.subType ?? 0
            step = try BloodRuntime.call {
                BloodRuntime.withNonNullInput(packet.body) { ptr, len in
                    muffle_session_step_receive(
                        0,
                        hasInFlight,
                        acked,
                        seq,
                        isSetter,
                        hasEarly,
                        startsAtSend,
                        start,
                        packet.dataType,
                        packet.sequence,
                        ptr, len,
                        replyOp,
                        hasReplySub,
                        replySub,
                        isDuplicate ? 1 : 0
                    )
                }
            }
        } catch {
            return breakDownTracked(.disconnected) + [TrackedEvent(.broken)]
        }

        if packet.needsAck {
            observe(packet, step.observe_expected == 1)
        }

        // ACK handling (actions 0..3 when dataType == 0x01)
        if packet.kind == .ack {
            guard var current = inFlight else { return [] }
            switch step.action {
            case 1:
                nextSequence = step.next_sequence
                return finishTracked(.success(nil), now: now)
            case 2:
                nextSequence = step.next_sequence
                if let early = current.earlyReply {
                    return finishTracked(.success(early), now: now)
                }
                return breakDownTracked(.disconnected) + [TrackedEvent(.broken)]
            case 3:
                nextSequence = step.next_sequence
                current.acked = true
                inFlight = current
                return []
            default:
                return []
            }
        }

        // Non-ACK frame: always emit auto-ACK first; fail closed on ACK encoder error.
        var events: [TrackedEvent] = []
        if step.send_ack == 1 {
            do {
                let ack = try ackEncoder(packet)
                events.append(TrackedEvent(.write(ack), requestID: nil))
            } catch {
                return breakDownTracked(.disconnected) + [TrackedEvent(.broken)]
            }
        }
        guard step.deliver == 1 else { return events }
        lastDelivered = packet
        events.append(TrackedEvent(.received(packet)))

        switch step.action {
        case 6: // RX_ACTION_DELIVER_AND_FINISH_READ
            return events + finishTracked(.success(packet), now: now)
        case 7: // RX_ACTION_DELIVER_AND_STORE_EARLY
            if var current = inFlight {
                current.earlyReply = packet
                inFlight = current
            }
            return events
        default:
            return events
        }
    }

    private mutating func finishTracked(_ result: Result<Packet?, Failure>, now: Double) -> [TrackedEvent] {
        guard let current = inFlight else { return [] }
        inFlight = nil
        return [TrackedEvent(.finished(current.id, result))] + (manualPump ? [] : pumpTracked(now: now))
    }

    private mutating func pumpTracked(now: Double) -> [TrackedEvent] {
        var events: [TrackedEvent] = []
        while inFlight == nil, !queue.isEmpty {
            let head = queue[0]
            var spec = BloodWire.profileSpec(for: profile)
            let reqLive: UInt8 = requireLiveEQCapability ? 1 : 0
            let hasCap: UInt8 = liveEqualizerCapability != nil ? 1 : 0
            let capBands: UInt8 = UInt8(clamping: liveEqualizerCapability?.bandCount ?? 0)
            let capSteps: UInt8 = UInt8(clamping: liveEqualizerCapability?.levelSteps ?? 0)
            let capPresets: [UInt8] = liveEqualizerCapability?.presets.map(\.code) ?? []
            let decision: muffle_core_session_PumpDecision
            do {
                decision = try BloodRuntime.call {
                    BloodRuntime.withNonNullInput(head.request.body) { ptr, len in
                        BloodRuntime.withNonNullInput(capPresets) { capPtr, capLen in
                            precondition(UnsafeRawPointer(ptr) != UnsafeRawPointer(capPtr))
                            return muffle_session_plan_pump(
                                isBroken ? 1 : 0,
                                inFlight != nil ? 1 : 0,
                                UInt64(queue.count),
                                manualPump ? 1 : 0,
                                stream.inFrame ? 1 : 0,
                                stream.currentIsCorrupt ? 1 : 0,
                                head.pairedConfirmID != nil ? 1 : 0,
                                ptr, len,
                                &spec,
                                head.request.reply == nil ? 1 : 0,
                                reqLive,
                                hasCap,
                                capBands,
                                capSteps,
                                capPtr, capLen,
                                now,
                                head.request.timeout
                            )
                        }
                    }
                }
            } catch {
                let next = queue.removeFirst()
                let err: Failure = .refused(next.request.body.first.map(WireError.malformedCommand) ?? .emptyCommand)
                events.append(TrackedEvent(.finished(next.id, .failure(err))))
                if let confirmID = next.pairedConfirmID {
                    queue.removeAll { $0.id == confirmID }
                    events.append(TrackedEvent(.finished(confirmID, .failure(err))))
                }
                if manualPump { break }
                continue
            }

            if decision.action == 0 { // PUMP_IDLE
                break
            }

            let next = queue.removeFirst()
            if decision.action == 2 || decision.action == 3 { // PUMP_FAIL_REQUEST / PUMP_FAIL_AND_CANCEL_PAIRED
                let isIncomplete = decision.wire_status == 10
                let failure: Failure
                if decision.wire_status == 9 || isIncomplete {
                    failure = .disconnected
                } else {
                    let wr = muffle_core_wire_WireResult(
                        status: decision.wire_status,
                        detail: decision.wire_error_detail,
                        pad0: 0, pad1: 0, pad2: 0,
                        written: 0, required: 0
                    )
                    failure = .refused(BloodWire.mapError(wr, bodyCount: next.request.body.count))
                }
                events.append(TrackedEvent(.finished(next.id, .failure(failure)), incompleteFrameRefusal: isIncomplete))
                if decision.action == 3, let confirmID = next.pairedConfirmID {
                    queue.removeAll { $0.id == confirmID }
                    events.append(TrackedEvent(.finished(confirmID, .failure(failure)), incompleteFrameRefusal: isIncomplete))
                }
                // In manual-pump mode, return immediately so SessionEngine processes failures and
                // cancels any remaining batch members BEFORE pumping the next queued item (A8-S2-03).
                if manualPump { break }
                continue
            }

            if decision.action == 1 { // PUMP_ENCODE_AND_SEND
                do {
                    let bytes = try commandEncoder(next.request.body, nextSequence, profile)
                    inFlight = InFlight(
                        id: next.id, request: next.request, sequence: nextSequence,
                        deadline: decision.deadline,
                        startsSeenAtSend: stream.startsSeen)
                    events.append(TrackedEvent(.write(bytes), requestID: next.id))
                } catch {
                    events.append(TrackedEvent(.finished(next.id, .failure(.refused(error)))))
                    if let confirmID = next.pairedConfirmID {
                        queue.removeAll { $0.id == confirmID }
                        events.append(TrackedEvent(.finished(confirmID, .failure(.refused(error)))))
                    }
                    if manualPump { break }
                }
            } else {
                // Unknown Blood decision code: fail closed and cancel any paired confirmation read.
                let err: Failure = .refused(next.request.body.first.map(WireError.malformedCommand) ?? .emptyCommand)
                events.append(TrackedEvent(.finished(next.id, .failure(err))))
                if let confirmID = next.pairedConfirmID {
                    queue.removeAll { $0.id == confirmID }
                    events.append(TrackedEvent(.finished(confirmID, .failure(err))))
                }
                if manualPump { break }
            }
        }
        return events
    }

    private mutating func breakDownTracked(_ failure: Failure) -> [TrackedEvent] {
        isBroken = true
        var events: [TrackedEvent] = []
        if let current = inFlight { events.append(TrackedEvent(.finished(current.id, .failure(failure)))) }
        events += queue.map { TrackedEvent(.finished($0.id, .failure(failure))) }
        inFlight = nil
        queue.removeAll()
        return events
    }
}
