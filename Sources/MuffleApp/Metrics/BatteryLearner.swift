import Foundation
import MuffleWire

// MARK: - Battery Learner & Calibration-Gated Forecaster

/// Learns headphone discharge rates from validated battery observations across short and long sessions.
///
/// Safety and statistical guarantees:
/// - Uses monotonic awake uptime (`CLOCK_UPTIME_RAW`), never wall-clock differences, for duration.
/// - Splits active runs on sleep, disconnect, charging, invalid flags/percent, percentage increase,
///   pause, opt-out, or unobserved gaps exceeding `config.maxUnobservedInterval`.
/// - Never bridges gaps. Flat polls reset freshness and contribute time within a run without double counting.
/// - Pools eligible flat and discharging short runs chronologically into independent groups of at least
///   `minDropPerGroupPercent` (default 10 percentage points).
/// - Resets expired groups on 30-day data expiry rather than retaining expired observations.
/// - Labels stable estimates as early until independent checks confirm their accuracy.
@MainActor
final class BatteryLearner {
    private struct ActiveRunAnchor {
        var percent: Int
        var uptime: Double
    }

    // Only completed checks persist. A partial run cannot cross a session boundary.
    private struct PendingCheck {
        let startUptime: Double
        let range: ClosedRange<Int>
    }
    private var pendingCheck: PendingCheck?
    private var checkStartRange: ClosedRange<Int> {
        let target = config.targetEndpointPercent
        return (target + 10)...(target + 20)
    }

    private let clock: any MetricsClock
    var config: BatteryForecastConfig

    private(set) var segments: [DischargeSegment] = []
    private(set) var lastReading: BatteryReadingRecord?
    /// Monotonic uptime of `lastReading` within the current live session; nil for persisted readings from prior runs.
    private var lastReadingUptime: Double?
    private var activeAnchor: ActiveRunAnchor? {
        didSet { if activeAnchor == nil { pendingCheck = nil } }
    }

    init(
        clock: any MetricsClock,
        config: BatteryForecastConfig = .default,
        initialFile: BatteryStoreFile = BatteryStoreFile(),
        treatInitialReadingAsFresh: Bool = false
    ) {
        self.clock = clock
        self.config = config
        load(file: initialFile, treatReadingAsFresh: treatInitialReadingAsFresh)
    }

    /// Initializes directly from a file already validated by `MetricsStore.pruneBatteryFileChecked` (A-S3-01).
    init(
        clock: any MetricsClock,
        config: BatteryForecastConfig = .default,
        prevalidatedFile: BatteryStoreFile,
        treatInitialReadingAsFresh: Bool = false
    ) {
        self.clock = clock
        self.config = config
        activeAnchor = nil
        segments = prevalidatedFile.segments
        lastReading = prevalidatedFile.lastReading
        lastReadingUptime = (treatInitialReadingAsFresh && lastReading != nil) ? clock.monotonicSeconds : nil
    }

    /// Throwing initializer that propagates Blood prune failures instead of silently installing an empty learner (A-S3-01).
    init(
        clock: any MetricsClock,
        config: BatteryForecastConfig = .default,
        checkedFile: BatteryStoreFile,
        treatInitialReadingAsFresh: Bool = false
    ) throws {
        self.clock = clock
        self.config = config
        try loadChecked(file: checkedFile, treatReadingAsFresh: treatInitialReadingAsFresh)
    }

    var hasActiveRun: Bool { activeAnchor != nil }

    func loadChecked(file: BatteryStoreFile, treatReadingAsFresh: Bool = false) throws {
        let (pruned, _) = try MetricsStore.pruneBatteryFileChecked(
            file,
            retentionDays: config.sampleRetentionDays,
            relativeTo: clock.now
        )
        activeAnchor = nil
        segments = pruned.segments
        lastReading = pruned.lastReading
        lastReadingUptime = (treatReadingAsFresh && lastReading != nil) ? clock.monotonicSeconds : nil
    }

    func load(file: BatteryStoreFile, treatReadingAsFresh: Bool = false) {
        if file.segments.isEmpty && file.lastReading == nil {
            clear()
            return
        }
        // Fail closed on Blood prune failure: preserve existing segments instead of emptying (A-S3-01).
        guard let (pruned, _) = try? MetricsStore.pruneBatteryFileChecked(
            file,
            retentionDays: config.sampleRetentionDays,
            relativeTo: clock.now
        ) else { return }
        activeAnchor = nil
        segments = pruned.segments
        lastReading = pruned.lastReading
        lastReadingUptime = (treatReadingAsFresh && lastReading != nil) ? clock.monotonicSeconds : nil
    }

