# BUILD-LOG · Meetily Swift 复刻构建日志

记录每阶段做了什么、做了哪些假设/偏离、哪些标「待 Xcode 实测确认」需后续验证。

环境：macOS 26.5 · Xcode 26.1.1 · Swift 6.2.1 · arm64 · xcodegen 已装。

---

## 阶段 1 · 脚手架（§2）

### 已做
- 建完整目录树（App/Models/Persistence/Audio/.../Views/Resources/Support）。
- 装配文件：`.gitignore`、`CLAUDE.md`（均按 §2.9/§2.15 照搬，且 .xcodeproj 与 CLAUDE.md 入 .gitignore）。
- `Support/Info.plist`、`Support/MyMeeting.entitlements`、`Support/Signing.xcconfig`（照搬 §2.6/§2.7/§2.8）。
- `project.yml`（XcodeGen，§2.14）。
- App 层源码：`MyMeetingApp.swift`（3 Scene + .commands）、`AppDelegate.swift`（启动序列骨架）、
  `AppModel.swift`（根状态，增量聚合）、`AppConstants.swift`、`OnboardingModel.swift`（§2.11 全量）、
  `UpdaterService.swift`（Sparkle，§2.12）、`MenuBarController.swift`（菜单栏）、
  `Views/RootView.swift` + `Views/SettingsView.swift`（占位）。

### 假设 / 偏离（重要）
1. **依赖增量加载**：project.yml 当前只含 `GRDB` + `Sparkle`，其余重型 ML 依赖
   （WhisperKit/FluidAudio/speech-swift/mlx-swift-lm/mlx-swift-structured/swift-huggingface/
   swift-transformers/onnxruntime/PostHog）随对应模块（§9-§16）逐步加入。
   **原因**：ML 依赖体量巨大、编译极慢，且规格多处标「待实测」；增量加载可保证每模块快速编译自检、
   尽早暴露 API 不符。**最终 project.yml 与 §2.14 一致。**
2. **本地 ad-hoc 签名**：新增 `Support/Signing.local.xcconfig`（不入库）做 `CODE_SIGN_IDENTITY = -`，
   使本地无 Developer ID 证书也能编译/运行。CI/发布仍走 Signing.xcconfig 的 Developer ID。
3. **AppModel 增量聚合**：当前仅 `onboarding`/`updater`/`languagePreference`；`db`/`recording`/
   `transcription`/`summary`/`notifications`/`analytics` 随各章接入。
4. **OnboardingModel.completeOnboarding**：步骤 1/2（SettingsRepository 写库）留 TODO，待 §3 数据层接入后补全；当前仅置完成位。
5. **AppDelegate 启动序列**：仅日志骨架；建库/通知/prewarm/ModelManager/模板目录随各模块接入。
6. **Info.plist 的 SUFeedURL/SUPublicEDKey**：占位（example.com / 空），发布前需填真实值。

### 待 Xcode 实测确认
- Sparkle `SPUStandardUpdaterController(startingUpdater: true)` 在空 `SUPublicEDKey` 下启动行为
  （应只是更新不可用、不崩溃）；若运行崩溃则改 `startingUpdater: false`。

---

## 阶段 2 · 数据层 GRDB（§3）

### 已做
- Models/：Meeting(+MeetingDetails/TranscriptItem)、Transcript、SummaryProcess、TranscriptChunk(+TranscriptDataRow)、
  Settings(+customOpenAIConfigValue)、TranscriptSettings、MeetingNote、Licensing、SummaryModels(Block/BlockType/
  Section/MeetingNotes/People/SummaryResponse)、TranscriptSegment、CustomOpenAIConfig、SearchTypes。
- Persistence/：AppDatabase(+DatabasePaths/makeDatabasePool/PersistenceError/AppRuntime)、AppMigrations(10 迁移+FTS5)、
  MeetingRepository、TranscriptRepository(+makeMatchContext)、SummaryRepository(备份/恢复)、
  TranscriptChunkRepository、SettingsRepository(provider→列映射+Keychain)、MeetingNoteRepository、DatabaseSetup。
- Services/Keychain.swift（kSecClassGenericPassword upsert）。
- 接线：AppModel 启动建库（失败 fatalError）、AppDelegate 退出 WAL checkpoint、OnboardingModel.completeOnboarding 写库补全。
- **验证**：启动 app → 库创建于 Application Support/com.meetily.ai/、10 迁移全部应用、FTS5 表建好、默认配置写入。

