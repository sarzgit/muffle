import Testing
@testable import MuffleWire

/// Drives a Conversation against a FakeHeadset, passing bytes both ways until things settle.
struct Harness {
    var conversation = Conversation(profile: .wh1000xm6)
    var headset = FakeHeadset()
    var now = 0.0
    var results: [Conversation.RequestID: Result<Packet?, Conversation.Failure>] = [:]
    var frames: [Packet] = []
    var writes: [[UInt8]] = []

    @discardableResult
    mutating func send(_ request: Request) -> Conversation.RequestID {
        let (id, events) = conversation.enqueue(request, now: now)
        run(events)
        return id
    }

    mutating func deliver(_ bytes: [UInt8]) {
        run(conversation.receive(bytes, now: now))
    }

    /// Carries out events; writes go to the fake, whose answers come straight back.
    mutating func run(_ events: [Conversation.Event]) {
        var pending = events
        while !pending.isEmpty {
            let event = pending.removeFirst()
            switch event {
            case .write(let bytes):
                writes.append(bytes)
                let answer = headset.respond(to: bytes)
                if !answer.isEmpty { pending += conversation.receive(answer, now: now) }
            case .finished(let id, let result): results[id] = result
            case .received(let packet): frames.append(packet)
            case .broken: Issue.record("Unexpected broken conversation")
            }
        }
    }
}

@Suite("Conversation")
struct ConversationTests {
    @Test("A read completes with its reply, and the reply is ACKed")
    func readCompletes() throws {
        var h = Harness()
        let id = h.send(.read(Battery.query))
        let packet = try #require(try h.results[id]?.get())
        #expect(Battery(body: packet.body)?.percent == 50)
        // Our command, then our ACK of the reply (fake replied with seq 1, so ACK seq 0).
        try #require(h.writes.count == 2)
        #expect(h.writes[1] == hex("3E 01 00 00 00 00 00 01 3C"))
    }

    @Test("The full refresh against captured replies, strictly one request at a time")
    func fullRefresh() throws {
        var h = Harness()
        var ids: [Conversation.RequestID] = [h.send(.read(Handshake.query))]
        for read in DeviceProfile.wh1000xm6.refreshReads { ids.append(h.send(read)) }
        var state = HeadsetState()
        for id in ids {
            let packet = try #require(try h.results[id]?.get())
            state.apply(packet, profile: .wh1000xm6)
        }
        #expect(state.equalizer == EqualizerSetting(preset: 0xA1, bands: [6, 6, 6, 4, 0, -4, -3, -2, -1, -2]))
        #expect(state.firmware == "3.1.5")
        #expect(h.headset.commands == [Handshake.query] + DeviceProfile.wh1000xm6.refreshReads.map(\.body))
        #expect(h.frames.count == ids.count)  // every reply was reported once, in order
    }

    @Test("Our sequence follows the headphones' ACK: 0, 1, 0, 1")
    func sequenceFlips() {
        var h = Harness()
        for _ in 0..<4 { h.send(.read(Battery.query)) }
        let ours = h.headset.received.filter(\.needsAck).map(\.sequence)
        #expect(ours == [0, 1, 0, 1])
    }

    @Test("Only one request is on the wire until the first finishes")
    func oneInFlight() {
        // Nothing answers, so the first request stays in flight.
        var conversation = Conversation(profile: .wh1000xm6)
        var writes = 0
        for _ in 0..<3 {
            let (_, events) = conversation.enqueue(.read(Battery.query), now: 0)
            writes += events.filter { if case .write = $0 { true } else { false } }.count
        }
        #expect(writes == 1)
        #expect(conversation.pendingCount == 3)
    }

    @Test("A setter completes on ACK; its notification is not taken as a later read's reply")
    func setterThenNotification() throws {
        var h = Harness(headset: FakeHeadset(replies: [:]))
        let target = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 13)
        let setID = h.send(.write(target.command))
        let completion = try #require(h.results[setID])
        #expect(try completion.get() == nil)

