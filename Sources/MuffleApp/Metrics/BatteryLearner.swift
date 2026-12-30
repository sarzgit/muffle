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

    var hasActiveRun: Bool { activeAnchor != nil }

    func load(file: BatteryStoreFile, treatReadingAsFresh: Bool = false) {
        activeAnchor = nil
        let (pruned, _) = MetricsStore.pruneBatteryFile(
            file,
            retentionDays: config.sampleRetentionDays,
            relativeTo: clock.now
        )
        segments = pruned.segments
        lastReading = pruned.lastReading
        lastReadingUptime = (treatReadingAsFresh && lastReading != nil) ? clock.monotonicSeconds : nil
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

    /// Removes observations (both segments and lastReading) older than `sampleRetentionDays` (30 days).
    /// Because groups are rebuilt strictly from unexpired chronological segments, any group
    /// whose observations expired is automatically reset rather than retaining expired data.
    @discardableResult
    func pruneExpired() -> Bool {
        let beforeCount = segments.count
        let beforeReading = lastReading
        let now = clock.now
        segments = MetricsStore.pruneBatterySegments(
            segments,
            retentionDays: config.sampleRetentionDays,
            relativeTo: now
        )
        lastReading = MetricsStore.pruneBatteryReading(
            lastReading,
            retentionDays: config.sampleRetentionDays,
            relativeTo: now
        )
        if lastReading == nil {
            lastReadingUptime = nil
            activeAnchor = nil
        }
        return segments.count != beforeCount || lastReading != beforeReading
    }

    var hasUnexpiredData: Bool {
        let now = clock.now
        if MetricsStore.pruneBatteryReading(lastReading, retentionDays: config.sampleRetentionDays, relativeTo: now) != nil {
            return true
        }
        return !MetricsStore.pruneBatterySegments(segments, retentionDays: config.sampleRetentionDays, relativeTo: now).isEmpty
    }

    /// Records a battery observation while connected, awake, opted in, and unpaused.
    /// Returns true if persisted state changed.
    @discardableResult
    func record(_ observation: BatteryObservation) -> Bool {
        guard observation.isValid else {
            // Invalid flags or out-of-range percentage: split run and do not trust or refresh freshness.
            activeAnchor = nil
            return false
        }

        let now = clock.now
        let uptime = clock.monotonicSeconds
        pruneExpired()

        // Valid replies (including unchanged flat polls and charging updates) reset freshness.
        lastReading = BatteryReadingRecord(
            percent: observation.percent,
            charging: observation.charging,
            recordedAt: now
        )
        lastReadingUptime = uptime

        guard !observation.charging else {
            splitRun()
            return true
        }

        let percent = observation.percent
        if let anchor = activeAnchor, uptime > anchor.uptime,
           uptime - anchor.uptime <= config.maxUnobservedInterval, percent <= anchor.percent {
            var segment = DischargeSegment(recordedAt: now, durationSeconds: uptime - anchor.uptime,
                                           dropPercent: anchor.percent - percent)
            if let check = pendingCheck, percent <= config.targetEndpointPercent {
                segment.calibrationCheck = BatteryHeldOutRun(
                    predictedLowHours: check.range.lowerBound, predictedHighHours: check.range.upperBound,
                    actualHoursToEndpoint: (uptime - check.startUptime) / 3600
                )
                pendingCheck = nil
            }
            segments.append(segment)
        } else {
            // Rebound, clock reset, gap or first sample. Never score an interrupted run.
            pendingCheck = nil
        }
        activeAnchor = ActiveRunAnchor(percent: percent, uptime: uptime)

        // Predict once from data available now. Re-estimating as the battery drains
        // would let the observations being checked leak into their own prediction.
        if pendingCheck == nil, checkStartRange.contains(percent),
           case .range(let range) = prediction(for: percent) {
            pendingCheck = PendingCheck(startUptime: uptime, range: range)
        }
        return true
    }

    private var calibration: BatteryCalibrationReport {
        let now = clock.now
        let cutoff = now.addingTimeInterval(-Double(config.sampleRetentionDays) * 86400)
        let recent = segments.reversed().lazy.compactMap { segment -> BatteryHeldOutRun? in
            guard segment.recordedAt >= cutoff, segment.recordedAt <= now else { return nil }
            return segment.calibrationCheck
        }.prefix(BatteryCalibrationReport.requiredRuns)
        return BatteryCalibrationReport(runs: Array(recent), maxWidthToMidpointRatio: config.maxWidthToMidpointRatio)
    }

    private enum Prediction {
        case range(ClosedRange<Int>)
        case suppressed(BatteryForecastSuppressionReason, String)
    }

    /// The same rate and width checks apply to frozen predictions and displayed estimates.
    private func prediction(for percent: Int, allowEarlyEstimate: Bool = false) -> Prediction {
        var groups = completedGroups()
        if allowEarlyEstimate, groups.count < config.requiredGroupCount {
            // A coarse gauge can cross 10, 20 and 30 points at 12, 21 and 30.
            // Use those real intervals for a preliminary range only. Never split
            // one observation into multiple samples or relax the calibration gate.
            groups = completedGroups(cumulativeThresholds: true)
        }
        guard groups.count >= config.requiredGroupCount else {
            return .suppressed(.learning(completedGroups: groups.count, requiredGroups: config.requiredGroupCount),
                               "Learning discharge rate (\(groups.count)/\(config.requiredGroupCount))")
        }
        let rates = groups.compactMap(\.ratePercentPerHour).sorted()
        guard rates.count >= config.requiredGroupCount,
              let slowest = rates.first, let fastest = rates.last, slowest > 0 else {
            return .suppressed(.nonPositiveRate, "Not enough discharge data")
        }
        guard fastest / slowest <= config.maxRateVariationRatio else {
            return .suppressed(.highVariation, "Discharge rate varies too much")
        }
        let remaining = Double(percent - config.targetEndpointPercent)
        guard let low = Int(exactly: floor(remaining / fastest)),
              let high = Int(exactly: ceil(remaining / slowest)),
              low >= 1, high >= low,
              Double(high - low) <= (Double(low) + Double(high)) / 2 * config.maxWidthToMidpointRatio else {
            return .suppressed(.excessiveUncertainty, "Estimate range too wide")
        }
        return .range(low...high)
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

    /// Evaluates the current display label, detail, and forecast state.
    func evaluate(enabled: Bool, paused: Bool, connected: Bool) -> BatteryForecastEvaluation {
        let now = clock.now
        let reading = MetricsStore.pruneBatteryReading(
            lastReading,
            retentionDays: config.sampleRetentionDays,
            relativeTo: now
        )

        let isFresh: Bool = {
            guard connected, let uptime = lastReadingUptime, reading != nil else { return false }
            let elapsed = clock.monotonicSeconds - uptime
            return elapsed >= 0 && elapsed <= config.displayFreshnessLimit
        }()

        let readingAge: String? = reading.map { rec in
            let age: TimeInterval
            if let uptime = lastReadingUptime {
                age = max(0, clock.monotonicSeconds - uptime)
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

        if !enabled {
            return BatteryForecastEvaluation(
                label: nil,
                detail: nil,
                rangeHours: nil,
                suppressionReason: .optedOut,
                lastPercent: reading?.percent,
                isCharging: reading?.charging ?? false,
                isFresh: isFresh
            )
        }

        if paused {
            return BatteryForecastEvaluation(
                label: "Forecast paused",
                detail: makeDetail("Learning paused"),
                rangeHours: nil,
                suppressionReason: .paused,
                lastPercent: reading?.percent,
                isCharging: reading?.charging ?? false,
                isFresh: isFresh
            )
        }

        if !connected {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Reconnect to refresh"),
                rangeHours: nil,
                suppressionReason: .disconnected,
                lastPercent: reading?.percent,
                isCharging: reading?.charging ?? false,
                isFresh: false
            )
        }

        guard let reading else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: "Waiting for battery reading",
                rangeHours: nil,
                suppressionReason: .waitingForReading,
                lastPercent: nil,
                isCharging: false,
                isFresh: false
            )
        }

        guard isFresh else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Reading stale"),
                rangeHours: nil,
                suppressionReason: .staleReading,
                lastPercent: reading.percent,
                isCharging: reading.charging,
                isFresh: false
            )
        }

        let report = calibration
        let calibrated = config.calibration.isValidated || report.passes
        let phase: BatteryCalibrationPhase
        if calibrated {
            phase = .complete
        } else if !report.widthsWithinBound {
            phase = .rechecking(accurate: nil, checking: pendingCheck != nil)
        } else if report.runs.count >= BatteryCalibrationReport.requiredRuns {
            phase = .rechecking(accurate: report.withinRangeCount, checking: pendingCheck != nil)
        } else {
            phase = .calibrating(completed: report.runs.count, checking: pendingCheck != nil)
        }
        let progress = phase.title
        func statusDetail(_ status: String) -> String {
            if calibrated { return makeDetail("\(status) · Calibration complete") }
            return makeDetail(report.runs.isEmpty ? status : "\(status) · \(progress)")
        }

        if reading.charging {
            return BatteryForecastEvaluation(
                label: "Charging",
                detail: statusDetail("Charging"),
                rangeHours: nil,
                suppressionReason: .charging,
                lastPercent: reading.percent,
                isCharging: true,
                isFresh: true, phase: phase, readingAge: readingAge
            )
        }

        if reading.percent <= config.targetEndpointPercent {
            return BatteryForecastEvaluation(
                label: "Low battery",
                detail: statusDetail("Low battery"),
                rangeHours: nil,
                suppressionReason: .lowBattery,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true, phase: phase, readingAge: readingAge
            )
        }

        let target = config.targetEndpointPercent
        func calibrationStatus(_ instruction: String) -> BatteryForecastEvaluation {
            BatteryForecastEvaluation(
                label: pendingCheck != nil || !report.runs.isEmpty ? progress : nil,
                detail: makeDetail("\(progress) · \(instruction)"), rangeHours: nil,
                suppressionReason: .calibrationPending, lastPercent: reading.percent,
                isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        }

        // A shortage of checks permits an early estimate. Evidence that our
        // estimates are unreliable still withholds hours until accuracy recovers.
        let checking = "Checking this run until \(target)%."
        if case .rechecking = phase {
            return calibrationStatus(pendingCheck == nil ? "Waiting for more reliable readings." : checking)
        }

        let range: ClosedRange<Int>
        switch prediction(for: reading.percent, allowEarlyEstimate: !calibrated) {
        case .suppressed(let reason, let message):
            // Rounding close to the endpoint can hide hours, but the original
            // prediction is still being checked against actual elapsed time.
            if !calibrated, pendingCheck != nil { return calibrationStatus(checking) }
            let label: String?
            if case .learning = reason { label = "Learning" } else { label = nil }
            return BatteryForecastEvaluation(
                label: label, detail: statusDetail(message), rangeHours: nil, suppressionReason: reason,
                lastPercent: reading.percent, isCharging: false, isFresh: true, phase: phase, readingAge: readingAge
            )
        case .range(let estimate): range = estimate
        }

        let lowHours = range.lowerBound
        let highHours = range.upperBound
        let rangeString = lowHours == highHours ? "\(lowHours)h" : "\(lowHours)-\(highHours)h"
        let shortText = "\(rangeString) until \(config.targetEndpointPercent)%"
        let label = calibrated ? shortText : "Early estimate · \(shortText)"
        let detail: String
        if calibrated {
            detail = "About \(shortText) · \(progress)"
        } else {
            let suffix = pendingCheck == nil ? "" : " · \(checking)"
            detail = "\(label) · \(progress)\(suffix)"
        }
        return BatteryForecastEvaluation(
            label: label,
            detail: makeDetail(detail),
            rangeHours: range,
            suppressionReason: nil,
            lastPercent: reading.percent,
            isCharging: false,
            isFresh: true, phase: phase, readingAge: readingAge
        )
    }
}
