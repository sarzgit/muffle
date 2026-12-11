import Testing
@testable import MuffleWire

@Suite("Opcode gate")
struct OpcodeGateTests {
    static let expectedAllowed: Set<UInt8> = [
        0x00, 0x04, 0x12, 0x22, 0x50, 0x56, 0x58, 0x5A, 0x66, 0x68, 0xE6, 0xE8, 0xF6,
    ]
    static let expectedForbidden: Set<UInt8> = [0xF8, 0x98, 0x24, 0x2D, 0xC4, 0x34, 0x38, 0x3E]

    /// One well-formed command per allowed opcode.
    static let validFixture: [UInt8: [UInt8]] = [
        0x00: [0x00, 0x00],
        0x04: [0x04, 0x02],
        0x12: [0x12, 0x02],
        0x22: [0x22, 0x00],
        0x50: [0x50, 0x00, 0x01],
        0x56: [0x56, 0x00],
        0x58: [0x58, 0x00, 0x30, 0x00],
        0x5A: [0x5A, 0x00],
        0x66: [0x66, 0x19],
        0x68: [0x68, 0x19, 0x01, 0x01, 0x00, 0x00, 0x14, 0x00, 0x00],
        0xE6: [0xE6, 0x01],
        0xE8: [0xE8, 0x01, 0x01],
        0xF6: [0xF6, 0x0C],
    ]

    @Test("Lists match the project's safety rules exactly")
    func listsArePinned() {
        #expect(OpcodeGate.allowed == Self.expectedAllowed)
        #expect(OpcodeGate.forbidden == Self.expectedForbidden)
        #expect(OpcodeGate.allowed.isDisjoint(with: OpcodeGate.forbidden))
        #expect(Set(Self.validFixture.keys) == Self.expectedAllowed)
    }

    @Test("Every one of the 256 opcodes, through the public encoder")
    func everyOpcode() throws {
        for type: UInt8 in [0x0C] {
            for opcode in UInt8.min...UInt8.max {
                let body = Self.validFixture[opcode] ?? [opcode, 0x00]
                let send = { () throws(WireError) -> [UInt8] in
                    try PacketEncoder.command(body, sequence: 0, dataType: type, profile: .wh1000xm6)
                }
                if Self.expectedForbidden.contains(opcode) {
                    #expect(throws: WireError.forbiddenOpcode(opcode)) { try send() }
                } else if Self.expectedAllowed.contains(opcode) {
                    #expect(try send().count > 0)
                } else {
                    #expect(throws: WireError.opcodeNotAllowed(opcode)) { try send() }
                }
            }
        }
    }

