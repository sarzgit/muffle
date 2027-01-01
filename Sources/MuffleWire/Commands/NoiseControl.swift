import BloodBridge
import BloodMuffle

/// Noise control. The XM6 uses sub-type 0x19 (0x15 and 0x17 don't work on it); the WH-1000XM5 and
/// WF-1000XM5 and ULT WEAR use 0x17. The first seven bytes are the same. 0x19 adds two trailing adaptive fields
/// (Auto Ambient Sound on/off and noise-adaptive sensitivity) on SET, RET and NOTIFY.
///
///     GET     66 <t>
///     RET     67 <t> 01 <on> <ambient> <focusOnVoice> <level> [<autoAmbient> <sensitivity> on 0x19]
///     SET     68 <t> 01 <on> <ambient> <focusOnVoice> <level> [00 00 on 0x19: Muffle always sends Off, Standard]
///     NOTIFY  69 <t> ...
public enum NoiseMode: String, Sendable, CaseIterable, Codable {
    case off
    case noiseCancelling
    case ambient
}

public struct NoiseControl: Equatable, Sendable {
    /// The XM6 stores 1 when sent 0 (seen live), so 1 is the lowest level Muffle sends.
    public static let levels = 1...20
    public static let subType: UInt8 = 0x19

    public var mode: NoiseMode
    /// Only meaningful in Ambient Sound.
    public var focusOnVoice: Bool
    /// Ambient Sound level, 1...20. The headphones keep it while in other modes.
    public var ambientLevel: Int

    public init(mode: NoiseMode, focusOnVoice: Bool = false, ambientLevel: Int = 10) {
        self.mode = mode
        self.focusOnVoice = focusOnVoice
        self.ambientLevel = min(max(ambientLevel, Self.levels.lowerBound), Self.levels.upperBound)
    }

    public static let query: [UInt8] = [0x66, subType]

    /// The set command for the XM6 (sub-type 0x19).
    public var command: [UInt8] { command(subType: Self.subType) }

    public func checkedCommand(subType: UInt8) throws(WireError) -> [UInt8] {
        guard subType == 0x19 || subType == 0x17 else { throw .malformedCommand(0x68) }
        let modeCode: UInt8 = switch mode {
        case .off: 0
        case .noiseCancelling: 1
        case .ambient: 2
        }
        let clampedLevel = Int32(min(max(ambientLevel, Self.levels.lowerBound), Self.levels.upperBound))
        return try BloodWire.encodeWithRetry(initialCapacity: 9) { outPtr, outLen in
            muffle_wire_build_noise(modeCode, focusOnVoice ? 1 : 0, clampedLevel, subType, outPtr, outLen)
        }
    }

    public func command(subType: UInt8) -> [UInt8] {
        (try? checkedCommand(subType: subType)) ?? []
    }

    /// Reads a reply (67) or notification (69). Returns nil for anything else or out-of-range values. Backed by Blood.
    public init?(body: [UInt8], subType: UInt8 = subType) {
        guard let decoded = try? BloodRuntime.call({
            BloodRuntime.withNonNullInput(body) { ptr, len in
                muffle_wire_parse_noise(ptr, len, subType)
            }
        }), decoded.valid == 1 else { return nil }
        let mode: NoiseMode = switch decoded.mode {
        case 0: .off
        case 1: .noiseCancelling
        default: .ambient
        }
        self.init(mode: mode, focusOnVoice: decoded.focus_on_voice == 1, ambientLevel: Int(decoded.clamped_level))
    }
}

/// A complete XM6 report for actions that must reproduce the original settings.
/// Decoded strictly in pure Swift (zero Blood calls) so Quick Listen restoration verification
/// remains completely independent of Blood's noise decoder (A2-S2-07).
package struct XM6Noise: Equatable, Sendable {
    package let mode: NoiseMode
    package let voice: Bool
    package let level: Int
    package let autoAmbient: UInt8
    package let sensitivity: UInt8
    package let rawBody: [UInt8]

    package init?(body: [UInt8]) {
        guard body.count == 9,
              body[0] == 0x67 || body[0] == 0x69,
              body[1] == NoiseControl.subType,
              body[2] == 0x01 else { return nil }
        let on = body[3], ambient = body[4], voiceByte = body[5], rawLevel = body[6]
        // Legitimate XM6 adaptive bytes are autoAmbient in 0...1 (off/on) and sensitivity in 0...2
        // (Standard/High/Low); values outside these ranges (e.g. FF FF) are malformed (A12-S2-01).
        guard on <= 1, ambient <= 1, voiceByte <= 1, rawLevel <= 20,
              on == 1 || ambient == 0,
              body[7] <= 1, body[8] <= 2 else { return nil }
        mode = on == 0 ? .off : (ambient == 1 ? .ambient : .noiseCancelling)
        // Firmware 3.1.5 retains the last Ambient voice bit in Cancel and Off reports.
        // Keep it for exact restoration even when it has no audible effect.
        voice = voiceByte == 1
        level = Int(rawLevel)
        autoAmbient = body[7]
        sensitivity = body[8]
        rawBody = body
    }

    package static func == (lhs: XM6Noise, rhs: XM6Noise) -> Bool {
        lhs.mode == rhs.mode
            && lhs.voice == rhs.voice
            && lhs.level == rhs.level
            && lhs.autoAmbient == rhs.autoAmbient
            && lhs.sensitivity == rhs.sensitivity
    }

    package var reproducible: NoiseControl? {
        guard NoiseControl.levels.contains(level), autoAmbient == 0, sensitivity == 0 else { return nil }
        return NoiseControl(mode: mode, focusOnVoice: mode == .ambient && voice, ambientLevel: level)
    }
}
