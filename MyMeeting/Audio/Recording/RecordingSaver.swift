import Foundation
import OSLog

/// 磁盘转写段 DTO（transcripts.json，snake_case 键名照搬原文件）。
/// 注：与转录引擎输出 TranscriptSegment 区分（后者瞬时、可空字段）。
struct SavedTranscriptSegment: Codable, Sendable {
    var id: String
    var text: String
    var audioStartTime: Double
    var audioEndTime: Double
    var duration: Double
    var displayTime: String
    var confidence: Float
    var sequenceID: UInt64

    enum CodingKeys: String, CodingKey {
        case id, text
        case audioStartTime = "audio_start_time"
        case audioEndTime = "audio_end_time"
        case duration
        case displayTime = "display_time"
        case confidence
        case sequenceID = "sequence_id"
    }
}

struct DeviceInfo: Codable, Sendable {
    var microphone: String?
    var systemAudio: String?
    enum CodingKeys: String, CodingKey {
        case microphone
        case systemAudio = "system_audio"
    }
}

struct MeetingMetadata: Codable, Sendable {
    var version: String
    var meetingID: String?
    var meetingName: String?
    var createdAt: String
    var completedAt: String?
    var durationSeconds: Double?
    var devices: DeviceInfo
    var audioFile: String
    var transcriptFile: String
    var sampleRate: Int
    var status: String

    enum CodingKeys: String, CodingKey {
        case version
        case meetingID = "meeting_id"
        case meetingName = "meeting_name"
        case createdAt = "created_at"
        case completedAt = "completed_at"
        case durationSeconds = "duration_seconds"
        case devices
        case audioFile = "audio_file"
        case transcriptFile = "transcript_file"
        case sampleRate = "sample_rate"
        case status
    }
}

/// 会话落盘协调：metadata.json + transcripts.json + 委派 IncrementalSaver。
actor RecordingSaver {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.saver")
    private static let pipelineSampleRate = 48_000   // 采集48k(原生直通,已证可采到声) → VAD内部降16k喂引擎

    private var incrementalSaver: IncrementalSaver?
    private var meetingFolder: URL?
    private var meetingName: String?
    private var metadata: MeetingMetadata?
    private var transcriptSegments: [SavedTranscriptSegment] = []
    private var isSaving = false
    private var accumulationTask: Task<Void, Never>?
    private var deviceInfo = DeviceInfo(microphone: nil, systemAudio: nil)

    init() {}

    func setMeetingName(_ name: String?) { meetingName = name }

    func setDeviceInfo(mic: String?, system: String?) {
        deviceInfo = DeviceInfo(microphone: mic, systemAudio: system)
        if var m = metadata, let folder = meetingFolder {
            m.devices = deviceInfo
            metadata = m
            try? writeMetadata(folder: folder, metadata: m)
        }
    }

    /// 按 sequenceID upsert + 增量写盘。
    func addTranscriptSegment(_ segment: SavedTranscriptSegment) {
        if let idx = transcriptSegments.firstIndex(where: { $0.sequenceID == segment.sequenceID }) {
            transcriptSegments[idx] = segment
        } else {
            transcriptSegments.append(segment)
        }
        if let folder = meetingFolder { try? writeTranscriptsJSON(folder: folder) }
    }

    func addTranscriptChunk(_ text: String) {
        let seg = SavedTranscriptSegment(id: UUID().uuidString, text: text, audioStartTime: 0,
                                         audioEndTime: 0, duration: 0, displayTime: "[00:00]",
                                         confidence: 0, sequenceID: 0)
        addTranscriptSegment(seg)
    }

    /// 返回录音落盘通道入口 continuation（§6 管线录音路径写入端）。
    func startAccumulation(autoSave: Bool) throws -> AsyncStream<AudioChunk>.Continuation {
        try initializeMeetingFolder(meetingName: meetingName ?? "Meeting", createCheckpoints: autoSave)
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        isSaving = true
        accumulationTask = Task { [weak self] in
            for await chunk in stream {
                guard let self else { break }
                await self.consume(chunk, autoSave: autoSave)
            }
        }
        return continuation
    }

    private func consume(_ chunk: AudioChunk, autoSave: Bool) async {
        guard isSaving else { return }
        if autoSave, let saver = incrementalSaver {
            try? await saver.addChunk(chunk)
        }
    }

    func getStats() -> (checkpointCount: Int, sampleRate: Int) {
        (0, Self.pipelineSampleRate)
    }

    func stopAndSave(recordingDuration: Double?) async throws -> String? {
        isSaving = false
        accumulationTask?.cancel(); accumulationTask = nil
        try? await Task.sleep(for: .milliseconds(200))
        guard let saver = incrementalSaver else { return nil }
        let finalAudio = try await saver.finalize()
        if let folder = meetingFolder { try? writeTranscriptsJSON(folder: folder) }
        if var m = metadata, let folder = meetingFolder {
            m.status = "completed"
            m.completedAt = isoNow()
            m.durationSeconds = recordingDuration ?? transcriptSegments.last?.audioEndTime
            metadata = m
            try? writeMetadata(folder: folder, metadata: m)
        }
        let path = finalAudio.path
        transcriptSegments.removeAll()
        return path
    }

    func getMeetingFolder() -> URL? { meetingFolder }
    func getTranscriptSegments() -> [SavedTranscriptSegment] { transcriptSegments }
    func getMeetingName() -> String? { meetingName }

    // MARK: - 私有

    private func initializeMeetingFolder(meetingName: String, createCheckpoints: Bool) throws {
        let base = RecordingPreferences.defaultRecordingsFolder()
        try RecordingPreferences.ensureRecordingsDirectory(base)
        let folder = try RecordingPreferences.createMeetingFolder(base: base, name: meetingName, createCheckpoints: createCheckpoints)
        meetingFolder = folder
        if createCheckpoints {
            incrementalSaver = try IncrementalSaver(meetingFolder: folder, sampleRate: Self.pipelineSampleRate)
        }
        let m = MeetingMetadata(version: "1.0", meetingID: nil, meetingName: meetingName,
                                createdAt: isoNow(), completedAt: nil, durationSeconds: nil,
                                devices: deviceInfo, audioFile: createCheckpoints ? "audio.caf" : "",
                                transcriptFile: "transcripts.json", sampleRate: Self.pipelineSampleRate,
                                status: "recording")
        metadata = m
        try writeMetadata(folder: folder, metadata: m)
    }

    private func writeMetadata(folder: URL, metadata: MeetingMetadata) throws {
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        let data = try enc.encode(metadata)
        let tmp = folder.appendingPathComponent(".metadata.json.tmp")
        let final = folder.appendingPathComponent("metadata.json")
        try data.write(to: tmp)
        _ = try FileManager.default.replaceItemAt(final, withItemAt: tmp)
    }

    private func writeTranscriptsJSON(folder: URL) throws {
        struct Payload: Codable {
            var version: String
            var segments: [SavedTranscriptSegment]
            var last_updated: String
            var total_segments: Int
        }
        let payload = Payload(version: "1.0", segments: transcriptSegments,
                              last_updated: isoNow(), total_segments: transcriptSegments.count)
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        let data = try enc.encode(payload)
        let tmp = folder.appendingPathComponent(".transcripts.json.tmp")
        let final = folder.appendingPathComponent("transcripts.json")
        try data.write(to: tmp)
        _ = try FileManager.default.replaceItemAt(final, withItemAt: tmp)
    }
}
