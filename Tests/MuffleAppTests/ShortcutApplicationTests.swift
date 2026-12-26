import Foundation
import Testing
@testable import MuffleApp

/// Exercise Security.framework against real signed bundles. Never call NSWorkspace.
@MainActor struct ShortcutApplicationTests {
    // System-volume apps can lose their valid resource seal when copied off that volume.
    private nonisolated static let fileMerge = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Applications/FileMerge.app")
    private nonisolated static let hasFileMerge = FileManager.default.fileExists(atPath: fileMerge.path)
    private let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
    private let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")

    private func withFixture(_ body: @MainActor (URL, UserDefaults) async throws -> Void) async throws {
        let manager = FileManager.default
        let id = UUID().uuidString
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(id)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        let app = directory.appendingPathComponent("Example.app")
        let defaults = try #require(UserDefaults(suiteName: id))
        defer {
            try? manager.removeItem(at: directory)
            defaults.removePersistentDomain(forName: id)
        }
        try await body(app, defaults)
    }

    @Test(.enabled(if: Self.hasFileMerge, "Needs a copyable, signed Xcode app"))
    func signedReplacementAtSamePathAndSavedIdentity() async throws {
        try await withFixture { url, defaults in
            try FileManager.default.copyItem(at: Self.fileMerge, to: url)
            let selected = try await SceneApplication.select(url)
            let saved = try JSONDecoder().decode(SceneApplication.self, from: JSONEncoder().encode(selected))
            #expect(saved == selected && saved.name == "Example")
            try FileManager.default.removeItem(at: url)
            try FileManager.default.copyItem(at: Self.fileMerge, to: url)
            var opened: [URL] = []
            try await saved.launch(defaults: defaults) { opened.append($0) }
            #expect(opened.map(\.path) == [url.path])
        }
    }

    @Test(.enabled(if: Self.hasFileMerge, "Needs a copyable, signed Xcode app"))
    func changedIdentityOrTamperingRequiresNewSelection() async throws {
        try await withFixture { url, defaults in
            try FileManager.default.copyItem(at: Self.fileMerge, to: url)
            let manager = FileManager.default
            let selected = try await SceneApplication.select(url)
            try manager.removeItem(at: url)
            try manager.copyItem(at: textEdit, to: url)
            try await expectRejected(selected, defaults)
            try manager.removeItem(at: url)
            try manager.copyItem(at: Self.fileMerge, to: url)
            try await expectRejected(selected, defaults)
            let reselected = try await SceneApplication.select(url)
            try Data("altered".utf8).write(to: url.appendingPathComponent("Contents/Info.plist"))
            try await expectRejected(reselected, defaults)
        }
    }

    @Test(.enabled(if: Self.hasFileMerge, "Needs a copyable, signed Xcode app"))
    func symlinkSwapAndUnsignedBundle() async throws {
        try await withFixture { url, defaults in
            try FileManager.default.copyItem(at: Self.fileMerge, to: url)
            let manager = FileManager.default
            let selected = try await SceneApplication.select(url)
            let moved = url.deletingLastPathComponent().appendingPathComponent("Moved.app")
            try manager.moveItem(at: url, to: moved)
            try manager.createSymbolicLink(at: url, withDestinationURL: moved)
            try await expectRejected(selected, defaults)
            await #expect(throws: (any Error).self) { try await SceneApplication.select(url) }
            try manager.removeItem(at: url)
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
            await #expect(throws: (any Error).self) { try await SceneApplication.select(url) }
        }
    }

    @Test func editorWaitsForReplacementAndRefusesFailedChoice() async throws {
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            try #require(condition())
        }
        let original = try await SceneApplication.select(calculator)
        var selection = original
        let status = AppValidation()
        status.check({ throw SceneApplication.Failure.invalid }, accept: { selection = $0 })
        #expect(!status.canSave && status.checking)
        try await waitFor { !status.checking }
        #expect(!status.canSave && status.message != nil)
        #expect(selection == original)
        let replacement = try await SceneApplication.select(textEdit)
        status.check({ replacement }, accept: { selection = $0 })
        #expect(!status.canSave)
        try await waitFor { !status.checking }
        #expect(status.canSave && selection == replacement)
        var finished = false
        status.check({ finished = true; return original }, accept: { selection = $0 })
        status.reset()
        try await waitFor { finished }
        #expect(selection == replacement)
    }

    @Test func savedTeamBundleAndRequirementAreAllEnforced() async throws {
        try await withFixture { _, defaults in
            let selected = try await SceneApplication.select(calculator)
            try await selected.launch(defaults: defaults) { url in
                #expect(url.path == calculator.path)
            }
            let alternate = try await SceneApplication.select(textEdit)
            let original = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(selected)) as? [String: Any])
            let other = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(alternate)) as? [String: Any])
            for field in ["team", "identifier", "requirement"] {
                var modified = original
                modified["selectionID"] = UUID().uuidString
                modified[field] = field == "team" ? "DIFFERENT" : other[field]
                let data = try JSONSerialization.data(withJSONObject: modified)
                try await expectRejected(JSONDecoder().decode(SceneApplication.self, from: data), defaults)
            }
        }
    }

    @Test func failedOpenIsSeparateAndRequiresReselection() async throws {
        try await withFixture { _, defaults in
            let app = try await SceneApplication.select(calculator)
            var attempts = 0
            do {
                try await app.launch(defaults: defaults) { _ in
                    attempts += 1
                    throw CocoaError(.fileNoSuchFile)
                }
                Issue.record("Missing launch failure")
            } catch SceneApplication.Failure.launch {}
            #expect(attempts == 1)
            try await expectRejected(app, defaults)
        }
    }

    private func expectRejected(_ app: SceneApplication, _ defaults: UserDefaults) async throws {
        do {
            try await app.launch(defaults: defaults) { _ in Issue.record("Opened a rejected application") }
            Issue.record("Expected a verification error")
        } catch SceneApplication.Failure.changed {}
    }
}
