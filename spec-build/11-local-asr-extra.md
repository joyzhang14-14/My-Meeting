## 11. 本地转录引擎：Qwen3-ASR（MLX）+ Canary-Qwen-2.5B

本章是**用户新增需求**的产物，覆盖两个补充的本地转录引擎：① **Qwen3-ASR**（MLX，中英多语言，可进程内落地，是本章实现重点）；② **Canary-Qwen-2.5B**（NVIDIA，英语，**当前在 Apple Silicon 纯 Swift 下无任何进程内落地路径**，本章给出占位设计与务实退路）。两者都实现 §9.1 的统一协议 `protocol TranscriptionEngine`，统一输出 `TranscriptSegment`（对齐 §3.2 的 `transcripts` 表），由 `TranscriptionService`（§9.2）按 `transcript_settings.provider` 分发（`"qwen3-asr"` / `"canary"`）。

这两个引擎与 §9（Whisper）/§10（Parakeet）在**命令命名、`ModelStatus` 形态、下载进度语义、`validateModelReady` 形态**上刻意保持对称，使上层（录音 §7、导入 §8、设置 §19、引导 §21）可仅凭 `provider` 字段在四个本地引擎间切换。

**本章特定约定（与 §9/§10 不同处）**：
- Qwen3-ASR 走 **MLX**（仅 Apple Silicon，奠基铁律 #6），不是 CoreML。包 `soniqo/speech-swift` exact `0.0.20`（原 `ivan-digital/qwen3-asr-swift` 已改名/迁移），`import Qwen3ASR`（奠基 §1.4 / §4.2b）。`0.0.x` churn 快，版本**必须 pin 死**。
- Qwen3-ASR 的 `transcribe(audio:sampleRate:)` 在该包里是**同步 API**（不是 `async`），用 `actor` 包裹后从 `async func` 内部直接调用即可（actor 串行化已保证不并发进同一引擎，奠基 §2.1）。
- **凡标注「需 Xcode 实测确认」「以 Xcode Quick Help 实测为准」的，都是未核实项**：`0.0.x` 包签名 churn 快，复刻者必须在 Xcode 里用 Quick Help 核对真实方法签名/命名参数后再定稿，不要照本章签名硬抄。

**相对原章节被删除/合并的部分（只此一句带过，不再展开）**：原文档无独立的 Qwen3-ASR/Canary 章节（本章为新增），但 Qwen3 的模型管理（列出/下载/删除/进度/校验）**复用原 §13（Parakeet）的模型管理算法骨架**（下载并发保护、断点续传语义、损坏判定阈值、进度节流、取消删目录），把 Rust `reqwest` 流式循环 + `tokio::sync::RwLock` 换成 `swift-huggingface` `downloadSnapshot(progressHandler:)` + `actor`；whisper.cpp/ONNX C 绑定、GPU feature 矩阵、reqwest、Tauri IPC、Python NeMo、Docker 均不实现（替换/删除说明见 §11.2）。

---

### 11.0 目录结构与模块装配

对应奠基 §1.5 的 `Transcription/Qwen3ASR/` 与 `Transcription/Canary/` 两个子目录：

```text
Transcription/
├── TranscriptionEngine.swift        # 统一协议（§9.1，本章引擎实现它）
├── Qwen3ASR/
│   ├── Qwen3ASREngine.swift         # actor：模型加载/转录/卸载（§11.3–§11.5）
│   ├── Qwen3ModelCatalog.swift      # 可用模型清单常量（§11.6.1）
│   ├── Qwen3ModelManager.swift      # 模型发现/下载/删除/进度/校验（swift-huggingface，§11.6）
│   └── Qwen3ForcedAlignerSupport.swift  # 可选：词级时间戳（非默认，§11.5.3）
└── Canary/
    └── CanaryEngine.swift           # 占位实现（isAvailable=false，loadModel 抛 unsupported，§11.7）
```

**装配方式**（对应奠基 §1.6，无 Tauri `.manage`/`generate_handler!`）：
1. **单例持有**：`Qwen3ASREngine` 不是全局静态，而是由 `TranscriptionService`（§9.2）按 `transcript_settings.provider == "qwen3-asr"` 时按需构造、持有的一个 `actor` 实例。`CanaryEngine` 同理（但永远不会真正加载，见 §11.7）。
2. **初始化**：App 启动后台任务里只确定模型缓存目录（Qwen3-ASR 默认 `~/Library/Caches/qwen3-speech/`，见 §11.4.2），引擎本身在用户选中该 provider 时才构造，避免无谓加载 MLX 资源。
3. **能力暴露**：原 Tauri `#[command]` 风格的能力全部变成 `Qwen3ASREngine` 的 `async func`（奠基 §1.6），UI 侧 `await` 调用，无命令注册表。

---

### 11.1 两引擎定位速览（先给结论）

| 引擎 | 落地方式 | 加速 | 语言 | 进程内可用 | 本章定位 |
|---|---|---|---|---|---|
| **Qwen3-ASR** | MLX（`Qwen3ASRModel`，进程内） | Apple Silicon GPU/ANE（MLX Metal） | 52 种（中/英/日 + 22 中文方言），中文优势明显 | ✅ 可进程内落地 | 实现重点，完整可照写 |
| **Canary-Qwen-2.5B** | SALM（FastConformer + 内嵌 Qwen3-1.7B LLM） | 仅 NVIDIA GPU（NeMo），Mac 无加速 | 仅英语 | ❌ **当前无任何 Apple Silicon 纯 Swift 路径** | 占位设计 + 务实退路 |

