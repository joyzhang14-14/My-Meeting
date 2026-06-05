# Meetily · Swift 原生复刻规格说明（Replication Spec · Swift Edition）

> 本文档是一份**面向 AI 编码代理的复刻规格**。它用自然语言 + Swift 伪代码 + JSON/SQL 完整描述了 **Meetily**（隐私优先、全本地的 AI 会议记录助手）每一个子系统，目标是：把整篇文档作为 prompt 交给一个 Claude Code 实例后，它能据此从零 **1:1 复刻**出一个功能等价的 **macOS 原生 Swift 应用**，无需再读任何原始仓库。
>
> 本规格是原"Tauri/Rust + Next.js + FastAPI"三层实现的**纯 Swift 单进程原生重写版**。所有跨平台（Windows/Linux）、Docker、whisper.cpp/ONNX C 绑定、HTTP 后端、Tauri IPC 等内容已被替换为 macOS 原生等价物。**目标平台唯一**：macOS 26 (Tahoe) + Apple Silicon。

---

## 0. 如何使用本文档（给执行复刻的 Claude Code 实例）

**你的任务**：阅读本规格，用 Swift/SwiftUI 重建 Meetily 桌面应用。本规格是「行为契约 + 结构蓝图」，不是源码拷贝——你需要根据描述**自己写出 Swift 实现代码**。

**阅读约定**：
- 全文用**简体中文**写说明，但所有**标识符、文件路径、类型/方法名、依赖包名与版本、配置键、JSON、SQL、SwiftUI 修饰符**一律是英文原样，请严格照搬这些"硬事实"。
- 代码块（fenced code block）里的内容分两类：
  1. **可照抄类**——SQL DDL、JSON 契约、依赖清单、Info.plist/entitlements 键、模型类型定义。这些是项目的真实契约，必须逐字复现。
  2. **示意类**——类型/方法/服务的**签名形态**（参数名+类型+返回类型，不含函数体）、算法**伪代码**、目录树。这些描述"形状与逻辑"，你据此写出真正的实现。
- 凡正文出现"签名形态"字样，表示给出的是接口形状而非实现，函数体需你自己实现。

**Swift 版复刻铁律（必须原样遵守，切勿"顺手优化")**：

1. **GRDB `arguments:` 一律用字典命名参数，绝不用数组字面量。** SQL 用 `:name` 占位，参数传 `["name": value]`（或 `StatementArguments(["name": value])`）。**禁止**写 `arguments: [value1, value2]` 这种位置数组形式。原因：数组形式经 `[any DatabaseValueConvertible]` 隐式 existential 转换，会偶发触发 Swift runtime `_getWitnessTable` 死循环（实测可卡死整个数据库队列）。这是硬性约定，全项目统一。
2. **GRDB 数据库方法不可重入。** 绝不在 `dbPool.write { db in ... }` / `dbPool.read { db in ... }` 闭包内部再调用 `dbPool.write/read`——这会触发 `Fatal error: Database methods are not reentrant`。闭包内已持有 `db`，所有操作用这个 `db` 完成。
3. **系统音频默认走 ScreenCaptureKit**，Core Audio process tap 仅作可切换的备选后端。原因：macOS 26.x 上 process tap 对部分会议类 App 有"运行几分钟后采样变全零""对 Teams 等恒静音"的报告，且无公开权限请求 API。SCK 在系统混音层捕获，更稳。
4. **WhisperKit 包已改名。** 依赖是 `argmaxinc/argmax-oss-swift`（旧名 `WhisperKit`），用 `from: "1.0.0"`，`import WhisperKit`（产品名仍叫 WhisperKit）。`TranscriptionResult` 是 `class` 不是 struct，转录方法返回 `[TranscriptionResult]`。
5. **首启 / OS 升级后必须 `prewarm` CoreML 模型**（WhisperKit `prewarm: true`），否则首次转录会有 Core ML specialization 卡顿。
6. **MLX 仅支持 Apple Silicon。** 本项目目标即 Apple Silicon，不写任何 Intel 回退分支。
7. **Float32 PCM 落盘用 CAF 容器，不要写进 WAV**（Core Audio 限制）；要 WAV 则写 Int16。
8. **摘要结构化 JSON 的键名（PascalCase 的 `MeetingName`/`SessionSummary`/`People` 等）大小写拼写不可改**——聚合逻辑与 UI 按精确键名匹配。`Block.type` 只能是 `'text'|'bullet'|'heading1'|'heading2'` 四值之一。
9. **模板文件名 `psychatric_session.json` 拼写就是缺一个 i**（`psychatric`），代码引用与之一致，不要"修正"成 `psychiatric`。
10. **非沙盒分发**：本应用走 Developer ID + Hardened Runtime + 公证（notarization），**不开 App Sandbox**。因此可用 `Foundation.Process` 代启动 `ollama serve`、可灵活选择系统音频后端。
11. **XcodeGen 工作流**：项目用 `project.yml` + `xcodegen generate` 生成 `.xcodeproj`。**每次新增/删除/重命名 `.swift` 文件或改 `project.yml` 后，必须重跑 `xcodegen generate`**，否则编译看不到改动。`.xcodeproj` 与 `CLAUDE.md` 均加入 `.gitignore`（见 §2 与项目根 CLAUDE.md）。

**建议复刻顺序**（详见 §1.7）：脚手架 → GRDB 数据层 → 音频系统 → 转录引擎 → SwiftUI 实时闭环 → LLM/摘要 → 通知/分析/引导/导入 → 打包与更新。

---

## 1. 项目总览与系统架构

### 1.1 产品定位与核心能力

Meetily（包标识 `com.meetily.ai`，版本 `0.3.0`，MIT）是一个**隐私优先（privacy-first）的本地 AI 会议记录助手**：所有处理在本机完成，音频与文字不上云（除非用户主动选择云端摘要 provider）。

核心能力（每项后续都有专门章节）：

- **录音（recording）**：同时捕获麦克风与系统音频（扬声器输出），做专业级混音——基于 RMS 的 ducking（自动压低）与防削波，落盘为可回放音频文件。
- **实时转录（transcription，多引擎可切换）**：本地引擎——**WhisperKit**（CoreML/ANE）、**Parakeet**（FluidAudio，CoreML/ANE，120-190× 实时）、**Qwen3-ASR**（MLX，中英多语言）、**Canary-Qwen-2.5B**（NVIDIA，英语，落地方式见 §11）；云端流式引擎——**ElevenLabs Scribe v2 Realtime**、**AssemblyAI Universal-3 Pro Streaming**、**Deepgram**（均 WebSocket 流式）。配合 VAD 只把含语音片段送本地引擎。转录结果（统一 `TranscriptSegment`）通过 `AsyncStream` / `@Observable` 实时推给 UI。引擎由 `transcript_settings.provider` 选择。
- **AI 摘要（AI summary）**：把 transcript 交给 LLM 生成结构化会议纪要。支持 Ollama（本地）、Claude（Anthropic）、Groq、OpenRouter、OpenAI、任意 OpenAI 兼容端点；另有「built-in AI」用进程内 **MLX Swift** 跑可下载的本地小模型。
- **模型管理（model management）**：应用内列出/下载/删除 Whisper、Parakeet、Ollama、built-in 各类模型，显示进度、校验、取消、重试。
- **导入（import, Beta）**：导入已有音频文件离线转录。
- **重转录（re-transcription, Beta）**：对已录会议用不同模型/语言重新转录。
- **说话人（speaker）**：基线为单说话人 transcript，但每段携带 `speaker` 字段标记来源（`'mic'`/`'system'`）。可选用 WhisperKit 同包的 **SpeakerKit** 或 FluidAudio 的 diarization 做说话人区分（非基线必需）。
- **隐私本地化**：数据库、录音、transcript、模型全部存本地；分析（PostHog）默认带同意开关；通知尊重系统 Focus。

### 1.2 系统架构（单进程原生）

原项目是三层（Next.js UI ↔ Tauri/Rust 核心 ↔ 可选 FastAPI 后端）。**Swift 版坍缩为单一原生进程**：UI、业务逻辑、数据库、音频、转录、摘要全部在同一个 macOS app 进程内，用 Swift Concurrency（actor/async）而非 IPC/HTTP 通信。

