## 15. 摘要处理服务（分块·结构化·聚合·状态）

本章描述把一段会议转录文本（transcript）变成结构化会议纪要（meeting notes）的**完整应用内服务**。原项目这部分横跨两个 Python 文件：`backend/app/main.py`（FastAPI HTTP 层：端点、Pydantic 模型、`SummaryProcessor` 封装、后台任务、结果聚合、状态轮询）与 `backend/app/transcript_processor.py`（`TranscriptProcessor`：provider 选择、API key 解析、分块、逐块调 LLM、结构化输出）。

**Swift 版把这两层【并入应用内服务】，彻底删除 HTTP**：不再有 FastAPI/uvicorn 进程、不再监听 `0.0.0.0:5167`、不再有 CORS、不再有 `BackgroundTasks` 调度、不再有跨进程轮询。原来"前端轮询后端 HTTP 端点"的交互坍缩为"UI 调 `MeetingService`/`SummaryService` 的 `async` 方法 + 观察 `@Observable` 状态"。原来后端两个 `DatabaseManager` 实例、模块级 `processor` 单例、`load_dotenv()`、扁平导入等装配细节全部消失——持久化统一走 §3 的单一 GRDB Repository。

> 本章的"行为契约"价值在于：**业务规则、魔法常量、数据形状、状态机、聚合算法、边界处理、报错文案**必须 1:1 保留；只把"用什么技术执行"换成 Swift 原生等价物。具体 LLM 客户端实现（Anthropic/OpenAI/Groq/OpenRouter/Ollama/Gemini/built-in MLX 的 HTTP/SSE 细节、结构化强制、Keychain 取 key）属 §14（云端 provider）与 §13（本地 MLX built-in AI、模板系统）；本章只描述"分块→分发→逐块→聚合→落状态"的编排骨架，调 provider 处给出协议级签名，落库处调 §3 的 Repository。

### 15.1 服务边界与文件布局

原"API 层只做参数校验、调度、聚合、HTTP 语义封装，不直接读写 DB 或调 LLM；具体 SQL 在 db.py、LLM 调用在 transcript_processor.py"的分层，在 Swift 版重新落位为：

```
MyMeeting/Summary/
├── SummaryService.swift        # 本章主体：分块清洗 + provider 分发 + 逐块循环 + 聚合 + 状态机编排
├── MeetingService.swift        # 原会议 CRUD/配置端点 → 直接调 §3 Repository 的 async 门面
├── SummaryModels.swift         # Codable 请求/响应模型（原 Pydantic 模型转写，见 15.3）
├── Providers/                  # SummaryProvider 协议 + 各云端实现（§14）
├── Templates/                  # 内置摘要模板 JSON（§13）
└── BuiltInAI/                  # MLX 本地 LLM（§13）
```

职责划分（与原文对齐）：

- `SummaryService`（actor 或 `Sendable` 服务）= 原 `SummaryProcessor`（参数清洗）+ `TranscriptProcessor`（分块/逐块/结构化）+ `main.py` 后台任务（聚合/状态落库）的合并体。它**不直接写 SQL**，落库经 §3 的 `SummaryRepository`/`TranscriptChunkRepository`/`MeetingRepository`；它**不实现具体 HTTP/SSE**，调 LLM 经 `SummaryProvider` 协议（§14）/built-in MLX（§13）。
- `MeetingService`（`Sendable` 门面）= 原 main.py 里"会议管理类 + 配置类"端点的并入体。每个原 HTTP 端点变成一个 `async` 方法，**逐个保留输入输出契约与状态码语义**，内部直接调 §3 Repository。无鉴权（原服务也无 API 鉴权）。
- 原"进程内两个 `DatabaseManager`（`db` 与 `processor.db`）指向同一 SQLite 文件"的细节**不复刻**：Swift 版只有一个 `DatabasePool`（§3），所有 Repository 共享，无需区分。
- 原 `SummaryProcessor.cleanup()` → `TranscriptProcessor.cleanup()`（关闭活跃 Ollama 客户端）在 Swift 版由 `URLSession` 的连接管理 + `Task` 取消接管，无需手动维护 `active_clients` 列表（见 15.10）。

> 删除/替换说明（一句带过）：FastAPI、uvicorn、CORSMiddleware、`@app.on_event("shutdown")`、`multiprocessing.freeze_support()`、`load_dotenv()`、`backend/.env`/`temp.env`、`backend/debug_cors.py`、扁平导入约定、Swagger/ReDoc/openapi.json、pydantic-ai（`Agent`/`AnthropicModel`/`GroqModel`/`OpenAIModel`/各 `*Provider`）、`aiosqlite`、`ollama` Python 库（`AsyncClient`/`chat`）、`pydantic.BaseModel`——全部不存在。结构化输出不靠 pydantic-ai 的 `result_type`，靠 §3.3 的 `Codable` + `JSONDecoder` 收口（见 15.7）。

### 15.2 公开接口总览（原端点 → async 方法映射）

原服务暴露 15 个 HTTP 端点（无鉴权）。下表把每个端点映射到 Swift 服务方法，逐个保留契约（详细行为见后续小节）。原 HTTP 状态码语义用返回值/`enum`/`throws` 表达。

| 原端点 | 方法 | Swift 方法（签名形态） | 返回/错误语义 |
|---|---|---|---|
| GET `/get-meetings` | `MeetingService.getMeetings()` | `async throws -> [MeetingResponse]` | 直接调 `MeetingRepository.getMeetings()` 映射为 id+title |
| GET `/get-meeting/{meeting_id}` | `MeetingService.getMeeting(id:)` | `async throws -> MeetingDetailsResponse` | 不存在抛 `SummaryServiceError.meetingNotFound`（原 404） |
| POST `/save-meeting-title` | `MeetingService.saveMeetingTitle(meetingID:title:)` | `async throws` | 调 `updateMeetingTitle` |
| POST `/delete-meeting` | `MeetingService.deleteMeeting(meetingID:)` | `async throws` | `deleteMeeting` 返回 false 时抛 `.deleteFailed`（原 500） |
| POST `/process-transcript` | `SummaryService.process(_:)` | `async throws -> String` | 返回 `process_id`，后台 `Task` 跑摘要（见 15.6） |
| GET `/get-summary/{meeting_id}` | `SummaryService.summary(meetingID:)` | `async throws -> SummaryStatus` | 状态机 `enum`（200/202/400/404 → case，见 15.7.2） |
| POST `/save-transcript` | `MeetingService.saveTranscript(_:)` | `async throws -> SaveTranscriptResult` | 返回新建 `meeting_id`（见 15.8） |
| GET `/get-model-config` | `MeetingService.getModelConfig()` | `async throws -> ModelConfig?` | 合并 Keychain 里的 apiKey（见 15.9） |
| POST `/save-model-config` | `MeetingService.saveModelConfig(_:)` | `async throws` | 写 settings + Keychain |
| GET `/get-transcript-config` | `MeetingService.getTranscriptConfig()` | `async throws -> TranscriptConfig` | 同上，转写侧 |
| POST `/save-transcript-config` | `MeetingService.saveTranscriptConfig(_:)` | `async throws` | 只传 provider+model |
| POST `/get-api-key` | `MeetingService.apiKey(provider:)` | `async throws -> String?` | 直接返回字符串或 nil（实从 Keychain） |
| POST `/get-transcript-api-key` | `MeetingService.transcriptAPIKey(provider:)` | `async throws -> String?` | 同上，转写侧 |
| POST `/save-meeting-summary` | `MeetingService.saveMeetingSummary(meetingID:summary:)` | `async throws` | 人工编辑后保存；不存在抛 `.meetingNotFound`（原 404） |
| POST `/search-transcripts` | `MeetingService.searchTranscripts(query:)` | `async throws -> [TranscriptSearchResult]` | FTS5（§3.5） |