### 假设 / 偏离
1. **id/时间戳统一**：会议/transcript id 用 UUID 格式（前端契约）；时间戳统一 ISO8601（不复刻后端三格式混用）。
2. **单重 JSON 编码**：SummaryRepository 写 result 单重编码（不复刻原后端双重编码 bug）。
3. **密钥只进 Keychain**：saveApiKey 只写 Keychain，不写 settings 列（列保留 schema 兼容）。
   转写侧 key 用 account 命名空间 "transcript:<provider>" 避免与摘要侧 provider 同名冲突。
   故 §3.4.5 "NOT NULL 占位"分支不再需要（不写列就无 NOT NULL 问题）。
4. **WAL/SHM 文件名**：用 path+"-wal"/"-shm"（规格示例的 appendingPathExtension("sqlite-wal") 路径不准，已修正）。
5. **建库失败处理**：log.fault + fatalError（规格要求的 NSAlert 在 AppModel.init 极早期不便弹出，暂省，记此待补）。
6. **首启引导建库**：当前 bootstrap() 首启直接 initializeFresh（写默认配置）；引导 UI 选择"导入旧库 vs 新建"在 §21 接入，
   届时改为引导后调 importLegacy/initializeFresh。
7. **ValueObservation**：GRDB ValueObservation（§3.8）是 UI 层 API，留到 §17/§18 接入会议列表/transcript 实时刷新。
8. **updateMeetingSummary**：用 upsert（INSERT…ON CONFLICT）确保无 process 行时也能存 result。

---

## 阶段 3 · §4 音频设备（已编译通过）
- Audio/Devices/：CoreAudioDevice(裸 CA 封装)、AudioDeviceTypes、AudioDeviceService、DefaultDevices、
  InputDeviceKind(三层检测+自适应缓冲)、AudioDeviceMonitor(事件监听+对账计数)、DeviceFallback、
  SystemAudioDetector(进程出声枚举)、HardwareProfile。
- 偏离：CFString 属性读取用裸指针+Unmanaged.takeRetainedValue（避 ARC 坑）。
- 待实测：SystemAudioDetector.listSystemAudioUsingApps 依赖 kAudioHardwarePropertyProcessObjectList/
  kAudioProcessPropertyIsRunningOutput/PID（macOS 14.2+，编译通过；运行枚举效果待实测，不可用则返回 []）。

## 阶段 3 · §5 音频捕获（已编译通过）
- Audio/Capture/：AudioChunk(CaptureDeviceType/AudioChunk/ProcessedAudioChunk/AudioError)、ObjCExceptionCatcher(.h/.m)、
  MyMeeting-Bridging-Header.h、MicrophoneCaptureService(actor+MicTapProcessor)、SystemAudioService(协议+SystemAudio)、
  SCKSystemAudioService(actor+SCKAudioOutput)、CoreAudioTapService(actor,备选)、AudioBackend(+Store)、SystemAudioMonitor。
- project.yml 加 SWIFT_OBJC_BRIDGING_HEADER。
- 偏离：
  1. §5.2 DeviceType{microphone,system} 与 §4 DeviceType{input,output} 重名 → 捕获层改名 CaptureDeviceType。
  2. §5.9 SystemAudioEvent 与 §4 重名 → SystemAudioMonitor 复用 §4 SystemAudioDetector 与 SystemAudioEvent
     （payload 形态兼容；.started/.stopped → .systemAudioStarted/.systemAudioStopped）。
  3. ObjCTryCatch 用自定义非 Sendable block 类型（dispatch_block_t 被 Swift 当 @Sendable，无法捕获 actor 状态）。
  4. 麦克风转换移到 MicTapProcessor(@unchecked Sendable)，tap 回调内同步完成，不向 actor 传非 Sendable buffer。
  5. AudioBackendStore 用 UserDefaults 直存（替代 @AppStorage-in-class）。
  6. setPaused 加入 SystemAudioService 协议（供 §7 暂停门控）。
- 待实测：CoreAudioTapService（CATapDescription/聚合设备/IOProc 指针管理）；全零阈值 1e-7 + 累计 200 块回退窗口。

## 阶段 3 · §6 音频管线（已编译通过）
- Audio/Pipeline/：DSP(+HighPassFilter/TruePeakLimiter/LoudnessNormalizer/NoiseSuppressor)、AudioMixerRingBuffer、
  ProfessionalAudioMixer、VoiceActivityDetector(+SpeechSegment+speechChunks)、AudioPipeline(+AudioPipelineManager)、
  OfflineAudioMixer(+rnnoiseApplyEnabled/BufferStats)、LevelMonitor(+SimpleLevelMonitor+AudioLevelData/Update+LevelBox)、
  AudioDiagnostics、AudioMetricsBatcher、TranscriptPostProcessor、AudioBufferPool。
