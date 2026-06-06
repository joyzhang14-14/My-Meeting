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
        reset()   // 先清旧音频，避免切会议时残留上一条的时长/播放器
        guard FileManager.default.fileExists(atPath: url.path),
              let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.prepareToPlay()
        player = p
        duration = p.duration
        loaded = true
    }

    /// 清空播放器（切到无音频的会议时用）。
    func reset() {
        pollTask?.cancel(); pollTask = nil
        player?.stop(); player = nil
        isPlaying = false; currentTime = 0; duration = 0; loaded = false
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
