import SwiftUI

struct AccountView: View {
    @Environment(AppModel.self) private var app
    @State private var token = ""
    @State private var message: String?
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                if app.hasToken {
                    LabeledContent("Token") { Label("Saved in the keychain", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    Button("Remove Token", role: .destructive) {
                        do { try app.disconnect(); message = nil } catch { message = AppModel.words(error) }
                    }
                } else {
                    SecureField("Token", text: $token, prompt: Text(verbatim: "hf_…")).onSubmit(connect)
                    HStack {
                        Button("Check and Save", action: connect).disabled(checking || token.isEmpty)
                        if checking { ProgressView().controlSize(.small) }
                    }
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            } header: {
                Text(verbatim: "Hugging Face")
            } footer: {
                Text("A token with read access is enough. It is only sent to huggingface.co.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func connect() {
        checking = true
        Task {
            defer { checking = false }
            do {
                let name = try await app.connect(token)
                token = ""
                message = String(localized: "Connected as \(name).")
            } catch { message = AppModel.words(error) }
        }
    }
}
