import BloodBridge
import BloodMuffle
import Foundation
@preconcurrency import IOBluetooth
import MuffleWire
import os

/// Raw bytes in and out, for diagnosing headset behaviour. Off by default: it records headset settings.
/// Turn on with `defaults write dev.sarzgit.muffle LogTraffic -bool true`, then read with
/// `log show --predicate 'subsystem == "dev.sarzgit.muffle"'`.
private let traffic = Logger(subsystem: "dev.sarzgit.muffle", category: "traffic")

func logTraffic(_ direction: String, _ bytes: [UInt8], defaults: UserDefaults = .standard,
                write: (String) -> Void = { traffic.notice("\($0, privacy: .public)") }) {
    guard defaults.bool(forKey: "LogTraffic") else { return }
    write("\(direction) \(hexString(bytes))")
}

private func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

public enum HeadsetError: Error, Equatable, Sendable, CustomStringConvertible {
    case noHeadphones
    case bluetoothDenied
    case busy
    case lockUnavailable
    case openFailed(Int32)
    /// The system reported success but returned no channel.
    case channelMissing
    case handshakeFailed
    /// Sony headphones Muffle can't control yet. The name is the model when the headphones reported
    /// it, otherwise the Bluetooth name. Older-protocol models are never opened.
    case notSupported(String)
    case timedOut
    case disconnected
    case refused(WireError)
    case notConfirmed

    package static let verifiedModelsMessage: String = {
        let names = DeviceProfile.known.filter { $0.status == .verified }.map(\.id)
        return "Verified on \(names.formatted(.list(type: .and)))."
    }()

    public var description: String {
        switch self {
        case .noHeadphones: return "No connected headphones with the control service. Connect them for audio first."
        case .bluetoothDenied:
            return "Bluetooth access is off for Muffle. Turn it on in System Settings > Privacy & Security > Bluetooth."
        case .lockUnavailable: return "Could not access Muffle's control lock in Application Support."
        case .busy: return "Another Muffle process (app or CLI) is already talking to the headphones."
        case .openFailed(let code):
            return String(format: "Couldn't open the control channel (0x%08X). Close other headphone apps "
                + "(including Sound Connect on your phone), "
                + "and check Bluetooth permission in System Settings > Privacy & Security.", UInt32(bitPattern: code))
        case .channelMissing: return "macOS reported the control channel open but returned no channel."
        case .handshakeFailed: return "The headphones didn't answer the handshake as expected."
        case .notSupported(let model): return "\(model) isn't supported yet. \(Self.verifiedModelsMessage)"
        case .timedOut: return "The headphones stopped answering."
        case .disconnected: return "The control channel closed."
        case .refused(let error): return "Refused by the safety gate: \(error)"
        case .notConfirmed: return "The headphones didn't confirm the change."
        }
    }
}

/// Bridges `IOBluetoothRFCOMMChannel` + `SessionChannelDelegate` into `SessionEngine`'s `RFCOMMChannelAdapter`.
@MainActor
private final class LiveRFCOMMChannelAdapter: RFCOMMChannelAdapter {
    let channelDelegate: SessionChannelDelegate
    init(channelDelegate: SessionChannelDelegate) {
        self.channelDelegate = channelDelegate
    }
    func writeAsync(_ ptr: UnsafeMutableRawPointer, length: UInt16, refcon: UnsafeMutableRawPointer) -> Int32 {
        guard let channel = channelDelegate.channel else { return kIOReturnNotOpen }
        return channel.writeAsync(ptr, length: length, refcon: refcon)
    }
    @discardableResult
    func closeChannel() -> Int32 {
        guard let channel = channelDelegate.channel else { return kIOReturnNotOpen }
        return channel.close()
    }
    func detachAndRelease(uncompletedTokens: [UInt]) {
        channelDelegate.detach(uncompletedTokens: uncompletedTokens)
    }
}

/// Main-actor owner interface driven by `SessionChannelDelegate` (implemented by `HeadsetSession`
/// in production and test harnesses for deterministic off-main delivery verification).
@MainActor
package protocol SessionChannelOwner: AnyObject {
    func handleChannelEvents(_ events: [SessionTransportEvent])
}

