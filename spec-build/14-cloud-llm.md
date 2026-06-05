## 14. 云端 LLM 提供商客户端 + 统一抽象 + Keychain

本章描述 Swift 版的「云端 LLM 提供商客户端层」：用 `URLSession`（含 SSE/NDJSON 流式）实现 Anthropic、OpenAI、Groq、OpenRouter、Ollama 五类提供商的访问，并把它们收口到一个统一抽象 `protocol SummaryProvider`（奠基 §4.5），由 `ProviderRegistry` 按 `ProviderKind` 分发。这一层有两类职责：

1. **元信息查询**：`listModels()`——给设置界面（§19）的模型下拉框拉可用模型列表，以及 Ollama 特有的本地服务管理（列/拉/删模型、查上下文长度、探活/代启动）。
2. **推理调用**：`generateNotes(...)`（非流式结构化）与 `streamNotes(...)`（流式增量文本）——被摘要服务（§15）按 chunk 调用，生成结构化会议纪要 JSON（数据形状见 §3.3）。

> **与原 Rust 实现的边界差异（重要）**：原项目把「元信息查询层」（`anthropic/groq/openai/openrouter/ollama` 五个目录，仅列模型 + Ollama 本地管理）与「推理调用层」（`summary/llm_client.rs` 的 `generate_summary`）拆成两套彼此不调用的独立代码。Swift 版**合并这两层**：同一个 `SummaryProvider` 实现既负责 `listModels()` 也负责 `generateNotes()/streamNotes()`，因为没有 FastAPI HTTP 后端（原推理层在后端、元信息层在前端 Tauri/Rust），单进程下不必再分。所有共享 endpoint 常量、鉴权头、模型 id 集中在各 provider 实现内。
>
> **被删除的依赖与机制**（只在此一句带过）：`reqwest`（→ `URLSession`）、`serde/serde_json`（→ `Codable`/`JSONDecoder`/`JSONEncoder`）、`tracing`/`log`（→ `os.Logger`）、`once_cell::Lazy` 全局 `static`（→ `actor` 内部缓存属性）、`tokio::sync::RwLock`（→ `actor` 串行）、`reqwest::blocking`（→ 统一 `async`）、Tauri `AppHandle`/`emit` 事件（→ `AsyncStream`/`@Observable` 进度）、Tauri 命令字符串（→ `async` 方法，映射见奠基 §1.6）、`lib_old_complex.rs` 等废弃文件（不存在）。

本章遵守奠基 §2 全部约定（并发、错误、日志、Keychain 铁律），数据契约引用 §3，被摘要服务消费见 §15，UI 设置面板见 §19。

### 14.1 统一抽象 `SummaryProvider`（奠基 §4.5）

所有云端 + 本地 HTTP 提供商实现同一协议。它是「元信息 + 推理」合一的接口（签名形态）：

```swift
import Foundation

/// 给设置界面下拉框的模型条目（统一形态，跨 provider）
struct ModelInfo: Codable, Identifiable, Sendable, Hashable {
    var id: String              // 模型唯一 id，如 "claude-opus-4-8"、"gpt-4o"、"llama3.2:1b"
    var displayName: String?    // 展示名（Anthropic 有；OpenAI 多为 nil）
    var ownedBy: String?        // 归属（Groq/OpenAI 的 owned_by）
    var contextLength: Int?     // 上下文窗口（OpenRouter/Ollama 有）
    var promptPrice: String?    // 单价（OpenRouter，保留字符串不解析）
    var completionPrice: String?
}

/// 一条发给 LLM 的聊天消息
struct ChatMessage: Codable, Sendable {
    enum Role: String, Codable, Sendable { case system, user, assistant }
    var role: Role
    var content: String
}

/// 统一提供商抽象：元信息查询 + 推理调用
protocol SummaryProvider: Sendable {
    /// 展示名（设置界面用）
    var displayName: String { get }
    /// 该 provider 是否本地（Ollama=true，云端=false）——影响 key 必填校验、流式策略
    var isLocal: Bool { get }

    /// 列出可用模型（元信息层）。失败策略各家不同，见 14.2/14.5/14.6。
    func listModels() async throws -> [ModelInfo]

    /// 非流式：发一组消息 + 结构化 schema，返回解析后的 SummaryResponse（§3.3）。
    /// 内部强制结构化输出（response_format/output_config.format/format/tool_use），
    /// 收口于 JSONDecoder().decode(SummaryResponse.self,...)；解码失败=校验失败（由调用方决定重试）。
    func generateNotes(model: String,
                       messages: [ChatMessage],
                       schema: JSONSchema) async throws -> SummaryResponse

    /// 流式：返回增量文本片段（Ollama 唯一真流式；云端可选实现用于 UI 进度）。
    /// 调用方自行拼接全文后再 decode；continuation.onTermination 里取消底层 task。
    func streamNotes(model: String,
                     messages: [ChatMessage],
                     schema: JSONSchema?) -> AsyncThrowingStream<String, Error>
}
```

`JSONSchema` 是一个轻量值类型，承载 `SummaryResponse` 的 JSON Schema（用于 OpenAI `json_schema`、Anthropic `output_config.format`、Ollama `format` 字段）。签名形态：

```swift
struct JSONSchema: Sendable {
    var name: String                 // schema 名，如 "summary_response"
    var root: [String: Any]          // 顶层 JSON Schema 对象（type/properties/required/additionalProperties:false）
    func asDictionary() -> [String: Any]      // 给 body 序列化
    static func forSummaryResponse() -> JSONSchema  // 由 §3.3 的 SummaryResponse 生成（见 14.9）
}
```

> **结构化强制总则（照搬 §3.3 末段）**：云端 OpenAI/Groq/OpenRouter 用 `response_format: {type:"json_schema", json_schema:{name, strict:true, schema}}`（schema 所有对象 `additionalProperties:false`、字段全进 `required`）；Anthropic 用原生 `output_config.format = {type:"json_schema", schema}`，必要时回退 `tool_use` 强制；Ollama 用 `format=<JSON schema>`。Swift 侧统一用 `JSONDecoder().decode(SummaryResponse.self, from:)` 收口（解码失败即校验失败 → 摘要服务重试，替代 pydantic 校验）。

### 14.2 共同设计模式（anthropic/groq/openai 同构 → 统一模板）

原项目里 anthropic/groq/openai 三个模块「结构几乎一模一样，套不同常量」。Swift 版把这套同构逻辑提取成 `listModels()` 的统一算法 + 各家差异常量。每个 provider 都是一个 `actor`（串行化访问 + 持有缓存属性），封装：

