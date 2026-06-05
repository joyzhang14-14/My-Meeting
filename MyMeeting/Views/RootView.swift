import SwiftUI

/// 根视图（占位）。完整导航/侧边栏/会议详情见 §17–§20。
struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform").font(.system(size: 48))
            Text("Meetily").font(.largeTitle).bold()
            Text("骨架已就绪 · 各模块陆续接入").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
