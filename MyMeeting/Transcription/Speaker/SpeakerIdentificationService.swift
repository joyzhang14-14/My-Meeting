import Foundation
import GRDB
import OSLog

/// 给已有会议做说话人分离并写回 speaker_label（按时间重叠把每段转写归到某说话人）。
/// 复用 RetranscriptionService 的音频定位（{folderPath}/audio.caf）。
actor SpeakerIdentificationService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "speaker.id")
    private let diarizer = DiarizationService()
    private let onnx = OnnxDiarizationService()
    private var inProgress = false
    var isInProgress: Bool { inProgress }

    private var speakerModel: String { ConfigStore.snapshot.general.speakerModel }

    /// 提取声纹（训练用）：按当前说话人模型路由 FluidAudio / ONNX。
    func extractEmbedding(samples16k: [Float]) async throws -> [Float] {
        let m = speakerModel
        if m == "fluidaudio" { return try await diarizer.extractEmbedding(samples16k: samples16k) }
        return try await onnx.extractEmbedding(samples16k: samples16k, choice: m)
    }

    /// 被动标注训练：从某会议里指定说话人标签的所有发言提取声纹并存库（同名则更新）。
    func enrollFromMeeting(meetingID: String, label: String, name: String, dbPool: DatabasePool) async throws {
        let meta = try await MeetingRepository(dbPool: dbPool).getMeetingMetadata(id: meetingID)
        guard let audio = findAudio(folderPath: meta?.folderPath) else { return }   // 无音频则跳过
        let all = try AudioDecoder.decode16kMono(url: audio)
        let ranges = try await TranscriptRepository(dbPool: dbPool).speakerSegmentTimes(meetingID: meetingID, label: label)
        guard !ranges.isEmpty else { return }
        var samples: [Float] = []
        for r in ranges {
            let s = max(0, Int(r.start * 16_000)), e = min(all.count, Int(r.end * 16_000))
            if s < e { samples.append(contentsOf: all[s..<e]) }
        }
        guard samples.count >= 16_000 else { return }   // <1s 不够建档
        let m = speakerModel
        let vec = try await extractEmbedding(samples16k: samples)
        let repo = SpeakerRepository(dbPool: dbPool)
        let existing = try await repo.byName(name)
        let profile = SpeakerProfile(id: existing?.id ?? "speaker-\(UUID().uuidString)", name: name, vector: vec, model: m,
                                     createdAt: existing?.createdAt ?? ISO8601DateFormatter().string(from: Date()))
        try await repo.upsert(profile)
    }

    /// 换模型后重训：优先用保存的主动训练原始音频，没有再回退到现有会议录音。返回是否成功。
    func retrain(name: String, dbPool: DatabasePool) async throws -> Bool {
        let repo = SpeakerRepository(dbPool: dbPool)
        if let existing = try await repo.byName(name),
           let samples = SpeakerTrainingAudioStore.load(existing.id), samples.count >= 16_000 {
            let vec = try await extractEmbedding(samples16k: samples)
            let p = SpeakerProfile(id: existing.id, name: name, vector: vec, model: speakerModel, createdAt: existing.createdAt)
            try await repo.upsert(p)
            return true
        }
        return try await retrainFromMeetings(name: name, dbPool: dbPool)
    }

    /// 用现有会议录音里标注为 `name` 的发言，按当前模型重新建档（换模型后重训，免重录）。
    /// 返回是否成功（false = 没有任何会议标注过该名字、无可用音频）。
    func retrainFromMeetings(name: String, dbPool: DatabasePool) async throws -> Bool {
        let tRepo = TranscriptRepository(dbPool: dbPool)
        let mRepo = MeetingRepository(dbPool: dbPool)
        let meetingIDs = try await tRepo.meetingsWithSpeakerLabel(name)
        var pooled: [Float] = []
        for mid in meetingIDs {
            let meta = try await mRepo.getMeetingMetadata(id: mid)
            guard let audio = findAudio(folderPath: meta?.folderPath) else { continue }
            let all = try AudioDecoder.decode16kMono(url: audio)
            let ranges = try await tRepo.speakerSegmentTimes(meetingID: mid, label: name)
            for r in ranges {
                let s = max(0, Int(r.start * 16_000)), e = min(all.count, Int(r.end * 16_000))
                if s < e { pooled.append(contentsOf: all[s..<e]) }
            }
            if pooled.count >= 16_000 * 30 { break }   // 够 30s 就停（足够稳）
        }
        guard pooled.count >= 16_000 else { return false }   // <1s 无可用音频
        let m = speakerModel
        let vec = try await extractEmbedding(samples16k: pooled)
        let repo = SpeakerRepository(dbPool: dbPool)
        let existing = try await repo.byName(name)
        let profile = SpeakerProfile(id: existing?.id ?? "speaker-\(UUID().uuidString)", name: name, vector: vec, model: m,
                                     createdAt: existing?.createdAt ?? ISO8601DateFormatter().string(from: Date()))
        try await repo.upsert(profile)
        return true
    }

    private func findAudio(folderPath: String?) -> URL? {
        guard let folderPath else { return nil }
        let url = URL(fileURLWithPath: folderPath).appendingPathComponent("audio.caf")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 识别并写库；返回识别到的说话人数（0=无音频/无语音）。
    @discardableResult
    func identify(meetingID: String, dbPool: DatabasePool, expectedSpeakerIDs: [String]? = nil,
                  progress: @escaping @Sendable (Int, String) -> Void) async throws -> Int {
        guard !inProgress else { throw AudioError.configurationError }
        inProgress = true; defer { inProgress = false }

        let meta = try await MeetingRepository(dbPool: dbPool).getMeetingMetadata(id: meetingID)
        guard let audio = findAudio(folderPath: meta?.folderPath) else { throw AudioError.configurationError }
        progress(5, "Decoding audio")
        let samples = try AudioDecoder.decode16kMono(url: audio)
        // 已知声纹（会前选中的，或全部）→ 匹配到的段直接显示真名
        let m = speakerModel
        let profiles = try await SpeakerRepository(dbPool: dbPool).all()
        let known = profiles
            .filter { $0.model == m }   // 只匹配同模型声纹（维度一致）
            .filter { expectedSpeakerIDs == nil || expectedSpeakerIDs!.contains($0.id) }
            .map { DiarizationService.Known(id: $0.id, name: $0.name, vector: $0.vector) }
        progress(20, "Identifying speakers (first run downloads a model)")
        let turns: [DiarizationService.Turn]
        if m == "fluidaudio" { turns = try await diarizer.diarize(samples16k: samples, known: known) }
        else { turns = try await onnx.diarize(samples16k: samples, choice: m, known: known) }
        guard !turns.isEmpty else { return 0 }

        progress(85, "Assigning speakers")
        let repo = TranscriptRepository(dbPool: dbPool)
        let segs = try await repo.segmentTimes(meetingID: meetingID)
        var labels: [String: String] = [:]
        for seg in segs {
            var best: (label: String, overlap: Double)?
            for t in turns {
                let overlap = min(seg.end, t.end) - max(seg.start, t.start)
                if overlap > 0, overlap > (best?.overlap ?? 0) { best = (t.speaker, overlap) }
            }
            if let best { labels[seg.id] = best.label }
        }
        try await repo.setSpeakerLabels(labels)
        progress(100, "Done")
        return Set(labels.values).count
    }
}