1. **列模型 endpoint** + 鉴权头；
2. **5 分钟缓存**：`actor` 内 `private var cache: (models: [ModelInfo], fetchedAt: Date)?`，TTL 常量 `private let cacheTTL: TimeInterval = 300`（5 分钟）；
3. **兜底模型列表** `fallbackModels`：无 key / 请求失败 / 解析失败 / 过滤后为空时返回（值照抄 14.3-14.5）；
4. **`isChatModel(_ id: String) -> Bool`**：id 转小写后关键字过滤，剔除非聊天模型；
5. **`clearCache()`**：API key 变更时清缓存（预留，供 §19 设置改 key 时调）。

**`listModels()` 统一算法（伪代码，对应原「主命令统一算法」）**：

```
func listModels() async throws -> [ModelInfo]:
    1. api key 规整（云端）：从 Keychain 读 key（见 14.8）；trim 后为空（或 nil）→
         logger.info("no key, return fallback"); return fallbackModels
       （Ollama 无 key，跳过此步）
    2. 读缓存：若 cache 存在且 Date().timeIntervalSince(cache.fetchedAt) < cacheTTL → return cache.models
    3. 构造 GET 请求到「列模型 endpoint」，超时 5s，带鉴权头：
         var req = URLRequest(url: modelsURL); req.timeoutInterval = 5
         设置鉴权头（见各家）
       await URLSession.shared.data(for: req)
         任何 throw（网络/超时）→ logger.warning; return fallbackModels
    4. guard (resp as? HTTPURLResponse)?.statusCode 在 200..<300 else
         → logger.warning(状态码); return fallbackModels
    5. try JSONDecoder().decode(XxxApiResponse.self, from: data)
         decode 失败 → logger.warning; return fallbackModels
    6. 过滤 + 映射：data.compactMap { isChatModel($0.id) ? ModelInfo(...) : nil }
    7. if models.isEmpty → logger.warning; return fallbackModels
    8. cache = (models, Date())
    9. return models
```

**关键边界行为（照搬）**：anthropic/groq/openai 三家策略是「**永不向 UI 报错**」——拿不到真实数据就静默降级到 fallback 返回。`listModels()` 对这三家几乎不会 throw（Swift 版没有 Rust 的 `RwLock` 中毒，更不会 throw）。这与 Ollama / OpenRouter「会真正 throw」形成对比（14.5/14.6）。

各家差异点（endpoint、鉴权、字段、过滤、fallback）见 14.3-14.5。三家的内部响应结构体（仅解码用），统一形态：列模型接口都返回 `{ "data": [ ... ] }`，故包裹体只有一个 `data` 字段。

```swift
// 三家共用的响应外层包裹形态（各家 element 不同）
private struct ListWrapper<E: Decodable>: Decodable { let data: [E] }
```

### 14.3 Anthropic 客户端（`AnthropicProvider`）

`actor AnthropicProvider: SummaryProvider`。`displayName = "Claude"`，`isLocal = false`。

**常量**：

```swift
private let modelsURL = URL(string: "https://api.anthropic.com/v1/models")!       // 列模型 GET
private let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!   // 推理 POST
private let anthropicVersion = "2023-06-01"                                       // anthropic-version 头
```

**鉴权头（列模型与推理共用）**：

```
x-api-key: <api_key>            // 从 Keychain 读，account="claude"（见 14.8）
anthropic-version: 2023-06-01
content-type: application/json  // POST 时
```

> API key 由本 provider 自己从 Keychain 读（`account="claude"`，因 settings 列名是 `anthropicApiKey`，§3.5 映射 `claude→anthropicApiKey`），不再由调用方传参（替代原 Rust 的 `apiKey: Option<String>` 入参）。

**列模型响应形态**（`GET /v1/models` 真实返回，照抄解析）：

```json
{
  "data": [
    {
      "id": "claude-opus-4-8",
      "type": "model",
      "display_name": "Claude Opus 4.8",
      "created_at": "2026-..."
    }
  ],
  "first_id": "...",
  "has_more": false,
  "last_id": "..."
}
```

内部解码结构体（签名形态）：

```swift
private struct AnthropicApiModel: Decodable {
    let id: String
    let display_name: String?
    // created_at 字段存在但不解码（Codable 自动忽略未声明字段）
}
```

**`isChatModel`**：仅保留 id 以 `claude-` 开头（小写比较）的模型。

**fallback 列表**（`(id, displayName)` 元组，映射成 `ModelInfo(id:, displayName:)`；id 用奠基 §4.5 给定的最新模型，**照抄、不加日期后缀**）：

```
("claude-opus-4-8",   "Claude Opus 4.8")     // 1M 上下文
("claude-sonnet-4-6", "Claude Sonnet 4.6")   // 推荐默认
("claude-haiku-4-5",  "Claude Haiku 4.5")
```

> 模型 id 用奠基 §4.5/Claude API 速查的权威别名 `claude-opus-4-8` / `claude-sonnet-4-6` / `claude-haiku-4-5`，**绝不追加 `-20xxxxxx` 日期后缀**（追加会 404）。原 Rust fallback 里的 `claude-sonnet-4-5-20250929` 等旧 id 不再使用。

**推理：`generateNotes` / `streamNotes`（`POST /v1/messages`）**。请求体（照抄字段名）：

```json
{
  "model": "claude-opus-4-8",
  "max_tokens": 8192,
  "system": "<可选 system message>",
  "messages": [{ "role": "user", "content": "<摘要 prompt，§3.5>" }],
  "output_config": { "format": { "type": "json_schema", "schema": { ... §3.3 schema ... } } },
  "stream": false
}
```

要点（照搬原 summary 层 Claude 细节 + Claude API 速查）：

- `max_tokens` 必填；原 Rust `ClaudeRequest` 写死 `max_tokens: 2048`，Swift 版沿用「写死」策略但取更宽的 `2048`（保持与原一致；如纪要超长可调，但保持默认 2048 以对齐原行为）。
- **`system` 是独立字段**（不放进 `messages`），与 OpenAI 兼容族把 system 放 `messages` 不同。摘要 prompt（§3.5）整段作为一条 `role:"user"` 消息；云端「无单独 system message」语义下，本字段通常留空或承载固定系统指令（按 §3.5：云端整段作用户消息，无单独 system）。
- **结构化输出**：首选原生 `output_config.format = {type:"json_schema", schema:<§3.3 schema>}`（Claude 结构化输出 GA）。**回退**：若某账号/模型不支持 `output_config`，改用 `tool_use` 强制——定义一个 `record_summary` 工具，`input_schema` 即 §3.3 schema，`tool_choice:{type:"tool", name:"record_summary"}`，从响应 `content[].type=="tool_use"` 的 `.input` 取结构化对象。
- **不发 `temperature`/`top_p`/`top_k`/`thinking.budget_tokens`**：奠基 §4.5 与 Claude API 速查明确 Opus 4.8/Sonnet 4.6 不接受采样参数与固定 thinking budget（发了会 400）。摘要是确定性结构化抽取，省略这些即可（如需思考，用 `thinking:{type:"adaptive"}`，但默认不开）。