        // The fake ACKs the read. We deliver its reply after the late notification.
        let readID = h.send(.read(NoiseControl.query))
        // The setter's late 69 notification arrives first. It must not complete the 66 read.
        h.deliver(h.headset.frame([0x69] + target.command.dropFirst()))
        #expect(h.results[readID] == nil)
        #expect(h.frames.count == 1)
        // The real 67 reply completes it.
        h.deliver(h.headset.frame([0x67] + target.command.dropFirst()))
        let packet = try #require(try h.results[readID]?.get())
        #expect(NoiseControl(body: packet.body) == target)
    }

    @Test("A reply that beats its ACK is held until the ACK arrives")
    func replyBeforeAck() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        var device = FakeHeadset()
        let (id, first) = conversation.enqueue(.read(Battery.query), now: 0)
        guard case .write(let bytes) = first.first else { Issue.record("no write"); return }
        let request = try PacketStream().feedOnce(bytes)
        let reply = device.frame(Capture.battery)
        let ack = try PacketEncoder.ack(for: request)

        let afterReply = conversation.receive(reply, now: 0)
        #expect(!afterReply.contains { if case .finished = $0 { true } else { false } })
        let afterAck = conversation.receive(ack, now: 0)
        let finished = afterAck.compactMap { event -> Packet?? in
            if case .finished(id, .success(let packet)) = event { return packet } else { return nil }
        }
        #expect(finished.first??.body == Capture.battery)
    }

    @Test("A resent frame is ACKed again but delivered once")
    func duplicateSuppressed() {
        var h = Harness()
        let notify = h.headset.frame(hex("69 19 01 01 00 00 14 00 00"))
        h.deliver(notify)
        h.deliver(notify)
        #expect(h.frames.count == 1)
        #expect(h.writes.count == 2)  // two ACKs
    }

    @Test("An ACK with the wrong sequence is ignored")
    func wrongAckIgnored() {
        var conversation = Conversation(profile: .wh1000xm6)
        _ = conversation.enqueue(.write(DSEE.command(enabled: true)), now: 0)
        // We sent seq 0, so the right ACK is seq 1. Seq 0 must not complete it.
        let events = conversation.receive(hex("3E 01 00 00 00 00 00 01 3C"), now: 0)
        #expect(events.isEmpty)
        #expect(conversation.pendingCount == 1)
    }

    @Test("Timeout fails everything pending, breaks the session and ignores late replies")
    func timeoutBreaks() {
        var conversation = Conversation(profile: .wh1000xm6)
        let (first, _) = conversation.enqueue(.read(Battery.query), now: 0)
        let (second, _) = conversation.enqueue(.read(Codec.query), now: 0)
        #expect(conversation.tick(now: 2.9).isEmpty)
        let events = conversation.tick(now: 3.0)
        #expect(events == [
            .finished(first, .failure(.timedOut)),
            .finished(second, .failure(.timedOut)),
            .broken,
        ])
        #expect(conversation.isBroken)
        var device = FakeHeadset()
        #expect(conversation.receive(device.frame(Capture.battery), now: 3.1).isEmpty)
        let (third, late) = conversation.enqueue(.read(Battery.query), now: 3.2)
        #expect(late == [.finished(third, .failure(.disconnected))])
    }

    @Test("Refused commands fail at once and write nothing")
    func refusedWritesNothing() {
        var conversation = Conversation(profile: .wh1000xm6)
        for body in [hex("F8 05 00 00"), hex("68 19 01 01 01 00 15 00 00"), hex("68 19 01 00 00 00 14"), hex("24 00"), [UInt8]()] {
            let (id, events) = conversation.enqueue(Request(body: body, reply: nil, timeout: 1), now: 0)
            #expect(events.count == 1)
            guard case .finished(id, .failure(.refused)) = events.first else {
                Issue.record("expected refusal for \(body)")
                continue
            }
        }
        #expect(conversation.pendingCount == 0)
    }

    @Test("Disconnect fails pending requests exactly once")
    func disconnectFails() {
        var conversation = Conversation(profile: .wh1000xm6)
        let (a, _) = conversation.enqueue(.read(Battery.query), now: 0)
        let (b, _) = conversation.enqueue(.read(Codec.query), now: 0)
        #expect(conversation.disconnect() == [.finished(a, .failure(.disconnected)), .finished(b, .failure(.disconnected))])
        #expect(conversation.disconnect().isEmpty)
        #expect(conversation.tick(now: 100).isEmpty)
    }

    @Test("Frames read before a request went out can't complete it")
    func staleBatchIgnored() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        var device = FakeHeadset()
        let (first, sent) = conversation.enqueue(.read(Battery.query), now: 0)
        let (second, _) = conversation.enqueue(.read(Battery.query), now: 0)
        guard case .write(let bytes) = sent.first else { Issue.record("no write"); return }
        let request = try PacketStream().feedOnce(bytes)  // seq 0
        // One read carries: the ACK and reply for the first request, then an old ACK (seq 0, which the
        // second request would expect) and an old battery reply. The second request goes out mid-read.
        let chunk = try PacketEncoder.ack(for: request) + device.frame(Capture.battery)
            + hex("3E 01 00 00 00 00 00 01 3C") + device.frame(hex("23 00 0A 00"))
        let events = conversation.receive(chunk, now: 0)
        let finished = events.compactMap { event -> Conversation.RequestID? in
            if case .finished(let id, _) = event { return id } else { return nil }
        }
        #expect(finished == [first])
        #expect(!finished.contains(second))
        #expect(conversation.pendingCount == 1)
        #expect(events.contains(.received(Packet(dataType: 0x0C, sequence: 0, body: hex("23 00 0A 00")))))
    }

    @Test("A frame half-received when a request goes out is old when it completes")
    func partialFrameAtSendIsStale() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        var device = FakeHeadset()
        let oldReply = device.frame(hex("23 00 0A 00"))
        _ = conversation.receive(oldReply.prefix(4), now: 0)  // first bytes of an old reply
        let (id, sent) = conversation.enqueue(.read(Battery.query), now: 0)
        guard case .write(let bytes) = sent.first else { Issue.record("no write"); return }
        let ack = try PacketEncoder.ack(for: PacketStream().feedOnce(bytes))
        _ = conversation.receive(oldReply.dropFirst(4), now: 0.1)
        let events = conversation.receive(ack + device.frame(Capture.battery), now: 0.2)
        #expect(events.contains { if case .finished(id, .success(let packet)) = $0 { packet?.body == Capture.battery } else { false } })
    }

    @Test("An abandoned half-frame doesn't cost the next request its real ACK")
    func abandonedPartialDoesNotEatAck() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        _ = conversation.receive(hex("3E 0C 01 00"), now: 0)  // junk that never finishes
        let (id, sent) = conversation.enqueue(.write(DSEE.command(enabled: true)), now: 0)
        guard case .write(let bytes) = sent.first else { Issue.record("no write"); return }
        let ack = try PacketEncoder.ack(for: PacketStream().feedOnce(bytes))
        let events = conversation.receive(ack, now: 0.1)  // its 3E abandons the junk
        #expect(events == [.finished(id, .success(nil))])
    }

    @Test("A reply arriving after the deadline fails instead of succeeding")
    func lateReplyFails() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        var device = FakeHeadset()
        let (id, sent) = conversation.enqueue(.read(Battery.query), now: 0)
        guard case .write(let bytes) = sent.first else { Issue.record("no write"); return }
        let ack = try PacketEncoder.ack(for: PacketStream().feedOnce(bytes))
        let events = conversation.receive(ack + device.frame(Capture.battery), now: 3.01)
        #expect(events == [.finished(id, .failure(.timedOut)), .broken])
    }

    @Test("State follows wire order: a held reply can't undo a newer notification")
    func arrivalOrderWins() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        var device = FakeHeadset()
        let (id, sent) = conversation.enqueue(.read(DSEE.query), now: 0)
        guard case .write(let bytes) = sent.first else { Issue.record("no write"); return }
        let ack = try PacketEncoder.ack(for: PacketStream().feedOnce(bytes))
        var events = conversation.receive(device.frame(hex("E7 01 01")), now: 0.1)  // early reply: on
        events += conversation.receive(device.frame(hex("E9 01 00")), now: 0.2)    // newer: off
        events += conversation.receive(ack, now: 0.3)
        var state = HeadsetState()
        for case .received(let packet) in events { state.apply(packet, profile: .wh1000xm6) }
        #expect(state.dsee == false)
        #expect(events.contains { if case .finished(id, .success) = $0 { true } else { false } })
    }

    @Test("A setter body paired with a read's completion rule is refused")
    func mismatchedRequestRefused() {
        var conversation = Conversation(profile: .wh1000xm6)
        let wrong = Request(body: DSEE.command(enabled: true), reply: ReplyPattern(opcode: 0xE9, subType: 0x01), timeout: 1)
        let (id, events) = conversation.enqueue(wrong, now: 0)
        #expect(events == [.finished(id, .failure(.refused(.malformedCommand(0xE8))))])
        let readAsWrite = Request(body: Battery.query, reply: nil, timeout: 1)
        let (id2, events2) = conversation.enqueue(readAsWrite, now: 0)
        #expect(events2 == [.finished(id2, .failure(.refused(.malformedCommand(0x22))))])
    }

    @Test("Notifications between requests are ACKed and delivered")
    func unsolicitedNotification() throws {
        var h = Harness()
        h.deliver(h.headset.frame(hex("25 00 31 01")))
        #expect(h.frames.map(\.body) == [hex("25 00 31 01")])
        var state = HeadsetState()
        state.apply(try #require(h.frames.first), profile: .wh1000xm6)
        #expect(state.battery == Battery(percent: 49, charging: true))
    }
}

extension PacketStream {
    /// Decodes a single frame. Test helper.
    func feedOnce(_ bytes: [UInt8]) throws -> Packet {
        var copy = self
        let packets = copy.feed(bytes)
        try #require(packets.count == 1)
        return try #require(packets.first)
    }
}