> 一句话决策（写进 UI 帮助文案）：**要多语言/中文端侧本地转录用 Qwen3-ASR；要英语端侧本地转录用 FluidAudio Parakeet（§10）；Canary-Qwen-2.5B 暂不可用**（理由与退路见 §11.7）。

---

### 11.2 技术栈映射 / 删除说明（一次性交代）

| 原（Rust/Python/跨平台） | Swift 原生等价物 | 说明 |
|---|---|---|
| whisper.cpp / ONNX C 绑定 / `whisper-rs` / `ort` | `Qwen3ASRModel`（MLX，`import Qwen3ASR`） | Qwen3-ASR 走 MLX，不碰 ONNX/GGML |
| `reqwest` 流式下载循环 + HF resolve URL 表 | `swift-huggingface` `downloadSnapshot(progressHandler:)` | 自管进度（奠基 §4.3） |
| `tokio::sync::RwLock` 多读单写 | `actor` 隔离 | 奠基 §2.1 |
| Python NeMo（Canary 推理） | **无**（Mac 无 GPU 加速，不实用，§11.7） | 删 |
| Tauri `emit/listen` 下载/加载事件 | `AsyncStream<DownloadEvent>` / `@Observable` 进度属性 | 奠基 §2.1 |
| GPU feature 矩阵（CUDA/Vulkan/openblas） | 无（Apple Silicon only，MLX Metal 自动） | 删，奠基铁律 #6 |
| Windows/Linux 打开目录分支（`explorer`/`xdg-open`） | `NSWorkspace.shared.open(_:)`（仅 macOS） | 删跨平台 |
| Docker / FastAPI / mlx-audio HTTP server（默认） | 无（进程内 MLX） | Canary 唯一可选退路保留 mlx-audio server，见 §11.7.4 |
| `CryptoKit.SHA256` 之外的校验 | `CryptoKit.SHA256`（可选） | 奠基 §4.3 |

> Canary 唯一可能用到子进程的退路（本地 `mlx-audio` server，§11.7.4）依赖奠基铁律 #10「非沙盒分发，可用 `Foundation.Process` 代启动外部进程」，但**该 server 不含 Canary-Qwen-2.5B**，故仅作其它模型的可选后端，不是 Canary 的落地路径。

---

### 11.3 Qwen3ASREngine：actor 与生命周期

对应 §9 `WhisperEngine` 的形态，用 `actor` 串行化访问，内部持有一个 MLX Qwen3-ASR 模型实例。

#### 11.3.1 actor 定义与内部状态

```swift
import Qwen3ASR   // 包 soniqo/speech-swift exact 0.0.20

actor Qwen3ASREngine: TranscriptionEngine {
    nonisolated let id = "qwen3-asr"
    nonisolated let isLocal = true

    private let cacheDir: URL                       // 模型缓存目录（默认 ~/Library/Caches/qwen3-speech/，§11.4.2）
    private var model: Qwen3ASRModel?               // 当前已加载模型（nil=未加载）；类型名以 Xcode 实测为准
    private var loadedModelId: String?              // 当前已加载模型 id（如 "0.6B" 或 "mlx-community/Qwen3-ASR-1.7B-8bit"）
    private var aligner: Qwen3ForcedAligner?        // 可选：词级时间戳对齐器（非默认加载，§11.5.3）

    // 模型管理状态（对齐 §10 Parakeet 的 active_downloads / cancel_download_flag 语义）
    private var modelStatusCache: [String: ModelStatus] = [:]  // 模型 id -> 状态缓存
    private var activeDownloads: Set<String> = []   // 正在下载的模型 id（防并发重复下载）
    private var cancelDownloadFlag: String?         // 正在被取消的模型 id
}
```

**字段映射说明**：原 Rust `Arc<RwLock<...>>` 包裹的每个字段在 `actor` 内变成普通可变属性，actor 隔离自动提供「多读单写」串行保证，无需手动锁。MLX 模型驻留 Metal/统一内存里，卸载即把 `model` 置 `nil` 让引用计数归零（见 §11.5.4）。

#### 11.3.2 ModelStatus / ModelInfo（与 §9/§10 对称，照搬枚举语义）

`ModelStatus` 与 `ModelInfo` 复用 §9.4.2 / §9.4.3 的同名类型（同一套渲染语义；这里不再重定义，只补 Qwen3 特有点）：

```swift
// 复用 §9.4.2：
// enum ModelStatus { case available, missing, downloading(progress: Int), error(String),
//                    corrupted(fileSize: UInt64, expectedMinSize: UInt64) }

struct ModelInfo: Sendable, Identifiable {          // 复用 §9.4.3 同形
    var id: String { name }
    var name: String          // 模型 id（如 "0.6B" / "mlx-community/Qwen3-ASR-1.7B-8bit"）
    var path: URL             // 模型目录绝对路径（HF 缓存里 models--org--name 目录）
    var sizeMB: UInt32        // 期望大小（MB），来自 §11.6.1 catalog
    var accuracy: String      // "Good" / "High"
    var speed: String         // "Very Fast" / "Fast" / "Medium"
    var status: ModelStatus
    var description: String   // 一句话说明（含语言/中文优势提示）
}
```

