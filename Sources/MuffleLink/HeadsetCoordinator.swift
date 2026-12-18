import Foundation
import MuffleWire

/// A session owns exactly one coordinator, including while its initial metadata is still loading.
/// All admission checks and the final enqueue run synchronously on the channel's actor.
@MainActor
public final class HeadsetCoordinator {
    typealias Completion = (Result<Packet?, Error>) -> Void
    typealias Send = (Request, @escaping Completion) -> Void
    enum Refresh: CaseIterable { case live, battery, metadata }

    var send: Send?
    var idle: () -> Bool = { true }
    var incompleteFrame: () -> Bool = { false }
    var onSample: ((Battery?) -> Void)?
    var onNoise: ((XM6Noise, Bool) -> Void)?
    // Only fresh firmware reports from this connection count, never the panel cache.
    private var liveFirmware: String?
    private var restoreDisabled = false
    var supportsRestore: (XM6Noise) -> Bool = { _ in false }

    func useHardwareRestorePolicy() {
        supportsRestore = { [weak self] report in
            // Verified on 3.1.5 using a confirmed Ambient step before returning to
            // Cancel or Off. See docs/xm6-capture.md for the measured transitions.
            guard let self, !restoreDisabled, liveFirmware == "3.1.5" else { return false }
            return report.reproducible != nil
        }
    }

    func disableRestoration() {
        restoreDisabled = true
        supportsRestore = { _ in false }
    }

    private var deferred: [Refresh: () async -> Void] = [:]
    private var refreshing: Refresh?
    // A pre-sleep read must settle before we can use the channel again, but
    // its response cannot count as a new measurement or satisfy a wake poll.
    private var staleBatteryRead = false
    private var scheduled = false
    private var manualWriters = 0
    private var closed = false
    private weak var intent: HeadsetAction?
    private weak var reservation: HeadsetAction?
    private var waitingForIdle: CheckedContinuation<Void, Error>?

    var reserved: Bool { reservation != nil }

    func beginManual() { manualWriters += 1 }
    func endManual() {
        manualWriters -= 1
        didSettle()
    }

    /// Keep only one request of each kind. A pending panel refresh already includes battery.
    func refresh(_ kind: Refresh, work: @escaping () async -> Void) {
        guard !closed else { return }
        if refreshing == kind && !staleBatteryRead { return }
        if kind == .battery, (refreshing == .live && !staleBatteryRead) || deferred[.live] != nil { return }
        if kind == .live { deferred[.battery] = nil }
        deferred[kind] = work
        scheduleRefresh()
    }

    func cancelBatteryRefresh() { deferred[.battery] = nil }

    func invalidateBatteryReads() {
        cancelBatteryRefresh()
        if refreshing == .live || refreshing == .battery { staleBatteryRead = true }
    }

    private func scheduleRefresh() {
        guard !closed, intent == nil, !scheduled, refreshing == nil, !deferred.isEmpty else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            guard !closed, intent == nil,
                  let next = Refresh.allCases.first(where: { deferred[$0] != nil }),
                  let work = deferred.removeValue(forKey: next) else { return }
            refreshing = next
            await work()
            staleBatteryRead = false
            refreshing = nil
            didSettle()
            scheduleRefresh()
        }
    }

    /// Block new work immediately, drain existing manual writes and queued reads, then reserve.
    func acquire(_ action: HeadsetAction) async throws {
        guard !closed, send != nil else { throw ActionFailure.unavailable }
        guard intent == nil else { throw ActionFailure.busy }
        intent = action
        try await withCheckedThrowingContinuation { continuation in
            waitingForIdle = continuation
            didSettle()
        }
        try check(action)
    }

    func didSettle() {
        guard let waitingForIdle, let intent, manualWriters == 0, refreshing == nil, idle() else { return }
        self.waitingForIdle = nil
        reservation = intent
        waitingForIdle.resume()
    }

    func release(_ action: HeadsetAction) {
        guard intent === action else { return }
        intent = nil
        reservation = nil
        scheduleRefresh()
    }

    func close() {
        closed = true
        deferred.removeAll()
        reservation = nil
        intent = nil
        waitingForIdle?.resume(throwing: ActionFailure.disconnected)
        waitingForIdle = nil
    }

    func observe(_ packet: Packet, expected: Bool) {
        reservation?.observe(packet, expected: expected)
    }

    func corruptFrame() { reservation?.invalidate(.malformed) }

    /// For panel preferences and metrics. Transport retransmissions have already been ACKed.
    func received(_ packet: Packet) {
        guard packet.kind == .command else { return }
        switch packet.opcode {
        case 0x05 where packet.body.dropFirst().first == 0x02:
            let body = packet.body
            liveFirmware = body.count >= 3 && body.count == 3 + Int(body[2]) ? Firmware.version(body: body) : nil
        case 0x23, 0x25:
            guard !staleBatteryRead else { return }
            onSample?(packet.body.count == 4 ? Battery(body: packet.body) : nil)
        case 0x67, 0x69:
            if let noise = XM6Noise(body: packet.body) { onNoise?(noise, packet.opcode == 0x69) }
        default: break
        }
    }

    func check(_ action: HeadsetAction) throws {
        guard !closed, reservation === action, action.isCurrent() else { throw ActionFailure.disconnected }
        if let failure = action.failure, !action.reporting { throw failure }
        guard idle(), !incompleteFrame() else { throw ActionFailure.malformed }
    }

    /// Never put a setter behind another request. Await the actual completion even on cancellation.
    func perform(_ request: Request, for action: HeadsetAction) async throws -> Packet? {
        try await withCheckedThrowingContinuation { continuation in
            do {
                guard let send else { throw ActionFailure.unavailable }
                try OpcodeGate.validate(request.body, for: .wh1000xm6)
                try check(action)
                try action.prepare(request)
                send(request) { continuation.resume(with: $0) }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
