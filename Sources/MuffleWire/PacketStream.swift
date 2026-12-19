/// Turns raw RFCOMM reads into packets.
///
/// Reads can split a frame anywhere or carry several frames, so incomplete bytes are kept
/// until the rest arrives. Frames with a bad checksum, wrong length or broken escape are dropped.
/// A raw `0x3E` always starts a fresh frame, because the headphones never send it unescaped
/// inside one: a frame cut off mid-way can't swallow the next good frame.
public struct PacketStream: Sendable {
    /// Bytes kept while waiting for an end delimiter. Real frames are a few hundred bytes at most,
    /// so anything past this is noise and gets thrown away.
    public static let maxBufferedBytes = 16 * 1024

    /// Frames dropped since creation. Useful for diagnostics.
    public private(set) var droppedFrames = 0

    /// Unescaped bytes of the frame in progress, valid only while `inFrame` is true.
    package private(set) var inFrame = false
    private var buffer: [UInt8] = []
    private var pendingEscape = false
    private var currentIsCorrupt = false

    public init() {}

    /// Number of start delimiters seen so far. Each decoded frame carries the serial of its own start,
    /// so a caller can tell whether a frame began before or after some moment.
    public private(set) var startsSeen: UInt64 = 0
    private var currentStart: UInt64 = 0

    public mutating func feed<S: Sequence<UInt8>>(_ bytes: S) -> [Packet] {
        feedWithStarts(bytes).map(\.packet)
    }

    /// Like `feed`, also returning the start serial of each frame (see `startsSeen`).
    public mutating func feedWithStarts<S: Sequence<UInt8>>(_ bytes: S) -> [(packet: Packet, start: UInt64)] {
        var packets: [(packet: Packet, start: UInt64)] = []
        for byte in bytes {
            if let packet = consume(byte) { packets.append((packet, currentStartOfFinished)) }
        }
        return packets
    }

    /// Start serial of the frame `consume` just finished.
    private var currentStartOfFinished: UInt64 = 0

    private mutating func consume(_ byte: UInt8) -> Packet? {
        if byte == Delimiter.start {
            if inFrame { droppedFrames += 1 }  // previous frame never finished
            startsSeen += 1
            currentStart = startsSeen
            begin()
            return nil
        }
        guard inFrame else { return nil }  // noise between frames

        if byte == Delimiter.end {
            currentStartOfFinished = currentStart
            let finished = currentIsCorrupt || pendingEscape ? nil : parse(buffer)
            reset()
            if finished == nil { droppedFrames += 1 }
            return finished
        }

        if currentIsCorrupt { return nil }

        if pendingEscape {
            pendingEscape = false
            guard let restored = Delimiter.restore(byte) else {
                currentIsCorrupt = true
                return nil
            }
            buffer.append(restored)
        } else if byte == Delimiter.escape {
            pendingEscape = true
        } else {
            buffer.append(byte)
        }

        if buffer.count > Self.maxBufferedBytes {
            droppedFrames += 1
            reset()
        }
        return nil
    }

    private mutating func begin() {
        inFrame = true
        buffer.removeAll(keepingCapacity: true)
        pendingEscape = false
        currentIsCorrupt = false
    }

    private mutating func reset() {
        inFrame = false
        buffer.removeAll(keepingCapacity: false)
        pendingEscape = false
        currentIsCorrupt = false
    }

    /// `raw` is dataType, seq, 4 length bytes, body, checksum.
    private func parse(_ raw: [UInt8]) -> Packet? {
        guard raw.count >= 7 else { return nil }
        let checksum = raw[raw.count - 1]
        let covered = raw[0..<(raw.count - 1)]
        guard PacketEncoder.checksum(covered) == checksum else { return nil }

        let declared = raw[2..<6].reduce(0) { $0 << 8 | Int($1) }
        let bodyEnd = raw.count - 1
        guard declared == bodyEnd - 6 else { return nil }

        // The link only uses sequences 0 and 1, and ACKs carry nothing. Anything else is
        // corrupt and must not reach auto-ACK or advance the request queue.
        guard raw[1] <= 1 else { return nil }
        if raw[0] == Packet.Kind.ack.rawValue && bodyEnd != 6 { return nil }

        return Packet(dataType: raw[0], sequence: raw[1], body: Array(raw[6..<bodyEnd]))
    }
}