    func exportFileChecked() throws -> BatteryStoreFile {
        _ = try pruneExpiredChecked()
        return BatteryStoreFile(
            segments: segments,
            lastReading: lastReading
        )
    }

    func exportFile() -> BatteryStoreFile {
        pruneExpired()
        return BatteryStoreFile(
            segments: segments,
            lastReading: lastReading
        )
    }

    func clear() {
        activeAnchor = nil
        segments.removeAll()
        lastReading = nil
        lastReadingUptime = nil
    }

    /// Splits any in-progress discharge run without bridging unobserved time.
    /// Called on sleep, disconnect, pause, opt-out, or device change.
    func splitRun(clearLiveFreshness: Bool = false) {
        activeAnchor = nil
        if clearLiveFreshness {
            lastReadingUptime = nil
        }
    }

    /// Removes observations older than `sampleRetentionDays`, failing closed on Blood bridge errors (A-S3-01, A-S3-16).
    /// Prunes the wall-clock-expired `lastReading` and active anchor independently BEFORE Blood segment pruning
    /// so a segment-prune failure can never leave an expired anchor alive across a wall-clock jump.
    @discardableResult
    func pruneExpiredChecked() throws -> Bool {
        let beforeCount = segments.count
        let beforeReading = lastReading
        let now = clock.now
        let keptReading = MetricsStore.pruneBatteryReading(
            lastReading,
            retentionDays: config.sampleRetentionDays,
            relativeTo: now
        )
        if keptReading == nil {
            lastReading = nil
            lastReadingUptime = nil
            activeAnchor = nil
        }
        let keptSegments = try MetricsStore.pruneBatterySegmentsChecked(
            segments,
            retentionDays: config.sampleRetentionDays,
            relativeTo: now
        )
        segments = keptSegments
        lastReading = keptReading
        return segments.count != beforeCount || lastReading != beforeReading
    }

    /// Removes observations older than `sampleRetentionDays`, preserving existing data on Blood bridge failure.
    @discardableResult
    func pruneExpired() -> Bool {
        (try? pruneExpiredChecked()) ?? false
    }

    var hasUnexpiredData: Bool {
        let now = clock.now
        if MetricsStore.pruneBatteryReading(lastReading, retentionDays: config.sampleRetentionDays, relativeTo: now) != nil {
            return true
        }
        return !MetricsStore.pruneBatterySegments(segments, retentionDays: config.sampleRetentionDays, relativeTo: now).isEmpty
    }

    /// Records a battery observation while connected, awake, opted in, and unpaused.
    /// Discharge run transitions and calibration-check triggers are stepped by Blood `muffle_metrics_step_battery_sample` (A-S3-11).
    @discardableResult
    func record(_ observation: BatteryObservation) -> Bool {
        let now = clock.now
        let uptime = clock.monotonicSeconds
        guard observation.validFlags,
              (0...100).contains(observation.percent),
              uptime.isFinite else {
            activeAnchor = nil
            return false
        }

        // Prune expired observations and any expired anchor BEFORE stepping so a wall-clock jump
        // exceeding retention with a short monotonic interval cannot emit a segment from an expired anchor.
        // If checked segment pruning fails, the expired anchor is already cleared and the step aborts cleanly (A-S3-16).
        do {
            _ = try pruneExpiredChecked()
        } catch {
            activeAnchor = nil
            return false
        }

        guard let step = BloodMetricsBridge.stepBatterySample(
            validFlags: observation.validFlags,
            percent: observation.percent,
            charging: observation.charging,
            uptime: uptime,
            anchorPercent: activeAnchor?.percent,
            anchorUptime: activeAnchor?.uptime,
            pendingCheckStartUptime: pendingCheck?.startUptime,
            maxUnobserved: config.maxUnobservedInterval,
            targetEndpoint: config.targetEndpointPercent
        ) else {
            activeAnchor = nil
            return false
        }
        guard step.accepted != 0 else {
            if step.clear_anchor != 0 { activeAnchor = nil }
            return false
        }

        lastReading = BatteryReadingRecord(
            percent: observation.percent,
            charging: observation.charging,
            recordedAt: now
        )
        lastReadingUptime = uptime

        if step.clear_anchor != 0 {
            splitRun()
            return true
        }

        if step.emit_segment != 0 {
            var segment = DischargeSegment(
                recordedAt: now,
                durationSeconds: step.seg_duration_seconds,
                dropPercent: Int(step.seg_drop_percent)
            )
            if step.completed_check != 0, let check = pendingCheck {
                segment.calibrationCheck = BatteryHeldOutRun(
                    predictedLowHours: check.range.lowerBound,
                    predictedHighHours: check.range.upperBound,
                    actualHoursToEndpoint: step.check_actual_hours
                )
            }
            segments.append(segment)
        }
        if step.clear_pending_check != 0 {
            pendingCheck = nil
        }
        if step.set_anchor != 0 {
            activeAnchor = ActiveRunAnchor(percent: observation.percent, uptime: uptime)
        }
        if step.check_eligible_for_prediction != 0, pendingCheck == nil,
           case .range(let range) = prediction(for: observation.percent) {
            pendingCheck = PendingCheck(startUptime: uptime, range: range)
        }
        return true
    }

