import Foundation

/// 模型展示元信息（名→大小→accuracy/speed/description）。下载 URL 由 WhisperKit 解析。
/// variant 名以 WhisperKit fetchAvailableModels 实测为准（待 Xcode 实测），文案保留原 catalog。
struct CatalogEntry: Sendable {
    let variant: String
    let displayName: String
    let sizeMB: UInt32
    let accuracy: String
    let speed: String
    let description: String
}

// variant 必须是 WhisperKit CoreML 仓库（argmaxinc/whisperkit-coreml）的真实目录名，
// 否则 WhisperKit.download 的 glob 匹配不到 → 下载失败（见引擎审计）。sizeMB 取保守下界，
// 避免下载后被 computeStatus 误判 corrupted。全部多语种（含中文）。
let whisperModelCatalog: [CatalogEntry] = [
    .init(variant: "openai_whisper-tiny",                 displayName: "Tiny",           sizeMB: 60,  accuracy: "Decent",  speed: "Very Fast", description: "Fastest, multilingual; rough quality"),
    .init(variant: "openai_whisper-base",                 displayName: "Base",           sizeMB: 120, accuracy: "Good",    speed: "Fast",      description: "Good speed/accuracy balance"),
    .init(variant: "openai_whisper-small",                displayName: "Small",          sizeMB: 380, accuracy: "Good",    speed: "Medium",    description: "Usable Chinese; reasonable speed"),
    .init(variant: "openai_whisper-large-v3_turbo_954MB", displayName: "Large v3 Turbo", sizeMB: 800, accuracy: "High",    speed: "Medium",    description: "Strong Chinese, ANE-fast — best for live"),
    .init(variant: "openai_whisper-large-v3_947MB",       displayName: "Large v3",       sizeMB: 800, accuracy: "Highest", speed: "Slow",      description: "Most accurate Chinese — for import/accuracy"),
]
