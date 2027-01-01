import Foundation
import MuffleWire
import os

/// Semantic intent for an authorized setter write, constructed strictly from high-level Swift
/// values with ZERO Blood involvement. `OutgoingFrameGuard` independently derives the exact
/// expected wire body in pure Swift and checks it against the unescaped outgoing frame.
public enum WriteIntent: Equatable, Sendable {
    case noise(mode: NoiseMode, focusOnVoice: Bool, ambientLevel: Int)
    case eqPreset(code: UInt8, ultMode: UInt8?)
    case eqManualCurve(decibels: [Int], ultMode: UInt8?)
    case dsee(enabled: Bool)
}

/// Explicit expected outgoing frame category enforced at `OutgoingFrameGuard.validateAndConsume`
/// so cross-kind substitutions (ACK for read, read for ACK, ACK/read for setter) are rejected (A2-S2-09).
public enum ExpectedFrameKind: Equatable, Sendable {
    case ack
    case read
    case setter
}

/// Single-use, payload-bound write authorization minted by Swift before an authorized setter
/// is submitted to `HeadsetSession`.
///
/// Holds an atomic single-use receipt bound to `operationID` so even if a caller copies and
/// submits the same `WriteAuthorization` twice, at most ONE submission can ever consume it (A7-S2-08).
public struct WriteAuthorization: Equatable, Sendable {
    private final class SingleUseReceipt: @unchecked Sendable {
        private let consumed = OSAllocatedUnfairLock<Bool>(initialState: false)
        var isConsumed: Bool { consumed.withLock { $0 } }
        func consumeOnce() -> Bool {
            consumed.withLock { already in
                if already { return false }
                already = true
                return true
            }
        }
    }

    public let operationID: UUID
    public let profileID: String
    public let intent: WriteIntent
    private let receipt: SingleUseReceipt

    public init(operationID: UUID = UUID(), profile: DeviceProfile, intent: WriteIntent) {
        self.operationID = operationID
        self.profileID = profile.id
        self.intent = intent
        self.receipt = SingleUseReceipt()
    }

    package var isConsumed: Bool { receipt.isConsumed }

    package func consumeOnce() -> Bool {
        receipt.consumeOnce()
    }

    public static func == (lhs: WriteAuthorization, rhs: WriteAuthorization) -> Bool {
        lhs.operationID == rhs.operationID
            && lhs.profileID == rhs.profileID
            && lhs.intent == rhs.intent
    }
}

public enum OutgoingFrameRejection: Error, Equatable, Sendable {
    case invalidFraming
    case invalidEscape
    case invalidLength
    case invalidChecksum
    case invalidSequence(UInt8)
    case unsupportedDataType(UInt8)
    case nonEmptyAck
    case emptyCommand
    case forbiddenOpcode(UInt8)
    case opcodeNotAllowed(UInt8)
    case profileRuleViolation(UInt8)
    case capabilityViolation(UInt8)
    case missingSetterAuthorization(UInt8)
    case authorizationAlreadyConsumed(UUID)
    case mismatchedSetterAuthorization(expected: [UInt8], actual: [UInt8])
}

/// Independent pure-Swift defense-in-depth outgoing-frame validator sitting immediately before
/// `IOBluetoothRFCOMMChannel.writeAsync`.
///
/// Deliberately shares ZERO code or FFI calls with Blood (`BloodMuffle`) so a hypothetical
/// pre-alpha Blood compiler or codegen bug cannot bypass Bluetooth hardware safety or invert
/// an intended user setting.
public enum OutgoingFrameGuard {
    private static let delimStart: UInt8 = 0x3E
    private static let delimEnd: UInt8 = 0x3C
    private static let delimEscape: UInt8 = 0x3D
    private static let bit4: UInt8 = 0x10

    private static let dataTypeAck: UInt8 = 0x01
    private static let dataTypeCommandTable1: UInt8 = 0x0C