> 与 Parakeet（§10）/Whisper（§9）对称：`ModelStatus` 的 `.downloading` / `.corrupted` / `.available` 三态语义一致，UI（§19 模型管理面板）按同一套渲染逻辑显示进度/损坏/可用。

---

### 11.4 模型加载（fromPretrained）

#### 11.4.1 默认加载（0.6B）

```swift
func loadModel(_ name: String) async throws        // 协议方法；name 为模型 id，空串/"default" 表默认 0.6B
```

**默认加载**（对应 §4.2b）：

```swift
// 默认 0.6B，首次联网下载到 ~/Library/Caches/qwen3-speech/
let model = try await Qwen3ASRModel.fromPretrained()
```

#### 11.4.2 指定模型 / 离线加载

```swift
// 离线 / 指定模型；【完整命名参数以 Xcode Quick Help 实测为准】，旧签名可能已变
let model = try await Qwen3ASRModel.fromPretrained(
    modelId: "mlx-community/Qwen3-ASR-1.7B-8bit",
    offlineMode: true                 // 离线模式：只用本地缓存，不联网（参数名待 Xcode 实测确认）
)
```

可选模型 id（升级路径，奠基 §4.2b）：
- `0.6B`（默认，最小/最快，首选端侧默认）。
- `mlx-community/Qwen3-ASR-1.7B-8bit`（**~2.46GB，精度/速度甜点**，推荐主力）。
- `mlx-community/Qwen3-ASR-0.6B-8bit`（0.6B 量化）。
- `mlx-community/Qwen3-ASR-1.7B-4bit`（1.7B 更激进量化，更省内存）。

**模型缓存目录**：该包默认下载到 `~/Library/Caches/qwen3-speech/`（不是奠基 §4.3 的 HF 默认 `~/.cache/huggingface/hub/`）。**自管下载时（§11.6）改用 `swift-huggingface` 下到 HF 缓存或指定 `cacheDir`，再以 `offlineMode: true` + 对应 `modelId` 让包从缓存加载**——这一步「自管下载目录 ↔ 包加载目录」的对齐**需 Xcode 实测确认**：若包硬编码只读 `~/Library/Caches/qwen3-speech/`，则自管下载也下到该目录的 `models--org--name` 子目录布局（HF 标准布局）。

#### 11.4.3 loadModel 行为分支（与 §9.5.4 对称）

行为分支由该模型在缓存中的 `status` 决定（文案与 §9.5.4 对称）：
- `.available` → 真正加载：若 `loadedModelId == name` 则记日志「already loaded, skipping」直接返回（**同模型只加载一次**）；若当前加载的是另一个模型，先 `unloadModel()` 释放旧模型（**不同时驻留两份**，避免内存翻倍），再 `fromPretrained(...)`，写入 `model` 与 `loadedModelId`。
- `.missing` → 抛 `TranscriptionError.engineFailed("Model \(name) is not downloaded")`。
- `.downloading` → 抛 `"currently downloading"`。
- `.error(e)` → 抛 `"has error: \(e)"`。
- `.corrupted` → 抛 `"corrupted and cannot be loaded"`。

**按用户配置选择模型**（对应 §9.5.4 的智能选择，由 `TranscriptionService.validateModelReady` / `resolveEngine` 触发）：
1. 读 `transcript_settings`：`provider == "qwen3-asr"` 且 `model` 非空 → 期望加载该 `model`。
2. 已加载 == 期望 → 复用；不等 → `unloadModel()` 后加载期望。
3. 期望模型不可用（非 `.available`）→ 回退第一个 `.available`；都没有则抛 `"No Qwen3-ASR models are available..."`。
4. 无明确配置 → 缺省回退 `0.6B`（对应 §9 的「无配置回退默认模型」语义）。

> 加载/失败三态（原 Tauri `model-loading-started/-completed/-failed`）→ Swift 用 `@Observable`（`loadingModel: String?` + `loadError: String?`）或 `AsyncStream<ModelLoadEvent>` 暴露（奠基 §2.1），UI 据此渲染加载态。

#### 11.4.4 MLX 内存提示（纯 mlx-swift 路径）

若该包内部走纯 `mlx-swift` 推理路径（而非混合 CoreML），遵循 MLX 通用最佳实践（奠基 §4.2b）：

```swift
MLX.GPU.set(cacheLimit: 512 * 1024 * 1024)   // 限制 Metal 显存缓存上限（按机型调，魔法值示例）
// 推理时：
let text = autoreleasepool {                   // 用 autoreleasepool 包推理，及时回收临时张量
    model.transcribe(audio: samples, sampleRate: 16000)
}
MLX.GPU.clearCache()                            // 推理后清缓存，缓解长会话内存累积
```

> 新版若是混合 CoreML 路径不一定需手动调这些，但仍是通用最佳实践。**该包是否暴露 MLX.GPU 控制、是否需手动 clearCache，需 Xcode 实测确认**；MLX Metal shader 库由 **Xcode 构建**编进 `.app`（`swift build` CLI 不编，奠基 §4.2b）。

