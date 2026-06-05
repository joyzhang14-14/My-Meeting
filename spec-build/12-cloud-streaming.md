## 12. 云端流式转录引擎：ElevenLabs Scribe v2 / AssemblyAI Universal-3 / Deepgram

本章是 §9 统一转录引擎抽象的**云端流式变体**。前面的本地引擎（WhisperKit §9、Parakeet §10、Qwen3-ASR/Canary §11）都是「喂一整段 16kHz 单声道 Float32 → 同步/批量返回 `[TranscriptSegment]`」的请求-响应模型；本章三家是**持久 WebSocket 长连接**：录音过程中持续把 PCM 帧推上去，服务端持续吐回**中间结果（partial）**与**定稿结果（final）**。三家都用纯 `URLSessionWebSocketTask` 直连，**不引入任何第三方 SDK / SPM 包**（见奠基 §1.4：云端流式转录无需 SPM 依赖）。

本章覆盖：
- §12.1 统一的流式引擎协议 `StreamingTranscriptionEngine`（对齐 §9 的 `TranscriptionEngine` 与 §3.2 的 `TranscriptSegment`）。
- §12.2 / §12.3 / §12.4 三家各自的端点、鉴权、上行/下行帧格式、状态机、结束握手、心跳、`URLSessionWebSocketTask` 收发伪代码。
- §12.5 三家的 `Adapter` 实现与「适配要点表」。
- §12.6 **时间轴归一化**（最关键，三家时间单位/起点都不同，必须统一为「秒、相对本次流开始」）、speaker 归一化、partial/final 落库规则、断流重连与时间轴连续性。
- §12.7 API key 存储（Keychain，复用 `transcript_settings.*ApiKey` 列名兼容，见奠基 §3.1）。
- §12.8 云端流式服务对比表 + 选型结论 + 待实测项清单。

> **配置来源**：本章引擎由 `transcript_settings.provider` 选择，合法值新增 `'elevenlabs'`/`'assemblyai'`/`'deepgram'`（本地三值 `'whisper'`/`'parakeet'`/`'qwen3-asr'`/`'canary'` 见 §9-§11）。key 列复用 §3.1 已建好的 `transcript_settings.{elevenLabsApiKey, deepgramApiKey, whisperApiKey, ...}`——AssemblyAI 没有专列，复用约定见 §12.7。

---

### 12.1 统一流式引擎协议

#### 12.1.1 与 §9 抽象的关系

§9 给的是「批量」协议（`func transcribe(_ samples:[Float], language:, task:) async throws -> [TranscriptSegment]`）。云端流式天然不是「一段进、一批出」，所以本章定义一个**并列的流式协议** `StreamingTranscriptionEngine`，由 §9 的 `TranscriptionService` 按 `provider.isStreaming` 分发。两者共享同一个**输出契约** `TranscriptSegment`（§3.2 扩展，见下），UI/落库层无需关心底层是本地还是云端。

```swift
// Transcription/CloudStreaming/StreamingTranscriptionEngine.swift

/// 引擎状态机（所有云端流式引擎共用）
enum EngineState: Sendable, Equatable {
    case idle            // 初始/未连接
    case connecting      // WebSocket 握手中
    case ready           // 收到服务端 session_started/Begin，可以推音频了
    case streaming       // 正在收发
    case flushing        // 已请求 flush（强制断句），等服务端把缓冲吐完
    case finishing       // 已请求结束握手，等服务端终止确认
    case closed          // 正常关闭
    case failed(String)  // 出错（携带原因），上层据此决定是否重连
}

/// 段类型：partial 仅驱动 UI（同 turn 后续 partial/final 整体替换），只有 final 落库（§12.6）
enum SegmentKind: String, Sendable {
    case partial   // 中间结果，会被后续结果覆盖
    case final     // 定稿结果，落库
}

/// 单个词的时间戳（统一为「秒、相对本次流开始」），各家原始单位在适配层换算（§12.6）
struct TranscriptWord: Sendable, Codable {
    var text: String
    var start: Double        // 秒，相对流开始
    var end: Double          // 秒，相对流开始
    var confidence: Double?  // 0...1，缺省 nil
    var speaker: String?     // 归一化为 String（见 §12.6）
}

/// 统一输出段。注意：本结构在 §3.2 `TranscriptSegment` 基础上加 kind/confidence/words/speaker，
/// 落库时只取 final 段，映射回 transcripts 表（text/audio_start_time/audio_end_time/duration/speaker）。
struct TranscriptSegment: Sendable {
    var kind: SegmentKind
    var text: String
    var audioStartTime: Double      // 秒，相对本次流开始（= 录音相对起点，见 §12.6 对齐）
    var audioEndTime: Double        // 秒，相对本次流开始
    var duration: Double            // = audioEndTime - audioStartTime
    var speaker: String?            // "A"/"B"…（AAI）、"0"/"1"…（DG）、nil（ElevenLabs 实时无 diarization）
    var confidence: Double?         // 0...1，None=该 provider 不给（与 §11.7 Parakeet 语义一致）
    var words: [TranscriptWord]     // 词级时间戳，缺省空数组
}

/// 连接配置（由 TranscriptionService 从 transcript_settings + 语言偏好 + 采集格式组装）
struct StreamingConfig: Sendable {
    var apiKey: String              // 从 Keychain 取（§12.7）
    var language: String?           // nil = 自动/多语；"zh"/"en"… 见各家映射
    var region: String?             // ElevenLabs us/eu/in；AssemblyAI default/eu
    var sampleRate: Int = 16_000    // 三家上行统一 16kHz mono PCM16
    var enableDiarization: Bool     // AAI/DG 才有效；ElevenLabs 实时强制 false
    var maxSpeakers: Int?           // AAI 才有效
}

/// 云端流式引擎统一协议。实现体是 actor（独占 WebSocket 与可变状态，串行收发）。
protocol StreamingTranscriptionEngine: Actor {
    /// 引擎标识，对应 transcript_settings.provider："elevenlabs"/"assemblyai"/"deepgram"
    nonisolated var id: String { get }
    nonisolated var isLocal: Bool { get }        // 云端恒 false（区别于 §9 本地引擎）

    var state: EngineState { get }

    /// 定稿/中间段的输出流。partial 仅供 UI 即时刷新，final 由上层落库（§12.6）。
    /// 实现内部用 AsyncStream.makeStream() 持有 continuation，收到下行帧时 yield。
    nonisolated var segments: AsyncStream<TranscriptSegment> { get }

    /// 建立 WebSocket、完成鉴权与握手；成功后 state→ready。失败抛错。
    func connect(config: StreamingConfig) async throws

    /// 推一帧 16kHz 单声道 PCM16（小端）。内部按各家协议封帧（base64 文本帧 or 裸二进制帧）。
    /// 非阻塞语义：内部排队发送，不等服务端确认。
    func push(pcm16: Data) async

    /// 强制断句：让服务端把当前缓冲尽快吐成 final（不关连接）。
    /// 映射：ElevenLabs manual 模式发 commit:true；AssemblyAI 发 ForceEndpoint；Deepgram 发 Finalize。
    func flush() async

    /// 结束会话：执行各家「结束握手」（见各节），等服务端终止确认后 state→closed。
    /// 映射：ElevenLabs 直接关 socket（manual 先 commit）；AssemblyAI 必须发 Terminate 等 Termination；
    ///       Deepgram 发 CloseStream 等 Metadata。**未正确握手会被计费/超时**（见 §12.3/§12.4）。
    func finish() async
}
```

