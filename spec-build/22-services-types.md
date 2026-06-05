## 22. 服务层·工具库·类型契约

> 本章对应原文档 §23（前端 `frontend/src/` 下四类「无 UI 的逻辑层」：`hooks/`、`services/`、`lib/`、`types/`/`constants/`/`config/`）。原章节是 Next.js/React + Tauri 体系下「UI 组件 ↔ Tauri 命令 ↔ FastAPI 后端 ↔ 浏览器存储」之间的中间层。Swift 原生版**没有这一整层「IPC 包装」**——原 `services/`（纯 1:1 `invoke` 转发单例）在 Swift 下大多**坍缩为直接 `async` 调用各 actor/Repository/Model**（§1.6 映射）。本章保留的是真正有价值的部分：**类型契约（types/）、常量表（constants/）、工具函数语义（lib/）、模型元数据表、各页面级状态机/编排逻辑（hooks/）**——它们决定数据形状、魔法常量与业务规则，必须 1:1 复刻。

> 通用约定遵守奠基文档：并发模型见 §2.1（原 Tauri command + `invoke` → 某 actor/服务的 `async func`；原 `emit/listen` → `AsyncStream` / `@Observable` 属性 + GRDB `ValueObservation`；原 `cancel_*` → `Task` 取消）。状态管理（原 React Context → `@Observable` Model）见 §2.2，命名/Keychain 见 §2.6，数据契约见 §3，技术栈 API 速查见 §4。本章只描述本层**特有**的行为契约：领域类型字段、常量值、工具函数算法、模型展示元数据、各 hook 的状态机/魔法常量/边界处理。跨章引用一律用新章号。

被删除/被替换的原结构（仅一句带过，不实现）：
- **`services/`（纯 `invoke` 包装单例）整层删除** → UI 直接 `await someActor.method(...)`（§1.6）。具体映射见 §22.3。
- **`services/indexedDBService.ts`（浏览器 IndexedDB 崩溃恢复缓存）** → 改用 GRDB 内的恢复表 / Application Support 下的 checkpoint 文件 + recovery store（§7 增量恢复）。Swift 版无浏览器 IndexedDB，但**保留其数据形状与清理策略语义**（见 §22.3.6）。
- **`services/updateService.ts`（`@tauri-apps/plugin-updater`）** → Sparkle（§2 末 / §4.6）。保留 24h 节流语义（见 §22.3.5）。
- **`lib/recordingNotification.tsx`（`sonner` toast + `@tauri-apps/plugin-store`）** → SwiftUI 内的合规提醒视图 + `@AppStorage`/偏好（§7）。保留「Don't show again」语义。
- **`lib/utils.ts` 的 `cn`（`clsx`+`tailwind-merge`）** → 无对应物，SwiftUI 用 modifier，不复刻。
- **`config/api.ts`（0 字节空文件，全代码库零引用）** → 不存在，不创建。
- 各 `*API` Tauri 命令包装类（`WhisperAPI`/`ParakeetAPI`/`BuiltInAIAPI`）→ 直接调对应 actor（§9/§10/§13）。保留模型元数据表。

文件布局（§1.5）：本章内容散落于多个目录——领域类型并入 `Models/`（§3.2/§3.3 已定义核心 Record，本章补齐前端独有的「视图层/分页/Beta/引导」类型）；常量表放 `Support/`（或各子系统目录）；模型元数据表跟随各引擎目录（`Transcription/Whisper/`、`Transcription/Parakeet/`、`Summary/BuiltInAI/`）；页面级编排逻辑并入对应 `@MainActor @Observable` Model（`RecordingStateModel`、`MeetingDetailModel`、`ImportDialogModel` 等，§17–§20）。

---

### 22.1 类型契约（types/）

types 是整个逻辑层的数据契约骨架。§3.2（核心 GRDB Record：`Meeting`/`Transcript`/`SummaryProcess`/…）与 §3.3（摘要结构化输出 `SummaryResponse`/`Block`/`Section`/`MeetingNotes`）已定义**持久化与 LLM 契约**。本节补齐前端独有、不直接对应数据库列的类型：实时转录推送段、分页响应、虚拟化视图段、Beta 开关、引导流程。

#### 22.1.1 核心领域类型（原 `types/index.ts`）

原 `types/index.ts` 是默认 barrel（`@/types`）。Swift 版按语义拆分；持久化的 `Transcript` 见 §3.2（GRDB Record，列对齐 snake_case）。**注意**：原前端有两个不同形态的 `Transcript`（持久化的可选字段版 + 实时推送的全必填 `TranscriptUpdate`），Swift 版用两个独立类型区分。

```swift
// 实时转录推送段（原 TranscriptUpdate，由转录引擎经 AsyncStream 推给 UI；字段全必填）。
// 对齐 §1.6 的统一输出 TranscriptSegment{text,audioStartTime,audioEndTime,duration,speaker,confidence}。
struct TranscriptUpdate: Codable, Sendable, Identifiable {
    var id: String { "\(sequenceId)" }
    var text: String
    var timestamp: String        // 墙钟时间，仅作参考，如 "14:30:05"
    var source: String           // 来源："mic" | "system"（对齐 §3.2 speaker）
    var sequenceId: Int
    var chunkStartTime: Double    // 旧字段（legacy），保留兼容
    var isPartial: Bool
    var confidence: Double
    var audioStartTime: Double    // 距录音起点秒数
    var audioEndTime: Double
    var duration: Double
}

// 分页转写响应（原 PaginatedTranscriptsResponse；对应 §3 的分页查询，原 Tauri 命令 api_get_meeting_transcripts）。
struct PaginatedTranscriptsResponse: Codable, Sendable {
    var transcripts: [Transcript]   // §3.2 的持久化 Transcript
    var totalCount: Int
    var hasMore: Bool
}

// 会议元数据（原 MeetingMetadata；分页页面用的轻量投影。created_at/updated_at 是 ISO 字符串）。
// 与 §3.2 的 Meeting 同列，但作为「只读元数据投影」单列，不带 transcripts。
struct MeetingMetadata: Codable, Sendable, Identifiable {
    var id: String
    var title: String
    var createdAt: String
    var updatedAt: String
    var folderPath: String?
}

// 虚拟化列表渲染用的轻量段（原 TranscriptSegmentData；timestamp 这里是「秒」而非墙钟字符串）。
struct TranscriptSegmentData: Codable, Sendable, Identifiable {
    var id: String
    var timestamp: Double   // = audioStartTime（秒），不是墙钟！
    var endTime: Double?    // = audioEndTime（秒）
    var text: String
    var confidence: Double?
}
```

**关键复刻陷阱（照搬原文警告）**：
- `Transcript.timestamp`（持久化 Record，墙钟字符串，§3.2）与 `TranscriptSegmentData.timestamp`（数字秒）**语义完全不同**——一个是墙钟，一个是距录音起点秒数。Swift 用强类型（`String` vs `Double`）天然区分，但映射时务必取对字段（`TranscriptSegmentData.timestamp = transcript.audioStartTime ?? 0`）。
- 原前端 `Summary` 有两个同名不同形的定义（`types/index.ts` 的 legacy section 字典 `[key: Section]` 与 `types/summary.ts` 的结构化字段）。Swift 版**统一收口到 §3.3 的 `SummaryResponse`/`Section`/`Block`**，不复刻 legacy section 字典与 `types/summary.ts` 的 `{key_points,action_items,decisions,main_topics,participants}` 形态（该形态在原项目仅 deep-research 风格摘要用到，非基线）。摘要的唯一真相是 §3.3。
- 原 `Message`/`ApiResponse`/`BlockNoteBlock`/`SummaryFormat`/`SummaryDataResponse` 等是 BlockNote 富文本编辑器 + FastAPI HTTP 载荷的产物。Swift 版富文本编辑器是数据驱动的 `[Section]`（§4.6 / §20），无 BlockNote，**不复刻这些类型**；摘要保存/读取直接用 §3.3 的结构化 JSON。

#### 22.1.2 Beta 功能开关系统（原 `types/betaFeatures.ts`）

一套可扩展的 Beta 功能开关，原存 `localStorage` 的 `betaFeatures` 键；Swift 版存 `UserDefaults`（`@AppStorage`），键名沿用 `"betaFeatures"`。**默认值、键名、显示文案照搬**。

```swift
struct BetaFeatures: Codable, Sendable {
    var importAndRetranscribe: Bool   // @since v0.3.0
}

extension BetaFeatures {
    static let `default` = BetaFeatures(importAndRetranscribe: true)   // 默认启用

    // 显示名（原 BETA_FEATURE_NAMES）
    static let names: [String: String] = [
        "importAndRetranscribe": "Import Audio & Retranscribe"
    ]
    // 描述（原 BETA_FEATURE_DESCRIPTIONS）
    static let descriptions: [String: String] = [
        "importAndRetranscribe": "Import audio files to transcribe or retranscribe existing meetings with different language settings."
    ]
}
```

加载/保存语义（原 `loadBetaFeatures`/`saveBetaFeatures`，SSR 安全在 Swift 不需要，但容错合并要保留）：
- 读：从 `UserDefaults` 取 `"betaFeatures"` 的 JSON，`JSONDecoder` 解码后与 `BetaFeatures.default` 合并（缺失键回退默认）；解码失败打日志（`os.Logger`）并回退默认。Swift 实现：解码失败 → 返回 `.default`。
- 写：`JSONEncoder` 编码后 `UserDefaults.standard.set(data, forKey: "betaFeatures")`，失败仅打日志。

> 复刻者注意：原前端用「`{ ...DEFAULT, ...parsed }` 合并」容错缺失键。Swift 若给所有字段默认值（结构体 + 自定义 `init(from:)` 容错），等价。当前只有一个开关，可简化为 `@AppStorage("betaImportAndRetranscribe") var importAndRetranscribe = true`，但保留 JSON 键名 `"betaFeatures"` 以兼容未来扩展。

#### 22.1.3 引导流程类型（原 `types/onboarding.ts`）

引导（onboarding）流程的步骤与权限状态枚举。原 React 组件 props（`OnboardingContainerProps`/`PermissionRowProps`/`StatusIndicatorProps`）在 SwiftUI 下是 View 参数，**不需要单独类型**；保留**步骤枚举与权限状态枚举**（业务契约）。

