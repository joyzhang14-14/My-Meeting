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

let whisperModelCatalog: [CatalogEntry] = [
    .init(variant: "tiny",                displayName: "tiny",                sizeMB: 74,   accuracy: "Decent", speed: "Very Fast", description: "Fastest processing, good for real-time use"),
    .init(variant: "base",                displayName: "base",                sizeMB: 142,  accuracy: "Good",   speed: "Fast",      description: "Good balance of speed and accuracy"),
    .init(variant: "small",               displayName: "small",               sizeMB: 466,  accuracy: "Good",   speed: "Medium",    description: "Better accuracy, moderate speed"),
    .init(variant: "medium",              displayName: "medium",              sizeMB: 1463, accuracy: "High",   speed: "Slow",      description: "High accuracy for professional use"),
    .init(variant: "large-v3-turbo",      displayName: "large-v3-turbo",      sizeMB: 1549, accuracy: "High",   speed: "Medium",    description: "Best accuracy with improved speed"),
    .init(variant: "large-v3",            displayName: "large-v3",            sizeMB: 2951, accuracy: "High",   speed: "Slow",      description: "Most Accurate, latest large model"),
    .init(variant: "tiny-q5_1",           displayName: "tiny-q5_1",           sizeMB: 31,   accuracy: "Decent", speed: "Very Fast", description: "Quantized tiny model, ~50% faster processing"),
    .init(variant: "base-q5_1",           displayName: "base-q5_1",           sizeMB: 57,   accuracy: "Good",   speed: "Fast",      description: "Quantized base model, good speed/accuracy balance"),
    .init(variant: "small-q5_1",          displayName: "small-q5_1",          sizeMB: 181,  accuracy: "Good",   speed: "Fast",      description: "Quantized small model, faster than f16 version"),
    .init(variant: "medium-q5_0",         displayName: "medium-q5_0",         sizeMB: 514,  accuracy: "High",   speed: "Medium",    description: "Quantized medium model, professional quality"),
    .init(variant: "large-v3-turbo-q5_0", displayName: "large-v3-turbo-q5_0", sizeMB: 547,  accuracy: "High",   speed: "Medium",    description: "Quantized large model, best balance"),
    .init(variant: "large-v3-q5_0",       displayName: "large-v3-q5_0",       sizeMB: 1031, accuracy: "High",   speed: "Slow",      description: "Quantized large model, high accuracy"),
]
