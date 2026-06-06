import SwiftUI
import AVFoundation

/// 首启引导 4 步（欢迎 / 概览 / 模型下载 / 权限）。对应 §21.2-§21.5。
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var step = 1
    private let total = 4

    @State private var parakeetProgress: Double?
    @State private var parakeetReady = false
    @State private var micGranted = false
    @State private var screenGranted = false
    @State private var finishing = false

    var body: some View {
        VStack(spacing: 0) {
            ProgressIndicatorView(current: step, total: total).padding(.top, 28).padding(.bottom, 8)
            Spacer(minLength: 0)
            Group {
                switch step {
                case 1: welcome
                case 2: overview
                case 3: models
                default: permissions
                }
            }
            .frame(maxWidth: 560)
            .transition(.opacity)
            Spacer(minLength: 0)
            navBar.frame(maxWidth: 560).padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .task {
            parakeetReady = await model.transcription.parakeet.hasAvailableModels()
            refreshPermissions()
        }
    }

    // MARK: - 步骤

    private var welcome: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform.circle.fill").font(.system(size: 72)).foregroundStyle(Color.accentColor)
            Text("欢迎使用 My Meeting").font(.largeTitle.bold())
            Text("本地优先的会议记录助手：录音、实时转写、AI 摘要，全程数据留在你的 Mac 上。")
                .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding()
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("它能做什么").font(.title.bold()).frame(maxWidth: .infinity, alignment: .center)
            featureRow("mic.fill", "录音 + 系统音频", "同时采集麦克风与会议系统声音")
            featureRow("text.bubble.fill", "本地实时转写", "Parakeet / Qwen / Whisper，离线运行，支持中文")
            featureRow("sparkles", "AI 摘要", "云端（Claude/OpenAI…）或本地 Ollama 生成结构化纪要")
            featureRow("lock.fill", "隐私优先", "音频与转录默认只存本地")
        }.padding()
    }

    private var models: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.circle.fill").font(.system(size: 56)).foregroundStyle(Color.accentColor)
            Text("下载转写模型").font(.title.bold())
            Text("Parakeet（FluidAudio CoreML，多语种，~600MB）。可现在下载，也可稍后在「设置 → 模型」下载。")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if parakeetReady {
                Label("模型已就绪", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if let p = parakeetProgress {
                VStack(spacing: 6) { ProgressView(value: p); Text("下载中 \(Int(p*100))%").font(.caption).foregroundStyle(.secondary) }
                    .frame(width: 320)
            } else {
                Button("下载 Parakeet 模型") { Task { await downloadParakeet() } }
                    .buttonStyle(.borderedProminent)
            }
        }.padding()
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("权限").font(.title.bold()).frame(maxWidth: .infinity, alignment: .center)
            Text("录音需要麦克风权限；采集系统音频需要屏幕录制权限（授权后可能需重启 app 生效）。")
                .font(.callout).foregroundStyle(.secondary)
            PermissionRow(title: "麦克风", granted: micGranted) { Task { micGranted = await PermissionService.requestMicrophone() } }
            PermissionRow(title: "屏幕录制（系统音频）", granted: screenGranted) { Task { _ = await PermissionService.requestScreenRecording(); refreshPermissions() } }
            Button("重新检查") { refreshPermissions() }.font(.caption)
        }.padding()
    }

    // MARK: - 导航条

    private var navBar: some View {
        HStack {
            if step > 1 { Button("上一步") { withAnimation { step -= 1 } } }
            Spacer()
            if step < total {
                Button("下一步") { withAnimation { step += 1 } }.buttonStyle(.borderedProminent)
            } else {
                Button {
                    finishing = true
                    Task { await model.finishOnboarding() }
                } label: {
                    if finishing { ProgressView().controlSize(.small) } else { Text("开始使用") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(finishing)
            }
        }
    }

    // MARK: - 工具

    private func featureRow(_ icon: String, _ title: String, _ desc: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(Color.accentColor).frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(desc).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func downloadParakeet() async {
        parakeetProgress = 0
        let cb: @Sendable (Double) -> Void = { p in Task { @MainActor in parakeetProgress = p } }
        try? await model.transcription.parakeet.downloadModel(AppConstants.defaultParakeetModel, progress: cb)
        parakeetProgress = nil
        parakeetReady = await model.transcription.parakeet.hasAvailableModels()
    }

    private func refreshPermissions() {
        micGranted = PermissionService.microphoneStatus() == .authorized
        screenGranted = PermissionService.screenRecordingGranted()
    }
}

/// 步骤圆点指示。
struct ProgressIndicatorView: View {
    let current: Int
    let total: Int
    var body: some View {
        HStack(spacing: 8) {
            ForEach(1...total, id: \.self) { i in
                Capsule()
                    .fill(i == current ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: i == current ? 24 : 8, height: 8)
                    .animation(.spring(duration: 0.3), value: current)
            }
        }
    }
}

/// 权限行（状态点 + 授权按钮）。
struct PermissionRow: View {
    let title: String
    let granted: Bool
    let action: () -> Void
    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? .green : .secondary)
            Text(title)
            Spacer()
            if granted { Text("已授权").font(.caption).foregroundStyle(.green) }
            else { Button("授权", action: action).buttonStyle(.bordered).controlSize(.small) }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}
