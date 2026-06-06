import Foundation
import Accelerate

/// 引擎连接状态机（§12.1）。
enum EngineState: Sendable, Equatable {
    case idle, connecting, ready, streaming, flushing, finishing, closed
    case failed(String)
}

/// 段类型：partial 仅驱动 UI；final 落库（§12.6）。
enum SegmentKind: String, Sendable { case partial, final }

struct TranscriptWord: Sendable, Codable {
    var text: String; var start: Double; var end: Double
    var confidence: Double?; var speaker: String?
}

/// 流式输出段（命名 StreamSegment 避开 §3.2 TranscriptSegment）。
struct StreamSegment: Sendable {
    var kind: SegmentKind
    var text: String
    var audioStartTime: Double
    var audioEndTime: Double
    var speaker: String?
    var confidence: Double?
}

struct StreamingConfig: Sendable {
    var apiKey: String
    var language: String?
    var region: String?
    var sampleRate: Int = 16_000
    var enableDiarization: Bool = false
    var maxSpeakers: Int?
    var overrideURL: URL? = nil   // 仅自测：把 wss 端点指向本地 mock 验证链路（生产为 nil）
}

/// 云端流式引擎统一协议（actor）。三家：elevenlabs/assemblyai/deepgram。
protocol StreamingTranscriptionEngine: Actor {
    nonisolated var id: String { get }
    nonisolated var isLocal: Bool { get }
    var state: EngineState { get }
    nonisolated var segments: AsyncStream<StreamSegment> { get }
    func connect(config: StreamingConfig) async throws
    func push(pcm16: Data) async
    func flush() async
    func finish() async
}

/// Float32 [-1,1] → Int16 小端 Data（§12.1.2）。
func pcm16Data(from samples: [Float]) -> Data {
    var data = Data(capacity: samples.count * 2)
    for s in samples {
        let scaled = Swift.max(-32768.0, Swift.min(32767.0, Double(s) * 32767))
        var v = Int16(scaled).littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    return data
}