> **并发**：与本地引擎（§9 用 `actor` 包裹串行访问）一致，云端引擎也是 `actor`。但云端 actor 内部还要管 `URLSessionWebSocketTask` 的「接收循环」——用一个 detached/long-lived `Task` 持续 `receive()`，把下行帧解析后经 `actor` 隔离地推进 `segments` continuation。心跳同理用独立 `Task` 定时触发（见各节）。

#### 12.1.2 与本地引擎的接入点

录音管线（§5-§7）经 VAD（§6）后产出的是 16kHz 单声道 Float32 块。云端三家上行要的是 **PCM16（Int16 小端字节）**，所以在推之前要做一次转换。这一步放在 `TranscriptionService` 的「流式分发」处，统一完成：

```swift
// Float32 [-1,1] → Int16 小端 Data（vDSP 或手写都可；这里给签名形态）
func pcm16Data(from samples: [Float]) -> Data
// 实现要点：clip 到 [-1,1]；x * 32767 → Int16；按小端写入 Data。
// 16kHz 下每 50ms = 800 samples = 1600 bytes；各家建议帧长见各节。
```

云端流式**不经过** §11.7 的 worker pool（那是本地引擎「零块丢失」并行消费 `AudioChunk` 的设计）。云端是单一持久连接，顺序推帧即可；「partial/final 整体替换」「时间轴对齐」由本章适配层负责，落库节奏由 §12.6 规则决定。

---

### 12.2 ElevenLabs Scribe v2 Realtime

#### 12.2.1 端点与鉴权

- **端点**：`wss://api.elevenlabs.io/v1/speech-to-text/realtime`，区域变体在域名/路径上选 `us`/`eu`/`in`（**精确区域 URL 形态待实测**，见 §12.8）。
- **鉴权（两种）**：
  1. header `xi-api-key: <key>`（服务端/可信环境）。
  2. query `?token=<token>`（**客户端推荐**）：用 API key 先换一个**单次 token**，有效期 **15 分钟**，过期失效。`URLSessionWebSocketTask` 想加自定义 header 要用 `URLRequest`（`request.setValue(key, forHTTPHeaderField: "xi-api-key")`），但浏览器/客户端场景官方推荐走 `?token=`。macOS 端我们可直接用 header（非沙盒、可信），**长会议要注意 token 15min 过期**（见 §12.6 重连）。
- **query 参数**（接在 wss URL 后）：
  - `model_id=scribe_v2_realtime`（**精确字符串待实测确认**，见 §12.8）
  - `language_code=<zh|en|...>`（缺省自动）
  - `audio_format=pcm_16000`（与上行帧的 `sample_rate:16000` 对应）
  - `commit_strategy=manual|vad`（manual=客户端显式发 `commit:true` 才定稿；vad=服务端 VAD 自动断句）
  - `include_timestamps=true`（**必须开**才有词级时间戳，否则 EL 不给 `start/end`，时间轴对齐拿不到，见 §12.6）
  - `keyterms=<逗号分隔术语>`（词汇偏置，可选）
  - `vad_*`（VAD 灵敏度等参数，`commit_strategy=vad` 时生效，**精确键名待实测**）

#### 12.2.2 上行帧（WebSocket 文本帧 + JSON，音频 base64）

ElevenLabs 上行是 **文本帧**，JSON 里音频字段是 base64：

