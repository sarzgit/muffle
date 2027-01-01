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
        BloodScenesBridge.validateScene(self)
    }

    func target(current: NoiseControl?) -> NoiseControl? {
        BloodScenesBridge.planTarget(self, current: current)
    }

    func matches(_ state: HeadsetState) -> Bool {
        BloodScenesBridge.matches(self, state: state)
    }

    func diff(against state: HeadsetState) -> (noise: NoiseControl?, preset: UInt8?, dsee: Bool?) {
        BloodScenesBridge.planDiff(self, state: state)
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

    var pinnedScenes: [ListeningScene] {
        BloodScenesBridge.pinnedIndices(for: scenes).map { scenes[$0] }
    }

    func canPin(excluding id: UUID? = nil) -> Bool {
        BloodScenesBridge.canPin(in: scenes, excludingID: id)
    }

    func reordered(from index: Int, by delta: Int) -> [ListeningScene]? {
        guard let target = BloodScenesBridge.planReorder(count: scenes.count, index: index, delta: delta) else {
            return nil
        }
        var result = scenes
        result.swapAt(index, target)
        return result
    }

    /// Plans create vs update through Blood's stateless CRUD planner (`muffle_scenes_plan_upsert`, A-S3-33).
    func upserting(_ scene: ListeningScene) -> [ListeningScene]? {
        guard let plan = BloodScenesBridge.planUpsert(in: scenes, targetID: scene.id) else { return nil }
        var result = scenes
        switch plan {
        case .create:
            result.append(scene)
        case .update(let index):
            result[index] = scene
        }
        return result
    }

    /// Plans deletion through Blood's stateless CRUD planner (`muffle_scenes_plan_delete`, A-S3-33).
    func deleting(id: UUID) -> [ListeningScene]? {
        guard let index = BloodScenesBridge.planDelete(in: scenes, targetID: id) else { return nil }
        var result = scenes
        result.remove(at: index)
        return result
    }

    static func valid(_ values: [ListeningScene]) -> Bool {
        BloodScenesBridge.validateLibrary(values)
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
