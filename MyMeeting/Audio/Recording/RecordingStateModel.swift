import Foundation
import Observation

struct TranscriptionStatus: Sendable {
    var chunksInQueue: Int = 0
    var isProcessing: Bool = false
    var lastActivityMs: UInt64 = 0
}

/// UI 镜像（对应 RecordingStateContext）。RecordingState(actor) 是真相源，本模型供 UI 读取/绑定。
@MainActor @Observable
final class RecordingStateModel {
    enum Phase: Sendable { case idle, recording, paused }
    var phase: Phase = .idle
    var elapsed: TimeInterval = 0
    // 计时器在 MainActor 上自算（systemUptime），不依赖会被转写推理饿死的协作线程池/state actor。
    var recordStartUptime: Double = 0
    var pausedAccum: Double = 0
    var pauseStartUptime: Double = 0
    var meetingName: String?
    var meetingFolderURL: URL?
    var isReconnecting = false
    var lastErrorMessage: String?
    var transcriptionStatus = TranscriptionStatus()
    /// 实时 transcript 段（录音中追加，UI 显示）。
    var liveSegments: [TranscriptSegment] = []
    /// 云端流式中间结果（partial，非落库，被后续整体替换）。§12/T-08。
    var activePartial: String?

    var isRecording: Bool { phase != .idle }
    var isPaused: Bool { phase == .paused }
}
