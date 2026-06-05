## 9. 转录引擎统一抽象 + Whisper（WhisperKit）

本章覆盖两件事：① **统一的转录引擎抽象层**（原 Rust `transcription/` 模块，对应所有本地/云端引擎共用的 trait、结果类型、初始化/校验/路由）；② **Whisper 引擎的具体实现**（原 Rust `whisper_engine/` 模块）。Swift 版用 **WhisperKit**（CoreML/ANE 推理，包 `argmaxinc/argmax-oss-swift`，产品名仍叫 WhisperKit，奠基 §4.1）替代原 whisper.cpp + `whisper-rs` 绑定。

原模块靠 Tauri 命令（前端 `invoke` 调 Rust）暴露能力；Swift 版**没有命令字符串**，每个命令变成 `WhisperEngine` actor（或 `TranscriptionService`）上的 `async` 方法（映射见奠基 §1.6）。引擎实例不是 `Sendable`，用 `actor` 包裹串行化访问（一次只转录一段），对应原 `Arc<RwLock<...>>` 的「多读单写」语义（奠基 §2.1）。

**相对原章节被删除/合并的部分（只在此一句带过，不再展开）**：
- 跨平台 GPU feature 矩阵（`metal`/`cuda`/`vulkan`/`openblas`/`hipblas`/`openmp` 的 Cargo feature、Windows/Linux 分支、`detect_gpu_acceleration()` 编译期布尔）→ 全删。目标平台唯一 Apple Silicon，CoreML 自动走 ANE/GPU/CPU 最优单元（WhisperKit `ModelComputeOptions` 默认即最优）。
- whisper.cpp / GGML / GGUF C 绑定、`whisper-rs`、`raw-api`、`full_get_segment_text_lossy` 等 C 接口 → 全删，改用 WhisperKit Swift API。
- GGML 文件头魔数校验（`b"ggml"`/`b"GGUF"`/…）、`ggml-{name}.bin` 文件命名、Hugging Face `ggerganov/whisper.cpp` resolve URL 表 → 删。WhisperKit 自管模型仓库与文件结构，模型「就绪」改为「目录存在且 WhisperKit 可加载」（见 §9.5）。
- `reqwest` 流式下载循环 + `futures_util::StreamExt` → 删，改用 WhisperKit 内置下载（`WhisperKit.download(variant:progressCallback:)`，`progressCallback:(Progress)->Void`）。
- `_stderr_suppressor.rs`（重定向 stderr 屏蔽 C 层日志）、`GGML_METAL_LOG_LEVEL`/`WHISPER_LOG_LEVEL` 环境变量 → 删（无 C 层日志可屏蔽，统一用 `os.Logger`，奠基 §2.4）。
- `sysinfo` crate 的 `system_monitor.rs` → 用 `ProcessInfo`/`sysctl` 重写（见 §9.8）。
- `clean_repetitive_text` 重复文本清洗链 → **保留**（WhisperKit 同样会在静音/噪声上产生幻觉重复，后处理仍需要，见 §9.6.3）。
- 原自研「并行批量转录子系统」（`ParallelProcessor`/`SystemMonitor` 算 worker → 各 worker 独立 `WhisperEngine::new()`）→ 由 WhisperKit 内置 `chunkingStrategy: .vad` + `concurrentWorkerCount` 替代，但**保留对外的并行处理状态/进度/暂停恢复/资源约束语义**（见 §9.7）。

---

### 9.0 目录结构与模块装配

原 `whisper_engine/`（6 个 Rust 文件）+ `transcription/`（provider/engine/worker）坍缩为 Swift 文件夹：

```text
Transcription/
├── TranscriptionEngine.swift     # 统一协议 protocol TranscriptionEngine + TranscriptSegment + TranscriptionTask + TranscriptionError（§9.1）
├── TranscriptionService.swift    # 按 transcript_settings.provider 分发/初始化/校验/实时 worker（§9.2/§9.3）
└── Whisper/
    ├── WhisperEngine.swift        # actor：模型发现/下载/加载/卸载/转录（§9.4–§9.6）
    ├── WhisperModelCatalog.swift  # 可用模型清单常量（§9.5.1）
    ├── WhisperBatchTranscriber.swift  # 并行批量转录（.vad + concurrentWorkerCount，保留进度/暂停语义，§9.7）
    └── WhisperResourceMonitor.swift   # 系统资源监控（ProcessInfo/sysctl，§9.8）
```

**装配方式**（对应原 lib.rs 三步，Swift 版无 `.manage`/`generate_handler!`）：
1. **单例持有**：`WhisperEngine` 不是全局静态，而是由根 `AppModel`（或 `TranscriptionService`）持有的一个 `actor` 实例（替代原进程级 `static WHISPER_ENGINE: Mutex<Option<Arc<WhisperEngine>>>`）。批量子系统状态由 `WhisperBatchTranscriber` 自身持有（替代 `.manage(ParallelProcessorState::new())`）。
2. **初始化**：App 启动后台任务里确定模型目录（`Application Support/<bundleID>/whisper-models/`，对应原 `set_models_directory`）并构造 `WhisperEngine`（对应原 `whisper_init()`）。**首启 / OS 升级后须 `prewarm`**（奠基铁律 #5，见 §9.4.4）。
3. **能力暴露**：原 `#[tauri::command]` 全部变成 `WhisperEngine` 的 `async func`（奠基 §1.6），UI 侧 `await` 调用，无命令注册表。

---

### 9.1 统一转录引擎抽象（TranscriptionEngine 协议）

这是原 `transcription/provider.rs`（trait `TranscriptionProvider`）+ `transcription/engine.rs`（枚举 `TranscriptionEngine`）的合并重写。所有本地（whisper/parakeet/qwen3-asr/canary）与云端流式（elevenlabs/assemblyai/deepgram）引擎实现**同一协议**，统一输出 `TranscriptSegment`（对齐奠基 §3.2 的 `transcripts` 表与 transcript 段定义）。

#### 9.1.1 统一结果类型 TranscriptSegment

`TranscriptSegment` 是所有引擎对外的统一段输出（值类型，`Sendable`），字段直接映射 `transcripts` 表与回放同步需求：

```swift
struct TranscriptSegment: Sendable {
    var text: String              // 转录文本
    var audioStartTime: Double    // 距录音起点秒（回放同步；WhisperKit TranscriptionSegment.start 映射）
    var audioEndTime: Double      // 距录音起点秒（WhisperKit .end 映射）
    var duration: Double          // 段时长秒（= end - start；WhisperKit .duration 映射）
    var speaker: String?          // "mic" | "system"（来源标记，奠基 §3.2）；基线单说话人时由上游填
    var confidence: Float?        // 置信度（None 表示该引擎不给置信度，如 Parakeet；见 §9.6.4）
}
```

> 原 Rust 侧有两个并行的结果类型：`transcription/provider.rs` 的 `TranscriptResult{ text, confidence:Option<f32>, is_partial }` 与 worker 发给前端的 `TranscriptUpdate{ text, timestamp, source, sequence_id, chunk_start_time, is_partial, confidence, audio_start_time, audio_end_time, duration }`。Swift 版**收口为单一 `TranscriptSegment`**：`is_partial`/`sequence_id`/`source="Audio"`/墙钟 `timestamp` 等遗留/调度字段移到实时 worker 的内部状态（§9.3），不进统一段类型。

#### 9.1.2 任务与错误类型

```swift
enum TranscriptionTask: Sendable {
    case transcribe   // 原语转写
    case translate    // 翻译成英文（whisper translate）
}

enum TranscriptionError: Error, Sendable {
    case modelNotLoaded
    case audioTooShort(samples: Int, minimum: Int)   // 原 AudioTooShort{samples, minimum}
    case engineFailed(String)                        // 原 EngineFailed(String)
    case unsupportedLanguage(String)                 // 原 UnsupportedLanguage(String)
}
```

