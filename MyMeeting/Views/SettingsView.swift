import SwiftUI

/// 下载进度共享（@MainActor @Observable，供 @Sendable 回调安全更新）。
@MainActor @Observable
final class ModelDownloadState {
    var progress: [String: Double] = [:]
}

/// 设置页：4 个分段 —— Engine（摘要+转写）/ Models / Storage / General。每段用分组卡片包裹。
struct SettingsPage: View {
    enum Section: String, CaseIterable, Identifiable {
        case engine = "Engine", models = "Models", training = "Training", storage = "Storage", general = "General"
        var id: String { rawValue }
    }
    @State private var section: Section = .engine

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $section) {
                ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            .padding(16)
            Divider()
            switch section {
            case .engine: EngineSettingsTab()
            case .models: ModelsSettingsTab()
            case .training: TrainingSettingsTab()
            case .storage: StorageSettingsTab()
            case .general: GeneralSettingsTab()
            }
        }
        .navigationTitle("Settings")
    }
}

/// Engine：摘要 provider/模型/key + 转写 provider/语言/云端 key + 系统音频后端。分组卡片。
/// 转写模型下拉项（id=模型标识，label=展示名）。
struct TxModelOption: Identifiable, Hashable { let id: String; let label: String }

/// 简单换行布局（chip 平铺自动换行）。
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > maxW, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW == .infinity ? x : maxW, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxW = bounds.width
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > maxW, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

struct EngineSettingsTab: View {
    @Environment(AppModel.self) private var model
    // 摘要
    @State private var sumProvider = "claude"
    @State private var sumModel = "claude-sonnet-4-6"
    @State private var sumKey = ""
    @State private var sumEndpoint = ""
    @State private var sumSaved = false
    @State private var sumModels: [LLMModelInfo] = []
    @State private var loadingModels = false
    // 转写
    @State private var txProvider = "parakeet"
    @State private var txModel = AppConstants.defaultParakeetModel
    @State private var cloudKey = ""
    @State private var cloudKeySaved = false
    @State private var vocabTerms: [String] = []
    @State private var vocabInput = ""
    @State private var txLanguages: Set<String> = []
    @State private var txTranslate = false
    // 音频后端
    @State private var backend = AudioBackendStore.shared.current

    private let sumProviders = ["claude", "openai", "groq", "openrouter", "ollama", "gemini", "custom-openai", "builtin-ai"]
    private let cloudProviders = ["elevenlabs", "assemblyai", "deepgram"]
    private var isCloudTx: Bool { cloudProviders.contains(txProvider) }

