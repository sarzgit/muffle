import Foundation
import os

/// Minimal channel abstraction managed by `StableChannelRelay` across active life, clean close,
/// failed close, unsolicited close, and abrupt off-main owner destruction (A4-S2-06, A5-S2-05).
/// Implemented by BOTH production `IOBluetoothRFCOMMChannel` (via `SessionChannelDelegate`) AND
/// test channels (`FakeStableChannel`) so tests exercise the exact production delegate lifetime.
@MainActor
package protocol StableChannelTarget: AnyObject {
    @discardableResult
    func closeStableChannel() -> Int32
    func clearStableDelegate()
    func releaseStableLock()
}

/// Stable, non-expiring delegate lifecycle coordinator retained strongly in `ActiveRelayRegistry`
/// from channel attachment through final completion + confirmed close (A5-S2-05).
///
/// Guarantees:
/// - The delegate object installed on `IOBluetoothRFCOMMChannel` (which does NOT retain its
///   delegate) stays strongly alive across owner destruction on ANY thread with ZERO async
///   delegate-swap race window.
/// - `beginDetachedDrain(uncompletedTokens:)` transitions state synchronously under `stateLock`
///   inside owner `deinit`, so a `writeComplete` callback arriving 1 ns later (before any
///   main-queue cleanup runs) immediately drains `PendingChannelWrites.completeDetached(token:)`.
/// - `ChannelLock` is released ONLY AFTER `closeStableChannel()` executes on `@MainActor`.
/// - If `closeStableChannel()` returns a non-terminal error, the relay stays strongly retained
///   and keeps the delegate installed until `handleChannelClosedOnMain()` arrives and all
///   detached write tokens drain.
package final class StableChannelRelay: @unchecked Sendable {
    private static let kIOReturnSuccessCode: Int32 = 0
    // kIOReturnNotOpen = (0xE00002CD) as signed Int32
    private static let kIOReturnNotOpenCode: Int32 = Int32(bitPattern: 0xE000_02CD)

    private struct State {
        var attached = false
        var detached = false
        var channelClosed = false
        var lockReleased = false
        var pendingDetachedTokens: Set<UInt> = []
        /// Completions that arrived during the brief off-main owner-destruction window where
        /// `weak var session` became `nil` before `HeadsetSession.deinit` called `beginDetachedDrain`
        /// (A6-S2-03, N6-S2-01).
        var preDetachedCompletedTokens: Set<UInt> = []
    }

    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    private static let registryLock = OSAllocatedUnfairLock<[ObjectIdentifier: StableChannelRelay]>(initialState: [:])

    private struct RetainedBox: @unchecked Sendable {
        let object: AnyObject
    }

    /// Kept alive while retained in `registryLock` so `IOBluetoothRFCOMMChannel`'s unretained
    /// delegate pointer never dangles even if `HeadsetSession` deinitializes off-main.
    private let retainedDelegateLock = OSAllocatedUnfairLock<RetainedBox?>(initialState: nil)
    nonisolated(unsafe) private var target: (any StableChannelTarget)?

    package static var activeRelayCount: Int {
        registryLock.withLock { $0.count }
    }

    package init() {}

    @MainActor
    package func attach(target: any StableChannelTarget, retaining delegateObject: AnyObject? = nil) {
        self.target = target
        let box = delegateObject.map(RetainedBox.init)
        retainedDelegateLock.withLock { $0 = box }
        stateLock.withLock { $0.attached = true }
        Self.registryLock.withLock { $0[ObjectIdentifier(self)] = self }
    }

    /// Synchronously checks whether the relay has been detached from its owner.
    package var isDetached: Bool {
        stateLock.withLock { $0.detached }
    }

    /// Thread-safe entry point called from BOTH normal close AND nonisolated owner `deinit`.
    /// Atomically reconciles any `preDetachedCompletedTokens` that arrived while `weak var session`
    /// was already `nil` during off-main teardown, marks `detached = true` BEFORE returning, and
    /// stays idempotent if a second teardown path invokes `beginDetachedDrain` after `detached`
    /// is already `true` (A5-S2-05, A6-S2-03, N6-S2-01, N-S5-18-01).
    package func beginDetachedDrain(
        uncompletedTokens: [UInt],
        channelAlreadyClosed: Bool = false,
        scheduleMainClose: Bool = true
    ) {
        let (alreadyDetached, shouldDispatchClose, alreadyCompleted) = stateLock.withLock { state -> (Bool, Bool, [UInt]) in
            if state.detached {
                if channelAlreadyClosed { state.channelClosed = true }
                return (true, false, [])
            }
            state.detached = true
            if channelAlreadyClosed { state.channelClosed = true }
            var reconciled: [UInt] = []
            for tok in uncompletedTokens {
                if state.preDetachedCompletedTokens.remove(tok) != nil {
                    reconciled.append(tok)
                } else if PendingChannelWrites.containsDetachedOrphan(token: tok) {
                    // A synchronous rejection may already have freed this snapshot's buffer.
                    // A later rejection reconciles the relay after we release stateLock.
                    state.pendingDetachedTokens.insert(tok)
                }
            }
            state.preDetachedCompletedTokens.removeAll()
            return (false, state.attached, reconciled)
        }
        if alreadyDetached {
            if channelAlreadyClosed {
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self.tryFinalizeOnMain() }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self.tryFinalizeOnMain() }
                    }
                }
            }
            return
        }
        for tok in alreadyCompleted {
            _ = PendingChannelWrites.completeDetached(token: tok)
        }
        guard shouldDispatchClose else {
            _ = Self.registryLock.withLock { $0.removeValue(forKey: ObjectIdentifier(self)) }
            retainedDelegateLock.withLock { $0 = nil }
            return
        }
        guard scheduleMainClose else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.finishDetachedCloseOnMain() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finishDetachedCloseOnMain() }
            }
        }
    }

    /// Closes the channel on `@MainActor` if not already closed, then centralizes confirmed-close
    /// lock release and finalization through `tryFinalizeOnMain()` (A6-S2-04, N6-S2-01, A7-S2-06).
    @MainActor
    package func finishDetachedCloseOnMain() {
        let alreadyClosed = stateLock.withLock { $0.channelClosed }
        if !alreadyClosed, let target {
            let rc = target.closeStableChannel()
            if rc == Self.kIOReturnSuccessCode || rc == Self.kIOReturnNotOpenCode {
                stateLock.withLock { $0.channelClosed = true }
            }
        }
        tryFinalizeOnMain()
    }

    /// Handles `rfcommChannelWriteComplete` when detached (or routes back to live owner).
    /// Requires membership in THIS relay's `pendingDetachedTokens` before releasing detached
    /// orphan storage so a stray completion on one relay can never release another relay's
    /// pinned buffer (A-S5-67). Returns `(handledAsDetached: Bool, releasedBuffer: Bool)`.
    package func handleWriteComplete(token: UInt) -> (handledAsDetached: Bool, releasedBuffer: Bool) {
        let (detached, ownedToken, readyToFinalize) = stateLock.withLock { state -> (Bool, Bool, Bool) in
            guard state.detached else { return (false, false, false) }
            let removed = (token != 0) && (state.pendingDetachedTokens.remove(token) != nil)
            let ready = removed && state.channelClosed && state.pendingDetachedTokens.isEmpty
            return (true, removed, ready)
        }
        guard detached else { return (false, false) }
        guard ownedToken else { return (true, false) }
        let released = PendingChannelWrites.completeDetached(token: token)
        if readyToFinalize {
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.tryFinalizeOnMain() }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self.tryFinalizeOnMain() }
                }
            }
        }
        return (true, released)
    }

    /// Reconciles a `rfcommChannelWriteComplete` callback that arrived during the off-main owner
    /// `deinit` window where `weak var session` already became `nil` before `beginDetachedDrain`
    /// published `detached = true` (A6-S2-03, N6-S2-01, A-S5-63, A-S5-67).
    @discardableResult
    package func recordWriteCompleteDuringOwnerDeinit(token: UInt) -> Bool {
        guard token != 0 else { return false }
        let (wasDetached, ownedDetached, readyToFinalize) = stateLock.withLock { state -> (Bool, Bool, Bool) in
            if state.detached {
                let removed = state.pendingDetachedTokens.remove(token) != nil
                return (true, removed, removed && state.channelClosed && state.pendingDetachedTokens.isEmpty)
            }
            state.preDetachedCompletedTokens.insert(token)
            return (false, false, false)
        }
        if wasDetached {
            guard ownedDetached else { return false }
            let released = PendingChannelWrites.completeDetached(token: token)
            if readyToFinalize {
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self.tryFinalizeOnMain() }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self.tryFinalizeOnMain() }
                    }
                }
            }
            return released
        }
        return true
    }

    /// Preserves terminal `rfcommChannelClosed` across BOTH attached and detached states, and
    /// routes confirmed-close lock release and finalization through `tryFinalizeOnMain()` (A6-S2-04, N6-S2-01, A7-S2-06).
    @MainActor
    package func handleChannelClosedOnMain() -> Bool {
        let detached = stateLock.withLock { state -> Bool in
            state.channelClosed = true
            return state.detached
        }
        guard detached else { return false }
        tryFinalizeOnMain()
        return true
    }

    /// Centralized confirmed-close lock release + finalization: ALWAYS releases `ChannelLock`
    /// exactly once on the live `target` BEFORE clearing the delegate or dropping `target`,
    /// regardless of callback ordering between `finishDetachedCloseOnMain`, `handleWriteComplete`,
    /// and `handleChannelClosedOnMain` (A7-S2-06).
    /// Reconciles a token whose `writeAsync` call returned a synchronous non-zero `IOReturn` AFTER
    /// a reentrant close/detach moved that token into detached storage (A8-S2-04). Because IOBluetooth
    /// guarantees nothing was transmitted on non-zero return, no completion will arrive for `token`.
    @MainActor
    package static func reconcileSynchronouslyRejectedToken(_ token: UInt) {
        guard token != 0 else { return }
        let relays = registryLock.withLock { Array($0.values) }
        for relay in relays {
            let matchedAndReady = relay.stateLock.withLock { state -> (Bool, Bool) in
                guard state.detached, state.pendingDetachedTokens.remove(token) != nil else {
                    return (false, false)
                }
                return (true, state.channelClosed && state.pendingDetachedTokens.isEmpty)
            }
            if matchedAndReady.0 {
                if matchedAndReady.1 {
                    relay.tryFinalizeOnMain()
                }
                return
            }
        }
    }

    @MainActor
    private func tryFinalizeOnMain() {
        let (needsLockRelease, shouldFinalize) = stateLock.withLock { state -> (Bool, Bool) in
            guard state.detached && state.channelClosed else { return (false, false) }
            let rel = !state.lockReleased
            if rel { state.lockReleased = true }
            let fin = state.attached && state.pendingDetachedTokens.isEmpty
            if fin { state.attached = false }
            return (rel, fin)
        }
        if needsLockRelease {
            target?.releaseStableLock()
        }
        guard shouldFinalize else { return }
        target?.clearStableDelegate()
        target = nil
        _ = Self.registryLock.withLock { $0.removeValue(forKey: ObjectIdentifier(self)) }
        retainedDelegateLock.withLock { $0 = nil }
    }
}

