import Foundation
import OSLog

/// ONNX 说话人分离（pyannote 分段 + wespeaker/CAM++ 嵌入 + 局部聚类）。与 FluidAudio DiarizationService 同 Turn 接口。
/// choice：en_campplus / zh_campplus / zh_eres2netv2。已知声纹按维度匹配真名，否则 Speaker N。
actor OnnxDiarizationService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "diarization.onnx")
    private var segModel: SpeakerSegmentationModel?
    private var embModel: SpeakerEmbeddingExtractor?
    private var loadedChoice: String?

    private func ensure(choice: String) async throws -> (SpeakerSegmentationModel, SpeakerEmbeddingExtractor) {
        if choice != loadedChoice { segModel = nil; embModel = nil; loadedChoice = choice }
        if let s = segModel, let e = embModel { return (s, e) }
        let segPath = try await SpeakerOnnxModelStore.shared.path(for: .segmentation)
        let embPath = try await SpeakerOnnxModelStore.shared.path(for: SpeakerOnnxModel.embedding(forChoice: choice))
        let s = try SpeakerSegmentationModel(modelPath: segPath.path)
        let e = try SpeakerEmbeddingExtractor(modelPath: embPath.path, fbank: FbankExtractor())
        segModel = s; embModel = e
        log.info("onnx speaker models loaded (emb=\(choice, privacy: .public))")
        return (s, e)
    }

    /// 分离 + 给每个局部说话人匹配已知声纹（同维度）→ 真名；未匹配 → Speaker N。
    func diarize(samples16k: [Float], choice: String, known: [DiarizationService.Known]) async throws -> [DiarizationService.Turn] {
        guard samples16k.count >= 16_000 else { return [] }
        let (seg, emb) = try await ensure(choice: choice)
        let manager = EmbeddingManager()
        let speech = SpeakerSegmenter.segments(samples: samples16k, sampleRate: 16_000, segmentation: seg, embedding: emb, manager: manager)
        guard !speech.isEmpty else { return [] }
        var localToName: [Int: String] = [:]
        var counter = 0
        for (local, segs) in Dictionary(grouping: speech, by: { $0.localSpeaker }).sorted(by: { $0.key < $1.key }) {
            guard let best = segs.max(by: { $0.samples.count < $1.samples.count }) else { continue }
            var bestName: String?
            var bestSim: Float = 0.45
            for k in known where k.vector.count == best.embedding.count {
                let sim = VectorMath.cosine(best.embedding, k.vector)
                if sim > bestSim { bestSim = sim; bestName = k.name }
            }
            if let bestName { localToName[local] = bestName }
            else { counter += 1; localToName[local] = "Speaker \(counter)" }
        }
        return speech.map { DiarizationService.Turn(speaker: localToName[$0.localSpeaker] ?? "Speaker ?", start: $0.start, end: $0.end) }
            .sorted { $0.start < $1.start }
    }

    /// 从单人音频提取声纹（训练/标注用）。
    func extractEmbedding(samples16k: [Float], choice: String) async throws -> [Float] {
        let (_, emb) = try await ensure(choice: choice)
        guard let v = emb.embed(samples16k) else { throw AudioError.configurationError }
        return v
    }

    // MARK: - 模型管理（供 设置 → Models）

    nonisolated static func isDownloaded(choice: String) -> Bool {
        SpeakerOnnxModelStore.isOnDisk(.segmentation) && SpeakerOnnxModelStore.isOnDisk(SpeakerOnnxModel.embedding(forChoice: choice))
    }
    static func downloadModels(choice: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await SpeakerOnnxModelStore.shared.path(for: .segmentation, progress: { p in progress(p * 0.3) })
        _ = try await SpeakerOnnxModelStore.shared.path(for: SpeakerOnnxModel.embedding(forChoice: choice), progress: { p in progress(0.3 + p * 0.7) })
    }
    static func deleteModels(choice: String) async {
        await SpeakerOnnxModelStore.shared.delete(SpeakerOnnxModel.embedding(forChoice: choice))
    }
}
