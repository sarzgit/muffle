import Testing
@testable import MuffleWire

// Every expected frame below was worked out by hand from the wire rules, not produced by the encoder.
@Suite("Encoding")
struct EncoderTests {
    @Test("Noise-control GET: delimiters, big-endian length and checksum")
    func noiseControlGet() throws {
        // sum 0C+00+00+00+00+02+66+19 = 0x8D
        #expect(try PacketEncoder.command([0x66, 0x19], sequence: 0, profile: .wh1000xm6) == hex("3E 0C 00 00 00 00 02 66 19 8D 3C"))
    }

    @Test("Sequence 1 framing on the alternate type (raw framing; the encoder refuses table 2)")
    func alternateTypeSequenceOne() throws {
        // sum 0E+01+02+66+19 = 0x90
        #expect(try PacketEncoder.frame(dataType: 0x0E, sequence: 1, body: [0x66, 0x19])
            == hex("3E 0E 01 00 00 00 02 66 19 90 3C"))
        #expect(throws: WireError.unsupportedDataType(0x0E)) {
            try PacketEncoder.command([0x66, 0x19], sequence: 1, dataType: 0x0E, profile: .wh1000xm6)
        }
    }

    @Test("16000 Hz (0x3E80) is escaped as 3D 2E 80")
    func sixteenKilohertz() throws {
        // sum 0C+03+5A+3E+80 = 0x127 -> 0x27. Checksum uses the unescaped 0x3E.
        #expect(try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: [0x5A, 0x3E, 0x80]) == hex("3E 0C 00 00 00 00 03 5A 3D 2E 80 27 3C"))
    }

    @Test("0x3C and 0x3D in the body are escaped")
    func endAndEscapeInBody() throws {
        // sum 0C+03+58+3C+3D = 0xE0
        #expect(try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: [0x58, 0x3C, 0x3D]) == hex("3E 0C 00 00 00 00 03 58 3D 2C 3D 2D E0 3C"))
    }

    @Test(
        "A checksum that lands on a reserved byte is escaped",
        arguments: [
            (UInt8(0xC8), "3D 2C"),  // checksum 0x3C
            (UInt8(0xC9), "3D 2D"),  // checksum 0x3D
            (UInt8(0xCA), "3D 2E"),  // checksum 0x3E
        ])
    func reservedChecksum(second: UInt8, escapedChecksum: String) throws {
        let expected = hex("3E 0C 00 00 00 00 02 66") + [second] + hex(escapedChecksum) + [0x3C]
        #expect(try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: [0x66, second]) == expected)
    }

    @Test("A length byte of 0x3E is escaped")
    func reservedLength() throws {
        let body: [UInt8] = [0x56] + Array(repeating: 0, count: 61)  // 62 = 0x3E bytes
        // sum 0C+3E+56 = 0xA0
        let expected = hex("3E 0C 00 00 00 00 3D 2E 56") + Array(repeating: 0, count: 61) + hex("A0 3C")
        #expect(try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: body) == expected)
    }

    @Test("Length uses all four bytes, big endian")
    func longBodyLength() throws {
        let body: [UInt8] = [0x56] + Array(repeating: 0x01, count: 0x1_0203 - 1)
        let frame = try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: body)
        #expect(Array(frame[3...6]) == hex("00 01 02 03"))
    }

    @Test("A real gated setter: noise control to Ambient, voice on, level 20")
    func gatedSetter() throws {
        // sum 0C+01+09+68+19+01+01+01+01+14+00+00 = 0xAF
        #expect(
            try PacketEncoder.command([0x68, 0x19, 0x01, 0x01, 0x01, 0x01, 0x14, 0x00, 0x00], sequence: 1, profile: .wh1000xm6)
                == hex("3E 0C 01 00 00 00 09 68 19 01 01 01 01 14 00 00 AF 3C"))
    }

    @Test("ACK for sequence 0 uses sequence 1, and the reverse")
    func ackBytes() throws {
        let fromZero = Packet(dataType: 0x0C, sequence: 0, body: [0x67])
        let fromOne = Packet(dataType: 0x0E, sequence: 1, body: [0x67])
        #expect(try PacketEncoder.ack(for: fromZero) == hex("3E 01 01 00 00 00 00 02 3C"))
        #expect(try PacketEncoder.ack(for: fromOne) == hex("3E 01 00 00 00 00 00 01 3C"))
    }

    @Test("ACKs are never acknowledged")
    func noAckForAck() {
        let ack = Packet(dataType: 0x01, sequence: 0, body: [])
        #expect(!ack.needsAck)
        #expect(throws: WireError.unsupportedDataType(0x01)) { try PacketEncoder.ack(for: ack) }
    }

    @Test("Frames from unknown types are still acknowledged")
    func unknownTypeNeedsAck() throws {
        let other = Packet(dataType: 0x0A, sequence: 1, body: [])
        #expect(other.needsAck)
        #expect(try PacketEncoder.ack(for: other) == hex("3E 01 00 00 00 00 00 01 3C"))
    }

    @Test("ACK refuses a sequence above 1 instead of underflowing", arguments: [UInt8(2), 0x7F, 0xFF])
    func ackBadSequence(sequence: UInt8) {
        let packet = Packet(dataType: 0x0C, sequence: sequence, body: [0x67])
        #expect(throws: WireError.invalidSequence(sequence)) { try PacketEncoder.ack(for: packet) }
    }

    @Test("Commands refuse a sequence above 1")
    func commandBadSequence() {
        #expect(throws: WireError.invalidSequence(2)) { try PacketEncoder.command([0x66, 0x19], sequence: 2, profile: .wh1000xm6) }
    }

    @Test("Commands refuse an empty body")
    func emptyCommand() {
        #expect(throws: WireError.emptyCommand) { try PacketEncoder.command([], sequence: 0, profile: .wh1000xm6) }
    }

    @Test("Only table 1 (0x0C) can carry commands; table 2 reuses the opcodes for other things")
    func commandDataTypes() throws {
        for type in UInt8.min...UInt8.max {
            if type == 0x0C {
                _ = try PacketEncoder.command([0x66, 0x19], sequence: 0, dataType: type, profile: .wh1000xm6)
            } else {
                #expect(throws: WireError.unsupportedDataType(type)) {
                    try PacketEncoder.command([0x66, 0x19], sequence: 0, dataType: type, profile: .wh1000xm6)
                }
            }
        }
    }

    @Test("Checksum wraps at 8 bits")
    func checksumWraps() {
        #expect(PacketEncoder.checksum([0xFF, 0x01]) == 0x00)
        #expect(PacketEncoder.checksum([0xFF, 0xFF, 0xFF]) == 0xFD)
        #expect(PacketEncoder.checksum([UInt8]()) == 0x00)
    }
}
