## 19. SwiftUI：模型管理与设置

本章覆盖「设置面板」相关的全部 SwiftUI 视图：四类模型管理器（Whisper、Parakeet、Qwen3-ASR、Built-in AI）、最大的设置视图 `SummaryModelSettingsView`（摘要 provider/model 配置）、设置 Tab 的容器、可复用表单组件（input/switch/select）、下载进度组件与全局下载吐司（toast），以及配套常量与类型。

这些视图全部位于 `MyMeeting/Views/Settings/`（外加可复用组件 `Views/Components/Form/`），通过 `@Environment` 读取 `@MainActor @Observable` 状态模型（见 §17），通过 `await` 调服务层方法（`SettingsRepository`/`WhisperEngine`/`ParakeetEngine`/`Qwen3ASREngine`/`BuiltInAIService`/各 `SummaryProvider`），用 `AsyncStream` / `Progress` 接收下载进度。原项目「前端组件 ↔ Tauri 命令 ↔ Rust」三层在 Swift 版坍缩为「SwiftUI 视图 ↔ async 方法/@Observable」（映射见 §17 与奠基 §1.6）。UI 提示统一用一个轻量 `ToastCenter`（@Observable，见 §22）替代原 `sonner` 的 `toast`。

> 命名约定提示（保留原项目的故意命名）：转录模型管理视图的**文件**叫 `WhisperModelManagerView.swift`，但对外暴露的类型名为 `ModelManagerView`（不带 Whisper 前缀，沿用原 React 文件 `WhisperModelManager.tsx` 默认导出 `ModelManager` 的约定）。`TranscriptSettingsView`（§18 转录设置）以 `ModelManagerView` 引用它。

本章不重复 §3（数据契约）、§9/§10/§11（本地转录引擎与各自模型管理服务）、§12（云端流式转录与 `transcript_settings`）、§13（摘要服务 + MLX built-in AI）、§14（云端 LLM provider + Keychain）已定义的契约；此处只描述**视图层**如何调用它们、绑定状态、渲染交互。所有 provider/model/key 的真正持久化（落 GRDB `settings`/`transcript_settings` 表、API key 落 Keychain）由 §3/§14 的 Repository 完成，本章视图只负责采集与触发。

---

### 19.1 设置面板整体结构（Tab 划分）

设置面板有两套并存的入口，复刻时都要保留：

1. **独立设置场景 `SettingsRootView`**（推荐主入口），承载于 App 的 `Settings { }` scene（macOS 标准「设置」窗口，⌘,）或一个 `WindowGroup(id: "settings")`。它内部用一套自绘 Tab 条（保留原五 Tab 划分）。
2. **旧式弹窗式 `SettingTabsView`**（被会议详情/侧边栏复用），Tab 划分与独立页不同（注意保留差异）。

#### 19.1.1 独立设置视图 `SettingsRootView`

`SettingsRootView` 定义一个**固定顺序**的 Tab 数组（用一个 `enum` + 静态数组，等价原 `TABS as const`），决定 Tab 顺序、文案与 SF Symbol 图标（替代原 `lucide-react`）：

```swift
enum SettingsTab: String, CaseIterable, Identifiable {
    case general              // label "General",        symbol "gearshape.2"
    case recording            // label "Recordings",     symbol "mic"
    case transcriptionModels  // rawValue "Transcriptionmodels"，label "Transcription", symbol "cylinder.split.1x2"  // database 图标
    case summaryModels        // rawValue "summaryModels"，label "Summary",       symbol "sparkles"
    case beta                 // label "Beta",           symbol "flask"  // FlaskConical 对应
    var id: String { rawValue }
}
```

> rawValue 照搬原 `value` 字符串（`'general'`/`'recording'`/`'Transcriptionmodels'`/`'summaryModels'`/`'beta'`，注意 `Transcriptionmodels` 的大小写就是原文如此）；它们用于持久化「上次停留 Tab」（`@AppStorage("settings.activeTab")`）。

各 Tab 内容映射（这是「转录模型 / 摘要模型 / provider key / 偏好 / beta」的实际分布，照搬）：

- `.general` → `PreferenceSettingsView`（通知开关、数据存储位置、分析授权开关，见 §19.8）。
- `.recording` → `RecordingSettingsView`（录音偏好，见 §7，不在本章范围）。
- `.transcriptionModels` → `TranscriptSettingsView`（转录引擎选择 + Whisper/Parakeet/Qwen3-ASR 模型管理器；转录 provider 的 API key 在这里，云端流式 key 见 §12 与 §19.4 末。`TranscriptSettingsView` 主体见 §18，但其下属的模型管理器在本章详写）。
- `.summaryModels` → `SummaryModelSettingsView`（自动摘要开关 + 内嵌 `SummaryModelConfigView`，即摘要 provider/model + provider API key 录入，见 §19.2/§19.3）。
- `.beta` → `BetaSettingsView`（beta 功能开关，见 §19.8）。

交互细节（复刻须照搬，否则视觉退化）：

- 用 `@State private var activeTab: SettingsTab = .general`，传给自绘 Tab 条作为受控选择。
- 自绘 Tab 条：`HStack { ForEach(SettingsTab.allCases) { tab in tabButton(tab) } }`；用 `@Namespace private var underlineNS` + `matchedGeometryEffect(id: "underline", in: underlineNS)` 在激活按钮下方渲染蓝色下划线（替代原 `framer-motion` 的 `layoutId="underline"` 弹簧动画；动画用 `.animation(.spring(response: 0.3, dampingFraction: 0.8), value: activeTab)`，对应原 `stiffness:400, damping:40`）。无需手算 `offsetLeft`/`offsetWidth`——`matchedGeometryEffect` 自动跟随激活按钮几何。
- 挂载时（`.task { }`）调用 `await settingsRepository.transcriptConfig()` 取回已保存的转录配置，写入 `ConfigModel`（§17，对应原 `ConfigContext.setTranscriptModelConfig`），**缺省值**：`TranscriptModelConfig(provider: "localWhisper", model: "large-v3", apiKey: nil)`。
- 顶部有「Back / Done」按钮：独立窗口用 `dismissWindow`，模态承载用 `@Environment(\.dismiss)`。

布局：整体 `.frame(minWidth: ..., minHeight: ...)`，顶部 sticky header（用 `.safeAreaInset(edge: .top)` 放标题 + Tab 条），内容区 `ScrollView`，内容最大宽度约束（对应原 `max-w-6xl`，用 `.frame(maxWidth: 1100)`）。macOS 26 Liquid Glass 由 26 SDK 自动获得，可对 header 用 `.glassEffect()`（见奠基 §4.6）。

#### 19.1.2 弹窗容器 `SettingTabsView`

旧式弹窗内容容器，导出类型 `SettingTabsView`。Tab 划分与独立视图不同（注意保留差异）：`transcriptSettings`（"Transcript"）、`modelSettings`（"Ai Summary"）、`recordingSettings`（"Preferences"）、`about`（"About"）。

参数契约（用 `@Binding` + 闭包替代原 React props；`ModelConfig` 见 §19.2.1）：

```swift
struct SettingTabsView: View {
    @Binding var modelConfig: ModelConfig
    var onSave: (ModelConfig) -> Void
    @Binding var transcriptModelConfig: TranscriptModelConfig
    var onSaveTranscript: (TranscriptModelConfig) -> Void
    @Binding var saveSuccess: Bool?            // 切 Tab 时清成功提示
    var defaultTab: String = "transcriptSettings"
}
```

行为：

