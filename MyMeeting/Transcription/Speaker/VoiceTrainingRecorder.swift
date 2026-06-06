import Foundation

/// 声纹训练录音：独立麦克风实例录指定秒数的 16k mono 样本（主动训练用）。
actor VoiceTrainingRecorder {
    private let mic = MicrophoneCaptureService()
    private var busy = false

    /// 录 `seconds` 秒并返回 16k 样本。onProgress 0~1。麦克风权限被拒会抛错。
    func record(seconds: Double, device: AudioDevice? = nil,
                onProgress: @escaping @Sendable (Double) -> Void) async throws -> [Float] {
        guard !busy else { return [] }
        busy = true
        defer { busy = false }
        try await mic.start(device: device)
        guard await mic.isRunning else { throw AudioError.configurationError }   // 权限被拒/启动失败
        var samples: [Float] = []
        let target = Int(16_000 * seconds)
        for await chunk in mic.chunks {
            samples.append(contentsOf: chunk.samples)
            onProgress(min(1, Double(samples.count) / Double(target)))
            if samples.count >= target { break }
        }
        await mic.stop()
        return Array(samples.prefix(target))
    }

    func cancel() async { await mic.stop() }
}