```swift
enum OnboardingStep: Int, Codable, Sendable, CaseIterable {
    case step1 = 1, step2 = 2, step3 = 3, step4 = 4
}

// 单项权限的四态（原 PermissionStatus 字符串联合）
enum PermissionStatus: String, Codable, Sendable {
    case checking
    case notDetermined = "not_determined"
    case authorized
    case denied
}

// 引导期三类权限的聚合状态（原 OnboardingPermissions）
struct OnboardingPermissions: Sendable {
    var microphone: PermissionStatus = .checking
    var systemAudio: PermissionStatus = .checking
    var screenRecording: PermissionStatus = .checking
}
```

> 注意（照搬原警告）：原项目有两个不同的 `PermissionStatus`——`onboarding.ts` 的四值字符串联合（上方）与 `usePermissionCheck` 内联的对象形态 `{hasMicrophone,hasSystemAudio,...}`。Swift 版前者保留为上方 `enum`；后者见 §22.5.10 的 `PermissionCheckState`，两者不要混淆。状态指示器的 `'idle'|'checking'|'success'|'error'` 是 UI 局部枚举，按需在 §21 视图内定义。

---

### 22.2 常量（constants/）

原 `constants/` 是纯数据表。Swift 版放 `Support/Constants.swift`（或各子系统就近）。**值与顺序逐字照搬**——其中语言顺序即 UI 下拉顺序，模型默认值与 §9/§10 引擎对齐。

#### 22.2.1 语言列表（原 `constants/languages.ts`）

`LANGUAGES` 数组，元素 `(code, name)`，覆盖 Whisper 支持的 ISO 639-1 语言码。**前两项是特殊的「自动检测」选项**（`auto` = 保留原语言；`auto-translate` = 自动检测并翻成英文，对齐 §4.1 `task:.translate, language:nil`，也是 §1.6 默认值）。顺序即 UI 下拉顺序，照抄。

```swift
struct Language: Codable, Sendable, Identifiable, Hashable {
    var code: String
    var name: String
    var id: String { code }
}

enum Languages {
    static let all: [Language] = [
        .init(code: "auto",           name: "Auto Detect (Original Language)"),
        .init(code: "auto-translate", name: "Auto Detect (Translate to English)"),
        .init(code: "en", name: "English"),
        .init(code: "zh", name: "Chinese"),
        .init(code: "de", name: "German"),
        .init(code: "es", name: "Spanish"),
        .init(code: "ru", name: "Russian"),
        .init(code: "ko", name: "Korean"),
        .init(code: "fr", name: "French"),
        .init(code: "ja", name: "Japanese"),
        .init(code: "pt", name: "Portuguese"),
        .init(code: "tr", name: "Turkish"),
        .init(code: "pl", name: "Polish"),
        .init(code: "ca", name: "Catalan"),
        .init(code: "nl", name: "Dutch"),
        .init(code: "ar", name: "Arabic"),
        .init(code: "sv", name: "Swedish"),
        .init(code: "it", name: "Italian"),
        .init(code: "id", name: "Indonesian"),
        .init(code: "hi", name: "Hindi"),
        .init(code: "fi", name: "Finnish"),
        .init(code: "vi", name: "Vietnamese"),
        .init(code: "he", name: "Hebrew"),
        .init(code: "uk", name: "Ukrainian"),
        .init(code: "el", name: "Greek"),
        .init(code: "ms", name: "Malay"),
        .init(code: "cs", name: "Czech"),
        .init(code: "ro", name: "Romanian"),
        .init(code: "da", name: "Danish"),
        .init(code: "hu", name: "Hungarian"),
        .init(code: "ta", name: "Tamil"),
        .init(code: "no", name: "Norwegian"),
        .init(code: "th", name: "Thai"),
        .init(code: "ur", name: "Urdu"),
        .init(code: "hr", name: "Croatian"),
        .init(code: "bg", name: "Bulgarian"),
        .init(code: "lt", name: "Lithuanian"),
    ]
}
```

#### 22.2.2 音频格式（原 `constants/audioFormats.ts`）

可导入/可重转录的音频扩展名。原文件头注明「与 Rust 常量保持同步」——Swift 版**没有第二份 Rust 常量**（无跨语言双份问题，单一事实源就是这里），但保留扩展名集合与显示名。其中前 7 个为「原生格式」（`AVAudioFile`/`AVAssetReader` 可直接解码，§8），`mkv/webm/wma` 原靠 FFmpeg 后端——Swift 版**删除 FFmpeg**（§1.4/§1.8），这三个扩展名能否解码取决于 macOS 系统编解码器；保留在列表中但导入时若 `AVAssetReader` 无法解码则报「不支持的格式」（边界处理见 §8）。

```swift
enum AudioFormats {
    // 与 §8 解码能力对齐；顺序照搬原文
    static let extensions: [String] = [
        "mp4", "m4a", "wav", "mp3", "flac", "ogg", "aac", "mkv", "webm", "wma"
    ]

    static func isAudioExtension(_ ext: String) -> Bool {
        extensions.contains(ext.lowercased())
    }

    static let displayNames: [String: String] = [
        "mp4": "MP4", "m4a": "M4A", "wav": "WAV", "mp3": "MP3", "flac": "FLAC",
        "ogg": "OGG", "aac": "AAC", "mkv": "MKV", "webm": "WebM", "wma": "WMA",
    ]

    // 返回逗号分隔的显示名列表（原 getAudioFormatsDisplayList）
    static func formatsDisplayList() -> String {
        extensions.compactMap { displayNames[$0] }.joined(separator: ", ")
    }
}
```

#### 22.2.3 转录模型默认值（原 `constants/modelDefaults.ts`）

默认转写模型名。原文件头注明「与 Rust 常量同步」——同上，Swift 单一事实源即此处。**注意 provider key `localWhisper`**：配置里 provider 叫 `'localWhisper'`，映射到 whisper 模型（这一映射在 §22.5.13 / §19 模型选择里用到）。

```swift
enum ModelDefaults {
    static let whisper  = "large-v3-turbo"
    static let parakeet = "parakeet-tdt-0.6b-v3-int8"

    // provider key → 默认模型名（原 MODEL_DEFAULTS）
    static let byProvider: [String: String] = [
        "whisper":      whisper,
        "localWhisper": whisper,   // provider 叫 'localWhisper'，映射到 whisper 模型
        "parakeet":     parakeet,
    ]
}
```

---

### 22.3 服务门面（原 services/，Tauri 调用单例封装 → 直接调用）

原 `services/` 每个文件都是「纯 1:1 包装层」（文件头注释「Pure 1-to-1 wrapper - no error handling changes」），只把 `invoke('cmd', args)` / `listen('event', cb)` 用带类型的方法包起来。**Swift 原生下这一整层删除**——UI 直接 `await` 对应 actor/Repository/Model 的方法（§1.6 命权威映射）。本节给出每个原 service 的「方法 → Swift 调用目标」对照，并**保留其导出的类型契约**（这些类型仍有用）。

> 原文最重要的提醒「snake_case vs camelCase 参数键必须逐字保留，否则 invoke 失败」**在 Swift 下不再适用**——没有命令字符串、没有参数字典键，调用是强类型方法。但保留作为「这些字段语义来自哪个命令」的溯源信息。

#### 22.3.1 录音服务（原 `recordingService.ts`）→ `RecordingManager` (actor) + `RecordingStateModel`

映射见 §1.6「录音控制」。原 `invoke` 方法 → actor 方法；原 `listen` 事件 → `AsyncStream` 或 `@Observable` 属性变更（§2.1）。保留导出类型：

```swift
// 原 RecordingState（后端录音状态投影）
struct RecordingState: Codable, Sendable {
    var isRecording: Bool
    var isPaused: Bool
    var isActive: Bool
    var recordingDuration: Double?   // 秒，可空
    var activeDuration: Double?
}

// 原 RecordingStoppedPayload（'recording-stopped' 事件载荷）
struct RecordingStoppedPayload: Codable, Sendable {
    var message: String
    var folderPath: String?
    var meetingName: String?
}
```

方法映射（原命令 → Swift 调用，详见 §7）：

| 原 service 方法（命令） | Swift 调用目标 |
|---|---|
| `isRecording()` (`is_recording`) | `recordingState.isRecording`（`@Observable`） |
| `getRecordingState()` (`get_recording_state`) | `await recordingManager.state` |
| `getRecordingMeetingName()` (`get_recording_meeting_name`) | `recordingState.meetingName` |
| `startRecording()` (`start_recording`) | `await recordingManager.start(mic:nil, system:nil, meetingName:...)` |
| `startRecordingWithDevices(mic,system,name)` (`start_recording_with_devices_and_meeting`) | `await recordingManager.start(mic:system:meetingName:)` |
| `stopRecording(savePath)` (`stop_recording` { args.save_path }) | `await recordingManager.stop(savePath:)` |
| `pauseRecording()` / `resumeRecording()` | `await recordingManager.pause()` / `.resume()` |
| 事件 `recording-started/stopped/paused/resumed` | `recordingManager.events: AsyncStream<RecordingEvent>` 或 `RecordingStateModel` 属性变更 |
| 事件 `chunk-drop-warning`（字符串） | `recordingManager.warnings: AsyncStream<String>`（§6/§7） |
| 事件 `speech-detected`（VAD 语音活动） | `audioPipeline.speechActivity: AsyncStream<Void>`（§6） |

#### 22.3.2 转录服务（原 `transcriptService.ts`）→ `TranscriptionService` + `TranscriptModel`

映射见 §1.6「转录」。保留导出类型：

```swift
// 原 TranscriptionStatus（停止录音时的轮询状态，§22.5.2 用）
struct TranscriptionStatus: Codable, Sendable {
    var chunksInQueue: Int
    var isProcessing: Bool
    var lastActivityMs: Double   // 距上次活动毫秒
}

// 原 TranscriptionErrorPayload（'transcription-error' 事件）
struct TranscriptionErrorPayload: Codable, Sendable {
    var error: String
    var userMessage: String
    var actionable: Bool   // true=需用户操作（如缺模型）→ 弹模型选择；false=仅提示
}

// 原 ModelDownloadCompletePayload
struct ModelDownloadCompletePayload: Codable, Sendable { var modelName: String }
```