- 维护 `@State private var selectedTab` 初值 `defaultTab`；`onChange(of: selectedTab)` 时 `saveSuccess = nil`（切 Tab 清除保存成功提示，对应原 `handleTabChange → setSaveSuccess(null)`）。
- `modelSettings` Tab 渲染 `SummaryModelConfigView(config: $modelConfig, onSave: onSave, skipInitialFetch: false)`（不跳过初始拉取，让它自己加载配置）。
- `transcriptSettings` Tab 渲染 `TranscriptSettingsView(config: $transcriptModelConfig)`（`onSave` 在旧弹窗内未启用，对应原注释掉）。
- `recordingSettings` → `RecordingSettingsView`，`about` → `AboutView`。
- 容器高度上限对应原 `max-h-[calc(100vh-10rem)] overflow-y-auto`：用 `ScrollView` + `.frame(maxHeight: ...)`。

---

### 19.2 摘要模型配置：`SummaryModelConfigView`（本章最大视图）

这是「AI 摘要（summarization）」provider/model 的核心配置视图（对应原 `ModelSettingsModal.tsx`，约 1405 行）。它**不是全屏 modal**——只渲染表单内容（标题 "Model Settings"、provider 下拉、model 选择、API key 输入、各 provider 专属区块、底部 Save 按钮），容器外观由外层（`SettingTabsView` 或 `SummaryModelSettingsView` 卡片）决定。

#### 19.2.1 核心类型 `ModelConfig`

复刻者必须照抄字段（被 `ConfigModel`、`SummaryModelSettingsView`、旧 `SettingsModalsView` 等共享）。`provider` 用一个固定枚举（值照搬原字符串）：

```swift
enum SummaryProviderKind: String, Codable, Sendable, CaseIterable {
    case ollama, groq, claude, openai, openrouter
    case builtinAI = "builtin-ai"
    case customOpenAI = "custom-openai"
    // Swift 版另含 gemini（见 §3.5/§14），按需追加 case gemini
}

struct ModelConfig: Codable, Sendable, Equatable {
    var provider: SummaryProviderKind
    var model: String
    var whisperModel: String
    var apiKey: String?
    var ollamaEndpoint: String?
    // Custom OpenAI 字段
    var customOpenAIEndpoint: String?
    var customOpenAIModel: String?
    var customOpenAIApiKey: String?
    var maxTokens: Int?
    var temperature: Double?
    var topP: Double?
}
```

视图内部还用到几个**局部模型类型**（对应各自 fetch 命令返回结构，复刻服务端时须对齐；统一记为 `ModelInfo` 的特化或独立 struct）：`OllamaModel { name; id; size; modified }`、`OpenRouterModel { id; name; contextLength?; promptPrice?; completionPrice? }`、`OpenAIModel { id }`、`AnthropicModel { id; displayName? }`、`GroqModel { id; ownedBy? }`。这些字段对应 §14 各 provider `listModels()` 的返回。

> 注意 JSON 键：原项目 `OpenRouterModel` 用 snake_case（`context_length`/`prompt_price`/`completion_price`），Swift `Codable` 用 `convertFromSnakeCase` 或自定义 `CodingKeys` 对齐 §14 客户端解析。

#### 19.2.2 视图参数

```swift
struct SummaryModelConfigView: View {
    @Binding var config: ModelConfig
    var onSave: (ModelConfig) -> Void
    var skipInitialFetch: Bool = false   // 父视图自管配置时跳过初始拉取
    @Environment(ConfigModel.self) private var configModel
    @Environment(OllamaDownloadModel.self) private var ollamaDownload  // §17
    @Environment(ToastCenter.self) private var toast
}
```

关键装配点：视图**优先用 `ConfigModel`**（§17，对应原 `ConfigContext`），`@Binding config` 仅作回退兼容。即真正的 `modelConfig`/`setModelConfig`、`providerApiKeys`、`updateProviderApiKey(provider:key:)` 都从 `configModel` 读写；`configModel` 缺失（如旧弹窗独立使用）时才退回 `$config`。这对应原：

```
const modelConfig    = configContext?.modelConfig    || propsModelConfig;
const setModelConfig = configContext?.setModelConfig || propsSetModelConfig;
const providerApiKeys      = configContext?.providerApiKeys;
const updateProviderApiKey = configContext?.updateProviderApiKey;
```

#### 19.2.3 Fallback 模型清单（魔法常量，照抄）

当某 provider 的在线模型列表拉取失败或无 API key 时使用（值逐字保留）：

```swift
let OPENAI_FALLBACK_MODELS = ["gpt-4o","gpt-4o-mini","gpt-4-turbo","gpt-4","gpt-3.5-turbo","o1","o1-mini","o3","o3-mini"]
let CLAUDE_FALLBACK_MODELS = ["claude-sonnet-4-5-20250929","claude-haiku-4-5-20251001","claude-opus-4-5-20251101","claude-3-5-sonnet-latest"]
let GROQ_FALLBACK_MODELS   = ["llama-3.3-70b-versatile","llama-3.1-70b-versatile","mixtral-8x7b-32768","gemma2-9b-it"]
```

> 这些是 UI 兜底清单，与 §14 各 provider 客户端实际可用模型相互独立；复刻时照搬字符串不要改动。

#### 19.2.4 `modelOptions`（按 provider 计算的下拉候选）

用一个计算属性按当前 provider 返回候选 model 名数组（对应原 `modelOptions` Record）：

```swift
var modelOptions: [String] {
    switch config.provider {
    case .ollama:       return ollamaModels.map(\.name)
    case .claude:       return claudeModels.isEmpty ? CLAUDE_FALLBACK_MODELS : claudeModels
    case .groq:         return groqModels.isEmpty   ? GROQ_FALLBACK_MODELS   : groqModels
    case .openai:       return openaiModels.isEmpty ? OPENAI_FALLBACK_MODELS : openaiModels
    case .openrouter:   return openRouterModels.map(\.id)
    case .builtinAI:    return builtinAiModels.map(\.name)
    case .customOpenAI: return customOpenAIModel.isEmpty ? [] : [customOpenAIModel]  // 手动填写
    }
}
```

（`ollamaModels`/`claudeModels`/`groqModels`/`openaiModels`/`openRouterModels`/`builtinAiModels` 为本视图 `@State` 列表。）

#### 19.2.5 派生状态与按钮可用性（照搬规则）

- `requiresApiKey` = provider ∈ {`.claude`, `.groq`, `.openai`, `.openrouter`}（这四个走「provider API key」输入框；`.ollama` / `.builtinAI` / `.customOpenAI` 不需要这个统一 key 框）。
- `ollamaEndpointChanged` = provider==`.ollama` 且 `ollamaEndpoint.trimmed != lastFetchedEndpoint.trimmed`（端点改了但还没拉过模型）。
- `isCustomOpenAIInvalid` = provider==`.customOpenAI` 且（endpoint 或 model 为空）。
- `isDoneDisabled`（底部 Save 按钮是否禁用）= `(requiresApiKey && apiKey.trimmed.isEmpty) || (provider==.ollama && ollamaEndpointChanged) || isCustomOpenAIInvalid`。

#### 19.2.6 初始化与同步（一组 `.task` / `.onChange`）

原项目用一串 `useEffect`；Swift 版用 `.task`（挂载/依赖变化触发）+ `.onChange(of:)`。逐条保留语义：