/// Stable, non-expiring `IOBluetoothRFCOMMChannelDelegate` backed by `StableChannelRelay` (A5-S2-05).
/// Installed once at `openRFCOMMChannelAsync` and strongly retained in `StableChannelRelay` until
/// the channel is closed AND all in-flight async write buffers have completed, eliminating any
/// unretained-delegate dangling race across off-main `HeadsetSession.deinit`.
///
/// All four IOBluetooth delegate callbacks enter a single lock-protected FIFO (`eventLock`) and
/// stay intact across `.openComplete` (never splitting the batch). Off-main data callbacks reserve
/// an ordered FIFO slot before copying payload bytes and drains only advance across contiguous
/// published entries (preserving exact arrival order across overlapping callbacks). Write
/// completions establish ownership at admission and deduplicate across both delegate and engine
/// queues until consumption, while pulled events retain the owner and atomically reconcile
/// mid-teardown orphan transitions (A-S5-58, A-S5-60, A-S5-61, A-S5-62, A-S5-63, A-S5-64, A-S5-66, A-S5-67).
package final class SessionChannelDelegate: NSObject, IOBluetoothRFCOMMChannelDelegate, StableChannelTarget, SessionExternalEventGate, @unchecked Sendable {
    package typealias MainScheduler = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

    private enum QueuedEventEntry {
        case pendingData(id: UInt64)
        case ready(SessionTransportEvent)
    }

    private struct EventQueueState {
        var entries: [QueuedEventEntry] = []
        var nextPendingDataID: UInt64 = 1
        var drainScheduled = false
        var detached = false
        var admissionEpoch: UInt64 = 0
        /// Number of main-thread or off-main `rfcommChannelData` invocations that have reserved an
        /// ordered slot before copying payload bytes and have not yet published their payload
        /// (A-S5-58, A-S5-66, A-S5-69, A-S5-70).
        var pendingDataCount = 0
        /// Active tokens whose first write completion has already been admitted into the FIFO (still
        /// sitting in `entries` OR already pulled into `SessionEngine.pendingTransportEvents`).
        /// Pruned against `writeTokenOwnership` under `eventLock` (bounded by `maxInFlight <= 32`)
        /// so cross-queue duplicate failures never disrupt a healthy session (A-S5-64, N-S5-17-01).
        var admittedWriteTokens: Set<UInt> = []
        var writeTokenOwnership: (@Sendable (UInt) -> PendingChannelWrites.WriteTokenOwnership)?
        var beforePublishOffMainDataForTest: (@Sendable () -> Void)?
        var beforePublishOffMainDataSlotForTest: (@Sendable (UInt64) -> Void)?
        var inSyncWriteSubmission = false
        var offMainRaceError: HeadsetError?
    }

    package let relay = StableChannelRelay()
    let lock = ChannelLock()
    nonisolated(unsafe) package weak var session: (any SessionChannelOwner)?
    nonisolated(unsafe) var channel: IOBluetoothRFCOMMChannel?
    /// Thread-safe ownership predicate wired to `PendingChannelWrites.tokenOwnership` so unowned
    /// future tokens, cross-session tokens, and duplicate failures are dropped at admission while
    /// mid-teardown detached tokens reconcile atomically on the relay (A2-S2-10, A-S5-63, A-S5-64, A-S5-67).
    nonisolated package var writeTokenOwnership: (@Sendable (UInt) -> PendingChannelWrites.WriteTokenOwnership)? {
        get { eventLock.withLock { $0.writeTokenOwnership } }
        set { eventLock.withLock { $0.writeTokenOwnership = newValue } }
    }
    /// Deterministic test barrier invoked on off-main threads after reserving an ordered slot and
    /// copying bytes, before publishing into `eventLock.entries` (A-S5-58).
    nonisolated package var beforePublishOffMainDataForTest: (@Sendable () -> Void)? {
        get { eventLock.withLock { $0.beforePublishOffMainDataForTest } }
        set { eventLock.withLock { $0.beforePublishOffMainDataForTest = newValue } }
    }
    /// Deterministic per-slot test barrier passing the monotonic reserved slot ID (`1, 2, ...`) so
    /// tests can hold overlapping off-main callbacks deterministically (A-S5-66).
    nonisolated package var beforePublishOffMainDataSlotForTest: (@Sendable (UInt64) -> Void)? {
        get { eventLock.withLock { $0.beforePublishOffMainDataSlotForTest } }
        set { eventLock.withLock { $0.beforePublishOffMainDataSlotForTest = newValue } }
    }
    private let eventLock = OSAllocatedUnfairLock<EventQueueState>(initialState: EventQueueState())
    private let scheduleOffMain: MainScheduler

    nonisolated private static func defaultScheduleOffMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(work)
        }
    }

    package init(scheduleOffMain: @escaping MainScheduler = SessionChannelDelegate.defaultScheduleOffMain) {
        self.scheduleOffMain = scheduleOffMain
        super.init()
    }

    @MainActor
    package func attachToActiveLifecycle() {
        relay.attach(target: self, retaining: self)
    }

    nonisolated package func detach(uncompletedTokens: [UInt], channelAlreadyClosed: Bool = false) {
        // Mark detached and discard stale buffered/pending data immediately while retaining queued
        // writeComplete / openComplete / closed events so detached relay reconciliation drains cleanly.
        let shouldSchedule = eventLock.withLock { state -> Bool in
            state.detached = true
            state.admittedWriteTokens.removeAll()
            state.entries.removeAll { entry in
                switch entry {
                case .pendingData, .ready(.data): return true
                case .ready: return false
                }
            }
            state.admissionEpoch &+= 1
            if !state.drainScheduled, case .ready = state.entries.first {
                state.drainScheduled = true
                return true
            }
            return false
        }
        relay.beginDetachedDrain(
            uncompletedTokens: uncompletedTokens,
            channelAlreadyClosed: channelAlreadyClosed
        )
        if shouldSchedule {
            scheduleOffMain {
                self.drainEventsOnMain(fromScheduledDrain: true)
            }
        }
    }

    nonisolated private func pruneAdmittedWriteTokens(_ state: inout EventQueueState) {
        guard !state.admittedWriteTokens.isEmpty else { return }
        guard let ownershipFn = state.writeTokenOwnership else {
            state.admittedWriteTokens.removeAll()
            return
        }
        state.admittedWriteTokens = state.admittedWriteTokens.filter { ownershipFn($0) == .active }
    }

    nonisolated private func drainContiguousReadyPrefix(_ state: inout EventQueueState) -> [SessionTransportEvent] {
        var readyCount = 0
        while readyCount < state.entries.count {
            if case .ready = state.entries[readyCount] {
                readyCount += 1
            } else {
                break
            }
        }
        guard readyCount > 0 else { return [] }
        var out: [SessionTransportEvent] = []
        out.reserveCapacity(readyCount)
        for i in 0..<readyCount {
            if case .ready(let ev) = state.entries[i] {
                out.append(ev)
            }
        }
        state.entries.removeFirst(readyCount)
        return out
    }

    nonisolated private func hasOwnedTerminalEvent(in state: EventQueueState) -> Bool {
        var consumedTokens: Set<UInt> = []
        for entry in state.entries {
            guard case .ready(let event) = entry else { continue }
            switch event {
            case .channelClosed:
                return true
            case .writeComplete(let token, let status):
                guard token != 0, !consumedTokens.contains(token) else { continue }
                guard (state.writeTokenOwnership?(token) ?? .unowned) == .active else { continue }
                consumedTokens.insert(token)
                if status != 0 { return true }
            case .data, .openComplete:
                break
            }
        }
        return false
    }

    // MARK: - SessionExternalEventGate (A-S5-58, A-S5-61, A-S5-62, A-S5-63, A-S5-64, A-S5-66, A-S5-67)

    @MainActor
    package var hasPendingTerminalEvent: Bool {
        if relay.isDetached { return true }
        return eventLock.withLock { state in
            state.detached || hasOwnedTerminalEvent(in: state)
        }
    }

    @MainActor
    package var hasPendingAdmittedData: Bool {
        eventLock.withLock { state in
            guard !state.detached else { return false }
            if state.pendingDataCount > 0 { return true }
            return state.entries.contains { entry in
                switch entry {
                case .pendingData, .ready(.data): return true
                case .ready: return false
                }
            }
        }
    }

    @MainActor
    package func consumeRelayLifecycleBeforeEngine(_ event: SessionTransportEvent) -> Bool {
        switch event {
        case .data:
            return relay.isDetached
        case .openComplete(let error):
            guard relay.isDetached else { return false }
            handleDetachedOpenCompleteOnMain(error)
            return true
        case .writeComplete(let token, _):
            let (detachedNow, _) = relay.handleWriteComplete(token: token)
            if detachedNow { return true }
            if (writeTokenOwnership?(token) ?? .unowned) == .detachedFromInstance {
                // Active slot transferred into orphan storage on this instance during teardown
                // before `beginDetachedDrain` published `detached = true`: reconcile atomically
                // on the relay so the token is never orphaned or stranded (A-S5-63, A-S5-67).
                _ = relay.recordWriteCompleteDuringOwnerDeinit(token: token)
                return true
            }
            return false
        case .channelClosed:
            // Latch `relay.channelClosed = true` across attached->detached transitions (A6-S2-04);
            // returns `true` iff already detached (handled exclusively by the relay).
            return relay.handleChannelClosedOnMain()
        }
    }

    @MainActor
    package func reconcileDetachedWriteCompletion(token: UInt) {
        let (detachedNow, _) = relay.handleWriteComplete(token: token)
        if !detachedNow {
            _ = relay.recordWriteCompleteDuringOwnerDeinit(token: token)
        }
    }

    @MainActor
    private func handleDetachedOpenCompleteOnMain(_ error: IOReturn) {
        if error == kIOReturnSuccess {
            let rc = channel?.close() ?? kIOReturnNotOpen
            if rc == kIOReturnSuccess || rc == kIOReturnNotOpen {
                _ = relay.handleChannelClosedOnMain()
            }
        } else {
            _ = relay.handleChannelClosedOnMain()
        }
    }

    @MainActor
    private func reconcileWithoutOwnerOnMain(_ events: [SessionTransportEvent]) {
        for event in events {
            switch event {
            case .data:
                break
            case .openComplete(let error):
                if relay.isDetached {
                    handleDetachedOpenCompleteOnMain(error)
                }
            case .writeComplete(let token, _):
                let (detachedNow, _) = relay.handleWriteComplete(token: token)
                if !detachedNow {
                    // Owner's weak reference zeroed during off-main teardown before `beginDetachedDrain`
                    // published `detached = true`: atomically reconcile on the relay (A6-S2-03, N6-S2-01, A-S5-63).
                    _ = relay.recordWriteCompleteDuringOwnerDeinit(token: token)
                }
            case .channelClosed:
                _ = relay.handleChannelClosedOnMain()
            }
        }
    }

    @MainActor
    package func pullPendingTransportEvents() -> (events: [SessionTransportEvent], admissionEpoch: UInt64, ownerRetain: AnyObject?) {
        // Capture strong owner reference ONCE before pulling and return it so the caller can
        // keep the owner alive across pulled-event consumption (A-S5-63, A-S5-66).
        let strongOwner = session
        let (drained, epoch) = eventLock.withLock { state -> ([SessionTransportEvent], UInt64) in
            let ready = drainContiguousReadyPrefix(&state)
            return (ready, state.admissionEpoch)
        }
        guard !drained.isEmpty else { return ([], epoch, nil) }
        if strongOwner == nil || relay.isDetached {
            reconcileWithoutOwnerOnMain(drained)
            return ([], epoch, nil)
        }
        return (drained, epoch, strongOwner)
    }

    @MainActor
    package func beginRequestSubmission(expectedEpoch: UInt64) -> HeadsetError? {
        if relay.isDetached { return .disconnected }
        return eventLock.withLock { state in
            if state.detached || hasOwnedTerminalEvent(in: state) {
                return .disconnected
            }
            let hasData = state.entries.contains { entry in
                switch entry {
                case .pendingData, .ready(.data): return true
                case .ready: return false
                }
            }
            if state.pendingDataCount > 0 || hasData || state.admissionEpoch != expectedEpoch {
                return .notConfirmed
            }
            state.inSyncWriteSubmission = true
            state.offMainRaceError = nil
            return nil
        }
    }

    @MainActor
    package func endRequestSubmission() -> HeadsetError? {
        eventLock.withLock { state in
            state.inSyncWriteSubmission = false
            let err = state.offMainRaceError
            state.offMainRaceError = nil
            return err
        }
    }

    @MainActor
    private func drainEventsOnMain(fromScheduledDrain: Bool) {
        // Retain strong owner reference across the entire collection + delivery (A-S5-63).
        let strongOwner = session
        let drained = eventLock.withLock { state -> [SessionTransportEvent] in
            if fromScheduledDrain {
                state.drainScheduled = false
            }
            return drainContiguousReadyPrefix(&state)
        }
        guard !drained.isEmpty else { return }
        if let strongOwner, !relay.isDetached {
            // Deliver the ENTIRE intact FIFO batch (including `.openComplete`) without splitting (A-S5-61).
            strongOwner.handleChannelEvents(drained)
        } else {
            reconcileWithoutOwnerOnMain(drained)
        }
    }

    nonisolated private func enqueueDelegateEvent(
        _ event: SessionTransportEvent,
        bumpsAdmissionEpoch: Bool,
        offMainRaceError: HeadsetError?
    ) {
        if Thread.isMainThread {
            let hasReadyPrefix = eventLock.withLock { state -> Bool in
                state.entries.append(.ready(event))
                if bumpsAdmissionEpoch {
                    state.admissionEpoch &+= 1
                }
                if case .ready = state.entries.first { return true }
                return false
            }
            if hasReadyPrefix {
                MainActor.assumeIsolated {
                    self.drainEventsOnMain(fromScheduledDrain: false)
                }
            }
            return
        }
        let shouldSchedule = eventLock.withLock { state -> Bool in
            state.entries.append(.ready(event))
            if bumpsAdmissionEpoch {
                state.admissionEpoch &+= 1
            }
            if state.inSyncWriteSubmission, let err = offMainRaceError {
                if err == .disconnected {
                    state.offMainRaceError = .disconnected
                } else if state.offMainRaceError == nil {
                    state.offMainRaceError = err
                }
            }
            if state.drainScheduled {
                return false
            }
            guard case .ready = state.entries.first else {
                return false
            }
            state.drainScheduled = true
            return true
        }
        if shouldSchedule {
            scheduleOffMain {
                self.drainEventsOnMain(fromScheduledDrain: true)
            }
        }
    }

    @MainActor
    package func closeStableChannel() -> Int32 {
        guard let channel else { return kIOReturnNotOpen }
        return channel.close()
    }

    @MainActor
    package func clearStableDelegate() {
        channel?.setDelegate(nil)
        channel = nil
        writeTokenOwnership = nil
    }

    @MainActor
    package func releaseStableLock() {
        lock.release()
    }

    nonisolated package func rfcommChannelData(
        _ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int
    ) {
        guard !relay.isDetached, let dataPointer, dataLength > 0 else { return }
        let onMain = Thread.isMainThread
        // Reserve an ordered FIFO slot BEFORE copying payload bytes on BOTH main and off-main threads
        // so mixed-thread and overlapping off-main callbacks can never reverse arrival order and a
        // callback paused before publishing cannot appear fresh after an intervening commit
        // (A-S5-58, A-S5-66, A-S5-69, A-S5-70).
        let (reservedSlotID, slotHook, legacyHook) = eventLock.withLock { state -> (UInt64?, (@Sendable (UInt64) -> Void)?, (@Sendable () -> Void)?) in
            guard !state.detached else { return (nil, nil, nil) }
            let slotID = state.nextPendingDataID
            state.nextPendingDataID &+= 1
            state.entries.append(.pendingData(id: slotID))
            state.pendingDataCount += 1
            state.admissionEpoch &+= 1
            if !onMain && state.inSyncWriteSubmission && state.offMainRaceError == nil {
                state.offMainRaceError = .notConfirmed
            }
            return (slotID, state.beforePublishOffMainDataSlotForTest, state.beforePublishOffMainDataForTest)
        }
        guard let slotID = reservedSlotID else { return }
        let bytes = Array(UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        slotHook?(slotID)
        if !onMain {
            legacyHook?()
        }
        enum PublishAction {
            case none
            case drainOnMainNow
            case scheduleOffMainDrain
        }
        let action: PublishAction = eventLock.withLock { state in
            state.pendingDataCount = max(0, state.pendingDataCount - 1)
            let idx = state.entries.firstIndex { entry in
                if case .pendingData(let id) = entry, id == slotID { return true }
                return false
            }
            if state.detached {
                if let idx { state.entries.remove(at: idx) }
                return .none
            }
            guard let idx else { return .none }
            state.entries[idx] = .ready(.data(bytes))
            state.admissionEpoch &+= 1
            if !onMain && state.inSyncWriteSubmission && state.offMainRaceError == nil {
                state.offMainRaceError = .notConfirmed
            }
            guard case .ready = state.entries.first else {
                return .none
            }
            if onMain {
                return .drainOnMainNow
            }
            if state.drainScheduled {
                return .none
            }
            state.drainScheduled = true
            return .scheduleOffMainDrain
        }
        switch action {
        case .none:
            return
        case .drainOnMainNow:
            MainActor.assumeIsolated {
                self.drainEventsOnMain(fromScheduledDrain: false)
            }
        case .scheduleOffMainDrain:
            scheduleOffMain {
                self.drainEventsOnMain(fromScheduledDrain: true)
            }
        }
    }

    nonisolated package func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        enqueueDelegateEvent(.openComplete(error), bumpsAdmissionEpoch: false, offMainRaceError: nil)
    }

    nonisolated package func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        enqueueDelegateEvent(.channelClosed, bumpsAdmissionEpoch: true, offMainRaceError: .disconnected)
    }

    nonisolated package func rfcommChannelWriteComplete(
        _ rfcommChannel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status error: IOReturn
    ) {
        let token = refcon.map { UInt(bitPattern: $0) } ?? 0
        let (handledAsDetached, _) = relay.handleWriteComplete(token: token)
        if handledAsDetached { return }
        guard token != 0 else { return }

        switch writeTokenOwnership?(token) ?? .unowned {
        case .unowned:
            // Unallocated future token, retired token, or another session's token: drop at
            // admission so it can never collide with a future allocation, touch another relay's
            // orphan, or disconnect a healthy session (A2-S2-10, A-S5-64, A-S5-67).
            return
        case .detachedFromInstance:
            // Genuine token already transferred to orphan storage on this instance during teardown
            // before `beginDetachedDrain` published `detached = true`: reconcile atomically (A6-S2-03, A-S5-63, A-S5-67).
            _ = relay.recordWriteCompleteDuringOwnerDeinit(token: token)
            return
        case .active:
            break
        }

        enum EnqueueAction {
            case ignored
            case drainOnMainNow
            case scheduleOffMainDrain
            case reconcileDetached
        }
        let onMain = Thread.isMainThread
        let action: EnqueueAction = eventLock.withLock { state in
            if state.detached {
                return .reconcileDetached
            }
            pruneAdmittedWriteTokens(&state)
            if state.admittedWriteTokens.contains(token) {
                return .ignored
            }
            switch state.writeTokenOwnership?(token) ?? .unowned {
            case .unowned:
                return .ignored
            case .detachedFromInstance:
                return .reconcileDetached
            case .active:
                break
            }
            state.admittedWriteTokens.insert(token)
            state.entries.append(.ready(.writeComplete(token: token, status: error)))
            if error != 0 {
                state.admissionEpoch &+= 1
                if !onMain && state.inSyncWriteSubmission {
                    state.offMainRaceError = .disconnected
                }
            }
            if onMain {
                if case .ready = state.entries.first {
                    return .drainOnMainNow
                }
                return .ignored
            }
            if state.drainScheduled {
                return .ignored
            }
            guard case .ready = state.entries.first else {
                return .ignored
            }
            state.drainScheduled = true
            return .scheduleOffMainDrain
        }
        switch action {
        case .ignored:
            return
        case .reconcileDetached:
            let (detachedNow, _) = relay.handleWriteComplete(token: token)
            if !detachedNow {
                _ = relay.recordWriteCompleteDuringOwnerDeinit(token: token)
            }
        case .drainOnMainNow:
            MainActor.assumeIsolated {
                self.drainEventsOnMain(fromScheduledDrain: false)
            }
        case .scheduleOffMainDrain:
            scheduleOffMain {
                self.drainEventsOnMain(fromScheduledDrain: true)
            }
        }
    }
}

