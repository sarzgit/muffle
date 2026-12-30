import SwiftUI

struct LaunchSettings: View {
    let login: LoginItem
    let updates: UpdateController

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.rowGap) {
            Toggle("Open at login", isOn: Binding(get: { login.isEnabled }, set: login.set))
                .toggleStyle(.switch)
            if login.needsApproval {
                Button("Allow in System Settings", action: login.openSettings)
            }
            if let error = login.error {
                Text(error).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
        .onAppear { login.reload(force: true) }
        HStack {
            Text("Muffle \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
            Spacer()
            Button(updates.updateAvailable ? "Update available" : "Check for updates", action: updates.check)
        }.field()
    }
}
