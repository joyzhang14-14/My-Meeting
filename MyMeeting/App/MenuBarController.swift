import SwiftUI

/// 菜单栏内容（替代 tray.rs）。照搬 2.5。
/// 录音控制项（start/pause/resume/stop + canRecord 判定）随 §7 RecordingStateModel 接入。
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("Meetily").font(.headline)
        Divider()
        // 录音控制占位（§7 接入后替换为 RecordingState 状态机驱动的项）
        Button("Start Recording") { }.disabled(true)
        Divider()
        Button("Open Main Window") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }
        SettingsLink { Text("Settings") }
        Button("Check for Updates") { model.updater.checkForUpdates() }
            .disabled(!model.updater.canCheckForUpdates)
        Divider()
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }
}
