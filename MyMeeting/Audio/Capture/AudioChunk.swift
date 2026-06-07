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

/// 捕获/录制错误分类（§5 + §7 并集）。
enum AudioError: Error, Sendable {
    case deviceDisconnected
    case streamFailed(String)
    case processingFailed
    case transcriptionFailed
    case channelClosed
    case initializationFailed
    case configurationError
    case permissionDenied
    case bufferOverflow
    case sampleRateUnsupported
    case noSpeechDetected
    case noAudioFile

    var isRecoverable: Bool {
        switch self {
        case .deviceDisconnected, .streamFailed, .processingFailed, .transcriptionFailed, .bufferOverflow:
            return true
        case .channelClosed, .initializationFailed, .configurationError, .permissionDenied, .sampleRateUnsupported,
             .noSpeechDetected, .noAudioFile:
            return false
        }
    }

    var userMessage: String {
        switch self {
        case .deviceDisconnected: return "Audio device was disconnected"
        case .streamFailed: return "Audio stream failed"
        case .processingFailed: return "Audio processing failed"
        case .transcriptionFailed: return "Transcription failed"
        case .channelClosed: return "Audio channel was closed"
        case .initializationFailed: return "Failed to initialize audio system"
        case .configurationError: return "Audio configuration error"
        case .permissionDenied: return "Microphone or screen-recording permission denied"
        case .bufferOverflow: return "Audio buffer overflow"
        case .sampleRateUnsupported: return "Unsupported sample rate"
        case .noSpeechDetected: return "No speech detected. For music or songs, switch the Segmenter to Energy (RMS)."
        case .noAudioFile: return "This meeting has no audio file, so it can't be re-transcribed."
        }
    }
}

extension AudioError: LocalizedError {
    var errorDescription: String? { userMessage }
}