对应原 `transcription/provider.rs` 的 `enum TranscriptionError { ModelNotLoaded, AudioTooShort{samples,minimum}, EngineFailed(String), UnsupportedLanguage(String) }`（实现 `Display + Error`）。

#### 9.1.3 统一协议（签名形态）

```swift
protocol TranscriptionEngine: Sendable {
    var id: String { get }            // "whisper" | "parakeet" | "qwen3-asr" | "canary" | "elevenlabs" | ...
    var isLocal: Bool { get }         // 本地引擎 true；云端流式 false

    func loadModel(_ name: String) async throws

    // 批量/单段转录（本地引擎主入口）：audio 须为 16kHz 单声道 Float32 PCM
    func transcribe(_ samples: [Float],
                    language: String?,
                    task: TranscriptionTask) async throws -> [TranscriptSegment]

    // 流式（云端流式引擎主入口；本地引擎可用 AudioStreamTranscriber 实现，或返回单段流）
    func stream(_ samples: AsyncStream<[Float]>,
                language: String?,
                task: TranscriptionTask) -> AsyncThrowingStream<TranscriptSegment, Error>

    func isModelLoaded() async -> Bool
    func currentModel() async -> String?
}
```

对应原 `TranscriptionProvider` trait 的 `transcribe`/`is_model_loaded`/`get_current_model`/`provider_name`（`provider_name` → `id`）。**差异点（须保留语义）**：
- 原 trait 的 `transcribe` 返回单个 `TranscriptResult`（整段一个 text）；Swift 版返回 `[TranscriptSegment]`——因为 WhisperKit 天然按 `TranscriptionSegment` 分段返回（§9.6.1），更细粒度。实时单 chunk 场景通常只取一段或合并文本。
- 原 `audio: Vec<f32>` 注释「须为 16kHz 单声道 f32」→ Swift `[Float]` 同约定，**不在引擎内做重采样**（重采样由上游音频管线 §6 / 实时 worker §9.3 负责，与原 worker 一致）。
- 原 `language: Option<String>` 三态约定（`auto` / `auto-translate` / 具体码）→ Swift 拆成 `(language: String?, task)` 两参数，映射规则见 §9.6.2。

#### 9.1.4 引擎路由（原 enum TranscriptionEngine 的去枚举化）

原 Rust 用枚举 `TranscriptionEngine { Whisper(Arc<...>), Parakeet(Arc<...>), Provider(Arc<dyn ...>) }` 做静态分派 + 向后兼容直连分支。Swift 版**不要枚举**，直接用协议存在容器：`TranscriptionService` 持有 `var engine: (any TranscriptionEngine)?`，按 `transcript_settings.provider` 选择具体 actor 实例。`provider_name()` 的三个返回（`"Whisper (direct)"`/`"Parakeet (direct)"`/具体名）统一为各引擎的 `id`。

---

### 9.2 TranscriptionService：分发、初始化与校验

对应原 `transcription/engine.rs` 的 `validate_transcription_model_ready` / `get_or_init_transcription_engine` / `get_or_init_whisper`，以及奠基 §1.6 的 `TranscriptionService` 定位。它是 UI 与各引擎之间的协调者。

provider 路由的唯一事实来源是 `transcript_settings`（奠基 §3.1 该表；通过 `SettingsRepository.transcriptConfig()` 读，返回 `TranscriptConfig{ provider, model, apiKey }`，`apiKey` 实际从 Keychain 取）。三处都用同一套**「无配置/出错时默认 parakeet（模型 `DEFAULT_PARAKEET_MODEL`，见 §10）」**的回退（须保留）。

```swift
@MainActor @Observable
final class TranscriptionService {
    private(set) var engine: (any TranscriptionEngine)?

    // 校验当前 provider 的模型已就绪（对应 validate_transcription_model_ready）
    func validateModelReady() async throws

    // 取得（必要时初始化）当前 provider 的引擎（对应 get_or_init_transcription_engine）
    func resolveEngine() async throws -> any TranscriptionEngine
}
```

**`validateModelReady()` 行为（照搬原 provider 分支）**：读 `transcript_settings.provider`——
- `"localWhisper"` → 先确保 `WhisperEngine` 已构造（对应 `whisper_init()`），再走 §9.5.4 的「按用户配置校验/加载模型」逻辑（对应 `whisper_validate_model_ready_with_config`）。
- `"parakeet"` → 走 §10 的 Parakeet 校验。
- 其它 provider → 抛错，文案照搬：`"Provider '…' is not supported for local transcription. Please select 'localWhisper' or 'parakeet'."`。
- 云端流式 provider（elevenlabs/assemblyai/deepgram）→ 不走本地校验，由 §12 各自处理（此处放行或抛对应的本地不适用错误，按 §12 约定）。

**`resolveEngine()` 行为（照搬原 get_or_init 分支）**：
- `"parakeet"` → 取 `ParakeetEngine`，已加载模型则返回，否则抛错（理应在 `validateModelReady` 后已加载）。
- `"localWhisper"` 或其它本地默认（`| _`）→ 走 §9.5.4 的 whisper 取得/加载逻辑，返回 `WhisperEngine`。

> 原 `get_or_init_whisper` 的三步复杂逻辑（已加载且配置匹配则复用 / 配置不匹配则 `unload` 重载 / 未初始化则按 API 配置定模型，无配置回退 `"small"`）在 Swift 版收敛进 `WhisperEngine` 自身（§9.5.4），`TranscriptionService` 只做 provider 选择。

---

### 9.3 实时转录消费端（worker → Task + AsyncStream）

对应原 `transcription/worker.rs`：**实时录音**路径的转录消费端，接音频管线（§6）经 VAD 过滤后的语音 chunk 流，逐段转录并推给 UI（原 `transcript-update` 事件 → Swift `AsyncStream<TranscriptSegment>` 或 `@Observable` 追加）。import/retranscription（§8）不走它，各自直接拿引擎逐段调用。

**保留的核心语义**（原 worker 算法「零块丢失」与置信度阈值）：

```swift
// 由 RecordingManager（§7）在新会话启动；消费 VAD 后的语音 chunk，吐 TranscriptSegment
func startTranscriptionTask(
    chunks: AsyncStream<AudioChunk>,                 // 来自管线，已 VAD 过滤
    engine: any TranscriptionEngine
) -> AsyncStream<TranscriptSegment>
```

`AudioChunk`（来自录音状态，§7）字段对齐原 `worker.rs` 的 `AudioChunk{ data:[Float], sampleRate, timestamp（距录音起点秒）, chunkId, deviceType }`。

算法（保留原 worker 的不变量，去掉 Tauri/mpsc 的实现细节）：

```text
1. NUM_WORKERS = 1                       // 串行处理，保证转录按时间顺序发出（原注释照搬）
2. 每会话首次检测到达阈值的语音才发一次 "speech-detected" 语义信号
   （原 SPEECH_DETECTED_EMITTED: AtomicBool；Swift 用 actor 内 Bool 或 @Observable 标志）
   sequenceId 用单调递增计数（原 SEQUENCE_COUNTER: AtomicU64）
3. for await chunk in chunks {
     a. 重采样到 16kHz（若已 16k 则不动）——原 worker 显式重采样；Swift 用 §6 的 AVAudioConverter 工具
        空样本 → AudioTooShort(samples:0, minimum:1600)（魔法常量 1600 = 0.1s@16k）
     b. 若模型已卸 → 仍计 completed 并跳过（保块计数一致，原行为照搬）
     c. segs = try engine.transcribe(samples, language:lang, task:task)
        合并/取文本，按阈值过滤：
          置信度阈值：whisper/其它本地 provider = 0.3；parakeet = 0.0（无置信度全收）
          text 非空且达阈值 → 首次发 "speech-detected"；
          audioStartTime = chunk.timestamp；audioEndTime = start + chunkDuration；
          yield TranscriptSegment（speaker 由上游 deviceType 决定 "mic"/"system"）
        错误分类（照搬）：
          AudioTooShort / modelNotLoaded → 计 completed 后 continue（静默，不报错）
          其它 → 记一条 warning 日志（原 "transcription-warning"），继续
     d. completed++；每 5 个发一次进度信号（原 "transcription-progress"）
   }
4. 输入结束（流关闭）：发 "queue-complete" 语义信号
5. 校验「零块丢失」：queued == completed → 正常；否则最多重试 MAX_VERIFICATION_ATTEMPTS = 10 次
   （每次睡 100ms），仍不等则记 "transcript-chunk-loss-detected" 告警（原算法照搬）
```

