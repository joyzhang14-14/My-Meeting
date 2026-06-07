import SwiftUI

/// 模板编辑器（弹出 sheet）：复用录音配置组件，操作全局态作为草稿，Save 时快照成模板。
/// editing=nil → 新建（以当前配置为起点）；否则编辑该模板（先 applyTemplate 载入）。
struct TemplateEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let editing: RecordingTemplate?
    var onSaved: () async -> Void

    @State private var name = ""
    @State private var enrolled: [SpeakerProfile] = []
    @State private var loaded = false
    // 自动摘要
    @State private var autoSummarize = false
    @State private var sumProvider = "claude"
    @State private var sumModel = ""
    @State private var sumModels: [LLMModelInfo] = []
    @State private var sumLang = ""
    @State private var sumDesc = ""
    @State private var sumParticipants: [String] = []
    @State private var participantInput = ""

    private let summaryProviders = ["claude-code", "codex", "claude", "openai", "groq", "openrouter", "ollama", "gemini", "custom-openai"]
    private func sumProviderLabel(_ p: String) -> String {
        switch p {
        case "claude-code": return "Claude Code"
        case "codex": return "Codex"
        case "claude": return "Anthropic API"
        case "openai": return "OpenAI"
        default: return p
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(editing == nil ? "New Template" : "Edit Template").font(.title2.bold())
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    let nm = name
                    Task {
                        _ = await model.saveTemplate(id: editing?.id, name: nm, createdAt: editing?.createdAt,
                            autoSummarize: autoSummarize, summaryProvider: sumProvider, summaryModel: sumModel,
                            summaryLanguage: sumLang, summaryDescription: sumDesc, summaryParticipants: sumParticipants)
                        await onSaved(); dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field("Template name") {
                        TextField("e.g. Standup with A & B", text: $name).textFieldStyle(.roundedBorder)
                    }
                    field("Audio sources") { DeviceSelectionView() }
                    field("Transcription") { TranscriptEngineSection() }
                    field("Languages") { LanguageMultiSelect() }
                    if !enrolled.isEmpty {
                        field("Expected attendees (trained voices)") { attendees }
                    }
                    field("Auto-summarize") { autoSummarizeSection }
                }
                .padding(20).frame(maxWidth: 540, alignment: .leading)
            }
        }
        .frame(minWidth: 580, minHeight: 600)
        .task {
            if !loaded {
                loaded = true
                let enabled = summaryProviders.filter { !ConfigStore.snapshot.summary.disabledProviders.contains($0) }
                if let t = editing {
                    await model.applyTemplate(t); name = t.name
                    autoSummarize = t.autoSummarize
                    sumProvider = t.summaryProvider.isEmpty ? (enabled.first ?? "claude") : t.summaryProvider
                    sumModel = t.summaryModel
                    sumLang = t.summaryLanguage; sumDesc = t.summaryDescription; sumParticipants = t.summaryParticipants
                } else {
                    sumProvider = enabled.first ?? "claude"   // 新建：默认首个启用的 provider
                }
                if !enabled.isEmpty, !enabled.contains(sumProvider) { sumProvider = enabled.first! }   // 已禁用的回落
            }
            enrolled = await model.enrolledSpeakers()
        }
    }

    // MARK: - 自动摘要区

    private var autoSummarizeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Auto-generate a summary after recording / import", isOn: $autoSummarize)
            if autoSummarize {
                HStack {
                    Text("AI model").font(.caption).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                    Picker("", selection: $sumProvider) {
                        ForEach(summaryProviders.filter { !ConfigStore.snapshot.summary.disabledProviders.contains($0) }, id: \.self) { Text(sumProviderLabel($0)).tag($0) }
                    }.labelsHidden().fixedSize()
                    Picker("", selection: $sumModel) {
                        if sumModels.isEmpty { Text(sumModel.isEmpty ? "Default" : sumModel).tag(sumModel) }
                        else { ForEach(sumModels) { Text($0.displayName ?? $0.id).tag($0.id) } }
                    }.labelsHidden().fixedSize()
                    Spacer()
                }.task(id: sumProvider) { await loadSumModels() }
                HStack {
                    Text("Output language").font(.caption).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                    Picker("", selection: $sumLang) {
                        Text("As spoken").tag("")
                        ForEach(Languages.long.filter { $0.code != "auto" && $0.code != "auto-translate" }) { Text($0.name).tag($0.code) }
                    }.labelsHidden().fixedSize()
                    Spacer()
                }
                TextField("Brief description (optional · improves accuracy)", text: $sumDesc, axis: .vertical)
                    .lineLimit(1...3).textFieldStyle(.roundedBorder)
                HStack {
                    TextField("Add participant, then Enter", text: $participantInput)
                        .textFieldStyle(.roundedBorder).onSubmit { addParticipant() }
                    Button { addParticipant() } label: { Image(systemName: "plus") }
                        .disabled(participantInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if !sumParticipants.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(sumParticipants, id: \.self) { p in
                            HStack(spacing: 4) {
                                Text(p).font(.caption)
                                Button { sumParticipants.removeAll { $0 == p } } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.15), in: Capsule()).foregroundStyle(Color.accentColor)
                        }
                    }
                }
            }
        }
    }

    private func addParticipant() {
        let n = participantInput.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !sumParticipants.contains(n) else { participantInput = ""; return }
        sumParticipants.append(n); participantInput = ""
    }

    private func loadSumModels() async {
        guard !sumProvider.isEmpty, let kind = ProviderKind.from(sumProvider),
              let p = ProviderRegistry().provider(for: kind) else { sumModels = []; return }
        let disabled = ConfigStore.snapshot.summary.disabledModels
        let models = ((try? await p.listModels()) ?? []).filter { !disabled.contains("\(sumProvider)|\($0.id)") }
        sumModels = models
        if !models.contains(where: { $0.id == sumModel }) { sumModel = models.first?.id ?? "" }
    }

    // MARK: - 参会人（录音用，绑声纹）

    private var attendees: some View {
        FlowLayout(spacing: 6) {
            ForEach(enrolled) { s in
                let on = model.expectedSpeakerIDs.contains(s.id)
                Button {
                    if on { model.expectedSpeakerIDs.remove(s.id) } else { model.expectedSpeakerIDs.insert(s.id) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: on ? "checkmark.circle.fill" : "person.crop.circle")
                        Text(s.name)
                    }
                    .font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
                    .background((on ? Color.accentColor : Color.secondary).opacity(0.15), in: Capsule())
                    .foregroundStyle(on ? Color.accentColor : .secondary).contentShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}