/// One open control channel: RFCOMM bytes in and out, driven by `SessionEngine`.
///
/// Everything runs on the main actor. IOBluetooth calls the delegate on the run loop of the thread
/// that opened the channel, which is the main thread here, so callbacks, timers and requests are
/// naturally serialized. Callback bytes are copied before the callback returns.
@MainActor
public final class HeadsetSession: NSObject, SessionChannelOwner {
    public var state: HeadsetState { engine.state }
    public let deviceName: String
    public let address: String
    /// The model's command profile. `discovery` until the headphones have identified themselves.
    public var profile: DeviceProfile { engine.profile }
    /// True iff a verified, non-malformed live raw noise observation backs `state.noise` (A8-S2-02).
    public var hasVerifiedLiveNoise: Bool { engine.hasVerifiedLiveNoise }
    /// Verified raw noise bytes from this connection for CLI setting inheritance (A8-S2-02).
    public var latestRawNoiseBody: [UInt8]? { engine.latestRawNoiseBody }

    /// Called whenever `state` changes, from replies or notifications.
    public var onStateChange: ((HeadsetState) -> Void)? {
        get { engine.onStateChange }
        set { engine.onStateChange = newValue }
    }
    /// Called once when the channel closes or breaks. The session is finished after this.
    public var onClose: ((HeadsetError) -> Void)? {
        get { engine.onClose }
        set { engine.onClose = newValue }
    }