1. **拉取摘要配置**：`skipInitialFetch` 为 true 仅标记已加载（父视图如 `SummaryModelSettingsView` 自管）；否则 `await settingsRepository.modelConfig()` 写入 config。若返回 provider 非 ollama 且无 apiKey，则补 `await keychain.apiKey(for: provider)`（对应原 `api_get_api_key`，§14 实际从 Keychain）。若 provider==`.customOpenAI`，再 `await settingsRepository.customOpenAIConfig()` 回填 endpoint/model/apiKey/maxTokens/temperature/topP。用一个 `@State hasLoadedInitialConfig = false` 防重。
2. **拉取自动生成设置**：`await settingsRepository.autoGenerateSetting() -> Bool` 写入 `@State autoGenerateEnabled`（默认 true）。注意对应 UI（auto-generate switch）原本就被注释，**仅保留状态拉取**，不渲染开关。
3. **同步 `ollamaEndpoint`**：`.onChange(of: config.ollamaEndpoint)` 把父变更下推到本地 `@State ollamaEndpoint`。
4. **同步 custom-openai 字段**：provider==`.customOpenAI` 时把 `config.customOpenAI*` / maxTokens / temperature / topP 同步到本地 `@State`。
5. **切走 ollama 时清理**：`.onChange(of: config.provider)`，provider 非 `.ollama` 时 `hasAutoFetched = false`、清空 `ollamaModels`、清 `error`、`ollamaNotInstalled = false`。
6. **端点变化时恢复缓存或清空**：`modelsCache`（`@State var modelsCache: [String: [OllamaModel]] = [:]`，按 endpoint 缓存模型）；端点变了若有缓存则恢复并更新 `lastFetchedEndpoint`，否则清空允许重新拉取。
7. **provider 切换时同步统一 apiKey**：当 `requiresApiKey` 且 provider≠`.customOpenAI`，从 `configModel.providerApiKeys[provider]` 取对应 key 写入本地 `@State apiKey` 并据此设 `isApiKeyLocked`（有值则锁定）。
8. **Ollama 端点 URL 防抖校验**：`ollamaEndpoint` 变更后 **500ms** 校验，结果写 `@State endpointValidationState: EndpointValidation`（`.valid` / `.invalid` / `.none`）。防抖用一个可取消 `Task`（`debounceTask?.cancel()` + `try await Task.sleep(for: .milliseconds(500))` + `try Task.checkCancellation()`）替代原 `setTimeout`。校验函数 `validateOllamaEndpoint(_:)`：空字符串视为合法（用默认端点）；否则用 `URL(string:)` 解析并要求 `scheme` 为 `http` 或 `https`。
9. **首次自动拉 ollama 模型**：provider==`.ollama` 且未拉过时调用 `fetchOllamaModels(silent: skipInitialFetch)`（silent 为 true 时不弹错误 toast）。
10. **provider+apiKey 触发在线模型拉取**：openai/claude/groq 在 provider 匹配且 `apiKey.trimmed` 非空时分别调用 `loadOpenAIModels`/`loadClaudeModels`/`loadGroqModels`。
11. **从持久缓存恢复 model**：当某 provider 的异步模型列表就绪、但当前 `config.model` 不在候选内时，从 `providerModelMap`（`@AppStorage("providerModelMap")` 的 `[String:String]`，对应原 localStorage）恢复该 provider 上次选过的 model。
12. **Ollama 后台下载完成刷新**：用 `@State previousDownloading: Set<String>` 对比 `ollamaDownload.downloadingModels`（§17），发现某 model 从「下载中」消失即 `await fetchOllamaModels(silent: true)` 刷新列表。
13. **apiKey 变空自动解锁**：`.onChange(of: apiKey)`，无内容时 `isApiKeyLocked = false`。

#### 19.2.7 各 provider 模型拉取函数（签名形态）

底层全部走 §14 的 `SummaryProvider.listModels()` 与 `OllamaProvider`，**没有 invoke 字符串**：

```swift
func fetchOllamaModels(silent: Bool = false) async       // OllamaProvider(endpoint:).listModels()
func loadOpenRouterModels() async                        // OpenRouterProvider().listModels()
func loadBuiltinAiModels() async                         // builtInAIService.listModels()
func loadOpenAIModels(key: String?) async                // OpenAIProvider(apiKey:).listModels()
func loadClaudeModels(key: String?) async                // AnthropicProvider(apiKey:).listModels()
func loadGroqModels(key: String?) async                  // GroqProvider(apiKey:).listModels()
func fetchApiKey(for provider: SummaryProviderKind) async // keychain.apiKey(for:)
```

行为要点（照搬）：

- `fetchOllamaModels`：先校验 URL；endpoint 取 `ollamaEndpoint.trimmed.isEmpty ? nil : ollamaEndpoint.trimmed`；成功后写 `ollamaModels`、`lastFetchedEndpoint`、写入 `modelsCache`、`ollamaNotInstalled = false`；失败时若 `isOllamaNotInstalledError(message)`（工具函数，见 §22）为真则置 `ollamaNotInstalled`，非 silent 时 `toast.error(...)`。
- `loadOpenRouterModels` / `loadBuiltinAiModels` 都有「已加载则直接 return」短路（`!list.isEmpty`）。`loadBuiltinAiModels` 在无选中 model 时自动选第一个 `status` 为 `.available` 的模型。
- openai/claude/groq 三个：key 为空时清空对应列表（从而回退到 fallback 清单）；拉取异常时同样清空回退。

#### 19.2.8 保存逻辑 `handleSave`（核心，复刻须精确）

```swift
func handleSave() async
```

步骤（逐条照搬，含边界）：

1. **若 provider==`.customOpenAI`**：先 `await settingsRepository.saveCustomOpenAIConfig(endpoint:apiKey:model:maxTokens:temperature:topP:)`。`endpoint`/`model` 为 trim 后字符串；`apiKey` = `customOpenAIApiKey.trimmed.isEmpty ? nil : customOpenAIApiKey.trimmed`；`maxTokens` = `customMaxTokens.isEmpty ? nil : Int(customMaxTokens)`；`temperature`/`topP` = `Double(...)` 或 nil。失败则 `toast.error(...)` 并 `return`（不继续保存）。
2. 组装 `updatedConfig`（在 `config` 基础上）：
   - `apiKey` = `apiKey.trimmed.isEmpty ? nil : apiKey.trimmed`。
   - `ollamaEndpoint` = provider==`.ollama` 时 `ollamaEndpoint.trimmed`（空转 nil），否则沿用旧值。
   - 全套 `customOpenAI*` / maxTokens / temperature / topP：仅当 provider==`.customOpenAI` 时填值，否则 nil。
   - `model` = provider==`.customOpenAI` 时取 `customOpenAIModel.trimmed`，否则 `config.model`。
3. 写回 config（`config = updatedConfig`，或经 `configModel.setModelConfig`）。
4. **写 `providerModelMap`**：`map[provider.rawValue] = model`（`@AppStorage`，持久化每个 provider 上次确认的 model）。
5. 若有 `configModel.updateProviderApiKey` 且 key 非空且 provider≠`.customOpenAI`，调用 `await configModel.updateProviderApiKey(provider, apiKey)` 把 key 同步进 ConfigModel（由其负责持久化到 Keychain，见 §14）。
6. 调 `onSave(updatedConfig)`（实际 GRDB 落库由父视图的 onSave 完成，见 §19.3）。

> 关键：`SummaryModelConfigView` 本身**不直接写 `settings` 表**（custom-openai 配置除外，那是单独的 `customOpenAIConfig` 列）。把 `provider/model/whisperModel/apiKey/ollamaEndpoint` 持久化的职责委托给父视图传入的 `onSave`（见 `SummaryModelSettingsView.handleSaveModelConfig`，§19.3）。

#### 19.2.9 其它服务调用

