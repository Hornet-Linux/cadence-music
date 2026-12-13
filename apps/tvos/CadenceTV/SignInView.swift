import SwiftUI

struct SignInView: View {
    @EnvironmentObject var model: AppModel
    let health: Health
    @StateObject private var pairing = PairingModel()
    @State private var usePassword = false

    var body: some View {
        Group {
            if usePassword {
                PasswordForm(health: health, back: { usePassword = false })
            } else {
                qrPage
            }
        }
        .onChange(of: usePassword) { using in
            if using { pairing.stop() } else { begin() }
        }
        .onDisappear { pairing.stop() }
    }

    private var qrPage: some View {
        Page(title: "Sign in with your phone", subtitle: "Scan this code with your phone's camera, sign in there, and this TV signs in too.") {
            VStack(spacing: 24) {
                switch pairing.state {
                case .starting:
                    ProgressView().frame(width: 408, height: 408)
                case .waiting(let start):
                    HStack(alignment: .center, spacing: 70) {
                        if let image = QRCode.image(for: start.verificationUrl) {
                            Image(uiImage: image)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 360, height: 360)
                                .padding(24)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 24))
                                .accessibilityIdentifier("qrCode")
                        }
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Check that your phone shows").font(.headline).foregroundStyle(.secondary)
                            Text(start.userCode)
                                .font(.system(size: 84, weight: .bold, design: .monospaced))
                                .accessibilityIdentifier("userCode")
                            Text("No camera? Open \(displayURL(start.verificationUrl)) on your phone and type the code.")
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                case .failed(let message):
                    Text(message).foregroundStyle(.red).multilineTextAlignment(.center)
                    Button("Try again", action: begin)
                }
                HStack(spacing: 40) {
                    if health.auth.password {
                        Button("Use username and password") { usePassword = true }
                    }
                    Button("Change server") { model.changeServer() }
                }
                if let banner = model.banner { Text(banner).foregroundStyle(.orange) }
            }
        }
        .task { begin() }
    }

    private func begin() {
        guard let client = model.client() else { return }
        pairing.onApproved = { token, user in model.signedIn(token: token, user: user) }
        pairing.start(client: APIClient(baseURL: client.baseURL, token: nil, session: client.session), deviceName: "Apple TV")
    }

    /// The link without its code, so a person can type it if the camera isn't handy.
    private func displayURL(_ url: String) -> String {
        guard var parts = URLComponents(string: url) else { return url }
        parts.query = nil
        return parts.string ?? url
    }
}

private struct PasswordForm: View {
    @EnvironmentObject var model: AppModel
    let health: Health
    let back: () -> Void
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Page(title: "Sign in", subtitle: nil) {
            VStack(spacing: 24) {
                TextField("Username", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                SecureField("Password", text: $password)
                    .textContentType(.password)
                if let error { Text(error).foregroundStyle(.red) }
                HStack(spacing: 40) {
                    Button(action: submit) { if busy { ProgressView() } else { Text("Sign in") } }
                        .disabled(busy || username.isEmpty || password.isEmpty)
                    Button("Use QR code instead", action: back)
                }
            }
        }
    }

    private func submit() {
        guard let client = model.client(), !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let result = try await APIClient(baseURL: client.baseURL, token: nil, session: client.session)
                    .login(username: username, password: password)
                model.signedIn(token: result.token, user: result.user)
            } catch { self.error = error.localizedDescription }
        }
    }
}
