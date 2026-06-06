import Foundation
import OSLog

struct ShutdownProgress: Sendable { var stage: String; var message: String; var progress: Int }

/// 高层录音编排：聚合状态/捕获/管线/保存器/监控，提供 start/stop/pause/resume。
actor RecordingManager {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "recording.manager")
    private static let pipelineSampleRate = 16_000

    private let state = RecordingState()
    private let captureService = AudioCaptureService()
    private let pipelineManager = AudioPipelineManager()
    private let saver = RecordingSaver()
    private let transcription: TranscriptionService
    private var deviceMonitor: AudioDeviceMonitor?
    private weak var stateModel: RecordingStateModel?

    private var transcriptionTask: Task<Void, Never>?
    private var elapsedTask: Task<Void, Never>?
    private var seqCounter: UInt64 = 0
    private var activeEngine: (any TranscriptionEngine)?
    private var activeLanguage: String?
    private var activeTask: TranscriptionTask = .transcribe

    init(stateModel: RecordingStateModel, transcription: TranscriptionService) {
        self.stateModel = stateModel
        self.transcription = transcription
    }

    // MARK: - start

    func start(mic: AudioDevice?, system: AudioDevice?, meetingName: String?,
               language: String? = nil, task: TranscriptionTask = .transcribe) async throws {
        guard await !state.isRecording else { throw AudioError.configurationError }
        activeLanguage = language
        activeTask = task
        activeEngine = try await transcription.resolveEngine()

        let prefs = RecordingPreferences.load()
        let deviceService = AudioDeviceService()

        // 设备解析（蓝牙回退）
        let (fbMic, fbSys) = (try? DeviceFallback().safeRecordingDevices()) ?? (nil, nil)
        let micDevice = mic
            ?? prefs.preferredMicDevice.flatMap { name in (try? deviceService.availableDevices())?.first { $0.name == name && $0.deviceType == .input } }
            ?? fbMic
            ?? (try? DefaultDevices.defaultInputDevice())
        guard let micDevice else { throw AudioError.configurationError }
        let sysDevice = system
            ?? prefs.preferredSystemDevice.flatMap { name in (try? deviceService.availableDevices())?.first { $0.name == name && $0.deviceType == .output } }
            ?? fbSys

        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let effectiveName = meetingName ?? "Meeting \(df.string(from: Date()))"
        await saver.setMeetingName(effectiveName)

        let micKind = InputDeviceKind.detect(deviceName: micDevice.name, bufferSize: 512, sampleRate: 48_000)
        let sysName = sysDevice?.name ?? "No System Audio"
        let sysKind = sysDevice.map { InputDeviceKind.detect(deviceName: $0.name, bufferSize: 512, sampleRate: 48_000) } ?? .unknown
        await saver.setDeviceInfo(mic: micDevice.name, system: sysDevice?.name)

        // 录音落盘通道（录音路径写入端）
        let recordingContinuation = try await saver.startAccumulation(autoSave: prefs.autoSave)

        // 转录通道
        let (transcriptionStream, txContinuation) = AsyncStream<AudioChunk>.makeStream()
        await state.setAudioContinuation(txContinuation)

        try await state.startRecording()
        await state.setMicrophoneDevice(micDevice)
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
            micDeviceName: micDevice.name, micDeviceKind: micKind,
            systemDeviceName: sysName, systemDeviceKind: sysKind)

        try? await Task.sleep(for: .milliseconds(50))

        // 启动捕获（送原始块给管线）
        try await captureService.startStreams(mic: micDevice, system: sysDevice, sink: pipelineInput)

        // 热插拔监控（失败仅 warn）
        let monitor = AudioDeviceMonitor()
        deviceMonitor = monitor
        try? monitor.startMonitoring(microphone: micDevice, systemAudio: sysDevice)

        // 转录消费任务
        startTranscriptionConsume(transcriptionStream)
        startElapsedTimer()

        await MainActor.run {
            model?.phase = .recording
            model?.meetingName = effectiveName
            model?.liveSegments = []
        }
    }

    // MARK: - stop

    @discardableResult
    func stop() async throws -> (folderURL: URL?, meetingName: String?) {
        guard await state.isRecording else { return (nil, nil) }
        let activeDuration = await state.getActiveRecordingDuration()

        await stopStreamsAndForceFlush()
        transcriptionTask?.cancel(); transcriptionTask = nil
        elapsedTask?.cancel(); elapsedTask = nil

        await transcription.unloadCurrent()
        activeEngine = nil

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

    private func stopStreamsAndForceFlush() async {
        if let monitor = deviceMonitor { await monitor.stopMonitoring() }
        deviceMonitor = nil
        await state.stopRecording()
        await captureService.stopStreams()
        await pipelineManager.forceFlushAndStop()
        await state.cleanup()
    }

    func cleanupWithoutSave() async {
        transcriptionTask?.cancel(); transcriptionTask = nil
        elapsedTask?.cancel(); elapsedTask = nil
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
        await MainActor.run { model?.phase = .paused }
    }

    func resume() async throws {
        guard await state.isRecording else { throw AudioError.configurationError }
        try await state.resumeRecording()
        await captureService.setPaused(false)
        let model = stateModel
        await MainActor.run { model?.phase = .recording }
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

    // MARK: - 内部

    private func startTranscriptionConsume(_ stream: AsyncStream<AudioChunk>) {
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            for await chunk in stream {
                await self.handleTranscription(chunk)
            }
        }
    }

    private func handleTranscription(_ chunk: AudioChunk) async {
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
            uiSeg.speaker = "mic"   // DATA-SPEAKER：混音单流约定标 mic（落库 speaker 非空）
            let model = stateModel
            await MainActor.run { model?.liveSegments.append(uiSeg) }
        }
    }

    private func startElapsedTimer() {
        elapsedTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let d = await self.state.getActiveRecordingDuration() ?? 0
                let model = await self.stateModel
                await MainActor.run { model?.elapsed = d }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private static func mmss(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%02d:%02d", t / 60, t % 60)
    }
}