> 与原版差异：原 worker 用 `unbounded mpsc` + `Arc<Mutex<Receiver>>` 多 worker 抢占 + 一堆原子计数器，是为补偿 Tauri/线程模型；Swift `actor` + `AsyncStream` + 单 worker 天然有序，计数器与「零块丢失」校验仍保留作为防御性自检（实测可去掉重试循环，但语义保留以对齐原契约）。云端流式 provider 不走这个 worker，直接用引擎自身的 `stream(...)`（§12）。

---

### 9.4 WhisperEngine：actor 与生命周期

对应原 `whisper_engine.rs` 的 `WhisperEngine` 结构体。Swift 用 `actor` 串行化访问，内部持有一个 WhisperKit 管线实例。

#### 9.4.1 actor 定义与内部状态

```swift
actor WhisperEngine: TranscriptionEngine {
    nonisolated let id = "whisper"
    nonisolated let isLocal = true

    private let modelsDir: URL                    // 模型目录（downloadBase）
    private var pipe: WhisperKit?                 // 当前已加载的 WhisperKit 管线（None=未加载）
    private var loadedModelName: String?          // 当前已加载模型名（对应 current_model）
    private var modelStatusCache: [String: ModelStatus] = [:]  // 模型名 -> 状态缓存（对应 available_models）
    private var activeDownloads: Set<String> = [] // 正在下载的模型名（防并发重复下载）
    private var cancelDownloadFlag: String?       // 正在被取消的模型名

    // 智能日志状态（对应 last_transcription_was_short / short_audio_warning_logged / transcription_count）
    private var lastTranscriptionWasShort = false
    private var shortAudioWarningLogged = false
    private var transcriptionCount: UInt64 = 0
}
```

**字段映射说明**：原 `Arc<RwLock<...>>` 包裹的每个字段（`current_context`/`current_model`/`available_models`/`active_downloads`/`cancel_download_flag` + 三个日志字段）在 `actor` 内变成普通可变属性，actor 隔离自动提供「多读单写」串行保证，无需手动锁。原 `WhisperContext`（whisper.cpp 上下文）→ WhisperKit 的 `pipe: WhisperKit?`（CoreML 模型在内存/ANE 里）。

#### 9.4.2 ModelStatus（保留枚举语义）

`ModelStatus` 描述某模型在本地磁盘上的状态，序列化给 UI 渲染模型列表（对应原同名枚举，去掉 GGML 头校验语义，改为 WhisperKit 可加载性）：

```swift
enum ModelStatus: Sendable, Equatable {
    case available                              // 模型目录存在、文件完整、WhisperKit 可加载
    case missing                                // 目录不存在
    case downloading(progress: Int)             // 正在下载，progress 0...100
    case error(String)                          // 一般性错误
    case corrupted(fileSize: UInt64, expectedMinSize: UInt64)  // 目录存在但不完整/无法加载
}
```

#### 9.4.3 ModelInfo（发给 UI 的模型元信息）

```swift
struct ModelInfo: Sendable, Identifiable {
    var id: String { name }
    var name: String          // 模型名（WhisperKit variant，如 "small" / "large-v3-v20240930_626MB"）
    var path: URL             // 模型目录绝对路径（modelsDir/<variant>）
    var sizeMB: UInt32        // 期望大小（MB），来自 §9.5.1 catalog
    var accuracy: String      // "Decent" / "Good" / "High"
    var speed: String         // "Very Fast" / "Fast" / "Medium" / "Slow"
    var status: ModelStatus
    var description: String   // 一句话说明
}
```

对应原 `ModelInfo`，唯一差异：`path` 从「文件 `ggml-{name}.bin`」改为「WhisperKit 模型目录」（WhisperKit 每个 variant 是一个含多个 CoreML 包的目录，不是单文件）。

#### 9.4.4 构造、模型目录与 prewarm（铁律 #5）

```swift
init(modelsDir: URL? = nil)                       // 委托给 new_with_models_dir(None) 等价
```

行为（对应原 `new_with_models_dir`，删掉 GGML 环境变量与 GPU 探测日志）：
1. 确定 `modelsDir`：调用方传入则用；否则默认 `Application Support/<bundleID>/whisper-models/`（对应原生产路径 `set_models_directory`，奠基 §1.6 的 `Application Support`）。这是 WhisperKit `WhisperKitConfig.downloadBase`。
   - 删除原 debug 构建的多目录探测回退（`current_dir/models` → `../models` → `whisper-server-package/models` …）——Swift 版统一用 Application Support，无开发/生产分叉。
2. 目录不存在则 `FileManager.createDirectory`。
3. 全空初始化各状态字段。
4. **`prewarm` 铁律**：构造完成后（或首次 `loadModel` 时），用 `prewarm: true` 触发 CoreML specialization，避免首次转录卡顿（奠基铁律 #5）。判定「首启 / OS 升级」：把 OS build 版本（`ProcessInfo.processInfo.operatingSystemVersionString` 或 `kern.osversion`）存入 `UserDefaults`，与上次记录不同则强制重新 prewarm。

> 原 `detect_gpu_acceleration()`（编译期返回布尔、仅用于启动日志）→ 删。CoreML 计算单元由 WhisperKit `ModelComputeOptions` 默认决定（encoder/decoder→ANE、mel→GPU），无需 app 干预（奠基 §4.1）。

---

### 9.5 模型发现、清单、下载、删除

#### 9.5.1 可用模型清单 WhisperModelCatalog（保留「清单」概念）

原 `WHISPER_MODEL_CATALOG`（`config.rs`，6 元组 `(name, filename, size_mb, accuracy, speed, description)`，12 个模型）是「模型名→大小→URL→元信息」的单一事实源。

**Swift 版的关键变化**：WhisperKit **自管模型仓库与下载 URL**——模型名即编码大小（如 `large-v3-v20240930_626MB`），通过 `WhisperKit.fetchAvailableModels(from:matching:)` 在线获取可用 variant 列表，`WhisperKit.download(variant:)` 自动解析 URL，**无需维护 `ggml-{name}.bin` 文件名与 Hugging Face resolve URL 表**（奠基 §4.1）。

因此 `WhisperModelCatalog` 保留为一份**本地展示元信息表**（名→大小→accuracy/speed/description），用于 UI 渲染卡片与「期望大小」损坏判定；下载 URL 一栏删除（由 WhisperKit 解析）。结构形态（须保留这份清单的展示语义）：