    public var coordinator: HeadsetCoordinator? { engine.control }

    private let device: IOBluetoothDevice
    private let channelID: BluetoothRFCOMMChannelID
    /// Stable delegate owning the channel and lock across submission through final completion (A5-S2-05).
    private let channelDelegate = SessionChannelDelegate()
    private let channelAdapter: LiveRFCOMMChannelAdapter
    private let engine: SessionEngine
    private var opening: CheckedContinuation<OpenOutcome, Never>?
    private var drainingOpen = false
    private var openInProgress = false
    private enum OpenOutcome {
        case completed(IOReturn)
        case timedOut
        case missingChannel
    }
    private static var draining: [ObjectIdentifier: HeadsetSession] = [:]
    static let drainTimeout: Duration = .seconds(20)
    static let failedOpenDrainTimeout: Duration = .seconds(3)
    static let openTimeout: Duration = .seconds(10)

    private init(device: IOBluetoothDevice, channel: BluetoothRFCOMMChannelID) {
        self.device = device
        self.channelID = channel
        self.deviceName = device.name ?? "Headphones"
        self.address = device.addressString ?? ""
        self.channelAdapter = LiveRFCOMMChannelAdapter(channelDelegate: channelDelegate)
        self.engine = SessionEngine(profile: .discovery, drainTimeout: Self.failedOpenDrainTimeout)
        super.init()
        let writes = self.engine.pendingWrites
        self.channelDelegate.session = self
        self.channelDelegate.writeTokenOwnership = { token in
            writes.tokenOwnership(token)
        }
        self.engine.externalEventGate = self.channelDelegate
        self.engine.onChannelOpenComplete = { [weak self] status in
            self?.handleChannelOpenComplete(status: status)
        }
        self.engine.onBeforeChannelClosed = { [weak self] in
            guard let self else { return false }
            if self.drainingOpen {
                self.finishDraining()
                return true
            }
            self.opened(.completed(kIOReturnNotOpen))
            return false
        }
        self.engine.onBeginWriteDrain = { [weak self] in
            guard let self else { return }
            Self.draining[ObjectIdentifier(self)] = self
        }
        self.engine.onDrainedClose = { [weak self] in
            guard let self else { return }
            Self.draining[ObjectIdentifier(self)] = nil
        }
    }