> 说明：原文档提到的过时端点 `/upload-transcript`（multipart 文件上传）**不实现**（原真实代码里也没有）。原 `/get-summary` 路径参数是 `{meeting_id}` 不是 `{process_id}`，照此。

下游 UI 交互的核心闭环从"`POST /process-transcript` → 轮询 `GET /get-summary` 直到 completed/error"变为"`await summaryService.process(...)` 拿 `process_id` → 观察 `@Observable` 状态或 `await summaryService.summary(meetingID:)`"（见 15.6/15.11）。

### 15.3 请求/响应数据模型（Pydantic → Swift Codable）

原 Pydantic `BaseModel` 全部转写为 Swift `Codable` struct。**字段名照搬**，包括有意保留的 camelCase（`whisperModel`/`apiKey`）——这些键名前端/UI 按精确名匹配，不要"规范化"成 snake_case。这些是面向 UI/外部的瞬时传输类型，与 §3.2 的 GRDB Record（落库类型）是两套，不要混用。

```swift
// 对应原 Transcript（注意 text/audio_start_time 等 snake_case 来自原 JSON 形状）
struct TranscriptDTO: Codable, Sendable {
    var id: String
    var text: String
    var timestamp: String
    var audioStartTime: Double?     // CodingKeys: audio_start_time
    var audioEndTime: Double?       // CodingKeys: audio_end_time
    var duration: Double?
}

// 原 MeetingResponse（列表项，只含 id+title）
struct MeetingResponse: Codable, Sendable {
    var id: String
    var title: String
}

// 原 MeetingDetailsResponse
struct MeetingDetailsResponse: Codable, Sendable {
    var id: String
    var title: String
    var createdAt: String           // created_at
    var updatedAt: String           // updated_at
    var transcripts: [TranscriptDTO]
}

// 原 MeetingTitleUpdate
struct MeetingTitleUpdate: Codable, Sendable {
    var meetingID: String           // meeting_id
    var title: String
}

// 原 DeleteMeetingRequest
struct DeleteMeetingRequest: Codable, Sendable { var meetingID: String }  // meeting_id

// 原 SaveTranscriptRequest
struct SaveTranscriptRequest: Codable, Sendable {
    var meetingTitle: String        // meeting_title
    var transcripts: [TranscriptDTO]
    var folderPath: String?         // folder_path（新文件夹结构）
}

// 原 SaveModelConfigRequest（whisperModel/apiKey 保持 camelCase，前端直接以此键发 JSON）
struct SaveModelConfigRequest: Codable, Sendable {
    var provider: String
    var model: String
    var whisperModel: String        // 驼峰，不要改 whisper_model
    var apiKey: String?             // 驼峰
}

// 原 SaveTranscriptConfigRequest（无 whisperModel）
struct SaveTranscriptConfigRequest: Codable, Sendable {
    var provider: String
    var model: String
    var apiKey: String?
}

// 原 TranscriptRequest（process-transcript 入参，含分块默认值与默认 prompt）
struct TranscriptRequest: Codable, Sendable {
    var text: String
    var model: String               // provider 标识：'claude'|'ollama'|'groq'|'openai'|'openrouter'|'gemini'|...
    var modelName: String           // model_name：具体模型名
    var meetingID: String           // meeting_id
    var chunkSize: Int = 5000       // chunk_size，默认 5000
    var overlap: Int = 1000         // 默认 1000
    var customPrompt: String = "Generate a summary of the meeting transcript."  // custom_prompt，默认文案照搬
}

// 原 GetApiKeyRequest
struct GetApiKeyRequest: Codable, Sendable { var provider: String }

// 原 MeetingSummaryUpdate（人工编辑后保存；summary 是任意结构 JSON）
struct MeetingSummaryUpdate: Codable, Sendable {
    var meetingID: String           // meeting_id
    var summary: AggregatedSummaryJSON   // 原 dict；用 §15.5 的聚合结构或 [String: AnyCodable]
}

// 原 SearchRequest
struct SearchRequest: Codable, Sendable { var query: String }

// 原 /get-model-config 响应（含合并进来的 apiKey）
struct ModelConfig: Codable, Sendable {
    var provider: String
    var model: String
    var whisperModel: String
    var apiKey: String?             // 运行时从 Keychain 合并，nil 表示未配置
    var ollamaEndpoint: String?     // M4
}
```

> CodingKeys 约定：上面注释里写出的 snake_case（`audio_start_time`/`created_at`/`meeting_id`/`meeting_title`/`folder_path`/`model_name`/`chunk_size`/`custom_prompt`）通过每个类型的 `CodingKeys` 或 `JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase` 映射；而 `whisperModel`/`apiKey` 这两个**保持 camelCase 原样**（不参与 snake_case 转换），与原 Pydantic 字段一致。若用全局 `.convertFromSnakeCase`，需对这两个字段显式 `CodingKeys` 覆盖。

`SummaryResponse`（每个 chunk 的 LLM 结构化输出契约）与 `Block`/`Section`/`MeetingNotes`/`People`/`BlockType` 见奠基 §3.3，本章直接复用，不重复定义。其键名（PascalCase 的 `MeetingName`/`SessionSummary`/`People` 等）大小写拼写不可改，`Block.type` 仅 `text|bullet|heading1|heading2` 四值（奠基铁律 #8）。

### 15.4 参数清洗算法（原 SummaryProcessor 两级校验，照搬）

原 `SummaryProcessor.process_transcript` 是个薄封装，在分块前做防御性参数清洗（魔法常量与边界）。Swift 版作为 `SummaryService.process(...)` 进入分块前的**第一级校验**（第二级在分块函数内，见 15.5）。逐条照搬（奠基 §3.4）：

```
sanitize(text, chunkSize, overlap):
  1. text 去空白后为空 → throw SummaryServiceError.emptyTranscript("Empty transcript text provided")
  2. chunkSize <= 0     → throw SummaryServiceError.invalidParam("chunk_size must be positive")
  3. overlap < 0        → throw SummaryServiceError.invalidParam("overlap must be non-negative")
  4. overlap >= chunkSize → overlap = chunkSize - 1          // 保证 overlap 严格小于 chunkSize
  5. step = chunkSize - overlap
     if step <= 0 → chunkSize = overlap + 1                  // 保证步进为正，避免死循环
  6. 返回清洗后的 (chunkSize, overlap)，继续走分块
```

报错文案 `"Empty transcript text provided"`/`"chunk_size must be positive"`/`"overlap must be non-negative"` 原样保留。这一级校验在调 provider、分块之前完成；它与 15.5 分块函数内的二次防御（魔法常量 100）配合，构成两层保护。

### 15.5 分块与 provider 分发（原 transcript_processor.py 前半段）

`SummaryService` 的核心入口（签名形态）：

