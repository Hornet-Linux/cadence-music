import XCTest
@testable import CadenceTV

/// Answers requests from a closure instead of the network.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body) = Self.handler?(request) ?? (500, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func stubClient(token: String? = nil, _ handler: @escaping (URLRequest) -> (Int, String)) -> APIClient {
    StubProtocol.handler = handler
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubProtocol.self]
    return APIClient(baseURL: URL(string: "http://192.168.1.20:8787")!, token: token, session: URLSession(configuration: config))
}

final class ServerAddressTests: XCTestCase {
    func testSecureByDefaultForInternetHosts() {
        XCTAssertEqual(ServerAddress.baseURL(from: "music.example.com")?.absoluteString, "https://music.example.com")
        XCTAssertEqual(ServerAddress.baseURL(from: " cadence.hornet-linux.net ")?.absoluteString, "https://cadence.hornet-linux.net")
        XCTAssertEqual(ServerAddress.baseURL(from: "https://music.example.com/app/?x=1#y")?.absoluteString, "https://music.example.com")
    }

    func testHomeNetworkAddressesUsePlainHttp() {
        XCTAssertEqual(ServerAddress.baseURL(from: "192.168.1.20:8787")?.absoluteString, "http://192.168.1.20:8787")
        XCTAssertEqual(ServerAddress.baseURL(from: "nas")?.absoluteString, "http://nas")
        XCTAssertEqual(ServerAddress.baseURL(from: "localhost:8787")?.absoluteString, "http://localhost:8787")
        XCTAssertEqual(ServerAddress.baseURL(from: "music.local")?.absoluteString, "http://music.local")
        XCTAssertEqual(ServerAddress.baseURL(from: "100.101.102.103:8787")?.absoluteString, "http://100.101.102.103:8787")
    }

    func testPlainHttpOverTheInternetIsRefused() {
        XCTAssertNil(ServerAddress.baseURL(from: "http://music.example.com"))
        XCTAssertNil(ServerAddress.baseURL(from: "http://8.8.8.8:8787"))
        XCTAssertNotNil(ServerAddress.baseURL(from: "http://192.168.1.20:8787"))
    }

    func testJunkIsRefused() {
        XCTAssertNil(ServerAddress.baseURL(from: ""))
        XCTAssertNil(ServerAddress.baseURL(from: "   "))
        XCTAssertNil(ServerAddress.baseURL(from: "not a host"))
        XCTAssertNil(ServerAddress.baseURL(from: "ftp://music.example.com"))
        XCTAssertNil(ServerAddress.baseURL(from: "https://user:pass@music.example.com"))
    }
}

final class QRCodeTests: XCTestCase {
    func testMakesAnImage() {
        let image = QRCode.image(for: "http://192.168.1.20:8787/link?code=BCDFGHJK")
        XCTAssertNotNil(image)
        XCTAssertGreaterThan(image?.size.width ?? 0, 100)
    }
}

