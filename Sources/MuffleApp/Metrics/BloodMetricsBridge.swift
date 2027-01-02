import BloodBridge
import BloodMuffle
import Foundation
import MuffleWire

enum BloodMetricsBridgeError: Error, Equatable, Sendable {
    case trapOrEntryFailure(operation: String)
    case invalidStatus(operation: String, status: UInt32)
    case countOutOfBounds(operation: String)
    case integerOutOfRange(operation: String)
    case outputSizeExceeded(operation: String)
    case invalidResult(operation: String)
}

enum BloodScenesBridgeError: Error, Equatable, Sendable {
    case trapOrEntryFailure(operation: String)
    case invalidPlan(operation: String)
    case invalidRoute(operation: String)
}

/// Pure stateless, executor-agnostic C-ABI bridge for Blood `muffle_core.metrics` and `muffle_core.scenes` (Stage 3).
/// Holds zero shared mutable state in production; safe to call on `@MainActor` OR directly on `StoreIO`'s serial
/// utility queue (`dev.sarzgit.muffle.metrics-store-io`) with zero synchronous hop back to `@MainActor`.
enum BloodMetricsBridge {
    private static let zeroBucket = muffle_core_metrics_CHourBucket(
        year: 0, month: 0, day: 0, hour: 0, utc_offset: 0, seconds: 0
    )
    private static let zeroSegment = muffle_core_metrics_CDischargeSegment(
        recorded_at_ref: 0, duration_seconds: 0, drop_percent: 0,
        has_check: 0, pad0: 0, pad1: 0, pad2: 0,
        check_low_hours: 0, check_high_hours: 0, check_actual_hours: 0
    )
    private static let zeroDeviceMeta = muffle_core_metrics_CDeviceRecordMeta(
        history_enabled: 0, history_paused: 0, battery_enabled: 0, battery_paused: 0,
        notice_state: 0, pad0: 0, pad1: 0, pad2: 0,
        created_ref: 0, last_seen_ref: 0,
        id_offset: 0, id_len: 0, alias_offset: 0, alias_len: 0
    )

    static let defaultMaxJSONBytes = 32 * 1024 * 1024

    // MARK: - Test-Only Fault-Injection Seams (Non-Persistent, Reset After Each Test)

    private static let hookLock = NSLock()
    private nonisolated(unsafe) static var _maxJSONBytesOverride: Int?
    private nonisolated(unsafe) static var _encodeInitialCapacityOverride: Int?
    private nonisolated(unsafe) static var _decodeHistoryJSONHook: (@Sendable (inout [muffle_core_metrics_CHourBucket]) throws -> muffle_core_metrics_JsonCodecResult)?
    private nonisolated(unsafe) static var _decodeBatteryJSONHook: (@Sendable (inout [muffle_core_metrics_CDischargeSegment]) throws -> muffle_core_metrics_JsonCodecResult)?
    private nonisolated(unsafe) static var _decodeIndexJSONHook: (@Sendable (inout [muffle_core_metrics_CDeviceRecordMeta], inout [UInt8]) throws -> muffle_core_metrics_JsonCodecResult)?
    private nonisolated(unsafe) static var _hourUTCStartHook: (@Sendable (Int, Int, Int, Int, Int) throws -> Double?)?
    private nonisolated(unsafe) static var _filterValidHistoryHook: (@Sendable ([muffle_core_metrics_CHourBucket], Date?) throws -> muffle_core_wire_WireResult?)?
    private nonisolated(unsafe) static var _mergePruneHistoryHook: (@Sendable ([muffle_core_metrics_CHourBucket], Date?) throws -> muffle_core_wire_WireResult?)?
    private nonisolated(unsafe) static var _pruneBatterySegmentsHook: (@Sendable ([muffle_core_metrics_CDischargeSegment], Int32, Double) throws -> muffle_core_wire_WireResult?)?
    private nonisolated(unsafe) static var _evaluateBatteryHook: (@Sendable () -> muffle_core_metrics_CBatteryEvalResult?)?
    private nonisolated(unsafe) static var _predictBatteryHook: (@Sendable () -> muffle_core_metrics_CBatteryPredResult?)?
    private nonisolated(unsafe) static var _encodeHistoryJSONHook: (@Sendable () throws -> muffle_core_wire_WireResult?)?
    private nonisolated(unsafe) static var _encodeBatteryJSONHook: (@Sendable () throws -> muffle_core_wire_WireResult?)?
    private nonisolated(unsafe) static var _encodeIndexJSONHook: (@Sendable () throws -> muffle_core_wire_WireResult?)?

    package static var maxJSONBytesOverride: Int? {
        get { hookLock.withLock { _maxJSONBytesOverride } }
        set { hookLock.withLock { _maxJSONBytesOverride = newValue } }
    }

    package static var encodeInitialCapacityOverride: Int? {
        get { hookLock.withLock { _encodeInitialCapacityOverride } }
        set { hookLock.withLock { _encodeInitialCapacityOverride = newValue } }
    }

    package static var decodeHistoryJSONHook: (@Sendable (inout [muffle_core_metrics_CHourBucket]) throws -> muffle_core_metrics_JsonCodecResult)? {
        get { hookLock.withLock { _decodeHistoryJSONHook } }
        set { hookLock.withLock { _decodeHistoryJSONHook = newValue } }
    }

    package static var decodeBatteryJSONHook: (@Sendable (inout [muffle_core_metrics_CDischargeSegment]) throws -> muffle_core_metrics_JsonCodecResult)? {
        get { hookLock.withLock { _decodeBatteryJSONHook } }
        set { hookLock.withLock { _decodeBatteryJSONHook = newValue } }
    }

    package static var decodeIndexJSONHook: (@Sendable (inout [muffle_core_metrics_CDeviceRecordMeta], inout [UInt8]) throws -> muffle_core_metrics_JsonCodecResult)? {
        get { hookLock.withLock { _decodeIndexJSONHook } }
        set { hookLock.withLock { _decodeIndexJSONHook = newValue } }
    }

    package static var hourUTCStartHook: (@Sendable (Int, Int, Int, Int, Int) throws -> Double?)? {
        get { hookLock.withLock { _hourUTCStartHook } }
        set { hookLock.withLock { _hourUTCStartHook = newValue } }
    }

    package static var filterValidHistoryHook: (@Sendable ([muffle_core_metrics_CHourBucket], Date?) throws -> muffle_core_wire_WireResult?)? {
        get { hookLock.withLock { _filterValidHistoryHook } }
        set { hookLock.withLock { _filterValidHistoryHook = newValue } }
    }

    package static var mergePruneHistoryHook: (@Sendable ([muffle_core_metrics_CHourBucket], Date?) throws -> muffle_core_wire_WireResult?)? {
        get { hookLock.withLock { _mergePruneHistoryHook } }
        set { hookLock.withLock { _mergePruneHistoryHook = newValue } }
    }

    package static var pruneBatterySegmentsHook: (@Sendable ([muffle_core_metrics_CDischargeSegment], Int32, Double) throws -> muffle_core_wire_WireResult?)? {
        get { hookLock.withLock { _pruneBatterySegmentsHook } }
        set { hookLock.withLock { _pruneBatterySegmentsHook = newValue } }
    }

    package static var evaluateBatteryHook: (@Sendable () -> muffle_core_metrics_CBatteryEvalResult?)? {
        get { hookLock.withLock { _evaluateBatteryHook } }
        set { hookLock.withLock { _evaluateBatteryHook = newValue } }
    }

    package static var predictBatteryHook: (@Sendable () -> muffle_core_metrics_CBatteryPredResult?)? {
        get { hookLock.withLock { _predictBatteryHook } }
        set { hookLock.withLock { _predictBatteryHook = newValue } }
    }

    package static var encodeHistoryJSONHook: (@Sendable () throws -> muffle_core_wire_WireResult?)? {
        get { hookLock.withLock { _encodeHistoryJSONHook } }
        set { hookLock.withLock { _encodeHistoryJSONHook = newValue } }
    }

    package static var encodeBatteryJSONHook: (@Sendable () throws -> muffle_core_wire_WireResult?)? {
        get { hookLock.withLock { _encodeBatteryJSONHook } }
        set { hookLock.withLock { _encodeBatteryJSONHook = newValue } }
    }

    package static var encodeIndexJSONHook: (@Sendable () throws -> muffle_core_wire_WireResult?)? {
        get { hookLock.withLock { _encodeIndexJSONHook } }
        set { hookLock.withLock { _encodeIndexJSONHook = newValue } }
    }

    private static var maxJSONBytes: Int {
        maxJSONBytesOverride ?? defaultMaxJSONBytes
    }

    // MARK: - Struct Conversions (Exact Widths, Reference-Date Precision)

    static func toCBucket(_ b: HourBucket) -> muffle_core_metrics_CHourBucket {
        muffle_core_metrics_CHourBucket(
            year: Int64(b.key.year),
            month: Int64(b.key.month),
            day: Int64(b.key.day),
            hour: Int64(b.key.hour),
            utc_offset: Int64(b.key.utcOffsetSeconds),
            seconds: b.seconds
        )
    }

    static func fromCBucket(_ c: muffle_core_metrics_CHourBucket) -> HourBucket {
        HourBucket(
            key: HourBucketKey(
                year: Int(c.year), month: Int(c.month), day: Int(c.day),
                hour: Int(c.hour), utcOffsetSeconds: Int(c.utc_offset)
            ),
            seconds: c.seconds
        )
    }

    static func toCSegmentStrict(_ s: DischargeSegment) -> muffle_core_metrics_CDischargeSegment? {
        guard let drop = Int32(exactly: s.dropPercent) else { return nil }
        if let chk = s.calibrationCheck {
            guard let lo = Int32(exactly: chk.predictedLowHours),
                  let hi = Int32(exactly: chk.predictedHighHours) else { return nil }
            return muffle_core_metrics_CDischargeSegment(
                recorded_at_ref: s.recordedAt.timeIntervalSinceReferenceDate,
                duration_seconds: s.durationSeconds,
                drop_percent: drop,
                has_check: 1, pad0: 0, pad1: 0, pad2: 0,
                check_low_hours: lo,
                check_high_hours: hi,
                check_actual_hours: chk.actualHoursToEndpoint
            )
        }
        return muffle_core_metrics_CDischargeSegment(
            recorded_at_ref: s.recordedAt.timeIntervalSinceReferenceDate,
            duration_seconds: s.durationSeconds,
            drop_percent: drop,
            has_check: 0, pad0: 0, pad1: 0, pad2: 0,
            check_low_hours: 0, check_high_hours: 0, check_actual_hours: 0
        )
    }

    /// Maps out-of-range fields to explicitly invalid sentinels (never clamping invalid bounds into valid ones).
    static func toCSegmentForEvaluation(_ s: DischargeSegment) -> muffle_core_metrics_CDischargeSegment {
        if let strict = toCSegmentStrict(s) { return strict }
        let drop: Int32 = Int32(exactly: s.dropPercent) ?? -1
        if let chk = s.calibrationCheck {
            let lo = Int32(exactly: chk.predictedLowHours)
            let hi = Int32(exactly: chk.predictedHighHours)
            let safeLo: Int32 = (lo != nil && hi != nil) ? lo! : 0
            let safeHi: Int32 = (lo != nil && hi != nil) ? hi! : -1
            return muffle_core_metrics_CDischargeSegment(
                recorded_at_ref: s.recordedAt.timeIntervalSinceReferenceDate,
                duration_seconds: s.durationSeconds,
                drop_percent: drop,
                has_check: 1, pad0: 0, pad1: 0, pad2: 0,
                check_low_hours: safeLo,
                check_high_hours: safeHi,
                check_actual_hours: chk.actualHoursToEndpoint
            )
        }
        return muffle_core_metrics_CDischargeSegment(
            recorded_at_ref: s.recordedAt.timeIntervalSinceReferenceDate,
            duration_seconds: s.durationSeconds,
            drop_percent: drop,
            has_check: 0, pad0: 0, pad1: 0, pad2: 0,
            check_low_hours: 0, check_high_hours: 0, check_actual_hours: 0
        )
    }