```swift
struct CatalogEntry: Sendable {
    let variant: String       // WhisperKit variant 名（即下载用的 model id）
    let displayName: String   // UI 显示名（如 "small" / "large-v3-turbo"）
    let sizeMB: UInt32        // 期望大小（MB），用于损坏判定与 UI
    let accuracy: String      // "Decent" / "Good" / "High"
    let speed: String         // "Very Fast" / "Fast" / "Medium" / "Slow"
    let description: String
}

// 展示用清单（accuracy/speed/description 文案照搬原 catalog；variant 名以 WhisperKit
// fetchAvailableModels 实测为准，下表 displayName/sizeMB/文案保留原语义）。
// 原 catalog 的 12 个模型语义保留：6 个全精度 + 3 个 Q5_1 量化 + 3 个 Q5_0 量化。
let whisperModelCatalog: [CatalogEntry] = [
    .init(variant: "tiny",                displayName: "tiny",                sizeMB: 74,   accuracy: "Decent", speed: "Very Fast", description: "Fastest processing, good for real-time use"),
    .init(variant: "base",                displayName: "base",                sizeMB: 142,  accuracy: "Good",   speed: "Fast",      description: "Good balance of speed and accuracy"),
    .init(variant: "small",               displayName: "small",               sizeMB: 466,  accuracy: "Good",   speed: "Medium",    description: "Better accuracy, moderate speed"),
    .init(variant: "medium",              displayName: "medium",              sizeMB: 1463, accuracy: "High",   speed: "Slow",      description: "High accuracy for professional use"),
    .init(variant: "large-v3-turbo",      displayName: "large-v3-turbo",      sizeMB: 1549, accuracy: "High",   speed: "Medium",    description: "Best accuracy with improved speed"),
    .init(variant: "large-v3",            displayName: "large-v3",            sizeMB: 2951, accuracy: "High",   speed: "Slow",      description: "Most Accurate, latest large model"),
    .init(variant: "tiny-q5_1",           displayName: "tiny-q5_1",           sizeMB: 31,   accuracy: "Decent", speed: "Very Fast", description: "Quantized tiny model, ~50% faster processing"),
    .init(variant: "base-q5_1",           displayName: "base-q5_1",           sizeMB: 57,   accuracy: "Good",   speed: "Fast",      description: "Quantized base model, good speed/accuracy balance"),
    .init(variant: "small-q5_1",          displayName: "small-q5_1",          sizeMB: 181,  accuracy: "Good",   speed: "Fast",      description: "Quantized small model, faster than f16 version"),
    .init(variant: "medium-q5_0",         displayName: "medium-q5_0",         sizeMB: 514,  accuracy: "High",   speed: "Medium",    description: "Quantized medium model, professional quality"),
    .init(variant: "large-v3-turbo-q5_0", displayName: "large-v3-turbo-q5_0", sizeMB: 547,  accuracy: "High",   speed: "Medium",    description: "Quantized large model, best balance"),
    .init(variant: "large-v3-q5_0",       displayName: "large-v3-q5_0",       sizeMB: 1031, accuracy: "High",   speed: "Slow",      description: "Quantized large model, high accuracy"),
]
```

> **待人工确认**：WhisperKit 的实际 variant 命名（带 `_NNNMB` 量化后缀、`openai_whisper-*` 前缀等）与上表 `displayName` 的对应需在 Xcode 实测 `WhisperKit.fetchAvailableModels()` 后定稿。展示文案（accuracy/speed/description/sizeMB）保留原 catalog 不变。原文档提到的 `tiny.en`/`base.en`/旧版模型 catalog 本就不含，Swift 版同样以本清单为准。

#### 9.5.2 模型发现 discoverModels

```swift
func discoverModels() async throws -> [ModelInfo]
```

对应原 `discover_models`。遍历 `whisperModelCatalog`，对每个 variant 计算状态（去掉 GGML 头校验，改 WhisperKit 目录可加载判定）：

1. 模型目录 `modelsDir/<variant>` 不存在 → `.missing`。
2. 存在 → 校验完整性：
   - 计算目录总字节 `bytes`，`fileSizeMB = bytes / (1024*1024)`，期望最小值 `expectedMinSizeMB = UInt64(Double(sizeMB) * 0.9)`（**魔法常量 0.9**：允许实际为期望的 90%，用于损坏判定）。
   - 若 `fileSizeMB >= expectedMinSizeMB && fileSizeMB > 1`（**魔法常量 > 1 MB**：最小有效大小）→ 进一步用「WhisperKit 是否能识别该目录为完整 variant」判定（替代 GGML 头校验）：完整 → `.available`；不完整 → `.corrupted(fileSize: bytes, expectedMinSize: expectedMinSizeMB*1024*1024)`。
   - 若 `0 < fileSizeMB < expectedMinSizeMB`：先看缓存里该模型是否标记 `.downloading(progress)`——是则保留 `.downloading`（正在下载的半成品不算损坏）；否则 `.corrupted`。
   - `fileSizeMB == 0` 或读取元数据失败 → `.missing`。
3. 构造 `ModelInfo` 入数组。
4. 结束后用结果**整体替换**内部缓存 `modelStatusCache`（先清空再逐个写入）。

魔法常量照搬：`0.9`（损坏判定阈值比例）、`> 1` MB（最小有效大小）。

#### 9.5.3 状态查询与「有无可用模型」

```swift
func currentModel() async -> String?              // 对应 get_current_model / whisper_get_current_model
func isModelLoaded() async -> Bool                // 对应 is_model_loaded / whisper_is_model_loaded
func modelsDirectory() async -> URL               // 对应 get_models_directory / whisper_get_models_directory
func hasAvailableModels() async -> Bool           // 对应 whisper_has_available_models
```

- `hasAvailableModels()`：发现模型后判断是否至少一个 `.available`（对应原 `whisper_has_available_models`）。
- 原 `whisper_get_available_models` 的「引擎未初始化时回退 `discover_models_standalone()`」语义（只按目录存在 + ≥1MB 判 available，不做头校验，供「Parakeet 实时、Whisper 未初始化」场景列出已下载 whisper 模型）→ Swift 版因 `WhisperEngine` 由 `TranscriptionService` 按需构造，回退退化为「直接扫描 `modelsDir` 子目录」的轻量函数，保留同语义。

#### 9.5.4 模型加载 loadModel（「已加载跳过」+「切换前卸载」+「按配置选择」）

```swift
func loadModel(_ name: String) async throws       // 对应 load_model / whisper_load_model
```

行为分支由该模型在缓存中的 `status` 决定（文案照搬原 `load_model`）：
- `.available` → 执行真正加载（见下）。
- `.missing` → 抛错 `"Model {name} is not downloaded"`。
- `.downloading` → 抛错 `"currently downloading"`。
- `.error(e)` → 抛错 `"has error: {e}"`。
- `.corrupted` → 抛错 `"corrupted and cannot be loaded"`。

`.available` 分支加载流程（对应原 FIX 5 的「不同时驻留两份模型」修复，须保留）：
1. **已加载跳过**：若 `loadedModelName == name`，记日志「already loaded, skipping reload」并直接返回（模型缓存语义：同一模型只加载一次）。
2. **切换前卸载**：若当前加载的是**另一个**模型，先 `unloadModel()` 释放旧管线，再加载新模型（避免内存/ANE 翻倍）。
3. 读 `HardwareProfile`（§4）决定 `concurrentWorkerCount`（见 §9.7.3）等参数。原 Rust 在此读 `get_whisper_config()` 拿 `use_gpu/beam_size/max_threads/flash_attn`——**这些参数 WhisperKit 内部自管**（CoreML 自动选计算单元、beam search 由 `DecodingOptions` 控制、无 flash attention 编译开关），故此步退化为「读硬件画像设置并发度」。
4. 构造并加载 WhisperKit 管线（**prewarm 铁律，奠基 #5**）：

   ```swift
   let config = WhisperKitConfig(
       model: name,                 // variant 名
       downloadBase: modelsDir,     // Application Support/whisper-models
       prewarm: true,               // 首启/OS 升级后必须；常驻可由 §9.4.4 判定
       load: true                   // 立即加载到内存/ANE
   )
   self.pipe = try await WhisperKit(config)
   ```

   加载失败映射为错误 `"Failed to load model {name}: {underlying}"`（对应原 `anyhow!`）。
5. 写入 `pipe` 与 `loadedModelName`。

