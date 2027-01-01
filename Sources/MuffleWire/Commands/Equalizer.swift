import BloodBridge
import BloodMuffle

/// The equalizer describes itself, so band count, steps and presets come from the device.
///
///     50 00 01  -> 51 <?> <bands> <steps> <presetCount> (<code> <nameLength> <name>)...
///     5A 00     -> 5B 00 <count> (<unit> <hzHigh> <hzLow>)...
///     56 00     -> 57 00 <preset> <count> <levels>...
///     58 00 <preset> 00          switch preset
///     58 00 A0 <n> <n levels>    manual curve
///     59 ...                     notification, same layout as 57
///
/// Levels travel as dB + centre. The XM6 has 10 bands and 13 steps (centre 6, -6...+6). The WH-1000XM5
/// and WF-1000XM5 have Clear Bass plus five bands and 21 steps (centre 10, -10...+10).
/// ULT WEAR uses the same six gains with subtype 03 and an extra mode byte before the count.
public enum Equalizer {
    public static let describeQuery: [UInt8] = [0x50, 0x00, 0x01]
    public static let frequencyQuery: [UInt8] = [0x5A, 0x00]
    public static let query: [UInt8] = [0x56, 0x00]
    package static let ultDescribeQuery: [UInt8] = [0x50, 0x03, 0x01]
    package static let ultQuery: [UInt8] = [0x56, 0x03]

    /// The mode is owned by the ULT button. Never substitute a default when editing the EQ. Backed by Blood.
    package static func ultCommand(preset: UInt8, bands: [Int]?, mode: UInt8) -> [UInt8]? {
        var intBands: [Int32] = []
        if let bands {
            guard bands.count == 6, bands.allSatisfy({ (-10...10).contains($0) }) else { return nil }
            intBands = bands.map { Int32($0) }
        }
        return try? BloodWire.encodeWithRetry(initialCapacity: 11) { outPtr, outLen in
            BloodRuntime.withNonNullInt32Input(intBands) { bPtr, bLen in
                muffle_wire_build_eq_ult(preset, bands == nil ? 0 : 1, bPtr, bLen, mode, outPtr, outLen)
            }
        }
    }

    public static let manualPreset: UInt8 = 0xA0

    /// Axis labels for the Clear Bass layout, which has no frequency read.
    public static let clearBassLabels = ["Bass", "400", "1k", "2.5k", "6.3k", "16k"]

    /// Backed by Blood `muffle_wire_build_eq_preset` (A6-S2-08).
    public static func selectPreset(_ code: UInt8) -> [UInt8] {
        (try? BloodWire.encodeWithRetry(initialCapacity: 4) { outPtr, outLen in
            muffle_wire_build_eq_preset(code, outPtr, outLen)
        }) ?? []
    }

    /// Manual curve in dB, clamped to the layout's range. Returns nil unless there is exactly one
    /// value per band, the only count the safety gate lets through. Backed by Blood.
    public static func manualCurve(_ decibels: [Int], layout: DeviceProfile.EqualizerLayout = .tenBand) -> [UInt8]? {
        let layoutCode: UInt8 = switch layout {
        case .tenBand: 1
        case .clearBassSixBand: 2
        case .ultSixBand: 3
        }
        let intBands = decibels.map { Int32(clamping: $0) }
        return try? BloodWire.encodeWithRetry(initialCapacity: 16) { outPtr, outLen in
            BloodRuntime.withNonNullInt32Input(intBands) { bPtr, bLen in
                muffle_wire_build_eq_manual(bPtr, bLen, layoutCode, outPtr, outLen)
            }
        }
    }

