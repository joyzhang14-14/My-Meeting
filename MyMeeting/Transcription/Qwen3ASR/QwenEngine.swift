import Foundation
import Accelerate
import MLX
import Qwen3ASR
import OSLog

enum QwenEngineError: Error, CustomStringConvertible {
    case modelNotDownloaded(String)
    var description: String { switch self { case .modelNotDownloaded(let id): return "Qwen model not downloaded: \(id)" } }
}

/// Qwen3-ASR（MLX）转录引擎。配置/API 镜像 My-Portrait 的 Qwen3ASRWrapper。
/// 模型缓存 ~/Library/Caches/qwen3-speech/models/<org>/<repo>/。中文/中英混质量优于 Whisper。
actor QwenEngine: TranscriptionEngine {
    nonisolated let id = "qwen3-asr"
    nonisolated let isLocal = true

    static let defaultModelId = "aufklarer/Qwen3-ASR-1.7B-MLX-8bit"
    // 仅 8-bit：0.6B-4bit 在首次 MLX eval 挂死（库层不可修，详见引擎审计），故移除。
    static let catalog: [(id: String, label: String, sizeMB: UInt32)] = [
        ("aufklarer/Qwen3-ASR-1.7B-MLX-8bit", "Qwen3-ASR 1.7B (8-bit)", 2300),
    ]

    private let log = Logger(subsystem: AppConstants.bundleID, category: "qwen-asr")
    private var model: Qwen3ASRModel?
    private var loadedId: String?
    private var currentModelId = QwenEngine.defaultModelId
    private static let minRMS: Float = 0.015

    init() {
        // MLX Metal buffer cache 上限：否则跨 chunk 累积爆内存。
        MLX.GPU.set(cacheLimit: 512 * 1024 * 1024)
    }

    /// 权重是否在磁盘（~/Library/Caches/qwen3-speech/models/<org>/<repo>/model.safetensors）。
    nonisolated static func isOnDisk(modelId: String) -> Bool {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return false }
        var dir = caches.appendingPathComponent("qwen3-speech/models")
        for part in modelId.split(separator: "/") { dir.appendPathComponent(String(part)) }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path)
    }

    func currentModel() async -> String? { loadedId }
    func isModelLoaded() async -> Bool { model != nil }
    func hasAvailableModels() -> Bool { Self.catalog.contains { Self.isOnDisk(modelId: $0.id) } }

    func loadModel(_ name: String) async throws {
        let modelId = name.isEmpty ? Self.defaultModelId : name
        currentModelId = modelId
        if model != nil, loadedId == modelId { return }
        await unloadModel()
        guard Self.isOnDisk(modelId: modelId) else { throw QwenEngineError.modelNotDownloaded(modelId) }
        log.info("loading Qwen3-ASR: \(modelId, privacy: .public)")
        model = try await Qwen3ASRModel.fromPretrained(modelId: modelId, offlineMode: true)
        loadedId = modelId
        log.info("Qwen3-ASR loaded")
    }

    func unloadModel() async {
        guard model != nil else { return }
        model = nil
        MLX.GPU.clearCache()
    }

    /// 已加载返回当前 id；否则选首个已下载；都没有则抛错（手动下载语义）。
    @discardableResult
    func validateModelReady() async throws -> String {
        if let l = loadedId { return l }
        guard let first = Self.catalog.first(where: { Self.isOnDisk(modelId: $0.id) }) else {
            throw QwenEngineError.modelNotDownloaded(currentModelId)
        }
        try await loadModel(first.id)
        return first.id
    }

    /// 直连 HuggingFace 下载到缓存（绕过会卡住大文件的内置下载器）。
    func downloadModel(_ modelId: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        var dir = caches.appendingPathComponent("qwen3-speech/models")
        for part in modelId.split(separator: "/") { dir.appendPathComponent(String(part)) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = "https://huggingface.co/\(modelId)/resolve/main"
        progress(0)
        // 小文件（index.json 可选）
        for (f, required) in [("config.json", true), ("merges.txt", true),
                              ("tokenizer_config.json", true), ("vocab.json", true),
                              ("model.safetensors.index.json", false)] {
            guard let url = URL(string: "\(base)/\(f)") else { continue }
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                    if required { throw QwenEngineError.modelNotDownloaded("\(modelId) (\(f) HTTP \(http.statusCode))") }
                    continue
                }
                try data.write(to: dir.appendingPathComponent(f))
            } catch { if required { throw error } }
        }
        // 大文件带进度（URLSessionDownloadDelegate，不会卡）
        guard let big = URL(string: "\(base)/model.safetensors") else { return }
        try await QwenModelDownloader().download(from: big, to: dir.appendingPathComponent("model.safetensors"), progress: progress)
        progress(1)
    }

    /// 删除模型缓存（MOD-02）。
    func deleteModel(_ modelId: String) async throws {
        if loadedId == modelId { await unloadModel() }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        var dir = caches.appendingPathComponent("qwen3-speech/models")
        for part in modelId.split(separator: "/") { dir.appendPathComponent(String(part)) }
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    func transcribe(_ samples: [Float], language: String?, task: TranscriptionTask) async throws -> [TranscriptSegment] {
        if model == nil { try await loadModel(currentModelId) }
        guard !samples.isEmpty else { return [] }
        var r: Float = 0
        vDSP_rmsqv(samples, 1, &r, vDSP_Length(samples.count))
        guard r >= Self.minRMS else { return [] }
        guard let model else { return [] }
        let lang = (language == "auto" || language == "auto-translate") ? nil : language
        let vocab = ConfigStore.snapshot.transcription.customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = vocab.isEmpty ? nil : vocab        // 自定义词汇作为上下文提示
        let input = AudioPreprocessor.process(samples, filterMusic: false)   // 归一化+去噪
        let text = autoreleasepool { () -> String in
            let t = model.transcribe(audio: input, sampleRate: 16000, language: lang, maxTokens: 448, context: context)
            MLX.GPU.clearCache()
            return t
        }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !Self.isRepetitive(clean) else { return [] }   // 丢弃乐音/底噪上的重复幻听（如「呜呜呜…」）
        let end = Double(samples.count) / 16000.0
        return [TranscriptSegment(text: clean, audioStartTime: 0, audioEndTime: end, duration: end, speaker: nil, confidence: nil)]
    }

    /// 单字符（或两字符）高度重复 → 判为幻听。
    private static func isRepetitive(_ s: String) -> Bool {
        let chars = Array(s)
        guard chars.count >= 8 else { return false }
        var counts: [Character: Int] = [:]
        for c in chars where !c.isWhitespace { counts[c, default: 0] += 1 }
        guard let maxCount = counts.values.max() else { return false }
        return Double(maxCount) / Double(chars.count) >= 0.6   // 某单字符占比 ≥60%
    }
}
