import BloodBridge
import BloodMuffle

/// Decides which commands may ever leave this Mac.
///
/// Backed by Blood `Blood/MuffleCore/wire/opcode_gate.blood` (3 layers, checked in order):
/// 1. the permanent deny list (factory reset, reboot, power off, firmware, JSON dump),
/// 2. the opcode allow list,
/// 3. the exact shape of the command for the connected model's profile: length, sub-type, flags
///    and value ranges. Reads must be listed by the profile byte for byte.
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
        let result: muffle_core_wire_WireResult
        do {
            result = try BloodRuntime.call { muffle_wire_opcode_check(opcode) }
        } catch {
            throw .opcodeNotAllowed(opcode)
        }
        guard result.status == 0 else {
            throw BloodWire.mapError(result)
        }
    }

    /// Full check for a command body against one headphone model's profile. The conversation checks
    /// every request with it, and the encoder checks again before building bytes.
    public static func validate(_ body: [UInt8], for profile: DeviceProfile) throws(WireError) {
        var spec = BloodWire.profileSpec(for: profile)
        let result: muffle_core_wire_WireResult
        do {
            result = try BloodRuntime.call {
                BloodRuntime.withNonNullInput(body) { ptr, len in
                    muffle_wire_validate(ptr, len, &spec)
                }
            }
        } catch {
            throw body.first.map(WireError.malformedCommand) ?? .emptyCommand
        }
        guard result.status == 0 else {
            throw BloodWire.mapError(result, bodyCount: body.count)
        }
    }

    /// Opcodes that change something. Everything else Muffle sends is a read.
    public static let setters: Set<UInt8> = [0x58, 0x68, 0xE8]
}