方法映射：`getTranscriptHistory()`→ `TranscriptModel.segments` / `await repo.transcripts(meetingId:)`；`getTranscriptionStatus()`→ `await transcriptionService.status`；事件 `transcript-update`→ `transcriptionService.updates: AsyncThrowingStream<TranscriptUpdate, Error>`（§9）；`transcription-complete`→ stream 结束；`transcription-error`→ stream 抛错（带 `TranscriptionErrorPayload`）；`model-download-complete`/`parakeet-model-download-complete`→ 各引擎下载进度流（§9/§10）。

#### 22.3.3 存储服务（原 `storageService.ts`）→ `MeetingRepository`（§3）

原全是 camelCase 键的 SQLite 持久化。Swift 直接调 Repository（§3）。保留请求/响应类型语义即可：`saveMeeting(meetingTitle, transcripts, folderPath)`→ `await repo.saveMeeting(title:transcripts:folderPath:) -> meetingId`；`getMeeting(id)`→ `await repo.meeting(id:)`；`getMeetings()`→ `await repo.allMeetings()`。返回 `Meeting`（§3.2）、`meetingId: String`。

#### 22.3.4 配置服务（原 `configService.ts`）→ `SettingsRepository`（§3/§14）+ `ConfigModel`

复刻配置层的关键契约。保留三个配置类型（密钥实际走 Keychain，§2.6/§14；schema 列保留兼容但运行时不写明文）：

```swift
// 原 ModelConfig（摘要 LLM 配置；apiKey 字段 @deprecated，实际走 Keychain）
struct ModelConfig: Codable, Sendable {
    var provider: SummaryProviderKind   // ollama|groq|claude|openrouter|openai|builtin-ai|custom-openai
    var model: String
    var whisperModel: String
    var apiKey: String?                 // @deprecated：用 Keychain（§14），不入 DB 明文
    var ollamaEndpoint: String?
    var customOpenAIEndpoint: String?   // 仅 provider == .customOpenAI 时填充
    var customOpenAIModel: String?
    var customOpenAIApiKey: String?
    var maxTokens: Int?
    var temperature: Double?
    var topP: Double?
}

enum SummaryProviderKind: String, Codable, Sendable, CaseIterable {
    case ollama, groq, claude, openrouter, openai
    case builtinAI = "builtin-ai"
    case customOpenAI = "custom-openai"
}

// 原 CustomOpenAIConfig（settings.customOpenAIConfig 列的 JSON 形态，§3.1 M6）
struct CustomOpenAIConfig: Codable, Sendable {
    var endpoint: String
    var apiKey: String?
    var model: String
    var maxTokens: Int?
    var temperature: Double?
    var topP: Double?
}

// 原 RecordingPreferences（首选设备）
struct RecordingPreferences: Codable, Sendable {
    var preferredMicDevice: String?
    var preferredSystemDevice: String?
}
```

方法映射：`getTranscriptConfig()`→ `await settingsRepo.transcriptSettings()`（§3 `transcript_settings` 表）；`getModelConfig()`→ `await settingsRepo.modelConfig()`（§3 `settings` 表 + Keychain 合并）；`getRecordingPreferences()`→ `RecordingPreferences`（@AppStorage / §7）；`getCustomOpenAIConfig()`/`saveCustomOpenAIConfig()`→ `settingsRepo` 读写 `customOpenAIConfig` 列；`testCustomOpenAIConnection(endpoint,apiKey,model)`→ `await OpenAICompatibleProvider(...).testConnection() -> (status:String, message:String, httpStatus:Int?)`（§14）。

#### 22.3.5 更新服务（原 `updateService.ts`）→ Sparkle（§2/§4.6）

原 Tauri updater 整体替换为 Sparkle。**保留 24h 节流语义**（避免每次启动都查）：常量 `CHECK_INTERVAL_MS = 24 * 60 * 60 * 1000`（24 小时）→ Swift `static let checkInterval: TimeInterval = 24 * 60 * 60`。Sparkle 自带 `SUEnableAutomaticChecks` + `SUScheduledCheckInterval`（plist，§2.5），可直接配 86400 实现等价节流。手动「检查更新」走 `updater.checkForUpdates()`（§4.6 菜单项）。保留类型语义（Sparkle 内部已有等价物，仅供 UI 展示）：

```swift
struct UpdateInfo: Sendable {
    var available: Bool
    var currentVersion: String
    var version: String?
    var date: String?
    var body: String?
    var downloadUrl: String?
}
// UpdateProgress{downloaded,total,percentage}：Sparkle 下载进度由 SPUUserDriver 回调提供，不必自定义。
```

`wasCheckedRecently()`（距上次检查 <24h）→ 由 Sparkle 调度替代；若需手动节流，记 `@AppStorage("lastUpdateCheck") var lastCheck: Double` 比较。原 `updateCheckInProgress` 互斥（重复检查抛 `'Update check already in progress'`）→ Sparkle 内部已处理并发，无需复刻。

#### 22.3.6 崩溃恢复缓存（原 `indexedDBService.ts`）→ GRDB 恢复表 / checkpoint 文件（§7）

原 `indexedDBService` 是浏览器 IndexedDB 实现的「录音崩溃恢复」缓存：App 崩溃/异常关闭、转写尚未存入 SQLite 时，IndexedDB 保留转写与元数据供下次启动恢复。**Swift 版无浏览器 IndexedDB**——改用 §7 的 checkpoint 文件（音频）+ GRDB 内一张恢复表（或 Application Support 下的 recovery store）持久未保存转写。**保留其数据形状、主键格式、清理策略语义**（这些是恢复系统的硬约定）。

数据库标识（原 `DB_NAME='MeetilyRecoveryDB'`, `DB_VERSION=1`）→ Swift 用同一 GRDB 库内的恢复表（§3），或独立 `recovery.sqlite`。两个「对象存储」→ 两张表：

```swift
// 原 meetings store（keyPath=meetingId，主键格式 "meeting-{timestamp}"）
struct RecoveryMeetingMetadata: Codable, Sendable, Identifiable {
    var meetingId: String        // 主键 "meeting-{timestamp}"（Unix 毫秒）
    var id: String { meetingId }
    var title: String
    var startTime: Double         // Unix 毫秒
    var lastUpdated: Double       // Unix 毫秒
    var transcriptCount: Int
    var savedToSQLite: Bool       // 是否已存入正式库
    var folderPath: String?       // 录音文件夹路径
}

// 原 transcripts store（keyPath=id autoIncrement；索引 meetingId/storedAt）
struct StoredTranscript: Codable, Sendable, Identifiable {
    var id: Int?                  // 自增主键
    var meetingId: String         // 外键
    var text: String
    var timestamp: String         // ISO 8601
    var confidence: Double
    var sequenceId: Int           // 排序序号
    var storedAt: Double          // 保存时 Unix 毫秒
    var audioStartTime: Double?
    var audioEndTime: Double?
    var duration: Double?
}
```

方法语义（原单例 `indexedDBService` → §7 的 `RecoveryStore` actor / Repository，行为照搬）：
- `init()`：去重锁（一次初始化）；建上述两张表与索引（GRDB migration 幂等）。
- `saveMeetingMetadata` / `getMeetingMetadata` / `getAllMeetings`：`getAllMeetings` **只返回 `savedToSQLite == false`（未保存）的会议，按 `lastUpdated` 降序**——这是「恢复候选」来源。
- `markMeetingSaved(meetingId)`：置 `savedToSQLite=true` 并刷新 `lastUpdated`；失败仅 warn。
- `deleteMeeting(meetingId)`：**同一事务**里先删该会议全部 transcripts 再删 meeting 记录（GRDB `write { db in ... }` 单事务，注意不可重入铁律 §2.3）。
- `saveTranscript(meetingId, transcript)`：把 `transcript` add 到表（带 `storedAt = nowMillis`），**同事务**把对应 meeting 的 `lastUpdated` 更新、`transcriptCount += 1`；失败仅 warn（不打断录音）。
- `getTranscripts(meetingId)`：经 meetingId 取出后**按 `sequenceId` 升序**；`getTranscriptCount(meetingId)`：count。
- **清理策略（保留窗口，硬约定）**：未保存会议保留 7 天 → `deleteOldMeetings(daysOld:)` 删 `lastUpdated < now - daysOld天` 的会议，返回删除数；已保存会议保存后一段时间清理 → `deleteSavedMeetings(hoursOld:)` **仅在 `savedToSQLite==true` 中**删 `lastUpdated < now - hoursOld小时` 的，返回删除数。调用点：未保存 7 天清理 + 已保存若干小时后清理（§7 / §17 启动流程）。
- 私有助手 `deleteTranscriptsForMeetingInternal`：在事务内按 meetingId 删该会议全部 transcripts（GRDB 一条 `DELETE ... WHERE meeting_id = :id`，命名参数 §2.3）。

> 复刻提示：原「IndexedDB 失败仅 warn 不打断录音」的容错语义务必保留——恢复缓存是「尽力而为」的旁路，任何写失败都不能影响主录音流。Swift 用 `try?` + `Logger.warning` 实现。

---

### 22.4 工具库与模型元数据（原 lib/）

原 `lib/` 含无状态工具、模型元数据表、Tauri 命令包装类、分析门面、录音合规通知。命令包装类删除（直接调 actor）；**模型元数据表与判定/展示助手 1:1 保留**（它们决定模型列表 UI）。

#### 22.4.1 工具函数（原 `lib/utils.ts`）

- `cn(...)`（`twMerge(clsx(...))` 合并 Tailwind 类名）→ **删除**，SwiftUI 用 modifier，无对应物。
- `isOllamaNotInstalledError(errorMessage)` → **保留**（§22.6.3 摘要生成在 Ollama 缺失时给「下载 Ollama」引导用）。把错误信息转小写，命中以下任一子串即认为 Ollama 未安装/未运行；空串返回 false：