    static func fromCSegment(_ c: muffle_core_metrics_CDischargeSegment) -> DischargeSegment {
        let check: BatteryHeldOutRun? = c.has_check != 0
            ? BatteryHeldOutRun(
                predictedLowHours: Int(c.check_low_hours),
                predictedHighHours: Int(c.check_high_hours),
                actualHoursToEndpoint: c.check_actual_hours
            )
            : nil
        return DischargeSegment(
            recordedAt: Date(timeIntervalSinceReferenceDate: c.recorded_at_ref),
            durationSeconds: c.duration_seconds,
            dropPercent: Int(c.drop_percent),
            calibrationCheck: check
        )
    }

    static func toCEvalConfigStrict(_ cfg: BatteryForecastConfig, hasPendingCheck: Bool) -> muffle_core_metrics_CBatteryEvalConfig? {
        guard let target = Int32(exactly: cfg.targetEndpointPercent),
              let req = Int32(exactly: cfg.requiredGroupCount),
              let minDrop = Int32(exactly: cfg.minDropPerGroupPercent),
              let retDays = Int32(exactly: cfg.sampleRetentionDays) else { return nil }
        return muffle_core_metrics_CBatteryEvalConfig(
            target_endpoint: target,
            required_groups: req,
            min_drop_per_group: minDrop,
            sample_retention_days: retDays,
            display_freshness_limit: cfg.displayFreshnessLimit,
            max_rate_variation_ratio: cfg.maxRateVariationRatio,
            max_width_to_midpoint_ratio: cfg.maxWidthToMidpointRatio,
            external_calibrated: cfg.calibration.isValidated ? 1 : 0,
            has_pending_check: hasPendingCheck ? 1 : 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0
        )
    }

    // MARK: - Gregorian Date Math & Bucket Accumulation

