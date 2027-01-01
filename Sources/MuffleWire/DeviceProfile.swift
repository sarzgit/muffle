import BloodBridge
import BloodMuffle

/// What Muffle may say to one headphone model, and how to read its replies.
///
/// Every command the gate lets through comes from a profile: the exact reads it lists, plus setters
/// whose shape matches the profile's noise, EQ and DSEE layouts. Before the model is known, the
/// `discovery` profile allows only the hello, model and firmware reads.
///
/// See docs/models.md for hardware reports and protocol sources for each profile.
public struct DeviceProfile: Equatable, Sendable, Identifiable {
    public enum Status: Equatable, Sendable {
        /// Tested with Muffle on real headphones.
        case verified
        /// Built from public protocol notes; not yet tested with Muffle.
        case untested
        /// Only identifies the headphones. Nothing else is read or set.
        case identifyOnly
    }

    public enum EqualizerLayout: Equatable, Sendable {
        /// 10 bands from 31 Hz to 16 kHz, 13 steps (-6...+6 dB). Band centres come from `5A 00`.
        case tenBand
        /// Clear Bass then 400 Hz, 1k, 2.5k, 6.3k and 16 kHz, 21 steps (-10...+10).
        case clearBassSixBand
        /// Clear Bass and five bands, with the physical ULT button's mode in each setting.
        case ultSixBand

        public var hasClearBass: Bool { self != .tenBand }

        public var bandCount: Int { self == .tenBand ? 10 : 6 }
        /// Highest level on the wire; the centre (flat) is half of it.
        public var maxLevel: UInt8 { self == .tenBand ? 12 : 20 }
    }

    public enum BatteryLayout: Equatable, Sendable {
        /// `22 00`: one percentage.
        case single
        /// Earbuds: a left/right read and a case read, with these sub-types.
        case earbuds(pair: UInt8, case: UInt8)
    }

    /// The model string the headphones report (`04 01`), e.g. "WH-1000XM6".
    public let id: String
    /// Other strings this model may report.
    public let aliases: [String]
    public let status: Status
    /// Noise control sub-type: 19 (XM6, with adaptive fields) or 17. Nil when not supported.
    public let noiseSubType: UInt8?
    public let equalizer: EqualizerLayout?
    /// Preset codes the gate lets through. The panel shows the ones the headphones list.
    public let presets: Set<UInt8>
    public let battery: BatteryLayout?
    public let hasCodec: Bool
    public let hasDSEE: Bool
    public let hasSpeakToChat: Bool

    /// Injectable Blood refresh-read planner signature for fault-injection testing (A5-S2-02, N5-S2-01).
    package typealias RefreshReadsBloodPlanner = (muffle_core_wire_ProfileSpec) throws -> [UInt8]

    package static func bloodPlanRefreshReads(_ spec: muffle_core_wire_ProfileSpec) throws -> [UInt8] {
        var mutableSpec = spec
        return try BloodWire.encodeWithRetry(initialCapacity: 64) { outPtr, outLen in
            muffle_wire_plan_refresh_reads(&mutableSpec, outPtr, outLen)
        }
    }

    /// Independent pure-Swift refresh read schedule derived directly from this profile's stored
    /// properties (ZERO Blood calls), used both to cross-check Blood's planner and to populate
    /// `allowedReads` without ever risking Blood-trap poisoning of static caches (A5-S2-02, N5-S2-01).
    private var pureExpectedRefreshReads: [Request] {
        var reads: [Request] = [.read(Firmware.query)]
        switch battery {
        case .single: reads.append(.read(Battery.query))
        case .earbuds(let pair, let caseType):
            reads.append(.read([0x22, pair]))
            reads.append(.read([0x22, caseType]))
        case nil: break
        }
        if hasCodec { reads.append(.read(Codec.query)) }
        if let noiseSubType { reads.append(.read([0x66, noiseSubType])) }
        switch equalizer {
        case .ultSixBand:
            reads.append(.read(Equalizer.ultDescribeQuery))
            reads.append(.read(Equalizer.ultQuery))
        case .tenBand:
            reads.append(.read(Equalizer.describeQuery, matchSubType: false))
            reads.append(.read(Equalizer.frequencyQuery))
            reads.append(.read(Equalizer.query))
        case .clearBassSixBand:
            reads.append(.read(Equalizer.describeQuery, matchSubType: false))
            reads.append(.read(Equalizer.query))
        case nil: break
        }
        if hasDSEE { reads.append(.read(DSEE.query)) }
        if hasSpeakToChat { reads.append(.read(SpeakToChat.query)) }
        return reads
    }

