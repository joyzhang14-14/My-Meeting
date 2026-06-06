import Foundation
import AVFoundation
import Observation

/// 轻量音频回放（UI-AUDIO-PLAYBACK）。包 AVAudioPlayer，暴露 play/pause/seek + 进度。
@MainActor @Observable
final class AudioPlayerModel {
    private var player: AVAudioPlayer?
    private var pollTask: Task<Void, Never>?
    var isPlaying = false
    var currentTime: Double = 0
    var duration: Double = 0
    var loaded = false

    func load(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path),
              let p = try? AVAudioPlayer(contentsOf: url) else { loaded = false; return }
        p.prepareToPlay()
        player = p
        duration = p.duration
        loaded = true
    }

    func togglePlay() {
        guard let p = player else { return }
        if p.isPlaying { p.pause(); isPlaying = false; pollTask?.cancel() }
        else { p.play(); isPlaying = true; startPolling() }
    }

    func seek(to t: Double) {
        guard let p = player else { return }
        p.currentTime = max(0, min(t, p.duration))
        currentTime = p.currentTime
        if !p.isPlaying { p.play(); isPlaying = true; startPolling() }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, let p = self.player else { break }
                self.currentTime = p.currentTime
                if !p.isPlaying { self.isPlaying = false; break }
            }
        }
    }
}
