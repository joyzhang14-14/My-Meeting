import SwiftUI

/// 根视图：NavigationSplitView（侧边栏 + 详情）。所有设置/转译/会议均在主窗口内。
struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.showOnboarding {
                OnboardingView()
            } else {
                mainSplit
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .task { await model.bootstrap() }
        .alert("出错了", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })) {
            Button("好") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var mainSplit: some View {
        NavigationSplitView {
            SidebarView()
        } detail: {
            Group {
                if model.showSettings {
                    SettingsPage()
                } else if let id = model.selectedMeetingID {
                    MeetingDetailView(meetingID: id)
                } else {
                    RecordingHomeView()
                }
            }
        }
    }
}
