import SwiftUI

struct LibraryView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: PlayerModel
    let user: PublicUser

    @State private var tracks: [Track] = []
    @State private var total = 0
    @State private var query = ""
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error {
                    Text(error).foregroundStyle(.red).padding()
                    Button("Try again") { Task { await load() } }
                } else if loading && tracks.isEmpty {
                    ProgressView().frame(maxHeight: .infinity)
                } else if tracks.isEmpty {
                    Text(query.isEmpty ? "No music in this library yet." : "Nothing matches \u{201C}\(query)\u{201D}.")
                        .foregroundStyle(.secondary).frame(maxHeight: .infinity)
                } else {
                    List(tracks) { track in
                        Button { player.play(track, in: tracks) { model.client() } } label: {
                            TrackRow(track: track, playing: player.current?.id == track.id)
                        }
                    }
                }
                NowPlayingBar()
            }
            .navigationTitle("Cadence")
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    Text(user.label).foregroundStyle(.secondary)
                    Button("Sign out") { Task { player.stop(); await model.signOut() } }
                }
            }
            .searchable(text: $query, prompt: "Search songs, artists, albums")
            .task(id: query) {
                if !query.isEmpty { try? await Task.sleep(nanoseconds: 350_000_000) }
                if Task.isCancelled { return }
                await load()
            }
        }
    }

    private func load() async {
        guard let client = model.client() else { return }
        loading = true
        defer { loading = false }
        do {
            let list = try await client.tracks(query: query)
            tracks = list.items
            total = list.total
            error = nil
        } catch APIError.unauthorized {
            await model.sessionEnded()
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct TrackRow: View {
    let track: Track
    let playing: Bool

    var body: some View {
        HStack(spacing: 20) {
            Image(systemName: playing ? "speaker.wave.2.fill" : "music.note").frame(width: 50)
            VStack(alignment: .leading, spacing: 4) {
                Text(track.title).font(.headline)
                Text([track.artist, track.album].compactMap { $0 }.joined(separator: " \u{2022} "))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if let seconds = track.durationSec { Text(Self.format(seconds)).monospacedDigit().foregroundStyle(.secondary) }
        }
    }

    static func format(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct NowPlayingBar: View {
    @EnvironmentObject var player: PlayerModel

    var body: some View {
        if let track = player.current {
            HStack(spacing: 30) {
                Button { player.previous() } label: { Image(systemName: "backward.fill") }
                Button { player.toggle() } label: { Image(systemName: player.isPlaying ? "pause.fill" : "play.fill") }
                Button { player.next() } label: { Image(systemName: "forward.fill") }
                VStack(alignment: .leading) {
                    Text(track.title).font(.headline)
                    Text(player.message ?? track.artist ?? "").font(.subheadline)
                        .foregroundStyle(player.message == nil ? Color.secondary : Color.red)
                }
                Spacer()
            }
            .padding(.horizontal, 60).padding(.vertical, 20)
            .background(.regularMaterial)
            .onPlayPauseCommand { player.toggle() }
        }
    }
}
