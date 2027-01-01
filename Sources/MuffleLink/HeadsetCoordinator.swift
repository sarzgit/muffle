import BloodBridge
import BloodMuffle
import Foundation
import MuffleWire

/// A session owns exactly one coordinator, including while its initial metadata is still loading.
/// All admission checks and the final enqueue run synchronously on the channel's actor.
@MainActor
public final class HeadsetCoordinator {
    package typealias Completion = (Result<Packet?, Error>) -> Void
    typealias Send = (Request, @escaping Completion) -> Void
    typealias SendAuthorized = (Request, WriteAuthorization?, @escaping Completion) -> Void
    enum Refresh: CaseIterable { case live, battery, metadata }

    var send: Send?
    var sendAuthorized: SendAuthorized?
    var idle: () -> Bool = { true }
    var incompleteFrame: () -> Bool = { false }
    var onSample: ((Battery?) -> Void)?
    var onNoise: ((XM6Noise, Bool) -> Void)?
    // Only fresh firmware reports from this connection count, never the panel cache.
    private var liveFirmware: String?
    private(set) var restoreDisabled = false
    var supportsRestore: (XM6Noise) -> Bool = { _ in false }
    private var hardwareRestoreActive = false
    /// Injectable Blood restore planner hook (defaults to `muffle_session_plan_quick_listen_restore`)
    /// so tests can inject defective Blood plans and prove admission + restoration both reject them (A2-S2-07).
    package var bloodRestorePlanner: ((String, XM6Noise) -> muffle_core_session_QuickListenRestorePlan?)?

    func useHardwareRestorePolicy() {
        hardwareRestoreActive = true
        supportsRestore = { [weak self] report in
            // Verify the COMPLETE restoration plan BEFORE temporary Quick Listen activation (A2-S2-07).
            guard let self else { return false }
            return self.verifiedRestoreSteps(for: report, requireSupportCallback: false) != nil
        }
    }

    func bloodRestorePlan(firmware: String, report: XM6Noise) -> muffle_core_session_QuickListenRestorePlan? {
        if let bloodRestorePlanner {
            return bloodRestorePlanner(firmware, report)
        }
        let fwBytes = Array(firmware.utf8)
        return try? BloodRuntime.call {
            BloodRuntime.withNonNullInput(fwBytes) { fwPtr, fwLen in
                BloodRuntime.withNonNullInput(report.rawBody) { repPtr, repLen in
                    muffle_session_plan_quick_listen_restore(fwPtr, fwLen, repPtr, repLen)
                }
            }
        }
    }

    /// Independently derives expected restoration steps in pure Swift from raw 9-byte `XM6Noise`
    /// and verifies complete agreement with Blood `muffle_session_plan_quick_listen_restore`
    /// (kind, step_count, step1 mode/voice/level, step2 mode/voice/level) at BOTH admission and restore.
    func verifiedRestoreSteps(
        for original: XM6Noise,
        requireSupportCallback: Bool = true
    ) -> (ambientStep: NoiseControl?, finalStep: NoiseControl?)? {
        if requireSupportCallback {
            guard supportsRestore(original) else { return nil }
        }
        guard !restoreDisabled, let target = original.reproducible else { return nil }
        let ambient = NoiseControl(mode: .ambient, focusOnVoice: original.voice, ambientLevel: original.level)
        let expectedAmbient: NoiseControl? = ambient != HeadsetAction.temporary ? ambient : nil
        let expectedFinal: NoiseControl? = target.mode != .ambient ? target : nil

        if hardwareRestoreActive {
            guard let fw = liveFirmware, fw == "3.1.5",
                  let plan = bloodRestorePlan(firmware: fw, report: original) else {
                return nil
            }
            let expectedCount: UInt8 = (expectedAmbient != nil ? 1 : 0) + (expectedFinal != nil ? 1 : 0)
            guard plan.step_count == expectedCount else { return nil }
            if let expectedAmbient {
                let expectedVoiceByte: UInt8 = expectedAmbient.focusOnVoice ? 1 : 0
                guard plan.step1_mode == 2,
                      plan.step1_voice == expectedVoiceByte,
                      Int(plan.step1_level) == expectedAmbient.ambientLevel else { return nil }
                if let expectedFinal {
                    let finalMode: UInt8 = expectedFinal.mode == .off ? 0 : 1
                    guard plan.kind == 6,
                          plan.step2_mode == finalMode,
                          plan.step2_voice == 0,
                          Int(plan.step2_level) == expectedFinal.ambientLevel else { return nil }
                } else {
                    guard plan.kind == 5,
                          plan.step2_mode == 0,
                          plan.step2_voice == 0 else { return nil }
                }
            } else if let expectedFinal {
                let finalMode: UInt8 = expectedFinal.mode == .off ? 0 : 1
                guard plan.kind == 5,
                      plan.step1_mode == finalMode,
                      plan.step1_voice == 0,
                      Int(plan.step1_level) == expectedFinal.ambientLevel,
                      plan.step2_mode == 0,
                      plan.step2_voice == 0 else { return nil }
            } else {
                guard plan.kind == 4 else { return nil }
            }
        }
        return (expectedAmbient, expectedFinal)
    }

    func disableRestoration() {
        restoreDisabled = true
        hardwareRestoreActive = false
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
        guard !closed, send != nil || sendAuthorized != nil else { throw ActionFailure.unavailable }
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

    /// Fails any Scene or Quick Listen operation currently waiting for manual transactions
    /// to settle when a manual confirmation or transport integrity check fails (A3-S2-05),
    /// and reschedules any eligible deferred refreshes (A4-S2-07).
    func failWaiting(with error: ActionFailure) {
        guard let waiting = waitingForIdle else { return }
        waitingForIdle = nil
        intent = nil
        reservation = nil
        waiting.resume(throwing: error)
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

    func corruptFrame() {
        reservation?.invalidate(.malformed)
        failWaiting(with: .malformed)
    }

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
    func perform(
        _ request: Request,
        writeAuth: WriteAuthorization? = nil,
        for action: HeadsetAction
    ) async throws -> Packet? {
        try await withCheckedThrowingContinuation { continuation in
            do {
                guard sendAuthorized != nil || send != nil else { throw ActionFailure.unavailable }
                if request.reply == nil, writeAuth == nil { throw ActionFailure.malformed }
                try OpcodeGate.validate(request.body, for: .wh1000xm6)
                try check(action)
                try action.prepare(request)
                if let sendAuthorized {
                    sendAuthorized(request, writeAuth) { continuation.resume(with: $0) }
                } else if let send {
                    send(request) { continuation.resume(with: $0) }
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