```json
{
  "message_type": "input_audio_chunk",
  "audio_base_64": "<base64 of PCM16 little-endian bytes>",
  "sample_rate": 16000,
  "commit": false
}
```

- `commit: true` 仅在 `commit_strategy=manual` 时用来强制断句/定稿（即本章 `flush()` 与 `finish()` 前的收尾）。
- 帧长建议同其它家 ~50-250ms 一帧（16kHz 下 800-4000 samples）。

#### 12.2.3 下行帧（消息类型）

按 `message_type` 分发：

| message_type | 含义 | 处理 |
|---|---|---|
| `session_started` | 握手完成 | state→ready |
| `partial_transcript` | 中间结果 | 产出 `kind:.partial` 段，仅驱动 UI |
| `committed_transcript` | 定稿（无词级时间戳） | 产出 `kind:.final`；若无 timestamps 则用累积/估算时间（见 §12.6） |
| `committed_transcript_with_timestamps` | 定稿 + 词级时间戳（`include_timestamps=true` 时） | 产出 `kind:.final`，**用 word 的 start/end 填 audioStartTime/audioEndTime**；置信度来自 `logprob`（exp 归一或直接映射，见下） |
| `error` 类 | 错误 | state→failed，触发重连（§12.6） |

- **置信度**：ElevenLabs 词级带 `logprob`，转 `confidence` 用 `exp(logprob)`（落入 0...1），或段级取词均值。**精确字段名/是否每词都有 logprob 待实测**。
- **【硬限制：实时版不支持说话人 diarization】**——diarization 只有**批量版**才有。所以 ElevenLabs 实时引擎产出的所有段 **`speaker = nil`**，`StreamingConfig.enableDiarization` 对它无效（强制忽略）。这是选型上 ElevenLabs 只适合**单人**场景的根因（见 §12.8）。

#### 12.2.4 结束与心跳

- **结束握手**：直接关 socket 即可。`commit_strategy=manual` 时，关闭前先发一帧 `{"message_type":"input_audio_chunk", ..., "commit": true}` 把尾音定稿，再 `task.cancel(with: .normalClosure)`。
- **心跳**：文档未强制 KeepAlive（不像 Deepgram 必须 3-5s）。保守起见可定期发空音频帧或依赖正常推流维持连接。**是否有空闲超时待实测**。
- **定价**：约 **$0.28/h**（待实测核对，见 §12.8）。

#### 12.2.5 actor 收发伪代码（`URLSessionWebSocketTask`）

```swift
// Transcription/CloudStreaming/ElevenLabsStreamingEngine.swift
actor ElevenLabsStreamingEngine: StreamingTranscriptionEngine {
    nonisolated let id = "elevenlabs"
    nonisolated let isLocal = false
    private(set) var state: EngineState = .idle

    private var task: URLSessionWebSocketTask?
    private var commitStrategy = "vad"          // 来自 config
    private var includeTimestamps = true
    private let (segStream, segCont) = AsyncStream<TranscriptSegment>.makeStream()
    nonisolated var segments: AsyncStream<TranscriptSegment> { /* 暴露 segStream */ }

    func connect(config: StreamingConfig) async throws {
        state = .connecting
        var comps = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        comps.queryItems = [
            .init(name: "model_id", value: "scribe_v2_realtime"),
            .init(name: "audio_format", value: "pcm_16000"),
            .init(name: "commit_strategy", value: config.enableDiarization ? "vad" : commitStrategy),
            .init(name: "include_timestamps", value: "true"),
            config.language.map { .init(name: "language_code", value: $0) },
        ].compactMap { $0 }
        var req = URLRequest(url: comps.url!)
        req.setValue(config.apiKey, forHTTPHeaderField: "xi-api-key")   // 或 ?token=
        task = URLSession.shared.webSocketTask(with: req)
        task?.resume()
        startReceiveLoop()                       // 独立 Task：循环 receive()
        // 等待首个 session_started 把 state 置 ready（用 continuation/withCheckedContinuation）
    }

    func push(pcm16: Data) async {
        let payload: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": pcm16.base64EncodedString(),
            "sample_rate": 16000,
            "commit": false,
        ]
        let data = try? JSONSerialization.data(withJSONObject: payload)
        try? await task?.send(.string(String(data: data!, encoding: .utf8)!))
    }

    func flush() async {
        guard commitStrategy == "manual" else { return }   // vad 模式服务端自动断句
        // 发一帧空音频 + commit:true 强制定稿
        let payload: [String: Any] = ["message_type": "input_audio_chunk",
                                      "audio_base_64": "", "sample_rate": 16000, "commit": true]
        let data = try? JSONSerialization.data(withJSONObject: payload)
        try? await task?.send(.string(String(data: data!, encoding: .utf8)!))
    }

    func finish() async {
        if commitStrategy == "manual" { await flush() }
        state = .finishing
        task?.cancel(with: .normalClosure, reason: nil)     // EL 直接关 socket
        state = .closed
    }

    // 接收循环（独立 Task 调用）
    private func handle(text: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = obj["message_type"] as? String else { return }
        switch type {
        case "session_started": state = .ready
        case "partial_transcript":
            segCont.yield(makePartial(from: obj))            // kind:.partial
        case "committed_transcript", "committed_transcript_with_timestamps":
            segCont.yield(makeFinal(from: obj))              // kind:.final + 词级时间戳（如有）
        case "error":
            state = .failed((obj["message"] as? String) ?? "elevenlabs error")
        default: break
        }
    }
}
```