**SSE 解析（`stream:true` 时）**——`AnthropicProvider` 的 `streamNotes` 伪代码：

```
func streamNotes(model:messages:schema:) -> AsyncThrowingStream<String, Error>:
  AsyncThrowingStream { continuation in
    let task = Task {
      var req = URLRequest(url: messagesURL)
      req.httpMethod = "POST"
      设置 x-api-key / anthropic-version / content-type
      req.httpBody = encode(body with stream:true, output_config.format:schema)
      let (bytes, resp) = try await URLSession.shared.bytes(for: req)
      guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
        continuation.finish(throwing: ProviderError.http(status)); return
      }
      for try await line in bytes.lines {
        // SSE 行形如 "event: <type>" 与 "data: <json>"；只处理 data 行
        guard line.hasPrefix("data:") else { continue }
        let json = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        let ev = try JSONDecoder().decode(AnthropicSSEEvent.self, from: Data(json.utf8))
        switch ev.type {
          case "content_block_delta":
            // delta.type == "text_delta" → 追加 delta.text
            // delta.type == "input_json_delta"（tool_use 路径）→ 追加 delta.partial_json
            if let t = ev.delta?.text { continuation.yield(t) }
            else if let j = ev.delta?.partial_json { continuation.yield(j) }
          case "message_stop":
            continuation.finish()
          case "message_start", "content_block_start", "content_block_stop", "message_delta", "ping":
            break   // 忽略
          default: break
        }
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in task.cancel() }
  }
```

Anthropic SSE 事件类型（照搬）：`message_start` / `content_block_start` / `content_block_delta`（`delta.type` 为 `text_delta` 或 `input_json_delta`）/ `content_block_stop` / `message_delta` / `message_stop`（外加偶发 `ping`）。`generateNotes` 走 `stream:false`，一次性 `data(for:)`，从 `content[0].text`（或 tool_use 的 `.input`）取全文后 `decode(SummaryResponse.self)`。

### 14.4 Groq / OpenAI / OpenRouter（`OpenAICompatibleProvider` 工厂复用）

这三家（加 Custom OpenAI 兼容端点）共享 OpenAI 兼容协议，用**一个**带参工厂类复用：

```swift
actor OpenAICompatibleProvider: SummaryProvider {
    let displayName: String
    let isLocal = false
    private let baseURL: URL              // 含路径前缀，见各家
    private let keychainAccount: String   // 从 Keychain 读 key 用的 account
    private let extraHeaders: [String: String]  // OpenRouter 的 HTTP-Referer / X-Title 等
    private let kind: Kind                 // .groq / .openai / .openrouter / .custom（控制 fallback 与列模型行为）

    init(displayName:, baseURL:, keychainAccount:, extraHeaders: = [:], kind:)
}
```

`baseURL` 即各家「OpenAI 兼容根」，列模型 = `baseURL/models`（OpenRouter 特殊，见下），推理 = `baseURL/chat/completions`。

**三家 baseURL / 鉴权 / Keychain account（照抄）**：

| Provider | baseURL | 列模型 | 推理 | 鉴权头 | Keychain account（§3.5 映射） |
| --- | --- | --- | --- | --- | --- |
| Groq | `https://api.groq.com/openai/v1` | `…/openai/v1/models` | `…/openai/v1/chat/completions` | `Authorization: Bearer <key>` | `groq`（`groqApiKey`） |
| OpenAI | `https://api.openai.com/v1` | `…/v1/models` | `…/v1/chat/completions` | `Authorization: Bearer <key>` | `openai`（`openaiApiKey`） |
| OpenRouter | `https://openrouter.ai/api/v1` | `…/api/v1/models` | `…/api/v1/chat/completions` | `Authorization: Bearer <key>` + `HTTP-Referer` + `X-Title` | `openrouter`（`openRouterApiKey`） |
| Custom OpenAI | 用户配置 endpoint | `<endpoint>/models` | `<endpoint>/chat/completions` | `Authorization: Bearer <key>` | 从 `customOpenAIConfig` JSON 读（§3.1，含 endpoint/apiKey/model/maxTokens/temperature/topP） |

> **Groq 路径含 `/openai/v1`**（这是它「OpenAI 兼容」的体现），所以工厂同一套代码换 baseURL 即可。**OpenRouter 列模型公开无鉴权**（`GET /api/v1/models` 不带 key），但推理需 key；OpenRouter 建议带 `HTTP-Referer`（你的 app 标识 URL，如 `https://com.meetily.ai`）与 `X-Title`（app 名 `My Meeting`）头，放 `extraHeaders`。

**列模型响应形态（OpenAI/Groq）**：

```json
{ "object": "list",
  "data": [ { "id": "gpt-4o", "object": "model", "created": 1715367049, "owned_by": "system" } ] }
```

```json
{ "object": "list",
  "data": [ { "id": "llama-3.3-70b-versatile", "object": "model", "owned_by": "Meta",
              "created": 1733447754, "active": true, "context_window": 131072 } ] }
```

内部解码（签名形态）：`OpenAICompatModel { id: String; owned_by: String? }`，包裹 `ListWrapper<OpenAICompatModel>`。映射 `ModelInfo(id:, ownedBy: owned_by)`。

**`isChatModel`（按 kind 分支，照抄过滤规则）**：

- **OpenAI**：必须「前缀属于聊天系列」**且**「不含非聊天关键字」。
  - 前缀任一（小写）：`gpt-`、`o1-`、`o3-`、`o4-`、`chatgpt-`。
  - 不得含（小写）：`embedding`、`tts`、`whisper`、`dall-e`、`babbage`、`davinci`、`instruct`、`realtime`、`audio`。
- **Groq**：保留 id **不含**以下任一子串者（小写）：`whisper`、`embed`、`guard`、`tool-use`。
- **OpenRouter**：**无 `isChatModel` 过滤**，原样返回全部模型（OpenRouter 模型量很大）。

**fallback 列表**：

- **OpenAI**（`[String]` → `ModelInfo(id:)`；**原样照抄含大小写不一致的 `Preview`**）：

```
gpt-5
gpt-5-mini
gpt-4o
gpt-4.1
gpt-4-turbo
gpt-3.5-turbo
gpt-4o-2024-11-20
gpt-4o-2024-08-06
gpt-4o-mini-2024-07-18
gpt-4.1-2025-04-14
gpt-4.1-nano-2025-04-14
gpt-4.1-mini-2025-04-14
o4-mini-2025-04-16
o3-2025-04-16
o3-mini-2025-01-31
o1-2024-12-17
o1-mini-2024-09-12
gpt-4-turbo-2024-04-09
gpt-4-0125-Preview
gpt-4-vision-preview
gpt-4-1106-Preview
gpt-3.5-turbo-0125
gpt-3.5-turbo-1106
```

  > 注释强调「限权 API key 列不出聊天模型时也用 fallback」——即 `listModels` step 7 的空列表兜底对 OpenAI 尤其重要（很多受限 key 列不出聊天模型）。

