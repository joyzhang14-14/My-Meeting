import SwiftUI
import UniformTypeIdentifiers

/// 侧边栏：会议列表（ValueObservation 自动刷新）+ 新建录音入口。
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var showImporter = false

    private var audioTypes: [UTType] {
        BatchTranscriptionConstants.audioExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selectedMeetingID) {
            Section("Meetings") {
                ForEach(model.meetings) { m in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.title).lineLimit(1)
                        Text(String(m.createdAt.prefix(16)).replacingOccurrences(of: "T", with: " "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(m.id)
                }
            }
        }
        .navigationTitle("Meetily")
        .frame(minWidth: 220)
        .toolbar {
            ToolbarItem {
                Button {
                    model.selectedMeetingID = nil
                } label: {
                    Label("New Recording", systemImage: "mic.circle")
                }
            }
            ToolbarItem {
                Button {
                    showImporter = true
                } label: {
                    if model.importing { ProgressView().controlSize(.small) }
                    else { Label("Import Audio", systemImage: "square.and.arrow.down") }
                }
                .disabled(model.importing)
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result {
                Task { await model.importAudio(url: url) }
            }
        }
    }
}