> `makeFinal` 必须在适配层把 EL 词的 `start/end`（秒，相对流开始）+ `accumulatedOffset`（§12.6 重连累加）写进 `audioStartTime/audioEndTime`；`speaker` 恒 `nil`。

---

### 12.3 AssemblyAI Universal-Streaming（Universal-3）

#### 12.3.1 端点与鉴权

- **端点**：`wss://streaming.assemblyai.com/v3/ws`（EU 区：`wss://streaming.eu.assemblyai.com/v3/ws`）。
- **鉴权（query token）**：`?token=<token>`。token 两种来源：
  1. 直接用 **API key** 当 token（简单，可信环境）。
  2. **临时 token**：`GET https://streaming.assemblyai.com/v3/token`，header `Authorization: <key>`，query `expires_in_seconds`（范围 **1-600 秒**）。客户端推荐用临时 token。
- **query 参数**（接在 ws URL 后）：
  - `sample_rate=16000`
  - `encoding=pcm_s16le`（上行是裸 PCM16 字节）
  - `speech_model=universal-streaming-english | universal-streaming-multilingual`（按语言选）
  - `format_turns=true`（开启「格式化版」turn，含标点/数字格式化）
  - `speaker_labels=true`（实时 diarization，AssemblyAI 这块**最完整**）
  - `max_speakers=<N>`（上限说话人数）
  - `end_of_turn_confidence_threshold=<0..1>`（判定 turn 结束的置信阈值）
  - `max_turn_silence`/`min_turn_silence`（毫秒，控制断 turn 的静音时长）

#### 12.3.2 上行帧（裸二进制 PCM16）

AssemblyAI 上行是**裸二进制帧**：直接把 PCM16（小端）字节作为 WebSocket binary message 发送，**无 JSON 包裹、无 base64**。

- 每帧 **50-1000ms**（16kHz 下 800-16000 samples = 1600-32000 bytes）。建议 ~50-200ms 一帧。
- `task.send(.data(pcm16))`。

#### 12.3.3 下行帧（消息类型，核心是 Turn）

按 JSON 顶层 `type` 分发：

| type | 含义 | 处理 |
|---|---|---|
| `Begin` | 会话开始 | state→ready，记录 session id |
| `Turn` | **核心**：一次发言轮 | 见下表字段 |
| `Termination` | 终止确认 | state→closed（`finish()` 在等它） |

`Turn` 关键字段：
- `turn_order`：turn 序号（递增）。
- `end_of_turn`：**`false`=partial（turn 仍在进行）**，**`true`=该 turn 定稿**。这是 partial/final 的判定开关。
- `transcript`：该 turn 当前文本。
- `turn_is_formatted`：是否为格式化版（`format_turns=true` 时，定稿会再发一版 formatted）。
- `speaker_label`：该 turn 的说话人标签（如 `"A"`/`"B"`，`speaker_labels=true` 时）。
- `words[]`：词数组，每个 `{ text, start, end, confidence, speaker }`，**注意 `start`/`end` 单位是毫秒（ms）！** 适配层必须 ÷1000 转秒（§12.6）。

**partial/final 规则**：同一个 `turn_order` 下，先来若干 `end_of_turn:false` 的 partial（UI 整体替换），最后来 `end_of_turn:true` 的 final（落库）。若 `format_turns=true`，定稿可能先来一版未格式化 final、再来一版 `turn_is_formatted:true` 的 final——**以 formatted 版为准落库**（见 §12.5 适配要点）。

#### 12.3.4 控制消息与结束握手

控制消息（文本帧 JSON，顶层 `type`）：
- `UpdateConfiguration`：运行中改配置。
- `ForceEndpoint`：强制结束当前 turn（= 本章 `flush()`）。
- `KeepAlive`：心跳（保活）。
- `Terminate`：请求终止。

- **【硬约定：结束必须发 `{"type":"Terminate"}` 并等 `Termination` 回执】**，否则连接会被服务端在 **3 小时后**自动关闭并**持续计费**！这是 AssemblyAI 最重要的边界——`finish()` 必须正确握手。
- **心跳**：发 `{"type":"KeepAlive"}` 保活（具体空闲超时按文档，**待实测确认是否有强制周期**）。

#### 12.3.5 actor 收发伪代码

