## 10. Parakeet 转录引擎（FluidAudio）

本章描述 MyMeeting 的第二套本地语音转文字引擎 `ParakeetEngine`，位于 `MyMeeting/Transcription/Parakeet/`。它与 §9 的 Whisper 引擎是**平级、可二选一的本地转录后端**：两者都实现 §9 定义的统一 `TranscriptionEngine` 协议（`actor` 包裹串行访问），对外暴露形状一致的方法集合，由 `TranscriptionService` 按 `transcript_settings.provider`（`"parakeet"` 或 `"whisper"`）分发决定运行哪一个。

与原 Rust 版最大的不同是**底层推理栈整体替换**：原项目把 Parakeet 的 ONNX 导出版（3 个 `.onnx` 子模型 + `vocab.txt`）跑在 ONNX Runtime（仅 CPU）之上，并**手写**预处理→编码→贪心 RNN-T/TDT 解码→token 还原文本的整条流水线。Swift 版改用 **FluidAudio**（奠基 §4.2，包 `FluidInference/FluidAudio` v0.15.0），它把同一族 `parakeet-tdt-0.6b` 模型以 **CoreML（`.mlmodelc`，跑 ANE）** 形态封装，并内置了完整的预处理/编码/TDT 解码流水线。因此原 §13.3/§13.4 里 `ParakeetModel`、三个 ONNX session、`vocab.txt` 解析、`DECODE_SPACE_RE` 空格规整、`SUBSAMPLING_FACTOR`/`WINDOW_SIZE`/`MAX_TOKENS_PER_STEP` 等魔法常量、贪心解码循环——**全部由 FluidAudio 内部承担，本章不再复刻**，只保留「模型版本/语言」「下载与进度」「命令语义」「provider 对接」这些仍属本应用职责的部分。

> 与原 Rust 版的总体映射（一句带过，后文不再重复）：原 `ort`（ONNX Runtime，仅 `CPUExecutionProvider`）+ `ndarray` + 手写 `model.rs` 解码 → FluidAudio `AsrModels` + `AsrManager`（CoreML/ANE，内部完成全部推理与解码）；原 `parakeet_engine.rs` 引擎门面 → `ParakeetEngine` (actor)；原 `commands.rs` + 全局 `static PARAKEET_ENGINE: Mutex<...>` 单例 + 14 个 Tauri 命令 → 奠基 §1.6 的 `ParakeetEngine` 方法（无命令字符串、无全局单例，由 `TranscriptionService` 持有实例）；原 `reqwest` 流式下载 + 自管百分比 → `swift-huggingface`（`HuggingFace`）下载 + `DownloadUtils.enforceOffline`；原 Tauri `emit/listen` 进度/加载事件 → `AsyncStream` / `@Observable` 属性。**被删除/无需的原依赖与概念**：`ort`、ONNX Runtime、`CPUExecutionProvider`、`ndarray`、`thiserror`、`once_cell`、`regex`、`reqwest`、`futures-util`、`dirs`，以及三 ONNX 文件布局、`vocab.txt`、int8/fp32 ONNX 量化双导出、手写解码循环、Windows/Linux 文件管理器分支（`explorer`/`xdg-open`）、托盘菜单刷新——全部不实现（int8/fp32 量化与「仅 CPU」是 ONNX 时代的属性，FluidAudio CoreML 模型自管量化并跑 ANE）。本章只在「映射/删除说明」处一句带过这些名字。

### 10.1 Parakeet 是什么、为什么用 FluidAudio

Parakeet 是 NVIDIA NeMo 框架里的一族 ASR（自动语音识别）模型。本项目用的是 `parakeet-tdt-0.6b`（TDT 即 Token-and-Duration Transducer，一种 RNN-T 变体，同时预测下一个 token 和它跨越的时间帧数）。相比 Whisper，它在 Apple Silicon 上**显著更快**——FluidAudio 实测约 **120–190× 实时**（即 1 分钟音频约 0.3–0.5 秒转完），准确度相当，在英语与欧洲语言上尤为强。

选择 FluidAudio 而非裸 ONNX 的理由（保留为复刻者的关键洞见）：

1. **CoreML/ANE，不再是仅 CPU**。原 Rust 版被 ORT 限制只能跑 `CPUExecutionProvider`（原 §13.9 列为「仅 CPU、无 GPU 路径」的能力差异）。FluidAudio 把模型编译为 `.mlmodelc`（Core ML 已编译模型），默认走 **Apple Neural Engine（ANE，神经网络专用加速器）**，这正是它能达到 120–190× 的根本原因。MLX 仅 Apple Silicon、本项目目标即 Apple Silicon（奠基铁律 #6），无需任何 Intel/CPU 回退分支。
2. **推理流水线封装**。FluidAudio 内部已实现 §13.4 描述的全部步骤（mel 预处理、编码、TDT 贪心解码、token→文本、▁→空格、时间戳换算），本应用**不再手写 ONNX 输入/输出张量名、解码循环、空格规整正则**。我们只需把 `[Float]` 16kHz 单声道样本喂进去，拿回结构化的 `ASRResult`。
3. **附带 VAD 与 diarization**。FluidAudio 同包提供 `VadManager`（Silero VAD，CoreML/ANE，§6 已用作录音路径的语音活动检测）与 diarization（说话人区分，`OfflineDiarizerManager` 等），属附加能力（非本章基线必需，见 §10.8）。

