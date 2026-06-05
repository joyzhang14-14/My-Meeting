import Foundation
import ScreenCaptureKit
import CoreGraphics

/// 系统音频后端统一抽象。
protocol SystemAudioService: Actor {
    nonisolated var chunks: AsyncStream<AudioChunk> { get }
    func start() async throws
    func stop() async
    func setPaused(_ paused: Bool)
    var isRunning: Bool { get }
}

/// 系统音频静态入口（原三个自由函数）。
enum SystemAudio {
    /// 「能否捕获系统音频」近似 = 屏幕录制权限是否就绪。
    static func checkPermissions() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// 列系统音频「设备」——SCK 无传统设备概念，返回可分享应用/显示器名（或固定 ["System Audio"]）。
    static func listDevices() async throws -> [String] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var names = content.applications.map { $0.applicationName }.filter { !$0.isEmpty }
        if names.isEmpty { names = ["System Audio"] }
        return Array(Set(names)).sorted()
    }

    /// 工厂：按后端偏好建对应服务实例。
    static func makeService(backend: AudioBackend) -> any SystemAudioService {
        switch backend {
        case .screenCaptureKit: return SCKSystemAudioService()
        case .coreAudioTap: return CoreAudioTapService()
        }
    }
}
