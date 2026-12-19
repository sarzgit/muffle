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

/// The link protocol as a pure state machine: one request in flight, auto-ACK, sequence tracking,
/// duplicate suppression and timeouts. It never touches Bluetooth; the caller feeds it bytes and a clock
/// and carries out the events it returns, in order.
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

    private var queue: [(id: RequestID, request: Request)] = []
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

    public init(profile: DeviceProfile = .discovery) {
        self.profile = profile
    }

    public var pendingCount: Int { queue.count + (inFlight == nil ? 0 : 1) }

    /// Queues a request. Commands the gate refuses fail at once and never reach the queue.
    public mutating func enqueue(_ request: Request, now: Double) -> (RequestID, [Event]) {
        let id = nextID
        nextID += 1
        if isBroken { return (id, [.finished(id, .failure(.disconnected))]) }
        do {
            try OpcodeGate.validate(request.body, for: profile)
        } catch {
            return (id, [.finished(id, .failure(.refused(error)))])
        }
        // Setters finish on ACK, reads on a reply. Anything else is a construction mistake.
        guard (request.reply == nil) == OpcodeGate.setters.contains(request.body[0]) else {
            return (id, [.finished(id, .failure(.refused(.malformedCommand(request.body[0]))))])
        }
        queue.append((id, request))
        return (id, pump(now: now))
    }

    /// The observer sees every decoded non-ACK before retransmission filtering. The flag is
    /// true only for the first fresh reply eligible to satisfy the request in flight.
    package mutating func receiveObserved<S: Sequence<UInt8>>(
        _ bytes: S, now: Double, observe: (Packet, Bool) -> Void
    ) -> [Event] {
        // A deadline that passed before these bytes arrived wins: a late reply must not succeed.
        if let current = inFlight, now >= current.deadline { return breakDown(.timedOut) + [.broken] }
        // The whole read is decoded before any of it is handled, so a request sent while handling it
        // sees every frame of this read as older than itself.
        var events: [Event] = []
        for (packet, start) in stream.feedWithStarts(bytes) {
            if packet.needsAck {
                let expected = inFlight.map {
                    start > $0.startsSeenAtSend && $0.earlyReply == nil
                        && $0.request.reply?.matches(packet) == true && packet != lastDelivered
                } ?? false
                observe(packet, expected)
            }
            events += handle(packet, start: start, now: now)
        }
        return events
    }

    public mutating func receive<S: Sequence<UInt8>>(_ bytes: S, now: Double) -> [Event] {
        receiveObserved(bytes, now: now) { _, _ in }
    }

    package var droppedFrames: Int { stream.droppedFrames }
    package var incompleteFrame: Bool { stream.inFrame }

    /// Call regularly. Fails the in-flight request once its deadline passes.
    public mutating func tick(now: Double) -> [Event] {
        guard let current = inFlight, now >= current.deadline else { return [] }
        return breakDown(.timedOut) + [.broken]
    }

    /// The channel closed. Fails everything pending.
    public mutating func disconnect() -> [Event] {
        breakDown(.disconnected)
    }

    // MARK: - Internals

    private mutating func handle(_ packet: Packet, start: UInt64, now: Double) -> [Event] {
        if isBroken { return [] }
        // Only a frame that started after the request went out may be its ACK or reply.
        let isFresh = inFlight.map { start > $0.startsSeenAtSend } ?? false

        if packet.kind == .ack {
            guard isFresh, var current = inFlight, !current.acked, packet.sequence == 1 - current.sequence else { return [] }
            nextSequence = packet.sequence
            if current.request.reply == nil {
                return finish(.success(nil), now: now)
            }
            if let early = current.earlyReply {
                return finish(.success(early), now: now)
            }
            current.acked = true
            inFlight = current
            return []
        }

        // Every other frame gets an ACK, even repeats, or the headphones keep resending.
        var events: [Event] = []
        if let ack = try? PacketEncoder.ack(for: packet) { events.append(.write(ack)) }

        if packet == lastDelivered { return events }
        lastDelivered = packet
        events.append(.received(packet))

        if isFresh, var current = inFlight, let pattern = current.request.reply, pattern.matches(packet) {
            if current.acked {
                return events + finish(.success(packet), now: now)
            }
            if current.earlyReply == nil {
                current.earlyReply = packet
                inFlight = current
            }
        }
        return events
    }

    private mutating func finish(_ result: Result<Packet?, Failure>, now: Double) -> [Event] {
        guard let current = inFlight else { return [] }
        inFlight = nil
        return [.finished(current.id, result)] + pump(now: now)
    }

    private mutating func pump(now: Double) -> [Event] {
        var events: [Event] = []
        while inFlight == nil, !queue.isEmpty {
            let next = queue.removeFirst()
            do {
                let bytes = try PacketEncoder.command(next.request.body, sequence: nextSequence, profile: profile)
                inFlight = InFlight(
                    id: next.id, request: next.request, sequence: nextSequence,
                    deadline: now + next.request.timeout,
                    startsSeenAtSend: stream.startsSeen)
                events.append(.write(bytes))
            } catch {
                events.append(.finished(next.id, .failure(.refused(error))))
            }
        }
        return events
    }

    private mutating func breakDown(_ failure: Failure) -> [Event] {
        isBroken = true
        var events: [Event] = []
        if let current = inFlight { events.append(.finished(current.id, .failure(failure))) }
        events += queue.map { .finished($0.id, .failure(failure)) }
        inFlight = nil
        queue.removeAll()
        return events
    }
}
