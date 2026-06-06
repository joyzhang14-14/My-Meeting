import Foundation
import AppKit

/// 跨模块常量（照搬原 config.rs）。完整 Whisper 目录见 §9。
enum AppConstants {
    static let defaultWhisperModel  = "openai_whisper-large-v3_turbo_954MB"  // WhisperKit CoreML 真名
    static let defaultParakeetModel = "parakeet-tdt-0.6b-v3" // FluidAudio CoreML（去 -int8 后缀，对齐 catalog）
    static let defaultQwenModel = "aufklarer/Qwen3-ASR-1.7B-MLX-8bit" // Qwen3-ASR（MLX，中文强）
    /// 本 app 自己的身份。数据目录 = Application Support/<bundleID>/，与 Meetily 完全隔离。
    static let bundleID = "com.joyzhang.mymeeting"
    /// 旧 Meetily 身份。**仅**用于「可选导入旧数据」的来源定位，绝不向其目录写入。
    static let legacyMeetilyBundleID = "com.meetily.ai"
}

/// 当前时间 ISO 8601（UTC）字符串。全项目时间戳统一用此格式（§3.6）。
func isoNow() -> String { ISO8601DateFormatter().string(from: Date()) }

/// 秒 → "HH:MM:SS"（截断整数秒）。照搬原 utils.rs::format_timestamp。
func formatTimestamp(_ seconds: Double) -> String {
    let total = Int(seconds)
    return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
}

/// 打开系统设置某面板引导授权（macOS）。照搬原 utils.rs::open_system_settings。
@MainActor
func openSystemSettings(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
        NSWorkspace.shared.open(url)
    }
}