    /// Plans refresh reads via Blood `muffle_wire_plan_refresh_reads` and strictly validates the
    /// complete decoded plan (exact count, exact order, exact bodies, exact `matchSubType`, zero
    /// trailing bytes, and zero setter/forbidden opcodes before constructing `Request.read`).
    /// Fails closed by throwing `WireError` on any trap, truncation, or discrepancy (A5-S2-02, N5-S2-01).
    public func verifiedRefreshReads() throws(WireError) -> [Request] {
        try verifiedRefreshReads(bloodPlanner: Self.bloodPlanRefreshReads)
    }

    package func verifiedRefreshReads(bloodPlanner: RefreshReadsBloodPlanner) throws(WireError) -> [Request] {
        let expected = pureExpectedRefreshReads
        let planned: [UInt8]
        do {
            planned = try bloodPlanner(BloodWire.profileSpec(for: self))
        } catch let wireError as WireError {
            throw wireError
        } catch {
            throw .malformedCommand(0)
        }
        guard !planned.isEmpty else { throw .malformedCommand(0) }
        let count = Int(planned[0])
        guard count == expected.count else { throw .malformedCommand(0) }
        var pos = 1
        var reads: [Request] = []
        reads.reserveCapacity(count)
        for index in 0..<count {
            guard pos + 2 <= planned.count else { throw .malformedCommand(0) }
            let len = Int(planned[pos])
            let matchFlag = planned[pos + 1]
            pos += 2
            guard matchFlag <= 1, len > 0, pos + len <= planned.count else {
                throw .malformedCommand(0)
            }
            let body = Array(planned[pos..<(pos + len)])
            pos += len
            let op = body[0]
            if OpcodeGate.forbidden.contains(op) { throw .forbiddenOpcode(op) }
            if OpcodeGate.setters.contains(op) { throw .malformedCommand(op) }
            guard OpcodeGate.allowed.contains(op) else { throw .opcodeNotAllowed(op) }
            let request = Request.read(body, matchSubType: matchFlag != 0)
            guard request == expected[index] else {
                throw .malformedCommand(op)
            }
            reads.append(request)
        }
        guard pos == planned.count else { throw .malformedCommand(0) }
        return reads
    }

    /// The reads Muffle makes after identifying the model, in order. Backed by Blood
    /// `muffle_wire_plan_refresh_reads` and fail-closed verified against pure Swift rules.
    public var refreshReads: [Request] {
        (try? verifiedRefreshReads()) ?? []
    }

    /// Every read body this profile allows: identification plus its pure-Swift refresh reads.
    // Cache only exact, immutable built-in profiles. Nonstandard profiles
    // (including fixtures with a reused ID) retain their own rules.
    public var allowedReads: Set<[UInt8]> {
        if self == .discovery { return Self.identifyReads }
        if let entry = Self.readSets[id], entry.profile == self { return entry.reads }
        return makeReadSet()
    }

    private static let readSets = Dictionary(uniqueKeysWithValues:
        known.map { ($0.id, (profile: $0, reads: $0.makeReadSet())) })

    private func makeReadSet() -> Set<[UInt8]> {
        var reads = Self.identifyReads
        for request in pureExpectedRefreshReads { reads.insert(request.body) }
        return reads
    }

