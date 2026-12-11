import Testing
@testable import MuffleWire

/// Multi-model safety: what each profile may send, and what Muffle sends before it knows the model.
@Suite("Model profiles and the per-model gate")
struct ProfileTests {
    // MARK: Identification

    @Test("Only an exact eight-byte v2 hello with table 1 enabled passes")
    func helloIsStrict() {
        #expect(Handshake.isV2Reply(hex("01 00 03 00 30 32 00 00")))    // WH-1000XM6
        #expect(Handshake.isV2Reply(hex("01 00 03 00 20 16 00 00")))    // WH-1000XM5 (published capture)
        #expect(!Handshake.isV2Reply(hex("01 00 70 00")))               // legacy WH-1000XM4
        #expect(!Handshake.isV2Reply(hex("01 00 40 10")))               // legacy WH-1000XM3
        #expect(!Handshake.isV2Reply(hex("01 00 03 00 30 32 01 00")))   // table 1 disabled
        #expect(!Handshake.isV2Reply(hex("01 00 03 00 30 32 00 00 00"))) // too long
        #expect(!Handshake.isV2Reply(hex("02 00 03 00 30 32 00 00")))
    }

    @Test("Model names parse only with an exact length byte")
    func modelName() {
        #expect(ModelName.parse(body: [0x05, 0x01, 0x0A] + Array("WH-1000XM6".utf8)) == "WH-1000XM6")
        #expect(ModelName.parse(body: [0x05, 0x01, 0x0B] + Array("WH-1000XM6".utf8)) == nil)  // short
        #expect(ModelName.parse(body: [0x05, 0x01, 0x09] + Array("WH-1000XM6".utf8)) == nil)  // trailing byte
        #expect(ModelName.parse(body: [0x05, 0x02, 0x05] + Array("3.1.5".utf8)) == nil)       // firmware reply
        #expect(ModelName.parse(body: [0x05, 0x01, 0x02, 0x00, 0x41]) == nil)                  // control byte
    }

    // MARK: Before the model is known

    @Test("Discovery allows exactly hello, model and firmware")
    func discoveryGate() throws {
        for body in [hex("00 00"), hex("04 01"), hex("04 02")] {
            try OpcodeGate.validate(body, for: .discovery)
        }
        let refused: [[UInt8]] = [
            hex("22 00"), hex("22 09"), hex("12 02"), hex("66 19"), hex("66 17"), hex("50 00 01"), hex("56 00"),
            hex("E6 01"), hex("F6 0C"), hex("68 19 01 01 00 00 14 00 00"), hex("68 17 01 01 00 00 14"),
            hex("58 00 00 00"), hex("E8 01 01"), hex("04 03"), hex("06 00"),
        ]
        for body in refused {
            #expect(throws: WireError.self, "\(body)") { try OpcodeGate.validate(body, for: .discovery) }
        }
    }

    @Test("A fresh conversation refuses the battery read: the XM4 power-off case")
    func freshConversationIsDiscovery() {
        var conversation = Conversation()
        let (_, events) = conversation.enqueue(.read(hex("22 00")), now: 0)
        guard case .finished(_, .failure(.refused)) = events.first else {
            Issue.record("expected a refusal, got \(events)")
            return
        }
        #expect(!events.contains { if case .write = $0 { true } else { false } })
    }

    // MARK: Per-model commands

