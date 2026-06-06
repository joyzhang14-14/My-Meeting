import Foundation

/// ElevenLabs Scribe 实时（§12.2）。header xi-api-key；文本帧 JSON（音频 base64）；committed_* 判定 final。待真实账号实测。
actor ElevenLabsStreamingEngine: StreamingTranscriptionEngine {
    nonisolated let id = "elevenlabs"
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
        var comps = URLComponents(string: config.overrideURL?.absoluteString ?? "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        var q: [URLQueryItem] = [
            .init(name: "model_id", value: "scribe_v2_realtime"),   // scribe_v1 非实时模型，会被拒
            .init(name: "audio_format", value: "pcm_16000"),
            .init(name: "include_timestamps", value: "true"),
        ]
        if let lang = config.language, lang != "auto", lang != "auto-translate" { q.append(.init(name: "language_code", value: lang)) }
        comps.queryItems = q
        var req = URLRequest(url: comps.url!)
        req.setValue(config.apiKey, forHTTPHeaderField: "xi-api-key")
        let task = URLSession(configuration: .default).webSocketTask(with: req)
        self.task = task
        task.resume()
        state = .ready
        startReceive()
    }

    func push(pcm16: Data) async {
        pushedBytes += pcm16.count
        let json: [String: Any] = ["message_type": "input_audio_chunk", "audio_base_64": pcm16.base64EncodedString(), "commit": false, "sample_rate": 16000]
        if let d = try? JSONSerialization.data(withJSONObject: json), let s = String(data: d, encoding: .utf8) {
            try? await task?.send(.string(s))
        }
        if state == .ready { state = .streaming }
    }

    func flush() async {
        let json: [String: Any] = ["message_type": "input_audio_chunk", "audio_base_64": "", "commit": true, "sample_rate": 16000]
        if let d = try? JSONSerialization.data(withJSONObject: json), let s = String(data: d, encoding: .utf8) {
            try? await task?.send(.string(s))
        }
    }

    func finish() async {
        state = .finishing
        await flush()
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
              let type = obj["message_type"] as? String else { return }   // 判别字段是 message_type 非 type
        let text = (obj["text"] as? String) ?? ""
        guard !text.isEmpty else { return }
        let words = obj["words"] as? [[String: Any]]
        let start = (words?.first?["start"] as? Double) ?? Double(pushedBytes) / 2 / 16000
        let end = (words?.last?["end"] as? Double) ?? start
        switch type {
        case "partial_transcript":
            segCont.yield(StreamSegment(kind: .partial, text: text, audioStartTime: start, audioEndTime: max(start, end), speaker: nil, confidence: nil))
        case "committed_transcript", "committed_transcript_with_timestamps":
            segCont.yield(StreamSegment(kind: .final, text: text, audioStartTime: start, audioEndTime: max(start, end), speaker: nil, confidence: nil))
        default: break
        }
    }
}
