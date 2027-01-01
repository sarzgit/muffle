import BloodBridge
import BloodMuffle
import Foundation

/// Parked main-run-loop timer driver (`#31`) backed by Blood `muffle_session_next_deadline`.
///
/// Unlike an unconditional repeating 100ms poll timer (which wakes the CPU 10x/sec forever
/// while headphones sit idle), `DeadlineDriver` parks its timer at `Date.distantFuture`
/// whenever no protocol request is in flight -> 0 wakeups during steady idle.
///
/// Fail-closed trap contract: if Blood traps during `sync`, an active in-flight request is
/// NEVER parked indefinitely; `onTrap` is invoked synchronously so the owning session terminates
/// immediately with zero further writes.
@MainActor
public final class DeadlineDriver {
    public typealias DeadlineEvaluator = (Bool, Bool, Double, Double) throws -> Double

    nonisolated(unsafe) private var timer: Timer?
    private let onFire: () -> Void
    private let onTrap: ((Error) -> Void)?
    private let evaluateDeadline: DeadlineEvaluator
    private var stopped = false
    public private(set) var fireCount = 0
    public private(set) var isParked = true

    /// Exposed for testing main-run-loop timer invalidation after off-main `deinit`.
    package var timerForTest: Timer? { timer }

    public init(
        evaluateDeadline: @escaping DeadlineEvaluator = DeadlineDriver.bloodEvaluateDeadline,
        onTrap: ((Error) -> Void)? = nil,
        onFire: @escaping () -> Void
    ) {
        self.evaluateDeadline = evaluateDeadline
        self.onTrap = onTrap
        self.onFire = onFire
        // Use a long positive repeating interval (never 0, which NSTimer clamps to 0.1 ms) and
        // self-invalidate if the owner has already deallocated before async teardown drains.
        let created = Timer(fire: .distantFuture, interval: 86_400, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                self.handleFire()
            }
        }
        RunLoop.main.add(created, forMode: .common)
        self.timer = created
    }

    deinit {
        guard let timer else { return }
        if Thread.isMainThread {
            timer.invalidate()
        } else {
            // NSTimer.h requires `invalidate()` on the thread where the timer was installed (`RunLoop.main`).
            final class TimerBox: @unchecked Sendable {
                let timer: Timer
                init(_ timer: Timer) { self.timer = timer }
            }
            let box = TimerBox(timer)
            DispatchQueue.main.async {
                box.timer.invalidate()
            }
        }
    }

    nonisolated public static func bloodEvaluateDeadline(
        hasInFlight: Bool,
        isBroken: Bool,
        deadline: Double,
        now: Double
    ) throws -> Double {
        try BloodRuntime.call {
            muffle_session_next_deadline(
                hasInFlight ? 1 : 0,
                isBroken ? 1 : 0,
                deadline,
                now
            )
        }
    }

    /// Updates the timer's next fire date using Blood's `muffle_session_next_deadline`.
    public func sync(hasInFlight: Bool, isBroken: Bool, deadline: Double?, now: Double) {
        guard !stopped, let timer else { return }
        let next: Double
        do {
            next = try evaluateDeadline(hasInFlight, isBroken, deadline ?? 0.0, now)
        } catch {
            // Fail closed: notify owner synchronously and never park an active request forever.
            if let onTrap {
                stop()
                onTrap(error)
                return
            }
            if hasInFlight && !isBroken {
                timer.fireDate = Date(timeIntervalSinceNow: 0)
                isParked = false
            } else {
                timer.fireDate = .distantFuture
                isParked = true
            }
            return
        }

        if next < 0 {
            if !isParked {
                timer.fireDate = .distantFuture
                isParked = true
            }
        } else {
            let delta = max(0.0, next - now)
            timer.fireDate = Date(timeIntervalSinceNow: delta)
            isParked = false
        }
    }

    public func stop() {
        stopped = true
        isParked = true
        timer?.invalidate()
        timer = nil
    }

    private func handleFire() {
        guard !stopped else { return }
        // Park before firing so if the callback leaves the session idle it never spins.
        timer?.fireDate = .distantFuture
        isParked = true
        fireCount += 1
        onFire()
    }
}
