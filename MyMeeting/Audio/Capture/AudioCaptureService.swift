import Foundation
import OSLog

/// 捕获门面：包装麦克风 + 系统音频两路服务，把各自 AudioChunk 转发到管线入口 sink。
/// 统一输出 16k mono（见 §5/BUILD-LOG：录音 48k/转录 16k 双路未实现，全链路 16k）。
actor AudioCaptureService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.capture")
    private let mic = MicrophoneCaptureService()
    private var micStarted = false
    private var system: (any SystemAudioService)?
    private var forwardTasks: [Task<Void, Never>] = []

    /// 启动麦克风（必选）+ 系统音频（可选），把 chunk 转发到 sink。
    /// 首选：ScreenCaptureKit 一条流同时抓 麦克风+系统音（macOS 15+），
    /// 避开 AVAudioEngine 与 SCK 并发时麦克风 tap 不出数据的冲突（见 meeting-minutes 参考）。
    /// micEnabled/systemEnabled = 录哪些声源（至少一个为 true，调用方保证）。
    /// 两者开 → SCK 一条流抓 麦克风+系统音；仅麦克风 → AVAudioEngine（跳过 SCK）；仅系统音 → SCK 关麦克风。
    func startStreams(mic micDevice: AudioDevice?, system sysDevice: AudioDevice?,
                      micEnabled: Bool = true, systemEnabled: Bool = true,
                      sink: AsyncStream<AudioChunk>.Continuation) async throws {
        let backend = await AudioBackendStore.shared.current
        let svc = SystemAudio.makeService(backend: backend)

        // 需要系统音时优先 SCK（顺带可抓麦克风，避开 AVAudioEngine+SCK 并发冲突）
        if systemEnabled, let sck = svc as? SCKSystemAudioService {
            await sck.setCaptureMicrophone(micEnabled)
            do {
                try await sck.start()
                system = svc
                let chunks = sck.chunks
                forwardTasks.append(Task { for await c in chunks { sink.yield(c) } })
                return
            } catch {
                log.warning("SCK start failed: \(error.localizedDescription, privacy: .public); fallback to AVAudioEngine")
                system = nil
            }
        }

        // 回退 / 仅麦克风：AVAudioEngine 麦克风（启用时）+ 独立系统音（启用且非 SCK）
        if micEnabled {
            try await mic.start(device: micDevice)
            micStarted = true
            let micChunks = mic.chunks
            forwardTasks.append(Task { for await c in micChunks { sink.yield(c) } })
        }
        if systemEnabled, sysDevice != nil, !(svc is SCKSystemAudioService) {
            system = svc
            do {
                try await svc.start()
                let sysChunks = svc.chunks
                forwardTasks.append(Task { for await c in sysChunks { sink.yield(c) } })
            } catch {
                log.warning("system audio start failed: \(error.localizedDescription, privacy: .public)")
                system = nil
            }
        }
    }

    func stopStreams() async {
        for t in forwardTasks { t.cancel() }
        forwardTasks = []
        if micStarted { await mic.stop(); micStarted = false }
        if let system { await system.stop() }
        system = nil
    }

    func setPaused(_ p: Bool) async {
        if micStarted { await mic.setPaused(p) }
        if let system { await system.setPaused(p) }
    }

    nonisolated func listAudioDevices() throws -> [AudioDevice] {
        try AudioDeviceService().availableDevices()
    }
}
