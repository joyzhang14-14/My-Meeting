import Foundation
import FluidAudio
import OSLog

/// 说话人分离（FluidAudio Diarizer，CoreML/ANE）。首次用按需下载模型。
/// 注：需真机 + 模型下载 + 真实音频才能完整验证（无头环境只能编译校验）。
actor DiarizationService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "diarization")
    private var manager: DiarizerManager?

    struct Turn: Sendable { let speaker: String; let start: Double; let end: Double }

    private func ensure() async throws -> DiarizerManager {
        if let manager { return manager }
        log.info("downloading/loading diarizer models…")
        let models = try await DiarizerModels.downloadIfNeeded()
        let mgr = DiarizerManager()
        mgr.initialize(models: models)
        manager = mgr
        return mgr
    }

    /// 对 16k mono 样本做说话人分离，返回时间轴上的说话人轮次（[start,end] 秒 + Speaker 标签）。
    func diarize(samples16k: [Float]) async throws -> [Turn] {
        guard samples16k.count >= 16_000 else { return [] }   // <1s 不值得
        let mgr = try await ensure()
        let result = try mgr.performCompleteDiarization(samples16k, sampleRate: 16_000)
        return result.segments
            .map { Turn(speaker: Self.label($0.speakerId), start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds)) }
            .sorted { $0.start < $1.start }
    }

    /// speakerId（"1"/"2" 或 "Speaker 1"）统一成 "Speaker N"。
    private static func label(_ id: String) -> String {
        let t = id.trimmingCharacters(in: .whitespaces)
        return t.lowercased().hasPrefix("speaker") ? t : "Speaker \(t)"
    }
}