    /// What every new channel sends first, before any profile is chosen: hello, then model.
    public static let identifySequence: [[UInt8]] = [Handshake.query, ModelName.query]

    /// Hello, model and firmware: the only reads allowed before the model is known.
    public static let identifyReads: Set<[UInt8]> = [Handshake.query, ModelName.query, Firmware.query]

    /// The whole reported string must equal the model or an alias (ignoring case and surrounding
    /// spaces). A longer string such as "WH-1000XM50" is a different model and gets no profile.
    public func matches(model: String) -> Bool {
        let reported = String(model.uppercased().drop(while: { $0 == " " }).reversed().drop(while: { $0 == " " }).reversed())
        return ([id] + aliases).contains { $0.uppercased() == reported }
    }

    // MARK: - Profiles

    /// Before identification: hello, model and firmware only.
    public static let discovery = DeviceProfile(
        id: "Unknown", aliases: [], status: .identifyOnly, noiseSubType: nil, equalizer: nil, presets: [],
        battery: nil, hasCodec: false, hasDSEE: false, hasSpeakToChat: false)

    /// Tested with Muffle: firmware 3.1.5 (docs/xm6-capture.md).
    public static let wh1000xm6 = DeviceProfile(
        id: "WH-1000XM6", aliases: [], status: .verified, noiseSubType: 0x19, equalizer: .tenBand,
        presets: [0x00, 0x20, 0x30, 0x31, 0x32, 0x33, 0xA0, 0xA1, 0xA2],
        battery: .single, hasCodec: true, hasDSEE: true, hasSpeakToChat: true)

    /// Presets on the six-band models: Off, Bright, Excited, Mellow, Relaxed, Vocal, Treble Boost,
    /// Bass Boost, Speech, Manual and two custom slots.
    static let sixBandPresets: Set<UInt8> = [0x00, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0xA0, 0xA1, 0xA2]

    public static let wh1000xm5 = DeviceProfile(
        id: "WH-1000XM5", aliases: [], status: .untested, noiseSubType: 0x17, equalizer: .clearBassSixBand,
        presets: sixBandPresets, battery: .single, hasCodec: true, hasDSEE: true, hasSpeakToChat: true)

    public static let wf1000xm5 = DeviceProfile(
        id: "WF-1000XM5", aliases: [], status: .untested, noiseSubType: 0x17, equalizer: .clearBassSixBand,
        presets: sixBandPresets, battery: .earbuds(pair: 0x09, case: 0x0A),
        hasCodec: true, hasDSEE: true, hasSpeakToChat: true)

    /// An owner confirmed ULT WEAR with Muffle 0.2.2. See docs/models.md for the captured layouts.
    public static let ultWear = DeviceProfile(
        id: "ULT WEAR", aliases: ["WH-ULT900N"], status: .verified, noiseSubType: 0x17, equalizer: .ultSixBand,
        presets: sixBandPresets, battery: .single, hasCodec: true, hasDSEE: false, hasSpeakToChat: false)

    /// Profiles Muffle can control. (LinkBuds S needs extra set-up reads before it answers feature
    /// requests, so it stays identify-only until someone can test that.)
    public static let known: [DeviceProfile] = [.wh1000xm6, .wh1000xm5, .wf1000xm5, .ultWear]

    /// The profile for a reported model string. Nil means Muffle only identifies these headphones. Backed by Blood.
    public static func profile(forModel model: String) -> DeviceProfile? {
        let bytes = Array(model.utf8)
        let code = (try? BloodRuntime.call {
            BloodRuntime.withNonNullInput(bytes) { ptr, len in
                muffle_wire_profile_for_model(ptr, len)
            }
        }) ?? 0
        let detected: DeviceProfile? = switch code {
        case 1: .wh1000xm6
        case 2: .wh1000xm5
        case 3: .wf1000xm5
        case 4: .ultWear
        default: nil
        }
        guard let detected, detected.matches(model: model) else { return nil }
        return detected
    }
}
