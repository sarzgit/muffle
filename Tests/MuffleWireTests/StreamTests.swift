import Testing
@testable import MuffleWire

@Suite("Decoding")
struct StreamTests {
    // Hand-built device frames. Checksums worked out by hand.
    /// Noise-control reply, Noise Cancelling on: 67 19 01 01 00 00 00 00 00. Sum = 0x98.
    static let noiseReply = hex("3E 0C 01 00 00 00 09 67 19 01 01 00 00 00 00 00 98 3C")
    static let noiseReplyPacket = Packet(dataType: 0x0C, sequence: 1, body: hex("67 19 01 01 00 00 00 00 00"))

    /// Band table with 16000 Hz (0x3E80) escaped. Sum = 0x12D -> 0x2D.
    static let bandFrame = hex("3E 0C 01 00 00 00 06 5B 00 01 00 3D 2E 80 2D 3C")
    static let bandPacket = Packet(dataType: 0x0C, sequence: 1, body: hex("5B 00 01 00 3E 80"))

    @Test("Serial numbers track starts across discarded, partial and adjacent frames")
    func frameStarts() {
        var stream = PacketStream()
        #expect(stream.feedWithStarts([0x3E] + Self.bandFrame.prefix(4)).isEmpty)
        let frames = stream.feedWithStarts(Self.bandFrame.dropFirst(4) + Self.noiseReply)
        #expect(frames.map(\.start) == [2, 3])
        #expect(frames.map(\.packet) == [Self.bandPacket, Self.noiseReplyPacket])
        #expect(stream.startsSeen == 3)
    }

    @Test("Decodes a hand-written device frame")
    func decodesFixture() {
        var stream = PacketStream()
        #expect(stream.feed(Self.noiseReply) == [Self.noiseReplyPacket])
        #expect(stream.droppedFrames == 0)
    }

    @Test("Restores 0x3E80 from 3D 2E 80")
    func decodes16k() {
        var stream = PacketStream()
        #expect(stream.feed(Self.bandFrame) == [Self.bandPacket])
    }

