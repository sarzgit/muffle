import Foundation
import Testing
import MuffleWire
@testable import MuffleApp

@Suite("Saved Scenes") @MainActor
struct SceneLibraryTests {
    @Test func partialSettings() {
        let scene = ListeningScene(name: "Bass", glyph: .music, preset: 0x30)
        var state = HeadsetState()
        #expect(!scene.matches(state))
        state.equalizer = EqualizerSetting(preset: 0x30, bands: [])
        #expect(scene.matches(state))
        state.noise = NoiseControl(mode: .noiseCancelling)
        #expect(scene.matches(state))
        #expect(!ListeningScene.starters[0].matches(state))
        #expect(ListeningScene.starters[1].matches(state))
        state.equalizer?.preset = 0x31
        #expect(!scene.matches(state))
        var coding = ListeningScene.starters[0]
        coding.dsee = false
        #expect(!coding.matches(state))
        state.dsee = false
        #expect(coding.matches(state))
    }

    @Test func targets() {
        let original = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 7)
        #expect(ListeningScene.starters[0].target(current: original)?.ambientLevel == 7)
        #expect(ListeningScene.starters[2].target(current: original) ==
                NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 12))
        #expect(!ListeningScene(name: "No action", glyph: .focus).valid)
        #expect(!ListeningScene(name: "Invalid", glyph: .coding, preset: 0xff).valid)
    }

    @Test func roundTripAndPreserveCorruption() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "scenes.json")
        let library = SceneLibrary(file: file)
        let starters = library.scenes
        let duplicate = ListeningScene(id: starters[0].id, name: "Different name", glyph: .music, dsee: true)
        #expect(!library.save(starters + [duplicate]))
        #expect(!library.save(starters + [ListeningScene(name: "Fourth", glyph: .night, pinned: true, dsee: false)]))
        #expect(!library.save(starters + [ListeningScene(name: " coding ", glyph: .gaming, dsee: true)]))
        let edited = Array(starters.reversed())
        #expect(library.save(edited))
        #expect(SceneLibrary(file: file).scenes == edited)
        #expect(library.save([]))
        #expect(SceneLibrary(file: file).scenes.isEmpty)
        try Data([1, 2]).write(to: file)
        let broken = SceneLibrary(file: file)
        #expect(broken.storageError != nil)
        #expect(!broken.save(starters))
        #expect(try Data(contentsOf: file) == Data([1, 2]))
    }
}
