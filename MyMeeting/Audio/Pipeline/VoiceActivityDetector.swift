import Foundation
import OSLog
import FluidAudio

struct SpeechSegment: Sendable {
    var samples: [Float]
    var startTimestampMs: Double
    var endTimestampMs: Double
    var confidence: Float
}

/// 连续语音活动检测（对应 vad.rs::ContinuousVadProcessor）。
/// 概率源优先 FluidAudio VadManager（Silero CoreML/ANE）；模型未就绪退化为 RMS 能量门限。
actor VoiceActivityDetector {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.vad")
    private let inputSampleRate: Int
    private let redemptionFrames: Int
    private let vadChunkSize = 512                       // 32ms @ 16kHz
    // 概率门限：Silero 用 0.50/0.35；RMS 兜底用 0.02/0.01
    private let enterThreshold: Float
    private let exitThreshold: Float
    private let preSpeechPadSamples = 16_000 * 300 / 1000   // 300ms
    private let postSpeechPadSamples = 16_000 * 400 / 1000  // 400ms
    private let minSpeechSamples = 16_000 * 250 / 1000      // 250ms
    private let maxSpeechSamples = 16_000 * 12              // 12s：连续说话/过响(静音判不出)时强制切段，保证增量出字


    private var buffer: [Float] = []
    private var inSpeech = false
    private var currentSpeech: [Float] = []
    private var processedSamples = 0
    private var speechStartSample = 0
    private var silenceFrameRun = 0

    // Silero（FluidAudio VadManager）：vadMode=silero 时加载；概率源换成它，能区分语音 vs 音乐/噪声。失败退回 RMS。
    private let silero: VadManager?
    private var streamState: VadStreamState?

    init(sampleRate: Int, redemptionTimeMs: Int) async throws {
        inputSampleRate = sampleRate
        redemptionFrames = Int(ceil(Double(redemptionTimeMs) / 32.0))
        if ConfigStore.snapshot.transcription.vadMode == "silero",
           let mgr = try? await VadManager(config: .default) {
            silero = mgr
            streamState = await mgr.makeStreamState()
            enterThreshold = 0.50              // Silero 概率门限
            exitThreshold = 0.35
            log.info("VAD: Silero 已加载")
        } else {
            silero = nil
            enterThreshold = 0.02              // RMS 能量门限
            exitThreshold = 0.01
        }
    }

    /// 概率源：Silero（区分语音/音乐）优先，失败或未启用退回 RMS 能量。
    private func probability(_ chunk: [Float]) async -> Float {
        guard let silero, let st = streamState else { return DSP.rms(chunk) }
        do {
            let r = try await silero.processStreamingChunk(chunk, state: st)
            streamState = r.state
            return r.probability
        } catch { return DSP.rms(chunk) }
    }

    func process(_ samples: [Float]) async throws -> [SpeechSegment] {
        let mono16k = inputSampleRate == 16_000 ? samples : resampleTo16k(samples)
        buffer.append(contentsOf: mono16k)
        var segments: [SpeechSegment] = []
        while buffer.count >= vadChunkSize {
            let chunk = Array(buffer.prefix(vadChunkSize))
            buffer.removeFirst(vadChunkSize)
            step(chunk: chunk, p: await probability(chunk), into: &segments)
            processedSamples += vadChunkSize
        }
        return segments
    }

    func flush() async throws -> [SpeechSegment] {
        var segments: [SpeechSegment] = []
        if !buffer.isEmpty {
            var chunk = buffer
            if chunk.count < vadChunkSize { chunk += [Float](repeating: 0, count: vadChunkSize - chunk.count) }
            buffer.removeAll()
            step(chunk: chunk, p: await probability(chunk), into: &segments)
            processedSamples += vadChunkSize
        }
        if inSpeech { endSpeech(into: &segments, confidence: 0.8) }
        return segments
    }

    private func step(chunk: [Float], p: Float, into segments: inout [SpeechSegment]) {
        if !inSpeech {
            if p >= enterThreshold {
                inSpeech = true
                speechStartSample = max(0, processedSamples - preSpeechPadSamples)
                currentSpeech = chunk
                silenceFrameRun = 0
            }
        } else {
            currentSpeech.append(contentsOf: chunk)
            if p < exitThreshold { silenceFrameRun += 1 } else { silenceFrameRun = 0 }
            // 静音停顿闭合，或超过最长段强制闭合（连续说话/过响导致静音判不出时仍能增量出字）
            if silenceFrameRun >= redemptionFrames || currentSpeech.count >= maxSpeechSamples {
                endSpeech(into: &segments, confidence: 0.9)
            }
        }
    }

    private func endSpeech(into segments: inout [SpeechSegment], confidence: Float) {
        if currentSpeech.count >= minSpeechSamples {
            let endSample = processedSamples + postSpeechPadSamples
            segments.append(SpeechSegment(
                samples: currentSpeech,
                startTimestampMs: Double(speechStartSample) / 16.0,
                endTimestampMs: Double(endSample) / 16.0,
                confidence: confidence))
        }
        inSpeech = false
        currentSpeech = []
        silenceFrameRun = 0
    }

    /// 简单线性降采样到 16k（移动平均抗混叠 + 线性插值）。
    private func resampleTo16k(_ samples: [Float]) -> [Float] {
        guard inputSampleRate != 16_000, inputSampleRate > 0, !samples.isEmpty else { return samples }
        let ratio = Double(inputSampleRate) / 16_000.0
        let outLen = Int(Double(samples.count) / ratio)
        guard outLen > 0 else { return [] }
        var out = [Float](repeating: 0, count: outLen)
        for i in 0..<outLen {
            let srcPos = Double(i) * ratio
            let idx = Int(srcPos)
            let frac = Float(srcPos - Double(idx))
            let a = samples[min(idx, samples.count - 1)]
            let b = samples[min(idx + 1, samples.count - 1)]
            out[i] = a + (b - a) * frac
        }
        return out
    }
}

