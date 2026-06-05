export const meta = {
  name: 'meetily-swift-chapters',
  description: '并行把 Meetily 复刻规格各章改写成 Swift 原生版本，每章写入独立文件',
  phases: [
    { title: 'WriteChapters', detail: '每个 agent 读取奠基文档+原文行段，改写成 Swift 章节文件' },
  ],
}

const FOUNDATION = '/Users/joyzhang14/Projects/My-Meeting/spec-build/00-foundation.md'
const SRC = '/Users/joyzhang14/Desktop/Obsidian/Meetily 项目复刻规格说明.md'
const OUT = '/Users/joyzhang14/Projects/My-Meeting/spec-build'

const CHAP_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  properties: {
    chapter: { type: 'string' },
    file: { type: 'string' },
    lineCount: { type: 'number' },
    headingCount: { type: 'number' },
    notes: { type: 'string' },
  },
  required: ['chapter', 'file', 'lineCount'],
}

// 每章：n=新章号, title, file=输出文件名, reads=原文行段说明, guide=改写要点
const chapters = [
  {
    n: 2, title: '应用骨架·依赖装配·权限·分发·CI', file: '02-app-skeleton.md',
    reads: '原§6(Tauri入口/命令注册/托盘/首启引导) offset=3077 limit=475；原§17(Tauri配置/Cargo/build.rs/config/plist/templates/icons) offset=11055 limit=731；原§17.12(屏幕权限自检) offset=12053 limit=28；原§24(前端构建/脚本) offset=16734 limit=670；原§25(根工程/llama-helper/CI/脚本) offset=17404 limit=606',
    guide: '改写要点：① tauri::Builder 整套装配 → @main SwiftUI App + Scene(WindowGroup/Settings/MenuBarExtra)。原"插件恰好5个/.manage状态恰好4个/.setup顺序/退出清理"改写为 Swift App 启动序列：建 GRDB 库→请求通知授权→预热转录引擎(prewarm)→初始化摘要 ModelManager(失败降级惰性)→解析内置模板目录；退出时清理数据库连接/checkpoint。② tray.rs → MenuBarExtra(.window)（深控用 NSStatusItem/MenuBarExtraAccess）。③ onboarding.rs 持久化 → OnboardingModel + UserDefaults 或 GRDB。④ tauri.conf.json 窗口/打包/资源 → project.yml(XcodeGen) target 设置 + Info.plist；capabilities → entitlements(见奠基 §2.5)。⑤ build.rs/ffmpeg build → Xcode build phase/无额外脚本（无 ffmpeg）。⑥ templates/*.json + icons → Resources（保留模板文件名 psychatric 拼写）。⑦ updater 插件 → Sparkle(appcast.xml/EdDSA/SUFeedURL/SUPublicEDKey/SPUStandardUpdaterController)。⑧ CI build.yml → GitHub Actions macOS runner：xcodegen generate→archive→Developer ID 签名(Hardened Runtime)→xcrun notarytool submit --wait→xcrun stapler staple→生成/上传 appcast。⑨【构建方式·重点】本项目用 XcodeGen：必给完整 project.yml 骨架(name/options/settings.base 与 xcconfig 优先级说明/packages 段列全部 SPM 依赖照奠基 §1.4/targets 段 App target 含 sources、dependencies、Info.plist 注入、entitlements、Signing.xcconfig 引用、最低部署 macOS 26、arch arm64)。说明工作流：改 .swift 文件后必跑 `xcodegen generate`。必给项目根 CLAUDE.md 内容(含此 xcodegen 规则 + 个人偏好占位)，并说明 CLAUDE.md 与 *.xcodeproj 均加入 .gitignore；给完整 .gitignore(含 *.xcodeproj、CLAUDE.md、Signing.local.xcconfig、DerivedData、.build、*.sqlite 等)。必给：完整 Info.plist keys、完整 entitlements、Signing.xcconfig 形态、一个 GitHub Actions workflow 骨架(先 brew install xcodegen && xcodegen generate)、所需 Secrets 清单(Sparkle EdDSA 私钥/Developer ID 证书/公证 API key/App Store Connect Key)。删除：Windows/Linux 签名脚本、Docker、GPU feature 矩阵、cargo workspace、llama-helper crate（仅一句说明：本地 LLM 改为进程内 MLX，详见 §13）。',
  },
  {
    n: 3, title: '数据层 GRDB（schema·迁移·Record·Repository·FTS5·旧库导入）', file: '03-persistence.md',
    reads: '原§3(后端 DatabaseManager 初始化/连接/方法清单/序列化/事务/SchemaValidator) offset=1574 limit=542；原§16.1-16.2(前端 AppState/本地 Rust DB/迁移/导入/首启检测) offset=10089 limit=447',
    guide: '奠基 §3 已给统一 schema、Record 雏形、分块算法。本章给完整落地：① DatabasePool 配置 + prepareDatabase(PRAGMA foreign_keys=ON/journal_mode=WAL/synchronous=NORMAL)。② DatabaseMigrator 全部 10 个 registerMigration(标识符照搬原文件名，按奠基 §3.1 顺序)，每个迁移给 db.create(table:)/db.execute(sql:DDL)。SQLite 不支持完整 ALTER 的"建新表→拷数据→删→改名"模式照搬(如 add_openrouter_api_key)。③ 全部 Record 类型完整定义(Meeting/Transcript/SummaryProcess/TranscriptChunk/Settings/TranscriptSettings/MeetingNote/Licensing)，注意 Settings/TranscriptSettings 列名是 camelCase 不做 snake_case 转换。④ Repository 方法清单(签名形态)：把原 DatabaseManager 的每个公开方法(get_meetings/get_meeting/save_transcript/save_meeting_title/delete_meeting/update_summary_process/get_summary/save_model_config/get_api_key/save_transcript_config/search_transcripts/profile 等)映射成 async Repository 方法，逐一保留行为契约。⑤ 序列化约定：action_items/key_points/result/metadata/customOpenAIConfig 等存 JSON 字符串(照搬)；时间戳 ISO8601 字符串；id 用 UUID().uuidString。⑥ FTS5：transcripts 全文搜索外部内容表+触发器同步，FTS5Pattern+MATCH+rank；中文分词注意(unicode61 按字切，可选 trigram)。⑦ ValueObservation 让会议列表/transcript 自动刷新。⑧ 旧库检测与导入(原 check_first_launch/detect_legacy_database/check_homebrew_database/import_and_initialize_database/initialize_fresh_database)：文件拷贝+migrate(同 schema)或 ATTACH DATABASE+INSERT OR IGNORE SELECT(异 schema)；首启流程。⑨ 铁律：命名参数字典、不可重入(奠基 §2.3)。⑩ SchemaValidator → GRDB 迁移自带版本校验，说明等价。删除：两套库并存、aiosqlite、sqlx 宏。',
  },
  {
    n: 4, title: '音频设备发现与硬件检测', file: '04-audio-devices.md',
    reads: '原§7(设备枚举/麦克风/扬声器/平台实现/蓝牙识别/热插拔/回退/系统活动检测/硬件能力检测) offset=3552 limit=956',
    guide: '改写要点：① configuration.rs 核心类型(AudioDevice/DeviceType/采样率配置等)→ Swift struct/enum。② discovery.rs 设备枚举 → Core Audio AudioObjectGetPropertyData(kAudioHardwarePropertyDevices)；默认输入/输出 → kAudioHardwarePropertyDefaultInputDevice/DefaultOutputDevice。③ microphone.rs/speakers.rs 默认/内置设备 → 读设备名/UID/TransportType。④ platform/{macos}.rs → 直接 Core Audio(删 windows/linux 分支)。⑤ device_detection.rs 蓝牙/有线识别+自适应缓冲 → 读 kAudioDevicePropertyTransportType==Bluetooth；AirPods 识别；自适应缓冲大小逻辑照搬。⑥ device_monitor.rs 热插拔 → AudioObjectAddPropertyListenerBlock 监听设备增删/默认切换，AsyncStream<DeviceEvent> 暴露；AirPods 切换改 AVAudioEngine 输入格式需 removeTap+按新格式 installTap+重启(照搬防抖/蓝牙抖动过滤)。⑦ fallback.rs 蓝牙→内置回退策略(macOS)照搬逻辑。⑧ system_detector.rs 系统音频活动检测照搬。⑨ hardware_detector.rs 硬件能力检测+自适应 Whisper 配置 → 用 ProcessInfo/sysctl 探测核数/内存/芯片，产出 HardwareProfile 指导转录并发(注意 WhisperKit 已内置 concurrentWorkerCount，HardwareProfile 主要用于 Parakeet/资源约束)。⑩ 暴露的命令 → AudioDeviceService 方法(见奠基 §1.6)。保留所有阈值/魔法常量/蓝牙型号识别逻辑。删除 cpal、Windows/Linux 平台实现。',
  },
  {
    n: 5, title: '音频捕获与音频流', file: '05-audio-capture.md',
    reads: '原§8(AudioChunk 数据结构/麦克风 CPAL 流/系统音频跨平台外观/macOS Core Audio tap/重采样位置/后端选择/系统音频监控命令) offset=4508 limit=549',
    guide: '改写要点：① AudioChunk 及相关类型(samples/sampleRate/channels/timestamp/source) → Swift struct(Sendable)，保留时间戳语义(用于对齐与回放同步)。② audio/stream.rs 麦克风(cpal 后端) → AVAudioEngine.inputNode.installTap(读真实 inputFormat)，回调里 AVAudioConverter 转 16kHz mono Float32；照搬 AVAudioConverter 流式坑(喂一次 .haveData 之后 .noDataNow 绝不 .endOfStream)与 ObjC try/catch 兜 NSException(参考奠基 §4.4 与 My-Portrait 模式)。③ capture/system.rs 跨平台外观 → SystemAudioService 协议(默认 SCK 后端)。④ capture/core_audio.rs macOS tap → 两个后端：默认 ScreenCaptureKit SCStream(capturesAudio/sampleRate48k/channelCount2/excludesCurrentProcessAudio)；备选 Core Audio process tap(CATapDescription+AudioHardwareCreateProcessTap+AggregateDevice+IOProc，读 kAudioTapPropertyFormat)。备选后端加"全零检测自动回退 SCK"(奠基铁律#3)。⑤ 重采样发生位置(关键)：照搬原文逻辑——录音路径保留原采样率/格式，转录路径单独重采样到 16k mono；用 AVAudioConverter。⑥ backend_config.rs 后端选择/持久化 → AudioBackend enum(screenCaptureKit/coreAudioTap) + 偏好存储(get/set_audio_backend)。⑦ system_audio_commands.rs 监控命令+事件 → SystemAudioMonitor + AsyncStream。保留两路捕获同时进行、50ms 窗口对齐意图(详细对齐在 §6)。删除 cpal、Windows/Linux。',
  },
  {
    n: 6, title: '音频管线：混音·VAD·电平监控', file: '06-audio-pipeline.md',
    reads: '原§9(双路并行管线/pipeline.rs/audio_processing.rs DSP/vad.rs/ffmpeg_mixer/level_monitor/buffer_pool/diagnostics/batch_processor/post_processor) offset=5057 limit=694',
    guide: '改写要点：① 双路并行管线总览(录音路径 vs 转录路径)照搬，这是核心架构。② pipeline.rs：ring buffer 对齐 50ms 窗口 → 录音路径过 ProfessionalAudioMixer(RMS ducking/防削波)落盘；转录路径过 VAD 只送语音片段。用 Swift actor 编排两路；环形缓冲用自写 SPSC 或 AsyncStream。完整保留窗口大小/对齐/双路分流逻辑与所有魔法常量。③ audio_processing.rs DSP 工具箱 → Accelerate vDSP：RMS(vDSP_rmsqv)、混音(vDSP_vadd)、增益/ducking(vDSP_vsmul)、防削波/limiter(vDSP_vclip + look-ahead)。逐个 DSP 函数映射，保留 ducking 阈值/平滑系数/limiter 参数等常量。④ vad.rs(silero 连续 VAD) → FluidAudio VadManager(Silero CoreML/ANE)：512 样本/32ms、阈值、进入/退出语音的连续帧计数、min/max 段长(照搬原状态机参数)；模型未就绪退化为 vDSP RMS 能量 VAD。⑤ ffmpeg_mixer.rs(保留但未接入实时) → 说明：保留自适应混音器作为离线/导入混音(用 vDSP)，实时管线用 ProfessionalAudioMixer。⑥ ffmpeg.rs(定位/自动安装 ffmpeg) → 删除(AVFoundation 原生解码，无需 ffmpeg)，仅一句说明。⑦ level_monitor/simple_level_monitor 电平监控 → LevelMonitor(vDSP RMS→dB)，AsyncStream/@Observable 推 UI 电平条。⑧ buffer_pool.rs(f32 缓冲复用) → Swift 缓冲池(可选，说明用 ContiguousArray 复用)。⑨ diagnostics/batch_processor(指标批处理)/post_processor(转录文本后处理) 照搬逻辑映射。⑩ ebur128 响度归一化 → vDSP 近似或参考 SignalKit BS.1770(非基线必需，说明)。删除 nnnoiseless(降噪可选 DeepFilterNet3 CoreML)、ffmpeg。',
  },
  {
    n: 7, title: '录音编排·状态·落盘·增量恢复·偏好', file: '07-recording.md',
    reads: '原§10(RecordingState 线程安全状态/RecordingManager 编排/recording_commands/recording_saver 落盘/incremental_saver 增量与崩溃恢复/recording_preferences/level_monitor/落盘产物) offset=5751 limit=811',
    guide: '改写要点：① RecordingState(recording_state.rs 线程安全核心状态) → Swift actor RecordingState 或 @MainActor @Observable RecordingStateModel(状态机：idle/recording/paused；elapsed；当前会议)。保留状态机迁移规则。② RecordingManager(高层编排) → actor RecordingManager：start/stop/pause/resume，编排捕获(§5)+管线(§6)+落盘+转录触发。保留编排顺序与错误处理。③ recording_commands.rs → 映射奠基 §1.6 RecordingManager 方法。④ recording_saver.rs 会话落盘协调 → 用 AVAudioFile 写音频(Float32→CAF，奠基铁律#7)；会议文件夹结构(folder_path)；transcript 入库；保留落盘产物清单与命名约定。⑤ incremental_saver.rs 增量保存+崩溃恢复 → 周期 checkpoint(WAV/CAF 分片+meta)，崩溃后 recover_audio_from_checkpoints/cleanup_checkpoints/has_audio_checkpoints。完整保留 checkpoint 间隔/恢复算法/WAL 清理。⑥ recording_preferences.rs → RecordingPreferences(@AppStorage/GRDB)：录音目录(default/open/select)、音频后端、其它偏好。⑦ level_monitor 交互层 → 复用 §6 LevelMonitor。⑧ 落盘产物总览：会议文件夹布局(音频文件+transcript+checkpoints)照搬。保留所有时序/魔法常量/文件命名。',
  },
  {
    n: 8, title: '音频导入·重转录·解码', file: '08-audio-import.md',
    reads: '原§11(decoder 解码重采样/common 工具/import 导入/retranscription 重转录/批处理 VAD 救赎时间/transcription 抽象与实时工作线程池/已废弃) offset=6562 limit=876',
    guide: '改写要点：① decoder.rs(symphonia/ffmpeg 解码+重采样) → AVAudioFile(forReading) 或 AVAssetReader(设 AVSampleRateKey:16000 解码时顺带重采样下混)，支持 mp3/m4a/aac/flac/wav；删 ffmpeg/symphonia。保留解码后处理/格式校验逻辑。② common.rs 共用工具映射。③ import.rs 音频文件导入(select_and_validate/validate/start/cancel/is_in_progress) → AudioImportService：.fileImporter 选文件、校验时长/格式、后台解码→转录→入库、进度/取消(Task.cancel)。保留校验规则与魔法常量(支持的扩展名/最大时长等)。④ retranscription.rs 重转录(start/cancel/is_in_progress) → RetranscriptionService：对已录会议用不同引擎/语言重转录，更新 transcripts。⑤ 批处理 VAD 救赎时间(魔法常量)：完整保留该常量及解释(用于批量 VAD 补救边界片段)。⑥ transcription/ 转录抽象与实时工作线程池 → 这正是奠基 §1.6 的 TranscriptionEngine 统一协议来源：把"统一转录接口 + 实时 worker 池"映射为 §9 的 TranscriptionEngine 协议 + actor 串行 + WhisperKit 内置并发；本章说明导入/重转录如何复用该抽象。⑦ 与 recording_saver 的关系(仅导入相关)说明。删除已废弃文件。',
  },
  {
    n: 9, title: '转录引擎统一抽象 + Whisper（WhisperKit）', file: '09-whisper.md',
    reads: '原§12(WhisperEngine 核心/单实例命令与全局引擎/WHISPER_MODEL_CATALOG/下载URL映射/命令清单/并行批量转录子系统/硬件画像交互/系统资源监控/依赖与feature) offset=7438 limit=685；并参考原§11.7转录抽象 offset=7267 limit=142',
    guide: '改写要点：① 先定义统一 TranscriptionEngine 协议(奠基 §1.6)：loadModel/transcribe([Float],language,task)->[TranscriptSegment]/stream(...)；TranscriptSegment{text,audioStartTime,audioEndTime,duration,speaker,confidence}。② WhisperEngine(actor) 实现协议，内部用 WhisperKit(奠基 §4.1)：WhisperKit(WhisperKitConfig(model:downloadBase:prewarm:load:))；transcribe(audioArray:decodeOptions:)->[TranscriptionResult]；DecodingOptions(task:.transcribe/.translate,language,wordTimestamps,chunkingStrategy:.vad,concurrentWorkerCount)。TranscriptionSegment.start/end/duration→直接映射。auto-translate=task:.translate+language:nil。③ WHISPER_MODEL_CATALOG(名→大小→URL) → WhisperKit.fetchAvailableModels()+download(variant:progressCallback:)，模型名即编码大小，downloadBase 指向 Application Support；保留"可用模型清单"概念但说明 WhisperKit 自管 URL。④ 命令清单(whisper_init/get_available_models/load_model/.../download_model/cancel_download/delete_corrupted_model) → WhisperEngine 方法(奠基 §1.6)，保留每个的行为(校验就绪/取消下载/删损坏)。⑤ 并行批量转录子系统(原按系统资源算 worker) → WhisperKit 内置 chunkingStrategy:.vad + concurrentWorkerCount(macOS 默认16) 替代；但保留对外的"并行处理状态/进度/暂停恢复/资源约束"语义(原 get_parallel_processing_status 等)：用 Task + Progress + AsyncStream 暴露进度，calculate_optimal_workers 改为读 HardwareProfile 设置 concurrentWorkerCount。⑥ 与 HardwareProfile 交互(§4)。⑦ system_monitor.rs 系统资源监控 → ProcessInfo/sysctl/内存压力。⑧ prewarm 铁律(奠基#5)。⑨ 置信度(avgLogprob/noSpeechProb)→ ConfidenceIndicator。删除 whisper-rs/Cargo feature/GPU 矩阵。',
  },
  {
    n: 10, title: 'Parakeet 转录引擎（FluidAudio）', file: '10-parakeet.md',
    reads: '原§13(Parakeet 是什么/依赖/模块装配/模型表示与文件布局/推理流水线/引擎门面/下载与进度/命令层与单例/统一接口对接/与Whisper差异) offset=8123 limit=543',
    guide: '改写要点：① ParakeetEngine(actor) 实现 §9 的 TranscriptionEngine 协议，内部用 FluidAudio(奠基 §4.2)：AsrModels.downloadAndLoad(version:.v3 多语言/.v2 英语)；AsrManager.configure(models:)；transcribe([Float],source:.system/.microphone)->ASRResult。ASRResult{text,confidence,duration,tokenTimings}→映射 TranscriptSegment。② 模型表示与文件布局(原 ort ONNX 模型文件) → FluidAudio CoreML(.mlmodelc)，AsrModels 自管；保留"模型版本/语言"概念(v2 英语/v3 多语言)。③ 推理流水线(model.rs 方法)照搬语义但底层换 FluidAudio。④ 引擎门面 parakeet_engine.rs → ParakeetEngine。⑤ 下载与进度(核心算法)：FluidAudio 未公开下载百分比 → 用 DownloadUtils.enforceOffline + swift-huggingface 自管下载 3 个 CoreML 文件的进度，再 AsrModels.load(from:)；保留 download/retry/cancel/delete_corrupted 命令语义。⑥ 命令层与全局单例 → 奠基 §1.6 ParakeetEngine 方法。⑦ 与统一转录接口/provider 选择对接：TranscriptionService 按 transcript_settings.provider 分发。⑧ 与 Whisper 能力/平台差异：Parakeet 更快(120-190×)、ANE、英/欧语强；FluidAudio 另带 VAD/diarization。删除 ort/ONNX Runtime。',
  },
  {
    n: 11, title: '本地转录引擎：Qwen3-ASR（MLX）+ Canary-Qwen-2.5B', file: '11-local-asr-extra.md',
    reads: '可选参考原§13的模型管理/下载/进度模式 offset=8353 limit=200（用于 Qwen3 模型管理写法对齐）',
    guide: '本章为新增引擎(用户要求)，实现 §9 的 TranscriptionEngine 协议。\n## Qwen3-ASR(本地,MLX)——可进程内落地\n包 soniqo/speech-swift exact 0.0.20(原 ivan-digital/qwen3-asr-swift 已改名)，import Qwen3ASR。Qwen3ASREngine(actor) 实现协议：\n- 加载 let model=try await Qwen3ASRModel.fromPretrained()(默认0.6B,下载到~/Library/Caches/qwen3-speech/)；离线/指定模型 fromPretrained(modelId:offlineMode:)【完整命名参数标注"以Xcode Quick Help实测为准"】。可升 mlx-community/Qwen3-ASR-1.7B-8bit(~2.46GB,精度速度甜点)/0.6B-8bit/1.7B-4bit。\n- 转录(同步) model.transcribe(audio:samples16kMonoF32,sampleRate:16000)；language:/context:(词汇偏置)参数底层有能力但 Swift 是否暴露"需Xcode实测确认"。\n- 词级时间戳需额外加载 Qwen/Qwen3-ForcedAligner-0.6B,用 Qwen3ForcedAligner.align()(非默认)。\n- 语言52种(中/英/日+22中文方言),中文优势明显,TTFT~92ms。\n- MLX 内存提示(纯mlx-swift路径):MLX.GPU.set(cacheLimit:)、推理后 MLX.GPU.clearCache()、autoreleasepool{}包推理。\n- 模型管理(列出/下载/删除/进度/校验):用 swift-huggingface downloadSnapshot(progressHandler:)自管进度,删除=删 models--org--name 目录,校验 CryptoKit.SHA256。给完整"加载→下载→转录→拿结果"调用形态。\n## Canary-Qwen-2.5B(NVIDIA,英语)——暂不支持进程内,如实标注\n如实写明:nvidia/canary-qwen-2.5b 是 SALM(FastConformer+内嵌Qwen3-1.7B LLM,可ASR也可LLM摘要,仅英语,CC-BY-4.0,WER5.63)。但在 Apple Silicon 纯Swift 当前【无任何落地路径】:无 MLX/CoreML/ONNX 转换版,mlx-audio/sherpa-onnx/FluidAudio 均只支持 Canary-1B-v2 等普通 encoder-decoder 变体而非此 SALM,连 mlx-audio 本地 server 也跑不了它,NeMo(Python)在 Mac 无 GPU 加速不实用。\n给出 CanaryEngine 占位设计(实现协议但 isAvailable=false,loadModel 抛 unsupported,UI 显示"即将支持/需更新")。给出三条务实退路:①英语端侧改用 FluidAudio Parakeet(§10);②多语用 Qwen3-ASR;③"ASR+摘要"解耦=转录用 Qwen3/Parakeet+摘要交 MLX 本地 LLM(§13)。④可选:本地 mlx-audio server(Process 自启+URLSession 调 /v1/audio/transcriptions)能跑 Qwen3/Whisper/Parakeet/Canary-1B-v2 但【不含 Canary-Qwen-2.5B】,写清边界。给"本地 ASR 引擎能力对比表"(WhisperKit/Parakeet/Qwen3-ASR/Canary-Qwen:运行方式/加速/语言/流式/时间戳/大小/推荐场景)。明确标注未核实项需 Xcode 实测。',
  },
  {
    n: 12, title: '云端流式转录引擎：ElevenLabs Scribe v2 / AssemblyAI Universal-3 / Deepgram', file: '12-cloud-streaming.md',
    reads: '可选参考原§11.7转录抽象与实时工作线程池 offset=7267 limit=142（对齐统一接口）；transcript_settings 表键(elevenLabsApiKey/deepgramApiKey/whisperApiKey 等)见奠基§3.1',
    guide: '本章为新增(用户要求)。三家云端实时流式转录，纯 URLSessionWebSocketTask(无 SDK)，实现 §9 的统一 TranscriptionEngine 协议的流式变体。设计 protocol StreamingTranscriptionEngine: Actor { var state:EngineState; var segments:AsyncStream<TranscriptSegment>; func connect(config:) async throws; func push(pcm16:Data) async; func flush() async; func finish() async }，对齐 TranscriptSegment{kind(.partial/.final),text,audioStartTime,audioEndTime(秒,相对流开始),duration,speaker:String?,confidence,words}。\n## ElevenLabs Scribe v2 Realtime\nwss://api.elevenlabs.io/v1/speech-to-text/realtime(区域变体 us/eu/in)。鉴权:header xi-api-key 或 query ?token=(单次token,15min过期,客户端推荐)。上行=WebSocket文本帧+JSON,音频base64:{"message_type":"input_audio_chunk","audio_base_64":"<b64>","sample_rate":16000,"commit":false}。query:model_id=scribe_v2_realtime、language_code、audio_format=pcm_16000、commit_strategy(manual/vad)、include_timestamps、keyterms、vad_*。下行:session_started/partial_transcript(中间)/committed_transcript(定稿)/committed_transcript_with_timestamps(词级,用logprob)/error类。【限制:实时不支持说话人diarization(批量版才有),speaker置nil】。结束:直接关socket(manual时先发commit:true)。~$0.28/h。\n## AssemblyAI Universal-Streaming(Universal-3)\nwss://streaming.assemblyai.com/v3/ws(EU streaming.eu)。鉴权:query ?token=(=API key 或临时token:GET /v3/token,header Authorization:<key>,query expires_in_seconds 1-600)。上行=裸二进制帧发PCM16字节,query encoding=pcm_s16le、sample_rate=16000,每帧50-1000ms。query:speech_model(universal-streaming-english/multilingual)、format_turns、speaker_labels、max_speakers、end_of_turn_confidence_threshold、max/min_turn_silence。下行:Begin/Turn(核心,turn_order/end_of_turn(false=partial,true=定稿)/transcript/turn_is_formatted/speaker_label/words[]{text,start,end(毫秒!),confidence,speaker})/Termination。控制:UpdateConfiguration/ForceEndpoint(=flush)/KeepAlive/Terminate。【结束必须发{"type":"Terminate"}等Termination,否则3h后自动关并计费】。实时diarization最完整。$0.15/h(最便宜)。\n## Deepgram 流式(nova-3)\nwss://api.deepgram.com/v1/listen。鉴权:header Authorization:Token <key>。上行=裸二进制PCM字节,query encoding=linear16&sample_rate=16000&channels=1&interim_results=true&smart_format=true&diarize=true&model=nova-3(多语 language=multi)。下行:Results{is_final(false=interim)/speech_final/channel.alternatives[0]{transcript,confidence,words[]{word,start,end(秒!),confidence,speaker(整数)}}}/Metadata/UtteranceEnd/SpeechStarted。控制(文本帧):KeepAlive(必须3-5s发,否则10s断)/Finalize(=flush)/CloseStream(结束,等Metadata)。~$0.46/h。\n## 统一适配与时间轴对齐(关键)\n给三家 Adapter + 适配要点表(push/partial判定/final判定/flush/finish/心跳)。【时间轴归一化】各家单位不同(AAI毫秒/DG秒/EL需开include_timestamps)必须在适配层统一为"秒、相对本次流开始";App层维护streamStartHostTime(采集首帧mach时间),所有段换算相对它,实现云端段/本地段/录音文件回放对齐。speaker归一化为String(AAI"A"/DG整数→String,EL置nil)。partial仅驱动UI(收到同turn下个partial/final整体替换),只有final落库。断流重连:指数退避,记accumulatedOffset(上段流最大end)累加保证时间轴连续;EL token 15min过期长会议要提前刷新。给 Swift URLSessionWebSocketTask 三家收发伪代码。给"云端流式服务对比表"(端点/鉴权/音频上行base64vs二进制/中间结果/词时间戳/实时说话人/语言/结束握手/心跳/定价/场景)。选型结论:会议多人选 AssemblyAI(diarization完整+turn协议+最便宜)或 Deepgram(迁移成本低);ElevenLabs实时无speaker适合单人。API key存 Keychain(transcript_settings.*ApiKey 列保留兼容)。标注定价/EL语言数/EL model_id 精确字符串为待实测项。',
  },
  {
    n: 13, title: '摘要引擎·本地 LLM(MLX)·模板系统', file: '13-summary-engine.md',
    reads: '原§14(目录与装配/整体设计何时云端何时本地sidecar/命令清单/摘要命令层/编排层/算法与提示词层/多provider HTTP客户端/内置AI模型注册表/GGUF模型管理器/内置AI命令与全局状态/sidecar子进程生命周期/内置AI高层客户端/模板系统/与lib.rs装配) offset=8666 limit=770',
    guide: '改写要点：① 整体设计(何时云端何时本地) → SummaryService 按 provider 分发：云端走 §14 客户端，built-in 走进程内 MLX。② 命令清单(api_process_transcript/api_get_summary/api_save_meeting_summary/api_cancel_summary/api_list_templates/...) → SummaryService+TemplateService 方法(奠基 §1.6)。③ 编排层 service.rs → SummaryService(actor)：调度分块(奠基 §3.4)+逐块 LLM+聚合+状态写 summary_processes+取消(Task)。④ 算法与提示词层 processor.rs → 照搬摘要 prompt 结构(奠基 §3.5)与逐块容错。⑤ 多 provider HTTP 客户端 llm_client.rs → 复用 §14 统一 SummaryProvider。⑥ 内置 AI(原 llama-helper sidecar/GGUF) 全部改为【进程内 MLX】(奠基 §4.3)：BuiltInAIService 用 MLXLLM(LLMRegistry.qwen3_1_7b_4bit 等)+MLXStructured 约束解码保证 SummaryResponse 合法 JSON；删除 sidecar 子进程生命周期(force_shutdown_sidecar)、GGUF model_manager、llama-helper。⑦ 内置 AI 模型注册表/常量(原 models.rs) → BuiltInModelRegistry(候选 qwen3-1.7b/4b/gemma3-1b/llama3.2-3b)；推荐模型/可用摘要模型逻辑(builtin_ai_get_recommended_model/get_available_summary_model)保留。⑧ 内置 AI 命令(list/download/cancel/delete/is_ready) → swift-huggingface 下载进度+CryptoKit 校验。⑨ 模板系统 templates/(会议摘要模板 JSON,含 psychatric_session.json 拼写) → TemplateService 从 Resources 加载,list/get_details/validate；保留模板文件名/结构。给 SummaryResponse 结构化输出三路(云端 json_schema / Ollama format / MLX MLXStructured)如何统一 JSONDecoder 收口。',
  },
  {
    n: 14, title: '云端 LLM 提供商客户端 + 统一抽象 + Keychain', file: '14-cloud-llm.md',
    reads: '原§15(目录与装配/共同设计模式/Anthropic/Groq/OpenAI/OpenRouter/Ollama本地服务管理/被summary层调用与分发/ollama metadata上下文窗口缓存/前端调用契约) offset=9436 limit=603',
    guide: '改写要点：① 共同设计模式(anthropic/groq/openai 同构) → 统一 protocol SummaryProvider(奠基 §4.5)：listModels/generateNotes/streamNotes，全部 URLSession+SSE(奠基 §4.5 给了各家契约)。② Anthropic 客户端 → AnthropicProvider：POST /v1/messages,x-api-key+anthropic-version,SSE(message_start/content_block_delta/message_stop),结构化 output_config.format 或 tool_use；最新模型 id(claude-opus-4-8/sonnet-4-6/haiku-4-5)。③ Groq/OpenAI/OpenRouter → OpenAICompatibleProvider(baseURL/apiKey/headers)工厂复用(Groq baseURL 含 /openai/v1；OpenRouter /api/v1 + 列模型 /api/v1/models + HTTP-Referer)；OpenAI response_format json_schema(strict)。④ Ollama 客户端(本地服务管理)：OllamaProvider，/api/chat(NDJSON 流式)、/api/tags 列模型、/api/pull 拉模型带进度(total/completed)、/api/show 上下文长度(model_info["<arch>.context_length"])、/api/version 探活；本地服务检测/代启动(非沙盒 Process 启 ollama serve 路径 /opt/homebrew/bin/ollama 或 open -a Ollama)。⑤ ollama/metadata.rs 上下文窗口元数据缓存 → 缓存 /api/show 结果。⑥ provider 抽象与分发(被 summary 层调用) → ProviderRegistry(enum ProviderKind→工厂)替代 Rust match。⑦ 前端调用契约(命令名+参数) → 映射奠基 §1.6 的 listModels 方法。⑧ API key 安全:Keychain(kSecClassGenericPassword,service=MyMeeting,account=<provider>,WhenUnlocked,先删后加),settings 表 *ApiKey 列保留兼容但运行时密钥走 Keychain。给完整 SummaryProvider 协议+各实现签名形态+SSE 解析伪代码(Anthropic/OpenAI/Ollama 三种)。删除 reqwest。',
  },
  {
    n: 15, title: '摘要处理服务（分块·结构化·聚合·状态）', file: '15-summary-service.md',
    reads: '原§2(FastAPI 端点/Pydantic 模型/SummaryProcessor/端点总览/生命周期/异常处理) offset=842 limit=732；原§4(结构化输出模型/provider选择/分块算法/逐块摘要/超时重试流式/交互契约/自检) offset=2116 limit=369',
    guide: '本章把原 FastAPI 后端的摘要/会议持久化逻辑【并入应用内服务】(无 HTTP)。改写要点：① 原 Pydantic 请求/响应模型 → Swift Codable(Transcript/MeetingResponse/MeetingDetailsResponse/SaveTranscriptRequest/SaveModelConfigRequest/TranscriptRequest 等,字段名照搬含 camelCase whisperModel/apiKey)。② 原 HTTP 端点(get-meetings/get-meeting/save-meeting-title/delete-meeting/process-transcript/get-summary/save-transcript/get-model-config/save-model-config/.../search-transcripts) → MeetingService/SummaryService 的 async 方法(直接调 Repository,见 §3)，逐个保留输入输出契约与状态码语义(get-summary 的 200完成/202处理中/400失败/404未找到 → Swift 用 enum SummaryStatus 表达)。③ SummaryProcessor 参数清洗算法(两级 chunk_size/overlap 校验+魔法常量)照搬(奠基 §3.4)。④ 结构化输出模型 SummaryResponse(奠基 §3.3)。⑤ provider 选择+API key 解析(奠基 §3.5)+Ollama 按模型名覆盖分块(phi4/llama→10000/1000,其它→30000/1000)照搬。⑥ 逐块摘要循环+单块容错+双形态结果兼容+聚合成整篇 JSON 存 summary_processes.result。⑦ 后台任务:process-transcript 触发后台摘要(Task)返回 process_id,get-summary 查状态;失败标记 failed;result_backup 重生成保护。⑧ 超时/重试/流式总览(无显式超时;唯一重试=结构化校验失败2次;仅 Ollama 流式)照搬。⑨ 全局异常处理与错误约定。⑩ 聚合规则:多 chunk 的多个 SummaryResponse 如何合并成整篇会议纪要(各 Section 的 blocks 拼接,People 去重等)——照搬原 main.py 聚合逻辑(若原文有则详述,无则给合理规则并标注)。删除 FastAPI/uvicorn/CORS/HTTP/pydantic-ai/aiosqlite。',
  },
  {
    n: 16, title: '通知与分析', file: '16-notifications-analytics.md',
    reads: '原§16.1(AppState) offset=10089 limit=17；原§16.4-16.5(通知子系统 manager+commands/分析埋点子系统) offset=10678 limit=377',
    guide: '改写要点：① 通知子系统(notifications/manager+commands) → NotificationService 用 UserNotifications(UNUserNotificationCenter)：request_notification_permission→requestAuthorization；show_notification/show_test/test_with_auto_consent；get/set_notification_settings；set_notification_consent(默认 consent=true);clear_notifications;is_notification_system_ready/initialize_manual;get_notification_stats。保留 consent/settings 语义。② 勿扰(DND/Focus):macOS【无公开 Focus 查询 API】——is_dnd_active/get_system_dnd_status 返回 unknown/false 并说明,set_manual_dnd 走 app 内部标志,发通知用 UNNotificationInterruptionLevel.passive 降级而非检测 DND(奠基 §4.6)。如实标注此降级。③ 分析埋点(analytics/commands,PostHog) → AnalyticsService 用 PostHog Swift(或 URLSession 自报)：init/disable/is_enabled、track_event/identify_user、start/end/is_session_active、全部 track_* 业务事件(meeting started/ended/deleted、recording started/stopped、settings_changed、feature_used、summary generation started/completed/regenerated、model_changed、custom_prompt_used、daily_active_user、user_first_launch、analytics enabled/disabled/transparency_viewed)逐一保留事件名与属性。默认带同意开关。④ AppState(原共享状态) → 说明已由各 @Observable Model + Repository 替代。删除 posthog-rs、console_utils。',
  },
  {
    n: 17, title: 'SwiftUI：应用框架·导航·全局状态模型', file: '17-ui-app.md',
    reads: '原§18(目录/根布局layout/各Context:Config/Transcript/RecordingState/OllamaDownload/Onboarding/ImportDialog/RecordingPostProcessing/主录音页/会议详情路由/私有子组件/设置路由/笔记路由/globals.css/数据流) offset=12081 limit=810',
    guide: '改写要点：① Next.js App Router 页面 → SwiftUI 视图层级 + 导航(NavigationSplitView 侧边栏+详情)。② 根布局 layout.tsx(多 Provider 嵌套) → @main App 的 Scene + .environment 注入根 AppModel(聚合各 @Observable)。③ 每个 React Context → @Observable @MainActor 类(奠基 §2.2 对照表):ConfigContext→ConfigModel、TranscriptContext→TranscriptModel(配合 ValueObservation)、RecordingStateContext→RecordingStateModel、OllamaDownloadContext→OllamaDownloadModel、OnboardingContext→OnboardingModel、ImportDialogContext→ImportDialogModel、RecordingPostProcessingProvider→PostProcessingModel。逐个给状态字段+方法(保留原 Context 暴露的 value/action 语义)。④ 主录音页 page.tsx(Home) → RecordingHomeView。⑤ 会议详情路由 meeting-details → MeetingDetailView。⑥ 设置路由 settings → SettingsView(Settings scene)。⑦ 笔记路由 notes/[id] → NoteView。⑧ globals.css/Tailwind 主题 → SwiftUI 颜色/字体/主题 + macOS 26 Liquid Glass(.glassEffect)。⑨ 数据流小结。保留路由结构/页面职责/各 Context 的数据流向。删除 Next.js/React/Tailwind/Radix。',
  },
  {
    n: 18, title: 'SwiftUI：录音控制与转录展示', file: '18-ui-recording.md',
    reads: '原§19(RecordingControls/RecordingSettings/RecordingStatusBar/DeviceSelection/AudioBackendSelector/AudioLevelMeter/LanguageSelection/languages与audioFormats常量/转录类型/TranscriptView/VirtualizedTranscriptView/ConfidenceIndicator/ChunkProgressDisplay/PermissionWarning/BluetoothPlaybackWarning/ComplianceNotification/EditableTitle/MessageToast/TranscriptPanel/TranscriptSettings) offset=12891 limit=609',
    guide: '改写要点：每个 React 组件 → SwiftUI View(保留布局/交互/状态)。① RecordingControls 主控按钮组 → RecordingControlsView(开始/停止/暂停,绑 RecordingStateModel)。② RecordingSettings 偏好面板。③ RecordingStatusBar 状态条。④ DeviceSelection 设备选择+电平 → 绑 AudioDeviceService+LevelMonitor。⑤ AudioBackendSelector 系统音频后端选择(SCK/CoreAudio tap)。⑥ AudioLevelMeter 电平条(标准+紧凑) → Canvas/Shape 绘制,绑电平 AsyncStream。⑦ LanguageSelection 转录语言。⑧ languages.ts/audioFormats.ts 常量 → Swift 常量(完整语言列表/音频格式照搬)。⑨ 转录类型(types) → 复用 §3.2/§9 TranscriptSegment。⑩ TranscriptView/VirtualizedTranscriptView(生产用虚拟化) → SwiftUI List/LazyVStack + ScrollViewReader(自动滚到底)，实时追加 transcript 段,点击跳音频位置(用 audioStartTime)。⑪ ConfidenceIndicator 置信度小圆点(绑 confidence/avgLogprob)。⑫ ChunkProgressDisplay 分块进度(含 Mini)。⑬ PermissionWarning/BluetoothPlaybackWarning/ComplianceNotification → 各提示视图(保留触发条件/文案语义)。⑭ EditableTitle/MessageToast → 通用组件。⑮ TranscriptPanel/TranscriptSettings 装配。保留所有组件 props→SwiftUI 状态、交互、虚拟化策略。',
  },
  {
    n: 19, title: 'SwiftUI：模型管理与设置', file: '19-ui-settings.md',
    reads: '原§20(设置面板整体Tab结构/ModelSettingsModal摘要模型配置/SummaryModelSettings/WhisperModelManager/ParakeetModelManager/BuiltInModelManager/下载进度组件/偏好与beta设置/旧式弹窗/表单分子组件/常量与类型) offset=13500 limit=480',
    guide: '改写要点：① 设置面板整体 Tab 结构 → SwiftUI TabView 或 Settings scene + 分组(保留 Tab 划分)。② ModelSettingsModal(最大组件,摘要模型配置) → SummaryModelSettingsView：provider 选择(Ollama/Claude/Groq/OpenAI/OpenRouter/Gemini/Custom)、模型选择(动态拉取)、API key 输入(存 Keychain)、自定义 OpenAI 端点配置/测试。保留全部配置项与持久化。③ WhisperModelManager(导出名 ModelManager)/ParakeetModelManager → 模型列表/下载(进度)/删除/校验 UI,绑 §9/§10 引擎；新增 Qwen3-ASR 模型管理(§11)。④ BuiltInModelManager(MLX 内置 AI 模型) → 绑 §13 BuiltInAIService。⑤ 下载进度组件 → SwiftUI ProgressView 绑 Progress/AsyncStream。⑥ 偏好与 beta 设置。⑦ 旧式弹窗 SettingsModal(导出 SettingsModals)。⑧ 表单分子组件 molecules/form-components/* → 可复用 SwiftUI 表单组件。⑨ 转录模型/提供商设置(新增云端流式 ElevenLabs/AssemblyAI/Deepgram 的 API key 输入,见 §12)。保留所有设置项/校验/默认值。',
  },
  {
    n: 20, title: 'SwiftUI：AI 摘要·富文本编辑器·侧边栏·会议详情', file: '20-ui-summary.md',
    reads: '原§21(目录与装配/两套Summary类型+BlockNote类型/AISummary旧版块编辑器/BlockNoteSummaryView三态分发/BlockNoteEditor富文本封装/会议详情面板与按钮组/Sidebar与SidebarProvider/应用框架与品牌/交互点) offset=13980 limit=766',
    guide: '改写要点：① 两套 Summary 类型 + BlockNote 类型 → 复用奠基 §3.3 SummaryResponse/Block/Section；说明前端原有两套类型如何统一。② BlockNote(ProseMirror 块编辑器) → SwiftUI 数据驱动结构化编辑(奠基 §4.6)：List{ForEach($sections){Section{ForEach($blocks){BlockRow}}}}，BlockRow 按 BlockType(heading1/heading2/text/bullet) switch 渲染；块内文本用 macOS 26 TextEditor(text:$attributedString) 富文本或 TextField；编辑直接回写 @Observable 结构化数据(single source of truth);块增删/重排用 onMove/onDelete+工具栏加块菜单。③ AISummary 旧版块编辑器(legacy 渲染路径) → 只读渲染视图(swift-markdown-ui 或 Text(AttributedString(markdown:)))。④ BlockNoteSummaryView 三态分发(loading/生成中/完成) → SummaryView 按 SummaryStatus 分发。⑤ BlockNoteEditor 封装 → RichTextBlockEditor。⑥ 会议详情面板与按钮组 → MeetingDetailView(转录+摘要+笔记 tab,重生成/导出 markdown/复制 按钮)。⑦ Sidebar 与 SidebarProvider(全局会议列表+状态) → SidebarView 绑 ValueObservation 的会议列表,NavigationSplitView。⑧ 应用框架与品牌组件。保留三态分发/编辑器能力/侧边栏交互/导出。删除 BlockNote/ProseMirror/Remirror/Tiptap。',
  },
  {
    n: 21, title: 'SwiftUI：首启引导·导入·更新·基础组件', file: '21-ui-onboarding.md',
    reads: '原§22(目录/引导流程类型/引导状态机OnboardingContext契约/引导外壳与共享组件/四步引导各步/数据库导入与迁移/崩溃恢复TranscriptRecovery/音频文件导入/自动更新updater/使用分析UI/杂项组件/基础UI组件库) offset=14746 limit=659',
    guide: '改写要点：① 引导流程类型/状态机(OnboardingContext 契约) → OnboardingModel(@Observable) 状态机,保留各步骤枚举与迁移。② 引导外壳与共享组件 → OnboardingView 容器。③ 四步引导各步详解 → 四个 SwiftUI 步骤视图(权限/模型下载/偏好等),保留每步内容与校验。④ 数据库导入与迁移 UI(首启检测旧库→导入) → 绑 §3 DatabaseSetup。⑤ 崩溃恢复 TranscriptRecovery → 绑 §7 incremental_saver 的 checkpoint 恢复 UI。⑥ 音频文件导入 UI → 绑 §8 AudioImportService(.fileImporter)。⑦ 自动更新 updater UI → Sparkle(检查更新菜单/弹窗,SPUStandardUpdaterController)。⑧ 使用分析 UI(同意/透明度) → 绑 §16 AnalyticsService。⑨ 基础 UI 组件库 components/ui/* → SwiftUI 等价基础组件(按钮/输入/卡片/对话框等,用原生+少量自定义,删 Radix/shadcn)。保留引导步骤/恢复流程/各对话框交互。',
  },
  {
    n: 22, title: '服务层·工具库·类型契约', file: '22-services-types.md',
    reads: '原§23(类型契约types/常量constants/services Tauri调用单例封装/lib工具库与模型元数据与分析/通用hooks/meeting-details hooks/装配清单) offset=15405 limit=1329',
    guide: '改写要点：① 类型契约(types/) → 集中的 Swift Codable 类型/enum(会议/转录/摘要/设置/模型元数据等)，复用奠基 §3.2/§3.3，补齐前端独有类型。② 常量(constants/) → Swift 常量(语言/音频格式/模型元数据/默认值,完整照搬)。③ services/(Tauri 调用单例封装,前端调 invoke 的封装层) → Swift 服务门面：原每个 service 单例(转录/录音/摘要/模型/设置/通知/分析)映射为对应 actor/Model 的访问封装；说明前端 services 层在 Swift 原生下大多坍缩为直接调用各服务(§1.6 映射)。④ lib/(工具库/模型元数据/分析) → 工具扩展(日期/格式化/markdown 导出/模型元数据表)。⑤ 通用 hooks/ → SwiftUI 自定义 ViewModifier/@Observable 逻辑或 View 扩展(useXxx→对应 Swift 模式)。⑥ meeting-details hooks(会议详情页编排) → MeetingDetailModel 编排逻辑。⑦ 装配清单。保留所有类型字段/常量值/工具函数语义。删除 Tauri invoke 封装(改直接 async 调用)。',
  },
]