```swift
func isOllamaNotInstalledError(_ message: String) -> Bool {
    let m = message.lowercased()
    if m.isEmpty { return false }
    let needles = [
        "cannot connect", "connection refused", "cli not found", "not in path",
        "ollama cli not found", "not found or not in path",
        "please check if the server is running",
        "please check if the ollama server is running", "econnrefused",
    ]
    return needles.contains { m.contains($0) }
}
```

#### 22.4.2 Whisper 模型元数据（原 `lib/whisper.ts`）

类型与模型展示元数据表 + 一组纯助手函数。命令包装类 `WhisperAPI` 删除（直接调 §9 `WhisperEngine` actor）。**模型元数据表与助手函数照搬**（§9 模型管理 UI 用）。

```swift
enum ModelAccuracy: String, Codable, Sendable { case high = "High", good = "Good", decent = "Decent" }
enum ProcessingSpeed: String, Codable, Sendable {
    case slow = "Slow", medium = "Medium", fast = "Fast", veryFast = "Very Fast"
}

// 原 ModelStatus 联合（Available/Missing/Downloading(进度)/Error(消息)/Corrupted(尺寸))
enum ModelStatus: Codable, Sendable, Equatable {
    case available
    case missing
    case downloading(Double)                                  // 进度 0..1
    case error(String)
    case corrupted(fileSize: Int, expectedMinSize: Int)
}

struct WhisperModelInfo: Codable, Sendable, Identifiable {
    var name: String
    var path: String
    var sizeMb: Int
    var accuracy: ModelAccuracy
    var speed: ProcessingSpeed
    var status: ModelStatus
    var description: String?
    var id: String { name }
}
```

模型展示元数据表 `MODEL_CONFIGS`（model → sizeMb / accuracy / speed，照抄三组）：

```swift
// (sizeMb, accuracy, speed)；description 见 §9
enum WhisperModelConfigs {
    static let table: [String: (sizeMb: Int, accuracy: ModelAccuracy, speed: ProcessingSpeed)] = [
        // f16
        "large-v3":            (2951, .high,   .slow),
        "large-v3-turbo":      (1549, .high,   .medium),
        "medium":              (1463, .high,   .slow),
        "small":               (466,  .good,   .medium),
        "base":                (142,  .good,   .fast),
        "tiny":                (39,   .decent, .veryFast),
        // Q5_1
        "tiny-q5_1":           (31,   .decent, .veryFast),
        "base-q5_1":           (57,   .good,   .fast),
        "small-q5_1":          (181,  .good,   .fast),
        // Q5_0
        "medium-q5_0":         (514,  .high,   .medium),
        "large-v3-turbo-q5_0": (547,  .high,   .medium),
        "large-v3-q5_0":       (1031, .high,   .slow),
    ]
}
```

> 注意（§4.1）：WhisperKit 的真实模型名是按文件大小编码的（如 `large-v3-v20240930_626MB`），下载靠 `WhisperKit.download(variant:)`。上表的 `large-v3`/`q5_*` 等是原 whisper.cpp 命名体系——Swift 版用 WhisperKit 时需把这些**展示名映射到 WhisperKit variant**（§9 维护映射表）；本表保留的是「精度/速度/尺寸」的展示语义与默认模型集合，UI 据此分组展示。

纯助手函数（行为照搬）：

```swift
func getModelIcon(_ accuracy: ModelAccuracy) -> String          // high="🔥" good="⚡" decent="🚀" 默认"📊"
func getStatusColor(_ status: ModelStatus) -> String            // available=green missing=gray downloading=blue error=red
func formatFileSize(_ sizeMb: Int) -> String                    // ≥1000 → "X.YGB"，否则 "NMB"
func getModelType(_ name: String) -> String                     // 按后缀判 "f16"|"q5_1"|"q5_0"|"q4_0"，无后缀=f16
func getModelBaseName(_ name: String) -> String                 // 去 -q5_1/-q5_0/-q4_0 后缀（正则 /-q[45]_[01]$/）
func isQuantizedModel(_ name: String) -> Bool                   // 含 "-q"
func getModelPerformanceBadge(_ name: String) -> (label: String, color: String)
    // f16="Full Precision"/blue, q5_1="Balanced+"/green, q5_0="Balanced"/green, q4_0="Fast"/orange
func getModelTagline(_ name: String, _ speed: ProcessingSpeed, _ accuracy: ModelAccuracy) -> String
    // 组合「速度短语 • 特征短语」，含量化补充
func groupModelsByBase(_ models: [WhisperModelInfo]) -> [String: [WhisperModelInfo]]
    // 按 baseName 分组，组内按 f16 < q5_1 < q5_0 < q4_0 排序
func getRecommendedModel(ram: Int?, cores: Int?) -> String
    // 无规格 → "medium-q5_0"；RAM≥8000 && cores≥8 → "large-v3"；RAM≥4000 && cores≥4 → "medium"；否则 "small"
```

#### 22.4.3 Parakeet 模型元数据（原 `lib/parakeet.ts`）

Parakeet（NVIDIA NeMo 系本地转写，§10 FluidAudio）。类型同 Whisper，多一个 `quantization` 维度，`ProcessingSpeed` 多 `Ultra Fast`。命令包装类 `ParakeetAPI` 删除（直接调 §10 `ParakeetEngine` actor）。

```swift
enum QuantizationType: String, Codable, Sendable { case fp32 = "FP32", int8 = "Int8" }

// Parakeet 的 ProcessingSpeed 比 Whisper 多一档 ultraFast
enum ParakeetSpeed: String, Codable, Sendable {
    case slow = "Slow", medium = "Medium", fast = "Fast", veryFast = "Very Fast", ultraFast = "Ultra Fast"
}

struct ParakeetModelInfo: Codable, Sendable, Identifiable {
    var name: String
    var path: String
    var sizeMb: Int
    var accuracy: ModelAccuracy
    var speed: ParakeetSpeed
    var status: ModelStatus            // 同 §22.4.2 的 ModelStatus
    var description: String?
    var quantization: QuantizationType
    var id: String { name }
}

// UI 友好展示（原 ModelDisplayInfo）
struct ModelDisplayInfo: Sendable {
    var friendlyName: String
    var icon: String
    var tagline: String
    var recommended: Bool
    var tier: ModelTier   // fastest | balanced | precise
}
enum ModelTier: String, Sendable { case fastest, balanced, precise }
```

`MODEL_DISPLAY_CONFIG`（UI 友好展示，照抄）：

```swift
enum ParakeetDisplayConfig {
    static let table: [String: ModelDisplayInfo] = [
        "parakeet-tdt-0.6b-v3-int8": .init(
            friendlyName: "Lightning", icon: "⚡",
            tagline: "Real time • Best for speed, great accuracy",
            recommended: true, tier: .fastest),
        "parakeet-tdt-0.6b-v2-int8": .init(
            friendlyName: "Compact", icon: "📦",
            tagline: "Real time • Smaller size",
            recommended: false, tier: .balanced),
        "parakeet-tdt-0.6b-v3-fp32": .init(
            friendlyName: "Precise", icon: "🎯",
            tagline: "20x real-time • Higher accuracy",
            recommended: false, tier: .precise),
    ]
}
```

`PARAKEET_MODEL_CONFIGS`（模型源 huggingface `istupakov/parakeet-tdt-0.6b-v3-onnx`；§10 实际用 FluidAudio `.v3`/`.v2`，本表保留展示语义）：

```swift
enum ParakeetModelConfigs {
    // (sizeMb, accuracy, speed, quantization)
    static let table: [String: (sizeMb: Int, accuracy: ModelAccuracy, speed: ParakeetSpeed, quantization: QuantizationType)] = [
        "parakeet-tdt-0.6b-v3-int8": (670,  .high, .ultraFast, .int8),
        "parakeet-tdt-0.6b-v2-int8": (661,  .high, .veryFast,  .int8),
        "parakeet-tdt-0.6b-v3-fp32": (2554, .high, .fast,      .fp32),
    ]
}
```

助手函数：`getModelIcon`、`getModelDisplayName(name)`（取 friendlyName，无则原名）、`getModelDisplayInfo(name)`、`getStatusColor`、`formatFileSize`、`isQuantizedModel(name)`（含 `"int8"`）、`getModelPerformanceBadge(quantization)`（`.fp32`→("Full Precision", blue)、`.int8`→("Int8 Quantized", green)）、`getRecommendedModel(...)`（**始终返回 `"parakeet-tdt-0.6b-v3-int8"`**）。

#### 22.4.4 内置 AI 模型元数据（原 `lib/builtin-ai.ts`）

内置 AI（本地摘要模型，provider `builtin-ai`，§13 MLX）。原项目是 GGUF 模型；**Swift 版用 MLX**（§4.3，模型如 `qwen3_1_7b_4bit`），`gguf_file` 字段在 MLX 路径下不适用——保留字段名兼容但语义改为「MLX 模型目录标识」。状态机用带 `type` 的判别联合（与 whisper/parakeet 的裸联合不同），Swift 用 enum 关联值天然表达。

```swift
struct BuiltInModelInfo: Codable, Sendable, Identifiable {
    var name: String
    var displayName: String
    var status: BuiltInModelStatus
    var path: String
    var sizeMb: Int
    var contextSize: Int
    var description: String
    var ggufFile: String          // MLX 路径下 = 模型目录标识（保留字段名）
    var id: String { name }
}

// 原 BuiltInModelStatus 判别联合
enum BuiltInModelStatus: Codable, Sendable, Equatable {
    case notDownloaded
    case downloading(progress: Double)
    case available
    case corrupted(fileSize: Int, expectedMinSize: Int)
    case error(String)
}
```

判定/展示助手（按 status 分支，照搬）：

```swift
func isModelAvailable(_ s: BuiltInModelStatus) -> Bool       // case .available
func isModelDownloading(_ s: BuiltInModelStatus) -> Bool     // case .downloading
func isModelNotDownloaded(_ s: BuiltInModelStatus) -> Bool   // case .notDownloaded
func isModelCorrupted(_ s: BuiltInModelStatus) -> Bool       // case .corrupted
func isModelError(_ s: BuiltInModelStatus) -> Bool           // case .error
func getStatusColor(_ s: BuiltInModelStatus) -> String
    // available=green downloading=blue notDownloaded=gray corrupted/error=red
func getStatusLabel(_ s: BuiltInModelStatus) -> String
    // downloading 显示 "Downloading {progress}%"（progress 取百分比整数）
```