```swift
actor SummaryService {
    // 注入：各 Repository（§3）、SummaryProvider 工厂（§14）、built-in MLX（§13）
    let summaryRepo: SummaryRepository
    let chunkRepo: TranscriptChunkRepository
    let meetingRepo: MeetingRepository
    let settingsRepo: SettingsRepository
    let providerRegistry: ProviderRegistry      // 见 §14

    // 等价原 TranscriptProcessor.process_transcript：返回 (chunk 数, 每块 JSON 字符串列表)
    func runChunks(text: String, model: String, modelName: String,
                   chunkSize: Int, overlap: Int, customPrompt: String)
        async throws -> (numChunks: Int, allJSONData: [String])
}
```

**provider 选择 + API key 解析**（伪代码，描述"做什么"；具体客户端在 §14）：

```
selectProvider(model, modelName) -> (provider: SummaryProvider, chunkSize, overlap):
  switch model {
  case "claude":
      key = try await settingsRepo.getApiKey("claude")        // 实从 Keychain（§3.4.5 映射 anthropicApiKey）
      guard let key, !key.isEmpty else
          throw .apiKeyMissing("ANTHROPIC_API_KEY environment variable not set")   // 报错文案照搬原措辞
      provider = AnthropicProvider(apiKey: key)               // §14

  case "ollama":
      endpoint = settings.ollamaEndpoint ?? env("OLLAMA_HOST") ?? "http://localhost:11434"
      provider = OllamaProvider(baseURL: endpoint + "/v1")    // §14；Ollama 不读 key
      // 按模型名覆盖分块参数（重要副作用，魔法常量照搬）：
      if modelName.lowercased().hasPrefix("phi4") || modelName.lowercased().hasPrefix("llama") {
          chunkSize = 10000; overlap = 1000
      } else {
          chunkSize = 30000; overlap = 1000
      }

  case "groq":
      key = try await settingsRepo.getApiKey("groq")          // settings.groqApiKey
      guard let key, !key.isEmpty else throw .apiKeyMissing("GROQ_API_KEY environment variable not set")
      provider = OpenAICompatibleProvider(baseURL: "https://api.groq.com/openai/v1", apiKey: key)  // §14

  case "openai":
      key = try await settingsRepo.getApiKey("openai")        // settings.openaiApiKey
      guard let key, !key.isEmpty else throw .apiKeyMissing("OPENAI_API_KEY environment variable not set")
      provider = OpenAIProvider(apiKey: key)                  // §14

  // —— 以下为 Swift 版扩展 provider（§3.5/§14），保持同样"取 key→无 key 抛错"模式 ——
  case "openrouter": key=settings.openRouterApiKey;  无则抛错; provider = OpenAICompatibleProvider(baseURL:"https://openrouter.ai/api/v1", apiKey:key)
  case "gemini":     key=settings.geminiApiKey;      无则抛错; provider = GeminiProvider(apiKey:key)
  case "custom-openai": cfg=getCustomOpenAIConfig(); provider = OpenAICompatibleProvider(baseURL: cfg.endpoint, apiKey: cfg.apiKey)
  case "builtin-ai": provider = BuiltInMLXProvider()          // §13，进程内 MLX，无 key

  default:
      throw .unsupportedProvider("Unsupported model provider: \(model)")   // 文案照搬
  }
```

要点与边界（照搬原文）：

- 合法 `model`（provider）核心四值 `'claude'|'ollama'|'groq'|'openai'`，Swift 版另加 `'openrouter'|'gemini'|'custom-openai'|'builtin-ai'`（§3.5）；其它一律抛 `"Unsupported model provider: ..."`。
- 三个云端核心 provider 的 API key 经 `settingsRepo.getApiKey(provider)` 读取（实际从 Keychain，§3.4.5/§14），读不到时按各自原报错文案抛错（**`"ANTHROPIC_API_KEY environment variable not set"` 等措辞与实现不一致是原文有意保留的细节，照抄**）。
- **Ollama 不读 key**，但会按模型名前缀**强制覆盖**调用方传入的 `chunkSize`/`overlap`（phi4/llama → 10000/1000，其它本地模型 → 30000/1000）。这是关键副作用：调用方给的分块参数对 Ollama 无效。原因是本地模型上下文窗口差异大、推理慢，用更大 chunk 减少调用次数。
- 原 Ollama "两处 `OLLAMA_HOST` 默认值不同"（`process_transcript` 用 `http://localhost:11434`，`chat_ollama_model` 用 `http://127.0.0.1:11434`）这一历史差异在 Swift 版统一由 `OllamaProvider` 一处管理（§14），无需复刻两处不一致；优先用 `settings.ollamaEndpoint`（M4 字段）。
- 原 pydantic-ai `Agent(llm, result_type=SummaryResponse, result_retries=2)` 的"结构化结果校验失败最多重试 2 次"语义保留：Swift 版用 `JSONDecoder().decode(SummaryResponse.self,...)` 收口，解码失败=校验失败，最多重试 2 次（见 15.7、奠基 §3.3）。原"为保持行为一致，Ollama 分支仍构造一个没真正用于 `agent.run` 的 `OpenAIModel` 包装"的细节**不复刻**（那是 pydantic-ai 的历史包袱，无业务意义）。

**分块算法**（字符级滑动窗口，二次防御，奠基 §3.4）：

```
chunk(text, chunkSize, overlap) -> [String]:
  step = chunkSize - overlap
  if step <= 0:                                  // 防御：overlap >= chunkSize 会死循环
      overlap = max(0, chunkSize - 100)          // 魔法常量 100：保证 step 至少 100
      step = chunkSize - overlap
  let chars = Array(text)                         // Swift String 是 Unicode，转 [Character] 按"字符长度"切
  chunks = stride(from: 0, to: chars.count, by: step).map { i in
      String(chars[i ..< min(i + chunkSize, chars.count)])
  }
  numChunks = chunks.count
```

- 纯按字符长度的滑动窗口（不是 token、不是句子）。窗口宽 `chunkSize`，步长 `step = chunkSize - overlap`，相邻块重叠 `overlap` 个字符，保留跨块上下文。
- 魔法常量 `100`：当 overlap 仍非法（≥ chunkSize）时，把 overlap 收敛到 `chunkSize - 100`，保证 step 至少为 100。
- 这是**第二级防御**（15.4 是第一级）；二者皆保留。
- **Swift 字符串注意**：`String` 是 Unicode，必须按 `Character`（转 `[Character]`）或 `String.Index` 切，不能按 UTF-8 字节，保持与"按字符长度"语义一致（奠基 §3.4）。

### 15.6 后台触发与 process 落库（原 /process-transcript + BackgroundTasks）

原 `POST /process-transcript` 同步快速返回、真正处理放进 `BackgroundTasks`。Swift 版用 `Task`（结构化并发）替代，**无 HTTP**：

```swift
// 等价原 process_transcript_api（同步部分）
func process(_ req: TranscriptRequest) async throws -> String {
    // 同步部分（调用线程内，与原顺序一致）：
    // 1. 在 DB 创建/重置 process 记录（状态 'PENDING'），原 create_process
    try await summaryRepo.createOrResetProcess(meetingID: req.meetingID)   // §3.4.3
    let processID = req.meetingID            // 见下方"process_id 语义"说明

    // 2. 落库本次待处理的原始 transcript 与分块参数，原 save_transcript（后端整段版）
    try await chunkRepo.saveTranscriptData(meetingID: req.meetingID, text: req.text,
        model: req.model, modelName: req.modelName,
        chunkSize: req.chunkSize, overlap: req.overlap)                    // §3.4.4（含 10MB 上限校验）

    // 3. 触发后台摘要任务（替代 background_tasks.add_task）
    let task = Task.detached(priority: .userInitiated) { [self] in
        await self.processBackground(processID: processID, req: req, customPrompt: req.customPrompt)
    }
    backgroundTasks[req.meetingID] = task     // 记录以便 cancel（见 15.11）

    // 4. 立即返回（原 {"message":"Processing started","process_id": process_id}）
    return processID
}
```