与 Whisper 的能力差异对照见 §10.8。本章不引入任何裸 ONNX 依赖（`microsoft/onnxruntime-swift-package-manager` 仅当需要裸 Silero/Pyannote ONNX 时才用，FluidAudio 已封装，通常无需直接引）。

### 10.2 目录结构与编译装配

Parakeet 相关源码位于 `MyMeeting/Transcription/Parakeet/`（§1.5 模块布局）：

```
MyMeeting/Transcription/Parakeet/
├── ParakeetEngine.swift           # 引擎门面：实现 TranscriptionEngine 协议（actor，§10.4-§10.5）
├── ParakeetModelCatalog.swift     # 内置模型清单 + ModelInfo/ModelStatus/QuantizationType（§10.3）
├── ParakeetModelDownloader.swift  # 自管 HF 下载 + 进度 + 断点续传 + 取消（§10.6）
└── ParakeetModelStore.swift       # 模型目录定位/发现/校验/删除（§10.3、§10.6）
```

> **装配铁律**：每新增/删除/重命名上述任一 `.swift` 文件后，必须重跑 `xcodegen generate`（见奠基铁律 #11）。FluidAudio 依赖（SPM 包 `FluidInference/FluidAudio` `from: "0.15.0"`，产品名 `FluidAudio`）在 `project.yml` 的 `packages:` 段声明、target 在 `dependencies:` 段引用。`import FluidAudio` 即用。

与原 Rust 版的差异：原 `parakeet_engine/` 下四个文件（`mod.rs`/`model.rs`/`parakeet_engine.rs`/`commands.rs`）中，`model.rs`（ONNX 封装与手写解码）与 `mod.rs`（再导出）在 Swift 版**不存在**（被 FluidAudio 取代）；`parakeet_engine.rs` 的门面职责并入 `ParakeetEngine.swift`，`commands.rs` 的命令/单例职责消解为 `actor` 方法 + `TranscriptionService` 持有实例。原项目「无任何 `_old`/`old_complex` 文件」的洁净性在 Swift 版同样保持（全新实现，无历史包袱）。

### 10.3 模型表示与文件布局

#### 10.3.1 一个 Parakeet 模型由什么组成（FluidAudio CoreML 形态）

原 ONNX 版每个模型是磁盘上一个目录，含三个 `.onnx`（encoder/decoder_joint/preprocessor）+ `vocab.txt`。**FluidAudio 版改为 CoreML**：每个模型同样是一个目录，但内容是 FluidAudio 约定的 **3 个 CoreML 编译产物（`.mlmodelc`）** + 配置/词表元数据，由 `AsrModels` 自管发现与加载。复刻者**不应**再假设具体 ONNX 文件名（`encoder-model.int8.onnx` 等），而应：

- **优先路径（推荐）**：直接用 FluidAudio 的 `AsrModels.downloadAndLoad(version:)` 让它自管下载到默认缓存（`~/Library/Application Support/FluidAudio/` 或其约定目录）。这条路径**无下载百分比回调**（FluidAudio 未公开，奠基 §4.2 进度坑）。
- **进度路径（本应用采用，§10.6）**：用 `swift-huggingface` 自己下载该模型仓库的 CoreML 文件（带精确进度），落到本应用自管的 models 目录，再用 `AsrModels.load(from: localURL)` 从本地加载；配合 `DownloadUtils.enforceOffline = true` 阻止 FluidAudio 再去联网。

无论哪条路径，模型最终位于 `<app data>/models/parakeet/<model_name>/`（与原 Rust 版「`<app_data_dir>/models/parakeet/<model_name>/`」布局一致，保留 `parakeet` 子目录约定，见 §10.5）。

> **保留「模型版本/语言」概念**：FluidAudio 用 `AsrModels.ModelVersion`（`.v3` / `.v2`）区分版本，这正对应原项目的两条内置模型。语言能力的差异是本章保留的业务规则：
> - **`.v3`（多语言）**：`parakeet-tdt-0.6b-v3`，支持多语言（含欧洲语言），是默认。
> - **`.v2`（英语）**：`parakeet-tdt-0.6b-v2`，仅英语，作为「上一版/英语专用」备选。
>
> （原 ONNX 版的 int8/fp32 量化区分在 CoreML 形态下不再由本应用选择——FluidAudio 模型自带量化策略并跑 ANE，故本章删去 `QuantizationType` 的「选择」语义，仅在 `ModelInfo` 里保留一个展示用字段以兼容 UI，见下。）

#### 10.3.2 内置模型清单（`ParakeetModelCatalog`，照抄元数据语义）

保留原 `discover_models` 的「两条内置模型配置、数组顺序即列表顺序」结构。Swift 版以一个静态清单表示（速度/描述文案照搬语义，把「int8 量化」措辞改为「CoreML/ANE」以符合新栈）：

