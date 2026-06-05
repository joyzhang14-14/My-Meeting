## 13. 摘要引擎·本地 LLM(MLX)·模板系统

本章覆盖「会议摘要」子系统：把一段会议转录文本（transcript）变成结构化的会议纪要。原 Rust 实现是 `frontend/src-tauri/src/summary/` 整个模块树（编排 + 提示词算法 + 多 provider HTTP 客户端 + 内置 AI sidecar + 模板）。Swift 版把它坍缩为 `Summary/` 文件夹下的几个服务，全部在 **应用进程内** 运行，用 `actor`/`async` 取代 Tauri 命令与子进程 IPC。

本章与相邻章的边界（奠基「章节地图」）：
- **云端 LLM 客户端**（Anthropic/OpenAI/Groq/OpenRouter/Ollama/Custom 的 HTTP+SSE 实现、`SummaryProvider` 协议、Keychain）在 **§14**。本章只「调用」它，不重复实现。
- **结构化输出契约**（`SummaryResponse`/`Block`/`Section`/`MeetingNotes` 的 JSON 形状）、**分块算法魔法常量**、**provider 分发与摘要 prompt** 是奠基 §3.3/§3.4/§3.5 的单一事实源，本章引用并把它们落到 Swift 代码上，不另立契约。
- 摘要状态/结果落库走 `SummaryProcessesRepository`，转录原文落库走 `TranscriptChunksRepository`，会议标题走 `MeetingRepository`——这些 Repository 在 **§3**。Ollama 模型上下文长度查询见 **§14**（`OllamaProvider` / 元数据缓存）。

> 本章对外能力映射见奠基 §1.6：`api_process_transcript`/`api_get_summary`/`api_save_meeting_summary`/`api_cancel_summary` → `SummaryService` 方法；`api_list_templates`/`api_get_template_details`/`api_validate_template` → `TemplateService` 方法；`builtin_ai_*` 八个命令 → `BuiltInAIService` 方法。

**相对原章节被删除/合并的部分（只在此一句带过，不再展开）**：

- **整个 `llama-helper` sidecar 子进程子系统**（`summary_engine/sidecar.rs` 的 `SidecarManager`、stdin/stdout 行式 JSON 协议、`RequestGuard` 在途计数、健康检查 loop、空闲自动退出、`resolve_helper_binary` 的 target-triple 二进制解析、`force_shutdown_sidecar` 退出 hook、Tauri `externalBin` 打包）→ **全删**，改为 **进程内 MLX**（`import MLXLLM`，奠基 §4.3）。没有子进程、没有 stdio 协议、没有空闲超时杀进程，模型容器由 `BuiltInAIService` actor 直接持有、ARC 释放。
- **GGUF 模型管理器**（`summary_engine/model_manager.rs`：GGUF 文件头魔数 `b"GGUF"`/`b"ggjt"`/`b"ggla"`/`b"ggml"` 校验、`reqwest` 断点续传 `Range:` 请求、`gemma-3-*.gguf` 文件命名、自建 HTTP 下载循环）→ 改为 **`swift-huggingface` 下载**（`HuggingFace` client，奠基 §4.3）+ **`CryptoKit.SHA256` 校验**。模型从 HF 仓库（MLX 格式 `safetensors`）下载，不再是单个 GGUF 文件。
- 原 `llm_client.rs` 多 provider HTTP 客户端（`ChatRequest`/`ClaudeRequest`/`generate_summary`）→ 复用 §14 的统一 `SummaryProvider`，本章不重写 HTTP。
- 原 `ModelStatus::Error(String)` 「internally-tagged newtype 包裹标量无法序列化」的上游 bug → Swift `enum` 关联值能正常 `Codable`，**这个坑不存在**；Swift 版的 `ModelStatus` 用普通 `enum`（见 §13.7），但保留各状态语义与下载进度节流行为。
- 跨平台分支（Windows `CREATE_NO_WINDOW`/`BELOW_NORMAL_PRIORITY_CLASS`、Linux `nice -n 10`、`dirs::data_dir` 三平台路径）、Docker、Python 后端对齐注释 → 删（目标平台唯一 macOS）。
- 原 GGUF gemma 模型注册表（`gemma3:1b`/`gemma3:4b` 的 `gguf_file`/`download_url`/`layer_count`）→ 改为 MLX 候选模型注册表（§13.8），但**保留**「推荐模型按内存挑选」「可用摘要模型按优先级挑选」的业务逻辑。

---

### 13.0 目录结构与模块装配

原 `summary/`（含 7 个直接文件 + `templates/` 4 文件 + `summary_engine/` 6 文件）坍缩为：

```text
Summary/
├── SummaryService.swift          # actor：分块/provider 分发/逐块 LLM/聚合/状态写库/取消（§13.2–§13.6）
├── SummaryChunker.swift          # 纯函数：字符滑窗分块（奠基 §3.4 落地，§13.5）
├── SummaryPromptBuilder.swift    # 纯函数：摘要 prompt 拼装（奠基 §3.5 落地，§13.5）
├── SummaryAggregator.swift       # 纯函数：多 chunk SummaryResponse 聚合成最终纪要 JSON（§13.6）
├── CustomOpenAIConfig.swift      # Codable 配置（camelCase 键，§13.1）
├── Templates/
│   ├── TemplateService.swift     # actor/Sendable：三级回退加载 + list/details/validate（§13.9）
│   ├── Template.swift            # Template/TemplateSection + validate + toMarkdownStructure + toSectionInstructions（§13.9）
│   └── (bundled JSON 放 Resources/templates/，见下)
└── BuiltInAI/
    ├── BuiltInAIService.swift    # actor：MLX 加载/生成（约束解码）+ 模型管理门面（§13.7/§13.8）
    ├── BuiltInModelRegistry.swift# 候选模型注册表 + 推荐/可用摘要模型逻辑（§13.8）
    └── BuiltInModelDownloader.swift # swift-huggingface 下载 + SHA256 校验 + 进度（§13.7）
```

打包模板 JSON 放在 **App target 的 `Resources/templates/*.json`**（对应原 `src-tauri/templates/*.json`，由 `tauri.conf.json` `resources` 打包）。XcodeGen 里这些 JSON 作为 resource 加入 target（`sources` 段或 `Resources/` 目录），运行时用 `Bundle.main.url(forResource:withExtension:subdirectory:)` 读取。

**装配方式**（对应原 lib.rs 三步：`.manage(ModelManagerState)`、startup spawn、退出 hook，Swift 版无这些）：
1. **单例持有**：`SummaryService`、`TemplateService`、`BuiltInAIService` 都是由根 `AppModel` 持有的 `actor`/`Sendable` 服务实例（替代原进程级 `static`/`.manage`）。`BuiltInAIService` 内持有 MLX `ModelContainer`（懒加载，首次 `generate` 时建，奠基 §4.3），替代原 `static SIDECAR_MANAGER`。
2. **初始化**：无需 startup spawn 预初始化模型管理器。`TemplateService` 在构造时确定 bundled 模板目录（`Bundle.main` Resources）与 custom 目录（`Application Support/<bundleID>/templates/`，对应原 `set_bundled_templates_dir`）。
3. **退出**：无 sidecar 需强杀；MLX 容器随进程退出自然释放（不需要 `force_shutdown_sidecar`）。

`CustomOpenAIConfig`（原定义在 `summary/mod.rs` 顶层，不在 llm_client；以 JSON 存进 `settings.customOpenAIConfig` 列，奠基 §3.1）。Swift `Codable`，字段用 camelCase 键（与原 `#[serde(rename)]` 一致）：