```
┌──────────────────────────────────────────────────────────────────────────┐
│              单一 macOS 原生应用进程 (SwiftUI App, Apple Silicon)           │
│                                                                            │
│  ┌──────────────────────┐   @Observable / @Environment   ┌─────────────┐  │
│  │   SwiftUI 视图层       │ ◀──────── 绑定/读取 ─────────▶ │ @Observable │  │
│  │  - 录音控制/转录视图    │                                │  状态模型   │  │
│  │  - AI 摘要/富文本编辑   │   async 方法调用 / AsyncStream  │ (原各 Ctx)  │  │
│  │  - 设置/模型管理/引导   │ ◀──────── 事件流 ───────────  └──────┬──────┘  │
│  │  - 侧边栏/会议详情      │                                       │         │
│  └──────────────────────┘                                       ▼         │
│         ┌───────────────────────────────────────────────────────────────┐ │
│         │                     服务层 (actor / Sendable 服务)             │ │
│         │  AudioCapture (AVAudioEngine + ScreenCaptureKit/CoreAudio tap) │ │
│         │  AudioPipeline (vDSP 混音/ducking/limiter + FluidAudio VAD)    │ │
│         │  RecordingManager (编排/落盘 AVAudioFile/CAF + 崩溃恢复)        │ │
│         │  TranscriptionService (WhisperKit | FluidAudio Parakeet)       │ │
│         │  SummaryService (分块 + provider 分发 + 结构化 JSON 聚合)        │ │
│         │  LLM 客户端 (URLSession+SSE: Anthropic/Groq/OpenAI/OpenRouter/  │ │
│         │              Ollama) + 进程内 MLX (built-in AI)                │ │
│         │  Persistence (GRDB DatabasePool, 单一 SQLite 库)               │ │
│         │  Notifications (UserNotifications) / Analytics (PostHog)       │ │
│         └───────────────────────────────────────────────────────────────┘ │
│   设备/权限：Core Audio 设备枚举 + 热插拔；TCC 麦克风/屏幕录制权限          │
└──────────────────────────────────────────────────────────────────────────┘
                          │ (按用户配置可选)
                          ▼
   外部 LLM 提供商：Ollama(本地HTTP) │ Anthropic │ Groq │ OpenRouter │ OpenAI/兼容
```

要点：
- **没有独立后端进程、没有 HTTP 服务器、没有 Docker、没有 Tauri IPC、没有 sidecar 子进程**（built-in AI 改为进程内 MLX；Ollama 是用户侧本地 HTTP 服务，可由 app 检测/代启动）。
- 原"前端 Rust 命令（invoke）"→ Swift `async` 方法调用；原"Rust 事件（emit/listen）"→ `AsyncStream`/`AsyncSequence` 或 `@Observable` 属性变更。
- 原"两套独立数据库（前端 sqlx 库 + 后端 aiosqlite 库）"→ **合并为单一 GRDB SQLite 库**（schema 见 §3）。

### 1.3 端到端数据流（录音→转录→摘要）

```
1. 用户在 UI 选择 mic/system 设备并点录音
       │  await recordingManager.start(mic:system:meetingName:)
       ▼
2. AudioCaptureService 启动捕获
   - AVAudioEngine.installTap 捕获麦克风
   - SCStream(capturesAudio) 捕获系统音频（默认；可切 Core Audio tap）
       ▼
3. AudioPipeline：两条并行路径
   ┌─ 录音路径：对齐 50ms 窗口 → vDSP 混音 (RMS ducking/防削波)
   │            → RecordingManager 落盘音频(AVAudioFile/CAF) + checkpoints
   └─ 转录路径：FluidAudio Silero VAD 过滤静音 → 只把语音片段送转录引擎
       ▼
4. TranscriptionService (WhisperKit 或 FluidAudio Parakeet)
   - CoreML/ANE 本地推理；按 language preference 决定 transcribe/translate
       ▼
5. 通过 AsyncStream / @Observable 推送 TranscriptSegment{text, audioStartTime, audioEndTime, duration, speaker}
       ▼
6. SwiftUI TranscriptView 实时追加显示（虚拟化列表）
       ▼
7. 停止录音：await recordingManager.stop(savePath:)
   - 经 Persistence 写入 GRDB（meetings/transcripts 表）
       ▼
8. 生成摘要：await summaryService.process(text:provider:model:...)
   - 字符滑窗分块 → 逐块送 LLM（结构化 JSON）→ 聚合
       ▼
9. 摘要结果（SummaryResponse 结构化 JSON：People/SessionSummary/.../MeetingNotes）
   存 GRDB（summary_processes 表），UI 用 SwiftUI 富文本视图渲染并可编辑保存
```

两条复刻者必须保留的洞见：
1. **录音路径与转录路径分离的双路**：录音保留全量做专业混音；转录走 VAD 只保留语音。源自同一捕获流但目标不同。
2. **transcript 段携带录音相对时间戳**（`audioStartTime`/`audioEndTime`/`duration`），用于音频—文字回放同步（点文字跳到对应音频位置）。WhisperKit 的 `TranscriptionSegment.start/end/duration` 直接对应。

### 1.4 技术栈与版本总表（Swift）

所有版本取自 2026-06 联网核实的各仓库最新状态。`Package.swift`（或 Xcode Package Dependencies）依赖清单：

```
平台/工具链：
  最低部署目标 = macOS 26.0（Tahoe），arch = arm64 (Apple Silicon only)
  swift-tools-version = 6.0，Swift 6 严格并发
  Xcode = 26+（用 macOS 26 SDK）

核心依赖（SPM）：
  argmaxinc/argmax-oss-swift     from "1.0.0"   # WhisperKit 转录（产品名 WhisperKit；可选 SpeakerKit）
  FluidInference/FluidAudio      from "0.15.0"  # Parakeet TDT 转录 + Silero VAD（+可选 diarization）
  soniqo/speech-swift            exact "0.0.20" # Qwen3-ASR 本地转录（原 ivan-digital/qwen3-asr-swift 已改名/迁移到此；import Qwen3ASR；0.0.x 频繁变动需 pin 死，以 §11 实测为准）
  ml-explore/mlx-swift-lm        from "3.31.3"  # 本地 LLM 推理 (built-in AI) + Qwen3-ASR 依赖，产品 MLXLLM/MLXLMCommon/MLXHuggingFace
  # Canary-Qwen-2.5B 落地方式见 §11（进程内 MLX / 本地 mlx-audio server 二选一，由 §11 调研结论确定）
  # 云端流式转录（ElevenLabs Scribe v2 / AssemblyAI Universal-3 / Deepgram）= 纯 URLSessionWebSocketTask，无需 SPM 包（见 §12）
  petrukha-ivan/mlx-swift-structured  from "0.1.0"  # MLX 约束解码（保证结构化 JSON 合法），产品 MLXStructured
  huggingface/swift-huggingface  from "0.9.0"   # HF 模型下载（带精确进度），产品 HuggingFace
  huggingface/swift-transformers from "1.3.0"   # 分词器（MLX 依赖），产品 Tokenizers
  groue/GRDB.swift               from "7.11.0"  # SQLite 数据库（产品名 GRDB）
  sparkle-project/Sparkle        from "2.9.2"   # 自动更新（appcast + EdDSA）
  microsoft/onnxruntime-swift-package-manager  from "1.24.0"  # 仅当需要裸 Silero/Pyannote ONNX 时（FluidAudio 已封装，通常无需直接引）

系统框架（无需 SPM，import 即用）：
  SwiftUI / Observation                # UI + 状态
  AVFoundation (AVAudioEngine/AVAudioConverter/AVAudioFile/AVAssetReader)  # 麦克风/重采样/解码/落盘
  ScreenCaptureKit (SCStream)          # 系统音频捕获（默认后端）
  CoreAudio (AudioObject*/CATapDescription/AudioHardwareCreateProcessTap)  # 设备枚举/热插拔 + process tap 备选后端
  Accelerate (vDSP)                    # DSP：RMS/混音/ducking/limiter/重采样兜底
  UserNotifications                    # 通知
  Security (Keychain)                  # API key 安全存储
  CryptoKit                            # 模型校验 SHA256
  Foundation (URLSession)              # 云端 LLM HTTP + SSE + 下载

分析（可选）：
  PostHog/posthog-ios （Swift Package，macOS 兼容）# 埋点；或自写 URLSession 上报
```

被删除/无需的原依赖（不实现）：cpal、silero_rs、ebur128、nnnoiseless、symphonia、rubato、ringbuf、ort（裸）、whisper-rs、reqwest、tauri-*、Next.js/React/BlockNote/Tailwind、FastAPI/uvicorn/pydantic-ai/aiosqlite、llama-helper、ffmpeg-sidecar、Docker。

### 1.5 工程结构与模块布局

**构建方式（重要）**：用 **XcodeGen**——维护一份 `project.yml`，运行 `xcodegen generate` 生成 `MyMeeting.xcodeproj`（与参考项目 My-Portrait 完全一致的方式），这样可直接用 Xcode 编译/build/测试，且 TCC 权限授权跨 rebuild 稳定。业务逻辑按文件夹分组。

> **XcodeGen 铁律（写进项目根 `CLAUDE.md`）**：`.xcodeproj` 由 `project.yml` 生成、**不手工编辑**、不纳入 git（加入 `.gitignore`）。**每次新增 / 删除 / 重命名任何 `.swift` 文件（或改动 `project.yml`）后，必须运行 `xcodegen generate` 重新生成 `.xcodeproj`，否则 Xcode 看不到文件变化、编译失败。** 项目根 `CLAUDE.md` 记录此规则，且 **`CLAUDE.md` 自身加入 `.gitignore`**（个人工程指南，不入库）。
> 依赖（SPM 包）在 `project.yml` 的 `packages:` 段声明，target 在 `dependencies:` 段引用。签名/公证相关写在 `Signing.xcconfig`（可被 `Signing.local.xcconfig` 覆盖），不要写进 `settings.base`（base 优先级高于 xcconfig）。