/// Swift-owned pinned async RFCOMM write-buffer pool (`#36`).
///
/// Ownership and bounded-memory guarantees (A2-S2-01, A3-S2-08, A4-S2-05, A4-S2-06):
/// - Every submitted buffer remains pinned at its exact raw address until its genuine matching
///   `complete(token:)` callback arrives (never freed prematurely on timeout, failed close,
///   unsolicited close, or abrupt owner `deinit`).
/// - Process-wide monotonic non-zero tokens prevent stale token collisions across sessions.
/// - Combined active + detached slot counts AND actual `Slot.capacity` byte sizes are reserved
///   upfront in `submit` against `maxRetainedOrphans` / `maxRetainedOrphanBytes`, so concurrent
///   active writes cannot detach past either limit and recycled larger slots account for their
///   true retained byte capacity.
/// - Abrupt `deinit` safely transfers still-active slots into `orphanLock` and returns their exact
///   tokens via `detachUncompletedForDeinit()` so the owning session preserves late-completion routing.
@MainActor
public final class PendingChannelWrites {
    nonisolated public static let defaultMaxInFlight = 32
    nonisolated public static let defaultMaxRetainedOrphans = 64
    nonisolated public static let defaultMaxRetainedOrphanBytes = 64 * 1024

    private final class Slot: @unchecked Sendable {
        var pointer: UnsafeMutableRawPointer
        var capacity: Int
        init(capacity: Int) {
            let allocCap = max(capacity, 64)
            self.pointer = UnsafeMutableRawPointer.allocate(byteCount: allocCap, alignment: 8)
            self.capacity = allocCap
        }
        func ensureCapacity(_ needed: Int) {
            guard needed > capacity else { return }
            pointer.deallocate()
            let nextCap = max(needed, capacity * 2)
            pointer = UnsafeMutableRawPointer.allocate(byteCount: nextCap, alignment: 8)
            capacity = nextCap
        }
        deinit {
            pointer.deallocate()
        }
    }