```swift
struct CustomOpenAIConfig: Codable, Sendable {
    var endpoint: String          // 例如 "http://localhost:8000/v1"
    var apiKey: String?
    var model: String             // 例如 "gpt-4" / "llama-3-70b"
    var maxTokens: Int?
    var temperature: Double?
    var topP: Double?
}
```

> 此结构由 `SettingsRepository.customOpenAIConfig()` 读取（§3/§14）。代表「任意 OpenAI 兼容端点」连接配置。

---

### 13.1 provider 路由：何时云端、何时进程内 MLX

provider 路由不再用 Rust `enum LLMProvider`（`OpenAI/Claude/Groq/Ollama/OpenRouter/BuiltInAI/CustomOpenAI`），而是用字符串标识 + `SummaryProvider` 协议工厂（§14）。识别规则照搬原 `LLMProvider::from_str`（大小写不敏感）：

```swift
enum SummaryBackend: Sendable {
    case cloud(SummaryProvider)   // §14 的统一客户端实例（Anthropic/OpenAI/Groq/OpenRouter/Ollama/Custom）
    case builtIn                  // 进程内 MLX

    /// 照搬 LLMProvider::from_str 的别名表
    static func resolve(_ raw: String, registry: ProviderRegistry) throws -> SummaryBackend {
        switch raw.lowercased() {
        case "openai", "claude", "groq", "ollama", "openrouter", "custom-openai", "gemini":
            return .cloud(try registry.provider(for: raw.lowercased()))   // §14 ProviderRegistry
        case "builtin-ai", "local-llama", "localllama":                   // 三个别名都映到 built-in
            return .builtIn
        default:
            throw SummaryError.unsupportedProvider(raw)   // 原 "Unsupported LLM provider: {s}"
        }
    }
}
```

关键分叉（对应原 `llm_client::generate_summary` 的「先判 BuiltInAI 提前 return」）：在 `SummaryService` 内部，决定逐块 LLM 调用走 `.cloud(provider).generateNotes(...)`（§14，HTTP）还是 `.builtIn` → `BuiltInAIService.generateNotes(...)`（进程内 MLX，§13.7）。built-in 路径完全绕开网络。

**分块策略分叉**（对应原 `processor::generate_meeting_summary` 的 14.2 条件）：只有 `ollama` 与 `builtin-ai` 这两种「本地 / 受限上下文」provider，且转录长度超过阈值时，才走多块（multi-chunk）逐块摘要 + 聚合；其它 provider（OpenAI/Claude/Groq/OpenRouter/Gemini/Custom）视为上下文「足够大」，做单块（single-pass）处理。判定条件照搬：

```
若 (provider 既不是 ollama 也不是 builtin-ai) 或 totalLength < tokenThreshold:
    single-pass（chunks = [整段 text]）
否则:
    multi-chunk（按 §13.5 分块）
```

> 与原版差异说明：原版摘要逻辑是「Markdown 模板填充 + token 估算分块」。**本 Swift 版按奠基 §3.3 的结构化 JSON 契约统一**——逐块 LLM 返回 `SummaryResponse`（六大 Section + MeetingNotes 的 JSON），由 `SummaryAggregator` 聚合（§13.6），而非拼 Markdown。模板（§13.9）的作用从「Markdown 骨架 + 逐节指令」转为「附加在 prompt 末尾的结构化指令」（见 §13.5），模板文件名/结构/校验逻辑保留。这是「数据形状」的统一收口，奠基 §3.3「**结构化强制**」一条已规定三路结构化输出最终都 `JSONDecoder().decode(SummaryResponse.self)` 收口。

---

### 13.2 对外能力：SummaryService 接口（替代摘要命令层）

原 `commands.rs` 四个 Tauri 命令 → `SummaryService` actor 方法。先定义对应原 `SummaryResponse`/`ProcessTranscriptResponse` 的返回结构（注意：这是 **API 层响应**，与奠基 §3.3 的 **LLM 结构化** `SummaryResponse` 同名但不同物——为避免歧义，Swift 版把 API 响应改名 `MeetingSummaryDTO`）：

```swift
struct MeetingSummaryDTO: Codable, Sendable {
    var status: String                  // "idle"|"processing"|"completed"|"failed"|"cancelled"
    var meetingName: String?
    var meetingId: String
    var start: String?                  // ISO 8601 / RFC3339 字符串（process.startTime）
    var end: String?                    // ISO 8601 / RFC3339 字符串（process.endTime）
    var data: AnyCodableJSON?           // process.result 反序列化后的聚合纪要 JSON
    var error: String?
}

struct ProcessTranscriptResponse: Sendable {
    var message: String                 // "Summary generation started"
    var processId: String               // = meetingId
}
```

`SummaryService` actor 签名形态（注入 §3 各 Repository、§14 `ProviderRegistry`、`BuiltInAIService`、`TemplateService`、§3 `SettingsRepository`）：

```swift
actor SummaryService {
    init(dbPool: DatabasePool,
         providerRegistry: ProviderRegistry,
         builtInAI: BuiltInAIService,
         templates: TemplateService,
         settings: SettingsRepository)

    // 原 api_process_transcript：启动摘要，即发即返（后台 Task）
    func processTranscript(text: String, model provider: String, modelName: String,
                           meetingId: String?, chunkSize: Int?, overlap: Int?,
                           customPrompt: String?, templateId: String?) async throws -> ProcessTranscriptResponse

    // 原 api_get_summary：读当前摘要进度/结果
    func getSummary(meetingId: String) async throws -> MeetingSummaryDTO

    // 原 api_save_meeting_summary：保存用户编辑后的摘要
    func saveMeetingSummary(meetingId: String, summary: AnyCodableJSON) async throws -> Bool

    // 原 api_cancel_summary：取消进行中的摘要
    func cancelSummary(meetingId: String) async throws -> [String: String]

    // 内部：meetingId -> Task 的取消注册表（替代 CancellationToken 注册表，见 §13.4）
    private var activeTasks: [String: Task<Void, Never>] = [:]
}
```

**`processTranscript` 行为（启动摘要的主入口，照搬原 14.4）**：

1. `meetingId` 缺省时生成 `"meeting-\(UUID().uuidString)"`（原 `format!("meeting-{}", Uuid::new_v4())`）。
2. `customPrompt` 缺省空串；`templateId` 缺省 `"daily_standup"`（**全局默认模板 id**，魔法常量，照搬）。
3. 调 `SummaryProcessesRepository.createOrResetProcess(db, meetingId)` 在库里建/重置一条 process（status 进入 `processing`/pending）。
4. `chunkSize` 缺省 `40000`、`overlap` 缺省 `1000`（**这两个值仅用于把转录原文存库，不用于实际 LLM 分块**——实际分块见 §13.5）。调 `TranscriptChunksRepository.saveTranscriptData(db, meetingId, text, model, modelName, chunkSize, overlap)` 落库。
5. 创建后台 `Task`（替代 `tauri::async_runtime::spawn`），存入 `activeTasks[meetingId]`，Task 内调内部 `runSummaryPipeline(...)`（§13.4）；方法本身立即返回 `ProcessTranscriptResponse(message: "Summary generation started", processId: meetingId)`。**即发即返**，UI 随后轮询 `getSummary`（或用 GRDB `ValueObservation` 观察 `summary_processes` 行变化，奠基 §2.3 #7，比轮询更优）。

**`getSummary` 行为（照搬）**：调 `SummaryProcessesRepository.getSummaryDataForMeeting(db, meetingId)`。
- 若有 process：`status` 小写化；**无论何种状态**都尝试把 `process.result`（字符串）`JSONDecoder` 成 JSON 放入 `data`（这样取消/失败后也能展示已恢复的摘要，对应库里 `result_backup` 机制，§3）；额外用 `MeetingRepository.getMeeting(db, meetingId)` 取标题填 `meetingName`；`start`/`end` 用 `process.startTime`/`endTime` 转 ISO 8601 字符串。
- 若无 process：返回 `status: "idle"`，仍尽量带上 `meetingName`。