    deinit {
        // Synchronously detach uncompleted buffers and mark the stable delegate detached BEFORE
        // returning (zero unretained-delegate dangling window and ChannelLock releases only after
        // channel.close() on the main actor) (A4-S2-06, A5-S2-05).
        let orphaned = engine.pendingWrites.detachUncompletedForDeinit()
        channelDelegate.detach(uncompletedTokens: orphaned)
    }

    /// Defense-in-depth pre-open validation: requires live `.v2` family AND exact matching channel ID.
    package static func validatePreOpen(
        family: HeadphoneFinder.Family,
        expectedChannel: BluetoothRFCOMMChannelID
    ) -> Bool {
        guard case .v2(let liveChannel) = family else { return false }
        return liveChannel == expectedChannel
    }

    /// Finds the connected headphones, opens the control channel, identifies the model and reads
    /// everything its profile allows.
    public static func open(device: IOBluetoothDevice? = nil, forPanel: Bool = false) async throws -> HeadsetSession {
        try await open(device: device, mode: forPanel ? .panel : .full)
    }

    package static func openForProbe() async throws -> HeadsetSession {
        try await open(device: nil, mode: .probe)
    }

    private enum OpenMode { case panel, full, probe }

    private static func open(device: IOBluetoothDevice?, mode: OpenMode) async throws -> HeadsetSession {
        guard await BluetoothPermission.ensure() == .allowed else { throw HeadsetError.bluetoothDenied }
        let devices = device.map { $0.isConnected() ? [$0] : [] } ?? HeadphoneFinder.connectedAudioDevices()
        return try await HeadphoneFinder.firstAvailable(
            devices.map { ($0, HeadphoneFinder.family(of: $0)) },
            name: { $0.name ?? "These headphones" }, resolve: HeadphoneFinder.resolve
        ) { device, channel in
            if !Self.draining.isEmpty { await Self.waitForDrains() }
            let session = HeadsetSession(device: device, channel: channel)
            do {
                try await session.openChannel()
                try await session.engine.identify()
                switch mode {
                case .full: try await session.engine.refresh()
                case .panel: try await session.engine.refreshForPanel(address: session.address)
                case .probe: break
                }
                return session
            } catch {
                session.close()
                throw error
            }
        }
    }