    private struct GlobalState {
        var orphans: [UInt: Slot] = [:]
        var orphanBytes: Int = 0
        var activeCount: Int = 0
        var activeBytes: Int = 0
    }

    nonisolated private static let globalLock = OSAllocatedUnfairLock<GlobalState>(initialState: GlobalState())
    private static var globalNextToken: UInt = 1

    public static var retainedOrphanCount: Int {
        globalLock.withLock { $0.orphans.count }
    }

    public static var retainedOrphanBytes: Int {
        globalLock.withLock { $0.orphanBytes }
    }

    public static var reservedTotalCount: Int {
        globalLock.withLock { $0.activeCount + $0.orphans.count }
    }

    public static var reservedTotalBytes: Int {
        globalLock.withLock { $0.activeBytes + $0.orphanBytes }
    }

    public static var isOrphanStorageExhausted: Bool {
        globalLock.withLock { state in
            (state.activeCount + state.orphans.count) >= defaultMaxRetainedOrphans
                || (state.activeBytes + state.orphanBytes) >= defaultMaxRetainedOrphanBytes
        }
    }

    public let maxInFlight: Int
    public let maxRetainedOrphans: Int
    public let maxRetainedOrphanBytes: Int

    package enum WriteTokenOwnership: Sendable, Equatable {
        case active
        case detachedFromInstance
        case unowned
    }