> **process_id 语义说明**：原后端 `create_process` 返回一个独立的 process_id（uuid），但 `/get-summary` 又按 `meeting_id` 查询，且 `summary_processes` 主键就是 `meeting_id`（一会议一摘要进程，§3.1）。Swift 版 §3.4.3 的 `createOrResetProcess(meetingID:)` 不单独返回 uuid——**直接用 `meeting_id` 作为 process 标识**（一对一），原"返回 process_id"的契约用 `meeting_id` 满足。若需对外暴露一个独立 token，可生成 `UUID().uuidString` 并随 process 记录的 `metadata` 存（非必需）。后台任务全程用 `meeting_id` 定位记录。
> 同步部分任意一步抛错 → 由调用方 UI 捕获展示（原 500）。后台任务的错误只落 DB + 日志（原"后台任务无 HTTP 上下文"，照搬，见 15.7.1）。

**后台任务核心逻辑** `processBackground`（原 `process_transcript_background`，含边界与魔法常量，照搬）：

```
processBackground(processID, req, customPrompt):
  do {
    1. 早期校验：req.text 去空白为空 → throw .emptyTranscript("Empty transcript text provided")

    2. 云厂商 API key 校验（在真正分块前）：
       if req.model in {"claude","groq","openai"}:
           key = try await settingsRepo.getApiKey(req.model)
           if key 为空 → throw .apiKeyMissing("\(显示名) API key not configured. Please set your API key in the model settings.")
           显示名映射: ["claude":"Anthropic", "groq":"Groq", "openai":"OpenAI"]
       // Swift 扩展 provider（openrouter/gemini/custom-openai）同样在此做 key 存在性校验，文案套用同一模板

    3. (numChunks, allJSONData) = try await runChunks(           // 15.4 清洗 → 15.5 分块/分发 → 15.7 逐块
           text: req.text, model: req.model, modelName: req.modelName,
           chunkSize: req.chunkSize, overlap: req.overlap, customPrompt: customPrompt)

    4. final = 聚合(allJSONData)                                  // 15.5 节聚合算法

    5. if !final.MeetingName.isEmpty:
           try await meetingRepo.updateMeetingName(id: req.meetingID, newTitle: final.MeetingName)

    6. 结果落库：
       if !allJSONData.isEmpty:
           try await summaryRepo.updateProcessCompleted(meetingID: req.meetingID,
               result: final, chunkCount: numChunks, processingTime: 耗时)        // status='completed'，清空备份
       else:
           errorMsg = "Summary generation failed: No chunks were processed successfully. Check logs for specific errors."
           try await summaryRepo.updateProcessFailed(meetingID: req.meetingID, error: errorMsg)  // status='failed'
  }
  catch let e as ValueError-类(.emptyTranscript/.apiKeyMissing/.invalidParam/.unsupportedProvider):
       // 配置/校验类错误
       try? await summaryRepo.updateProcessFailed(meetingID: req.meetingID, error: e.message)
  catch {
       // 其它错误
       try? await summaryRepo.updateProcessFailed(meetingID: req.meetingID, error: "Processing error: \(error)")
  }
  // 注：上面两个 catch 内若 updateProcessFailed 自身再抛错，仅 logger.error，不再上抛（后台任务无 UI 上下文）
```

魔法文案照搬：`"Summary generation failed: No chunks were processed successfully. Check logs for specific errors."`、`"Processing error: ..."`、`"... API key not configured. Please set your API key in the model settings."`、显示名映射 `claude→Anthropic / groq→Groq / openai→OpenAI`。

> **result_backup 重生成保护**（§3.4.3）：`createOrResetProcess` 在第 1 步已把旧 `result` 拷进 `result_backup`、状态置 `'PENDING'`；本任务**成功** → `updateProcessCompleted` 清空备份并落新结果；**失败** → `updateProcessFailed` 用 `COALESCE(result_backup, result)` 把旧摘要还原回 `result` 再清空备份。保证"重生成失败不丢用户原有摘要"。这是 Swift 版相对原后端的增强（原后端无备份），由 §3 落地，本章只需正确调用对应 Repository 方法。

### 15.7 逐块摘要循环与聚合

#### 15.7.1 逐块循环（原 transcript_processor.py 后半段）

`runChunks` 内对每个 chunk 调 provider，单块容错（照搬）：

```
runChunks(...):
  (chunkSize, overlap) = sanitize(text, chunkSize, overlap)          // 15.4
  (provider, chunkSize, overlap) = selectProvider(model, modelName)  // 15.5（Ollama 在此覆盖分块）
  chunks = chunk(text, chunkSize, overlap)                           // 15.5
  var allJSONData: [String] = []

  for chunk in chunks {
    do {
      let resp: SummaryResponse = try await provider.generateNotes(    // §14：内部带"结构化校验失败重试 2 次"
          modelName: modelName, prompt: buildPrompt(chunk, customPrompt), schema: SummaryResponse.self)
      allJSONData.append(JSONString(of: resp))                        // 单重 JSON 编码收集（奠基 §3.3）
    } catch {
      logger.error("chunk failed: \(error)")                          // 单块失败只记录跳过，不中断整体
      continue
    }
  }
  return (chunks.count, allJSONData)
```

关键边界（照搬原文）：

- **单块容错**：每个 chunk 独立 `do/catch`，某块失败只记日志跳过，不影响其它块。最终 `allJSONData` 长度可能小于 `numChunks`。
- **结构化强制 = `Codable` 收口**：原 pydantic-ai 的 `result_type=SummaryResponse` + `result_retries=2`，Swift 版由 `provider.generateNotes(...)` 内部实现"约束输出 + `JSONDecoder().decode(SummaryResponse.self)` + 解码失败最多重试 2 次"（云端：OpenAI/Groq/OpenRouter 用 `response_format: json_schema(strict)`；Anthropic 用 `output_config.format` 或 tool_use 回退；Ollama 用 `format=<schema>`；MLX built-in 用 MLXStructured 约束解码）。返回类型统一为 `SummaryResponse`，**不需要原代码里的 `.data` 双形态兼容**（那是 pydantic-ai 版本差异，Swift 无此包袱）。
- **流式**：仅 Ollama 路径流式（NDJSON，累积成完整字符串后一次性解码，§14）；云端 provider 非流式（一次拿完整结果）。原"Ollama 提示放 `role:'system'` 消息、云端放用户消息"的差异由各 provider 实现保留（见 15.7.3）。
- **无显式超时**：原文件不设任何调用超时，依赖各客户端默认。Swift 版用 `URLSession` 默认超时，**不自行加超时逻辑**（§14）。
- **唯一重试**：仅结构化校验失败重试 2 次；无网络错误/限流重试（照搬）。

#### 15.7.2 聚合算法（原 main.py 后台任务的 final_summary 构建，照搬）

