/// Decides which commands may ever leave this Mac.
///
/// Three layers, checked in order:
/// 1. the permanent deny list (factory reset, reboot, power off, firmware, JSON dump),
/// 2. the opcode allow list,
/// 3. the exact shape of the command for the connected model's profile: length, sub-type, flags
///    and value ranges. Reads must be listed by the profile byte for byte.
///
/// The deny list is checked first, so a deny-listed opcode stays blocked even if someone
/// later adds it to the allow list by mistake.
public enum OpcodeGate {
    /// Read requests and the setters Muffle needs.
    public static let allowed: Set<UInt8> = [
        0x00, 0x04, 0x12, 0x22, 0x50, 0x56, 0x58, 0x5A,
        0x66, 0x68, 0xE6, 0xE8, 0xF6,
    ]

    /// Never sent, under any circumstances.
    /// F8 system setters (factory reset), 98 reboot, 24 power off, 2D firmware transfer, C4 JSON dump,
    /// and 34, 38, 3E firmware update status, parameters and transfer.
    public static let forbidden: Set<UInt8> = [0xF8, 0x98, 0x24, 0x2D, 0xC4, 0x34, 0x38, 0x3E]

    public static func check(_ opcode: UInt8) throws(WireError) {
        if forbidden.contains(opcode) { throw .forbiddenOpcode(opcode) }
        guard allowed.contains(opcode) else { throw .opcodeNotAllowed(opcode) }
    }

    /// Full check for a command body against one headphone model's profile. The conversation checks
    /// every request with it, and the encoder checks again before building bytes.
    public static func validate(_ body: [UInt8], for profile: DeviceProfile) throws(WireError) {
        guard let opcode = body.first else { throw .emptyCommand }
        try check(opcode)
        guard hasValidShape(body, for: profile) else { throw .malformedCommand(opcode) }
    }

    /// Opcodes that change something. Everything else Muffle sends is a read.
    public static let setters: Set<UInt8> = [0x58, 0x68, 0xE8]

    private static func hasValidShape(_ body: [UInt8], for profile: DeviceProfile) -> Bool {
        let isFlag: (UInt8) -> Bool = { $0 <= 1 }
        switch body[0] {
        case 0x68:
            // Noise control: 68 <sub-type> 01 <on> <ambient> <focusOnVoice> <level 1...20> [00 00 on 0x19]
            guard let subType = profile.noiseSubType else { return false }
            // Each sub-type has its own length. An unknown one is refused rather than guessed.
            let expectedLength: Int
            switch subType {
            case 0x19: expectedLength = 9
            case 0x17: expectedLength = 7
            default: return false
            }
            guard body.count == expectedLength, body[1] == subType, body[2] == 0x01 else { return false }
            let on = body[3], ambient = body[4], voice = body[5]
            guard isFlag(on), isFlag(ambient), isFlag(voice), NoiseControl.levels.contains(Int(body[6])) else { return false }
            if expectedLength == 9, body[7] != 0x00 || body[8] != 0x00 { return false }
            if on == 0 { return ambient == 0 && voice == 0 }  // Off
            if ambient == 0 { return voice == 0 }             // Noise Cancelling: no voice flag
            return true                                       // Ambient Sound
        case 0x58:
            guard let layout = profile.equalizer, body.count >= 4 else { return false }
            // ULT WEAR inserts the current bass mode between preset and count.
            let countIndex: Int
            if layout == .ultSixBand {
                guard body.count >= 5, body[1] == 0x03, body[3] <= 2 else { return false }
                countIndex = 4
            } else {
                guard body[1] == 0x00 else { return false }
                countIndex = 3
            }
            let levels = body.dropFirst(countIndex + 1)
            if levels.isEmpty { return body[countIndex] == 0 && profile.presets.contains(body[2]) }
            return body[2] == Equalizer.manualPreset && Int(body[countIndex]) == layout.bandCount
                && levels.count == layout.bandCount && levels.allSatisfy { $0 <= layout.maxLevel }
        case 0xE8:
            // DSEE: E8 01 <on>
            return profile.hasDSEE && body.count == 3 && body[1] == 0x01 && isFlag(body[2])
        default:
            return profile.allowedReads.contains(body)
        }
    }
}
