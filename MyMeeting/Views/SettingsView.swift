import SwiftUI

/// 下载进度共享（@MainActor @Observable，供 @Sendable 回调安全更新）。
@MainActor @Observable
final class ModelDownloadState {
    var progress: [String: Double] = [:]
}

/// 设置页（主窗口内，分段切换）。替代独立 Settings Scene。
struct SettingsPage: View {
    enum Section: String, CaseIterable, Identifiable {
        case summary = "Summary", transcription = "Transcription", recording = "Recording"
        case models = "Models", notifications = "Notifications", beta = "Beta", about = "About"
        var id: String { rawValue }
    }
    @State private var section: Section = .summary

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $section) {
                ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 720)
            .padding(16)
            Divider()
            ScrollView {
                Group {
                    switch section {
                    case .summary: SummarySettingsTab()
                    case .transcription: TranscriptionSettingsTab()
                    case .recording: RecordingSettingsTab()
                    case .models: ModelsSettingsTab()
                    case .notifications: NotificationsSettingsTab()
                    case .beta: BetaSettingsTab()
                    case .about: AboutTab()
                    }
                }
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
        }
        .navigationTitle("Settings")
    }
}

struct SummarySettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var provider = "claude"
    @State private var modelName = "claude-sonnet-4-6"
    @State private var apiKey = ""
    @State private var endpoint = ""
    @State private var saved = false

    private let providers = ["claude", "openai", "groq", "openrouter", "ollama", "gemini", "custom-openai", "builtin-ai"]

    var body: some View {
        Form {
            SwiftUI.Section("AI Summary Engine") {
                Picker("Provider", selection: $provider) {
                    ForEach(providers, id: \.self) { p in
                        Text(p == "builtin-ai" ? "Built-in AI (local · coming soon)" : p).tag(p)
                    }
                }
                if provider == "builtin-ai" {
                    Text("The built-in local AI (MLX) is still in development and not yet available. Please choose a cloud provider (Claude/OpenAI/Groq/OpenRouter/Gemini) or local Ollama for now.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if provider == "custom-openai" {
                    TextField("Endpoint (OpenAI-compatible, e.g. https://host/v1)", text: $endpoint)
                }
                TextField("Model", text: $modelName)
                if provider != "ollama" && provider != "builtin-ai" {
                    SecureField("API Key", text: $apiKey)
                }
            }
            SwiftUI.Section {
                Button("Save") { save() }.buttonStyle(.borderedProminent)
                if saved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .onChange(of: provider) { _, _ in saved = false }
    }

    private func load() async {
        let repo = SettingsRepository(dbPool: model.dbPool)
        if let cfg = try? await repo.getModelConfig() { provider = cfg.provider; modelName = cfg.model }
        let k = try? await repo.getApiKey(provider: provider)
        apiKey = (k ?? nil) ?? ""
        if provider == "custom-openai", let c = try? await repo.getCustomOpenAIConfig() {
            endpoint = c.endpoint; apiKey = c.apiKey; if !c.model.isEmpty { modelName = c.model }
        }
    }

    private func save() {
        let p = provider, m = modelName, k = apiKey, ep = endpoint
        Task {
            let repo = SettingsRepository(dbPool: model.dbPool)
            try? await repo.saveModelConfig(provider: p, model: m, whisperModel: "large-v3", ollamaEndpoint: nil)
            if p == "custom-openai" {
                try? await repo.saveCustomOpenAIConfig(CustomOpenAIConfig(endpoint: ep, apiKey: k, model: m, maxTokens: nil, temperature: nil, topP: nil))
            } else if p != "ollama", !k.isEmpty {
                try? await repo.saveApiKey(provider: p, apiKey: k)
            }
            saved = true
        }
    }
}

struct TranscriptionSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var provider = "parakeet"
    @State private var language = "auto"
    @State private var cloudKey = ""
    @State private var cloudKeySaved = false

    private let cloudProviders = ["elevenlabs", "assemblyai", "deepgram"]
    private var isCloud: Bool { cloudProviders.contains(provider) }

    private var availableLanguages: [Languages.Lang] {
        provider == "parakeet" ? Languages.autoOnly : Languages.long
    }

    var body: some View {
        Form {
            SwiftUI.Section("Transcription Engine") {
                Picker("Provider", selection: $provider) {
                    Text("Parakeet (FluidAudio, fast, multilingual)").tag("parakeet")
                    Text("Qwen3-ASR (MLX, best for Chinese)").tag("qwen3-asr")
                    Text("Whisper (WhisperKit)").tag("localWhisper")
                    Divider()
                    Text("ElevenLabs Scribe (cloud)").tag("elevenlabs")
                    Text("AssemblyAI (cloud)").tag("assemblyai")
                    Text("Deepgram (cloud)").tag("deepgram")
                }
                Text(engineHint).font(.caption).foregroundStyle(.secondary)
            }
            if isCloud {
                SwiftUI.Section("API Key") {
                    SecureField("\(provider) API Key", text: $cloudKey)
                    Button("Save Key") { saveCloudKey() }.buttonStyle(.borderedProminent).controlSize(.small)
                    if cloudKeySaved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                }
            }
            SwiftUI.Section("Language") {
                Picker("Spoken language", selection: $language) {
                    ForEach(availableLanguages) { Text($0.name).tag($0.code) }
                }
                if provider == "parakeet" {
                    Text("Parakeet detects the language automatically; to specify a particular language, use Qwen3-ASR or Whisper.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Choose the meeting language for best accuracy. \"Auto-detect\" keeps the original language.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .onChange(of: provider) { _, new in
            if new == "parakeet", !Languages.autoOnly.contains(where: { $0.code == language }) {
                language = "auto"   // parakeet 仅支持 auto
            }
            cloudKeySaved = false
            saveProvider(new)
            if cloudProviders.contains(new) {
                Task { cloudKey = ((try? await SettingsRepository(dbPool: model.dbPool).getTranscriptApiKey(provider: new)) ?? nil) ?? "" }
            }
        }
        .onChange(of: language) { _, new in model.setLanguage(new) }
    }

    private var engineHint: String {
        switch provider {
        case "qwen3-asr": return "Local MLX/ANE. Strong Chinese / mixed Chinese-English. Needs model download (~2.3 GB)."
        case "localWhisper": return "Local CoreML/ANE, high accuracy, supports translation."
        case "elevenlabs", "assemblyai", "deepgram": return "Cloud streaming transcription (WebSocket). Requires an API key; pay-as-you-go and needs an internet connection."
        default: return "Local CoreML/ANE, 120-190× realtime, multilingual."
        }
    }

    private func load() async {
        if let cfg = try? await SettingsRepository(dbPool: model.dbPool).getTranscriptConfig() { provider = cfg.provider }
        language = model.languagePreference
        if isCloud { cloudKey = ((try? await SettingsRepository(dbPool: model.dbPool).getTranscriptApiKey(provider: provider)) ?? nil) ?? "" }
    }

    private func saveCloudKey() {
        let p = provider, k = cloudKey
        Task {
            try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptApiKey(provider: p, apiKey: k)
            cloudKeySaved = true
        }
    }

    private func saveProvider(_ provider: String) {
        let m: String
        switch provider {
        case "localWhisper": m = AppConstants.defaultWhisperModel
        case "qwen3-asr": m = AppConstants.defaultQwenModel
        case "elevenlabs", "assemblyai", "deepgram": m = provider
        default: m = AppConstants.defaultParakeetModel
        }
        Task {
            try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptConfig(provider: provider, model: m)
            await model.refreshModelReady()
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
        }
        .formStyle(.grouped)
        .task { await refresh() }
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