- **Groq**：仅一项 `"llama-3.3-70b-versatile"`，映射 `ModelInfo(id:)`（`ownedBy: nil`）。

**OpenRouter 的特殊性（与三家不同构，最简也最特殊，照搬）**：

- **列模型公开无鉴权**；Swift 版统一 `async`（原 Rust 是 `reqwest::blocking` 同步函数，Swift 不区分，仍走 `async URLSession`）。
- **无缓存**：OpenRouter 每次实时请求，不读 5 分钟缓存（`OpenAICompatibleProvider` 在 `kind == .openrouter` 时跳过缓存分支）。
- **列模型响应形态**（注意嵌套 + 字段可缺）：

```json
{ "data": [
  { "id": "anthropic/claude-3.5-sonnet",
    "name": "Anthropic: Claude 3.5 Sonnet",
    "context_length": 200000,
    "top_provider": { "context_length": 200000, "max_completion_tokens": 8192, "is_moderated": true },
    "pricing": { "prompt": "0.000003", "completion": "0.000015", "request": "0", "image": "0" } } ] }
```

  内部解码（签名形态，缺失字段可选）：

```swift
private struct OpenRouterApiModel: Decodable {
    let id: String
    let name: String?
    let context_length: Int?
    let top_provider: TopProvider?
    let pricing: Pricing?
    struct TopProvider: Decodable { let context_length: Int? }
    struct Pricing: Decodable { let prompt: String?; let completion: String? }
}
```

- **映射与字段优先级**（无参，无 `isChatModel`）：
  - `displayName`：取 `name`，缺失用字面量 `"Unknown"`。
  - `contextLength`：**优先** `top_provider.context_length`，缺失再回落顶层 `context_length`（`top_provider.context_length ?? context_length`）。
  - `promptPrice` / `completionPrice`：分别取 `pricing.prompt` / `pricing.completion`（保留字符串，不解析成数字）。
- **错误处理（与三家相反——`listModels()` 会真正 throw）**：
  - 请求失败 → `throw ProviderError.requestFailed("Failed to make HTTP request: \(e)")`。
  - HTTP 非 2xx → `throw ProviderError.http("HTTP request failed with status: \(status)")`。
  - JSON 解析失败 → `throw ProviderError.parse("Failed to parse JSON response: \(e)")`。
  - **无 fallback、无 `isChatModel` 过滤**，原样返回全部模型。

**推理：`generateNotes` / `streamNotes`（OpenAI 兼容族共用）**。请求体（`POST <baseURL>/chat/completions`，照抄字段名）：

```json
{
  "model": "<model>",
  "messages": [ { "role": "system", "content": "<摘要 prompt>" }, ... ],
  "max_tokens": 4096,
  "temperature": 0.0,
  "top_p": 1.0,
  "response_format": { "type": "json_schema",
    "json_schema": { "name": "summary_response", "strict": true, "schema": { ... §3.3 ... } } },
  "stream": false
}
```

要点（照搬原 OpenAI 兼容 `ChatRequest` 细节 + 奠基 §4.5）：

- **共用 `ChatRequest`**：`model` + `messages[{role,content}]` + 可选 `max_tokens`/`temperature`/`top_p`。`ChatResponse` 取 `choices[0].message.content`。Custom OpenAI 的 `max_tokens`/`temperature`/`top_p` 从 `customOpenAIConfig` JSON 读，其余用默认。
- **结构化强制**：`response_format:{type:"json_schema", json_schema:{name, strict:true, schema}}`，schema 所有对象 `additionalProperties:false`、字段全进 `required`（§3.3 末段）。
- **SSE 解析（`stream:true`）**：OpenAI 兼容 SSE 行 `data: {json}`，增量在 `choices[0].delta.content`；终止哨兵是字面量 `data: [DONE]`。`streamNotes` 伪代码：

```
for try await line in bytes.lines:
  guard line.hasPrefix("data:") else { continue }
  let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
  if payload == "[DONE]" { continuation.finish(); break }
  let chunk = try JSONDecoder().decode(OpenAIStreamChunk.self, from: Data(payload.utf8))
  if let delta = chunk.choices.first?.delta.content { continuation.yield(delta) }
```

  内部解码（签名形态）：`OpenAIStreamChunk { choices: [Choice] }`，`Choice { delta: Delta }`，`Delta { content: String? }`。

### 14.5 Ollama 客户端（`OllamaProvider`，本地服务管理）

Ollama 是本地运行的模型服务（默认 `http://localhost:11434`），客户端最复杂：要负责**列模型、拉模型（带流式进度）、删模型、查上下文窗口、探活、代启动**，并处理本地服务不可达、CLI 兜底、重试。`actor OllamaProvider: SummaryProvider`，`displayName = "Ollama"`，`isLocal = true`。

**全局/实例状态（替代原 `once_cell::Lazy static`，改为 actor 属性）**：

```swift
actor OllamaProvider: SummaryProvider {
    private var downloadingModels: Set<String> = []          // 正在下载，防重复（原 DOWNLOADING_MODELS）
    private let metadataCache = ModelMetadataCache(ttl: 300)  // 上下文窗口缓存，5 分钟（14.6）
    private let defaultEndpoint = "http://localhost:11434"
    private var endpoint: String { /* 从 settings 表 ollamaEndpoint 读，空则 defaultEndpoint */ }
}
```

> `endpoint` 来源于用户在设置里配的自定义地址（settings 表 `ollamaEndpoint` 列，迁移 `20251010153942_add_ollama_endpoint`，§3.1）。摘要服务（§15）在 provider 为 Ollama 时把它传进来；多数列模型/拉模型调用 endpoint 传空即用默认 localhost。

**错误枚举 `OllamaError`（照搬变体 + 面向用户的英文提示语，`LocalizedError`）**：

```swift
enum OllamaError: LocalizedError {
    case timeout
    case networkError(String)
    case invalidEndpoint(String)
    case serverError(String)
    case noModelsFound
    case parseError(String)
    var errorDescription: String? { switch self {
        case .timeout: return "Request timed out after 5 seconds. Please check if the Ollama server is running."
        case .noModelsFound: return "No models found on the Ollama server. Please pull models using 'ollama pull <model>'."
        // ... 其余变体对应英文提示，原样保留 ...
    } }
}
```

