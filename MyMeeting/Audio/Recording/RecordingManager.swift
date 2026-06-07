import Foundation
import OSLog

struct ShutdownProgress: Sendable { var stage: String; var message: String; var progress: Int }

/// 高层录音编排：聚合状态/捕获/管线/保存器/监控，提供 start/stop/pause/resume。
actor RecordingManager {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "recording.manager")
    private static let pipelineSampleRate = 48_000   // 采集48k(原生直通,已证可采到声) → VAD内部降16k喂引擎

    private let state = RecordingState()
    private let captureService = AudioCaptureService()
    private let pipelineManager = AudioPipelineManager()
    private let saver = RecordingSaver()
    private let transcription: TranscriptionService
    private var deviceMonitor: AudioDeviceMonitor?
    private weak var stateModel: RecordingStateModel?

    private var transcriptionTask: Task<Void, Never>?
    private var seqCounter: UInt64 = 0
    private var activeEngine: (any TranscriptionEngine)?
    private var activeLanguage: String?
    private var activeTask: TranscriptionTask = .transcribe
    private var activeMicEnabled = true          // 仅录系统声音(micEnabled=false)时段标 system 而非 mic
    private var streamingEngine: (any StreamingTranscriptionEngine)?   // §12 云端流式
    private var streamConsumeTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?        // 卡死自检
    private var lastChunkAt: Double = 0                 // 最近一次收到音频块的 uptime

    init(stateModel: RecordingStateModel, transcription: TranscriptionService) {
        self.stateModel = stateModel
        self.transcription = transcription
    }

    // MARK: - start

    func start(mic: AudioDevice?, system: AudioDevice?, micEnabled: Bool = true, systemEnabled: Bool = true,
               meetingName: String?, language: String? = nil, task: TranscriptionTask = .transcribe) async throws {
        guard await !state.isRecording else { throw AudioError.configurationError }
        activeLanguage = language
        activeTask = task
        // 云端流式 vs 本地批量分流（§12）
        if let (eng, cfg) = await transcription.makeStreamingEngine(language: language) {
            try await eng.connect(config: cfg)
            streamingEngine = eng
            startStreamConsume(eng)
        } else {
            activeEngine = try await transcription.resolveEngine()
        }

        let prefs = RecordingPreferences.load()
        let deviceService = AudioDeviceService()

        // 设备解析（蓝牙回退）。micEnabled/systemEnabled=false → 该源为 Off（nil），不录。
        let (fbMic, fbSys) = (try? DeviceFallback().safeRecordingDevices()) ?? (nil, nil)
        let micDevice: AudioDevice? = micEnabled
            ? (mic
                ?? prefs.preferredMicDevice.flatMap { name in (try? deviceService.availableDevices())?.first { $0.name == name && $0.deviceType == .input } }
                ?? fbMic
                ?? (try? DefaultDevices.defaultInputDevice()))
            : nil
        let sysDevice: AudioDevice? = systemEnabled
            ? (system
                ?? prefs.preferredSystemDevice.flatMap { name in (try? deviceService.availableDevices())?.first { $0.name == name && $0.deviceType == .output } }
                ?? fbSys)
            : nil
        guard micDevice != nil || sysDevice != nil else { throw AudioError.configurationError }   // 至少一个声源
        activeMicEnabled = micDevice != nil   // 段标签依据：无麦克风→只系统声音

        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let effectiveName = meetingName ?? "Meeting \(df.string(from: Date()))"
        await saver.setMeetingName(effectiveName)

        let micKind = micDevice.map { InputDeviceKind.detect(deviceName: $0.name, bufferSize: 512, sampleRate: 48_000) } ?? .unknown
        let sysName = sysDevice?.name ?? "No System Audio"
        let sysKind = sysDevice.map { InputDeviceKind.detect(deviceName: $0.name, bufferSize: 512, sampleRate: 48_000) } ?? .unknown
        await saver.setDeviceInfo(mic: micDevice?.name, system: sysDevice?.name)

        // 录音落盘通道（录音路径写入端）
        let recordingContinuation = try await saver.startAccumulation(autoSave: prefs.autoSave)

        // 转录通道
        let (transcriptionStream, txContinuation) = AsyncStream<AudioChunk>.makeStream()
        await state.setAudioContinuation(txContinuation)

        try await state.startRecording()
        if let micDevice { await state.setMicrophoneDevice(micDevice) }
        if let sysDevice { await state.setSystemDevice(sysDevice) }

        let model = stateModel
        await state.setErrorCallback { error in
            Task { @MainActor in model?.lastErrorMessage = error.userMessage }
        }

        // 启动管线 → 返回捕获入口
        let pipelineInput = try await pipelineManager.start(
            transcriptionContinuation: txContinuation,
            targetChunkDurationMs: 0,
            sampleRate: Self.pipelineSampleRate,
            recordingContinuation: recordingContinuation,
            micDeviceName: micDevice?.name ?? "No Microphone", micDeviceKind: micKind,
            systemDeviceName: sysName, systemDeviceKind: sysKind)

        try? await Task.sleep(for: .milliseconds(50))

        // 启动捕获（送原始块给管线）
        try await captureService.startStreams(mic: micDevice, system: sysDevice,
                                              micEnabled: micEnabled, systemEnabled: systemEnabled, sink: pipelineInput)

        // 热插拔监控（失败仅 warn）
        let monitor = AudioDeviceMonitor()
        deviceMonitor = monitor
        try? monitor.startMonitoring(microphone: micDevice, systemAudio: sysDevice)

        // 转录消费任务
        startTranscriptionConsume(transcriptionStream)
        startWatchdog()   // 卡死自检

        await MainActor.run {
            model?.recordStartUptime = ProcessInfo.processInfo.systemUptime
            model?.pausedAccum = 0
            model?.phase = .recording
            model?.meetingName = effectiveName
            model?.liveSegments = []
        }
    }

    // MARK: - stop

    @discardableResult
    func stop() async throws -> (folderURL: URL?, meetingName: String?) {
        guard await state.isRecording else { return (nil, nil) }
        watchdogTask?.cancel(); watchdogTask = nil
        let activeDuration = await state.getActiveRecordingDuration()

        await stopStreamsAndForceFlush()
        transcriptionTask?.cancel(); transcriptionTask = nil

        if let se = streamingEngine { await se.finish() }
        streamConsumeTask?.cancel(); streamConsumeTask = nil
        streamingEngine = nil
        await transcription.unloadCurrent()
        activeEngine = nil
        let m = stateModel
        await MainActor.run { m?.activePartial = nil }

        let folder = await saver.getMeetingFolder()
        let name = await saver.getMeetingName()
        _ = try? await saver.stopAndSave(recordingDuration: activeDuration)

        let model = stateModel
        await MainActor.run {
            model?.phase = .idle
            model?.elapsed = 0
            model?.meetingFolderURL = folder
        }
        return (folder, name)
    }

    /// 卡死自检：录音中若 >15s 没收到音频块，记录并提示（采集可能被系统/权限掐断）。
    private func startWatchdog() {
        watchdogTask?.cancel()
        lastChunkAt = ProcessInfo.processInfo.systemUptime
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { break }
                await self.checkStall()
            }
        }
    }

    private func checkStall() async {
        guard await state.isRecording, !(await state.isPaused) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard lastChunkAt > 0, now - lastChunkAt > 15 else { return }
        let idle = Int(now - lastChunkAt)
        log.warning("audio stalled: no chunks for \(idle)s")
        let m = stateModel
        await MainActor.run { m?.lastErrorMessage = "Audio stalled — check microphone/permissions." }
        lastChunkAt = now   // 防止反复刷
    }

    private func stopStreamsAndForceFlush() async {
        watchdogTask?.cancel(); watchdogTask = nil
        if let monitor = deviceMonitor { await monitor.stopMonitoring() }
        deviceMonitor = nil
        await state.stopRecording()
        await captureService.stopStreams()
        await pipelineManager.forceFlushAndStop()
        await state.cleanup()
    }

    func cleanupWithoutSave() async {
        watchdogTask?.cancel(); watchdogTask = nil
        transcriptionTask?.cancel(); transcriptionTask = nil
        if let monitor = deviceMonitor { await monitor.stopMonitoring() }
        deviceMonitor = nil
        await captureService.stopStreams()
        await state.cleanup()
        let model = stateModel
        await MainActor.run { model?.phase = .idle }
    }

    // MARK: - pause / resume

    func pause() async throws {
        guard await state.isRecording else { throw AudioError.configurationError }
        try await state.pauseRecording()
        await captureService.setPaused(true)
        let model = stateModel
        await MainActor.run { model?.pauseStartUptime = ProcessInfo.processInfo.systemUptime; model?.phase = .paused }
    }

    func resume() async throws {
        guard await state.isRecording else { throw AudioError.configurationError }
        try await state.resumeRecording()
        await captureService.setPaused(false)
        let model = stateModel
        await MainActor.run {
            if let m = model { m.pausedAccum += ProcessInfo.processInfo.systemUptime - m.pauseStartUptime }
            model?.phase = .recording
        }
    }

    // MARK: - 查询

    var isRecording: Bool { get async { await state.isRecording } }
    var isPaused: Bool { get async { await state.isPaused } }
    var isActive: Bool { get async { await state.isActive } }
    func getRecordingDuration() async -> Double? { await state.getRecordingDuration() }
    func getActiveRecordingDuration() async -> Double? { await state.getActiveRecordingDuration() }
    func getMeetingFolder() async -> URL? { await saver.getMeetingFolder() }
    func getMeetingName() async -> String? { await saver.getMeetingName() }
    func currentState() async -> RecordingStateModel.Phase {
        if await state.isPaused { return .paused }
        if await state.isRecording { return .recording }
        return .idle
    }

    // MARK: - 无头自测：实时管线（跳过麦克风采集，直接喂音频走真实 live 路径）

    private actor TextBox { var t: [String] = []; func add(_ s: String) { t.append(s) }; func all() -> [String] { t } }

    /// 验证「实时」转录链路：把 48k 音频按 100ms 块喂进真实 AudioPipeline（流式 VAD → 引擎），
    /// 返回转写文本。证明 live 路径（非导入 speechChunks）能出字。
    func selfTestLivePipeline(samples48k: [Float], language: String?) async -> [String] {
        activeLanguage = language
        activeTask = .transcribe
        do { activeEngine = try await transcription.resolveEngine() }
        catch { return ["resolveEngine failed: \(error.localizedDescription)"] }

        let (txStream, txCont) = AsyncStream<AudioChunk>.makeStream()
        let input: AsyncStream<AudioChunk>.Continuation
        do {
            input = try await pipelineManager.start(
                transcriptionContinuation: txCont, targetChunkDurationMs: 0, sampleRate: 48_000,
                recordingContinuation: nil,
                micDeviceName: "selftest", micDeviceKind: .unknown,
                systemDeviceName: "none", systemDeviceKind: .unknown)
        } catch { return ["pipeline start failed: \(error.localizedDescription)"] }

        let box = TextBox()
        let consume = Task { [weak self] in
            for await chunk in txStream {
                guard let self, let eng = await self.activeEngine else { continue }
                let lang = await self.activeLanguage
                if let segs = try? await eng.transcribe(chunk.samples, language: lang, task: .transcribe) {
                    for s in segs where !s.text.isEmpty { await box.add(s.text) }
                }
            }
        }
        var i = 0
        while i < samples48k.count {
            let end = min(i + 4800, samples48k.count)
            input.yield(AudioChunk(samples: Array(samples48k[i..<end]), sampleRate: 48_000,
                                   timestamp: Double(i) / 48_000, chunkID: UInt64(i / 4800), deviceType: .microphone))
            i = end
        }
        input.finish()
        await pipelineManager.forceFlushAndStop()   // flush VAD 尾段
        try? await Task.sleep(for: .seconds(20))     // 等引擎逐段转写完
        consume.cancel()
        return await box.all()
    }

    // MARK: - 内部

    private func startTranscriptionConsume(_ stream: AsyncStream<AudioChunk>) {
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            for await chunk in stream {
                await self.handleTranscription(chunk)
            }
        }
    }

    /// 消费云端流式 segments：partial 仅更新 UI 活跃段；final 落库 + 进 liveSegments（§12.6/T-08）。
    private func startStreamConsume(_ engine: any StreamingTranscriptionEngine) {
        let model = stateModel
        streamConsumeTask = Task { [weak self] in
            for await seg in engine.segments {
                guard let self else { break }
                if seg.kind == .partial {
                    await MainActor.run { model?.activePartial = seg.text }
                    continue
                }
                await MainActor.run { model?.activePartial = nil }
                await self.appendFinalStreamSegment(seg)
            }
        }
    }

    private func appendFinalStreamSegment(_ seg: StreamSegment) async {
        seqCounter += 1
        let saved = SavedTranscriptSegment(
            id: UUID().uuidString, text: seg.text, audioStartTime: seg.audioStartTime,
            audioEndTime: seg.audioEndTime, duration: max(0, seg.audioEndTime - seg.audioStartTime),
            displayTime: "[\(Self.mmss(seg.audioStartTime))]", confidence: Float(seg.confidence ?? 0), sequenceID: seqCounter)
        await saver.addTranscriptSegment(saved)
        let ui = TranscriptSegment(text: seg.text, audioStartTime: seg.audioStartTime,
                                   audioEndTime: seg.audioEndTime, duration: max(0, seg.audioEndTime - seg.audioStartTime),
                                   speaker: seg.speaker ?? (activeMicEnabled ? "mic" : "system"), confidence: seg.confidence.map(Float.init))
        let model = stateModel
        await MainActor.run { model?.liveSegments.append(ui) }
    }

    private func handleTranscription(_ chunk: AudioChunk) async {
        lastChunkAt = ProcessInfo.processInfo.systemUptime   // 看门狗心跳
        // 云端流式：推 PCM16，结果经 segments 流回（startStreamConsume）
        if let se = streamingEngine {
            await se.push(pcm16: pcm16Data(from: chunk.samples))
            return
        }
        guard let engine = activeEngine else { return }
        let segs = (try? await engine.transcribe(chunk.samples, language: activeLanguage, task: activeTask)) ?? []
        for seg in segs {
            seqCounter += 1
            let seq = seqCounter
            // 引擎返回段相对时间 → 偏移到录音相对时间（加 chunk.timestamp）
            let start = chunk.timestamp + seg.audioStartTime
            let end = chunk.timestamp + seg.audioEndTime
            let saved = SavedTranscriptSegment(
                id: seg.id.uuidString, text: seg.text, audioStartTime: start, audioEndTime: end,
                duration: seg.duration, displayTime: "[\(Self.mmss(start))]",
                confidence: seg.confidence ?? 0, sequenceID: seq)
            await saver.addTranscriptSegment(saved)
            var uiSeg = seg
            uiSeg.audioStartTime = start
            uiSeg.audioEndTime = end
            uiSeg.speaker = activeMicEnabled ? "mic" : "system"   // DATA-SPEAKER：混音单流约定标 mic（仅系统声音时标 system）
            let model = stateModel
            await MainActor.run { model?.liveSegments.append(uiSeg) }
        }
    }

    // 计时器已由 UI 层 TimelineView(ElapsedClock) 自驱，读 recordStartUptime/pausedAccum 即可，
    // 不再需要后台 Task 每秒写 model.elapsed（那会被推理饿死 + 触发整页重渲染）。

    private static func mmss(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%02d:%02d", t / 60, t % 60)
    }
}
