import Foundation
import OSLog

enum SystemAudioMonitorError: Error { case alreadyActive, notActive }

/// 系统音频「监控」探测器（不捕获内容，只监控其他 App 是否在出声）。
/// 复用 §4 的 SystemAudioDetector（Core Audio 事件源）与 SystemAudioEvent（payload 形态兼容）。
@MainActor
final class SystemAudioMonitor {
    private(set) var isMonitoring = false
    private var detector: SystemAudioDetector?
    private var task: Task<Void, Never>?
    private var continuation: AsyncStream<SystemAudioEvent>.Continuation?

    func events() -> AsyncStream<SystemAudioEvent> {
        let (stream, cont) = AsyncStream<SystemAudioEvent>.makeStream()
        continuation = cont
        return stream
    }

    func start() throws {
        guard !isMonitoring else { throw SystemAudioMonitorError.alreadyActive }
        isMonitoring = true
        let det = SystemAudioDetector()
        detector = det
        det.start()
        task = Task { [weak self] in
            for await ev in det.events {
                self?.continuation?.yield(ev)
            }
        }
    }

    func stop() throws {
        guard isMonitoring else { throw SystemAudioMonitorError.notActive }
        detector?.stop(); detector = nil
        task?.cancel(); task = nil
        continuation?.finish(); continuation = nil
        isMonitoring = false
    }

    var status: Bool { isMonitoring }
}