所有对外方法把错误经 `errorDescription`/`localizedDescription` 转成这些提示语（原 Rust 返回 `Result<_, String>`，Swift 直接 `throw OllamaError`，UI 取 `localizedDescription`）。

**数据结构（返回 UI 的形态，照搬）**：

```swift
struct OllamaListedModel: Codable, Identifiable, Sendable {
    var name: String
    var id: String         // 映射自 /api/tags 的 model 字段
    var size: String       // 已格式化为 "1.2 GB"
    var modified: String   // 映射自 modified_at
}
// 内部解码：OllamaApiModel { name; model; modified_at; size: Int64 }，包裹 { models: [OllamaApiModel] }
struct OllamaDownloadProgress: Sendable {   // 进度事件 payload
    var modelName: String
    var progress: Int      // 0..100
}
```

`listModels()`（SummaryProvider 协议方法）内部委托给下面的「列模型」逻辑，把 `OllamaListedModel` 映射成 `ModelInfo(id:, displayName: name)`。设置界面拉 Ollama 模型时也用同一路径（映射奠基 §1.6 的 `OllamaProvider`）。

#### 命令 1：列模型 `availableModels(endpoint:)`（原 `get_ollama_models`）

签名形态：`func availableModels(endpoint: String?) async throws -> [OllamaListedModel]`。流程（照搬）：

1. 若传入 endpoint，先 `validateEndpointURL`：非空时必须以 `http://` 或 `https://` 开头，否则 `throw .invalidEndpoint`。空串视为合法（用默认）。
2. 用「总超时 5s」包一层（`Task` + `Task.sleep` 竞速，或 `URLSession` 配 `timeoutIntervalForResource = 5`）调 `getModelsViaHTTPWithRetry(endpoint)`。
3. HTTP 成功但列表为空 → `throw .noModelsFound`；非空 → 返回。
4. HTTP 失败时：**仅当 endpoint 是 localhost / 空**（`isLocalhostEndpoint` 判断含 `localhost` / `127.0.0.1` / `::1`，或 nil/空）才回落 `getModelsViaCLI()`（执行本地 `ollama list`，见下）；远程 endpoint 不做 CLI 兜底，直接抛 HTTP 错误。
5. 总超时触发 → `throw .timeout`。

`getModelsViaHTTPWithRetry`（HTTP 重试 + 指数退避，照搬常量）：

- `maxRetries = 2`，`initialBackoffMs = 300`。退避 `initialBackoffMs * pow(2, attempt)`（即 300ms、600ms）。
- 「不可重试」：错误串含 `Invalid endpoint` 或 `404` 时立即返回不再重试。
- 全失败 → `throw .networkError("Failed after 2 retries: \(lastError)")`。

`getModelsViaHTTPAsync`：

- `baseURL = endpoint ?? "http://localhost:11434"`，`GET \(baseURL)/api/tags`，**单次请求超时 3s**。
- 区分超时 / 连接失败给不同 `.networkError` 文案（Swift 用 `URLError.Code.timedOut` / `.cannotConnectToHost` 区分）。
- 解码 `{ models: [OllamaApiModel] }`，映射 `id = model`、`size = formatSize(size)`、`modified = modified_at`。

`getModelsViaCLI`（非沙盒可用 `Foundation.Process`）：执行 `ollama list`，跳过表头行（`dropFirst(1)`），按空白分词，要求每行至少 4 列：`parts[0]=name`、`parts[1]=id`、`parts[2..4]` 拼 size、`parts[4...]` 拼 modified。无模型 → `throw .noModelsFound`。

`formatSize(_ size: Int64) -> String`：二进制阈值换算（<1024 用 B，<1024² 用 KB，<1024³ 用 MB，否则 GB；KB/MB/GB 保留一位小数）。

**`/api/tags` 响应形态（照抄解析）**：

```json
{ "models": [
  { "name": "llama3.2:1b", "model": "llama3.2:1b",
    "modified_at": "2024-10-01T12:00:00.000000000Z", "size": 1321098329,
    "digest": "...",
    "details": { "family": "llama", "parameter_size": "1.2B", "quantization_level": "Q8_0" } } ] }
```

#### 命令 2：拉模型 `pullModel(modelName:endpoint:)`（流式 NDJSON + 进度）

签名形态（进度走 `AsyncStream`，替代 Tauri `emit`）：

```swift
func pullModel(modelName: String, endpoint: String?)
    -> AsyncThrowingStream<OllamaDownloadProgress, Error>
```

流程（照搬）：

1. **去重**：若 `downloadingModels.contains(modelName)` → `throw .serverError("Model \(modelName) is already being downloaded")`；否则 `downloadingModels.insert(modelName)`。
2. `POST \(baseURL)/api/pull`，**请求超时 600s（10 分钟）**，请求体（**务必照抄**）：

```json
{ "name": "<model_name>", "stream": true }
```

3. HTTP 非 2xx → 从集合移除、yield/finish 一个 error、`throw`。
4. **流式解析 NDJSON（换行分隔 JSON）**：用 `URLSession.bytes(for:)` 的 `bytes.lines` 逐行 `JSONDecoder` 解析：
   - 若行内同时有 `completed` 与 `total`（整数）且 `total > 0`，算 `progress = Int(completed * 100 / total)`。**节流条件**：仅当 `progress != lastProgress` 且（`progress - lastProgress >= 1` 或 `progress == 100`）时才 `yield(OllamaDownloadProgress(modelName:, progress:))`，减少事件风暴。
   - 若行内有 `error` 字段 → 从集合移除、finish(throwing:)、`throw .serverError("Ollama error: \(error)")`。
5. 流结束后 `downloadingModels.remove(modelName)`，`continuation.finish()`（对应原 `-complete` 事件——UI 收到流正常结束即视为完成）。

> **事件语义映射**：原 Tauri 三事件 `ollama-model-download-progress` / `-complete` / `-error` → Swift 的 `AsyncThrowingStream<OllamaDownloadProgress, Error>`：进度 = `yield`，完成 = `finish()`，错误 = `finish(throwing:)`。UI（§19 模型管理）`for try await p in stream { 更新进度条 }`，`catch` 显示错误。进度 payload 仍是 `{ modelName, progress: 0..100 }` 形态。
>
> 超时文案保留提示用户改用 CLI：`"Download timed out. The model may be large, please try using the Ollama CLI: ollama pull \(modelName)"`。

#### 命令 3：删模型 `deleteModel(modelName:endpoint:)`

`DELETE \(baseURL)/api/delete`，**超时 30s**，请求体：

```json
{ "name": "<model_name>" }
```

非 2xx → `throw .serverError("Failed to delete model (HTTP \(status)): \(errorText)")`。区分超时 / 连接错误文案。

#### 命令 4：查上下文 `modelContext(modelName:endpoint:)`（原 `get_ollama_model_context`）

