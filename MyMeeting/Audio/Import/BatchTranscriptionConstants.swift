import Foundation

enum BatchTranscriptionConstants {
    /// AVFoundation 原生可解格式（删除 mkv/webm/wma 的 FFmpeg-only 格式）。
    static let audioExtensions: [String] = ["mp4", "m4a", "wav", "mp3", "flac", "aac", "ogg"]
    static let vadRedemptionTimeMs: UInt32 = 2000          // 批处理 VAD 救赎时间
    static let maxFileSizeBytes: UInt64 = 20 * 1024 * 1024 * 1024
    static let maxSegmentSamples: Int = 25 * 16_000        // 25 秒 @16kHz
    static let whisperSampleRate: Int = 16_000
    static let defaultWhisperModel = "openai_whisper-large-v3_turbo_954MB"
    static let defaultParakeetModel = "parakeet-tdt-0.6b-v3-int8"
}
