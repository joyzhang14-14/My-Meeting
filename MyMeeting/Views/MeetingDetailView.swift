import SwiftUI
import AppKit

/// 会议详情：转写 + AI 摘要（结构化块渲染）。
struct MeetingDetailView: View {
    @Environment(AppModel.self) private var model
    let meetingID: String
    @State private var details: MeetingDetails?
    @State private var summary: SummaryResponse?
    @State private var summaryError: String?
    @State private var generating = false
    @State private var pollTask: Task<Void, Never>?
    @State private var showDeleteConfirm = false
    @State private var folderPath: String?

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
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await generate() }
                } label: {
                    if generating { ProgressView().controlSize(.small) }
                    else { Label("Generate Summary", systemImage: "sparkles") }
                }
                .disabled(generating || (details?.transcripts.isEmpty ?? true))
            }
            ToolbarItem {
                Button {
                    if let p = folderPath { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
                } label: {
                    Label("Open Folder", systemImage: "folder")
                }
                .disabled(folderPath == nil)
                .help(folderPath == nil ? "无录音文件夹（导入会议）" : "打开录音文件夹")
            }
            ToolbarItem {
                Button(role: .destructive) { showDeleteConfirm = true } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .confirmationDialog("删除这场会议？此操作不可撤销。", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除", role: .destructive) { Task { await model.deleteMeeting(meetingID) } }
            Button("取消", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func content(_ d: MeetingDetails) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(d.title).font(.largeTitle.bold())
                    Text(prettyDate(d.createdAt)).font(.subheadline).foregroundStyle(.secondary)
                }

                // 摘要
                if generating {
                    HStack { ProgressView().controlSize(.small); Text("Generating summary…").foregroundStyle(.secondary) }.card()
                } else if let s = summary {
                    SummaryContentView(summary: s)
                } else if let e = summaryError {
                    InlineBanner(kind: .error, text: e)
                } else {
                    InlineBanner(kind: .info, text: "No summary yet. Click \"Generate Summary\".",
                                 action: ("Generate", { Task { await generate() } }))
                }

                // 转写
                Text("Transcript · \(d.transcripts.count)").font(.title3.bold())
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(d.transcripts, id: \.id) { t in
                        HStack(alignment: .top, spacing: 10) {
                            Text(formatTimestamp(t.audioStartTime ?? 0))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .leading)
                            Text(t.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                    }
                }.card()
            }
            .padding(20)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func load() async {
        details = try? await MeetingRepository(dbPool: model.dbPool).getMeeting(id: meetingID)
        folderPath = (try? await MeetingRepository(dbPool: model.dbPool).getMeetingMetadata(id: meetingID))??.folderPath
        await loadSummary()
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
        let text = d.transcripts.map(\.text).joined(separator: "\n")
        await model.generateSummary(meetingID: meetingID, transcriptText: text)
        // 轮询直到完成
        for _ in 0..<180 {
            try? await Task.sleep(for: .seconds(1))
            if let proc = try? await SummaryRepository(dbPool: model.dbPool).getSummaryData(meetingID: meetingID) {
                let s = proc.status.lowercased()
                if s == "completed" || s == "failed" || s == "cancelled" {
                    await loadSummary()
                    details = try? await MeetingRepository(dbPool: model.dbPool).getMeeting(id: meetingID)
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

/// 结构化摘要渲染（SummaryResponse → 分节 + blocks）。
struct SummaryContentView: View {
    let summary: SummaryResponse

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("AI Summary", systemImage: "sparkles").font(.title3.bold()).foregroundStyle(Color.accentColor)
            ForEach(orderedSections(), id: \.title) { sec in
                if !sec.blocks.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(sec.title).font(.headline)
                        ForEach(Array(sec.blocks.enumerated()), id: \.offset) { _, b in
                            blockView(b)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(16)
    }

    private func orderedSections() -> [SummarySection] {
        var out: [SummarySection] = [
            SummarySection(title: summary.SessionSummary.title.isEmpty ? "Session Summary" : summary.SessionSummary.title, blocks: summary.SessionSummary.blocks),
            SummarySection(title: "People", blocks: summary.People.blocks),
            SummarySection(title: summary.KeyItemsDecisions.title, blocks: summary.KeyItemsDecisions.blocks),
            SummarySection(title: summary.ImmediateActionItems.title, blocks: summary.ImmediateActionItems.blocks),
            SummarySection(title: summary.CriticalDeadlines.title, blocks: summary.CriticalDeadlines.blocks),
            SummarySection(title: summary.NextSteps.title, blocks: summary.NextSteps.blocks),
        ]
        // 追加 MeetingNotes.sections 中不与上面重名的
        let known = Set(out.map(\.title))
        for s in summary.MeetingNotes.sections where !known.contains(s.title) { out.append(s) }
        return out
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