```swift
// Transcription/CloudStreaming/AssemblyAIStreamingEngine.swift
actor AssemblyAIStreamingEngine: StreamingTranscriptionEngine {
    nonisolated let id = "assemblyai"
    nonisolated let isLocal = false
    private(set) var state: EngineState = .idle
    private var task: URLSessionWebSocketTask?
    private let (segStream, segCont) = AsyncStream<TranscriptSegment>.makeStream()
    nonisolated var segments: AsyncStream<TranscriptSegment> { /* segStream */ }

    func connect(config: StreamingConfig) async throws {
        state = .connecting
        // 1) 换临时 token（可信环境也可直接用 key）
        let token = try await fetchToken(apiKey: config.apiKey, expiresIn: 480)
        let base = (config.region == "eu") ? "wss://streaming.eu.assemblyai.com/v3/ws"
                                           : "wss://streaming.assemblyai.com/v3/ws"
        var comps = URLComponents(string: base)!
        comps.queryItems = [
            .init(name: "token", value: token),
            .init(name: "sample_rate", value: "16000"),
            .init(name: "encoding", value: "pcm_s16le"),
            .init(name: "speech_model",
                  value: config.language == "en" ? "universal-streaming-english"
                                                  : "universal-streaming-multilingual"),
            .init(name: "format_turns", value: "true"),
            .init(name: "speaker_labels", value: config.enableDiarization ? "true" : "false"),
            config.maxSpeakers.map { .init(name: "max_speakers", value: String($0)) },
        ].compactMap { $0 }
        task = URLSession.shared.webSocketTask(with: comps.url!)
        task?.resume()
        startReceiveLoop()
        // 等 Begin → state=ready
    }

    func push(pcm16: Data) async { try? await task?.send(.data(pcm16)) }   // 裸二进制

    func flush() async {
        try? await task?.send(.string(#"{"type":"ForceEndpoint"}"#))
    }

    func finish() async {
        state = .finishing
        try? await task?.send(.string(#"{"type":"Terminate"}"#))
        // 接收循环收到 Termination 后置 state=.closed 并 task.cancel
    }

    private func handle(text: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "Begin": state = .ready
        case "Turn":
            let endOfTurn = obj["end_of_turn"] as? Bool ?? false
            let formatted = obj["turn_is_formatted"] as? Bool ?? false
            let seg = makeSegment(from: obj, kind: endOfTurn ? .final : .partial,
                                  formatted: formatted)   // words start/end ÷1000 转秒
            segCont.yield(seg)
        case "Termination":
            state = .closed
            task?.cancel(with: .normalClosure, reason: nil)
        default: break
        }
    }
}
```

> `makeSegment` 适配要点：`words[].start/end` 毫秒 ÷1000 → 秒，再 `+ accumulatedOffset`（§12.6）；`speaker_label`/`words[].speaker` 已是 `"A"/"B"` 字符串直接用。`end_of_turn:true` 且 `turn_is_formatted:true` 的 final 落库（同 turn 未格式化版仅供 UI）。

---

### 12.4 Deepgram 流式（nova-3）

#### 12.4.1 端点与鉴权

- **端点**：`wss://api.deepgram.com/v1/listen`。
- **鉴权**：header `Authorization: Token <key>`（用 `URLRequest.setValue("Token \(key)", forHTTPHeaderField: "Authorization")`）。
- **query 参数**：
  - `encoding=linear16`（= PCM16 小端）
  - `sample_rate=16000`
  - `channels=1`
  - `interim_results=true`（开中间结果 = partial）
  - `smart_format=true`（自动标点/数字/格式化）
  - `diarize=true`（说话人区分，整数 speaker id）
  - `model=nova-3`（多语场景再加 `language=multi`；指定单语用 `language=zh`/`en` 等）

#### 12.4.2 上行帧（裸二进制 PCM16）

同 AssemblyAI：上行是**裸二进制帧**，直接发 PCM16 字节，无 JSON、无 base64。`task.send(.data(pcm16))`。

#### 12.4.3 下行帧（消息类型）

按 JSON 顶层 `type` 分发：

| type | 含义 | 处理 |
|---|---|---|
| `Results` | 转录结果（核心） | 见下 |
| `Metadata` | 元数据（含结束确认） | `finish()` 发 CloseStream 后等它 |
| `UtteranceEnd` | 一句结束标记 | 可用于辅助断句（可选） |
| `SpeechStarted` | 检测到语音开始 | 可用于 UI 提示（可选） |

`Results` 关键字段：
- `is_final`：**`false`=interim（partial）**，`true`=定稿候选。
- `speech_final`：该段语音确实结束（比 `is_final` 更强的「这句话说完了」信号）。
- `channel.alternatives[0]`：
  - `transcript`：文本。
  - `confidence`：段置信度（0...1）。
  - `words[]`：每个 `{ word, start, end, confidence, speaker }`，**`start`/`end` 单位是秒（s）！**（与 AssemblyAI 的毫秒不同，见 §12.6），`speaker` 是**整数**（如 `0`/`1`），适配层转 `String`。

**partial/final 规则**：`is_final:false` → partial（UI 替换）；`is_final:true`（尤其配合 `speech_final:true`）→ final（落库）。

#### 12.4.4 控制消息与结束握手

控制消息（**文本帧** JSON）：
- `{"type":"KeepAlive"}`：**心跳，必须每 3-5 秒发一次**，否则 **10 秒**无音频/无心跳连接会被断开。这是 Deepgram 最重要的保活约束——`actor` 内要起一个独立 `Task` 定时发。
- `{"type":"Finalize"}`：强制把当前缓冲吐成 final（= 本章 `flush()`）。
- `{"type":"CloseStream"}`：请求结束，发完**等 `Metadata`** 回执再关。

- **定价**：约 **$0.46/h**（待实测核对，见 §12.8）。
- 迁移成本最低（很多现有产品已接 Deepgram），见 §12.8 选型。

#### 12.4.5 actor 收发伪代码

