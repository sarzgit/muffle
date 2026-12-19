import Foundation
import Testing
@testable import MuffleApp

@MainActor
@Suite("History validation, ordering, and today total semantics")
struct MetricsHistoryValidationTests {

    // MARK: - HourBucketKey.utcStartDate Validation

    @Test("HourBucketKey.utcStartDate rejects invalid Gregorian dates, years, hours, offsets, and extreme integers without trapping")
    func rejectsInvalidKeysWithoutTrapping() {
        let invalidKeys: [HourBucketKey] = [
            // Invalid Gregorian calendar dates (must not roll over)
            HourBucketKey(year: 2025, month: 2, day: 29, hour: 12, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 2, day: 30, hour: 10, utcOffsetSeconds: 0),
            HourBucketKey(year: 1900, month: 2, day: 29, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2100, month: 2, day: 29, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 100, month: 2, day: 29, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 4, day: 31, hour: 8, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 6, day: 31, hour: 8, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 9, day: 31, hour: 8, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 11, day: 31, hour: 8, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 0, day: 15, hour: 10, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 13, day: 1, hour: 10, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 12, day: 0, hour: 10, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 12, day: 32, hour: 10, utcOffsetSeconds: 0),

            // Years outside 1...9999
            HourBucketKey(year: 0, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: -1, month: 6, day: 15, hour: 12, utcOffsetSeconds: 0),
            HourBucketKey(year: -2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: 0),
            HourBucketKey(year: 10_000, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 99_999, month: 12, day: 31, hour: 23, utcOffsetSeconds: 0),

            // Hours outside 0...23
            HourBucketKey(year: 2026, month: 12, day: 18, hour: -1, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 12, day: 18, hour: 24, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 12, day: 18, hour: 25, utcOffsetSeconds: 0),

            // Offsets beyond +/-18 hours (64,800 seconds)
            HourBucketKey(year: 2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: 64_801),
            HourBucketKey(year: 2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: -64_801),
            HourBucketKey(year: 2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: 100_000),
            HourBucketKey(year: 2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: -100_000),

            // Extreme integers in every field (including Int.min offset which traps in Foundation TimeZone)
            HourBucketKey(year: Int.min, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: Int.max, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: Int.min, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: Int.max, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 1, day: Int.min, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 1, day: Int.max, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 1, day: 1, hour: Int.min, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 1, day: 1, hour: Int.max, utcOffsetSeconds: 0),
            HourBucketKey(year: 2026, month: 1, day: 1, hour: 0, utcOffsetSeconds: Int.min),
            HourBucketKey(year: 2026, month: 1, day: 1, hour: 0, utcOffsetSeconds: Int.max),
            HourBucketKey(year: Int.min, month: Int.min, day: Int.min, hour: Int.min, utcOffsetSeconds: Int.min),
            HourBucketKey(year: Int.max, month: Int.max, day: Int.max, hour: Int.max, utcOffsetSeconds: Int.max),
        ]

        for key in invalidKeys {
            #expect(key.utcStartDate == nil, "Expected nil utcStartDate for \(key)")
        }
    }