```swift
enum ParakeetModelVersion: String, Codable, Sendable {
    case v3   // 多语言
    case v2   // 英语
    /// 映射到 FluidAudio 的 AsrModels.ModelVersion
    var fluidVersion: AsrModels.ModelVersion { self == .v3 ? .v3 : .v2 }
}

/// 与原 ModelInfo 对齐（path/size/speed/status/description 语义保留）。
struct ParakeetModelInfo: Codable, Sendable, Identifiable {
    var id: String { name }
    var name: String                 // "parakeet-tdt-0.6b-v3" / "...-v2"
    var version: ParakeetModelVersion
    var path: URL                    // 本地模型目录
    var sizeMB: UInt32               // 近似体积（用于进度权重 + Corrupted 阈值）
    var speed: String                // 性能描述文案
    var status: ParakeetModelStatus
    var description: String
}

/// 内置清单（顺序即 UI 列表顺序，照搬原数组顺序：v3 在前）。
static let catalog: [(name: String, version: ParakeetModelVersion, sizeMB: UInt32, speed: String, description: String)] = [
    ("parakeet-tdt-0.6b-v3", .v3, 670, "Ultra Fast (v3)",
     "Real time 120-190x on Apple Silicon (ANE), latest multilingual version"),
    ("parakeet-tdt-0.6b-v2", .v2, 661, "Fast (v2)",
     "Previous English-only version, good balance of speed and accuracy"),
]
```

> 注意：原前端 `lib/parakeet.ts` 里有一个 Rust `discover_models` 未列出的 `parakeet-tdt-0.6b-v3-fp32` 纯展示条目——Swift 版不保留它（CoreML 无 fp32/int8 选择维度）。`sizeMB` 仍保留，用途有二：下载进度权重（§10.6）与 `Corrupted` 阈值（`expected_min_size = sizeMB * 1024 * 1024`，§10.6.2）。

#### 10.3.3 `ParakeetModelStatus`（状态机，键名/变体语义照抄）

原 Rust `ModelStatus` 枚举的 serde 形态（裸字符串 `Available`/`Missing`，带数据的 `Downloading{progress}`/`Error(String)`/`Corrupted{file_size, expected_min_size}`）是前后端契约。Swift 版无前端 TS 镜像，但**保留同一套状态机语义**用于 UI 渲染与 `ValueObservation` 驱动：

```swift
enum ParakeetModelStatus: Codable, Sendable, Equatable {
    case available
    case missing
    case downloading(progress: UInt8)                      // 0...100
    case error(String)
    case corrupted(fileSize: UInt64, expectedMinSize: UInt64)
}
```

状态转移与原一致：`Downloading` 优先于磁盘判定（下载中即使磁盘有残件也显示下载中，进度由事件更新）；磁盘文件齐全且校验通过→`available`；齐全但校验不过→`corrupted`；缺文件或目录不存在→`missing`；下载/加载报错→`error`。

### 10.4 引擎门面：`ParakeetEngine` 实现 `TranscriptionEngine`

`ParakeetEngine` 是一个 `actor`（串行化访问，避免并发进同一 CoreML 推理上下文，奠基 §2.1/§2.6），实现 §9 的统一协议。协议形状（奠基 §1.6，此处只给本引擎实现要点）：

```swift
actor ParakeetEngine: TranscriptionEngine {
    // —— TranscriptionEngine 协议成员 ——
    nonisolated let id = "parakeet"
    nonisolated let isLocal = true

    func loadModel(_ name: String?) async throws       // name 为 nil 时走 validateModelReady 选择
    func transcribe(_ samples: [Float],
                    language: String?,
                    task: TranscriptionTask) async throws -> [TranscriptSegment]
    func stream(...) -> AsyncThrowingStream<TranscriptSegment, Error>   // 见 §10.4.3

    // —— 内部状态 ——
    private let store: ParakeetModelStore               // 目录/发现/校验/删除
    private let downloader: ParakeetModelDownloader     // 自管 HF 下载 + 进度
    private var asr: AsrManager?                         // FluidAudio 推理管理器（非 Sendable，被 actor 隔离）
    private var loadedModelName: String?
}
```

> 与原 `ParakeetModel` + `ParakeetEngine` 双层结构（model.rs 装张量、parakeet_engine.rs 装门面）相比，Swift 版坍缩为单层：`AsrManager`（FluidAudio）直接充当原 `ParakeetModel` 的角色，`ParakeetEngine` 充当原门面。原 `Arc<RwLock<Option<ParakeetModel>>>` 等共享状态全部由 `actor` 隔离（`asr` 持有当前模型，`loadedModelName` 记当前模型名），无需显式锁。

#### 10.4.1 `loadModel` / `unloadModel` / `getCurrentModel` / `isModelLoaded`

照搬原 `load_model`/`unload_model`/`get_current_model`/`is_model_loaded` 的语义（奠基 §1.6 `..._load_model` 等映射），底层换 FluidAudio：

