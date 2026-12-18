/// Noise control. The XM6 uses sub-type 0x19 (0x15 and 0x17 don't work on it); the WH-1000XM5 and
/// WF-1000XM5 use 0x17. The first seven bytes are the same; 0x19 adds two trailing adaptive fields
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

    public func command(subType: UInt8) -> [UInt8] {
        let level = UInt8(min(max(ambientLevel, Self.levels.lowerBound), Self.levels.upperBound))
        let base: [UInt8]
        switch mode {
        case .off: base = [0x68, subType, 0x01, 0, 0, 0, level]
        case .noiseCancelling: base = [0x68, subType, 0x01, 1, 0, 0, level]
        case .ambient: base = [0x68, subType, 0x01, 1, 1, focusOnVoice ? 1 : 0, level]
        }
        // Sub-type 0x19 (XM6) carries two trailing adaptive bytes: Auto Ambient Sound (00 = off)
        // and noise-adaptive sensitivity (00 = standard).
        return subType == Self.subType ? base + [0x00, 0x00] : base
    }

    /// Reads a reply (67) or notification (69). Returns nil for anything else or out-of-range values.
    public init?(body: [UInt8], subType: UInt8 = subType) {
        guard body.count >= 7, body[0] == 0x67 || body[0] == 0x69, body[1] == subType, body[2] == 0x01 else {
            return nil
        }
        let on = body[3], ambient = body[4], voice = body[5], level = Int(body[6])
        guard on <= 1, ambient <= 1, voice <= 1, (0...Self.levels.upperBound).contains(level) else { return nil }
        let mode: NoiseMode = on == 0 ? .off : (ambient == 1 ? .ambient : .noiseCancelling)
        self.init(mode: mode, focusOnVoice: voice == 1, ambientLevel: level)
    }
}

/// A complete XM6 report for actions that must reproduce the original settings.
/// The panel's NoiseControl alone loses zero and the two adaptive fields.
package struct XM6Noise: Equatable, Sendable {
    package let mode: NoiseMode
    package let voice: Bool
    package let level: Int
    package let autoAmbient: UInt8
    package let sensitivity: UInt8

    package init?(body: [UInt8]) {
        guard body.count == 9, let decoded = NoiseControl(body: body),
              body[3] == 1 || body[4] == 0 else { return nil }
        mode = decoded.mode
        // Firmware 3.1.5 retains the last Ambient voice bit in Cancel and Off reports.
        // Validate the flag above, but it only affects the active sound in Ambient.
        voice = decoded.mode == .ambient && decoded.focusOnVoice
        level = Int(body[6])
        autoAmbient = body[7]
        sensitivity = body[8]
    }

    package var reproducible: NoiseControl? {
        guard NoiseControl.levels.contains(level), autoAmbient == 0, sensitivity == 0 else { return nil }
        return NoiseControl(mode: mode, focusOnVoice: voice, ambientLevel: level)
    }
}