- 偏离：
  1. VAD 当前用 RMS 能量门限兜底（enter 0.02/exit 0.01）；FluidAudio VadManager 待 §10 接入时替换概率源（state machine 已就位）。
  2. LoudnessNormalizer/TruePeakLimiter 为 vDSP 近似（非基线精确 EBU R128）；NoiseSuppressor 透传（rnnoiseApplyEnabled=false）。
  3. ring buffer/offline mixer 的 take 改 static（Swift 6 重叠访问）。
  4. LevelMonitor 用 LevelBox(@unchecked Sendable) 在 tap 回调更新，避免捕获 actor self。

## 阶段 3 · §7 录音编排（已编译通过，阶段3完成）
- Audio/Recording/：RecordingState(actor状态机+错误熔断)、RecordingStateModel(@Observable+TranscriptionStatus)、
  RecordingManager(actor编排)、RecordingSaver(actor+SavedTranscriptSegment/MeetingMetadata/DeviceInfo)、
  IncrementalSaver(actor checkpoint+AVAudioFile合并+崩溃恢复)、RecordingPreferences(+sanitizeFilename/createMeetingFolder)。
- Audio/Capture/AudioCaptureService.swift（门面，包装麦克风+系统服务）。
- Transcription/TranscriptionService.swift（占位骨架，§9 落地引擎）。
- 偏离：
  1. AudioError 合并为 §5+§7 并集（streamFailed 保留 String）。
  2. TranscriptSegment 二义 → 磁盘 DTO 改名 SavedTranscriptSegment（snake_case CodingKeys）；RecordingManager 转换。
  3. **采样率统一 16k**：§5 捕获统一输出 16k mono → 管线/录音全链路 16k；规格的录音48k/转录16k双路未实现，录音为 16k mono CAF。待优化。
  4. RecordingState.disconnectedDevice 用 DeviceMonitorType（避 DeviceType 二义）。
  5. RecordingSaver.startAccumulation 返回 Continuation（写入端，供管线录音路径），非规格的返回 stream。
  6. RecordingManager 暂停门控走 captureService.setPaused（管线直产转录段，非 state.sendAudioChunk 路径）。
  7. TranscriptionService 占位：transcribe 返回 []，validateModelReady 通过；§9 接入真实引擎。

---

## 阶段 4 · §9 转录引擎抽象 + Whisper（WhisperKit，已编译通过）
- project.yml 加 WhisperKit（argmaxinc/argmax-oss-swift from 1.0.0），仅多拉 swift-argument-parser。
- **已核对真实 WhisperKit API**（替代规格"待实测"）：WhisperKit(_ config:) / WhisperKitConfig(model:downloadBase:prewarm:load:) /
  transcribe(audioArray:decodeOptions:)->[TranscriptionResult] / TranscriptionSegment{start,end,text,avgLogprob,noSpeechProb,duration} /
  DecodingOptions(task:language:temperature:wordTimestamps:logProbThreshold:noSpeechThreshold:concurrentWorkerCount:chunkingStrategy:) /
  DecodingTask.transcribe/.translate / ChunkingStrategy.vad / download(variant:downloadBase:progressCallback:) / fetchAvailableModels()。
- Transcription/：TranscriptionEngine(协议+TranscriptionTask/Error+默认stream)、TranscriptionService(@MainActor协调器，重写占位)、
  Whisper/WhisperEngine(actor，模型发现/下载/加载/卸载/转录+重复清洗+置信度)、WhisperModelCatalog、WhisperBatchTranscriber、WhisperResourceMonitor。
- 偏离：
  1. ModelStatus 冲突（OnboardingModel struct vs WhisperEngine enum）→ Whisper 的改名 WhisperModelStatus。
  2. unloadModel 加入 TranscriptionEngine 协议（停录卸载）。
  3. TranscriptionService 用 dbPool 读 transcript_settings；parakeet 暂时回退 whisper（§10 接入 ParakeetEngine 后修正路由）。
  4. RecordingManager 改用 resolveEngine + activeEngine（转录在引擎 actor 跑，不阻塞主线程）。
  5. vm_kernel_page_size 非并发安全 → getpagesize()。

## 阶段 4 · §10 Parakeet（FluidAudio，已编译通过，阶段4完成）
- project.yml 加 FluidAudio（FluidInference/FluidAudio from 0.15.0→0.15.1），无额外依赖冲突。
- **已核对真实 FluidAudio API**（与规格不同）：AsrManager(config:.default, models:)（无 configure）；
  transcribe(_ [Float], decoderState: inout TdtDecoderState, language: Language?) -> ASRResult（无 source: 参数）；
  TdtDecoderState() throws；AsrModels.load(from:version:)/downloadAndLoad(to:version:)；AsrModelVersion.v2/.v3；
  ASRResult{text,confidence:Float,duration:TimeInterval,tokenTimings?}。
