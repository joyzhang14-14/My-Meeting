import SwiftUI

/// 应用入口 + Scene 组合（替代 main.rs + tauri::Builder）。照搬 2.2/2.3。
@main
struct MyMeetingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        // ① 主窗口
        WindowGroup(id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 700)
        }
        .defaultSize(width: 1100, height: 700)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { model.updater.checkForUpdates() }
                    .disabled(!model.updater.canCheckForUpdates)
            }
        }

        // ② 设置窗口（⌘,）。SwiftUI.Settings 消歧（与 GRDB Settings Record 同名）
        SwiftUI.Settings {
            SettingsView().environment(model)
        }

        // ③ 菜单栏控制（替代 tray）
        MenuBarExtra("Meetily", systemImage: "waveform") {
            MenuBarContent().environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}