    /// Band centre frequencies in Hz from a 5B reply. After the header (5B, type, count) each band is
    /// three bytes, `01 hi lo`, as captured from the XM6 (docs/xm6-capture.md). Backed by Blood (A6-S2-08).
    public static func frequencies(body: [UInt8]) -> [Int]? {
        var out = [Int32](repeating: 0, count: 16)
        guard let first = try? BloodRuntime.call({
            BloodRuntime.withNonNullInput(body) { inPtr, inLen in
                BloodRuntime.withNonNullInt32Output(&out) { outPtr, outLen in
                    muffle_wire_parse_eq_frequencies(inPtr, inLen, outPtr, outLen)
                }
            }
        }) else { return nil }
        if first.status == 0, first.written <= UInt64(out.count) {
            return out.prefix(Int(first.written)).map(Int.init)
        }
        if first.status == 8, first.required > 0, first.required <= 255 {
            var grown = [Int32](repeating: 0, count: Int(first.required))
            guard let second = try? BloodRuntime.call({
                BloodRuntime.withNonNullInput(body) { inPtr, inLen in
                    BloodRuntime.withNonNullInt32Output(&grown) { outPtr, outLen in
                        muffle_wire_parse_eq_frequencies(inPtr, inLen, outPtr, outLen)
                    }
                }
            }), second.status == 0, second.written <= UInt64(grown.count) else { return nil }
            return grown.prefix(Int(second.written)).map(Int.init)
        }
        return nil
    }

    /// Short axis label: "31", "500", "1k", "16k".
    public static func label(hz: Int) -> String {
        guard hz >= 1000 else { return String(hz) }
        return String(hz / 1000) + "k"
    }
}

public struct EqualizerPreset: Hashable, Sendable, Identifiable, Codable {
    public var code: UInt8
    public var name: String
    public var id: UInt8 { code }

    public init(code: UInt8, name: String? = nil) {
        self.code = code
        self.name = (name?.isEmpty == false ? name : nil) ?? Self.knownName(code)
    }

    /// The headphones send no names. 20 and 30...33 match Sound Connect's carousel on a WH-1000XM6
    /// (firmware 3.1.5); 10...17 are the six-band presets on the WH-1000XM5 and WF-1000XM5.
    static func knownName(_ code: UInt8) -> String {
        switch code {
        case 0x00: return "Off"
        case 0x10: return "Bright"
        case 0x11: return "Excited"
        case 0x12: return "Mellow"
        case 0x13: return "Relaxed"
        case 0x14: return "Vocal"
        case 0x15: return "Treble Boost"
        case 0x16: return "Bass Boost"
        case 0x17: return "Speech"
        case 0x30: return "Heavy"
        case 0x31: return "Clear"
        case 0x32: return "Hard"
        case 0x33: return "Soft"
        case 0x20: return "Game"
        case 0xA0: return "Manual"
        case 0xA1: return "Custom 1"
        case 0xA2: return "Custom 2"
        case 0xA3: return "Custom 3"
        default:
            let hex = String(code, radix: 16, uppercase: true)
            return "Preset \(hex.count == 1 ? "0" + hex : hex)"
        }
    }

    /// Presets the user edits themselves.
    public var isCustom: Bool { code >= 0xA0 }
}

public struct EqualizerCapability: Equatable, Sendable, Codable {
    public var bandCount: Int
    public var levelSteps: Int
    public var presets: [EqualizerPreset]

    /// Levels on the wire run 0...(steps - 1); the centre is flat.
    public var center: Int { (levelSteps - 1) / 2 }

    public init(bandCount: Int, levelSteps: Int, presets: [EqualizerPreset]) {
        self.bandCount = bandCount
        self.levelSteps = levelSteps
        self.presets = presets
    }

    package typealias BloodCapabilityParser = @Sendable (
        UnsafePointer<UInt8>, Int, UInt8, UnsafeMutablePointer<Int32>, Int
    ) throws -> muffle_core_wire_EqCapabilityHeader

    package static let bloodParseCapability: BloodCapabilityParser = { inPtr, inLen, layoutCode, outPtr, outLen in
        try BloodRuntime.call {
            muffle_wire_parse_eq_capability(inPtr, inLen, layoutCode, outPtr, outLen)
        }
    }

    /// Decodes a `0x51` EQ capability table via Blood `muffle_wire_parse_eq_capability` (A7-S2-09).
    public init?(body: [UInt8], layout: DeviceProfile.EqualizerLayout? = nil) {
        self.init(body: body, layout: layout, bloodParser: EqualizerCapability.bloodParseCapability)
    }