    @Test("HourBucketKey.utcStartDate preserves valid Gregorian boundaries and matches Foundation for modern dates")
    func preservesValidKeyBoundaries() {
        let validBoundaryKeys: [HourBucketKey] = [
            HourBucketKey(year: 1, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 1, month: 1, day: 1, hour: 0, utcOffsetSeconds: 64_800),
            HourBucketKey(year: 1, month: 1, day: 1, hour: 0, utcOffsetSeconds: -64_800),
            HourBucketKey(year: 400, month: 2, day: 29, hour: 12, utcOffsetSeconds: 0),
            HourBucketKey(year: 1582, month: 10, day: 15, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 1970, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0),
            HourBucketKey(year: 2000, month: 2, day: 29, hour: 23, utcOffsetSeconds: 19_800),
            HourBucketKey(year: 2024, month: 2, day: 29, hour: 10, utcOffsetSeconds: -18_000),
            HourBucketKey(year: 2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: 0),
            HourBucketKey(year: 9999, month: 12, day: 31, hour: 23, utcOffsetSeconds: 64_800),
            HourBucketKey(year: 9999, month: 12, day: 31, hour: 23, utcOffsetSeconds: -64_800),
        ]

        for key in validBoundaryKeys {
            let date = key.utcStartDate
            #expect(date != nil, "Expected non-nil utcStartDate for valid key \(key)")
            if key.year >= 1583, let date {
                let tz = TimeZone(secondsFromGMT: key.utcOffsetSeconds)!
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = tz
                let expected = cal.date(from: DateComponents(
                    timeZone: tz,
                    year: key.year,
                    month: key.month,
                    day: key.day,
                    hour: key.hour,
                    minute: 0,
                    second: 0
                ))
                #expect(date == expected, "Timestamp mismatch for \(key)")
            }
        }

        #expect(HourBucketKey(year: 1970, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0).utcStartDate == Date(timeIntervalSince1970: 0))
        #expect(HourBucketKey(year: 2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: 0).utcStartDate == Date(timeIntervalSince1970: 1_797_595_200))
    }

    // MARK: - UTC Ordering With Civil Tie-Breaks

