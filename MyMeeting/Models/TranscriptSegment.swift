import Foundation

/// 转录引擎的统一瞬时输出（§9.1.1 契约 + id 供 UI Identifiable）。
/// 与持久层 `Transcript` Record 是两个类型：前者瞬时，后者落库。
struct TranscriptSegment: Identifiable, Sendable, Hashable {
    var id = UUID()
    var text: String
    var audioStartTime: Double    // 距录音起点秒（回放同步）
    var audioEndTime: Double
    var duration: Double          // = end - start
    var speaker: String?          // "mic" | "system"（上游填）
    var confidence: Float?        // nil 表示该引擎不给置信度

    init(text: String, audioStartTime: Double, audioEndTime: Double, duration: Double,
         speaker: String? = nil, confidence: Float? = nil) {
        self.text = text
        self.audioStartTime = audioStartTime
        self.audioEndTime = audioEndTime
        self.duration = duration
        self.speaker = speaker
        self.confidence = confidence
    }
}