    /// Internal initializer with injectable Blood capability parser for ABI metadata bounds tests (A8-S2-05).
    package init?(
        body: [UInt8],
        layout: DeviceProfile.EqualizerLayout? = nil,
        bloodParser: BloodCapabilityParser
    ) {
        let layoutCode: UInt8 = switch layout {
        case nil: 0
        case .tenBand: 1
        case .clearBassSixBand: 2
        case .ultSixBand: 3
        }
        var triples = [Int32](repeating: 0, count: 48)
        guard let first = try? BloodRuntime.withNonNullInput(body, { inPtr, inLen in
            try BloodRuntime.withNonNullInt32Output(&triples) { outPtr, outLen in
                precondition(UnsafeRawPointer(inPtr) != UnsafeRawPointer(outPtr))
                return try bloodParser(inPtr, inLen, layoutCode, outPtr, outLen)
            }
        }) else { return nil }

        let header: muffle_core_wire_EqCapabilityHeader
        if first.status == 0 {
            header = first
        } else if first.status == 8, first.entries_required > 0, first.entries_required <= 768,
                  let needed = Int(exactly: first.entries_required) {
            triples = [Int32](repeating: 0, count: needed)
            guard let second = try? BloodRuntime.withNonNullInput(body, { inPtr, inLen in
                try BloodRuntime.withNonNullInt32Output(&triples) { outPtr, outLen in
                    precondition(UnsafeRawPointer(inPtr) != UnsafeRawPointer(outPtr))
                    return try bloodParser(inPtr, inLen, layoutCode, outPtr, outLen)
                }
            }), second.status == 0 else { return nil }
            header = second
        } else {
            return nil
        }

        // Validate unsigned metadata bounds BEFORE any `Int` conversion (A8-S2-05).
        let count = Int(header.preset_count)
        let expectedEntries = UInt64(count) * 3
        guard count > 0,
              header.entries_written == expectedEntries,
              let writtenInt = Int(exactly: header.entries_written),
              writtenInt <= triples.count else {
            return nil
        }
        var presets: [EqualizerPreset] = []
        presets.reserveCapacity(count)
        for i in 0..<count {
            let rawCode = triples[i * 3]
            let nameOffset = Int(triples[i * 3 + 1])
            let nameLength = Int(triples[i * 3 + 2])
            guard rawCode >= 0, rawCode <= 255,
                  nameOffset >= 0, nameLength >= 0,
                  nameOffset + nameLength <= body.count else {
                return nil
            }
            let name = String(decoding: body[nameOffset..<(nameOffset + nameLength)], as: UTF8.self)
            presets.append(EqualizerPreset(code: UInt8(rawCode), name: name))
        }
        self.init(bandCount: Int(header.band_count), levelSteps: Int(header.level_steps), presets: presets)
    }

    /// Independent pure-Swift structural `0x51` parser used strictly inside `verifiedLive` as
    /// defense-in-depth cross-verification against Blood (A3-S2-02, A5-S2-09).
    private static func independentParseCapability(
        body: [UInt8],
        layout: DeviceProfile.EqualizerLayout
    ) -> EqualizerCapability? {
        guard body.count >= 5, body[0] == 0x51 else { return nil }
        let ult = layout == .ultSixBand
        if ult {
            guard body.count >= 6, body[1...4].elementsEqual([0x03, 6, 21, 10]) else { return nil }
        } else if body[1] == 0x03 { return nil }
        let bands = Int(body[2]), steps = Int(body[3]), presetCount = Int(body[ult ? 5 : 4])
        guard bands > 0, steps >= 3, steps % 2 == 1 else { return nil }
        var presets: [EqualizerPreset] = []
        var seenCodes: Set<UInt8> = []
        var offset = ult ? 6 : 5
        for _ in 0..<presetCount {
            guard offset + 1 < body.count else { return nil }
            let code = body[offset], nameLength = Int(body[offset + 1])
            if ult, !DeviceProfile.ultWear.presets.contains(code) { return nil }
            guard seenCodes.insert(code).inserted else { return nil }
            guard offset + 2 + nameLength <= body.count else { return nil }
            let name = String(decoding: body[(offset + 2)..<(offset + 2 + nameLength)], as: UTF8.self)
            presets.append(EqualizerPreset(code: code, name: name))
            offset += 2 + nameLength
        }
        guard offset == body.count, !presets.isEmpty else { return nil }
        return EqualizerCapability(bandCount: bands, levelSteps: steps, presets: presets)
    }

