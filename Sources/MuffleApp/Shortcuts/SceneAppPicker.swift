import SwiftUI
import UniformTypeIdentifiers

struct SceneAppPicker: View {
    @Binding var selection: SceneApplication?
    @State private var choosing = false
    @State private var checking = false
    @State private var message: String?
    @State private var validation: Task<Void, Never>?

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
                if selection != nil {
                    Button("Remove") {
                        selection = nil
                        message = nil
                    }
                    .disabled(checking)
                }
            }
            if let message {
                Text(message).foregroundStyle(Theme.warning)
            } else if selection?.needsReselection == true {
                Text("Choose the app again or remove it.").foregroundStyle(Theme.warning)
            }
        }
        .font(.callout)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.applicationBundle]) { result in
            message = nil
            checking = true
            validation = Task {
                defer { checking = false }
                do {
                    let app = try await SceneApplication.select(result.get())
                    if !Task.isCancelled { selection = app }
                } catch {
                    if !Task.isCancelled { message = SceneApplication.Failure.invalid.localizedDescription }
                }
            }
        }
        .onDisappear {
            validation?.cancel()
            checking = false
        }
    }
}