    private struct InstanceTokenState {
        var active: [UInt: Slot] = [:]
        /// Tokens transferred out of `active` into `globalLock.orphans` by this instance's
        /// `detachUncompletedForDeinit()` / `detachUncompletedForSafeLifetime()`, enabling
        /// strict ownership verification across the teardown window before `beginDetachedDrain`
        /// publishes `detached = true` (A-S5-63, A-S5-67).
        var transferredOrphanTokens: Set<UInt> = []
        /// Set synchronously inside `detachUncompletedForDeinit()` under `instanceActiveLock` so
        /// concurrent `@MainActor` `submit` / `finish` calls during off-main `HeadsetSession.deinit`
        /// can never transmit a post-deinit write or finalize the relay with an empty token list (N-S5-18-01).
        var detachedForTeardown = false
    }

    // Protected by `instanceActiveLock` so abrupt nonisolated `deinit` / `detachUncompletedForDeinit`
    // can safely extract active tokens and transfer slots to `globalLock` with zero data races.
    nonisolated private let instanceActiveLock = OSAllocatedUnfairLock<InstanceTokenState>(initialState: InstanceTokenState())
    private var freePool: [Slot] = []
    private var submittingDepth = 0
    private var deferredRelease: [Slot] = []
    private var closing = false

    public private(set) var totalAllocations = 0
    public private(set) var totalSubmissions = 0
    public var inFlightCount: Int { instanceActiveLock.withLock { $0.active.count } }
    public var activeTokens: [UInt] { instanceActiveLock.withLock { Array($0.active.keys) } }
    nonisolated package var isDetachedForTeardown: Bool {
        instanceActiveLock.withLock { $0.detachedForTeardown }
    }
    nonisolated package func teardownSnapshot() -> (inFlight: Int, detached: Bool, transferredTokens: [UInt]) {
        instanceActiveLock.withLock { ($0.active.count, $0.detachedForTeardown, Array($0.transferredOrphanTokens)) }
    }
    nonisolated package func containsActiveToken(_ token: UInt) -> Bool {
        guard token != 0 else { return false }
        return instanceActiveLock.withLock { $0.active[token] != nil }
    }
    nonisolated package func tokenOwnership(_ token: UInt) -> WriteTokenOwnership {
        guard token != 0 else { return .unowned }
        return instanceActiveLock.withLock { state in
            if state.active[token] != nil { return .active }
            if state.transferredOrphanTokens.contains(token) { return .detachedFromInstance }
            return .unowned
        }
    }
    nonisolated package static func containsDetachedOrphan(token: UInt) -> Bool {
        guard token != 0 else { return false }
        return globalLock.withLock { $0.orphans[token] != nil }
    }
    public var pooledCount: Int { freePool.count }
    public var isClosing: Bool { closing }

    public init(
        maxInFlight: Int = defaultMaxInFlight,
        maxRetainedOrphans: Int = defaultMaxRetainedOrphans,
        maxRetainedOrphanBytes: Int = defaultMaxRetainedOrphanBytes
    ) {
        self.maxInFlight = max(1, maxInFlight)
        self.maxRetainedOrphans = max(1, maxRetainedOrphans)
        self.maxRetainedOrphanBytes = max(64, maxRetainedOrphanBytes)
    }

