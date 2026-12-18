import Foundation
import MuffleWire
import Observation

struct ListeningScene: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var glyph: SceneGlyph
    var pinned = false
    var mode: NoiseMode?
    var level = 12
    var voice = false
    var preset: UInt8?
    var dsee: Bool?
    var application: SceneApplication?

    var shortcutID: String { "scene." + id.uuidString }
    var valid: Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.count <= 48 && !title.contains(where: \.isNewline)
            && (mode != nil || preset != nil || dsee != nil)
            && NoiseControl.levels.contains(level)
            && (preset.map { DeviceProfile.wh1000xm6.presets.contains($0) } ?? true)
    }

    func target(current: NoiseControl?) -> NoiseControl? {
        guard let mode else { return nil }
        return NoiseControl(mode: mode, focusOnVoice: mode == .ambient && voice,
                            ambientLevel: mode == .ambient ? level : current?.ambientLevel ?? level)
    }

    func matches(_ state: HeadsetState) -> Bool {
        if let mode {
            guard let noise = state.noise, noise.mode == mode else { return false }
            if mode == .ambient && (noise.ambientLevel != level || noise.focusOnVoice != voice) { return false }
        }
        if let preset, state.equalizer?.preset != preset { return false }
        if let dsee, state.dsee != dsee { return false }
        return valid
    }

    static let starters = [
        ListeningScene(id: UUID(uuidString: "495B2D61-BACC-4006-8630-D865AF933970")!,
                       name: "Coding", glyph: .coding, pinned: true, mode: .noiseCancelling, preset: 0x31),
        ListeningScene(id: UUID(uuidString: "40207150-72B8-423D-A354-0F4D69C6B36C")!,
                       name: "Music", glyph: .music, pinned: true, mode: .noiseCancelling, preset: 0x30),
        ListeningScene(id: UUID(uuidString: "619D414F-6BBA-4E48-AA03-BD53DF4D5442")!,
                       name: "Walking", glyph: .walking, pinned: true, mode: .ambient, voice: true, preset: 0)
    ]
}

@MainActor @Observable
final class SceneLibrary {
    private(set) var scenes: [ListeningScene]
    private(set) var storageError: String?
    private let file: URL?
    private var unreadable = false

    static var location: URL {
        URL.applicationSupportDirectory.appending(path: "Muffle/Scenes-v1.json")
    }

    init(file: URL? = SceneLibrary.location) {
        self.file = file
        scenes = ListeningScene.starters
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let values = try JSONDecoder().decode([ListeningScene].self, from: Data(contentsOf: file))
            guard Self.valid(values) else { throw CocoaError(.fileReadCorruptFile) }
            scenes = values
        } catch {
            unreadable = true
            scenes = []
            storageError = "Can’t read saved Scenes. The original file has been preserved."
        }
    }

    static func valid(_ values: [ListeningScene]) -> Bool {
        values.allSatisfy(\.valid) && Set(values.map(\.id)).count == values.count
            && values.filter(\.pinned).count <= 3
            && Set(values.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }).count == values.count
    }

    @discardableResult
    func save(_ values: [ListeningScene]) -> Bool {
        guard !unreadable else { return false }
        guard Self.valid(values) else {
            storageError = "Choose a unique name, at least one setting and up to three pins."
            return false
        }
        do {
            if let file {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(values).write(to: file, options: .atomic)
            }
            scenes = values
            storageError = nil
            return true
        } catch {
            storageError = "Couldn’t save Scenes. Check available disk space and try again."
            return false
        }
    }
}