LLM 对每个 chunk 各产出一份 `SummaryResponse`；后台任务把多个块的同名分区 `blocks` 合并，并镜像维护一份扁平 `MeetingNotes.sections`。这是原文最有价值、最易写错的部分，**逐条照搬**。

聚合容器 `final_summary` 的固定骨架（字段名/结构必须一致；注意**没有** `OtherImportantPoints` 与 `ClosingRemarks`，那两个在原文里是被注释掉的，当前不含）：

```json
{
  "MeetingName": "",
  "People": {"title": "People", "blocks": []},
  "SessionSummary": {"title": "Session Summary", "blocks": []},
  "CriticalDeadlines": {"title": "Critical Deadlines", "blocks": []},
  "KeyItemsDecisions": {"title": "Key Items & Decisions", "blocks": []},
  "ImmediateActionItems": {"title": "Immediate Action Items", "blocks": []},
  "NextSteps": {"title": "Next Steps", "blocks": []},
  "MeetingNotes": {
    "meeting_name": "",
    "sections": []
  }
}
```

对应 Swift 聚合结果类型（落 `summary_processes.result` 的整篇 JSON；与每块的 `SummaryResponse` 同根但顶层多了固定 title 默认值与 MeetingNotes 容器）：

```swift
struct AggregatedSummaryJSON: Codable, Sendable {
    var MeetingName: String
    var People: Section
    var SessionSummary: Section
    var CriticalDeadlines: Section
    var KeyItemsDecisions: Section
    var ImmediateActionItems: Section
    var NextSteps: Section
    var MeetingNotes: MeetingNotes

    static func empty() -> Self {        // 上面 JSON 骨架的初值（title 用固定显示名）
        .init(MeetingName: "",
              People: Section(title: "People", blocks: []),
              SessionSummary: Section(title: "Session Summary", blocks: []),
              CriticalDeadlines: Section(title: "Critical Deadlines", blocks: []),
              KeyItemsDecisions: Section(title: "Key Items & Decisions", blocks: []),
              ImmediateActionItems: Section(title: "Immediate Action Items", blocks: []),
              NextSteps: Section(title: "Next Steps", blocks: []),
              MeetingNotes: MeetingNotes(meeting_name: "", sections: []))
    }
}
```

聚合伪代码（遍历每块 JSON，照搬原 main.py 第 5 步逻辑）：

```
aggregate(allJSONData) -> AggregatedSummaryJSON:
  var final = AggregatedSummaryJSON.empty()

  for jsonStr in allJSONData:
    // a. 解析每块；解析失败 → 记 error 并跳过该块，不中断
    guard let chunk = try? JSONDecoder().decode(SummaryResponse.self, from: jsonStr.data) else {
        logger.error("aggregate: chunk JSON decode failed"); continue
    }

    // b. 若该块的 MeetingName 非空 → 覆盖 final.MeetingName（后出现的覆盖先出现的）
    if !chunk.MeetingName.isEmpty { final.MeetingName = chunk.MeetingName }

    // c. 遍历 final 的每个"分区 key"（People/SessionSummary/CriticalDeadlines/KeyItemsDecisions/
    //    ImmediateActionItems/NextSteps），把同名分区的 blocks 累加，并镜像进 MeetingNotes.sections：
    for key in [People, SessionSummary, CriticalDeadlines, KeyItemsDecisions, ImmediateActionItems, NextSteps]:
        let src: Section = chunk[key]                    // 该块对应分区（含 title + blocks）
        // c1. 累加进顶层固定分区的 blocks
        final[key].blocks.append(contentsOf: src.blocks)
        // c2. 同时把该块作为一个 section 合并进 final.MeetingNotes.sections（按 title 去重合并）
        if let idx = final.MeetingNotes.sections.firstIndex(where: { $0.title == src.title }) {
            final.MeetingNotes.sections[idx].blocks.append(contentsOf: src.blocks)   // 已存在同名 → extend
        } else {
            final.MeetingNotes.sections.append(Section(title: src.title, blocks: src.blocks))  // 不存在 → append（拷贝 blocks）
        }

    // d. 处理该块自身的 MeetingNotes（自由分节笔记），合并进 final.MeetingNotes：
    //    - 给每个 section 补齐缺失的 blocks=[]（防御）
    //    - extend 进 final.MeetingNotes.sections（同样按 title 去重合并，规则同 c2）
    for sec in chunk.MeetingNotes.sections:
        let blocks = sec.blocks   // 缺失视为 []
        if let idx = final.MeetingNotes.sections.firstIndex(where: { $0.title == sec.title }) {
            final.MeetingNotes.sections[idx].blocks.append(contentsOf: blocks)
        } else {
            final.MeetingNotes.sections.append(Section(title: sec.title, blocks: blocks))
        }
    //    - 若该块 MeetingNotes.meeting_name 非空 → final.MeetingNotes.meeting_name = 它
    if !chunk.MeetingNotes.meeting_name.isEmpty {
        final.MeetingNotes.meeting_name = chunk.MeetingNotes.meeting_name
    }

  return final
```

> 设计意图（照搬原文）：顶层 `People`/`SessionSummary`/… 是"固定命名分区"的**累加视图**；`MeetingNotes.sections` 是前端实际渲染依赖的"有序章节"容器，按 section `title` 去重合并。两者镜像维护。聚合规则中"People 去重"在原 main.py 里**不是按人名去重，而是按 section title（"People"）合并 blocks**——即多块的 People blocks 全部拼接到同一个 `People` 分区（顶层）与同一个 title="People" 的 section（MeetingNotes），不做人名级别的去重。若产品需要人名级去重，属增强项，需另行实现并标注（原文无此逻辑，**基线照搬"按 title 合并"**）。
>
> 原文对"非 MeetingNotes 的固定分区"判断条件是"`key != 'MeetingName'` 且 `json_dict[key]` 是含 `'blocks'` 的 dict"——Swift 版因 `SummaryResponse` 是强类型 `Codable`，六大分区天然是 `Section`，无需运行时判 `'blocks'` 键是否存在；强类型已保证形状。原文"给每个 section 补齐缺失 blocks=[]"的防御对 Swift 同样保留（解码时 `blocks` 缺省给 `[]`，可在 `Section` 的 `init(from:)` 里 `decodeIfPresent ?? []`）。

#### 15.7.3 摘要 prompt（原 f-string，照搬顺序）

`buildPrompt(chunk, customPrompt)` 按以下顺序拼装（奠基 §3.5，结构描述不抄长文）：

```
1. 任务说明：给定一段会议转录 chunk，按要求 JSON 结构抽取信息；某分类（如 Critical Deadlines）本块无内容则该分类 'blocks' 返回空列表；只输出 JSON 数据。
2. 类型约束清单：Block.type 必须是 'text'/'bullet'/'heading1'/'heading2'，逐条说明各类型用途；color 用 'gray'（次要）或 ''（默认）。
3. 转录内容：用 --- 包裹 {chunk}
4. 补充指令：尽量捕获所有 action item；转录可能有拼写错误，必要时纠正；上下文很重要。
5. 自定义上下文：用 --- 包裹 {customPrompt}（调用方传入的额外约束/风格要求）
6. 末尾再次强调：只输出 JSON 数据。
```

