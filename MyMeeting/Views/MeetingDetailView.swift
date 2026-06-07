import SwiftUI
import AppKit
import UniformTypeIdentifiers
import GRDB

/// 会议详情：标题可编辑 + 转写/摘要/笔记分页 + 音频回放 + 复制/导出。
struct MeetingDetailView: View {
    @Environment(AppModel.self) private var model
    let meetingID: String

    enum Tab: String, CaseIterable, Identifiable { case transcript = "Transcript", summary = "Summary", notes = "Notes"; var id: String { rawValue } }
    @State private var tab: Tab = .transcript

    @State private var details: MeetingDetails?
    @State private var summary: SummaryResponse?
    @State private var summaryError: String?
    @State private var generating = false
    @State private var showDeleteConfirm = false
    @State private var folderPath: String?
    @State private var editingSummary = false
    @State private var summaryDraft: SummaryResponse?
    // 摘要选项（拼进 prompt context）
    @State private var sumLang = ""                       // 输出语言(空=随录音/原文)
    @State private var sumDesc = ""                       // 简单描述
    @State private var sumParticipants: [String] = []     // 参会人
    @State private var participantInput = ""
    @State private var showSummaryOptions = false
    // 每条会议可选的摘要 provider + model（key 在 Connections）
    @State private var sumGenProvider = ""
    @State private var sumGenModel = ""
    @State private var sumGenModels: [LLMModelInfo] = []
    private let summaryProviders = ["claude-code", "codex", "claude", "openai", "groq", "openrouter", "ollama", "gemini", "custom-openai"]
    private func sumProviderLabel(_ p: String) -> String {
        switch p {
        case "claude-code": return "Claude Code (terminal login)"
        case "codex": return "Codex (terminal login)"
        case "claude": return "Anthropic API"
        case "openai": return "OpenAI"
        default: return p
        }
    }

    // 标题编辑
    @State private var editingTitle = false
    @State private var titleDraft = ""
    // 笔记
    @State private var notesDraft = ""
    @State private var notesLoaded = false
    @State private var notesSaved = false
    // 导出
    @State private var showExporter = false
    // 回放
    @State private var player = AudioPlayerModel()
    // 说话人重命名
    @State private var renameTarget: String?
    @State private var renameDraft = ""
    // Re-transcribe：分词器(VAD)选择 + 选项折叠
    @State private var reVad = ConfigStore.snapshot.transcription.vadMode
    @State private var showTranscriptOptions = false
    // 实时刷新：观察该会议的 transcripts/summary/meeting 行，任何写入自动重载（无需切换界面）
    @State private var observation: AnyDatabaseCancellable?

    var body: some View {
        Group {
            if let d = details { content(d) }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: meetingID) { await load(); startObserving() }
        .onDisappear { observation?.cancel(); observation = nil }
        .navigationTitle(details?.title ?? "Meeting")
        .toolbar {
            ToolbarItem {
                Button { if let p = folderPath { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } }
                    label: { Label("Open Folder", systemImage: "folder") }
                    .disabled(folderPath == nil)
            }
            ToolbarItem {
                Button(role: .destructive) { showDeleteConfirm = true } label: { Label("Delete", systemImage: "trash") }
            }
        }
        .alert("Rename speaker", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameDraft)
            Button("Save") {
                if let from = renameTarget, !renameDraft.trimmingCharacters(in: .whitespaces).isEmpty {
                    let to = renameDraft
                    Task { await model.renameSpeaker(meetingID: meetingID, from: from, to: to); await load() }
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .confirmationDialog("Delete this meeting? This can't be undone.", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await model.deleteMeeting(meetingID) } }
            Button("Cancel", role: .cancel) {}
        }
        .fileExporter(isPresented: $showExporter,
                      document: MarkdownDocument(text: summary.map(summaryMarkdown) ?? ""),
                      contentType: .plainText, defaultFilename: (details?.title ?? "summary")) { _ in }
    }

    // MARK: - 主体