phase('WriteChapters')

const buildPrompt = (c) => `你是资深 Swift/macOS 工程文档专家。任务：把"Meetily 复刻规格说明"的第 ${c.n} 章改写成 **纯 Swift 原生 macOS** 版本，写入一个独立的 markdown 文件。

## 必读（按顺序）
1. 先 Read 奠基文档(共享约定·单一事实源)：${FOUNDATION}
   —— 它定义了架构、模块布局、技术栈版本、命名约定、并发映射、GRDB 铁律、数据契约(§3)、技术栈 API 速查(§4)、章节地图。你必须严格遵守它，不要与之冲突，不要重复它已说的通用约定(引用即可)。
2. 再 Read 原始规格对应章节(这是要保留的"行为契约"——算法/数据形状/魔法常量/业务规则/UI 布局/边界情形)，路径：
   ${SRC}
   读取范围：${c.reads}

## 改写规则
- 这是新章节《§${c.n}. ${c.title}》。输出文件第一行就是 \`## ${c.n}. ${c.title}\`，下设 \`### ${c.n}.x\` 小节，风格与原文一致(自然语言说明 + Swift 伪代码/签名形态 + 可照抄的 JSON/SQL/配置)。
- **保留**原章节所有行为/算法细节：魔法常量、数据形状、状态机、边界处理、业务规则、UI 布局与交互、命名(标识符/路径/键名)。这是最有价值的部分，不能丢。
- **替换**技术栈为 Swift 原生等价物(按奠基 §4 与各处映射)。把 Rust/Next.js/Python/Tauri 的具体 API 换成 Swift/SwiftUI/AVFoundation/WhisperKit/FluidAudio/MLX/GRDB/URLSession 等。给真实类名/方法签名(签名形态)。
- **删除**：Windows/Linux 跨平台分支、Docker、GPU feature 矩阵、whisper.cpp/ONNX C 绑定、FastAPI/HTTP 层(摘要逻辑并入服务)、Tauri IPC 管道、ffmpeg、废弃文件、cpal/symphonia/rubato/silero_rs/ebur128/nnnoiseless/reqwest/posthog-rs 等被替换的依赖名(只在"映射/删除说明"里一句带过)。
- 用**简体中文**写说明，所有标识符/类型名/路径/键名/SQL/JSON 用英文原样。
- 跨章引用用**新章号**(见奠基"章节地图")，如"详见 §3""见 §9"。
- 本章特定要点：${c.guide}
- 深度要匹配原章节(原章节很详细，你的 Swift 版应同等详细，去掉被删内容后)。宁可详尽，不要含糊。给出复刻者能照着写代码的结构、签名、契约、伪代码。

## 输出
- 用 Write 把完整章节写入：${OUT}/${c.file}
- 不要把章节内容回传给我(太长)。Write 完成后，只返回结构化结果：chapter、file(完整路径)、lineCount(写入的行数)、headingCount(### 小节数)、notes(50字内：是否有需人工确认的点，如某 API 待 Xcode 实测/某处原文缺失你做了合理假设)。`

const results = await parallel(chapters.map((c) => () =>
  agent(buildPrompt(c), {
    label: `ch${c.n}:${c.title.slice(0, 8)}`,
    phase: 'WriteChapters',
    agentType: 'general-purpose',
    schema: CHAP_SCHEMA,
  })
))

const ok = results.filter(Boolean)
log(`完成 ${ok.length}/${chapters.length} 章`)
return { written: ok }
