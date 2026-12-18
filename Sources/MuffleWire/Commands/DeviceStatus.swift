// Read-only status. Opcodes confirmed against a WH-1000XM6 on firmware 3.1.5 (see docs/xm6-capture.md).

/// 00 00 -> 01 00 <protocol info>. Sent first on every new channel.
///
/// The newer protocol (v2) answers with exactly eight bytes: `01 00 <4-byte revision> <table 1> <table 2>`,
/// where a table byte of 00 means enabled. The XM6 answers `01 00 03 00 30 32 00 00`. The older protocol
/// answers with four bytes, so the length alone tells them apart.
public enum Handshake {
    public static let query: [UInt8] = [0x00, 0x00]

    /// True only for a v2 reply with table 1 (the one Muffle uses) enabled.
    public static func isV2Reply(_ body: [UInt8]) -> Bool {
        body.count == 8 && body[0] == 0x01 && body[1] == 0x00 && body[6] == 0x00
    }
}

/// 04 01 -> 05 01 <length> <ASCII model>, e.g. "WH-1000XM6".
public enum ModelName {
    public static let query: [UInt8] = [0x04, 0x01]

    /// The model string, only when the length byte matches the reply exactly.
    public static func parse(body: [UInt8]) -> String? {
        guard body.count >= 3, body[0] == 0x05, body[1] == 0x01 else { return nil }
        let length = Int(body[2])
        guard length > 0, body.count == 3 + length else { return nil }
        let bytes = body[3...]
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// 22 00 -> 23 00 <percent> <charging>
public struct Battery: Equatable, Sendable {
    public var percent: Int
    public var charging: Bool

    public init(percent: Int, charging: Bool) {
        self.percent = percent
        self.charging = charging
    }

    public static let query: [UInt8] = [0x22, 0x00]

    /// Reads the reply (23) or a notification (25).
    public init?(body: [UInt8]) {
        guard body.count >= 4, body[0] == 0x23 || body[0] == 0x25, body[1] == 0x00, body[2] <= 100, body[3] <= 1 else { return nil }
        self.init(percent: Int(body[2]), charging: body[3] == 1)
    }

    /// One bud or the case: `<percent> <charging>` at `offset`. Charging 01 means charging.
    static func at(_ body: [UInt8], _ offset: Int) -> Battery? {
        guard body.count >= offset + 2, body[offset] <= 100 else { return nil }
        return Battery(percent: Int(body[offset]), charging: body[offset + 1] == 1)
    }
}

/// Earbuds report each bud and the case separately.
///
///     22 <pair> -> 23 <pair> <left %> <left charging> <right %> <right charging> [thresholds]
///     22 <case> -> 23 <case> <case %> <case charging> [threshold]
///
/// The sub-types differ by model (WF-1000XM5: 09 and 0A, with threshold bytes after the values).
/// A bud that's docked or out of range can report 0%.
public struct EarbudBattery: Equatable, Sendable {
    public var left: Battery?
    public var right: Battery?
    public var chargingCase: Battery?

    public init(left: Battery? = nil, right: Battery? = nil, chargingCase: Battery? = nil) {
        self.left = left
        self.right = right
        self.chargingCase = chargingCase
    }

    /// Folds a reply or notification in. Returns false when the body isn't one of these sub-types.
    public mutating func apply(body: [UInt8], pair: UInt8, caseType: UInt8) -> Bool {
        guard body.count >= 2, body[0] == 0x23 || body[0] == 0x25 else { return false }
        if body[1] == pair, let left = Battery.at(body, 2), let right = Battery.at(body, 4) {
            self.left = left
            self.right = right
            return true
        }
        if body[1] == caseType, let value = Battery.at(body, 2) {
            chargingCase = value
            return true
        }
        return false
    }
}

/// 12 02 -> 13 02 <codec>. (12 00 returns a JSON blob instead; Muffle never asks for it.)
public enum Codec: Equatable, Sendable {
    case sbc, aac, ldac, aptX, aptXHD, lc3
    case other(UInt8)

    public static let query: [UInt8] = [0x12, 0x02]

    public init(code: UInt8) {
        switch code {
        case 0x01: self = .sbc
        case 0x02: self = .aac
        case 0x10: self = .ldac
        case 0x20: self = .aptX
        case 0x21: self = .aptXHD
        case 0x30: self = .lc3
        default: self = .other(code)
        }
    }

    /// Reads the reply (13) or a notification (15).
    public init?(body: [UInt8]) {
        guard body.count >= 3, body[0] == 0x13 || body[0] == 0x15, body[1] == 0x02 else { return nil }
        self.init(code: body[2])
    }

    public var name: String {
        switch self {
        case .sbc: return "SBC"
        case .aac: return "AAC"
        case .ldac: return "LDAC"
        case .aptX: return "aptX"
        case .aptXHD: return "aptX HD"
        case .lc3: return "LC3"
        case .other(let code): return "Codec \(code)"
        }
    }
}

/// 04 02 -> 05 02 <length> <ASCII version>
public enum Firmware {
    public static let query: [UInt8] = [0x04, 0x02]

    public static func version(body: [UInt8]) -> String? {
        guard body.count >= 3, body[0] == 0x05, body[1] == 0x02 else { return nil }
        let length = Int(body[2])
        guard body.count >= 3 + length, length > 0 else { return nil }
        return String(decoding: body[3..<(3 + length)], as: UTF8.self)
    }
}

/// F6 0C -> F7 0C <state> <preview>; notification F9 0C. State 00 is on, 01 is off.
/// Read-only: the matching setter (F8) shares its opcode with factory reset.
///
/// `F6 05` also answers on the XM6 but is the voice-assistant wake word, not Speak-to-Chat.
/// The XM6 here answered `F7 0C 01 01` with Speak-to-Chat off, matching an independent XM6 capture.
public enum SpeakToChat {
    static let type: UInt8 = 0x0C
    public static let query: [UInt8] = [0xF6, type]

    public static func isEnabled(body: [UInt8]) -> Bool? {
        guard body.count >= 3, body[0] == 0xF7 || body[0] == 0xF9, body[1] == type, body[2] <= 1 else { return nil }
        return body[2] == 0
    }
}

/// DSEE Extreme upscaling. E6 01 -> E7 01 <on>; set with E8 01 <on>; notification E9 01 <on>.
public enum DSEE {
    public static let query: [UInt8] = [0xE6, 0x01]

    public static func command(enabled: Bool) -> [UInt8] {
        [0xE8, 0x01, enabled ? 1 : 0]
    }

    public static func isEnabled(body: [UInt8]) -> Bool? {
        guard body.count >= 3, body[0] == 0xE7 || body[0] == 0xE9, body[1] == 0x01, body[2] <= 1 else { return nil }
        return body[2] == 1
    }
}
