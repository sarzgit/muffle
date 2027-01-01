import BloodMuffle
import Foundation

// MARK: - History Tracker

/// Tracks active listening intervals using monotonic awake duration and offset-aware local hour buckets.
///
/// Guarantees:
/// - Duration comes strictly from monotonic awake uptime (`CLOCK_UPTIME_RAW`), immune to wall-clock jumps.
/// - Buckets record `(year, month, day, hour, utcOffsetSeconds)`, keeping DST fall-back hours and travel distinct.
/// - Never backfills gaps across restart, sleep, pause, disconnect, or route loss.
@MainActor
final class HistoryTracker {
    private struct CivilDay: Hashable {
        let year: Int
        let month: Int
        let day: Int
    }

    private typealias Hours = [HourBucketKey: Double]
    private typealias Days = [CivilDay: Hours]

    private let clock: any MetricsClock
    /// Buckets partitioned by civil day so today lookups stay proportional to today's hours without stale caching.
    private var bucketsByDay: Days = [:]
    private var activeStartUptime: Double?

    init(clock: any MetricsClock, initialBuckets: [HourBucket] = []) {
        self.clock = clock
        load(buckets: initialBuckets)
    }

    /// Initializes directly from buckets already validated by `MetricsStore.pruneHistoryFileChecked` (A-S3-01).
    init(clock: any MetricsClock, prevalidatedBuckets: [HourBucket]) {
        self.clock = clock
        for bucket in prevalidatedBuckets {
            Self.add(bucket.key, seconds: bucket.seconds, to: &bucketsByDay)
        }
    }

    /// Throwing initializer that propagates Blood filter failures instead of silently installing an empty tracker (A-S3-01).
    init(clock: any MetricsClock, checkedBuckets: [HourBucket]) throws {
        self.clock = clock
        try loadChecked(buckets: checkedBuckets)
    }

    var isTrackingActiveInterval: Bool {
        activeStartUptime != nil
    }

    var buckets: [HourBucket] {
        (try? Self.sortedBucketsChecked(bucketsByDay, cutoff: nil)) ?? Self.fallbackSortedBuckets(bucketsByDay)
    }

    func exportBucketsChecked(relativeTo now: Date, calendar: Calendar) throws -> [HourBucket] {
        let cutoff = MetricsStore.historyCutoff(relativeTo: now, calendar: calendar)
        return try Self.sortedBucketsChecked(bucketsByDay, cutoff: cutoff)
    }

    private nonisolated static func fallbackSortedBuckets(_ days: Days) -> [HourBucket] {
        var raw: [HourBucket] = []
        raw.reserveCapacity(days.values.reduce(0) { $0 + $1.count })
        for hours in days.values {
            for (key, seconds) in hours {
                raw.append(HourBucket(key: key, seconds: seconds))
            }
        }
        return raw.sorted { $0.key < $1.key }
    }

    private nonisolated static func sortedBucketsChecked(_ days: Days, cutoff: Date?) throws -> [HourBucket] {
        var raw: [HourBucket] = []
        raw.reserveCapacity(days.values.reduce(0) { $0 + $1.count })
        for hours in days.values {
            for (key, seconds) in hours {
                raw.append(HourBucket(key: key, seconds: seconds))
            }
        }
        return try BloodMetricsBridge.mergePruneHistoryChecked(raw, cutoff: cutoff)
    }

    func loadChecked(buckets: [HourBucket]) throws {
        let valid = try BloodMetricsBridge.filterValidHistoryChecked(buckets, cutoff: nil)
        clear()
        for bucket in valid {
            Self.add(bucket.key, seconds: bucket.seconds, to: &bucketsByDay)
        }
    }

    func load(buckets: [HourBucket]) {
        guard !buckets.isEmpty else {
            clear()
            return
        }
        // Fail closed if Blood filter fails: never wipe existing in-memory buckets on bridge error (A-S3-01).
        guard let valid = try? BloodMetricsBridge.filterValidHistoryChecked(buckets, cutoff: nil) else { return }
        clear()
        for bucket in valid {
            Self.add(bucket.key, seconds: bucket.seconds, to: &bucketsByDay)
        }
    }

