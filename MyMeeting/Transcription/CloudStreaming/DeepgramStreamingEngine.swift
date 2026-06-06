import Foundation
import OSLog

/// Deepgram 流式（§12.4）。header 鉴权；裸二进制上行；KeepAlive 每 4s；is_final 判定 final。待真实账号实测。
actor DeepgramStreamingEngine: StreamingTranscriptionEngine {
    nonisolated let id = "deepgram"
    nonisolated let isLocal = false
    private(set) var state: EngineState = .idle
    nonisolated let segments: AsyncStream<StreamSegment>
    private let segCont: AsyncStream<StreamSegment>.Continuation
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var pushedBytes = 0

    init() {
        var c: AsyncStream<StreamSegment>.Continuation!
        segments = AsyncStream { c = $0 }
        segCont = c
    }

    func connect(config: StreamingConfig) async throws {
        state = .connecting
        var comps = URLComponents(string: config.overrideURL?.absoluteString ?? "wss://api.deepgram.com/v1/listen")!
        var q: [URLQueryItem] = [
            .init(name: "encoding", value: "linear16"), .init(name: "sample_rate", value: "16000"),
            .init(name: "channels", value: "1"), .init(name: "interim_results", value: "true"),
            .init(name: "punctuate", value: "true"),
        ]
        if let lang = config.language, lang != "auto", lang != "auto-translate" { q.append(.init(name: "language", value: lang)) }
        if config.enableDiarization { q.append(.init(name: "diarize", value: "true")) }
        comps.queryItems = q
        var req = URLRequest(url: comps.url!)
        req.setValue("Token \(config.apiKey)", forHTTPHeaderField: "Authorization")
        let task = URLSession(configuration: .default).webSocketTask(with: req)
        self.task = task
        task.resume()
        state = .ready
        startReceive(); startKeepAlive()
    }

    func push(pcm16: Data) async {
        pushedBytes += pcm16.count
        try? await task?.send(.data(pcm16))
        if state == .ready { state = .streaming }
    }

    func flush() async { try? await task?.send(.string("{\"type\":\"Finalize\"}")) }

    func finish() async {
        state = .finishing
        try? await task?.send(.string("{\"type\":\"CloseStream\"}"))
        keepAliveTask?.cancel(); receiveTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        segCont.finish(); state = .closed
    }

    private func startKeepAlive() {
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                await self?.sendKeepAlive()
            }
        }
    }
    private func sendKeepAlive() async { try? await task?.send(.string("{\"type\":\"KeepAlive\"}")) }

    private func startReceive() {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let t = await self.task else { break }
                do {
                    if case .string(let s) = try await t.receive() { await self.handle(s) }
                } catch { await self.fail(error.localizedDescription); break }
            }
        }
    }

    private func fail(_ m: String) { state = .failed(m); segCont.finish() }

    private func handle(_ s: String) {
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let channel = obj["channel"] as? [String: Any],
              let alts = channel["alternatives"] as? [[String: Any]], let first = alts.first,
              let text = first["transcript"] as? String, !text.isEmpty else { return }
        let isFinal = (obj["is_final"] as? Bool) ?? false
        let start = (obj["start"] as? Double) ?? Double(pushedBytes) / 2 / 16000
        let dur = (obj["duration"] as? Double) ?? 0
        segCont.yield(StreamSegment(kind: isFinal ? .final : .partial, text: text,
                                    audioStartTime: start, audioEndTime: start + dur,
                                    speaker: nil, confidence: first["confidence"] as? Double))
    }
}