---

### 11.5 转录推理（transcribe）

#### 11.5.1 主入口 transcribe（协议方法）

```swift
func transcribe(_ samples: [Float],
                language: String?,
                task: TranscriptionTask) async throws -> [TranscriptSegment]
```

输入：`samples` 是 **16kHz 单声道 Float32 PCM**（与 §9.6.1 同约定，**不在引擎内做重采样**，重采样由上游 §6 管线 / §9.3 实时 worker 负责）。

流程：

```swift
// 1. 无模型 → 抛 modelNotLoaded
guard let model else { throw TranscriptionError.modelNotLoaded }

// 2. 同步 API（不是 async）；actor 已串行化，直接调用
//    language:/context: 参数底层有能力，但 Swift 是否暴露【需 Xcode 实测确认】
let text = model.transcribe(audio: samples, sampleRate: 16000)
// 若暴露：model.transcribe(audio: samples, sampleRate: 16000, language: resolvedLanguage, context: biasVocab)

// 3. 整段文本 → 单个 TranscriptSegment（Qwen3-ASR 默认不给段级时间戳，见 §11.5.3）
```

返回映射（默认无词级时间戳时，整段产出**一个** `TranscriptSegment`，时间戳由上游 chunk 的 `timestamp` / `chunkDuration` 填，对齐 §9.3 worker）：

```swift
let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
guard !cleaned.isEmpty else { return [] }       // 空段返回空数组
return [TranscriptSegment(
    text: cleaned,
    audioStartTime: 0,                          // 由上游 worker 用 chunk.timestamp 覆写（§9.3）
    audioEndTime: Double(samples.count) / 16000, // 段时长（样本数/16000）
    duration: Double(samples.count) / 16000,
    speaker: nil,                               // 来源由上游 deviceType 决定 "mic"/"system"
    confidence: nil                             // Qwen3-ASR 该 API 不给置信度（如 Parakeet），worker 阈值用 0.0 全收（§9.3）
)]
```

> 与 §9.3 实时 worker 的对接：worker 的置信度阈值对「不给置信度的引擎」用 `0.0`（全收），Qwen3-ASR 与 Parakeet 同列；`audioStartTime`/`audioEndTime` 由 worker 用 `chunk.timestamp` + `chunkDuration` 覆写，引擎内只给相对段时长占位。

#### 11.5.2 语言三态映射（与 §9.6.2 一致）

复用 §9.6.2 的语言三态约定（`transcript_settings.languagePreference` 默认 `"auto-translate"`）：

```text
language == "auto" 或 nil       -> resolvedLanguage = nil（自动检测），task = .transcribe
language == "auto-translate"    -> 自动检测 + 翻译；但 Qwen3-ASR 是否支持 translate 任务【需 Xcode 实测确认】
language == 具体码（如 "zh"）    -> resolvedLanguage = "zh"，task = .transcribe（中文优势明显）
```

> **重要差异点（须实测）**：Whisper 的 `.translate` 是模型原生能力；Qwen3-ASR 是否暴露 `language:` 参数、是否支持「翻译成英文」任务，**需 Xcode 实测 `transcribe` 签名确认**。若不支持 translate，则 `"auto-translate"` 退化为 `.transcribe`（仅转写，不翻译），并在 UI 设置项标注「该引擎不支持翻译任务」。语言：52 种（中/英/日/西/法/德… + 22 种中文方言），中文优势明显，TTFT ~92ms（首字延迟，奠基 §4.2b）。

#### 11.5.3 词级时间戳（可选，非默认）

Qwen3-ASR 默认**不给词/段级时间戳**。需要时额外加载 `Qwen/Qwen3-ForcedAligner-0.6B`，用 `Qwen3ForcedAligner.align()`（奠基 §4.2b）：

```swift
// 仅在用户开启「词级时间戳」时加载（额外模型，按需）
func enableWordTimestamps() async throws {
    if aligner == nil {
        aligner = try await Qwen3ForcedAligner.fromPretrained(modelId: "Qwen/Qwen3-ForcedAligner-0.6B")
    }
}
// 转录后对齐（签名形态，以 Xcode 实测为准）：
let aligned = try aligner?.align(audio: samples, sampleRate: 16000, text: text)
// aligned 含每词 start/end → 可拆成多个 TranscriptSegment，填真实 audioStartTime/audioEndTime
```

> 词级时间戳用于音频—文字回放同步（点文字跳音频，§1.3 洞见 2）。默认关闭以省内存；开启后整段可拆成多个带真实时间戳的 `TranscriptSegment`。`Qwen3ForcedAligner` 的类名/方法签名**需 Xcode 实测确认**。

#### 11.5.4 卸载 unloadModel

```swift
func unloadModel() async -> Bool                   // 返回是否确实卸载了模型
```

把 `model` 置 `nil`（引用计数归零即释放 MLX/统一内存资源），若原本有值则记日志「Qwen3-ASR model unloaded」并返回 `true`，清空 `loadedModelId`；同时把 `aligner` 也置 `nil`（若加载过）。卸载后建议 `MLX.GPU.clearCache()`（§11.4.4）。

