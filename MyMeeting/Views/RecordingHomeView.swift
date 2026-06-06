import SwiftUI

/// 录音主页：控制 + 实时转写。打通录音→转写→落库闭环。
struct RecordingHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var meetingName = ""

    var body: some View {
        let rs = model.recordingState
        VStack(spacing: 0) {
            controlBar(rs)
            if rs.phase == .idle {
                DeviceSelectionView().padding(.horizontal, 16).padding(.bottom, 8)
            }
            Divider()
            if let status = model.statusMessage {
                InlineBanner(kind: .info, text: status).padding([.horizontal, .top])
            }
            if rs.phase == .idle {
                PermissionWarningBar().padding([.horizontal, .top])
            }
            if !model.transcriptionModelReady && rs.phase == .idle {
                modelGate.padding([.horizontal, .top])
            }
            transcriptArea(rs)
        }
        .navigationTitle("New Recording")
        .toolbar { ToolbarItem(placement: .principal) { Text("New Recording").font(.headline) } }
    }

    // MARK: - 控制条

    @ViewBuilder
    private func controlBar(_ rs: RecordingStateModel) -> some View {
        HStack(spacing: 14) {
            switch rs.phase {
            case .idle:
                TextField("Meeting name (optional)", text: $meetingName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
                Button {
                    let name = meetingName.isEmpty ? nil : meetingName
                    Task { await model.startRecording(meetingName: name) }
                } label: {
                    Label("Start Recording", systemImage: "record.circle")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                Spacer()
            case .recording, .paused:
                ZStack {
                    Circle().fill(rs.phase == .paused ? Color.orange.opacity(0.2) : Color.red.opacity(0.2))
                        .frame(width: 36, height: 36)
                    Image(systemName: rs.phase == .paused ? "pause.fill" : "waveform")
                        .foregroundStyle(rs.phase == .paused ? .orange : .red)
                        .symbolEffect(.variableColor.iterative, isActive: rs.phase == .recording)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(formatTimestamp(rs.elapsed)).font(.title2.monospacedDigit().weight(.semibold))
                    if let name = rs.meetingName { Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                Button(rs.phase == .paused ? "Resume" : "Pause") { Task { await model.pauseResume() } }
                    .buttonStyle(.bordered)
                Button("Stop", role: .destructive) { Task { await model.stopRecording() } }
                    .buttonStyle(.borderedProminent).tint(.red)
            }
        }
        .padding(16)
    }

    // MARK: - 模型未就绪提示

    @ViewBuilder
    private var modelGate: some View {
        if let p = model.modelDownloadProgress {
            VStack(alignment: .leading, spacing: 6) {
                Text("Downloading transcription model…").font(.callout)
                ProgressView(value: p)
            }
            .card()
        } else {
            InlineBanner(kind: .info,
                         text: "No transcription model downloaded yet.",
                         action: ("Download", { Task { await model.downloadTranscriptionModel() } }))
        }
    }

    // MARK: - 转写区

    @ViewBuilder
    private func transcriptArea(_ rs: RecordingStateModel) -> some View {
        if rs.liveSegments.isEmpty {
            ContentUnavailableView {
                Label("No transcript yet", systemImage: "waveform")
            } description: {
                Text(rs.phase == .idle ? "Start recording to see live transcription." : "Listening…")
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(rs.liveSegments) { seg in TranscriptRow(segment: seg) }
                    }
                    .padding(16)
                }
                .onChange(of: rs.liveSegments.count) { _, _ in
                    if let last = rs.liveSegments.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
        }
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
                .frame(width: 64, alignment: .leading)
            if let c = segment.confidence {
                Circle()
                    .fill(c >= 0.6 ? Color.green : (c >= 0.3 ? Color.yellow : Color.red))
                    .frame(width: 6, height: 6).padding(.top, 6)
            }
            Text(segment.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}