- **云端 provider**：整段作为**一条用户消息**交给 provider（无单独 system message），结构化靠 `response_format`/`Codable` 在框架层强制（非流式）。
- **Ollama**：提示放 `role: 'system'` 消息，`stream=true`（唯一流式），`format=<SummaryResponse 的 JSON schema>`。
- `People` 的 docstring 约定：模型应始终输出 People，每条人物形如「Person Name (Role, Details)」（奠基 §3.3）。

### 15.8 保存 transcript（不触发摘要，原 /save-transcript）

`MeetingService.saveTranscript`（原 `save_transcript` 端点）：

```
saveTranscript(req: SaveTranscriptRequest) -> SaveTranscriptResult:
  // 原"meeting-{int(time.time()*1000)}" 毫秒时间戳格式 —— §3.4.2 的 saveTranscript 用 "meeting-\(UUID().uuidString)"
  // 采用 §3 更完整契约（UUID id + 事务回滚），返回新建 meeting_id
  let segments = req.transcripts.map { TranscriptSegment(text: $0.text,
        audioStartTime: $0.audioStartTime, audioEndTime: $0.audioEndTime, duration: $0.duration, ...) }
  let meetingID = try await transcriptRepo.saveTranscript(meetingTitle: req.meetingTitle,
        segments: segments, folderPath: req.folderPath)            // §3.4.2：事务内建 meeting + 逐条插 transcripts
  return SaveTranscriptResult(status: "success", message: "Transcript saved successfully", meetingID: meetingID)
```

- 原行为：生成 `meeting_id` → `save_meeting` → 遍历每段 `save_meeting_transcript`（`summary`/`action_items`/`key_points` 三字段传空串占位）。Swift 版由 §3.4.2 的 `saveTranscript` 一个事务完成（落库 Record 的 `summary`/`actionItems`/`keyPoints` 给 `nil`，等价空占位）。
- 成功响应字段照搬：`{"status":"success","message":"Transcript saved successfully","meeting_id": meetingID}`。
- ID 格式差异说明：原后端用毫秒时间戳 `meeting-<ms>`，§3 统一改为 `meeting-<uuid>`（更不易碰撞，前端 Rust 已是此格式），照 §3 契约。

### 15.9 模型配置与 API key 端点（原 config 系列）

`MeetingService` 把原 4 个 config 端点 + 2 个 get-api-key 端点并入，逐个保留契约，内部调 `SettingsRepository`（§3.4.5，密钥实从 Keychain）：

```
getModelConfig() -> ModelConfig?:                        // 原 GET /get-model-config
  cfg = try await settingsRepo.getModelConfig()          // SELECT * FROM settings；无行返回 nil
  guard var cfg else { return nil }
  if let key = try await settingsRepo.getApiKey(cfg.provider), !key.isEmpty {
      cfg.apiKey = key                                    // 合并 Keychain 里的 key（原把 model_config["apiKey"]=api_key）
  }
  return cfg                                              // 示例：{provider:"ollama", model:"qwen2.5:14b", whisperModel:"small", apiKey:null}

saveModelConfig(req: SaveModelConfigRequest):            // 原 POST /save-model-config
  try await settingsRepo.saveModelConfig(provider: req.provider, model: req.model,
      whisperModel: req.whisperModel, ollamaEndpoint: nil)     // upsert id='1'
  if let key = req.apiKey { try await settingsRepo.saveApiKey(provider: req.provider, apiKey: key) }  // 写 Keychain
  // 成功语义：{"status":"success","message":"Model configuration saved successfully"}

getTranscriptConfig() -> TranscriptConfig:               // 原 GET /get-transcript-config
  cfg = try await settingsRepo.getTranscriptConfig()      // 无行返回默认 provider='localWhisper', model='large-v3'（§3.4.5）
  if let key = try await settingsRepo.getTranscriptApiKey(cfg.provider), !key.isEmpty { cfg.apiKey = key }
  return cfg

saveTranscriptConfig(req: SaveTranscriptConfigRequest):  // 原 POST /save-transcript-config（只传 provider+model，无 whisperModel）
  try await settingsRepo.saveTranscriptConfig(provider: req.provider, model: req.model)
  if let key = req.apiKey { try await settingsRepo.saveTranscriptApiKey(provider: req.provider, apiKey: key) }
  // 成功语义：{"status":"success","message":"Transcript configuration saved successfully"}

apiKey(provider: String) -> String?:                     // 原 POST /get-api-key（POST+body，返回裸字符串或 null）
  return try await settingsRepo.getApiKey(provider)

transcriptAPIKey(provider: String) -> String?:           // 原 POST /get-transcript-api-key
  return try await settingsRepo.getTranscriptApiKey(provider)
```

- 原 get-api-key/get-transcript-api-key 是 **POST + body**（`{"provider":"claude"}`），**返回裸 API key 字符串或 `null`，不包装在对象里**——Swift 直接返回 `String?`，照搬。
- 原 `/get-model-config` 无显式 try/except（依赖框架默认）；Swift 版 `throws` 由调用方处理。
- provider → key 列名/Keychain account 映射见 §3.4.5（`claude→anthropicApiKey`、`openai→openaiApiKey`、`groq→groqApiKey`、`ollama→ollamaApiKey`、`openrouter→openRouterApiKey`、`gemini→geminiApiKey`，转写侧 `localWhisper→whisperApiKey` 等），本章不重复。
- 原 `save_api_key` 在 settings 行不存在时插入默认行 `('1','openai','gpt-4o-2024-11-20','large-v3',<key>)` 的占位逻辑由 §3.4.5 处理（占位默认 `provider='openai', model='gpt-4o-2024-11-20', whisperModel='large-v3'`），本章只需调对应方法。

`saveMeetingSummary`（原 `/save-meeting-summary`，保存人工编辑后的摘要）：

```
saveMeetingSummary(req: MeetingSummaryUpdate):           // 原 POST /save-meeting-summary
  let ok = try await summaryRepo.updateMeetingSummary(meetingID: req.meetingID, summary: req.summary)  // §3.4.3
  guard ok else { throw SummaryServiceError.meetingNotFound }    // 原 except ValueError → 404
  // 成功语义：{"message":"Meeting summary saved successfully"}
```

- 原行为：`db.update_meeting_summary(meeting_id, summary)`；`ValueError`（meeting 不存在）→ 404，其它 → 500。Swift 版 `updateMeetingSummary` 返回 `false` 表示会议不存在 → 抛 `.meetingNotFound`（映射原 404）。

### 15.10 状态查询（原 /get-summary 状态机 → SummaryStatus）

原 `GET /get-summary/{meeting_id}` 是摘要轮询端点，按 DB 状态返回不同 HTTP 码与结构（200完成/202处理中/400失败/404未找到/500内部错误）。Swift 版用 **`enum SummaryStatus`** 表达这套状态机，UI 不再轮询 HTTP，而是 `await summaryService.summary(meetingID:)` 或观察 `@Observable`（见 15.11）。

```swift
// 状态机：每个 case 携带原对应 HTTP 状态码下要返回的固定字段
enum SummaryStatus: Sendable {
    case notFound(meetingID: String)                                  // 原 404："Meeting ID not found"
    case processing(meetingID: String, start: String?, end: String?)  // 原 202（status in pending/processing/started）
    case failed(meetingID: String, start: String?, end: String?, error: String)  // 原 400（status='error'）
    case completed(meetingID: String, meetingName: String?, start: String?, end: String?,
                   data: TransformedSummaryData)                      // 原 200
    case internalError(meetingID: String, error: String)             // 原 500（completed 但 data 无效 / 未知 status / 异常）
}
```