    var body: some View {
        Form {
            SwiftUI.Section("AI Summary") {
                Picker("Provider", selection: $sumProvider) {
                    ForEach(sumProviders, id: \.self) { p in
                        Text(p == "builtin-ai" ? "Built-in AI (local · coming soon)" : p).tag(p)
                    }
                }
                if sumProvider == "builtin-ai" {
                    Text("The built-in local AI (MLX) is still in development. Please choose a cloud provider or local Ollama for now.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if sumProvider == "custom-openai" {
                    TextField("Endpoint (OpenAI-compatible, e.g. https://host/v1)", text: $sumEndpoint)
                }
                modelRow
                if sumProvider != "ollama" && sumProvider != "builtin-ai" {
                    SecureField("API Key", text: $sumKey)
                }
                HStack {
                    Button("Save") { saveSummary() }.buttonStyle(.borderedProminent)
                    if sumSaved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                }
            }

            SwiftUI.Section("Transcription") {
                Picker("Provider", selection: $txProvider) {
                    Text("Parakeet (FluidAudio, fast, multilingual)").tag("parakeet")
                    Text("Qwen3-ASR (MLX, best for Chinese)").tag("qwen3-asr")
                    Text("Whisper (WhisperKit)").tag("localWhisper")
                    Divider()
                    Text("ElevenLabs Scribe (cloud)").tag("elevenlabs")
                    Text("AssemblyAI (cloud)").tag("assemblyai")
                    Text("Deepgram (cloud)").tag("deepgram")
                }
                Picker("Model", selection: $txModel) {
                    ForEach(transcriptModelOptions(txProvider), id: \.id) { opt in
                        Text(opt.label).tag(opt.id)
                    }
                }
                let concreteLangs = Languages.supported(for: txProvider).filter { $0.code != "auto" && $0.code != "auto-translate" }
                if !concreteLangs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Languages")
                            Spacer()
                            Menu {
                                ForEach(concreteLangs) { lang in
                                    Button { toggleLanguage(lang.code) } label: {
                                        Label(lang.name, systemImage: txLanguages.contains(lang.code) ? "checkmark" : "")
                                    }
                                }
                                if !txLanguages.isEmpty { Divider(); Button("Clear (auto-detect)") { txLanguages = []; applyLanguage() } }
                            } label: { Label("Add", systemImage: "plus.circle") }
                            .menuStyle(.borderlessButton).fixedSize()
                        }
                        // 选中的语言直接平铺成 chip（不用点开下拉就能看见），点 × 移除
                        if txLanguages.isEmpty {
                            Text(txTranslate ? "Auto-detect → translate to English" : "Auto-detect (all languages)")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            FlowLayout(spacing: 6) {
                                ForEach(txLanguages.sorted(), id: \.self) { code in
                                    HStack(spacing: 4) {
                                        Text(Languages.name(for: code)).font(.caption)
                                        Button { toggleLanguage(code) } label: { Image(systemName: "xmark.circle.fill") }
                                            .buttonStyle(.plain).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                    Toggle("Translate to English", isOn: $txTranslate)
                        .disabled(txLanguages.count == 1)
                        .onChange(of: txTranslate) { _, _ in applyLanguage() }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Label("Custom vocabulary", systemImage: "text.book.closed")
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        TextField("Add a term, then press Enter or ＋", text: $vocabInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addVocab() }
                        Button { addVocab() } label: { Image(systemName: "plus") }
                            .disabled(vocabInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if !vocabTerms.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(vocabTerms, id: \.self) { term in
                                HStack(spacing: 4) {
                                    Text(term).font(.caption)
                                    Button { removeVocab(term) } label: { Image(systemName: "xmark.circle.fill") }
                                        .buttonStyle(.plain).font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    Text("Names, products, jargon, acronyms — transcription will favor these.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                Text(engineHint).font(.caption).foregroundStyle(.secondary)
                if isCloudTx {
                    SecureField("\(txProvider) API Key", text: $cloudKey)
                    HStack {
                        Button("Save Key") { saveCloudKey() }.buttonStyle(.bordered).controlSize(.small)
                        if cloudKeySaved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                    }
                }
            }

            SwiftUI.Section("System Audio Backend") {
                Picker("Backend", selection: $backend) {
                    ForEach(AudioBackend.available, id: \.self) { Text($0.name).tag($0) }
                }
                .onChange(of: backend) { _, new in AudioBackendStore.shared.current = new }
                Text(backend.description).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await load(); await loadSummaryModels() }
        .onChange(of: sumProvider) { _, _ in
            sumSaved = false
            Task { await loadSummaryModels(selectFirstIfInvalid: true) }
        }
        .onChange(of: txProvider) { _, new in
            cloudKeySaved = false
            model.setTranscriptProvider(new)        // 同步引擎给录音卡片的语言过滤 + 回落不支持的语言
            txModel = defaultTranscriptModel(new)   // 触发下方 onChange(txModel) 落库
            if cloudProviders.contains(new) {
                Task { cloudKey = ((try? await SettingsRepository(dbPool: model.dbPool).getTranscriptApiKey(provider: new)) ?? nil) ?? "" }
            }
        }
        .onChange(of: txModel) { _, _ in saveTranscript() }
    }

    private var engineHint: String {
        switch txProvider {
        case "qwen3-asr": return "Local MLX/ANE. Strong Chinese / mixed Chinese-English. Needs model download (~2.3 GB)."
        case "localWhisper": return "Local CoreML/ANE, high accuracy, supports translation."
        case "elevenlabs", "assemblyai", "deepgram": return "Cloud streaming (WebSocket). Requires an API key and internet."
        default: return "Local CoreML/ANE, 120-190× realtime, multilingual."
        }
    }

    // MARK: - 模型选择（跟随 provider 拉取可用模型；拉不到则手填）

    @ViewBuilder
    private var modelRow: some View {
        HStack {
            if sumModels.isEmpty {
                TextField("Model", text: $sumModel)   // custom/builtin 或未配 key → 手填
            } else {
                Picker("Model", selection: $sumModel) {
                    ForEach(modelOptions, id: \.self) { id in
                        Text(displayName(for: id)).tag(id)
                    }
                }
            }
            if loadingModels {
                ProgressView().controlSize(.small)
            } else {
                Button { Task { await loadSummaryModels() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Fetch available models")
            }
        }
    }

    /// 当前已保存模型若不在拉取列表里也保留它，避免下拉选不中。
    private var modelOptions: [String] {
        var ids = sumModels.map(\.id)
        if !sumModel.isEmpty, !ids.contains(sumModel) { ids.insert(sumModel, at: 0) }
        return ids
    }
    private func displayName(for id: String) -> String {
        sumModels.first(where: { $0.id == id })?.displayName ?? id
    }

    /// 按当前 provider 拉可用模型。custom-openai/builtin-ai 无法列出 → 清空走手填。
    private func loadSummaryModels(selectFirstIfInvalid: Bool = false) async {
        guard let kind = ProviderKind.from(sumProvider),
              let prov = ProviderRegistry().provider(for: kind) else {
            sumModels = []
            return
        }
        loadingModels = true
        defer { loadingModels = false }
        let fetched = (try? await prov.listModels()) ?? []
        sumModels = fetched.sorted { ($0.displayName ?? $0.id).lowercased() < ($1.displayName ?? $1.id).lowercased() }
        if selectFirstIfInvalid, !sumModels.isEmpty, !sumModels.contains(where: { $0.id == sumModel }) {
            sumModel = sumModels.first!.id
        }
    }

    private func load() async {
        let repo = SettingsRepository(dbPool: model.dbPool)
        if let cfg = try? await repo.getModelConfig() { sumProvider = cfg.provider; sumModel = cfg.model }
        sumKey = ((try? await repo.getApiKey(provider: sumProvider)) ?? nil) ?? ""
        if sumProvider == "custom-openai", let c = try? await repo.getCustomOpenAIConfig() {
            sumEndpoint = c.endpoint; sumKey = c.apiKey; if !c.model.isEmpty { sumModel = c.model }
        }
        if let cfg = try? await repo.getTranscriptConfig() { txProvider = cfg.provider; txModel = cfg.model }
        if isCloudTx { cloudKey = ((try? await repo.getTranscriptApiKey(provider: txProvider)) ?? nil) ?? "" }
        vocabTerms = Self.parseVocab(ConfigStore.snapshot.transcription.customVocabulary)
        txLanguages = Set(ConfigStore.snapshot.transcription.languages)
        let pref = model.languagePreference
        if pref == "auto-translate" { txTranslate = true }
        else if pref != "auto", txLanguages.isEmpty { txLanguages = [pref] }   // 旧单选迁移
    }

    // MARK: - 自定义词汇（chip 标签式：加一个 / 删一个）

    private static func parseVocab(_ s: String) -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for t in s.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" }) {
            let term = t.trimmingCharacters(in: .whitespaces)
            if !term.isEmpty, seen.insert(term.lowercased()).inserted { out.append(term) }
        }
        return out
    }
    private func addVocab() {
        let term = vocabInput.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty, !vocabTerms.contains(where: { $0.lowercased() == term.lowercased() }) else { vocabInput = ""; return }
        vocabTerms.append(term)
        vocabInput = ""
        persistVocab()
    }
    private func removeVocab(_ term: String) {
        vocabTerms.removeAll { $0 == term }
        persistVocab()
    }
    private func persistVocab() {
        let joined = vocabTerms.joined(separator: ", ")
        ConfigStore.shared.update { $0.transcription.customVocabulary = joined }
    }

    // MARK: - 语言多选（空/多选=自动检测；选 1=锁定该语言）

    private var languageSummary: String {
        if txLanguages.isEmpty { return txTranslate ? "Auto → English" : "Auto-detect" }
        if txLanguages.count == 1 { return Languages.name(for: txLanguages.first!) }
        return "\(txLanguages.count) selected · auto-detect"
    }
    private func toggleLanguage(_ code: String) {
        if txLanguages.contains(code) { txLanguages.remove(code) } else { txLanguages.insert(code) }
        applyLanguage()
    }
    private func applyLanguage() {
        let effective = txLanguages.count == 1 ? txLanguages.first! : (txTranslate ? "auto-translate" : "auto")
        model.setLanguage(effective)
        let langs = Array(txLanguages)
        Task { await ConfigStore.shared.update { $0.transcription.languages = langs } }
    }

    private func saveSummary() {
        let p = sumProvider, m = sumModel, k = sumKey, ep = sumEndpoint
        Task {
            let repo = SettingsRepository(dbPool: model.dbPool)
            try? await repo.saveModelConfig(provider: p, model: m, whisperModel: "large-v3", ollamaEndpoint: nil)
            if p == "custom-openai" {
                try? await repo.saveCustomOpenAIConfig(CustomOpenAIConfig(endpoint: ep, apiKey: k, model: m, maxTokens: nil, temperature: nil, topP: nil))
            } else if p != "ollama", !k.isEmpty {
                try? await repo.saveApiKey(provider: p, apiKey: k)
            }
            sumSaved = true
        }
    }

    private func saveCloudKey() {
        let p = txProvider, k = cloudKey
        Task { try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptApiKey(provider: p, apiKey: k); cloudKeySaved = true }
    }

    private func saveTranscript() {
        let p = txProvider, m = txModel
        Task {
            try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptConfig(provider: p, model: m)
            await model.refreshModelReady()
        }
    }

    /// 各转写 provider 的默认模型。
    private func defaultTranscriptModel(_ provider: String) -> String {
        switch provider {
        case "localWhisper": return AppConstants.defaultWhisperModel
        case "qwen3-asr": return QwenEngine.defaultModelId
        case "parakeet": return AppConstants.defaultParakeetModel
        default: return transcriptModelOptions(provider).first?.id ?? provider
        }
    }

    /// 各转写 provider 的可选模型清单（id + 展示名）。本地模型的下载状态见 Models 标签页。
    private func transcriptModelOptions(_ provider: String) -> [TxModelOption] {
        switch provider {
        case "localWhisper":
            return whisperModelCatalog.map { TxModelOption(id: $0.variant, label: "\($0.displayName) · \($0.sizeMB) MB") }
        case "parakeet":
            return ParakeetModelCatalog.catalog.map { TxModelOption(id: $0.name, label: "\($0.name) · \($0.sizeMB) MB") }
        case "qwen3-asr":
            return QwenEngine.catalog.map { TxModelOption(id: $0.id, label: "\($0.label) · \($0.sizeMB) MB") }
        case "deepgram":
            return [TxModelOption(id: "nova-3", label: "Nova-3"), TxModelOption(id: "nova-2", label: "Nova-2")]
        case "elevenlabs":
            return [TxModelOption(id: "scribe_v1", label: "Scribe v1"), TxModelOption(id: "scribe_v2_realtime", label: "Scribe v2 Realtime")]
        case "assemblyai":
            return [TxModelOption(id: "universal-streaming", label: "Universal Streaming"),
                    TxModelOption(id: "universal-streaming-multilingual", label: "Universal Streaming · Multilingual")]
        default:
            return []
        }
    }
}

struct ModelsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var whisperModels: [ModelInfo] = []
    @State private var parakeetModels: [ParakeetModelInfo] = []
    @State private var dl = ModelDownloadState()

    enum Kind { case whisper, parakeet, qwen }
    @State private var qwenReady: [String: Bool] = [:]
    @State private var diarizationReady = false

    var body: some View {
        Form {
            SwiftUI.Section("Qwen3-ASR Models (best for Chinese)") {
                ForEach(Array(QwenEngine.catalog.enumerated()), id: \.offset) { _, m in
                    row(name: m.id, label: m.label, desc: "MLX · Chinese / mixed Chinese-English", sizeMB: m.sizeMB,
                        available: qwenReady[m.id] ?? false, kind: .qwen)
                }
            }
            SwiftUI.Section("Parakeet Models") {
                ForEach(parakeetModels) { m in
                    row(name: m.name, label: m.name, desc: m.description, sizeMB: m.sizeMB,
                        available: m.status == .available, corrupted: isCorrupted(m.status), kind: .parakeet)
                }
            }
            SwiftUI.Section("Whisper Models") {
                ForEach(whisperModels) { m in
                    row(name: m.name, label: m.name, desc: m.description, sizeMB: m.sizeMB,
                        available: m.status == .available, corrupted: isCorrupted(m.status), kind: .whisper)
                }
            }
            SwiftUI.Section("Speaker Diarization") {
                HStack {
                    VStack(alignment: .leading) {
                        Text("Speaker separation model")
                        Text("FluidAudio · identifies who spoke in a meeting · used by Identify Speakers")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let p = dl.progress["diarization"] {
                        HStack(spacing: 6) { ProgressView(value: p).frame(width: 90); Text("\(Int(p*100))%").font(.caption).foregroundStyle(.secondary) }
                    } else if diarizationReady {
                        Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                        Button("Delete", role: .destructive) { deleteDiarization() }
                    } else {
                        Button("Download") { downloadDiarization() }.buttonStyle(.borderedProminent).controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
    }

    private func downloadDiarization() {
        dl.progress["diarization"] = 0
        let state = dl
        Task {
            try? await DiarizationService.downloadModels(progress: { p in Task { @MainActor in state.progress["diarization"] = p } })
            dl.progress["diarization"] = nil
            diarizationReady = DiarizationService.isDownloaded
        }
    }
    private func deleteDiarization() {
        DiarizationService.deleteModels()
        diarizationReady = false
    }

    private func isCorrupted(_ s: ParakeetModelStatus) -> Bool { if case .corrupted = s { return true }; return false }
    private func isCorrupted(_ s: WhisperModelStatus) -> Bool { if case .corrupted = s { return true }; return false }

    @ViewBuilder
    private func row(name: String, label: String, desc: String, sizeMB: UInt32, available: Bool, corrupted: Bool = false, kind: Kind) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(label)
                Text("\(desc) · \(sizeMB) MB").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let p = dl.progress[name] {
                HStack(spacing: 6) { ProgressView(value: p).frame(width: 90); Text("\(Int(p*100))%").font(.caption).foregroundStyle(.secondary) }
            } else if available {
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                Button("Delete", role: .destructive) { delete(name, kind: kind) }
            } else if corrupted {
                Label("Corrupted", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                Button("Repair") { delete(name, kind: kind); download(name, kind: kind) }.buttonStyle(.borderedProminent).controlSize(.small)
            } else {
                Button("Download") { download(name, kind: kind) }.buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
    }

    private func refresh() async {
        whisperModels = (try? await model.transcription.whisper.discoverModels()) ?? []
        parakeetModels = await model.transcription.parakeet.discoverModels()
        var q: [String: Bool] = [:]
        for m in QwenEngine.catalog { q[m.id] = QwenEngine.isOnDisk(modelId: m.id) }
        qwenReady = q
        diarizationReady = DiarizationService.isDownloaded
    }

    private func download(_ name: String, kind: Kind) {
        dl.progress[name] = 0
        let state = dl
        let cb: @Sendable (Double) -> Void = { p in Task { @MainActor in state.progress[name] = p } }
        Task {
            switch kind {
            case .whisper: try? await model.transcription.whisper.downloadModel(name, progress: cb)
            case .parakeet: try? await model.transcription.parakeet.downloadModel(name, progress: cb)
            case .qwen: try? await model.transcription.qwen.downloadModel(name, progress: cb)
            }
            dl.progress[name] = nil
            await refresh()
            await model.refreshModelReady()
        }
    }

    private func delete(_ name: String, kind: Kind) {
        Task {
            switch kind {
            case .whisper: _ = try? await model.transcription.whisper.deleteModel(name)
            case .parakeet: _ = try? await model.transcription.parakeet.deleteModel(name)
            case .qwen: try? await model.transcription.qwen.deleteModel(name)
            }
            await refresh()
            await model.refreshModelReady()
        }
    }
}