```swift
func loadModel(_ name: String?) async throws {
    let modelName = try await name ?? validateModelReady()   // nil → 自动选择（§10.4.2）
    if loadedModelName == modelName, asr != nil { return }    // 已加载同名 → 跳过（原「同名跳过」语义）

    let info = try store.info(for: modelName)                 // 不在清单 → throw ParakeetEngineError.modelNotFound
    switch info.status {
    case .available:
        unloadModel()                                          // 先卸旧（释放上一个 AsrManager → 释放 CoreML 资源）
        // 优先从本地目录加载（已自管下载到 info.path）；DownloadUtils.enforceOffline 阻断联网
        let models: AsrModels = try await AsrModels.load(from: info.path)
        let manager = AsrManager(config: .default)
        try await manager.configure(models: models)
        self.asr = manager
        self.loadedModelName = modelName
    case .missing:    throw ParakeetEngineError.modelNotFound(modelName)
    case .downloading: throw ParakeetEngineError.other("Model is downloading")
    case .error(let m): throw ParakeetEngineError.other(m)
    case .corrupted:  throw ParakeetEngineError.other("Model is corrupted; re-download required")
    }
}

func unloadModel() {                       // 返回值原为 bool；Swift 版若需可返回 asr != nil
    asr = nil                              // 置 nil → ARC 释放 AsrManager 与底层 CoreML（对应原 Drop 释放 ORT session）
    loadedModelName = nil
}

func getCurrentModel() -> String? { loadedModelName }
func isModelLoaded() -> Bool { asr != nil }
```

> **首启/OS 升级后 prewarm**：FluidAudio 的 `AsrModels.load` / `AsrManager.configure` 内部会做 Core ML specialization；与 WhisperKit 的 `prewarm:true` 同理（奠基铁律 #5），首次转录前最好先触发一次空/极短样本的 `transcribe` 暖机，避免首段卡顿。若 FluidAudio 暴露 prewarm 选项则优先用之（**待 Xcode 实测确认 API**）。

#### 10.4.2 `validateModelReady`（模型就绪校验 + 自动选择，业务规则照抄）

对应原 `parakeet_validate_model_ready` 与内部 `parakeet_validate_model_ready_with_config` 的合并语义（奠基 §1.6 `..._validate_model_ready`）。供 `TranscriptionService` 在「按 `transcript_settings` 配置准备模型」时调用：

```swift
func validateModelReady() async throws -> String {
    if let loaded = loadedModelName { return loaded }          // 已加载直接返回

    // 读 transcript_settings（§3.1）：provider=="parakeet" 且 model 非空 → 优先尝试该 model
    if let configured = await settings.transcriptConfig().parakeetModel,
       store.isAvailable(configured) {
        try await loadModel(configured)
        return configured
    }
    // 回退：首个「可用」模型；按 catalog 顺序（v3 在前），原「优先 Int8」语义在 CoreML 下退化为「按清单顺序取首个 Available」
    let models = try await discoverModels()
    guard let first = models.first(where: { $0.status == .available }) else {
        throw ParakeetEngineError.modelNotFound("no available parakeet model")
    }
    try await loadModel(first.name)
    return first.name
}
```

边界：原「优先 Int8」在 CoreML 形态下无 int8/fp32 之分，退化为「按 catalog 顺序（v3、v2）取首个 `available`」。`provider` 默认值 `DEFAULT_PARAKEET_MODEL = "parakeet-tdt-0.6b-v3"`（原常量去掉 `-int8` 后缀，见 §10.7）。

#### 10.4.3 `transcribe`（顶层转录，映射 ASRResult → TranscriptSegment）

原 `transcribe_audio(audio_data: Vec<f32>) -> Result<String>` **只返回文本**（丢弃 timestamps/tokens）。Swift 版需对齐 §9 统一输出 `[TranscriptSegment]`（携带回放同步时间戳），故**保留并利用** FluidAudio 的结构化结果：

```swift
func transcribe(_ samples: [Float],
                language: String?,
                task: TranscriptionTask) async throws -> [TranscriptSegment] {
    guard let asr else { throw ParakeetEngineError.modelNotLoaded }   // 原「No Parakeet model loaded」
    // 估算时长打 debug 日志（原 len/16000.0；样本默认按 16kHz 单声道解释）
    logger.debug("Parakeet transcribe \(Double(samples.count)/16000.0, format: .fixed(precision: 2))s")

    // source 区分两路混音来源（mic/system）；调用方据 chunk.deviceType 传入（见下）
    let result: ASRResult = try await asr.transcribe(samples, source: .system)
    return Self.map(result)
}

/// ASRResult → [TranscriptSegment]（对齐 §3.2 / 奠基 §1.6）
static func map(_ r: ASRResult) -> [TranscriptSegment] {
    // FluidAudio 一次 transcribe 返回整段 text；若有 tokenTimings 可切更细的段，
    // 基线按「整段一个 TranscriptSegment」处理，时间戳取首尾 token timing。
    let start = r.tokenTimings?.first?.startTime ?? 0
    let end   = r.tokenTimings?.last?.endTime ?? Double(r.duration)
    return [TranscriptSegment(
        text: r.text,
        audioStartTime: start,        // 回放同步（§1.3 洞见 2）
        audioEndTime: end,
        duration: end - start,
        speaker: nil,                 // 由调用方按来源填 "mic"/"system"（§9 统一）
        confidence: r.confidence      // 原 ONNX 路径不带置信度；FluidAudio 提供，保留
    )]
}
```

