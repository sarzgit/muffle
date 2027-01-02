import CoreAudio
import Foundation
import Observation
import Testing
import MuffleWire
@testable import MuffleApp

@Suite("Muffle 0.4.1 Performance Improvements") @MainActor
struct Performance041Tests {
    // MARK: - 3D Direct Metal sRGB & Fallback

    @Test("Direct Metal sRGB matches snapshot baseline across models, themes, and poses")
    func directMetalParityAcrossModelsAndThemes() {
        let renderer = OffscreenHeadphoneRenderer()
        renderer.reduceMotionProvider = { false }
        let width = 132
        let height = 92
        let needed = width * height * 4
        var direct = [UInt8](repeating: 0xAA, count: needed)
        var baseline = [UInt8](repeating: 0x55, count: needed)

        for model in SonyHardwareModel.allCases {
            for bloodMoon in [false, true] {
                renderer.configure(hardware: model, noiseMode: .cancel, bloodMoon: bloodMoon)
                let okDirect = renderer.renderStraightRGBA(
                    dt: 0.05, width: width, height: height, into: &direct, byteCount: needed
                )
                #expect(okDirect)
                #expect(renderer.lastRenderUsedDirectMetalForTesting)

                let okBase = renderer.renderSnapshotBaselineForTesting(
                    width: width, height: height, into: &baseline, byteCount: needed
                )
                #expect(okBase)
                #expect(direct == baseline)
            }
        }
        #expect(renderer.directSurfaceCreationCountForTesting == 1)
    }

    @Test("Direct Metal surface reuses on same dimensions, recreates on resize, and falls back cleanly on creation or draw failure")
    func directMetalLifecycleAndFallbacks() {
        let renderer = OffscreenHeadphoneRenderer()
        renderer.reduceMotionProvider = { false }
        renderer.configure(hardware: .wh1000xm6, noiseMode: .ambient, bloodMoon: false)

        let w1 = 132, h1 = 92, n1 = w1 * h1 * 4
        var buf1 = [UInt8](repeating: 0, count: n1)
        var base1 = [UInt8](repeating: 0, count: n1)

        // Creation failure falls back cleanly to snapshot without creating a surface.
        renderer.forceDirectCreationFailureForTesting = true
        #expect(renderer.renderStraightRGBA(dt: 0.0, width: w1, height: h1, into: &buf1, byteCount: n1))
        #expect(!renderer.lastRenderUsedDirectMetalForTesting)
        #expect(renderer.directSurfaceCreationCountForTesting == 0)
        renderer.forceDirectCreationFailureForTesting = false

        // First direct render creates once; second at same size reuses.
        #expect(renderer.renderStraightRGBA(dt: 0.05, width: w1, height: h1, into: &buf1, byteCount: n1))
        #expect(renderer.lastRenderUsedDirectMetalForTesting)
        #expect(renderer.directSurfaceCreationCountForTesting == 1)

        #expect(renderer.renderStraightRGBA(dt: 0.05, width: w1, height: h1, into: &buf1, byteCount: n1))
        #expect(renderer.lastRenderUsedDirectMetalForTesting)
        #expect(renderer.directSurfaceCreationCountForTesting == 1)

        // Simulated draw failure resets directSurface and falls back in the same call without double-advancing pose.
        let poseBeforeFailure = renderer.currentOrientationForTesting
        renderer.forceDirectDrawFailureForTesting = true
        #expect(renderer.renderStraightRGBA(dt: 0.05, width: w1, height: h1, into: &buf1, byteCount: n1))
        #expect(!renderer.lastRenderUsedDirectMetalForTesting)
        let poseAfterFailure = renderer.currentOrientationForTesting
        #expect(poseAfterFailure != poseBeforeFailure)
        #expect(renderer.renderSnapshotBaselineForTesting(width: w1, height: h1, into: &base1, byteCount: n1))
        #expect(buf1 == base1)
        renderer.forceDirectDrawFailureForTesting = false

        // Next render recreates the dropped surface.
        #expect(renderer.renderStraightRGBA(dt: 0.05, width: w1, height: h1, into: &buf1, byteCount: n1))
        #expect(renderer.lastRenderUsedDirectMetalForTesting)
        #expect(renderer.directSurfaceCreationCountForTesting == 2)

        // Dimension change drops and recreates the surface cleanly.
        let w2 = 88, h2 = 64, n2 = w2 * h2 * 4
        var buf2 = [UInt8](repeating: 0, count: n2)
        var base2 = [UInt8](repeating: 0, count: n2)
        #expect(renderer.renderStraightRGBA(dt: 0.0, width: w2, height: h2, into: &buf2, byteCount: n2))
        #expect(renderer.lastRenderUsedDirectMetalForTesting)
        #expect(renderer.directSurfaceCreationCountForTesting == 3)
        #expect(renderer.renderSnapshotBaselineForTesting(width: w2, height: h2, into: &base2, byteCount: n2))
        #expect(buf2 == base2)
    }

    // MARK: - SceneLibrary O(1) Lookup, Observation & Cached Draft Validator

