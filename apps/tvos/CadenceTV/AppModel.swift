import Foundation
import SwiftUI

/// Where the app is: no server yet, signed out, or signed in.
@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable { case needsServer, signedOut(Health), signedIn(PublicUser) }

    @Published private(set) var phase: Phase = .needsServer
    @Published private(set) var serverURL: URL?
    @Published var banner: String?

    private let defaults: UserDefaults
    private let session: URLSession
    private static let serverKey = "serverURL"
    private static let tokenKey = "sessionToken"

    init(defaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
        if let saved = defaults.string(forKey: Self.serverKey), let url = URL(string: saved) { serverURL = url }
    }

    /// Kept in memory too: the Keychain refuses unsigned builds (a simulator run without a
    /// team), and a sign-in that can't be used would bounce straight back to the QR code.
    private var memoryToken: String?
    var token: String? { memoryToken ?? Keychain.get(Self.tokenKey) }

    private func store(token: String?) {
        memoryToken = token
        Keychain.set(token, for: Self.tokenKey)
    }

    func client() -> APIClient? {
        guard let serverURL else { return nil }
        return APIClient(baseURL: serverURL, token: token, session: session)
    }

    /// On launch: go straight in if the saved session still works.
    func restore() async {
        guard let serverURL else { phase = .needsServer; return }
        let anonymous = APIClient(baseURL: serverURL, token: nil, session: session)
        let health = try? await anonymous.health()
        if token != nil, let client = client() {
            do {
                phase = .signedIn(try await client.me())
                return
            } catch APIError.unauthorized {
                store(token: nil)
                banner = "Your session ended. Sign in again."
            } catch {
                // Offline or the server is down: keep the saved sign-in and show what we can.
                if let cached = cachedUser() { phase = .signedIn(cached); return }
            }
        }
        if let health { phase = .signedOut(health) } else { phase = .needsServer; banner = "Couldn't reach \(serverURL.host ?? "the server")." }
    }

    /// Checks the address really is a Cadence server, then remembers it.
    func connect(to input: String) async throws {
        guard let url = ServerAddress.baseURL(from: input) else {
            throw APIError.server("That doesn't look like a server address. Try music.example.com, or http://192.168.1.20:8787 on your home network.")
        }
        let health = try await APIClient(baseURL: url, token: nil, session: session).health()
        if url != serverURL { store(token: nil) }
        serverURL = url
        defaults.set(url.absoluteString, forKey: Self.serverKey)
        banner = nil
        phase = .signedOut(health)
    }

    func signedIn(token: String, user: PublicUser) {
        store(token: token)
        defaults.set(user.label, forKey: "userLabel")
        defaults.set(user.username, forKey: "username")
        banner = nil
        phase = .signedIn(user)
    }

    func signOut() async {
        await client()?.logout()
        store(token: nil)
        await restore()
    }

    func changeServer() {
        store(token: nil)
        phase = .needsServer
    }

    /// The server rejected our session mid-use.
    func sessionEnded() async {
        store(token: nil)
        banner = "Your session ended. Sign in again."
        await restore()
    }

    private func cachedUser() -> PublicUser? {
        guard let name = defaults.string(forKey: "username") else { return nil }
        return PublicUser(id: 0, username: name, displayName: defaults.string(forKey: "userLabel"))
    }
}