```
MyMeeting/                              # 仓库根
├── project.yml                         # XcodeGen 配置（唯一事实源；改 .swift 后必跑 xcodegen generate）
├── MyMeeting.xcodeproj                 # 由 xcodegen 生成，不手编、不入库（.gitignore）
├── CLAUDE.md                           # 工程指南（含 xcodegen 规则）；加入 .gitignore，不入库
├── .gitignore                          # 含 *.xcodeproj、CLAUDE.md、Signing.local.xcconfig、DerivedData 等
├── Support/                            # Info.plist、entitlements、Signing.xcconfig
├── MyMeeting/                          # App target 源码
│   ├── App/                            # @main App 入口、AppDelegate、Scene、MenuBarExtra、根状态装配
│   ├── Models/                         # Codable 数据模型 + GRDB Record（§3.2）
│   ├── Persistence/                    # GRDB：DatabasePool、DatabaseMigrator、Repository、FTS5、旧库导入（§3）
│   ├── Audio/
│   │   ├── Devices/                    # Core Audio 设备枚举/热插拔/蓝牙识别/硬件画像（§4）
│   │   ├── Capture/                    # AVAudioEngine 麦克风 + SCStream/CoreAudio tap 系统音频 + AVAudioConverter（§5）
│   │   ├── Pipeline/                   # vDSP 混音/ducking/limiter + VAD + 电平监控（§6）
│   │   ├── Recording/                  # 录音编排/状态/落盘/增量保存/偏好（§7）
│   │   └── Import/                     # 音频导入/重转录/解码（§8）
│   ├── Transcription/
│   │   ├── TranscriptionEngine.swift   # 统一引擎协议 + 引擎注册/分发（§9）
│   │   ├── Whisper/                    # WhisperKit 引擎 + 模型管理 + 并行（§9）
│   │   ├── Parakeet/                   # FluidAudio Parakeet 引擎 + 模型管理（§10）
│   │   ├── Qwen3ASR/                   # Qwen3-ASR（MLX）引擎 + 模型管理（§11）
│   │   ├── Canary/                     # Canary-Qwen-2.5B 引擎（进程内 MLX 或本地 server，§11）
│   │   └── CloudStreaming/             # ElevenLabs/AssemblyAI/Deepgram 流式引擎（URLSessionWebSocketTask，§12）
│   ├── Summary/
│   │   ├── SummaryService.swift        # 分块/provider 分发/结构化聚合（§13）
│   │   ├── Templates/                  # 内置摘要模板 JSON（§11）
│   │   ├── BuiltInAI/                  # MLX 本地 LLM + 模型管理（§11）
│   │   └── Providers/                  # 云端 LLM 客户端 + SummaryProvider 协议（§12）
│   ├── Notifications/                  # UserNotifications 管理（§14）
│   ├── Analytics/                      # PostHog 埋点（§14）
│   ├── Services/                       # 跨切服务、Keychain、AppStorage、Onboarding（§20）
│   ├── Views/                          # SwiftUI 视图（§15-§19，按子目录分）
│   ├── Resources/                      # Assets、templates、Info.plist、entitlements
│   └── Support/                        # 工具扩展、Logging、ObjC try/catch helper（如需）
└── .github/workflows/                  # CI（macOS runner 构建/签名/公证/发布）
```

> 说明：原项目大量"deprecated/old/audio_v2/废弃文件"在 Swift 版**不存在**（全新实现，无历史包袱）。原"两套数据库""HTTP 桥接 api 模块""ffmpeg""GPU feature 矩阵"均不复刻。

### 1.6 能力清单：原 Tauri 命令 → Swift 服务方法映射

原项目前端通过 `invoke('<command>')` 调 Rust。Swift 版**没有命令字符串**，每个原命令变成某个服务/状态模型上的 `async` 方法或属性。下表给出权威映射（按功能分组）。复刻者据此设计服务接口；具体行为见对应章节。

> 通用规则：原 `invoke(name, args)` → `await someService.method(args)`；原 `emit/listen(event)` → `AsyncStream` 或 `@Observable` 属性 + `ValueObservation`。

**录音控制 → `RecordingManager` (actor) + `RecordingStateModel` (@Observable @MainActor)**
- `start_recording` / `start_recording_with_devices` / `start_recording_with_devices_and_meeting` → `start(mic:system:meetingName:)`
- `stop_recording` → `stop(savePath:)`；`is_recording` → `var isRecording`
- `pause_recording`/`resume_recording`/`is_recording_paused` → `pause()`/`resume()`/`var isPaused`
- `get_recording_state` → `var state`；`get_meeting_folder_path` → `var meetingFolderURL`
- `get_transcription_status` → `var transcriptionStatus`
- `get_transcript_history` → `transcriptHistory()`；`get_recording_meeting_name` → `var meetingName`

**音频设备与权限 → `AudioDeviceService` + `PermissionService`**
- `get_audio_devices` → `availableDevices()`
- `trigger_microphone_permission` → `requestMicrophoneAccess()`
- `start/stop/is_audio_level_monitoring` → `LevelMonitor.start()/stop()/var isMonitoring`
- `start_system_audio_capture_command` / `list_system_audio_devices_command` / `check_system_audio_permissions_command` → `SystemAudioService` 对应方法
- `start/stop/get_system_audio_monitoring_status` → `SystemAudioMonitor`
- `check/request_screen_recording_permission_command`、`trigger_system_audio_permission_command` → `PermissionService.screenRecordingStatus()/requestScreenRecording()`

**设备热插拔/蓝牙 → `AudioDeviceMonitor`**
- `poll_audio_device_events` → `deviceEvents: AsyncStream<DeviceEvent>`
- `get_reconnection_status`/`attempt_device_reconnect`/`get_active_audio_output` → 对应方法

**音频恢复/checkpoint → `IncrementalSaver`**
- `recover_audio_from_checkpoints`/`cleanup_checkpoints`/`has_audio_checkpoints`

**录音偏好 → `RecordingPreferences`（@AppStorage/GRDB）**
- `get/set_recording_preferences`、`get_default_recordings_folder_path`/`open_recordings_folder`/`select_recording_folder`
- `get_available_audio_backends`/`get_current_audio_backend`/`set_audio_backend`/`get_audio_backend_info`

**转录引擎统一抽象 → `protocol TranscriptionEngine` + `TranscriptionService`**
- 所有引擎实现统一协议（签名形态）：`protocol TranscriptionEngine { var id:String; var isLocal:Bool; func loadModel(...) async throws; func transcribe(_ samples:[Float], language:String?, task:TranscriptionTask) async throws -> [TranscriptSegment]; func stream(...) -> AsyncThrowingStream<TranscriptSegment,Error> }`，`TranscriptSegment{ text, audioStartTime, audioEndTime, duration, speaker, confidence }` 统一输出（对齐 §3.2）。
- `TranscriptionService` 按 `transcript_settings.provider` 分发到具体引擎：本地 `whisper`/`parakeet`/`qwen3-asr`/`canary`，云端流式 `elevenlabs`/`assemblyai`/`deepgram`。
- 本地引擎（WhisperKit/FluidAudio/Qwen3-ASR/Canary）用 `actor` 包裹串行访问；云端流式引擎用 `URLSessionWebSocketTask` 持久连接 + `AsyncStream` 吐 partial/final 段。

**Whisper 引擎 → `WhisperEngine` (actor)**
- `whisper_init`/`whisper_get_available_models`/`whisper_has_available_models`/`whisper_load_model`/`whisper_get_current_model`/`whisper_is_model_loaded`/`whisper_validate_model_ready`/`whisper_transcribe_audio`/`whisper_get_models_directory`/`open_models_folder`/`whisper_download_model`/`whisper_cancel_download`/`whisper_delete_corrupted_model`
- 并行处理（原 `initialize_parallel_processor`/`start/pause/resume/stop_parallel_processing`/`get_parallel_processing_status`/`get_system_resources`/`check_resource_constraints`/`calculate_optimal_workers`/`prepare_audio_chunks`/`test_parallel_processing_setup`）→ **由 WhisperKit 内置 `chunkingStrategy: .vad` + `concurrentWorkerCount` 替代**（§9 详述如何保留进度/状态语义）

**Parakeet 引擎 → `ParakeetEngine` (actor，FluidAudio)**
- `parakeet_init`/`..._get_available_models`/`..._has_available_models`/`..._load_model`/`..._get_current_model`/`..._is_model_loaded`/`..._validate_model_ready`/`..._transcribe_audio`/`..._get_models_directory`/`open_parakeet_models_folder`/`..._download_model`/`..._retry_download`/`..._cancel_download`/`..._delete_corrupted_model`

**语言偏好/文件 → `Settings` + 工具**
- `set_language_preference`（默认 `auto-translate`）→ `TranscriptionSettings.languagePreference`
- `read_audio_file` → `AudioFileReader.read(url:)`；`save_transcript` → `TranscriptExporter.save(_:to:)`