**`saveMeetingSummary` 行为（照搬）**：把前端编辑后的摘要（期望格式 `{ "markdown": "...", "summary_json": [...blocks...] }`，`summary_json` 是富文本编辑器的块结构，奠基 §4.6 数据驱动 blocks）通过 `SummaryProcessesRepository.updateMeetingSummary(db, meetingId, summary)` 写库。返回 `true` 即成功；底层返回 `false` 翻译成错误 `SummaryError.notFoundOrInvalidJSON`（原文案 `"Meeting not found or can't convert the json"`）。

**`cancelSummary` 行为（照搬）**：取 `activeTasks[meetingId]`，若存在则 `task.cancel()`（替代 `token.cancel()`）并从注册表移除，再调 `SummaryProcessesRepository.updateProcessCancelled(db, meetingId)` 置库状态 `cancelled`，返回 `["message": "Summary generation cancelled successfully", ...]`；否则返回 `["message": "No active summary generation to cancel", ...]`（**即使无活动任务也不报错**，返回成功）。

---

### 13.3 状态机与库字段映射

`summary_processes` 表（奠基 §3.1）的 `status` 五态机照搬原项目语义：

```
idle → processing → completed
                  ↘ failed
                  ↘ cancelled
```

- `createOrResetProcess`：新建或把已有行重置为处理中（`status='processing'`，更新 `updated_at`，清 `error`/`result`？——保留上版到 `result_backup`/`result_backup_timestamp`，M5 迁移，§3.1）。
- `updateProcessCompleted(db, meetingId, resultJSON, chunkCount, processingTime)`：`status='completed'`，写 `result`、`chunk_count`、`processing_time`、`end_time`。
- `updateProcessFailed(db, meetingId, errorMsg)`：`status='failed'`，写 `error`。
- `updateProcessCancelled(db, meetingId)`：`status='cancelled'`。

> 写库一律遵守奠基 GRDB 铁律：命名参数字典、闭包内不重入（奠基 §2.3）。这些方法实现在 §3 `SummaryProcessesRepository`，本章只调用。

---

### 13.4 编排层：runSummaryPipeline（替代 service.rs）

原 `SummaryService::process_transcript_background` 是后台编排核心，含取消注册表、API key 装配、动态 token 阈值、分块判定、逐块 LLM、聚合、状态写库。Swift 版落到 `SummaryService` 的私有 `runSummaryPipeline`，在 §13.2 的后台 `Task` 内执行。

**取消机制**：用 Swift `Task` 取消（奠基 §2.1）替代 `tokio_util::CancellationToken` + `CANCELLATION_REGISTRY`。`activeTasks[meetingId]` 即注册表；管线各阶段用 `try Task.checkCancellation()` 检查点（对应原每 chunk 前 `token.is_cancelled()`）。无独立 `register/cleanup` 函数——Task 结束（defer）即从 `activeTasks` 移除。

**元数据缓存**：原 `METADATA_CACHE`（TTL 300 秒）查 Ollama 模型 context size。Swift 版复用 §14 `OllamaProvider` 的模型元数据缓存（同 TTL 语义），本章不重建。

**`runSummaryPipeline` 步骤（照搬原 14.5，去掉 sidecar/HTTP 细节）**：

```swift
private func runSummaryPipeline(meetingId: String, text: String,
                                provider rawProvider: String, modelName: String,
                                customPrompt: String, templateId: String) async {
    let startTime = Date()
    defer { activeTasks[meetingId] = nil }   // 替代 cleanup_cancellation_token，无论成败都清

    do {
        // 1) 解析 backend；失败 → updateProcessFailed 后 return（原步骤 2）
        let backend = try SummaryBackend.resolve(rawProvider, registry: providerRegistry)

        // 2) API key 装配（原步骤 3）：ollama / builtin-ai / custom-openai 不取标准 key；
        //    其余 provider 经 SettingsRepository.apiKey(for:) 读（实际从 Keychain，§14）；
        //    读不到/空 → 抛错。云端 provider 实例本身已在 ProviderRegistry 装配好 key（§14），
        //    这里仅做「非 ollama/builtin/custom 必须有 key」的前置校验。

        // 3) Ollama endpoint / CustomOpenAI 配置（原步骤 4/5）：
        //    若 ollama，从 SettingsRepository.modelConfig() 取 ollamaEndpoint（缺省 http://localhost:11434）；
        //    若 custom-openai，取 SettingsRepository.customOpenAIConfig()，缺省则抛错；
        //    这些也由 ProviderRegistry 在构造 provider 时消费（§14）。

        // 4) 动态阈值 tokenThreshold（原步骤 7，决定是否分块 + 分块大小）：
        let tokenThreshold = try await resolveTokenThreshold(rawProvider, modelName)

        // 5) 分块策略判定（§13.1 条件）→ chunks: [String]
        let chunks = decideChunks(text: text, provider: rawProvider, tokenThreshold: tokenThreshold)

        try Task.checkCancellation()

        // 6) 逐块 LLM → [SummaryResponse]（§13.5/§13.6，含逐块容错）
        let template = try await templates.template(for: templateId)
        let perChunk = try await summarizeChunks(chunks, backend: backend, modelName: modelName,
                                                 template: template, customPrompt: customPrompt)

        // 7) 聚合成最终纪要 JSON（§13.6）
        let aggregated = SummaryAggregator.aggregate(perChunk, meetingName: nil)

        // 8) 抽会议名 → 更新标题（原 extract_meeting_name，§13.6）
        if let name = aggregated.meetingName, !name.isEmpty {
            try await dbPool.write { db in
                try MeetingRepository.updateTitle(db, meetingId: meetingId, title: name)
            }
        }

        // 9) 写库完成（result = 聚合 JSON 字符串）
        let resultJSON = try JSONEncoder().encode(aggregated)
        let duration = Date().timeIntervalSince(startTime)
        try await dbPool.write { db in
            try SummaryProcessesRepository.updateProcessCompleted(
                db, meetingId: meetingId,
                result: String(decoding: resultJSON, as: UTF8.self),
                chunkCount: perChunk.count, processingTime: duration)
        }
    } catch is CancellationError {
        try? await dbPool.write { db in try SummaryProcessesRepository.updateProcessCancelled(db, meetingId: meetingId) }
    } catch {
        // 原 14.5 步骤 12：错误信息含 "cancelled" → cancelled，否则 failed
        let msg = String(describing: error)
        try? await dbPool.write { db in
            if msg.localizedCaseInsensitiveContains("cancelled") {
                try SummaryProcessesRepository.updateProcessCancelled(db, meetingId: meetingId)
            } else {
                try SummaryProcessesRepository.updateProcessFailed(db, meetingId: meetingId, error: msg)
            }
        }
    }
}
```

**动态阈值 `resolveTokenThreshold`（照搬原 14.5 步骤 7 的魔法常量）**：

```swift
private func resolveTokenThreshold(_ provider: String, _ modelName: String) async throws -> Int {
    switch provider.lowercased() {
    case "ollama":
        // 经 §14 OllamaProvider 取模型 context size，减 300（prompt 开销预留）；
        // 查询失败回退 4000
        let ctx = (try? await providerRegistry.ollamaContextSize(modelName)) ?? (4000 + 300)
        return ctx - 300
    case "builtin-ai", "local-llama", "localllama":
        // 用 BuiltInModelRegistry 取 contextSize，减 300；未知模型回退 1748（=2048−300）
        let ctx = BuiltInModelRegistry.model(named: modelName)?.contextSize ?? 2048
        return ctx - 300
    default:
        // OpenAI/Claude/Groq/OpenRouter/Gemini/Custom：固定 100000（≈单遍，几乎不触发分块）
        return 100_000
    }
}
```

