import SwiftUI
import GRDB

/// 录音卡片：模板栏（套用已存模板 + 存为模板）。
struct RecordingTemplateBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var templates: [RecordingTemplate] = []
    @State private var observation: AnyDatabaseCancellable?
    @State private var showSave = false
    @State private var saveName = ""

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.stack").foregroundStyle(.secondary).frame(width: 18)
            Menu {
                if templates.isEmpty {
                    Text("No templates yet")
                } else {
                    ForEach(templates) { t in
                        Button(t.name) { Task { await model.applyTemplate(t) } }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(templates.isEmpty ? "Templates" : "Apply template").font(.caption)
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            Spacer()
            Button { saveName = ""; showSave = true } label: { Label("Save as template", systemImage: "plus") }
                .font(.caption).buttonStyle(.bordered).controlSize(.small)
            Button { openWindow(id: "templates") } label: { Image(systemName: "slider.horizontal.3") }
                .buttonStyle(.borderless).help("Manage templates")
        }
        .task { templates = await model.recordingTemplates(); startObserving() }
        .onDisappear { observation?.cancel(); observation = nil }
        .alert("Save as template", isPresented: $showSave) {
            TextField("Template name (e.g. Standup A&B)", text: $saveName)
            Button("Save") {
                let n = saveName
                Task { await model.saveTemplate(id: nil, name: n); templates = await model.recordingTemplates() }
            }.disabled(saveName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Saves the current engine, languages, audio sources and attendees as a reusable preset.") }
    }

    private func startObserving() {
        observation?.cancel()
        let obs = ValueObservation.tracking { db -> Int in try RecordingTemplate.fetchAll(db).count }
        observation = obs.start(in: model.dbPool, scheduling: .async(onQueue: .main),
            onError: { _ in }, onChange: { _ in Task { @MainActor in templates = await model.recordingTemplates() } })
    }
}

/// 录音卡片：转写引擎 + 模型 + 语音检测（写 ConfigStore，与原 Engine 设置一致）。
struct TranscriptEngineSection: View {
    @Environment(AppModel.self) private var model
    @State private var provider = ConfigStore.snapshot.transcription.provider
    @State private var modelId = ConfigStore.snapshot.transcription.model
    @State private var vad = ConfigStore.snapshot.transcription.vadMode

    private let providers: [(id: String, label: String)] = [
        ("parakeet", "Parakeet (fast, multilingual)"),
        ("qwen3-asr", "Qwen3-ASR (best for Chinese)"),
        ("localWhisper", "Whisper"),
        ("elevenlabs", "ElevenLabs (cloud)"),
        ("assemblyai", "AssemblyAI (cloud)"),
        ("deepgram", "Deepgram (cloud)"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Transcription engine").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Image(systemName: "waveform.badge.mic").foregroundStyle(.secondary).frame(width: 18)
                // Binding setter：只在用户实际选择时跑（程序化赋值 provider/modelId/vad 不会触发）
                Picker("", selection: Binding(get: { provider }, set: { newP in
                    provider = newP; modelId = Self.defaultModel(newP); model.setTranscriptProvider(newP); persist()
                })) { ForEach(providers, id: \.id) { Text($0.label).tag($0.id) } }.labelsHidden()
                Picker("", selection: Binding(get: { modelId }, set: { modelId = $0; persist() })) {
                    ForEach(Self.models(provider), id: \.id) { Text($0.label).tag($0.id) }
                }.labelsHidden()
            }
            HStack(spacing: 8) {
                Image(systemName: "scissors").foregroundStyle(.secondary).frame(width: 18)
                Picker("", selection: Binding(get: { vad }, set: { v in vad = v; ConfigStore.shared.update { $0.transcription.vadMode = v } })) {
                    Text("Energy (fast)").tag("rms")
                    Text("Silero (filters music)").tag("silero")
                }.labelsHidden().fixedSize()
                Spacer()
            }
        }
        // 套用模板后从 ConfigStore 同步显示（provider 相同也同步 model/vad；不触发上面的 setter）
        .onChange(of: model.transcriptConfigTick) { _, _ in
            provider = model.transcriptProvider
            modelId = ConfigStore.snapshot.transcription.model
            vad = ConfigStore.snapshot.transcription.vadMode
        }
    }

    private func persist() {
        let p = provider, m = modelId
        Task { try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptConfig(provider: p, model: m); await model.refreshModelReady() }
    }

    static func defaultModel(_ provider: String) -> String {
        switch provider {
        case "localWhisper": return AppConstants.defaultWhisperModel
        case "qwen3-asr": return QwenEngine.defaultModelId
        case "parakeet": return AppConstants.defaultParakeetModel
        default: return models(provider).first?.id ?? provider
        }
    }

    static func models(_ provider: String) -> [TxModelOption] {
        switch provider {
        case "localWhisper": return whisperModelCatalog.map { TxModelOption(id: $0.variant, label: "\($0.displayName) · \($0.sizeMB) MB") }
        case "parakeet": return ParakeetModelCatalog.catalog.map { TxModelOption(id: $0.name, label: "\($0.name) · \($0.sizeMB) MB") }
        case "qwen3-asr": return QwenEngine.catalog.map { TxModelOption(id: $0.id, label: "\($0.label) · \($0.sizeMB) MB") }
        case "deepgram": return [TxModelOption(id: "nova-3", label: "Nova-3"), TxModelOption(id: "nova-2", label: "Nova-2")]
        case "elevenlabs": return [TxModelOption(id: "scribe_v1", label: "Scribe v1"), TxModelOption(id: "scribe_v2_realtime", label: "Scribe v2 Realtime")]
        case "assemblyai": return [TxModelOption(id: "universal-streaming", label: "Universal Streaming"),
                                   TxModelOption(id: "universal-streaming-multilingual", label: "Universal Streaming · Multilingual")]
        default: return []
        }
    }
}