```swift
// Transcription/CloudStreaming/DeepgramStreamingEngine.swift
actor DeepgramStreamingEngine: StreamingTranscriptionEngine {
    nonisolated let id = "deepgram"
    nonisolated let isLocal = false
    private(set) var state: EngineState = .idle
    private var task: URLSessionWebSocketTask?
    private var keepAliveTask: Task<Void, Never>?
    private let (segStream, segCont) = AsyncStream<TranscriptSegment>.makeStream()
    nonisolated var segments: AsyncStream<TranscriptSegment> { /* segStream */ }

    func connect(config: StreamingConfig) async throws {
        state = .connecting
        var comps = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        comps.queryItems = [
            .init(name: "encoding", value: "linear16"),
            .init(name: "sample_rate", value: "16000"),
            .init(name: "channels", value: "1"),
            .init(name: "interim_results", value: "true"),
            .init(name: "smart_format", value: "true"),
            .init(name: "diarize", value: config.enableDiarization ? "true" : "false"),
            .init(name: "model", value: "nova-3"),
            (config.language == nil ? URLQueryItem(name: "language", value: "multi")
                                    : URLQueryItem(name: "language", value: config.language!)),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("Token \(config.apiKey)", forHTTPHeaderField: "Authorization")
        task = URLSession.shared.webSocketTask(with: req)
        task?.resume()
        startReceiveLoop()
        startKeepAlive()                  // 每 ~4s 发一次 KeepAlive
        state = .ready                    // Deepgram 无显式 Begin，resume 后即可推流
    }

    func push(pcm16: Data) async { try? await task?.send(.data(pcm16)) }

    func flush() async {
        try? await task?.send(.string(#"{"type":"Finalize"}"#))
    }

    func finish() async {
        state = .finishing
        keepAliveTask?.cancel()
        try? await task?.send(.string(#"{"type":"CloseStream"}"#))
        // 接收循环收到 Metadata 后置 state=.closed 并 task.cancel
    }

    private func startKeepAlive() {
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))   // 3-5s 之内，取 4s
                await self?.sendKeepAlive()
            }
        }
    }
    private func sendKeepAlive() async { try? await task?.send(.string(#"{"type":"KeepAlive"}"#)) }

    private func handle(text: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "Results":
            let isFinal = obj["is_final"] as? Bool ?? false
            let seg = makeSegment(from: obj, kind: isFinal ? .final : .partial)  // words start/end 已是秒
            segCont.yield(seg)
        case "Metadata":
            state = .closed
            task?.cancel(with: .normalClosure, reason: nil)
        default: break    // UtteranceEnd / SpeechStarted 可选处理
        }
    }
}
```

> `makeSegment`：`channel.alternatives[0].words[].start/end` 已是秒，直接 `+ accumulatedOffset`；`speaker` 整数 → `String(speaker)`；段 `confidence` 取 `alternatives[0].confidence`。

---

### 12.5 三家 Adapter 与适配要点表

三家引擎都实现 §12.1 的 `StreamingTranscriptionEngine`，差异收敛在「如何封上行帧 / 如何判 partial vs final / 如何 flush / 如何 finish / 如何心跳」。下表是复刻者照着填实现的权威清单：

| 维度 | ElevenLabs Scribe v2 | AssemblyAI Universal-Streaming | Deepgram nova-3 |
|---|---|---|---|
| `push` 上行格式 | **文本帧 JSON**，`audio_base_64` base64 | **裸二进制帧**（PCM16） | **裸二进制帧**（PCM16） |
| partial 判定 | `message_type == "partial_transcript"` | `Turn` 且 `end_of_turn == false` | `Results` 且 `is_final == false` |
| final 判定 | `committed_transcript` / `committed_transcript_with_timestamps` | `Turn` 且 `end_of_turn == true`（取 `turn_is_formatted` 版） | `Results` 且 `is_final == true`（配合 `speech_final`） |
| 词级时间戳 | 仅 `include_timestamps=true`，单位**秒** | `words[].start/end`，单位**毫秒**（÷1000） | `words[].start/end`，单位**秒** |
| speaker | **恒 nil**（实时无 diarization） | `speaker_label` / `words[].speaker`（`"A"/"B"`） | `words[].speaker` 整数 → `String` |
| `flush` | manual 模式发 `commit:true` 空帧；vad 模式 no-op | 发 `{"type":"ForceEndpoint"}` | 发 `{"type":"Finalize"}` |
| `finish` 结束握手 | （manual 先 commit）直接关 socket | **必须发 `{"type":"Terminate"}` 等 `Termination`** | 发 `{"type":"CloseStream"}` 等 `Metadata` |
| 心跳 | 无强制（待实测） | `{"type":"KeepAlive"}`（保活） | **`{"type":"KeepAlive"}` 必须每 3-5s，否则 10s 断** |
| 置信度来源 | 词 `logprob`（exp 归一） | `words[].confidence` | `alternatives[0].confidence` / 词级 |

**共同 Adapter 流程**（伪代码，三家 `makeSegment` 内复用）：

```text
1. 取文本：EL=transcript 字段 / AAI=Turn.transcript / DG=alternatives[0].transcript
2. 取词数组（如有）：归一化每个词的 start/end 到「秒、相对流开始」
     AAI: ms/1000 ；DG: 原样秒 ；EL: 原样秒（需 include_timestamps）
   再统一 += accumulatedOffset（断流重连累加，§12.6）
3. audioStartTime = 首词 start（无词级时间戳则用 streamElapsed 估算，§12.6）
   audioEndTime   = 末词 end（同上）
   duration       = audioEndTime - audioStartTime
4. speaker 归一化：AAI 直接用 "A"/"B"；DG 整数转 String；EL 置 nil
5. confidence：按上表取段级或词均值
6. kind：按上表 partial/final 判定
7. yield TranscriptSegment
```

---

### 12.6 统一适配与时间轴对齐（关键）

这是本章最核心、最容易做错的部分。三家时间单位与起点都不同，必须在**适配层统一**，让云端段、本地段（§9-§11）、录音文件回放（§7）共用一条时间轴。

#### 12.6.1 时间轴归一化：统一为「秒、相对本次流开始」