> 注意：原版分块阈值是「token 数」，分块用 `rough_token_count`（≈0.35 token/字符）估算。**Swift 版按奠基 §3.4 用字符长度阈值**统一——`tokenThreshold` 在 `decideChunks`/`SummaryChunker` 里被当作字符上限消费（见 §13.5），避免维护两套估算。这是「魔法常量保留、估算口径统一到 §3.4」的合理收口；复刻者若要严格还原 token 口径，可把上面的 `ctx-300` 再乘 `1/0.35` 换成字符数，二选一，但必须与 `SummaryChunker` 的口径一致。

---

### 13.5 算法层：分块 + 提示词（替代 processor.rs）

奠基 §3.4（分块）与 §3.5（prompt）是单一事实源。本节给出 Swift 落地的两个纯函数文件。

**`SummaryChunker`（字符滑窗，照搬奠基 §3.4 两级防御 + 魔法常量）**：

```swift
enum SummaryChunker {
    /// 上层两级防御校验（奠基 §3.4）
    static func chunk(_ text: String, chunkSize: Int, overlap: Int) throws -> [String] {
        guard !text.isEmpty else { throw SummaryError.emptyTranscript }   // "Empty transcript text provided"
        guard chunkSize > 0 else { throw SummaryError.invalidChunkSize }
        guard overlap >= 0 else { throw SummaryError.invalidOverlap }
        var ov = overlap
        if ov >= chunkSize { ov = chunkSize - 1 }
        var size = chunkSize
        var step = size - ov
        if step <= 0 { size = ov + 1; step = size - ov }
        // 下层二次防御（魔法常量 100）
        if step <= 0 { ov = max(0, size - 100); step = size - ov }

        let chars = Array(text)                       // 按 Character 切，保持「按字符长度」语义
        var out: [String] = []
        var i = 0
        while i < chars.count {
            let end = min(i + size, chars.count)
            out.append(String(chars[i..<end]))
            i += step
        }
        return out
    }
}
```

**Ollama 按模型名覆盖分块（重要副作用，照搬奠基 §3.4）**：在 `decideChunks` 里，当 provider 为 ollama 时按模型名覆盖 `chunkSize`/`overlap`：

```swift
private func decideChunks(text: String, provider: String, tokenThreshold: Int) -> [String] {
    let p = provider.lowercased()
    let isLocal = (p == "ollama" || p == "builtin-ai" || p == "local-llama" || p == "localllama")
    // §13.1 单遍/多块条件
    if !isLocal || text.count < tokenThreshold {
        return [text]   // single-pass
    }
    // multi-chunk
    var size = tokenThreshold
    var overlap = 1000
    if p == "ollama" {
        // 奠基 §3.4：model_name 以 "phi4"/"llama" 开头 → 10000/1000；否则 → 30000/1000
        // （此处用 chunkSize 覆盖，仍受 tokenThreshold 上界约束，取较小者更稳）
        if modelStartsWith(["phi4", "llama"]) { size = 10000; overlap = 1000 }
        else { size = 30000; overlap = 1000 }
    } else {
        size = tokenThreshold; overlap = 1000
    }
    return (try? SummaryChunker.chunk(text, chunkSize: size, overlap: overlap)) ?? [text]
}
```

默认值（照搬奠基 §3.4）：`chunk_size=5000, overlap=1000, custom_prompt="Generate a summary of the meeting transcript."`（custom_prompt 缺省文案）。

**`SummaryPromptBuilder`（摘要 prompt 拼装，照搬奠基 §3.5）**：每个 chunk 拼一条用户消息，结构（f-string 顺序）：

```swift
enum SummaryPromptBuilder {
    /// 奠基 §3.5：6 段顺序拼装；返回 (messages, schema)，交给 §14 provider 或 §13.7 MLX
    static func build(chunk: String, customPrompt: String, template: Template) -> [ChatMessage] {
        var s = ""
        // 1. 任务说明：给定会议转录 chunk，按 JSON 结构抽取；某分类无内容则该分类 blocks 返回 []；只输出 JSON
        s += taskInstruction
        // 2. 类型约束清单：Block.type ∈ {text,bullet,heading1,heading2}，逐条说明；color ∈ {"gray",""}
        s += blockTypeConstraints
        // 3. 转录内容：用 --- 包裹 chunk
        s += "\n---\n\(chunk)\n---\n"
        // 4. 补充指令：尽量捕获所有 action item；转录可能有拼写错误，必要时纠正；上下文很重要
        s += supplementaryInstruction
        // 5. 自定义上下文：用 --- 包裹 customPrompt（含模板逐节指令，见下）
        let ctx = customPrompt.isEmpty ? "" : customPrompt
        let tmplInstr = template.toSectionInstructions()   // 模板逐节指令并入上下文
        s += "\n---\n\(ctx)\n\(tmplInstr)\n---\n"
        // 6. 末尾再次强调：只输出 JSON
        s += "\nOutput ONLY valid JSON matching the schema. No prose.\n"
        // 云端：整段作为一条 user 消息，无单独 system message（奠基 §3.5）
        return [ChatMessage(role: "user", content: s)]
    }
}
```

- **云端**：整段一条 `user` 消息，**非流式**，结构化靠 `response_format`/`Codable` 强制（§14 各 provider；奠基 §3.5）。
- **Ollama**：提示放 `role: "system"` 消息，`stream=true`（唯一流式），`format=<JSON schema>`（§14 OllamaProvider）。
- **built-in（MLX）**：同一段提示喂给 MLX，结构化靠 **MLXStructured** 约束解码（§13.7）。
- **模板的作用变化**：原版 `template.to_markdown_structure()` 生成 Markdown 骨架、`template.to_section_instructions()` 生成逐节指令拼进 system prompt。Swift 版结构化输出已固定为 §3.3 六大 Section，模板的 `toSectionInstructions()`（保留逐字文本，§13.9）作为「自定义上下文」并入第 5 段，引导模型在 `MeetingNotes.sections` 里按模板分节组织自由笔记。

---

### 13.6 逐块 LLM 与聚合（替代 processor 编排 + SummaryAggregator）

**逐块容错（照搬奠基 §3.5「错误处理两级」）**：

```swift
private func summarizeChunks(_ chunks: [String], backend: SummaryBackend, modelName: String,
                             template: Template, customPrompt: String) async throws -> [SummaryResponse] {
    var results: [SummaryResponse] = []
    for chunk in chunks {
        try Task.checkCancellation()                        // 每块前检查取消（取消则上抛 CancellationError）
        let messages = SummaryPromptBuilder.build(chunk: chunk, customPrompt: customPrompt, template: template)
        do {
            let resp = try await generateNotes(backend: backend, modelName: modelName, messages: messages)
            results.append(resp)
        } catch is CancellationError {
            throw CancellationError()                        // 取消立即上抛
        } catch {
            // 单块失败：记录跳过不中断整体（chunk 级容错）
            logger.warning("chunk summarize failed: \(String(describing: error))")
            continue
        }
    }
    if results.isEmpty {
        // 全部失败 → 全局错误（对应原 "No chunks were processed successfully."）
        throw SummaryError.allChunksFailed
    }
    return results
}

/// 三路结构化输出统一收口为 SummaryResponse（奠基 §3.3）
private func generateNotes(backend: SummaryBackend, modelName: String, messages: [ChatMessage]) async throws -> SummaryResponse {
    switch backend {
    case .cloud(let provider):
        // §14：云端 OpenAI/Groq/OpenRouter → response_format json_schema(strict)；
        //      Anthropic → output_config.format 或 tool_use；Ollama → format=<schema>。
        //      provider 内部已 JSONDecoder().decode(SummaryResponse.self) 校验，失败重试 ≤2（奠基 §3.5）。
        return try await provider.generateNotes(model: modelName, messages: messages, schema: SummaryResponse.self)
    case .builtIn:
        // §13.7：MLXStructured 约束解码保证合法 JSON，再 decode
        return try await builtInAI.generateNotes(modelName: modelName, messages: messages)
    }
}
```

