import SwiftUI
import UniformTypeIdentifiers

/// 录音主页：空闲时居中「录音卡片」；录音/有转写时顶部紧凑状态条 + 转写区铺满。
/// 全部原生静态布局 + 廉价材质，无持续动画（仅录音时 1 个 symbol 动效）。
struct RecordingHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var meetingName = ""
    @State private var showImporter = false
    @State private var pendingImport: PendingImport?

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
        .fileImporter(isPresented: $showImporter, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result { pendingImport = PendingImport(url: url) }
        }
        .sheet(item: $pendingImport) { p in ImportAudioDialog(pending: p) }
    }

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
                    DeviceSelectionView()
                    HStack(spacing: 8) {
                        Image(systemName: "globe").foregroundStyle(.secondary).frame(width: 18)
                        Picker("Language", selection: Binding(
                            get: {
                                let opts = Languages.supported(for: model.transcriptProvider)
                                return opts.contains { $0.code == model.languagePreference } ? model.languagePreference : "auto"
                            },
                            set: { model.setLanguage($0) })) {
                            ForEach(Languages.supported(for: model.transcriptProvider)) { Text($0.name).tag($0.code) }
                        }
                        .labelsHidden()
                        Color.clear.frame(width: 16, height: 1)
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
                Button("Stop", role: .destructive) { Task { await model.stopRecording() } }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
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
