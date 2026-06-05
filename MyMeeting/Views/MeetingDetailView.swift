import SwiftUI

/// 会议详情：转写 + 摘要（摘要在 §13-§15/§20 接入；此处先展示转写 + 摘要占位）。
struct MeetingDetailView: View {
    @Environment(AppModel.self) private var model
    let meetingID: String
    @State private var details: MeetingDetails?
    @State private var summaryJSON: String?

    var body: some View {
        Group {
            if let d = details {
                content(d)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: meetingID) { await load() }
        .navigationTitle(details?.title ?? "Meeting")
    }

    @ViewBuilder
    private func content(_ d: MeetingDetails) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(d.title).font(.largeTitle.bold())
                Text(String(d.createdAt.prefix(19)).replacingOccurrences(of: "T", with: " "))
                    .font(.subheadline).foregroundStyle(.secondary)

                if let s = summaryJSON, !s.isEmpty {
                    GroupBox("Summary") {
                        Text(s).font(.callout.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                GroupBox("Transcript (\(d.transcripts.count))") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(d.transcripts, id: \.id) { t in
                            HStack(alignment: .top, spacing: 8) {
                                Text(formatTimestamp(t.audioStartTime ?? 0))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    .frame(width: 70, alignment: .leading)
                                Text(t.text).textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
    }

    private func load() async {
        details = try? await MeetingRepository(dbPool: model.dbPool).getMeeting(id: meetingID)
        summaryJSON = try? await SummaryRepository(dbPool: model.dbPool).getSummaryData(meetingID: meetingID)?.result
    }
}