**结构化重试**：无显式超时；唯一重试是「结构化校验失败重试 2 次」（原 `result_retries=2` 等价，奠基 §3.5）。云端 provider 内部实现重试（§14）；built-in 由 MLXStructured 的约束解码保证合法，理论不需重试，但仍包一层 `decode` 失败重试 ≤2 兜底（§13.7）。

**聚合（`SummaryAggregator`，照搬奠基 §3.3「多 chunk 聚合」语义）**：多个 `SummaryResponse`（每块六大 Section + MeetingNotes）合并成整篇会议纪要 JSON，存 `summary_processes.result`。聚合规则：

```swift
enum SummaryAggregator {
    /// 把多块 SummaryResponse 合并成一份 SummaryResponse（最终纪要）
    static func aggregate(_ chunks: [SummaryResponse], meetingName: String?) -> SummaryResponse {
        guard let first = chunks.first else { return .empty }
        // MeetingName：取首个非空块的 MeetingName（最终也会被会议标题逻辑覆盖，§13.4 步骤8）
        let name = meetingName ?? chunks.map(\.MeetingName).first { !$0.isEmpty } ?? first.MeetingName
        // People：按 Block.content 去重后串联所有块的 People.blocks（每条形如「Name (Role, Details)」）
        let people = mergeBlocks(chunks.map(\.People.blocks), dedup: true)
        // 六大 Section：同名 Section 的 blocks 顺序串联（去掉空 blocks 的块），保 Block 顺序与 type/color
        return SummaryResponse(
            MeetingName: name,
            People: People(title: first.People.title, blocks: people),
            SessionSummary:      concatSection(chunks.map(\.SessionSummary)),
            CriticalDeadlines:   concatSection(chunks.map(\.CriticalDeadlines)),
            KeyItemsDecisions:   concatSection(chunks.map(\.KeyItemsDecisions)),
            ImmediateActionItems:concatSection(chunks.map(\.ImmediateActionItems)),
            NextSteps:           concatSection(chunks.map(\.NextSteps)),
            MeetingNotes:        mergeNotes(chunks.map(\.MeetingNotes))   // sections 按 title 合并，blocks 串联
        )
    }
}
```

聚合边界（照搬奠基 §3.3）：
- 某分类本块无内容时其 `blocks` 是空数组——聚合时跳过空块。
- `Block.type` 只能是 `text|bullet|heading1|heading2`，`Block.color` 仅 `"gray"` 或 `""`——聚合不改这些字段，原样保留。
- 单块（single-pass）时 `chunks.count == 1`，聚合即恒等返回该块（仍走 `aggregate` 以统一会议名抽取）。

**会议名抽取与标题更新（替代原 `extract_meeting_name_from_markdown`）**：原版从 Markdown 首个 `# ` 标题抽会议名并剥首行。Swift 结构化版直接取 `aggregated.MeetingName`（非空则用），调 `MeetingRepository.updateTitle` 更新会议标题（§13.4 步骤 8）。**不需要剥 Markdown 首行**（无 Markdown 骨架）。

**空结果处理（照搬原 14.5 步骤 11）**：若所有块都失败（`summarizeChunks` 已抛 `allChunksFailed`）或聚合结果为空 → `runSummaryPipeline` 的 catch 分支把 process 标 `failed`（原 `"Summary generation failed: No content was processed."`）。

> 移除的纯函数：`rough_token_count`（0.35 魔法常量，口径统一到字符长度后不再需要，见 §13.4 注）、`clean_llm_markdown_output`（去 `<think>`/`<thinking>` 标签 + 剥 ```` ```markdown ```` 围栏）→ 结构化 JSON 路径不产 Markdown 围栏；若某 built-in 模型在 JSON 外吐 `<think>` 思维链，由 MLXStructured 约束解码从源头杜绝（FSM 只允许合法 JSON token）。`extract_meeting_name_from_markdown` → 改为读 `MeetingName` 字段。

---

### 13.7 内置 AI：进程内 MLX（替代 sidecar + client.rs）

原「内置 AI」是 `llama-helper` sidecar 子进程 + GGUF 推理。Swift 版改为 **进程内 MLX**（`import MLXLLM/MLXLMCommon`，奠基 §4.3；**仅 Apple Silicon**，奠基铁律 #6）。`BuiltInAIService` 是一个 `actor`，持有懒加载的 MLX `ModelContainer`，并用 **MLXStructured**（`import MLXStructured`，奠基 §4.3）约束解码保证返回合法 `SummaryResponse` JSON。

```swift
actor BuiltInAIService {
    init(modelsDir: URL,                    // Application Support/<bundleID>/builtin-models/（HF 缓存结构）
         downloader: BuiltInModelDownloader)

    // 当前已加载的模型容器（懒加载，切模型即重建）
    private var container: ModelContainer?
    private var loadedModelName: String?

    /// 生成结构化纪要（替代 generate_with_builtin）：MLXStructured 约束解码 → SummaryResponse
    func generateNotes(modelName: String, messages: [ChatMessage]) async throws -> SummaryResponse

    // —— 模型管理门面（被 §13.8 BuiltInAIService 命令调用）——
    func listModels() async -> [ModelInfo]
    func modelInfo(_ name: String) async -> ModelInfo?
    func isModelReady(_ name: String, refresh: Bool) async -> Bool
    func availableSummaryModel() async -> String?       // 按优先级挑可用模型
    func recommendedModel() -> String                   // 按内存挑推荐模型
    func downloadModel(_ name: String, progress: @Sendable (DownloadProgress) -> Void) async throws
    func cancelDownload(_ name: String) async
    func deleteModel(_ name: String) async throws
}
```

**`generateNotes` 步骤（替代 `generate_with_builtin` 的：取模型路径 → format_prompt(gemma3) → ensure_running sidecar → Request::Generate → send_request → 解析 Response）**：

```swift
func generateNotes(modelName: String, messages: [ChatMessage]) async throws -> SummaryResponse {
    try Task.checkCancellation()                                   // 起始检查取消
    guard let def = BuiltInModelRegistry.model(named: modelName) else { throw SummaryError.unknownBuiltInModel(modelName) }
    guard await isModelReady(modelName, refresh: false) else { throw SummaryError.builtInModelNotDownloaded(modelName) }

    // 1) 懒加载 / 切模型（替代 sidecar.ensure_running；切模型即重建容器）
    if loadedModelName != modelName || container == nil {
        container = try await loadContainer(for: def)              // §4.3：#huggingFaceLoadModelContainer / LLMModelFactory
        loadedModelName = modelName
    }
    try Task.checkCancellation()

    // 2) 约束解码生成合法 JSON（替代 stdio Request::Generate）
    //    采样参数取自 def.sampling（temperature/topP/maxTokens…，§13.8）
    let params = GenerateParameters(temperature: def.sampling.temperature,
                                    topP: def.sampling.topP,
                                    maxTokens: def.maxTokens)       // DEFAULT_MAX_TOKENS=4096（§13.8）
    let prompt = messages.map(\.content).joined(separator: "\n\n")
    return try await withMLXMemoryScope {                          // autoreleasepool + clearCache（§4.3 内存提示）
        // MLXStructured：FSM 保证只生成合法 JSON，直接产出 SummaryResponse
        // 等价 generate(input:context:schema:generating: SummaryResponse.self)
        var lastError: Error?
        for _ in 0..<3 {                                           // 约束解码理论一次成功，仍兜底重试 ≤2（奠基 §3.5）
            do {
                return try await container!.generateStructured(
                    prompt: prompt, parameters: params, schema: SummaryResponse.self)
            } catch { lastError = error }
        }
        throw lastError ?? SummaryError.structuredDecodeFailed
    }
}
```

要点对照：
- **采样参数**（原 `model_def.sampling`：`temperature/top_k/top_p/stop_tokens`）→ `GenerateParameters`（MLX 不直接用 GGUF stop_tokens，结束由 EOS / maxTokens / 约束解码 FSM 完成）。
- **`maxTokens`**：原 `DEFAULT_MAX_TOKENS=4096`（照搬，§13.8）。
- **取消**：原 `tokio::select!` 与 token 竞速、取消则 `shutdown` 子进程停推理。Swift 版用 `Task.checkCancellation()` + MLX `generate` 回调里检查 `Task.isCancelled` 返回 `.stop`（奠基 §4.3 流式 `generate` 的 `{ tokens in .more/.stop }` 回调）。无子进程可杀。
- **超时**：原 `GENERATION_TIMEOUT_SECS=900`（15 分钟）。Swift 版可选用 `Task` + `Task.sleep` 竞速或不设（进程内无 IPC 卡死风险）；保留 900s 语义可用 `withThrowingTaskGroup` 超时包裹。
- **MLX 内存**：`withMLXMemoryScope` 内 `autoreleasepool{}` 包推理、推理后 `MLX.GPU.clearCache()`，必要时 `MLX.GPU.set(cacheLimit:)`（奠基 §4.3）。
- **Metal shader**：MLX 的 Metal shader 库须由 **Xcode 构建**编进 `.app`（`swift build` CLI 不编，奠基 §4.3）；entitlements 需 `com.apple.security.cs.allow-jit`（奠基 §2.5）。

**删除的全部 sidecar 机制**（不实现）：`SidecarManager`、stdin/stdout 行式 JSON（`Request::Generate`/`Response`/`Error`）、`RequestGuard` 在途计数、`send_ping`/`{"type":"pong"}` 健康检查、空闲 `LLAMA_IDLE_TIMEOUT`(300s) 自动退出、`resolve_helper_binary`（`MEETILY_LLAMA_HELPER`/target-triple/`RESOURCE_DIR` 解析）、`shutdown_gracefully`(600s 等在途)/`force_shutdown_sidecar`、`MODEL_PATH_CACHE`、`init_sidecar_manager`。MLX 容器懒加载、ARC 释放、随进程退出，全部不需要。

---

### 13.8 内置 AI 模型注册表（替代 models.rs）

原 `models.rs` 是 GGUF 模型注册表（`ModelDef` 含 `gguf_file`/`download_url`/`layer_count` + Gemma3 prompt 模板）。Swift 版改为 **MLX 模型注册表** `BuiltInModelRegistry`，候选为 MLX 格式的本地小模型（中文摘要优先，奠基 §4.3 候选）。**保留**「推荐模型按内存挑」「可用摘要模型按优先级挑」的业务逻辑与常量。

```swift
struct BuiltInSampling: Codable, Sendable {
    var temperature: Double      // 采样温度
    var topP: Double
    // 原 top_k / stop_tokens：MLX 走 EOS + 约束解码 FSM，不需 GGUF stop_tokens
}

