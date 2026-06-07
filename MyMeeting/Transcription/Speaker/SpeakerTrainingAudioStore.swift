import Foundation

/// 主动训练的原始音频（16k mono Float32 裸字节）。换模型后可直接用它重训，免重录。
/// 存 ~/.mymeeting/speaker-training-audio/<speakerID>.f32，按声纹 id 命名。
enum SpeakerTrainingAudioStore {
    static var dir: URL { DatabasePaths.dataRoot.appendingPathComponent("speaker-training-audio", isDirectory: true) }
    private static func url(_ id: String) -> URL { dir.appendingPathComponent("\(id).f32") }

    static func save(_ id: String, samples: [Float]) {
        guard !samples.isEmpty else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        samples.withUnsafeBufferPointer { try? Data(buffer: $0).write(to: url(id)) }
    }

    static func load(_ id: String) -> [Float]? {
        guard let data = try? Data(contentsOf: url(id)), !data.isEmpty, data.count % 4 == 0 else { return nil }
        let n = data.count / 4
        return data.withUnsafeBytes { raw in (0..<n).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
    }

    static func delete(_ id: String) { try? FileManager.default.removeItem(at: url(id)) }
}