要点与边界：
- **`source` 参数**：FluidAudio 的 `transcribe(_:source:)` 接 `.system` / `.microphone`（奠基 §4.2），用于其内部对不同来源的处理。MyMeeting 的录音是双路混音（§6），转录时按片段的 `deviceType`（§5 `AudioChunk.deviceType`）映射：`microphone → .microphone`，`system → .system`。基线若只对混音后单流转录，统一用 `.system`。
- **置信度**：原 Parakeet ONNX 路径「不带置信度」（§13.8 录音/导入流程注），Swift 版因 FluidAudio 提供 `ASRResult.confidence`，**保留**填入 `TranscriptSegment.confidence`（这是相对原版的能力增益，不破坏契约——`confidence` 在 §3.2 是可选语义）。
- **空结果**：原 `recognize_batch` 为空时报「No transcription result returned」、`decode_sequence` 解出零 token（全 blank，音频太短/能量太低）时只记 debug。Swift 版若 `r.text` 为空字符串，返回空 `[]`（不抛错，让上层当作静音段跳过），与「VAD 已过滤静音、偶有空段」语义一致。
- **采样率**：输入按 **16 kHz 单声道 Float32** 解释（与 §5/§6 重采样输出一致）；FluidAudio 也接 `URL`（自动转码）与 `AVAudioPCMBuffer`，但本应用统一喂 `[Float]`。

#### 10.4.4 `stream`（实时流式）

§9 协议要求 `stream(...) -> AsyncThrowingStream<TranscriptSegment, Error>`。Parakeet 的实时方案（奠基 §4.2）：
- **基线**：录音路径经 §6 VAD 切出语音片段后，逐段 `await transcribe(_:source:)`，把结果段灌进 `AsyncThrowingStream.Continuation`（与 Whisper 的「VAD 段 → transcribe」一致）。
- **进阶（可选）**：FluidAudio 的 `SlidingWindowAsrManager`（TDT 滑窗）或 Parakeet EOU 120m 真流式（**仅英语**）做更低延迟的 partial/final。基线不强制，进阶路径**待 Xcode 实测确认 API 形态**。

### 10.5 模型目录定位（`ParakeetModelStore`）

照搬原 `new_with_models_dir` 的目录规则（去掉跨平台/debug-release 分叉，统一到 macOS app 约定）：

- **models 根目录** = `Application Support/<bundleID>/models/`（与 GRDB 库、其他模型同级，奠基 §3.1 路径约定）。原 Rust 版 release 走 `dirs::data_dir()/Meetily/models/parakeet`、debug 走 `current_dir/models/parakeet`——Swift 版统一用 `FileManager.default.url(for: .applicationSupportDirectory, ...)`，**不分 debug/release**。
- **Parakeet 子目录** = `models/parakeet/`（保留原「Parakeet 模型都放在 `parakeet` 子目录」约定）。
- **单个模型目录** = `models/parakeet/<model_name>/`。
- 目录不存在则 `FileManager.createDirectory(withIntermediateDirectories: true)`，记一行 info 日志。

```swift
struct ParakeetModelStore: Sendable {
    let parakeetDir: URL                // .../models/parakeet
    func modelDir(_ name: String) -> URL { parakeetDir.appendingPathComponent(name) }
    func modelsDirectory() -> URL { parakeetDir }          // 原 get_models_directory
    func info(for name: String) throws -> ParakeetModelInfo
    func isAvailable(_ name: String) -> Bool
    func discoverModels() async -> [ParakeetModelInfo]     // §10.6.x
    func deleteModel(_ name: String) throws -> String      // 原 delete_model
}
```

> 原 `open_parakeet_models_folder`（在系统文件管理器打开 `MODELS_DIR/parakeet`）→ Swift `NSWorkspace.shared.activateFileViewerSelecting([parakeetDir])` 或 `NSWorkspace.shared.open(parakeetDir)`（去掉 Windows `explorer`/Linux `xdg-open` 分支）。

`deleteModel(name)` 语义照抄：仅允许删除 `corrupted` 或 `available` 状态的模型（其它状态报错）；删整个模型目录（`FileManager.removeItem`），把该模型缓存 status 改 `missing`，返回成功消息字符串。

### 10.6 模型发现、校验、下载与进度（核心算法）

#### 10.6.1 `discoverModels`（发现并刷新状态，照抄判定顺序）

对 `catalog`（§10.3.2）每条配置，按原 `discover_models` 的判定顺序定 status：

1. 若该模型名在「正在下载集合」`activeDownloads` 中 → `.downloading(progress: 0)`（**下载中优先于磁盘判定**，真实进度由下载任务更新）。
2. 否则若模型目录 `modelDir(name)` 存在 → 检查 FluidAudio 约定的必需文件是否齐全（3 个 `.mlmodelc` 产物 + 配置/词表，**具体清单以 FluidAudio 仓库实际文件为准、待 Xcode 实测**）：
   - 齐全 → 调 `validateModelDirectory`：通过为 `.available`；不通过则累加现有文件大小，记 `.corrupted(fileSize:, expectedMinSize: sizeMB*1024*1024)`。
   - 缺文件 → `.missing`。
3. 目录不存在 → `.missing`。

最后构造 `ParakeetModelInfo` 列表，并刷新内部缓存（清空后按 name 重填）。

> 与原 ONNX 版的差异：原版按量化类型（Int8/FP32）确定必需文件名清单（`encoder-model.int8.onnx` 等）。CoreML 版**不再按量化分**，必需文件清单由 FluidAudio 决定。复刻者实现时优先调用 FluidAudio 自带的「模型完整性检查」API（若有），否则按其下载产物目录结构自检（**待实测**）。

#### 10.6.2 `validateModelDirectory`（完整性校验，魔法阈值语义保留）