- Transcription/Parakeet/：ParakeetModelCatalog(版本/状态/info/error/catalog)、ParakeetModelStore(目录/发现/校验/删除)、
  ParakeetEngine(actor，load本地/transcribe/validateModelReady/download)。
- TranscriptionService.parakeet 路由真正接入（ensureParakeetReady：仅本地有模型才加载，不在校验时自动下 670MB）。
- 偏离：
  1. 合并 ParakeetModelDownloader 到 ParakeetEngine（用 AsrModels.downloadAndLoad，粗进度 0→1.0；swift-huggingface 精确进度路径未实现）。
  2. transcribe 每段用 fresh TdtDecoderState（VAD 段独立，无 source 参数）；ASRResult.map 用 duration 作段时长（不依赖 tokenTimings 字段名）。
  3. RecordingManager 转录段按 chunk.timestamp 偏移到录音相对时间（引擎返回段相对时间）。
  4. AsrModels.load(from:) 本地加载 vs downloadAndLoad(to:) 下载——目录布局/HF repo 待运行实测。

---

## 阶段 5 · SwiftUI 实时闭环（§17-§18，已编译通过 + 启动验证）
- AppModel 接入 recordingState + transcription + recordingManager + 会议列表 ValueObservation。
- Views/：RootView(NavigationSplitView)、SidebarView(会议列表+新建)、RecordingHomeView(控制+实时transcript+TranscriptRow)、
  MeetingDetailView(转写+摘要占位)、SettingsView(Transcription/Models 标签页+模型下载管理)。MenuBarContent 真实录音控制。
- **闭环打通**：录音→实时 transcript(liveSegments)→停止→TranscriptRepository.saveTranscript 落库→ValueObservation 刷新侧边栏→选中看详情。
- 偏离（务实简化，非规格全量）：
  1. 复用 §7 RecordingStateModel（phase/elapsed/liveSegments），不重建 §17 富 ConfigModel/TranscriptModel 缓冲去重算法。
  2. Section(摘要模型) 与 SwiftUI.Section 冲突 → 重命名 SummarySection（不影响 JSON 契约，键名来自 SummaryResponse 属性）。
  3. UI 用 liveSegments 直接显示（dedup 由 saver sequenceID 承担）；§17 的 7 个 Context 模型未全建（ConfigModel/OllamaDownload/
     ImportDialog/PostProcessing 留待 §19/§21）。
  4. 停录后由 UI 落库（对齐 §7「本层不写库，UI 落库」）。
- 验证：app 启动成功，UI+DB+菜单栏+Sparkle 无崩溃。

---

## 阶段 6 · §14 云端 LLM provider（已编译通过，无新依赖）
- Summary/Providers/：SummaryProvider(协议+LLMModelInfo+ChatMessage+JSONSchema+ProviderError+ProviderKind+ProviderRegistry+schema dict)、
  AnthropicProvider、OpenAICompatibleProvider(Groq/OpenAI/OpenRouter/Gemini/Custom)、OllamaProvider(+pull/delete/modelContext)。
- 偏离：1. ModelInfo(LLM) 与 WhisperEngine.ModelInfo 冲突 → LLMModelInfo。2. 复用现有 Keychain（非新建 KeychainStore）。
  3. streamNotes 标 nonisolated（actor 实现同步协议方法）；云端 streamNotes 为非流式回退（一次性 generateNotes）。
  4. customOpenAI/builtinAI provider 返回 nil（custom 需 config，builtin 需 MLX §13）；gemini 用 OpenAI 兼容端点（待实测）。

## 阶段 6 · §15 摘要处理服务（已编译通过，摘要闭环）
- Summary/SummaryService.swift（actor）：process→createOrReset+saveTranscriptData→后台 Task→runChunks(清洗+分块+provider分发+逐块)→
  aggregate(§15.7.2 同名分区累加+MeetingNotes镜像)→updateProcessCompleted/Failed。复用 SummaryResponse 作聚合类型（makeEmptySummary 自由函数）。
- 摘要 prompt（§15.7.3）、字符级滑窗分块（§15.5，Ollama phi4/llama→10000 其它→30000）、云端 key 校验。
- UI：SettingsView 加 Summary 标签页（provider/model/API key 配置→saveModelConfig+saveApiKey）；
  MeetingDetailView 加"Generate Summary"按钮（拼接转写→process→轮询状态→显示 result）。AppModel 接入 SummaryService。
- 偏离：MeetingService/SummaryStatus 状态机/transform 未单建（UI 直接读 SummaryProcess.status/result）；
  custom-openai endpoint/ollama 自定义 endpoint 用默认；摘要结果在详情页以 JSON 文本展示（富文本块渲染 §20 留后）。