    func clear() {
        activeStartUptime = nil
        bucketsByDay.removeAll()
    }

    /// Starts or continues an active audio output interval.
    /// Returns true if state changed.
    @discardableResult
    func setOutputActive(_ active: Bool) -> Bool {
        if active {
            guard activeStartUptime == nil else { return false }
            activeStartUptime = clock.monotonicSeconds
            return true
        } else {
            return endActiveInterval()
        }
    }

    /// Flushes elapsed monotonic duration into offset-aware local hour buckets while keeping the interval open.
    /// Returns the number of seconds recorded.
    @discardableResult
    func checkpoint() -> Double {
        guard let startUptime = activeStartUptime else { return 0 }
        let currentUptime = clock.monotonicSeconds
        let delta = max(0, currentUptime - startUptime)
        activeStartUptime = currentUptime
        guard delta > 0 else { return 0 }
        recordMonotonicDuration(delta, endingAt: clock.now, timeZone: clock.timeZone)
        return delta
    }

    /// Ends the current active interval (route loss, sleep, pause, opt-out, disconnect, quit)
    /// and flushes elapsed monotonic duration up to this instant.
    @discardableResult
    func endActiveInterval() -> Bool {
        guard activeStartUptime != nil else { return false }
        _ = checkpoint()
        activeStartUptime = nil
        return true
    }

    /// Aborts any active anchor without crediting elapsed time (used if uptime moved backwards or state is invalid).
    func discardActiveAnchor() {
        activeStartUptime = nil
    }