**LLM 提供商 → `LLMProvider` 各实现**
- `get_ollama_models`/`pull_ollama_model`/`delete_ollama_model`/`get_ollama_model_context` → `OllamaProvider`
- `get_openai_models`/`get_anthropic_models`/`get_groq_models`/`get_openrouter_models` → 各 provider `listModels()`

**原 FastAPI 桥接命令（api 模块）→ 直接 Repository/Service 调用（不再有 HTTP）**
- `api_get_meetings`/`api_get_meeting`/`api_get_meeting_metadata`/`api_get_meeting_transcripts` → `MeetingRepository` 查询
- `api_delete_meeting`/`api_save_meeting_title`/`api_save_transcript`/`api_search_transcripts` → Repository 方法（搜索用 FTS5）
- `api_get/save/update_profile` → `ProfileRepository`
- `api_get/save_model_config`、`api_get_api_key`、`api_get/save_transcript_config`、`api_get_transcript_api_key` → `SettingsRepository`（key 实际存 Keychain，见 §12）
- `open_meeting_folder`/`open_external_url` → `NSWorkspace`
- `test_backend_connection`/`debug_backend_connection` → **删除**（无后端）
- `api_save/get/test_custom_openai_config` → `SettingsRepository` + `OpenAICompatibleProvider`

**摘要与模板 → `SummaryService` + `TemplateService`**
- `api_process_transcript`/`api_get_summary`/`api_save_meeting_summary`/`api_cancel_summary`
- `api_list_templates`/`api_get_template_details`/`api_validate_template`

**built-in AI → `BuiltInAIService`（MLX）**
- `builtin_ai_list_models`/`..._get_model_info`/`..._download_model`/`..._cancel_download`/`..._delete_model`/`..._is_model_ready`/`..._get_available_summary_model`/`..._get_recommended_model`

**数据库（首启/导入）→ `DatabaseSetup`**
- `check_first_launch`/`select_legacy_database_path`/`detect_legacy_database`/`check_default_legacy_database`/`check_homebrew_database`/`import_and_initialize_database`/`initialize_fresh_database`/`get_database_directory`/`open_database_folder`

**控制台/系统设置 → 工具**
- `show/hide/toggle_console` → **删除**（Swift app 用统一 Logging，无独立控制台窗口；如需保留改为日志窗口）
- `open_system_settings`（macOS）→ `NSWorkspace.open("x-apple.systempreferences:...")`

**Onboarding → `OnboardingModel`（@Observable）**
- `get_onboarding_status`/`save_onboarding_status_cmd`/`reset_onboarding_status_cmd`/`complete_onboarding`

**通知 → `NotificationService`**
- `get/set_notification_settings`、`request_notification_permission`、`set_notification_consent`、`show_notification`/`show_test_notification`/`test_notification_with_auto_consent`、`is_dnd_active`/`get_system_dnd_status`/`set_manual_dnd`（注意：macOS 无公开 Focus/DND 查询 API，见 §14）、`clear_notifications`、`is_notification_system_ready`/`initialize_notification_manager_manual`、`get_notification_stats`

**分析 → `AnalyticsService`（PostHog）**
- `init_analytics`/`disable_analytics`/`is_analytics_enabled`、`track_event`/`identify_user`、`start/end/is_analytics_session_active`、以及全部 `track_*` 业务事件（meeting/recording/settings/summary/model/daily_active/first_launch/analytics_* 各事件原样保留语义）

**重转录/导入 → `RetranscriptionService` / `AudioImportService`**
- `start/cancel/is_retranscription_in_progress_command`
- `select_and_validate_audio_command`/`validate_audio_file_command`/`start_import_audio_command`/`cancel_import_command`/`is_import_in_progress_command`

### 1.7 建议复刻顺序

1. **脚手架**：Xcode 项目、`Package.swift` 依赖、Info.plist/entitlements、`@main App` 空壳、最低部署 macOS 26。目标：能编译启动空窗口 + 菜单栏图标。
2. **数据层（§3）**：GRDB `DatabasePool` + `DatabaseMigrator`（全部 migrations）+ Record 类型 + Repository + 首启/导入。下游全依赖它。
3. **音频系统（§4-§7）**：设备发现 → 捕获（先 macOS SCK 系统音频 + AVAudioEngine 麦克风）→ 管线（混音+VAD）→ 录音编排/落盘。产品核心。
4. **转录引擎（§9-§10）**：WhisperKit（先单段 `transcribe`，再 `.vad` 分块并发）+ FluidAudio Parakeet。与音频系统经 transcript 事件流对接。
5. **SwiftUI 实时闭环（§15-§16）**：App 框架 + 根状态模型 + TranscriptView，打通"录音→实时 transcript"。
6. **LLM 与摘要（§11-§13）**：云端 provider 客户端 → SummaryService 分块/聚合 → 模板 → MLX built-in AI → 富文本摘要渲染（§18）。
7. **外围（§14, §17, §19）**：通知、分析、引导、导入、重转录、设备热插拔、偏好、各设置面板。
8. **打包与更新（§2 末）**：Sparkle、签名、公证、CI。

### 1.8 相对原架构被删除/合并的部分（明确不实现）

- **整个 FastAPI 后端层 + Docker + whisper.cpp HTTP server**：摘要/会议持久化逻辑并入应用内 `SummaryService` + GRDB。原 §2/§5/§16.3 的 HTTP 端点与桥接命令不存在。
- **第二套数据库**：两库合并为单一 GRDB 库（§3）。
- **跨平台**：Windows/Linux 路径、cpal、GPU feature 矩阵（CUDA/Vulkan/openblas）、ffmpeg-sidecar 全删。
- **Tauri 外壳/插件/IPC/updater**：用 SwiftUI App + 系统框架 + Sparkle 替代。
- **llama-helper sidecar 子进程**：用进程内 MLX 替代。
- **废弃文件**（`*_old`、`core-old`、`audio_v2`、`lib_old_complex`）：不存在。
- **PRO 许可证（licensing 表 / RSA 校验）**：社区版基线**不实现许可证校验逻辑**，但 GRDB schema 保留 `licensing` 表 DDL 以兼容（见 §3，仅建表，无激活流程）。
- **控制台显示/隐藏命令**：用统一 Logging 替代。

---

## 前言总则 · 跨章工程约定（子节编号 §2.x，所有章节遵守）

### 2.1 并发模型（Swift Concurrency）

- **UI 状态类**：`@MainActor @Observable final class XxxModel`。状态变更自动在主线程，驱动 SwiftUI 刷新。对应原 React Context/Provider。
- **后台工作**（音频、转录、摘要、数据库）：放进 `actor`（独占可变状态）或 `Sendable` 的无状态服务，全用 `async/await`。
- **跨并发边界的数据**必须 `Sendable`（值类型 struct/enum 天然满足；`DatabasePool`/`DatabaseQueue` 已是 Sendable）。
- **映射规律**：
  - 原 Tauri `#[tauri::command] async fn` ＋前端 `await invoke(...)` → Swift `actor`/服务的 `async func`，UI 侧 `await`。
  - 原 Tauri `emit/listen` 事件（如 `transcript-update`、设备事件、下载进度）→ `AsyncStream<T>`（`for await x in stream`）或 `@Observable` 属性 + GRDB `ValueObservation`。
  - 长任务的取消（原 `cancel_*` 命令）→ Swift `Task` 取消（`task.cancel()` + 检查 `Task.isCancelled` / `try Task.checkCancellation()`）。
- **WhisperKit/FluidAudio 引擎实例不是 `Sendable`**：用 `actor` 包裹，串行化访问（一次只转录一段），避免并发进同一引擎。

### 2.2 状态管理（@Observable 替代 React Context）

一个原 Context ↔ 一个 `@Observable` 类。聚合到一个根 `AppModel`，用 `.environment(_:)` 注入，视图用 `@Environment(XxxModel.self)` 读、`@Bindable` 双向绑定。

原 Context → Swift 模型对照：
- `ConfigContext` → `ConfigModel`（全局配置/语言/provider 选择）
- `TranscriptContext` → `TranscriptModel`（当前会议 transcript 段集合，配合 `ValueObservation`）
- `RecordingStateContext` → `RecordingStateModel`（录音状态机）
- `OllamaDownloadContext` → `OllamaDownloadModel`（拉取进度）
- `OnboardingContext` → `OnboardingModel`
- `ImportDialogContext` → `ImportDialogModel`
- `RecordingPostProcessingProvider` → `PostProcessingModel`

### 2.3 GRDB 使用铁律（再次强调，全项目统一）

