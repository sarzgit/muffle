import Testing
@testable import MuffleApp

@MainActor
struct MetricsHistoryOrderingTests {
    @Test("History orders overlapping hours by UTC and breaks ties by civil time across midnight")
    func overlappingHours() {
        func bucket(_ day: Int, _ hour: Int, _ offset: Int, _ seconds: Double) -> HourBucket {
            let key = HourBucketKey(year: 2026, month: 12, day: day, hour: hour, utcOffsetSeconds: offset)
            return HourBucket(key: key, seconds: seconds)
        }

        // Each local hour below starts at noon UTC on December 17.
        let tied = (-12...14).map { offset in
            let localHour = 12 + offset
            return bucket(17 + localHour / 24, localHour % 24, offset * 3600, Double(localHour + 1))
        }
        let earlier = bucket(17, 17, 19_800, 120) // 11:30 UTC
        let later = bucket(17, 17, 16_200, 240) // 12:30 UTC
        let expected = [earlier] + tied + [later]
        let tracker = HistoryTracker(clock: FakeMetricsClock(), initialBuckets: expected.reversed())

        #expect(tracker.buckets == expected)
        #expect(tracker.snapshotBucketsIncludingActive() == expected)
    }
}
