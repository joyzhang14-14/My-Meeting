import SwiftUI

/// 应用入口 + Scene 组合（替代 main.rs + tauri::Builder）。照搬 2.2/2.3。
@main
struct MyMeetingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @State private var configStore = ConfigStore.shared

    var body: some Scene {
        // ① 主窗口（单实例 Window，非 WindowGroup —— 否则菜单栏 openWindow 会每次新开一个窗口）
        Window("My Meeting", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 700)
        }
        .defaultSize(width: 1100, height: 700)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { model.updater.checkForUpdates() }
                    .disabled(!model.updater.canCheckForUpdates)
            }
        }

        // ② 模板管理（独立窗口，单实例）。从录音卡片「Manage」打开。
        Window("Recording Templates", id: "templates") {
            TemplatesWindowView().environment(model)
        }
        .defaultSize(width: 620, height: 460)
        .windowResizability(.contentSize)

        // ③ 菜单栏控制（替代 tray）。可由设置开关显隐（isInserted 绑定 config）。
        MenuBarExtra("My Meeting", systemImage: "waveform", isInserted: Binding(
            get: { configStore.config.general.showInMenuBar },
            set: { newValue in configStore.update { $0.general.showInMenuBar = newValue } })) {
            MenuBarContent().environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}
