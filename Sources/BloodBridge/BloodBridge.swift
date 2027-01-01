import BloodMuffle
import Foundation

public struct BloodTrapError: Error, Equatable, Sendable {
    public let code: Int32
    public let message: String
    public init(code: Int32, message: String) {
        self.code = code
        self.message = message
    }
}

/// Safe synchronous C-ABI wrapper around BloodMuffle.xcframework.
///
/// Enforces:
/// - Same-thread `blood_thread_enter()` registration and synchronous `blood_last_trap_code()`
///   checking immediately upon return before any subsequent FFI call or task suspension.
/// - Distinct non-null sentinel addresses for empty input vs empty output slices so Blood never
///   receives NULL pointers or aliased input/output ranges.
public enum BloodRuntime {
    private final class ThreadBox: @unchecked Sendable {
        let entered: Bool
        init() {
            let ok = blood_thread_enter() == 0
            if ok {
                let version = muffle_wire_version()
                let trap = blood_last_trap_code()
                entered = (trap == 0 && version == 1)
                if !entered {
                    blood_thread_leave()
                }
            } else {
                entered = false
            }
        }
        deinit {
            if entered {
                blood_thread_leave()
            }
        }
    }

    private static let threadKey = "dev.sarzgit.muffle.blood.thread-box"

    private static func ensureThreadEntered() -> Bool {
        let dict = Thread.current.threadDictionary
        if let box = dict[threadKey] as? ThreadBox {
            return box.entered
        }
        let box = ThreadBox()
        dict[threadKey] = box
        return box.entered
    }

    /// Executes a synchronous Blood FFI call on the current thread and verifies zero trap state
    /// synchronously before returning.
    @inline(__always)
    public static func call<T>(_ body: () -> T) throws -> T {
        guard ensureThreadEntered() else {
            throw BloodTrapError(code: -1, message: "blood_thread_enter failed")
        }
        let value = body()
        let trap = blood_last_trap_code()
        if trap != 0 {
            let msg = blood_last_trap_msg().map { String(cString: $0) } ?? "unknown blood trap"
            throw BloodTrapError(code: trap, message: msg)
        }
        return value
    }

    @inline(__always)
    public static func withNonNullInput<R>(_ bytes: [UInt8], _ body: (UnsafePointer<UInt8>, Int) throws -> R) rethrows -> R {
        if bytes.isEmpty {
            var sentinel: UInt8 = 0
            return try withUnsafePointer(to: &sentinel) { try body($0, 0) }
        }
        return try bytes.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                return try body(base, buf.count)
            }
            var sentinel: UInt8 = 0
            return try withUnsafePointer(to: &sentinel) { try body($0, 0) }
        }
    }

    @inline(__always)
    public static func withNonNullInt32Input<R>(_ values: [Int32], _ body: (UnsafePointer<Int32>, Int) throws -> R) rethrows -> R {
        if values.isEmpty {
            var sentinel: Int32 = 0
            return try withUnsafePointer(to: &sentinel) { try body($0, 0) }
        }
        return try values.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                return try body(base, buf.count)
            }
            var sentinel: Int32 = 0
            return try withUnsafePointer(to: &sentinel) { try body($0, 0) }
        }
    }

    @inline(__always)
    public static func withNonNullOutput<R>(_ bytes: inout [UInt8], _ body: (UnsafeMutablePointer<UInt8>, Int) throws -> R) rethrows -> R {
        if bytes.isEmpty {
            var sentinel: UInt8 = 0
            return try withUnsafeMutablePointer(to: &sentinel) { try body($0, 0) }
        }
        return try bytes.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                return try body(base, buf.count)
            }
            var sentinel: UInt8 = 0
            return try withUnsafeMutablePointer(to: &sentinel) { try body($0, 0) }
        }
    }

    @inline(__always)
    public static func withNonNullInt32Output<R>(_ values: inout [Int32], _ body: (UnsafeMutablePointer<Int32>, Int) throws -> R) rethrows -> R {
        if values.isEmpty {
            var sentinel: Int32 = 0
            return try withUnsafeMutablePointer(to: &sentinel) { try body($0, 0) }
        }
        return try values.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                return try body(base, buf.count)
            }
            var sentinel: Int32 = 0
            return try withUnsafeMutablePointer(to: &sentinel) { try body($0, 0) }
        }
    }

    @inline(__always)
    public static func withNonNullBufferInput<T, R>(
        _ values: [T],
        default fallback: T,
        _ body: (UnsafePointer<T>, Int) throws -> R
    ) rethrows -> R {
        if values.isEmpty {
            var sentinel = fallback
            return try withUnsafePointer(to: &sentinel) { try body($0, 0) }
        }
        return try values.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                return try body(base, buf.count)
            }
            var sentinel = fallback
            return try withUnsafePointer(to: &sentinel) { try body($0, 0) }
        }
    }

    @inline(__always)
    public static func withNonNullBufferOutput<T, R>(
        _ values: inout [T],
        default fallback: T,
        _ body: (UnsafeMutablePointer<T>, Int) throws -> R
    ) rethrows -> R {
        if values.isEmpty {
            var sentinel = fallback
            return try withUnsafeMutablePointer(to: &sentinel) { try body($0, 0) }
        }
        return try values.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                return try body(base, buf.count)
            }
            var sentinel = fallback
            return try withUnsafeMutablePointer(to: &sentinel) { try body($0, 0) }
        }
    }
}
