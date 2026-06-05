import Foundation

struct RecordingStats: Sendable {
    var chunksProcessed: UInt64 = 0
    var totalDuration: Double = 0
    var lastActivity: Date?
}

enum RecordingStateError: Error, Sendable {
    case notIdle, notRecording, notPaused
}

/// 线程安全核心录音状态（状态机/错误熔断/时长）。三态：idle/recording/paused。
actor RecordingState {
    private var isRecordingFlag = false
    private var isPausedFlag = false
    private var isReconnectingFlag = false
    private var microphoneDevice: AudioDevice?
    private var systemDevice: AudioDevice?
    private var disconnectedDevice: (AudioDevice, DeviceMonitorType)?
    private var audioContinuation: AsyncStream<AudioChunk>.Continuation?
    private var errorCount: UInt32 = 0
    private var recoverableErrorCount: UInt32 = 0
    private var lastError: AudioError?
    private var errorCallback: (@Sendable (AudioError) -> Void)?
    private var stats = RecordingStats()
    private var recordingStart: Date?
    private var pauseStart: Date?
    private var totalPauseDuration: TimeInterval = 0

    init() {}

    // MARK: - 状态机

    func startRecording() throws {
        guard !isRecordingFlag else { throw RecordingStateError.notIdle }
        isRecordingFlag = true
        isPausedFlag = false
        recordingStart = Date()
        totalPauseDuration = 0
        errorCount = 0
        recoverableErrorCount = 0
    }

    func stopRecording() {
        isRecordingFlag = false
        isPausedFlag = false
        pauseStart = nil
        audioContinuation?.finish()
        audioContinuation = nil
        microphoneDevice = nil
        systemDevice = nil
        disconnectedDevice = nil
    }

    func pauseRecording() throws {
        guard isRecordingFlag, !isPausedFlag else { throw RecordingStateError.notRecording }
        isPausedFlag = true
        pauseStart = Date()
    }

    func resumeRecording() throws {
        guard isPausedFlag else { throw RecordingStateError.notPaused }
        if let ps = pauseStart { totalPauseDuration += Date().timeIntervalSince(ps) }
        pauseStart = nil
        isPausedFlag = false
    }

    var isRecording: Bool { isRecordingFlag }
    var isPaused: Bool { isPausedFlag }
    var isActive: Bool { isRecordingFlag && !isPausedFlag }

    // MARK: - 重连

    func startReconnecting(device: AudioDevice, type: DeviceMonitorType) {
        isReconnectingFlag = true
        disconnectedDevice = (device, type)
    }
    func stopReconnecting() { isReconnectingFlag = false }
    var isReconnecting: Bool { isReconnectingFlag }
    func getDisconnectedDevice() -> (AudioDevice, DeviceMonitorType)? { disconnectedDevice }

    // MARK: - 设备引用

    func setMicrophoneDevice(_ device: AudioDevice) { microphoneDevice = device }
    func setSystemDevice(_ device: AudioDevice) { systemDevice = device }
    func getMicrophoneDevice() -> AudioDevice? { microphoneDevice }
    func getSystemDevice() -> AudioDevice? { systemDevice }

    // MARK: - 管线通道

    func setAudioContinuation(_ c: AsyncStream<AudioChunk>.Continuation) { audioContinuation = c }

    func sendAudioChunk(_ chunk: AudioChunk) throws {
        guard !isPausedFlag else { return }                 // 暂停：静默丢弃
        guard let audioContinuation else { throw AudioError.channelClosed }
        audioContinuation.yield(chunk)
        stats.chunksProcessed += 1
        stats.lastActivity = Date()
    }

    // MARK: - 错误熔断

    func setErrorCallback(_ cb: @escaping @Sendable (AudioError) -> Void) { errorCallback = cb }

    func reportError(_ error: AudioError) {
        errorCount += 1
        lastError = error
        if error.isRecoverable {
            recoverableErrorCount += 1
            if recoverableErrorCount >= 10 { stopRecording() }
        } else {
            stopRecording()
        }
        if errorCount >= 15 { stopRecording() }
        errorCallback?(error)
    }

    var errorCountValue: UInt32 { errorCount }
    var recoverableErrorCountValue: UInt32 { recoverableErrorCount }
    func getLastError() -> AudioError? { lastError }
    var hasFatalError: Bool { (lastError.map { !$0.isRecoverable } ?? false) && errorCount > 0 }

    // MARK: - 统计/时长

    func getStats() -> RecordingStats { stats }
    func getRecordingDuration() -> Double? { recordingStart.map { Date().timeIntervalSince($0) } }
    func getActiveRecordingDuration() -> Double? {
        guard let rs = recordingStart else { return nil }
        var d = Date().timeIntervalSince(rs) - totalPauseDuration
        if let ps = pauseStart { d -= Date().timeIntervalSince(ps) }
        return max(0, d)
    }
    func getTotalPauseDuration() -> Double { totalPauseDuration }
    func getCurrentPauseDuration() -> Double? { pauseStart.map { Date().timeIntervalSince($0) } }

    func cleanup() {
        audioContinuation?.finish(); audioContinuation = nil
        isRecordingFlag = false; isPausedFlag = false; isReconnectingFlag = false
        microphoneDevice = nil; systemDevice = nil; disconnectedDevice = nil
        recordingStart = nil; pauseStart = nil; totalPauseDuration = 0
        errorCount = 0; recoverableErrorCount = 0; lastError = nil
        stats = RecordingStats()
    }
}