final class APIClientTests: XCTestCase {
    func testHealthMustBeACadenceServer() async throws {
        let ok = stubClient { _ in (200, #"{"ok":true,"name":"cadence-server","version":"0.2.0","setupRequired":false,"auth":{"password":true,"oidc":null,"signup":"invite"}}"#) }
        let health = try await ok.health()
        XCTAssertEqual(health.version, "0.2.0")
        XCTAssertTrue(health.auth.password)

        let other = stubClient { _ in (200, #"{"ok":true,"name":"something-else","version":"1","setupRequired":false,"auth":{"password":true,"oidc":null,"signup":"closed"}}"#) }
        do { _ = try await other.health(); XCTFail("should not accept it") } catch { XCTAssertEqual(error as? APIError, .notCadence) }

        let html = stubClient { _ in (200, "<html></html>") }
        do { _ = try await html.health(); XCTFail("should not accept it") } catch { XCTAssertEqual(error as? APIError, .notCadence) }
    }

    func testSendsTheAppleTVUserAgentAndBearerToken() async throws {
        var seen: URLRequest?
        let client = stubClient(token: "tok") { request in
            seen = request
            return (200, #"{"id":1,"username":"alice","displayName":null}"#)
        }
        let me = try await client.me()
        XCTAssertEqual(me.username, "alice")
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "User-Agent"), "Cadence-tvOS/0.1 (Apple TV)")
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }

    func testPollingMapsEveryOutcome() async throws {
        func poll(_ status: Int, _ body: String) async throws -> PollResult {
            try await stubClient { _ in (status, body) }.pollPairing(deviceCode: "c")
        }
        let pending = try await poll(200, #"{"status":"pending"}"#)
        XCTAssertEqual(pending, .pending)
        let approved = try await poll(200, #"{"status":"approved","token":"t","user":{"id":2,"username":"bob","displayName":"Bob"}}"#)
        XCTAssertEqual(approved, .approved(token: "t", user: PublicUser(id: 2, username: "bob", displayName: "Bob")))
        let expired = try await poll(410, #"{"error":"expired_code"}"#)
        XCTAssertEqual(expired, .expired)
        let denied = try await poll(403, #"{"error":"access_denied"}"#)
        XCTAssertEqual(denied, .denied)
        let slow = try await poll(429, #"{"error":"slow_down"}"#)
        XCTAssertEqual(slow, .slowDown)
        do { _ = try await poll(403, #"{"error":"account_disabled"}"#); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? APIError, .server("This account has been switched off. Ask the server owner."))
        }
    }

    func testAnOldServerWithoutPairingIsExplained() async {
        let client = stubClient { _ in (404, #"{"error":"not_found"}"#) }
        do { _ = try await client.startPairing(deviceName: "Apple TV"); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? APIError, .pairingUnsupported)
        }
    }

    func testStreamURLIsResolvedAgainstTheServer() async throws {
        let client = stubClient { _ in (200, #"{"path":"api/stream/abc?exp=1&sig=2","expiresAt":1}"#) }
        let url = try await client.streamURL(trackID: "abc")
        XCTAssertEqual(url.absoluteString, "http://192.168.1.20:8787/api/stream/abc?exp=1&sig=2")
    }
}

@MainActor
final class PairingModelTests: XCTestCase {
    func testWaitsThenSignsInWhenThePhoneApproves() async throws {
        var polls = 0
        let client = stubClient { request in
            if request.url!.path.hasSuffix("/device/start") {
                return (200, #"{"deviceCode":"dev","userCode":"BCDF-GHJK","verificationUrl":"http://192.168.1.20:8787/link?code=BCDFGHJK","expiresIn":600,"interval":3}"#)
            }
            polls += 1
            return polls < 3 ? (200, #"{"status":"pending"}"#)
                : (200, #"{"status":"approved","token":"session","user":{"id":1,"username":"alice","displayName":null}}"#)
        }
        let model = PairingModel()
        let done = expectation(description: "approved")
        var got: (String, PublicUser)?
        model.onApproved = { token, user in got = (token, user); done.fulfill() }
        model.start(client: client, deviceName: "Apple TV", sleep: { _ in })
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(got?.0, "session")
        XCTAssertEqual(got?.1.username, "alice")
        XCTAssertEqual(polls, 3)
    }

    func testAnExpiredCodeIsReplacedAutomatically() async throws {
        var starts = 0
        let client = stubClient { request in
            if request.url!.path.hasSuffix("/device/start") {
                starts += 1
                return (200, #"{"deviceCode":"dev\#(starts)","userCode":"BCDF-GHJK","verificationUrl":"http://x/link?code=BCDFGHJK","expiresIn":600,"interval":3}"#)
            }
            return starts < 2 ? (410, #"{"error":"expired_code"}"#)
                : (200, #"{"status":"approved","token":"t","user":{"id":1,"username":"a","displayName":null}}"#)
        }
        let model = PairingModel()
        let done = expectation(description: "approved")
        model.onApproved = { _, _ in done.fulfill() }
        model.start(client: client, deviceName: "Apple TV", sleep: { _ in })
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(starts, 2)
    }

    func testARefusalStopsWithAMessage() async throws {
        let client = stubClient { request in
            request.url!.path.hasSuffix("/device/start")
                ? (200, #"{"deviceCode":"dev","userCode":"BCDF-GHJK","verificationUrl":"http://x/link?code=BCDFGHJK","expiresIn":600,"interval":3}"#)
                : (403, #"{"error":"access_denied"}"#)
        }
        let model = PairingModel()
        model.start(client: client, deviceName: "Apple TV", sleep: { _ in })
        for _ in 0..<100 {
            if case .failed = model.state { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(model.state, .failed("Sign-in was cancelled on your phone."))
    }
}

@MainActor
final class AppModelTests: XCTestCase {
    func testASessionIsUsableEvenWhenTheKeychainRefusesIt() {
        let defaults = UserDefaults(suiteName: "cadence-tv-tests-\(UUID().uuidString)")!
        let model = AppModel(defaults: defaults)
        model.signedIn(token: "fresh-token", user: PublicUser(id: 1, username: "alice", displayName: nil))
        XCTAssertEqual(model.token, "fresh-token")
        XCTAssertEqual(model.phase, .signedIn(PublicUser(id: 1, username: "alice", displayName: nil)))
    }

    func testChangingServerForgetsTheSession() {
        let defaults = UserDefaults(suiteName: "cadence-tv-tests-\(UUID().uuidString)")!
        let model = AppModel(defaults: defaults)
        model.signedIn(token: "t", user: PublicUser(id: 1, username: "alice", displayName: nil))
        model.changeServer()
        XCTAssertNil(model.token)
        XCTAssertEqual(model.phase, .needsServer)
    }
}