命令包装类 `BuiltInAIAPI` 删除 → 直接调 §13 `BuiltInAIService`（`listModels()`/`modelInfo(_:)`/`isModelReady(_:refresh:)`/`availableSummaryModel()`/`downloadModel(_:)`/`cancelDownload(_:)`/`deleteModel(_:)`/`modelsDirectory()`，对齐 §1.6「built-in AI」）。

#### 22.4.5 录音合规通知（原 `lib/recordingNotification.tsx`）

原 `sonner` toast + `@tauri-apps/plugin-store` 的 `preferences.json`。Swift 版改为 SwiftUI 提醒视图 + 偏好开关（§7/§16）。**保留语义**：读偏好 `show_recording_notification`（默认 `true`）；为真则展示「🔴 Recording Started」提醒（含「提醒所有参会者本会议正在录制」文案、「Don't show this again」复选框、「I've Notified Participants」按钮）。按钮点击：若勾了复选框则把 `show_recording_notification` 设为 `false` 保存；记录分析事件 `recording_notification_acknowledged`（§16，`location="toast"`）；关闭提醒。提醒默认 `duration=10000`ms、`position="bottom-right"`（SwiftUI 下 → 10s 自动消失的右下角浮层）。整个过程容错（失败仅打日志，不影响录音）。被「成功开始录音后」调用（§22.5.1 / §7）。

```swift
@MainActor
func showRecordingNotification() async {
    // 读 @AppStorage("show_recording_notification") 默认 true；为真则展示合规浮层，逻辑同上。
    // 失败仅 Logger.warning，不抛错。
}
```

#### 22.4.6 分析门面（原 `lib/analytics.ts`）

原 `class Analytics`（全静态）是「前端 → Rust 分析层」门面：事件经 `invoke('track_event', ...)` 到 Rust 再转 PostHog，同时维护 Tauri Store `analytics.json` 做本地计数。**Swift 版分析子系统见 §16**（`AnalyticsService`，PostHog Swift 包或 URLSession 自报）——本节不重复 §16，只**保留原前端独有的「本地计数键 + 业务事件清单 + 属性语义」**，这些是埋点契约。

`analytics.json` 本地存储（原 Tauri Store → Swift `UserDefaults` 或 Application Support 下 JSON，键名照搬）：`user_id`、`is_first_launch`、`last_daily_tracked`、`total_meetings`、`last_meeting_date`、`daily_meeting_counts`（`["YYYY-MM-DD": Int]`）、`features_used`（`[name: {first_used, use_count}]`）、`copy_counts`（`["YYYY-MM-DD": {transcript: Int, summary: Int}]`）。

本地计数助手语义（照搬）：
- 持久用户 ID：读 `user_id`，不存在则生成 `"user_\(nowMillis)_\(random)"`，写 `user_id` 与 `is_first_launch=true`。Swift 用 `UserDefaults`/Application Support JSON（无浏览器 `sessionStorage` 回退需要）。
- `checkAndTrackFirstLaunch`：`is_first_launch` 为真则 track first launch + 置 false。
- `checkAndTrackDailyUsage`：比较 `last_daily_tracked` 与今天 `YYYY-MM-DD`，新一天则 track daily active。
- `updateMeetingCount`：`total_meetings += 1`；`last_meeting_date = ISO now`；`daily_meeting_counts[today] += 1`。
- `getMeetingsCountToday`：`daily_meeting_counts[today]`。
- `hasUsedFeatureBefore(name)` / `markFeatureUsed(name)`：`features_used[name]` 存在判定 / 写 `{first_used, use_count}`（已存在则 `use_count++`）。
- `calculateDaysSince(dateKey)`：`(now - store[dateKey])` 转天数。

平台/设备检测：原 `getDeviceInfo` 从 `navigator.userAgent` 推断 platform/os_version/architecture。Swift 版**直接用系统 API**（`ProcessInfo.processInfo.operatingSystemVersionString`、`uname`/`utsname` 取 arch=`arm64`；platform 恒为 `"macOS"`），缓存到 `deviceInfo`。`DeviceInfo{platform, osVersion, architecture}`、`UserSession{sessionId, userId, startTime, lastHeartbeat, isActive}` 保留。

业务事件清单（事件名 → 触发点；**所有属性值强制为字符串**，对齐原 `AnalyticsProperties` 索引签名）：

| 事件名 | 触发点 / 附带属性 |
|---|---|
| `session_started` | 附 days_since_last_meeting/total_meetings/platform/os_version/architecture |
| `session_ended` | 附 session_duration_seconds/meetings_in_session/platform/os_version |
| `meeting_completed` | metrics={duration_seconds,transcript_segments,transcript_word_count,words_per_minute,meetings_today} + day_of_week/hour_of_day/platform/os_version；并 meetingsInSession++ |
| `feature_used` | 附 is_first_use + 平台信息（原 trackFeatureUsedEnhanced） |
| `transcript_copied` / `summary_copied` | 维护 copy_counts 并附 copy_count_today（原 trackCopy） |
| `meeting_started` | meetingId/meetingTitle |
| `recording_started` / `recording_stopped` | meetingId(+durationSeconds) |
| `meeting_deleted` | meetingId |
| `settings_changed` | settingType/newValue |
| `page_view_{pageName}` | properties.page |
| `button_click_{buttonName}` | properties.button(+location) |
| `error` | error_type/error_message |
| `app_started` | timestamp |
| `transcription_error` / `transcription_success` | (+duration) |
| `summary_generation_started` | provider/model/transcriptLength/timeSinceRecordingMinutes + 平台信息 |
| `summary_generation_completed` | provider/model/success(+durationSeconds/errorMessage) |
| `summary_regenerated` | provider/model |
| `model_changed` | oldProvider/oldModel/newProvider/newModel |
| `custom_prompt_used` | promptLength |
| `backend_connection` | success/error/timestamp（Swift 版无后端，**此事件删除**） |
| `user_activated` | **首次会议达成时**触发（§22.5.2 停止录音、`total_meetings===1` 时） |

> 复刻要点（照搬）：未初始化时绝大多数 track 方法 `Logger.warning` 并**静默返回不抛错**（埋点不能影响主流程）。原 `waitForInitialization(timeout=5000)`（轮询 100ms 直到 initialized）→ Swift 用 `await analyticsService.ready` 或带超时的 `Task`。`backend_connection` 事件因无后端删除。

---

### 22.5 通用编排逻辑（原 hooks/ 根目录）

原 hooks 持有「页面级状态机 + 副作用编排」。Swift 版**没有 React hook**——这些逻辑并入对应 `@MainActor @Observable` Model 的方法/属性，或 SwiftUI `.task`/`.onChange` modifier（§17–§21）。本节保留每个 hook 的**状态机、魔法常量、算法步骤、边界处理**（最有价值部分）。映射规律：`useXxx` 返回的 `state` → Model 的 `@Observable` 属性；返回的 `handler` → Model 的 `async func`；hook 内 `useEffect` → SwiftUI `.task`/`.onChange` 或 Model 的 `AsyncStream` 消费循环。

#### 22.5.1 开始录音生命周期（原 `useRecordingStart`）→ `RecordingStateModel.startRecording()`

并入 `RecordingStateModel`（§17）。状态：`isAutoStarting: Bool`。依赖：`TranscriptModel`（`clearTranscripts`、`meetingTitle`）、`SidebarModel`（`isMeetingActive`）、`ConfigModel`（`selectedDevices`）、`RecordingManager`、`AnalyticsService`、`showRecordingNotification`。

内部纯函数 `generateMeetingTitle()`：生成 `"Meeting DD_MM_YY_HH_MM_SS"`（各段补零，年份取后两位）。

模型就绪守卫（录音前置）：
- `checkParakeetReady()`：`await parakeetEngine.ensureInitialized()` 后 `await parakeetEngine.hasAvailableModels()`，异常返回 false（§10）。
- `checkIfModelDownloading()`：`await parakeetEngine.availableModels()`，检查是否有模型 status 处于 `.downloading`（§10）。

`startRecording()` 算法（伪代码，照搬）：

```
1. parakeetReady = await checkParakeetReady()
2. if !parakeetReady:
     if await checkIfModelDownloading():
        提示「Model download in progress」+ 分析事件 start_recording_blocked_downloading
     else:
        提示「Transcription model not ready」+ 弹模型选择(modelSelector) + 分析 start_recording_blocked_missing
     status = .idle; return
3. title = generateMeetingTitle(); transcriptModel.meetingTitle = title
4. status = .starting（文案 "Initializing recording..."）
5. await recordingManager.start(mic: config.selectedDevices?.mic, system: config.selectedDevices?.system, meetingName: title)
6. isRecording = true; transcriptModel.clearTranscripts(); sidebar.isMeetingActive = true; 分析 start_recording
7. await showRecordingNotification()
   catch: status = .error(msg); isRecording = false; 分析 start_recording_error; throw（让录音控制视图处理设备错误）
```

两个自动开始入口（同样走守卫，仅分析 location 标签不同）：
- 启动时检查持久标志（原 `sessionStorage.getItem('autoStartRecording')==='true'`，来自侧栏导航）→ Swift 用一次性标志（`@AppStorage` 或 Model 上的瞬时 flag），命中后清标志并自动开始（分析 location `"sidebar_auto"`）。
- 应用内通知 `"start-recording-from-sidebar"`（已在首页时由侧栏触发）→ Swift 用 `NotificationCenter` 或 Model 间直接调用（分析 location `"sidebar_direct"`）。

> 注意（照搬）：`.recording` 状态**不在此处设置**，而由 `RecordingManager` 发出 `recording-started`（Swift：`RecordingManager.events` 流或 `RecordingStateModel` 监听）后由状态机置位（§17）。

#### 22.5.2 停止录音编排（原 `useRecordingStop`）→ `RecordingStateModel.stopRecording(callApi:)`

