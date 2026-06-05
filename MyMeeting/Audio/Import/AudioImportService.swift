import Foundation
import GRDB
import OSLog

/// 把外部音频文件导入为新会议（解码→VAD→逐段转录→落库）。对应 import.rs。
/// RetranscriptionService（对已有会议重转录）结构同构，基线暂未单建（见 BUILD-LOG）。
actor AudioImportService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.import")
    private var inProgressFlag = false
    private var currentTask: Task<Void, Never>?

    var isInProgress: Bool { inProgressFlag }

    nonisolated func validate(url: URL) -> Bool {
        BatchTranscriptionConstants.audioExtensions.contains(url.pathExtension.lowercased())
    }

    func cancel() { currentTask?.cancel() }

    /// 导入并返回新会议 id。progress: (0...100, 消息)。
    func start(sourceURL: URL, title: String?, engine: any TranscriptionEngine, dbPool: DatabasePool,
               language: String?, task taskKind: TranscriptionTask,
               progress: @escaping @Sendable (Int, String) -> Void) async throws -> String {
        guard !inProgressFlag else { throw AudioError.configurationError }
        inProgressFlag = true
        defer { inProgressFlag = false }

        progress(5, "Decoding audio")
        let samples = try AudioDecoder.decode16kMono(url: sourceURL)
        progress(20, "Detecting speech")
        let segments = try await VoiceActivityDetector.speechChunks(
            samples, redemptionTimeMs: Int(BatchTranscriptionConstants.vadRedemptionTimeMs))

        var out: [TranscriptSegment] = []
        let total = max(1, segments.count)
        for (i, seg) in segments.enumerated() {
            try Task.checkCancellation()
            let offset = seg.startTimestampMs / 1000
            let segs = (try? await engine.transcribe(seg.samples, language: language, task: taskKind)) ?? []
            for var s in segs {
                s.audioStartTime += offset
                s.audioEndTime += offset
                out.append(s)
            }
            progress(20 + i * 70 / total, "Transcribing \(i + 1)/\(total)")
        }

        progress(95, "Saving")
        let name = title ?? sourceURL.deletingPathExtension().lastPathComponent
        let meetingID = try await TranscriptRepository(dbPool: dbPool)
            .saveTranscript(meetingTitle: name, segments: out, folderPath: nil)
        progress(100, "Done")
        return meetingID
    }
}
