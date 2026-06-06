import Foundation
import OSLog

/// ONNX 说话人模型（pyannote 分离 + wespeaker/3D-Speaker 嵌入）。移植自 My-Portrait。
enum SpeakerOnnxModel: Sendable {
    case segmentation                  // pyannote segmentation-3.0（语音/非语音边界）
    case embedding                     // 英文 wespeaker CAM++（VoxCeleb，512 维）默认
    case embeddingZhCampp              // 中文 3D-Speaker CAM++（zh-cn，192 维）
    case embeddingZhEres2              // 中文 3D-Speaker ERes2NetV2（zh-cn，192 维，略强）
    case vadSilero                     // Silero VAD v5（语音活动检测，切音用）

    var filename: String {
        switch self {
        case .segmentation:     return "segmentation-3.0.onnx"
        case .embedding:        return "wespeaker_en_voxceleb_CAM++.onnx"
        case .embeddingZhCampp: return "3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx"
        case .embeddingZhEres2: return "3dspeaker_speech_eres2netv2_sv_zh-cn_16k-common.onnx"
        case .vadSilero:        return "silero_vad.onnx"
        }
    }
    var url: String {
        switch self {
        case .segmentation, .embedding:
            return "https://github.com/screenpipe/screenpipe/raw/refs/heads/main/crates/screenpipe-audio/models/pyannote/\(filename)"
        case .embeddingZhCampp, .embeddingZhEres2:
            // release tag 拼写就是 recongition（上游笔误）
            return "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/\(filename)"
        case .vadSilero:
            return "https://github.com/snakers4/silero-vad/raw/master/src/silero_vad/data/silero_vad.onnx"
        }
    }

    /// config 字符串 → embedding 模型。未知/缺省 → 英文 CAM++（历史默认）。
    static func embedding(forChoice choice: String) -> SpeakerOnnxModel {
        switch choice {
        case "zh_campplus":   return .embeddingZhCampp
        case "zh_eres2netv2": return .embeddingZhEres2
        default:              return .embedding
        }
    }

    struct EmbeddingOption: Sendable, Identifiable {
        let id: String; let label: String; let detail: String; let model: SpeakerOnnxModel
    }
    static let embeddingOptions: [EmbeddingOption] = [
        .init(id: "en_campplus",   label: "English CAM++",      detail: "wespeaker VoxCeleb · 512-dim · ~29 MB · default", model: .embedding),
        .init(id: "zh_campplus",   label: "Chinese CAM++",      detail: "3D-Speaker zh-cn · 192-dim · ~28 MB",            model: .embeddingZhCampp),
        .init(id: "zh_eres2netv2", label: "Chinese ERes2NetV2", detail: "3D-Speaker zh-cn · 192-dim · ~71 MB · stronger", model: .embeddingZhEres2),
    ]
}

/// 模型下载 / 磁盘缓存（原子写入 + 重试）。存 ~/.mymeeting/speaker-onnx-models/。
actor SpeakerOnnxModelStore {
    static let shared = SpeakerOnnxModelStore()
    static var modelsDir: URL { DatabasePaths.dataRoot.appendingPathComponent("speaker-onnx-models", isDirectory: true) }

    /// 是否已在磁盘（同步，UI 预检用）。
    nonisolated static func isOnDisk(_ model: SpeakerOnnxModel) -> Bool {
        FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent(model.filename).path)
    }

    private let log = Logger(subsystem: AppConstants.bundleID, category: "speaker-onnx-models")
    private var cached: [String: URL] = [:]

    /// 拿本地路径；已有直接返回，否则下载（最多 3 次，指数退避）。progress 可选 0~1。
    func path(for model: SpeakerOnnxModel, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let dir = Self.modelsDir
        let dest = dir.appendingPathComponent(model.filename)
        if let c = cached[model.filename], FileManager.default.fileExists(atPath: c.path) { return c }
        if FileManager.default.fileExists(atPath: dest.path) { cached[model.filename] = dest; return dest }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent("\(model.filename).downloading")
        try? FileManager.default.removeItem(at: tmp)
        var lastError: Error?
        for attempt in 1...3 {
            do {
                try await download(model, to: tmp, final: dest, progress: progress)
                cached[model.filename] = dest
                log.info("speaker onnx model ready: \(model.filename, privacy: .public)")
                return dest
            } catch {
                lastError = error
                log.warning("download attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
                if attempt < 3 { try? await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000) }
            }
        }
        throw lastError ?? NSError(domain: "MyMeeting.SpeakerOnnx", code: -1)
    }

    func delete(_ model: SpeakerOnnxModel) {
        cached[model.filename] = nil
        try? FileManager.default.removeItem(at: Self.modelsDir.appendingPathComponent(model.filename))
    }

    private func download(_ model: SpeakerOnnxModel, to tmp: URL, final dest: URL,
                          progress: (@Sendable (Double) -> Void)?) async throws {
        guard let url = URL(string: model.url) else {
            throw NSError(domain: "MyMeeting.SpeakerOnnx", code: -2, userInfo: [NSLocalizedDescriptionKey: "bad model URL"])
        }
        progress?(0)
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "MyMeeting.SpeakerOnnx", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        guard !data.isEmpty else { throw NSError(domain: "MyMeeting.SpeakerOnnx", code: -3, userInfo: [NSLocalizedDescriptionKey: "empty body"]) }
        try data.write(to: tmp)
        if FileManager.default.fileExists(atPath: dest.path) { try? FileManager.default.removeItem(at: dest) }
        try FileManager.default.moveItem(at: tmp, to: dest)
        progress?(1)
    }
}
