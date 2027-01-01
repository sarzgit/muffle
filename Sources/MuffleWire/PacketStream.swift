import BloodBridge
import BloodMuffle

/// Turns raw RFCOMM reads into packets via Blood `muffle_wire_stream_advance` (A7-S2-09).
///
/// Reads can split a frame anywhere or carry several frames, so incomplete bytes are kept
/// until the rest arrives. Frames with a bad checksum, wrong length or broken escape are dropped.
/// A raw `0x3E` always starts a fresh frame, because the headphones never send it unescaped
/// inside one: a frame cut off mid-way can't swallow the next good frame.
/// Retains true Swift value-copy semantics across copies and scans adjacent frames in linear O(N)
/// time without per-frame input slice copying (A8-S2-06).
public struct PacketStream: Sendable {
    /// Bytes kept while waiting for an end delimiter. Real frames are a few hundred bytes at most,
    /// so anything past this is noise and gets thrown away.
    public static let maxBufferedBytes = 16 * 1024

    package typealias StreamAdvanceFn = @Sendable (
        UnsafePointer<UInt8>, Int,
        UInt8, UInt8, UInt8, UInt32, UInt64, UInt64,
        UnsafeMutablePointer<UInt8>, Int
    ) throws -> muffle_core_wire_StreamStepState

    package static let bloodStreamAdvance: StreamAdvanceFn = { inPtr, inLen, inF, pendEsc, corrupt, bLen, dropped, starts, bufPtr, bufCap in
        try BloodRuntime.call {
            muffle_wire_stream_advance(
                inPtr, inLen,
                inF, pendEsc, corrupt, bLen, dropped, starts,
                bufPtr, bufCap
            )
        }
    }

    /// Injectable stream-advance hook for ABI metadata bounds fault-injection tests (A8-S2-05).
    package var streamAdvance: StreamAdvanceFn = PacketStream.bloodStreamAdvance

    /// Frames dropped since creation. Useful for diagnostics.
    public private(set) var droppedFrames = 0

    /// Test-only setter for proving overflow-safe corruption accounting near `Int.max` (A9-S2-03).
    package mutating func setDroppedFramesForTest(_ count: Int) {
        droppedFrames = max(0, count)
    }

    @inline(__always)
    private static func saturatingIncrement(_ value: inout Int) {
        if value < Int.max { value += 1 }
    }

    /// True while a frame start (`0x3E`) has been seen without a closing delimiter (`0x3C`).
    package private(set) var inFrame = false
    /// True as soon as an invalid escape byte or inconsistent ABI result is encountered (A7-S2-02, A8-S2-05).
    package private(set) var currentIsCorrupt = false

    private var buffer: [UInt8] = []
    private var bufLen = 0
    private var pendingEscape = false
    /// Exact byte-for-byte shadow of verified bytes persisted in `buffer[0..<bufLen]` across split chunks (A13-S2-02).
    /// Remains empty (zero allocations) on single-chunk frames.
    private var verifiedPrefix: [UInt8] = []

    public init() {}

    /// Number of start delimiters seen so far. Each decoded frame carries the serial of its own start,
    /// so a caller can tell whether a frame began before or after some moment.
    public private(set) var startsSeen: UInt64 = 0

    public mutating func feed<S: Sequence<UInt8>>(_ bytes: S) -> [Packet] {
        feedWithStarts(bytes).map(\.packet)
    }

