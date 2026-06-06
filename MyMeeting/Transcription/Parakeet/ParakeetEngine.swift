import Foundation
import FluidAudio
import OSLog

/// Parakeet 引擎（FluidAudio CoreML/ANE）。实现 TranscriptionEngine 协议。
/// 注：合并了 §10 的 ParakeetModelDownloader 职责（用 AsrModels.downloadAndLoad，见 BUILD-LOG）。
actor ParakeetEngine: TranscriptionEngine {
    nonisolated let id = "parakeet"
    nonisolated let isLocal = true

    private let log = Logger(subsystem: AppConstants.bundleID, category: "parakeet")
    private let store = ParakeetModelStore()
    private var asr: AsrManager?
    private var loadedModelName: String?
    private var activeDownloads: Set<String> = []

    init() {}

    // MARK: - 查询

    func currentModel() async -> String? { loadedModelName }
    func isModelLoaded() async -> Bool { asr != nil }
    func modelsDirectory() -> URL { store.modelsDirectory() }
    func discoverModels() -> [ParakeetModelInfo] { store.discoverModels() }
    func hasAvailableModels() -> Bool { store.discoverModels().contains { $0.status == .available } }

    // MARK: - 加载/卸载（从本地加载，不自动下载）

    func loadModel(_ name: String) async throws {
        if loadedModelName == name, asr != nil { return }
        guard let entry = ParakeetModelCatalog.catalog.first(where: { $0.name == name }) else {
            throw ParakeetEngineError.modelNotFound(name)
        }
        let dir = store.modelDir(name)
        await unloadModel()
        do {
            let models: AsrModels
            if AsrModels.modelsExist(at: dir) {
                models = try await AsrModels.load(from: dir, version: entry.version.fluidVersion)
            } else {
                // 本地无则下载 + 加载（FluidAudio CoreML）
                models = try await AsrModels.downloadAndLoad(to: dir, version: entry.version.fluidVersion)
            }
            asr = AsrManager(config: .default, models: models)
            loadedModelName = name
            log.info("parakeet model loaded: \(name, privacy: .public)")
        } catch {
            throw ParakeetEngineError.other("Failed to load \(name): \(error)")
        }
    }

    func unloadModel() async {
        asr = nil
        loadedModelName = nil
    }

    /// 已加载返回当前名；否则按清单选首个可用加载（v3 在前）。
    @discardableResult
    func validateModelReady() async throws -> String {
        if let loaded = loadedModelName { return loaded }
        guard let first = store.discoverModels().first(where: { $0.status == .available }) else {
            throw ParakeetEngineError.modelNotFound("no available parakeet model")
        }
        try await loadModel(first.name)
        return first.name
    }

    // MARK: - 下载

    func downloadModel(_ name: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !activeDownloads.contains(name) else {
            throw ParakeetEngineError.downloadFailed("Download already in progress")
        }
        guard let entry = ParakeetModelCatalog.catalog.first(where: { $0.name == name }) else {
            throw ParakeetEngineError.modelNotFound(name)
        }
        activeDownloads.insert(name)
        defer { activeDownloads.remove(name) }
        progress(0.0)
        do {
            _ = try await AsrModels.download(to: store.modelDir(name), version: entry.version.fluidVersion,
                                             progressHandler: { dp in progress(dp.fractionCompleted) })
        } catch {
            throw ParakeetEngineError.downloadFailed("\(error)")
        }
        progress(1.0)
    }

    func retryDownload(_ name: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        activeDownloads.remove(name)
        try await downloadModel(name, progress: progress)
    }

    func deleteModel(_ name: String) throws -> String { try store.deleteModel(name) }

    // MARK: - 转录

    func transcribe(_ samples: [Float], language: String?, task: TranscriptionTask) async throws -> [TranscriptSegment] {
        guard let asr else { throw ParakeetEngineError.modelNotLoaded }
        guard !samples.isEmpty else { return [] }
        var state = try TdtDecoderState()
        let result = try await asr.transcribe(samples, decoderState: &state, language: nil)
        return Self.map(result)
    }

    /// ASRResult → [TranscriptSegment]（段相对时间，由调用方按 chunk.timestamp 偏移到录音相对时间）。
    static func map(_ r: ASRResult) -> [TranscriptSegment] {
        guard !r.text.isEmpty else { return [] }
        let end = Double(r.duration)
        return [TranscriptSegment(text: r.text, audioStartTime: 0, audioEndTime: end,
                                  duration: end, speaker: nil, confidence: r.confidence)]
    }
}
