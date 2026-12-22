#if os(iOS)
import MediaPlayer
import TVCore
import UIKit

extension Store {
    /// The one store, which the Lock Screen controls reach outside any view.
    static let shared = Store()
}

/// The song playing, and its controls, on the Lock Screen, in Control Center, on headphones and
/// in the car's own Now Playing screen. Music holds the system's Now Playing
/// while it has a song and no video plays; the video player uses it otherwise.
@MainActor final class MusicRemoteControl {
    static let shared = MusicRemoteControl(store: .shared)

    private let store: Store
    private var active = false
    private var targets: [(MPRemoteCommand, Any)] = []
    private var artworkURL: URL?
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    /// Wakes at the next lyric line, so the Lock Screen and Dynamic Island follow the song
    /// without the position being watched (it changes four times a second).
    private var lyricTask: Task<Void, Never>?

    private init(store: Store) {
        self.store = store
        update()
        observe()
    }

    /// What the Now Playing info depends on. The position is read when it is written, not
    /// watched: the system runs the clock on from the elapsed time and the rate.
    private struct State: Equatable {
        var track: String?
        var phase: MusicPlaybackSession.Phase
        var duration: Double?
        var index: Int?
        var count: Int
        var seeking: Bool
        var video: Bool
        /// The lyrics themselves, not the current line: the line is worked out from the
        /// position when the info is written, and a timer wakes for the next one. Watching
        /// the position instead would rewrite the info on every tick.
        var lyrics: MusicLyrics?
        var lyricsOffset: Double
        var seekingTo: Double?
    }

    private var state: State {
        let music = store.music
        return State(track: music.track?.id, phase: music.phase, duration: music.duration, index: music.queue?.index,
                     count: music.queue?.tracks.count ?? 0, seeking: music.seekingTo != nil, video: store.playing != nil,
                     lyrics: music.lyrics, lyricsOffset: music.lyricsOffset, seekingTo: music.seekingTo)
    }

    private func observe() {
        withObservationTracking { _ = state } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.update(); self?.observe() }
        }
    }

    private func update() {
        let music = store.music, center = MPNowPlayingInfoCenter.default()
        guard let track = music.track, store.playing == nil else {
            lyricTask?.cancel(); lyricTask = nil
            if active {
                active = false
                for (command, target) in targets { command.removeTarget(target) }
                targets = []
                center.nowPlayingInfo = nil
                center.playbackState = .stopped
            }
            return
        }
        if !active { active = true; addTargets() }
        let commands = MPRemoteCommandCenter.shared()
        commands.nextTrackCommand.isEnabled = music.queue?.hasNext == true
        commands.previousTrackCommand.isEnabled = true

        // The line being sung goes where the artist usually is: that is the line the Lock
        // Screen and the expanded Dynamic Island show under the title. The artist moves to
        // the album line, so it is not lost; with no synced lyric (or in an instrumental
        // gap) the artist stays where it was.
        let lyric = currentLyricText(music)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: lyric ?? track.artistLine,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: music.seekingTo ?? music.position,
            MPNowPlayingInfoPropertyPlaybackRate: music.phase == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if lyric != nil {
            info[MPMediaItemPropertyAlbumTitle] = [track.artistLine, track.album ?? music.queue?.source]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        } else if let album = track.album ?? music.queue?.source { info[MPMediaItemPropertyAlbumTitle] = album }
        if let duration = music.duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let queue = music.queue, queue.tracks.count > 1 {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = queue.index
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queue.tracks.count
        }
        if track.artwork != artworkURL { loadArtwork(track.artwork) }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        center.nowPlayingInfo = info
        center.playbackState = switch music.phase {
        case .playing: .playing
        case .idle: .stopped
        default: .paused
        }
        scheduleNextLyric(music)
    }

    /// The synced line being sung now, nil before the first line, in a gap, or unsynced.
    private func currentLyricText(_ music: MusicPlaybackSession) -> String? {
        guard let lyrics = music.lyrics, let index = music.currentLyric, lyrics.lines.indices.contains(index) else { return nil }
        let text = lyrics.lines[index].text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// While playing, wake when the next line starts and rewrite the info. Pausing, seeking,
    /// switching songs and the lyrics arriving all go through `update()` (they are in `State`),
    /// which cancels and re-anchors this; a seek re-anchors again when it lands.
    private func scheduleNextLyric(_ music: MusicPlaybackSession) {
        lyricTask?.cancel(); lyricTask = nil
        guard music.phase == .playing, let lyrics = music.lyrics, lyrics.synced else { return }
        let sung = (music.seekingTo ?? music.position) + music.lyricsOffset
        guard let next = lyrics.lines.first(where: { $0.time > sung + 0.001 }) else { return }
        let delay = next.time - sung
        guard delay.isFinite, delay > 0 else { return }
        lyricTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }

    private func loadArtwork(_ url: URL?) {
        artworkURL = url; artwork = nil
        artworkTask?.cancel()
        guard let url else { return }
        artworkTask = Task { [weak self] in
            guard let bitmap = await PosterPalette.image(url), !Task.isCancelled, let self, self.artworkURL == url else { return }
            self.artwork = Self.artwork(UIImage(cgImage: bitmap))
            self.update()
        }
    }

    /// MediaPlayer asks for the image on its own queue: a closure made on the main actor would
    /// trap there, checking it runs on the main thread.
    private nonisolated static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func addTargets() {
        let commands = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (MusicPlaybackSession, MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] event in
                MainActor.assumeIsolated {
                    guard let music = self?.store.music, music.track != nil else { return .noActionableNowPlayingItem }
                    return action(music, event)
                }
            }
            targets.append((command, target))
        }
        on(commands.playCommand) { music, _ in
            if music.phase != .playing && music.phase != .loading { music.toggle() }
            return .success
        }
        on(commands.pauseCommand) { music, _ in music.pause(); return .success }
        on(commands.togglePlayPauseCommand) { music, _ in music.toggle(); return .success }
        on(commands.nextTrackCommand) { music, _ in
            guard music.queue?.hasNext == true else { return .noSuchContent }
            music.next(); return .success
        }
        on(commands.previousTrackCommand) { music, _ in music.previous(); return .success }
        on(commands.changePlaybackPositionCommand) { music, event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            music.seek(to: event.positionTime); return .success
        }
    }
}
#endif