**按用户配置选择模型**（对应原 `whisper_validate_model_ready_with_config` / `get_or_init_whisper` 的「智能选择」，由 `TranscriptionService.validateModelReady`/`resolveEngine` 触发）：
1. 读 `transcript_settings`：若 `provider == "localWhisper"` 且 `model` 非空 → 期望加载该模型。
2. 当前已加载 == 期望 → 复用；不等 → `unloadModel()` 后加载期望模型。
3. 期望模型不可用（非 `.available`）→ 回退到第一个 `.available` 模型。
4. 读配置失败 / 非本地 provider / 无明确配置 → 自动选第一个 `.available` 模型；都没有则抛错 `"No Whisper models are available..."`（对应原 `whisper_validate_model_ready`）。原 `get_or_init_whisper` 的「无配置回退 `"small"`」缺省保留为可选兜底。

> 原 `whisper_load_model` 在加载前后通过 `app_handle.emit(...)` 发 `model-loading-started` / `model-loading-completed` / `model-loading-failed`（payload `{ modelName, error? }`）供进度 UI。Swift 版用 `@Observable` 属性（如 `loadingModel: String?` + `loadError: String?`）或 `AsyncStream<ModelLoadEvent>` 暴露这三态（奠基 §2.1 事件映射），UI 按之渲染加载态。

#### 9.5.5 卸载 unloadModel

```swift
func unloadModel() async -> Bool                  // 返回是否确实卸载了管线（对应 unload_model）
```

对应原 `unload_model`：把 `pipe` 置 `nil`（原 `take()` `WhisperContext`），若原本有值则记日志「Whisper model unloaded」并返回 `true`，同时清空 `loadedModelName`。`pipe = nil` 后旧 `WhisperKit` 引用计数归零即释放 CoreML 资源（ANE/内存），这是「卸载」的实质（对应原 `Drop`）。

#### 9.5.6 下载 downloadModel 与取消 cancelDownload

```swift
func downloadModel(_ name: String,
                   progress: @escaping @Sendable (Double) -> Void) async throws   // 对应 download_model / whisper_download_model
func cancelDownload(_ name: String) async throws                                   // 对应 cancel_download / whisper_cancel_download
```

**`downloadModel` 流程**（对应原 `download_model`，删 reqwest 流式循环 + HF URL 表，改 WhisperKit 内置下载）：
1. **防并发**：若 `activeDownloads` 已含 `name` → 抛错 `"Download already in progress"`；否则加入集合。
2. 清空 `cancelDownloadFlag`。
3. 把缓存状态置 `.downloading(progress: 0)`，立即回调 `progress(0.0)`（对应原「立即回调 callback(0) 报 0%」）。
4. 调 WhisperKit 下载（URL 由 WhisperKit 解析，无需 `match model_name` 映射）：

   ```swift
   _ = try await WhisperKit.download(
       variant: name,
       downloadBase: modelsDir,
       progressCallback: { p in
           // p 是 Foundation.Progress；读 p.fractionCompleted（0.0...1.0）
           let pct = Int(p.fractionCompleted * 100)
           // 取消检查（对应原下载循环里每 chunk 检查 cancel_download_flag）：
           // 若 cancelDownloadFlag == name → 取消该 Progress 对应的 task（见下）
           Task { await self.updateDownloadProgress(name, pct) ; progress(p.fractionCompleted) }
       }
   )
   ```

5. **进度节流**（保留原语义，原是「每涨 1% 或每 2 秒或到 100%」）：在 `updateDownloadProgress` 内按 `pct >= lastReported + 1` 或 `pct == 100` 或距上次 ≥ 2 秒才更新缓存 `.downloading(progress:)` 并回调外部 `progress`。
6. **取消**：原靠下载循环逐 chunk 检查 flag；WhisperKit 下载用 `URLSession` + `Progress`，取消改为持有该下载的 `Task`，`cancelDownload` 时 `task.cancel()`（`Progress.cancel()` 亦可），下载抛 `CancellationError`。捕获后从 `activeDownloads` 移除并抛 `"Download cancelled by user"`。
7. 完成：强制回调 `progress(1.0)`（对应原「强制置 100% 并 callback(100)」），缓存状态置 `.available` 并更新 `path`，从 `activeDownloads` 移除。

**`cancelDownload` 流程**（对应原 `cancel_download`）：设置 `cancelDownloadFlag = name`（下载据此中断）→ `task.cancel()` → 从 `activeDownloads` 移除 → 缓存状态置 `.missing`（便于重试）→ 等待短暂时间（原 `sleep(100ms)`）让下载真正停止后，删除可能残留的半成品目录 `modelsDir/<name>`（`FileManager.removeItem`，对应原删 `ggml-{name}.bin`）。

> 下载事件（原 `whisper_download_model` 发出 `model-download-progress`/`-complete`/`-error`，payload 形态如下）→ Swift 用 `AsyncStream<DownloadEvent>` 或 `@Observable` 进度属性暴露，UI（`WhisperModelManager`，§19）据此刷新进度条：
> ```json
> // 进度
> { "modelName": "small", "progress": 42 }
> // 完成
> { "modelName": "small" }
> // 错误
> { "modelName": "small", "error": "Download failed with status: 404 Not Found" }
> ```

#### 9.5.7 删除模型 deleteModel / deleteCorruptedModel

```swift
func deleteModel(_ name: String) async throws -> String   // 对应 delete_model / whisper_delete_corrupted_model
```

对应原 `delete_model`：仅允许删除状态为 `.corrupted` 或 `.available` 的模型（其它状态抛错）。删除时若目录存在则 `FileManager.removeItem`（原删单文件，Swift 删整个 variant 目录），随后把缓存状态置 `.missing`，返回成功消息字符串。两个分支逻辑相同，仅日志措辞不同。

#### 9.5.8 打开模型目录 openModelsFolder

```swift
func openModelsFolder()                            // 对应 open_models_folder
```

对应原 `open_models_folder`（原按平台 `explorer`/`open`/`xdg-open` 起子进程）→ Swift 仅 macOS：`NSWorkspace.shared.open(modelsDir)`（目录不存在则先创建）。删除 Windows/Linux 分支。

---

### 9.6 转录推理（WhisperKit transcribe）

对应原 `transcribe_audio_with_confidence`（带置信度，实时/导入/重转录主入口）与 `transcribe_audio`（纯文本）。Swift 版统一为协议方法 `transcribe(_:language:task:) -> [TranscriptSegment]`，置信度与时间戳直接来自 WhisperKit 段。

#### 9.6.1 主入口 transcribe

```swift
func transcribe(_ samples: [Float],
                language: String?,
                task: TranscriptionTask) async throws -> [TranscriptSegment]
```

输入：`samples` 是 **16kHz 单声道 Float32 PCM**（WhisperKit 要求，原同约定）；`language` 可选语言码。

流程：
1. 无管线（`pipe == nil`）→ 抛 `TranscriptionError.modelNotLoaded`（对应原「No model loaded. Please load a model first.」）。
2. 构造 `DecodingOptions`（替代原一大堆 `params.set_*`，奠基 §4.1）：

   ```swift
   let opts = DecodingOptions(
       task: task == .translate ? .translate : .transcribe,
       language: resolvedLanguage,         // 见 §9.6.2 语言三态映射
       temperature: ...,                   // 见 §9.6.5 温度策略
       wordTimestamps: true,               // 保留 token/词级时间戳（对应原 set_token_timestamps(true)）
       chunkingStrategy: .vad,             // VAD 分块（替代原自研并行子系统，§9.7）
       concurrentWorkerCount: workers      // 来自 HardwareProfile（§9.7.3；macOS 默认 16）
   )
   let results = try await pipe!.transcribe(audioArray: samples, decodeOptions: opts)
   // results: [TranscriptionResult]（注意是 class，奠基 §4.1 坑）
   ```

3. 把 WhisperKit `TranscriptionSegment` 映射为 `TranscriptSegment`（见 §9.6.3 含重复清洗 + 置信度）。

