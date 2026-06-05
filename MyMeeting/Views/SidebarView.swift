import SwiftUI

/// 侧边栏：会议列表（ValueObservation 自动刷新）+ 新建录音入口。
struct SidebarView: View {
    @Environment(AppModel.self) private var model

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
        }
    }
}
