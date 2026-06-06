import Foundation

/// AssemblyAI Universal 流式（§12.3）。header 鉴权；裸二进制上行；Turn 消息 end_of_turn 判定 final。待真实账号实测。
actor AssemblyAIStreamingEngine: StreamingTranscriptionEngine {
    nonisolated let id = "assemblyai"
    nonisolated let isLocal = false
    private(set) var state: EngineState = .idle
    nonisolated let segments: AsyncStream<StreamSegment>
    private let segCont: AsyncStream<StreamSegment>.Continuation
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pushedBytes = 0

    init() {
        var c: AsyncStream<StreamSegment>.Continuation!
        segments = AsyncStream { c = $0 }
        segCont = c
    }

    func connect(config: StreamingConfig) async throws {
        state = .connecting
        let base = config.overrideURL?.absoluteString
            ?? ((config.region == "eu") ? "wss://streaming.eu.assemblyai.com/v3/ws"
                                        : "wss://streaming.assemblyai.com/v3/ws")
        var comps = URLComponents(string: base)!
        comps.queryItems = [
            .init(name: "sample_rate", value: "16000"),
            .init(name: "format_turns", value: "true"),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue(config.apiKey, forHTTPHeaderField: "Authorization")
        let task = URLSession(configuration: .default).webSocketTask(with: req)
        self.task = task
        task.resume()
        state = .ready
        startReceive()
    }

    func push(pcm16: Data) async {
        pushedBytes += pcm16.count
        try? await task?.send(.data(pcm16))   // 裸二进制
        if state == .ready { state = .streaming }
    }

    func flush() async { try? await task?.send(.string("{\"type\":\"ForceEndpoint\"}")) }

    func finish() async {
        state = .finishing
        try? await task?.send(.string("{\"type\":\"Terminate\"}"))
        receiveTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        segCont.finish(); state = .closed
    }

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
              (obj["type"] as? String) == "Turn",
              let text = obj["transcript"] as? String, !text.isEmpty else { return }
        let endOfTurn = (obj["end_of_turn"] as? Bool) ?? false
        let words = obj["words"] as? [[String: Any]]
        let start = ((words?.first?["start"] as? Double) ?? 0) / 1000
        let end = ((words?.last?["end"] as? Double) ?? 0) / 1000
        let speaker = words?.first?["speaker"] as? String
        segCont.yield(StreamSegment(kind: endOfTurn ? .final : .partial, text: text,
                                    audioStartTime: start, audioEndTime: max(start, end),
                                    speaker: speaker, confidence: obj["end_of_turn_confidence"] as? Double))
    }
}
