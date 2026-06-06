import Foundation

enum TranscriptionTask: Sendable {
    case transcribe   // 原语转写
    case translate    // 翻译成英文
}

/// 语言偏好三态映射（§9.6.2）：auto→检测+原语转写；auto-translate→检测+译英；具体码→该语言+转写。
func resolveTranscriptionLanguage(_ pref: String) -> (language: String?, task: TranscriptionTask) {
    switch pref {
    case "auto", "": return (nil, .transcribe)
    case "auto-translate": return (nil, .translate)
    default: return (pref, .transcribe)
    }
}

enum TranscriptionError: Error, Sendable {
    case modelNotLoaded
    case audioTooShort(samples: Int, minimum: Int)
    case engineFailed(String)
    case unsupportedLanguage(String)
}

/// 统一转录引擎协议（本地/云端共用）。统一输出 TranscriptSegment。
protocol TranscriptionEngine: Sendable {
    var id: String { get }            // "whisper" | "parakeet" | ...
    var isLocal: Bool { get }

    func loadModel(_ name: String) async throws
    func transcribe(_ samples: [Float], language: String?, task: TranscriptionTask) async throws -> [TranscriptSegment]
    func stream(_ samples: AsyncStream<[Float]>, language: String?, task: TranscriptionTask) -> AsyncThrowingStream<TranscriptSegment, Error>
    func isModelLoaded() async -> Bool
    func currentModel() async -> String?
    func unloadModel() async
}

extension TranscriptionEngine {
    /// 本地引擎默认流式：逐 chunk 调 transcribe 吐段。
    func stream(_ samples: AsyncStream<[Float]>, language: String?, task: TranscriptionTask) -> AsyncThrowingStream<TranscriptSegment, Error> {
        AsyncThrowingStream { continuation in
            let t = Task {
                do {
                    for await chunk in samples {
                        let segs = try await self.transcribe(chunk, language: language, task: task)
                        for s in segs { continuation.yield(s) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in t.cancel() }
        }
    }
}