- **单位不同**：AssemblyAI 词时间戳是**毫秒**，Deepgram 是**秒**，ElevenLabs 需开 `include_timestamps=true` 才给（秒）。适配层把三家**都换算成秒**。
- **起点不同**：各家时间戳都相对「本次 WebSocket 流开始」。但 App 层要的是「相对录音起点」。做法：
  - App 在采集第一帧时记录 `streamStartHostTime`（用 `mach_absolute_time()` / `AVAudioTime` 或 §7 录音管线已有的「录音起点」host time）。
  - 云端引擎建立连接、推第一帧的时刻对齐到这个录音起点（云端流与录音流是同一份采集源，见 §1.3 双路：录音路径 + 转录路径同源）。
  - 因此「相对流开始的秒数」≈「相对录音起点的秒数」，可直接填 §3.2 的 `audio_start_time/audio_end_time`，实现**点击文字跳到对应音频位置**（与 §1.3、§9 的 WhisperKit `TranscriptionSegment.start/end` 语义一致）。

```swift
// 适配层时间换算（签名形态）
struct StreamTimeline {
    let streamStartHostTime: UInt64      // 采集首帧 mach 时间（= 录音相对起点）
    var accumulatedOffset: Double = 0    // 断流重连累加（见 §12.6.4）

    /// 把某家「相对流开始」的秒数，换算成「相对录音起点」的秒数
    func toRecordingRelative(_ secInStream: Double) -> Double { secInStream + accumulatedOffset }
}
```

- **无词级时间戳的兜底**（如 ElevenLabs 未开 timestamps、或某 final 没带 words）：用「自连接以来已推音频的累计时长」`streamElapsed`（= 已推 samples / 16000）作为段的近似 `audioEndTime`，段时长按文本长度/语速估算或用上一段 end 衔接。**这是降级路径，质量不如词级时间戳**，所以 ElevenLabs 建议**务必开 `include_timestamps=true`**（§12.2.1）。

#### 12.6.2 speaker 归一化

统一为 `String?`：
- **AssemblyAI**：`speaker_label` / `words[].speaker` 已是 `"A"`/`"B"`/… 直接用。
- **Deepgram**：`words[].speaker` 是整数（`0`/`1`/…）→ `String(n)`。
- **ElevenLabs**：实时无 diarization → **恒 `nil`**。

> 注意这与本地引擎的 `speaker` 语义不同：本地基线 `speaker` 是 `'mic'`/`'system'`（音频来源，§3.2/§1.1）。云端 diarization 的 speaker 是「说话人身份标签」。两者都落 `transcripts.speaker` 列（TEXT），UI 据 provider 区分展示语义（来源 vs 身份）。**这是设计取舍点，复刻时保持「云端 diarization 段写身份标签字符串」即可，不要强行映射成 mic/system。**

#### 12.6.3 partial 仅驱动 UI，只有 final 落库

- **partial**：`kind == .partial` 的段**不落库**，只推给 UI 即时显示。规则：收到**同一 turn/utterance 的下一个 partial 或对应 final** 时，**整体替换**上一个 partial（不是追加）。UI 层维护「当前活跃 partial 段」，被替换即丢弃。
- **final**：`kind == .final` 的段才经 §3 Repository 写入 `transcripts` 表（映射 text/audio_start_time/audio_end_time/duration/speaker）。AssemblyAI 若 `format_turns=true`，**以 `turn_is_formatted:true` 的 final 落库**（未格式化版仅供 UI 过渡）。
- 这与 §11.7 worker 「文本非空且达阈值才 emit」一致：final 文本为空则不落库；阈值方面云端段一般已带 confidence，可沿用 §11.7 的「Provider 置信度阈值 0.3」过滤（confidence 为 nil 时全收，同 Parakeet=0.0 语义）。

#### 12.6.4 断流重连与时间轴连续性

长会议中 WebSocket 可能断（网络抖动、服务端超时、ElevenLabs token 15min 过期）。重连策略：

```text
重连（指数退避）：
  baseDelay = 0.5s；attempt 从 0 起；delay = min(baseDelay * 2^attempt, 30s)
  state→.failed 触发：等 delay → 重新 connect(config) → 成功则 attempt 归 0，state→.streaming
  期间录音不停（§7 录音路径独立），积压的 PCM 帧在重连成功后继续 push。

时间轴连续性（关键）：
  断流前记录本段流已产出的「最大 audioEndTime（相对流开始秒）」→ maxEndOfStream
  重连成功后：timeline.accumulatedOffset += maxEndOfStream
  新连接里各家时间戳仍从 0 起算（相对新流开始），适配层用 toRecordingRelative 加上 accumulatedOffset，
  保证拼接后的时间轴在整次会议里单调连续（不会回跳到 0）。
  （注意：重连期间积压音频对应的时长也要计入 offset，避免时间轴塌缩；以「已推音频累计时长」校准 offset 更稳。）

ElevenLabs token 刷新（长会议）：
  token 15min 过期。长会议要在 ~12-13min 时提前用 API key 换新 token，
  下次（或主动）重连时用新 token；用 header xi-api-key 直连则无此问题（macOS 非沙盒可直接 header）。
```

> 心跳与重连分工：心跳（Deepgram 必须 3-5s）防的是**空闲断开**；重连防的是**已断**。两者都要。Deepgram 心跳 `Task` 在 `finish()`/断开时务必 `cancel()`，避免对已关连接发帧。

---

### 12.7 API key 存储（Keychain，复用 transcript_settings 列）

与奠基 §2.6/§4.5 一致：API key **只进 Keychain**，`transcript_settings` 的 `*ApiKey` 列保留兼容（运行时不写真实 key）。

