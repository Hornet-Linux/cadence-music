import AVFoundation
import Foundation
import MediaPlayer

/// Plays tracks from the server in order. The Siri Remote's play/pause and the
/// system Now Playing controls drive it.
@MainActor
final class PlayerModel: ObservableObject {
    @Published private(set) var current: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var message: String?

    private let player = AVPlayer()
    private var queue: [Track] = []
    private var index = 0
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var loading: Task<Void, Never>?
    private var clientProvider: () -> APIClient? = { nil }
    var onUnauthorized: () -> Void = {}

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        statusObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in self?.isPlaying = player.timeControlStatus != .paused }
        }
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in self?.resume(); return .success }
        commands.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in self?.toggle(); return .success }
        commands.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        commands.previousTrackCommand.addTarget { [weak self] _ in self?.previous(); return .success }
    }

    func play(_ track: Track, in tracks: [Track], client: @escaping () -> APIClient?) {
        clientProvider = client
        queue = tracks
        index = tracks.firstIndex(of: track) ?? 0
        load(queue.isEmpty ? track : queue[index])
    }

    private var lastToggle = Date.distantPast

    /// The Siri Remote's play/pause button can arrive twice (as a button press and as a
    /// system media command); a second toggle right behind the first is ignored.
    func toggle(now: Date = Date()) {
        guard now.timeIntervalSince(lastToggle) > 0.4 else { return }
        lastToggle = now
        isPlaying ? pause() : resume()
    }
    func pause() { player.pause() }
    func resume() { if current != nil { player.play() } }

    func next() {
        guard index + 1 < queue.count else { return }
        index += 1
        load(queue[index])
    }

    func previous() {
        guard index > 0 else { return }
        index -= 1
        load(queue[index])
    }

    func stop() {
        loading?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        queue = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func load(_ track: Track) {
        loading?.cancel()
        current = track
        message = nil
        loading = Task { [weak self] in
            guard let self, let client = self.clientProvider() else { return }
            do {
                let url = try await client.streamURL(trackID: track.id)
                if Task.isCancelled { return }
                let item = AVPlayerItem(url: url)
                if let old = self.endObserver { NotificationCenter.default.removeObserver(old) }
                self.endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.next() }
                }
                self.player.replaceCurrentItem(with: item)
                self.player.play()
                self.publishNowPlaying(track)
            } catch APIError.unauthorized {
                self.onUnauthorized()
            } catch {
                self.message = error.localizedDescription
            }
        }
    }

    private func publishNowPlaying(_ track: Track) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        if let artist = track.artist { info[MPMediaItemPropertyArtist] = artist }
        if let album = track.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let seconds = track.durationSec { info[MPMediaItemPropertyPlaybackDuration] = seconds }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
