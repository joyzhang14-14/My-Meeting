import Foundation
import AVFoundation

/// 声纹训练录音：独立麦克风实例录指定秒数，返回 16k mono 样本（主动训练用）。
/// 麦克风按其原生率（通常 48k）交付，这里按真实率计时，结束再降采样到 16k（声纹提取要求 16k）。
actor VoiceTrainingRecorder {
    private let mic = MicrophoneCaptureService()
    private var busy = false
    private var stopRequested = false

    /// 用户点 Done → 提前结束本次录音（返回已采集的样本）。
    func requestStop() { stopRequested = true }

    /// 录最多 `seconds` 秒（按真实采样率计时），返回 16k 样本。onProgress 0~1 与真实时间一致。
    func record(seconds: Double, device: AudioDevice? = nil,
                onProgress: @escaping @Sendable (Double) -> Void) async throws -> [Float] {
        guard !busy else { return [] }
        busy = true; stopRequested = false
        defer { busy = false }
        try await mic.start(device: device)
        guard await mic.isRunning else { throw AudioError.configurationError }   // 权限被拒/启动失败
        var samples: [Float] = []
        var rate = 48_000                              // 实际由首个 chunk 决定
        for await chunk in mic.chunks {
            rate = chunk.sampleRate
            samples.append(contentsOf: chunk.samples)
            let target = Int(Double(rate) * seconds)   // 用真实率算目标 → 计时与真实时间一致
            onProgress(min(1, Double(samples.count) / Double(target)))
            if stopRequested || samples.count >= target { break }
        }
        await mic.stop()
        return Self.resampleTo16k(samples, from: rate)   // 降采样到 16k 供声纹提取
    }

    func cancel() async { await mic.stop() }

    /// 任意率 mono → 16k mono（AVAudioConverter）。已是 16k 直接返回。
    nonisolated private static func resampleTo16k(_ samples: [Float], from rate: Int) -> [Float] {
        guard rate > 0, rate != 16_000, !samples.isEmpty else { return samples }
        guard let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(samples.count)),
              let inCh = inBuf.floatChannelData else { return samples }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { inCh[0].update(from: $0.baseAddress!, count: samples.count) }
        let outCap = AVAudioFrameCount(Double(samples.count) * 16_000 / Double(rate)) + 256
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCap) else { return samples }
        var err: NSError?
        var fed = false
        conv.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return inBuf
        }
        guard err == nil, let outCh = outBuf.floatChannelData else { return samples }
        return Array(UnsafeBufferPointer(start: outCh[0], count: Int(outBuf.frameLength)))
    }
}