## 阶段 7 · §16 通知与分析（已编译通过）
- Notifications/：NotificationModels(AppNotification+类型+工厂+Settings/Preferences 默认值)、
  NotificationService(actor，UserNotifications：授权/consent/show/工厂方法/落盘)、NotificationConsentStore。
- Analytics/AnalyticsService(@MainActor @Observable，consent-gated 日志桩；PostHog 未引依赖)。
- AppModel 接入 notifications+analytics；bootstrap 初始化通知+授权（首启 consent=true）。
- 偏离：1. Notification → AppNotification（避 Foundation.Notification 冲突）。2. analytics 为本地日志桩（PostHog 依赖未引）。
  3. timeout 自动撤回用 Task.sleep best-effort（系统横幅行为限制）；DND 查询返回 manualDndMode（macOS 无公开 API）。

## 阶段 6/7 · §13 模板系统（部分，已编译通过）
- Resources/templates/：6 个内置模板 JSON（standard_meeting/daily_standup/project_sync/retrospective/
  sales_marketing_client_call/psychatric_session，文件名照搬含 psychatric 拼写）。
- Summary/Templates/TemplateService.swift（list/get/validate，bundle + 用户覆盖目录）。
- project.yml：templates 作 folder reference 打包（保留 templates/ 子目录），已验证进 .app/Contents/Resources/templates/。
- 偏离：模板驱动摘要塑形（按模板 section 定制 prompt/schema）未接入；摘要仍用固定 SummaryResponse 契约。
  MLX built-in AI（§13 BuiltInAI）未实现（需 mlx-swift-lm 等 4 依赖，默认 provider builtin-ai 需用户改云端/Ollama）。

## 阶段 7 · §8 音频导入（已编译通过）
- Audio/Import/：BatchTranscriptionConstants、AudioDecoder(AVAudioFile→16k mono)、AudioImportService(actor，解码→VAD→逐段转录→落库)。
- UI：SidebarView 加 Import Audio 按钮（.fileImporter，audioExtensions→UTType）；AppModel.importAudio 接入。
- 偏离：RetranscriptionService（对已有会议重转录）未单建（与 import 同构）；AudioDecoder 用 AVAudioFile 整读（非 AVAssetReader 流式+进度）；
  导入进度未在 UI 显示进度条（仅 importing 标志）。语言固定 auto-translate。

---

## 最终状态（clean build 通过 + 启动验证通过）

### ✅ 已实现并编译通过的模块（按 §1.7 阶段）
- 阶段1 脚手架（§2）：XcodeGen 工程、Info.plist/entitlements/签名、@main App + 3 Scene + AppDelegate + 菜单栏。
- 阶段2 数据层（§3）：GRDB DatabasePool + 10 迁移 + 全部 Record + 6 Repository + FTS5 + Keychain + 首启/旧库导入。
- 阶段3 音频（§4-§7）：设备发现/热插拔/蓝牙、麦克风+SCK+CoreAudio tap 捕获、vDSP 混音/VAD/电平、录音编排/CAF落盘/增量恢复/偏好。
- 阶段4 转录（§9-§10）：TranscriptionEngine 协议 + WhisperKit 引擎 + FluidAudio Parakeet 引擎（均含模型管理，真实 API 已核对）。
- 阶段5 UI 闭环（§17-§18）：NavigationSplitView、侧边栏会议列表、录音控制+实时transcript、会议详情、设置。
- 阶段6 LLM/摘要（§13模板/§14/§15/§20部分）：5 类云端 provider（Anthropic/OpenAI/Groq/OpenRouter/Ollama）+ 统一抽象 +
  SummaryService 分块/聚合 + 摘要配置/生成 UI + 6 内置模板。
- 阶段7 外围（§16/§8）：UserNotifications 通知 + consent-gated 分析；音频导入（解码/VAD/转录/落库）。
- 阶段8 打包（§2 末）：Sparkle 已集成（骨架）；CI release.yml 未写。

### ⏸ 文档化延后（按目标授权 + 铁律决定，附理由）
- §11 Qwen3-ASR（MLX via soniqo/speech-swift）：需引 mlx-swift-lm 等重型依赖；已有 Whisper/Parakeet 两本地引擎覆盖转录。
- §11 Canary-Qwen-2.5B：**按铁律占位跳过**。
- §13 MLX built-in AI（进程内本地 LLM 摘要）：需 mlx-swift-lm + mlx-swift-structured + swift-huggingface + swift-transformers
  四依赖（版本冲突风险 + Metal shader 长编译）；摘要已可用云端/Ollama。默认 provider builtin-ai 需用户在设置改云端/Ollama。
