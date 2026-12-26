import Foundation
import Testing
@testable import MuffleApp

@MainActor
@Suite("History presence in Settings")
struct MetricsHistoryPresenceTests {
    private func check(_ tracker: HistoryTracker, expected: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        let snapshot = tracker.snapshotBucketsIncludingActive()
        #expect(!snapshot.isEmpty == expected, sourceLocation: sourceLocation)
        #expect(tracker.hasUnexpiredData == expected, sourceLocation: sourceLocation)
    }

    @Test("Offset-aware hour ends count exactly at the retention cutoff, without pruning stored data")
    func retainedHours() {
        let clock = FakeMetricsClock() // 2026-12-18 12:00 UTC
        func bucket(_ hour: Int, seconds: Double = 60) -> HourBucket {
            let key = HourBucketKey(year: 2025, month: 12, day: 18, hour: hour, utcOffsetSeconds: 7200)
            return HourBucket(key: key, seconds: seconds)
        }
        let tracker = HistoryTracker(clock: clock, initialBuckets: [
            bucket(12), bucket(24), bucket(14, seconds: .nan), bucket(15, seconds: 0),
        ])
        check(tracker, expected: false)
        tracker.load(buckets: [bucket(12), bucket(13)])
        check(tracker, expected: true)
        clock.advanceWallOnly(seconds: 0.25)
        check(tracker, expected: false)
        #expect(tracker.buckets == [bucket(12), bucket(13)])
        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 1)
        check(tracker, expected: true)
    }

    @Test("A live interval counts only when the bounded hour splitter produces a retained slice")
    func liveIntervals() {
        let clock = FakeMetricsClock(monotonicSeconds: 0)
        let tracker = HistoryTracker(clock: clock)
        tracker.setOutputActive(true)
        for duration: Double in [-1, 0, 0.000_000_1, .nan, .infinity, 740 * 86_400] {
            clock.monotonicSeconds = duration
            check(tracker, expected: false)
        }
        // The first slices have expired. Later slices still reach the retention window.
        clock.monotonicSeconds = 367 * 86_400
        check(tracker, expected: true)
        #expect(tracker.buckets.isEmpty)
    }

    @Test("Checking presence leaves the anchor intact and clearing restarts it without backfill")
    func clearAndReanchor() {
        let clock = FakeMetricsClock()
        let tracker = HistoryTracker(clock: clock)
        check(tracker, expected: false)
        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 30)
        check(tracker, expected: true)
        #expect(tracker.buckets.isEmpty)
        #expect(tracker.checkpoint() == 30)
        tracker.clear()
        tracker.setOutputActive(true)
        check(tracker, expected: false)
        clock.advanceBoth(seconds: 0.25)
        check(tracker, expected: true)
        #expect(tracker.checkpoint() == 0.25)
    }
}