原 ONNX 版有一套精确的「最小字节数」阈值（允许约 90% 偏差，拦截「半截下载」导致加载崩溃），如 `encoder-model.int8.onnx >= 580_000_000` 等。CoreML 文件结构不同，**精确字节阈值不可直接照搬**，但保留「按文件最小尺寸拦截残缺下载」的算法语义：

- 对 FluidAudio 模型目录的每个关键产物，校验其字节数不小于该产物期望大小的约 **89%（0.89 容差）**（原 Rust 阈值用的就是 ~89% 这个比例）。
- 期望大小来源：优先用 §10.6 下载时记录的「期望文件大小表」（HF 仓库元数据 / 下载得到的 Content-Length），无则用 `sizeMB` 兜底整体校验。
- 任一关键文件缺失或小于阈值 → 校验失败（上层记 `.corrupted`）。

> **需人工确认点**：CoreML 各 `.mlmodelc` 子产物的具体期望字节数需 Xcode 实测 FluidAudio v0.15.0 实际下载产物后填表。在拿到实测值前，可先用「目录总大小 >= `sizeMB * 1024 * 1024 * 0.89`」做粗校验。

`cleanIncompleteModelDirectory`（原 `clean_incomplete_model_directory`）语义照抄：目录不存在直接 OK；存在则先 `validateModelDirectory`，通过则不动；不通过则遍历目录删掉所有普通文件（逐个删，删失败只 warn 不中断），记删除计数。**下载前调用它**，避免在残缺文件上续传出错。

#### 10.6.3 下载策略：`swift-huggingface` 自管 + `enforceOffline`

FluidAudio 的 `AsrModels.downloadAndLoad(version:)` 能自动下载，但**未公开下载百分比**（奠基 §4.2 进度坑）。为了驱动 UI 进度条（与 Whisper/Ollama/built-in 一致的下载体验），本应用采用「自管下载」路径：

1. 用 `swift-huggingface`（`HuggingFace`，包 `huggingface/swift-huggingface` v0.9.0）从对应 HF 仓库下载该模型的 CoreML 文件，带精确进度（`Progress.fractionCompleted`），落到 `modelDir(name)`。
2. 下载完成后设 `DownloadUtils.enforceOffline = true`（FluidAudio 的离线开关），阻止 FluidAudio 再去联网。
3. `loadModel` 时用 `AsrModels.load(from: modelDir(name))` 从本地加载（§10.4.1）。

**HF 仓库源（保留原「按版本选源」语义，换成 HF repo id）**：原 ONNX 版按模型名含 `-v2-` 选 `huggingface.co/istupakov/parakeet-tdt-0.6b-v2-onnx`、否则用自托管 `meetily.towardsgeneralintelligence.com/.../v3-onnx`。CoreML 版改用 FluidAudio 发布的 CoreML 仓库：

```
v3（多语言）: FluidInference 的 parakeet-tdt-0.6b-v3 CoreML 仓库（repo id 以 FluidAudio v0.15.0 默认下载源为准，待实测）
v2（英语）  : 对应的 v2 CoreML 仓库
```

> **需人工确认点**：CoreML 模型的确切 HF repo id 与文件名清单，应以 FluidAudio v0.15.0 `AsrModels` 内部默认下载源为准（运行一次 `downloadAndLoad` 观察其落盘的 repo/文件，或读 FluidAudio 源码常量）。原自托管 `meetily.towardsgeneralintelligence.com` 镜像不复刻。

#### 10.6.4 下载进度权重（近似文件大小，语义保留）

原 ONNX 版用一张「近似文件大小表」算进度权重（`total_size_bytes = 待下载文件大小之和`，进度 = 累计已下载 / 总字节）。CoreML 文件不同，**权重表需按实测的 `.mlmodelc` 产物大小重建**。算法不变：

```
total_bytes = Σ(各待下载 CoreML 文件期望大小)
percent     = min((downloaded_bytes / total_bytes) * 100, 100)   // 取整为 UInt8
```

`DownloadProgress` 结构保留原字段语义（用于进度事件/UI）：

```swift
struct ParakeetDownloadProgress: Sendable {
    var downloadedBytes: UInt64
    var totalBytes: UInt64
    var downloadedMB: Double          // bytes / (1024*1024)
    var totalMB: Double
    var speedMbps: Double             // 区间字节 / 区间秒数（区间过短退化为整体平均）
    var percent: UInt8                // min((downloaded/total)*100, 100)；total==0 时为 0
}
```

#### 10.6.5 下载流程（要点 + 边界，照搬语义）

原 `download_model_detailed` 的核心算法保留如下语义（实现载体从 `reqwest` 流式换成 `swift-huggingface` 的下载器或 `URLSession` download；若用 `swift-huggingface` 的高层 API，部分续传/超时细节由其内部承担，需实测其能力）：

