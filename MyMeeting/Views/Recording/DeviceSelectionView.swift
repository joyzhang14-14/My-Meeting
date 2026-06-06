import SwiftUI

/// 录音设备选择（UI-REC-01）：麦克风 + 系统音频，竖排两行 + transport 图标，热插拔自动刷新。"Default"=nil。
struct DeviceSelectionView: View {
    @Environment(AppModel.self) private var model
    @State private var monitor = DeviceListMonitor()

    var body: some View {
        VStack(spacing: 8) {
            deviceRow("Microphone", devices: monitor.inputs, showRefresh: true,
                      selection: Binding(get: { model.selectedMic }, set: { model.selectedMic = $0 }))
            deviceRow("System Audio", devices: monitor.outputs, showRefresh: false,
                      selection: Binding(get: { model.selectedSystem }, set: { model.selectedSystem = $0 }))
        }
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    @ViewBuilder
    private func deviceRow(_ title: String, devices: [AudioDevice], showRefresh: Bool,
                           selection: Binding<AudioDevice?>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: title == "Microphone" ? "mic.fill" : "speaker.wave.2.fill")
                .foregroundStyle(.secondary).frame(width: 18)
            Text(title).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
            Picker(title, selection: selection) {
                Text("Default").tag(AudioDevice?.none)
                ForEach(devices) { d in
                    Label(d.name, systemImage: monitor.icon(for: d)).tag(AudioDevice?.some(d))
                }
            }
            .labelsHidden()
            if showRefresh {
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Refresh devices")
            } else {
                Color.clear.frame(width: 16, height: 1)
            }
        }
    }
}