停止 → 等转写收尾 → 存库 → 导航。状态：`isStopping`/`isProcessingTranscript`/`isSavingTranscript`/`summaryStatus`。

```swift
enum SummaryStatus: String, Sendable {
    case idle, processing, summarizing, regenerating, completed, error
}
```

**关键常量/阈值（照搬）**：`MAX_WAIT_TIME = 60_000`ms（最长等转写 60s）、`POLL_INTERVAL = 500`ms（每 500ms 轮询）、转写「无活动」判定 `lastActivityMs > 8000`（8s）且 `chunksInQueue == 0`、转写完成后再等 `4000`ms 收尾段、flush 后再等 `500`ms 让状态沉淀、自动导航延迟 `2000`ms。

竞态控制（原两个 ref → Swift Model 的 `Task`/标志）：`stopInProgress`（防 UI 与菜单栏同时停止的重复调用）；`recordingStoppedData`（持有「写入持久标志的 folderPath/meetingName」的 `Task`，解决与停止完成事件的竞态）。

监听 `RecordingManager` 的 `recording-stopped`（载荷 `RecordingStoppedPayload{message, folderPath?, meetingName?}`），把 `folderPath`/`meetingName` 暂存（原写 `sessionStorage` 的 `last_recording_folder_path`/`last_recording_meeting_name`）→ Swift 用 Model 瞬时属性或 `@AppStorage`。

`stopRecording(callApi:)` 算法（照搬）：

```
0. 若有 recordingStoppedData Task，await 之；若 stopInProgress 已置位则 return；置位 stopInProgress
1. status = .stopping; isRecording = false; isRecordingDisabled = true
   （注：recordingManager.stop 已由录音控制视图调过，本方法只做停止后处理）
2. status = .processingTranscripts（文案 "Waiting for transcription..."）
3. 监听 transcription-complete 设标志；循环轮询 await transcriptionService.status：
     - !isProcessing && chunksInQueue==0 → 完成
     - lastActivityMs>8000 && chunksInQueue==0 → 视为完成
     - chunksInQueue>0 → 更新状态文案
     每轮 sleep(500ms); elapsed += 500，直到 MAX_WAIT_TIME
   解除监听
4. 若超时则 warn；否则 sleep(4000ms) 等迟到段
5. status = .processingTranscripts（文案 "Flushing transcript buffer..."）；transcriptModel.flushBuffer(); sleep(500ms)
6. if callApi && transcriptionComplete:
     status = .saving
     freshTranscripts = [当前 transcript 段快照]
     folderPath/savedMeetingName = 暂存读取
     meetingId = await repo.saveMeeting(title: savedMeetingName ?? meetingTitle ?? "New Meeting",
                                        transcripts: freshTranscripts, folderPath: folderPath)
       （缺失 meetingId 则抛错）
     await recoveryStore.markMeetingSaved(meetingId)
     清理暂存（folderPath/meetingName/当前恢复 meetingId）
     await sidebar.refetchMeetings(); currentMeeting = await repo.meeting(id: meetingId)
     status = .completed
     提示成功（带「View Meeting」action 跳会议详情 id=...）
     after(2000ms): 导航到会议详情(id, source:recording); transcriptModel.clearTranscripts(); status = .idle
     // 分析：算 duration（末段 audioEndTime/startTime）、word count、wpm、meetings_today；
     //       trackMeetingCompleted + updateMeetingCount；若 analytics 本地 total_meetings==1 触发 user_activated
     catch saveError: status = .error; 提示失败; throw
   else: status = .idle
7. sidebar.isMeetingActive = false; isRecordingDisabled = false
   catch: status = .error
   finally: stopInProgress = false
```

原把 `handleRecordingStop` 挂到 `window.handleRecordingStop`（供 Rust 托盘回调）→ Swift 版菜单栏「停止」直接调 `RecordingStateModel.stopRecording(callApi:)`（§17 `MenuBarExtra`），无需全局挂载。返回的 `summaryStatus` 从录音状态派生（`.processingTranscripts → .processing`，否则 `.idle`，向后兼容）。

#### 22.5.3 前后端录音状态同步（原 `useRecordingStateSync`）

原每 `1000ms` 轮询 `recordingService.isRecording()` 对齐前后端状态（防 UI 与后端不一致），仅当 `window.__TAURI__` 存在时启动。**Swift 版基本不需要**——录音状态由 `RecordingManager`（actor）单一持有，`RecordingStateModel` 经 `AsyncStream`/属性直接反映，不存在「两个进程状态漂移」问题。保留 `isRecordingDisabled`（防处理期间重复触发录音）作为 `RecordingStateModel` 属性。若仍想要保险轮询，可用 `.task` + 1s 循环对齐，但通常移除。

#### 22.5.4 打字机式逐字显示（原 `useTranscriptStreaming`）→ 视图层动画

纯 UI 动画，不调任何后端。**常量照搬**：`INTERVAL_MS=15`（揭示间隔）、`DURATION_MS=800`（总时长）、`INITIAL_CHARS=5`（立即显示前 5 字符）。算法：检测到 `segments` 末尾出现新 id（与上次不同）时，先立即显示前 5 字符，再每 15ms 增加 `charsPerTick = max(2, ceil((len-5)/(800/15)))` 个字符直到全显；非录音/未启用/无段时清理并清空。`getDisplayText(segment)`：正在流式的段返回 `visibleText`，其余返回完整 `text`。

Swift 实现：在转录展示视图（§18）内用 `@State var visibleText` + `Timer.publish(every: 0.015)` 或 `Task { for ... { try await Task.sleep(...) } }` 驱动；或用 SwiftUI `.animation` + `AttributedString` 渐显。逻辑/常量与上一致。

#### 22.5.5 崩溃恢复编排（原 `useTranscriptRecovery`）→ `RecoveryModel`

依赖 §22.3.6 的 `RecoveryStore` 与 §3 的 `MeetingRepository`，以及 §7 的音频 checkpoint 恢复。状态：`recoverableMeetings: [RecoveryMeetingMetadata]`、`isLoading`、`isRecovering`。

```swift
struct AudioRecoveryStatus: Sendable {
    var status: String   // "success" | "partial" | "failed" | "none"
    var chunkCount: Int
    var estimatedDurationSeconds: Double
    var audioFilePath: String?
    var message: String
}
```

`checkForRecoverableTranscripts()`：取 `recoveryStore.getAllMeetings()`（即未保存会议），**过滤「`lastUpdated` 在 7 天内 且 早于 15 秒前」**——15 秒下限防止把刚停录还没存的当前会议误列。对每个有 `folderPath` 的会议调 `await recordingManager.hasAudioCheckpoints(meetingFolder:)` 检查音频检查点存在性，没有则把 `folderPath` 置空（UI 显示「无音频」）。

`recoverMeeting(meetingId)` 算法（照搬，原 Tauri 命令 → §7 方法）：

```
1. metadata = recoveryStore.getMeetingMetadata(meetingId)；无则抛错
2. stored = recoveryStore.getTranscripts(meetingId)（按 sequenceId 排序）；空则抛错
3. folderPath = metadata.folderPath，无则尝试 await recordingManager.meetingFolderURL
4. 若有 folderPath:
     audioStatus = await recordingManager.recoverAudioFromCheckpoints(meetingFolder: folderPath, sampleRate: 48000)
     失败则 audioStatus = .failed
   无 folderPath 则 audioStatus = .none
5. 把 [StoredTranscript] 转换为 saveMeeting 期望形态
   (id/text/timestamp/sequenceId/chunkStartTime/isPartial/confidence/audioStartTime/audioEndTime/duration)
6. savedMeetingId = await repo.saveMeeting(title: metadata.title, transcripts: formatted, folderPath: folderPath)
7. await recoveryStore.markMeetingSaved(meetingId)
8. 若有 folderPath: await recordingManager.cleanupCheckpoints(meetingFolder: folderPath)（失败非致命）
9. 从 recoverableMeetings 移除该项；返回 (success:true, audioRecoveryStatus:audioStatus, meetingId:savedMeetingId)
```

`deleteRecoverableMeeting(meetingId)`：`recoveryStore.deleteMeeting(meetingId)` 后从列表移除。涉及的 §7 方法：`hasAudioCheckpoints`、`meetingFolderURL`、`recoverAudioFromCheckpoints(meetingFolder:sampleRate:)`（**sampleRate=48000**）、`cleanupCheckpoints(meetingFolder:)`。

#### 22.5.6 分页加载转写（原 `usePaginatedTranscripts`）→ `MeetingDetailModel` 分页

会议详情页分页加载（§20）。**常量 `DEFAULT_PAGE_SIZE = 100`**。命令 → §3 Repository：`await repo.meetingMetadata(id:) -> MeetingMetadata`；`await repo.transcripts(meetingId:limit:offset:) -> PaginatedTranscriptsResponse`。

状态：`metadata`、`segments: [TranscriptSegmentData]`、`transcripts: [Transcript]`、`isLoading`、`isLoadingMore`、`hasMore`、`totalCount`、`loadedCount`、`error`。

要点（照搬）：用 `offset`、`loadedMeetingId`（避免重复加载同会议）、`isLoading` 标志、`lastLoadTime`（去抖：两次 `loadMore` 间隔需 ≥100ms）。追加时**按 `id` 去重并按 `audioStartTime` 升序排序**。纯函数 `convertTranscriptsToSegments` 把 `[Transcript]` 映射为 `[TranscriptSegmentData]`（`timestamp = audioStartTime ?? 0`，`endTime = audioEndTime`），`segments` 缓存（Swift 用 `@Observable` 派生属性或显式缓存）。`refetch()` 用于「重新转写」后强制刷新。

#### 22.5.7 分块转写进度（原 `useProcessingProgress`）→ `ProcessingProgressModel`（纯本地）

分块转写/导入进度管理，不调后端（§8 导入 / §9 并行转录的进度展示）。

```swift
struct ProcessingSession: Sendable {
    var sessionId: String
    var totalAudioDurationMs: Double
    var chunkDurationMs: Double
    var startTime: Double
    var isPaused: Bool
    var modelName: String
}
```

