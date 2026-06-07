import SwiftUI
import UniformTypeIdentifiers

/// 录音主页：空闲时居中「录音卡片」；录音/有转写时顶部紧凑状态条 + 转写区铺满。
/// 全部原生静态布局 + 廉价材质，无持续动画（仅录音时 1 个 symbol 动效）。
struct RecordingHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var meetingName = ""
    @State private var showImporter = false
    @State private var pendingImport: PendingImport?
    @State private var enrolled: [SpeakerProfile] = []
    @State private var vocabTerms: [String] = []
    @State private var vocabInput = ""

    private var audioTypes: [UTType] {
        BatchTranscriptionConstants.audioExtensions.compactMap { UTType(filenameExtension: $0) } + [.audio]
    }

    var body: some View {
        let rs = model.recordingState
        Group {
            if rs.phase == .idle && rs.liveSegments.isEmpty {
                idleHero
            } else {
                VStack(spacing: 0) {
                    statusHeader(rs)
                    Divider()
                    transcriptArea(rs)
                }
            }
        }
        .navigationTitle("New Recording")
        .task {
            enrolled = await model.enrolledSpeakers()
            vocabTerms = Self.parseVocab(ConfigStore.snapshot.transcription.customVocabulary)
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result { pendingImport = PendingImport(url: url) }
        }
        .sheet(item: $pendingImport) { p in ImportAudioDialog(pending: p) }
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
        vocabTerms.append(term); vocabInput = ""; persistVocab()
    }
    private func removeVocab(_ term: String) {
        vocabTerms.removeAll { $0 == term }; persistVocab()
    }
    private func persistVocab() {
        let joined = vocabTerms.joined(separator: ", ")
        ConfigStore.shared.update { $0.transcription.customVocabulary = joined }
    }

    // MARK: - 语言多选（空=Auto Detect；多选=锁定在这些语言内，不冒第三种）

    private var languageSelector: some View { LanguageMultiSelect() }

    // MARK: - 空闲：居中录音卡片

    private var idleHero: some View {
        VStack {
            Spacer(minLength: 0)
            VStack(spacing: 20) {
                VStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(Theme.accent.gradient)
                        .symbolRenderingMode(.hierarchical)
                    Text("New Recording").font(.title2.bold())
                    Text("Capture mic + system audio, transcribed live on-device.")
                        .font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 12) {
                    TextField("Meeting name (optional)", text: $meetingName)
                        .textFieldStyle(.roundedBorder)
                    RecordingTemplateBar()
                    DeviceSelectionView()
                    TranscriptEngineSection()
                    languageSelector
                    if !enrolled.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Expected attendees (optional · trained voices)").font(.caption).foregroundStyle(.secondary)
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
                                        .font(.caption)
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background((on ? Color.accentColor : Color.secondary).opacity(0.15), in: Capsule())
                                        .foregroundStyle(on ? Color.accentColor : .secondary)
                                        .contentShape(Capsule())   // 整个 chip 可点，不只文字
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    // 自定义词汇（chip 输入）：让转写偏向这些人名/术语
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Custom vocabulary (optional)").font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("Add a term, then press Enter", text: $vocabInput)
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
                    }
                }

                if !model.transcriptionModelReady { modelGate }
                PermissionWarningBar()

                Button {
                    let name = meetingName.isEmpty ? nil : meetingName
                    Task { await model.startRecording(meetingName: name) }
                } label: {
                    Group {
                        if model.startingRecording {
                            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Preparing model…") }
                        } else {
                            Label("Start Recording", systemImage: "record.circle.fill").font(.body.weight(.semibold))
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                .disabled(model.startingRecording)

                if BetaFeatures.importAndRetranscribe {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import Audio", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered).controlSize(.large)
                    .disabled(model.importing)
                }
            }
            .padding(28)
            .frame(maxWidth: 440)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.separator.opacity(0.6)))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - 录音/有转写：顶部状态条

    @ViewBuilder
    private func statusHeader(_ rs: RecordingStateModel) -> some View {
        HStack(spacing: 14) {
            if rs.phase == .idle {
                // 刚停止、仍显示转写：提供再次开始
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
                Text("Recording finished").font(.headline)
                Spacer()
                Button {
                    Task { await model.startRecording(meetingName: nil) }
                } label: { Label("New Recording", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
            } else {
                ZStack {
                    Circle().fill((rs.phase == .paused ? Color.orange : Color.red).opacity(0.15))
                        .frame(width: 40, height: 40)
                    Image(systemName: rs.phase == .paused ? "pause.fill" : "waveform")
                        .foregroundStyle(rs.phase == .paused ? .orange : .red)
                        .symbolEffect(.variableColor.iterative, isActive: rs.phase == .recording)
                }
                VStack(alignment: .leading, spacing: 1) {
                    ElapsedClock(rs: rs)
                    Text(rs.meetingName ?? "Recording…").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(rs.phase == .paused ? "Resume" : "Pause") { Task { await model.pauseResume() } }
                    .buttonStyle(.bordered).controlSize(.large)
                    .disabled(model.stoppingRecording)
                Button(role: .destructive) { Task { await model.stopRecording() } } label: {
                    if model.stoppingRecording { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Stopping…") } }
                    else { Text("Stop") }
                }
                .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                .disabled(model.stoppingRecording)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - 模型未就绪提示

    @ViewBuilder
    private var modelGate: some View {
        if let p = model.modelDownloadProgress {
            VStack(alignment: .leading, spacing: 6) {
                Text("Downloading transcription model…").font(.callout)
                ProgressView(value: p)
            }
            .padding(12)
            .background(.background.tertiary, in: RoundedRectangle(cornerRadius: 10))
        } else {
            InlineBanner(kind: .info,
                         text: "No transcription model yet.",
                         action: ("Download", { Task { await model.downloadTranscriptionModel() } }))
        }
    }

    // MARK: - 转写区

    @ViewBuilder
    private func transcriptArea(_ rs: RecordingStateModel) -> some View {
        if rs.liveSegments.isEmpty {
            ContentUnavailableView {
                Label("Listening…", systemImage: "waveform")
            } description: {
                Text("Live transcription will appear here.")
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(rs.liveSegments) { seg in TranscriptRow(segment: seg) }
                    }
                    .padding(20)
                    .frame(maxWidth: 860, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: rs.liveSegments.count) { _, _ in
                    if let last = rs.liveSegments.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
        }
    }
}

/// 独立时钟：TimelineView 自驱（不依赖会被推理饿死的 Task；只重算自身，不带动整页 body）。
/// CoreML/ANE 引擎下 GPU 空闲 → 流畅跳秒；MLX(Qwen) 推理占满 GPU 时仍会与合成争用（系统级限制）。
private struct ElapsedClock: View {
    let rs: RecordingStateModel
    var body: some View {
        if rs.phase == .recording {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                clock(ProcessInfo.processInfo.systemUptime - rs.recordStartUptime - rs.pausedAccum)
            }
        } else {
            clock(rs.pauseStartUptime - rs.recordStartUptime - rs.pausedAccum)  // 暂停定格
        }
    }
    private func clock(_ t: TimeInterval) -> some View {
        Text(formatTimestamp(max(0, t))).font(.title2.monospacedDigit().weight(.semibold))
    }
}

/// 单条 transcript 行。
struct TranscriptRow: View {
    let segment: TranscriptSegment

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(formatTimestamp(segment.audioStartTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)
                .padding(.top, 2)
            if let c = segment.confidence {
                ConfidenceIndicator(confidence: Double(c)).padding(.top, 6)
            }
            Text(segment.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6).padding(.horizontal, 12)
        .background(.background.secondary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// 多选语言（chip 平铺 + ＋菜单；首个=主语言⭐）。New Recording 卡片与 Re-transcribe 共用。
/// 空=Auto Detect；多选=锁定在这些语言内不冒第三种（WhisperEngine 读 config.languages）。
struct LanguageMultiSelect: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let concrete = Languages.supported(for: model.transcriptProvider).filter { $0.code != "auto" && $0.code != "auto-translate" }
        let sel = model.selectedLanguages
        HStack(spacing: 8) {
            Image(systemName: "globe").foregroundStyle(.secondary).frame(width: 18)
            if sel.isEmpty {
                Text("Auto Detect").font(.caption).foregroundStyle(.secondary)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(Array(sel.enumerated()), id: \.element) { idx, code in
                        HStack(spacing: 4) {
                            if idx == 0, sel.count > 1 { Image(systemName: "star.fill").font(.system(size: 8)) }  // 主语言
                            Text(Languages.name(for: code)).font(.caption)
                            Button { model.setLanguages(sel.filter { $0 != code }) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).font(.caption2)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                    }
                }
            }
            Spacer(minLength: 4)
            Menu {
                Button { model.setLanguages([]) } label: {
                    Label("Auto Detect", systemImage: sel.isEmpty ? "checkmark" : "")
                }
                if !concrete.isEmpty {
                    Divider()
                    ForEach(concrete) { lang in
                        Button {
                            if sel.contains(lang.code) { model.setLanguages(sel.filter { $0 != lang.code }) }
                            else { model.setLanguages(sel + [lang.code]) }   // 追加保序，首个=主语言
                        } label: {
                            Label(lang.name, systemImage: sel.contains(lang.code) ? "checkmark" : "")
                        }
                    }
                }
            } label: { Image(systemName: "plus.circle").foregroundStyle(.secondary) }
            .menuStyle(.borderlessButton).fixedSize()
        }
    }
}