签名形态：`func modelContext(modelName: String, endpoint: String?) async -> Int`（**注意不 throws**）。委托给 `metadataCache.getOrFetch(modelName, endpoint:)`（14.6）。**关键容错**：即使 `getOrFetch` 失败，也不抛错，而是 `logger.warning` 后返回 `4000`（默认 4000 tokens），保证 UI 不被打断。

#### 探活与代启动（本地服务管理，非沙盒）

- **探活**：`GET \(baseURL)/api/version`，短超时（2s），200 即活。封装 `func isServiceReachable(endpoint:) async -> Bool`。
- **代启动**（仅 localhost 且探活失败时；非沙盒，奠基铁律 #10 允许 `Foundation.Process`）：
  - 优先 `Process` 启动 `ollama serve`，可执行路径 `/opt/homebrew/bin/ollama`（Apple Silicon Homebrew 默认）；
  - 找不到则回退 `open -a Ollama`（启动 Ollama.app）；
  - 启动后轮询 `/api/version`（带退避，最多若干秒）确认就绪再继续。
  - 封装 `func ensureServiceRunning(endpoint:) async throws`：远程 endpoint 不代启动，直接探活失败即抛错。

```
func ensureServiceRunning(endpoint:) async throws:
  if await isServiceReachable(endpoint) { return }
  guard isLocalhostEndpoint(endpoint) else { throw .networkError("Ollama not reachable at \(endpoint)") }
  if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ollama") {
    try Process.run("/opt/homebrew/bin/ollama", ["serve"])   // 后台
  } else {
    try Process.run("/usr/bin/open", ["-a", "Ollama"])
  }
  // 轮询就绪：最多 ~10s，退避；超时仍不通 → throw .timeout
```

#### 推理：`generateNotes` / `streamNotes`（`POST /api/chat`，NDJSON 流式）

请求体（照抄字段名 + §3.5 Ollama 细节）：

```json
{
  "model": "<model>",
  "messages": [ { "role": "system", "content": "<摘要 prompt>" } ],
  "format": { ... §3.3 JSON schema ... },
  "stream": true,
  "options": { "num_ctx": <由 modelContext 决定> }
}
```

要点（照搬 §3.5）：

- **Ollama 是唯一真流式**：摘要 prompt 放 `role:"system"` 消息，`stream:true`，`format=<schema>`。
- `streamNotes` 解析 **NDJSON**：每行一个 JSON，增量在 `message.content`，`done:true` 结束。伪代码：

```
for try await line in bytes.lines:
  let chunk = try JSONDecoder().decode(OllamaChatChunk.self, from: Data(line.utf8))
  if let c = chunk.message?.content { continuation.yield(c) }
  if chunk.done { continuation.finish(); break }
```

  内部解码：`OllamaChatChunk { message: Msg?; done: Bool }`，`Msg { content: String? }`。
- `generateNotes` 走 `stream:false`（或拼全部 NDJSON 行），取 `message.content` 全文后 `decode(SummaryResponse.self)`。
- **分块尺寸副作用（照搬 §3.4）**：Ollama 按模型名覆盖摘要分块——`model` 以 `phi4`/`llama` 开头 → `chunk_size=10000, overlap=1000`；否则 → `chunk_size=30000, overlap=1000`。该逻辑在摘要服务（§15）里按 provider/model 决定，本 provider 仅提供 `modelContext` 供其参考。

### 14.6 Ollama 上下文窗口元数据缓存（`ModelMetadataCache`，原 `ollama/metadata.rs`）

专门解决「自动探测 Ollama 模型上下文窗口大小（num_ctx / context_length）」，供摘要分块逻辑决定一次能塞多少文本。带 TTL 缓存 + 多级回退。

**公开类型与缓存（`actor`，替代 tokio `RwLock`）**：

```swift
struct ModelMetadata: Sendable {
    var name: String
    var contextSize: Int        // 上下文窗口 token 数
    var parameterCount: String  // 参数规模，如 "1.2B"
    var family: String          // 家族，如 "llama"
}

actor ModelMetadataCache {
    private struct Entry { let metadata: ModelMetadata; let fetchedAt: Date }
    private var cache: [String: Entry] = [:]
    private let ttl: TimeInterval
    init(ttl: TimeInterval)
    func getOrFetch(_ modelName: String, endpoint: String?) async throws -> ModelMetadata
    func clear()   // 测试/手动刷新
}
```

- **缓存键**：`"\(modelName)::\(endpoint ?? "default")"`——同名模型在不同 endpoint 下分别缓存。
- `getOrFetch`：先读缓存（命中且 `Date().timeIntervalSince(fetchedAt) < ttl` 则返回副本），否则 `fetchModelInfo` 抓取并写缓存。

**`fetchModelInfo` 抓取与解析（伪代码，照搬多级回退）**：

```
fetchModelInfo(modelName, endpoint):
  baseURL = endpoint ?? "http://localhost:11434"
  POST \(baseURL)/api/show, 超时 5s, body = { "name": modelName, "verbose": true }
  若 HTTP 非 2xx → return getFallbackMetadata(modelName)   // 注意：是返回 fallback，不 throw
  解码 OllamaShowResponse
  contextSize = extractContextFromModelInfo(model_info, family)        // 第 1 级
  if contextSize == ultimateFallback → contextSize = parseNumCtxFromModelfile(modelfile)  // 第 2 级
  if contextSize == ultimateFallback → 按 family（空则用 modelName）匹配 defaultContextSizes  // 第 3 级
  return ModelMetadata(name:, contextSize:, parameterCount: details.parameter_size, family: details.family)
```

**`/api/show` 请求体**：

```json
{ "name": "<model_name>", "verbose": true }
```

`OllamaShowResponse` 解码字段（均可缺，给默认值）：`modelfile: String`、`details: ModelDetails { family, parameter_size }`、`model_info: [String: AnyDecodable]`（verbose 模式才有，键如 `gemma3.context_length`、`llama.context_length`）。

> **上下文长度来源（奠基 §4.5）**：`/api/show` 的 `model_info["<arch>.context_length"]`，其中 `<arch>` 是模型架构家族名（如 `llama`/`gemma3`/`qwen`）。

**三级 + 终极回退（含魔法常量，照抄）**：

```swift
private let defaultContextSizes: [(String, Int)] = [
    ("llama", 4096), ("mistral", 8192), ("phi", 2048), ("qwen", 8192),
    ("gemma", 8192), ("codellama", 16384), ("deepseek", 16384), ("neural-chat", 4096),
]
private let ultimateFallback = 4000
```