1. **命名参数字典**：`db.execute(sql: "... WHERE id = :id", arguments: ["id": meetingID])`。禁止数组位置参数（见铁律 #1）。
2. **不可重入**：闭包内只用 `db`，不再调 `dbPool`（见铁律 #2）。
3. **连接**：用 `DatabasePool`（WAL，读不阻塞写）。`prepareDatabase` 里开 `PRAGMA foreign_keys=ON`（GRDB 默认关）、`journal_mode=WAL`、`synchronous=NORMAL`。
4. **迁移**：`DatabaseMigrator.registerMigration("<14位时间戳>_<描述>")`，标识符照搬原 SQL 文件名（一旦发布不可改）。
5. **Record**：模型 `Codable, FetchableRecord, PersistableRecord`；camelCase 属性 ↔ snake_case 列用 `databaseColumnDecodingStrategy = .convertFromSnakeCase` / `.convertToSnakeCase`（注意 settings 表列名本就是 camelCase，那张表不要转换，见 §3）。
6. **全文搜索**：FTS5 外部内容表 + 触发器同步（§3.5）。
7. **列表自动刷新**：`ValueObservation.tracking { ... }.start(in: dbPool, scheduling: .immediate, ...)`。
8. **异步**：`try await dbPool.read/write { db in ... }`，不要把 `DatabasePool` 锁进 `@MainActor`；Repository 设为 `Sendable` 结构体或独立 actor。

### 2.4 错误处理与日志

- 用 Swift `throws` + `do/catch`；定义按子系统的 `enum XxxError: Error`。
- 单块/单段容错语义照搬原项目（如摘要逐块 `try`，单块失败记录跳过不中断整体）。
- 日志用 `os.Logger`（`import OSLog`），按子系统建 category；替代原 Rust `log/tracing` 与前端 console。

### 2.5 权限与 Info.plist / entitlements

**Info.plist usage description keys**（缺失会崩或被拒）：
```
NSMicrophoneUsageDescription          # 录麦克风
NSAudioCaptureUsageDescription        # ScreenCaptureKit 捕获系统/App 音频
LSMinimumSystemVersion = 26.0
NSHighResolutionCapable = true
# Sparkle：
SUFeedURL = <appcast.xml 地址>
SUPublicEDKey = <EdDSA 公钥 base64>
SUEnableInstallerLauncherService / SUEnableAutomaticChecks = true
```
屏幕录制权限无单独 plist key，走 TCC 系统弹窗（`CGRequestScreenCaptureAccess()` / 首次 `SCStream.startCapture` 触发）。

**entitlements**（Hardened Runtime 必需，非沙盒）：
```
com.apple.security.cs.disable-library-validation   # 加载 WhisperKit/MLX/FluidAudio 的非 Apple 签名 framework/dylib
com.apple.security.cs.allow-jit                    # MLX Metal shader JIT
com.apple.security.device.audio-input              # 麦克风
# 不开 com.apple.security.app-sandbox（Developer ID 直分发）
```
ENABLE_HARDENED_RUNTIME = YES。

**权限请求 API**：
- 麦克风：`await AVCaptureDevice.requestAccess(for: .audio)`；查 `AVCaptureDevice.authorizationStatus(for: .audio)`。
- 屏幕录制（系统音频前置）：`CGPreflightScreenCaptureAccess()` 查、`CGRequestScreenCaptureAccess()` 请求；或用 `SCShareableContent.current` 探针（无权限抛错）。
- 通知：`await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])`。

### 2.6 命名与文件约定

- 类型 PascalCase，方法/属性 camelCase；文件名与主类型同名。
- 服务后缀 `Service`/`Manager`/`Engine`/`Repository`/`Model`（@Observable 状态用 `Model`）。
- 模型目录与 `databaseTableName` 用复数表名（`meetings`/`transcripts`），与原 schema 一致。
- API key 等密钥**只进 Keychain**，绝不入 UserDefaults/数据库明文（原 settings 表的 *ApiKey 列在 Swift 版改为 Keychain 存储，schema 列保留兼容但运行时不写真实 key，见 §3/§12）。

---

## 前言总则 · 数据契约（子节编号 §3.x · Canonical · 所有章节引用此节）

### 3.1 统一 GRDB Schema（由原两套库合并 + migrations 转写）

原项目有两套库；Swift 版合并为**单一 SQLite 库** `meeting_minutes.sqlite`（存于 `Application Support/<bundleID>/`）。用 `DatabaseMigrator` 按原文件名顺序注册迁移。下面是**最终 schema**（DDL 属"照抄"例外，逐字保留列名/类型，含 camelCase 列名）。完整迁移拆分与 `registerMigration` 写法见 §3 章（数据层）正文；此处给最终形态作为全局契约。

```sql
-- meetings：会议主表
CREATE TABLE meetings (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    created_at TEXT NOT NULL,        -- ISO 8601 字符串
    updated_at TEXT NOT NULL,
    folder_path TEXT                 -- M3：基于文件夹的组织结构
);

-- transcripts：转录片段
CREATE TABLE transcripts (
    id TEXT PRIMARY KEY,
    meeting_id TEXT NOT NULL,
    transcript TEXT NOT NULL,
    timestamp TEXT NOT NULL,
    summary TEXT,
    action_items TEXT,
    key_points TEXT,
    audio_start_time REAL,           -- M3：相对录音起点秒数（回放同步）
    audio_end_time REAL,             -- M3
    duration REAL,                   -- M3：片段时长（秒）
    speaker TEXT,                    -- M8：'mic' | 'system'
    FOREIGN KEY (meeting_id) REFERENCES meetings(id) ON DELETE CASCADE
);

-- summary_processes：摘要处理状态与结果
CREATE TABLE summary_processes (
    meeting_id TEXT PRIMARY KEY,
    status TEXT NOT NULL,            -- 'idle'|'processing'|'completed'|'failed'|'cancelled'
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    error TEXT,
    result TEXT,                     -- 最终聚合摘要 JSON 字符串
    start_time TEXT,
    end_time TEXT,
    chunk_count INTEGER DEFAULT 0,
    processing_time REAL DEFAULT 0.0,
    metadata TEXT,
    result_backup TEXT,              -- M5：重生成失败/取消时保留上版
    result_backup_timestamp TEXT,    -- M5
    FOREIGN KEY (meeting_id) REFERENCES meetings(id) ON DELETE CASCADE
);

-- transcript_chunks：分块摘要的输入记录
CREATE TABLE transcript_chunks (
    meeting_id TEXT PRIMARY KEY,
    meeting_name TEXT,
    transcript_text TEXT NOT NULL,
    model TEXT NOT NULL,             -- provider 标识
    model_name TEXT NOT NULL,        -- 具体模型名
    chunk_size INTEGER,
    overlap INTEGER,
    created_at TEXT NOT NULL,
    FOREIGN KEY (meeting_id) REFERENCES meetings(id) ON DELETE CASCADE
);

-- settings：摘要 provider/模型配置（*ApiKey 列保留兼容，运行时密钥实际存 Keychain）
CREATE TABLE settings (
    id TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    model TEXT NOT NULL,
    whisperModel TEXT NOT NULL,      -- 注意 camelCase 列名（不要转 snake_case）
    groqApiKey TEXT,
    openaiApiKey TEXT,
    anthropicApiKey TEXT,
    ollamaApiKey TEXT,
    openRouterApiKey TEXT,           -- M2
    ollamaEndpoint TEXT,             -- M4
    customOpenAIConfig TEXT,         -- M6：JSON {endpoint, apiKey, model, maxTokens, temperature, topP}
    geminiApiKey TEXT                -- M10
);

-- transcript_settings：转写 provider/模型配置
CREATE TABLE transcript_settings (
    id TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    model TEXT NOT NULL,
    whisperApiKey TEXT,
    deepgramApiKey TEXT,
    elevenLabsApiKey TEXT,
    groqApiKey TEXT,
    openaiApiKey TEXT
);

-- licensing：仅建表兼容（社区版不实现激活/校验逻辑）
CREATE TABLE licensing (
    license_key TEXT PRIMARY KEY,
    encrypted_key TEXT NOT NULL,
    signature_hash TEXT NOT NULL,
    activation_date TEXT NOT NULL,
    expiry_date TEXT NOT NULL,
    soft_expiry_date TEXT NOT NULL,
    max_activation_time TEXT NOT NULL,
    duration INTEGER NOT NULL,
    generated_on TEXT NOT NULL,
    is_soft_expired INTEGER DEFAULT 0,
    grace_period INTEGER NOT NULL DEFAULT 604800   -- M7：7 天秒数
);

-- meeting_notes：会议期间用户手记（Markdown + JSON 双存）
CREATE TABLE meeting_notes (
    meeting_id TEXT PRIMARY KEY NOT NULL,
    notes_markdown TEXT,
    notes_json TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    FOREIGN KEY (meeting_id) REFERENCES meetings(id) ON DELETE CASCADE
);
CREATE INDEX idx_meeting_notes_meeting_id ON meeting_notes(meeting_id);
```

迁移文件顺序（`registerMigration` 标识符照搬）：
```
20250916100000_initial_schema          # 6 表
20250920155811_add_openrouter_api_key  # settings += openRouterApiKey
20251006000000_add_audio_sync_fields   # meetings += folder_path; transcripts += audio_start_time/audio_end_time/duration
20251010153942_add_ollama_endpoint     # settings += ollamaEndpoint
20251101000000_add_summary_backup      # summary_processes += result_backup/result_backup_timestamp
20251105120000_add_pro_license_custom_openai  # settings += customOpenAIConfig; 重建 licensing
20251110000000_add_grace_period_to_licensing  # licensing += grace_period
20251110000001_add_speaker_field       # transcripts += speaker
20251223000000_add_meeting_notes       # meeting_notes 表 + 索引
20251229000000_add_gemini_api_key      # settings += geminiApiKey
```
> 主键 id 用 `UUID().uuidString`；时间戳用 ISO 8601 字符串（`ISO8601DateFormatter`），与原库一致。

