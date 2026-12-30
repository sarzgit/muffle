/// Builds outgoing frames. These two functions are the only way to produce bytes for the headphones.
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
        // Table 1 only: table 2 (0E) gives the same opcodes different meanings.
        guard dataType == Packet.Kind.command.rawValue else {
            throw .unsupportedDataType(dataType)
        }
        guard sequence <= 1 else { throw .invalidSequence(sequence) }
        try OpcodeGate.validate(body, for: profile)
        return try frame(dataType: dataType, sequence: sequence, body: body)
    }

    /// Encodes the ACK for a received frame: data type 0x01, sequence `1 - received`, empty body.
    /// Throws for ACKs (which must not be acknowledged) and for sequences other than 0 or 1.
    public static func ack(for received: Packet) throws(WireError) -> [UInt8] {
        guard received.needsAck else { throw .unsupportedDataType(received.dataType) }
        guard received.sequence <= 1 else { throw .invalidSequence(received.sequence) }
        return received.sequence == 0 ? ackOne : ackZero
    }

    // An ACK has no body. Its checksum is 1 + sequence, so neither frame needs escaping.
    private static let ackZero: [UInt8] = [Delimiter.start, Packet.Kind.ack.rawValue, 0, 0, 0, 0, 0, 1, Delimiter.end]
    private static let ackOne: [UInt8] = [Delimiter.start, Packet.Kind.ack.rawValue, 1, 0, 0, 0, 0, 2, Delimiter.end]

    /// Low 8 bits of the sum of every byte from the data type through the body, before escaping.
    public static func checksum<C: Collection<UInt8>>(_ bytes: C) -> UInt8 {
        bytes.reduce(0, &+)
    }

    /// Raw framing with no policy check. Internal so only the two gated entry points above can
    /// reach the wire; tests use it to pin escaping on bodies the gate would refuse.
    static func frame(dataType: UInt8, sequence: UInt8, body: [UInt8]) throws(WireError) -> [UInt8] {
        guard let length = UInt32(exactly: body.count) else { throw .bodyTooLarge(body.count) }

        var raw: [UInt8] = [
            dataType, sequence,
            UInt8(truncatingIfNeeded: length >> 24),
            UInt8(truncatingIfNeeded: length >> 16),
            UInt8(truncatingIfNeeded: length >> 8),
            UInt8(truncatingIfNeeded: length),
        ]
        raw += body
        raw.append(checksum(raw))

        var out: [UInt8] = [Delimiter.start]
        out.reserveCapacity(raw.count * 2 + 2)
        for byte in raw { Delimiter.appendEscaped(byte, to: &out) }
        out.append(Delimiter.end)
        return out
    }
}