- `testCustomOpenAIConnection()`：`await openAICompatibleProvider.test(endpoint:apiKey:model:) -> (status: String, message: String)`（§14），成功/失败用 toast 反馈。对应原 `api_test_custom_openai_connection`。
- `downloadRecommendedModel()`：**硬编码模型 `"gemma3:1b"`**；先查 `ollamaDownload.isDownloading(...)` 防重；`await ollamaProvider.pull(model: "gemma3:1b", endpoint:)`（进度经 §17 `OllamaDownloadModel`），完成后 `await fetchOllamaModels(silent: true)`；若错误为 Ollama 未安装则弹带「Download」action 的 toast（点击 `NSWorkspace.shared.open(URL(string: "https://ollama.com/download")!)`）并置 `ollamaNotInstalled`。注意：下载完成**不自动选中**该模型（尊重数据库为单一真相源）。
- `deleteOllamaModel(_:)`：`await ollamaProvider.delete(model:endpoint:)` 后 `await fetchOllamaModels(silent: true)` 刷新。对应原 `delete_ollama_model`。
- Ollama 未安装态「Download Ollama」按钮：`NSWorkspace.shared.open(URL(string: "https://ollama.com/download")!)`（替代原 `open_external_url`）。

#### 19.2.10 UI 区块概览（决定渲染顺序与条件，照搬）

按出现顺序：

1. **Provider 下拉**（`Picker` 或自绘 `Menu`）：选项顺序固定为 builtin-ai / claude / custom-openai / groq / ollama / openai / openrouter；其中 builtin-ai 文案为 `"Built-in AI (Offline, No API needed)"`、custom-openai 为 `"Custom Server (OpenAI)"`，其余用 provider 名首字母大写。
2. 当 provider **既非 builtin-ai 也非 custom-openai** 时显示 **model 组合框**：可搜索下拉，用 `Menu { TextField(搜索) + ForEach(filteredOptions) }` 或 macOS 26 的 `.searchable` 组合（替代原 shadcn `Popover`+`Command`），含加载态 `ProgressView()` spinner。
3. **custom-openai 配置区**（provider==`.customOpenAI`）：Endpoint URL\*、Model Name\*、API Key(optional)、可折叠 Advanced（`DisclosureGroup`）：Max Tokens / Temperature(0.0-2.0) / Top P(0.0-1.0)、Test Connection 按钮。
4. **`requiresApiKey` 时的统一 API Key 输入**：`SecureField` + 显隐眼睛切换（`isShowingKey` 控制 `SecureField`/`TextField` 互切）+ 锁/解锁按钮；锁定时遮罩并触发锁按钮抖动动画（对应原 `animate-vibrate`，用一个 `@State shakeTrigger` 驱动 `.offset` keyframe 或 `.phaseAnimator`）。
5. **ollama 的可折叠 Custom Endpoint 区**（`DisclosureGroup`）：URL 输入 + 实时校验图标（按 `endpointValidationState` 显示绿勾/红叉/无）+ Fetch Models 按钮 + 端点变更黄色提示（`ollamaEndpointChanged` 时显示一条警告横幅）。
6. **ollama 的 Available Ollama Models 列表**：含搜索框（`filteredModels`）、未安装提示、无模型时的「Download gemma3:1b (Recommended, ~800MB)」按钮。
7. **builtin-ai 时内嵌 `BuiltInModelManagerView`**（§19.6）。
8. **底部 Save 按钮**：`.disabled(isDoneDisabled)`，点击 `Task { await handleSave() }`。

provider 切换时（`Picker` 选择变化）：清错误、把当前 model 存入 `providerModelMap`、尝试恢复新 provider 的缓存 model（否则取候选首个），并按需触发 `loadOpenRouterModels` / `loadBuiltinAiModels` / `settingsRepository.customOpenAIConfig()`。

---

### 19.3 `SummaryModelSettingsView`（摘要 Tab 的包装与持久化）

对应原 `SummaryModelSettings.tsx`。它是「Summary」Tab 的实际承载者：上方一张「Auto Summary」开关卡片 + 下方一张卡片内嵌 `SummaryModelConfigView`（传 `skipInitialFetch: true`，由本视图自管配置）。

参数：`SummaryModelSettingsView(refetchTrigger: Int = 0)`。

本地状态默认值（复刻照抄）：

```swift
@State private var modelConfig = ModelConfig(
    provider: .ollama, model: "llama3.2:latest", whisperModel: "large-v3",
    apiKey: nil, ollamaEndpoint: nil)
```

- 从 `ConfigModel`（§17）取 `isAutoSummary` / `toggleIsAutoSummary()` 驱动「Auto Summary」开关（`Toggle`）。
- `fetchModelConfig()`（async 方法）：`await settingsRepository.modelConfig()`；非 ollama/builtin-ai 且无 apiKey 时补 `await keychain.apiKey(for:)`；custom-openai 时补 `await settingsRepository.customOpenAIConfig()` 并合并字段（含把 `model` 对齐为 `customOpenAIModel`）。
- 三处触发（替代原三个 useEffect）：`.task { await fetchModelConfig() }`（挂载即拉）；`.onChange(of: refetchTrigger)`（`> 0` 时重新拉）；监听一个**跨视图配置同步流**（替代原 Tauri 事件 `model-config-updated`）——`ConfigModel` 暴露 `modelConfigUpdates: AsyncStream<ModelConfig>`，本视图 `.task { for await c in configModel.modelConfigUpdates { modelConfig = c } }` 同步本地 state。
- `handleSaveModelConfig(_ config:)`（即传给 `SummaryModelConfigView` 的 `onSave`）：`await settingsRepository.saveModelConfig(provider:model:whisperModel:apiKey:ollamaEndpoint:)`（对应原 `api_save_model_config`，参数名照搬）→ `modelConfig = config` → `configModel.broadcastModelConfig(config)`（向 `modelConfigUpdates` 推一条，替代原 `emit('model-config-updated')`）→ 成功/失败 toast。**这是摘要配置真正落 GRDB `settings` 表的地方。**

---

### 19.4 转录模型管理器：`ModelManagerView`（文件 `WhisperModelManagerView.swift`）

供 `TranscriptSettingsView`（§18）在转录 provider 为 `localWhisper` 时渲染。它管理 Whisper 模型的列表、下载、取消、删除、选择，并订阅下载进度（经 `WhisperEngine` 的 `AsyncStream`，对齐 §9）。

参数：

```swift
struct ModelManagerView: View {
    var selectedModel: String?
    var onModelSelect: ((String) -> Void)?
    var autoSave: Bool = false   // 选中/下载完成后是否自动持久化到 GRDB transcript_settings
    @Environment(ToastCenter.self) private var toast
}
```

依赖 §9 的 Whisper 模型管理 API（对应原 `@/lib/whisper` 的 `WhisperAPI` 与工具函数）：模型描述类型 `WhisperModelInfo`、状态 `ModelStatus`，引擎 `WhisperEngine`（actor），工具 `getModelIcon`/`formatFileSize`/`getModelPerformanceBadge`/`isQuantizedModel`/`getModelTagline`（放 §22 工具库）。`ModelStatus` 是带关联值的枚举（对应原 React 联合类型，须与 §9 引擎输出一致）：

```swift
enum ModelStatus: Sendable, Equatable {
    case available
    case missing
    case downloading(Double)   // 0...100
    case error(String)
    case corrupted(String?)
}
```

核心状态（`@State`）：`models: [WhisperModelInfo]`、`loading`、`error: String?`、`initialized`、`downloadingModels: Set<String>`、`hasUserSelection`。进度节流用 `@State progressThrottle: [String: (progress: Double, timestamp: Date)] = [:]`。

> Swift 版用 `@State` + 引擎方法的稳定身份替代原 `onModelSelectRef`/`autoSaveRef`/空依赖数组技巧——`AsyncStream` 在 `.task` 中消费，闭包天然捕获最新 `self`，无需 ref。