    /// Prunes buckets older than 12 months relative to `clock.now`, failing closed on Blood bridge errors (A-S3-01).
    @discardableResult
    func pruneExpiredChecked() throws -> Bool {
        let now = clock.now
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: clock.timeZone)
        let cutoff = MetricsStore.historyCutoff(relativeTo: now, calendar: calendar)
        var changed = false
        for day in Array(bucketsByDay.keys) {
            guard let hours = bucketsByDay[day] else { continue }
            let dayBuckets = hours.map { HourBucket(key: $0.key, seconds: $0.value) }
            let keptBuckets = try BloodMetricsBridge.filterValidHistoryChecked(dayBuckets, cutoff: cutoff)
            guard keptBuckets.count != hours.count else { continue }
            if keptBuckets.isEmpty {
                bucketsByDay[day] = nil
            } else {
                var nextHours: Hours = [:]
                nextHours.reserveCapacity(keptBuckets.count)
                for b in keptBuckets { nextHours[b.key] = b.seconds }
                bucketsByDay[day] = nextHours
            }
            changed = true
        }
        return changed
    }

    /// Prunes buckets older than 12 months relative to `clock.now`, preserving existing records on Blood failure.
    @discardableResult
    func pruneExpired() -> Bool {
        (try? pruneExpiredChecked()) ?? false
    }

    /// A positive live slice can add a retained hour, but cannot invalidate a stored one.
    var hasUnexpiredData: Bool {
        guard !bucketsByDay.isEmpty || activeStartUptime != nil else { return false }
        let now = clock.now
        let zone = clock.timeZone
        let duration = activeStartUptime.map { clock.monotonicSeconds - $0 }
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: zone)
        let cutoff = MetricsStore.historyCutoff(relativeTo: now, calendar: calendar)

        func retained(_ key: HourBucketKey, _ seconds: Double) -> Bool {
            HourBucket(key: key, seconds: seconds).isValid(endingOnOrAfter: cutoff)
        }

        for hours in bucketsByDay.values {
            if hours.contains(where: { retained($0.key, $0.value) }) { return true }
        }
        guard let duration else { return false }
        return Self.containsSlice(duration: duration, endingAt: now, timeZone: zone, where: retained)
    }

    /// Merge live time into a copy of today's hours only. Offsets remain distinct on repeated hours.
    func todayTotalSeconds() -> Double {
        let now = clock.now
        let zone = clock.timeZone
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: zone)
        let date = calendar.dateComponents([.year, .month, .day], from: now)
        guard let year = date.year, let month = date.month, let day = date.day else { return 0 }
        let today = CivilDay(year: year, month: month, day: day)
        var hours = bucketsByDay[today] ?? [:]
        if let start = activeStartUptime {
            Self.accumulate(duration: clock.monotonicSeconds - start, endingAt: now, timeZone: zone) { key, slice in
                guard key.year == year, key.month == month, key.day == day else { return }
                Self.merge(key, seconds: slice, into: &hours)
            }
        }
        return hours.values.reduce(0, +)
    }

    /// Include live time without moving the checkpoint or modifying stored hours.
    func snapshotBucketsIncludingActive() -> [HourBucket] {
        let now = clock.now
        let zone = clock.timeZone
        var snapshot = bucketsByDay
        if let start = activeStartUptime {
            Self.accumulate(duration: clock.monotonicSeconds - start, endingAt: now, timeZone: zone) { key, slice in
                Self.add(key, seconds: slice, to: &snapshot)
            }
        }
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: zone)
        let cutoff = MetricsStore.historyCutoff(relativeTo: now, calendar: calendar)
        if let sorted = try? Self.sortedBucketsChecked(snapshot, cutoff: cutoff) {
            return sorted
        }
        return Self.fallbackSortedBuckets(snapshot).filter { $0.isValid(endingOnOrAfter: cutoff) }
    }

    /// Read only the chart's civil days, then sort & prune in Blood in one pass before rolling up.
    func summary(for period: HistoryPeriod, locale: Locale = Locale(identifier: "en_US_POSIX")) -> HistorySummary {
        let now = clock.now
        let zone = clock.timeZone
        let elapsed = activeStartUptime.map { clock.monotonicSeconds - $0 }
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: zone)
        let days = Self.chartDays(for: period, now: now, calendar: calendar)
        let cutoff = MetricsStore.historyCutoff(relativeTo: now, calendar: calendar)

        var cRaw: [muffle_core_metrics_CHourBucket] = []
        cRaw.reserveCapacity(days.count * 24)
        if let elapsed {
            var snapshot: Days = [:]
            snapshot.reserveCapacity(days.count)
            for day in days {
                snapshot[day] = bucketsByDay[day] ?? [:]
            }
            Self.accumulate(duration: elapsed, endingAt: now, timeZone: zone) { key, slice in
                let day = CivilDay(year: key.year, month: key.month, day: key.day)
                guard snapshot[day] != nil else { return }
                Self.merge(key, seconds: slice, into: &snapshot[day, default: [:]])
            }
            for day in days {
                guard let hours = snapshot[day] else { continue }
                for (key, seconds) in hours {
                    cRaw.append(BloodMetricsBridge.toCBucket(HourBucket(key: key, seconds: seconds)))
                }
            }
        } else {
            for day in days {
                guard let hours = bucketsByDay[day] else { continue }
                for (key, seconds) in hours {
                    cRaw.append(BloodMetricsBridge.toCBucket(HourBucket(key: key, seconds: seconds)))
                }
            }
        }
        if let sorted = try? BloodMetricsBridge.mergePruneHistoryCChecked(cRaw, cutoff: cutoff, verifyFullEquivalence: false) {
            return HistoryAggregator.summaryC(for: period, buckets: sorted, now: now, timeZone: zone, locale: locale)
        }
        let fallback = cRaw
            .map(BloodMetricsBridge.fromCBucket)
            .filter { $0.isValid(endingOnOrAfter: cutoff) }
            .sorted { $0.key < $1.key }
        return HistoryAggregator.summary(for: period, buckets: fallback, now: now, timeZone: zone, locale: locale)
    }

    private static func chartDays(for period: HistoryPeriod, now: Date, calendar: Calendar) -> [CivilDay] {
        func civilDay(_ date: Date) -> CivilDay {
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return CivilDay(year: parts.year ?? 0, month: parts.month ?? 0, day: parts.day ?? 0)
        }

        switch period {
        case .day:
            return [civilDay(now)]
        case .week:
            let start = HistoryAggregator.weekStart(containing: now, calendar: calendar)
            return (0..<7).map { civilDay(calendar.date(byAdding: .day, value: $0, to: start) ?? start) }
        case .month:
            let (year, month, count) = HistoryAggregator.monthComponents(for: now, calendar: calendar)
            return (1...count).map { CivilDay(year: year, month: month, day: $0) }
        }
    }

    private static func merge(_ key: HourBucketKey, seconds: Double, into hours: inout Hours) {
        hours[key] = BloodMetricsBridge.accumulateBucketSeconds(existing: hours[key] ?? 0, delta: seconds)
    }

    private static func add(_ key: HourBucketKey, seconds: Double, to days: inout Days) {
        let day = CivilDay(year: key.year, month: key.month, day: key.day)
        merge(key, seconds: seconds, into: &days[day, default: [:]])
    }

    private func recordMonotonicDuration(_ duration: Double, endingAt wallEnd: Date, timeZone: TimeZone) {
        Self.accumulate(duration: duration, endingAt: wallEnd, timeZone: timeZone) { key, slice in
            Self.add(key, seconds: slice, to: &bucketsByDay)
        }
    }

    /// Splits a monotonic duration ending at `wallEnd` into offset-aware local hour buckets.
    private static func accumulate(
        duration: Double,
        endingAt wallEnd: Date,
        timeZone: TimeZone,
        apply: (HourBucketKey, Double) -> Void
    ) {
        _ = containsSlice(duration: duration, endingAt: wallEnd, timeZone: timeZone) { key, slice in
            apply(key, slice)
            return false
        }
    }

    private static func containsSlice(
        duration: Double,
        endingAt wallEnd: Date,
        timeZone: TimeZone,
        where matches: (HourBucketKey, Double) -> Bool
    ) -> Bool {
        guard duration > 0, duration.isFinite else { return false }
        var cursor = wallEnd.addingTimeInterval(-duration)
        let endEpoch = wallEnd.timeIntervalSince1970

        // Guard iteration count against pathological inputs (e.g. multi-year synthetic jumps).
        var safetyIterations = 0
        let maxIterations = 24 * 366

        while cursor.timeIntervalSince1970 < endEpoch - 1e-6, safetyIterations < maxIterations {
            safetyIterations += 1

            let offset = timeZone.secondsFromGMT(for: cursor)
            guard let fixedTZ = TimeZone(secondsFromGMT: offset) else { break }

            var fixedCal = Calendar(identifier: .gregorian)
            fixedCal.timeZone = fixedTZ
            let comps = fixedCal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: cursor)
            guard let year = comps.year,
                  let month = comps.month,
                  let day = comps.day,
                  let hour = comps.hour
            else { break }

            let minute = Double(comps.minute ?? 0)
            let second = Double(comps.second ?? 0)
            let nano = Double(comps.nanosecond ?? 0) / 1_000_000_000.0
            let elapsedInHour = minute * 60.0 + second + nano
            var step = max(1e-3, HourBucket.maxSecondsPerHour - elapsedInHour)

            // If a DST transition occurs before the end of this hour, split at the exact transition.
            if let transition = timeZone.nextDaylightSavingTimeTransition(after: cursor) {
                let untilTransition = transition.timeIntervalSince(cursor)
                if untilTransition > 1e-6 && untilTransition < step {
                    step = untilTransition
                }
            }

            let remaining = endEpoch - cursor.timeIntervalSince1970
            let slice = min(step, remaining)
            guard slice > 0, slice.isFinite else { break }

            let key = HourBucketKey(
                year: year,
                month: month,
                day: day,
                hour: hour,
                utcOffsetSeconds: offset
            )
            if key.utcStartEpochSeconds != nil, matches(key, slice) { return true }

            cursor = cursor.addingTimeInterval(slice)
        }
        return false
    }
}