> **被 WhisperKit 内部接管、不再手设的原魔法参数**（原 `transcribe_audio_with_confidence` 第 5-7 步的 `set_*`）：`set_no_timestamps`/`set_print_*`/`set_suppress_blank`/`set_suppress_non_speech_tokens`/`set_max_initial_ts(1.0)`/`set_entropy_thold(2.4)`/`set_logprob_thold(-1.0)`/`set_no_speech_thold(0.55)`/`set_max_len(200)`/`set_single_segment(false)` 等——这些是 whisper.cpp 的低层启发式开关，WhisperKit 的 `DecodingOptions` 用更高层抽象封装（`temperatureFallbackCount`/`compressionRatioThreshold`/`logProbThreshold`/`noSpeechThreshold`/`suppressBlank`/`suppressTokens` 等，**具体可调字段以 Xcode 实测 `DecodingOptions` 定义为准**）。复刻时：能映射的尽量保留原阈值语义（如 `noSpeechThreshold ≈ 0.55`、`logProbThreshold ≈ -1.0`），不能映射的依赖 WhisperKit 默认。原「`set_no_timestamps(true)` 绕过 whisper.cpp『单时间戳结尾就跳过整块』bug」的诉求在 WhisperKit 下不复存在（WhisperKit 默认返回完整段）。

#### 9.6.2 语言三态映射（前端语言选择直连此约定，照搬）

原 `transcribe_audio_with_confidence` 第 4 步的语言三态（须保留语义，奠基 §1.6 默认 `auto-translate`）：

```text
language == "auto" 或 nil       -> resolvedLanguage = nil（自动检测），task = .transcribe
language == "auto-translate"    -> resolvedLanguage = nil（自动检测），task = .translate（翻译成英文）
language == 具体码（如 "zh"）    -> resolvedLanguage = "zh"，         task = .transcribe
```

即 **auto-translate = `task: .translate` + `language: nil`**（奠基 §4.1）。`TranscriptionService` 据 `transcript_settings.languagePreference`（默认 `"auto-translate"`）把三态拆成 `(language, task)` 两参数传入。

#### 9.6.3 段映射 + 重复文本清洗（保留清洗链）

对每个 WhisperKit `TranscriptionSegment` 做映射（对应原第 10 步逐段提取）：

```swift
// WhisperKit TranscriptionSegment{ start:Float, end:Float, duration:Float, text, avgLogprob, noSpeechProb, words? }
let cleaned = cleanRepetitiveText(segment.text.trimmingCharacters(in: .whitespaces))
guard !cleaned.isEmpty else { continue }   // 空段跳过（对应原 trim 后非空才拼接）
TranscriptSegment(
    text: cleaned,
    audioStartTime: Double(segment.start),    // 直接映射（奠基 §4.1）
    audioEndTime:   Double(segment.end),
    duration:       Double(segment.duration), // = end - start
    speaker: nil,                              // 由上游填 "mic"/"system"
    confidence: confidence(of: segment)       // 见 §9.6.4
)
```

**重复文本清洗算法**（对应原 `clean_repetitive_text` 函数族，**须保留**——WhisperKit 同样在静音/噪声上产生幻觉重复）。入口 `cleanRepetitiveText(_:) -> String`：
1. 空串 → 返回空。
2. 先过 `isMeaninglessOutput`，命中 → 返回空。
3. 词数 < 3 → 原样返回。
4. 依次 `removeWordRepetitions` → `removePhraseRepetitions`。
5. 计算整体重复率 `repetitionRatio`，**> 0.7** 判高度重复 → 返回空。

各辅助函数（魔法清单/常量照搬）：
- `isMeaninglessOutput(_:) -> Bool`：小写化后检查是否含一组无意义子串（**须照抄**）：`"thank you for watching"`、`"thanks for watching"`、`"like and subscribe"`、`"music playing"`、`"applause"`、`"laughter"`、`"um um um"`、`"uh uh uh"`、`"ah ah ah"`。另：文本去重后唯一字符数 `<= 3` 且总长 `> 10` 也判无意义。
- `removeWordRepetitions(_ words: [String]) -> [String]`：滑窗合并连续相同词，连续重复 ≥2 次只保留一份。
- `removePhraseRepetitions(_ words: [String]) -> [String]`：检测 **2~5 词**短语级紧邻重复（`phraseLen ∈ 2...min(5, (len-i)/2)`），`phrase1 == phrase2` 则只留一份并跳过。词数 < 4 原样返回。
- `repetitionRatio(_:) -> Float`：统计各词（小写）出现次数，重复词数（每词超出 1 次的部分之和）÷ 总词数；词数 < 4 返回 0.0。

> 清洗前后文本不同时记一条 info 日志「Cleaned repetitive transcription」（原行为）。

#### 9.6.4 置信度（avgLogprob / noSpeechProb → ConfidenceIndicator）

原 `transcribe_audio_with_confidence` 用**近似算法**（按文本长度估计）：`segment_confidence = min(segment_length/100.0, 0.9) + 0.1`（范围约 0.1~1.0），空段记 0.1，最后 `avg_confidence = total/count`。这是因为 whisper.cpp 不直接给段置信度。

**Swift 版改用 WhisperKit 段自带的真实概率**（更准，奠基 §4.1 `TranscriptionSegment.avgLogprob/noSpeechProb`）：

```swift
func confidence(of seg: TranscriptionSegment) -> Float {
    // avgLogprob: 平均对数概率（越接近 0 越自信，负值）；noSpeechProb: 无语音概率（越小越好）
    let fromLogprob = exp(seg.avgLogprob)                 // 0...1
    let conf = fromLogprob * (1 - seg.noSpeechProb)       // 综合：高 logprob 且低 noSpeech → 高置信
    return max(0, min(1, conf))
}
```

该值用于 UI 的 **ConfidenceIndicator**（在转录视图按 confidence 着色/标记，§18）与实时 worker 的阈值过滤（§9.3：whisper 阈值 0.3）。`TranscriptSegment.confidence` 整段聚合时取各段平均（对应原 `avg_confidence`）。

> 原「`is_partial = duration_seconds < 15.0`（小于 15 秒视为部分结果）」语义：Swift 版 `is_partial` 不进 `TranscriptSegment`（§9.1.1），如实时 worker 需要可在 worker 内按同阈值（`samples.count/16000 < 15.0`）本地计算。`duration_seconds = samples.count / 16000.0` 的换算照搬。

#### 9.6.5 温度策略与智能日志

- **温度**：原有两个入口——`transcribe_audio_with_confidence` 用自适应温度（`adaptive_config.temperature`），`transcribe_audio`（纯文本）用**固定 0.3**（注释：低于 0.4 保一致、高于 0.0 保质量）。Swift 统一入口下，默认温度取 **0.3**（保留纯文本入口的固定值语义）；若 `HardwareProfile`（§4）给出自适应温度则用之（Ultra=0.1/High=0.2/Medium=0.3/Low=0.4 的原档位语义，见 §9.7.3）。WhisperKit `DecodingOptions.temperature`（+ 内置 temperature fallback）承接。
- **智能日志**（对应原 `transcribe_audio` 的降噪逻辑，保留以控制 I/O 噪音，奠基 §2.4 用 `os.Logger`）：
  - `isShortAudio = (samples.count / 16000.0) < 1.0`。短音频首次出现打印一次警告「Audio duration is short … warnings will be suppressed.」，之后用 `shortAudioWarningLogged` 抑制；从短恢复正常时打印「Audio duration normalized, resuming transcription」并重置标志。
  - `transcriptionCount` 自增，仅「第 10 的倍数次」或「时长 > 10s」才打印转录开始日志。
  - 仅时长 > 30s 才打印每段时间戳明细。
  - 结果非空时仅「每第 5 次 / 超 50 字符 / 超 10s」才 info 打印结果，否则降级 debug。