    @Test("SceneLibrary indexes stay consistent across starters, saves, corruption, and @Observable tracking")
    func sceneLibraryIndexesAndObservation() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "scenes.json")

        let library = SceneLibrary(file: file)
        for starter in ListeningScene.starters {
            #expect(library.scene(forID: starter.id) == starter)
            #expect(library.scene(forShortcutID: starter.shortcutID) == starter)
        }
        #expect(library.scene(forID: UUID()) == nil)
        #expect(library.scene(forShortcutID: "scene.missing") == nil)

        // Verify @Observable tracking still triggers when reading through scene(forID:) and draftValidator(excluding:).
        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.withLock { value = true } }
            var fired: Bool { lock.withLock { value } }
        }
        let idTrackingFired = AtomicFlag()
        let validatorTrackingFired = AtomicFlag()
        let watchedID = ListeningScene.starters[0].id
        withObservationTracking {
            _ = library.scene(forID: watchedID)
        } onChange: {
            idTrackingFired.mark()
        }
        withObservationTracking {
            _ = library.draftValidator(excluding: watchedID)
        } onChange: {
            validatorTrackingFired.mark()
        }

        var updated = library.scenes
        updated[0].name = "Deep Work"
        #expect(library.save(updated))
        #expect(idTrackingFired.fired)
        #expect(validatorTrackingFired.fired)
        #expect(library.scene(forID: watchedID)?.name == "Deep Work")
        #expect(library.scene(forShortcutID: updated[0].shortcutID)?.name == "Deep Work")

        // Corrupt file resets scenes to empty and clears starter entries from both indexes.
        try Data([0xFF, 0x00]).write(to: file)
        let broken = SceneLibrary(file: file)
        #expect(broken.scenes.isEmpty)
        for starter in ListeningScene.starters {
            #expect(broken.scene(forID: starter.id) == nil)
            #expect(broken.scene(forShortcutID: starter.shortcutID) == nil)
        }
    }

    @Test("SceneDraftValidator matches SceneLibrary.valid across Unicode, pins, invalid libraries, traps, and cache invalidation")
    func sceneDraftValidatorParityAndTraps() {
        let cafeNFC = ListeningScene(name: "Caf\u{00E9}", glyph: .music, pinned: true, mode: .noiseCancelling)
        let emoji = ListeningScene(name: "\u{1F3A7} Focus", glyph: .focus, pinned: true, dsee: true)
        let thirdPin = ListeningScene(name: "Night", glyph: .night, pinned: true, preset: 0x30)
        let unpinned = ListeningScene(name: "Walk", glyph: .walking, pinned: false, mode: .ambient)

        let base = [cafeNFC, emoji, thirdPin, unpinned]
        let editingID = unpinned.id
        let others = base.filter { $0.id != editingID }
        let validator = SceneDraftValidator(scenes: base, excluding: editingID)

        let drafts: [ListeningScene] = [
            ListeningScene(id: editingID, name: "Cafe\u{0301}", glyph: .coding, mode: .off), // NFD conflict with NFC
            ListeningScene(id: editingID, name: "  CAF\u{00C9}  ", glyph: .coding, mode: .off), // case + whitespace
            ListeningScene(id: editingID, name: "\u{1F3A7} focus", glyph: .coding, mode: .off), // emoji case conflict
            ListeningScene(id: editingID, name: "Fresh", glyph: .coding, pinned: true, mode: .off), // 4th pin rejected
            ListeningScene(id: editingID, name: "Fresh", glyph: .coding, pinned: false, mode: .off), // valid
            ListeningScene(id: editingID, name: String(repeating: "a", count: 48), glyph: .coding, dsee: false), // exact 48
            ListeningScene(id: editingID, name: String(repeating: "a", count: 49), glyph: .coding, dsee: false), // >48
            ListeningScene(id: editingID, name: "Line1\nLine2", glyph: .coding, dsee: false), // newline
            ListeningScene(id: editingID, name: "   ", glyph: .coding, dsee: false), // blank
            ListeningScene(id: editingID, name: "NoSetting", glyph: .coding), // no action
            ListeningScene(id: cafeNFC.id, name: "Distinct Name", glyph: .coding, mode: .off), // duplicate ID
        ]
        for draft in drafts {
            #expect(validator.validate(draft) == SceneLibrary.valid(others + [draft]))
        }

        // Invalid existing library makes othersValid false, matching SceneLibrary.valid(others + [draft]).
        let invalidOther = ListeningScene(name: "Bad", glyph: .focus) // missing setting
        let brokenValidator = SceneDraftValidator(scenes: [invalidOther], excluding: UUID())
        let goodDraft = ListeningScene(name: "Good", glyph: .coding, mode: .off)
        #expect(!brokenValidator.validate(goodDraft))
        #expect(!SceneLibrary.valid([invalidOther, goodDraft]))

        // Blood trap fails closed in SceneDraftValidator.
        BloodScenesBridge.validateSceneHook = { throw NSError(domain: "test", code: 1) }
        defer { BloodScenesBridge.validateSceneHook = nil }
        #expect(!validator.validate(ListeningScene(id: editingID, name: "Safe", glyph: .coding, mode: .off)))
    }

    @Test("SceneLibrary.draftValidator invalidates cache after save")
    func sceneLibraryDraftValidatorCacheInvalidation() {
        let library = SceneLibrary(file: nil)
        let newID = UUID()
        let draft = ListeningScene(id: newID, name: "Studio", glyph: .music, mode: .noiseCancelling)
        #expect(library.draftValidator(excluding: newID).validate(draft))

        var next = library.scenes
        next.append(ListeningScene(name: "Studio", glyph: .coding, mode: .off))
        #expect(library.save(next))
        #expect(!library.draftValidator(excluding: newID).validate(draft))
    }

    // MARK: - CoreAudio Last-Confirming-Client-First Probe

    @Test("CoreAudioRouteEvaluator.confirmsOutput(for:) requires active matched device IO")
    func coreAudioSingleProcessRouteGuard() {
        let idleHeadset = CoreAudioDeviceInfo(
            id: 42, uid: "AA-BB-CC-DD-EE-FF:output",
            transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 1, isRunningSomewhere: false
        )
        let route = CoreAudioRouteEvaluator(normalizedBluetoothAddress: "aabbccddeeff", devices: [idleHeadset])
        let proc = CoreAudioProcessOutputInfo(id: 100, isRunningOutput: true, outputDeviceIDs: [42])
        #expect(!route.confirmsOutput(for: proc))
    }

    @Test("CoreAudioOutputMonitor probes cached confirming process first, avoids duplicate probe on miss, and clears stale cache")
    func coreAudioLastConfirmingClientFirst() async {
        let backend = FakeCoreAudioBackend()
        let monitor = CoreAudioOutputMonitor(backend: backend)
        defer { monitor.stop() }

        let headsetActive = CoreAudioDeviceInfo(
            id: 42, uid: "AA-BB-CC-DD-EE-FF:output",
            transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 1, isRunningSomewhere: true
        )
        let builtIn = CoreAudioDeviceInfo(
            id: 99, uid: "BuiltInSpeakerDevice",
            transportType: kAudioDeviceTransportTypeBuiltIn,
            outputStreamCount: 1, isRunningSomewhere: true
        )
        backend.devices = [headsetActive, builtIn]

        // 16 processes; only the last one (115) confirms output.
        var procs = (100..<115).map {
            CoreAudioProcessOutputInfo(id: AudioObjectID($0), isRunningOutput: false, outputDeviceIDs: [])
        }
        procs.append(CoreAudioProcessOutputInfo(id: 115, isRunningOutput: true, outputDeviceIDs: [42]))
        backend.processes = procs

        monitor.start(rawBluetoothAddress: "AA:BB:CC:DD:EE:FF")
        await settleMainActor()
        #expect(monitor.isOutputActive)

        // Steady hit: revalidation queries ONLY cached process 115.
        backend.resetProcessInfoQueries()
        monitor.revalidate()
        await settleMainActor()
        #expect(monitor.isOutputActive)
        #expect(backend.processInfoQueries == [115])

        // Fallback miss: 115 switches to ambiguous mixed route [42, 99], 103 starts confirming.
        // 115 is probed once (miss), then 100..103 are scanned without re-probing 115.
        procs[15] = CoreAudioProcessOutputInfo(id: 115, isRunningOutput: true, outputDeviceIDs: [42, 99])
        procs[3] = CoreAudioProcessOutputInfo(id: 103, isRunningOutput: true, outputDeviceIDs: [42])
        backend.processes = procs
        backend.resetProcessInfoQueries()
        monitor.revalidate()
        await settleMainActor()
        #expect(monitor.isOutputActive)
        #expect(backend.processInfoQueries == [115, 100, 101, 102, 103])

        // Next steady hit queries ONLY cached 103.
        backend.resetProcessInfoQueries()
        monitor.revalidate()
        await settleMainActor()
        #expect(monitor.isOutputActive)
        #expect(backend.processInfoQueries == [103])

        // Non-confirming pass while 103 remains in process list clears cache cleanly.
        procs[3] = CoreAudioProcessOutputInfo(id: 103, isRunningOutput: false, outputDeviceIDs: [])
        backend.processes = procs
        backend.resetProcessInfoQueries()
        monitor.revalidate()
        await settleMainActor()
        #expect(!monitor.isOutputActive)
        #expect(backend.processInfoQueries.first == 103)
        #expect(backend.processInfoQueries.count == 16)
        #expect(Set(backend.processInfoQueries).count == 16)

        // Subsequent non-confirming pass starts from process 100 (cache was cleared, not stuck on 103).
        backend.resetProcessInfoQueries()
        monitor.revalidate()
        await settleMainActor()
        #expect(!monitor.isOutputActive)
        #expect(backend.processInfoQueries.first == 100)
        #expect(backend.processInfoQueries.count == 16)
    }
}
