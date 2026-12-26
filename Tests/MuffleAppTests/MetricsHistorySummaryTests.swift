import Foundation
import Testing
@testable import MuffleApp

@MainActor
@Suite("Indexed history chart queries")
struct MetricsHistorySummaryTests {
    private func bucket(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ offset: Int, _ seconds: Double) -> HourBucket {
        let key = HourBucketKey(year: year, month: month, day: day, hour: hour, utcOffsetSeconds: offset)
        return HourBucket(key: key, seconds: seconds)
    }

    private func checkCharts(_ tracker: HistoryTracker, clock: FakeMetricsClock) {
        let snapshot = tracker.snapshotBucketsIncludingActive()
        let locale = Locale(identifier: "fr_FR")
        for period in HistoryPeriod.allCases {
            let expected = HistoryAggregator.summary(
                for: period, buckets: snapshot, now: clock.now, timeZone: clock.timeZone, locale: locale
            )
            #expect(tracker.summary(for: period, locale: locale) == expected)
        }
    }

    @Test("Travel across New Year keeps local dates, complete weeks and UTC addition order")
    func travelAndRounding() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2025-12-31T22:00:00Z"))
        let clock = FakeMetricsClock(now: now)
        // Jan 2 in UTC+14 precedes both Jan 1 hours in UTC-10. Adding the tiny values
        // together first would change the first January bar by one unit of precision.
        let tiny = 3600.0.ulp / 2
        let tracker = HistoryTracker(clock: clock, initialBuckets: [
            bucket(2025, 12, 28, 23, 0, 17),
            bucket(2025, 12, 29, 0, 0, 120),
            bucket(2025, 12, 31, 21, 0, 60.75),
            bucket(2026, 1, 1, 22, -36_000, tiny),
            bucket(2026, 1, 1, 23, -36_000, tiny),
            bucket(2026, 1, 2, 0, 50_400, 3600),
            bucket(2026, 1, 4, 12, 0, 11),
            bucket(2026, 1, 5, 0, 0, 19),
            bucket(2026, 1, 31, 23, 0, 22),
        ])
        checkCharts(tracker, clock: clock)
        clock.timeZone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        checkCharts(tracker, clock: clock)
        clock.advanceBoth(seconds: 4 * 86_400)
        checkCharts(tracker, clock: clock)
    }

    @Test("Live hours cap separately across the DST fold and follow month and Monday rollovers")
    func activeInterval() throws {
        let start = try #require(ISO8601DateFormatter().date(from: "2026-11-01T03:45:00Z"))
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let clock = FakeMetricsClock(now: start, timeZone: zone)
        let stored = [
            bucket(2026, 10, 31, 23, -14_400, 3200),
            bucket(2026, 11, 1, 1, -14_400, 3500),
            bucket(2026, 11, 1, 1, -18_000, 150.5),
        ]
        let tracker = HistoryTracker(clock: clock, initialBuckets: stored)
        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 9000.125) // Sunday 01:15 EST, after the second 01:00.
        checkCharts(tracker, clock: clock)
        clock.advanceBoth(seconds: 23 * 3600) // Monday, with no stored hours.
        checkCharts(tracker, clock: clock)
        #expect(tracker.buckets == stored)
        #expect(tracker.checkpoint() == 9000.125 + 23 * 3600)
        checkCharts(tracker, clock: clock)
    }

    @Test("Leap day, loading replacement hours and clearing all refresh the charts")
    func leapDayAndReload() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2024-02-29T23:59:30Z"))
        let clock = FakeMetricsClock(now: now)
        let tracker = HistoryTracker(clock: clock, initialBuckets: [bucket(2024, 2, 29, 23, 0, 6.25)])
        checkCharts(tracker, clock: clock)
        clock.advanceBoth(seconds: 60)
        checkCharts(tracker, clock: clock)
        tracker.load(buckets: [bucket(2024, 3, 1, 0, 0, 15)])
        checkCharts(tracker, clock: clock)
        tracker.clear()
        checkCharts(tracker, clock: clock)
    }
}
