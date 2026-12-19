import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class AppValidation {
    private var pending: UUID?
    private(set) var message: String?
    var checking: Bool { pending != nil }
    var canSave: Bool { !checking && message == nil }

    func check(_ validate: @escaping @MainActor () async throws -> SceneApplication,
               accept: @escaping @MainActor (SceneApplication) -> Void) {
        let id = UUID()
        pending = id
        message = nil
        Task {
            do {
                let app = try await validate()
                guard pending == id else { return }
                accept(app)
            } catch {
                guard pending == id else { return }
                message = "Couldn’t verify this app. Choose again or remove the action."
            }
            pending = nil
        }
    }

    func reset() {
        pending = nil
        message = nil
    }
}

struct SceneAppPicker: View {
    @Binding var selection: SceneApplication?
    @State private var choosing = false
    let status: AppValidation
    private var checking: Bool { status.checking }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            HStack(spacing: Theme.gap) {
                Text(selection?.name ?? "Open app")
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if checking {
                    ProgressView().controlSize(.small).accessibilityLabel("Verifying app")
                }
                Button(selection == nil ? "Choose…" : "Change…") { choosing = true }
                    .accessibilityLabel(selection == nil ? "Choose app" : "Change app")
                    .disabled(checking)
                if selection != nil || status.message != nil {
                    Button("Remove") {
                        selection = nil
                        status.reset()
                    }
                    .disabled(checking)
                }
            }
            if let message = status.message {
                Text(message).foregroundStyle(Theme.warning)
            } else if selection?.needsReselection == true {
                Text("Choose the app again or remove it.").foregroundStyle(Theme.warning)
            }
        }
        .font(.callout)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.applicationBundle]) { result in
            status.check({ try await SceneApplication.select(result.get()) }, accept: { selection = $0 })
        }
        .onDisappear { status.reset() }
    }
}