    /// Independent pure-Swift proleptic Gregorian civil-date conversion matching v0.3.0 and Blood bit-for-bit,
    /// used both as a trap-recovery fallback (A-S3-17) and to verify destructive prune/filter results (A-S3-26).
    private static func independentHourUTCStartEpoch(year: Int, month: Int, day: Int, hour: Int, utcOffsetSeconds: Int) -> Int64? {
        guard (1...9999).contains(year),
              (-64_800...64_800).contains(utcOffsetSeconds),
              (1...12).contains(month),
              (0...23).contains(hour) else { return nil }
        let maxDay: Int
        switch month {
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = leap ? 29 : 28
        case 4, 6, 9, 11:
            maxDay = 30
        default:
            maxDay = 31
        }
        guard (1...maxDay).contains(day) else { return nil }
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = y / 400
        let yoe = y - era * 400
        let doy = (153 * Int64(month + (month > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return days * 86_400 + Int64(hour) * 3_600 - Int64(utcOffsetSeconds)
    }

    private static func fallbackHourUTCStart(year: Int, month: Int, day: Int, hour: Int, utcOffsetSeconds: Int) -> Double? {
        independentHourUTCStartEpoch(year: year, month: month, day: day, hour: hour, utcOffsetSeconds: utcOffsetSeconds)
            .map(Double.init)
    }

    static func hourUTCStart(year: Int, month: Int, day: Int, hour: Int, utcOffsetSeconds: Int) -> Double? {
        if let hook = hourUTCStartHook {
            do {
                if let hooked = try hook(year, month, day, hour, utcOffsetSeconds) {
                    return hooked
                }
            } catch {
                return fallbackHourUTCStart(year: year, month: month, day: day, hour: hour, utcOffsetSeconds: utcOffsetSeconds)
            }
        }
        do {
            let res = try BloodRuntime.call {
                muffle_metrics_hour_utc_start(
                    Int64(year), Int64(month), Int64(day), Int64(hour), Int64(utcOffsetSeconds)
                )
            }
            return res.valid == 1 ? Double(res.epoch_seconds) : nil
        } catch {
            // Distinguish Blood trap/entry failure from invalid civil date so elapsed listening slices survive (A-S3-17).
            return fallbackHourUTCStart(year: year, month: month, day: day, hour: hour, utcOffsetSeconds: utcOffsetSeconds)
        }
    }

    static func accumulateBucketSeconds(existing: Double, delta: Double) -> Double {
        if let res = try? BloodRuntime.call({ muffle_metrics_accumulate_seconds(existing, delta) }),
           res.isFinite, res >= 0, res <= HourBucket.maxSecondsPerHour {
            return res
        }
        let base = existing.isFinite && existing > 0 ? existing : 0
        let add = delta.isFinite && delta > 0 ? delta : 0
        return min(base + add, HourBucket.maxSecondsPerHour)
    }

    static func stepBatterySample(
        validFlags: Bool,
        percent: Int,
        charging: Bool,
        uptime: Double,
        anchorPercent: Int?,
        anchorUptime: Double?,
        pendingCheckStartUptime: Double?,
        maxUnobserved: Double,
        targetEndpoint: Int
    ) -> muffle_core_metrics_CBatteryStepResult? {
        guard let pct32 = Int32(exactly: percent),
              let tgt32 = Int32(exactly: targetEndpoint) else { return nil }
        let hasAnchor: UInt8 = (anchorPercent != nil && anchorUptime != nil) ? 1 : 0
        let ancPct: Int32 = anchorPercent.flatMap(Int32.init(exactly:)) ?? -1
        if hasAnchor != 0 && ancPct < 0 { return nil }
        return try? BloodRuntime.call {
            muffle_metrics_step_battery_sample(
                validFlags ? 1 : 0,
                pct32,
                charging ? 1 : 0,
                uptime,
                hasAnchor,
                ancPct,
                anchorUptime ?? 0,
                pendingCheckStartUptime != nil ? 1 : 0,
                pendingCheckStartUptime ?? 0,
                maxUnobserved,
                tgt32
            )
        }
    }

    // MARK: - Throwing History Filter, Merge, Prune, and Rollups (A-S3-01, A-S3-07, N-S3-01)

    static func filterValidHistoryChecked(_ buckets: [HourBucket], cutoff: Date?) throws -> [HourBucket] {
        guard !buckets.isEmpty else { return [] }
        let cInput = buckets.map(toCBucket)
        let hasCutoff: UInt8 = cutoff != nil ? 1 : 0
        let cutoffRef = cutoff?.timeIntervalSinceReferenceDate ?? 0.0
        var out = Array(repeating: zeroBucket, count: cInput.count)
        var hookedResult: muffle_core_wire_WireResult?
        if let hook = filterValidHistoryHook {
            do {
                hookedResult = try hook(cInput, cutoff)
            } catch {
                throw BloodMetricsBridgeError.trapOrEntryFailure(operation: "filter_valid_history")
            }
        }
        let res: muffle_core_wire_WireResult
        if let hookedResult {
            res = hookedResult
        } else {
            do {
                res = try BloodRuntime.withNonNullBufferInput(cInput, default: zeroBucket) { inPtr, inLen in
                    try BloodRuntime.withNonNullBufferOutput(&out, default: zeroBucket) { outPtr, outLen in
                        try BloodRuntime.call {
                            muffle_metrics_filter_valid_history(inPtr, inLen, hasCutoff, cutoffRef, outPtr, outLen)
                        }
                    }
                }
            } catch {
                throw BloodMetricsBridgeError.trapOrEntryFailure(operation: "filter_valid_history")
            }
        }
        guard res.status == 0 else {
            throw BloodMetricsBridgeError.invalidStatus(operation: "filter_valid_history", status: res.status)
        }
        guard res.written == res.required, res.written <= UInt64(out.count) else {
            throw BloodMetricsBridgeError.countOutOfBounds(operation: "filter_valid_history")
        }
        let written = Int(res.written)
        let result = (0..<written).map { fromCBucket(out[$0]) }
        // Independently verify destructive filter results against pure-Swift retention bounds so a faulty
        // consistent-zero or unwritten output can never discard fresh history buckets (A-S3-26).
        let expected = independentFilterValidHistory(buckets, cutoff: cutoff)
        guard result.count == expected.count else {
            throw BloodMetricsBridgeError.invalidResult(operation: "filter_valid_history")
        }
        for (actual, want) in zip(result, expected) {
            guard actual.key == want.key,
                  actual.seconds.isFinite,
                  abs(actual.seconds - want.seconds) <= 1e-6 else {
                throw BloodMetricsBridgeError.invalidResult(operation: "filter_valid_history")
            }
        }
        return result
    }

    static func mergePruneHistoryCChecked(
        _ cInput: [muffle_core_metrics_CHourBucket],
        cutoff: Date?,
        verifyFullEquivalence: Bool = true
    ) throws -> [muffle_core_metrics_CHourBucket] {
        guard !cInput.isEmpty else { return [] }
        let hasCutoff: UInt8 = cutoff != nil ? 1 : 0
        let cutoffRef = cutoff?.timeIntervalSinceReferenceDate ?? 0.0
        var out = Array(repeating: zeroBucket, count: cInput.count)
        var hookedResult: muffle_core_wire_WireResult?
        if let hook = mergePruneHistoryHook {
            do {
                hookedResult = try hook(cInput, cutoff)
            } catch {
                throw BloodMetricsBridgeError.trapOrEntryFailure(operation: "merge_prune_history")
            }
        }
        let res: muffle_core_wire_WireResult
        if let hookedResult {
            res = hookedResult
        } else {
            do {
                res = try BloodRuntime.withNonNullBufferInput(cInput, default: zeroBucket) { inPtr, inLen in
                    try BloodRuntime.withNonNullBufferOutput(&out, default: zeroBucket) { outPtr, outLen in
                        try BloodRuntime.call {
                            muffle_metrics_merge_prune_history(inPtr, inLen, hasCutoff, cutoffRef, outPtr, outLen)
                        }
                    }
                }
            } catch {
                throw BloodMetricsBridgeError.trapOrEntryFailure(operation: "merge_prune_history")
            }
        }
        guard res.status == 0 else {
            throw BloodMetricsBridgeError.invalidStatus(operation: "merge_prune_history", status: res.status)
        }
        guard res.written == res.required, res.written <= UInt64(out.count) else {
            throw BloodMetricsBridgeError.countOutOfBounds(operation: "merge_prune_history")
        }
        let written = Int(res.written)
        let result = written == out.count ? out : Array(out.prefix(written))
        if verifyFullEquivalence {
            // Independently verify destructive merge+prune results against pure-Swift retention bounds so a faulty
            // consistent-zero or unwritten output can never trigger automatic removal of fresh history (A-S3-26).
            let expected = independentMergePruneHistory(cInput.map(fromCBucket), cutoff: cutoff)
            guard result.count == expected.count else {
                throw BloodMetricsBridgeError.invalidResult(operation: "merge_prune_history")
            }
            for (actualC, want) in zip(result, expected) {
                let actual = fromCBucket(actualC)
                guard actual.key == want.key,
                      actual.seconds.isFinite,
                      abs(actual.seconds - want.seconds) <= 1e-6 else {
                    throw BloodMetricsBridgeError.invalidResult(operation: "merge_prune_history")
                }
            }
        } else {
            // Zero-allocation read-only sanity guard for chart display (catches consistent-zero & unwritten output).
            if result.isEmpty {
                for raw in cInput {
                    if independentBucketIsValid(fromCBucket(raw), cutoff: cutoff) {
                        throw BloodMetricsBridgeError.invalidResult(operation: "merge_prune_history")
                    }
                }
            } else {
                for raw in result {
                    guard raw.seconds.isFinite, raw.seconds > 0, raw.seconds <= HourBucket.maxSecondsPerHour,
                          independentBucketIsValid(fromCBucket(raw), cutoff: cutoff) else {
                        throw BloodMetricsBridgeError.invalidResult(operation: "merge_prune_history")
                    }
                }
            }
        }
        return result
    }

    private static let appleRefEpochOffset: Int64 = 978_307_200

    private static func independentBucketIsValid(_ bucket: HourBucket, cutoff: Date?) -> Bool {
        guard bucket.seconds.isFinite, bucket.seconds > 0,
              let startEpoch = independentHourUTCStartEpoch(
                  year: bucket.key.year, month: bucket.key.month, day: bucket.key.day,
                  hour: bucket.key.hour, utcOffsetSeconds: bucket.key.utcOffsetSeconds
              ) else { return false }
        guard let cutoff else { return true }
        let cutoffRef = cutoff.timeIntervalSinceReferenceDate
        guard cutoffRef.isFinite else { return true }
        return Double(startEpoch + 3_600 - appleRefEpochOffset) >= cutoffRef
    }

    private static func independentFilterValidHistory(_ buckets: [HourBucket], cutoff: Date?) -> [HourBucket] {
        buckets.filter { independentBucketIsValid($0, cutoff: cutoff) }
    }

    private static func independentMergePruneHistory(_ buckets: [HourBucket], cutoff: Date?) -> [HourBucket] {
        var merged: [HourBucketKey: Double] = [:]
        merged.reserveCapacity(buckets.count)
        for b in buckets where independentBucketIsValid(b, cutoff: cutoff) {
            merged[b.key] = min(HourBucket.maxSecondsPerHour, (merged[b.key] ?? 0) + b.seconds)
        }
        return merged.map { HourBucket(key: $0.key, seconds: $0.value) }.sorted { lhs, rhs in
            let lEpoch = independentHourUTCStartEpoch(
                year: lhs.key.year, month: lhs.key.month, day: lhs.key.day,
                hour: lhs.key.hour, utcOffsetSeconds: lhs.key.utcOffsetSeconds
            ) ?? Int64.min
            let rEpoch = independentHourUTCStartEpoch(
                year: rhs.key.year, month: rhs.key.month, day: rhs.key.day,
                hour: rhs.key.hour, utcOffsetSeconds: rhs.key.utcOffsetSeconds
            ) ?? Int64.min
            if lEpoch != rEpoch { return lEpoch < rEpoch }
            return (lhs.key.year, lhs.key.month, lhs.key.day, lhs.key.hour, lhs.key.utcOffsetSeconds)
                < (rhs.key.year, rhs.key.month, rhs.key.day, rhs.key.hour, rhs.key.utcOffsetSeconds)
        }
    }

    static func mergePruneHistoryChecked(_ buckets: [HourBucket], cutoff: Date?) throws -> [HourBucket] {
        guard !buckets.isEmpty else { return [] }
        return try mergePruneHistoryCChecked(buckets.map(toCBucket), cutoff: cutoff).map(fromCBucket)
    }

    static func rollupDayC(_ cInput: [muffle_core_metrics_CHourBucket], year: Int, month: Int, day: Int) -> (groups: [Double], total: Double) {
        var out = [Double](repeating: 0, count: 6)
        guard let res = try? BloodRuntime.withNonNullBufferInput(cInput, default: zeroBucket, { inPtr, inLen in
            try BloodRuntime.withNonNullBufferOutput(&out, default: 0.0) { outPtr, outLen in
                try BloodRuntime.call {
                    muffle_metrics_rollup_day(inPtr, inLen, Int64(year), Int64(month), Int64(day), outPtr, outLen)
                }
            }
        }), res.status == 0, res.count == 6 else {
            return ([Double](repeating: 0, count: 6), 0)
        }
        return (out, res.total_seconds)
    }

    static func rollupWeekC(
        _ cInput: [muffle_core_metrics_CHourBucket],
        years: [Int64],
        months: [Int64],
        days: [Int64]
    ) -> (days: [Double], total: Double) {
        guard years.count == 7, months.count == 7, days.count == 7 else {
            return ([Double](repeating: 0, count: 7), 0)
        }
        var out = [Double](repeating: 0, count: 7)
        // Allocate three independent raw stack buffers so identical CoW Swift arrays
        // NEVER alias across the C-ABI boundary (A-S3-08).
        let res: muffle_core_metrics_RollupResult? = withUnsafeTemporaryAllocation(of: Int64.self, capacity: 7) { yBuf in
            withUnsafeTemporaryAllocation(of: Int64.self, capacity: 7) { mBuf in
                withUnsafeTemporaryAllocation(of: Int64.self, capacity: 7) { dBuf in
                    for i in 0..<7 {
                        yBuf[i] = years[i]
                        mBuf[i] = months[i]
                        dBuf[i] = days[i]
                    }
                    guard let yPtr = yBuf.baseAddress, let mPtr = mBuf.baseAddress, let dPtr = dBuf.baseAddress else {
                        return nil
                    }
                    return try? BloodRuntime.withNonNullBufferInput(cInput, default: zeroBucket) { inPtr, inLen in
                        try BloodRuntime.withNonNullBufferOutput(&out, default: 0.0) { outPtr, outLen in
                            try BloodRuntime.call {
                                muffle_metrics_rollup_week(inPtr, inLen, yPtr, 7, mPtr, 7, dPtr, 7, outPtr, outLen)
                            }
                        }
                    }
                }
            }
        }
        guard let res, res.status == 0, res.count == 7 else {
            return ([Double](repeating: 0, count: 7), 0)
        }
        return (out, res.total_seconds)
    }

    static func rollupMonthC(_ cInput: [muffle_core_metrics_CHourBucket], year: Int, month: Int, daysInMonth: Int) -> (bins: [Double], total: Double) {
        let binCount = daysInMonth > 28 ? 5 : 4
        var out = [Double](repeating: 0, count: binCount)
        guard let res = try? BloodRuntime.withNonNullBufferInput(cInput, default: zeroBucket, { inPtr, inLen in
            try BloodRuntime.withNonNullBufferOutput(&out, default: 0.0) { outPtr, outLen in
                try BloodRuntime.call {
                    muffle_metrics_rollup_month(inPtr, inLen, Int64(year), Int64(month), Int64(daysInMonth), outPtr, outLen)
                }
            }
        }), res.status == 0, Int(res.count) == binCount else {
            return ([Double](repeating: 0, count: binCount), 0)
        }
        return (out, res.total_seconds)
    }

    // MARK: - Duration Formatting

    private static func formatString(_ call: (UnsafeMutablePointer<UInt8>, Int) throws -> muffle_core_wire_WireResult) -> String {
        var buf = [UInt8](repeating: 0, count: 64)
        guard let r1 = try? BloodRuntime.withNonNullOutput(&buf, { try call($0, $1) }) else { return "" }
        if r1.status == 0 {
            guard r1.written == r1.required, r1.written <= UInt64(buf.count) else { return "" }
            return String(decoding: buf.prefix(Int(r1.written)), as: UTF8.self)
        }
        if r1.status == 8, r1.required > 0, r1.required <= 1024 {
            let expected = r1.required
            buf = [UInt8](repeating: 0, count: Int(expected))
            guard let r2 = try? BloodRuntime.withNonNullOutput(&buf, { try call($0, $1) }),
                  r2.status == 0, r2.written == expected, r2.required == expected, r2.written <= UInt64(buf.count) else {
                return ""
            }
            return String(decoding: buf.prefix(Int(r2.written)), as: UTF8.self)
        }
        return ""
    }

    static func shortDuration(seconds: Double, showZero: Bool) -> String {
        formatString { outPtr, outLen in
            try BloodRuntime.call {
                muffle_metrics_format_short_duration(seconds, showZero ? 1 : 0, outPtr, outLen)
            }
        }
    }

    static func spokenDuration(seconds: Double) -> String {
        formatString { outPtr, outLen in
            try BloodRuntime.call {
                muffle_metrics_format_spoken_duration(seconds, outPtr, outLen)
            }
        }
    }

    static func relativeFreshness(ageSeconds: TimeInterval) -> String {
        formatString { outPtr, outLen in
            try BloodRuntime.call {
                muffle_metrics_format_relative_freshness(ageSeconds, outPtr, outLen)
            }
        }
    }

    // MARK: - Battery Retention (Throwing), Prediction, Evaluation, Notice Policy

    static func pruneBatterySegmentsChecked(_ segments: [DischargeSegment], retentionDays: Int, now: Date) throws -> [DischargeSegment] {
        guard !segments.isEmpty else { return [] }
        guard let rDays = Int32(exactly: retentionDays), rDays >= 0 else {
            throw BloodMetricsBridgeError.integerOutOfRange(operation: "prune_battery_segments")
        }
        let cInput = segments.map(toCSegmentForEvaluation)
        let nowRef = now.timeIntervalSinceReferenceDate
        var out = Array(repeating: zeroSegment, count: cInput.count)
        var hookedResult: muffle_core_wire_WireResult?
        if let hook = pruneBatterySegmentsHook {
            do {
                hookedResult = try hook(cInput, rDays, nowRef)
            } catch {
                throw BloodMetricsBridgeError.trapOrEntryFailure(operation: "prune_battery_segments")
            }
        }
        let res: muffle_core_wire_WireResult
        if let hookedResult {
            res = hookedResult
        } else {
            do {
                res = try BloodRuntime.withNonNullBufferInput(cInput, default: zeroSegment) { inPtr, inLen in
                    try BloodRuntime.withNonNullBufferOutput(&out, default: zeroSegment) { outPtr, outLen in
                        try BloodRuntime.call {
                            muffle_metrics_prune_battery_segments(inPtr, inLen, rDays, nowRef, outPtr, outLen)
                        }
                    }
                }
            } catch {
                throw BloodMetricsBridgeError.trapOrEntryFailure(operation: "prune_battery_segments")
            }
        }
        guard res.status == 0 else {
            throw BloodMetricsBridgeError.invalidStatus(operation: "prune_battery_segments", status: res.status)
        }
        guard res.written == res.required, res.written <= UInt64(out.count) else {
            throw BloodMetricsBridgeError.countOutOfBounds(operation: "prune_battery_segments")
        }
        guard nowRef.isFinite else {
            throw BloodMetricsBridgeError.invalidResult(operation: "prune_battery_segments")
        }
        let written = Int(res.written)
        // Independently verify destructive battery pruning against pure-Swift retention bounds so a faulty
        // consistent-zero or unwritten output can never drop fresh discharge segments (A-S3-26).
        let cutoffRef = nowRef - Double(rDays) * 86_400.0
        let expectedC = cInput.filter { seg in
            seg.recorded_at_ref.isFinite && seg.recorded_at_ref >= cutoffRef
                && seg.duration_seconds.isFinite && seg.duration_seconds > 0
                && (0...100).contains(seg.drop_percent)
        }
        guard written == expectedC.count else {
            throw BloodMetricsBridgeError.invalidResult(operation: "prune_battery_segments")
        }
        for i in 0..<written {
            let actual = out[i]
            let want = expectedC[i]
            guard actual.recorded_at_ref.bitPattern == want.recorded_at_ref.bitPattern,
                  actual.duration_seconds.bitPattern == want.duration_seconds.bitPattern,
                  actual.drop_percent == want.drop_percent,
                  actual.has_check == want.has_check,
                  actual.check_low_hours == want.check_low_hours,
                  actual.check_high_hours == want.check_high_hours,
                  actual.check_actual_hours.bitPattern == want.check_actual_hours.bitPattern else {
                throw BloodMetricsBridgeError.invalidResult(operation: "prune_battery_segments")
            }
        }
        return (0..<written).map { fromCSegment(out[$0]) }
    }

    static func predictBattery(
        segments: [DischargeSegment],
        now: Date,
        percent: Int,
        allowEarly: Bool,
        config: BatteryForecastConfig
    ) -> muffle_core_metrics_CBatteryPredResult? {
        if let hook = predictBatteryHook { return hook() }
        guard let pct32 = Int32(exactly: percent),
              var cfg = toCEvalConfigStrict(config, hasPendingCheck: false) else { return nil }
        let cInput = segments.map(toCSegmentForEvaluation)
        return try? BloodRuntime.withNonNullBufferInput(cInput, default: zeroSegment) { inPtr, inLen in
            try BloodRuntime.call {
                muffle_metrics_battery_predict(
                    inPtr, inLen, now.timeIntervalSinceReferenceDate,
                    pct32, allowEarly ? 1 : 0, &cfg
                )
            }
        }
    }

    static func evaluateBattery(
        segments: [DischargeSegment],
        now: Date,
        enabled: Bool,
        paused: Bool,
        connected: Bool,
        lastReading: BatteryReadingRecord?,
        liveAgeSeconds: TimeInterval?,
        config: BatteryForecastConfig,
        hasPendingCheck: Bool
    ) -> muffle_core_metrics_CBatteryEvalResult? {
        if let hook = evaluateBatteryHook { return hook() }
        guard var cfg = toCEvalConfigStrict(config, hasPendingCheck: hasPendingCheck) else { return nil }
        let hasReading: UInt8
        let readingPct: Int32
        let readingChg: UInt8
        let readingRef: Double
        if let lr = lastReading {
            if let pct32 = Int32(exactly: lr.percent) {
                hasReading = 1
                readingPct = pct32
            } else {
                hasReading = 1
                readingPct = -1 // Explicitly invalid percent (never clamped into 0...100)
            }
            readingChg = lr.charging ? 1 : 0
            readingRef = lr.recordedAt.timeIntervalSinceReferenceDate
        } else {
            hasReading = 0
            readingPct = 0
            readingChg = 0
            readingRef = 0
        }
        // These states return before evaluation reads any discharge history. Keep the checked
        // call for freshness and suppression, without converting an unused month of segments.
        let cInput = enabled && !paused && connected ? segments.map(toCSegmentForEvaluation) : []
        return try? BloodRuntime.withNonNullBufferInput(cInput, default: zeroSegment) { inPtr, inLen in
            try BloodRuntime.call {
                muffle_metrics_battery_evaluate(
                    inPtr, inLen, now.timeIntervalSinceReferenceDate,
                    enabled ? 1 : 0, paused ? 1 : 0, connected ? 1 : 0,
                    hasReading, readingPct, readingChg, readingRef,
                    liveAgeSeconds != nil ? 1 : 0,
                    liveAgeSeconds ?? 0,
                    &cfg
                )
            }
        }
    }

    static func canClaimCalibrationNotice(
        stopped: Bool,
        sample: Bool,
        sleeping: Bool,
        connectedMatch: Bool,
        alreadyShown: Bool,
        phase: BatteryCalibrationPhase?
    ) -> Bool {
        let phaseKind: UInt8 = switch phase {
        case nil: 0
        case .calibrating: 1
        case .rechecking: 2
        case .complete: 3
        }
        return (try? BloodRuntime.call {
            muffle_metrics_can_claim_notice(
                stopped ? 1 : 0, sample ? 1 : 0, sleeping ? 1 : 0,
                connectedMatch ? 1 : 0, alreadyShown ? 1 : 0, phaseKind
            )
        }) == 1
    }

    // MARK: - Stateless JSON Codecs (Runs Directly on StoreIO Utility Queue)

    /// Recognise only the exact modern UTC form emitted by Muffle. Foundation remains authoritative
    /// for historical calendars, fractions, offsets and all other spellings.
    private static func wholeUTC(_ bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        guard bytes.count == 20, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
              bytes[13] == 58, bytes[16] == 58, bytes[19] == 90 else { return nil }
        func pair(_ offset: Int) -> Int? {
            let a = Int(bytes[offset]) - 48
            let b = Int(bytes[offset + 1]) - 48
            guard (0...9).contains(a), (0...9).contains(b) else { return nil }
            return 10 * a + b
        }
        guard let century = pair(0), let year = pair(2), century * 100 + year >= 1970,
              let month = pair(5), let day = pair(8), let hour = pair(11),
              let minute = pair(14), minute < 60, let second = pair(17), second < 60,
              let start = independentHourUTCStartEpoch(
                year: century * 100 + year, month: month, day: day, hour: hour, utcOffsetSeconds: 0
              ) else { return nil }
        return Date(timeIntervalSinceReferenceDate: Double(start + Int64(minute * 60 + second) - appleRefEpochOffset))
    }

    /// A sufficient proof only for the writer's compact layout. On any other spelling or
    /// disagreement, run the original independent decoder with its full tolerance and errors.
    private struct SavedFields {
        let bytes: UnsafeBufferPointer<UInt8>
        var cursor = 0

        @inline(__always)
        mutating func take(_ text: StaticString) -> Bool {
            let length = text.utf8CodeUnitCount
            guard length <= bytes.count - cursor, let base = bytes.baseAddress,
                  text.withUTF8Buffer({ token in
                      guard let start = token.baseAddress else { return false }
                      return memcmp(base + cursor, start, length) == 0
                  }) else { return false }
            cursor += length
            return true
        }

        mutating func integer() -> Int? {
            let start = cursor
            var number = 0
            while cursor < bytes.count, (48...57).contains(bytes[cursor]) {
                guard cursor - start < 9 else { return nil }
                number = number * 10 + Int(bytes[cursor]) - 48
                cursor += 1
            }
            guard cursor > start, cursor == start + 1 || bytes[start] != 48 else { return nil }
            return number
        }

        mutating func decimal(_ expected: Double) -> Bool {
            let start = cursor
            guard let whole = integer(), expected.isFinite else { return false }
            guard take(".") else { return Double(whole) == expected }
            let firstDigit = cursor
            // A decimal with hundreds of leading zeros can underflow to zero in Double.init
            // while JSONDecoder throws. Leave every long spelling to the original verifier.
            while cursor < bytes.count, (48...57).contains(bytes[cursor]) {
                guard cursor - firstDigit < 17 else { return false }
                cursor += 1
            }
            guard cursor > firstDigit else { return false }
            return Double(String(decoding: bytes[start..<cursor], as: UTF8.self)) == expected
        }

        mutating func timestamp(_ expected: Date, writing: Bool) -> Bool {
            guard 20 <= bytes.count - cursor,
                  let date = wholeUTC(UnsafeBufferPointer(rebasing: bytes[cursor..<(cursor + 20)])) else { return false }
            cursor += 20
            // Muffle's encoder floors whole seconds. Never round a value returned by the reader.
            let reference = expected.timeIntervalSinceReferenceDate
            return date.timeIntervalSinceReferenceDate == (writing ? reference.rounded(.down) : reference)
        }

        mutating func history(_ file: HistoryStoreFile) -> Bool {
            guard take(#"{"buckets":["#) else { return false }
            for (index, bucket) in file.buckets.enumerated() {
                let key = bucket.key
                guard index == 0 || take(","),
                      take(#"{"key":{"day":"#), integer() == key.day,
                      take(#","hour":"#), integer() == key.hour,
                      take(#","month":"#), integer() == key.month,
                      take(#","utcOffsetSeconds":"#) else { return false }
                let negative = take("-")
                guard let offset = integer(), (!negative || offset != 0),
                      (negative ? -offset : offset) == key.utcOffsetSeconds,
                      take(#","year":"#), integer() == key.year,
                      take(#"},"seconds":"#), decimal(bucket.seconds), take("}") else { return false }
            }
            return take(#"],"schemaVersion":"#) && integer() == file.schemaVersion && take("}") && cursor == bytes.count
        }

        mutating func battery(_ file: BatteryStoreFile, writing: Bool) -> Bool {
            guard take("{") else { return false }
            if let last = file.lastReading {
                guard take(#""lastReading":{"charging":"#), take(last.charging ? "true" : "false"),
                      take(#","percent":"#), integer() == last.percent,
                      take(#","recordedAt":""#), timestamp(last.recordedAt, writing: writing),
                      take(#""},"#) else { return false }
            }
            guard take(#""schemaVersion":"#), integer() == file.schemaVersion,
                  take(#","segments":["#) else { return false }
            for (index, row) in file.segments.enumerated() {
                guard index == 0 || take(","), take("{") else { return false }
                if let check = row.calibrationCheck {
                    guard take(#""calibrationCheck":{"actualHoursToEndpoint":"#), decimal(check.actualHoursToEndpoint),
                          take(#","predictedHighHours":"#), integer() == check.predictedHighHours,
                          take(#","predictedLowHours":"#), integer() == check.predictedLowHours,
                          take("},") else { return false }
                }
                guard take(#""dropPercent":"#), integer() == row.dropPercent,
                      take(#","durationSeconds":"#), decimal(row.durationSeconds),
                      take(#","recordedAt":""#), timestamp(row.recordedAt, writing: writing),
                      take(#""}"#) else { return false }
            }
            return take("]}") && cursor == bytes.count
        }
    }

    private static func matchesHistory(_ data: Data, _ file: HistoryStoreFile) -> Bool {
        data.withUnsafeBytes { raw in
            var fields = SavedFields(bytes: raw.bindMemory(to: UInt8.self))
            return fields.history(file)
        }
    }

    private static func matchesBattery(_ data: Data, _ file: BatteryStoreFile, writing: Bool) -> Bool {
        data.withUnsafeBytes { raw in
            var fields = SavedFields(bytes: raw.bindMemory(to: UInt8.self))
            return fields.battery(file, writing: writing)
        }
    }

    /// Independent Swift ISO-8601 decoder supporting standard and fractional-second timestamps (matching
    /// `json_codec.blood`'s `parse_iso8601_ref`) used to verify Blood decoder output before establishing trust (A-S3-31).
    private static func makeIndependentJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = raw.utf8.withContiguousStorageIfAvailable({ wholeUTC($0) }) ?? nil { return date }
            let normalized = raw.uppercased()
            let fWhole = ISO8601DateFormatter()
            fWhole.formatOptions = [.withInternetDateTime]
            if let d = fWhole.date(from: normalized) { return d }
            let fFrac = ISO8601DateFormatter()
            fFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = fFrac.date(from: normalized) { return d }
            // Also support compact +HHMM / -HHMM timezone offsets accepted by `parse_iso8601_ref`.
            if normalized.count >= 5 {
                let tailIdx = normalized.index(normalized.endIndex, offsetBy: -5)
                let sign = normalized[tailIdx]
                if sign == "+" || sign == "-" {
                    let colonIdx = normalized.index(normalized.endIndex, offsetBy: -2)
                    let withColon = String(normalized[..<colonIdx]) + ":" + String(normalized[colonIdx...])
                    if let d = fWhole.date(from: withColon) ?? fFrac.date(from: withColon) { return d }
                }
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid ISO-8601 date")
        }
        return decoder
    }

    static func decodeHistoryJSON(_ data: Data, label: String, supportedVersion: Int) throws -> HistoryStoreFile {
        guard let sup = Int32(exactly: supportedVersion) else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "unsupported schema configuration")
        }
        let bytes = Array(data)
        var out = Array(repeating: zeroBucket, count: max(16, bytes.count / 64))
        func invoke(_ buf: inout [muffle_core_metrics_CHourBucket]) throws -> muffle_core_metrics_JsonCodecResult {
            if let hook = decodeHistoryJSONHook {
                return try hook(&buf)
            }
            return try BloodRuntime.withNonNullInput(bytes) { inPtr, inLen in
                try BloodRuntime.withNonNullBufferOutput(&buf, default: zeroBucket) { outPtr, outLen in
                    try BloodRuntime.call {
                        muffle_metrics_decode_history_json(inPtr, inLen, sup, outPtr, outLen)
                    }
                }
            }
        }
        var res: muffle_core_metrics_JsonCodecResult
        var expectedRetryCount: UInt64?
        do {
            res = try invoke(&out)
            if res.status == 3 {
                guard res.count > 0, res.count <= 2_000_000 else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
                }
                expectedRetryCount = res.count
                out = Array(repeating: zeroBucket, count: Int(res.count))
                res = try invoke(&out)
            }
        } catch let e as MetricsStoreError {
            throw e
        } catch {
            throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
        }
        switch res.status {
        case 0:
            guard Int(res.found_version) == supportedVersion else {
                throw MetricsStoreError.unsupportedSchemaVersion(file: label, found: Int(res.found_version), supported: supportedVersion)
            }
            guard res.count <= UInt64(out.count),
                  expectedRetryCount == nil || res.count == expectedRetryCount else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
            }
            let buckets = (0..<Int(res.count)).map { fromCBucket(out[$0]) }
            let decoded = HistoryStoreFile(schemaVersion: Int(res.found_version), buckets: buckets)
            try validateDecodedHistoryJSON(data, decoded: decoded, label: label)
            return decoded
        case 1:
            throw MetricsStoreError.unsupportedSchemaVersion(file: label, found: Int(res.found_version), supported: supportedVersion)
        default:
            throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
        }
    }

    /// Independent Swift verification of Blood-decoded history JSON against source bytes so a faulty
    /// empty/unwritten Blood decode can never establish trusted load state or erase records (A-S3-31).
    private static func validateDecodedHistoryJSON(_ data: Data, decoded: HistoryStoreFile, label: String) throws {
        if matchesHistory(data, decoded) { return }
        let expected: HistoryStoreFile
        do {
            expected = try makeIndependentJSONDecoder().decode(HistoryStoreFile.self, from: data)
        } catch {
            throw MetricsStoreError.unreadableFile(file: label, reason: "decoded history JSON failed independent verification")
        }
        guard decoded.schemaVersion == expected.schemaVersion,
              decoded.buckets.count == expected.buckets.count else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "decoded history JSON cardinality mismatch")
        }
        for (actual, want) in zip(decoded.buckets, expected.buckets) {
            guard actual.key == want.key,
                  actual.seconds.isFinite, want.seconds.isFinite,
                  abs(actual.seconds - want.seconds) <= 1e-6 else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "decoded history JSON content mismatch")
            }
        }
    }

    static func encodeHistoryJSON(_ file: HistoryStoreFile, label: String) throws -> Data {
        guard let schemaVer = Int32(exactly: file.schemaVersion) else {
            throw MetricsStoreError.writeFailed(file: label, reason: "invalid schema version range")
        }
        let limit = maxJSONBytes
        let cBuckets = file.buckets.map(toCBucket)
        let initCap = encodeInitialCapacityOverride ?? min(max(128, cBuckets.count * 120), max(128, limit + 1))
        var out = [UInt8](repeating: 0, count: initCap)
        func invoke(_ buf: inout [UInt8]) throws -> muffle_core_wire_WireResult {
            if let hook = encodeHistoryJSONHook, let injected = try hook() {
                return injected
            }
            return try BloodRuntime.withNonNullBufferInput(cBuckets, default: zeroBucket) { inPtr, inLen in
                try BloodRuntime.withNonNullOutput(&buf) { outPtr, outLen in
                    try BloodRuntime.call {
                        muffle_metrics_encode_history_json(schemaVer, inPtr, inLen, outPtr, outLen)
                    }
                }
            }
        }
        do {
            var res = try invoke(&out)
            var expectedRetryBytes: UInt64?
            if res.status == 8 {
                guard res.required > 0, res.required <= UInt64(limit) else {
                    throw MetricsStoreError.writeFailed(file: label, reason: "encoded JSON exceeds storage size limit")
                }
                expectedRetryBytes = res.required
                out = [UInt8](repeating: 0, count: Int(res.required))
                res = try invoke(&out)
            }
            guard res.status == 0, res.written > 0, res.written == res.required,
                  res.written <= UInt64(out.count),
                  expectedRetryBytes == nil || res.written == expectedRetryBytes else {
                throw MetricsStoreError.writeFailed(file: label, reason: "JSON encoding failed")
            }
            guard res.written <= UInt64(limit) else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded JSON exceeds storage size limit")
            }
            let data = Data(out.prefix(Int(res.written)))
            try validateEncodedHistoryJSON(data, expected: file, label: label)
            return data
        } catch let e as MetricsStoreError {
            throw e
        } catch {
            throw MetricsStoreError.writeFailed(file: label, reason: error.localizedDescription)
        }
    }

    /// Independent Swift schema and semantic verification of Blood-encoded history JSON before authorizing
    /// destructive file replacement (A-S3-25). Rejections throw retryable `.writeFailed`.
    static func validateEncodedHistoryJSON(_ data: Data, expected: HistoryStoreFile, label: String) throws {
        if matchesHistory(data, expected) { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: HistoryStoreFile
        do {
            decoded = try decoder.decode(HistoryStoreFile.self, from: data)
        } catch {
            throw MetricsStoreError.writeFailed(file: label, reason: "encoded history JSON failed schema validation")
        }
        guard decoded.schemaVersion == expected.schemaVersion,
              decoded.buckets.count == expected.buckets.count else {
            throw MetricsStoreError.writeFailed(file: label, reason: "encoded history JSON failed schema validation")
        }
        for (actual, want) in zip(decoded.buckets, expected.buckets) {
            guard actual.key == want.key,
                  actual.seconds.isFinite,
                  abs(actual.seconds - want.seconds) <= 1e-6 else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded history JSON failed content validation")
            }
        }
    }

    static func decodeBatteryJSON(_ data: Data, label: String, supportedVersion: Int) throws -> BatteryStoreFile {
        guard let sup = Int32(exactly: supportedVersion) else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "unsupported schema configuration")
        }
        let bytes = Array(data)
        var out = Array(repeating: zeroSegment, count: max(16, bytes.count / 64))
        func invoke(_ buf: inout [muffle_core_metrics_CDischargeSegment]) throws -> muffle_core_metrics_JsonCodecResult {
            if let hook = decodeBatteryJSONHook {
                return try hook(&buf)
            }
            return try BloodRuntime.withNonNullInput(bytes) { inPtr, inLen in
                try BloodRuntime.withNonNullBufferOutput(&buf, default: zeroSegment) { outPtr, outLen in
                    try BloodRuntime.call {
                        muffle_metrics_decode_battery_json(inPtr, inLen, sup, outPtr, outLen)
                    }
                }
            }
        }
        var res: muffle_core_metrics_JsonCodecResult
        var expectedRetryCount: UInt64?
        do {
            res = try invoke(&out)
            if res.status == 3 {
                guard res.count > 0, res.count <= 2_000_000 else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
                }
                expectedRetryCount = res.count
                out = Array(repeating: zeroSegment, count: Int(res.count))
                res = try invoke(&out)
            }
        } catch let e as MetricsStoreError {
            throw e
        } catch {
            throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
        }
        switch res.status {
        case 0:
            guard Int(res.found_version) == supportedVersion else {
                throw MetricsStoreError.unsupportedSchemaVersion(file: label, found: Int(res.found_version), supported: supportedVersion)
            }
            guard res.count <= UInt64(out.count),
                  expectedRetryCount == nil || res.count == expectedRetryCount else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
            }
            let segments = (0..<Int(res.count)).map { fromCSegment(out[$0]) }
            let last: BatteryReadingRecord? = res.has_last_reading != 0
                ? BatteryReadingRecord(
                    percent: Int(res.last_percent),
                    charging: res.last_charging != 0,
                    recordedAt: Date(timeIntervalSinceReferenceDate: res.last_recorded_ref)
                )
                : nil
            let decoded = BatteryStoreFile(schemaVersion: Int(res.found_version), segments: segments, lastReading: last)
            try validateDecodedBatteryJSON(data, decoded: decoded, label: label)
            return decoded
        case 1:
            throw MetricsStoreError.unsupportedSchemaVersion(file: label, found: Int(res.found_version), supported: supportedVersion)
        default:
            throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
        }
    }

    /// Independent Swift verification of Blood-decoded battery JSON against source bytes so a faulty
    /// empty/unwritten Blood decode can never establish trusted load state or erase records (A-S3-31).
    private static func validateDecodedBatteryJSON(_ data: Data, decoded: BatteryStoreFile, label: String) throws {
        if matchesBattery(data, decoded, writing: false) { return }
        let expected: BatteryStoreFile
        do {
            expected = try makeIndependentJSONDecoder().decode(BatteryStoreFile.self, from: data)
        } catch {
            throw MetricsStoreError.unreadableFile(file: label, reason: "decoded battery JSON failed independent verification")
        }
        guard decoded.schemaVersion == expected.schemaVersion,
              decoded.segments.count == expected.segments.count else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "decoded battery JSON cardinality mismatch")
        }
        for (actual, want) in zip(decoded.segments, expected.segments) {
            guard actual.dropPercent == want.dropPercent,
                  actual.durationSeconds.isFinite, want.durationSeconds.isFinite,
                  abs(actual.durationSeconds - want.durationSeconds) <= 1e-6,
                  abs(actual.recordedAt.timeIntervalSinceReferenceDate - want.recordedAt.timeIntervalSinceReferenceDate) <= 1e-3 else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "decoded battery JSON content mismatch")
            }
            switch (actual.calibrationCheck, want.calibrationCheck) {
            case (nil, nil):
                break
            case (let a?, let w?):
                guard a.predictedLowHours == w.predictedLowHours,
                      a.predictedHighHours == w.predictedHighHours,
                      a.actualHoursToEndpoint.isFinite, w.actualHoursToEndpoint.isFinite,
                      abs(a.actualHoursToEndpoint - w.actualHoursToEndpoint) <= 1e-6 else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: "decoded battery JSON calibration check mismatch")
                }
            default:
                throw MetricsStoreError.unreadableFile(file: label, reason: "decoded battery JSON calibration check mismatch")
            }
        }
        switch (decoded.lastReading, expected.lastReading) {
        case (nil, nil):
            break
        case (let a?, let w?):
            guard a.percent == w.percent,
                  a.charging == w.charging,
                  abs(a.recordedAt.timeIntervalSinceReferenceDate - w.recordedAt.timeIntervalSinceReferenceDate) <= 1e-3 else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "decoded battery JSON lastReading mismatch")
            }
        default:
            throw MetricsStoreError.unreadableFile(file: label, reason: "decoded battery JSON lastReading mismatch")
        }
    }

    static func encodeBatteryJSON(_ file: BatteryStoreFile, label: String) throws -> Data {
        guard let schemaVer = Int32(exactly: file.schemaVersion) else {
            throw MetricsStoreError.writeFailed(file: label, reason: "invalid schema version range")
        }
        let limit = maxJSONBytes
        var cSegs: [muffle_core_metrics_CDischargeSegment] = []
        cSegs.reserveCapacity(file.segments.count)
        for s in file.segments {
            guard let cs = toCSegmentStrict(s) else {
                throw MetricsStoreError.writeFailed(file: label, reason: "invalid segment integer range")
            }
            cSegs.append(cs)
        }
        let hasLast: UInt8 = file.lastReading != nil ? 1 : 0
        let lastPct: Int32
        if let lr = file.lastReading {
            guard let lp = Int32(exactly: lr.percent) else {
                throw MetricsStoreError.writeFailed(file: label, reason: "invalid percent integer range")
            }
            lastPct = lp
        } else {
            lastPct = 0
        }
        let lastChg: UInt8 = (file.lastReading?.charging ?? false) ? 1 : 0
        let lastRef = file.lastReading?.recordedAt.timeIntervalSinceReferenceDate ?? 0
        let initCap = encodeInitialCapacityOverride ?? min(max(256, cSegs.count * 160 + 128), max(256, limit + 1))
        var out = [UInt8](repeating: 0, count: initCap)
        func invoke(_ buf: inout [UInt8]) throws -> muffle_core_wire_WireResult {
            if let hook = encodeBatteryJSONHook, let injected = try hook() {
                return injected
            }
            return try BloodRuntime.withNonNullBufferInput(cSegs, default: zeroSegment) { inPtr, inLen in
                try BloodRuntime.withNonNullOutput(&buf) { outPtr, outLen in
                    try BloodRuntime.call {
                        muffle_metrics_encode_battery_json(
                            schemaVer, inPtr, inLen,
                            hasLast, lastPct, lastChg, lastRef, outPtr, outLen
                        )
                    }
                }
            }
        }
        do {
            var res = try invoke(&out)
            var expectedRetryBytes: UInt64?
            if res.status == 8 {
                guard res.required > 0, res.required <= UInt64(limit) else {
                    throw MetricsStoreError.writeFailed(file: label, reason: "encoded JSON exceeds storage size limit")
                }
                expectedRetryBytes = res.required
                out = [UInt8](repeating: 0, count: Int(res.required))
                res = try invoke(&out)
            }
            guard res.status == 0, res.written > 0, res.written == res.required,
                  res.written <= UInt64(out.count),
                  expectedRetryBytes == nil || res.written == expectedRetryBytes else {
                throw MetricsStoreError.writeFailed(file: label, reason: "JSON encoding failed")
            }
            guard res.written <= UInt64(limit) else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded JSON exceeds storage size limit")
            }
            let data = Data(out.prefix(Int(res.written)))
            try validateEncodedBatteryJSON(data, expected: file, label: label)
            return data
        } catch let e as MetricsStoreError {
            throw e
        } catch {
            throw MetricsStoreError.writeFailed(file: label, reason: error.localizedDescription)
        }
    }

    /// Independent Swift schema and semantic verification of Blood-encoded battery JSON before authorizing
    /// destructive file replacement (A-S3-25). Rejections throw retryable `.writeFailed`.
    static func validateEncodedBatteryJSON(_ data: Data, expected: BatteryStoreFile, label: String) throws {
        if matchesBattery(data, expected, writing: true) { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: BatteryStoreFile
        do {
            decoded = try decoder.decode(BatteryStoreFile.self, from: data)
        } catch {
            throw MetricsStoreError.writeFailed(file: label, reason: "encoded battery JSON failed schema validation")
        }
        guard decoded.schemaVersion == expected.schemaVersion,
              decoded.segments.count == expected.segments.count else {
            throw MetricsStoreError.writeFailed(file: label, reason: "encoded battery JSON failed schema validation")
        }
        for (actual, want) in zip(decoded.segments, expected.segments) {
            guard actual.dropPercent == want.dropPercent,
                  actual.durationSeconds.isFinite,
                  abs(actual.durationSeconds - want.durationSeconds) <= 1e-6,
                  abs(actual.recordedAt.timeIntervalSinceReferenceDate - want.recordedAt.timeIntervalSinceReferenceDate) <= 1.0 else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded battery JSON failed content validation")
            }
            switch (actual.calibrationCheck, want.calibrationCheck) {
            case (nil, nil):
                break
            case (let a?, let w?):
                guard a.predictedLowHours == w.predictedLowHours,
                      a.predictedHighHours == w.predictedHighHours,
                      a.actualHoursToEndpoint.isFinite,
                      abs(a.actualHoursToEndpoint - w.actualHoursToEndpoint) <= 1e-6 else {
                    throw MetricsStoreError.writeFailed(file: label, reason: "encoded battery JSON failed calibration check validation")
                }
            default:
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded battery JSON failed calibration check validation")
            }
        }
        switch (decoded.lastReading, expected.lastReading) {
        case (nil, nil):
            break
        case (let a?, let w?):
            guard a.percent == w.percent,
                  a.charging == w.charging,
                  abs(a.recordedAt.timeIntervalSinceReferenceDate - w.recordedAt.timeIntervalSinceReferenceDate) <= 1.0 else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded battery JSON failed lastReading validation")
            }
        default:
            throw MetricsStoreError.writeFailed(file: label, reason: "encoded battery JSON failed lastReading validation")
        }
    }

