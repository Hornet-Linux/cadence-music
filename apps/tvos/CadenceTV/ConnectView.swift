import SwiftUI

struct ConnectView: View {
    @EnvironmentObject var model: AppModel
    @State private var address = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Page(title: "Connect to your Cadence server", subtitle: "Type the address you use to open Cadence in a browser.") {
            VStack(spacing: 24) {
                TextField("music.example.com", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit(connect)
                    .accessibilityIdentifier("serverAddress")
                if let message = error ?? model.banner {
                    Text(message).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                Button(action: connect) {
                    if busy { ProgressView() } else { Text("Connect").frame(minWidth: 300) }
                }
                .disabled(busy || address.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("connectButton")
                Text("On your home network you can use http://192.168.1.20:8787.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .onAppear { if address.isEmpty, let url = model.serverURL { address = url.absoluteString } }
    }

    private func connect() {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await model.connect(to: address) } catch { self.error = error.localizedDescription }
        }
    }
}