    private enum Prediction {
        case range(ClosedRange<Int>)
        case suppressed(BatteryForecastSuppressionReason, String)
    }

    private func isValidRange(low: Int32, high: Int32) -> Bool {
        guard low >= 1, high >= low else { return false }
        let midpoint = (Double(low) + Double(high)) / 2.0
        let width = Double(high - low)
        return midpoint.isFinite && width.isFinite && midpoint > 0
            && width <= midpoint * config.maxWidthToMidpointRatio
    }

    /// Independent pure-Swift held-out calibration report over retained segments, used to verify
    /// Blood's calibration phase and completion flag before exposing or persisting completion (A-S3-08).
    private func independentCalibrationReport(now: Date) -> BatteryCalibrationReport {
        let cutoff = now.addingTimeInterval(-Double(config.sampleRetentionDays) * 86_400.0)
        let recent = segments.reversed().lazy.compactMap { segment -> BatteryHeldOutRun? in
            guard segment.recordedAt >= cutoff, segment.recordedAt <= now else { return nil }
            return segment.calibrationCheck
        }.prefix(BatteryCalibrationReport.requiredRuns)
        return BatteryCalibrationReport(runs: Array(recent), maxWidthToMidpointRatio: config.maxWidthToMidpointRatio)
    }

    private struct IndependentGroupStats {
        let count: Int
        let slowestRate: Double?
        let fastestRate: Double?

        func variationWithinBound(_ maxRatio: Double) -> Bool {
            guard let slowest = slowestRate, let fastest = fastestRate,
                  slowest.isFinite, fastest.isFinite, slowest > 0,
                  maxRatio.isFinite else { return false }
            return fastest / slowest <= maxRatio
        }
    }

    /// Independent pure-Swift discharge group counter + rate extrema matching Blood's retention and threshold rules,
    /// used to verify Blood's reported `completed_groups`, rate variation, and range eligibility (A-S3-08).
    private func independentGroupStats(now: Date, cumulative: Bool) -> IndependentGroupStats {
        guard config.minDropPerGroupPercent > 0, config.sampleRetentionDays >= 0 else {
            return IndependentGroupStats(count: 0, slowestRate: nil, fastestRate: nil)
        }
        let cutoffRef = now.timeIntervalSinceReferenceDate - Double(config.sampleRetentionDays) * 86_400.0
        var count = 0
        var slowest: Double?
        var fastest: Double?
        var totalDrop = 0
        var accDrop = 0
        var accDuration = 0.0
        var groupsDone = 0
        for seg in segments {
            let recRef = seg.recordedAt.timeIntervalSinceReferenceDate
            guard recRef.isFinite, recRef >= cutoffRef,
                  seg.durationSeconds.isFinite, seg.durationSeconds > 0,
                  (0...100).contains(seg.dropPercent) else { continue }
            accDrop += seg.dropPercent
            totalDrop += seg.dropPercent
            accDuration += seg.durationSeconds
            let thresholdMet = cumulative
                ? totalDrop >= (groupsDone + 1) * config.minDropPerGroupPercent
                : accDrop >= config.minDropPerGroupPercent
            if thresholdMet && accDrop > 0 && accDuration > 0 {
                let hours = accDuration / 3600.0
                if hours > 0 {
                    let rate = Double(accDrop) / hours
                    if rate.isFinite && rate > 0 {
                        count += 1
                        slowest = slowest.map { min($0, rate) } ?? rate
                        fastest = fastest.map { max($0, rate) } ?? rate
                    }
                }
                groupsDone += 1
                accDrop = 0
                accDuration = 0
            }
        }
        return IndependentGroupStats(count: count, slowestRate: slowest, fastestRate: fastest)
    }