    static func decodeIndexJSON(_ data: Data, label: String, supportedVersion: Int) throws -> MetricsIndexFile {
        guard let sup = Int32(exactly: supportedVersion) else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "unsupported schema configuration")
        }
        let limit = maxJSONBytes
        let bytes = Array(data)
        var recs = Array(repeating: zeroDeviceMeta, count: max(8, bytes.count / 128))
        var strs = [UInt8](repeating: 0, count: max(256, bytes.count))
        func invoke(
            _ rBuf: inout [muffle_core_metrics_CDeviceRecordMeta],
            _ sBuf: inout [UInt8]
        ) throws -> muffle_core_metrics_JsonCodecResult {
            if let hook = decodeIndexJSONHook {
                return try hook(&rBuf, &sBuf)
            }
            return try BloodRuntime.withNonNullInput(bytes) { inPtr, inLen in
                try BloodRuntime.withNonNullBufferOutput(&rBuf, default: zeroDeviceMeta) { rPtr, rLen in
                    try BloodRuntime.withNonNullOutput(&sBuf) { sPtr, sLen in
                        try BloodRuntime.call {
                            muffle_metrics_decode_index_json(
                                inPtr, inLen, sup, rPtr, rLen, sPtr, sLen
                            )
                        }
                    }
                }
            }
        }
        var res: muffle_core_metrics_JsonCodecResult
        var expectedRetryCount: UInt64?
        var expectedRetryBytes: UInt64?
        do {
            res = try invoke(&recs, &strs)
            if res.status == 3 {
                guard res.count <= 100_000, res.required_bytes <= UInt64(limit) else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
                }
                expectedRetryCount = res.count
                expectedRetryBytes = res.required_bytes
                recs = Array(repeating: zeroDeviceMeta, count: max(1, Int(res.count)))
                strs = [UInt8](repeating: 0, count: max(1, Int(res.required_bytes)))
                res = try invoke(&recs, &strs)
            }
        } catch let e as MetricsStoreError {
            throw e
        } catch {
            throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
        }
        switch res.status {
        case 0:
            guard Int(res.found_version) == supportedVersion else {
                throw MetricsStoreError.unsupportedSchemaVersion(file: label, found: Int(res.found_version), supported: supportedVersion)
            }
            guard res.count <= UInt64(recs.count), res.required_bytes <= UInt64(strs.count),
                  expectedRetryCount == nil || res.count == expectedRetryCount,
                  expectedRetryBytes == nil || res.required_bytes == expectedRetryBytes else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
            }
            let payloadBytes = Int(res.required_bytes)
            let count = Int(res.count)
            var devices: [MetricsDeviceRecord] = []
            devices.reserveCapacity(count)
            for i in 0..<count {
                let r = recs[i]
                let idStart = Int(r.id_offset), idEnd = idStart + Int(r.id_len)
                let alStart = Int(r.alias_offset), alEnd = alStart + Int(r.alias_len)
                // Validate spans against actual returned payload length, not allocated buffer capacity (A-S3-08).
                guard idStart >= 0, alStart >= 0, idEnd <= payloadBytes, alEnd <= payloadBytes else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
                }
                let id = String(decoding: strs[idStart..<idEnd], as: UTF8.self)
                let alias = String(decoding: strs[alStart..<alEnd], as: UTF8.self)
                let notice: Bool? = switch r.notice_state {
                case 1: false
                case 2: true
                default: nil
                }
                devices.append(MetricsDeviceRecord(
                    id: id,
                    alias: alias,
                    historyEnabled: r.history_enabled != 0,
                    historyPaused: r.history_paused != 0,
                    batteryEnabled: r.battery_enabled != 0,
                    batteryPaused: r.battery_paused != 0,
                    calibrationNoticeShown: notice,
                    createdAt: Date(timeIntervalSinceReferenceDate: r.created_ref),
                    lastSeenAt: Date(timeIntervalSinceReferenceDate: r.last_seen_ref)
                ))
            }
            let decoded = MetricsIndexFile(
                schemaVersion: Int(res.found_version),
                nextAliasNumber: Int(res.next_alias_number),
                devices: devices
            )
            try validateDecodedIndexJSON(data, decoded: decoded, label: label)
            return decoded
        case 1:
            throw MetricsStoreError.unsupportedSchemaVersion(file: label, found: Int(res.found_version), supported: supportedVersion)
        default:
            throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
        }
    }

    /// Independent Swift verification of Blood-decoded index JSON against source bytes so a faulty
    /// empty/unwritten Blood decode can never establish trusted load state or erase existing devices (A-S3-31).
    private static func validateDecodedIndexJSON(_ data: Data, decoded: MetricsIndexFile, label: String) throws {
        let expected: MetricsIndexFile
        do {
            expected = try makeIndependentJSONDecoder().decode(MetricsIndexFile.self, from: data)
        } catch {
            throw MetricsStoreError.unreadableFile(file: label, reason: "decoded index JSON failed independent verification")
        }
        guard decoded.schemaVersion == expected.schemaVersion,
              decoded.nextAliasNumber == expected.nextAliasNumber,
              decoded.devices.count == expected.devices.count else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "decoded index JSON cardinality mismatch")
        }
        for (actual, want) in zip(decoded.devices, expected.devices) {
            guard actual.id == want.id,
                  actual.alias == want.alias,
                  actual.historyEnabled == want.historyEnabled,
                  actual.historyPaused == want.historyPaused,
                  actual.batteryEnabled == want.batteryEnabled,
                  actual.batteryPaused == want.batteryPaused,
                  actual.calibrationNoticeShown == want.calibrationNoticeShown,
                  abs(actual.createdAt.timeIntervalSinceReferenceDate - want.createdAt.timeIntervalSinceReferenceDate) <= 1e-3,
                  abs(actual.lastSeenAt.timeIntervalSinceReferenceDate - want.lastSeenAt.timeIntervalSinceReferenceDate) <= 1e-3 else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "decoded index JSON content mismatch")
            }
        }
    }

    static func encodeIndexJSON(_ file: MetricsIndexFile, label: String) throws -> Data {
        guard let schemaVer = Int32(exactly: file.schemaVersion),
              let nextAlias = Int32(exactly: file.nextAliasNumber) else {
            throw MetricsStoreError.writeFailed(file: label, reason: "invalid index integer range")
        }
        let limit = maxJSONBytes
        var recs: [muffle_core_metrics_CDeviceRecordMeta] = []
        var strs: [UInt8] = []
        recs.reserveCapacity(file.devices.count)
        for d in file.devices {
            let idBytes = Array(d.id.utf8)
            let alBytes = Array(d.alias.utf8)
            guard strs.count + idBytes.count + alBytes.count <= limit else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded JSON exceeds storage size limit")
            }
            let idOff = UInt32(strs.count)
            strs.append(contentsOf: idBytes)
            let alOff = UInt32(strs.count)
            strs.append(contentsOf: alBytes)
            let noticeState: UInt8 = switch d.calibrationNoticeShown {
            case nil: 0
            case false?: 1
            case true?: 2
            }
            recs.append(muffle_core_metrics_CDeviceRecordMeta(
                history_enabled: d.historyEnabled ? 1 : 0,
                history_paused: d.historyPaused ? 1 : 0,
                battery_enabled: d.batteryEnabled ? 1 : 0,
                battery_paused: d.batteryPaused ? 1 : 0,
                notice_state: noticeState,
                pad0: 0, pad1: 0, pad2: 0,
                created_ref: d.createdAt.timeIntervalSinceReferenceDate,
                last_seen_ref: d.lastSeenAt.timeIntervalSinceReferenceDate,
                id_offset: idOff, id_len: UInt32(idBytes.count),
                alias_offset: alOff, alias_len: UInt32(alBytes.count)
            ))
        }
        let initCap = encodeInitialCapacityOverride ?? min(max(256, recs.count * 260 + strs.count + 128), max(256, limit + 1))
        var out = [UInt8](repeating: 0, count: initCap)
        func invoke(_ buf: inout [UInt8]) throws -> muffle_core_wire_WireResult {
            if let hook = encodeIndexJSONHook, let injected = try hook() {
                return injected
            }
            return try BloodRuntime.withNonNullBufferInput(recs, default: zeroDeviceMeta) { rPtr, rLen in
                try BloodRuntime.withNonNullInput(strs) { sPtr, sLen in
                    try BloodRuntime.withNonNullOutput(&buf) { outPtr, outLen in
                        try BloodRuntime.call {
                            muffle_metrics_encode_index_json(
                                schemaVer, nextAlias,
                                rPtr, rLen, sPtr, sLen, outPtr, outLen
                            )
                        }
                    }
                }
            }
        }
        do {
            var res = try invoke(&out)
            var expectedRetryBytes: UInt64?
            if res.status == 8 {
                guard res.required > 0, res.required <= UInt64(limit) else {
                    throw MetricsStoreError.writeFailed(file: label, reason: "encoded JSON exceeds storage size limit")
                }
                expectedRetryBytes = res.required
                out = [UInt8](repeating: 0, count: Int(res.required))
                res = try invoke(&out)
            }
            guard res.status == 0, res.written > 0, res.written == res.required,
                  res.written <= UInt64(out.count),
                  expectedRetryBytes == nil || res.written == expectedRetryBytes else {
                throw MetricsStoreError.writeFailed(file: label, reason: "JSON encoding failed")
            }
            guard res.written <= UInt64(limit) else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded JSON exceeds storage size limit")
            }
            let data = Data(out.prefix(Int(res.written)))
            try validateEncodedIndexJSON(data, expected: file, label: label)
            return data
        } catch let e as MetricsStoreError {
            throw e
        } catch {
            throw MetricsStoreError.writeFailed(file: label, reason: error.localizedDescription)
        }
    }

    /// Independent Swift schema and semantic verification of Blood-encoded index JSON before authorizing
    /// destructive file replacement (A-S3-25). Rejections throw retryable `.writeFailed`.
    static func validateEncodedIndexJSON(_ data: Data, expected: MetricsIndexFile, label: String) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: MetricsIndexFile
        do {
            decoded = try decoder.decode(MetricsIndexFile.self, from: data)
        } catch {
            throw MetricsStoreError.writeFailed(file: label, reason: "encoded index JSON failed schema validation")
        }
        guard decoded.schemaVersion == expected.schemaVersion,
              decoded.nextAliasNumber == expected.nextAliasNumber,
              decoded.devices.count == expected.devices.count else {
            throw MetricsStoreError.writeFailed(file: label, reason: "encoded index JSON failed schema validation")
        }
        for (actual, want) in zip(decoded.devices, expected.devices) {
            guard actual.id == want.id,
                  actual.alias == want.alias,
                  actual.historyEnabled == want.historyEnabled,
                  actual.historyPaused == want.historyPaused,
                  actual.batteryEnabled == want.batteryEnabled,
                  actual.batteryPaused == want.batteryPaused,
                  actual.calibrationNoticeShown == want.calibrationNoticeShown,
                  abs(actual.createdAt.timeIntervalSinceReferenceDate - want.createdAt.timeIntervalSinceReferenceDate) <= 1.0,
                  abs(actual.lastSeenAt.timeIntervalSinceReferenceDate - want.lastSeenAt.timeIntervalSinceReferenceDate) <= 1.0 else {
                throw MetricsStoreError.writeFailed(file: label, reason: "encoded index JSON failed content validation")
            }
        }
    }
}