逻辑（照搬）：`initializeSession(totalAudioDurationMs:chunkDurationMs:modelName:)`（默认 `chunkDurationMs=30000`=30s、`modelName="unknown"`），按 `ceil(totalAudioDurationMs / chunkDurationMs)` 建块数组（全 `.pending`）。`completeChunk(chunkId:transcribedText:)` 记 `durationMs`、保存 `textPreview`（**前 100 字符**）。用每块开始时间算耗时。`calculateEstimatedTime` 按已完成块平均耗时估剩余，写 `estimatedRemainingMs`。`saveProgressState/loadProgressState/clearSavedState` 用持久化键 `"transcription_progress"`（原 `localStorage` → Swift `UserDefaults`/Application Support JSON）支持续传。`isComplete = total>0 && completed==total`，`hasFailures = failed>0`。方法集：`startChunkProcessing`/`completeChunk`/`failChunk`/`pauseProcessing`/`resumeProcessing`/`cancelProcessing`/`reset`。`ProcessingProgress`/`ChunkStatus` 形态见 §19（块进度展示组件）。

#### 22.5.8 音频回放（原 `useAudioPlayer`）→ `AudioPlayerModel`（AVFoundation）

原用浏览器 Web Audio API（`AudioContext` + `AudioBufferSourceNode`）+ Tauri `read_audio_file` 读字节。**Swift 版用 `AVAudioPlayer` 或 `AVPlayer`**（直接读文件 URL，无需先把字节读进内存解码）。状态：`isPlaying`、`currentTime`、`duration`、`error`。

```swift
@MainActor @Observable final class AudioPlayerModel {
    var isPlaying = false
    var currentTime: Double = 0
    var duration: Double = 0
    var error: String?
    func load(_ audioURL: URL?) { /* AVAudioPlayer(contentsOf:)，设 duration */ }
    func play() async { /* 从 seek 位置起播；用 Timer/displayLink 更新 currentTime */ }
    func pause() { }
    func seek(to time: Double) async { /* 调整播放位置，正在播则继续 */ }
}
```

原 `read_audio_file`（参数 `filePath`）唯一 Tauri 命令在 Swift 下消失——`AVAudioPlayer(contentsOf: url)` 直接读文件。点 transcript 段跳到对应音频位置：用段的 `audioStartTime` 调 `seek(to:)`（§1.3 回放同步洞见）。

#### 22.5.9 导入音频（原 `useImportAudio`）→ `ImportDialogModel`（§8）

导入音频文件离线转写（Beta，§8）。状态机与类型照搬：

```swift
struct AudioFileInfo: Sendable {
    var path: String; var filename: String
    var durationSeconds: Double; var sizeBytes: Int; var format: String
}
struct ImportProgress: Sendable { var stage: String; var progressPercentage: Double; var message: String }
struct ImportResult: Sendable { var meetingId: String; var title: String; var segmentsCount: Int; var durationSeconds: Double }
enum ImportStatus: String, Sendable { case idle, validating, processing, complete, error }
```

进度/完成/错误事件（原 `import-progress`/`import-complete`/`import-error`）→ §8 `AudioImportService` 的 `AsyncStream<ImportProgress>` + 完成/抛错。用 `isCancelled` 标志防取消后迟到事件改状态。方法（→ §8）：`selectFile()`（原生文件对话框 `.fileImporter`/`NSOpenPanel`，可返回 nil=取消）、`validateFile(path:)`（拖拽用）、`startImport(sourcePath:title:language:model:provider:)`（缺省传 nil）、`cancelImport()`。`startImport` 前记分析 `import_audio_started`（含文件大小/时长/语言/模型）；`import-complete` 记 `import_audio_completed`；`import-error` 记 `trackError`。`isProcessing = status==.processing`，`isBusy = status==.processing || status==.validating`。

#### 22.5.10 权限检查（原 `usePermissionCheck`）→ `PermissionService`（§2.5）

```swift
// 原 usePermissionCheck 内联的 PermissionStatus（对象形态，与 §22.1.3 的枚举不同！）
struct PermissionCheckState: Sendable {
    var hasMicrophone: Bool
    var hasSystemAudio: Bool
    var isChecking: Bool
    var error: String?
}
```

`checkPermissions()`：原 `invoke('get_audio_devices')` 按 `device_type=='Input'` 数量判 `hasMicrophone`、`'Output'` 判 `hasSystemAudio`。**Swift 版直接用系统权限 API**（§2.5）：麦克风 `AVCaptureDevice.authorizationStatus(for: .audio)`；系统音频（屏幕录制）`CGPreflightScreenCaptureAccess()`。也可保留「枚举设备数量」作为辅助（§4 设备发现）。`requestPermissions()`：`await AVCaptureDevice.requestAccess(for: .audio)` + `CGRequestScreenCaptureAccess()`，请求后延时 1s 重查（原行为）。挂载即检查 → SwiftUI `.task`。

#### 22.5.11 平台检测（原 `usePlatform`）→ 删除

原 `usePlatform()`/`useIsLinux()` 跨平台分支。**Swift 版目标唯一 macOS**（§1），平台恒为 macOS，**整体删除**。任何「if linux/windows」分支不复刻（§1.8）。

#### 22.5.12 更新检查 + 通知（原 `useUpdateCheck`）→ Sparkle（§4.6）

原 `checkOnMount`/`showNotification`/`onUpdateAvailable` + 2s 延迟首检 + 24h 节流。**Swift 版用 Sparkle**（§2/§4.6）：`SUEnableAutomaticChecks=true` + `SUScheduledCheckInterval=86400` 实现「启动后台检查 + 24h 节流」；手动检查走菜单项 `updater.checkForUpdates()`。原「挂载后延迟 2000ms 再首检（避免阻塞启动）+ 启动期失败静默」语义 → Sparkle 默认延迟调度 + 静默失败，**无需手写**。更新通知 UI 由 Sparkle `SPUStandardUserDriver` 提供（§21 可自定义 `UpdateNotification` 视图）。

#### 22.5.13 聚合可用转录模型（原 `useTranscriptionModels`）→ `TranscriptionModelsModel`

聚合 Whisper + Parakeet 的可用模型（被导入对话框、重转录对话框复用，§8/§19）。

```swift
struct ModelOption: Sendable, Identifiable {
    var provider: TranscriptionProviderKind   // .whisper | .parakeet
    var name: String
    var displayName: String
    var sizeMb: Int
    var id: String { "\(provider.rawValue):\(name)" }   // selectedModelKey 形如 "{provider}:{name}"
}
enum TranscriptionProviderKind: String, Sendable { case whisper, parakeet }
```

`fetchModels()`：`await whisperEngine.availableModels()` 与 `await parakeetEngine.availableModels()`，各自**只保留 status==.available**，映射为 `ModelOption`（displayName 加前缀 `"🏠 Whisper: "` / `"⚡ Parakeet: "`）。`selectedModelKey` 形如 `"{provider}:{name}"`。默认选择逻辑（照搬）：若用户未手动改过（`userSelected` 标志），优先匹配配置（provider `"localWhisper"` → whisper），否则取第一个可用。状态：`availableModels`、`selectedModelKey`、`loadingModels`，方法 `fetchModels()`/`resetSelection()`。

#### 22.5.14 首页模态状态机（原 `useModalState`）→ `HomeModalsModel`

把首页散落的多个 modal 标志合并（§18）。

```swift
enum ModalType: String, Sendable {
    case modelSettings, deviceSettings, languageSettings, modelSelector, errorAlert, chunkDropWarning
}
```

合并 6 个布尔（`modals`）+ 3 条文案（`messages`：errorAlert / chunkDropWarning / modelSelector）。监听后端事件（→ §6/§9 流）：
- `chunk-drop-warning`（字符串）→ 弹 `chunkDropWarning`（文案=载荷）。
- `transcription-error`（`TranscriptionErrorPayload{error,userMessage,actionable}`）→ `actionable` 则弹 `modelSelector`，否则提示 `userMessage`。
- `model-download-complete`（`{modelName}`）→ 若与当前 localWhisper 配置匹配则提示成功并 **1.5s 后自动关 `modelSelector`**。

方法：`showModal(_:message:)`/`hideModal(_:)`/`hideAllModals()`。

#### 22.5.15 转写自动滚动（原 `useAutoScroll`）→ 视图层

转写列表自动滚动（§18）。**常量 `SCROLL_THRESHOLD = 100`**（距底 ≤100px 视为「在底部」）。逻辑：录音中有新段且用户在底部则自动滚到底；用户手动上滚则暂停自动滚动，回到底部恢复。原用 `@tanstack/react-virtual` 虚拟化（`segments.length >= virtualizationThreshold`，**默认 10**）→ Swift 用 `ScrollViewReader` + `List`/`LazyVStack`（SwiftUI 列表天然虚拟化）。`disableAutoScroll`（会议详情页用）完全禁用。`activeSegmentId` 变化时滚到该段（`scrollViewProxy.scrollTo(id, anchor: .center)`）。区分程序滚动与用户滚动（`isProgrammaticScroll` 标志），滚动事件去抖 100ms。返回 `autoScroll`（可切换）+ `scrollToBottom()`。

#### 22.5.16 会议详情跳转（原 `useNavigation`）→ 导航 action

`navigate(meetingId:meetingTitle:)`：`sidebar.currentMeeting = (id, title)` 后导航到会议详情（id=meetingId）。Swift 用 `NavigationStack` path append 或 `NavigationModel` 的路由方法（§17）。

---

### 22.6 会议详情页编排（原 meeting-details hooks）→ `MeetingDetailModel`

原 `hooks/meeting-details/` 六个钩子被会议详情页/详情组件组合使用，分别负责「数据与保存」「摘要生成」「模型配置」「模板」「复制」「文件夹」。**Swift 版合并进一个 `@MainActor @Observable final class MeetingDetailModel`**（§20），各 hook 的职责变成它的方法分组。保留所有命令语义、魔法常量、分支处理。

#### 22.6.1 数据与保存（原 `useMeetingData`）