    private func openChannel() async throws {
        // Bound unresolved orphan buffer retention across repeated disconnects (A3-S2-08).
        guard !PendingChannelWrites.isOrphanStorageExhausted else {
            throw HeadsetError.openFailed(kIOReturnNoResources)
        }
        // Recheck live service records AFTER waiting for drains: reject legacy devices AND stale channel IDs.
        guard Self.validatePreOpen(family: HeadphoneFinder.family(of: device), expectedChannel: channelID) else {
            throw HeadsetError.notSupported(deviceName)
        }
        try channelDelegate.lock.acquire()
        channelDelegate.attachToActiveLifecycle()
        openInProgress = true
        defer { openInProgress = false }

        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.openTimeout)
            self?.opened(.timedOut)
        }
        let outcome = await withCheckedContinuation { continuation in
            opening = continuation
            var handle: IOBluetoothRFCOMMChannel?
            let started = device.openRFCOMMChannelAsync(&handle, withChannelID: channelID, delegate: channelDelegate)
            if let handle { channelDelegate.channel = handle }
            if started != kIOReturnSuccess {
                opened(.completed(started))
            } else if channelDelegate.channel == nil {
                opened(.missingChannel)
            } else if channelDelegate.channel?.isOpen() == true {
                opened(.completed(kIOReturnSuccess))
            }
        }
        timeout.cancel()

        if engine.closed {
            channelDelegate.detach(uncompletedTokens: [])
            throw HeadsetError.disconnected
        }
        switch outcome {
        case .missingChannel:
            channelDelegate.detach(uncompletedTokens: [])
            throw HeadsetError.channelMissing
        case .timedOut:
            if channelDelegate.channel == nil {
                channelDelegate.detach(uncompletedTokens: [])
            } else {
                abandonOpen(.openFailed(kIOReturnTimeout))
            }
            throw HeadsetError.openFailed(kIOReturnTimeout)
        case .completed(let status) where status != kIOReturnSuccess:
            if channelDelegate.channel == nil {
                channelDelegate.detach(uncompletedTokens: [])
            } else {
                abandonOpen(.openFailed(status), drainFor: Self.failedOpenDrainTimeout)
            }
            throw HeadsetError.openFailed(status)
        case .completed:
            break
        }

        engine.attachChannel(channelAdapter)
    }

    private func opened(_ outcome: OpenOutcome) {
        opening?.resume(returning: outcome)
        opening = nil
    }

    private func abandonOpen(_ reason: HeadsetError, drainFor: Duration = drainTimeout) {
        guard !engine.closed else { return }
        drainingOpen = true
        Self.draining[ObjectIdentifier(self)] = self
        engine.finish(reason, allowDetach: false)
        _ = channelDelegate.channel?.close()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: drainFor)
            self?.finishDraining()
        }
    }

    public static func waitForDrains() async {
        let deadline = ContinuousClock.now + drainTimeout + .seconds(1)
        while !draining.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func finishDraining() {
        guard drainingOpen else { return }
        drainingOpen = false
        let orphaned = engine.pendingWrites.finalizeAfterChannelClosed()
        channelDelegate.detach(uncompletedTokens: orphaned)
        Self.draining[ObjectIdentifier(self)] = nil
    }

    // MARK: - Requests and Setters (all routed through shared SessionEngine)

    @discardableResult
    public func perform(_ request: Request) async throws -> Packet? {
        try await engine.performRead(request)
    }

    package func verifiedRefreshReads() throws -> [Request] {
        try engine.verifiedRefreshReads()
    }

    public func refresh() async throws { try await engine.refresh() }
    public func refreshLive() async throws { try await engine.refreshLive() }
    public func refreshBattery() async throws { try await engine.refreshBattery() }

    public func setNoise(_ target: NoiseControl) async throws {
        try await engine.setNoise(target)
    }

    public func setNoise(_ target: NoiseControl, inheritsLevel: Bool) async throws {
        try await engine.setNoise(target, inheritsLevel: inheritsLevel)
    }

    public func captureNoiseAdmission(target: NoiseControl, inheritsLevel: Bool) -> ControlAdmissionToken? {
        engine.captureNoiseAdmission(target: target, inheritsLevel: inheritsLevel)
    }

    public func setNoise(_ target: NoiseControl, inheritsLevel: Bool, admission: ControlAdmissionToken) async throws {
        try await engine.setNoise(target, inheritsLevel: inheritsLevel, admission: admission)
    }

    package static func presetCode(_ text: String, capability: EqualizerCapability?) -> UInt8? {
        CLICommandGuard.resolvePreset(text, capability: capability)
    }

    public func captureEQAdmission(for preset: UInt8, manualCurve: [Int]? = nil) -> EQAdmissionToken? {
        engine.captureEQAdmission(for: preset, manualCurve: manualCurve)
    }

    public func selectPreset(_ code: UInt8) async throws {
        try await engine.selectPreset(code)
    }

    public func selectPreset(_ code: UInt8, admission: EQAdmissionToken) async throws {
        try await engine.selectPreset(code, admission: admission)
    }

    public func setManualCurve(_ decibels: [Int]) async throws {
        try await engine.setManualCurve(decibels)
    }

    public func setManualCurve(_ decibels: [Int], admission: EQAdmissionToken) async throws {
        try await engine.setManualCurve(decibels, admission: admission)
    }

    public func setDSEE(_ enabled: Bool) async throws {
        try await engine.setDSEE(enabled)
    }

    public func captureDSEEAdmission() -> ControlAdmissionToken? {
        engine.captureDSEEAdmission()
    }

    public func setDSEE(_ enabled: Bool, admission: ControlAdmissionToken) async throws {
        try await engine.setDSEE(enabled, admission: admission)
    }

    public func close() {
        finish(.disconnected)
    }

    public var isClosed: Bool { engine.closed }

    static func confirmsNoise(_ body: [UInt8], target: NoiseControl, profile: DeviceProfile, latest: HeadsetState) -> Bool {
        SessionEngine.confirmsNoise(body, target: target, profile: profile, latest: latest)
    }

    static func matches(_ actual: NoiseControl, _ target: NoiseControl) -> Bool {
        SessionEngine.matches(actual, target)
    }

    private func finish(_ reason: HeadsetError) {
        opened(.completed(kIOReturnAborted))
        engine.finish(reason, allowDetach: !openInProgress)
    }

    package func handleChannelEvents(_ events: [SessionTransportEvent]) {
        // Forward the ENTIRE FIFO batch (data, openComplete, writeComplete, channelClosed) atomically
        // to SessionEngine without splitting on openComplete or channelClosed (A-S5-61).
        engine.enqueueExternalEvents(events)
    }

    private func handleChannelOpenComplete(status error: IOReturn) {
        if drainingOpen {
            if error == kIOReturnSuccess { _ = channelDelegate.channel?.close() } else { finishDraining() }
            return
        }
        opened(.completed(error))
    }
}

