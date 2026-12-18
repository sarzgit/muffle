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

    @Test("Sample mode isolates fixtures in memory and supports reset")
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

    @Test("Retention prunes history older than 12 months and battery segments older than 30 days")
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
