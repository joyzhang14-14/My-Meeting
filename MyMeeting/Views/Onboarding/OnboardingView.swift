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
            Text("Welcome to My Meeting").font(.largeTitle.bold())
            Text("A local-first meeting assistant: recording, real-time transcription, and AI summaries — all your data stays on your Mac.")
                .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding()
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("What It Can Do").font(.title.bold()).frame(maxWidth: .infinity, alignment: .center)
            featureRow("mic.fill", "Recording + System Audio", "Capture your microphone and meeting system audio at the same time")
            featureRow("text.bubble.fill", "Local Real-Time Transcription", "Parakeet / Qwen / Whisper, running offline with Chinese support")
            featureRow("sparkles", "AI Summaries", "Generate structured notes in the cloud (Claude/OpenAI…) or locally with Ollama")
            featureRow("lock.fill", "Privacy First", "Audio and transcripts are stored only on your device by default")
        }.padding()
    }

    private var models: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.circle.fill").font(.system(size: 56)).foregroundStyle(Color.accentColor)
            Text("Download Transcription Model").font(.title.bold())
            Text("Parakeet (FluidAudio CoreML, multilingual, ~600MB). Download now, or do it later under Settings → Models.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if parakeetReady {
                Label("Model Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if let p = parakeetProgress {
                VStack(spacing: 6) { ProgressView(value: p); Text("Downloading \(Int(p*100))%").font(.caption).foregroundStyle(.secondary) }
                    .frame(width: 320)
            } else {
                Button("Download Parakeet Model") { Task { await downloadParakeet() } }
                    .buttonStyle(.borderedProminent)
            }
        }.padding()
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Permissions").font(.title.bold()).frame(maxWidth: .infinity, alignment: .center)
            Text("Recording requires microphone access; capturing system audio requires screen recording access (you may need to restart the app after granting it).")
                .font(.callout).foregroundStyle(.secondary)
            PermissionRow(title: "Microphone", granted: micGranted) { Task { micGranted = await PermissionService.requestMicrophone() } }
            PermissionRow(title: "Screen Recording (System Audio)", granted: screenGranted) { Task { _ = await PermissionService.requestScreenRecording(); refreshPermissions() } }
            Button("Re-check") { refreshPermissions() }.font(.caption)
        }.padding()
    }

    // MARK: - 导航条

    private var navBar: some View {
        HStack {
            if step > 1 { Button("Back") { withAnimation { step -= 1 } } }
            Spacer()
            if step < total {
                Button("Next") { withAnimation { step += 1 } }.buttonStyle(.borderedProminent)
            } else {
                Button {
                    finishing = true
                    Task { await model.finishOnboarding() }
                } label: {
                    if finishing { ProgressView().controlSize(.small) } else { Text("Get Started") }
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
            if granted { Text("Granted").font(.caption).foregroundStyle(.green) }
            else { Button("Grant", action: action).buttonStyle(.bordered).controlSize(.small) }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}
