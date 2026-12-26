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

    var isTrackingActiveInterval: Bool {
        activeStartUptime != nil
    }

    var buckets: [HourBucket] {
        Self.sortedBuckets(bucketsByDay)
    }

    private nonisolated static func sortedBuckets(_ days: Days) -> [HourBucket] {
        // Convert each civil hour to UTC once for the primary sort. Keep HourBucketKey's tie-break for travel.
        var entries: [(start: Double, bucket: HourBucket)] = []
        entries.reserveCapacity(days.values.reduce(0) { $0 + $1.count })
        for hours in days.values {
            for (key, seconds) in hours {
                let start = key.utcStartEpochSeconds ?? -.infinity
                entries.append((start, HourBucket(key: key, seconds: seconds)))
            }
        }
        entries.sort {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.bucket.key < $1.bucket.key
        }
        return entries.map { $0.bucket }
    }

    func load(buckets: [HourBucket]) {
        clear()
        for bucket in buckets where bucket.isValid() {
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

    /// Prunes buckets older than 12 months relative to `clock.now`.
    @discardableResult
    func pruneExpired() -> Bool {
        let now = clock.now
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: clock.timeZone)
        let cutoff = MetricsStore.historyCutoff(relativeTo: now, calendar: calendar)
        var changed = false
        for day in Array(bucketsByDay.keys) {
            guard let hours = bucketsByDay[day] else { continue }
            let kept = hours.filter { HourBucket(key: $0.key, seconds: $0.value).isValid(endingOnOrAfter: cutoff) }
            guard kept.count != hours.count else { continue }
            bucketsByDay[day] = kept.isEmpty ? nil : kept
            changed = true
        }
        return changed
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
        return MetricsStore.pruneHistoryBuckets(Self.sortedBuckets(snapshot), relativeTo: now, calendar: calendar)
    }

    /// Read only the chart's civil days, then sort them together in UTC order as in a full snapshot.
    func summary(for period: HistoryPeriod, locale: Locale = Locale(identifier: "en_US_POSIX")) -> HistorySummary {
        let now = clock.now
        let zone = clock.timeZone
        let elapsed = activeStartUptime.map { clock.monotonicSeconds - $0 }
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: zone)
        var snapshot: Days = [:]
        for day in Self.chartDays(for: period, now: now, calendar: calendar) {
            // An empty day can still receive time from the open interval.
            snapshot[day] = bucketsByDay[day] ?? [:]
        }
        if let elapsed {
            Self.accumulate(duration: elapsed, endingAt: now, timeZone: zone) { key, slice in
                let day = CivilDay(year: key.year, month: key.month, day: key.day)
                guard snapshot[day] != nil else { return }
                Self.merge(key, seconds: slice, into: &snapshot[day, default: [:]])
            }
        }
        let buckets = MetricsStore.pruneHistoryBuckets(Self.sortedBuckets(snapshot), relativeTo: now, calendar: calendar)
        return HistoryAggregator.summary(for: period, buckets: buckets, now: now, timeZone: zone, locale: locale)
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
        hours[key] = min((hours[key] ?? 0) + seconds, HourBucket.maxSecondsPerHour)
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
    static func accumulate(
        duration: Double,
        endingAt wallEnd: Date,
        timeZone: TimeZone,
        into map: inout [HourBucketKey: Double]
    ) {
        accumulate(duration: duration, endingAt: wallEnd, timeZone: timeZone) { key, slice in
            merge(key, seconds: slice, into: &map)
        }
    }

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
        buckets: [HourBucket],
        now: Date,
        timeZone: TimeZone,
        locale: Locale
    ) -> HistorySummary {
        let cal = gregorianCalendar(timeZone: timeZone)
        let comps = cal.dateComponents([.year, .month, .day], from: now)
        let y = comps.year ?? 0
        let m = comps.month ?? 0
        let d = comps.day ?? 0

        var groupSeconds = [Double](repeating: 0, count: 6)
        for bucket in buckets where bucket.key.year == y && bucket.key.month == m && bucket.key.day == d {
            let groupIndex = min(max(bucket.key.hour / 4, 0), 5)
            groupSeconds[groupIndex] += bucket.seconds
        }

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

        let dateString = formatDayMonth(now, timeZone: timeZone, locale: locale)
        return HistorySummary(
            period: .day,
            rangeLabel: "\(dateString) · This Mac",
            totalSeconds: groupSeconds.reduce(0, +),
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
        buckets: [HourBucket],
        now: Date,
        timeZone: TimeZone,
        locale: Locale
    ) -> HistorySummary {
        let cal = gregorianCalendar(timeZone: timeZone)
        let weekStart = Self.weekStart(containing: now, calendar: cal)

        let tickLetters = ["M", "T", "W", "T", "F", "S", "S"]
        let dayNameFormatter = DateFormatter()
        dayNameFormatter.calendar = cal
        dayNameFormatter.timeZone = timeZone
        dayNameFormatter.locale = locale
        dayNameFormatter.dateFormat = "EEE d MMM"

        var dayTotals: [String: Double] = [:]
        for bucket in buckets {
            let key = "\(bucket.key.year)-\(bucket.key.month)-\(bucket.key.day)"
            dayTotals[key, default: 0] += bucket.seconds
        }

        var bars: [HistoryBarItem] = []
        var total: Double = 0
        var lastDate = weekStart

        for offset in 0..<7 {
            let dayDate = cal.date(byAdding: .day, value: offset, to: weekStart) ?? weekStart
            lastDate = dayDate
            let comps = cal.dateComponents([.year, .month, .day], from: dayDate)
            let key = "\(comps.year ?? 0)-\(comps.month ?? 0)-\(comps.day ?? 0)"
            let seconds = dayTotals[key] ?? 0
            total += seconds
            bars.append(HistoryBarItem(
                id: "week-\(offset)",
                tickLabel: tickLetters[offset],
                detailLabel: dayNameFormatter.string(from: dayDate),
                seconds: seconds
            ))
        }

        let rangeText = formatDateRange(start: weekStart, end: lastDate, calendar: cal, timeZone: timeZone, locale: locale)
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
        buckets: [HourBucket],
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

        var bucketTotals = [Double](repeating: 0, count: ranges.count)
        for bucket in buckets where bucket.key.year == year && bucket.key.month == month {
            let day = bucket.key.day
            for (idx, range) in ranges.enumerated() where range.contains(day) {
                bucketTotals[idx] += bucket.seconds
                break
            }
        }

        let monthFormatter = DateFormatter()
        monthFormatter.calendar = cal
        monthFormatter.timeZone = timeZone
        monthFormatter.locale = locale
        monthFormatter.dateFormat = "MMMM"
        let monthName = monthFormatter.string(from: now)

        let shortMonthFormatter = DateFormatter()
        shortMonthFormatter.calendar = cal
        shortMonthFormatter.timeZone = timeZone
        shortMonthFormatter.locale = locale
        shortMonthFormatter.dateFormat = "MMM"
        let shortMonth = shortMonthFormatter.string(from: now)

        let bars = ranges.enumerated().map { idx, range in
            let tick = range.lowerBound == range.upperBound ? "\(range.lowerBound)" : "\(range.lowerBound)-\(range.upperBound)"
            let detail = "\(tick) \(shortMonth)"
            return HistoryBarItem(
                id: "month-\(idx)",
                tickLabel: tick,
                detailLabel: detail,
                seconds: bucketTotals[idx]
            )
        }

        let throughDate = formatDayMonth(now, timeZone: timeZone, locale: locale)
        return HistorySummary(
            period: .month,
            rangeLabel: "\(monthName) · through \(throughDate) · This Mac",
            totalSeconds: bucketTotals.reduce(0, +),
            bars: bars
        )
    }

    private static func formatDayMonth(_ date: Date, timeZone: TimeZone, locale: Locale) -> String {
        let f = DateFormatter()
        f.calendar = gregorianCalendar(timeZone: timeZone)
        f.timeZone = timeZone
        f.locale = locale
        f.dateFormat = "d MMM"
        return f.string(from: date)
    }

    private static func formatDateRange(
        start: Date,
        end: Date,
        calendar: Calendar,
        timeZone: TimeZone,
        locale: Locale
    ) -> String {
        let startComps = calendar.dateComponents([.day, .month], from: start)
        let endComps = calendar.dateComponents([.day, .month], from: end)
        if startComps.month == endComps.month, let sDay = startComps.day {
            return "\(sDay)-\(formatDayMonth(end, timeZone: timeZone, locale: locale))"
        }
        return "\(formatDayMonth(start, timeZone: timeZone, locale: locale))-\(formatDayMonth(end, timeZone: timeZone, locale: locale))"
    }
}