### 3.2 核心模型类型（Codable）

按上面 schema 定义对应的 Swift Record（签名形态；camelCase 属性映射 snake_case 列）：

```swift
struct Meeting: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String
    var title: String
    var createdAt: String       // ISO 8601
    var updatedAt: String
    var folderPath: String?
    static let databaseTableName = "meetings"
}

struct Transcript: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String
    var meetingId: String
    var transcript: String      // 文本
    var timestamp: String
    var summary: String?
    var actionItems: String?
    var keyPoints: String?
    var audioStartTime: Double?  // 回放同步
    var audioEndTime: Double?
    var duration: Double?
    var speaker: String?         // "mic" | "system"
    static let databaseTableName = "transcripts"
}
// 其余 SummaryProcess / TranscriptChunk / Settings / TranscriptSettings / MeetingNote 同理（§3 正文给全）。
// 注意 Settings/TranscriptSettings 表列名是 camelCase，这两张表的 Record 不要用 snake_case 转换策略。
```

### 3.3 摘要结构化输出契约（LLM 必须返回的 JSON 形状）

这是摘要功能的"契约骨架"，决定 LLM 输出形状、聚合逻辑与 UI 渲染。**键名大小写/拼写不可改**。Swift `Codable` 表示：

```swift
struct Block: Codable, Identifiable, Sendable {
    var id: String
    var type: BlockType         // 'bullet'|'heading1'|'heading2'|'text'
    var content: String
    var color: String           // 仅 "gray" 或 ""（默认色）有意义
}
enum BlockType: String, Codable, Sendable {
    case text, bullet, heading1, heading2
}
struct Section: Codable, Sendable {
    var title: String
    var blocks: [Block]
}
struct MeetingNotes: Codable, Sendable {
    var meeting_name: String
    var sections: [Section]
}
struct People: Codable, Sendable {           // 与 Section 同形
    var title: String
    var blocks: [Block]
}
// 每个 chunk 调 LLM 返回的对象（不是整篇最终结果）：
struct SummaryResponse: Codable, Sendable {
    var MeetingName: String
    var People: People
    var SessionSummary: Section
    var CriticalDeadlines: Section
    var KeyItemsDecisions: Section
    var ImmediateActionItems: Section
    var NextSteps: Section
    var MeetingNotes: MeetingNotes
}
```

语义与边界（照搬）：
- `Block.type` 四值之一：`text`（普通段落）、`bullet`（列表项）、`heading1`（大标题）、`heading2`（小标题）。UI 只按这四种渲染。
- `Block.color` 仅 `"gray"`（次要）或 `""`（默认）。
- `SummaryResponse` 是**每个 chunk** 的结果，固定六大类各为一个 `Section`（`People`/`SessionSummary`/`CriticalDeadlines`/`KeyItemsDecisions`/`ImmediateActionItems`/`NextSteps`），外加 `MeetingNotes` 容纳自由分节笔记。`People` 每条形如「Person Name (Role, Details)」，模型应始终输出。
- 某分类本块无内容时，其 `blocks` 返回空数组。
- 多 chunk 的多个 `SummaryResponse` 由 `SummaryService` 聚合成整篇会议纪要 JSON 存 `summary_processes.result`（聚合规则见 §13）。
- **结构化强制**：云端 OpenAI/Groq/OpenRouter 用 `response_format: json_schema(strict)`；Anthropic 用原生 `output_config.format` 或 tool_use 回退；Ollama 用 `format=<JSON schema>`；MLX built-in 用 **MLXStructured** 约束解码（FSM 保证合法）。Swift 侧统一 `JSONDecoder().decode(SummaryResponse.self,...)` 收口（解码失败=校验失败→重试，替代 pydantic）。

### 3.4 分块算法（照搬魔法常量）

纯按字符长度的滑动窗口（不是 token、不是句子）：
```
两级防御校验（上层）：
  text 空 → 抛错 "Empty transcript text provided"
  chunk_size <= 0 → 抛错；overlap < 0 → 抛错
  overlap >= chunk_size → overlap = chunk_size - 1
  step = chunk_size - overlap; if step <= 0 → chunk_size = overlap + 1
分块（下层，二次防御）：
  step = chunk_size - overlap
  if step <= 0 → overlap = max(0, chunk_size - 100); step = chunk_size - overlap   // 魔法常量 100
  chunks = [ text[i ..< i+chunk_size] for i in stride(from: 0, to: text.count, by: step) ]
默认值：chunk_size=5000, overlap=1000, custom_prompt="Generate a summary of the meeting transcript."
Ollama 按模型名覆盖分块（重要副作用）：
  model_name 以 "phi4"/"llama" 开头 → chunk_size=10000, overlap=1000
  否则（其它本地模型）→ chunk_size=30000, overlap=1000
```
> 字符串切片注意 Swift `String` 是 Unicode，按 `Character`/`String.Index` 切（或转 `[Character]`），保持与"按字符长度"语义一致。

### 3.5 provider 分发与摘要 prompt（照搬）

provider 合法值：`'claude'|'ollama'|'groq'|'openai'`（Swift 版另加 `'openrouter'`、`'gemini'`、custom OpenAI）。API key 经 `SettingsRepository.apiKey(for:)` 读取（实际从 Keychain），映射：`openai→openaiApiKey`、`claude→anthropicApiKey`、`groq→groqApiKey`、`ollama→`(无 key)、`openrouter→openRouterApiKey`、`gemini→geminiApiKey`。读不到非 Ollama 的 key 即抛错。

摘要 prompt（f-string 顺序拼装，结构描述）：
```
1. 任务说明：给定一段会议转录 chunk，按要求 JSON 结构抽取信息；某分类本块无内容则该分类 blocks 返回空列表；只输出 JSON。
2. 类型约束清单：Block.type 必须 'text'/'bullet'/'heading1'/'heading2'，逐条说明用途；color 用 'gray'（次要）或 ''（默认）。
3. 转录内容：用 --- 包裹 {chunk}
4. 补充指令：尽量捕获所有 action item；转录可能有拼写错误，必要时纠正；上下文很重要。
5. 自定义上下文：用 --- 包裹 {custom_prompt}
6. 末尾再次强调：只输出 JSON。
```
- 云端：整段作为一条用户消息（无单独 system message），结构化靠 response_format/Codable 强制；**非流式**。
- Ollama：提示放 `role: 'system'` 消息，`stream=true`（唯一流式），`format=<schema>`。
- 错误处理两级：chunk 级单块失败记录跳过不中断；全局级（provider 不支持/key 缺失）上抛标记 process `failed`。
- 无显式超时；唯一重试是结构化校验失败重试 2 次（`result_retries=2` 等价）。

---

## 前言总则 · 技术栈 API 速查（子节编号 §4.x · 各章实现的权威参考 · 已联网核实 2026-06）

### 4.1 WhisperKit（`import WhisperKit`，包 `argmaxinc/argmax-oss-swift` v1.0.0）
- 初始化：`let pipe = try await WhisperKit(WhisperKitConfig(model:"large-v3-v20240930_626MB", downloadBase: appSupportURL, prewarm: true, load: true))`。
- 模型管理：`WhisperKit.fetchAvailableModels(from:matching:)` 列表；`WhisperKit.download(variant:downloadBase:progressCallback:)` 下载（`progressCallback: (Progress)->Void`，读 `fractionCompleted`）；删除用 `FileManager.removeItem`。模型名即编码大小（如 `_626MB`），无需维护 URL。建议 `downloadBase` 指向 `Application Support`。
- 批量转录：`try await pipe.transcribe(audioPath:String, decodeOptions:DecodingOptions) -> [TranscriptionResult]`；或 `transcribe(audioArray:[Float])`（16kHz mono）。
- `DecodingOptions(task: .transcribe/.translate, language:"zh"?, wordTimestamps:Bool, chunkingStrategy:.vad, concurrentWorkerCount:nil)`。auto-translate = `task:.translate, language:nil`。
- `TranscriptionSegment{ start:Float, end:Float, var duration:Float{end-start}, text, avgLogprob, noSpeechProb, words:[WordTiming]? }` → 直接映射 `audioStartTime/audioEndTime/duration` 与置信度。
- 并行/分块：`chunkingStrategy:.vad` + `concurrentWorkerCount`（macOS 默认 16）**替代原自研并行子系统**。
- 流式：`AudioStreamTranscriber`（actor）+ `AudioStreamTranscriberCallback(oldState,newState)`，`State{ currentText, confirmedSegments, unconfirmedSegments }`；或自采 PCM 周期性 `transcribe(audioArray:)` + `clipTimestamps` 增量。
- 计算单元：`ModelComputeOptions`（默认 encoder/decoder→ANE、mel→GPU 即最优）；首启/OS 升级后 `prewarm:true`。
- 说话人区分（可选）：同包 `SpeakerKit`（开源，Pyannote v4）`diarize()` + `addSpeakerInfo(to:)`。
- 坑：包改名 `argmax-oss-swift`；`TranscriptionResult` 是 class；返回 `[TranscriptionResult]`；`suppressTokens`（旧拼写 `supress`）；顶层 `WhisperKit` 暂非 Sendable（用 actor 包裹）。