    deinit {
        _ = detachUncompletedForDeinit()
    }

    /// Nonisolated lock-safe helper called from `HeadsetSession.deinit` and `PendingChannelWrites.deinit`
    /// so abrupt owner destruction moves active slots into `globalLock`, seals further submissions
    /// (`detachedForTeardown = true`), and returns their exact tokens to preserve genuine
    /// late-completion routing (A4-S2-06, N-S5-18-01).
    @discardableResult
    nonisolated package func detachUncompletedForDeinit(
        beforeOrphanTransferForTest: (@Sendable () -> Void)? = nil
    ) -> [UInt] {
        instanceActiveLock.withLock { state in
            state.detachedForTeardown = true
            // Either the engine or the owner can transfer first, then register second.
            // Both must hand the relay the full snapshot, even if no active slots remain.
            guard !state.active.isEmpty else { return Array(state.transferredOrphanTokens) }
            let slots = state.active
            let tokens = Array(slots.keys)
            state.active.removeAll()
            state.transferredOrphanTokens.formUnion(tokens)

            // A racing finish must not see the tokens until their buffers can be released.
            // Always take the instance lock before the global lock, never the reverse.
            beforeOrphanTransferForTest?()
            Self.globalLock.withLock { global in
                for (token, slot) in slots {
                    global.activeCount -= 1
                    global.activeBytes -= slot.capacity
                    global.orphans[token] = slot
                    global.orphanBytes += slot.capacity
                }
            }
            return tokens
        }
    }

    // A nonblocking probe lets the transfer test observe contention without racing a timeout.
    nonisolated var canReadTeardownSnapshotForTest: Bool {
        instanceActiveLock.withLockIfAvailable { _ in true } ?? false
    }

    public enum SubmitError: Error, Equatable {
        case tornDown
        case emptyWrite
        case tooLarge
        case queueFull
        case orphanLimitExceeded
        case writeFailed(Int32)
    }

    /// Acquires a pinned buffer, reserves its count and ACTUAL `Slot.capacity` across combined
    /// active + detached storage, copies `bytes` into it, assigns a monotonic `refcon`, and invokes `send`.
    @discardableResult
    public func submit(
        _ bytes: [UInt8],
        send: (UnsafeMutableRawPointer, UInt16, UnsafeMutableRawPointer) -> Int32
    ) throws(SubmitError) -> UInt {
        guard !closing && !isDetachedForTeardown else { throw .tornDown }
        guard !bytes.isEmpty else { throw .emptyWrite }
        guard bytes.count <= Int(UInt16.max) else { throw .tooLarge }
        guard inFlightCount < maxInFlight else { throw .queueFull }

        // Compute the EXACT retained capacity of the slot that will back this write (A4-S2-05).
        let projectedCapacity: Int
        if let top = freePool.last {
            projectedCapacity = bytes.count > top.capacity ? max(bytes.count, top.capacity * 2) : top.capacity
        } else {
            projectedCapacity = max(bytes.count, 64)
        }

        let maxOrphans = maxRetainedOrphans
        let maxOrphanBytes = maxRetainedOrphanBytes
        let reserved = Self.globalLock.withLock { state -> Bool in
            let nextCount = state.activeCount + state.orphans.count + 1
            let nextBytes = state.activeBytes + state.orphanBytes + projectedCapacity
            guard nextCount <= maxOrphans && nextBytes <= maxOrphanBytes else {
                return false
            }
            state.activeCount += 1
            state.activeBytes += projectedCapacity
            return true
        }
        guard reserved else { throw .orphanLimitExceeded }

        let slot: Slot
        if let recycled = freePool.popLast() {
            recycled.ensureCapacity(bytes.count)
            slot = recycled
        } else {
            slot = Slot(capacity: bytes.count)
            totalAllocations += 1
        }
        precondition(slot.capacity == projectedCapacity)

        bytes.withUnsafeBytes { src in
            if let base = src.baseAddress {
                slot.pointer.copyMemory(from: base, byteCount: bytes.count)
            }
        }

        let token = allocateToken()
        let accepted = instanceActiveLock.withLock { state -> Bool in
            guard !state.detachedForTeardown else { return false }
            state.active[token] = slot
            return true
        }
        guard accepted else {
            Self.globalLock.withLock { state in
                state.activeCount = max(0, state.activeCount - 1)
                state.activeBytes = max(0, state.activeBytes - slot.capacity)
            }
            recycle(slot)
            throw .tornDown
        }
        totalSubmissions += 1
        guard let refcon = UnsafeMutableRawPointer(bitPattern: token) else {
            releaseActiveSlot(token: token)
            recycle(slot)
            throw .writeFailed(-1)
        }

        submittingDepth += 1
        let status = send(slot.pointer, UInt16(bytes.count), refcon)
        submittingDepth -= 1
        flushDeferred()

        if status != 0 {
            if let removed = releaseActiveSlot(token: token) {
                recycle(removed)
            } else {
                // Reentrant close/detach moved this slot to detached orphan storage before `send`
                // returned a synchronous error: release orphan storage AND relay bookkeeping now
                // because IOBluetooth guarantees no completion will arrive for a failed send (A8-S2-04).
                instanceActiveLock.withLock { _ = $0.transferredOrphanTokens.remove(token) }
                _ = Self.completeDetached(token: token)
                StableChannelRelay.reconcileSynchronouslyRejectedToken(token)
            }
            throw .writeFailed(status)
        }
        return token
    }