持久化下载态（与原一致，但用 `@AppStorage`）：键 `"downloading-models"`，存 `[String]`（`Set` 的数组形式）。`persistedDownloadingModels()` 读、`updateDownloadingModels { set in ... }` 写。初始化时若某模型在持久集合里但状态已是 `.corrupted`/`.missing` 则从集合移除，否则把状态强制设为 `.downloading(0)`（恢复「下载中」视觉）。

初始化流程（`.task`，`initialized` 防重）：`await whisperEngine.initialize()` → `let list = await whisperEngine.availableModels()`（对应原 `WhisperAPI.getAvailableModels()`，本质 `WhisperKit.fetchAvailableModels` + 本地存在性检查，见 §9）→ 套用持久化下载态 → `models = list`。失败 `toast.error(...)`。

进度/完成/错误订阅（替代原三个 Tauri 事件，全部走 §9 `WhisperEngine.downloadEvents: AsyncStream<DownloadEvent>`）。`.task { for await ev in whisperEngine.downloadEvents { handle(ev) } }`，`DownloadEvent` 三种 case 对齐原三事件语义：

- `.progress(modelName, progress)`（对应 `model-download-progress`）：**节流**——仅当该模型无历史、距上次 `>300ms`、或进度跳变 `>=5%` 时才更新对应 model 的状态为 `.downloading(progress)`。
- `.complete(modelName)`（对应 `model-download-complete`）：置 `.available`，从 `downloadingModels` 删除，清节流数据，`toast.success(...)`；若有 `onModelSelect` 则自动调用并选中，`autoSave` 为真则 `await saveModelSelection(modelName)`。
- `.error(modelName, message)`（对应 `model-download-error`）：置 `.error(message)`，删 downloading，弹带「Retry」action 的 toast（action 调 `downloadModel(modelName)`）。

操作函数（签名形态）：

```swift
func saveModelSelection(_ modelName: String) async  // settingsRepository.saveTranscriptConfig(provider:"localWhisper", model:modelName, apiKey:nil)
func cancelDownload(_ modelName: String) async      // whisperEngine.cancelDownload(modelName) -> 置 .missing
func downloadModel(_ modelName: String) async       // 置 .downloading(0); whisperEngine.downloadModel(modelName)
func selectModel(_ modelName: String) async         // onModelSelect?(modelName) + 可选 saveModelSelection
func deleteModel(_ modelName: String) async         // whisperEngine.deleteCorruptedModel(modelName) -> 刷新; 若删的是 selected 则清选
func displayName(for modelName: String) -> String
```

`displayName(for:)` 映射表（魔法常量，照抄）：

```swift
["small": "Small", "medium-q5_0": "Medium", "large-v3-q5_0": "Large V3 Compressed",
 "large-v3-turbo": "Large V3 Turbo", "large-v3": "Large V3"]
```

其中 `basicModelNames = ["small","medium-q5_0","large-v3-q5_0","large-v3-turbo","large-v3"]`：列在此数组里的为「Basic Models」（**按数组顺序排序**、直接平铺），其余进入可折叠「Advanced Models」（`DisclosureGroup`，替代原 shadcn `Accordion`）。`base` 模型被标记为「Recommended」徽章。

> Whisper 实际变体名是按大小编码的（如 `large-v3-v20240930_626MB`，见奠基 §4.1），`displayName` 表的键是逻辑短名；§9 的模型管理负责短名 ↔ WhisperKit 变体名的映射，本视图只用短名渲染。

渲染：`loading` 时显示三块占位（用 `.redacted(reason: .placeholder)` 或自绘 `RoundedRectangle` + 脉冲动画，替代原 `animate-pulse`）；`error` 时红色错误块。子视图 `ModelCardView`（同文件内，见 §19.4.1）按 `model.status` 五态渲染。进度条文案用 `formatFileSize(sizeMb * progress/100) + " / " + formatFileSize(sizeMb)`。

#### 19.4.1 `ModelCardView` 五态渲染（Whisper/Parakeet 共用规范）

按 `ModelStatus` switch（照搬交互）：

- `.available`：绿点 + "Ready"；hover（macOS 用 `.onHover`）出现删除图标按钮（垃圾桶）。
- `.missing`：蓝色「Download」按钮。
- `.error(let msg)`：红色「Retry」按钮（+ 显示 msg）。
- `.corrupted`：「Delete」+「Re-download」两个按钮。
- `.downloading(let p)`：全宽进度条（`ProgressView(value: p, total: 100)`）+「Cancel」按钮，文案 `已下载MB / 总MB`。

#### 19.4.x 转录 provider 与云端流式 key（补充）

`TranscriptSettingsView`（§18）的 provider 选择除本地 `localWhisper`/`parakeet`/`qwen3-asr`/`canary` 外，还含云端流式 `elevenlabs`/`assemblyai`/`deepgram`（见 §12）。云端三家**没有可下载模型**，对应 UI 不是模型管理器而是一个 **API Key 输入区**（`SecureField` + 显隐 + 校验）：保存调 `await settingsRepository.saveTranscriptConfig(provider:model:apiKey:)`，key 实际经 §14 Keychain（`transcript_settings` 表的 `deepgramApiKey`/`elevenLabsApiKey` 等列仅作兼容，运行时不写明文，见 §3）。保留每个云端 provider 的默认 model 标识与 key 校验（非空即可）。

---

### 19.5 转录模型管理器：`ParakeetModelManagerView`

结构与 `ModelManagerView`（Whisper）高度同构（供 `TranscriptSettingsView` 在 provider==`parakeet` 时渲染），差异点：

- 参数与 Whisper 版相同（`selectedModel`/`onModelSelect`/`autoSave`）。
- 依赖 §10 的 Parakeet 模型管理 API（对应原 `@/lib/parakeet`）：`ParakeetModelInfo`、同一个 `ModelStatus` 枚举、`ParakeetEngine`（actor）、`getParakeetModelDisplayInfo(_:)`（返回 `{ friendlyName; icon; tagline } ?`）。显示名/图标/tagline 来自该函数。
- 进度事件走 `ParakeetEngine.downloadEvents`（语义同 Whisper 三态）。同样有 **300ms / 5%** 节流。
- `saveModelSelection` 调 `await settingsRepository.saveTranscriptConfig(provider: "parakeet", model: modelName, apiKey: nil)`。
- 操作函数与 Whisper 版一一对应（`cancelDownload`/`downloadModel`/`selectModel`/`deleteModel` 走 `ParakeetEngine.*`）。
- **不**用 `@AppStorage` 持久化下载态（与 Whisper 版的差异，照搬原项目差异）。
- 列表分组：把 `parakeet-tdt-0.6b-v3-int8`（推荐模型）置顶并加「Recommended」徽章，其余平铺；**无 DisclosureGroup**。
- `ModelCardView` 五态渲染与 Whisper 版一致（§19.4.1）。

> Parakeet 下载进度的工程坑（FluidAudio 未公开百分比回调）见 §10 与奠基 §4.2：§10 引擎用 `swift-huggingface` 自管 3 个 CoreML 文件进度后再 `AsrModels.load(from:)`，本视图只消费 `downloadEvents`。

#### 19.5.x（新增）Qwen3-ASR 模型管理器：`Qwen3ASRModelManagerView`

供 `TranscriptSettingsView` 在 provider==`qwen3-asr` 时渲染（§11 引擎）。结构同 Parakeet 版（同 `ModelStatus`、同 `ModelCardView` 五态、同 300ms/5% 节流），差异：