    private func independentEffectiveGroupStats(now: Date, allowEarly: Bool) -> IndependentGroupStats {
        let standard = independentGroupStats(now: now, cumulative: false)
        if allowEarly && standard.count < config.requiredGroupCount {
            return independentGroupStats(now: now, cumulative: true)
        }
        return standard
    }

    /// The same rate, group-count, variation, and width checks apply to frozen predictions and displayed estimates (A-S3-08).
    private func prediction(for percent: Int, allowEarlyEstimate: Bool = false) -> Prediction {
        let now = clock.now
        guard let pred = BloodMetricsBridge.predictBattery(
            segments: segments, now: now, percent: percent,
            allowEarly: allowEarlyEstimate, config: config
        ) else {
            return .suppressed(.nonPositiveRate, "Not enough discharge data")
        }
        let expectedStats = independentEffectiveGroupStats(now: now, allowEarly: allowEarlyEstimate)
        let expectedGroups = expectedStats.count
        if pred.suppression_kind == 0 {
            guard pred.has_range == 1,
                  config.requiredGroupCount > 0,
                  expectedGroups >= config.requiredGroupCount,
                  Int(pred.completed_groups) == expectedGroups,
                  expectedStats.variationWithinBound(config.maxRateVariationRatio),
                  percent > config.targetEndpointPercent,
                  isValidRange(low: pred.range_low, high: pred.range_high) else {
                return .suppressed(.excessiveUncertainty, "Estimate range too wide")
            }
            return .range(Int(pred.range_low)...Int(pred.range_high))
        }
        switch pred.suppression_kind {
        case 8:
            guard pred.has_range == 0,
                  expectedGroups < config.requiredGroupCount,
                  Int(pred.completed_groups) == expectedGroups else {
                return .suppressed(.nonPositiveRate, "Not enough discharge data")
            }
            return .suppressed(.learning(completedGroups: expectedGroups, requiredGroups: config.requiredGroupCount),
                               "Learning discharge rate (\(expectedGroups)/\(config.requiredGroupCount))")
        case 10:
            guard pred.has_range == 0,
                  expectedGroups >= config.requiredGroupCount,
                  Int(pred.completed_groups) == expectedGroups,
                  !expectedStats.variationWithinBound(config.maxRateVariationRatio) else {
                return .suppressed(.nonPositiveRate, "Not enough discharge data")
            }
            return .suppressed(.highVariation, "Discharge rate varies too much")
        case 11:
            return .suppressed(.excessiveUncertainty, "Estimate range too wide")
        default:
            return .suppressed(.nonPositiveRate, "Not enough discharge data")
        }
    }

    /// Normal groups require a full drop each. The early fallback counts overshoot
    /// toward the next threshold while still assigning each interval exactly once.
    func completedGroups(cumulativeThresholds: Bool = false) -> [DischargeGroup] {
        let validSegments = MetricsStore.pruneBatterySegments(
            segments,
            retentionDays: config.sampleRetentionDays,
            relativeTo: clock.now
        )

        var result: [DischargeGroup] = []
        var totalDrop = 0
        var accDrop = 0
        var accDuration: Double = 0
        var earliest: Date?
        var latest: Date?

        for seg in validSegments {
            if earliest == nil { earliest = seg.recordedAt }
            latest = seg.recordedAt
            accDrop += seg.dropPercent
            totalDrop += seg.dropPercent
            accDuration += seg.durationSeconds

            let thresholdMet = cumulativeThresholds
                ? totalDrop >= (result.count + 1) * config.minDropPerGroupPercent
                : accDrop >= config.minDropPerGroupPercent
            if thresholdMet, accDrop > 0,
               accDuration > 0,
               let firstDate = earliest,
               let lastDate = latest
            {
                result.append(DischargeGroup(
                    totalDropPercent: accDrop,
                    totalDurationSeconds: accDuration,
                    earliestRecordedAt: firstDate,
                    latestRecordedAt: lastDate
                ))
                accDrop = 0
                accDuration = 0
                earliest = nil
                latest = nil
            }
        }
        return result
    }

