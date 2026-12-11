/// One decoded frame from the headphones' control channel, with escaping already removed.
public struct Packet: Equatable, Sendable {
    /// The frame's data type byte. Kept raw because the headphones may send types we don't model.
    public var dataType: UInt8
    /// Sequence bit. The link alternates between 0 and 1.
    public var sequence: UInt8
    /// Everything between the length field and the checksum. For commands, the first byte is the opcode.
    public var body: [UInt8]

    public init(dataType: UInt8, sequence: UInt8, body: [UInt8]) {
        self.dataType = dataType
        self.sequence = sequence
        self.body = body
    }

    public var kind: Kind? { Kind(rawValue: dataType) }

    /// First body byte, which names the command for command frames.
    public var opcode: UInt8? { body.first }

    /// Every frame except an ACK must be acknowledged, or the headphones resend it about five times.
    /// ACKs are never acknowledged, which would start an endless ping-pong.
    public var needsAck: Bool { dataType != Kind.ack.rawValue }

    /// The data types Muffle knows how to send.
    public enum Kind: UInt8, Sendable, CaseIterable {
        case ack = 0x01
        case command = 0x0C
        case commandAlt = 0x0E
    }
}

/// Reasons the encoder refuses to build a frame. Refusal happens before any bytes exist.
public enum WireError: Error, Equatable, Sendable {
    /// Opcode is on the permanent deny list (factory reset, reboot, power off, firmware, dump).
    case forbiddenOpcode(UInt8)
    /// Opcode is not on the allow list.
    case opcodeNotAllowed(UInt8)
    /// A command frame with no opcode.
    case emptyCommand
    /// Allowed opcode, but the length, sub-type, flags or values are outside what Muffle sends.
    case malformedCommand(UInt8)
    /// Only ACK and command frames may be sent.
    case unsupportedDataType(UInt8)
    /// ACKs are built only from a received frame whose sequence is 0 or 1.
    case invalidSequence(UInt8)
    /// Body does not fit the 4-byte length field. Not reachable in practice, but checked anyway.
    case bodyTooLarge(Int)
}