- 依赖 §11 `Qwen3ASREngine`（actor，MLX，仅 Apple Silicon）：`availableModels()` 返回候选 `["mlx-community/Qwen3-ASR-0.6B", "...0.6B-8bit", "...Qwen3-ASR-1.7B-8bit", "...1.7B-4bit"]`（默认 **0.6B**；甜点 `1.7B-8bit` ~2.46GB，见奠基 §4.2b）。
- 下载经 §11 用 `swift-huggingface` `downloadSnapshot(...progressHandler:)`，进度对齐 `Progress.fractionCompleted`，由引擎 `downloadEvents` 吐三态。
- `saveModelSelection` 调 `await settingsRepository.saveTranscriptConfig(provider: "qwen3-asr", model: modelName, apiKey: nil)`。
- 把 `mlx-community/Qwen3-ASR-1.7B-8bit` 标「Recommended」徽章，其余平铺；无 DisclosureGroup。
- 卡片信息显示模型大小（MB/GB）；缓存目录见 §11（`~/Library/Caches/qwen3-speech/` 或 HF hub）。

> Canary-Qwen-2.5B（§11）的落地方式待 §11 调研结论确定（进程内 MLX / 本地 mlx-audio server 二选一）；若走可下载本地模型，则复用本节同构的模型管理视图，provider 标识 `canary`。

---

### 19.6 摘要模型管理器：`BuiltInModelManagerView`

当摘要 provider==`.builtinAI` 时由 `SummaryModelConfigView` 内嵌渲染（§19.2.10 第 7 步），管理本地 MLX 摘要模型（对应原管理 GGUF 的 `BuiltInModelManager.tsx`；Swift 版底层是 §13 的 `BuiltInAIService`，模型是 MLX 量化权重而非 GGUF，但 UI 契约保留）。

参数：

```swift
struct BuiltInModelManagerView: View {
    var selectedModel: String
    var onModelSelect: (String) -> Void
    @Environment(ToastCenter.self) private var toast
}
```

本地模型描述类型（与 §13 `BuiltInAIService` 返回结构对齐，复刻须照搬字段名与状态形态——注意这里 `status` 是带 `type` 字段的结构，**不是** Whisper/Parakeet 的关联值枚举风格）：

```swift
struct BuiltInModelInfo: Codable, Sendable, Identifiable {
    var name: String
    var displayName: String          // display_name
    var status: BuiltInModelStatus
    var sizeMb: Int                  // size_mb
    var contextSize: Int             // context_size
    var description: String
    var ggufFile: String             // gguf_file（字段名保留兼容；MLX 路径可填权重目录名）
    var id: String { name }
}
struct BuiltInModelStatus: Codable, Sendable {
    enum Kind: String, Codable { case notDownloaded = "not_downloaded", downloading, available, corrupted, error }
    var type: Kind
    var progress: Double?            // 0...100
}
struct DownloadProgressInfo: Sendable {
    var downloadedMb: Double; var totalMb: Double; var speedMbps: Double
}
```

> 字段 JSON 键照搬 snake_case（`display_name`/`size_mb`/`context_size`/`gguf_file`/`not_downloaded`），用 `CodingKeys` 或 `convertFromSnakeCase` 对齐 §13。

状态（`@State`）：`models: [BuiltInModelInfo]`、`isLoading`、`hasFetched`、`downloadProgress: [String: Double] = [:]`、`downloadProgressInfo: [String: DownloadProgressInfo] = [:]`、`downloadingModels: Set<String>`。

`fetchModels()`：`models = await builtInAIService.listModels()`（对应原 `builtin_ai_list_models`）；若无选中且存在 `status.type == .available` 的模型则自动选第一个（`onModelSelect`）。

进度订阅（替代原 Tauri 事件 `builtin-ai-download-progress`，走 §13 `BuiltInAIService.downloadEvents: AsyncStream<BuiltInDownloadEvent>`，payload 对齐原 `{ model, progress, downloaded_mb, total_mb, speed_mbps, status }`）。按 `status` 分支处理 `downloading`/`completed`/`cancelled`/`error`，更新进度与 `downloadingModels`：

- `completed`/`cancelled`：刷新列表（`await fetchModels()`），且 `completed` 时 `toast.success(...)`。
- `error`：**本地**把该 model 状态改为 `status.type = .error, progress = 0`，**不**调 `fetchModels()`（因为后端不持久化 error 状态，刷新会被覆盖成 `not_downloaded`）；**也不弹 error toast**——交给全局 `DownloadProgressToast`（§19.7.2）。

操作函数：

```swift
func downloadModel(_ modelName: String) async   // builtInAIService.download(model:); 错误以 "CANCELLED:" 前缀者静默
func cancelDownload(_ modelName: String) async  // builtInAIService.cancelDownload(model:)
func deleteModel(_ modelName: String) async     // builtInAIService.delete(model:) 后 fetchModels()
```

渲染：有下载进行中时即使 `isLoading` 也优先显示列表；`hasFetched && models.isEmpty` 显示「No models found」提示框。每个模型卡片按五态显示徽章与按钮（available 显示绿点 Ready + 选中时「Selected」徽章 + 非选中时小垃圾桶；not_downloaded 显示「Download」；downloading 显示「Cancel」+ 进度条含 MB/速度；error 显示「Retry」；corrupted 显示「Retry」+「Delete」）。卡片底部信息为 `"\(sizeMb)MB • \(contextSize) tokens"`。

> 候选模型与默认见 §13（中文摘要优先 `qwen3_1_7b_4bit`/`qwen3_4b_4bit` 等）；本视图只渲染服务返回的列表，不内置模型清单。

---

### 19.7 下载进度组件

#### 19.7.1 `ModelDownloadProgressView`（纯展示组件集合）

放 `Views/Settings/ModelDownloadProgressView.swift`，提供三个可复用视图（对应原 `ModelDownloadProgress.tsx` 的三导出）：

```swift
struct ModelDownloadProgressView: View {   // status 为 .downloading 才渲染，否则为空视图
    var status: ModelStatus
    var modelName: String
    var onCancel: (() -> Void)?
}
struct ProgressRingView: View {            // SVG 圆环 → SwiftUI 圆环
    var progress: Double                   // 0...100
    var size: CGFloat = 40
    var strokeWidth: CGFloat = 3
}
struct DownloadSummaryView: View {
    var totalModels: Int
    var downloadedModels: Int
    var totalSizeMb: Double
}
```

- `ModelDownloadProgressView`：仅当 `status` 为 `.downloading` 才渲染（否则 `EmptyView()`）；`progress >= 100` 时显示 "Finalizing..." 与「✓ Download completed, loading model...」。
- `ProgressRingView`：用 `Circle().trim(from: 0, to: progress/100).stroke(...)` + `.rotationEffect(.degrees(-90))` 画环；底色 `Color(hex: 0xe5e7eb)`、进度色 `Color(hex: 0x3b82f6)`（蓝）。默认 size 40、strokeWidth 3。
- `DownloadSummaryView`：`formatSize` 规则——`>= 1000` 显示 GB（一位小数）否则 MB。

#### 19.7.2 `DownloadProgressToast`（全局下载吐司）

应用级别的下载进度 toast 管理器（对应原 `shared/DownloadProgressToast.tsx`）。Swift 版实现为一个 `@MainActor @Observable final class DownloadProgressToastModel`，在 App 根（§17，`MyMeetingApp` 的根视图 `.environment(...)`）挂载一次，订阅 **Parakeet** 与 **Built-in AI** 的下载事件流并通过 `ToastCenter` 渲染浮层（替代原 `sonner` 的 `toast.custom`）。

> 注意：Whisper 下载进度**不**走这个全局吐司，而是由 `ModelManagerView` 内自行 toast（§19.4）。

内部类型：

```swift
struct DownloadProgress: Sendable, Identifiable {
    var modelName: String; var displayName: String; var progress: Double
    var downloadedMb: Double; var totalMb: Double; var speedMbps: Double
    var status: Status; var error: String?
    enum Status: String, Sendable { case downloading, completed, error, cancelled }
    var id: String { modelName }
}
```