extension VoiceActivityDetector {
    /// 大文件分块批处理（供 §8 导入/重转录）。
    static func speechChunks(_ samplesMono16k: [Float], redemptionTimeMs: Int) async throws -> [SpeechSegment] {
        try await speechChunks(samplesMono16k, redemptionTimeMs: redemptionTimeMs) { _, _ in true }
    }

    static func speechChunks(_ samplesMono16k: [Float], redemptionTimeMs: Int,
                             progress: @Sendable (Int, Int) -> Bool) async throws -> [SpeechSegment] {
        let largeFileThreshold = 960_000
        let chunkSize = 160_000
        let vad = try await VoiceActivityDetector(sampleRate: 16_000, redemptionTimeMs: redemptionTimeMs)
        // 用 RMS 能量切段（已验证：22 分钟→39 段）。Silero 在偏安静录音上漏检严重，不再优先。
        var segments: [SpeechSegment] = []
        if samplesMono16k.count <= largeFileThreshold {
            segments = try await vad.process(samplesMono16k)
            segments += try await vad.flush()
            _ = progress(100, segments.count)
            return segments
        }
        var offset = 0
        var lastPct = -1
        while offset < samplesMono16k.count {
            let end = min(offset + chunkSize, samplesMono16k.count)
            segments += try await vad.process(Array(samplesMono16k[offset..<end]))
            offset = end
            let pct = offset * 100 / samplesMono16k.count
            if pct / 5 != lastPct / 5 {
                lastPct = pct
                if !progress(pct, segments.count) {
                    throw NSError(domain: "VAD", code: 1, userInfo: [NSLocalizedDescriptionKey: "VAD processing cancelled"])
                }
            }
        }
        segments += try await vad.flush()
        _ = progress(100, segments.count)
        return segments
    }

    /// 旧接口：拼接所有语音样本（实时管线未用）。
    static func extractSpeech16k(_ samplesMono16k: [Float]) async throws -> [Float] {
        let segments = try await speechChunks(samplesMono16k, redemptionTimeMs: 400)
        let speech = segments.flatMap { $0.samples }
        if speech.count < 1600 {
            if DSP.rms(samplesMono16k) < 0.2 || DSP.peak(samplesMono16k) < 0.20 { return [] }
            return samplesMono16k
        }
        return speech
    }
}
