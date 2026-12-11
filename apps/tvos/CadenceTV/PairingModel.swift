import Foundation

/// Runs one QR sign-in: asks the server for a code, shows it, and polls until
/// a phone approves it. A code that expires is replaced automatically.
@MainActor
final class PairingModel: ObservableObject {
    enum State: Equatable {
        case starting
        case waiting(DeviceStart)
        case failed(String)
    }

    @Published private(set) var state: State = .starting
    private var task: Task<Void, Never>?

    /// Called once with the session the phone approved.
    var onApproved: (String, PublicUser) -> Void = { _, _ in }

    func start(client: APIClient, deviceName: String, sleep: @escaping (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }) {
        task?.cancel()
        state = .starting
        task = Task { [weak self] in
            await self?.run(client: client, deviceName: deviceName, sleep: sleep)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func run(client: APIClient, deviceName: String, sleep: @escaping (UInt64) async -> Void) async {
        while !Task.isCancelled {
            let pairing: DeviceStart
            do {
                pairing = try await client.startPairing(deviceName: deviceName)
            } catch {
                if !Task.isCancelled { state = .failed(error.localizedDescription) }
                return
            }
            state = .waiting(pairing)

            var interval = max(pairing.interval, 2)
            let deadline = Date().addingTimeInterval(TimeInterval(pairing.expiresIn))
            pollLoop: while !Task.isCancelled, Date() < deadline {
                await sleep(UInt64(interval) * 1_000_000_000)
                if Task.isCancelled { return }
                do {
                    switch try await client.pollPairing(deviceCode: pairing.deviceCode) {
                    case .pending: continue pollLoop
                    case .slowDown: interval += 2
                    case .expired: break pollLoop // get a fresh code
                    case .denied:
                        state = .failed("Sign-in was cancelled on your phone.")
                        return
                    case .approved(let token, let user):
                        onApproved(token, user)
                        return
                    }
                } catch APIError.unreachable {
                    continue pollLoop // a dropped connection shouldn't end the wait
                } catch {
                    state = .failed(error.localizedDescription)
                    return
                }
            }
        }
    }
}