// MARK: - History Aggregator (Day / Week / Month)

enum HistoryAggregator {
    static func gregorianCalendar(timeZone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.firstWeekday = 2 // Monday
        cal.minimumDaysInFirstWeek = 4
        return cal
    }

    static func summary(
        for period: HistoryPeriod,
        buckets: [HourBucket],
        now: Date,
        timeZone: TimeZone,
        locale: Locale = Locale(identifier: "en_US_POSIX")
    ) -> HistorySummary {
        summaryC(for: period, buckets: buckets.map(BloodMetricsBridge.toCBucket), now: now, timeZone: timeZone, locale: locale)
    }

    static func summaryC(
        for period: HistoryPeriod,
        buckets: [muffle_core_metrics_CHourBucket],
        now: Date,
        timeZone: TimeZone,
        locale: Locale = Locale(identifier: "en_US_POSIX")
    ) -> HistorySummary {
        switch period {
        case .day:
            return daySummary(buckets: buckets, now: now, timeZone: timeZone, locale: locale)
        case .week:
            return weekSummary(buckets: buckets, now: now, timeZone: timeZone, locale: locale)
        case .month:
            return monthSummary(buckets: buckets, now: now, timeZone: timeZone, locale: locale)
        }
    }

    // MARK: Day (6 x 4-hour groups: 00, 04, 08, 12, 16, 20)