    @Test("Restores escaped 0x3C, 0x3D and an escaped checksum")
    func decodesEscapes() {
        var stream = PacketStream()
        // Body 58 3C 3D, sum 0xE0. Then body 66 C8 with checksum 0x3C sent as 3D 2C.
        let bytes = hex("3E 0C 00 00 00 00 03 58 3D 2C 3D 2D E0 3C") + hex("3E 0C 00 00 00 00 02 66 C8 3D 2C 3C")
        #expect(stream.feed(bytes) == [
            Packet(dataType: 0x0C, sequence: 0, body: [0x58, 0x3C, 0x3D]),
            Packet(dataType: 0x0C, sequence: 0, body: [0x66, 0xC8]),
        ])
    }

    @Test("Decodes an ACK with an empty body")
    func decodesAck() {
        var stream = PacketStream()
        #expect(stream.feed(hex("3E 01 01 00 00 00 00 02 3C")) == [Packet(dataType: 0x01, sequence: 1, body: [])])
    }

    @Test("A frame split one byte per read")
    func byteByByte() {
        var stream = PacketStream()
        var packets: [Packet] = []
        for byte in Self.bandFrame { packets += stream.feed([byte]) }
        #expect(packets == [Self.bandPacket])
    }

    @Test("Split right after the escape byte")
    func splitAtEscape() {
        var stream = PacketStream()
        let cut = Self.bandFrame.firstIndex(of: 0x3D)! + 1
        #expect(stream.feed(Self.bandFrame[..<cut]).isEmpty)
        #expect(stream.feed(Self.bandFrame[cut...]) == [Self.bandPacket])
    }

    @Test("Several frames in one read")
    func severalFrames() {
        var stream = PacketStream()
        #expect(stream.feed(Self.noiseReply + Self.bandFrame + Self.noiseReply) == [
            Self.noiseReplyPacket, Self.bandPacket, Self.noiseReplyPacket,
        ])
    }

    @Test("Noise before a frame is ignored")
    func leadingGarbage() {
        var stream = PacketStream()
        #expect(stream.feed(hex("00 FF 3C 3D 12") + Self.noiseReply) == [Self.noiseReplyPacket])
    }

    // Each malformed frame is followed by a good one, fed in one chunk and byte by byte.
    static let malformed: [(String, [UInt8])] = [
        ("bad checksum", hex("3E 0C 01 00 00 00 09 67 19 01 01 00 00 00 00 00 99 3C")),
        ("length too big", hex("3E 0C 00 00 00 00 03 66 19 8E 3C")),
        ("length too small", hex("3E 0C 00 00 00 00 01 66 19 8C 3C")),
        ("too short", hex("3E 0C 00 3C")),
        ("empty", hex("3E 3C")),
        ("truncated, no end", hex("3E 0C 01 00 00")),
        ("dangling escape, no end", hex("3E 0C 01 73 3D")),
        ("escape right before end", hex("3E 0C 00 00 00 00 01 66 3D 3C")),
        ("escape of a non-reserved byte", hex("3E 0C 00 00 00 00 02 66 3D 00 84 3C")),
        ("escape of the escape byte", hex("3E 0C 00 00 00 00 02 66 3D 3D B1 3C")),
        ("sequence 2", hex("3E 0C 02 00 00 00 02 66 19 8F 3C")),
        ("ACK with a body", hex("3E 01 01 00 00 00 01 00 03 3C")),
        ("huge declared length", hex("3E 0C 00 FF FF FF FF 66 6E 3C")),
    ]

    @Test("Malformed frames are dropped and the next good frame survives", arguments: malformed)
    func malformedThenGood(name: String, bad: [UInt8]) {
        var whole = PacketStream()
        #expect(whole.feed(bad + Self.noiseReply) == [Self.noiseReplyPacket], "\(name)")
        #expect(whole.droppedFrames == 1, "\(name)")

        var split = PacketStream()
        var packets: [Packet] = []
        for byte in bad + Self.noiseReply { packets += split.feed([byte]) }
        #expect(packets == [Self.noiseReplyPacket], "\(name)")
    }

    @Test("A runaway frame is discarded once it passes the buffer limit")
    func bufferLimit() {
        var stream = PacketStream()
        let runaway = [UInt8(0x3E)] + Array(repeating: 0x00, count: PacketStream.maxBufferedBytes + 10)
        #expect(stream.feed(runaway).isEmpty)
        #expect(stream.droppedFrames == 1)
        #expect(stream.feed(Self.noiseReply) == [Self.noiseReplyPacket])
    }

    @Test("Encoder output decodes back exactly, across random bodies and random read sizes")
    func randomRoundTrip() throws {
        var rng = SeededGenerator(state: 0x4D55_4646_4C45)
        let opcodes = OpcodeGate.allowed.sorted()  // Set order varies per process
        // Bias toward reserved bytes so escaping is exercised constantly.
        let palette: [UInt8] = [0x3C, 0x3D, 0x3E, 0x2C, 0x2D, 0x2E, 0x00, 0xFF, 0x80, 0x10]

        var expected: [Packet] = []
        var wire: [UInt8] = []
        for i in 0..<500 {
            let length = Int.random(in: 0...80, using: &rng)
            let rest = (0..<length).map { _ in
                Bool.random(using: &rng) ? palette.randomElement(using: &rng)! : UInt8.random(in: 0...255, using: &rng)
            }
            let body = [opcodes.randomElement(using: &rng)!] + rest
            let type: UInt8 = Bool.random(using: &rng) ? 0x0C : 0x0E
            let seq = UInt8(i % 2)
            wire += try PacketEncoder.frame(dataType: type, sequence: seq, body: body)
            expected.append(Packet(dataType: type, sequence: seq, body: body))
        }

        var stream = PacketStream()
        var decoded: [Packet] = []
        var index = 0
        while index < wire.count {
            let end = min(wire.count, index + Int.random(in: 1...64, using: &rng))
            decoded += stream.feed(wire[index..<end])
            index = end
        }
        #expect(decoded == expected)
        #expect(stream.droppedFrames == 0)
    }
}
