import Foundation
import MuffleLink
import MuffleWire

let usage = """
    usage: muffle <command>

      status                         battery, codec, firmware, noise, EQ, DSEE, Speak-to-Chat
      noise off                      noise control off
      noise nc                       noise cancelling
      noise ambient [1-20] [voice]   ambient sound, optional level and Focus on Voice
      eq preset <name or hex code>   switch EQ preset, e.g. "eq preset off", "eq preset A1"
      eq bands <values>              manual curve, one value per band: 10 values -6...6 (WH-1000XM6),
                                     or 6 values -10...10 starting with Clear Bass (WH/WF-1000XM5)
      dsee on|off                    DSEE Extreme upscaling
      probe                          raw replies to every read Muffle uses (read-only)

    """

/// Prints and exits with a non-zero status.
func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func describe(_ state: HeadsetState, name: String, profile: DeviceProfile) -> String {
    let status = profile.status == .verified ? "" : " (untested with Muffle)"
    var lines = ["\(state.model ?? name)\(status)"]
    func percent(_ battery: Battery) -> String { "\(battery.percent)%\(battery.charging ? " (charging)" : "")" }
    if let battery = state.battery { lines.append("  battery        \(percent(battery))") }
    if let buds = state.earbuds {
        let parts = [("L", buds.left), ("R", buds.right), ("case", buds.chargingCase)]
            .compactMap { label, value in value.map { "\(label) \(percent($0))" } }
        lines.append("  battery        \(parts.joined(separator: ", "))")
    }
    if let codec = state.codec { lines.append("  codec          \(codec.name)") }
    if let firmware = state.firmware { lines.append("  firmware       \(firmware)") }
    if let noise = state.noise {
        let mode: String
        switch noise.mode {
        case .off: mode = "off"
        case .noiseCancelling: mode = "noise cancelling"
        case .ambient: mode = "ambient sound, level \(noise.ambientLevel)" + (noise.focusOnVoice ? ", focus on voice" : "")
        }
        lines.append("  noise control  \(mode)")
    }
    if let eq = state.equalizer {
        let name = state.equalizerCapability?.presets.first { $0.code == eq.preset }?.name
            ?? EqualizerPreset(code: eq.preset).name
        let labels = profile.equalizer == .clearBassSixBand
            ? Equalizer.clearBassLabels : (state.bandFrequencies ?? []).map(Equalizer.label)
        let bands = eq.bands.enumerated().map { index, value in
            let label = index < labels.count ? labels[index] : "\(index + 1)"
            return "\(label):\(value > 0 ? "+" : "")\(value)"
        }
        lines.append("  equalizer      \(name)  \(bands.joined(separator: " "))")
    }
    if let dsee = state.dsee { lines.append("  DSEE Extreme   \(dsee ? "on" : "off")") }
    if let speak = state.speakToChat { lines.append("  Speak-to-Chat  \(speak ? "on" : "off") (read-only)") }
    return lines.joined(separator: "\n")
}

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

@MainActor
func presetCode(_ text: String, in session: HeadsetSession) -> UInt8? {
    let presets = session.state.equalizerCapability?.presets ?? []
    if let named = presets.first(where: { $0.name.lowercased() == text.lowercased() }) { return named.code }
    let digits = text.lowercased().hasPrefix("0x") ? String(text.dropFirst(2)) : text
    guard let code = UInt8(digits, radix: 16) else { return nil }
    // Only presets the headphones list. Anything else would be a guess.
    return presets.isEmpty || presets.contains(where: { $0.code == code }) ? code : nil
}

/// A command, fully checked before the headphones are touched.
enum Action {
    case status
    case probe
    case noise(NoiseMode, level: Int?, voice: Bool)
    case preset(String)
    case bands([Int])
    case dsee(Bool)

    /// Returns nil when the arguments don't form a valid command.
    init?(_ args: [String]) {
        guard let command = args.first else { return nil }
        let rest = Array(args.dropFirst())
        switch (command, rest.first) {
        case ("status", nil): self = .status
        case ("probe", nil): self = .probe
        case ("noise", "off") where rest.count == 1: self = .noise(.off, level: nil, voice: false)
        case ("noise", "nc") where rest.count == 1: self = .noise(.noiseCancelling, level: nil, voice: false)
        case ("noise", "ambient"):
            var level: Int?
            var voice = false
            for word in rest.dropFirst() {
                if word == "voice", !voice {
                    voice = true
                } else if let value = Int(word), level == nil, NoiseControl.levels.contains(value) {
                    level = value
                } else {
                    return nil
                }
            }
            self = .noise(.ambient, level: level, voice: voice)
        case ("eq", "preset") where rest.count >= 2:
            self = .preset(rest.dropFirst().joined(separator: " "))
        case ("eq", "bands"):
            // The count and range are checked again against the connected model.
            let values = rest.dropFirst().compactMap(Int.init)
            guard [6, 10].contains(values.count), values.count == rest.count - 1,
                  values.allSatisfy({ (-10...10).contains($0) }) else { return nil }
            self = .bands(values)
        case ("dsee", "on") where rest.count == 1: self = .dsee(true)
        case ("dsee", "off") where rest.count == 1: self = .dsee(false)
        default: return nil
        }
    }
}

/// An error raised after the channel is open; thrown (not `exit`) so the channel always closes first.
struct CommandError: Error, CustomStringConvertible {
    let description: String
}

@MainActor
func run(_ args: [String]) async throws {
    if args.first == "help" || args.first == "-h" || args.first == "--help" {
        print(usage)
        return
    }
    guard let action = Action(args) else { fail(usage, code: 2) }

    let session = try await HeadsetSession.open()
    defer { session.close() }

    switch action {
    case .status:
        break
    case .probe:
        print("model: \(session.state.model ?? "?")  profile: \(session.profile.id)")
        for read in session.profile.refreshReads {
            let reply = try await session.perform(read)
            print("\(hex(read.body))  ->  \(reply.map { hex($0.body) } ?? "(ACK only)")")
        }
        return
    case .noise(let mode, let level, let voice):
        var target = session.state.noise ?? NoiseControl(mode: .noiseCancelling)
        target.mode = mode
        target.focusOnVoice = mode == .ambient && voice
        if let level { target.ambientLevel = level }
        try await session.setNoise(target)
    case .preset(let text):
        guard let code = presetCode(text, in: session) else {
            let names = (session.state.equalizerCapability?.presets ?? []).map { "\($0.name) (\(hex([$0.code])))" }
            throw CommandError(description: "Unknown preset \"\(text)\". This headset has: \(names.joined(separator: ", "))")
        }
        try await session.selectPreset(code)
    case .bands(let values):
        guard let layout = session.profile.equalizer, values.count == layout.bandCount,
              values.allSatisfy({ abs($0) <= Int(layout.maxLevel) / 2 }) else {
            let expected = session.profile.equalizer.map {
                "\($0.bandCount) values, each -\($0.maxLevel / 2)...\($0.maxLevel / 2)"
            } ?? "no manual EQ"
            throw CommandError(description: "This model takes \(expected).")
        }
        try await session.setManualCurve(values)
    case .dsee(let enabled):
        try await session.setDSEE(enabled)
    }
    print(describe(session.state, name: session.deviceName, profile: session.profile))
}

let arguments = Array(CommandLine.arguments.dropFirst())
Task { @MainActor in
    do {
        try await run(arguments)
        exit(0)
    } catch {
        await HeadsetSession.waitForDrains()
        fail("muffle: \(error)")
    }
}
// IOBluetooth delivers channel callbacks on the main run loop, so keep it running.
RunLoop.main.run()