/// Pure stateless C-ABI bridge for Blood `muffle_core.scenes` (#34 fast scene library validator,
/// target/match/diff planner, CRUD/ordering helpers, theme/startup policy, and shortcut router).
enum BloodScenesBridge {
    private static let zeroSceneMeta = muffle_core_scenes_CSceneMeta(
        id_hi: 0, id_lo: 0, name_offset: 0, name_len: 0,
        pinned: 0, has_mode: 0, mode: 0, voice: 0, level: 12,
        has_preset: 0, preset: 0, has_dsee: 0, dsee: 0
    )

    // Test-only fault-injection hooks (A-S3-03, A-S3-10, A-S3-15)
    private static let hookLock = NSLock()
    private nonisolated(unsafe) static var _validateSceneHook: (@Sendable () throws -> UInt8)?
    private nonisolated(unsafe) static var _planTargetHook: (@Sendable () throws -> muffle_core_scenes_CSceneTarget)?
    private nonisolated(unsafe) static var _planDiffHook: (@Sendable () throws -> muffle_core_scenes_CSceneDiff)?
    private nonisolated(unsafe) static var _matchesHook: (@Sendable () throws -> UInt8)?
    private nonisolated(unsafe) static var _planStartupRecoveryHook: (@Sendable () -> StartupRecoveryPolicy?)?

