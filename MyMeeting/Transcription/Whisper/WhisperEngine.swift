import Foundation
import AppKit
import AVFoundation
import WhisperKit
import OSLog

enum WhisperModelStatus: Sendable, Equatable {
    case available
    case missing
    case downloading(progress: Int)
    case error(String)
    case corrupted(fileSize: UInt64, expectedMinSize: UInt64)
}

struct ModelInfo: Sendable, Identifiable {
    var id: String { name }
    var name: String
    var path: URL
    var sizeMB: UInt32
    var accuracy: String
    var speed: String
    var status: WhisperModelStatus
    var description: String
}

/// Whisper 引擎（WhisperKit CoreML/ANE）。actor 串行化访问。
actor WhisperEngine: TranscriptionEngine {
    nonisolated let id = "whisper"
    nonisolated let isLocal = true

    private let log = Logger(subsystem: AppConstants.bundleID, category: "whisper")
    private let modelsDir: URL
    private var pipe: WhisperKit?
    private var loadedModelName: String?
    private var modelStatusCache: [String: WhisperModelStatus] = [:]
    private var activeDownloads: Set<String> = []

    init(modelsDir: URL? = nil) {
        let dir = modelsDir ?? DatabasePaths.appDataDir.appendingPathComponent("whisper-models", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        self.modelsDir = dir
    }

    // MARK: - 查询

    func currentModel() async -> String? { loadedModelName }
    func isModelLoaded() async -> Bool { pipe != nil }
    func modelsDirectory() async -> URL { modelsDir }
    func hasAvailableModels() async -> Bool {
        (try? discoverModels())?.contains { $0.status == .available } ?? false
    }

    // MARK: - 模型发现

    func discoverModels() throws -> [ModelInfo] {
        var infos: [ModelInfo] = []
        var newCache: [String: WhisperModelStatus] = [:]
        for entry in whisperModelCatalog {
            // T-09：WhisperKit 下载到嵌套目录（openai_whisper-<variant>），递归解析真实目录
            let dir = resolvedModelDir(entry.variant) ?? modelsDir.appendingPathComponent(entry.variant, isDirectory: true)
            let status = computeStatus(dir: dir, entry: entry)
            newCache[entry.variant] = status
            infos.append(ModelInfo(name: entry.variant, path: dir, sizeMB: entry.sizeMB,
                                   accuracy: entry.accuracy, speed: entry.speed,
                                   status: status, description: entry.description))
        }
        modelStatusCache = newCache
        return infos
    }

    /// 解析 WhisperKit 实际落盘目录（直挂 or 嵌套 openai_whisper-<variant>）。
    private func resolvedModelDir(_ variant: String) -> URL? {
        let direct = modelsDir.appendingPathComponent(variant, isDirectory: true)
        if FileManager.default.fileExists(atPath: direct.path), Self.directorySize(direct) > 1024 * 1024 { return direct }
        guard let en = FileManager.default.enumerator(at: modelsDir, includingPropertiesForKeys: [.isDirectoryKey]) else { return nil }
        for case let u as URL in en {
            if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               u.lastPathComponent.hasSuffix(variant),
               Self.directorySize(u) > 1024 * 1024 {
                return u
            }
        }
        return nil
    }

    private func computeStatus(dir: URL, entry: CatalogEntry) -> WhisperModelStatus {
        guard FileManager.default.fileExists(atPath: dir.path) else { return .missing }
        let bytes = Self.directorySize(dir)
        let fileSizeMB = bytes / (1024 * 1024)
        let expectedMinMB = UInt64(Double(entry.sizeMB) * 0.9)
        if fileSizeMB >= expectedMinMB, fileSizeMB > 1 {
            return .available
        } else if fileSizeMB > 0, fileSizeMB < expectedMinMB {
            if case .downloading = modelStatusCache[entry.variant] { return modelStatusCache[entry.variant]! }
            return .corrupted(fileSize: bytes, expectedMinSize: expectedMinMB * 1024 * 1024)
        }
        return .missing
    }

    private static func directorySize(_ url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: UInt64 = 0
        for case let f as URL in en {
            total += UInt64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    // MARK: - 加载/卸载

    func loadModel(_ name: String) async throws {
        if loadedModelName == name, pipe != nil {
            log.info("model \(name, privacy: .public) already loaded, skipping reload")
            return
        }
        if pipe != nil, loadedModelName != name { await unloadModel() }
        let config = WhisperKitConfig(model: name, downloadBase: modelsDir, prewarm: true, load: true)
        do {
            pipe = try await WhisperKit(config)
        } catch {
            throw TranscriptionError.engineFailed("Failed to load model \(name): \(error)")
        }
        loadedModelName = name
        log.info("whisper model loaded: \(name, privacy: .public)")
    }

    func unloadModel() async {
        guard pipe != nil else { return }
        pipe = nil
        loadedModelName = nil
        log.info("whisper model unloaded")
    }

    // MARK: - 下载/删除

    func downloadModel(_ name: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !activeDownloads.contains(name) else {
            throw TranscriptionError.engineFailed("Download already in progress")
        }
        activeDownloads.insert(name)
        modelStatusCache[name] = .downloading(progress: 0)
        progress(0.0)
        defer { activeDownloads.remove(name) }
        do {
            _ = try await WhisperKit.download(variant: name, downloadBase: modelsDir, progressCallback: { p in
                progress(p.fractionCompleted)
            })
        } catch {
            modelStatusCache[name] = .missing
            throw TranscriptionError.engineFailed("Download failed: \(error)")
        }
        progress(1.0)
        modelStatusCache[name] = .available
    }

    func deleteModel(_ name: String) async throws -> String {
        let status = modelStatusCache[name]
        switch status {
        case .available, .corrupted:
            // WhisperKit 落盘到嵌套目录，用 resolvedModelDir 找真实路径再删（否则删不掉）。
            let dir = resolvedModelDir(name) ?? modelsDir.appendingPathComponent(name, isDirectory: true)
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
            modelStatusCache[name] = .missing
            return "Model \(name) deleted"
        default:
            throw TranscriptionError.engineFailed("Model \(name) cannot be deleted in current state")
        }
    }

    func openModelsFolder() {
        let dir = modelsDir
        Task { @MainActor in
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        }
    }

    // MARK: - 转录

    func transcribe(_ samples: [Float], language: String?, task: TranscriptionTask) async throws -> [TranscriptSegment] {
        guard let pipe else { throw TranscriptionError.modelNotLoaded }
        // 近静音直接判空，不喂模型（防幻听 + 省算力）
        if rms(samples) < 0.005 { return [] }
        // 预处理：归一化（安静会议提电平）+ 谱减降噪（去键盘/空调底噪）
        let input = AudioPreprocessor.process(samples, filterMusic: false)
        // 多语言「锁定」：未强制单语言但用户选了 ≥2 种语言 → 在选中集合内逐段检测，
        // 强制本段最可能的那一种，避免全自动冒出第三种语言（更稳）。空集 = 全自动。
        var effLang = language
        if language == nil {
            let allowed = ConfigStore.snapshot.transcription.languages.filter { $0 != "auto" && $0 != "auto-translate" }
            // WhisperKit 的 detectLanguage 只接受 audioPath → 多选时写临时 WAV 检测（opt-in，常规单选/自动不走这）
            if allowed.count >= 2, let url = Self.writeTempWAV16k(input) {
                let probs = (try? await pipe.detectLanguage(audioPath: url.path))?.langProbs ?? [:]
                try? FileManager.default.removeItem(at: url)
                if !probs.isEmpty {
                    // 主语言粘滞：默认首个(主)语言；仅当某非主语言置信度很高(≥0.85)才切。
                    // 解决「中文为主+夹英文词」被逐段误判成英文（英文词抬高 en 概率但通常 <0.85）。
                    let primary = allowed[0]
                    let best = allowed.max { (probs[$0] ?? 0) < (probs[$1] ?? 0) } ?? primary
                    effLang = (best != primary && (probs[best] ?? 0) >= 0.85) ? best : primary
                }
            }
        }
        let opts = DecodingOptions(
            task: task == .translate ? .translate : .transcribe,
            language: effLang,
            temperature: 0.0,                       // 确定性起步，靠温度回退兜底
            temperatureFallbackCount: 5,            // 温度回退重试，防卡死/重复
            usePrefillPrompt: true,
            detectLanguage: effLang == nil,         // 未强制语言时逐段自动检测 → 多语言会议每段按自身语言识别（否则默认英文、非英文段变空白）
            wordTimestamps: true,
            promptTokens: vocabPromptTokens(),      // 自定义词汇偏置
            suppressBlank: true,                    // 抑制纯空白/标点输出
            compressionRatioThreshold: 2.4,         // 重复度过高判幻听丢弃
            logProbThreshold: -1.0,
            noSpeechThreshold: 0.6,
            concurrentWorkerCount: WhisperResourceMonitor.optimalWorkerCount(),
            chunkingStrategy: .vad)
        let results = try await pipe.transcribe(audioArray: input, decodeOptions: opts)
        var out: [TranscriptSegment] = []
        for result in results {
            for seg in result.segments {
                // 剥离 Whisper 特殊标记 <|startoftranscript|>/<|zh|>/<|transcribe|>/<|0.00|> 等
                let stripped = seg.text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
                let cleaned = cleanRepetitiveText(stripped.trimmingCharacters(in: .whitespaces))
                guard !cleaned.isEmpty else { continue }
                out.append(TranscriptSegment(
                    text: cleaned,
                    audioStartTime: Double(seg.start),
                    audioEndTime: Double(seg.end),
                    duration: Double(seg.duration),
                    speaker: nil,
                    confidence: confidence(of: seg)))
            }
        }
        return out
    }

    private func confidence(of seg: TranscriptionSegment) -> Float {
        let fromLogprob = exp(seg.avgLogprob)
        let conf = fromLogprob * (1 - seg.noSpeechProb)
        return max(0, min(1, conf))
    }

    /// 把 16k mono 样本写成临时 WAV（仅多语言检测用，detectLanguage 需文件路径）。
    nonisolated static func writeTempWAV16k(_ samples: [Float]) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lang-\(UUID().uuidString).wav")
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let file = try? AVAudioFile(forWriting: url, settings: fmt.settings),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)),
              let ch = buf.floatChannelData else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ch[0].update(from: $0.baseAddress!, count: samples.count) }
        do { try file.write(from: buf) } catch { return nil }
        return url
    }

    /// 音频能量（近静音门限用）。
    private func rms(_ s: [Float]) -> Float {
        guard !s.isEmpty else { return 0 }
        var sum: Float = 0; for v in s { sum += v * v }
        return (sum / Float(s.count)).squareRoot()
    }

    /// 自定义词汇 → prompt 偏置 token（模型加载后才有 tokenizer）。
    private func vocabPromptTokens() -> [Int]? {
        let raw = ConfigStore.snapshot.transcription.customVocabulary
        let terms = raw.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !terms.isEmpty, let tok = pipe?.tokenizer else { return nil }
        return tok.encode(text: " " + terms.joined(separator: ", "))
    }

    // MARK: - 重复文本清洗

    func cleanRepetitiveText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        if isMeaninglessOutput(text) { return "" }
        var words = text.split(separator: " ").map(String.init)
        guard words.count >= 3 else { return text }
        words = removeWordRepetitions(words)
        words = removePhraseRepetitions(words)
        let result = words.joined(separator: " ")
        if repetitionRatio(words) > 0.7 { return "" }
        return result
    }

    private func isMeaninglessOutput(_ text: String) -> Bool {
        let lower = text.lowercased()
        let patterns = ["thank you for watching", "thanks for watching", "like and subscribe",
                        "music playing", "applause", "laughter", "um um um", "uh uh uh", "ah ah ah"]
        if patterns.contains(where: { lower.contains($0) }) { return true }
        let uniqueChars = Set(lower.replacingOccurrences(of: " ", with: ""))
        if uniqueChars.count <= 3, text.count > 10 { return true }
        return false
    }

    private func removeWordRepetitions(_ words: [String]) -> [String] {
        var out: [String] = []
        for w in words where out.last?.lowercased() != w.lowercased() {
            out.append(w)
        }
        return out
    }

    private func removePhraseRepetitions(_ words: [String]) -> [String] {
        guard words.count >= 4 else { return words }
        var out: [String] = []
        var i = 0
        while i < words.count {
            var matched = false
            let maxLen = min(5, (words.count - i) / 2)
            if maxLen >= 2 {
                for len in stride(from: maxLen, through: 2, by: -1) {
                    let p1 = Array(words[i..<i+len])
                    let p2 = Array(words[i+len..<i+2*len])
                    if p1.map({ $0.lowercased() }) == p2.map({ $0.lowercased() }) {
                        out.append(contentsOf: p1)
                        i += 2 * len
                        matched = true
                        break
                    }
                }
            }
            if !matched { out.append(words[i]); i += 1 }
        }
        return out
    }

    private func repetitionRatio(_ words: [String]) -> Float {
        guard words.count >= 4 else { return 0.0 }
        var counts: [String: Int] = [:]
        for w in words { counts[w.lowercased(), default: 0] += 1 }
        let repeated = counts.values.reduce(0) { $0 + max(0, $1 - 1) }
        return Float(repeated) / Float(words.count)
    }
}
