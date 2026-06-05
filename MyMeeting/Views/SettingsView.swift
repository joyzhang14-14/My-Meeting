import SwiftUI

/// 设置视图（占位）。完整设置面板/模型管理见 §19。
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Text("Settings").frame(width: 600, height: 400)
    }
}