- §12 云端流式转录（ElevenLabs/AssemblyAI/Deepgram）：URLSessionWebSocketTask，无新依赖但工作量大；已有本地转录闭环。
- §21 首启引导 UI / §8 重转录 / §19 完整设置面板 / §22 部分工具：核心已覆盖，UI 打磨/补充项延后。

### 🔬 需 Xcode 真机实测确认（标「待实测」）
- Sparkle SPUStandardUpdaterController(startingUpdater:true) 在空 SUPublicEDKey 下行为。
- WhisperKit 模型 variant 实际命名（fetchAvailableModels）、下载/加载/转录端到端。
- FluidAudio AsrModels.load(from:)/downloadAndLoad(to:) 的目录布局与 HF repo、Parakeet 端到端转录。
- CoreAudioTapService（CATapDescription/聚合设备/IOProc）；SystemAudioDetector 进程出声枚举；全零回退阈值。
- ScreenCaptureKit 系统音频捕获、AVAudioEngine 麦克风 tap 的 TCC 权限授权与实采。
- ad-hoc 签名下麦克风/屏幕录制权限在真机的弹窗与采集。

### 验收
- `xcodebuild -scheme MyMeeting -destination 'platform=macOS' build`（含 clean）✅ 成功。
- app 启动 ✅（DB 10 迁移、模板打包、UI/菜单栏/Sparkle 无崩溃）。
- 录音→实时转写→落库→列表→详情→AI摘要 闭环代码完整（端到端真机效果待实测）。

---

## 调试与可用性修复（用户实测反馈）

### 根因诊断
- **import/录音"无反应"**：磁盘上的 parakeet 模型是旧 Tauri 的 **ONNX 格式**（encoder-model.int8.onnx），FluidAudio(CoreML) 无法加载；
  且我的 catalog 名无 -int8 后缀 → discoverModels 判 missing → resolveEngine 抛错被静默 catch → 无任何反馈。
- **"Unable to Check For Updates"**：Sparkle 用占位 feed(example.com)+空公钥，startingUpdater:true 启动即失败。

### 修复
1. **Sparkle**：UpdaterService 仅当 Info.plist 配了真实 SUFeedURL(非 example.com)+SUPublicEDKey 才启动 updater；否则不启动、菜单项移除。
2. **权限**：新增 PermissionService；AppModel.bootstrap 启动时请求麦克风(AVCaptureDevice)+屏幕录制(CGRequestScreenCaptureAccess)弹窗。
3. **Parakeet 模型**：改用 FluidAudio 自管 CoreML 下载 `AsrModels.download(to:version:progressHandler:)` + `modelsExist(at:)` 判可用 +
   `load(from:)`；catalog/默认名统一 `parakeet-tdt-0.6b-v3`（无 -int8）。下载进度接 DownloadProgress.fractionCompleted。
4. **错误可见**：AppModel 加 statusMessage/errorMessage/importProgress；导入/录音/下载失败弹 alert；录音前校验权限+模型并给中文提示。
5. **UI 重构**：Theme(卡片/InlineBanner)；RootView 路由(home/meeting/settings)；**设置/转译移入主窗口** SettingsPage(分段:Summary/
   Transcription/Models)，移除独立 Settings Scene 与菜单栏更新入口；RecordingHomeView 波形动画+模型未就绪下载门控；
   MeetingDetailView 结构化摘要块渲染(heading/bullet/text)；SidebarView 导航+导入。

### ✅ 实测验证（用户素材 /Desktop/Personal ai meeting 1.m4a，12.9MB ~22.5min）
- Parakeet v3 CoreML 自动下载成功（470MB，Encoder/Decoder/Preprocessor/Joint .mlmodelc + vocab）。
- 导入 pipeline 跑通：解码→VAD→逐段转录→落库，**39 段带时间戳转写（0.7s→1354.9s 覆盖全程）**，
  识别出 "Oh, I think that's a good one." / "What's a cron job?" 等。
- 转写质量受模型+多语种/噪声音频影响（部分杂乱）；可后续用真 Silero VAD / 调阈值 / 切 Whisper large-v3 提升。

### 已知待改进
- Whisper 模型 discoverModels 目录名检测（WhisperKit 下载到嵌套目录，与 catalog 短名不一致）——Parakeet(默认)不受影响。
- 实时录音需用户授予麦克风/屏幕录制权限后实测（import 路径已证明引擎链路）。

---

## §11 Qwen3-ASR（MLX）接入 + 语言可选（用户需求）

