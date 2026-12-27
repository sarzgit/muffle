/// Everything Muffle knows about the headphones, built up from replies and notifications.
/// A field is nil until the headphones have reported it.
public struct HeadsetState: Equatable, Sendable {
    /// What the headphones call themselves (`04 01`).
    public var model: String?
    public var battery: Battery?
    /// Earbuds only.
    public var earbuds: EarbudBattery?
    public var codec: Codec?
    public var firmware: String?
    public var noise: NoiseControl?
    /// The display rounds zero up to one. Keep the exact ULT level for write confirmation.
    package private(set) var ultAmbientLevel: UInt8?
    public var equalizerCapability: EqualizerCapability?
    public var bandFrequencies: [Int]?
    public var equalizer: EqualizerSetting?
    public var dsee: Bool?
    public var speakToChat: Bool?

    public init() {}

    /// Folds one packet in. Returns true when something changed.
    @discardableResult
    public mutating func apply(_ packet: Packet, profile: DeviceProfile) -> Bool {
        let before = self
        let body = packet.body
        // Table 1 only: table 2 frames reuse these opcodes for other things.
        guard packet.kind == .command, let opcode = body.first else { return false }

        // Unrelated EQ subtypes cannot replace (or clear) the live ULT capability and mode.
        if profile.equalizer == .ultSixBand, opcode == 0x51 || opcode == 0x57 || opcode == 0x59,
           let type = body.dropFirst().first, type != 0x03 { return false }

        switch opcode {
        case 0x05:
            if let version = Firmware.version(body: body) { firmware = version }
            if let name = ModelName.parse(body: body) { model = name }
        case 0x13, 0x15: if let value = Codec(body: body) { codec = value }
        case 0x23, 0x25:
            switch profile.battery {
            case .single:
                guard (profile != .wh1000xm6 && profile != .ultWear) || body.count == 4 else { return false }
                if let value = Battery(body: body) { battery = value }
            case .earbuds(let pair, let caseType):
                var value = earbuds ?? EarbudBattery()
                if value.apply(body: body, pair: pair, caseType: caseType) { earbuds = value }
            case nil: break
            }
        case 0x51:
            if let layout = profile.equalizer {
                let value = EqualizerCapability(body: body, layout: layout)
                if value != nil || layout == .ultSixBand { equalizerCapability = value }
            }
        case 0x57, 0x59:
            guard let layout = profile.equalizer else { return false }
            let center = equalizerCapability?.center ?? Int(layout.maxLevel) / 2
            let value = EqualizerSetting(body: body, center: center, layout: layout)
            if value != nil || layout == .ultSixBand { equalizer = value }
        case 0x5B:
            if profile.equalizer == .tenBand, let value = Equalizer.frequencies(body: body) { bandFrequencies = value }
        case 0x67, 0x69:
            guard let subType = profile.noiseSubType else { return false }
            if profile == .ultWear {
                if let type = body.dropFirst().first, type != subType { return false }
                noise = body.count == 7 ? NoiseControl(body: body, subType: subType) : nil
                ultAmbientLevel = noise?.mode == .ambient ? body[6] : nil
            } else if let value = NoiseControl(body: body, subType: subType) {
                noise = value
            }
        case 0xE7, 0xE9: if profile.hasDSEE, let value = DSEE.isEnabled(body: body) { dsee = value }
        case 0xF7, 0xF9: if profile.hasSpeakToChat, let value = SpeakToChat.isEnabled(body: body) { speakToChat = value }
        default: break
        }
        return self != before
    }
}