    /// Time remaining until the current live reading becomes stale, if fresh.
    func secondsUntilStale() -> TimeInterval? {
        guard let uptime = lastReadingUptime else { return nil }
        guard MetricsStore.pruneBatteryReading(
            lastReading,
            retentionDays: config.sampleRetentionDays,
            relativeTo: clock.now
        ) != nil else { return nil }
        let elapsed = clock.monotonicSeconds - uptime
        guard elapsed >= 0 else { return nil }
        let remaining = config.displayFreshnessLimit - elapsed
        return remaining > 0 ? remaining : nil
    }

    /// Evaluates the current display label, detail, and forecast state via Blood `muffle_metrics_battery_evaluate`.
    func evaluate(enabled: Bool, paused: Bool, connected: Bool) -> BatteryForecastEvaluation {
        let now = clock.now
        let reading = MetricsStore.pruneBatteryReading(
            lastReading,
            retentionDays: config.sampleRetentionDays,
            relativeTo: now
        )
        let liveAge: TimeInterval? = lastReadingUptime.map { clock.monotonicSeconds - $0 }

        guard let eval = BloodMetricsBridge.evaluateBattery(
            segments: segments,
            now: now,
            enabled: enabled,
            paused: paused,
            connected: connected,
            lastReading: reading,
            liveAgeSeconds: liveAge,
            config: config,
            hasPendingCheck: pendingCheck != nil
        ) else {
            return BatteryForecastEvaluation(
                label: nil, detail: nil, rangeHours: nil, suppressionReason: .optedOut,
                lastPercent: reading?.percent, isCharging: reading?.charging ?? false, isFresh: false
            )
        }

        let swiftFresh: Bool = {
            guard connected, reading != nil, let age = liveAge else { return false }
            return age.isFinite && age >= 0 && age <= config.displayFreshnessLimit
        }()
        let readingAge: String? = reading.map { rec in
            let age: TimeInterval
            if let liveAge {
                age = max(0, liveAge)
            } else {
                age = max(0, now.timeIntervalSince(rec.recordedAt))
            }
            return MetricsDurationFormatter.relativeFreshness(ageSeconds: age)
        }

        func makeDetail(_ reason: String) -> String {
            if let reading, let readingAge {
                return "\(reading.percent)% · \(readingAge) · \(reason)"
            }
            return reason
        }

        func failClosedEvaluation() -> BatteryForecastEvaluation {
            BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Not enough discharge data"),
                rangeHours: nil,
                suppressionReason: .nonPositiveRate,
                lastPercent: reading?.percent,
                isCharging: reading?.charging ?? false,
                isFresh: false,
                phase: nil,
                readingAge: readingAge
            )
        }

        // Enforce independent Swift top-level preconditions BEFORE consulting Blood's phase/forecast tags (A-S3-08).
        if !enabled {
            return BatteryForecastEvaluation(
                label: nil, detail: nil, rangeHours: nil, suppressionReason: .optedOut,
                lastPercent: reading?.percent, isCharging: reading?.charging ?? false, isFresh: swiftFresh
            )
        }
        if paused {
            return BatteryForecastEvaluation(
                label: "Forecast paused", detail: makeDetail("Learning paused"), rangeHours: nil,
                suppressionReason: .paused, lastPercent: reading?.percent,
                isCharging: reading?.charging ?? false, isFresh: swiftFresh
            )
        }
        if !connected {
            return BatteryForecastEvaluation(
                label: nil, detail: makeDetail("Reconnect to refresh"), rangeHours: nil,
                suppressionReason: .disconnected, lastPercent: reading?.percent,
                isCharging: reading?.charging ?? false, isFresh: false
            )
        }
        guard let reading else {
            return BatteryForecastEvaluation(
                label: nil, detail: "Waiting for battery reading", rangeHours: nil,
                suppressionReason: .waitingForReading, lastPercent: nil, isCharging: false, isFresh: false
            )
        }
        guard swiftFresh else {
            return BatteryForecastEvaluation(
                label: nil, detail: makeDetail("Reading stale"), rangeHours: nil,
                suppressionReason: .staleReading, lastPercent: reading.percent,
                isCharging: reading.charging, isFresh: false
            )
        }