struct BuiltInModelDef: Codable, Sendable {
    var name: String             // "family:variant"，也是 DB 里 provider="builtin-ai" 时的 model 值
    var displayName: String
    var hfRepo: String           // HF 仓库 id（MLX safetensors），如 "mlx-community/Qwen3-1.7B-4bit"
    var registryKey: String      // 对应 LLMRegistry 常量名，如 "qwen3_1_7b_4bit"
    var sizeMB: Int
    var contextSize: Int         // 上下文窗口（§13.4 分块阈值用）
    var maxTokens: Int           // 生成上限，默认 DEFAULT_MAX_TOKENS=4096
    var sampling: BuiltInSampling
    var sha256: String?          // 关键文件期望哈希（CryptoKit 校验，可空）
    var description: String
}
```

`BuiltInModelRegistry` 候选模型（照搬奠基 §4.3 候选，中文摘要优先；复刻者按 Xcode 实测的 `LLMRegistry` 常量与 HF 仓库填实值）：

| name | registryKey (LLMRegistry) | hfRepo（示意） | sizeMB | contextSize | 说明 |
| --- | --- | --- | --- | --- | --- |
| `qwen3:1.7b` (display "Qwen3 1.7B (Fast)") | `qwen3_1_7b_4bit` | `mlx-community/Qwen3-1.7B-4bit` | ~1000 | 32768 | 默认/推荐基线，中文优 |
| `qwen3:4b` (display "Qwen3 4B (Balanced)") | `qwen3_4b_4bit` | `mlx-community/Qwen3-4B-4bit` | ~2400 | 32768 | 内存充足时推荐 |
| `gemma3:1b` (display "Gemma 3 1B (Fast)") | `gemma3_1B_qat_4bit` | `mlx-community/gemma-3-1b-it-qat-4bit` | ~1000 | 32768 | 备选 |
| `llama3.2:3b` (display "Llama 3.2 3B") | `llama3_2_3B_4bit` | `mlx-community/Llama-3.2-3B-Instruct-4bit` | ~1800 | 131072 | 备选 |

> 缓存目录 `~/.cache/huggingface/hub/`（与 hf CLI 互通，奠基 §4.3）或 `Application Support/<bundleID>/builtin-models/`（二选一，与 `BuiltInModelDownloader` 一致即可）。采样参数：`temperature/topP` 取各模型推荐值（Qwen3 建议 `temperature≈0.7, topP≈0.8`；具体以 Xcode 实测/模型卡为准）。

注册表函数（照搬原 `get_available_models`/`get_model_by_name`/`get_default_model`，去掉 GGUF 路径函数）：

```swift
enum BuiltInModelRegistry {
    static let all: [BuiltInModelDef] = [ /* 上表，顺序即优先级 */ ]
    static func model(named name: String) -> BuiltInModelDef? { all.first { $0.name == name } }
    static func defaultModel() -> BuiltInModelDef { all[0] }   // 列表首个

    static let DEFAULT_MAX_TOKENS = 4096                       // 照搬原常量
    // 删除：DEFAULT_IDLE_TIMEOUT_SECS(300)/GENERATION_TIMEOUT_SECS(900) 的 sidecar 语义；
    //       GEMMA3_TEMPLATE 字符串模板与 format_prompt（MLX chat template 由 Tokenizers 自动套用）。
}
```

**`recommendedModel()`（照搬原 `builtin_ai_get_recommended_model` 逻辑，§4.3）**：用 `ProcessInfo.processInfo.physicalMemory` 读总内存（替代 `sysinfo::System`）；macOS 且 RAM > 16GB → 推荐 `"qwen3:4b"`（原 `gemma3:4b`），否则 `"qwen3:1.7b"`（原 `gemma3:1b`）。无 app/state 参数（原 `builtin_ai_get_recommended_model` 也无）。

```swift
func recommendedModel() -> String {
    let gb = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    return gb > 16 ? "qwen3:4b" : "qwen3:1.7b"
}
```

**`availableSummaryModel()`（照搬原 `builtin_ai_get_available_summary_model`）**：强制 `refreshModels()`（重扫盘）后，从所有 `.available` 模型里按优先级挑最高者的 name；优先级 `qwen3:4b=2 > qwen3:1.7b=1 > 其它=0`（对应原 `gemma3:4b > gemma3:1b`），无可用返回 `nil`（onboarding 判断是否已有可用模型用）。

> Gemma3 prompt 模板（原 `GEMMA3_TEMPLATE` 含 `<start_of_turn>user`/`<end_of_turn>`/`<start_of_turn>model` + `format_prompt` 两次 replace）→ **删除**：MLX 用 `swift-transformers` 的 `Tokenizers` 自动套用各模型的 chat template（奠基 §1.4 依赖），不手拼。

---

### 13.7b 模型下载与状态（替代 model_manager.rs，HF + CryptoKit）

`BuiltInModelDownloader` 用 **`swift-huggingface`**（`HuggingFace` client，奠基 §4.3）下载 MLX 模型快照，**`CryptoKit.SHA256`** 校验，替代原 GGUF 断点续传 + 魔数校验。状态/进度类型保留语义：

```swift
struct DownloadProgress: Codable, Sendable {
    var downloadedBytes: Int64
    var totalBytes: Int64
    var downloadedMB: Double
    var totalMB: Double
    var speedMbps: Double
    var percent: Int            // 0...100
}

