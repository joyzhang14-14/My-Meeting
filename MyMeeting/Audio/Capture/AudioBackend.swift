import Foundation
import SwiftUI

/// 系统音频捕获后端开关。默认 .screenCaptureKit（奠基铁律 #3）。
enum AudioBackend: String, Codable, Sendable, CaseIterable {
    case screenCaptureKit
    case coreAudioTap

    var name: String {
        self == .screenCaptureKit ? "ScreenCaptureKit" : "Core Audio"
    }

    var description: String {
        switch self {
        case .screenCaptureKit: return "Captures system audio at the system mix layer; most stable (recommended)."
        case .coreAudioTap: return "Captures directly via Core Audio process tap; lower latency (alternative, some meeting apps may be silent)."
        }
    }

    static func from(string s: String) -> AudioBackend? {
        switch s.lowercased() {
        case "screencapturekit": return .screenCaptureKit
        case "coreaudio", "core_audio", "coreaudiotap": return .coreAudioTap
        default: return nil
        }
    }

    static var available: [AudioBackend] { [.screenCaptureKit, .coreAudioTap] }
}

/// 后端偏好存储（替代 backend_config.rs 的 BACKEND_CONFIG 全局单例）。
@MainActor
final class AudioBackendStore {
    static let shared = AudioBackendStore()

    /// 改存 ConfigStore（config.toml 的 [audio] 段）。
    var current: AudioBackend {
        get { AudioBackend(rawValue: ConfigStore.shared.config.audio.backend) ?? .screenCaptureKit }
        set { ConfigStore.shared.update { $0.audio.backend = newValue.rawValue } }
    }

    func available() -> [AudioBackend] { AudioBackend.available }
    func info(_ b: AudioBackend) -> (name: String, description: String) { (b.name, b.description) }
    func reset() { current = .screenCaptureKit }
}