1. **并发保护**：若 `activeDownloads` 已含该模型名 → 报「Download already in progress」；否则插入集合，清空该模型的 `cancelDownloadFlag`。
2. 取 `ParakeetModelInfo`（不在清单则从 `activeDownloads` 移除并报错）；把缓存 status 置 `.downloading(progress: 0)`。
3. 创建模型目录；调 `cleanIncompleteModelDirectory` 清残缺（失败仅 warn）。
4. **断点续传**：遍历待下载文件，已存在文件按 `min(file_size, expected_size)` 累加到初始 `downloaded`；已存在且 `existing_size >= expected*0.99`（1% 容差）则跳过该文件；否则用 `Range: bytes={existing}-` 续传（若下载器支持）。
5. **进度上报节流**：每变化 1% 或每 500ms 或文件刚下完 时上报一次；整体百分比循环内 `min(99)` 截断，末尾补 100%；每次上报同步更新缓存 status 的 `progress`。
6. **取消**：每个数据块前检查 `cancelDownloadFlag`（命中则停止、保留残件供续传、移出 `activeDownloads`，报「Download cancelled by user」）。用 `Task` 取消（`task.cancel()` + `try Task.checkCancellation()`，奠基 §2.1）实现。
7. **超时**：每次读块套 30 秒超时（`URLSession` 配 `timeoutIntervalForRequest`，或自加 `Task` 超时），超时则停止、status 改回 `.missing`、报「Download timeout」。
8. 全部文件完成后：补一条 100% 进度；缓存 status 置 `.available` 并刷新 `path`；从 `activeDownloads` 移除；清 `cancelDownloadFlag`；记完成日志。

`cancelDownload(name)` 命令语义照抄（保留原文那处「差异点」注释）：设置 `cancelDownloadFlag = name`；从 `activeDownloads` 移除；缓存 status 改 `.missing`；`await Task.sleep(.milliseconds(100))` 给下载循环退出时间；最后**删除整个模型目录**。注意原文已指出的差异：下载循环内取消「保留残件供续传」，但 `cancelDownload` 命令随后会删目录——**复刻者照此实现为准**（循环内保留、命令删目录）。

> 若改用 `swift-huggingface` 的高层 `downloadSnapshot(...progressHandler:)`，则续传/超时/分块取消的细粒度可能由其封装，复刻者需用其 `progressHandler`（绑 `percent`）+ `Task` 取消即可满足上述语义；**节流/速度计算仍按本应用逻辑做**。

### 10.7 命令层语义 → `ParakeetEngine` 方法（映射表，照搬行为）

原 Rust 版 14 个 Tauri 命令 + 全局 `static PARAKEET_ENGINE: Mutex<Option<Arc<ParakeetEngine>>>` 单例，在 Swift 版**全部消解为 `actor ParakeetEngine` 的方法**（无命令字符串、无全局单例、无「短临界区 clone Arc 再 await」模式——`actor` 天然串行化）。`TranscriptionService` 持有一个 `ParakeetEngine` 实例并在需要时调用（奠基 §1.6 「Parakeet 引擎 → `ParakeetEngine` (actor)」）。映射：

| 原 Tauri 命令 | Swift `ParakeetEngine` 方法 | 行为（照搬语义） |
|---|---|---|
| `parakeet_init` | （无需）`init` / 惰性 `loadModel` | 原幂等初始化全局单例；Swift 由 `TranscriptionService` 构造实例，无独立 init 命令 |
| `parakeet_get_available_models` | `discoverModels() -> [ParakeetModelInfo]` | 发现并刷新 |
| `parakeet_load_model` | `loadModel(_:)` | 加载；加载开始/成功/失败经 `@Observable`/`AsyncStream` 通知（替代原 `parakeet-model-loading-started/-completed/-failed` 事件） |
| `parakeet_get_current_model` | `getCurrentModel() -> String?` | 当前模型名 |
| `parakeet_is_model_loaded` | `isModelLoaded() -> Bool` | 是否已加载 |
| `parakeet_has_available_models` | `hasAvailableModels() -> Bool` | discover 后是否存在 `.available`；**引擎未就绪时返回 `false`**（原「未初始化返回 Ok(false)」语义） |
| `parakeet_validate_model_ready` | `validateModelReady() -> String` | 已加载返回当前名；否则按配置/清单选首个可用加载（§10.4.2） |
| `parakeet_transcribe_audio` | `transcribe(_:language:task:) -> [TranscriptSegment]` | 原只返文本，Swift 返结构化段（§10.4.3） |
| `parakeet_get_models_directory` | `store.modelsDirectory() -> URL` | models 目录 |
| `parakeet_download_model` | `downloadModel(_:) async throws` | 下载 + 进度流（§10.6） |
| `parakeet_retry_download` | `retryDownload(_:) async throws` | **防御式清状态**后转调 `downloadModel`（见下） |
| `parakeet_cancel_download` | `cancelDownload(_:)` | 取消 + 发一条 `.cancelled` 语义的进度更新 |
| `parakeet_delete_corrupted_model` | `store.deleteModel(_:) -> String` | 删模型（仅 corrupted/available） |
| `open_parakeet_models_folder` | `store.openModelsFolder()`（`NSWorkspace`） | 在 Finder 打开 parakeet 目录 |

**`retryDownload` 防御式重置**（照搬原 `parakeet_retry_download`）：先把该模型从 `activeDownloads` 强制移除、把缓存 status 强制改 `.missing`，再 `discoverModels()` 按磁盘刷新，最后转调 `downloadModel`。原 Rust 靠 `available_models`/`active_downloads` 的 `pub(crate)` 可见性做这件事；Swift 版因都在同一 `actor` 内，直接访问私有状态即可。

