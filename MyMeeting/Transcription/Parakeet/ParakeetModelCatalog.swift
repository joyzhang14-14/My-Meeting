import Foundation
import FluidAudio

enum ParakeetModelVersion: String, Codable, Sendable {
    case v3   // 多语言
    case v2   // 英语
    var fluidVersion: AsrModelVersion { self == .v3 ? .v3 : .v2 }
}

enum ParakeetModelStatus: Codable, Sendable, Equatable {
    case available
    case missing
    case downloading(progress: UInt8)
    case error(String)
    case corrupted(fileSize: UInt64, expectedMinSize: UInt64)
}

struct ParakeetModelInfo: Codable, Sendable, Identifiable {
    var id: String { name }
    var name: String
    var version: ParakeetModelVersion
    var path: URL
    var sizeMB: UInt32
    var speed: String
    var status: ParakeetModelStatus
    var description: String
}

enum ParakeetEngineError: Error {
    case modelNotLoaded
    case modelNotFound(String)
    case transcriptionFailed(String)
    case downloadFailed(String)
    case io(Error)
    case other(String)
}

/// 内置清单（顺序即 UI 列表顺序，v3 在前）。
enum ParakeetModelCatalog {
    static let catalog: [(name: String, version: ParakeetModelVersion, sizeMB: UInt32, speed: String, description: String)] = [
        ("parakeet-tdt-0.6b-v3", .v3, 670, "Ultra Fast (v3)",
         "Real time 120-190x on Apple Silicon (ANE), latest multilingual version"),
        ("parakeet-tdt-0.6b-v2", .v2, 661, "Fast (v2)",
         "Previous English-only version, good balance of speed and accuracy"),
    ]
}