### 4.2 FluidAudio Parakeet（`import FluidAudio`，v0.15.0）
- 加载：`let models = try await AsrModels.downloadAndLoad(version: .v3)`（多语言；英语 `.v2`）。模型为 CoreML/ANE。
- 管理器：`let asr = AsrManager(config: .default); try await asr.configure(models: models)`。
- 转录：`try await asr.transcribe(_ samples:[Float], source:.system/.microphone) -> ASRResult`（也接 `URL` 自动转码、`AVAudioPCMBuffer`）。
- `ASRResult{ text, confidence:Float, duration, processingTime, tokenTimings:[TokenTiming]? }`；`TokenTiming{ token, startTime, endTime, confidence }`。
- 流式：`SlidingWindowAsrManager`（TDT 滑窗）或 Parakeet EOU 120m 真流式（仅英语）。
- VAD：FluidAudio 自带 `VadManager`（Silero CoreML，ANE）：`let vad = try await VadManager(config: VadConfig(defaultThreshold:0.75)); var st = await vad.makeStreamState(); let r = try await vad.processStreamingChunk(chunk16kMonoF32_512samples, state:st)`；离线 `segmentSpeech(_:)`。
- diarization（可选）：`OfflineDiarizerManager`（Pyannote Community-1，会议首选）/ `LSEENDDiarizer` / Sortformer。
- 进度坑：FluidAudio 未公开下载百分比回调；要进度条则用 `DownloadUtils.enforceOffline=true` + 自用 `swift-huggingface` 下 3 个 CoreML 文件自管进度，再 `AsrModels.load(from:)`。

### 4.2b Qwen3-ASR 本地引擎（`import Qwen3ASR`，包 `soniqo/speech-swift` v0.0.20，原 `ivan-digital/qwen3-asr-swift`；仅 Apple Silicon）
- 加载：`let model = try await Qwen3ASRModel.fromPretrained()`（默认 **0.6B**，首次联网下载到 `~/Library/Caches/qwen3-speech/`）；离线/指定模型用 `fromPretrained(modelId:offlineMode:)`（**完整命名参数以 Xcode Quick Help 实测为准**，旧签名可能已变）。可升 `mlx-community/Qwen3-ASR-1.7B-8bit`（~2.46GB，精度/速度甜点）/ `0.6B-8bit` / `1.7B-4bit`。
- 转录（同步 API）：`let text = model.transcribe(audio: samples16kMonoF32, sampleRate: 16000)`；`language:`/`context:`（词汇偏置）参数底层有能力但 **Swift 是否暴露需 Xcode 实测确认**。
- 词级时间戳：需额外加载 `Qwen/Qwen3-ForcedAligner-0.6B`，用 `Qwen3ForcedAligner.align()`（非默认）。
- 语言：52 种（中/英/日/西/法/德… + 22 种中文方言），中文优势明显，TTFT~92ms。
- **MLX 内存提示**（若走纯 mlx-swift 路径）：`MLX.GPU.set(cacheLimit:)`、推理后 `MLX.GPU.clearCache()`、`autoreleasepool{}` 包推理。新版混合 CoreML 路径不一定需手动调，但仍是通用最佳实践。
- 备注：MLX Metal shader 库由 **Xcode 构建**编进 `.app`（`swift build` CLI 不编）。版本 pin 死（0.0.x churn 快）。

> Canary-Qwen-2.5B（本地）、ElevenLabs Scribe v2 Realtime / AssemblyAI Universal-3 Pro Streaming / Deepgram（云端流式）的完整 API 速查见 §11/§12 章正文（由专项调研产出）。云端流式统一用 `URLSessionWebSocketTask`，对齐到 `TranscriptSegment{audioStartTime,audioEndTime,duration,speaker,confidence}`。

### 4.3 MLX built-in AI（`import MLXLLM/MLXLMCommon`，包 `ml-explore/mlx-swift-lm` 3.x；仅 Apple Silicon）
- 加载：`let model = try await #huggingFaceLoadModelContainer(configuration: LLMRegistry.qwen3_1_7b_4bit)`（或 `LLMModelFactory.shared.loadContainer(...)`）。
- 生成：高层 `let s = ChatSession(model); let out = try await s.respond(to: prompt)`；流式 `MLXLMCommon.generate(input:parameters:context:) { tokens in .more/.stop }` + `NaiveStreamingDetokenizer`。
- `GenerateParameters{ temperature, topP, maxTokens, repetitionPenalty }`。
- 候选模型（中文摘要优先）：`qwen3_1_7b_4bit`/`qwen3_4b_4bit`/`gemma3_1B_qat_4bit`/`llama3_2_3B_4bit`。缓存 `~/.cache/huggingface/hub/`（与 hf CLI 互通）。
- 结构化 JSON：**MLXStructured**（`import MLXStructured`，包 `petrukha-ivan/mlx-swift-structured`）：`let notes: SummaryResponse = try await generate(input:context:schema:generating: SummaryResponse.self)`，或 `Grammar.schema(JSONSchema...)` + `GrammarMaskedLogitProcessor`（FSM 保证合法 JSON）。
- 模型下载/进度/校验：`swift-huggingface` `client.downloadSnapshot(of:to:matching:progressHandler:)`（`Progress.fractionCompleted` 绑 UI）；删除 = 删 `models--org--name` 目录；校验用 `CryptoKit.SHA256`。

### 4.4 系统音频 + 麦克风（AVFoundation + ScreenCaptureKit + CoreAudio）
- **麦克风**：`AVAudioEngine().inputNode.installTap(onBus:0,bufferSize:4096,format: inputNode.outputFormat(forBus:0)) { buf, when in ... }`；回调里 `AVAudioConverter` 转 16kHz mono Float32。注意 convert 闭包"喂一次返回 `.haveData`，之后 `.noDataNow`，绝不 `.endOfStream`"。AVAudioEngine 懒构造、`installTap`/`start` 抛 NSException 需 ObjC try/catch 兜住。
- **系统音频（默认 SCK）**：
  ```swift
  let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
  let filter = SCContentFilter(display: content.displays.first!, excludingWindows: [])
  let cfg = SCStreamConfiguration()
  cfg.capturesAudio = true; cfg.sampleRate = 48_000; cfg.channelCount = 2
  cfg.excludesCurrentProcessAudio = true
  let stream = SCStream(filter:filter, configuration:cfg, delegate: output)
  try stream.addStreamOutput(output, type:.audio, sampleHandlerQueue: q)
  try await stream.startCapture()
  // SCStreamOutput.stream(_:didOutputSampleBuffer:of:) → sampleBuffer.withAudioBufferList → AVAudioConverter→16k mono
  ```
  权限=屏幕录制（TCC）。macOS 15+ 可设 `cfg.captureMicrophone=true` 一条流同时拿麦克风（两路分开交付，共享时钟，对齐最省心）。
- **系统音频（备选 Core Audio process tap）**：`CATapDescription(stereoGlobalTapButExcludeProcesses:[myProc])` + `AudioHardwareCreateProcessTap` + `AudioHardwareCreateAggregateDevice(... kAudioAggregateDeviceTapListKey ...)` + `AudioDeviceCreateIOProcIDWithBlock`。读 `kAudioTapPropertyFormat` 拿真实 ASBD。**默认不用**（macOS 26 上对会议 App 有全零/静音报告 + 无公开权限请求 API）。备选后端须加"全零检测自动回退 SCK"。
- **重采样**：`AVAudioConverter(from:to: AVAudioFormat(commonFormat:.pcmFormatFloat32, sampleRate:16000, channels:1, interleaved:false))`，一步完成重采样+位深+下混；勿在 render 回调里调（放专用串行队列）。
- **设备枚举/热插拔**：Core Audio `AudioObjectGetPropertyData(kAudioHardwarePropertyDevices/...DefaultInputDevice/...DefaultOutputDevice)`；蓝牙识别读 `kAudioDevicePropertyTransportType == kAudioDeviceTransportTypeBluetooth`；监听 `AudioObjectAddPropertyListenerBlock`。AirPods 切换会改 AVAudioEngine 输入格式 → 监听里 removeTap+按新格式 installTap+重启。
- **解码导入**：`AVAudioFile(forReading:)`（mp3/m4a/aac/flac/wav）或 `AVAssetReader`（设 `AVSampleRateKey:16000` 解码时顺带重采样下混）。
- **落盘**：`AVAudioFile(forWriting:settings:)`；Float32 用 CAF/AIFC（不写 WAV）；m4a 用 `AVFormatIDKey: kAudioFormatMPEG4AAC`。
- **DSP**：`vDSP_rmsqv`（RMS）、`vDSP_vadd`（混音）、`vDSP_vsmul`（增益/ducking）、`vDSP_vclip`（硬限幅/防削波）；look-ahead limiter/LUFS 可参考 SignalKit。降噪可选 DeepFilterNet3 CoreML（非基线必需）。

