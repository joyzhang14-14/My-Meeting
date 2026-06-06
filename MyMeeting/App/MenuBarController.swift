import SwiftUI

/// 菜单栏：仅快速录音控制 + 打开主窗口（设置等都在主窗口内）。
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let rs = model.recordingState
        Text("My Meeting").font(.headline)
        Divider()
        switch rs.phase {
        case .idle:
            Button("Start Recording") {
                NSApplication.shared.activate(ignoringOtherApps: true)
                openWindow(id: "main")
                Task { await model.startRecording(meetingName: nil) }
            }
        case .recording:
            Button("⏸ Pause Recording") { Task { await model.pauseResume() } }
            Button("⏹ Stop Recording") { Task { await model.stopRecording() } }
        case .paused:
            Button("▶ Resume Recording") { Task { await model.pauseResume() } }
            Button("⏹ Stop Recording") { Task { await model.stopRecording() } }
        }
        Divider()
        Button("Open Main Window") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }
        Button("Settings") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main")
            model.openSettings()
        }
        Divider()
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }
}