`summary(meetingID:)` 逻辑（照搬原返回分支）：

```
summary(meetingID) -> SummaryStatus:
  guard let row = try await summaryRepo.getSummaryData(meetingID) else {
      return .notFound(meetingID)                            // 原 404，error="Meeting ID not found"
  }
  var status = (row.status ?? "unknown").lowercased()        // 缺省 "unknown"（注意大小写：DB 里有 'PENDING' 与 'completed'/'failed'/'cancelled' 混用，统一小写比较）

  // 解析 row.result（整篇聚合 JSON 字符串）：
  var summaryData: AggregatedSummaryJSON? = nil
  if let resultStr = row.result {
      // 兼容双重序列化：若解析出仍是 String → 再解一次（原"parsed 仍是 str 则再 json.loads"）
      //   —— Swift 版写入端是单重编码（§3.4.3 不复刻双重编码 bug），读取端正常单重解码即可；
      //      但为兼容历史/手工编辑数据，保留"先尝试 AggregatedSummaryJSON，失败再尝试去一层 String"
      if let d = try? JSONDecoder().decode(AggregatedSummaryJSON.self, from: resultStr.data) {
          summaryData = d
      } else if let inner = try? JSONDecoder().decode(String.self, from: resultStr.data),
                let d = try? JSONDecoder().decode(AggregatedSummaryJSON.self, from: inner.data) {
          summaryData = d
      } else {
          status = "failed"                                   // 解析失败 → status=failed，error 写相应提示
      }
  }

  switch status {
  case "failed":
      return .failed(meetingID, start: row.startTime, end: row.endTime,
                     error: row.error ?? "Summary generation failed")        // 原 400，status="error"
  case "processing", "pending", "started":
      return .processing(meetingID, start: row.startTime, end: row.endTime)  // 原 202，data=null
  case "completed":
      guard let data = summaryData else {
          return .internalError(meetingID, error: "Completed but summary data is missing or invalid")  // 原 500
      }
      let transformed = transform(data)                       // 见下方 transform（_section_order 等）
      return .completed(meetingID, meetingName: data.MeetingName, start: row.startTime,
                        end: row.endTime, data: transformed)  // 原 200
  default:
      return .internalError(meetingID, error: "Unknown or unexpected status: \(status)")  // 原 500
  }
```

**`transform(data)` —— 后端 MeetingNotes.sections → 前端有序章节格式**（原文最易错处，照搬）：

```swift
struct TransformedSummaryData: Codable, Sendable {
    var MeetingName: String
    var sectionOrder: [String]                  // 键名是 "_section_order"
    var sections: [String: Section]             // 动态键：snake_case 化的 title → Section
}

func transform(_ data: AggregatedSummaryJSON) -> TransformedSummaryData {
    var out = TransformedSummaryData(MeetingName: data.MeetingName, sectionOrder: [], sections: [:])
    // 原 section_mapping 现为空 dict（映射条目全被注释）→ 顶层固定分区（People/SessionSummary…）当前【不】进入 data，
    //   前端只消费来自 MeetingNotes.sections 的有序章节。保留这个"空映射"语义。
    for (index, sec) in data.MeetingNotes.sections.enumerated() {
        let blocks = sec.blocks                 // 补齐非数组为 []
        // base_key = title.lower() 后把 " & "→"_"、" "→"_"
        var baseKey = sec.title.lowercased()
            .replacingOccurrences(of: " & ", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        // 重名以"下标后缀"去重：base_key 已用过 → "\(baseKey)_\(index)"
        let key = out.sections[baseKey] == nil ? baseKey : "\(baseKey)_\(index)"
        out.sections[key] = Section(title: sec.title, blocks: blocks)
        out.sectionOrder.append(key)            // 维护 LLM 生成顺序
    }
    return out
}
```

复刻关键点（照搬原文）：

- `_section_order` 用于前端按 LLM 生成顺序渲染章节；键由 section title 经 `lower()` + `" & "→"_"` + `" "→"_"` 得到（例 "Key Items & Decisions" → `key_items_decisions`）。
- 重名键以"下标后缀"去重（`"\(baseKey)_\(index)"`，index 是该 section 在 sections 列表中的位置）。
- `section_mapping` 现为空 → 顶层固定分区（People/SessionSummary…）**不**进入 `data`，前端只消费 `MeetingNotes.sections` 的有序章节。保留这个空映射语义（作为历史/可选项）。
- **错误不抛"异常"而是返回固定字段结构**：原 `/get-summary` 不抛 HTTPException，而是手工构造统一 shape（`status`/`meetingName`/`meeting_id`/`data`/`start`/`end`/`error`）。Swift 版用 `enum SummaryStatus` 的每个 case 封装这套固定字段，UI 按 case 渲染——等价于"无论成功失败都返回同一套字段"的设计意图。
- `completed` 但 `summaryData` 缺失/无效 → `.internalError("Completed but summary data is missing or invalid")`（原 500）；未知 status → `.internalError("Unknown or unexpected status: \(status)")`（原 500）；最外层异常 → `.internalError("Internal server error: \(e)")`（原 500）。
- **双重序列化兼容**：原文"`parsed` 仍是 str 则再 `json.loads` 一次"是为兼容后端 `update_process` 的双重编码 bug。Swift 版写入端单重编码（§3.4.3 有意不复刻该 bug），读取端正常单重解码；但为兼容历史/手工编辑数据，保留"先单重解、失败再去一层 String 解"的兜底（如上）。

各状态对应的对外字段示例（UI/导出层据 case 渲染）：

```jsonc
// processing（原 HTTP 202）
{ "status":"processing", "meetingName":null, "meeting_id":"meeting-...", "start":"2025-01-03T12:00:00", "end":null, "data":null }

// completed（原 HTTP 200）
{ "status":"completed", "meetingName":"Team Standup", "meeting_id":"meeting-...",
  "start":"...", "end":"...",
  "data": { "MeetingName":"Team Standup", "_section_order":["session_summary","key_items_decisions"],
            "session_summary":{"title":"Session Summary","blocks":[]},
            "key_items_decisions":{"title":"Key Items & Decisions","blocks":[]} } }

// failed（原 HTTP 400）
{ "status":"error", "meetingName":null, "meeting_id":"meeting-...", "start":"...", "end":null, "data":null,
  "error":"Anthropic API key not configured. Please set your API key in the model settings." }

// notFound（原 HTTP 404）
{ "status":"error", "meetingName":null, "meeting_id":"meeting-...", "data":null, "start":null, "end":null,
  "error":"Meeting ID not found" }
```

> **状态值大小写注意**（§3.4.3）：DB 里状态枚举大小写不统一——`'PENDING'`（创建时）、`'completed'`/`'failed'`/`'cancelled'`（终态）。状态判定一律 `.lowercased()` 后比较，故 `'PENDING'` 命中 `processing/pending/started` 分支返回 `.processing`。终态写 `end_time` 时按 `status.uppercased() in ["COMPLETED","FAILED"]` 判定（§3.4.3）。

### 15.11 取消、清理、生命周期