    private static func daySummary(
        buckets: [muffle_core_metrics_CHourBucket],
        now: Date,
        timeZone: TimeZone,
        locale: Locale
    ) -> HistorySummary {
        let cal = gregorianCalendar(timeZone: timeZone)
        let comps = cal.dateComponents([.year, .month, .day], from: now)
        let y = comps.year ?? 0
        let m = comps.month ?? 0
        let d = comps.day ?? 0

        let (groupSeconds, totalSeconds) = BloodMetricsBridge.rollupDayC(buckets, year: y, month: m, day: d)

        let labels = ["00", "04", "08", "12", "16", "20"]
        let detailRanges = ["00:00-04:00", "04:00-08:00", "08:00-12:00", "12:00-16:00", "16:00-20:00", "20:00-24:00"]
        let bars = (0..<6).map { index in
            HistoryBarItem(
                id: "day-\(index)",
                tickLabel: labels[index],
                detailLabel: detailRanges[index],
                seconds: groupSeconds[index]
            )
        }

        let dateString = formatDayMonth(now, calendar: cal, locale: locale)
        return HistorySummary(
            period: .day,
            rangeLabel: "\(dateString) · This Mac",
            totalSeconds: totalSeconds,
            bars: bars
        )
    }

    // MARK: Week (Monday through Sunday containing `now`)

    fileprivate static func weekStart(containing now: Date, calendar cal: Calendar) -> Date {
        let todayStart = cal.startOfDay(for: now)
        // Weekday: 1 = Sun, 2 = Mon, ..., 7 = Sat -> offset from Monday: (weekday + 5) % 7
        let weekday = cal.component(.weekday, from: todayStart)
        let offsetFromMonday = (weekday + 5) % 7
        return cal.date(byAdding: .day, value: -offsetFromMonday, to: todayStart) ?? todayStart
    }

    private static func weekSummary(
        buckets: [muffle_core_metrics_CHourBucket],
        now: Date,
        timeZone: TimeZone,
        locale: Locale
    ) -> HistorySummary {
        let cal = gregorianCalendar(timeZone: timeZone)
        let weekStart = Self.weekStart(containing: now, calendar: cal)

        let tickLetters = ["M", "T", "W", "T", "F", "S", "S"]
        let dayNameStyle = labelStyle(
            "\(weekday: .abbreviated) \(day: .defaultDigits) \(month: .abbreviated)",
            calendar: cal, locale: locale
        )

        var weekDates: [Date] = []
        var weekYears: [Int64] = []
        var weekMonths: [Int64] = []
        var weekDays: [Int64] = []
        weekDates.reserveCapacity(7)
        weekYears.reserveCapacity(7)
        weekMonths.reserveCapacity(7)
        weekDays.reserveCapacity(7)
        for offset in 0..<7 {
            let dayDate = cal.date(byAdding: .day, value: offset, to: weekStart) ?? weekStart
            weekDates.append(dayDate)
            let comps = cal.dateComponents([.year, .month, .day], from: dayDate)
            weekYears.append(Int64(comps.year ?? 0))
            weekMonths.append(Int64(comps.month ?? 0))
            weekDays.append(Int64(comps.day ?? 0))
        }

        let (daySeconds, total) = BloodMetricsBridge.rollupWeekC(
            buckets, years: weekYears, months: weekMonths, days: weekDays
        )
        let bars = (0..<7).map { offset in
            HistoryBarItem(
                id: "week-\(offset)",
                tickLabel: tickLetters[offset],
                detailLabel: dayNameStyle.format(weekDates[offset]),
                seconds: daySeconds[offset]
            )
        }
        let lastDate = weekDates.last ?? weekStart

        let rangeText = formatDateRange(start: weekStart, end: lastDate, calendar: cal, locale: locale)
        return HistorySummary(
            period: .week,
            rangeLabel: "\(rangeText) · This Mac",
            totalSeconds: total,
            bars: bars
        )
    }

