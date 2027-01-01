import Foundation
import MuffleLink
import MuffleWire
import Testing

@Suite("Independent Swift OutgoingFrameGuard fault-injection")
struct OutgoingFrameGuardTests {
    /// Builds an arbitrary valid-checksum, valid-escaping raw frame completely independently of
    /// OpcodeGate and Blood, simulating corrupted or malicious Blood output reaching writeAsync.
    private func rawFrame(dataType: UInt8, sequence: UInt8, body: [UInt8]) -> [UInt8] {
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

    @Test("Blocks every forbidden opcode even when checksum-valid and framed")
    func blocksForbiddenOpcodes() {
        let denied: [UInt8] = [0xF8, 0x98, 0x24, 0x2D, 0xC4, 0x34, 0x38, 0x3E]
        for op in denied {
            let body: [UInt8] = [op, 0x01, 0x00]
            let frame = rawFrame(dataType: 0x0C, sequence: 0, body: body)
            var auth: WriteAuthorization? = WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))
            #expect(throws: OutgoingFrameRejection.forbiddenOpcode(op)) {
                try OutgoingFrameGuard.validateAndConsume(
                    framedBytes: frame, profile: .wh1000xm6, expectedKind: .setter, authorization: &auth
                )
            }
            #expect(auth != nil)
        }
    }

    @Test("Blocks Table 2 (0x0E), non-empty ACKs, corrupt checksums, invalid escapes, and bad sequences")
    func blocksCorruptFramingAndTable2() {
        var none: WriteAuthorization? = nil
        let table2 = rawFrame(dataType: 0x0E, sequence: 0, body: [0x00, 0x00])
        #expect(throws: OutgoingFrameRejection.unsupportedDataType(0x0E)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: table2, profile: .wh1000xm6, expectedKind: .read, authorization: &none
            )
        }

        let badAck = rawFrame(dataType: 0x01, sequence: 0, body: [0x00])
        #expect(throws: OutgoingFrameRejection.nonEmptyAck) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: badAck, profile: .wh1000xm6, expectedKind: .ack, authorization: &none
            )
        }

        let badSeq = rawFrame(dataType: 0x0C, sequence: 2, body: [0x00, 0x00])
        #expect(throws: OutgoingFrameRejection.invalidSequence(2)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: badSeq, profile: .wh1000xm6, expectedKind: .read, authorization: &none
            )
        }

        var badChecksum = rawFrame(dataType: 0x0C, sequence: 0, body: [0x00, 0x00])
        badChecksum[badChecksum.count - 2] ^= 0xFF
        #expect(throws: OutgoingFrameRejection.invalidChecksum) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: badChecksum, profile: .wh1000xm6, expectedKind: .read, authorization: &none
            )
        }

        let badEscape: [UInt8] = [0x3E, 0x0C, 0x00, 0x3D, 0x3D, 0x00, 0x00, 0x00, 0x3C]
        #expect(throws: OutgoingFrameRejection.invalidEscape) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: badEscape, profile: .wh1000xm6, expectedKind: .read, authorization: &none
            )
        }
    }

    @Test("Blocks wrong-profile reads, DSEE setter on ULT WEAR, and any setter during discovery")
    func blocksProfileViolations() {
        var none: WriteAuthorization? = nil
        let dseeOn: [UInt8] = [0xE8, 0x01, 0x01]
        let dseeFrame = rawFrame(dataType: 0x0C, sequence: 0, body: dseeOn)
        var ultAuth: WriteAuthorization? = WriteAuthorization(profile: .ultWear, intent: .dsee(enabled: true))
        #expect(throws: OutgoingFrameRejection.profileRuleViolation(0xE8)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: dseeFrame, profile: .ultWear, expectedKind: .setter, authorization: &ultAuth
            )
        }

        let batteryRead = rawFrame(dataType: 0x0C, sequence: 0, body: [0x22, 0x00])
        #expect(throws: OutgoingFrameRejection.profileRuleViolation(0x22)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: batteryRead, profile: .discovery, expectedKind: .read, authorization: &none
            )
        }

        let noiseBody: [UInt8] = [0x68, 0x19, 0x01, 1, 0, 0, 10, 0, 0]
        let noiseFrame = rawFrame(dataType: 0x0C, sequence: 0, body: noiseBody)
        var discAuth: WriteAuthorization? = WriteAuthorization(
            profile: .discovery,
            intent: .noise(mode: .noiseCancelling, focusOnVoice: false, ambientLevel: 10)
        )
        #expect(throws: OutgoingFrameRejection.profileRuleViolation(0x68)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: noiseFrame, profile: .discovery, expectedKind: .setter, authorization: &discAuth
            )
        }
    }

    @Test("Enforces strict 3-way frame-kind binding: blocks every cross-kind substitution (N-S2-03, A2-S2-09)")
    func enforcesStrictThreeWayFrameKindBinding() throws {
        let readFrame = try PacketEncoder.command(DSEE.query, sequence: 0, profile: .wh1000xm6)
        let ackFrame = try PacketEncoder.ack(for: Packet(dataType: 0x0C, sequence: 0, body: [0xE7, 0x01, 0x01]))
        let setterFrame = try PacketEncoder.command(DSEE.command(enabled: true), sequence: 1, profile: .wh1000xm6)

        var none: WriteAuthorization? = nil
        // 1. ACK substituted for a read (.read) -> REJECTED! (A2-S2-09)
        #expect(throws: OutgoingFrameRejection.unsupportedDataType(0x01)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: ackFrame, profile: .wh1000xm6, expectedKind: .read, authorization: &none
            )
        }
        // 2. Setter substituted for a read (.read) -> REJECTED!
        #expect(throws: OutgoingFrameRejection.missingSetterAuthorization(0xE8)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: setterFrame, profile: .wh1000xm6, expectedKind: .read, authorization: &none
            )
        }
        // 3. Valid read substituted for an auto-ACK (.ack) -> REJECTED!
        #expect(throws: OutgoingFrameRejection.unsupportedDataType(0x0C)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: readFrame, profile: .wh1000xm6, expectedKind: .ack, authorization: &none
            )
        }
        // 4. Read substituted for an authorized setter (.setter) -> REJECTED!
        var setterAuth: WriteAuthorization? = WriteAuthorization(profile: .wh1000xm6, intent: .dsee(enabled: true))
        #expect(throws: OutgoingFrameRejection.mismatchedSetterAuthorization(
            expected: [0xE8, 0x01, 0x01], actual: DSEE.query
        )) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: readFrame, profile: .wh1000xm6, expectedKind: .setter, authorization: &setterAuth
            )
        }
        // 5. ACK substituted for an authorized setter (.setter) -> REJECTED!
        #expect(throws: OutgoingFrameRejection.mismatchedSetterAuthorization(
            expected: [0xE8, 0x01, 0x01], actual: []
        )) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: ackFrame, profile: .wh1000xm6, expectedKind: .setter, authorization: &setterAuth
            )
        }
        // 6. Legitimate ACK and legitimate read pass their exact expected kinds cleanly.
        try OutgoingFrameGuard.validateAndConsume(
            framedBytes: ackFrame, profile: .wh1000xm6, expectedKind: .ack, authorization: &none
        )
        try OutgoingFrameGuard.validateAndConsume(
            framedBytes: readFrame, profile: .wh1000xm6, expectedKind: .read, authorization: &none
        )
    }

    @Test("Enforces live EQ capability at submission (absent, wrong band count, unadvertised preset) (A-S2-03)")
    func enforcesLiveCapabilityAtSubmission() throws {
        let curve = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        let curveBody = try #require(Equalizer.manualCurve(curve, layout: .tenBand))
        let curveFrame = try PacketEncoder.command(curveBody, sequence: 0, profile: .wh1000xm6)
        var auth: WriteAuthorization? = WriteAuthorization(
            profile: .wh1000xm6,
            intent: .eqManualCurve(decibels: curve, ultMode: nil)
        )

        #expect(throws: OutgoingFrameRejection.capabilityViolation(0x58)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: curveFrame,
                profile: .wh1000xm6,
                expectedKind: .setter,
                liveCapability: nil,
                requireLiveCapabilityForEQ: true,
                authorization: &auth
            )
        }
        #expect(auth != nil)

        let badCap = EqualizerCapability(bandCount: 6, levelSteps: 13, presets: [EqualizerPreset(code: 0xA0)])
        #expect(throws: OutgoingFrameRejection.capabilityViolation(0x58)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: curveFrame,
                profile: .wh1000xm6,
                expectedKind: .setter,
                liveCapability: badCap,
                requireLiveCapabilityForEQ: true,
                authorization: &auth
            )
        }

        let noManualCap = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x00)])
        #expect(throws: OutgoingFrameRejection.capabilityViolation(0x58)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: curveFrame,
                profile: .wh1000xm6,
                expectedKind: .setter,
                liveCapability: noManualCap,
                requireLiveCapabilityForEQ: true,
                authorization: &auth
            )
        }

        let validCap = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0xA0)])
        try OutgoingFrameGuard.validateAndConsume(
            framedBytes: curveFrame,
            profile: .wh1000xm6,
            expectedKind: .setter,
            liveCapability: validCap,
            requireLiveCapabilityForEQ: true,
            authorization: &auth
        )
        #expect(auth == nil)
    }

    @Test("Blocks wrong-value noise setter (wrong level or non-zero adaptive bytes) against semantic WriteIntent")
    func blocksSemanticNoiseMismatch() throws {
        let intended = WriteIntent.noise(mode: .ambient, focusOnVoice: true, ambientLevel: 12)
        var auth: WriteAuthorization? = WriteAuthorization(profile: .wh1000xm6, intent: intended)

        let wrongLevel = try PacketEncoder.command(
            NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 20).command,
            sequence: 0,
            profile: .wh1000xm6
        )
        #expect(throws: OutgoingFrameRejection.mismatchedSetterAuthorization(
            expected: [0x68, 0x19, 0x01, 1, 1, 1, 12, 0, 0],
            actual: [0x68, 0x19, 0x01, 1, 1, 1, 20, 0, 0]
        )) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: wrongLevel, profile: .wh1000xm6, expectedKind: .setter, authorization: &auth
            )
        }

        let badAdaptive = rawFrame(dataType: 0x0C, sequence: 0, body: [0x68, 0x19, 0x01, 1, 1, 1, 12, 1, 0])
        #expect(throws: OutgoingFrameRejection.profileRuleViolation(0x68)) {
            try OutgoingFrameGuard.validateAndConsume(
                framedBytes: badAdaptive, profile: .wh1000xm6, expectedKind: .setter, authorization: &auth
            )
        }
    }
}