- Keychain 项：`kSecClassGenericPassword`，`kSecAttrService = "MyMeeting"`，`kSecAttrAccount = "<provider>"`（`"elevenlabs"`/`"assemblyai"`/`"deepgram"`），`kSecAttrAccessibleWhenUnlocked`，先删后加 = upsert。
- 列映射（`transcript_settings`，见 §3.1）：
  - `elevenlabs` → `elevenLabsApiKey`（专列）
  - `deepgram`   → `deepgramApiKey`（专列）
  - `assemblyai` → **无专列**：约定复用 `whisperApiKey`（或在 §22 设置模型里扩展一列）；**复刻时统一从 Keychain 读，DB 列仅作存在性标记**，所以无专列不影响运行——`SettingsRepository.apiKey(for: "assemblyai")` 直接读 Keychain `account="assemblyai"`。
- `StreamingConfig.apiKey` 由 `TranscriptionService` 在 `connect` 前从 `SettingsRepository.apiKey(for: provider)`（→ Keychain）取得，读不到则抛错（云端引擎无 key 不可用）。

---

### 12.8 云端流式服务对比表 + 选型结论

#### 12.8.1 对比表

| 维度 | ElevenLabs Scribe v2 Realtime | AssemblyAI Universal-Streaming (Universal-3) | Deepgram nova-3 |
|---|---|---|---|
| 端点 | `wss://api.elevenlabs.io/v1/speech-to-text/realtime`（us/eu/in 区域变体） | `wss://streaming.assemblyai.com/v3/ws`（EU `streaming.eu`） | `wss://api.deepgram.com/v1/listen` |
| 鉴权 | header `xi-api-key` 或 query `?token=`（单次 token，15min 过期） | query `?token=`（= API key 或临时 token：`GET /v3/token`，header `Authorization`，`expires_in_seconds` 1-600） | header `Authorization: Token <key>` |
| 音频上行 | **文本帧 + base64**（`audio_base_64`） | **裸二进制**（PCM16） | **裸二进制**（PCM16） |
| 中间结果（partial） | `partial_transcript` | `Turn.end_of_turn=false` | `Results.is_final=false`（`interim_results=true`） |
| 词时间戳 | 需 `include_timestamps=true`（秒） | `words[].start/end`（**毫秒**） | `words[].start/end`（**秒**） |
| 实时说话人 diarization | **不支持**（仅批量版有） | **最完整**（`speaker_labels`/`max_speakers`/turn 协议） | 支持（`diarize=true`，整数 speaker） |
| 语言 | 多语（**精确语言数待实测**） | english / multilingual 两个模型 | `nova-3` 多语（`language=multi`） |
| 结束握手 | 直接关 socket（manual 先 `commit:true`） | **必须 `Terminate` 等 `Termination`**（否则 3h 后自动关并计费） | `CloseStream` 等 `Metadata` |
| 心跳 | 无强制（待实测） | `KeepAlive`（保活） | **`KeepAlive` 必须 3-5s，否则 10s 断** |
| 定价（约，待实测） | **~$0.28/h** | **$0.15/h（最便宜）** | **~$0.46/h** |
| 适用场景 | **单人**（实时无 speaker） | **会议多人首选**（diarization 完整 + turn 协议 + 最便宜） | 迁移成本低（生态成熟，很多产品已接） |

#### 12.8.2 选型结论

- **会议（多人）**：首选 **AssemblyAI**——实时 diarization 最完整、有清晰的 turn 协议（`end_of_turn`/`turn_order`/`turn_is_formatted`）、且**单价最便宜（$0.15/h）**。或选 **Deepgram**（若团队已有 Deepgram 集成/迁移成本低）。
- **单人**（访谈、口述、单声道）：**ElevenLabs** 适合——实时虽无 speaker（单人不需要），但本身转录质量好；注意 token 15min 过期对长会议的影响（§12.6.4）。
- 默认推荐：会议产品场景把 `transcript_settings.provider` 默认指向 **AssemblyAI**（多人 + 便宜），ElevenLabs/Deepgram 作可切换备选。

#### 12.8.3 待实测项（标注，复刻时用 Xcode + 真实账号核对）

1. **ElevenLabs `model_id` 精确字符串**：本章用 `scribe_v2_realtime`，需用真实账号核对端点接受的精确值。
2. **ElevenLabs 区域 URL 精确形态**（us/eu/in 是子域还是 query 待确认）、**支持语言数**、**`vad_*` 精确键名**、**词级 `logprob` 字段名/是否每词都有**、**是否有空闲超时**。
3. **三家定价**（$0.28 / $0.15 / $0.46 per hour）需按当前官方价目核对（可能随时间变动）。
4. **AssemblyAI / Deepgram 心跳强制周期与空闲超时**的精确秒数（Deepgram 10s 断/3-5s 心跳较确定；AAI 待核）。
5. **AssemblyAI `assemblyai` 无 `transcript_settings` 专列**：本章约定复用 `whisperApiKey`/Keychain，若 §22 设置 UI 要持久化标记，可在后续迁移加专列（不影响运行时，因 key 实际只在 Keychain）。
6. **URLSessionWebSocketTask 自定义 header**：Deepgram/ElevenLabs 用 header 鉴权需经 `URLRequest`；确认 `webSocketTask(with: URLRequest)` 在 macOS 26 正确携带自定义 header（标准行为，但 WS 握手 header 偶有平台差异）。