- **第 1 级 `extractContextFromModelInfo`**：在 `model_info` 字典里按键顺序找首个整数值：`"\(family).context_length"`、`"\(family).context_size"`、`"context_length"`、`"context_size"`（如 `gemma3.context_length`、`llama.context_length`）。找不到返回 `ultimateFallback`（4000）作「未命中」哨兵。
- **第 2 级 `parseNumCtxFromModelfile`**：用 `NSRegularExpression`，正则 `PARAMETER\s+num_ctx\s+(\d+)`，从 modelfile 文本抓 `PARAMETER num_ctx <n>`。找不到返回 `ultimateFallback`。
- **第 3 级**：取 family（空则用 modelName），小写后用 `.contains(fam)` 匹配 `defaultContextSizes` 第一条命中项尺寸。
- **`getFallbackMetadata`（HTTP 失败时整体回退）**：把 modelName 小写后 `.contains(family)` 匹配 `defaultContextSizes`，命中用对应尺寸否则 `ultimateFallback`；family 取 modelName 按 `:` 切第一段（再退按 `-` 切），缺省 `"unknown"`；`parameterCount` 设 `"unknown"`。

**单元测试（一并提供以锁定行为，照搬断言数值）**：覆盖 `parseNumCtxFromModelfile` 的标准 / 多空格 / 缺失 / 多参数情形，以及 `getFallbackMetadata` 对 `llama3.2:1b`→4096、`mistral:7b`→8192、`phi4:latest`→2048、`unknown-model:latest`→`ultimateFallback`(4000) 的断言。这些断言把常量与匹配规则钉死，复刻不可偏离。

### 14.7 提供商抽象与分发（`ProviderRegistry` 替代 Rust match）

原 summary 层用 `enum LLMProvider` + `from_str` 字符串映射做分发。Swift 版用 `enum ProviderKind` + 工厂 `ProviderRegistry`（替代 Rust `match`），被摘要服务（§15）调用：

```swift
enum ProviderKind: String, Sendable, CaseIterable {
    case openai, claude, groq, ollama, openrouter, builtinAI, customOpenAI, gemini
    /// 大小写不敏感解析（照搬原 from_str 映射）
    static func from(_ s: String) -> ProviderKind? {
        switch s.lowercased() {
        case "openai": return .openai
        case "claude": return .claude
        case "groq": return .groq
        case "ollama": return .ollama
        case "openrouter": return .openrouter
        case "builtin-ai", "local-llama", "localllama": return .builtinAI
        case "custom-openai": return .customOpenAI
        case "gemini": return .gemini
        default: return nil
        }
    }
}

struct ProviderRegistry: Sendable {
    /// 按 kind 造对应 SummaryProvider 实例（工厂）。builtinAI 走 §13 的 MLX，
    /// 不在本章；这里只造云端 + Ollama 的 SummaryProvider。
    func provider(for kind: ProviderKind) -> SummaryProvider? {
        switch kind {
        case .claude:       return AnthropicProvider()
        case .openai:       return OpenAICompatibleProvider(displayName:"OpenAI",
                              baseURL: URL(string:"https://api.openai.com/v1")!,
                              keychainAccount:"openai", kind:.openai)
        case .groq:         return OpenAICompatibleProvider(displayName:"Groq",
                              baseURL: URL(string:"https://api.groq.com/openai/v1")!,
                              keychainAccount:"groq", kind:.groq)
        case .openrouter:   return OpenAICompatibleProvider(displayName:"OpenRouter",
                              baseURL: URL(string:"https://openrouter.ai/api/v1")!,
                              keychainAccount:"openrouter",
                              extraHeaders:["HTTP-Referer":"https://com.meetily.ai", "X-Title":"My Meeting"],
                              kind:.openrouter)
        case .ollama:       return OllamaProvider()
        case .customOpenAI: return makeCustomOpenAI()  // 从 customOpenAIConfig JSON 读 endpoint/key（§3.1）
        case .gemini:       return makeGemini()        // OpenAI 兼容端点或专用，见下注
        case .builtinAI:    return nil                 // 进程内 MLX，见 §13
        }
    }
}
```

> **`gemini` 说明（原文未含，合理假设）**：原 §15 五模块不含 Gemini，但 settings 表有 `geminiApiKey`（迁移 `20251229000000`，§3.1）且 §3.5 provider 合法值含 `'gemini'`。Swift 版把 Gemini 当作「OpenAI 兼容端点」复用 `OpenAICompatibleProvider`（baseURL 用 Google 的 OpenAI 兼容路径，account `gemini` → `geminiApiKey`）。**此处的 Gemini baseURL 与是否走 OpenAI 兼容路径需 Xcode 实测/联网核实确认**；若 Gemini 不兼容则需单独实现（不在本章基线范围，标记为待确认）。

**元信息层 vs 推理层（合并后的边界说明）**：在 Swift 版里同一个 `SummaryProvider` 实例既 `listModels()` 又 `generateNotes()/streamNotes()`，但内部仍是不同 endpoint：列模型走 `/models`、`/api/tags`；推理走 `/chat/completions`、`/v1/messages`、`/api/chat`。对照表（与本章列模型 endpoint 互证）：

| Provider | 列模型 endpoint | 推理 endpoint | 鉴权 |
| --- | --- | --- | --- |
| OpenAI | `https://api.openai.com/v1/models` | `https://api.openai.com/v1/chat/completions` | `Authorization: Bearer` |
| Groq | `https://api.groq.com/openai/v1/models` | `https://api.groq.com/openai/v1/chat/completions` | `Authorization: Bearer` |
| OpenRouter | `https://openrouter.ai/api/v1/models` | `https://openrouter.ai/api/v1/chat/completions` | `Authorization: Bearer`（列模型公开） |
| Claude | `https://api.anthropic.com/v1/models` | `https://api.anthropic.com/v1/messages` | `x-api-key` + `anthropic-version: 2023-06-01` |
| Ollama | `{host}/api/tags` | `{host}/api/chat`（host 默认 `http://localhost:11434`） | 无 |

**API key 缺失策略（照搬 §3.5）**：摘要服务调 `generateNotes` 前经 `SettingsRepository.apiKey(for:)` 读 key（实际从 Keychain，14.8），映射 `openai→openaiApiKey`、`claude→anthropicApiKey`、`groq→groqApiKey`、`ollama→`(无 key)、`openrouter→openRouterApiKey`、`gemini→geminiApiKey`。读不到非 Ollama 的 key 即抛错（全局级错误 → process 标 `failed`）。

### 14.8 API key 安全：Keychain（奠基 §2.6/§4.5）

API key **只进 Keychain**，绝不入 UserDefaults / 数据库明文。settings 表的 `*ApiKey` 列保留兼容（schema 不删，§3.1），但**运行时密钥走 Keychain**，列里不写真实 key。

**Keychain 约定（奠基 §4.5，照抄属性）**：