    package static var validateSceneHook: (@Sendable () throws -> UInt8)? {
        get { hookLock.withLock { _validateSceneHook } }
        set { hookLock.withLock { _validateSceneHook = newValue } }
    }

    package static var planTargetHook: (@Sendable () throws -> muffle_core_scenes_CSceneTarget)? {
        get { hookLock.withLock { _planTargetHook } }
        set { hookLock.withLock { _planTargetHook = newValue } }
    }

    package static var planDiffHook: (@Sendable () throws -> muffle_core_scenes_CSceneDiff)? {
        get { hookLock.withLock { _planDiffHook } }
        set { hookLock.withLock { _planDiffHook = newValue } }
    }

    package static var matchesHook: (@Sendable () throws -> UInt8)? {
        get { hookLock.withLock { _matchesHook } }
        set { hookLock.withLock { _matchesHook = newValue } }
    }

    package static var planStartupRecoveryHook: (@Sendable () -> StartupRecoveryPolicy?)? {
        get { hookLock.withLock { _planStartupRecoveryHook } }
        set { hookLock.withLock { _planStartupRecoveryHook = newValue } }
    }

    @inline(__always)
    private static func uuidPair(_ id: UUID) -> (UInt64, UInt64) {
        let u = id.uuid
        let hi = (UInt64(u.0) << 56) | (UInt64(u.1) << 48) | (UInt64(u.2) << 40) | (UInt64(u.3) << 32)
            | (UInt64(u.4) << 24) | (UInt64(u.5) << 16) | (UInt64(u.6) << 8) | UInt64(u.7)
        let lo = (UInt64(u.8) << 56) | (UInt64(u.9) << 48) | (UInt64(u.10) << 40) | (UInt64(u.11) << 32)
            | (UInt64(u.12) << 24) | (UInt64(u.13) << 16) | (UInt64(u.14) << 8) | UInt64(u.15)
        return (hi, lo)
    }