/// Checks both the fresh read and the latest state, which may already include a newer notification.
struct ULTEqualizerEdit {
    let preset: UInt8
    let bands: [Int]?
    let droppedFrames: Int

    private func intact(_ link: Conversation) -> Bool {
        !link.isBroken && !link.incompleteFrame && link.droppedFrames == droppedFrames
    }

    private func report(_ packet: Packet?) -> EqualizerSetting? {
        guard let packet, packet.kind == .command, packet.opcode == 0x57 else { return nil }
        return EqualizerSetting(body: packet.body, center: 10, layout: .ultSixBand)
    }

    func command(after reply: Packet?, state: HeadsetState, link: Conversation) throws -> [UInt8] {
        let current = report(reply)
        let safe = (try? BloodRuntime.call {
            muffle_session_ult_edit_is_safe(
                UInt64(droppedFrames),
                UInt64(link.droppedFrames),
                link.incompleteFrame ? 1 : 0,
                link.isBroken ? 1 : 0,
                current?.ultMode != nil ? 1 : 0,
                current?.ultMode ?? 255,
                state.equalizer?.ultMode != nil ? 1 : 0,
                state.equalizer?.ultMode ?? 255
            ) == 1
        }) ?? false
        guard safe, link.pendingCount == 0, let current,
              let mode = current.ultMode, state.equalizer == current else {
            throw HeadsetError.notConfirmed
        }
        guard state.equalizerCapability?.presets.contains(where: { $0.code == preset }) == true,
              let command = Equalizer.ultCommand(preset: preset, bands: bands, mode: mode) else {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        return command
    }

    func confirmed(_ reply: Packet?, state: HeadsetState, mode: UInt8, link: Conversation) -> Bool {
        guard intact(link), let value = report(reply), value == state.equalizer,
              value.ultMode == mode, value.preset == preset else {
            return false
        }
        return bands == nil || value.bands == bands
    }
}

/// Caches static per-headset metadata (EQ preset table, band frequencies, firmware) so repeat panel
/// opens skip the largest Bluetooth reads before showing controls, then refresh them in the background.
struct StaticHeadsetCache: Codable, Equatable {
    var equalizerCapability: EqualizerCapability?
    var bandFrequencies: [Int]?
    var firmware: String?

