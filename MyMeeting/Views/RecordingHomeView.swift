import SwiftUI

/// 录音主页：控制 + 实时转写。打通录音→转写→落库闭环。
struct RecordingHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var meetingName = ""

    var body: some View {
        let rs = model.recordingState
        VStack(spacing: 0) {
            controlBar(rs)
            Divider()
            transcriptArea(rs)
        }
        .frame(minWidth: 500, minHeight: 400)
        .navigationTitle("New Recording")
    }

    @ViewBuilder
    private func controlBar(_ rs: RecordingStateModel) -> some View {
        HStack(spacing: 12) {
            switch rs.phase {
            case .idle:
                TextField("Meeting name (optional)", text: $meetingName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                Button {
                    let name = meetingName.isEmpty ? nil : meetingName
                    Task { try? await model.recordingManager.start(mic: nil, system: nil, meetingName: name) }
                } label: {
                    Label("Start Recording", systemImage: "record.circle").foregroundStyle(.red)
                }
            case .recording, .paused:
                Image(systemName: rs.phase == .paused ? "pause.circle.fill" : "record.circle.fill")
                    .foregroundStyle(rs.phase == .paused ? .orange : .red)
                Text(formatTimestamp(rs.elapsed)).font(.title3.monospacedDigit())
                if let name = rs.meetingName { Text(name).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                if rs.phase == .recording {
                    Button("Pause") { Task { try? await model.recordingManager.pause() } }
                } else {
                    Button("Resume") { Task { try? await model.recordingManager.resume() } }
                }
                Button("Stop", role: .destructive) { stopRecording(rs) }
            }
            if rs.phase == .idle { Spacer() }
        }
        .padding()
        .overlay(alignment: .bottomLeading) {
            if let err = rs.lastErrorMessage {
                Text(err).font(.caption).foregroundStyle(.red).padding(.horizontal)
            }
        }
    }

    @ViewBuilder
    private func transcriptArea(_ rs: RecordingStateModel) -> some View {
        if rs.liveSegments.isEmpty {
            ContentUnavailableView("No transcript yet",
                                   systemImage: "waveform",
                                   description: Text(rs.phase == .idle ? "Start recording to see live transcription." : "Listening…"))
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(rs.liveSegments) { seg in
                            TranscriptRow(segment: seg)
                        }
                    }
                    .padding()
                }
                .onChange(of: rs.liveSegments.count) { _, _ in
                    if let last = rs.liveSegments.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
        }
    }

    private func stopRecording(_ rs: RecordingStateModel) {
        let segs = rs.liveSegments
        let name = rs.meetingName ?? "Meeting"
        let folder = rs.meetingFolderURL?.path
        Task {
            _ = try? await model.recordingManager.stop()
            if !segs.isEmpty {
                let repo = TranscriptRepository(dbPool: model.dbPool)
                if let meetingID = try? await repo.saveTranscript(meetingTitle: name, segments: segs, folderPath: folder) {
                    model.selectedMeetingID = meetingID
                }
            }
            rs.liveSegments = []
        }
    }
}

/// 单条 transcript 行（[mm:ss] 文本 + 置信度点）。
struct TranscriptRow: View {
    let segment: TranscriptSegment

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(formatTimestamp(segment.audioStartTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .leading)
            if let c = segment.confidence {
                Circle()
                    .fill(c >= 0.6 ? Color.green : (c >= 0.3 ? Color.yellow : Color.red))
                    .frame(width: 6, height: 6)
                    .padding(.top, 6)
            }
            Text(segment.text)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}
