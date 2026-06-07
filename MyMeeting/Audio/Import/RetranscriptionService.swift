import Foundation
import GRDB
import OSLog

/// 对已有会议用新引擎/语言重新转录、覆盖旧结果（§8.5）。结构同构 AudioImportService。
actor RetranscriptionService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.retranscribe")
    private var inProgressFlag = false
    var isInProgress: Bool { inProgressFlag }

    /// 找会议音频文件（§8.5.4）：{folderPath}/audio.caf。
    private func findAudioFile(folderPath: String?) -> URL? {
        guard let folderPath else { return nil }
        let url = URL(fileURLWithPath: folderPath).appendingPathComponent("audio.caf")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 重转录并覆盖写库。0 段语音视为错误（与 import 不同，§8.5）。
    func start(meetingID: String, dbPool: DatabasePool, engine: any TranscriptionEngine,
               language: String?, task taskKind: TranscriptionTask,
               progress: @escaping @Sendable (Int, String) -> Void) async throws {
        guard !inProgressFlag else { throw AudioError.configurationError }
        inProgressFlag = true
        defer { inProgressFlag = false }

        let meta = try await MeetingRepository(dbPool: dbPool).getMeetingMetadata(id: meetingID)
        guard let audio = findAudioFile(folderPath: meta?.folderPath) else {
            throw AudioError.noAudioFile   // 无音频文件不可重转录
        }
        progress(5, "Decoding audio")
        let samples = try AudioDecoder.decode16kMono(url: audio)
        progress(20, "Detecting speech")
        let segments = try await VoiceActivityDetector.speechChunks(
            samples, redemptionTimeMs: Int(BatchTranscriptionConstants.vadRedemptionTimeMs))
        guard !segments.isEmpty else { throw AudioError.noSpeechDetected }   // 0 段（如纯音乐被 Silero 过滤）

        var out: [TranscriptSegment] = []
        let total = max(1, segments.count)
        for (i, seg) in segments.enumerated() {
            try Task.checkCancellation()
            let offset = seg.startTimestampMs / 1000
            let segs = (try? await engine.transcribe(seg.samples, language: language, task: taskKind)) ?? []
            for var s in segs { s.audioStartTime += offset; s.audioEndTime += offset; out.append(s) }
            progress(20 + i * 70 / total, "Transcribing \(i + 1)/\(total)")
        }
        progress(95, "Saving")
        try await TranscriptRepository(dbPool: dbPool).replaceTranscripts(meetingID: meetingID, segments: out)
        progress(100, "Done")
    }
}