        // Independently verify Blood's complete calibration phase, suppression, group-count, and width-bound
        // invariants against Swift's retained segments and config BEFORE exposing any phase or range (A-S3-08).
        let report = independentCalibrationReport(now: now)
        let expectedCalibrated = config.calibration.isValidated || report.passes
        let expectedPhaseKind: UInt8
        let expectedPhaseHasCount: UInt8
        let expectedPhaseCount: Int32
        if expectedCalibrated {
            expectedPhaseKind = 3
            expectedPhaseHasCount = 0
            expectedPhaseCount = 0
        } else if !report.widthsWithinBound {
            expectedPhaseKind = 2
            expectedPhaseHasCount = 0
            expectedPhaseCount = 0
        } else if report.runs.count >= BatteryCalibrationReport.requiredRuns {
            expectedPhaseKind = 2
            expectedPhaseHasCount = 1
            expectedPhaseCount = Int32(report.withinRangeCount)
        } else {
            expectedPhaseKind = 1
            expectedPhaseHasCount = 1
            expectedPhaseCount = Int32(report.runs.count)
        }

        let expectedChecking: UInt8 = pendingCheck != nil ? 1 : 0
        let phaseConsistent = eval.is_fresh == 1
            && eval.phase_checking == expectedChecking
            && eval.is_calibrated == (expectedCalibrated ? 1 : 0)
            && eval.phase_kind == expectedPhaseKind
            && eval.phase_has_count == expectedPhaseHasCount
            && eval.phase_count == expectedPhaseCount
            && eval.required_groups == Int32(config.requiredGroupCount)

        let suppressionConsistent: Bool
        if reading.charging {
            suppressionConsistent = eval.suppression_kind == 6 && eval.has_range == 0
                && eval.range_low == 0 && eval.range_high == 0
        } else if reading.percent <= config.targetEndpointPercent {
            suppressionConsistent = eval.suppression_kind == 7 && eval.has_range == 0
                && eval.range_low == 0 && eval.range_high == 0
        } else if expectedPhaseKind == 2 {
            // Rechecking MUST withhold forecast hours and report calibrationPending (12) only (A-S3-08).
            suppressionConsistent = eval.suppression_kind == 12 && eval.has_range == 0
                && eval.range_low == 0 && eval.range_high == 0
        } else {
            let expectedStats = independentEffectiveGroupStats(now: now, allowEarly: !expectedCalibrated)
            let expectedGroups = expectedStats.count
            let variationOK = expectedStats.variationWithinBound(config.maxRateVariationRatio)
            switch eval.suppression_kind {
            case 0:
                suppressionConsistent = config.requiredGroupCount > 0
                    && expectedGroups >= config.requiredGroupCount
                    && Int(eval.completed_groups) == expectedGroups
                    && variationOK
                    && eval.has_range == 1
                    && isValidRange(low: eval.range_low, high: eval.range_high)
            case 8:
                suppressionConsistent = eval.has_range == 0
                    && (expectedCalibrated || pendingCheck == nil)
                    && config.requiredGroupCount > 0
                    && expectedGroups < config.requiredGroupCount
                    && Int(eval.completed_groups) == expectedGroups
            case 9:
                suppressionConsistent = eval.has_range == 0
                    && (expectedCalibrated || pendingCheck == nil)
                    && (config.requiredGroupCount <= 0 || config.sampleRetentionDays < 0
                        || (expectedGroups >= config.requiredGroupCount && Int(eval.completed_groups) == expectedGroups))
            case 10:
                suppressionConsistent = eval.has_range == 0
                    && (expectedCalibrated || pendingCheck == nil)
                    && config.requiredGroupCount > 0
                    && expectedGroups >= config.requiredGroupCount
                    && Int(eval.completed_groups) == expectedGroups
                    && !variationOK
            case 11:
                suppressionConsistent = eval.has_range == 0
                    && (expectedCalibrated || pendingCheck == nil)
                    && config.requiredGroupCount > 0
                    && expectedGroups >= config.requiredGroupCount
                    && Int(eval.completed_groups) == expectedGroups
                    && variationOK
            case 12:
                suppressionConsistent = eval.has_range == 0
                    && !expectedCalibrated && pendingCheck != nil
                    && Int(eval.completed_groups) == expectedGroups
            default:
                suppressionConsistent = false
            }
        }
        guard phaseConsistent && suppressionConsistent else {
            return failClosedEvaluation()
        }