`categorizeError(_ error: String) -> String`（照搬关键字归类）：含 network/connection/timeout/"failed to start download" → 网络错误；含 status:/http → 服务器错误；含 disk/write/file → 存储错误；含 invalid/validation → 校验失败；否则原样返回。

模型行为（`@Observable`）：

- `downloads: [String: DownloadProgress] = [:]`（按 modelName）、`dismissedModels: Set<String> = []`。
- `updateDownload(modelName:partial:)`、`cleanupDownload(modelName:delay:)`（默认 **4000ms** 后从 map 删除，让 toast 自动消失；用可取消 `Task.sleep`）。
- `showDownloadToast(_:)`：toast id 为 `"download-\(modelName)"`，位置右上（`ToastCenter` 支持 `.topTrailing`）；duration 按状态：completed **3000** / cancelled **5000** / error **10000** / downloading **持续显示**（手动关）。
- 一个观察逻辑遍历 `downloads` 决定显隐（被 dismiss 且仍 downloading 的不显示；completed/error 会从 `dismissedModels` 移除以强制显示完成/错误 toast）。
- **Parakeet 订阅**：消费 `ParakeetEngine.downloadEvents`（三态 progress/complete/error，`totalMb` 缺省 **670**）；displayName 固定 `"Transcription Model (Parakeet)"`。
- **Built-in AI 订阅**：消费 `BuiltInAIService.downloadEvents`（payload `{ model, progress, downloadedMb, totalMb, speedMbps, status, error }`），`totalMb` 缺省按模型名含 `"4b"` 取 **2500** 否则 **806**；displayName 为 `"Summary Model (\(model))"`。各终态清理延时：completed **4000** / error **11000** / cancelled **6000** ms。

---

### 19.8 偏好与 beta 设置

#### 19.8.1 `PreferenceSettingsView`（General Tab）

对应原 `PreferenceSettings.tsx`。三块卡片：通知开关、数据存储位置、分析授权（内嵌 `AnalyticsConsentSwitchView`）。

- 从 `ConfigModel`（§17）取 `notificationSettings` / `storageLocations` / `isLoadingPreferences` / `loadPreferences()` / `updateNotificationSettings(_:)`。`.task { await loadPreferences() }`（带缓存，已加载则跳过）。
- 「通知」开关（`Toggle`）：`notificationsEnabled` 真值条件 = `showRecordingStarted && showRecordingStopped` 都为真；切换时把两个字段一起设为同一值并 `await updateNotificationSettings(...)`。用 `@State isInitialLoad` / `previousNotificationsEnabled` 防止初始化误触发更新（替代原同名机制）。
- 分析埋点：用 `AnalyticsService`（§16）上报 `preferences_viewed`（每次挂载一次，`@State hasTrackedView` 防重）、`notification_settings_changed`（仅手动切换时）、`storage_folder_opened`。
- 「数据存储位置」：当前仅展示「Meeting Recordings」路径（Database / Whisper Models 两块原项目已注释，保留注释态），点击「Open Folder」按钮按类型走 `NSWorkspace.shared.activateFileViewerSelecting([url])` 或 `NSWorkspace.shared.open(folderURL)`（替代原 `open_database_folder`/`open_models_folder`/`open_recordings_folder`，三类目录 URL 由 §3/§22 提供）。
- `storageLocations` 取自 `ConfigModel`，字段含 `recordings`（及注释里的 `database`/`models`）。

#### 19.8.2 `BetaSettingsView`（Beta Tab）

对应原 `BetaSettings.tsx`。从 `ConfigModel` 取 `betaFeatures` / `toggleBetaFeature(_:)`。用 `featureOrder: [BetaFeatureKey] = [.importAndRetranscribe]` 控制展示顺序，遍历渲染每个功能卡片（图标 SF Symbol `flask` + 名称 + "BETA" 徽章 + 描述 + `Toggle`）。名称/描述来自 §19.11.2 的 `BetaFeatureCatalog`。顶部黄色警告横幅 + 底部蓝色说明框。

---

### 19.9 旧式弹窗 `SettingsModalsView`（聚合弹窗）

对应原 `app/_components/SettingsModal.tsx`（导出名 `SettingsModals`，复数）。Swift 版**保留导出名 `SettingsModalsView`**（复数）。一个把所有「设置类弹窗」聚合到一处的视图，内部直接读 `@Environment(ConfigModel.self)` 与 `@Environment(RecordingStateModel.self)`（避免参数透传，对应原直接 `useConfig()`/`useRecordingState()`）。

弹窗类型与参数：

```swift
enum SettingsModalKind: String, CaseIterable {
    case modelSettings, deviceSettings, languageSettings, modelSelector, errorAlert, chunkDropWarning
}
struct SettingsModalsView: View {
    var modals: [SettingsModalKind: Bool]                 // 每个弹窗的开关
    var messages: (errorAlert: String, chunkDropWarning: String, modelSelector: String)
    var onClose: (SettingsModalKind) -> Void
}
```

六个全屏遮罩弹窗，按 `modals[...] == true` 条件渲染（Swift 用 `.sheet`/`.fullScreenCover` 或自绘遮罩 `ZStack`）：

- `.modelSettings`：标题 "Preferences"，内含 `PreferenceSettingsView` + 一段「AI Model Configuration」（用原生 `Picker` 选 provider/model，provider 选项 builtin-ai/claude/groq/ollama/openrouter/openai；ollama 时列出 `models`，点选卡片设 model）。
- `.deviceSettings` → `DeviceSelectionView`（§4/§18）；`.languageSettings` → `LanguageSelectionView`（录音中 `.disabled(isRecording)`）。
- `.modelSelector` → `TranscriptSettingsView(onModelSelect: { onClose(.modelSelector) })`，底部含「Show Confidence Indicators」开关（`showConfidenceIndicator` / `toggleConfidenceIndicator()` 来自 `ConfigModel`）。标题/取消文案依 `messages.modelSelector` 是否非空切换（非空时 "Speech Recognition Setup Required"，否则 "Transcription Model Settings"）。
- `.errorAlert`（标题 "Recording Stopped"）、`.chunkDropWarning`（"Transcription Performance Warning"）：红/黄 Alert + Dismiss 按钮（点击 `onClose(...)`）。

---

### 19.10 可复用表单组件 `Views/Components/Form/*`

三个可复用的 SwiftUI 表单字段封装（对应原 `molecules/form-components/*` 基于 `react-hook-form` 的受控字段）。Swift 版用 `@Binding`（值绑定）+ 简单校验回调替代 `Control`/`FormField`；它们是设置体系的通用契约，复刻时一并实现。

#### 19.10.1 `FormInputItem`（对应 `form-input-item.tsx`）

```swift
struct FormInputItem: View {
    @Binding var value: String
    var placeholder: String = ""
    var type: FieldType = .text            // .text / .password / .textarea / .number / ...（保留原 type 联合）
    var label: String? = nil
    var disabled: Bool = false
    var accept: String? = nil              // 文件类型（保留字段）
    var errorMessage: String? = nil        // 替代 FormMessage
    @State private var showPassword = false // password 显隐
}
```

行为：`type == .password` 时渲染带 `Eye`/`EyeOff`（SF Symbol `eye`/`eye.slash`）显隐切换的输入（`SecureField`/`TextField` 互切，由 `showPassword` 控制）；`type == .textarea` 渲染多行 `TextEditor`（约 4 行高，对应原 `rows={4}`）；否则普通 `TextField`。底部显示 `errorMessage`（替代 `FormMessage`）。

> 原类型名拼写 `IInpuItemProps` 是原文笔误，Swift 版用规范 `FormInputItem` 即可，无需保留笔误。