    private static func key(address: String, profileID: String) -> String {
        "StaticHeadsetCache.v1.\(address).\(profileID)"
    }

    static func load(
        address: String, profile: DeviceProfile, needsFrequencies: Bool, defaults: UserDefaults = .standard
    ) -> StaticHeadsetCache? {
        guard !address.isEmpty, let layout = profile.equalizer else { return nil }
        guard let data = defaults.data(forKey: key(address: address, profileID: profile.id)),
              let cached = try? JSONDecoder().decode(StaticHeadsetCache.self, from: data)
        else { return nil }
        guard let capability = cached.equalizerCapability, capability.bandCount == layout.bandCount,
              capability.levelSteps == Int(layout.maxLevel) + 1 else { return nil }
        if needsFrequencies, cached.bandFrequencies?.count != layout.bandCount { return nil }
        return cached
    }

    static func save(state: HeadsetState, address: String, profile: DeviceProfile, defaults: UserDefaults = .standard) {
        guard !address.isEmpty, let capability = state.equalizerCapability else { return }
        let entry = StaticHeadsetCache(
            equalizerCapability: capability,
            bandFrequencies: state.bandFrequencies,
            firmware: state.firmware
        )
        if let data = try? JSONEncoder().encode(entry) {
            defaults.set(data, forKey: key(address: address, profileID: profile.id))
        }
    }
}