    private static let forbiddenOpcodes: Set<UInt8> = [0xF8, 0x98, 0x24, 0x2D, 0xC4, 0x34, 0x38, 0x3E]
    private static let allowedOpcodes: Set<UInt8> = [
        0x00, 0x04, 0x12, 0x22, 0x50, 0x56, 0x58, 0x5A,
        0x66, 0x68, 0xE6, 0xE8, 0xF6,
    ]
    private static let setterOpcodes: Set<UInt8> = [0x58, 0x68, 0xE8]

    /// Pure-Swift independent expected wire body builder for a `WriteIntent` on `profile`.
    /// Never calls Blood. Returns `nil` when the intent is invalid for `profile`.
    public static func expectedBody(for intent: WriteIntent, profile: DeviceProfile) -> [UInt8]? {
        switch intent {
        case .noise(let mode, let focusOnVoice, let ambientLevel):
            guard let sub = profile.noiseSubType, sub == 0x19 || sub == 0x17 else { return nil }
            let clamped = UInt8(min(max(ambientLevel, 1), 20))
            let (on, ambient, voice): (UInt8, UInt8, UInt8) = switch mode {
            case .off: (0, 0, 0)
            case .noiseCancelling: (1, 0, 0)
            case .ambient: (1, 1, focusOnVoice ? 1 : 0)
            }
            if sub == 0x19 {
                return [0x68, sub, 0x01, on, ambient, voice, clamped, 0x00, 0x00]
            }
            return [0x68, sub, 0x01, on, ambient, voice, clamped]

        case .eqPreset(let code, let ultMode):
            guard let layout = profile.equalizer, profile.presets.contains(code) else { return nil }
            if layout == .ultSixBand {
                guard let ultMode, ultMode <= 2 else { return nil }
                return [0x58, 0x03, code, ultMode, 0x00]
            }
            guard ultMode == nil else { return nil }
            return [0x58, 0x00, code, 0x00]

        case .eqManualCurve(let decibels, let ultMode):
            guard let layout = profile.equalizer, decibels.count == layout.bandCount else { return nil }
            let center = Int(layout.maxLevel) / 2
            if layout == .ultSixBand {
                guard let ultMode, ultMode <= 2,
                      decibels.allSatisfy({ $0 >= -center && $0 <= center }) else { return nil }
                return [0x58, 0x03, Equalizer.manualPreset, ultMode, UInt8(layout.bandCount)]
                    + decibels.map { UInt8($0 + center) }
            }
            guard ultMode == nil else { return nil }
            let shifted = decibels.map { UInt8(min(max($0, -center), center) + center) }
            return [0x58, 0x00, Equalizer.manualPreset, UInt8(layout.bandCount)] + shifted

        case .dsee(let enabled):
            guard profile.hasDSEE else { return nil }
            return [0xE8, 0x01, enabled ? 0x01 : 0x00]
        }
    }

    /// Pure-Swift live capability check for EQ setters (`0x58`).
    /// Verifies advertised band count, level steps, and advertised preset membership.
    public static func isLiveCapabilityCompatible(
        presetCode: UInt8,
        profile: DeviceProfile,
        capability: EqualizerCapability?
    ) -> Bool {
        guard let layout = profile.equalizer, let capability else { return false }
        return capability.bandCount == layout.bandCount
            && capability.levelSteps == Int(layout.maxLevel) + 1
            && capability.presets.contains(where: { $0.code == presetCode })
    }