**`downloadModel` 内部**（照搬原 `parakeet_download_model`）：下载前先 `discoverModels()` 确保清单已填充（否则会「Model not found」）；下载中通过 `@Observable`/`AsyncStream` 推进度（替代原 `parakeet-model-download-progress` 事件，载荷字段对齐 §10.6.4 的 `ParakeetDownloadProgress` + `modelName` + `status`）；成功推完成、失败推错误（替代原 `-complete`/`-error` 事件）。原「成功后调 `update_tray_menu` 刷新托盘」**删除**（Swift 菜单栏用 `MenuBarExtra`，由 `@Observable` 状态自动驱动，无需手动刷新）。

**错误门面**（原 `ParakeetEngineError`，保留变体语义）：

```swift
enum ParakeetEngineError: Error {
    case modelNotLoaded                 // 转录时无模型
    case modelNotFound(String)          // 清单无此模型 / 模型缺失
    case transcriptionFailed(String)
    case downloadFailed(String)
    case io(Error)
    case other(String)
}
```

### 10.8 与统一转录接口 / provider 选择的对接

Parakeet 不走「旧 Whisper+VAD 通道」，而是按用户配置的 `provider` 在各流程里被选中（与原 §13.8 一致，载体换为 Swift 服务）：

- **provider 分发**：`TranscriptionService` 读 `transcript_settings.provider`（§3.1），等于 `"parakeet"` 时把转录请求路由到 `ParakeetEngine`（其余本地走 `whisper`/`qwen3-asr`/`canary`，云端走流式，见 §11/§12）。`provider == "parakeet"` 时**不需要任何 API key**（本地引擎；读写 API key 对 `"parakeet"` 提前返回——对齐原 `setting.rs` 行为）。
- **录音结束卸载**：录音停止后（§7），若当前 provider 为 `"parakeet"` 则调 `parakeetEngine.unloadModel()` 释放 CoreML 资源；其余 provider 卸各自引擎（对齐原 `recording_commands.rs` 的卸载分支）。
- **音频导入/重转录**（§8）：`useParakeet = (provider == "parakeet")`；为真时用 `ParakeetEngine` 对每个 VAD 切出的片段调 `transcribe(_:source:task:)`，整批结束后 `unloadModel()`（对齐原 `import.rs` 的 `unload_engine_after_batch`）。
- **持久化默认值**：`DEFAULT_PARAKEET_MODEL = "parakeet-tdt-0.6b-v3"`（原 `config.rs` 常量去掉 `-int8` 后缀）；引导流程（§21）中转录 provider 固定写 `"parakeet"`、模型用该默认值，并维护模型下载状态（`"downloaded" | "not_downloaded" | "downloading"`，对齐原 `onboarding.rs` 的 `model_status.parakeet`）。
- **附加能力（非基线必需）**：FluidAudio 同包的 VAD（§6 已复用）与 diarization（`OfflineDiarizerManager` 等）可在选 Parakeet 时顺带启用说话人区分（填 `TranscriptSegment.speaker`，§3.2），但基线仍按「每段携带 `'mic'`/`'system'` 来源标记」（§1.1 speaker 语义），diarization 为可选增强。

### 10.9 与 Whisper 引擎的能力差异

保留原 §13.9 对照表的核心信息，技术栈换为 Swift 原生（删去 GPU feature 矩阵、whisper.cpp/ONNX 行）：

| 维度 | Whisper 引擎（§9） | Parakeet 引擎（本章） |
|---|---|---|
| 推理后端 | WhisperKit（CoreML，encoder/decoder→ANE，mel→GPU） | FluidAudio（CoreML，ANE） |
| 速度 | 通用、可高精度 | **极快，120–190× 实时**（主打速度） |
| 模型形态 | 单个 CoreML 包（模型名即编码大小，如 `_626MB`） | 一个目录含 3 个 `.mlmodelc`（FluidAudio 自管） |
| 模型选择维度 | 编码大小（tiny…large-v3） | 版本/语言（`.v3` 多语言 / `.v2` 英语） |
| 解码 | WhisperKit 内置 | FluidAudio 内置 TDT 解码（原手写贪心循环已废弃） |
| 语言强项 | 多语言、`task:.translate` 翻译 | **英语/欧洲语言强**，`.v3` 多语言 |
| API key | 本地无需（云端 provider 才需） | 本地无需 |
| 内部产物 | `[TranscriptionResult]`（段 + 词级时间戳 + 置信度） | `ASRResult`（text + confidence + duration + `tokenTimings`） |
| 附加能力 | 同包 SpeakerKit（可选说话人区分） | 同包 VAD（已用）+ diarization（可选说话人区分） |
| 统一输出 | `[TranscriptSegment]`（§9） | `[TranscriptSegment]`（§9，本章 §10.4.3 映射） |

**复刻要点**：两套本地引擎都实现 §9 的 `TranscriptionEngine` 协议、对齐到统一 `TranscriptSegment`、各用 `actor` 串行化，使上层（录音 §7、导入 §8、引导 §21、`TranscriptionService`）仅凭 `transcript_settings.provider` 字段即可在二者间切换。Parakeet **不再有「仅 CPU」限制**（原 ONNX 时代的能力短板被 FluidAudio CoreML/ANE 消除），这是相对原版的核心升级；同时**不引入任何裸 ONNX/`ort` 依赖**。
