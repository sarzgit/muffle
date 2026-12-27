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

    /// The mode is owned by the ULT button. Never substitute a default when editing the EQ.
    package static func ultCommand(preset: UInt8, bands: [Int]?, mode: UInt8) -> [UInt8]? {
        guard mode <= 2, DeviceProfile.ultWear.presets.contains(preset) else { return nil }
        let header: [UInt8] = [0x58, 0x03, preset, mode]
        guard let bands else { return header + [0] }
        guard preset == manualPreset, bands.count == 6, bands.allSatisfy({ (-10...10).contains($0) }) else { return nil }
        return header + [6] + bands.map { UInt8($0 + 10) }
    }

    public static let manualPreset: UInt8 = 0xA0

    /// Axis labels for the Clear Bass layout, which has no frequency read.
    public static let clearBassLabels = ["Bass", "400", "1k", "2.5k", "6.3k", "16k"]

    public static func selectPreset(_ code: UInt8) -> [UInt8] {
        [0x58, 0x00, code, 0x00]
    }

    /// Manual curve in dB, clamped to the layout's range. Returns nil unless there is exactly one
    /// value per band, the only count the safety gate lets through.
    public static func manualCurve(_ decibels: [Int], layout: DeviceProfile.EqualizerLayout = .tenBand) -> [UInt8]? {
        guard layout != .ultSixBand, decibels.count == layout.bandCount else { return nil }
        let center = Int(layout.maxLevel) / 2
        let levels = decibels.map { UInt8(min(max($0, -center), center) + center) }
        return [0x58, 0x00, manualPreset, UInt8(layout.bandCount)] + levels
    }

    /// Band centre frequencies in Hz from a 5B reply. After the header (5B, type, count) each band is
    /// three bytes, `01 hi lo`, as captured from the XM6 (docs/xm6-capture.md).
    public static func frequencies(body: [UInt8]) -> [Int]? {
        guard body.first == 0x5B, body.count >= 3 else { return nil }
        let triples = Array(body.dropFirst(3))
        let count = Int(body[2])
        guard triples.count >= count * 3 else { return nil }
        var hertz: [Int] = []
        hertz.reserveCapacity(count)
        for start in stride(from: 0, to: count * 3, by: 3) {
            let high = UInt16(triples[start + 1]), low = UInt16(triples[start + 2])
            hertz.append(Int(high &<< 8 | low))
        }
        return hertz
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

    public init?(body: [UInt8], layout: DeviceProfile.EqualizerLayout? = nil) {
        guard body.count >= 5, body[0] == 0x51 else { return nil }
        // ULT adds an extra step field before the preset count.
        let ult = layout == .ultSixBand
        if ult {
            guard body.count >= 6, body[1...4].elementsEqual([0x03, 6, 21, 10]) else { return nil }
        } else if body[1] == 0x03 { return nil }
        let bands = Int(body[2]), steps = Int(body[3]), presetCount = Int(body[ult ? 5 : 4])
        guard bands > 0, steps >= 3, steps % 2 == 1 else { return nil }
        var presets: [EqualizerPreset] = []
        var offset = ult ? 6 : 5
        for _ in 0..<presetCount {
            guard offset + 1 < body.count else { return nil }
            let code = body[offset], nameLength = Int(body[offset + 1])
            if ult, !DeviceProfile.ultWear.presets.contains(code) || presets.contains(where: { $0.code == code }) {
                return nil
            }
            guard offset + 2 + nameLength <= body.count else { return nil }
            let name = String(decoding: body[(offset + 2)..<(offset + 2 + nameLength)], as: UTF8.self)
            presets.append(EqualizerPreset(code: code, name: name))
            offset += 2 + nameLength
        }
        if ult, offset != body.count || presets.isEmpty { return nil }
        self.init(bandCount: bands, levelSteps: steps, presets: presets)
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

    /// Reads a reply (57) or notification (59).
    public init?(body: [UInt8], center: Int = 6, layout: DeviceProfile.EqualizerLayout? = nil) {
        guard body.count >= 4, body[0] == 0x57 || body[0] == 0x59 else { return nil }
        let ult = layout == .ultSixBand
        if ult {
            guard body.count == 11, body[1] == 0x03, DeviceProfile.ultWear.presets.contains(body[2]),
                  body[3] <= 2, body[4] == 6, center == 10 else { return nil }
        } else if body[1] != 0x00 { return nil }
        let start = ult ? 5 : 4
        let count = Int(body[start - 1])
        guard body.count >= start + count else { return nil }
        let raw = body[start..<(start + count)]
        guard raw.allSatisfy({ Int($0) <= center * 2 }) else { return nil }
        self.init(preset: body[2], bands: raw.map { Int($0) - center })
        if ult { ultMode = body[3] }
    }
}
