import Foundation
@testable import MuffleLink
@testable import MuffleWire
import Testing

@Suite("Model profiles")
struct ProfileSelectionTests {
    @Test("Each reported model string picks its own profile")
    func profilesByModel() {
        #expect(DeviceProfile.profile(forModel: "WH-1000XM6") == .wh1000xm6)
        #expect(DeviceProfile.profile(forModel: "WH-1000XM5") == .wh1000xm5)
        #expect(DeviceProfile.profile(forModel: "WF-1000XM5") == .wf1000xm5)
        #expect(DeviceProfile.profile(forModel: "ULT WEAR") == .ultWear)
        #expect(DeviceProfile.profile(forModel: "WH-ULT900N") == .ultWear)
        #expect(DeviceProfile.profile(forModel: "wh-1000xm6") == .wh1000xm6)
        #expect(DeviceProfile.profile(forModel: " WH-1000XM6 ") == .wh1000xm6)
    }

    @Test("The support message lists verified models and leaves out the untested XM5s")
    func verifiedModels() {
        let message = HeadsetError.notSupported("Other headphones").description
        #expect(message.contains("WH-1000XM6"))
        #expect(message.contains("ULT WEAR"))
        #expect(!message.contains("WH-1000XM5"))
        #expect(!message.contains("WF-1000XM5"))
    }

    @Test("Models without a profile are only identified, never controlled")
    func unknownModels() {
        for model in ["WF-1000XM4", "WF-1000XM6", "WH-1000XM4", "LinkBuds S", "ULT WEAR 2", "WH-CH720N", "",
                      "WH-1000XM50", "XWH-1000XM5", "WH-1000XM6C", "WH-1000XM6 X"] {
            #expect(DeviceProfile.profile(forModel: model) == nil, "\(model)")
        }
    }
}

@MainActor
struct DiscoveryTests {
    @Test("Cached failure falls back to uncached devices without opening legacy devices")
    func fallback() async throws {
        var events: [String] = []
        let selected = try await HeadphoneFinder.firstAvailable(
            [("legacy", .legacy), ("uncached", .unknown), ("cached", .v2(channel: 3))],
            name: { $0 },
            resolve: { name in
                events.append("resolve " + name)
                return .v2(channel: 7)
            },
            open: { name, channel in
                events.append("open \(name) \(channel)")
                if name == "cached" { throw HeadsetError.notSupported(name) }
                return name
            })
        #expect(selected == "uncached")
        #expect(events == ["open cached 3", "resolve uncached", "open uncached 7"])
    }

    @Test("A working cached device or a global lock error skips discovery")
    func cached() async throws {
        for error: HeadsetError? in [nil, .busy, .lockUnavailable] {
            do {
                let value = try await HeadphoneFinder.firstAvailable(
                    [("unknown", .unknown), ("cached", .v2(channel: 1))], name: { $0 },
                    resolve: { _ in Issue.record("Unnecessary discovery"); return .unknown },
                    open: { device, _ in
                        if let error { throw error }
                        return device
                    })
                #expect(value == "cached" && error == nil)
            } catch let actual as HeadsetError {
                #expect(actual == error)
            }
        }
    }

    @Test func lockContentionIsDistinctFromIOFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = ChannelLock(), second = ChannelLock()
        try first.acquire(in: directory)
        #expect(throws: HeadsetError.busy) { try second.acquire(in: directory) }
        first.release()
        try second.acquire(in: directory)
        second.release()
        let file = directory.appending(path: "file")
        try Data().write(to: file)
        #expect(throws: HeadsetError.lockUnavailable) { try first.acquire(in: file) }
    }

    @Test func presetMustBeAdvertised() {
        let table = EqualizerCapability(bandCount: 10, levelSteps: 13, presets: [EqualizerPreset(code: 0x30)])
        #expect(HeadsetSession.presetCode("Heavy", capability: table) == 0x30)
        #expect(HeadsetSession.presetCode("0x30", capability: table) == 0x30)
        #expect(HeadsetSession.presetCode("31", capability: table) == nil)
        #expect(HeadsetSession.presetCode("30", capability: nil) == nil)
        #expect(HeadsetSession.presetCode("30", capability: .init(bandCount: 10, levelSteps: 13, presets: [])) == nil)
    }
}

@Suite("ULT WEAR writes")
struct ULTEqualizerEditTests {
    private func report(_ mode: UInt8, preset: UInt8 = 0xA0) -> Packet {
        Packet(dataType: 0x0C, sequence: 0, body: [0x57, 3, preset, mode, 6, 15, 6, 10, 15, 18, 20])
    }

