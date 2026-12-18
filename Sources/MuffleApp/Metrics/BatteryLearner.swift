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
/// - Suppresses hour-range forecasts until held-out XM6 calibration passes (`config.calibration.isValidated`).
@MainActor
final class BatteryLearner {
    private struct ActiveRunAnchor {
        var percent: Int
        var uptime: Double
    }

    private let clock: any MetricsClock
    var config: BatteryForecastConfig

    private(set) var segments: [DischargeSegment] = []
    private(set) var lastReading: BatteryReadingRecord?
    /// Monotonic uptime of `lastReading` within the current live session; nil for persisted readings from prior runs.
    private var lastReadingUptime: Double?
    private var activeAnchor: ActiveRunAnchor?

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

        // Charging splits any discharge run.
        if observation.charging {
            activeAnchor = nil
            return true
        }

        guard let anchor = activeAnchor else {
            activeAnchor = ActiveRunAnchor(percent: observation.percent, uptime: uptime)
            return true
        }

        let dt = uptime - anchor.uptime

        // Split on non-monotonic uptime, excessive unobserved gap, or percentage increase.
        guard dt > 0, dt <= config.maxUnobservedInterval else {
            activeAnchor = ActiveRunAnchor(percent: observation.percent, uptime: uptime)
            return true
        }

        if observation.percent > anchor.percent {
            // Battery increased (brief charge or gauge rebound): split run and start fresh anchor.
            activeAnchor = ActiveRunAnchor(percent: observation.percent, uptime: uptime)
            return true
        }

        let drop = anchor.percent - observation.percent
        // Accumulate this monotonic interval exactly once and advance anchor to prevent double counting.
        segments.append(DischargeSegment(
            recordedAt: now,
            durationSeconds: dt,
            dropPercent: drop
        ))
        activeAnchor = ActiveRunAnchor(percent: observation.percent, uptime: uptime)
        return true
    }

    /// Builds independent chronological discharge groups, each accumulating at least `minDropPerGroupPercent`
    /// percentage points across pooled short and flat runs.
    func completedGroups() -> [DischargeGroup] {
        let validSegments = MetricsStore.pruneBatterySegments(
            segments,
            retentionDays: config.sampleRetentionDays,
            relativeTo: clock.now
        )

        var result: [DischargeGroup] = []
        var accDrop = 0
        var accDuration: Double = 0
        var earliest: Date?
        var latest: Date?

        for seg in validSegments {
            guard seg.durationSeconds > 0, seg.dropPercent >= 0 else { continue }
            if earliest == nil { earliest = seg.recordedAt }
            latest = seg.recordedAt
            accDrop += seg.dropPercent
            accDuration += seg.durationSeconds

            if accDrop >= config.minDropPerGroupPercent,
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

        let readingPrefix: String? = reading.map { rec in
            let age: TimeInterval
            if let uptime = lastReadingUptime {
                age = max(0, clock.monotonicSeconds - uptime)
            } else {
                age = max(0, now.timeIntervalSince(rec.recordedAt))
            }
            return "\(rec.percent)% · \(MetricsDurationFormatter.relativeFreshness(ageSeconds: age))"
        }

        func makeDetail(_ reason: String) -> String {
            if let prefix = readingPrefix {
                return "\(prefix) · \(reason)"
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

        if reading.charging {
            return BatteryForecastEvaluation(
                label: "Charging",
                detail: makeDetail("Charging"),
                rangeHours: nil,
                suppressionReason: .charging,
                lastPercent: reading.percent,
                isCharging: true,
                isFresh: true
            )
        }

        if reading.percent <= config.targetEndpointPercent {
            return BatteryForecastEvaluation(
                label: "Low battery",
                detail: makeDetail("Low battery"),
                rangeHours: nil,
                suppressionReason: .lowBattery,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        let groups = completedGroups()
        guard groups.count >= config.requiredGroupCount else {
            return BatteryForecastEvaluation(
                label: "Learning",
                detail: makeDetail("Learning discharge rate (\(groups.count)/\(config.requiredGroupCount))"),
                rangeHours: nil,
                suppressionReason: .learning(completedGroups: groups.count, requiredGroups: config.requiredGroupCount),
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        let rates = groups.compactMap(\.ratePercentPerHour).sorted()
        guard rates.count >= config.requiredGroupCount,
              let slowest = rates.first,
              let fastest = rates.last,
              slowest > 0,
              fastest > 0
        else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Not enough discharge data"),
                rangeHours: nil,
                suppressionReason: .nonPositiveRate,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        if fastest / slowest > config.maxRateVariationRatio {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Discharge rate varies too much"),
                rangeHours: nil,
                suppressionReason: .highVariation,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        let remainingPoints = Double(reading.percent - config.targetEndpointPercent)
        let medianRate: Double = {
            let mid = rates.count / 2
            if rates.count.isMultiple(of: 2) {
                return (rates[mid - 1] + rates[mid]) / 2.0
            }
            return rates[mid]
        }()
        guard medianRate > 0 else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Not enough discharge data"),
                rangeHours: nil,
                suppressionReason: .nonPositiveRate,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        let rawMinHours = remainingPoints / fastest
        let rawMaxHours = remainingPoints / slowest
        let medianHours = remainingPoints / medianRate
        guard rawMinHours.isFinite, rawMaxHours.isFinite, medianHours.isFinite, medianHours > 0 else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Not enough discharge data"),
                rangeHours: nil,
                suppressionReason: .nonPositiveRate,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        // Round outwards using fastest and slowest valid group rates.
        let lowHours = Int(floor(rawMinHours))
        let highHours = Int(ceil(rawMaxHours))
        let midpoint = Double(lowHours + highHours) / 2.0
        let width = Double(highHours - lowHours)

        guard lowHours >= 1,
              highHours >= lowHours,
              midpoint > 0,
              width <= midpoint * config.maxWidthToMidpointRatio
        else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Estimate range too wide"),
                rangeHours: nil,
                suppressionReason: .excessiveUncertainty,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        // Calibration gate: do not publish an hour-range forecast until held-out XM6 validation passes.
        guard config.calibration.isValidated else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: makeDetail("Forecast pending calibration"),
                rangeHours: nil,
                suppressionReason: .calibrationPending,
                lastPercent: reading.percent,
                isCharging: false,
                isFresh: true
            )
        }

        let rangeString = lowHours == highHours ? "\(lowHours)h" : "\(lowHours)-\(highHours)h"
        let shortText = "\(rangeString) until \(config.targetEndpointPercent)%"
        return BatteryForecastEvaluation(
            label: shortText,
            detail: makeDetail("About \(shortText)"),
            rangeHours: lowHours...highHours,
            suppressionReason: nil,
            lastPercent: reading.percent,
            isCharging: false,
            isFresh: true
        )
    }
}