    /// Injectable Blood live-EQ capability validator signature for fault-injection tests (A5-S2-09).
    package typealias BloodCapabilityValidator = ([UInt8], muffle_core_wire_ProfileSpec) throws -> UInt8

    package static func bloodValidateCapability(
        _ body: [UInt8],
        _ spec: muffle_core_wire_ProfileSpec
    ) throws -> UInt8 {
        var mutableSpec = spec
        return try BloodRuntime.call {
            BloodRuntime.withNonNullInput(body) { ptr, len in
                muffle_wire_validate_eq_capability(ptr, len, &mutableSpec)
            }
        }
    }

    /// Strict profile-specific live `0x51` capability validation used to grant or revoke EQ write
    /// authority in `SessionEngine` (A3-S2-02, A5-S2-09, A7-S2-09). Requires Blood's
    /// `muffle_wire_validate_eq_capability`, Blood's `muffle_wire_parse_eq_capability`, AND
    /// Swift's independent pure-Swift parser to agree identically.
    package static func verifiedLive(
        body: [UInt8],
        profile: DeviceProfile,
        bloodValidator: BloodCapabilityValidator = EqualizerCapability.bloodValidateCapability
    ) -> EqualizerCapability? {
        guard let layout = profile.equalizer else { return nil }
        // 1. Blood live capability validator + Blood capability decoder (must succeed with zero traps).
        guard (try? bloodValidator(body, BloodWire.profileSpec(for: profile))) == 1,
              let bloodDecoded = EqualizerCapability(body: body, layout: layout) else {
            return nil
        }
        // 2. Independent pure-Swift verification.
        guard let capability = independentParseCapability(body: body, layout: layout),
              capability == bloodDecoded,
              capability.bandCount == layout.bandCount,
              capability.levelSteps == Int(layout.maxLevel) + 1,
              !capability.presets.isEmpty else {
            return nil
        }
        switch layout {
        case .tenBand:
            // Matches HeadsetAction.swift:47 exact XM6 0x51 wire shape: subtype 0x04, unnamed presets, no trailing bytes.
            guard body[1] == 0x04,
                  body.count == 5 + capability.presets.count * 2,
                  stride(from: 6, to: body.count, by: 2).allSatisfy({ body[$0] == 0 }) else {
                return nil
            }
        case .clearBassSixBand:
            // Sony EQ_EBB_INQUIRED_TYPE for 6-band Clear Bass models (0x00, 0x01, 0x02).
            guard body[1] <= 0x02 else { return nil }
        case .ultSixBand:
            guard body[1] == 0x03 else { return nil }
        }
        guard capability.presets.allSatisfy({ profile.presets.contains($0.code) }) else {
            return nil
        }
        return capability
    }
}

public struct EqualizerSetting: Equatable, Sendable {
    public var preset: UInt8
    /// Gain per band in dB.
    public var bands: [Int]
    public private(set) var ultMode: UInt8?

    public init(preset: UInt8, bands: [Int]) {
        self.preset = preset
        self.bands = bands
    }

    /// Reads a reply (57) or notification (59). Backed by Blood.
    public init?(body: [UInt8], center: Int = 6, layout: DeviceProfile.EqualizerLayout? = nil) {
        guard (1...127).contains(center) else { return nil }
        let layoutCode: UInt8 = switch layout {
        case nil: 0
        case .tenBand: 1
        case .clearBassSixBand: 2
        case .ultSixBand: 3
        }
        guard let decoded = try? BloodRuntime.call({
            BloodRuntime.withNonNullInput(body) { ptr, len in
                muffle_wire_parse_eq_setting(ptr, len, Int32(center), layoutCode)
            }
        }), decoded.valid == 1 else { return nil }
        let all = [decoded.b0, decoded.b1, decoded.b2, decoded.b3, decoded.b4,
                   decoded.b5, decoded.b6, decoded.b7, decoded.b8, decoded.b9]
        let count = Int(decoded.band_count)
        guard count <= all.count else { return nil }
        self.init(preset: decoded.preset, bands: all.prefix(count).map(Int.init))
        if decoded.has_ult_mode == 1 { ultMode = decoded.ult_mode }
    }
}