    /// Validates an already-framed, already-escaped outgoing packet immediately before `writeAsync`.
    ///
    /// Explicit 3-way frame-kind enforcement (`expectedKind`):
    /// - `.ack`: ONLY empty `0x01` ACK with `authorization == nil`. Rejects `0x0C` reads/setters.
    /// - `.read`: ONLY Table-1 `0x0C` allowed read with `authorization == nil`. Rejects `0x01` ACKs and setters.
    /// - `.setter`: ONLY Table-1 `0x0C` valid setter matching live capability + exact single-use
    ///   `WriteAuthorization`. Rejects `0x01` ACKs and reads.
    public static func validateAndConsume(
        framedBytes: [UInt8],
        profile: DeviceProfile,
        expectedKind: ExpectedFrameKind,
        liveCapability: EqualizerCapability? = nil,
        requireLiveCapabilityForEQ: Bool = false,
        authorization: inout WriteAuthorization?
    ) throws(OutgoingFrameRejection) {
        // 1. Frame delimiters: must start with 0x3E and end with 0x3C.
        guard framedBytes.count >= 9,
              framedBytes.first == delimStart,
              framedBytes.last == delimEnd else {
            throw .invalidFraming
        }

        // 2. Independently unescape interior bytes; reject unescaped delimiters or corrupt escapes.
        var raw: [UInt8] = []
        raw.reserveCapacity(framedBytes.count - 2)
        var pendingEscape = false
        for byte in framedBytes.dropFirst().dropLast() {
            if byte == delimStart || byte == delimEnd {
                throw .invalidFraming
            }
            if pendingEscape {
                pendingEscape = false
                guard (byte & bit4) == 0 else { throw .invalidEscape }
                let restored = byte | bit4
                guard restored == delimStart || restored == delimEnd || restored == delimEscape else {
                    throw .invalidEscape
                }
                raw.append(restored)
            } else if byte == delimEscape {
                pendingEscape = true
            } else {
                raw.append(byte)
            }
        }
        guard !pendingEscape, raw.count >= 7 else {
            throw pendingEscape ? .invalidEscape : .invalidLength
        }

        // 3. Independent checksum, 4-byte big-endian length, and sequence verification.
        let bodyEnd = raw.count - 1
        var sum: UInt8 = 0
        for i in 0..<bodyEnd { sum &+= raw[i] }
        guard sum == raw[bodyEnd] else { throw .invalidChecksum }

        let declared = (UInt64(raw[2]) << 24)
            | (UInt64(raw[3]) << 16)
            | (UInt64(raw[4]) << 8)
            | UInt64(raw[5])
        guard declared == UInt64(bodyEnd - 6) else { throw .invalidLength }

        let dataType = raw[0]
        let sequence = raw[1]
        guard sequence <= 1 else { throw .invalidSequence(sequence) }

        let body = Array(raw[6..<bodyEnd])

        // 4. Explicit expected frame kind enforcement.
        switch expectedKind {
        case .ack:
            guard authorization == nil else {
                throw .mismatchedSetterAuthorization(expected: [], actual: body)
            }
            guard dataType == dataTypeAck else {
                throw .unsupportedDataType(dataType)
            }
            guard body.isEmpty else { throw .nonEmptyAck }
            return

        case .read:
            guard authorization == nil else {
                throw .mismatchedSetterAuthorization(expected: [], actual: body)
            }
            guard dataType == dataTypeCommandTable1 else {
                throw .unsupportedDataType(dataType)
            }
            guard let opcode = body.first else { throw .emptyCommand }
            if forbiddenOpcodes.contains(opcode) { throw .forbiddenOpcode(opcode) }
            guard allowedOpcodes.contains(opcode) else { throw .opcodeNotAllowed(opcode) }
            if setterOpcodes.contains(opcode) {
                throw .missingSetterAuthorization(opcode)
            }
            guard isValidBody(body, for: profile) else { throw .profileRuleViolation(opcode) }
            return

        case .setter:
            guard dataType == dataTypeCommandTable1 else {
                if dataType == dataTypeAck, let token = authorization {
                    let expected = expectedBody(for: token.intent, profile: profile) ?? []
                    throw .mismatchedSetterAuthorization(expected: expected, actual: [])
                }
                throw .unsupportedDataType(dataType)
            }
            guard let opcode = body.first else { throw .emptyCommand }
            if forbiddenOpcodes.contains(opcode) { throw .forbiddenOpcode(opcode) }
            guard allowedOpcodes.contains(opcode) else { throw .opcodeNotAllowed(opcode) }
            guard isValidBody(body, for: profile) else { throw .profileRuleViolation(opcode) }
            guard setterOpcodes.contains(opcode) else {
                let expected = authorization.flatMap { expectedBody(for: $0.intent, profile: profile) } ?? []
                throw .mismatchedSetterAuthorization(expected: expected, actual: body)
            }
            if opcode == 0x58 && requireLiveCapabilityForEQ {
                guard isLiveCapabilityCompatible(presetCode: body[2], profile: profile, capability: liveCapability) else {
                    throw .capabilityViolation(0x58)
                }
            }
            guard let token = authorization else {
                throw .missingSetterAuthorization(opcode)
            }
            guard token.profileID == profile.id,
                  let expected = expectedBody(for: token.intent, profile: profile) else {
                throw .mismatchedSetterAuthorization(expected: [], actual: body)
            }
            guard expected == body else {
                throw .mismatchedSetterAuthorization(expected: expected, actual: body)
            }
            // Atomically enforce single-use operation identity across all copies immediately before submission (A7-S2-08).
            guard token.consumeOnce() else {
                throw .authorizationAlreadyConsumed(token.operationID)
            }
            authorization = nil
        }
    }

