import Foundation

/// `GET /api/health`
struct Health: Decodable, Equatable {
    struct Auth: Decodable, Equatable {
        struct OIDC: Decodable, Equatable { let name: String }
        let password: Bool
        let oidc: OIDC?
        let signup: String
    }
    let ok: Bool
    let name: String
    let version: String
    let setupRequired: Bool
    let auth: Auth
}

struct PublicUser: Decodable, Equatable {
    let id: Int
    let username: String
    let displayName: String?
    var label: String { displayName ?? username }
}

struct AuthResponse: Decodable { let token: String; let user: PublicUser }

struct Track: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let artist: String?
    let album: String?
    let trackNo: Int?
    let durationSec: Double?
}

struct TrackList: Decodable { let items: [Track]; let total: Int }

struct StreamURL: Decodable { let path: String; let expiresAt: Int }

/// `POST /api/auth/device/start`
struct DeviceStart: Decodable, Equatable {
    let deviceCode: String
    let userCode: String
    let verificationUrl: String
    let expiresIn: Int
    let interval: Int
}

enum PollResult: Equatable {
    case pending
    case approved(token: String, user: PublicUser)
    case denied
    case expired
    case slowDown

    static func == (lhs: PollResult, rhs: PollResult) -> Bool {
        switch (lhs, rhs) {
        case (.pending, .pending), (.denied, .denied), (.expired, .expired), (.slowDown, .slowDown): return true
        case let (.approved(a, u), .approved(b, v)): return a == b && u == v
        default: return false
        }
    }
}