### 4.5 云端 LLM 客户端（URLSession + SSE）
- 流式：`let (bytes, resp) = try await URLSession.shared.bytes(for: req); for try await line in bytes.lines { ... }`。校验 `statusCode==200`。返回 `AsyncThrowingStream<String, Error>`，`continuation.onTermination = { _ in task.cancel() }`。
- **Anthropic** `POST https://api.anthropic.com/v1/messages`，header `x-api-key` + `anthropic-version: 2023-06-01`；body `model,max_tokens(必填),messages,system?,stream`；SSE 事件 `message_start/content_block_delta(text_delta|input_json_delta)/message_delta/message_stop`；列模型 `GET /v1/models`。结构化 `output_config.format = {type:json_schema, schema}` 或 tool_use 强制。最新模型 id：`claude-opus-4-8`(1M)/`claude-sonnet-4-6`(推荐默认)/`claude-haiku-4-5`。
- **OpenAI** `POST https://api.openai.com/v1/chat/completions`，`Authorization: Bearer`；`response_format:{type:"json_schema", json_schema:{name,strict:true,schema}}`（schema 所有对象 `additionalProperties:false` 且字段全进 required）；SSE `choices[0].delta.content` + `[DONE]`。
- **Groq** `https://api.groq.com/openai/v1`（路径含 `/openai/v1`），OpenAI 兼容，复用 OpenAI 实现换 baseURL/key。
- **OpenRouter** `https://openrouter.ai/api/v1`，OpenAI 兼容；列模型 `GET /api/v1/models`（含 `context_length`）；建议加 `HTTP-Referer`/`X-Title` header。
- **Ollama** `http://localhost:11434`（HTTP）：`POST /api/chat`（NDJSON 流式，`message.content`，`done:true` 结束）、`GET /api/tags`（列模型）、`POST /api/pull`（NDJSON `{total,completed}` 进度）、`POST /api/show`（上下文长度在 `model_info["<arch>.context_length"]`）、`GET /api/version`（探活）。本地服务管理：`GET /api/version` 探活；非沙盒可用 `Foundation.Process` 启动 `ollama serve`（路径 `/opt/homebrew/bin/ollama`）或 `open -a Ollama`。
- 统一抽象：`protocol SummaryProvider { var displayName:String; func listModels() async throws->[ModelInfo]; func generateNotes(model:messages:schema:) async throws->SummaryResponse; func streamNotes(...)->AsyncThrowingStream<String,Error> }`；`OpenAICompatibleProvider(baseURL:apiKey:headers:)` 工厂复用 Groq/OpenRouter/Custom；`ProviderRegistry` 替代 Rust match。
- API key：Keychain `kSecClassGenericPassword`，`kSecAttrService="MyMeeting"`，`kSecAttrAccount="<provider>"`，`kSecAttrAccessibleWhenUnlocked`，先删后加=upsert。

### 4.6 SwiftUI / 应用骨架 / 系统集成（macOS 26）
- 入口：`@main struct App: SwiftUI.App`，Scene 组合 `WindowGroup{} + Settings{} + MenuBarExtra("...", systemImage:"waveform"){ }.menuBarExtraStyle(.window)`（替代 tray；深控用 `NSStatusItem`/`MenuBarExtraAccess`）。可用 `@NSApplicationDelegateAdaptor` 接管 AppKit 生命周期。
- 状态：`@MainActor @Observable final class XxxModel`；注入 `.environment(model)`；读 `@Environment(XxxModel.self)`；绑定 `@Bindable var m; $m.field`。
- 通知：`UNUserNotificationCenter`；`requestAuthorization`；发 `UNNotificationRequest`。**macOS 无公开 Focus/DND 查询 API** → 放弃主动查 DND，依赖系统 Focus 自动过滤，或用 `UNNotificationInterruptionLevel.passive` 降级（原 `is_dnd_active`/`get_system_dnd_status` 返回 unknown/false，`set_manual_dnd` 走 app 内部标志）。
- 自动更新：Sparkle `SPUStandardUpdaterController(startingUpdater:true,...)`，菜单 `CommandGroup(after:.appInfo){ Button("检查更新…"){ updater.checkForUpdates() } }`；EdDSA 签名 + appcast.xml（`SUFeedURL`/`SUPublicEDKey`）。
- 文件对话框：`.fileImporter`/`.fileExporter`/`NSOpenPanel`（非沙盒无需 security-scoped）。
- 偏好：`@AppStorage`/`UserDefaults`（轻量）；结构化配置可入 GRDB settings 表；密钥进 Keychain。
- 富文本编辑器（替代 BlockNote）：结构化 blocks → 数据驱动 `List{ ForEach($sections){ Section{ ForEach($blocks){ BlockRow } } } }`，每 block 按 `BlockType` switch 渲染（heading1/heading2/text/bullet）；块内文本用 macOS 26 原生 `TextEditor(text: $attributedString)` 富文本或 `TextField`；只读预览用 `swift-markdown-ui` 或 `Text(AttributedString(markdown:))`；导出 markdown 从结构化数据手拼。
- 设计语言：macOS 26 Liquid Glass，用 26 SDK 重编自动获得；自定义视图可 `.glassEffect()`。部署目标定 macOS 26.0，不写降级分支。
- 构建/分发：Xcode Archive → Developer ID 签名 + Hardened Runtime → `xcrun notarytool submit --wait` → `xcrun stapler staple`；CI 用 macOS runner。

### 4.7 GRDB 速查（详见 §3 章正文）
- 连接：`DatabasePool(path:configuration:)`，`config.prepareDatabase { db in try db.execute(sql:"PRAGMA foreign_keys=ON") ... }`。
- 迁移：`var m = DatabaseMigrator(); m.registerMigration("id"){ db in try db.create(table:){...} 或 db.execute(sql:DDL) }; try m.migrate(dbPool)`。
- 写：`try await dbPool.write { db in try record.insert(db) }`。读：`try await dbPool.read { db in try Meeting.fetchAll(db) }`。
- 命名参数（铁律）：`try db.execute(sql:"... :k", arguments:["k": v])`。
- FTS5：`db.create(virtualTable:"transcript_ft",using:FTS5()){ t in t.synchronize(withTable:"transcripts"); t.column("transcript") }`；查 `FTS5Pattern` + `MATCH` + `ORDER BY rank`。
- 观察：`ValueObservation.tracking{ db in try Meeting.order(...).fetchAll(db) }.start(in:dbPool, scheduling:.immediate, onError:, onChange:)`。
- 旧库导入：文件拷贝 + `migrator.migrate`（同 schema 早期版）；或 `ATTACH DATABASE` + `INSERT OR IGNORE INTO ... SELECT ...`（异 schema）。

---

## 章节地图（原文档 → Swift 版）

| Swift 版章节 | 内容 | 源（原文档章节） |
|---|---|---|
| §0/§1（本文件） | 使用说明 + 总览 + 架构 + 技术栈 + 约定 + 数据契约 + API 速查 | 原 §0/§1 + 全局 |
| §2 | 应用骨架·依赖装配·权限·分发·CI | 原 §6 + §17 + §24 + §25 |
| §3 | 数据层 GRDB（schema/迁移/Record/Repository/FTS5/旧库导入） | 原 §3 + §16.1/§16.2 + §17.11 |
| §4 | 音频设备发现与硬件检测 | 原 §7 |
| §5 | 音频捕获与音频流 | 原 §8 |
| §6 | 音频管线：混音/VAD/电平监控 | 原 §9 |
| §7 | 录音编排·状态·落盘·增量恢复·偏好 | 原 §10 |
| §8 | 音频导入·重转录·解码 | 原 §11 |
| §9 | 转录引擎统一抽象 + Whisper（WhisperKit） | 原 §12 + §11.7 |
| §10 | Parakeet 转录引擎（FluidAudio） | 原 §13 |
| §11 | 本地转录引擎：Qwen3-ASR（MLX）+ Canary-Qwen-2.5B | 新增（用户要求） |
| §12 | 云端流式转录引擎：ElevenLabs Scribe v2 / AssemblyAI Universal-3 / Deepgram | 新增（用户要求）+ 原 transcript_settings |
| §13 | 摘要引擎·本地 LLM(MLX)·模板系统 | 原 §14 |
| §14 | 云端 LLM 提供商客户端 + 统一抽象 + Keychain | 原 §15 |
| §15 | 摘要处理服务（分块/结构化/聚合/状态） | 原 §2 + §4 |
| §16 | 通知与分析 | 原 §16.4/§16.5 |
| §17 | SwiftUI：应用框架·导航·全局状态模型 | 原 §18 |
| §18 | SwiftUI：录音控制与转录展示 | 原 §19 |
| §19 | SwiftUI：模型管理与设置 | 原 §20 |
| §20 | SwiftUI：AI 摘要·富文本编辑器·侧边栏·会议详情 | 原 §21 |
| §21 | SwiftUI：首启引导·导入·更新·基础组件 | 原 §22 |
| §22 | 服务层·工具库·类型契约 | 原 §23 |

---
