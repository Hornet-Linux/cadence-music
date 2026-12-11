import SwiftUI

@main
struct CadenceTVApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var player = PlayerModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(player)
                .task {
                    player.onUnauthorized = { Task { await model.sessionEnded() } }
                    await model.restore()
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch model.phase {
        case .needsServer: ConnectView()
        case .signedOut(let health): SignInView(health: health)
        case .signedIn(let user): LibraryView(user: user)
        }
    }
}

/// Shared look for the full-screen setup pages.
struct Page<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 28) {
            Text("Cadence").font(.system(size: 76, weight: .bold))
            Text(title).font(.title2.weight(.semibold))
            if let subtitle {
                Text(subtitle).font(.headline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content
        }
        .frame(maxWidth: 1100)
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