- **取消**（原无独立 cancel 端点，但 §1.6 映射有 `api_cancel_summary`/`builtin cancel`）：Swift 用 `Task` 取消替代原 Ollama `asyncio.CancelledError`。`process(_:)` 把后台 `Task` 存进 `backgroundTasks[meetingID]`；取消时 `task.cancel()`，循环内 `try Task.checkCancellation()`。取消后由 §3.4.3 的 `updateProcessCancelled` 从 `result_backup` 恢复旧摘要、`error='Generation was cancelled by user'`、状态 `'cancelled'`。`get-summary` 读到 `'cancelled'` 不在 `processing/failed/completed` 分支 → 落 `default` 返回 `.internalError`（或按产品需要扩 case，原文档此状态未单列，**此处按 §3 的 'cancelled' 语义补一条合理映射，标注为非原 HTTP 端点已有分支**）。
- **清理**：原 `TranscriptProcessor.cleanup()` 遍历 `active_clients` 关闭 Ollama 客户端连接。Swift 版**不需要手动维护客户端列表**——`URLSession` 连接由系统管理，流式请求随 `Task` 取消/作用域结束自动断开（`AsyncThrowingStream.continuation.onTermination = { _ in task.cancel() }`，§14）。原 `from ollama import chat` 未使用导入、`active_clients` 跟踪列表、`asyncio.create_task(client._client.aclose())` 全部消失。
- **生命周期**：原"模块导入时创建 `db`/`processor` 全局单例 + `@app.on_event("shutdown")` 调 cleanup"，Swift 版坍缩为：App 启动时（首启引导走完，§3.7）装配 `DatabasePool` + 各 Repository + `SummaryService`/`MeetingService`，注入到根 `AppModel`（§17）；无 startup/shutdown 钩子，无 `multiprocessing.freeze_support()`，无 `load_dotenv()`。
- **UI 交互闭环**：原"前端 `POST /process-transcript` → 反复轮询 `GET /get-summary` 直到 completed/error"。Swift 推荐两种等价方式（择一，§17/§20 落地）：① `await summaryService.process(...)` 拿 `meeting_id` 后，由 `PostProcessingModel`（@Observable）通过 GRDB `ValueObservation.tracking { SummaryProcess.fetchOne(...) }` 观察 `summary_processes` 行变化，自动驱动 UI（无轮询，最优）；② 仍保留轮询语义则定时 `await summaryService.summary(meetingID:)` 直到非 `.processing`。

### 15.12 错误类型与日志

按子系统定义错误枚举（§2.4），承载原文报错文案：

```swift
enum SummaryServiceError: Error, Sendable {
    case emptyTranscript(String)          // "Empty transcript text provided"
    case invalidParam(String)             // "chunk_size must be positive" / "overlap must be non-negative"
    case apiKeyMissing(String)            // "ANTHROPIC_API_KEY environment variable not set" / "... API key not configured. ..."
    case unsupportedProvider(String)      // "Unsupported model provider: ..."
    case meetingNotFound                  // 原 404
    case deleteFailed                     // 原 "Failed to delete meeting" 500
    case decodeFailed(String)             // 结构化校验失败（重试 2 次后仍失败）
}
```

- 用 `os.Logger`（`import OSLog`，category `"summary"`）替代原 Python `logging`（含 `filename:line:function` 格式）与 print。后台任务的错误只落 DB（`updateProcessFailed`）+ 日志，不向上抛（原"后台任务无 HTTP 上下文"，照搬）。
- 原"`error` 写入 DB 前净化（去 `\n`/`\r`、截断 1000 字符）"由 §3.4.3 的 `updateProcessFailed` 处理，本章只需传原始 error。
- 原全局异常处理约定：原服务无自定义全局异常处理器，靠局部 `try/except`（多数端点 `logger.error(exc_info=True)` + `HTTPException(500)`；`/get-meeting` 让 404 透传；`/save-meeting-summary` 把 `ValueError` 映射 404；`/get-summary` 返回固定字段而非抛错）。Swift 版等价：`MeetingService`/`SummaryService` 方法 `throws`，调用方（UI/§17）`do/catch` 统一处理；`getMeeting` 不存在抛 `.meetingNotFound`（对应 404 透传）；`summary(meetingID:)` 不抛而返回 `SummaryStatus` 的 case（对应"固定字段 shape"）。

### 15.13 复刻自检清单

- 15 个原端点逐一映射为 `MeetingService`/`SummaryService` 的 `async` 方法，输入输出契约与状态码语义保留（200/202/400/404/500 → 返回值/enum/throws）；不实现过时的 `/upload-transcript`。
- 请求/响应模型字段名照搬，含 camelCase `whisperModel`/`apiKey` 不改 snake_case；snake_case 键（`audio_start_time`/`meeting_id`/`model_name`/`chunk_size`/`custom_prompt` 等）由 CodingKeys 映射。
- 参数清洗两级齐全：第一级（chunk_size>0、overlap≥0、overlap≥chunk_size→chunk_size-1、step≤0→chunk_size=overlap+1）+ 第二级分块内（step≤0→overlap=max(0,chunk_size-100)，魔法常量 100）。
- provider 分支（claude/ollama/groq/openai + Swift 扩展 openrouter/gemini/custom-openai/builtin-ai）齐全，未知 provider 抛 `"Unsupported model provider: ..."`；云端 key 经 `getApiKey` 从 Keychain 读，无 key 按原报错文案抛（`"ANTHROPIC_API_KEY environment variable not set"` 等措辞照抄）。
- Ollama 按模型名前缀覆盖分块（phi4/llama→10000/1000，其它→30000/1000）；不读 key。
- 分块为字符级滑动窗口（按 Swift `Character` 切），`step=chunk_size-overlap`，默认 5000/1000，默认 prompt 文案照搬。
- 逐块循环：单块独立 `do/catch`、失败跳过不中断；结构化靠 `Codable` + 解码失败重试 2 次（替代 pydantic-ai `result_retries=2`）；仅 Ollama 流式；无显式超时；无网络重试。
- 聚合：固定骨架 7 分区（无 OtherImportantPoints/ClosingRemarks）+ MeetingNotes 容器；顶层同名分区 blocks 累加 + 镜像进 MeetingNotes.sections（按 title 去重合并，People 按 title 合并不按人名去重）；MeetingName 后块覆盖前块；一块都没成功标 `failed`，错误文案 `"Summary generation failed: No chunks were processed successfully. ..."`。
- process 触发：`createOrResetProcess`（'PENDING' + 备份旧 result）→ `saveTranscriptData`（10MB 上限）→ 后台 `Task` → 成功 `updateProcessCompleted`（清备份）/ 失败 `updateProcessFailed`（COALESCE 恢复）；用 `meeting_id` 作 process 标识。
- get-summary 状态机：`enum SummaryStatus` 表达 404/202/400/200/500；`transform` 生成 `_section_order` + snake_case 键 + 下标后缀去重；`section_mapping` 空（顶层固定分区不进 data）；双重序列化兼容兜底；状态 `.lowercased()` 比较（'PENDING' 命中 processing 分支）。
- 删除：FastAPI/uvicorn/CORS/HTTP/pydantic-ai/aiosqlite/ollama Python 库/`active_clients`/`load_dotenv`/`freeze_support`/`/upload-transcript`/双重编码 bug 全部不复刻。
- 落库统一经 §3 Repository；调 LLM 统一经 §14 `SummaryProvider`/§13 built-in MLX；本章不写 SQL、不实现 HTTP/SSE。
