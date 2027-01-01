import Foundation
import MuffleWire
import Testing
@testable import MuffleApp

@MainActor
@Suite("Metrics store and privacy")
struct MetricsStoreAndPrivacyTests {
    @Test("Raw Bluetooth addresses never appear in filenames or persisted JSON records")
    func noRawAddressesOnDisk() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        let backend = FakeCoreAudioBackend()
        let store = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(
            store: store,
            clock: clock,
            audioBackend: backend,
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }

        let rawAddress = "AA:BB:CC:11:22:33"
        metrics.connect(address: rawAddress)
        let device = try #require(metrics.devices.first)
        metrics.setHistoryEnabled(true, for: device.id)
        metrics.setBatteryEnabled(true, for: device.id)

        // Simulate active audio and a battery sample so all store files are written.
        backend.devices = [
            CoreAudioDeviceInfo(id: 10, uid: "AA-BB-CC-11-22-33:output", transportType: 0x626C7565, outputStreamCount: 1, isRunningSomewhere: true)
        ]
        backend.processes = [
            CoreAudioProcessOutputInfo(id: 100, isRunningOutput: true, outputDeviceIDs: [10])
        ]
        backend.trigger(selector: 0x64657623) // kAudioHardwarePropertyDevices
        await settleMainActor()
        clock.advanceBoth(seconds: 600)
        _ = metrics.checkpointActiveHistory()
        metrics.sampleBattery(Battery(percent: 80, charging: false))
        await settleMainActor()
        metrics.connect(address: nil)
        await settleMainActor()

