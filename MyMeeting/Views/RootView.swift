import SwiftUI

/// 根视图：NavigationSplitView（侧边栏 + 详情）。
struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
        } detail: {
            if let id = model.selectedMeetingID {
                MeetingDetailView(meetingID: id)
            } else {
                RecordingHomeView()
            }
        }
        .task { await model.bootstrap() }
    }
}