    /// Like `feed`, also returning the start serial of each frame (see `startsSeen`).
    public mutating func feedWithStarts<S: Sequence<UInt8>>(_ bytes: S) -> [(packet: Packet, start: UInt64)] {
        let input = Array(bytes)
        guard !input.isEmpty else { return [] }

        let targetCap = min(Self.maxBufferedBytes, max(256, max(buffer.count, bufLen + input.count)))
        if buffer.count < targetCap {
            buffer.append(contentsOf: repeatElement(0, count: targetCap - buffer.count))
        }

        var packets: [(packet: Packet, start: UInt64)] = []
        let totalLen = input.count
        let advanceFn = streamAdvance
        var localInFrame = inFrame
        var localPendingEscape = pendingEscape
        var localCorrupt = currentIsCorrupt
        var localBufLen = bufLen
        var localDropped = droppedFrames
        var localStarts = startsSeen
        var localVerifiedPrefix = verifiedPrefix

        // Borrow `input` and `buffer` ONCE and advance pointer + remaining length in O(N) (A8-S2-06).
        BloodRuntime.withNonNullInput(input) { basePtr, _ in
            BloodRuntime.withNonNullOutput(&buffer) { bufPtr, bufCap in
                precondition(UnsafeRawPointer(basePtr) != UnsafeRawPointer(bufPtr))
                let effCap = min(bufCap, Self.maxBufferedBytes)
                var offset = 0
                while offset < totalLen {
                    let remaining = totalLen - offset
                    let stepPtr = basePtr.advanced(by: offset)
                    let step: muffle_core_wire_StreamStepState
                    do {
                        step = try advanceFn(
                            stepPtr, remaining,
                            localInFrame ? 1 : 0,
                            localPendingEscape ? 1 : 0,
                            localCorrupt ? 1 : 0,
                            UInt32(localBufLen),
                            UInt64(localDropped),
                            localStarts,
                            bufPtr, bufCap
                        )
                    } catch {
                        // Fail closed on Blood trap: flag stream corruption and drop frame safely (A9-S2-03).
                        Self.saturatingIncrement(&localDropped)
                        localInFrame = false
                        localPendingEscape = false
                        localCorrupt = true
                        localBufLen = 0
                        localVerifiedPrefix.removeAll(keepingCapacity: false)
                        for i in 0..<min(bufCap, 7) { bufPtr[i] = 0 }
                        break
                    }

                    // Validate ALL returned ABI metadata before converting or mutating Swift state (A8-S2-05, A9-S2-03, A12-S2-02).
                    // Bound counter deltas and incomplete-frame buf_len by actual received wire bytes.
                    guard step.in_frame <= 1,
                          step.pending_escape <= 1,
                          step.current_is_corrupt <= 1,
                          step.frame_ready <= 1,
                          let consumed = Int(exactly: step.bytes_consumed),
                          consumed > 0,
                          consumed <= remaining,
                          let nextBufLen = Int(exactly: step.buf_len),
                          nextBufLen >= 0,
                          nextBufLen <= effCap,
                          step.dropped_frames >= UInt64(localDropped),
                          step.dropped_frames - UInt64(localDropped) <= UInt64(consumed),
                          let nextDropped = Int(exactly: step.dropped_frames),
                          step.starts_seen >= localStarts,
                          step.starts_seen - localStarts <= UInt64(consumed) else {
                        Self.saturatingIncrement(&localDropped)
                        localInFrame = false
                        localPendingEscape = false
                        localCorrupt = true
                        localBufLen = 0
                        localVerifiedPrefix.removeAll(keepingCapacity: false)
                        for i in 0..<min(bufCap, 7) { bufPtr[i] = 0 }
                        break
                    }

                    // Count exact start delimiters (`0x3E`) in the consumed input window and enforce exact
                    // per-step frame conservation so a suppressed drop cannot hide prior corruption (A12-S2-02, A13-S2-01).
                    var startsInStep: UInt64 = 0
                    var lastStartIdx: Int?
                    for i in 0..<consumed {
                        if stepPtr[i] == 0x3E {
                            startsInStep += 1
                            lastStartIdx = i
                        }
                    }
                    let (expectedStarts, startsOverflow) = localStarts.addingReportingOverflow(startsInStep)
                    let prevInFrame: UInt64 = localInFrame ? 1 : 0
                    let droppedDelta: UInt64 = step.dropped_frames - UInt64(localDropped)
                    let openedFrames: UInt64 = prevInFrame + startsInStep
                    let accountedFrames: UInt64 = droppedDelta + UInt64(step.frame_ready) + UInt64(step.in_frame)
                    guard !startsOverflow,
                          step.starts_seen == expectedStarts,
                          openedFrames == accountedFrames else {
                        Self.saturatingIncrement(&localDropped)
                        localInFrame = false
                        localPendingEscape = false
                        localCorrupt = true
                        localBufLen = 0
                        localVerifiedPrefix.removeAll(keepingCapacity: false)
                        for i in 0..<min(bufCap, 7) { bufPtr[i] = 0 }
                        break
                    }

                    if step.frame_ready == 1 {
                        guard step.in_frame == 0,
                              step.current_is_corrupt == 0,
                              step.pending_escape == 0,
                              nextBufLen == 0,
                              step.sequence <= 1,
                              step.starts_seen >= 1,
                              let bodyLen = Int(exactly: step.body_len),
                              bodyLen >= 0,
                              effCap >= 7,
                              bodyLen <= effCap - 7,
                              !(step.data_type == Packet.Kind.ack.rawValue && bodyLen != 0),
                              stepPtr[consumed - 1] == 0x3C else {
                            Self.saturatingIncrement(&localDropped)
                            localInFrame = false
                            localPendingEscape = false
                            localCorrupt = true
                            localBufLen = 0
                            localVerifiedPrefix.removeAll(keepingCapacity: false)
                            for i in 0..<min(bufCap, 7) { bufPtr[i] = 0 }
                            break
                        }

                        // Independently verify prior split-frame prefix bytes, every decoded wire byte
                        // (including escapes) against `bufPtr`, exact length, header, and checksum (A10-S2-04, A12-S2-02, A13-S2-02).
                        let minRequiredRaw = 7 + bodyLen
                        let segStart = lastStartIdx.map { $0 + 1 } ?? 0
                        var simPendingEsc = lastStartIdx != nil ? false : localPendingEscape
                        var simCorrupt = lastStartIdx != nil ? false : localCorrupt
                        var simDecoded = lastStartIdx != nil ? 0 : localBufLen
                        var sawEarlyEnd = false
                        var bytesMatch = true

                        if lastStartIdx == nil {
                            if !localInFrame || localCorrupt || localVerifiedPrefix.count != localBufLen {
                                bytesMatch = false
                            } else {
                                for i in 0..<localBufLen {
                                    if bufPtr[i] != localVerifiedPrefix[i] {
                                        bytesMatch = false
                                        break
                                    }
                                }
                            }
                        }

                        if bytesMatch {
                            if segStart < consumed - 1 {
                                for i in segStart..<(consumed - 1) {
                                    let b = stepPtr[i]
                                    if b == 0x3C { sawEarlyEnd = true; break }
                                    if simCorrupt { continue }
                                    if simPendingEsc {
                                        simPendingEsc = false
                                        if b == 0x2E || b == 0x2C || b == 0x2D {
                                            let restored = b | 0x10
                                            if simDecoded >= minRequiredRaw || bufPtr[simDecoded] != restored {
                                                bytesMatch = false
                                                break
                                            }
                                            simDecoded += 1
                                        } else {
                                            simCorrupt = true
                                        }
                                    } else if b == 0x3D {
                                        simPendingEsc = true
                                    } else {
                                        if simDecoded >= minRequiredRaw || bufPtr[simDecoded] != b {
                                            bytesMatch = false
                                            break
                                        }
                                        simDecoded += 1
                                    }
                                }
                            }
                        }
                        let exactFrameBytes = bytesMatch && !sawEarlyEnd && !simCorrupt && !simPendingEsc && simDecoded == minRequiredRaw

                        let declaredLen: UInt32 = (UInt32(bufPtr[2]) << 24)
                            | (UInt32(bufPtr[3]) << 16)
                            | (UInt32(bufPtr[4]) << 8)
                            | UInt32(bufPtr[5])
                        var checksum: UInt8 = 0
                        if exactFrameBytes {
                            for i in 0..<(6 + bodyLen) { checksum &+= bufPtr[i] }
                        }

                        guard exactFrameBytes,
                              bufPtr[0] == step.data_type,
                              bufPtr[1] == step.sequence,
                              declaredLen == step.body_len,
                              checksum == bufPtr[6 + bodyLen] else {
                            Self.saturatingIncrement(&localDropped)
                            localInFrame = false
                            localPendingEscape = false
                            localCorrupt = true
                            localBufLen = 0
                            localVerifiedPrefix.removeAll(keepingCapacity: false)
                            for i in 0..<min(bufCap, 7) { bufPtr[i] = 0 }
                            break
                        }

                        let body = Array(UnsafeBufferPointer(start: bufPtr.advanced(by: 6), count: bodyLen))
                        for i in 0..<7 { bufPtr[i] = 0 }
                        localVerifiedPrefix.removeAll(keepingCapacity: false)
                        let packet = Packet(dataType: step.data_type, sequence: step.sequence, body: body)
                        packets.append((packet, step.starts_seen))
                    } else {
                        // Compute exact expected post-segment framing state AND verify byte-for-byte
                        // scratch agreement against decoded wire bytes since the latest start delimiter
                        // (A12-S2-02, A13-S2-02).
                        let segStart = lastStartIdx.map { $0 + 1 } ?? 0
                        var simInFrame = lastStartIdx != nil ? true : localInFrame
                        var simPendingEsc = lastStartIdx != nil ? false : localPendingEscape
                        var simCorrupt = lastStartIdx != nil ? false : localCorrupt
                        var simDecoded = lastStartIdx != nil ? 0 : localBufLen
                        var bytesMatch = true
                        let verifyScratch = step.in_frame == 1

                        if verifyScratch && lastStartIdx == nil {
                            if !localInFrame || localVerifiedPrefix.count != localBufLen {
                                bytesMatch = false
                            } else {
                                for i in 0..<localBufLen {
                                    if bufPtr[i] != localVerifiedPrefix[i] {
                                        bytesMatch = false
                                        break
                                    }
                                }
                            }
                        }

                        if bytesMatch && simInFrame && segStart < consumed {
                            for i in segStart..<consumed {
                                let b = stepPtr[i]
                                if !simInFrame { continue }
                                if b == 0x3C {
                                    simInFrame = false
                                    simPendingEsc = false
                                    simCorrupt = false
                                    simDecoded = 0
                                    continue
                                }
                                if simCorrupt { continue }
                                if simPendingEsc {
                                    simPendingEsc = false
                                    if b == 0x2E || b == 0x2C || b == 0x2D {
                                        if simDecoded >= effCap {
                                            simInFrame = false; simPendingEsc = false; simCorrupt = false; simDecoded = 0
                                        } else {
                                            if verifyScratch && bufPtr[simDecoded] != (b | 0x10) {
                                                bytesMatch = false
                                                break
                                            }
                                            simDecoded += 1
                                        }
                                    } else {
                                        simCorrupt = true
                                    }
                                } else if b == 0x3D {
                                    simPendingEsc = true
                                } else {
                                    if simDecoded >= effCap {
                                        simInFrame = false; simPendingEsc = false; simCorrupt = false; simDecoded = 0
                                    } else {
                                        if verifyScratch && bufPtr[simDecoded] != b {
                                            bytesMatch = false
                                            break
                                        }
                                        simDecoded += 1
                                    }
                                }
                            }
                        }

                        if step.in_frame == 1 {
                            guard bytesMatch,
                                  simInFrame,
                                  (step.current_is_corrupt != 0) == simCorrupt,
                                  (step.pending_escape != 0) == simPendingEsc,
                                  nextBufLen == simDecoded else {
                                Self.saturatingIncrement(&localDropped)
                                localInFrame = false
                                localPendingEscape = false
                                localCorrupt = true
                                localBufLen = 0
                                localVerifiedPrefix.removeAll(keepingCapacity: false)
                                for i in 0..<min(bufCap, 7) { bufPtr[i] = 0 }
                                break
                            }
                            if lastStartIdx != nil {
                                localVerifiedPrefix = nextBufLen > 0
                                    ? Array(UnsafeBufferPointer(start: bufPtr, count: nextBufLen))
                                    : []
                            } else if nextBufLen > localBufLen {
                                localVerifiedPrefix.append(
                                    contentsOf: UnsafeBufferPointer(
                                        start: bufPtr.advanced(by: localBufLen),
                                        count: nextBufLen - localBufLen
                                    )
                                )
                            }
                        } else {
                            guard !simInFrame,
                                  nextBufLen == 0,
                                  step.pending_escape == 0,
                                  step.current_is_corrupt == 0 else {
                                Self.saturatingIncrement(&localDropped)
                                localInFrame = false
                                localPendingEscape = false
                                localCorrupt = true
                                localBufLen = 0
                                localVerifiedPrefix.removeAll(keepingCapacity: false)
                                for i in 0..<min(bufCap, 7) { bufPtr[i] = 0 }
                                break
                            }
                            localVerifiedPrefix.removeAll(keepingCapacity: false)
                        }
                    }

                    localInFrame = step.in_frame != 0
                    localPendingEscape = step.pending_escape != 0
                    localCorrupt = step.current_is_corrupt != 0
                    localBufLen = nextBufLen
                    localDropped = nextDropped
                    localStarts = step.starts_seen
                    offset += consumed
                }
            }
        }

        inFrame = localInFrame
        pendingEscape = localPendingEscape
        currentIsCorrupt = localCorrupt
        bufLen = localBufLen
        droppedFrames = localDropped
        startsSeen = localStarts
        verifiedPrefix = localInFrame ? localVerifiedPrefix : []

        if !inFrame && buffer.count > 256 {
            buffer.removeAll(keepingCapacity: false)
            bufLen = 0
        }
        return packets
    }
}