    @Test("Echo the live button mode for both preset and curve edits", arguments: [UInt8(0), 1, 2])
    func edits(mode: UInt8) throws {
        let link = Conversation(profile: .ultWear)
        let manual = ULTEqualizerEdit(preset: 0xA0, bands: [5, -4, 0, 5, 8, 10], droppedFrames: link.droppedFrames)
        let vocal = ULTEqualizerEdit(preset: 0x14, bands: nil, droppedFrames: link.droppedFrames)
        var state = HeadsetState()
        state.apply(report(mode), profile: .ultWear)
        state.equalizerCapability = EqualizerCapability(
            bandCount: 6, levelSteps: 21, presets: [EqualizerPreset(code: 0x14), EqualizerPreset(code: 0xA0)])
        let curve = try manual.command(after: report(mode), state: state, link: link)
        #expect(curve == [0x58, 3, 0xA0, mode, 6, 15, 6, 10, 15, 18, 20])
        #expect(try vocal.command(after: report(mode), state: state, link: link) == [0x58, 3, 0x14, mode, 0])
        #expect(manual.confirmed(report(mode), state: state, mode: mode, link: link))
        #expect(!vocal.confirmed(report(mode), state: state, mode: mode, link: link))
        var malformed = report(mode)
        malformed.body.removeLast()
        #expect(!manual.confirmed(malformed, state: state, mode: mode, link: link))
        for reply in [nil, malformed, report(3)] {
            #expect(throws: HeadsetError.notConfirmed) { try manual.command(after: reply, state: state, link: link) }
        }
        var busy = link
        _ = busy.enqueue(.read(Battery.query), now: 0)
        #expect(throws: HeadsetError.notConfirmed) { try manual.command(after: report(mode), state: state, link: busy) }
        state.equalizerCapability?.presets.removeFirst()
        #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
            try vocal.command(after: report(mode), state: state, link: link)
        }
        var changed = report((mode + 1) % 3)
        changed.body[0] = 0x59
        state.apply(changed, profile: .ultWear)
        #expect(throws: HeadsetError.notConfirmed) { try manual.command(after: report(mode), state: state, link: link) }
        #expect(!manual.confirmed(report(mode), state: state, mode: mode, link: link))
    }

    @Test("A lost mode notification invalidates the entire ULT EQ edit")
    func corruptFrame() throws {
        var link = Conversation(profile: .ultWear)
        let start = link.droppedFrames
        let edit = ULTEqualizerEdit(preset: 0xA0, bands: [5, -4, 0, 5, 8, 10], droppedFrames: link.droppedFrames)
        var state = HeadsetState()
        state.equalizerCapability = EqualizerCapability(
            bandCount: 6, levelSteps: 21, presets: [EqualizerPreset(code: 0xA0)])
        let reply = report(1)
        let (_, events) = link.enqueue(.read(Equalizer.ultQuery), now: 0)
        try #require(events.count == 1)
        let ack = try PacketEncoder.frame(dataType: 1, sequence: 1, body: [])
        let good = try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: reply.body)
        var lost = try PacketEncoder.frame(dataType: 0x0C, sequence: 1, body: [0x59] + report(2).body.dropFirst())
        lost[1] ^= 1 // invalid checksum
        for event in link.receive(ack + good + lost, now: 1) {
            if case .received(let packet) = event { state.apply(packet, profile: .ultWear) }
        }
        try #require(link.droppedFrames == start + 1 && link.pendingCount == 0 && !link.incompleteFrame)
        try #require(state.equalizer?.ultMode == 1)
        #expect(throws: HeadsetError.notConfirmed) {
            try edit.command(after: reply, state: state, link: link)
        }
        #expect(!edit.confirmed(reply, state: state, mode: 1, link: link))
    }

    @MainActor
    @Test("ULT Ambient readback checks the raw level before normalization")
    func rawAmbient() throws {
        for level: UInt8 in [0, 1, 20] {
            let body: [UInt8] = [0x67, 0x17, 1, 1, 1, 0, level]
            let target = NoiseControl(mode: .ambient, ambientLevel: max(1, Int(level)))
            var latest = HeadsetState()
            latest.apply(Packet(dataType: 0x0C, sequence: 1, body: [0x69, 0x17, 1, 1, 1, 0, max(1, level)]),
                         profile: .ultWear)
            #expect(HeadsetSession.confirmsNoise(body, target: target, profile: .ultWear, latest: latest) == (level != 0))
            #expect(HeadsetSession.confirmsNoise(body, target: target, profile: .wh1000xm5, latest: latest))
        }
    }

    @Test("An opcode-only notification invalidates the ULT preflight even with a valid checksum")
    func missingSubtype() throws {
        var link = Conversation(profile: .ultWear)
        let edit = ULTEqualizerEdit(preset: 0x14, bands: nil, droppedFrames: link.droppedFrames)
        var state = HeadsetState()
        state.equalizerCapability = EqualizerCapability(
            bandCount: 6, levelSteps: 21, presets: [EqualizerPreset(code: 0x14)])
        let reply = report(1)
        _ = link.enqueue(.read(Equalizer.ultQuery), now: 0)
        let ack = try PacketEncoder.frame(dataType: 1, sequence: 1, body: [])
        let good = try PacketEncoder.frame(dataType: 0x0C, sequence: 0, body: reply.body)
        let missing = try PacketEncoder.frame(dataType: 0x0C, sequence: 1, body: [0x59])
        for event in link.receive(ack + good + missing, now: 1) {
            if case .received(let packet) = event { state.apply(packet, profile: .ultWear) }
        }
        try #require(link.droppedFrames == 0 && link.pendingCount == 0 && !link.incompleteFrame)
        #expect(state.equalizer == nil)
        #expect(throws: HeadsetError.notConfirmed) {
            try edit.command(after: reply, state: state, link: link)
        }
    }

    @MainActor
    @Test("A newer zero-level Ambient notification overrides an otherwise matching ULT reply")
    func latestAmbient() throws {
        let target = NoiseControl(mode: .ambient, ambientLevel: 1)
        let reply = Packet(dataType: 0x0C, sequence: 0, body: [0x67, 0x17, 1, 1, 1, 0, 1])
        let zero = Packet(dataType: 0x0C, sequence: 1, body: [0x69, 0x17, 1, 1, 1, 0, 0])
        for profile in [DeviceProfile.ultWear, .wh1000xm5] {
            var state = HeadsetState()
            state.apply(reply, profile: profile)
            try #require(HeadsetSession.confirmsNoise(reply.body, target: target, profile: profile, latest: state))
            state.apply(zero, profile: profile)
            #expect(HeadsetSession.confirmsNoise(reply.body, target: target, profile: profile, latest: state) == (profile == .wh1000xm5))
        }
    }
}
