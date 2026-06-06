import Foundation
import OSLog

/// 捕获门面：包装麦克风 + 系统音频两路服务，把各自 AudioChunk 转发到管线入口 sink。
/// 统一输出 16k mono（见 §5/BUILD-LOG：录音 48k/转录 16k 双路未实现，全链路 16k）。
actor AudioCaptureService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.capture")
    private let mic = MicrophoneCaptureService()
    private var system: (any SystemAudioService)?
    private var forwardTasks: [Task<Void, Never>] = []

    /// 启动麦克风（必选）+ 系统音频（可选），把 chunk 转发到 sink。
    func startStreams(mic micDevice: AudioDevice?, system sysDevice: AudioDevice?,
                      sink: AsyncStream<AudioChunk>.Continuation) async throws {
        try await mic.start(device: micDevice)
        let micChunks = mic.chunks
        forwardTasks.append(Task { for await c in micChunks { sink.yield(c) } })

        if sysDevice != nil {
            let backend = await AudioBackendStore.shared.current
            let svc = SystemAudio.makeService(backend: backend)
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
        await mic.stop()
        if let system { await system.stop() }
        system = nil
    }

    func setPaused(_ p: Bool) async {
        await mic.setPaused(p)
        if let system { await system.setPaused(p) }
    }

    nonisolated func listAudioDevices() throws -> [AudioDevice] {
        try AudioDeviceService().availableDevices()
    }
}