> **录音结束卸载**（对齐 §10 Parakeet 的录音结束卸载语义）：`provider == "qwen3-asr"` 时录音结束（§7）调 `unloadModel()` 释放；导入/重转录（§8）批处理结束后同样卸载（`unloadEngineAfterBatch`）。

#### 11.5.5 状态查询（与 §9.5.3 对称）

```swift
func isModelLoaded() async -> Bool                 // model != nil
func currentModel() async -> String?               // loadedModelId
func modelsDirectory() async -> URL                // cacheDir
func hasAvailableModels() async -> Bool            // discover 后是否 ≥1 个 .available
```

#### 11.5.6 流式（stream）

Qwen3-ASR 是**批量/单段同步引擎**，无原生流式。协议的 `stream(...)`（§9.1.3）用「单段流」实现：对实时录音，由 §9.3 worker 把 VAD 后的语音 chunk 逐个喂 `transcribe`，再 yield 单段——即引擎本身不实现真流式，复用 worker 的逐 chunk 调用。`stream(...)` 直接桥接到 worker，不在引擎内做滑窗。

---

### 11.6 Qwen3-ASR 模型管理（列出/下载/删除/进度/校验）

模型管理**复用 §10（Parakeet）的算法骨架**（并发保护 / 断点续传语义 / 损坏判定阈值 / 进度节流 / 取消删目录），把 Rust `reqwest` 流式循环换成 `swift-huggingface` `downloadSnapshot(progressHandler:)` 自管进度（奠基 §4.3）。

#### 11.6.1 可用模型清单 Qwen3ModelCatalog（展示元信息表）

与 §9.5.1 / §10 的 catalog 同形（名→大小→accuracy/speed/description→HF repo），用于 UI 渲染与「期望大小」损坏判定。**数组顺序即列表顺序**：

```swift
struct Qwen3CatalogEntry: Sendable {
    let modelId: String        // 加载用 id（fromPretrained modelId）/ HF repo
    let displayName: String    // UI 显示名
    let sizeMB: UInt32         // 期望大小（MB），用于损坏判定与 UI
    let accuracy: String       // "Good" / "High"
    let speed: String          // "Very Fast" / "Fast" / "Medium"
    let description: String
}

// displayName/sizeMB/文案保留语义；modelId 与精确大小【以 Xcode 实测 + HF repo 实际为准】
let qwen3ModelCatalog: [Qwen3CatalogEntry] = [
    .init(modelId: "0.6B",                                displayName: "Qwen3-ASR 0.6B",        sizeMB: 1200, accuracy: "Good", speed: "Very Fast", description: "Default, smallest/fastest. 52 languages, strong Chinese."),
    .init(modelId: "mlx-community/Qwen3-ASR-0.6B-8bit",   displayName: "Qwen3-ASR 0.6B (8bit)", sizeMB: 700,  accuracy: "Good", speed: "Very Fast", description: "Quantized 0.6B, lower memory."),
    .init(modelId: "mlx-community/Qwen3-ASR-1.7B-8bit",   displayName: "Qwen3-ASR 1.7B (8bit)", sizeMB: 2460, accuracy: "High", speed: "Fast",      description: "Sweet spot for accuracy/speed. Recommended."),
    .init(modelId: "mlx-community/Qwen3-ASR-1.7B-4bit",   displayName: "Qwen3-ASR 1.7B (4bit)", sizeMB: 1400, accuracy: "High", speed: "Fast",      description: "1.7B more aggressively quantized, lower memory."),
]
```

> **待人工确认**：上表 `sizeMB` 是按量化推算的近似值（`1.7B-8bit ≈ 2.46GB` 来自奠基 §4.2b，其余按比例估算）；`modelId` 与精确文件大小须以 Xcode 实测 + HF repo 实际文件大小定稿。`0.6B` 默认模型的 repo 形态（短 id 还是完整 `org/name`）也以包实测为准。

#### 11.6.2 模型发现 discoverModels（与 §9.5.2 对称）

```swift
func discoverModels() async throws -> [ModelInfo]
```

遍历 `qwen3ModelCatalog`，对每个 `modelId` 计算状态：

1. 先读 `activeDownloads`：若 `activeDownloads.contains(modelId)` → `.downloading(progress: 0)`（**下载中状态优先于磁盘判定**，真实进度由事件更新；对齐 §10 Parakeet 13.5.5 的「下载中优先」）。
2. 否则模型缓存目录（HF 布局 `models--org--name` 或 `~/Library/Caches/qwen3-speech/<modelId>`）不存在 → `.missing`。
3. 存在 → 校验完整性（见 §11.6.3）：通过 → `.available`；不通过 → 累加现有文件大小，`.corrupted(fileSize: bytes, expectedMinSize: UInt64(Double(sizeMB) * 0.9) * 1024 * 1024)`（**魔法常量 0.9**：允许实际为期望的 90%，与 §9.5.2 一致）。
4. 构造 `ModelInfo` 入数组；结束后用结果**整体替换**内部缓存 `modelStatusCache`（先清空再逐个写入）。

#### 11.6.3 完整性校验 validateModelDirectory（魔法阈值，与 §10 对称）

MLX HF 模型目录的必需文件（**以 Xcode 实测 + HF repo 实际文件清单为准**，下表为形态示例）：

