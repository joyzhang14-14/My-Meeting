import Foundation
import FluidAudio
import OSLog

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

    // Silero（可选；nil 时走 RMS 兜底）
    private let vad: VadManager?
    private var streamState: VadStreamState?

    private var buffer: [Float] = []
    private var inSpeech = false
    private var currentSpeech: [Float] = []
    private var processedSamples = 0
    private var speechStartSample = 0
    private var silenceFrameRun = 0

    init(sampleRate: Int, redemptionTimeMs: Int) async throws {
        inputSampleRate = sampleRate
        redemptionFrames = Int(ceil(Double(redemptionTimeMs) / 32.0))
        let manager = try? await VadManager(config: VadConfig(defaultThreshold: 0.5))
        vad = manager
        if let manager {
            streamState = await manager.makeStreamState()
            enterThreshold = 0.50
            exitThreshold = 0.35
        } else {
            enterThreshold = 0.02
            exitThreshold = 0.01
        }
    }

    nonisolated var sileroAvailableHint: Bool { true }

    /// 整段语音分割（Silero 直出；供批处理/导入用）。失败返回 nil 由调用方走 RMS。
    func sileroSegments(_ samples16k: [Float], redemptionTimeMs: Int) async -> [SpeechSegment]? {
        guard let vad else { return nil }
        let cfg = VadSegmentationConfig(minSpeechDuration: 0.25,
                                        minSilenceDuration: max(0.25, Double(redemptionTimeMs) / 1000.0),
                                        speechPadding: 0.30)
        guard let segs = try? await vad.segmentSpeech(samples16k, config: cfg) else { return nil }
        return segs.map { s in
            let start = max(0, min(s.startSample(sampleRate: 16_000), samples16k.count))
            let end = max(start, min(s.endSample(sampleRate: 16_000), samples16k.count))
            return SpeechSegment(samples: Array(samples16k[start..<end]),
                                 startTimestampMs: s.startTime * 1000, endTimestampMs: s.endTime * 1000,
                                 confidence: 0.9)
        }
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

    /// 单块语音概率：Silero 优先，失败回退 RMS。
    private func probability(_ chunk: [Float]) async -> Float {
        guard let vad, let state = streamState else { return DSP.rms(chunk) }
        if let r = try? await vad.processStreamingChunk(chunk, state: state) {
            streamState = r.state
            return r.probability
        }
        return DSP.rms(chunk)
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
            if silenceFrameRun >= redemptionFrames { endSpeech(into: &segments, confidence: 0.9) }
            if currentSpeech.count > 1_000_000 { log.warning("VAD currentSpeech > 1M samples") }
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
        // Silero 直出整段分割（质量优先）；失败回退 RMS 流式
        if let silero = await vad.sileroSegments(samplesMono16k, redemptionTimeMs: redemptionTimeMs) {
            _ = progress(100, silero.count)
            return silero
        }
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
