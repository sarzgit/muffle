import Testing
@testable import MuffleWire

@Suite("ULT WEAR")
struct UltWearTests {
    @Test("The captured ULT WEAR identification opens a model-specific profile")
    func identify() throws {
        let model = try #require(ModelName.parse(body: hex("05 01 08 55 4C 54 20 57 45 41 52")))
        let profile = try #require(DeviceProfile.profile(forModel: model))
        #expect(profile.id == "ULT WEAR")
        #expect(profile.status == .verified)
        #expect(DeviceProfile.profile(forModel: " wh-ult900n ") == profile)
        #expect(DeviceProfile.profile(forModel: "ULT WEAR 2") == nil)
        #expect(DeviceProfile.profile(forModel: "WH-ULT900N/B") == nil)
    }

    // Table 1 captures, with provenance in docs/models.md. No test-only command encoder.
    private let replies = [
        hex("00 00"): hex("01 00 03 00 20 02 00 00"),
        hex("04 01"): hex("05 01 08 55 4C 54 20 57 45 41 52"),
        hex("04 02"): hex("05 02 05 32 2E 31 2E 30"),
        hex("22 00"): hex("23 00 4D 00"),
        hex("12 02"): hex("13 02 02"),
        hex("66 17"): hex("67 17 01 01 00 00 14"),
        hex("50 03 01"): hex("51 03 06 15 0A 0C 00 00 10 00 11 00 12 00 13 00 14 00 15 00 16 00 17 00 A0 00 A1 00 A2 00"),
        hex("56 03"): hex("57 03 A0 01 06 11 0C 08 0B 0D 0F"),
    ]

    @Test("Discovery and refresh replay ULT WEAR frames without XM5 reads")
    func replay() throws {
        var h = Harness(conversation: Conversation(), headset: FakeHeadset(replies: replies))
        var state = HeadsetState()
        for body in DeviceProfile.identifySequence {
            let id = h.send(.read(body))
            let packet = try #require(try h.results[id]?.get())
            if body == Handshake.query { #expect(Handshake.isV2Reply(packet.body)) }
            state.apply(packet, profile: .discovery)
        }
        let profile = try #require(DeviceProfile.profile(forModel: state.model ?? ""))
        h.conversation.profile = profile
        #expect(profile.allowedReads == Set(replies.keys))
        for request in profile.refreshReads {
            let id = h.send(request)
            let packet = try #require(try h.results[id]?.get())
            state.apply(packet, profile: profile)
        }
        #expect(h.headset.commands == ["00 00", "04 01", "04 02", "22 00", "12 02", "66 17", "50 03 01", "56 03"].map(hex))
        #expect(state.battery == Battery(percent: 77, charging: false))
        #expect(state.firmware == "2.1.0")
        #expect(state.codec == .aac)
        #expect(state.noise == NoiseControl(mode: .noiseCancelling, ambientLevel: 20))
        #expect(state.equalizerCapability?.presets.map(\.code) == hex("00 10 11 12 13 14 15 16 17 A0 A1 A2"))
        #expect(state.equalizer?.bands == [7, 2, -2, 1, 3, 5])
        #expect(state.equalizer?.preset == 0xA0)
        #expect(state.equalizer?.ultMode == 1)
        #expect(state.dsee == nil && state.speakToChat == nil)
    }

    @Test("ULT WEAR accepts only its own control layouts")
    func controlGate() throws {
        let ambient = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 2)
        #expect(ambient.command(subType: 0x17) == hex("68 17 01 01 01 01 02"))
        try OpcodeGate.validate(ambient.command(subType: 0x17), for: .ultWear)
        for command in ["50 03 01", "56 03", "58 03 14 01 00", "58 03 A0 01 06 0F 06 0A 0F 12 14"] {
            try OpcodeGate.validate(hex(command), for: .ultWear)
            for profile in [DeviceProfile.discovery, .wh1000xm5, .wf1000xm5, .wh1000xm6] {
                #expect(throws: WireError.self) { try OpcodeGate.validate(hex(command), for: profile) }
            }
        }
        for command in ["50 00 01", "56 00", "5A 00", "58 00 14 00", "58 00 A0 06 0F 06 0A 0F 12 14",
                        "58 03 14 03 00", "58 03 30 01 00", "58 03 14 00", "58 03 14 00 01",
                        "58 03 A0 01 06 00 00 00 00 00 15", "58 03 14 01 06 00 00 00 00 00 00",
                        "58 03 A0 01 05 00 00 00 00 00", "68 17 01 01 01 02 01 14", "68 19 01 01 00 00 14 00 00",
                        "E6 01", "E8 01 01", "F6 0C", "22 09", "06 00"] {
            #expect(throws: WireError.self, "\(command)") {
                try PacketEncoder.command(hex(command), sequence: 0, profile: .ultWear)
            }
        }
    }

    @Test("Bad or cross-model reports cannot enable ULT WEAR controls")
    func invalidReports() {
        var state = HeadsetState()
        for body in ["E9 01 01", "F9 0C 01", "67 19 01 01 00 00 14 00 00", "67 17 01 01 00 00 14 00",
                     "23 00 4D 00 01", "51 03 06 15 0A 02 00 00", "51 03 06 15 0A 01 30 00",
                     "51 03 06 15 0A 02 10 00 10 00", "51 00 06 15 01 10 00", "57 00 10 01 06 0A 0A 0A 0A 0A 0A",
                     "57 03 10 03 06 0A 0A 0A 0A 0A 0A", "59 03 10 01 06 0A 0A 0A 0A 0A 15"] {
            state.apply(Packet(dataType: 0x0C, sequence: 0, body: hex(body)), profile: .ultWear)
            #expect(state == HeadsetState(), "\(body)")
        }
        for profile in [DeviceProfile.discovery, .wh1000xm5, .wf1000xm5, .wh1000xm6] {
            var other = HeadsetState()
            for body in ["51 03 06 15 01 00 00", "57 03 A0 01 06 11 0C 08 0B 0D 0F"] {
                other.apply(Packet(dataType: 0x0C, sequence: 0, body: hex(body)), profile: profile)
                #expect(other == HeadsetState())
            }
        }
    }

    @Test("Unrelated EQ subtypes leave a connected ULT panel intact")
    func unrelatedEQ() throws {
        var state = HeadsetState()
        for request in ["50 03 01", "56 03"] {
            let body = try #require(replies[hex(request)])
            state.apply(Packet(dataType: 0x0C, sequence: 0, body: body), profile: .ultWear)
        }
        let connected = state
        try #require(connected.equalizer != nil && connected.equalizerCapability != nil)
        for body in ["51 00 06 15 01 10 00", "59 00 A1 01 06 0A 0A 0D 10 0C 0A"] {
            state.apply(Packet(dataType: 0x0C, sequence: 1, body: hex(body)), profile: .ultWear)
            #expect(state == connected)
        }
    }
}