```text
必需文件（MLX HF 模型标准布局）：
  config.json
  model.safetensors（或分片 model-00001-of-XXXXX.safetensors + model.safetensors.index.json）
  tokenizer.json / tokenizer_config.json
  preprocessor_config.json（ASR 音频前处理配置）
最小字节阈值（拦截「半截下载」导致加载崩溃，沿用 §10 的 90% 偏差思路）：
  权重文件总和   >= UInt64(Double(sizeMB) * 0.9) * 1024 * 1024   # 期望大小的 90%
  config.json    >= 100        # 非空即可
  tokenizer.json >= 5_000      # ~KB 级
```

任一必需文件缺失或权重总和小于阈值 → 校验失败（标记 `.corrupted`）。`cleanIncompleteModelDirectory`：目录存在但校验不通过时，下载前遍历删掉所有普通文件（逐个删，删失败只 warn 不中断），避免在残缺文件上续传出错（与 §10 13.5.6 一致）。

#### 11.6.4 下载 downloadModel 与进度（swift-huggingface）

```swift
func downloadModel(_ modelId: String,
                   progress: @escaping @Sendable (Double) -> Void) async throws
```

**流程**（保留 §10 13.6 的并发保护 / 进度节流 / 取消语义，把 reqwest 换成 `swift-huggingface`）：

1. **并发保护**：若 `activeDownloads` 已含 `modelId` → 抛 `"Download already in progress"`；否则加入集合。清空 `cancelDownloadFlag`。
2. 取 catalog 条目（不存在则从 `activeDownloads` 移除并抛 `"Model not found"`）；缓存状态置 `.downloading(progress: 0)`，立即回调 `progress(0.0)`。
3. 创建/清理目录：`cleanIncompleteModelDirectory`（失败仅 warn）。
4. 调 `swift-huggingface` 下载快照（奠基 §4.3）：

   ```swift
   let client = HuggingFace.Client()              // 类型/方法以 swift-huggingface v0.9.0 实测为准
   try await client.downloadSnapshot(
       of: Hub.Repo(id: modelId),                 // HF repo id
       to: cacheDir,                              // 下到 §11.4.2 对齐的缓存目录
       matching: ["*.safetensors", "*.json", "*.txt"],   // 只下必要文件（按 §11.6.3 清单）
       progressHandler: { p in                    // p: Foundation.Progress
           let pct = Int(p.fractionCompleted * 100)
           Task { await self.updateDownloadProgress(modelId, pct); progress(p.fractionCompleted) }
       }
   )
   ```

5. **进度节流**（保留 §9.5.6 / §10 语义）：在 `updateDownloadProgress` 内按 `pct >= lastReported + 1` 或 `pct == 100` 或距上次 ≥ 500ms 才更新缓存 `.downloading(progress:)` 并回调外部 `progress`；整体百分比在中途被 `min(99)` 截断，末尾补 100%（与 §10 13.6.3 第 6/7 步一致）。
6. **断点续传**：`swift-huggingface` 的 `downloadSnapshot` 内部按文件 etag/已存在文件做增量（若包支持）；若需自管续传，沿用 §10 13.6.3 的「已存在文件按 `min(file_size, expected)` 累加为初始已下载、按 `Range` 续传」语义——但优先依赖包内置能力，**是否原生支持续传需实测**。
7. **取消**：原靠下载循环逐 chunk 检查 flag；`swift-huggingface` 用 `URLSession` + `Progress`，取消改为持有下载 `Task`，`cancelDownload` 时 `task.cancel()`（`Progress.cancel()` 亦可），下载抛 `CancellationError`，捕获后从 `activeDownloads` 移除并抛 `"Download cancelled by user"`。
8. 完成：强制回调 `progress(1.0)`，缓存状态置 `.available` 并刷新 `path`，从 `activeDownloads` 移除，清 `cancelDownloadFlag`。

> 下载事件（原 Tauri `model-download-progress`/`-complete`/`-error`）→ Swift 用 `AsyncStream<DownloadEvent>` 或 `@Observable` 进度属性暴露，UI（§19）据此刷新进度条。payload 形态与 §9.5.6 / §10 13.7.3 一致：`{ "modelName": "<id>", "progress": 0-100, "status": "downloading"|"completed"|"cancelled" }`。

#### 11.6.5 取消 cancelDownload（取消删目录，照搬 §10 语义）

```swift
func cancelDownload(_ modelId: String) async throws
```

对应 §10 13.6 末的 `cancel_download`：设置 `cancelDownloadFlag = modelId` → 持有的下载 `Task.cancel()` → 从 `activeDownloads` 移除 → 缓存状态置 `.missing` → 等待短暂时间（原 `sleep(100ms)`，Swift 用 `Task.sleep`）让下载真正停止后，**删除整个模型缓存目录**（`models--org--name`，`FileManager.removeItem`），便于重试。

#### 11.6.6 删除 deleteModel（删 HF 缓存目录 + SHA256 校验）

```swift
func deleteModel(_ modelId: String) async throws -> String
func retryDownload(_ modelId: String, progress: ...) async throws    // 防御式清状态后转调 downloadModel
```