        let phase: BatteryCalibrationPhase = switch eval.phase_kind {
        case 3: .complete
        case 2: .rechecking(accurate: eval.phase_has_count != 0 ? Int(eval.phase_count) : nil, checking: eval.phase_checking != 0)
        default: .calibrating(completed: Int(eval.phase_count), checking: eval.phase_checking != 0)
        }
        let calibrated = eval.is_calibrated != 0
        let hasRuns = (eval.phase_kind == 1 && eval.phase_count > 0) || eval.phase_kind == 2 || eval.phase_kind == 3
        let progress = phase.title
        func statusDetail(_ status: String) -> String {
            if calibrated { return makeDetail("\(status) · Calibration complete") }
            return makeDetail(!hasRuns ? status : "\(status) · \(progress)")
        }

        let target = config.targetEndpointPercent
        let checking = "Checking this run until \(target)%."

        switch eval.suppression_kind {
        case 6: // charging
            return BatteryForecastEvaluation(
                label: "Charging", detail: statusDetail("Charging"), rangeHours: nil,
                suppressionReason: .charging, lastPercent: reading.percent,
                isCharging: true, isFresh: true, phase: phase, readingAge: readingAge
            )
        case 7: // lowBattery
            return BatteryForecastEvaluation(
                label: "Low battery", detail: statusDetail("Low battery"), rangeHours: nil,
                suppressionReason: .lowBattery, lastPercent: reading.percent,
                isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        case 12: // calibrationPending
            let instruction: String
            if case .rechecking = phase {
                instruction = pendingCheck == nil ? "Waiting for more reliable readings." : checking
            } else {
                instruction = checking
            }
            return BatteryForecastEvaluation(
                label: pendingCheck != nil || hasRuns ? progress : nil,
                detail: makeDetail("\(progress) · \(instruction)"), rangeHours: nil,
                suppressionReason: .calibrationPending, lastPercent: reading.percent,
                isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        case 8: // learning
            let done = Int(eval.completed_groups)
            let req = Int(eval.required_groups)
            return BatteryForecastEvaluation(
                label: "Learning",
                detail: statusDetail("Learning discharge rate (\(done)/\(req))"),
                rangeHours: nil,
                suppressionReason: .learning(completedGroups: done, requiredGroups: req),
                lastPercent: reading.percent, isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        case 9: // nonPositiveRate
            return BatteryForecastEvaluation(
                label: nil, detail: statusDetail("Not enough discharge data"), rangeHours: nil,
                suppressionReason: .nonPositiveRate, lastPercent: reading.percent,
                isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        case 10: // highVariation
            return BatteryForecastEvaluation(
                label: nil, detail: statusDetail("Discharge rate varies too much"), rangeHours: nil,
                suppressionReason: .highVariation, lastPercent: reading.percent,
                isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        case 11: // excessiveUncertainty
            return BatteryForecastEvaluation(
                label: nil, detail: statusDetail("Estimate range too wide"), rangeHours: nil,
                suppressionReason: .excessiveUncertainty, lastPercent: reading.percent,
                isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        case 0: // SUPPRESS_NONE (explicitly validated range bounds, A-S3-08)
            guard eval.has_range == 1, eval.range_low >= 1, eval.range_high >= eval.range_low else {
                return BatteryForecastEvaluation(
                    label: nil, detail: statusDetail("Not enough discharge data"), rangeHours: nil,
                    suppressionReason: .nonPositiveRate, lastPercent: reading.percent,
                    isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
                )
            }
            let lowHours = Int(eval.range_low)
            let highHours = Int(eval.range_high)
            let range = lowHours...highHours
            let rangeString = lowHours == highHours ? "\(lowHours)h" : "\(lowHours)-\(highHours)h"
            let shortText = "\(rangeString) until \(target)%"
            let label = calibrated ? shortText : "Early estimate · \(shortText)"
            let detail: String
            if calibrated {
                detail = "About \(shortText) · \(progress)"
            } else {
                let suffix = pendingCheck == nil ? "" : " · \(checking)"
                detail = "\(label) · \(progress)\(suffix)"
            }
            return BatteryForecastEvaluation(
                label: label, detail: makeDetail(detail), rangeHours: range, suppressionReason: nil,
                lastPercent: reading.percent, isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        default:
            // Unknown suppression tag fails closed instead of constructing an unvalidated range (A-S3-08).
            return BatteryForecastEvaluation(
                label: nil, detail: statusDetail("Not enough discharge data"), rangeHours: nil,
                suppressionReason: .nonPositiveRate, lastPercent: reading.percent,
                isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        }
    }
}
