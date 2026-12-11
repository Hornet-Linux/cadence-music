import Foundation

enum APIError: LocalizedError, Equatable {
    case unreachable(String)
    case notCadence
    case unauthorized
    case pairingUnsupported
    case server(String)

    var errorDescription: String? {
        switch self {
        case .unreachable(let why): return why
        case .notCadence: return "That address answered, but it isn't a Cadence server."
        case .unauthorized: return "Your session ended. Sign in again."
        case .pairingUnsupported: return "This server is too old for QR sign-in. Use your username and password instead."
        case .server(let message): return message
        }
    }
}

/// Talks to one Cadence server. The user agent marks the session as an Apple TV in the account's device list.
struct APIClient {
    static let userAgent = "Cadence-tvOS/0.1 (Apple TV)"

    let baseURL: URL
    var token: String?
    var session: URLSession = .shared

    private func url(_ path: String) -> URL {
        URL(string: path, relativeTo: baseURL)!.absoluteURL
    }

    private func send(_ path: String, method: String = "GET", body: Encodable? = nil, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url(path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(AnyEncodable(body))
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw APIError.notCadence }
            return (data, http)
        } catch let error as APIError {
            throw error
        } catch let error as URLError {
            throw APIError.unreachable(Self.describe(error))
        }
    }

    static func describe(_ error: URLError) -> String {
        switch error.code {
        case .timedOut: return "The server took too long to answer. Check the address and your connection."
        case .cannotFindHost, .dnsLookupFailed: return "That address couldn't be found. Check the spelling."
        case .cannotConnectToHost, .networkConnectionLost: return "Couldn't connect. Is the server running?"
        case .notConnectedToInternet: return "This Apple TV isn't connected to the internet."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot:
            return "The server's security certificate was rejected."
        default: return "Couldn't reach the server."
        }
    }

    /// Decodes a successful reply; maps failures to readable errors.
    private func decode<T: Decodable>(_ type: T.Type, from result: (Data, HTTPURLResponse)) throws -> T {
        let (data, http) = result
        guard (200..<300).contains(http.statusCode) else { throw Self.failure(data: data, status: http.statusCode) }
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw APIError.notCadence }
    }

    static func failure(data: Data, status: Int) -> APIError {
        if status == 401 { return .unauthorized }
        struct Body: Decodable { let error: String?; let message: String? }
        let body = try? JSONDecoder().decode(Body.self, from: data)
        switch body?.error {
        case "invalid_credentials": return .server("Wrong username or password.")
        case "too_many_attempts": return .server("Too many attempts. Try again later.")
        case "account_disabled": return .server("This account has been switched off. Ask the server owner.")
        default: return .server(body?.message ?? "The server answered with an error (\(status)).")
        }
    }

    // MARK: - Endpoints

    func health() async throws -> Health {
        let health = try decode(Health.self, from: try await send("api/health", timeout: 10))
        guard health.ok, health.name == "cadence-server" else { throw APIError.notCadence }
        return health
    }

    func login(username: String, password: String) async throws -> AuthResponse {
        struct Body: Encodable { let username: String; let password: String }
        return try decode(AuthResponse.self, from: try await send("api/auth/login", method: "POST", body: Body(username: username, password: password)))
    }

    func startPairing(deviceName: String) async throws -> DeviceStart {
        struct Body: Encodable { let deviceName: String }
        let result = try await send("api/auth/device/start", method: "POST", body: Body(deviceName: deviceName))
        if result.1.statusCode == 404 { throw APIError.pairingUnsupported }
        return try decode(DeviceStart.self, from: result)
    }

    func pollPairing(deviceCode: String) async throws -> PollResult {
        struct Body: Encodable { let deviceCode: String }
        struct Reply: Decodable { let status: String; let token: String?; let user: PublicUser? }
        let (data, http) = try await send("api/auth/device/poll", method: "POST", body: Body(deviceCode: deviceCode))
        switch http.statusCode {
        case 200:
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if reply.status == "approved", let token = reply.token, let user = reply.user { return .approved(token: token, user: user) }
            return .pending
        case 410: return .expired
        case 403:
            if (try? JSONDecoder().decode([String: String].self, from: data))?["error"] == "account_disabled" {
                throw APIError.server("This account has been switched off. Ask the server owner.")
            }
            return .denied
        case 429: return .slowDown
        case 404: throw APIError.pairingUnsupported
        default: throw Self.failure(data: data, status: http.statusCode)
        }
    }

    func me() async throws -> PublicUser {
        try decode(PublicUser.self, from: try await send("api/me"))
    }

    func tracks(query: String? = nil, limit: Int = 500) async throws -> TrackList {
        var path = "api/tracks?limit=\(limit)"
        if let query, !query.isEmpty, let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) { path += "&q=\(q)" }
        return try decode(TrackList.self, from: try await send(path))
    }

    func streamURL(trackID: String) async throws -> URL {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let id = trackID.addingPercentEncoding(withAllowedCharacters: allowed) ?? trackID
        let stream = try decode(StreamURL.self, from: try await send("api/tracks/\(id)/stream-url"))
        return url(stream.path)
    }

    func logout() async {
        _ = try? await send("api/auth/logout", method: "POST")
    }
}

private struct AnyEncodable: Encodable {
    let value: Encodable
    init(_ value: Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