- `deleteModel`：仅允许删除 `.corrupted` 或 `.available` 的模型（其它状态抛错，与 §10 13.5.7 一致）。删除 = **删 `models--org--name` 目录**（奠基 §4.3）；随后缓存状态置 `.missing`，返回成功消息字符串。
- `retryDownload`（对应 §10 的 `parakeet_retry_download`）：先把该模型从 `activeDownloads` 强制移除、缓存状态强制改 `.missing`，再 `discoverModels()` 按磁盘刷新，最后转调 `downloadModel`。
- **可选校验**：下载完成后用 `CryptoKit.SHA256` 对权重文件做校验（奠基 §4.3），与 HF repo 提供的哈希比对，不匹配则标记 `.corrupted` 并提示重下。该步是可选增强（默认按 §11.6.3 的字节阈值判定即可）。

#### 11.6.7 打开模型目录 openModelsFolder

```swift
func openModelsFolder()                            // NSWorkspace.shared.open(cacheDir)（目录不存在先创建）
```

对应原跨平台打开目录命令，Swift 仅 macOS：`NSWorkspace.shared.open(cacheDir)`，删 Windows/Linux 分支。

#### 11.6.8 完整调用形态（加载→下载→转录→拿结果）

复刻者据此串起整条链路（与 §10 的「先 validate 就绪、再 transcribe」对称）：

```swift
// 0. TranscriptionService 按 provider 解析引擎（§9.2）
let engine = Qwen3ASREngine(cacheDir: appCacheDir)   // ~/Library/Caches/qwen3-speech/

// 1. 发现 + 校验就绪（对应 validateModelReady）
let models = try await engine.discoverModels()
let target = "mlx-community/Qwen3-ASR-1.7B-8bit"     // 来自 transcript_settings.model

// 2. 未下载则下载（带进度）
if models.first(where: { $0.id == target })?.status != .available {
    try await engine.downloadModel(target) { fraction in
        // 推进 UI 进度条（§19）
    }
}

// 3. 加载（已加载则跳过；切换前自动卸旧）
try await engine.loadModel(target)

// 4. 转录（16kHz 单声道 Float32；samples 来自 §6 管线 / §8 导入）
let segments = try await engine.transcribe(samples16kMonoF32,
                                           language: "zh",        // 或 nil（auto）
                                           task: .transcribe)

// 5. 拿结果：segments 为 [TranscriptSegment]，推给 UI（§18）/ 落库（§3 transcripts 表）

// 6. 用完卸载（录音结束 / 批处理结束，§7/§8）
_ = await engine.unloadModel()
```

---

### 11.7 Canary-Qwen-2.5B：占位设计与务实退路（如实标注）

#### 11.7.1 模型事实（照实写明）

`nvidia/canary-qwen-2.5b` 是一个 **SALM**（Speech-Augmented Language Model）：架构 = **FastConformer 编码器 + 内嵌 Qwen3-1.7B LLM**，既能 ASR（语音转文字）也能直接用内嵌 LLM 做摘要/问答；**仅英语**；许可 **CC-BY-4.0**；WER **5.63**（词错误率，越低越好，是当前英语 ASR 顶尖水平）。

#### 11.7.2 落地结论：当前在 Apple Silicon 纯 Swift 下【无任何落地路径】

如实标注（这是本节最重要的结论）：
- **无 MLX / CoreML / ONNX 转换版**：社区没有把这个 SALM 转成 Apple 端侧可跑格式。
- `mlx-audio` / `sherpa-onnx` / **FluidAudio** 均**只支持 Canary-1B-v2 等普通 encoder-decoder 变体**，**不支持** Canary-Qwen-2.5B 这种 SALM（编码器 + 内嵌 LLM 的结构不被这些框架的 ASR 路径覆盖）。
- 连本地 `mlx-audio` server 也**跑不了**它（其支持列表不含该 SALM，见 §11.7.4）。
- **NeMo（Python）在 Mac 无 GPU 加速**，纯 CPU 跑 2.5B SALM 不实用（速度无法满足端侧转录）。

> 结论：**Canary-Qwen-2.5B 在本项目当前技术栈下不可进程内落地**。`CanaryEngine` 只做占位（实现协议但永不真正工作），并在 UI 显式标注「即将支持 / 需更新」。

#### 11.7.3 CanaryEngine 占位设计（实现协议但 isAvailable=false）

```swift
actor CanaryEngine: TranscriptionEngine {
    nonisolated let id = "canary"
    nonisolated let isLocal = true

    // 占位标志：当前无落地路径，永远 false（UI 据此显示「即将支持/需更新」）
    nonisolated var isAvailable: Bool { false }

    func loadModel(_ name: String) async throws {
        // 当前无任何 Apple Silicon 纯 Swift 落地路径 → 直接抛 unsupported
        throw TranscriptionError.engineFailed(
            "Canary-Qwen-2.5B is not yet supported on Apple Silicon (no MLX/CoreML/ONNX build). " +
            "Use Qwen3-ASR (multilingual) or Parakeet (English) instead.")
    }

    func transcribe(_ samples: [Float], language: String?, task: TranscriptionTask) async throws -> [TranscriptSegment] {
        throw TranscriptionError.engineFailed("Canary-Qwen-2.5B engine is unavailable.")
    }

    func stream(_ samples: AsyncStream<[Float]>, language: String?, task: TranscriptionTask) -> AsyncThrowingStream<TranscriptSegment, Error> {
        AsyncThrowingStream { $0.finish(throwing: TranscriptionError.engineFailed("Canary-Qwen-2.5B engine is unavailable.")) }
    }

    func isModelLoaded() async -> Bool { false }
    func currentModel() async -> String? { nil }
    func hasAvailableModels() async -> Bool { false }
}
```