    @Test("Forbidden opcodes never produce bytes, whatever follows them", arguments: [UInt8(0xF8), 0x98, 0x24, 0x2D, 0xC4, 0x34, 0x38, 0x3E])
    func forbiddenWithAnyBody(opcode: UInt8) {
        for second: UInt8 in [0x00, 0x01, 0x02, 0x05, 0x09, 0x0C, 0x19, 0xFF] {
            for body in [[opcode], [opcode, second], [opcode, second, second], [opcode, second, 0x00, 0x00]] {
                #expect(throws: WireError.forbiddenOpcode(opcode)) {
                    try PacketEncoder.command(body, sequence: 1, profile: .wh1000xm6)
                }
            }
        }
    }

    @Test("The deny list wins over the allow list")
    func denyCheckedFirst() {
        #expect(throws: WireError.forbiddenOpcode(0xF8)) { try OpcodeGate.check(0xF8) }
    }

    static let malformed: [(String, [UInt8])] = [
        ("read with no inquiry byte", [0x66]),
        ("read with extra bytes", [0x22, 0x00, 0x00]),
        ("EQ describe without 01", [0x50, 0x00, 0x00]),
        ("noise wrong sub-type", [0x68, 0x15, 0x01, 0x01, 0x00, 0x00, 0x14, 0x00, 0x00]),
        ("noise wrong constant", [0x68, 0x19, 0x02, 0x01, 0x00, 0x00, 0x14, 0x00, 0x00]),
        ("noise flag of 2", [0x68, 0x19, 0x01, 0x02, 0x00, 0x00, 0x14, 0x00, 0x00]),
        ("noise level 21", [0x68, 0x19, 0x01, 0x01, 0x01, 0x00, 0x15, 0x00, 0x00]),
        ("noise level 0", [0x68, 0x19, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00]),
        ("noise off with ambient flag", [0x68, 0x19, 0x01, 0x00, 0x01, 0x00, 0x0A, 0x00, 0x00]),
        ("noise 0x19 truncated 7 bytes", [0x68, 0x19, 0x01, 0x00, 0x00, 0x00, 0x14]),
        ("noise too short", [0x68, 0x19, 0x01, 0x01, 0x00, 0x00, 0x14, 0x00]),
        ("noise too long", [0x68, 0x19, 0x01, 0x01, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00]),
        ("noise non-zero auto ambient", [0x68, 0x19, 0x01, 0x01, 0x01, 0x00, 0x14, 0x01, 0x00]),
        ("noise non-zero adaptive sensitivity", [0x68, 0x19, 0x01, 0x01, 0x01, 0x00, 0x14, 0x00, 0x01]),
        ("EQ wrong type", [0x58, 0x01, 0x30, 0x00]),
        ("EQ preset trailer not 00", [0x58, 0x00, 0x30, 0x01]),
        ("EQ manual 9 bands", [0x58, 0x00, 0xA0, 0x09] + Array(repeating: 6, count: 9)),
        ("EQ manual count byte lies", [0x58, 0x00, 0xA0, 0x0B] + Array(repeating: 6, count: 10)),
        ("EQ manual band 13", [0x58, 0x00, 0xA0, 0x0A] + Array(repeating: 6, count: 9) + [13]),
        ("EQ manual wrong preset", [0x58, 0x00, 0xA1, 0x0A] + Array(repeating: 6, count: 10)),
        ("DSEE wrong sub-type", [0xE8, 0x02, 0x01]),
        ("JSON diagnostics inquiry", [0x12, 0x00]),
        ("unknown battery inquiry", [0x22, 0x01]),
        ("Speak-to-Chat other type", [0xF6, 0x02]),
        ("wake word inquiry, unused", [0xF6, 0x05]),
        ("unknown EQ preset", [0x58, 0x00, 0x99, 0x00]),
        ("focus on voice with noise cancelling", [0x68, 0x19, 0x01, 0x01, 0x00, 0x01, 0x14, 0x00, 0x00]),
        ("DSEE value 2", [0xE8, 0x01, 0x02]),
        ("DSEE too long", [0xE8, 0x01, 0x01, 0x00]),
    ]

    @Test("Allowed opcodes with the wrong shape produce no bytes", arguments: malformed)
    func malformedShapes(name: String, body: [UInt8]) {
        #expect(throws: WireError.malformedCommand(body[0]), "\(name)") {
            try PacketEncoder.command(body, sequence: 0, profile: .wh1000xm6)
        }
    }

    @Test("A full manual curve at the extremes is accepted")
    func manualCurveExtremes() throws {
        let body: [UInt8] = [0x58, 0x00, 0xA0, 0x0A, 0, 12, 0, 12, 6, 6, 0, 12, 0, 12]
        #expect(try PacketEncoder.command(body, sequence: 0, profile: .wh1000xm6).count > 0)
    }

    @Test("The unused A6 01 read is refused by the gate")
    func refusesUnusedA6() {
        #expect(throws: WireError.opcodeNotAllowed(0xA6)) {
            try OpcodeGate.validate([0xA6, 0x01], for: .wh1000xm6)
        }
        #expect(throws: WireError.opcodeNotAllowed(0xA6)) {
            try PacketEncoder.command([0xA6, 0x01], sequence: 0, profile: .wh1000xm6)
        }
    }
}
