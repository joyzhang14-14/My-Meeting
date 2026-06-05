import Foundation
import OSLog

/// 转录任务类型（auto-translate = translate + nil language）。
enum TranscriptionTask: Sendable {
    case transcribe
    case translate
}

/// 转录服务（§9 落地具体引擎；此处为占位骨架，供 §7 录音编排调用）。
/// 按 transcript_settings.provider 分发到 whisper/parakeet/qwen3-asr/canary/云端流式。
actor TranscriptionService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "transcription")
    private var prewarmed = false

    init() {}

    /// 首启/OS 升级后预热（WhisperKit prewarm）。§9 接入真实引擎。
    func prewarm() async throws {
        prewarmed = true
    }

    /// 录音开始前校验模型就绪。占位：总是通过（§9 接入真实校验）。
    func validateModelReady() async throws {}

    /// 转录一段 16k mono 样本 → TranscriptSegment 列表。占位返回 []（§9 接入引擎）。
    func transcribe(_ samples: [Float], language: String?, task: TranscriptionTask) async throws -> [TranscriptSegment] {
        []
    }

    /// 卸载当前模型（停录时按 provider 调用）。占位。
    func unloadModel() async {}
}