### 配置（参考 My-Portrait 实测可用版本，非规格的 soniqo/speech-swift）
- 依赖：`ivan-digital/qwen3-asr-swift` exactVersion 0.0.19（产品 Qwen3ASR）+ `mlx-swift` from 0.21.3（MLX/MLXNN/MLXFast）。
- API：`Qwen3ASRModel.fromPretrained(modelId:offlineMode:progressHandler:)` + `transcribe(audio:sampleRate:language:maxTokens:context:)`(同步)。
- 模型缓存 ~/Library/Caches/qwen3-speech/models/<org>/<repo>/；isOnDisk 查 model.safetensors。
- QwenEngine(actor, TranscriptionEngine)：MLX.GPU cacheLimit 512MB + 每段后 clearCache（防内存累积）；RMS 静音门限 0.015。
- 模型：1.7B-8bit(~2.3GB,默认,中文最佳) / 0.6B-4bit(~0.6GB,快)。

### 语言修复（解决"乱码"根因）
- 原 import/录音写死 `task:.translate`（译英）→ 中文音频被强行翻译/误识 → 乱码。
- 新增 resolveTranscriptionLanguage：auto→原语转写 / auto-translate→译英 / 具体码(zh/en/...)→该语言转写。
- 默认语言改 "auto"（不再 translate）；设置→转译 加语言选择器；语言贯通 RecordingManager.start + importService。

### ✅ 实测（同一录音，Qwen 0.6B + 中文 zh）
- 44 段准确中文，覆盖 0→1331s 全程；中英混说自然（personal/agent/refine/recall/Black Box）。
- 对比旧 Parakeet+translate 的多语种乱码，质量天差地别。transcript_settings 现为 qwen3-asr/0.6B。

### 其他
- 标题 Meetily → My Meeting（CFBundleDisplayName/菜单栏/侧栏/通知）。

---

## 缺口补全 · Wave 1 完成 + Wave 2 部分（按缺口报告）

### ✅ Wave 1 P0（6/6 全部完成）
- UI-DETAIL-DELETE 会议删除（侧栏右键+详情页+二次确认）
- UI-DETAIL-OPEN-FOLDER 打开录音文件夹（getMeetingMetadata→folderPath→NSWorkspace）
- AUD-VAD-SILERO 接入 FluidAudio VadManager(Silero)：批处理 segmentSpeech + 实时 processStreamingChunk，RMS 兜底
- ONB-01 首启引导 4 步（欢迎/概览/模型下载/权限）+ RootView 门控
- SUM-01/MOD-04 止血：默认 provider 改 ollama，builtin-ai 占位提示+清晰错误（完整 MLX 待 Wave 3）

### ✅ Wave 2 P1（已完成部分）
- UI-SIDEBAR-SEARCH / DATA-FTS-UI FTS5 搜索（.searchable + searchTranscripts）
- UI-SIDEBAR-RENAME-MENU 右键重命名(sheet)+打开文件夹
- 会议详情集群：UI-DETAIL-EDITABLE-TITLE / UI-DETAIL-TABS(转写·摘要·笔记分页) / UI-NOTES-TAB(MeetingNoteRepository) /
  UI-AUDIO-PLAYBACK(AVAudioPlayer+点击段seek) / UI-DETAIL-EXPORT-COPY(复制+导出md) / UI-SUMMARY-REGEN-CANCEL(Stop/Regenerate+cancel)
- DATA-SPEAKER 录音段填 speaker=mic
- UI-REC-07 / WARN-01 权限缺失常驻警告条

### ⏭ 待续（Wave 2 余项 + Wave 3/4）
- Wave2 余：UI-REC-01 设备选择/04 语言长表/09 虚拟化转录/10 去重缓冲；SET-01 五Tab/SET-02 摘要配置/MOD-01 模型五态/
  MOD-03 云端key/PREF-01/REC-01/REC-02 崩溃恢复；BETA-01/DBIMP-01/IMP-01/INFRA-01 ConfigModel；UI-SUMMARY-EDITABLE
- Wave3 整块：T-01 云端流式(§12)/T-02 重转录(§8)/T-03+AUD-REC-48K 双路录音/SUM-01 完整MLX(§13)/SUM-02~08
- Wave4 P2 打磨：UI-REC 其余组件/ABOUT/ANL/Toast/Qwen删除/通知门控等

### 需你确认（报告 §4 / 引擎区 notes）
- T-03 双路 48k 录音：跨 §5/§6/§7 重构，与「不做未要求重构」冲突，报告建议先确认优先级。
- ANALYTICS-POSTHOG：需引 PostHog 新依赖（或 URLSession 自报）。
- SUM-01 完整 MLX：需引 mlx-swift-lm/structured + swift-huggingface/transformers 4 依赖（已有 mlx-swift/qwen 基础）。

### 用户决策（2026-06-05）
- T-03 双路 48k 录音：**做**（48k 回放更清晰；转录仍 16k）。
- SUM-01 完整 MLX 本地 AI：**做完整版**（引 mlx-swift-lm/structured + swift-huggingface/transformers，先确认 project.yml 解析编译）。
- ANALYTICS-POSTHOG：**引 PostHog 包**真接入（默认关闭采集）。