    @discardableResult
    private func releaseActiveSlot(token: UInt) -> Slot? {
        guard let slot = instanceActiveLock.withLock({ $0.active.removeValue(forKey: token) }) else {
            return nil
        }
        Self.globalLock.withLock { state in
            state.activeCount = max(0, state.activeCount - 1)
            state.activeBytes = max(0, state.activeBytes - slot.capacity)
        }
        return slot
    }

    /// Marks the write identified by `refcon` complete. Returns `true` iff a live active token
    /// owned by this pool was consumed. Never touches process-wide detached orphans belonging to
    /// other relays (A-S5-67).
    @discardableResult
    public func complete(refcon: UnsafeMutableRawPointer?) -> Bool {
        guard let refcon else { return false }
        return complete(token: UInt(bitPattern: refcon))
    }

    @discardableResult
    public func complete(token: UInt) -> Bool {
        guard let slot = releaseActiveSlot(token: token) else {
            return false
        }
        if submittingDepth > 0 {
            deferredRelease.append(slot)
        } else {
            recycle(slot)
        }
        return true
    }

    /// Releases a detached orphan when a genuine late completion arrives after its session ended.
    @discardableResult
    nonisolated public static func completeDetached(token: UInt) -> Bool {
        globalLock.withLock { state in
            guard let slot = state.orphans.removeValue(forKey: token) else { return false }
            state.orphanBytes = max(0, state.orphanBytes - slot.capacity)
            return true
        }
    }

    /// Phase 1 teardown: stops all new submissions and releases unused pooled buffers while
    /// keeping every still-in-flight (`active`) buffer pinned for pending IOBluetooth callbacks.
    public func beginClose() {
        closing = true
        freePool.removeAll()
    }

    /// Transfers any still-uncompleted active slots to `globalLock.orphans` and returns ALL tokens
    /// transferred by this instance (including any moved by a concurrent off-main `deinit`) so
    /// `StableChannelRelay` never finalizes prematurely with an empty list (A2-S2-01, N-S5-18-01).
    @discardableResult
    public func detachUncompletedForSafeLifetime() -> [UInt] {
        closing = true
        freePool.removeAll()
        return detachUncompletedForDeinit()
    }

    /// Releases unused pools once `inFlightCount == 0` is confirmed after channel close, returning
    /// any tokens already transferred by a concurrent off-main `deinit` (N-S5-18-01).
    @discardableResult
    public func finalizeAfterChannelClosed() -> [UInt] {
        closing = true
        freePool.removeAll()
        let transferred = detachUncompletedForDeinit()
        if submittingDepth == 0 {
            deferredRelease.removeAll()
        }
        return transferred
    }

    private func allocateToken() -> UInt {
        var candidate = Self.globalNextToken
        while true {
            candidate &+= 1
            if candidate == 0 { candidate = 1 }
            let tok = candidate
            let inActive = instanceActiveLock.withLock { $0.active[tok] != nil }
            let inOrphans = Self.globalLock.withLock { $0.orphans[tok] != nil }
            if !inActive && !inOrphans {
                Self.globalNextToken = tok
                return tok
            }
        }
    }

    private func recycle(_ slot: Slot) {
        guard !closing else { return }
        if freePool.count < maxInFlight {
            freePool.append(slot)
        }
    }

    private func flushDeferred() {
        guard submittingDepth == 0, !deferredRelease.isEmpty else { return }
        let pending = deferredRelease
        deferredRelease.removeAll()
        for slot in pending { recycle(slot) }
    }
}
