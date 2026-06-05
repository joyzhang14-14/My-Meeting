import Foundation

/// 捕获层设备类型（只有这两个变体，区分混音两路）。
enum CaptureDeviceType: String, Sendable {
    case microphone
    case system
}

/// 捕获产出的音频块（带元数据）。
struct AudioChunk: Sendable {
    var samples: [Float]        // 单声道 Float32，范围约 [-1.0, 1.0]
    var sampleRate: Int
    var timestamp: Double       // 相对录制起点秒数（回放同步，绝不可丢）
    var chunkID: UInt64
    var deviceType: CaptureDeviceType
}

/// 经 VAD 处理后用于录音保存路径的块（§6 产物）。
struct ProcessedAudioChunk: Sendable {
    var samples: [Float]
    var sampleRate: Int
    var timestamp: Double
    var deviceType: CaptureDeviceType
}

/// 捕获/录制错误分类。
enum AudioError: Error, Sendable {
    case deviceDisconnected
    case streamFailed(String)
    case permissionDenied
    case sampleRateUnsupported
    case bufferOverflow

    var isRecoverable: Bool {
        switch self {
        case .permissionDenied: return false
        default: return true
        }
    }

    var userMessage: String {
        switch self {
        case .deviceDisconnected: return "音频设备已断开"
        case .streamFailed(let m): return "音频流建立失败：\(m)"
        case .permissionDenied: return "音频权限被拒绝，请到系统设置授权"
        case .sampleRateUnsupported: return "设备采样率不受支持"
        case .bufferOverflow: return "音频缓冲溢出"
        }
    }
}
