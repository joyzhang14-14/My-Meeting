import Foundation
import OSLog

/// 核心管线：混音 + VAD 分发（actor 单消费者）。对应 pipeline.rs。
actor AudioPipeline {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.pipeline")
    private var ringBuffer: AudioMixerRingBuffer
    private let mixer: ProfessionalAudioMixer
    private let vad: VoiceActivityDetector
    private let sampleRate: Int
    private var chunkIDCounter: UInt64 = 0
    private var processedChunks: UInt64 = 0
    private var metricsBatcher: AudioMetricsBatcher?

    private let inputStream: AsyncStream<AudioChunk>
    private let transcriptionContinuation: AsyncStream<AudioChunk>.Continuation
    private var recordingContinuation: AsyncStream<AudioChunk>.Continuation?

    init(inputStream: AsyncStream<AudioChunk>,
         transcriptionContinuation: AsyncStream<AudioChunk>.Continuation,
         sampleRate: Int,
         targetChunkDurationMs: Int,
         micDeviceName: String,
         micDeviceKind: InputDeviceKind,
         systemDeviceName: String,
         systemDeviceKind: InputDeviceKind) async throws {
        self.inputStream = inputStream
        self.transcriptionContinuation = transcriptionContinuation
        self.sampleRate = sampleRate
        self.ringBuffer = AudioMixerRingBuffer(sampleRate: sampleRate)
        self.mixer = ProfessionalAudioMixer(sampleRate: sampleRate)
        self.vad = try await VoiceActivityDetector(sampleRate: sampleRate, redemptionTimeMs: 400)
        self.metricsBatcher = AudioMetricsBatcher()
    }

    func attachRecordingSink(_ c: AsyncStream<AudioChunk>.Continuation?) {
        recordingContinuation = c
    }

    func run() async {
        for await chunk in inputStream {
            if chunk.chunkID >= UInt64.max - 10 {        // flush 哨兵
                await flushRemainingAudio()
                continue
            }
            processedChunks += 1
            let durationMs = chunk.sampleRate > 0 ? Double(chunk.samples.count) / Double(chunk.sampleRate) * 1000 : 0
            await metricsBatcher?.addMetric(chunkID: chunk.chunkID, sampleCount: chunk.samples.count,
                                            durationMs: durationMs, averageLevel: DSP.rms(chunk.samples))
            ringBuffer.addSamples(chunk.deviceType, chunk.samples)
            while ringBuffer.canMix() {
                guard let (micWin, sysWin) = ringBuffer.extractWindow() else { break }
                let mixed = mixer.mixWindow(micWin, sysWin)
                if processedChunks % 30 == 0 {
                    log.notice("DIAG alive: mixedRms=\(DSP.rms(mixed)) micRms=\(DSP.rms(micWin)) sysRms=\(DSP.rms(sysWin))")
                }
                // 转录路径：VAD 过滤
                if let segments = try? await vad.process(mixed) {
                    if !segments.isEmpty { log.notice("DIAG pipeline: VAD produced \(segments.count) segs (mixed rms=\(DSP.rms(mixed)))") }
                    for seg in segments where seg.samples.count >= 800 {
                        transcriptionContinuation.yield(AudioChunk(
                            samples: seg.samples, sampleRate: 16_000,
                            timestamp: seg.startTimestampMs / 1000,
                            chunkID: chunkIDCounter, deviceType: .microphone))
                        chunkIDCounter += 1
                    }
                }
                // 录音路径：完整混音
                recordingContinuation?.yield(AudioChunk(
                    samples: mixed, sampleRate: sampleRate,
                    timestamp: chunk.timestamp, chunkID: chunkIDCounter, deviceType: .microphone))
            }
        }
        await flushRemainingAudio()
    }

    private func flushRemainingAudio() async {
        guard let segments = try? await vad.flush() else { return }
        for seg in segments where seg.samples.count >= 800 {
            transcriptionContinuation.yield(AudioChunk(
                samples: seg.samples, sampleRate: 16_000,
                timestamp: seg.startTimestampMs / 1000,
                chunkID: chunkIDCounter, deviceType: .microphone))
            chunkIDCounter += 1
        }
    }
}

/// 编排者：建通道、起任务、停任务、flush。
actor AudioPipelineManager {
    private var pipelineTask: Task<Void, Never>?
    private var inputContinuation: AsyncStream<AudioChunk>.Continuation?
    private var pipeline: AudioPipeline?

    init() {}

    /// 返回「捕获→管线」入口 continuation（§5 用它 yield 每个 chunk）。
    func start(transcriptionContinuation: AsyncStream<AudioChunk>.Continuation,
               targetChunkDurationMs: Int,
               sampleRate: Int,
               recordingContinuation: AsyncStream<AudioChunk>.Continuation?,
               micDeviceName: String, micDeviceKind: InputDeviceKind,
               systemDeviceName: String, systemDeviceKind: InputDeviceKind)
        async throws -> AsyncStream<AudioChunk>.Continuation {
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        inputContinuation = continuation
        let p = try await AudioPipeline(
            inputStream: stream, transcriptionContinuation: transcriptionContinuation,
            sampleRate: sampleRate, targetChunkDurationMs: targetChunkDurationMs,
            micDeviceName: micDeviceName, micDeviceKind: micDeviceKind,
            systemDeviceName: systemDeviceName, systemDeviceKind: systemDeviceKind)
        await p.attachRecordingSink(recordingContinuation)
        pipeline = p
        pipelineTask = Task { await p.run() }
        return continuation
    }

    func stop() async {
        inputContinuation?.finish()
        await pipelineTask?.value
        pipelineTask = nil
        pipeline = nil
    }

    /// 哨兵 flush（消除关机延迟）。
    func forceFlushAndStop() async {
        inputContinuation?.yield(AudioChunk(samples: [], sampleRate: 16_000, timestamp: 0,
                                            chunkID: UInt64.max, deviceType: .microphone))
        try? await Task.sleep(for: .milliseconds(20))
        for i in 0..<3 {
            inputContinuation?.yield(AudioChunk(samples: [], sampleRate: 16_000, timestamp: 0,
                                                chunkID: UInt64.max - UInt64(i), deviceType: .microphone))
        }
        try? await Task.sleep(for: .milliseconds(10))
        await stop()
    }
}