状态：`transcripts`（来自会议）、`meetingTitle`、`isEditingTitle`、`isTitleDirty`、`aiSummary`、`isSaving`、`isSummaryDirty`。摘要用 §3.3 的结构化 `[Section]`（原 BlockNote ref `blockNoteSummaryRef` → 数据驱动富文本视图，§20，无 BlockNote）。当摘要数据变化时同步 `aiSummary`。

方法（命令 → §3 Repository / §13 Service）：
- `saveMeetingTitle()`：`await repo.saveMeetingTitle(meetingId:title:)`（原 `api_save_meeting_title { meetingId, title }`），成功后更新侧栏 meetings 与 currentMeeting。
- `saveSummary(_:)`：摘要为 §3.3 结构化形态，`await repo.saveSummary(meetingId:summary:)`（原 `api_save_meeting_summary { meetingId, summary }`）。Swift 版无新/旧格式之分——统一存 §3.3 `SummaryResponse`/聚合 JSON 到 `summary_processes.result`（§3.1/§15）。
- `saveAllChanges()`：脏标题则保存标题；摘要脏则保存富文本视图当前内容（→ 结构化 JSON），否则保存 `aiSummary`；提示结果。
- `updateMeetingTitle(_:)`：AI 摘要返回新标题（`SummaryResponse.MeetingName`，§3.3）时同步标题与侧栏。

#### 22.6.2 摘要 LLM 配置（原 `useModelConfiguration`）

`modelConfig: ModelConfig`（§22.3.4）。**初值 `ModelConfig(provider:.ollama, model:"", whisperModel:"large-v3")`**（注释强调「无硬编码默认，DB 才是真相源」）。加载时 `await settingsRepo.modelConfig()`（原 `api_get_model_config`）；若 provider 非 ollama/customOpenAI 且无 apiKey，补从 Keychain 读（原 `api_get_api_key { provider }`，§14/§2.6）；若 provider==.customOpenAI 补 `await settingsRepo.customOpenAIConfig()` 填充 customOpenAI 字段。监听配置更新事件同步（原 `model-config-updated` 事件 → Swift `@Observable` 共享 Model 或 `NotificationCenter`）。

`saveModelConfig(_:)`：组装 `{provider,model,whisperModel,apiKey,ollamaEndpoint}` 存（原 `api_save_model_config`；key 入 Keychain，schema 列保留兼容），成功后广播更新（原 `emit('model-config-updated')`）并记分析（`model_changed`、`settings_changed("model_config",...)`，§16/§22.4.6）。

#### 22.6.3 摘要生成 + 全局轮询（原 `useSummaryGeneration`）

状态：`summaryStatus`（同 §22.5.2 的 `SummaryStatus`）、`summaryError`。用全局摘要轮询（原 `useSidebar().startSummaryPolling/stopSummaryPolling` → §15/§17 的摘要进程观察，GRDB `ValueObservation` 或 `SummaryService` 的 `AsyncStream`）。

核心私有 `processSummary(transcriptText:customPrompt:isRegeneration:)`（照搬，命令 → §15 `SummaryService`）：

```
1. status = isRegeneration ? .regenerating : .processing；校验非空文本
2. 分析 summary_generation_started（含 transcript 长度、距录音分钟数）；有 customPrompt 则 custom_prompt_used
3. processId = await summaryService.process(text:, provider:modelConfig.provider, modelName:modelConfig.model,
                meetingId:, chunkSize:40000, overlap:1000, customPrompt:, templateId:)
   （注意：此处 chunkSize 默认 40000/overlap 1000；§3.4 的 5000/1000 是更底层默认，Ollama 按模型名另覆盖——以调用方传入为准）
4. 观察该 meeting 的 summary 进程（startSummaryPolling 等价），按结果 status 分支：
     - .cancelled: 从 DB 重载摘要（await repo.summary(meetingId:)）恢复，置 .completed/.idle
     - .error/.failed: 若是 regeneration 尝试恢复旧摘要（result_backup，§3.1 M5）；否则置 .error + 提示；
                       若是「model required」类错误且可打开模型设置则打开模型设置
     - .completed + data: 若 data.MeetingName 非空 → updateMeetingTitle；setAiSummary(结构化 §3.3)；空内容则报错
```

`generateSummary(customPrompt:)`（默认 `""`）：若模型配置加载中则提示等待；`fetchAllTranscripts(meetingId)`（先取 totalCount 再一次性全取，原 `api_get_meeting_transcripts` → §3 Repository）。**provider 守卫（照搬）**：
- `.ollama`：`await ollamaProvider.listModels(endpoint:)`（原 `get_ollama_models`），无模型则提示下载 `gemma3:1b`；错误经 `isOllamaNotInstalledError`（§22.4.1）判断给「下载 Ollama」action（打开 `ollama.com/download`，§4.6 `NSWorkspace`）。
- `.builtinAI`：`await builtInAIService.isModelReady(modelName, refresh:true)`（原 `builtin_ai_is_model_ready`），未就绪则取详细 status（`builtin_ai_get_model_info`）分别提示（downloading/notDownloaded/corrupted/error）并可打开模型设置。

随后把转写拼成**带 `[MM:SS]` 相对时间戳**的全文（`audioStartTime` 缺失时回退墙钟 `timestamp`），调 `processSummary`。`regenerateSummary()` 用 `originalTranscript` 重跑。`stopGeneration()`：`await summaryService.cancel(meetingId:)`（原 `api_cancel_summary`）+ 停轮询 + 置 `.idle` + 提示。

#### 22.6.4 摘要模板列表（原 `useTemplates`）

状态：`availableTemplates: [(id, name, description)]`、`selectedTemplate`。加载 `await templateService.listTemplates()`（原 `api_list_templates`，§13/§15 模板系统）。**`selectedTemplate` 默认 `"standard_meeting"`**。选择时提示 + 分析 `feature_used("template_selected")`。

> 注意（§铁律 9）：模板文件名 `psychatric_session.json` 拼写就是缺一个 i（`psychatric`），代码引用与之一致，不要「修正」。

#### 22.6.5 复制转写/摘要（原 `useCopyOperations`）

也用 `fetchAllTranscripts`（同 §22.6.3 模式）。
- `copyTranscript()`：拼**带 `[MM:SS]`** 的全文（含标题/日期 header），写系统剪贴板（`NSPasteboard.general`），提示 + 分析 `transcript_copied`（含 word_count，§22.4.6）。
- `copySummary()`：优先取富文本视图当前 markdown（原 `blockNoteSummaryRef.current.getMarkdown()` → §20 视图导出 markdown），回退 `aiSummary` 的 markdown 表示，再回退把 §3.3 结构化 `[Section]` 拼成 markdown；拼元数据 header 后写剪贴板，分析 `summary_copied`。

> markdown 导出（§4.6）：从结构化 §3.3 数据手拼 markdown——`heading1`→`# `、`heading2`→`## `、`bullet`→`- `、`text`→段落；section title 作为标题；导出工具 `TranscriptExporter`/`SummaryMarkdownExporter`（§7/§20）。

#### 22.6.6 打开会议文件夹（原 `useMeetingOperations`）

`openMeetingFolder()`：`NSWorkspace.shared.open(meetingFolderURL)`（原 `open_meeting_folder { meetingId }` → §4.6 `NSWorkspace`），失败提示。

---

### 22.7 装配清单（复刻对照表）

本章是「逻辑层」的收口，给复刻者一份装配检查清单。原 §23.7 的「Context 依赖 / 组件依赖 / Tauri 命令契约 / 跨语言双份常量 / 存储约定 / 后端 API」六类，在 Swift 下重整如下：

- **状态模型依赖（原 Context）**：本章逻辑依赖 §17 定义的 `RecordingStateModel`（含状态枚举 `idle/starting/recording/stopping/processingTranscripts/saving/completed/error`，对齐原 `RecordingStatus`）、`TranscriptModel`、`ConfigModel`（`selectedDevices`、`providerApiKeys` 经 Keychain）、`SidebarModel`（`startSummaryPolling/stopSummaryPolling` 等价的摘要进程观察、`refetchMeetings`、`currentMeeting`）。复刻时先有这些 Model（§17/§20）。
- **视图组件依赖**：`MeetingDetailModel` 的富文本保存/导出依赖 §20 的数据驱动富文本视图（替代 BlockNote `BlockNoteSummaryViewRef`）；模型选择依赖 §19 的转录设置/模型选择视图（替代 `TranscriptModelProps`/`ModelConfig` 组件）；进度展示依赖 §19 的块进度组件。
- **服务调用契约**：本章列出的所有「原 invoke 命令」在 Swift 下是对应 actor/Repository/Service 的 `async func`（§1.6 权威映射）。**snake_case vs camelCase 参数键问题消失**（强类型方法，无字典键）。
- **常量单一事实源**：原「跨语言双份常量」（`audioFormats.ts ↔ constants.rs`、`modelDefaults.ts ↔ config.rs`）→ **Swift 单一事实源**（§22.2），无双份同步问题。
- **存储约定（键名照搬）**：原 IndexedDB `MeetilyRecoveryDB` → §22.3.6 的 GRDB 恢复表 / checkpoint（§7）；原 Tauri Store `analytics.json`（用户 ID/计数键）→ §22.4.6 的 `UserDefaults`/Application Support JSON（键名 `user_id`/`is_first_launch`/`total_meetings`/`daily_meeting_counts`/`features_used`/`copy_counts` 等照搬）；原 `preferences.json` 的 `show_recording_notification` → `@AppStorage`（§22.4.5）；原 `localStorage` 的 `betaFeatures`（§22.1.2）/`transcription_progress`（§22.5.7）→ `UserDefaults`（键名照搬）；原 `sessionStorage` 的 `autoStartRecording`/`last_recording_folder_path`/`last_recording_meeting_name`/`indexeddb_current_meeting_id` → Model 瞬时属性或 `@AppStorage`（语义照搬，§22.5.1/§22.5.2）。
- **后端 API**：原 services 经 `api_*` Tauri 命令中转到 FastAPI（:5167）→ **Swift 无后端、无 HTTP 中转**（§1.8），所有 `api_*` 直接落到 §3 Repository / §15 SummaryService。`test_backend_connection`/`debug_backend_connection`/`backend_connection` 埋点**全删**。
