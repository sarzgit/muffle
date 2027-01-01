import BloodBridge
import BloodMuffle
import Foundation

enum BloodWire {
    static func profileSpec(for profile: DeviceProfile) -> muffle_core_wire_ProfileSpec {
        let builtIn: UInt8
        if profile == .discovery { builtIn = 0 }
        else if profile == .wh1000xm6 { builtIn = 1 }
        else if profile == .wh1000xm5 { builtIn = 2 }
        else if profile == .wf1000xm5 { builtIn = 3 }
        else if profile == .ultWear { builtIn = 4 }
        else { builtIn = 255 }

        let eqLayout: UInt8 = switch profile.equalizer {
        case nil: 0
        case .tenBand: 1
        case .clearBassSixBand: 2
        case .ultSixBand: 3
        }

        let batteryLayout: UInt8
        let batteryPairSub: UInt8
        let batteryCaseSub: UInt8
        switch profile.battery {
        case nil:
            batteryLayout = 0; batteryPairSub = 0; batteryCaseSub = 0
        case .single:
            batteryLayout = 1; batteryPairSub = 0; batteryCaseSub = 0
        case .earbuds(let pair, let caseType):
            batteryLayout = 2; batteryPairSub = pair; batteryCaseSub = caseType
        }

        var b0: UInt64 = 0
        var b1: UInt64 = 0
        var b2: UInt64 = 0
        var b3: UInt64 = 0
        for code in profile.presets {
            if code < 64 {
                b0 |= (1 &<< UInt64(code))
            } else if code < 128 {
                b1 |= (1 &<< UInt64(code - 64))
            } else if code < 192 {
                b2 |= (1 &<< UInt64(code - 128))
            } else {
                b3 |= (1 &<< UInt64(code - 192))
            }
        }

        return muffle_core_wire_ProfileSpec(
            built_in_id: builtIn,
            noise_sub_type: profile.noiseSubType ?? 0,
            eq_layout: eqLayout,
            battery_layout: batteryLayout,
            battery_pair_sub: batteryPairSub,
            battery_case_sub: batteryCaseSub,
            has_codec: profile.hasCodec ? 1 : 0,
            has_dsee: profile.hasDSEE ? 1 : 0,
            has_speak_to_chat: profile.hasSpeakToChat ? 1 : 0,
            pad0: 0, pad1: 0, pad2: 0,
            preset_bits_0: b0,
            preset_bits_1: b1,
            preset_bits_2: b2,
            preset_bits_3: b3
        )
    }

    static func mapError(_ result: muffle_core_wire_WireResult, bodyCount: Int = 0) -> WireError {
        switch result.status {
        case 1: return .forbiddenOpcode(result.detail)
        case 2: return .opcodeNotAllowed(result.detail)
        case 3: return .emptyCommand
        case 4: return .malformedCommand(result.detail)
        case 5: return .unsupportedDataType(result.detail)
        case 6: return .invalidSequence(result.detail)
        case 7: return .bodyTooLarge(bodyCount)
        default: return .malformedCommand(result.detail)
        }
    }

    package static func encodeWithRetry(
        initialCapacity: Int = 64,
        bodyCount: Int = 0,
        _ invoke: (UnsafeMutablePointer<UInt8>, Int) -> muffle_core_wire_WireResult
    ) throws(WireError) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: max(1, initialCapacity))
        let first: muffle_core_wire_WireResult
        do {
            first = try BloodRuntime.call {
                BloodRuntime.withNonNullOutput(&out) { ptr, len in
                    invoke(ptr, len)
                }
            }
        } catch {
            throw .malformedCommand(0)
        }
        if first.status == 0 {
            // Validate unsigned written length against buffer capacity BEFORE narrowing to Int (A2-S2-13).
            guard first.written <= UInt64(out.count) else {
                throw .malformedCommand(0)
            }
            let n = Int(first.written)
            if n < out.count { out.removeLast(out.count - n) }
            return out
        }
        if first.status == 8, first.required > 0, first.required <= 16_777_216 {
            let needed = Int(first.required)
            var grown = [UInt8](repeating: 0, count: needed)
            let second: muffle_core_wire_WireResult
            do {
                second = try BloodRuntime.call {
                    BloodRuntime.withNonNullOutput(&grown) { ptr, len in
                        invoke(ptr, len)
                    }
                }
            } catch {
                throw .malformedCommand(0)
            }
            if second.status == 0 {
                guard second.written <= UInt64(grown.count) else {
                    throw .malformedCommand(0)
                }
                let n = Int(second.written)
                if n < grown.count { grown.removeLast(grown.count - n) }
                return grown
            }
            throw mapError(second, bodyCount: bodyCount)
        }
        throw mapError(first, bodyCount: bodyCount)
    }
}