> 原 `perf_debug!`/`perf_trace!`（release 编译为空、debug 等价 `log::debug/trace`）→ Swift 用 `os.Logger` 的 `.debug`/`.trace` 级别（release 下系统自动不持久化 debug/trace），等价零开销语义。

---

### 9.7 并行批量转录（chunkingStrategy: .vad + concurrentWorkerCount）

原「并行批量转录子系统」（`parallel_processor.rs` + `parallel_commands.rs`）是为**整段录音文件的批量并行转录**设计的实验能力：自研 worker 池，每个 worker 独立 `WhisperEngine::new()` + `load_model`（各持一份模型），靠 `SystemMonitor` 算安全 worker 数、`Semaphore` 限并发、mpsc 通道流转事件，支持暂停/恢复/资源约束自动暂停。

**Swift 版用 WhisperKit 内置能力替代自研池**：`DecodingOptions(chunkingStrategy: .vad, concurrentWorkerCount: N)`——WhisperKit 内部用 VAD 把长音频切块并发解码（macOS 默认 `concurrentWorkerCount` 约 16），无需自己起 worker、无需多份模型实例、无需 Semaphore（奠基 §4.1）。**但对外的「并行处理状态/进度/暂停恢复/资源约束」语义保留**，用 `Task` + `Progress` + `AsyncStream` 暴露。

#### 9.7.1 对外数据类型（保留语义）

保留原 `ProcessingStatus`（供 UI 显示并行进度，对应 `get_parallel_processing_status`）：

```swift
struct ProcessingStatus: Sendable {
    var totalChunks: Int
    var pendingChunks: Int
    var processingChunks: Int
    var completedChunks: Int
    var failedChunks: Int
    var retryQueueSize: Int
    var isPaused: Bool
    var isStopped: Bool
}
```

原 `AudioChunk{id,data,sample_rate,start_time_ms,duration_ms}`、`TranscriptionResult{chunk_id,text,processing_time_ms,model_used,start_time_ms,confidence_score:Option}`、`ProcessingError{chunk_id,error_message,retry_count,is_recoverable}`、内部 `ProcessingEvent` 枚举、`ParallelConfig` → **大部分删除**（WhisperKit 内部接管切块/并发/重试）。仅保留 `ProcessingStatus`（进度展示）与可选的 `ParallelConfig` 子集（见 §9.7.3）。

#### 9.7.2 批量转录器（Task + Progress + AsyncStream）

```swift
actor WhisperBatchTranscriber {
    private(set) var status = ProcessingStatus(...)   // @Observable 镜像供 UI（get_parallel_processing_status）
    private var task: Task<Void, Error>?
    private var isPaused = false

    // 对应 prepare_audio_chunks + start_parallel_processing
    func startProcessing(samples: [Float], model: String) -> AsyncStream<TranscriptSegment>
    func pauseProcessing()    // 对应 pause_parallel_processing
    func resumeProcessing()   // 对应 resume_parallel_processing
    func stopProcessing()     // 对应 stop_parallel_processing
    func getStatus() -> ProcessingStatus   // 对应 get_parallel_processing_status
}
```

行为映射：
- **启动**：不再手动切 chunk（原 `prepare_audio_chunks` 默认 `chunk_duration_ms=30000`，30s 定长）——WhisperKit `chunkingStrategy: .vad` 自动按语音切块。`startProcessing` 内部 `pipe.transcribe(audioArray:, decodeOptions: DecodingOptions(chunkingStrategy:.vad, concurrentWorkerCount:N, ...))`，进度通过 WhisperKit 回调或自管 `Progress` 更新 `status` 并 `yield` 段。
- **进度**：`completedChunks/totalChunks` 由 WhisperKit 分块数与回调驱动，绑 `Progress.fractionCompleted` 给 UI。
- **暂停/恢复**：WhisperKit 单次 `transcribe` 调用不易中途暂停；Swift 版的暂停/恢复语义降级为「在分批提交（把超长音频分成几次 `transcribe` 调用）之间检查 `isPaused`」或「取消当前 `Task` 后从未完成偏移重启」。对外仍暴露 `pause/resume`，置 `status.isPaused`（保留 UI 契约）。
- **停止**：`task?.cancel()`，置 `status.isStopped`（对应 `stop_processing` 置 `is_stopped` + 收尾）。
- **重试**：原每 chunk `max_retries=3` + 120 秒超时（`tokio::time::timeout(120s)`）→ WhisperKit 内部含 temperature fallback 重试；外层可对整次 `transcribe` 包 `Task` 超时（保留 120s 上限语义作防卡死）。

> 原 worker 模型（每 worker `WhisperEngine::new()` + `load_model`、`semaphore.acquire`、`process_chunk_safely` 带 120s 超时、按 `retry_queue` 优先取块、三集合皆空退出）整体删除——这是为绕过 Rust/whisper.cpp 无原生并发而写的；WhisperKit `concurrentWorkerCount` 一行替代。

#### 9.7.3 worker 数 = 读 HardwareProfile（替代 calculate_safe_worker_count）

原 `calculate_safe_worker_count`（`system_monitor.rs`）按系统资源算：内存可支撑数 = `available_mb * 0.7 / 512`（每 worker 512MB），CPU 数 = `cpu_cores`，安全数 = `min(min(内存,CPU), 4).max(1)`（硬上限 **4**）。原 `ParallelConfig.max_workers` 也强制 `min(_, 4)`。

**Swift 版**：`concurrentWorkerCount` 不再算「安全 worker 数」给独立模型实例（WhisperKit 共享一份模型并发解码），而是读 `HardwareProfile`（§4）设一个并发度。语义保留：

```swift
func optimalWorkerCount() -> Int {            // 对应 calculate_optimal_workers / calculate_safe_worker_count
    let profile = HardwareProfile.detect()    // §4
    // 按性能档位/核数给 concurrentWorkerCount；macOS 默认 16（WhisperKit 推荐）
    switch profile.performanceTier {
    case .ultra: return 16
    case .high:  return 12
    case .medium: return 8
    case .low:   return 4
    }
    // 受可用内存进一步收窄（见 §9.8）
}
```

原硬上限 4 是「各 worker 独立加载整份模型」时的内存保护；WhisperKit 共享模型，可放宽到默认 16（奠基 §4.1）。`HardwareProfile`（§4）提供 `performanceTier`（Low/Medium/High/Ultra）、`cpuCores` 等。原 `get_whisper_config()` 的 beam/温度档位矩阵（Ultra=beam5/temp0.1、High=beam3/temp0.2、Medium=beam2/temp0.3、Low=beam1/temp0.4）保留用于设 `DecodingOptions.temperature`（beam search 由 WhisperKit 内部控制）。

#### 9.7.4 自检命令

原 `test_parallel_processing_setup`（逐项测系统监控/资源约束/安全 worker 数/processor 可初始化，返回带 ✅/⚠️/❌ 的多行报告）→ Swift 保留为 `WhisperBatchTranscriber.selfTest() async -> String`（测 `WhisperResourceMonitor` 读数、`optimalWorkerCount()`、能否构造管线），返回同风格报告字符串。

---

### 9.8 系统资源监控（ProcessInfo / sysctl / 内存压力）

对应原 `system_monitor.rs`（基于 `sysinfo` crate）。Swift 版用 `Foundation.ProcessInfo` + `sysctl` 重写，删 `sysinfo` 依赖。用途不变：为并行子系统提供「按 CPU/内存动态决定并发度」与「资源超限时降并发/暂停」。

数据类型（保留语义）：