    // MARK: Month (1-7, 8-14, 15-21, 22-28, [29-end])

    fileprivate static func monthComponents(for now: Date, calendar: Calendar) -> (year: Int, month: Int, days: Int) {
        let parts = calendar.dateComponents([.year, .month], from: now)
        let days = calendar.range(of: .day, in: .month, for: now)?.count ?? 31
        return (parts.year ?? 2026, parts.month ?? 1, days)
    }

    private static func monthSummary(
        buckets: [muffle_core_metrics_CHourBucket],
        now: Date,
        timeZone: TimeZone,
        locale: Locale
    ) -> HistorySummary {
        let cal = gregorianCalendar(timeZone: timeZone)
        let (year, month, daysInMonth) = monthComponents(for: now, calendar: cal)

        var ranges: [ClosedRange<Int>] = [1...7, 8...14, 15...21, 22...28]
        if daysInMonth > 28 {
            ranges.append(29...daysInMonth)
        }

        let (bucketTotals, totalSeconds) = BloodMetricsBridge.rollupMonthC(
            buckets, year: year, month: month, daysInMonth: daysInMonth
        )

        let monthName = labelStyle("\(month: .wide)", calendar: cal, locale: locale).format(now)
        let shortMonth = labelStyle("\(month: .abbreviated)", calendar: cal, locale: locale).format(now)

        let bars = ranges.enumerated().map { idx, range in
            let tick = range.lowerBound == range.upperBound ? "\(range.lowerBound)" : "\(range.lowerBound)-\(range.upperBound)"
            let detail = "\(tick) \(shortMonth)"
            return HistoryBarItem(
                id: "month-\(idx)",
                tickLabel: tick,
                detailLabel: detail,
                seconds: idx < bucketTotals.count ? bucketTotals[idx] : 0
            )
        }

        let throughDate = formatDayMonth(now, calendar: cal, locale: locale)
        return HistorySummary(
            period: .month,
            rangeLabel: "\(monthName) · through \(throughDate) · This Mac",
            totalSeconds: totalSeconds,
            bars: bars
        )
    }

    private static func labelStyle(
        _ format: Date.FormatString,
        calendar: Calendar,
        locale: Locale
    ) -> Date.VerbatimFormatStyle {
        .verbatim(format, locale: locale, timeZone: calendar.timeZone, calendar: calendar)
    }

    private static func formatDayMonth(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        labelStyle("\(day: .defaultDigits) \(month: .abbreviated)", calendar: calendar, locale: locale).format(date)
    }

    private static func formatDateRange(
        start: Date,
        end: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String {
        let startComps = calendar.dateComponents([.day, .month], from: start)
        let endComps = calendar.dateComponents([.day, .month], from: end)
        if startComps.month == endComps.month, let sDay = startComps.day {
            return "\(sDay)-\(formatDayMonth(end, calendar: calendar, locale: locale))"
        }
        return "\(formatDayMonth(start, calendar: calendar, locale: locale))-\(formatDayMonth(end, calendar: calendar, locale: locale))"
    }
}