    static func modeCode(_ mode: NoiseMode?) -> (has: UInt8, code: UInt8) {
        switch mode {
        case nil: (0, 0)
        case .off?: (1, 0)
        case .noiseCancelling?: (1, 1)
        case .ambient?: (1, 2)
        }
    }

    static func modeFromCode(_ code: UInt8) -> NoiseMode? {
        switch code {
        case 0: .off
        case 1: .noiseCancelling
        case 2: .ambient
        default: nil
        }
    }

    static func toSceneMeta(_ s: ListeningScene, nameOffset: UInt32, nameLen: UInt32) -> muffle_core_scenes_CSceneMeta {
        let m = modeCode(s.mode)
        let (hi, lo) = uuidPair(s.id)
        let lvl = Int32(exactly: s.level) ?? -1
        return muffle_core_scenes_CSceneMeta(
            id_hi: hi, id_lo: lo,
            name_offset: nameOffset, name_len: nameLen,
            pinned: s.pinned ? 1 : 0,
            has_mode: m.has, mode: m.code,
            voice: s.voice ? 1 : 0,
            level: lvl,
            has_preset: s.preset != nil ? 1 : 0,
            preset: s.preset ?? 0,
            has_dsee: s.dsee != nil ? 1 : 0,
            dsee: (s.dsee ?? false) ? 1 : 0
        )
    }

    static func validateScene(_ scene: ListeningScene) -> Bool {
        let nameBytes = Array(scene.name.utf8)
        let m = modeCode(scene.mode)
        guard let lvl = Int32(exactly: scene.level) else { return false }
        let rawResult: UInt8
        if let hook = validateSceneHook {
            guard let v = try? hook() else { return false } // Trap fails closed, never falls back (A-S3-10)
            rawResult = v
        } else {
            guard let v = try? BloodRuntime.withNonNullInput(nameBytes, { ptr, len in
                try BloodRuntime.call {
                    muffle_scenes_validate_scene(
                        ptr, len, m.has, m.code, lvl,
                        scene.preset != nil ? 1 : 0, scene.preset ?? 0, scene.dsee != nil ? 1 : 0
                    )
                }
            }) else {
                // Blood trap or entry failure MUST fail closed without Swift fallback (A-S3-10).
                return false
            }
            rawResult = v
        }
        let isASCII = nameBytes.allSatisfy { $0 < 0x80 }
        if isASCII { return rawResult == 1 }
        guard rawResult == 0 || rawResult == 1 else { return false }
        // Clean Blood result on non-ASCII string: enforce Swift Unicode grapheme, whitespace, and newline parity (#34).
        let trimmed = scene.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 48 && !trimmed.contains(where: \.isNewline)
            && (scene.mode != nil || scene.preset != nil || scene.dsee != nil)
            && NoiseControl.levels.contains(scene.level)
            && (scene.preset.map { DeviceProfile.wh1000xm6.presets.contains($0) } ?? true)
    }