        // Walk every file under `dir` and verify no representation of the raw MAC exists anywhere.
        let enumerator = try #require(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil))
        let allURLs = enumerator.allObjects.compactMap { $0 as? URL }
        let forbiddenTokens = ["aa:bb:cc:11:22:33", "aa-bb-cc-11-22-33", "aabbcc112233"]
        var checkedFiles = 0
        for url in allURLs {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            let lowerPath = url.path.lowercased()
            for token in forbiddenTokens {
                #expect(!lowerPath.contains(token), "Path leaked raw address: \(url.path)")
            }
            if !isDir.boolValue, url.pathExtension == "json" {
                checkedFiles += 1
                let contents = try String(contentsOf: url, encoding: .utf8).lowercased()
                for token in forbiddenTokens {
                    #expect(!contents.contains(token), "JSON leaked raw address in \(url.lastPathComponent)")
                }
            }
        }
        #expect(checkedFiles >= 3) // index.json, history.json, battery.json
    }

    @Test("Store directories use 0o700 and files use 0o600 private permissions")
    func privateFilePermissions() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let metricsDir = dir.appendingPathComponent("Metrics", isDirectory: true)
        let store = MetricsStore(baseDirectory: metricsDir)
        let deviceID = try store.deviceID(forRawAddress: "12-34-56-78-9A-BC")
        try store.saveIndex(MetricsIndexFile())
        try store.saveHistory(HistoryStoreFile(), deviceID: deviceID)
        try store.saveBattery(BatteryStoreFile(), deviceID: deviceID)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: metricsDir.path)
        let dirPerm = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirPerm == 0o700)

        for fileURL in [
            metricsDir.appendingPathComponent("salt.key"),
            metricsDir.appendingPathComponent("index.json"),
            store.historyURL(for: deviceID),
            store.batteryURL(for: deviceID),
        ] {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let perm = (attrs[.posixPermissions] as? NSNumber)?.intValue
            #expect(perm == 0o600, "Expected 0o600 on \(fileURL.lastPathComponent), got \(String(describing: perm))")
        }
    }

    @Test("New real devices start opted out with zero sample fixtures")
    func realModeStartsCleanAndOptedOut() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        let backend = FakeCoreAudioBackend()
        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: clock,
            audioBackend: backend
        )
        defer { metrics.stop() }

        #expect(!metrics.isSampleMode)
        #expect(metrics.devices.isEmpty)
        #expect(metrics.todayLabel.isEmpty)
        #expect(metrics.batteryLabel == nil)
        #expect(metrics.batteryDetail == nil)

        metrics.connect(address: "00:11:22:33:44:55")
        let device = try #require(metrics.devices.first)
        #expect(device.alias == "Headset 1")
        #expect(!device.historyEnabled)
        #expect(!device.batteryEnabled)
        #expect(!metrics.hasHistoryData(for: device.id))
        #expect(!metrics.hasBatteryData(for: device.id))
        #expect(backend.activeListenerCount == 0)
    }

    @Test("Sample mode isolates fixtures, resets data and disconnects before shutdown")
    func sampleModeFixturesIsolated() throws {
        let sample = ListeningMetrics(sample: true)
        defer { sample.stop() }

        #expect(sample.isSampleMode)
        #expect(sample.todayLabel == "2h")
        #expect(sample.batteryLabel == "14-17h until 10%")
        let deviceID = try #require(sample.activeDevice?.id)

        sample.clearHistory(for: deviceID)
        #expect(sample.todayLabel.isEmpty)
        #expect(sample.batteryLabel == "14-17h until 10%") // battery unaffected

        sample.clearBattery(for: deviceID)
        #expect(sample.batteryLabel == nil)

        sample.resetSampleData()
        #expect(sample.todayLabel == "2h")
        #expect(sample.batteryLabel == "14-17h until 10%")

        let sampleBattery: (Battery) -> Void = sample.sampleBattery
        let connect: (String?) -> Void = sample.connect
        let stop: () -> Void = sample.stop
        sampleBattery(Battery(percent: 62, charging: false))
        #expect(sample.connectedDeviceID == deviceID)
        connect(nil)
        #expect(sample.connectedDeviceID == nil)
        connect("test-device")
        #expect(sample.connectedDeviceID == deviceID)
        stop()
        #expect(sample.connectedDeviceID == nil)
    }

    @Test("Quitting flushes the final reading unless it was cleared", arguments: [true, false])
    func shutdownBeforeDebounce(clear: Bool) throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(store: store, clock: FakeMetricsClock(),
            audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(30))
        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        let device = try #require(metrics.devices.first)
        metrics.setBatteryEnabled(true, for: device.id)
        metrics.sampleBattery(Battery(percent: 63, charging: false))
        metrics.sampleBattery(Battery(percent: 62, charging: false))
        if clear { metrics.clearBattery(for: device.id) }
        metrics.stop()
        let persisted = try store.loadBattery(deviceID: device.id)
        #expect(persisted.lastReading?.percent == (clear ? nil : 62))
        #expect(store.pendingSaveCount == 0)
    }

    @Test("Shutdown takes ownership of a save that has started but has not reached disk")
    func shutdownDuringSave() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let kind = MetricsDataKind.battery(deviceID: "headset")
        var flushed = false
        let (writes, completion) = AsyncStream<Bool>.makeStream()
        let worker = await withCheckedContinuation { started in
            store.scheduleSave(kind: kind, delay: .zero, asyncWrite: { generation in
                await withCheckedContinuation { resume in started.resume(returning: resume) }
                completion.yield(store.currentGeneration(for: kind) == generation)
                completion.finish()
            }, syncFlush: { _ in flushed = true })
        } as CheckedContinuation<Void, Never>
        store.flushPendingSaves()
        worker.resume()
        let staleWriteAllowed = await writes.first { @Sendable _ in true }
        #expect(flushed)
        #expect(staleWriteAllowed == false)
        #expect(store.pendingSaveCount == 0)
    }

    @Test("Clear cancels pending debounced saves and never resurrects cleared data")
    func clearCancelsPendingSaves() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        let backend = FakeCoreAudioBackend()
        let store = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(
            store: store,
            clock: clock,
            audioBackend: backend,
            saveDebounceDelay: .milliseconds(120)
        )
        defer { metrics.stop() }

        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        let device = try #require(metrics.devices.first)
        metrics.setBatteryEnabled(true, for: device.id)
        metrics.sampleBattery(Battery(percent: 85, charging: false))

        // A debounced save is pending now.
        #expect(metrics.pendingSaveCount == 1)

        // Clear immediately before the debounced save fires.
        metrics.clearBattery(for: device.id)
        #expect(metrics.pendingSaveCount == 0)

        // Wait longer than the original debounce delay to ensure nothing resurrects on disk.
        try await Task.sleep(for: .milliseconds(180))
        await settleMainActor()

        #expect(!FileManager.default.fileExists(atPath: store.batteryURL(for: device.id).path))
        #expect(!metrics.hasBatteryData(for: device.id))
    }

    @Test("Independent clearing preserves the other data type and sibling Scenes files")
    func independentClearPreservesSiblings() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Simulate a sibling Scenes file in Application Support/Muffle/
        let scenesFile = dir.appendingPathComponent("scenes.json")
        try Data("{\"scenes\":[\"Coding\"]}".utf8).write(to: scenesFile)

        let store = MetricsStore(baseDirectory: dir.appendingPathComponent("Metrics", isDirectory: true))
        let clock = FakeMetricsClock()
        let backend = FakeCoreAudioBackend()
        let metrics = ListeningMetrics(
            store: store,
            clock: clock,
            audioBackend: backend,
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }

        metrics.connect(address: "11:22:33:44:55:66")
        let device = try #require(metrics.devices.first)
        metrics.setHistoryEnabled(true, for: device.id)
        metrics.setBatteryEnabled(true, for: device.id)

        // Write both history and battery data.
        backend.devices = [
            CoreAudioDeviceInfo(id: 21, uid: "11-22-33-44-55-66:output", transportType: 0x626C7565, outputStreamCount: 1, isRunningSomewhere: true)
        ]
        backend.processes = [
            CoreAudioProcessOutputInfo(id: 201, isRunningOutput: true, outputDeviceIDs: [21])
        ]
        backend.trigger(selector: 0x64657623)
        await settleMainActor()
        clock.advanceBoth(seconds: 900)
        _ = metrics.checkpointActiveHistory()
        metrics.sampleBattery(Battery(percent: 72, charging: false))
        await settleMainActor()
        metrics.connect(address: nil) // offline now
        await settleMainActor()

        // Offline clear of history only.
        metrics.clearHistory(for: device.id)
        #expect(!metrics.hasHistoryData(for: device.id))
        #expect(metrics.hasBatteryData(for: device.id))
        #expect(FileManager.default.fileExists(atPath: scenesFile.path))

        // Offline pause & resume & clear of battery.
        metrics.setBatteryPaused(true, for: device.id)
        #expect(metrics.devices.first?.batteryPaused == true)
        metrics.setBatteryPaused(false, for: device.id)
        #expect(metrics.devices.first?.batteryPaused == false)
        metrics.clearBattery(for: device.id)
        #expect(!metrics.hasBatteryData(for: device.id))
        #expect(FileManager.default.fileExists(atPath: scenesFile.path))
    }

    @Test("Corrupt or future-schema files report an error and are preserved without overwrite")
    func corruptAndFutureSchemaPreserved() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MetricsStore(baseDirectory: dir)
        let deviceID = try store.deviceID(forRawAddress: "AA:11:BB:22:CC:33")
        let device = MetricsDeviceRecord(
            id: deviceID,
            alias: "Headset 1",
            historyEnabled: true,
            historyPaused: false,
            batteryEnabled: true,
            batteryPaused: false,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [device]))

        // Write a future schema version to history.json and corrupt JSON to battery.json.
        let historyURL = store.historyURL(for: deviceID)
        let batteryURL = store.batteryURL(for: deviceID)
        try FileManager.default.createDirectory(at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let futurePayload = Data("{\"schemaVersion\":99,\"buckets\":[]}".utf8)
        let corruptPayload = Data("{not valid json".utf8)
        try futurePayload.write(to: historyURL)
        try corruptPayload.write(to: batteryURL)

        let clock = FakeMetricsClock()
        let metrics = ListeningMetrics(
            store: store,
            clock: clock,
            audioBackend: FakeCoreAudioBackend(),
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }

        #expect(metrics.storageError != nil)
        // Connecting and receiving new samples must NOT overwrite the protected files.
        metrics.connect(address: "AA:11:BB:22:CC:33")
        metrics.sampleBattery(Battery(percent: 55, charging: false))
        metrics.connect(address: nil)

        #expect(try Data(contentsOf: historyURL) == futurePayload)
        #expect(try Data(contentsOf: batteryURL) == corruptPayload)
    }

    @Test("Sweep protects loaded files replaced on disk through new observations and shutdown")
    func replacedAfterLoad() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(store: store, clock: FakeMetricsClock(),
            audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(30))
        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        let id = try #require(metrics.devices.first?.id)
        metrics.setBatteryEnabled(true, for: id)
        await metrics.waitForRetentionSweep()
        try store.saveHistory(HistoryStoreFile(), deviceID: id)
        try store.saveBattery(BatteryStoreFile(), deviceID: id)
        let future = Data(#"{"schemaVersion":99,"buckets":[]}"#.utf8)
        let corrupt = Data("{broken".utf8)
        try future.write(to: store.historyURL(for: id))
        try corrupt.write(to: store.batteryURL(for: id))
        await metrics.enforceRetentionNow()
        #expect(metrics.storageError != nil)
        metrics.sampleBattery(Battery(percent: 61, charging: false))
        #expect(throws: MetricsStoreError.self) { try store.saveHistory(HistoryStoreFile(), deviceID: id) }
        metrics.stop()
        #expect(try Data(contentsOf: store.batteryURL(for: id)) == corrupt)
        #expect(try Data(contentsOf: store.historyURL(for: id)) == future)
        try store.clearBattery(deviceID: id)
        try store.saveBattery(BatteryStoreFile(), deviceID: id)
        #expect(try store.loadBattery(deviceID: id).lastReading == nil)
        #expect(try Data(contentsOf: store.historyURL(for: id)) == future)
        let staleGeneration = store.currentGeneration(for: .history(deviceID: id))
        try store.clearHistory(deviceID: id)
        // A write queued before the clear must not recreate the deleted file.
        try store.saveHistory(HistoryStoreFile(), deviceID: id, generation: staleGeneration)
        #expect(!FileManager.default.fileExists(atPath: store.historyURL(for: id).path))
        try store.saveHistory(HistoryStoreFile(), deviceID: id)
        #expect(FileManager.default.fileExists(atPath: store.historyURL(for: id).path))
        #expect(try store.loadHistory(deviceID: id).buckets.isEmpty)
    }

    @Test("Pending saves preserve replacements before shutdown and when expiry triggers an early flush",
          arguments: [false, true])
    func replacementBeforeInspection(expire: Bool) async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = FakeMetricsClock()
        let store = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(store: store, clock: clock,
            audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60))
        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        let id = try #require(metrics.devices.first?.id)
        metrics.setBatteryEnabled(true, for: id)
        await metrics.waitForRetentionSweep()
        try store.saveBattery(BatteryStoreFile(), deviceID: id)
        try store.saveHistory(HistoryStoreFile(), deviceID: id)
        let battery = store.batteryURL(for: id)
        let history = store.historyURL(for: id)
        let future = Data(#"{"schemaVersion":99,"segments":[]}"#.utf8)
        let broken = Data("{broken".utf8)
        try future.write(to: battery, options: .atomic)
        try broken.write(to: history)
        metrics.sampleBattery(Battery(percent: 56, charging: false))
        #expect(metrics.pendingSaveCount == 1)
        if expire {
            clock.advanceBoth(seconds: 31 * 86_400)
            await metrics.enforceRetentionNow()
            #expect(metrics.pendingSaveCount == 0)
        }
        metrics.stop()
        #expect(try Data(contentsOf: battery) == future)
        #expect(throws: MetricsStoreError.self) {
            try store.persistHistorySync(HistoryStoreFile(), deviceID: id, generation: 0, removeIfEmpty: true)
        }
        #expect(try Data(contentsOf: history) == broken)
    }

    @Test("Offline recovery can clear a protected file without clearing its sibling")
    func offlineRecovery() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let clock = FakeMetricsClock()
        let id = try store.deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        let device = MetricsDeviceRecord(id: id, alias: "Headset 1",
            historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false,
            createdAt: clock.now, lastSeenAt: clock.now)
        try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [device]))
        try store.saveHistory(HistoryStoreFile(), deviceID: id)
        let history = store.historyURL(for: id)
        let battery = store.batteryURL(for: id)
        let broken = Data("{broken".utf8)
        try broken.write(to: history)
        try Data(#"{"schemaVersion":99,"segments":[]}"#.utf8).write(to: battery)
        let metrics = ListeningMetrics(store: store, clock: clock,
            audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60))
        await metrics.waitForRetentionSweep()
        #expect(!metrics.isDeviceConnected(id))
        #expect(metrics.hasHistoryData(for: id))
        #expect(metrics.hasBatteryData(for: id))
        metrics.clearBattery(for: id)
        #expect(!metrics.hasBatteryData(for: id))
        #expect(!FileManager.default.fileExists(atPath: battery.path))
        #expect(metrics.hasHistoryData(for: id))
        #expect(try Data(contentsOf: history) == broken)
        #expect(metrics.storageError != nil)
        metrics.clearHistory(for: id)
        #expect(!metrics.hasHistoryData(for: id))
        #expect(!FileManager.default.fileExists(atPath: history.path))
        #expect(metrics.storageError == nil)
        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        metrics.sampleBattery(Battery(percent: 57, charging: false))
        metrics.stop()
        #expect(try store.loadBattery(deviceID: id).lastReading?.percent == 57)
    }

    @Test("Retention prunes history older than 12 months and battery segments and lastReading older than 30 days")
    func retentionPruning() {
        let now = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00 UTC
        let oldBucket = HourBucket(
            key: HourBucketKey(year: 2025, month: 11, day: 1, hour: 10, utcOffsetSeconds: 0),
            seconds: 1800
        )
        let recentBucket = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 17, hour: 10, utcOffsetSeconds: 0),
            seconds: 1800
        )
        let keptHistory = MetricsStore.pruneHistoryBuckets([oldBucket, recentBucket], relativeTo: now)
        #expect(keptHistory == [recentBucket])

        let oldSegment = DischargeSegment(recordedAt: now.addingTimeInterval(-31 * 86_400), durationSeconds: 3600, dropPercent: 5)
        let freshSegment = DischargeSegment(recordedAt: now.addingTimeInterval(-5 * 86_400), durationSeconds: 3600, dropPercent: 5)
        let keptBattery = MetricsStore.pruneBatterySegments([oldSegment, freshSegment], retentionDays: 30, relativeTo: now)
        #expect(keptBattery == [freshSegment])

        let boundaryReading = BatteryReadingRecord(percent: 55, charging: false, recordedAt: now.addingTimeInterval(-30 * 86_400))
        let expiredReading = BatteryReadingRecord(percent: 55, charging: false, recordedAt: now.addingTimeInterval(-30 * 86_400 - 1))
        #expect(MetricsStore.pruneBatteryReading(boundaryReading, retentionDays: 30, relativeTo: now) == boundaryReading)
        #expect(MetricsStore.pruneBatteryReading(expiredReading, retentionDays: 30, relativeTo: now) == nil)
    }

    @Test("Startup enforces 12-month history and 30-day battery including lastReading on disk for offline, paused, and unselected devices while retaining corrupt and newer-schema files")
    func startupDiskRetentionAcrossAllDevices() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00 UTC
        let clock = FakeMetricsClock(now: now, monotonicSeconds: 10_000, timeZone: utc)
        let seedStore = MetricsStore(baseDirectory: dir)

        let dev1 = MetricsDeviceRecord(
            id: "dev-selected-paused",
            alias: "Headset 1",
            historyEnabled: true,
            historyPaused: true,
            batteryEnabled: true,
            batteryPaused: true,
            createdAt: now.addingTimeInterval(-400 * 86_400),
            lastSeenAt: now.addingTimeInterval(-35 * 86_400)
        )
        let dev2 = MetricsDeviceRecord(
            id: "dev-unselected-opted-out",
            alias: "Headset 2",
            historyEnabled: false,
            historyPaused: false,
            batteryEnabled: false,
            batteryPaused: false,
            createdAt: now.addingTimeInterval(-400 * 86_400),
            lastSeenAt: now.addingTimeInterval(-40 * 86_400)
        )
        let dev3 = MetricsDeviceRecord(
            id: "dev-unselected-corrupt-future",
            alias: "Headset 3",
            historyEnabled: true,
            historyPaused: false,
            batteryEnabled: true,
            batteryPaused: false,
            createdAt: now.addingTimeInterval(-100 * 86_400),
            lastSeenAt: now.addingTimeInterval(-10 * 86_400)
        )
        let dev4 = MetricsDeviceRecord(
            id: "dev-unselected-lastreading-only",
            alias: "Headset 4",
            historyEnabled: false,
            historyPaused: false,
            batteryEnabled: true,
            batteryPaused: false,
            createdAt: now.addingTimeInterval(-60 * 86_400),
            lastSeenAt: now.addingTimeInterval(-35 * 86_400)
        )
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 5, devices: [dev1, dev2, dev3, dev4]))

        let expiredBucket = HourBucket(
            key: HourBucketKey(year: 2025, month: 11, day: 10, hour: 9, utcOffsetSeconds: 0),
            seconds: 1800
        )
        let freshBucket = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 15, hour: 9, utcOffsetSeconds: 0),
            seconds: 1200
        )
        let expiredSegment = DischargeSegment(recordedAt: now.addingTimeInterval(-31 * 86_400), durationSeconds: 3600, dropPercent: 5)
        let freshSegment = DischargeSegment(recordedAt: now.addingTimeInterval(-5 * 86_400), durationSeconds: 3600, dropPercent: 5)
        let expiredReading = BatteryReadingRecord(percent: 64, charging: false, recordedAt: now.addingTimeInterval(-31 * 86_400))
        let freshReading = BatteryReadingRecord(percent: 71, charging: false, recordedAt: now.addingTimeInterval(-2 * 86_400))

        // Device 1 (selected, offline, paused): mixed history + all-expired battery including lastReading.
        try seedStore.saveHistory(HistoryStoreFile(buckets: [expiredBucket, freshBucket]), deviceID: dev1.id)
        try seedStore.saveBattery(BatteryStoreFile(segments: [expiredSegment], lastReading: expiredReading), deviceID: dev1.id)

        // Device 2 (unselected, offline, opted out): all-expired history + mixed battery with fresh lastReading.
        try seedStore.saveHistory(HistoryStoreFile(buckets: [expiredBucket]), deviceID: dev2.id)
        try seedStore.saveBattery(BatteryStoreFile(segments: [expiredSegment, freshSegment], lastReading: freshReading), deviceID: dev2.id)

        // Device 3 (unselected, offline): future schema history + corrupt battery JSON.
        let futurePayload = Data("{\"schemaVersion\":99,\"buckets\":[]}".utf8)
        let corruptPayload = Data("{corrupt battery json".utf8)
        let dev3HistoryURL = seedStore.historyURL(for: dev3.id)
        let dev3BatteryURL = seedStore.batteryURL(for: dev3.id)
        try FileManager.default.createDirectory(at: dev3HistoryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try futurePayload.write(to: dev3HistoryURL)
        try corruptPayload.write(to: dev3BatteryURL)

        // Device 4 (unselected, offline): only an expired lastReading (no segments).
        try seedStore.saveBattery(BatteryStoreFile(segments: [], lastReading: expiredReading), deviceID: dev4.id)

        // Unindexed orphaned device directory on disk with expired history and expired lastReading.
        let orphanID = "dev-unindexed-orphan"
        try seedStore.saveHistory(HistoryStoreFile(buckets: [expiredBucket]), deviceID: orphanID)
        try seedStore.saveBattery(BatteryStoreFile(segments: [], lastReading: expiredReading), deviceID: orphanID)

        // Start ListeningMetrics completely offline with no tracking or new samples.
        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: clock,
            audioBackend: FakeCoreAudioBackend(),
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }
        await metrics.waitForRetentionSweep()

        // Verify disk readback via an independent store instance.
        let readback = MetricsStore(baseDirectory: dir)

        let dev1History = try readback.loadHistory(deviceID: dev1.id)
        #expect(dev1History.buckets == [freshBucket])
        let dev1HistoryPerms = (try FileManager.default.attributesOfItem(atPath: readback.historyURL(for: dev1.id).path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(dev1HistoryPerms == 0o600)

        let dev1Battery = try readback.loadBattery(deviceID: dev1.id)
        #expect(dev1Battery.segments.isEmpty)
        #expect(dev1Battery.lastReading == nil)
        #expect(!FileManager.default.fileExists(atPath: readback.batteryURL(for: dev1.id).path))
        #expect(!metrics.hasBatteryData(for: dev1.id))
        #expect(metrics.evaluateBattery(for: dev1.id).lastPercent == nil)

        let dev2History = try readback.loadHistory(deviceID: dev2.id)
        #expect(dev2History.buckets.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: readback.historyURL(for: dev2.id).path))
        let dev2Battery = try readback.loadBattery(deviceID: dev2.id)
        #expect(dev2Battery.segments == [freshSegment])
        #expect(dev2Battery.lastReading == freshReading)

        // Device 3 corrupt & newer-schema files preserved byte-for-byte on disk.
        #expect(try Data(contentsOf: dev3HistoryURL) == futurePayload)
        #expect(try Data(contentsOf: dev3BatteryURL) == corruptPayload)
        #expect(metrics.storageError != nil)

        // Device 4 expired lastReading-only battery file removed on disk.
        let dev4Battery = try readback.loadBattery(deviceID: dev4.id)
        #expect(dev4Battery.segments.isEmpty)
        #expect(dev4Battery.lastReading == nil)
        #expect(!FileManager.default.fileExists(atPath: readback.batteryURL(for: dev4.id).path))

        // Orphaned device directory files pruned on disk.
        #expect(try readback.loadHistory(deviceID: orphanID).buckets.isEmpty)
        #expect(try readback.loadBattery(deviceID: orphanID).lastReading == nil)

        // Saved device index and opt-in/pause settings remain intact.
        let indexAfter = try readback.loadIndex()
        #expect(indexAfter.devices.count == 4)
        #expect(indexAfter.devices.first { $0.id == dev1.id }?.historyPaused == true)
        #expect(indexAfter.devices.first { $0.id == dev2.id }?.historyEnabled == false)
    }

    @Test("Periodic retention expires battery at 30 days and history at 12 months on disk over time without tracking or new samples")
    func overTimeRetentionExpirationOnDisk() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00 UTC
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let seedStore = MetricsStore(baseDirectory: dir)

        let devSelected = MetricsDeviceRecord(
            id: "dev-overtime-selected",
            alias: "Headset 1",
            historyEnabled: true,
            historyPaused: true,
            batteryEnabled: true,
            batteryPaused: true,
            createdAt: start.addingTimeInterval(-5 * 86_400),
            lastSeenAt: start.addingTimeInterval(-2 * 86_400)
        )
        let devUnselected = MetricsDeviceRecord(
            id: "dev-overtime-unselected",
            alias: "Headset 2",
            historyEnabled: false,
            historyPaused: false,
            batteryEnabled: false,
            batteryPaused: false,
            createdAt: start.addingTimeInterval(-5 * 86_400),
            lastSeenAt: start.addingTimeInterval(-2 * 86_400)
        )
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 3, devices: [devSelected, devUnselected]))

        let bucket = HourBucket(
            key: HourBucketKey(year: 2026, month: 12, day: 16, hour: 10, utcOffsetSeconds: 0),
            seconds: 2400
        )
        let segment = DischargeSegment(recordedAt: start.addingTimeInterval(-2 * 86_400), durationSeconds: 3600, dropPercent: 5)
        let reading = BatteryReadingRecord(percent: 68, charging: false, recordedAt: start.addingTimeInterval(-2 * 86_400))

        for id in [devSelected.id, devUnselected.id] {
            try seedStore.saveHistory(HistoryStoreFile(buckets: [bucket]), deviceID: id)
            try seedStore.saveBattery(BatteryStoreFile(segments: [segment], lastReading: reading), deviceID: id)
        }

        // Start ListeningMetrics offline with fast periodic retention sweep and NO tracking/samples.
        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: clock,
            audioBackend: FakeCoreAudioBackend(),
            saveDebounceDelay: .zero,
            retentionSweepInterval: .milliseconds(30)
        )
        defer { metrics.stop() }
        await metrics.waitForRetentionSweep()

        // Each readback uses a fresh independent store instance so it observes external disk deletions
        // cleanly without reusing an earlier trusted digest from before `metrics` pruned the files.
        func freshReadback() -> MetricsStore { MetricsStore(baseDirectory: dir) }

        // Nothing expired yet at t = 0.
        #expect(try freshReadback().loadBattery(deviceID: devSelected.id).lastReading == reading)
        #expect(try freshReadback().loadBattery(deviceID: devUnselected.id).lastReading == reading)
        #expect(try freshReadback().loadHistory(deviceID: devSelected.id).buckets == [bucket])
        #expect(try freshReadback().loadHistory(deviceID: devUnselected.id).buckets == [bucket])

        // Advance clock 29 days (data is now 31 days old -> past 30-day battery retention, still within 12-month history).
        clock.advanceBoth(seconds: 29 * 86_400)

        let b1URL = freshReadback().batteryURL(for: devSelected.id)
        let b2URL = freshReadback().batteryURL(for: devUnselected.id)
        let batteryDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < batteryDeadline {
            if !FileManager.default.fileExists(atPath: b1URL.path) &&
               !FileManager.default.fileExists(atPath: b2URL.path) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        await metrics.waitForRetentionSweep()

        for id in [devSelected.id, devUnselected.id] {
            let rb = freshReadback()
            let battery = try rb.loadBattery(deviceID: id)
            #expect(battery.segments.isEmpty)
            #expect(battery.lastReading == nil)
            #expect(!FileManager.default.fileExists(atPath: rb.batteryURL(for: id).path))
            #expect(!metrics.hasBatteryData(for: id))
            #expect(metrics.evaluateBattery(for: id).lastPercent == nil)
            // History is only 31 days old, so it must still be preserved on disk.
            #expect(try rb.loadHistory(deviceID: id).buckets == [bucket])
        }

        // Advance clock another 340 days (total ~371 days -> past 12-month history retention).
        clock.advanceBoth(seconds: 340 * 86_400)

        let h1URL = freshReadback().historyURL(for: devSelected.id)
        let h2URL = freshReadback().historyURL(for: devUnselected.id)
        let historyDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < historyDeadline {
            if !FileManager.default.fileExists(atPath: h1URL.path) &&
               !FileManager.default.fileExists(atPath: h2URL.path) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        await metrics.waitForRetentionSweep()

        for id in [devSelected.id, devUnselected.id] {
            let rb = freshReadback()
            let history = try rb.loadHistory(deviceID: id)
            #expect(history.buckets.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: rb.historyURL(for: id).path))
            #expect(!metrics.hasHistoryData(for: id))
        }
    }

    @Test("Retention sweep cancels stale pending debounced saves and never resurrects expired data on disk")
    func retentionPreventsStalePendingSaveResurrection() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00 UTC
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let backend = FakeCoreAudioBackend()
        let store = MetricsStore(baseDirectory: dir)

        let metrics = ListeningMetrics(
            store: store,
            clock: clock,
            audioBackend: backend,
            saveDebounceDelay: .milliseconds(160),
            retentionSweepInterval: .seconds(3600)
        )
        await metrics.waitForRetentionSweep()

        metrics.connect(address: "AA:BB:CC:DD:EE:99")
        let deviceID = try #require(metrics.devices.first?.id)
        metrics.setHistoryEnabled(true, for: deviceID)
        metrics.setBatteryEnabled(true, for: deviceID)

        // Create both pending history and pending battery debounced saves.
        backend.devices = [
            CoreAudioDeviceInfo(id: 99, uid: "AA-BB-CC-DD-EE-99:output", transportType: 0x626C7565, outputStreamCount: 1, isRunningSomewhere: true)
        ]
        backend.processes = [
            CoreAudioProcessOutputInfo(id: 990, isRunningOutput: true, outputDeviceIDs: [99])
        ]
        backend.trigger(selector: 0x64657623)
        await settleMainActor()
        clock.advanceBoth(seconds: 600)
        _ = metrics.checkpointActiveHistory()
        metrics.sampleBattery(Battery(percent: 78, charging: false))

        // Both debounced saves are pending before their 160ms delay fires.
        #expect(metrics.pendingSaveCount == 2)

        // Advance clock past both 30-day battery and 12-month history retention before debounce fires.
        backend.devices = []
        backend.trigger(selector: 0x64657623)
        await settleMainActor()
        clock.advanceBoth(seconds: 395 * 86_400)

        await metrics.enforceRetentionNow()
        #expect(metrics.pendingSaveCount == 0)

        // Wait longer than the original debounce delay to prove stale pending saves cannot fire or resurrect data.
        try await Task.sleep(for: .milliseconds(220))
        await settleMainActor()
        metrics.stop()

        let readback = MetricsStore(baseDirectory: dir)
        let history = try readback.loadHistory(deviceID: deviceID)
        let battery = try readback.loadBattery(deviceID: deviceID)
        #expect(history.buckets.isEmpty)
        #expect(battery.segments.isEmpty)
        #expect(battery.lastReading == nil)
        #expect(!FileManager.default.fileExists(atPath: readback.historyURL(for: deviceID).path))
        #expect(!FileManager.default.fileExists(atPath: readback.batteryURL(for: deviceID).path))
    }

    @Test("Switching between distinct non-MAC device identifiers registers separate devices")
    func distinctNonMACAddressesAreNotCollapsed() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: FakeMetricsClock(),
            audioBackend: FakeCoreAudioBackend(),
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }

        metrics.connect(address: "headset-alpha")
        let firstID = try #require(metrics.connectedDeviceID)
        metrics.connect(address: "headset-beta")
        let secondID = try #require(metrics.connectedDeviceID)

        #expect(firstID != secondID)
        #expect(metrics.devices.count == 2)
    }

    @Test("Only Battery settings follows the connected headset when History selected another device")
    func batterySettingsRoute() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let metrics = ListeningMetrics(store: MetricsStore(baseDirectory: dir),
                                       clock: FakeMetricsClock(), audioBackend: FakeCoreAudioBackend())
        defer { metrics.stop() }
        metrics.connect(address: "saved-headset")
        let saved = try #require(metrics.connectedDeviceID)
        metrics.setHistoryEnabled(true, for: saved)
        metrics.setBatteryEnabled(true, for: saved)
        metrics.connect(address: "connected-headset")
        let connected = try #require(metrics.connectedDeviceID)
        try #require(saved != connected)
        metrics.selectedDeviceID = saved
        let original = metrics.devices
        var tab = ManageTab.data
        tab.open(nil, metrics: metrics)
        #expect(tab == .data)
        #expect(metrics.activeDevice?.id == saved)
        tab.open(.scenes, metrics: metrics)
        #expect(tab == .scenes)
        #expect(metrics.activeDevice?.id == saved)
        tab.open(.data, metrics: metrics)
        #expect(tab == .data)
        #expect(metrics.activeDevice?.id == connected)
        #expect(metrics.devices == original)
        metrics.setBatteryEnabled(true, for: try #require(metrics.activeDevice?.id))
        #expect(metrics.devices.first { $0.id == connected }?.batteryEnabled == true)
        #expect(metrics.devices.first { $0.id == saved } == original.first { $0.id == saved })
    }

    @Test("Switching directly between two headsets keeps history, battery, and opt-ins isolated per device")
    func directDeviceSwitchIsolation() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        let backend = FakeCoreAudioBackend()
        let store = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(
            store: store,
            clock: clock,
            audioBackend: backend,
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }

        // Connect Headset 1 and record 10 minutes + battery sample.
        metrics.connect(address: "AA:AA:AA:AA:AA:01")
        let dev1 = try #require(metrics.devices.first { $0.alias == "Headset 1" })
        metrics.setHistoryEnabled(true, for: dev1.id)
        metrics.setBatteryEnabled(true, for: dev1.id)

        backend.devices = [
            CoreAudioDeviceInfo(id: 1, uid: "AA-AA-AA-AA-AA-01:output", transportType: 0x626C7565, outputStreamCount: 1, isRunningSomewhere: true)
        ]
        backend.processes = [
            CoreAudioProcessOutputInfo(id: 10, isRunningOutput: true, outputDeviceIDs: [1])
        ]
        backend.trigger(selector: 0x64657623)
        await settleMainActor()
        clock.advanceBoth(seconds: 600)
        metrics.sampleBattery(Battery(percent: 82, charging: false))

        // Switch directly to Headset 2 without passing nil first.
        metrics.connect(address: "BB:BB:BB:BB:BB:02")
        await settleMainActor()

        let dev2 = try #require(metrics.devices.first { $0.alias == "Headset 2" })
        #expect(dev1.id != dev2.id)
        // Headset 2 starts opted out with zero history/battery data and 0 CoreAudio listeners.
        #expect(!dev2.historyEnabled)
        #expect(!dev2.batteryEnabled)
        #expect(!metrics.hasHistoryData(for: dev2.id))
        #expect(!metrics.hasBatteryData(for: dev2.id))
        #expect(backend.activeListenerCount == 0)
        // Headset 1's 10m history was flushed cleanly before switching.
        let dev1Summary = metrics.historySummary(for: .day, deviceID: dev1.id)
        #expect(abs(dev1Summary.totalSeconds - 600) < 0.01)
        #expect(metrics.hasBatteryData(for: dev1.id))
    }
}
