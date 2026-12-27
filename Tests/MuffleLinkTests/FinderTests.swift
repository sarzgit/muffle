import Foundation
@testable import MuffleLink
import MuffleWire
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
        let manual = ULTEqualizerEdit(preset: 0xA0, bands: [5, -4, 0, 5, 8, 10])
        let vocal = ULTEqualizerEdit(preset: 0x14, bands: nil)
        var state = HeadsetState()
        state.apply(report(mode), profile: .ultWear)
        state.equalizerCapability = EqualizerCapability(
            bandCount: 6, levelSteps: 21, presets: [EqualizerPreset(code: 0x14), EqualizerPreset(code: 0xA0)])
        let curve = try manual.command(after: report(mode), state: state, idle: true)
        #expect(curve == [0x58, 3, 0xA0, mode, 6, 15, 6, 10, 15, 18, 20])
        #expect(try vocal.command(after: report(mode), state: state, idle: true) == [0x58, 3, 0x14, mode, 0])
        #expect(manual.confirmed(report(mode), state: state, mode: mode))
        #expect(!vocal.confirmed(report(mode), state: state, mode: mode))
        var malformed = report(mode)
        malformed.body.removeLast()
        #expect(!manual.confirmed(malformed, state: state, mode: mode))
        for reply in [nil, malformed, report(3)] {
            #expect(throws: HeadsetError.notConfirmed) { try manual.command(after: reply, state: state, idle: true) }
        }
        #expect(throws: HeadsetError.notConfirmed) { try manual.command(after: report(mode), state: state, idle: false) }
        state.equalizerCapability?.presets.removeFirst()
        #expect(throws: HeadsetError.refused(.malformedCommand(0x58))) {
            try vocal.command(after: report(mode), state: state, idle: true)
        }
        var changed = report((mode + 1) % 3)
        changed.body[0] = 0x59
        state.apply(changed, profile: .ultWear)
        #expect(throws: HeadsetError.notConfirmed) { try manual.command(after: report(mode), state: state, idle: true) }
        #expect(!manual.confirmed(report(mode), state: state, mode: mode))
    }
}