#### 19.10.2 `SwitchInput`（对应 `form-input-switch.tsx`）

```swift
struct SwitchInput: View {
    @Binding var isOn: Bool
    var label: String? = nil
    var description: String? = nil
    var showDescription: Bool = true       // 对应 isFormDescription，默认 true
}
```

渲染一个左侧 label+description、右侧 `Toggle` 的横向行（`HStack`）；`showDescription` 控制是否显示描述行。

#### 19.10.3 `FormSelectItem`（对应 `form-select-item.tsx`）

```swift
struct FormSelectItem: View {
    @Binding var value: String
    var placeholder: String
    var label: String
    var selectLabel: String                // 分组标题
    var options: [(label: String, value: String)]
}
```

渲染 `Picker`（分组用 `Section { ... }` + `selectLabel` 标题），遍历 `options` 生成选项，值绑定 `value`。

---

### 19.11 常量与类型文件

#### 19.11.1 `ModelDefaults`（对应 `constants/modelDefaults.ts`）

```swift
enum ModelDefaults {
    static let defaultWhisperModel  = "large-v3-turbo"
    static let defaultParakeetModel = "parakeet-tdt-0.6b-v3-int8"
    static let defaultQwen3ASRModel = "mlx-community/Qwen3-ASR-0.6B"   // 新增（见 §11）
    static let byProvider: [String: String] = [
        "whisper": defaultWhisperModel,
        "localWhisper": defaultWhisperModel,
        "parakeet": defaultParakeetModel,
        "qwen3-asr": defaultQwen3ASRModel,
    ]
}
```

> 这些默认值须与转录引擎（§9/§10/§11）与 GRDB `transcript_settings` 默认保持一致（原注释强调与 Rust `config.rs` 同步，Swift 版即与引擎/数据层同步）。

#### 19.11.2 `BetaFeatureCatalog`（对应 `types/betaFeatures.ts`）

beta 功能的可扩展类型，照搬键名与默认值：

```swift
struct BetaFeatures: Codable, Sendable, Equatable {
    var importAndRetranscribe: Bool = true     // @since v0.3.0，默认启用
}
enum BetaFeatureKey: String, CaseIterable { case importAndRetranscribe }

enum BetaFeatureCatalog {
    static let `default` = BetaFeatures(importAndRetranscribe: true)
    static let names: [BetaFeatureKey: String] = [
        .importAndRetranscribe: "Import Audio & Retranscribe"
    ]
    static let descriptions: [BetaFeatureKey: String] = [
        .importAndRetranscribe: "Import audio files to transcribe or retranscribe existing meetings with different language settings."
    ]
}
```

持久化：`ConfigModel` 用 `@AppStorage("betaFeatures")`（存 JSON）读写，缺键降级到 `BetaFeatureCatalog.default`（替代原 `loadBetaFeatures()`/`saveBetaFeatures()` 的 localStorage + SSR 守卫 + try-catch；Swift 无 SSR 概念，去掉 window 守卫）。

#### 19.11.3 `config/api.ts`（空文件）

原项目此文件为 0 字节、无导出、未被引用。Swift 版**不创建任何对应文件**（删除——Swift 不需要占位空文件）。

---

### 19.12 与其它模块/章节的交互点

本章视图依赖的**服务方法**（替代原 Tauri 命令，命名/参数语义照搬；详见各章）：

- 摘要配置（§3/§13/§14）：`settingsRepository.modelConfig()`、`settingsRepository.saveModelConfig(provider:model:whisperModel:apiKey:ollamaEndpoint:)`、`keychain.apiKey(for:)`、`settingsRepository.autoGenerateSetting()`。
- 转录配置（§3/§9-§12）：`settingsRepository.transcriptConfig()`、`settingsRepository.saveTranscriptConfig(provider:model:apiKey:)`。
- custom-openai（§14）：`settingsRepository.customOpenAIConfig()`、`settingsRepository.saveCustomOpenAIConfig(endpoint:apiKey:model:maxTokens:temperature:topP:)`、`openAICompatibleProvider.test(endpoint:apiKey:model:)`。
- 在线模型列表（§14）：`OllamaProvider(endpoint:).listModels()`、`OpenRouterProvider().listModels()`、`OpenAIProvider/AnthropicProvider/GroqProvider(apiKey:).listModels()`。
- Ollama 操作（§14）：`ollamaProvider.pull(model:endpoint:)`、`ollamaProvider.delete(model:endpoint:)`。
- Built-in AI（§13）：`builtInAIService.listModels()`、`.download(model:)`、`.cancelDownload(model:)`、`.delete(model:)`。
- Whisper/Parakeet/Qwen3-ASR（§9/§10/§11）：经各引擎 actor 的 `availableModels()`/`downloadModel(_:)`/`cancelDownload(_:)`/`deleteCorruptedModel(_:)`/`initialize()`。
- 偏好与外链（§7/§16/§22）：通知设置经 `ConfigModel`；文件夹打开走 `NSWorkspace`；外链走 `NSWorkspace.shared.open(url)`。

本章依赖的**事件流**（替代原 Tauri 监听事件，全部为 `AsyncStream`）：`WhisperEngine.downloadEvents`（三态）、`ParakeetEngine.downloadEvents`、`Qwen3ASREngine.downloadEvents`、`BuiltInAIService.downloadEvents`、`ConfigModel.modelConfigUpdates`（摘要配置跨视图同步，由 `SummaryModelSettingsView` 既广播又消费）、`OllamaDownloadModel.downloadingModels`（§17）。

本章依赖的**状态模型**（§17）：`ConfigModel`（`modelConfig`/`providerApiKeys`/`updateProviderApiKey`/`betaFeatures`/`toggleBetaFeature`/`isAutoSummary`/`toggleIsAutoSummary`/`showConfidenceIndicator`/`toggleConfidenceIndicator`/`notificationSettings`/`storageLocations`/`isLoadingPreferences`/`loadPreferences`/`updateNotificationSettings`/`transcriptModelConfig`/`setTranscriptModelConfig`/`modelConfigUpdates`/`broadcastModelConfig`）、`OllamaDownloadModel`（`isDownloading`/`progress(for:)`/`downloadingModels`）、`RecordingStateModel`（`isRecording`）、`DownloadProgressToastModel`（§19.7.2）、`ToastCenter`（§22）。

**持久化键**（`@AppStorage` / GRDB）：`providerModelMap`（摘要每 provider 上次确认的 model）、`downloading-models`（Whisper 下载态）、`betaFeatures`、`showConfidenceIndicator`、`isAutoSummary`、`settings.activeTab`；API key 一律 Keychain（§14），不入 UserDefaults/GRDB 明文。

被谁渲染：`SettingsRootView`（主入口，五 Tab）、`SettingTabsView`（旧弹窗，被会议详情/侧边栏复用）、`SettingsModalsView`（旧聚合弹窗）、App 根（挂载 `DownloadProgressToastModel`）、`TranscriptSettingsView`（内嵌 `ModelManagerView`/`ParakeetModelManagerView`/`Qwen3ASRModelManagerView`，§18）、`SummaryModelConfigView`（内嵌 `BuiltInModelManagerView`）。

> 删除说明（一句带过）：原项目的 Tauri `invoke`/`listen`/`emit`、`sonner` toast、`framer-motion`、`lucide-react`、`react-hook-form`、shadcn 原语、`localStorage` SSR 守卫、空文件 `config/api.ts` 占位均不复刻，分别由 async 方法 + `AsyncStream`、`ToastCenter`、`matchedGeometryEffect`/`.animation`、SF Symbols、`@Binding`、SwiftUI 原生控件、`@AppStorage` 替代。