    @ViewBuilder
    private var distinctSpeakerLabels: [String]? {
        guard let d = details else { return nil }
        let labels = Set(d.transcripts.compactMap { $0.speakerLabel })
        return labels.isEmpty ? nil : labels.sorted()
    }
    /// 稳定地把说话人标签映射到调色板颜色（不随启动变化）。
    private func speakerColor(_ label: String) -> Color {
        let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .indigo, .red]
        let n = label.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return palette[n % palette.count]
    }

    private func content(_ d: MeetingDetails) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            header(d)
            if player.loaded { playerBar }
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 420)
            Divider()
            switch tab {
            case .transcript: transcriptTab(d)
            case .summary: summaryTab(d)
            case .notes: notesTab
            }
        }
        .padding(20)
        .frame(maxWidth: 880, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func header(_ d: MeetingDetails) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if editingTitle {
                HStack {
                    TextField("Title", text: $titleDraft).textFieldStyle(.roundedBorder).font(.title2)
                        .onSubmit { commitTitle() }
                    Button("Save") { commitTitle() }.disabled(titleDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Cancel") { editingTitle = false }
                }
            } else {
                HStack(spacing: 8) {
                    Text(d.title).font(.largeTitle.bold())
                    Button { titleDraft = d.title; editingTitle = true } label: { Image(systemName: "pencil") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Text(prettyDate(d.createdAt)).font(.subheadline).foregroundStyle(.secondary)
                if let tn = d.templateName, !tn.isEmpty {
                    Label(tn, systemImage: "rectangle.stack").font(.caption)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    private var playerBar: some View {
        HStack(spacing: 12) {
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.title)
            }.buttonStyle(.plain)
            Text(formatTimestamp(player.currentTime)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }), in: 0...max(1, player.duration))
            Text(formatTimestamp(player.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.card(10)
    }

    // MARK: - 转写 tab

    @ViewBuilder
    private func transcriptTab(_ d: MeetingDetails) -> some View {
        if d.transcripts.isEmpty {
            ContentUnavailableView("No transcript", systemImage: "text.bubble")
        } else {
            HStack {
                Text("\(d.transcripts.count) segments").font(.caption).foregroundStyle(.secondary)
                Spacer()
                let hasLabels = d.transcripts.contains { $0.speakerLabel != nil }
                if let labels = distinctSpeakerLabels, !labels.isEmpty {
                    Menu {
                        ForEach(labels, id: \.self) { label in
                            Button("Rename \(label)…") { renameTarget = label; renameDraft = label }
                        }
                    } label: { Label("Rename Speaker", systemImage: "person.crop.circle") }
                        .controlSize(.small)
                }
                Button {
                    Task { await model.identifySpeakers(meetingID: meetingID); await load() }
                } label: {
                    if model.identifyingSpeakers { Label("Identifying…", systemImage: "person.2.wave.2") }
                    else { Label(hasLabels ? "Re-identify Speakers" : "Identify Speakers", systemImage: "person.2.wave.2") }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(folderPath == nil || model.identifyingSpeakers)
                .help(folderPath == nil ? "No audio file to analyze" : "Detect who spoke (first run downloads a model, needs internet)")
                Button {
                    Task { await model.retranscribe(meetingID: meetingID, language: model.languagePreference) }
                } label: {
                    if model.retranscribing { Label("Re-transcribing…", systemImage: "arrow.triangle.2.circlepath") }
                    else { Label("Re-transcribe", systemImage: "arrow.triangle.2.circlepath") }
                }
                .controlSize(.small)
                .disabled(folderPath == nil || model.retranscribing)
                .help(folderPath == nil ? "Imported meeting has no audio file; can't re-transcribe" : "Re-transcribe with the options below")
                Button { copyTranscript(d) } label: { Label("Copy Transcript", systemImage: "doc.on.doc") }
                    .controlSize(.small)
            }
            // List（虚拟化，只布局可见行）——转写很长时也不会因整列表重排卡死主线程。
            List {
                transcriptOptions
                    .listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                ForEach(d.transcripts, id: \.id) { t in
                    Button { if player.loaded { player.seek(to: t.audioStartTime ?? 0) } } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Text(formatTimestamp(t.audioStartTime ?? 0))
                                .font(.caption.monospacedDigit()).foregroundStyle(player.loaded ? Color.accentColor : .secondary)
                                .frame(width: 64, alignment: .leading)
                            if let label = t.speakerLabel {
                                Text(label).font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(speakerColor(label).opacity(0.18), in: Capsule())
                                    .foregroundStyle(speakerColor(label))
                            }
                            Text(t.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    /// 转写选项（重转用）：模型 / 分词器(VAD) / 多选语言（与 New Recording 卡片同组件）。整行可点展开。
    private var transcriptOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { showTranscriptOptions.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(showTranscriptOptions ? 90 : 0))
                    Text("Transcript options").font(.subheadline)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showTranscriptOptions {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Model").font(.caption).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                        Picker("", selection: Binding(get: { model.transcriptProvider }, set: { setReModel($0) })) {
                            Text("Whisper").tag("localWhisper")
                            Text("Qwen3-ASR").tag("qwen3-asr")
                            Text("Parakeet").tag("parakeet")
                        }.labelsHidden().fixedSize()
                        Spacer()
                    }
                    HStack {
                        Text("Segmenter").font(.caption).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                        Picker("", selection: Binding(get: { reVad }, set: { setReVad($0) })) {
                            Text("Energy (RMS)").tag("rms")
                            Text("Silero").tag("silero")
                        }.labelsHidden().fixedSize()
                        Spacer()
                    }
                    HStack(alignment: .top) {
                        Text("Language").font(.caption).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                        LanguageMultiSelect()
                    }
                }
                .padding(.vertical, 8).padding(.horizontal, 10)
                .background(.background.secondary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.bottom, 4)
    }

    // MARK: - 摘要 tab

    @ViewBuilder
    private func summaryTab(_ d: MeetingDetails) -> some View {
        HStack {
            if generating {
                Button(role: .destructive) { Task { await model.summary.cancel(meetingID: meetingID); generating = false } }
                    label: { Label("Stop", systemImage: "stop.circle") }
                ProgressView().controlSize(.small)
                Text("Generating…").font(.caption).foregroundStyle(.secondary)
            } else {
                Button { Task { await generate() } } label: {
                    Label(summary == nil ? "Generate Summary" : "Regenerate", systemImage: "sparkles")
                }.disabled(d.transcripts.isEmpty)
                if summary != nil, !editingSummary {
                    Button { copySummary() } label: { Label("Copy", systemImage: "doc.on.doc") }
                    Button { showExporter = true } label: { Label("Export .md", systemImage: "square.and.arrow.up") }
                    Button { summaryDraft = summary; editingSummary = true } label: { Label("Edit", systemImage: "pencil") }
                }
                if editingSummary {
                    Button { saveSummaryEdits() } label: { Label("Save", systemImage: "checkmark") }.buttonStyle(.borderedProminent)
                    Button("Cancel") { editingSummary = false; summaryDraft = nil }
                }
            }
            Spacer()
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                summaryOptions
                if editingSummary, summaryDraft != nil {
                    SummaryEditorView(summary: Binding(get: { summaryDraft ?? summary! }, set: { summaryDraft = $0 }))
                } else if let s = summary { SummaryContentView(summary: s) }
                else if let e = summaryError { InlineBanner(kind: .error, text: e) }
                else if !generating { InlineBanner(kind: .info, text: "No summary yet.") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 摘要选项（输出语言/简单描述/参会人）—— 放进 ScrollView 内，避免展开时把页面顶上去。
    /// 自定义折叠头：整行可点展开（非仅小箭头）。
    private var summaryOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { showSummaryOptions.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(showSummaryOptions ? 90 : 0))
                    Text("Summary options").font(.subheadline)
                    Spacer()
                }
                .contentShape(Rectangle())   // 整行可点
            }
            .buttonStyle(.plain)

            if showSummaryOptions {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("AI model").font(.caption).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                        Picker("", selection: $sumGenProvider) {
                            ForEach(summaryProviders.filter { !ConfigStore.snapshot.summary.disabledProviders.contains($0) }, id: \.self) { Text(sumProviderLabel($0)).tag($0) }
                        }.labelsHidden().fixedSize()
                        Picker("", selection: $sumGenModel) {
                            if sumGenModels.isEmpty { Text(sumGenModel.isEmpty ? "Default" : sumGenModel).tag(sumGenModel) }
                            else { ForEach(sumGenModels) { Text($0.displayName ?? $0.id).tag($0.id) } }
                        }.labelsHidden().fixedSize()
                        Spacer()
                    }
                    .task(id: sumGenProvider) { await loadSumModels() }
                    HStack {
                    Text("Output language").font(.caption).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                    Picker("", selection: $sumLang) {
                        Text("As spoken").tag("")
                        ForEach(Languages.long.filter { $0.code != "auto" && $0.code != "auto-translate" }) { Text($0.name).tag($0.code) }
                    }.labelsHidden().fixedSize()
                    Spacer()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Brief description (optional · improves accuracy)").font(.caption).foregroundStyle(.secondary)
                    TextField("e.g. weekly product sync about the new launch", text: $sumDesc, axis: .vertical)
                        .lineLimit(1...3).textFieldStyle(.roundedBorder)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Participants (optional)").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("Add a name, then press Enter", text: $participantInput)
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
                .padding(.vertical, 6)
            }
        }
        .font(.subheadline)
    }

    /// Re-transcribe：切换转录模型（落库，resolveEngine 下次读取）。
    private func setReModel(_ provider: String) {
        model.setTranscriptProvider(provider)
        let m: String
        switch provider {
        case "qwen3-asr": m = AppConstants.defaultQwenModel
        case "parakeet": m = AppConstants.defaultParakeetModel
        default: m = AppConstants.defaultWhisperModel
        }
        Task { try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptConfig(provider: provider, model: m) }
    }

    /// Re-transcribe：切换分词器(VAD)（落 config，VAD init 读取）。
    private func setReVad(_ v: String) {
        reVad = v
        ConfigStore.shared.update { $0.transcription.vadMode = v }
    }

    private func addParticipant() {
        let n = participantInput.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !sumParticipants.contains(n) else { participantInput = ""; return }
        sumParticipants.append(n); participantInput = ""
    }

    /// 把三字段拼成 prompt context（空字段跳过）。
    private func summaryContext() -> String {
        var lines: [String] = []
        if !sumLang.isEmpty {
            lines.append("Write the summary primarily in \(Languages.name(for: sumLang)). Keep technical terms, product names and proper nouns in their original language when a translation would be inaccurate.")
        }
        let desc = sumDesc.trimmingCharacters(in: .whitespacesAndNewlines)
        if !desc.isEmpty { lines.append("Meeting context: \(desc)") }
        if !sumParticipants.isEmpty { lines.append("Participants: \(sumParticipants.joined(separator: ", ")).") }
        return lines.joined(separator: "\n")
    }

    private func saveSummaryEdits() {
        guard let draft = summaryDraft else { return }
        editingSummary = false
        summary = draft
        Task {
            _ = try? await SummaryRepository(dbPool: model.dbPool).updateMeetingSummary(meetingID: meetingID, summary: draft)
            summaryDraft = nil
        }
    }

    // MARK: - 笔记 tab

    private var notesTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Markdown notes").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Save") { saveNotes() }.buttonStyle(.borderedProminent).controlSize(.small)
                if notesSaved { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            TextEditor(text: $notesDraft)
                .font(.body.monospaced())
                .frame(minHeight: 300)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
                .onChange(of: notesDraft) { _, _ in notesSaved = false }
        }
    }

    // MARK: - 数据

    private func load() async {
        // 切换会议先清空上一条的展示状态（无摘要/无笔记的会议会残留上一条内容）
        summary = nil; summaryError = nil; editingSummary = false; summaryDraft = nil
        notesDraft = ""; notesSaved = false
        details = try? await MeetingRepository(dbPool: model.dbPool).getMeeting(id: meetingID)
        folderPath = (try? await MeetingRepository(dbPool: model.dbPool).getMeetingMetadata(id: meetingID))??.folderPath
        if let p = folderPath { player.load(URL(fileURLWithPath: p).appendingPathComponent("audio.caf")) }
        else { player.reset() }   // 无音频会议(导入/缺folder)：清空播放器，别显示上一条的残留
        let cfg = try? await SettingsRepository(dbPool: model.dbPool).getModelConfig()   // 摘要 provider/model 默认值
        sumGenProvider = cfg?.provider ?? "claude"
        sumGenModel = cfg?.model ?? ""
        let enabled = summaryProviders.filter { !ConfigStore.snapshot.summary.disabledProviders.contains($0) }
        if !enabled.isEmpty, !enabled.contains(sumGenProvider) { sumGenProvider = enabled.first! }   // 默认 provider 被禁用→回落
        await loadSummary()
        await loadNotes()
    }

    /// 加载所选 summary provider 的可选模型；当前 model 不在列表里则取首个。
    private func loadSumModels() async {
        guard !sumGenProvider.isEmpty, let kind = ProviderKind.from(sumGenProvider),
              let p = ProviderRegistry().provider(for: kind) else { sumGenModels = []; return }
        let disabled = ConfigStore.snapshot.summary.disabledModels
        let models = ((try? await p.listModels()) ?? []).filter { !disabled.contains("\(sumGenProvider)|\($0.id)") }
        sumGenModels = models
        // 当前 model 不属于这个 provider（换了 provider 或列表拉不到）→ 取首个，没有则清空显示 Default
        if !models.contains(where: { $0.id == sumGenModel }) { sumGenModel = models.first?.id ?? "" }
    }

    /// 观察本会议相关表的写入 → 自动重载（re-identify / 重命名说话人 / 生成摘要 / 重转录都实时反映）。
    private func startObserving() {
        observation?.cancel()
        let mid = meetingID
        let obs = ValueObservation.tracking { db -> Int in   // 返回值无所谓，GRDB 默认按区域变化通知（不去重）
            let a = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transcripts WHERE meeting_id = :m", arguments: ["m": mid]) ?? 0
            let b = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM summary_processes WHERE meeting_id = :m", arguments: ["m": mid]) ?? 0
            let c = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM meetings WHERE id = :m", arguments: ["m": mid]) ?? 0
            return a + b + c
        }
        observation = obs.start(in: model.dbPool, scheduling: .async(onQueue: .main),
            onError: { _ in },
            onChange: { _ in Task { @MainActor in await observedRefresh() } })
    }

    /// 观察触发的轻量刷新：重载转写+标题+摘要；不动用户正在编辑的摘要/笔记。
    private func observedRefresh() async {
        details = try? await MeetingRepository(dbPool: model.dbPool).getMeeting(id: meetingID)
        if !editingSummary { await loadSummary() }
    }

    private func loadNotes() async {
        if let note = try? await MeetingNoteRepository(dbPool: model.dbPool).getNote(meetingID: meetingID) {
            notesDraft = note.notesMarkdown ?? ""
        }
        notesLoaded = true
    }

    private func saveNotes() {
        let md = notesDraft
        Task {
            try? await MeetingNoteRepository(dbPool: model.dbPool).saveNote(meetingID: meetingID, markdown: md, json: nil)
            notesSaved = true
        }
    }

    private func commitTitle() {
        let t = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        editingTitle = false
        Task {
            await model.renameMeeting(meetingID, to: t)
            details = try? await MeetingRepository(dbPool: model.dbPool).getMeeting(id: meetingID)
        }
    }

    private func copyTranscript(_ d: MeetingDetails) {
        let text = d.transcripts.map { "[\(formatTimestamp($0.audioStartTime ?? 0))] \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }

    private func copySummary() {
        guard let s = summary else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(summaryMarkdown(s), forType: .string)
    }

    private func loadSummary() async {
        guard let proc = try? await SummaryRepository(dbPool: model.dbPool).getSummaryData(meetingID: meetingID) else { return }
        if proc.status.lowercased() == "failed" { summaryError = proc.error }
        if let result = proc.result, let data = result.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(SummaryResponse.self, from: data) {
            summary = decoded
        }
    }

    private func generate() async {
        guard let d = details, !d.transcripts.isEmpty else { return }
        generating = true
        summaryError = nil
        tab = .summary
        let text = d.transcripts.map(\.text).joined(separator: "\n")
        await model.generateSummary(meetingID: meetingID, transcriptText: text, context: summaryContext(),
                                    provider: sumGenProvider, model: sumGenModel)
        for _ in 0..<180 {
            if !generating { break }   // Stop 被按
            try? await Task.sleep(for: .seconds(1))
            if let proc = try? await SummaryRepository(dbPool: model.dbPool).getSummaryData(meetingID: meetingID) {
                let s = proc.status.lowercased()
                if s == "completed" || s == "failed" || s == "cancelled" {
                    await loadSummary()
                    break
                }
            }
        }
        generating = false
    }

    private func prettyDate(_ iso: String) -> String {
        String(iso.prefix(19)).replacingOccurrences(of: "T", with: "  ")
    }
}

/// 简单 Markdown 文本文档（.fileExporter 用）。
struct MarkdownDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = String(data: configuration.file.regularFileContents ?? Data(), encoding: .utf8) ?? ""
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// 摘要分节排序（SummaryContentView + Markdown 导出共用）。
func orderedSummarySections(_ summary: SummaryResponse) -> [SummarySection] {
    // 从简：只渲染模板驱动的 MeetingNotes.sections（无 People/Date 等固定分区、无重复）
    let secs = summary.MeetingNotes.sections.filter { !$0.blocks.isEmpty }
    if !secs.isEmpty { return secs }
    // 兜底：模型没按模板填 sections 时，回退到 SessionSummary
    let s = summary.SessionSummary
    return s.blocks.isEmpty ? [] : [SummarySection(title: s.title.isEmpty ? "Summary" : s.title, blocks: s.blocks)]
}

/// SummaryResponse → Markdown（§20.5 规则：分区→##、heading1→###、heading2→####、bullet→-、text→段落）。
func summaryMarkdown(_ summary: SummaryResponse) -> String {
    var lines: [String] = []
    for sec in orderedSummarySections(summary) where !sec.blocks.isEmpty {
        lines.append("## \(sec.title)")
        for b in sec.blocks {
            switch b.type {
            case .heading1: lines.append("### \(b.content)")
            case .heading2: lines.append("#### \(b.content)")
            case .bullet: lines.append("- \(b.content)")
            case .text: lines.append(b.content)
            }
        }
        lines.append("")
    }
    return lines.joined(separator: "\n")
}

/// 结构化摘要渲染（SummaryResponse → 分节 + blocks）。
struct SummaryContentView: View {
    let summary: SummaryResponse

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("AI Summary", systemImage: "sparkles").font(.title3.bold()).foregroundStyle(Color.accentColor)
            ForEach(orderedSummarySections(summary), id: \.title) { sec in
                if !sec.blocks.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(sec.title).font(.headline)
                        ForEach(Array(sec.blocks.enumerated()), id: \.offset) { _, b in blockView(b) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(16)
    }

    @ViewBuilder
    private func blockView(_ b: Block) -> some View {
        switch b.type {
        case .heading1: Text(b.content).font(.title3.bold())
        case .heading2: Text(b.content).font(.headline)
        case .bullet:
            HStack(alignment: .top, spacing: 6) {
                Text("•").foregroundStyle(.secondary)
                Text(b.content).foregroundStyle(b.color == "gray" ? .secondary : .primary)
            }
        case .text:
            Text(b.content).foregroundStyle(b.color == "gray" ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
