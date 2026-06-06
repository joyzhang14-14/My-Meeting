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
        .overlay(alignment: .bottom) { progressOverlay }
        .sheet(isPresented: Binding(get: { model.showRecovery }, set: { model.showRecovery = $0 })) {
            TranscriptRecoveryView()
        }
        .task { await model.bootstrap() }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    /// 全局进度浮层（IMP-02 导入 / 重转录 / 模型下载）。
    @ViewBuilder
    private var progressOverlay: some View {
        let p = model.importProgress ?? model.modelDownloadProgress
        if model.importing || model.retranscribing || model.modelDownloadProgress != nil {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.statusMessage ?? "Processing…").font(.callout)
                    if let p { ProgressView(value: p).frame(width: 220) }
                }
                if model.importing {
                    Button("Cancel") { Task { await model.importService.cancel() } }.controlSize(.small)
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 8)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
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
