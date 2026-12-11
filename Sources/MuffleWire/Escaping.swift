/// The three reserved bytes and the escape rule.
///
/// Inside a frame, a reserved byte is sent as `0x3D` followed by the byte with bit 4 cleared,
/// and the reader sets bit 4 again. Example: an EQ band at 16000 Hz is `0x3E80`, which goes out
/// as `3D 2E 80`.
enum Delimiter {
    static let start: UInt8 = 0x3E
    static let end: UInt8 = 0x3C
    static let escape: UInt8 = 0x3D

    static let bit4: UInt8 = 0x10

    static func isReserved(_ byte: UInt8) -> Bool {
        byte == start || byte == end || byte == escape
    }

    static func appendEscaped(_ byte: UInt8, to out: inout [UInt8]) {
        if isReserved(byte) {
            out.append(escape)
            out.append(byte & ~bit4)
        } else {
            out.append(byte)
        }
    }

    /// Restores an escaped byte. Only 2C, 2D and 2E are valid after an escape marker;
    /// anything else (including 3D 3D) means the frame is corrupt.
    static func restore(_ byte: UInt8) -> UInt8? {
        guard byte & bit4 == 0 else { return nil }
        let restored = byte | bit4
        return isReserved(restored) ? restored : nil
    }
}