    private static func isValidBody(_ body: [UInt8], for profile: DeviceProfile) -> Bool {
        let op = body[0]
        switch op {
        case 0x68:
            guard let sub = profile.noiseSubType else { return false }
            let expectedLength: Int
            switch sub {
            case 0x19: expectedLength = 9
            case 0x17: expectedLength = 7
            default: return false
            }
            guard body.count == expectedLength, body[1] == sub, body[2] == 0x01 else { return false }
            let on = body[3], ambient = body[4], voice = body[5], level = body[6]
            guard on <= 1, ambient <= 1, voice <= 1, (1...20).contains(level) else { return false }
            if expectedLength == 9, body[7] != 0x00 || body[8] != 0x00 { return false }
            if on == 0 { return ambient == 0 && voice == 0 }
            if ambient == 0 { return voice == 0 }
            return true
        case 0x58:
            guard let layout = profile.equalizer, body.count >= 4 else { return false }
            let countIndex: Int
            if layout == .ultSixBand {
                guard body.count >= 5, body[1] == 0x03, body[3] <= 2 else { return false }
                countIndex = 4
            } else {
                guard body[1] == 0x00 else { return false }
                countIndex = 3
            }
            let levels = body.dropFirst(countIndex + 1)
            if levels.isEmpty {
                return body[countIndex] == 0 && profile.presets.contains(body[2])
            }
            return body[2] == Equalizer.manualPreset
                && Int(body[countIndex]) == layout.bandCount
                && levels.count == layout.bandCount
                && levels.allSatisfy { $0 <= layout.maxLevel }
        case 0xE8:
            return profile.hasDSEE && body.count == 3 && body[1] == 0x01 && body[2] <= 1
        default:
            return allowedReads(for: profile).contains(body)
        }
    }

    /// Pure-Swift independent read allowlist derived strictly from `profile`'s plain stored
    /// properties with ZERO calls to `profile.allowedReads`, `profile.refreshReads`, or Blood
    /// (`BloodMuffle`) (A5-S2-02, N5-S2-01).
    private static func allowedReads(for profile: DeviceProfile) -> Set<[UInt8]> {
        var reads: Set<[UInt8]> = [
            [0x00, 0x00], // Handshake.query
            [0x04, 0x01], // ModelName.query
            [0x04, 0x02], // Firmware.query
        ]
        if profile == .discovery { return reads }
        switch profile.battery {
        case .single:
            reads.insert([0x22, 0x00])
        case .earbuds(let pair, let caseType):
            reads.insert([0x22, pair])
            reads.insert([0x22, caseType])
        case nil:
            break
        }
        if profile.hasCodec { reads.insert([0x12, 0x02]) }
        if let noiseSub = profile.noiseSubType { reads.insert([0x66, noiseSub]) }
        switch profile.equalizer {
        case .ultSixBand:
            reads.insert([0x50, 0x03, 0x01])
            reads.insert([0x56, 0x03])
        case .tenBand:
            reads.insert([0x50, 0x00, 0x01])
            reads.insert([0x5A, 0x00])
            reads.insert([0x56, 0x00])
        case .clearBassSixBand:
            reads.insert([0x50, 0x00, 0x01])
            reads.insert([0x56, 0x00])
        case nil:
            break
        }
        if profile.hasDSEE { reads.insert([0xE6, 0x01]) }
        if profile.hasSpeakToChat { reads.insert([0xF6, 0x0C]) }
        return reads
    }
}