enum ModelStatus: Codable, Sendable, Equatable {
    case notDownloaded
    case downloading(progress: Int)            // 0...100
    case available
    case corrupted(fileSize: Int64, expectedMinSize: Int64)
    case error(String)                         // Swift enum 关联值正常 Codable（原 Rust internally-tagged bug 不存在）
}

struct ModelInfo: Codable, Sendable {
    var name: String
    var displayName: String
    var status: ModelStatus
    var path: URL
    var sizeMB: Int
    var contextSize: Int
    var description: String
    // 删除原 gguf_file 字段（无单 GGUF 文件，是 HF 快照目录）
}
```

下载行为（照搬原 `download_model_detailed` 的可保留语义，去掉 HTTP 断点续传细节）：

- **进度**：`HuggingFace` client 的 `downloadSnapshot(of:to:matching:progressHandler:)`（`Progress.fractionCompleted`，奠基 §4.3）→ 映射成 `DownloadProgress`。**进度上报节流照搬原 14.9**：percent 增长、或完成、或距上次 ≥ 500ms 才上报一次；速度按「上次上报以来字节 / 时间」算 MB/s。
- **并发保护**：`activeDownloads: Set<String>`，已在下载 → 抛 `"Download already in progress"`（照搬）。
- **取消**：`Task` 取消（替代 `cancel_download_flag`）；取消后状态置 `.notDownloaded`（照搬 `cancel_download` 立即置 NotDownloaded + 让 UI 响应）。
- **校验**：下载完成后对关键权重文件算 `CryptoKit.SHA256`，与 `def.sha256` 比对（替代 GGUF 魔数 `b"GGUF"` 校验）。失败 → 删目录、状态 `.error(...)`、移出 active、抛错（照搬「校验失败 → 删文件 + Error」）。
- **扫描 `scanModels`/`refreshModels`**：遍历注册表，检查 `modelsDir` 下对应 HF 快照目录是否存在且完整。允许 ±10% 大小偏差 → `.available`，否则 `.corrupted(fileSize, expectedMinSize)`（`expectedMin = sizeMB*0.9`），不存在 → `.notDownloaded`，读元数据失败 → `.error`（照搬 ±10% 区间与各状态判定）。正在下载的模型保留内存中现有 `.downloading` 状态不被覆盖（照搬）。
- **删除 `deleteModel`**：删快照目录，状态置 `.notDownloaded`（照搬）。
- **`isModelReady(name, refresh)`**：refresh=true 时先 `refreshModels()` 再判 `.available`（照搬）。

---

### 13.8b 内置 AI 命令映射（替代 summary_engine/commands.rs）

原 8 个 `builtin_ai_*` Tauri 命令 + `ModelManagerState` 全局状态 → `BuiltInAIService` 方法（奠基 §1.6）。无全局 `.manage`，无懒初始化样板（actor 构造即就绪）。原命令 → Swift 方法对照：

| 原命令 | Swift 方法 | 行为（照搬） |
| --- | --- | --- |
| `builtin_ai_list_models` | `listModels()` | 列全部模型 + 当前状态 |
| `builtin_ai_get_model_info` | `modelInfo(_:)` | 单模型信息 |
| `builtin_ai_download_model` | `downloadModel(_:progress:)` | 下载；进度经回调上报（替代 `app.emit("builtin-ai-download-progress", ...)`，见下） |
| `builtin_ai_cancel_download` | `cancelDownload(_:)` | 取消 + 状态置 cancelled/notDownloaded |
| `builtin_ai_delete_model` | `deleteModel(_:)` | 删模型（原命令无 `R` 泛型，Swift 无差别） |
| `builtin_ai_is_model_ready` | `isModelReady(_:refresh:)` | refresh 缺省 false |
| `builtin_ai_get_available_summary_model` | `availableSummaryModel()` | 扫盘后按优先级挑（§13.8） |
| `builtin_ai_get_recommended_model` | `recommendedModel()` | 按内存挑（§13.8，无参数） |

**下载进度事件**：原版用 `app.emit("builtin-ai-download-progress", {...})`（前端 listen）。Swift 版用 **`AsyncStream<DownloadProgress>`** 或 `@Observable` 进度属性（奠基 §2.1 `emit/listen → AsyncStream`），由 `OllamaDownloadModel` 同构的 `BuiltInDownloadModel`（@Observable，奠基 §2.2）驱动 UI。事件语义照搬：

- 进度回调里只发 `status:"downloading"`；**只有真正完成、校验通过后**才发一次 `status:"completed", progress:100`（照搬）。
- 失败时：若是取消（原 `"CANCELLED:"` 前缀）**不**发 error；否则发 `status:"error", error: msg`（照搬）。
- 取消命令发 `status:"cancelled", progress:0`（照搬）。

原事件 payload（前端监听）形态保留为进度模型字段（仅传输机制从 IPC emit 换成 AsyncStream）：

```json
{ "model": "qwen3:1.7b", "progress": 42, "downloaded_mb": 430.5, "total_mb": 1019.0, "speed_mbps": 12.3, "status": "downloading" }
{ "model": "qwen3:1.7b", "progress": 100, "downloaded_mb": 0, "total_mb": 0, "speed_mbps": 0, "status": "completed" }
{ "model": "qwen3:1.7b", "progress": 0, "downloaded_mb": 0, "total_mb": 0, "speed_mbps": 0, "status": "error", "error": "..." }
{ "model": "qwen3:1.7b", "progress": 0, "status": "cancelled" }
```

---

### 13.9 模板系统（替代 templates/）

原 `templates/` 模块（types/loader/defaults + `src-tauri/templates/*.json`）→ `TemplateService` + `Template`。模板文件名、结构、校验逻辑、逐字指令文本**全部照搬**（含 `psychatric_session.json` 的拼写——缺一个 i，奠基铁律 #9，不要「修正」）。

**类型（照搬原 `types.rs`）**：

```swift
struct TemplateSection: Codable, Sendable {
    var title: String
    var instruction: String
    var format: String                  // "paragraph" | "list" | "string"
    var itemFormat: String?             // serde rename item_format → JSON 键 "item_format"
    var exampleItemFormat: String?      // JSON 键 "example_item_format"
}

struct Template: Codable, Sendable {
    var name: String
    var description: String
    var sections: [TemplateSection]
}
```

> JSON 键用 snake_case（`item_format`/`example_item_format`），Swift 属性 camelCase，用自定义 `CodingKeys` 或 `.convertFromSnakeCase` 映射（注意 GRDB settings 表的 camelCase 例外不影响这里——模板是文件 JSON，不是 GRDB 表）。

**`Template` 方法（照搬，逐字文本不可改）**：

- `validate() throws`：name/description 非空、sections 非空、每个 section title/instruction 非空、`format ∈ {paragraph, list, string}`，否则抛具体错误字符串（照搬）。
- `toMarkdownStructure() -> String`：固定以 `"# <Add Title here>\n\n"` 开头，每个 section 输出 `"**\(title)**\n\n"`（照搬；此方法在结构化版用得少，但 `TemplateService` 仍提供，供模板预览/导出）。
- `toSectionInstructions() -> String`：被 `SummaryPromptBuilder` 并入 prompt（§13.5）。**第一行固定为主标题指令**（逐字照抄，含末尾换行，否则 prompt 偏移、模型生成标题行为会变）：

  ```
  - **For the main title (`# [AI-Generated Title]`):** Analyze the entire transcript and create a concise, descriptive title for the meeting.
  ```

  随后每个 section 输出一行 `- **For the '\(title)' section:** \(instruction).`（instruction 后**强制补一个英文句号** `.`，照搬）；若 section 有 `itemFormat`（优先）或 `exampleItemFormat`，再追加一行（注意前导两空格 + 反引号包裹格式串 + 句号，照搬）：

  ```
    - Items in this section should follow the format: `{format}`.
  ```

  每行结尾带 `\n`。

**加载器（`TemplateService`，照搬原 `loader.rs` 三级回退）**：

```swift
actor TemplateService {                                  // 或 Sendable struct（只读 + 文件 IO）
    init(bundledDir: URL,                                // Bundle.main Resources/templates（原 set_bundled_templates_dir）
         customDir: URL)                                 // Application Support/<bundleID>/templates/（原 dirs::data_dir/Meetily/templates）

    /// 原 get_template：三级回退 custom → bundled → builtin，都没有则报错并列可用 id
    func template(for id: String) async throws -> Template

    /// 原 validate_and_parse_template：JSONDecoder + validate()
    func validateAndParse(_ json: String) throws -> Template

    /// 原 list_template_ids：合并 builtin id + bundled *.json + custom *.json，去重排序
    func listTemplateIds() async -> [String]

    /// 原 list_templates：(id, name, description) 三元组
    func listTemplates() async -> [(id: String, name: String, description: String)]
}
```

三级回退（照搬）：
1. **custom**：`customDir/<id>.json`（用户数据目录，macOS `~/Library/Application Support/<bundleID>/templates/`）。
2. **bundled**：`bundledDir/<id>.json`（App Resources，`Bundle.main.url(forResource:id, withExtension:"json", subdirectory:"templates")`）。
3. **builtin**：编译期已知的内置注册表（见下）。

**内置默认（照搬原 `defaults.rs`，注册表只含 2 个）**：原用 `include_str!` 编译期嵌入。Swift 版从 Resources 读，但**内置 id 列表硬编码**为 `["daily_standup", "standard_meeting"]`（`listBuiltinTemplateIds`，照搬）。其余 JSON 走 bundled 回退。

**模板 JSON（`Resources/templates/*.json`，复刻者照抄）**——`daily_standup.json`（**默认模板，缺省 fallback id**）：

```json
{
  "name": "Daily Standup",
  "description": "Time-boxed daily updates for engineering/product teams.",
  "sections": [
    { "title": "Date", "instruction": "YYYY-MM-DD", "format": "string" },
    { "title": "Attendees", "instruction": "List of participants present", "format": "list" },
    { "title": "Yesterday", "instruction": "What I completed yesterday (short bullets)", "format": "list",
      "example_item_format": "| **Owner** | **Completed Work** |\n| --- | --- |" },
    { "title": "Today", "instruction": "Planned work for today (short bullets)", "format": "list",
      "example_item_format": "| **Owner** | **Planned Work** |\n| --- | --- |" },
    { "title": "Blockers", "instruction": "Any impediments and owner if known", "format": "list",
      "item_format": "| **Owner** | **Blocker** | Impact |\n| --- | --- | --- |" },
    { "title": "Notes", "instruction": "Optional quick notes or announcements", "format": "paragraph" }
  ]
}
```

`standard_meeting.json`：

```json
{
  "name": "Standard Meeting Notes",
  "description": "A standard template for general meetings, focusing on key outcomes and actions.",
  "sections": [
    { "title": "Summary", "instruction": "Provide a brief, one-paragraph executive summary of the entire meeting.", "format": "paragraph" },
    { "title": "Key Decisions", "instruction": "List the most important decisions made during the meeting.", "format": "list" },
    { "title": "Action Items", "instruction": "List all assigned tasks with their owners and due date. Always add reference transcript segment and timestamp in the table.", "format": "list",
      "item_format": "| **Owner** | Task | Due | Reference Transcript Segment | Segment Time stamp |\n| --- | --- | --- | --- | --- |" },
    { "title": "Discussion Highlights", "instruction": "Summarize the main topics of discussion, key arguments, and important insights.", "format": "paragraph" }
  ]
}
```

> `Resources/templates/` 下另放 `project_sync.json`、`retrospective.json`、`sales_marketing_client_call.json`、`psychatric_session.json`（**拼写如此，缺 i**，奠基铁律 #9）。它们不在内置注册表里，但作为 bundled resource 打包，经「bundled」回退可用，且出现在 `listTemplateIds()` 里。结构同上面 schema。XcodeGen 把整个 `Resources/templates/` 目录作为 folder reference 加入 target，运行时遍历 `Bundle.main` 子目录发现 `*.json`。

**模板命令返回结构（照搬原 `template_commands.rs`）→ `TemplateService` 方法（奠基 §1.6）**：

```swift
struct TemplateInfo: Codable, Sendable { var id: String; var name: String; var description: String }
struct TemplateDetails: Codable, Sendable { var id: String; var name: String; var description: String; var sections: [String] }
```

- `api_list_templates` → `listTemplates()` 映射成 `[TemplateInfo]`。
- `api_get_template_details` → 取单模板，把 section 标题列表（`sections.map(\.title)`）返回为 `TemplateDetails`。
- `api_validate_template` → `validateAndParse(_:)` 成功返回模板 `name`，失败返回错误串（供模板编辑器用）。

---

### 13.10 装配检查清单（替代 lib.rs 接线）

原 §14.14 在 `lib.rs` 做 `.manage`/startup spawn/`generate_handler!`/退出 hook/`tauri.conf.json` 打包。Swift 版对应清单：

1. **服务持有**：根 `AppModel`（奠基 §2.2）持有 `SummaryService`、`TemplateService`、`BuiltInAIService` 实例并 `.environment(_:)` 注入；无 `.manage(ModelManagerState)`。
2. **初始化**：`TemplateService(bundledDir: Bundle.main Resources/templates, customDir: Application Support/<bundleID>/templates)`；`BuiltInAIService(modelsDir: Application Support/<bundleID>/builtin-models, downloader:)`。无 startup 预初始化模型管理器（actor 构造即就绪），无 `set_bundled_templates_dir` 全局副作用（构造参数传入）。
3. **能力暴露**：原四个主摘要命令 + 三个模板命令 + 八个 `builtin_ai_*` 全部变成上述服务的 `async` 方法（奠基 §1.6），UI 侧 `await` 调用，无命令注册表。
4. **退出**：无 sidecar 强杀（`force_shutdown_sidecar` 删）；MLX 容器随进程退出释放。
5. **打包**：`Resources/templates/*.json` 作为 target resource 打包（XcodeGen folder reference）；entitlements 含 `com.apple.security.cs.allow-jit`（MLX Metal JIT）与 `com.apple.security.cs.disable-library-validation`（加载 MLX framework），见奠基 §2.5；MLX Metal shader 库由 Xcode Archive 编进 `.app`（奠基 §4.3）。