```
kSecClass        = kSecClassGenericPassword
kSecAttrService  = "MyMeeting"
kSecAttrAccount  = "<provider>"      // "openai"/"claude"/"groq"/"openrouter"/"gemini"
kSecAttrAccessible = kSecAttrAccessibleWhenUnlocked
value            = UTF8(key string)
upsert 策略      = 先删后加（SecItemDelete 再 SecItemAdd）
```

`account` 取值与 §3.5/14.4 的 provider 标识一致（不是 settings 列名）。封装一个 `KeychainStore`（签名形态）：

```swift
enum KeychainStore {
    static let service = "MyMeeting"
    /// upsert：先删后加
    static func setKey(_ key: String, account: String) throws {
        deleteKey(account: account)                       // SecItemDelete，忽略 errSecItemNotFound
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
            kSecValueData as String: Data(key.utf8),
        ]
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }
    static func key(account: String) -> String?           // SecItemCopyMatching，kSecReturnData
    static func deleteKey(account: String)                // SecItemDelete
}
```

> **谁读 key**：各云端 provider 在发请求前调 `KeychainStore.key(account:)` 取 key（替代原 Rust 的 `apiKey` 入参）。`SettingsRepository.apiKey(for:)`（§3 数据层）也走 `KeychainStore`，给摘要服务/设置界面统一入口。改 key 时（§19 设置面板保存）调 `KeychainStore.setKey(_:account:)` 并触发各 provider `clearCache()`（14.2）。
>
> **Custom OpenAI / transcript provider 的 key**：custom OpenAI 的 key 在 `customOpenAIConfig` JSON（§3.1）里，但同样不应明文落库——基线把它也迁到 Keychain（account 可用 `"custom-openai"`），JSON 里仅留 endpoint/model/maxTokens/temperature/topP。transcript_settings 表的各 `*ApiKey`（云端流式转录，§12）同理走 Keychain（与本章 summary key 各自 account，不冲突）。

### 14.9 `SummaryResponse` 的 JSON Schema（结构化输出 schema）

`JSONSchema.forSummaryResponse()` 由 §3.3 的 `SummaryResponse` 生成，供 OpenAI `json_schema`、Anthropic `output_config.format`、Ollama `format` 共用。**键名大小写/拼写照 §3.3 不可改**（`MeetingName`/`People`/`SessionSummary`/`CriticalDeadlines`/`KeyItemsDecisions`/`ImmediateActionItems`/`NextSteps`/`MeetingNotes`），`Block.type` 枚举只能 `text`/`bullet`/`heading1`/`heading2`，对象全 `additionalProperties:false`、字段全进 `required`。骨架（可照抄，部分对象省略以示形态）：

```json
{
  "type": "object",
  "additionalProperties": false,
  "properties": {
    "MeetingName": { "type": "string" },
    "People": {
      "type": "object", "additionalProperties": false,
      "properties": {
        "title": { "type": "string" },
        "blocks": { "type": "array", "items": { "$ref": "#/$defs/Block" } }
      },
      "required": ["title", "blocks"]
    },
    "SessionSummary":       { "$ref": "#/$defs/Section" },
    "CriticalDeadlines":    { "$ref": "#/$defs/Section" },
    "KeyItemsDecisions":    { "$ref": "#/$defs/Section" },
    "ImmediateActionItems": { "$ref": "#/$defs/Section" },
    "NextSteps":            { "$ref": "#/$defs/Section" },
    "MeetingNotes": {
      "type": "object", "additionalProperties": false,
      "properties": {
        "meeting_name": { "type": "string" },
        "sections": { "type": "array", "items": { "$ref": "#/$defs/Section" } }
      },
      "required": ["meeting_name", "sections"]
    }
  },
  "required": ["MeetingName","People","SessionSummary","CriticalDeadlines",
               "KeyItemsDecisions","ImmediateActionItems","NextSteps","MeetingNotes"],
  "$defs": {
    "Block": {
      "type": "object", "additionalProperties": false,
      "properties": {
        "id": { "type": "string" },
        "type": { "type": "string", "enum": ["text","bullet","heading1","heading2"] },
        "content": { "type": "string" },
        "color": { "type": "string" }
      },
      "required": ["id","type","content","color"]
    },
    "Section": {
      "type": "object", "additionalProperties": false,
      "properties": {
        "title": { "type": "string" },
        "blocks": { "type": "array", "items": { "$ref": "#/$defs/Block" } }
      },
      "required": ["title","blocks"]
    }
  }
}
```

> **`$ref`/`$defs` 兼容性提醒**：OpenAI/Anthropic 的结构化输出支持 `$ref`/`$defs`（见 Claude API 结构化输出限制），但**不支持递归 schema 与数值/长度约束**；上面的 schema 无递归、无数值约束，合规。Ollama 的 `format` 接受标准 JSON Schema；若某 Ollama 版本对 `$ref` 支持不佳，可在 `forSummaryResponse()` 里内联展开（不用 `$ref`）。该内联展开与否的实现细节可在 Xcode 实测各 provider 后定，但键名/枚举/required 集合恒定不变。

### 14.10 前端调用契约 → Swift 方法映射（奠基 §1.6）

原前端 `invoke('<命令名>', {参数})` → Swift `async` 方法（命令字符串消失）。本章相关映射（权威，复刻据此设计服务接口）：

```
invoke('get_anthropic_models',     { apiKey })              → await AnthropicProvider().listModels()
invoke('get_groq_models',          { apiKey })              → await groqProvider.listModels()
invoke('get_openai_models',        { apiKey })              → await openaiProvider.listModels()
invoke('get_openrouter_models')                              → await openrouterProvider.listModels()   // 无参/无 key
invoke('get_ollama_models',        { endpoint })            → await OllamaProvider().availableModels(endpoint:)
invoke('pull_ollama_model',        { modelName, endpoint }) → OllamaProvider().pullModel(modelName:endpoint:)  // 进度走 AsyncStream
invoke('delete_ollama_model',      { modelName, endpoint }) → await OllamaProvider().deleteModel(modelName:endpoint:)
invoke('get_ollama_model_context', { modelName, endpoint }) → await OllamaProvider().modelContext(modelName:endpoint:)  // 返回 Int
```

- `apiKey` 参数消失——各 provider 自己从 Keychain 读（14.8）。
- Ollama 下载进度：原监听 `ollama-model-download-progress`/`-complete`/`-error` 三事件 → `for try await p in pullModel(...) { 进度条 }` + `catch`（14.5）。
- 主要调用点（§19 设置/模型管理面板）：拉各家模型列表、拉/删 Ollama 模型、按 provider 选模型；摘要服务（§15）按 §1.6 的 provider 映射造 `SummaryProvider` 调 `generateNotes`/`streamNotes`。