    static func validateLibrary(_ scenes: [ListeningScene]) -> Bool {
        if scenes.isEmpty { return true }
        var metas: [muffle_core_scenes_CSceneMeta] = []
        var textBuf: [UInt8] = []
        metas.reserveCapacity(scenes.count)
        textBuf.reserveCapacity(scenes.count * 24)
        var allASCII = true
        for s in scenes {
            let nameUTF8 = s.name.utf8
            guard textBuf.count + nameUTF8.count <= Int(UInt32.max) else { return false }
            let nameStart = UInt32(textBuf.count)
            for b in nameUTF8 {
                if b >= 0x80 { allASCII = false }
                textBuf.append(b)
            }
            let nameLen = UInt32(textBuf.count) - nameStart
            metas.append(toSceneMeta(s, nameOffset: nameStart, nameLen: nameLen))
        }
        guard let rawResult = try? BloodRuntime.withNonNullBufferInput(metas, default: zeroSceneMeta, { mPtr, mLen in
            try BloodRuntime.withNonNullInput(textBuf) { tPtr, tLen in
                try BloodRuntime.call {
                    muffle_scenes_validate_library(mPtr, mLen, tPtr, tLen)
                }
            }
        }) else {
            // Blood trap or entry failure MUST fail closed without Swift fallback (A-S3-10).
            return false
        }
        if allASCII { return rawResult == 1 }
        guard rawResult == 0 || rawResult == 1 else { return false }
        // Clean Blood result on non-ASCII library: preserve Swift Unicode grapheme, whitespace, and canonical lowercasing parity.
        return scenes.allSatisfy(validateScene)
            && Set(scenes.map(\.id)).count == scenes.count
            && scenes.filter(\.pinned).count <= 3
            && Set(scenes.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }).count == scenes.count
    }

    /// Independent Swift target calculation used to cross-verify Blood scene planning before any setter submission (A-S3-10).
    static func independentExpectedTarget(_ scene: ListeningScene, current: NoiseControl?) -> NoiseControl? {
        guard let mode = scene.mode else { return nil }
        let effVoice = (mode == .ambient) && scene.voice
        let chosen = (mode == .ambient) ? scene.level : (current?.ambientLevel ?? scene.level)
        let clamped = min(NoiseControl.levels.upperBound, max(NoiseControl.levels.lowerBound, chosen))
        return NoiseControl(mode: mode, focusOnVoice: effVoice, ambientLevel: clamped)
    }

    /// Independent Swift diff calculation used to cross-verify Blood diff planning against scene and current state (A-S3-10).
    static func independentExpectedDiff(
        _ scene: ListeningScene,
        state: HeadsetState,
        expectedTarget: NoiseControl?
    ) -> (noise: NoiseControl?, preset: UInt8?, dsee: Bool?) {
        let expectNoise: NoiseControl?
        if let target = expectedTarget {
            let alreadySame: Bool
            if let cur = state.noise, cur.mode == target.mode {
                alreadySame = target.mode != .ambient
                    || (cur.ambientLevel == target.ambientLevel && cur.focusOnVoice == target.focusOnVoice)
            } else {
                alreadySame = false
            }
            expectNoise = alreadySame ? nil : target
        } else {
            expectNoise = nil
        }
        let expectPreset: UInt8? = (scene.preset != nil && state.equalizer?.preset != scene.preset) ? scene.preset : nil
        let expectDSEE: Bool? = (scene.dsee != nil && state.dsee != scene.dsee) ? scene.dsee : nil
        return (expectNoise, expectPreset, expectDSEE)
    }

    /// Independent pure-Swift scene match check used to guard final confirmation and signed-app launch
    /// against false-positive Blood `matches` results after headphone settings change (A-S3-10b).
    static func independentMatches(_ scene: ListeningScene, state: HeadsetState) -> Bool {
        let trimmed = scene.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48, !trimmed.contains(where: \.isNewline),
              (scene.mode != nil || scene.preset != nil || scene.dsee != nil),
              NoiseControl.levels.contains(scene.level),
              (scene.preset.map { DeviceProfile.wh1000xm6.presets.contains($0) } ?? true) else {
            return false
        }
        let target = independentExpectedTarget(scene, current: state.noise)
        let diff = independentExpectedDiff(scene, state: state, expectedTarget: target)
        return diff.noise == nil && diff.preset == nil && diff.dsee == nil
    }

    static func planTargetChecked(_ scene: ListeningScene, current: NoiseControl?) throws -> NoiseControl? {
        let m = modeCode(scene.mode)
        let lvl = Int32(exactly: scene.level) ?? -1
        let curLvl = Int32(exactly: current?.ambientLevel ?? scene.level) ?? -1
        let res: muffle_core_scenes_CSceneTarget
        if let hook = planTargetHook {
            do { res = try hook() } catch { throw BloodScenesBridgeError.trapOrEntryFailure(operation: "plan_target") }
        } else {
            do {
                res = try BloodRuntime.call {
                    muffle_scenes_plan_target(
                        m.has, m.code, scene.voice ? 1 : 0, lvl,
                        current != nil ? 1 : 0, curLvl
                    )
                }
            } catch {
                throw BloodScenesBridgeError.trapOrEntryFailure(operation: "plan_target")
            }
        }
        let expected = independentExpectedTarget(scene, current: current)
        guard let expected else {
            guard res.has_noise == 0 else {
                throw BloodScenesBridgeError.invalidPlan(operation: "plan_target")
            }
            return nil
        }
        guard res.has_noise == 1,
              let mode = modeFromCode(res.mode),
              NoiseControl.levels.contains(Int(res.level)) else {
            throw BloodScenesBridgeError.invalidPlan(operation: "plan_target")
        }
        let planned = NoiseControl(mode: mode, focusOnVoice: res.voice != 0, ambientLevel: Int(res.level))
        // Independently reconcile Blood's planned mode, voice, and level against the original Swift scene (A-S3-10).
        guard planned == expected else {
            throw BloodScenesBridgeError.invalidPlan(operation: "plan_target")
        }
        return planned
    }

    static func planTarget(_ scene: ListeningScene, current: NoiseControl?) -> NoiseControl? {
        try? planTargetChecked(scene, current: current)
    }

    static func matches(_ scene: ListeningScene, state: HeadsetState) -> Bool {
        let nameBytes = Array(scene.name.utf8)
        var meta = toSceneMeta(scene, nameOffset: 0, nameLen: UInt32(nameBytes.count))
        let nMode = modeCode(state.noise?.mode)
        let rawResult: UInt8
        if let hook = matchesHook {
            guard let v = try? hook() else { return false }
            rawResult = v
        } else {
            guard let v = try? BloodRuntime.withNonNullInput(nameBytes, { ptr, len in
                try BloodRuntime.call {
                    muffle_scenes_matches(
                        &meta, ptr, len,
                        nMode.has, nMode.code, (state.noise?.focusOnVoice ?? false) ? 1 : 0,
                        Int32(exactly: state.noise?.ambientLevel ?? 0) ?? -1,
                        state.equalizer != nil ? 1 : 0, state.equalizer?.preset ?? 0,
                        state.dsee != nil ? 1 : 0, (state.dsee ?? false) ? 1 : 0
                    )
                }
            }) else {
                // Blood trap fails closed (A-S3-10).
                return false
            }
            rawResult = v
        }
        let isASCII = nameBytes.allSatisfy { $0 < 0x80 }
        if isASCII { return rawResult == 1 }
        guard rawResult == 0 || rawResult == 1 else { return false }
        if let mode = scene.mode {
            guard let noise = state.noise, noise.mode == mode else { return false }
            if mode == .ambient && (noise.ambientLevel != scene.level || noise.focusOnVoice != scene.voice) { return false }
        }
        if let preset = scene.preset, state.equalizer?.preset != preset { return false }
        if let dsee = scene.dsee, state.dsee != dsee { return false }
        return validateScene(scene)
    }

    static func planDiffChecked(_ scene: ListeningScene, state: HeadsetState) throws -> (noise: NoiseControl?, preset: UInt8?, dsee: Bool?) {
        var meta = toSceneMeta(scene, nameOffset: 0, nameLen: 0)
        let nMode = modeCode(state.noise?.mode)
        let diff: muffle_core_scenes_CSceneDiff
        if let hook = planDiffHook {
            do { diff = try hook() } catch { throw BloodScenesBridgeError.trapOrEntryFailure(operation: "plan_diff") }
        } else {
            do {
                diff = try BloodRuntime.call {
                    muffle_scenes_plan_diff(
                        &meta,
                        nMode.has, nMode.code, (state.noise?.focusOnVoice ?? false) ? 1 : 0,
                        Int32(exactly: state.noise?.ambientLevel ?? 0) ?? -1,
                        state.equalizer != nil ? 1 : 0, state.equalizer?.preset ?? 0,
                        state.dsee != nil ? 1 : 0, (state.dsee ?? false) ? 1 : 0
                    )
                }
            } catch {
                throw BloodScenesBridgeError.trapOrEntryFailure(operation: "plan_diff")
            }
        }
        let noise: NoiseControl?
        if diff.send_noise != 0 {
            guard scene.mode != nil, let mode = modeFromCode(diff.noise_mode),
                  NoiseControl.levels.contains(Int(diff.noise_level)) else {
                throw BloodScenesBridgeError.invalidPlan(operation: "plan_diff")
            }
            noise = NoiseControl(mode: mode, focusOnVoice: diff.noise_voice != 0, ambientLevel: Int(diff.noise_level))
        } else {
            noise = nil
        }
        let preset: UInt8?
        if diff.send_preset != 0 {
            guard scene.preset == diff.preset else {
                throw BloodScenesBridgeError.invalidPlan(operation: "plan_diff")
            }
            preset = diff.preset
        } else {
            preset = nil
        }
        let dsee: Bool?
        if diff.send_dsee != 0 {
            guard scene.dsee == (diff.dsee != 0) else {
                throw BloodScenesBridgeError.invalidPlan(operation: "plan_diff")
            }
            dsee = diff.dsee != 0
        } else {
            dsee = nil
        }
        let expectedTarget = independentExpectedTarget(scene, current: state.noise)
        let expectedDiff = independentExpectedDiff(scene, state: state, expectedTarget: expectedTarget)
        // Independently reconcile Blood's diff decisions against the original Swift scene and state (A-S3-10).
        guard noise == expectedDiff.noise, preset == expectedDiff.preset, dsee == expectedDiff.dsee else {
            throw BloodScenesBridgeError.invalidPlan(operation: "plan_diff")
        }
        return (noise, preset, dsee)
    }

    static func planDiff(_ scene: ListeningScene, state: HeadsetState) -> (noise: NoiseControl?, preset: UInt8?, dsee: Bool?) {
        (try? planDiffChecked(scene, state: state)) ?? (scene.target(current: state.noise), scene.preset, scene.dsee)
    }

    struct SceneApplicationPlan {
        let targetNoise: NoiseControl?
        let diff: (noise: NoiseControl?, preset: UInt8?, dsee: Bool?)
    }

    /// Computes both target noise and diff plan through Blood and cross-reconciles them against the original Swift
    /// scene and each other, failing closed before any setter submission or app launch (A-S3-10, A-S3-11).
    static func planApplicationChecked(_ scene: ListeningScene, state: HeadsetState, isShortcutMode: Bool) throws -> SceneApplicationPlan {
        guard validateScene(scene) else {
            throw BloodScenesBridgeError.invalidPlan(operation: "validate_scene")
        }
        let target = try planTargetChecked(scene, current: state.noise)
        let diff = try planDiffChecked(scene, state: state)
        if !isShortcutMode, scene.mode != nil, target == nil {
            throw BloodScenesBridgeError.invalidPlan(operation: "plan_application")
        }
        // Reconcile diff directly against planned target and original scene fields.
        if let diffNoise = diff.noise, diffNoise != target {
            throw BloodScenesBridgeError.invalidPlan(operation: "plan_application")
        }
        if let diffPreset = diff.preset, diffPreset != scene.preset {
            throw BloodScenesBridgeError.invalidPlan(operation: "plan_application")
        }
        if let diffDSEE = diff.dsee, diffDSEE != scene.dsee {
            throw BloodScenesBridgeError.invalidPlan(operation: "plan_application")
        }
        return SceneApplicationPlan(targetNoise: target, diff: diff)
    }

    enum ShortcutRoute: Equatable {
        case listen
        case noiseMode(NoiseMode, title: String)
        case scene
        case unknown
    }

    static func routeShortcutChecked(_ id: String) throws -> ShortcutRoute {
        let bytes = Array(id.utf8)
        let r: muffle_core_scenes_CShortcutRoute
        do {
            r = try BloodRuntime.withNonNullInput(bytes) { ptr, len in
                try BloodRuntime.call { muffle_scenes_route_shortcut(ptr, len) }
            }
        } catch {
            throw BloodScenesBridgeError.trapOrEntryFailure(operation: "route_shortcut")
        }
        switch r.kind {
        case 0: return .unknown
        case 1: return .listen
        case 2: return .noiseMode(.off, title: "Noise control off")
        case 3: return .noiseMode(.noiseCancelling, title: "Noise cancelling")
        case 4: return .noiseMode(.ambient, title: "Ambient Sound")
        case 5: return .scene
        default: throw BloodScenesBridgeError.invalidRoute(operation: "route_shortcut")
        }
    }

    // MARK: - Scene Pinned Ordering, CRUD Helpers, Theme Switch, Startup Policy (A-S3-11)

    static func pinnedIndices(for scenes: [ListeningScene]) -> [Int] {
        guard !scenes.isEmpty else { return [] }
        let metas = scenes.map { toSceneMeta($0, nameOffset: 0, nameLen: 0) }
        var out = [UInt32](repeating: 0, count: 3)
        guard let res = try? BloodRuntime.withNonNullBufferInput(metas, default: zeroSceneMeta, { mPtr, mLen in
            try BloodRuntime.withNonNullBufferOutput(&out, default: 0) { oPtr, oLen in
                try BloodRuntime.call { muffle_scenes_plan_pinned(mPtr, mLen, oPtr, oLen) }
            }
        }), res.status == 0, res.written == res.required, res.written <= 3 else {
            return scenes.indices.filter { scenes[$0].pinned }.prefix(3).map { $0 }
        }
        return (0..<Int(res.written)).compactMap { idx in
            let i = Int(out[idx])
            return scenes.indices.contains(i) ? i : nil
        }
    }

    static func canPin(in scenes: [ListeningScene], excludingID: UUID?) -> Bool {
        let metas = scenes.map { toSceneMeta($0, nameOffset: 0, nameLen: 0) }
        let exIdx = excludingID.flatMap { id in scenes.firstIndex(where: { $0.id == id }) }
        guard let res = try? BloodRuntime.withNonNullBufferInput(metas, default: zeroSceneMeta, { mPtr, mLen in
            try BloodRuntime.call {
                muffle_scenes_can_pin(mPtr, mLen, exIdx != nil ? 1 : 0, UInt32(exIdx ?? 0))
            }
        }) else {
            return scenes.filter { $0.id != excludingID && $0.pinned }.count < 3
        }
        return res == 1
    }

    static func planReorder(count: Int, index: Int, delta: Int) -> Int? {
        guard count >= 0, index >= 0, let d32 = Int32(exactly: delta) else { return nil }
        guard let plan = try? BloodRuntime.call({
            muffle_scenes_plan_reorder(UInt64(count), UInt64(index), d32)
        }), plan.valid == 1 else { return nil }
        let target = Int(plan.target_index)
        return (0..<count).contains(target) ? target : nil
    }

    enum SceneUpsertPlan: Equatable {
        case create
        case update(index: Int)
    }

    static func planUpsert(in scenes: [ListeningScene], targetID: UUID) -> SceneUpsertPlan? {
        let metas = scenes.map { toSceneMeta($0, nameOffset: 0, nameLen: 0) }
        let (hi, lo) = uuidPair(targetID)
        guard let plan = try? BloodRuntime.withNonNullBufferInput(metas, default: zeroSceneMeta, { mPtr, mLen in
            try BloodRuntime.call { muffle_scenes_plan_upsert(mPtr, mLen, hi, lo) }
        }) else {
            return nil
        }
        switch plan.action {
        case 1:
            guard Int(plan.target_index) == scenes.count else { return nil }
            return .create
        case 2:
            let idx = Int(plan.target_index)
            guard scenes.indices.contains(idx), scenes[idx].id == targetID else { return nil }
            return .update(index: idx)
        default:
            return nil
        }
    }

    static func planDelete(in scenes: [ListeningScene], targetID: UUID) -> Int? {
        let metas = scenes.map { toSceneMeta($0, nameOffset: 0, nameLen: 0) }
        let (hi, lo) = uuidPair(targetID)
        guard let plan = try? BloodRuntime.withNonNullBufferInput(metas, default: zeroSceneMeta, { mPtr, mLen in
            try BloodRuntime.call { muffle_scenes_plan_delete(mPtr, mLen, hi, lo) }
        }), plan.action == 3 else {
            return nil
        }
        let idx = Int(plan.target_index)
        guard scenes.indices.contains(idx), scenes[idx].id == targetID else { return nil }
        return idx
    }

    static func planThemeSwitch(_ current: PanelTheme, optionDown: Bool) -> PanelTheme {
        let code: UInt8 = switch current {
        case .crema: 0
        case .cremaDark: 1
        case .bloodMoon: 2
        }
        guard let next = try? BloodRuntime.call({
            muffle_scenes_plan_theme_switch(code, optionDown ? 1 : 0)
        }) else {
            if optionDown && current != .bloodMoon { return .bloodMoon }
            return current == .crema ? .cremaDark : .crema
        }
        switch next {
        case 0: return .crema
        case 1: return .cremaDark
        case 2: return .bloodMoon
        default: return .crema
        }
    }

    enum StartupRecoveryPolicy: Equatable {
        case failClosed
        case clean
        case confirmRecovery
    }

    static func planStartupRecovery(prefsReadable: Bool, prefsFlag: Bool, defaultsPending: Bool, filePending: Bool) -> StartupRecoveryPolicy {
        if let hook = planStartupRecoveryHook, let injected = hook() {
            return injected
        }
        guard let raw = try? BloodRuntime.call({
            muffle_scenes_plan_startup_recovery(
                prefsReadable ? 1 : 0, prefsFlag ? 1 : 0,
                defaultsPending ? 1 : 0, filePending ? 1 : 0
            )
        }) else {
            return .failClosed
        }
        switch raw {
        case 1: return .clean
        case 2: return .confirmRecovery
        default: return .failClosed
        }
    }
}