**UI 处理（§19 模型管理 / 设置）**：
- 在转录引擎选择列表里展示 `canary` 条目，但**置灰/标注**「Canary-Qwen-2.5B（英语）· 即将支持 · 需更新」。
- `TranscriptionService.validateModelReady`（§9.2）遇 `provider == "canary"` → 调 `CanaryEngine.loadModel` 抛 unsupported，UI 捕获后提示用户改选 Qwen3-ASR / Parakeet，并提供「了解退路」链接。
- 不为 Canary 提供下载入口（无可下载的端侧模型）。

#### 11.7.4 三条务实退路（写进 UI 帮助 / 文档）

1. **英语端侧 → 改用 FluidAudio Parakeet（§10）**：英语本地转录，CoreML/ANE，120-190× 实时，是当前 Apple Silicon 英语端侧最优。
2. **多语 / 中文 → 用 Qwen3-ASR（本章 §11.3–§11.6）**：52 种语言，中文优势明显，进程内 MLX。
3. **「ASR + 摘要」解耦**：Canary-Qwen 的卖点是「一个模型既转录又摘要」；在本项目里**拆成两步**——转录用 Qwen3-ASR / Parakeet，摘要交给 §13 的 **MLX 本地 LLM**（built-in AI，如 `qwen3_1_7b_4bit`）。功能等价，且各自可独立换模型。
4. **（可选）本地 `mlx-audio` server**：用 `Foundation.Process` 自启 `mlx-audio` 本地 HTTP server（奠基铁律 #10 非沙盒允许），再用 `URLSession` 调其 `POST /v1/audio/transcriptions`（OpenAI 兼容音频转录端点）。它能跑 **Qwen3 / Whisper / Parakeet / Canary-1B-v2**，但**【不含 Canary-Qwen-2.5B】**——边界写清：这是「为其它模型提供 server 后端」的可选方案，不是 Canary-Qwen-2.5B 的落地路径。

   ```swift
   // 可选退路：本地 mlx-audio server（不解决 Canary-Qwen-2.5B，仅作其它模型后端）
   // 1. 探活/自启（非沙盒，铁律 #10）：
   let proc = Process(); proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/mlx_audio.server")
   //    或 open -a / 用户自行启动；探活 GET http://localhost:<port>/health
   // 2. 转录（OpenAI 兼容）：
   //    POST http://localhost:<port>/v1/audio/transcriptions  (multipart: file + model)
   //    用 URLSession 上传 16kHz wav/caf，解析 JSON { text }
   ```

#### 11.7.5 本地 ASR 引擎能力对比表（四引擎横向对比）

| 维度 | WhisperKit（§9） | Parakeet（§10，FluidAudio） | Qwen3-ASR（§11，MLX） | Canary-Qwen-2.5B（§11.7） |
|---|---|---|---|---|
| 运行方式 | 进程内，CoreML | 进程内，CoreML | 进程内，MLX | **当前无端侧落地**（占位） |
| 加速 | ANE/GPU/CPU（CoreML 自选最优） | ANE/GPU（CoreML） | Apple Silicon GPU/ANE（MLX Metal） | 仅 NVIDIA GPU（NeMo），Mac 无加速 |
| 语言 | 99 种（Whisper） | 英语为主（v2 英语 / v3 多语） | 52 种（中/英/日 + 22 中文方言），中文强 | 仅英语 |
| 流式 | `AudioStreamTranscriber`（准流式） | `SlidingWindowAsrManager` / EOU 真流式（英语） | 无原生流式（worker 逐 chunk） | — |
| 时间戳 | 段 + 词级（`wordTimestamps`） | token 级（`tokenTimings`） | 默认无；需加载 ForcedAligner（§11.5.3） | — |
| 置信度 | 有（`avgLogprob`） | 有（`confidence`） | **无**（worker 阈值 0.0 全收） | — |
| 模型大小 | 31MB–2.95GB（多档） | ~661–670MB（int8） | ~0.7–2.46GB（量化档） | 2.5B（端侧不可用） |
| 推荐场景 | 通用、高精度、多语 | **英语端侧极速**首选 | **中文/多语端侧**首选 | 暂不可用（改用左三者 + §13 LLM 摘要） |

> **未核实项需 Xcode 实测**（统一提醒）：Qwen3-ASR 包 `soniqo/speech-swift 0.0.20` 的真实方法签名/命名参数（`fromPretrained` 的 `modelId:`/`offlineMode:`、`transcribe` 是否暴露 `language:`/`context:`、`Qwen3ForcedAligner` 类名与 `align()` 签名、缓存目录与自管下载目录的对齐、是否支持 translate 任务、是否原生支持断点续传），以及 catalog 各模型的精确大小/repo 形态——**全部以 Xcode Quick Help + 联网核对 HF repo 实测为准**，本章签名为「形态」而非定稿。

---
