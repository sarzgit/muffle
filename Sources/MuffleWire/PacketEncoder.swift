import BloodBridge
import BloodMuffle

/// Builds outgoing frames through Blood `Blood/MuffleCore/wire`.
///
/// Layout: `3E | dataType | seq | length (4 bytes, big endian) | body | checksum | 3C`,
/// with reserved bytes escaped everywhere between the two delimiters.
public enum PacketEncoder {
    /// Encodes a command. Refuses anything that isn't a command frame passing `OpcodeGate.validate`
    /// for the given profile.
    public static func command(
        _ body: [UInt8],
        sequence: UInt8,
        dataType: UInt8 = Packet.Kind.command.rawValue,
        profile: DeviceProfile
    ) throws(WireError) -> [UInt8] {
        var spec = BloodWire.profileSpec(for: profile)
        return try BloodWire.encodeWithRetry(initialCapacity: body.count * 2 + 16, bodyCount: body.count) { outPtr, outLen in
            BloodRuntime.withNonNullInput(body) { inPtr, inLen in
                muffle_wire_encode_command(inPtr, inLen, sequence, dataType, &spec, outPtr, outLen)
            }
        }
    }

    /// Immutable canonical ACK frames (`#30`, A8-S2-07, A9-S2-04).
    /// Every call executes Blood `muffle_wire_encode_ack` into a 9-byte stack buffer (zero heap
    /// allocations) and verifies every output byte against these canonical frames before returning
    /// the shared backing storage. Any Blood trap, error status, or mismatch throws immediately on
    /// both cold and warm calls with zero swallowed failures.
    private static let canonicalAckForReceivedSeq0: [UInt8] = [0x3E, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x02, 0x3C]
    private static let canonicalAckForReceivedSeq1: [UInt8] = [0x3E, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x3C]

    package typealias RawAckEncoder = @Sendable (UInt8, UInt8, UnsafeMutablePointer<UInt8>, Int) throws -> muffle_core_wire_WireResult

    package static let bloodRawAckEncoder: RawAckEncoder = { dataType, sequence, ptr, cap in
        try BloodRuntime.call {
            muffle_wire_encode_ack(dataType, sequence, ptr, cap)
        }
    }

    /// Encodes the ACK for a received frame: data type 0x01, sequence `1 - received`, empty body.
    /// Throws for ACKs (which must not be acknowledged) and for sequences other than 0 or 1.
    /// Executes Blood `muffle_wire_encode_ack` into a 9-byte stack buffer (zero heap allocations)
    /// for full input validation and trap checking, then returns the verified immutable canonical
    /// ACK array (`#30`, A9-S2-04).
    public static func ack(for received: Packet) throws(WireError) -> [UInt8] {
        try ack(for: received, encodeRaw: bloodRawAckEncoder)
    }

    package static func ack(for received: Packet, encodeRaw: RawAckEncoder) throws(WireError) -> [UInt8] {
        guard received.dataType != Packet.Kind.ack.rawValue else {
            throw .unsupportedDataType(received.dataType)
        }
        guard received.sequence <= 1 else {
            throw .invalidSequence(received.sequence)
        }
        var stackBuf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0, 0)
        let res: muffle_core_wire_WireResult
        do {
            res = try withUnsafeMutableBytes(of: &stackBuf) { raw in
                let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return try encodeRaw(received.dataType, received.sequence, ptr, 9)
            }
        } catch let wireError as WireError {
            throw wireError
        } catch {
            throw .malformedCommand(0)
        }
        guard res.status == 0 else {
            throw BloodWire.mapError(res, bodyCount: 0)
        }
        guard res.written == 9 else {
            throw .malformedCommand(0)
        }
        let canonical = received.sequence == 0 ? canonicalAckForReceivedSeq0 : canonicalAckForReceivedSeq1
        let matches = canonical.count == 9
            && stackBuf.0 == canonical[0] && stackBuf.1 == canonical[1] && stackBuf.2 == canonical[2]
            && stackBuf.3 == canonical[3] && stackBuf.4 == canonical[4] && stackBuf.5 == canonical[5]
            && stackBuf.6 == canonical[6] && stackBuf.7 == canonical[7] && stackBuf.8 == canonical[8]
        guard matches else {
            throw .malformedCommand(0)
        }
        return canonical
    }

    /// Low 8 bits of the sum of every byte from the data type through the body, before escaping.
    public static func checksum<C: Collection<UInt8>>(_ bytes: C) -> UInt8 {
        let array = Array(bytes)
        return (try? BloodRuntime.call {
            BloodRuntime.withNonNullInput(array) { ptr, len in
                muffle_wire_checksum(ptr, len)
            }
        }) ?? 0
    }

    /// Raw framing with no policy check. Internal so only the two gated entry points above can
    /// reach the wire; tests use it to pin escaping on bodies the gate would refuse.
    static func frame(dataType: UInt8, sequence: UInt8, body: [UInt8]) throws(WireError) -> [UInt8] {
        try BloodWire.encodeWithRetry(initialCapacity: body.count * 2 + 16, bodyCount: body.count) { outPtr, outLen in
            BloodRuntime.withNonNullInput(body) { inPtr, inLen in
                muffle_wire_frame_raw(dataType, sequence, inPtr, inLen, outPtr, outLen)
            }
        }
    }
}