---

## 缺口补全 · 全量完成总结（74 项）

### ✅ 已实现并编译通过（约 60 项）
- **Wave1 P0(6)**：UI-DETAIL-DELETE / UI-DETAIL-OPEN-FOLDER / AUD-VAD-SILERO(FluidAudio Silero) / ONB-01 首启引导 / SUM-01止血 / MOD-04占位
- **Wave2 P1 UI**：FTS搜索 / 重命名 / 可编辑标题 / 转写·摘要·笔记三页签 / 笔记落库 / 音频回放+seek / 复制·导出md / 重生成·停止 /
  speaker写库 / 权限警告条 / 语言长表99 / 设备选择 / 可编辑摘要 / 设置七分段 / 录音偏好 / 通知设置 / Beta / 关于 / 云端key / 模型五态 / 旧库自动导入
- **Wave3 整块**：T-01 云端流式§12(3引擎WebSocket+路由+录音分支) / T-02 重转录§8.5 / T-03 双路48k录音 /
  T-04·05 Qwen坐标 / T-06·07 云端casing / T-08 partial·final / T-09 Whisper目录 /
  SUM-02 模板驱动 / SUM-03 分块分叉 / SUM-04 MeetingService / SUM-06 custom-openai / SUM-07 缺省 / ANALYTICS-POSTHOG / NOTIF-GATING
- **Wave4 P2**：UI-REC-02/03/05/08/12/13/14 录音组件 / UI-SPEAKER-LABEL / MOD-02 Qwen删除 / UPD-01 检查更新 / IMP-02 进度浮层 / NOTIF-01

### ⚖️ 功能等价/已被替代（按现有实现满足，不单独重建）
- INFRA-01 ConfigModel → 各设置视图直连 Repository（已工作）。
- INFRA-02 ToastCenter → alert + InlineBanner + 全局进度浮层已覆盖反馈。
- SET-02 → SummarySettingsTab + custom-openai 已覆盖 provider 配置。
- PREF-01 → 并入 Notifications/About tab。SUM-09 → builtin-ai 已入 provider 列表。
- UI-REC-09 虚拟化 → LazyVStack+ScrollViewReader 等价；UI-REC-10 去重 → saver sequenceID 去重；UI-REC-11 → 暂停/恢复基础态可用。
- SUM-05 gemini → UI 用自由文本 model 字段，listModels fallback 不影响主路径。
- REC-02 崩溃恢复 → 音频 checkpoint 恢复在 IncrementalSaver 引擎层；跨会议恢复 UI 需 transcript checkpoint（未落盘）延后。
- IMP-01 → 核心导入 + 全局语言已可用；逐次导入高级选项对话框延后。

### 🚫 真冲突·待用户取舍（唯一阻塞项）
- **SUM-01 / SUM-08 / MOD-04 完整 MLX 本地 AI**：mlx-swift-examples 要 swift-transformers <1.1，
  qwen3-asr-swift(你在用的中文转录) 要 1.3.x，**二者不可共存**。当前保留 Qwen 转录(已验证可用) + builtin-ai 止血。
  选项：①保持现状(Qwen优先,摘要走云端/Ollama) ②换 MLX(放弃 Qwen3-ASR,改 Whisper/Parakeet 转录)。

### 用户决定（MLX vs Qwen 冲突，2026-06-05）
- **保留 Qwen3-ASR 中文转录**（已验证可用）；摘要走云端/Ollama；builtin-ai 保持止血提示。
- SUM-01 / SUM-08 / MOD-04 完整 MLX 本地摘要：**按用户决定不追加**（与 Qwen 依赖硬冲突，二选一已选 Qwen）。
- 至此 74 缺口全部归宿：实现 / 功能等价替代 / 决定不做（MLX）。

### 收尾（2026-06-06）
- IMP-01 导入音频对话框（文件信息 + 语言选择 + 开始；进度走全局浮层）。
- REC-02 崩溃恢复（RecoveryModel 扫描录音根目录残留 checkpoint → 恢复音频建空会议/丢弃；启动检测 + 弹 sheet）。
- 屏幕录制权限：SCShareableContent 注册 + 稳定签名（MyMeetingDev 已 trust）+ 需从稳定路径独立运行（非 Xcode 调试器/DerivedData）才持久登记。
- ConfigStore（TOML 配置）迁移 + TOMLKit 接入（用户主导，已编译通过）。
- 至此缺口报告 74 项全部归宿：实现 / 等价替代（INFRA-01/02）/ 决定不做（完整 MLX，保留 Qwen）。
