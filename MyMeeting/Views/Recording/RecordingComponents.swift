import SwiftUI

// MARK: - UI-REC-08 置信度指示（4 档）

struct ConfidenceIndicator: View {
    let confidence: Double
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .help("\(Int(confidence * 100))% confidence – \(label)")
            .accessibilityLabel("\(Int(confidence * 100))% confidence, \(label)")
    }
    private var color: Color {
        if confidence >= 0.8 { return .green } else if confidence >= 0.7 { return .yellow }
        else if confidence >= 0.4 { return .orange } else { return .red }
    }
    private var label: String {
        if confidence >= 0.8 { return "High" } else if confidence >= 0.7 { return "Good" }
        else if confidence >= 0.4 { return "Medium" } else { return "Low" }
    }
}

// MARK: - UI-REC-03 电平条

struct AudioLevelMeterView: View {
    let rms: Float
    let peak: Float
    var isActive: Bool = true
    var body: some View {
        GeometryReader { geo in
            let level = CGFloat(log10(max(0, rms) * 9 + 1))   // 对数缩放
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(.quaternary)
                RoundedRectangle(cornerRadius: 3).fill(barColor)
                    .frame(width: geo.size.width * min(1, level))
                Rectangle().fill(.primary.opacity(0.5)).frame(width: 1)
                    .offset(x: geo.size.width * min(1, CGFloat(peak)))
            }
        }
        .frame(height: 8)
        .opacity(isActive ? 1 : 0.4)
        .animation(.linear(duration: 0.15), value: rms)
    }
    private var barColor: Color { rms < 0.3 ? .green : (rms < 0.7 ? .yellow : .red) }
}

struct CompactAudioLevelMeter: View {
    let rms: Float
    var body: some View { AudioLevelMeterView(rms: rms, peak: rms).frame(width: 60) }
}

// MARK: - UI-REC-05 录音状态条

struct RecordingStatusBar: View {
    let phase: RecordingStateModel.Phase
    let elapsed: TimeInterval
    var body: some View {
        if phase != .idle {
            HStack(spacing: 8) {
                Circle().fill(phase == .paused ? .orange : .red).frame(width: 8, height: 8)
                    .symbolEffect(.pulse, isActive: phase == .recording)
                Text("\(phase == .paused ? "Paused" : "Recording") • \(formatTimestamp(elapsed))")
                    .font(.callout.monospacedDigit())
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

// MARK: - UI-REC-02 音频后端选择器

struct AudioBackendSelectorView: View {
    @State private var backend = AudioBackendStore.shared.current
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("System Audio Backend", selection: $backend) {
                ForEach(AudioBackend.available, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .onChange(of: backend) { _, new in AudioBackendStore.shared.current = new }
            Text(backend.description).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - UI-REC-12 录音合规提示（未挂载，照实现）

struct ComplianceNotificationView: View {
    var onClose: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(Color.accentColor)
            Text("Please let participants know you are recording").font(.callout)
            Spacer()
            Button("Got it") { onClose() }.controlSize(.small)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(radius: 6)
    }
}

// MARK: - UI-REC-13 蓝牙回放警告（未挂载，照实现）

struct BluetoothPlaybackWarningView: View {
    var deviceName: String
    var onDismiss: () -> Void
    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("Bluetooth output \"\(deviceName)\" may reduce playback quality").font(.caption)
            Spacer()
            Button { onDismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - UI-REC-14 分块处理进度（未挂载，照实现）

struct ChunkStatusItem: Identifiable, Sendable { let id: Int; var state: String }
struct ProcessingProgress: Sendable {
    var completed = 0, processing = 0, pending = 0, failed = 0
    var total: Int { completed + processing + pending + failed }
    var completionPercentage: Double { total > 0 ? Double(completed) / Double(total) : 0 }
}

struct ChunkProgressView: View {
    let progress: ProcessingProgress
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: progress.completionPercentage)
            HStack(spacing: 12) {
                stat("Completed", progress.completed, .green)
                stat("Processing", progress.processing, .blue)
                stat("Pending", progress.pending, .secondary)
                stat("Failed", progress.failed, .red)
            }.font(.caption)
        }.padding(10).background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }
    private func stat(_ t: String, _ n: Int, _ c: Color) -> some View {
        HStack(spacing: 4) { Circle().fill(c).frame(width: 6, height: 6); Text("\(t): \(n)") }
    }
}