    @Test("HourBucketKey ordering sorts by UTC instant with civil tie-breaks and handles invalid keys safely")
    func orderingWithCivilTieBreaks() {
        // Same UTC instant (2026-12-18 14:00:00Z), different civil representations
        let nyMorning = HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: -18_000)
        let utcAfternoon = HourBucketKey(year: 2026, month: 12, day: 18, hour: 14, utcOffsetSeconds: 0)
        let tokyoLate = HourBucketKey(year: 2026, month: 12, day: 18, hour: 23, utcOffsetSeconds: 32_400)
        // Earlier UTC instant despite larger civil hour
        let earlier = HourBucketKey(year: 2026, month: 12, day: 18, hour: 22, utcOffsetSeconds: 32_400)
        // DST fall-back hours: 01:00 EDT (05:00Z) before 01:00 EST (06:00Z)
        let fallBackFirst = HourBucketKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -14_400)
        let fallBackSecond = HourBucketKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -18_000)
        // Unix epoch and invalid keys (invalid keys must not collide with 1970-01-01 or trap)
        let epoch = HourBucketKey(year: 1970, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0)
        let invalidMin = HourBucketKey(year: Int.min, month: 1, day: 1, hour: 0, utcOffsetSeconds: Int.min)
        let invalidDate = HourBucketKey(year: 2026, month: 2, day: 30, hour: 12, utcOffsetSeconds: 0)

        #expect(fallBackFirst < fallBackSecond)
        #expect(earlier < nyMorning)
        #expect(nyMorning < utcAfternoon)
        #expect(utcAfternoon < tokyoLate)
        #expect(invalidMin < epoch)
        #expect(invalidDate < epoch)
        #expect(!(epoch < invalidDate))

        let input = [tokyoLate, fallBackSecond, nyMorning, invalidDate, epoch, earlier, utcAfternoon, fallBackFirst, invalidMin]
        let sorted = input.sorted()
        #expect(sorted == [invalidMin, invalidDate, epoch, fallBackFirst, fallBackSecond, earlier, nyMorning, utcAfternoon, tokyoLate])
    }

    // MARK: - Consistent Validation in HistoryTracker.load and MetricsStore Pruning

    @Test("HistoryTracker.load and MetricsStore.pruneHistoryBuckets reject corrupt keys and nonfinite or nonpositive seconds consistently")
    func consistentValidationOnLoadAndPrune() {
        let utc = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00:00 UTC
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc

        let validMorning = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0),
            seconds: 1200
        )
        let validBoundaryOffset = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 64_800),
            seconds: 600
        )
        let validDuplicateA = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0),
            seconds: 2000
        )
        let validDuplicateB = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0),
            seconds: 2500
        )

        let corruptBuckets: [HourBucket] = [
            // Invalid hour on today's civil date (must not roll over into other days)
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 25, utcOffsetSeconds: 0), seconds: 1800),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: -1, utcOffsetSeconds: 0), seconds: 1800),
            // Invalid Gregorian dates
            HourBucket(key: HourBucketKey(year: 2026, month: 2, day: 30, hour: 10, utcOffsetSeconds: 0), seconds: 900),
            HourBucket(key: HourBucketKey(year: 2025, month: 2, day: 29, hour: 10, utcOffsetSeconds: 0), seconds: 900),
            HourBucket(key: HourBucketKey(year: 2100, month: 2, day: 29, hour: 10, utcOffsetSeconds: 0), seconds: 900),
            HourBucket(key: HourBucketKey(year: 100, month: 2, day: 29, hour: 10, utcOffsetSeconds: 0), seconds: 900),
            // Years outside 1...9999
            HourBucket(key: HourBucketKey(year: 0, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900),
            HourBucket(key: HourBucketKey(year: 10_000, month: 1, day: 1, hour: 0, utcOffsetSeconds: 0), seconds: 900),
            // Offsets beyond +/-18h and extreme integers
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 64_801), seconds: 900),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: -64_801), seconds: 900),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: Int.min), seconds: 900),
            HourBucket(key: HourBucketKey(year: Int.max, month: 12, day: 18, hour: 10, utcOffsetSeconds: Int.max), seconds: 900),
            // Valid keys with nonfinite or nonpositive seconds
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 8, utcOffsetSeconds: 0), seconds: .nan),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 8, utcOffsetSeconds: 0), seconds: .signalingNaN),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 8, utcOffsetSeconds: 0), seconds: .infinity),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 8, utcOffsetSeconds: 0), seconds: -.infinity),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 8, utcOffsetSeconds: 0), seconds: 0),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 8, utcOffsetSeconds: 0), seconds: -0.0),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 8, utcOffsetSeconds: 0), seconds: -120),
        ]

        let mixed = [validMorning, validBoundaryOffset, validDuplicateA, validDuplicateB] + corruptBuckets

        // MetricsStore pruning keeps only valid entries and flags didChange = true.
        let (prunedFile, didChange) = MetricsStore.pruneHistoryFile(
            HistoryStoreFile(buckets: mixed),
            relativeTo: now,
            calendar: cal
        )
        #expect(didChange)
        #expect(prunedFile.buckets == [validMorning, validBoundaryOffset, validDuplicateA, validDuplicateB])

        // Re-pruning clean file reports didChange = false.
        let (repruned, changedAgain) = MetricsStore.pruneHistoryFile(prunedFile, relativeTo: now, calendar: cal)
        #expect(!changedAgain)
        #expect(repruned.buckets == prunedFile.buckets)

        // HistoryTracker.load drops all corrupt entries, merges duplicates, and clamps to 3600s.
        let clock = FakeMetricsClock(now: now, monotonicSeconds: 1000, timeZone: utc)
        let tracker = HistoryTracker(clock: clock, initialBuckets: mixed)
        #expect(tracker.buckets.count == 3)
        #expect(abs(tracker.todayTotalSeconds() - (1200 + 600 + 3600)) < 0.001)
    }

    @Test("HistoryTracker.load clamps finite positive legacy seconds above 3600 without dropping valid keys")
    func clampsFinitePositiveOverMax() {
        let utc = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00:00 UTC
        let clock = FakeMetricsClock(now: now, monotonicSeconds: 1000, timeZone: utc)
        let oversized = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0),
            seconds: 5400
        )
        let tracker = HistoryTracker(clock: clock, initialBuckets: [oversized])
        #expect(tracker.buckets == [HourBucket(key: oversized.key, seconds: HourBucket.maxSecondsPerHour)])
        #expect(abs(tracker.todayTotalSeconds() - HourBucket.maxSecondsPerHour) < 0.001)
    }

    @Test("ListeningMetrics excludes corrupt persisted buckets from todayLabel and cleans them on retention sweep")
    func listeningMetricsPrunesCorruptPersistedHistory() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00:00 UTC
        let clock = FakeMetricsClock(now: now, monotonicSeconds: 10_000, timeZone: utc)
        let seedStore = MetricsStore(baseDirectory: dir)

        let deviceID = try seedStore.deviceID(forRawAddress: "AA:BB:CC:DD:EE:42")
        let device = MetricsDeviceRecord(
            id: deviceID,
            alias: "Headset 1",
            historyEnabled: true,
            historyPaused: false,
            batteryEnabled: false,
            batteryPaused: false,
            createdAt: now,
            lastSeenAt: now
        )
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [device]))

        let validToday = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0),
            seconds: 1800
        )
        let corruptHourToday = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 25, utcOffsetSeconds: 0),
            seconds: 3600
        )
        let corruptDate = HourBucket(
            key: HourBucketKey(year: 2026, month: 2, day: 30, hour: 10, utcOffsetSeconds: 0),
            seconds: 3600
        )
        let corruptOffset = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 70_000),
            seconds: 3600
        )
        let corruptSeconds = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0),
            seconds: -1800
        )
        try seedStore.saveHistory(
            HistoryStoreFile(buckets: [validToday, corruptHourToday, corruptDate, corruptOffset, corruptSeconds]),
            deviceID: deviceID
        )

        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: clock,
            audioBackend: FakeCoreAudioBackend(),
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }
        await metrics.waitForRetentionSweep()

        // Only the valid 30m bucket counts toward todayLabel.
        #expect(metrics.todayLabel == "30m")

        // Disk file is cleaned to contain only the valid bucket.
        let reloaded = try MetricsStore(baseDirectory: dir).loadHistory(deviceID: deviceID)
        #expect(reloaded.buckets == [validToday])
    }

    // MARK: - Large History Correctness & Read-Only Live Snapshot Semantics

    @Test("todayTotalSeconds stays exact with 8000 buckets across live audio, caps, midnight, DST, travel, and backward jumps")
    func todayTotalSecondsWith8000Buckets() throws {
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        let kolkata = try #require(TimeZone(identifier: "Asia/Kolkata"))
        let utc = TimeZone(secondsFromGMT: 0)!

        // 2026-12-18 12:30:00 UTC
        let now = Date(timeIntervalSince1970: 1_797_597_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc

        var buckets: [HourBucket] = []
        buckets.reserveCapacity(8000)
        let dayStart = cal.date(from: cal.dateComponents([.year, .month, .day], from: now))!
        // Today: hours 0...11, 1800s each (6h = 21600s).
        for hour in 0..<12 {
            buckets.append(HourBucket(
                key: HourBucketKey(year: 2026, month: 12, day: 18, hour: hour, utcOffsetSeconds: 0),
                seconds: 1800
            ))
        }
        // 7988 older hourly buckets.
        var cursor = dayStart.addingTimeInterval(-3600)
        while buckets.count < 8000 {
            let c = cal.dateComponents([.year, .month, .day, .hour], from: cursor)
            buckets.append(HourBucket(
                key: HourBucketKey(year: c.year!, month: c.month!, day: c.day!, hour: c.hour!, utcOffsetSeconds: 0),
                seconds: 1800
            ))
            cursor = cursor.addingTimeInterval(-3600)
        }

        let clock = FakeMetricsClock(now: now, monotonicSeconds: 10_000, timeZone: utc)
        let tracker = HistoryTracker(clock: clock, initialBuckets: buckets)
        let initialSnapshot = tracker.buckets
        #expect(abs(tracker.todayTotalSeconds() - 21_600) < 0.001)

        // Start live audio and advance 45 minutes: overlaps 11:45-12:00 (capped at +1800 in 11:00) + 12:00-12:30 (+1800).
        // Stored 11:00 already has 1800s, so live 900s fits under 3600 cap -> total +2700s.
        tracker.setOutputActive(true)
        clock.advanceMonotonicOnly(seconds: 2700)
        #expect(abs(tracker.todayTotalSeconds() - (21_600 + 2700)) < 0.001)

        // Advance further without checkpointing: total updates immediately (no stale cache), and 11:00 caps at 3600.
        clock.advanceMonotonicOnly(seconds: 1800) // 75m live: 11:15-12:30 -> 11:00 adds 2700 capped to 3600 (+1800 over stored), 12:00 adds 1800 -> +3600
        #expect(abs(tracker.todayTotalSeconds() - (21_600 + 3600)) < 0.001)

        // Querying must remain strictly read-only: persisted buckets untouched and active interval still open.
        #expect(tracker.isTrackingActiveInterval)
        #expect(tracker.buckets == initialSnapshot)

        // Backward monotonic jump yields 0 live delta (never negative).
        clock.advanceMonotonicOnly(seconds: -10_000)
        #expect(abs(tracker.todayTotalSeconds() - 21_600) < 0.001)

        // Midnight crossing: move clock to 2026-12-19 00:15:00 UTC with 30m active -> only 900s on Dec 19.
        tracker.discardActiveAnchor()
        clock.now = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 23, minute: 45))!
        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 1800) // 2026-12-19 00:15:00 UTC
        #expect(abs(tracker.todayTotalSeconds() - 900) < 0.001)

        // Travel to Asia/Kolkata (+05:30): same 30m live slice ending at 2026-12-19 05:45:00 IST is wholly on Dec 19 (1800s).
        clock.timeZone = kolkata
        #expect(abs(tracker.todayTotalSeconds() - 1800) < 0.001)

        // DST fall-back day in America/New_York: 2026-11-01 05:30:00Z (01:30 EDT) -> 06:30:00Z (01:30 EST).
        let fallBackStart = Date(timeIntervalSince1970: 1_793_511_000)
        let dstClock = FakeMetricsClock(now: fallBackStart, monotonicSeconds: 5000, timeZone: ny)
        let dstTracker = HistoryTracker(clock: dstClock)
        dstTracker.setOutputActive(true)
        dstClock.advanceBoth(seconds: 3600)
        // Both distinct 1 AM hours on 2026-11-01 sum to 3600s.
        #expect(abs(dstTracker.todayTotalSeconds() - 3600) < 0.001)
        #expect(dstTracker.buckets.isEmpty) // read-only until checkpoint/end
    }

    @Test("Pruning a partial day keeps the boundary hour and leaves the active interval open")
    func prunePartialDay() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-18T12:00:00Z"))
        let clock = FakeMetricsClock(now: now)
        func bucket(_ day: Int, _ hour: Int) -> HourBucket {
            HourBucket(key: HourBucketKey(year: 2025, month: 12, day: day, hour: hour, utcOffsetSeconds: 0),
                       seconds: 90)
        }
        let records = [bucket(17, 23), bucket(18, 10), bucket(18, 11), bucket(18, 12)]
        let tracker = HistoryTracker(clock: clock, initialBuckets: records)
        tracker.setOutputActive(true)
        #expect(tracker.pruneExpired())
        #expect(tracker.buckets == Array(records.suffix(2)))
        #expect(!tracker.pruneExpired())
        clock.advanceBoth(seconds: 1)
        #expect(tracker.todayTotalSeconds() == 1)
        #expect(tracker.pruneExpired())
        #expect(tracker.buckets == [bucket(18, 12)])
        #expect(tracker.checkpoint() == 1)
        #expect(tracker.todayTotalSeconds() == 1)
        #expect(tracker.snapshotBucketsIncludingActive() == tracker.buckets)
    }

    @Test("Retention keeps the exact hour end and rejects the first instant after it")
    func preciseRetentionBoundary() throws {
        let key = HourBucketKey(year: 2025, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0)
        let bucket = HourBucket(key: key, seconds: 90)
        let end = try #require(key.utcStartDate).addingTimeInterval(3600)
        let justAfter = Date(timeIntervalSinceReferenceDate: end.timeIntervalSinceReferenceDate.nextUp)
        #expect(bucket.isValid(endingOnOrAfter: end))
        #expect(!bucket.isValid(endingOnOrAfter: justAfter))
    }
}