    @Test("XM6 reads are unchanged, plus the model read")
    func xm6Reads() {
        #expect(DeviceProfile.wh1000xm6.refreshReads.map(\.body) == [
            hex("04 02"), hex("22 00"), hex("12 02"), hex("66 19"), hex("50 00 01"), hex("5A 00"), hex("56 00"),
            hex("E6 01"), hex("F6 0C"),
        ])
        #expect(DeviceProfile.wh1000xm6.allowedReads == [
            hex("00 00"), hex("04 01"), hex("04 02"), hex("12 02"), hex("22 00"), hex("50 00 01"), hex("56 00"),
            hex("5A 00"), hex("66 19"), hex("E6 01"), hex("F6 0C"),
        ])
    }

    @Test("XM6 startup runs handshake, model query, then refresh reads")
    func xm6Startup() {
        let expected: [[UInt8]] = [
            hex("00 00"), hex("04 01"), hex("04 02"), hex("22 00"), hex("12 02"), hex("66 19"),
            hex("50 00 01"), hex("5A 00"), hex("56 00"), hex("E6 01"), hex("F6 0C"),
        ]
        #expect(DeviceProfile.identifySequence + DeviceProfile.wh1000xm6.refreshReads.map(\.body) == expected)
    }

    @Test("XM5 profiles use their own battery, noise and EQ reads")
    func xm5Reads() {
        #expect(DeviceProfile.wh1000xm5.refreshReads.map(\.body) == [
            hex("04 02"), hex("22 00"), hex("12 02"), hex("66 17"), hex("50 00 01"), hex("56 00"), hex("E6 01"),
            hex("F6 0C"),
        ])
        #expect(DeviceProfile.wf1000xm5.refreshReads.map(\.body) == [
            hex("04 02"), hex("22 09"), hex("22 0A"), hex("12 02"), hex("66 17"), hex("50 00 01"), hex("56 00"),
            hex("E6 01"), hex("F6 0C"),
        ])
    }

    @Test("Noise sub-types never cross between models")
    func noiseSubTypes() throws {
        let ambient = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 12)
        try OpcodeGate.validate(ambient.command(subType: 0x19), for: .wh1000xm6)
        try OpcodeGate.validate(ambient.command(subType: 0x17), for: .wh1000xm5)
        try OpcodeGate.validate(ambient.command(subType: 0x17), for: .wf1000xm5)
        #expect(throws: WireError.malformedCommand(0x68)) {
            try OpcodeGate.validate(ambient.command(subType: 0x17), for: .wh1000xm6)
        }
        #expect(throws: WireError.malformedCommand(0x68)) {
            try OpcodeGate.validate(ambient.command(subType: 0x19), for: .wh1000xm5)
        }
        #expect(ambient.command(subType: 0x19) == hex("68 19 01 01 01 01 0C 00 00"))
        #expect(ambient.command(subType: 0x17) == hex("68 17 01 01 01 01 0C"))
        // 0x17 stays 7 bytes in every mode; adding the 0x19 adaptive trailer is rejected for XM5 profiles.
        for mode in NoiseMode.allCases {
            #expect(NoiseControl(mode: mode, ambientLevel: 12).command(subType: 0x17).count == 7)
        }
        for profile in [DeviceProfile.wh1000xm5, .wf1000xm5] {
            #expect(throws: WireError.malformedCommand(0x68)) {
                try OpcodeGate.validate(hex("68 17 01 01 01 01 0C 00 00"), for: profile)
            }
        }
    }

    @Test("A noise sub-type the gate has no length for is refused")
    func unknownNoiseSubTypeRefused() {
        let profile = DeviceProfile(
            id: "Test", aliases: [], status: .untested, noiseSubType: 0x15, equalizer: nil, presets: [],
            battery: nil, hasCodec: false, hasDSEE: false, hasSpeakToChat: false)
        for raw in ["68 15 01 01 00 00 14", "68 15 01 01 00 00 14 00 00"] {
            #expect(throws: WireError.malformedCommand(0x68)) {
                try OpcodeGate.validate(hex(raw), for: profile)
            }
        }
    }

    @Test("Six-band curves: Clear Bass first, 21 steps, only on the six-band models")
    func sixBandCurve() throws {
        let curve = try #require(Equalizer.manualCurve([10, -10, 0, 3, -3, 5], layout: .clearBassSixBand))
        #expect(curve == hex("58 00 A0 06 14 00 0A 0D 07 0F"))
        try OpcodeGate.validate(curve, for: .wh1000xm5)
        #expect(throws: WireError.malformedCommand(0x58)) { try OpcodeGate.validate(curve, for: .wh1000xm6) }
        // Level 21 is past the top step.
        #expect(throws: WireError.malformedCommand(0x58)) {
            try OpcodeGate.validate(hex("58 00 A0 06 15 0A 0A 0A 0A 0A"), for: .wh1000xm5)
        }
        // A ten-band curve isn't a six-band model's shape.
        let tenBand = try #require(Equalizer.manualCurve(Array(repeating: 0, count: 10)))
        #expect(throws: WireError.malformedCommand(0x58)) { try OpcodeGate.validate(tenBand, for: .wh1000xm5) }
        // EQ reset (58 34) is never a valid shape.
        #expect(throws: WireError.malformedCommand(0x58)) { try OpcodeGate.validate(hex("58 34"), for: .wh1000xm5) }
    }

    @Test("Presets are per model")
    func presets() throws {
        try OpcodeGate.validate(Equalizer.selectPreset(0x16), for: .wh1000xm5)  // Bass Boost
        #expect(throws: WireError.malformedCommand(0x58)) {
            try OpcodeGate.validate(Equalizer.selectPreset(0x16), for: .wh1000xm6)
        }
        try OpcodeGate.validate(Equalizer.selectPreset(0x30), for: .wh1000xm6)  // Heavy
        #expect(throws: WireError.malformedCommand(0x58)) {
            try OpcodeGate.validate(Equalizer.selectPreset(0x30), for: .wh1000xm5)
        }
    }

    @Test("The deny list holds for every profile")
    func denyListEverywhere() {
        for profile in DeviceProfile.known + [.discovery] {
            for opcode: UInt8 in [0xF8, 0x98, 0x24, 0x2D, 0xC4, 0x34, 0x38, 0x3E] {
                #expect(throws: WireError.forbiddenOpcode(opcode)) {
                    try OpcodeGate.validate([opcode, 0x00], for: profile)
                }
            }
        }
    }

    // MARK: Replies

    @Test("Earbud battery: left, right and case, with trailing threshold bytes ignored")
    func earbudBattery() {
        var state = HeadsetState()
        state.apply(Packet(dataType: 0x0C, sequence: 0, body: hex("23 09 50 00 4B 01 0A 0A")), profile: .wf1000xm5)
        state.apply(Packet(dataType: 0x0C, sequence: 1, body: hex("23 0A 28 01 0A")), profile: .wf1000xm5)
        #expect(state.earbuds == EarbudBattery(
            left: Battery(percent: 80, charging: false), right: Battery(percent: 75, charging: true),
            chargingCase: Battery(percent: 40, charging: true)))
        #expect(state.battery == nil)
        // The same body means nothing to a single-battery model.
        var single = HeadsetState()
        let singleChanged = single.apply(Packet(dataType: 0x0C, sequence: 0, body: hex("23 09 50 00 4B 01")), profile: .wh1000xm5)
        #expect(!singleChanged)
    }

    @Test("Noise replies decode with the model's sub-type only")
    func noiseReplies() {
        var state = HeadsetState()
        state.apply(Packet(dataType: 0x0C, sequence: 0, body: hex("67 17 01 01 01 01 0F")), profile: .wh1000xm5)
        #expect(state.noise == NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 15))
        var xm6 = HeadsetState()
        let xm6Changed = xm6.apply(Packet(dataType: 0x0C, sequence: 0, body: hex("67 17 01 01 01 01 0F")), profile: .wh1000xm6)
        #expect(!xm6Changed)
    }

    @Test("Table 2 frames never change state")
    func tableTwoIgnored() {
        var state = HeadsetState()
        let changed = state.apply(Packet(dataType: 0x0E, sequence: 0, body: hex("23 00 32 00")), profile: .wh1000xm6)
        #expect(!changed)
    }

    @Test("Six-band EQ replies use centre 10 from the profile before the describe reply arrives")
    func sixBandReply() {
        var state = HeadsetState()
        state.apply(Packet(dataType: 0x0C, sequence: 0, body: hex("57 00 16 06 0F 0D 0A 0A 0B 0C")), profile: .wh1000xm5)
        #expect(state.equalizer == EqualizerSetting(preset: 0x16, bands: [5, 3, 0, 0, 1, 2]))
    }
}
