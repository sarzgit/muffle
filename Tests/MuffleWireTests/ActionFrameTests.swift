import Testing
@testable import MuffleWire

@Suite("Pre-diff observation")
struct ActionFrameTests {
    @Test("Repeated and adaptive-only packets reach the observer in order without changing ACK or duplicate delivery")
    func orderedPackets() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        _ = conversation.enqueue(.read(NoiseControl.query), now: 0)
        let body = hex("67 19 01 01 00 00 00 00 00")
        let change = hex("69 19 01 01 00 00 00 01 00")
        let reply = try PacketEncoder.frame(dataType: 0x0C, sequence: 1, body: body)
        let notification = try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: change)
        var frames: [[UInt8]] = [], expected: [Bool] = []
        let events = conversation.receiveObserved(reply + reply + notification, now: 1) { packet, eligible in
            frames.append(packet.body)
            expected.append(eligible)
        }
        #expect(frames == [body, body, change])
        #expect(expected == [true, false, false])
        #expect(events.count == 5)
        #expect(events.filter { if case .write = $0 { true } else { false } }.count == 3)
        #expect(conversation.pendingCount == 1)
        #expect(XM6Noise(body: body)?.level == 0)
        #expect(XM6Noise(body: body)?.reproducible == nil)
        #expect(XM6Noise(body: change)?.autoAmbient == 1)
    }

    @Test("A fragmented pre-request reply cannot confirm a later request. Corruption remains observable.")
    func fragmented() throws {
        var conversation = Conversation(profile: .wh1000xm6)
        let frame = try PacketEncoder.frame(dataType: 0x0C, sequence: 1, body: Capture.noise)
        _ = conversation.receive(frame.prefix(2), now: 0)
        #expect(conversation.incompleteFrame)
        _ = conversation.enqueue(.read(NoiseControl.query), now: 1)
        var freshness: [Bool] = []
        _ = conversation.receiveObserved(frame.dropFirst(2), now: 2) { _, expected in freshness.append(expected) }
        #expect(freshness == [false])
        #expect(!conversation.incompleteFrame)
        _ = conversation.receive(hex("3E 0C 01 3C"), now: 2)
        #expect(conversation.droppedFrames == 1)
    }
}