```swift
struct SystemResources: Sendable {        // 对应 SystemResources（回传 UI）
    var memoryUsedPercent: Float
    var cpuUsagePercent: Float
    var cpuTemperatureCelsius: Float?      // 恒 nil（无公开 API，对应原恒 None）
    var availableMemoryMB: UInt64
    var totalMemoryMB: UInt64
    var cpuCores: Int
}

struct ResourceLimits: Sendable {          // 默认值照搬原 Default
    var maxMemoryPercent: Float = 70.0
    var maxCPUPercent: Float = 80.0
    var maxCPUTemperature: Float = 85.0
    var workerMemoryBudgetMB: UInt64 = 512
}

struct ResourceStatus: Sendable {          // 对应 ResourceStatus
    var canProceed: Bool
    var memoryOK: Bool
    var cpuOK: Bool
    var temperatureOK: Bool
    var warnings: [String]
}
```

`WhisperResourceMonitor`（对应 `SystemMonitor`）方法与行为：

```swift
func currentResources() async -> SystemResources       // 对应 get_current_resources / get_system_resources
func checkResourceConstraints() async -> ResourceStatus // 对应 check_resource_constraints
func calculateSafeWorkerCount() async -> Int            // 对应 calculate_safe_worker_count
```

实现要点（Swift 原生数据源）：
- **总内存**：`ProcessInfo.processInfo.physicalMemory`（字节）。**可用内存 / 内存压力**：`host_statistics64(HOST_VM_INFO64)`（`vm_statistics64`）或读 `sysctl vm.page_free_count` 等；近似 `memoryUsedPercent = used/total*100`。CPU 核数：`ProcessInfo.processInfo.processorCount` / `activeProcessorCount`。
- **CPU 使用率**：`host_processor_info(PROCESSOR_CPU_LOAD_INFO)` 取各核 tick，两次采样差分求平均（对应原 sysinfo「需两次采样」语义，原 `refresh_system_info` 里 `sleep(200ms)` 后二次刷新——Swift 同样需两次采样间隔约 200ms）。
- **温度**：恒 `nil`（macOS 无公开 CPU 温度 API；对应原 `get_cpu_temperature` 直接返回 None，「避免 API 兼容问题」）。
- `checkResourceConstraints`：内存 > 70%、CPU > 80%、（若有温度）温度 > 85°C 任一超限 → `canProceed = false` 并记对应 `*OK = false` 与 warning（阈值照搬原 `ResourceLimits` 默认）。
- `calculateSafeWorkerCount`（核心约束算法，照搬）：
  1. 内存可支撑数 = `availableMemoryMB * (maxMemoryPercent/100) / workerMemoryBudgetMB`（每 worker 512MB）。
  2. CPU 可支撑数 = `cpuCores`。
  3. 安全数 = `min(min(内存数, CPU数), 4).max(1)`——双重约束、硬上限 4、至少 1。
- 资源超限自动降并发/暂停（原后台监控任务：按 `resource_check_interval_ms` 周期检查，超限且距上次警告 > 30 秒 `WARNING_COOLDOWN` 则自动暂停，恢复后 resume）→ Swift 用周期性 `Task` + `WhisperBatchTranscriber.pauseProcessing()/resumeProcessing()` 实现，`WARNING_COOLDOWN = 30s` 照搬。

> `calculateSafeWorkerCount`（硬上限 4）与 §9.7.3 的 `optimalWorkerCount()`（可达 16）并存：前者是「按 512MB/worker 独立实例」的保守约束（资源紧张时用作上界收窄 `concurrentWorkerCount`），后者是 WhisperKit 共享模型下的目标并发度。复刻时 `concurrentWorkerCount = min(optimalWorkerCount(), 受内存收窄的上界)`。原 3 个 `#[cfg(test)]` 单测（创建/读资源/安全 worker 数在 1...4）保留为 Swift 单测。

---

### 9.9 命令清单 → WhisperEngine 方法总映射

下表把原 Whisper 相关 Tauri 命令一一映射到 Swift 方法（奠基 §1.6 权威映射的本章细化）。每个保留原行为（校验就绪/取消下载/删损坏等）。

| 原 Tauri 命令 | Swift 方法（actor/服务） | 行为见 |
|---|---|---|
| `whisper_init` | `WhisperEngine.init` / 由 `TranscriptionService` 按需构造 | §9.4.4 |
| `whisper_get_available_models` | `WhisperEngine.discoverModels()` | §9.5.2 |
| `whisper_has_available_models` | `WhisperEngine.hasAvailableModels()` | §9.5.3 |
| `whisper_load_model` | `WhisperEngine.loadModel(_:)` | §9.5.4 |
| `whisper_get_current_model` | `WhisperEngine.currentModel()` | §9.5.3 |
| `whisper_is_model_loaded` | `WhisperEngine.isModelLoaded()` | §9.5.3 |
| `whisper_validate_model_ready` | `TranscriptionService.validateModelReady()` | §9.2 / §9.5.4 |
| `whisper_transcribe_audio` | `WhisperEngine.transcribe(_:language:task:)` | §9.6.1 |
| `whisper_get_models_directory` | `WhisperEngine.modelsDirectory()` | §9.5.3 |
| `whisper_download_model` | `WhisperEngine.downloadModel(_:progress:)` | §9.5.6 |
| `whisper_cancel_download` | `WhisperEngine.cancelDownload(_:)` | §9.5.6 |
| `whisper_delete_corrupted_model` | `WhisperEngine.deleteModel(_:)` | §9.5.7 |
| `open_models_folder` | `WhisperEngine.openModelsFolder()` | §9.5.8 |
| `initialize_parallel_processor` | `WhisperBatchTranscriber`（构造 + `optimalWorkerCount`） | §9.7.2/§9.7.3 |
| `start_parallel_processing` | `WhisperBatchTranscriber.startProcessing(...)` | §9.7.2 |
| `pause/resume/stop_parallel_processing` | `WhisperBatchTranscriber.pause/resume/stopProcessing()` | §9.7.2 |
| `get_parallel_processing_status` | `WhisperBatchTranscriber.getStatus()` | §9.7.1/§9.7.2 |
| `get_system_resources` | `WhisperResourceMonitor.currentResources()` | §9.8 |
| `check_resource_constraints` | `WhisperResourceMonitor.checkResourceConstraints()` | §9.8 |
| `calculate_optimal_workers` | `WhisperBatchTranscriber.optimalWorkerCount()` | §9.7.3 |
| `prepare_audio_chunks` | （删除——WhisperKit `.vad` 自动切块） | §9.7.2 |
| `test_parallel_processing_setup` | `WhisperBatchTranscriber.selfTest()` | §9.7.4 |

---

### 9.10 与其他章节的交互点

- **音频管线 / 实时 worker（§6/§7）**：实时转录走 §9.3 的 `startTranscriptionTask`，消费 VAD 后的 16kHz Float32 chunk；worker **不再做 VAD**（管线已过滤），这与 import/重转录在自己流程里显式跑 VAD（§8）不同。
- **音频导入 / 重转录（§8）**：直接拿 `WhisperEngine` 逐段 `transcribe`（或走 §9.7 批量），不经实时 worker。
- **硬件检测（§4）**：`HardwareProfile.detect()` 提供 `performanceTier`/`cpuCores`，决定 `concurrentWorkerCount`（§9.7.3）与温度策略（§9.6.5）。WhisperKit 自管 GPU/ANE/beam/flash attention，原 `AdaptiveWhisperConfig` 大部分字段不再透传。
- **数据契约（§3）**：`TranscriptSegment` 对齐 `transcripts` 表（`audio_start_time`/`audio_end_time`/`duration`/`speaker`），落盘见 §3 与 §7。
- **设置（§3 settings / §12）**：provider 路由读 `transcript_settings.provider`/`model`/`languagePreference`（默认 `auto-translate`）；云端 provider key 走 Keychain（§12）。
- **SwiftUI 模型管理（§19）**：`WhisperModelManager` 视图通过 `discoverModels`/`downloadModel`/`cancelDownload`/`deleteModel`/`loadModel` 与下载/加载事件流交互，渲染下载进度/加载态。
- **转录展示（§18）**：`ConfidenceIndicator` 用 `TranscriptSegment.confidence`（§9.6.4）着色。
