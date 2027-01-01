@testable import MuffleWire

/// Reply bodies recorded from a real WH-1000XM6 (firmware 3.1.5) on 2026-12-09. See docs/xm6-capture.md.
enum Capture {
    static let handshake = hex("01 00 03 00 30 32 00 00")
    static let firmware = hex("05 02 05 33 2E 31 2E 35")
    static let battery = hex("23 00 32 00")
    static let codec = hex("13 02 02")
    static let noise = hex("67 19 01 01 00 00 14 00 00")
    static let describe = hex("51 04 0A 0D 09 00 00 30 00 31 00 32 00 33 00 20 00 A0 00 A1 00 A2 00")
    static let frequencies = hex(
        "5B 00 0A 01 00 1F 01 00 3F 01 00 7D 01 00 FA 01 01 F4 01 03 E8 01 07 D0 01 0F A0 01 1F 40 01 3E 80")
    static let equalizer = hex("57 00 A1 0A 0C 0C 0C 0A 06 02 03 04 05 04")
    /// Unsolicited 10-band EQ notifications recorded live from WH-1000XM6 firmware 3.1.5 on 2026-12-31.
    static let equalizerNotificationHeavy = hex("59 04 30 0A 0A 0A 05 05 06 06 06 06 06 06")
    static let equalizerNotificationManual = hex("59 04 A0 0A 0C 0C 0C 03 03 06 08 08 07 08")
    static let dsee = hex("E7 01 00")
    static let speakToChat = hex("F7 0C 01 01")

    /// Request body -> reply body, as the real headphones answered.
    static let replies: [[UInt8]: [UInt8]] = [
        Handshake.query: handshake,
        Firmware.query: firmware,
        Battery.query: battery,
        Codec.query: codec,
        NoiseControl.query: noise,
        Equalizer.describeQuery: describe,
        Equalizer.frequencyQuery: frequencies,
        Equalizer.query: equalizer,
        DSEE.query: dsee,
        SpeakToChat.query: speakToChat,
    ]
}

/// A stand-in for the headphones: decodes what we send, ACKs it with seq = 1 - ours, then answers
/// reads from a reply table. Its own frames alternate their sequence bit like the real device.
struct FakeHeadset {
    var replies: [[UInt8]: [UInt8]]

    init(replies: [[UInt8]: [UInt8]] = Capture.replies) {
        self.replies = replies
    }
    var received: [Packet] = []
    private var stream = PacketStream()
    private var sequence: UInt8 = 1

    /// Frames the fake would send back for these bytes.
    mutating func respond(to bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        for packet in stream.feed(bytes) {
            received.append(packet)
            guard packet.needsAck else { continue }
            out += try! PacketEncoder.ack(for: packet)
            if let reply = replies[packet.body] {
                out += frame(reply)
            }
        }
        return out
    }

    /// One device-originated frame, advancing the fake's sequence.
    mutating func frame(_ body: [UInt8]) -> [UInt8] {
        defer { sequence = 1 - sequence }
        return try! PacketEncoder.frame(dataType: 0x0C, sequence: sequence, body: body)
    }

    /// Commands we sent, without ACKs.
    var commands: [[UInt8]] { received.filter(\.needsAck).map(\.body) }
}
