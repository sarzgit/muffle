import Testing
@testable import MuffleWire

@Suite("Commands")
struct CommandTests {
    @Test("Status replies from the real XM6")
    func statusFromCapture() {
        #expect(Handshake.isV2Reply(Capture.handshake))
        #expect(Firmware.version(body: Capture.firmware) == "3.1.5")
        #expect(Battery(body: Capture.battery) == Battery(percent: 50, charging: false))
        #expect(Codec(body: Capture.codec) == .aac)
        #expect(DSEE.isEnabled(body: Capture.dsee) == false)
        #expect(SpeakToChat.isEnabled(body: Capture.speakToChat) == false)
    }

    @Test("Noise reply from the real XM6: Noise Cancelling, level 20")
    func noiseFromCapture() {
        #expect(NoiseControl(body: Capture.noise) == NoiseControl(mode: .noiseCancelling, focusOnVoice: false, ambientLevel: 20))
    }

    @Test(
        "Noise commands for each mode",
        arguments: [
            (NoiseControl(mode: .off, ambientLevel: 7), "68 19 01 00 00 00 07 00 00"),
            (NoiseControl(mode: .noiseCancelling, focusOnVoice: true, ambientLevel: 20), "68 19 01 01 00 00 14 00 00"),
            (NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 0), "68 19 01 01 01 00 01 00 00"),
            (NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 13), "68 19 01 01 01 01 0D 00 00"),
        ])
    func noiseCommands(state: NoiseControl, expected: String) throws {
        #expect(state.command == hex(expected))
        try OpcodeGate.validate(state.command, for: .wh1000xm6)
    }

    @Test("XM6 0x19 SET includes the two trailing adaptive bytes (9 bytes total)")
    func xm6NoiseCommandIncludesAdaptiveTrailer() throws {
        let off = NoiseControl(mode: .off, ambientLevel: 20).command
        let nc = NoiseControl(mode: .noiseCancelling, ambientLevel: 20).command
        let ambient = NoiseControl(mode: .ambient, focusOnVoice: false, ambientLevel: 20).command
        #expect(off == hex("68 19 01 00 00 00 14 00 00"))
        #expect(nc == hex("68 19 01 01 00 00 14 00 00"))
        #expect(ambient == hex("68 19 01 01 01 00 14 00 00"))
        for body in [off, nc, ambient] {
            try OpcodeGate.validate(body, for: .wh1000xm6)
        }
    }

    @Test(
        "Live XM6 0x19 notifications and replies decode according to total-effect and mode bytes",
        arguments: [
            ("69 19 01 00 00 00 14 00 00", NoiseMode.off, 20),
            ("67 19 01 00 00 00 14 00 00", NoiseMode.off, 20),
            ("69 19 01 01 00 00 14 00 00", NoiseMode.noiseCancelling, 20),
            ("67 19 01 01 00 00 14 00 00", NoiseMode.noiseCancelling, 20),
            ("69 19 01 01 01 00 14 00 00", NoiseMode.ambient, 20),
            ("67 19 01 01 01 00 14 00 00", NoiseMode.ambient, 20),
            // totalEffect=00 with mode=01 is Off with last active mode Ambient preserved.
            ("67 19 01 00 01 00 14 00 00", NoiseMode.off, 20),
        ])
    func liveXM6NoiseReplies(raw: String, expectedMode: NoiseMode, expectedLevel: Int) {
        let decoded = NoiseControl(body: hex(raw))
        #expect(decoded == NoiseControl(mode: expectedMode, focusOnVoice: false, ambientLevel: expectedLevel))
    }

    /// Constructed, not captured: Auto Ambient Sound on, or High/Low sensitivity set in Sound Connect.
    @Test(
        "0x19 replies with non-zero adaptive bytes still decode",
        arguments: [
            ("67 19 01 01 01 00 14 01 01", NoiseMode.ambient),
            ("69 19 01 01 01 00 14 01 02", NoiseMode.ambient),
            ("69 19 01 01 00 00 14 00 01", NoiseMode.noiseCancelling),
        ])
    func adaptiveBytesDecode(raw: String, expectedMode: NoiseMode) {
        #expect(NoiseControl(body: hex(raw)) == NoiseControl(mode: expectedMode, ambientLevel: 20))
    }

    @Test("Noise round-trips through a notification for every mode and level")
    func noiseRoundTrip() {
        for mode in NoiseMode.allCases {
            for level in NoiseControl.levels {
                for voice in [false, true] {
                    let state = NoiseControl(mode: mode, focusOnVoice: voice, ambientLevel: level)
                    let notify = [0x69] + state.command.dropFirst()
                    let parsed = NoiseControl(body: notify)
                    #expect(parsed?.mode == mode)
                    #expect(parsed?.ambientLevel == level)
                    #expect(parsed?.focusOnVoice == (mode == .ambient && voice))
                }
            }
        }
    }

    @Test("Ambient level is clamped to 1...20")
    func noiseClamp() {
        let high = NoiseControl(mode: .ambient, ambientLevel: 99).command
        let low = NoiseControl(mode: .ambient, ambientLevel: -3).command
        #expect(high[6] == 20)
        #expect(low[6] == 1)
        #expect(Array(high.suffix(2)) == [0x00, 0x00])
        #expect(Array(low.suffix(2)) == [0x00, 0x00])
        // A reported 0 reads as the lowest level the headphones accept.
        #expect(NoiseControl(body: hex("67 19 01 01 01 00 00 00 00"))?.ambientLevel == 1)
    }

    @Test("Noise parser rejects other sub-types and bad values")
    func noiseRejects() {
        #expect(NoiseControl(body: hex("67 17 01 01 00 00 14 00 00")) == nil)
        #expect(NoiseControl(body: hex("67 19 01 02 00 00 14 00 00")) == nil)
        #expect(NoiseControl(body: hex("67 19 01 01 01 00 15 00 00")) == nil)
        #expect(NoiseControl(body: hex("66 19 01 01 00 00 14")) == nil)
        #expect(NoiseControl(body: hex("67 19 01 01")) == nil)
        #expect(NoiseControl(body: hex("67 19 00 01 00 00 14 00 00")) == nil)  // header byte must be 01
    }

    @Test("EQ description from the real XM6: 10 bands, 13 steps, 9 presets")
    func equalizerCapability() throws {
        let capability = try #require(EqualizerCapability(body: Capture.describe))
        #expect(capability.bandCount == 10)
        #expect(capability.levelSteps == 13)
        #expect(capability.center == 6)
        #expect(capability.presets.map(\.code) == [0x00, 0x30, 0x31, 0x32, 0x33, 0x20, 0xA0, 0xA1, 0xA2])
        #expect(capability.presets.map(\.name) == [
            "Off", "Heavy", "Clear", "Hard", "Soft", "Game", "Manual", "Custom 1", "Custom 2",
        ])
    }

    @Test("Preset names sent by the device win over the built-in table")
    func presetNamesFromDevice() throws {
        let capability = try #require(EqualizerCapability(body: hex("51 00 0A 0D 02 30 05 44 65 6E 73 65 A1 00")))
        #expect(capability.presets.map(\.name) == ["Dense", "Custom 1"])
    }

    @Test("A preset name running past the end is rejected")
    func truncatedPresetName() {
        #expect(EqualizerCapability(body: hex("51 00 0A 0D 01 30 09 48 65")) == nil)
    }

    @Test("Band frequencies from the real XM6, including 16000 Hz")
    func frequencies() {
        let hz = Equalizer.frequencies(body: Capture.frequencies)
        #expect(hz == [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000])
        #expect(hz?.map(Equalizer.label) == ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"])
    }

    @Test("16000 Hz survives the full wire path from escaped bytes")
    func frequenciesThroughStream() throws {
        var stream = PacketStream()
        let wire = try PacketEncoder.frame(dataType: 0x0C, sequence: 1, body: Capture.frequencies)
        #expect(wire.contains(0x2E))  // 3E80 went out as 3D 2E 80
        let packet = try #require(stream.feed(wire).first)
        #expect(Equalizer.frequencies(body: packet.body)?.last == 16000)
    }

    @Test("EQ setting from the real XM6: Custom 1 curve (matches Sound Connect)")
    func equalizerSetting() {
        #expect(EqualizerSetting(body: Capture.equalizer) == EqualizerSetting(preset: 0xA1, bands: [6, 6, 6, 4, 0, -4, -3, -2, -1, -2]))
    }

    @Test("Live WH-1000XM6 59 04 unsolicited EQ notification parses strictly for 10-band XM6")
    func equalizerNotificationSubtype04() {
        #expect(
            EqualizerSetting(body: Capture.equalizerNotificationHeavy, center: 6, layout: .tenBand)
                == EqualizerSetting(preset: 0x30, bands: [4, 4, -1, -1, 0, 0, 0, 0, 0, 0])
        )
        #expect(
            EqualizerSetting(body: Capture.equalizerNotificationManual, center: 6, layout: nil)
                == EqualizerSetting(preset: 0xA0, bands: [6, 6, 6, -3, -3, 0, 2, 2, 1, 2])
        )
        // Reject subtype 0x04 on 0x57 read replies, non-XM6 layouts, wrong center, or wrong band count.
        var badReply = Capture.equalizerNotificationHeavy
        badReply[0] = 0x57
        #expect(EqualizerSetting(body: badReply, center: 6, layout: .tenBand) == nil)
        #expect(EqualizerSetting(body: badReply, center: 6, layout: nil) == nil)
        #expect(EqualizerSetting(body: Capture.equalizerNotificationHeavy, center: 10, layout: nil) == nil)
        #expect(EqualizerSetting(body: Capture.equalizerNotificationHeavy, center: 6, layout: .clearBassSixBand) == nil)
        #expect(EqualizerSetting(body: Capture.equalizerNotificationHeavy, center: 10, layout: .ultSixBand) == nil)
        #expect(EqualizerSetting(body: [0x59, 0x04, 0x00, 0x06, 6, 6, 6, 6, 6, 6], center: 6, layout: nil) == nil)

        // Reject out-of-profile preset codes (e.g. 0x16 Clear Bass preset) under BOTH ten-band and unspecified layouts,
        // and verify HeadsetState.apply leaves previously valid XM6 EQ state untouched (A-S5-59).
        let invalidPresetNotify: [UInt8] = [0x59, 0x04, 0x16, 0x0A, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06]
        #expect(EqualizerSetting(body: invalidPresetNotify, center: 6, layout: .tenBand) == nil)
        #expect(EqualizerSetting(body: invalidPresetNotify, center: 6, layout: nil) == nil)
        var state = HeadsetState()
        let initial = EqualizerSetting(preset: 0xA0, bands: [6, 6, 6, -3, -3, 0, 2, 2, 1, 2])
        state.equalizer = initial
        state.apply(Packet(dataType: 0x0C, sequence: 0, body: invalidPresetNotify), profile: .wh1000xm6)
        #expect(state.equalizer == initial)
    }

    @Test("EQ commands")
    func equalizerCommands() throws {
        #expect(Equalizer.selectPreset(0x30) == hex("58 00 30 00"))
        let curve = try #require(Equalizer.manualCurve([-6, -5, -1, 0, 1, 2, 3, 4, 5, 6]))
        #expect(curve == hex("58 00 A0 0A 00 01 05 06 07 08 09 0A 0B 0C"))
        try OpcodeGate.validate(curve, for: .wh1000xm6)
        try OpcodeGate.validate(Equalizer.selectPreset(0xA1), for: .wh1000xm6)
    }

    @Test("Manual curve clamps to ±6 and requires 10 bands")
    func manualCurveLimits() {
        #expect(Equalizer.manualCurve([-20, 20, 0, 0, 0, 0, 0, 0, 0, 0])?.dropFirst(4).prefix(2) == [0, 12])
        #expect(Equalizer.manualCurve([0, 0, 0]) == nil)
        #expect(Equalizer.manualCurve(Array(repeating: 0, count: 11)) == nil)
    }

    @Test("DSEE commands pass the gate")
    func dseeCommands() throws {
        #expect(DSEE.command(enabled: true) == hex("E8 01 01"))
        #expect(DSEE.command(enabled: false) == hex("E8 01 00"))
        try OpcodeGate.validate(DSEE.command(enabled: true), for: .wh1000xm6)
        #expect(DSEE.isEnabled(body: hex("E9 01 01")) == true)
    }

    @Test("Every refresh read passes the gate")
    func refreshReadsAreAllowed() throws {
        for request in DeviceProfile.wh1000xm6.refreshReads {
            try OpcodeGate.validate(request.body, for: .wh1000xm6)
            #expect(request.reply != nil)
        }
    }

    @Test("HeadsetState folds the captured replies")
    func stateFromCapture() {
        var state = HeadsetState()
        for body in Capture.replies.values {
            state.apply(Packet(dataType: 0x0C, sequence: 0, body: body), profile: .wh1000xm6)
        }
        #expect(state.firmware == "3.1.5")
        #expect(state.battery?.percent == 50)
        #expect(state.codec == .aac)
        #expect(state.noise?.mode == .noiseCancelling)
        #expect(state.bandFrequencies?.count == 10)
        #expect(state.dsee == false)
        #expect(state.speakToChat == false)
        #expect(state.equalizerCapability?.levelSteps == 13)
    }

    @Test("HeadsetState ignores ACKs and unknown opcodes")
    func stateIgnoresNoise() {
        var state = HeadsetState()
        let ackChanged = state.apply(Packet(dataType: 0x01, sequence: 0, body: []), profile: .wh1000xm6)
        let unknownChanged = state.apply(Packet(dataType: 0x0C, sequence: 0, body: hex("A7 01 01 00")), profile: .wh1000xm6)
        #expect(!ackChanged)
        #expect(!unknownChanged)
        #expect(state == HeadsetState())
    }
}
