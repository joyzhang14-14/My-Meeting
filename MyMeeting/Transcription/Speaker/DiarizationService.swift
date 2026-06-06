import Foundation
import FluidAudio
import OSLog

/// 说话人分离（FluidAudio Diarizer，CoreML/ANE）。首次用按需下载模型。
/// 注：需真机 + 模型下载 + 真实音频才能完整验证（无头环境只能编译校验）。
actor DiarizationService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "diarization")
    private var manager: DiarizerManager?

    struct Turn: Sendable { let speaker: String; let start: Double; let end: Double }
    struct Known: Sendable { let id: String; let name: String; let vector: [Float] }

    // MARK: - 模型管理（供 设置 → Models 页）

    /// 分离模型是否已下载（模型目录非空）。
    nonisolated static var isDownloaded: Bool {
        let dir = DiarizerModels.defaultModelsDirectory()
        let items = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return !items.isEmpty
    }

    /// 预下载分离模型（带 0~1 进度）。
    nonisolated static func downloadModels(progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await DiarizerModels.downloadIfNeeded(progressHandler: { p in progress(p.fractionCompleted) })
    }

    /// 删除已下载的分离模型。
    nonisolated static func deleteModels() {
        try? FileManager.default.removeItem(at: DiarizerModels.defaultModelsDirectory())
    }

    private func ensure() async throws -> DiarizerManager {
        if let manager { return manager }
        log.info("downloading/loading diarizer models…")
        let models = try await DiarizerModels.downloadIfNeeded()
        let mgr = DiarizerManager()
        mgr.initialize(models: models)
        manager = mgr
        return mgr
    }

    /// 对 16k mono 样本做说话人分离。传入已知声纹 → 匹配到的段直接用真名，未匹配的回退 Speaker N。
    func diarize(samples16k: [Float], known: [Known] = []) async throws -> [Turn] {
        guard samples16k.count >= 16_000 else { return [] }   // <1s 不值得
        let mgr = try await ensure()
        if !known.isEmpty {
            mgr.initializeKnownSpeakers(known.map { Speaker(id: $0.id, name: $0.name, currentEmbedding: $0.vector, isPermanent: true) })
        }
        let nameByID = Dictionary(known.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let result = try mgr.performCompleteDiarization(samples16k, sampleRate: 16_000)
        return result.segments
            .map { Turn(speaker: nameByID[$0.speakerId] ?? Self.label($0.speakerId),
                        start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds)) }
            .sorted { $0.start < $1.start }
    }

    /// 从单人音频提取 256 维声纹（声纹建档用）。
    func extractEmbedding(samples16k: [Float]) async throws -> [Float] {
        let mgr = try await ensure()
        return try mgr.extractSpeakerEmbedding(from: samples16k)
    }

    /// speakerId（"1"/"2" 或 "Speaker 1"）统一成 "Speaker N"。
    private static func label(_ id: String) -> String {
        let t = id.trimmingCharacters(in: .whitespaces)
        return t.lowercased().hasPrefix("speaker") ? t : "Speaker \(t)"
    }
}
