## 7. 录音编排·状态·落盘·增量恢复·偏好

本章描述「录音」子系统中负责**编排（orchestration）、状态管理（state）、落盘（persistence）、增量保存与崩溃恢复、用户偏好**的那一层。它位于音频捕获层（§5）与音频管线（混音/VAD/电平监控，§6）之上，把转录引擎（§9-§12）与文件落盘（AVAudioFile/CAF）粘合在一起，并通过 `@Observable` 状态模型与 `AsyncStream` 把状态推给 SwiftUI 界面（§18）。

> 通用约定（并发模型、GRDB 铁律、错误/日志、权限）见奠基 §2，不在此重复；数据契约（meetings/transcripts 表、ISO 8601 时间戳）见奠基 §3；技术栈 API 速查（AVAudioFile 落盘、ScreenCaptureKit 捕获、vDSP）见奠基 §4。本章引用新章号：捕获 §5、管线 §6、导入/重转录 §8、转录引擎 §9-§12、摘要 §13/§15、通知/分析 §16、SwiftUI §17-§18。

模块布局（均在 `MyMeeting/Audio/Recording/` 下）：

```
Audio/Recording/
├── RecordingState.swift          # actor RecordingState — 线程安全核心录音状态（状态机/错误熔断/时长）
├── RecordingStateModel.swift     # @MainActor @Observable — UI 镜像（idle/recording/paused/elapsed/会议名）
├── RecordingManager.swift        # actor RecordingManager — 高层编排：start/stop/pause/resume，衔接捕获/管线/saver/监控
├── RecordingSaver.swift          # actor RecordingSaver — 会话落盘协调：metadata.json + transcripts.json + 调用增量保存
├── IncrementalSaver.swift        # actor IncrementalSaver — 增量音频保存（30s checkpoint）+ 崩溃恢复（AVAudioFile 合并）
└── RecordingPreferences.swift    # RecordingPreferences（@AppStorage/UserDefaults）— 录音目录/自动保存/格式/首选设备/后端
```

> 与原 Rust 实现的映射差异（一句带过）：原 `mpsc::UnboundedSender/Receiver` 音频通道 → Swift `AsyncStream<AudioChunk>`；原 `AtomicBool`/`Mutex<Option<...>>` → `actor` 隔离的可变状态；原 Tauri `emit/listen` 事件 → `AsyncStream` 或 `@Observable` 属性变更（见奠基 §2.1）；原 FFmpeg `concat` + `.mp4(AAC)` 落盘 → `AVAudioFile` 写 **Float32 PCM 到 CAF 容器**（奠基铁律 #7，不写 WAV）；原 `tauri_plugin_store` 偏好持久化 → `@AppStorage`/`UserDefaults`。被删除的依赖：`mpsc`/`tokio`/`ffmpeg`/`bytemuck`/`tauri_plugin_store`/`tauri_plugin_dialog`（不实现）。所有 Windows/Linux 分支、托盘 `tray::update_tray_menu`（macOS 用 `MenuBarExtra`，见 §17）一并删除。

---

### 7.1 RecordingState（actor）— 线程安全核心状态

`RecordingState` 是整个录音会话的「单一事实来源」，被 `RecordingManager` 持有，并以 `Sendable` 引用共享给捕获/管线子任务。Swift 版用 `actor` 替代原 Rust 的「`Mutex` + 原子量」组合——actor 串行化所有可变状态访问，天然消除数据竞争。状态机三态：`idle`（未录）/`recording`/`paused`。

#### 公共类型（同文件或 Models 定义）

```swift
// 音频块在系统内流转时附带的设备来源标记
enum DeviceType: String, Sendable { case microphone, system }

// 原始音频块（捕获层 → 管线，见 §5/§6）
struct AudioChunk: Sendable {
    var data: [Float]
    var sampleRate: Int          // 48000
    var timestamp: Double        // 秒
    var chunkID: UInt64
    var deviceType: DeviceType
}

// VAD 后、用于录音的处理过音频块（定义但 saver 实际只存混音后单流）
struct ProcessedAudioChunk: Sendable {
    var data: [Float]
    var sampleRate: Int
    var timestamp: Double
    var deviceType: DeviceType
}

// 全量错误枚举
enum AudioError: Error, Sendable {
    case deviceDisconnected, streamFailed, processingFailed, transcriptionFailed
    case channelClosed, initializationFailed, configurationError, permissionDenied
    case bufferOverflow, sampleRateUnsupported

    var isRecoverable: Bool { ... }       // 见下表
    var userMessage: String { ... }       // 面向用户的固定英文串
}

// 统计
struct RecordingStats: Sendable {
    var chunksProcessed: UInt64 = 0
    var totalDuration: Double = 0
    var lastActivity: Date?
}
```

`AudioError.isRecoverable` 判定（复刻须逐项一致）：
- **可恢复 = `true`**：`deviceDisconnected`、`streamFailed`、`processingFailed`、`transcriptionFailed`、`bufferOverflow`。
- **不可恢复 = `false`**：`channelClosed`、`initializationFailed`、`configurationError`、`permissionDenied`、`sampleRateUnsupported`。

`userMessage` 为每个变体返回固定英文串（照搬原文案），例如：
```
deviceDisconnected   => "Audio device was disconnected"
streamFailed         => "Audio stream failed"
processingFailed     => "Audio processing failed"
transcriptionFailed  => "Transcription failed"
channelClosed        => "Audio channel was closed"
initializationFailed => "Failed to initialize audio system"
configurationError   => "Audio configuration error"
permissionDenied     => "Microphone or screen-recording permission denied"
bufferOverflow       => "Audio buffer overflow"
sampleRateUnsupported=> "Unsupported sample rate"
```

#### RecordingState 字段（actor 隔离）

```swift
actor RecordingState {
    private var isRecordingFlag = false
    private var isPausedFlag = false
    private var isReconnectingFlag = false                    // 设备断开后正在尝试重连
    private var microphoneDevice: AudioDevice?
    private var systemDevice: AudioDevice?
    private var disconnectedDevice: (AudioDevice, DeviceType)?
    private var audioContinuation: AsyncStream<AudioChunk>.Continuation?  // 替代 mpsc::UnboundedSender
    private var errorCount: UInt32 = 0
    private var recoverableErrorCount: UInt32 = 0
    private var lastError: AudioError?
    private var errorCallback: (@Sendable (AudioError) -> Void)?
    private var stats = RecordingStats()
    private var recordingStart: Date?                         // 用于计算时长
    private var pauseStart: Date?
    private var totalPauseDuration: TimeInterval = 0
    // 注：原 buffer_pool（AudioBufferPool::new(16, 48000)，16 缓冲 × 48000 采样预分配）
    // 在 Swift 版由 §5/§6 捕获/管线侧的缓冲复用承担；如需复刻可在此持有等价的预分配 [Float] 池。
}
```

> 关键魔法常量保留：缓冲池容量 **16 个缓冲 × 48000 采样**（`AudioBufferPool(count: 16, capacity: 48000)`）。原 Rust 所有原子操作用 `Ordering::SeqCst`——Swift actor 已是顺序一致，无需显式 ordering。

#### 构造与方法签名形态

```swift
init() {}    // actor 默认初值即「idle/无设备/零错误」

// 录制控制（状态机迁移）
func startRecording() throws        // idle→recording：置 isRecordingFlag、记 recordingStart、清零错误计数；非 idle 抛错
func stopRecording()                // →idle：清 isRecordingFlag/isPausedFlag/pauseStart；置空 continuation 与三个设备引用
func pauseRecording() throws        // recording→paused：未录或已暂停时抛 Err
func resumeRecording() throws       // paused→recording：累加本次暂停时长到 totalPauseDuration
var isRecording: Bool { isRecordingFlag }
var isPaused: Bool { isPausedFlag }
var isActive: Bool { isRecordingFlag && !isPausedFlag }

// 重连状态
func startReconnecting(device: AudioDevice, type: DeviceType)
func stopReconnecting()
var isReconnecting: Bool { isReconnectingFlag }
func getDisconnectedDevice() -> (AudioDevice, DeviceType)?

// 设备引用
func setMicrophoneDevice(_ device: AudioDevice)
func setSystemDevice(_ device: AudioDevice)
func getMicrophoneDevice() -> AudioDevice?
func getSystemDevice() -> AudioDevice?

// 管线通道（用 AsyncStream 的 continuation 替代 mpsc sender）
func setAudioContinuation(_ c: AsyncStream<AudioChunk>.Continuation)
func sendAudioChunk(_ chunk: AudioChunk) throws   // 暂停时静默丢弃；无 continuation 时抛 Err

// 错误处理
func setErrorCallback(_ cb: @escaping @Sendable (AudioError) -> Void)
func reportError(_ error: AudioError)
var errorCountValue: UInt32 { errorCount }
var recoverableErrorCountValue: UInt32 { recoverableErrorCount }
func getLastError() -> AudioError?
var hasFatalError: Bool { ... }

// 统计与时长
func getStats() -> RecordingStats
func getRecordingDuration() -> Double?           // 含暂停的墙钟时长
func getActiveRecordingDuration() -> Double?     // 扣除暂停后的有效时长
func getTotalPauseDuration() -> Double
func getCurrentPauseDuration() -> Double?

// 清理
func cleanup()                                   // 全字段复位（含 audioContinuation.finish() + buffer 池清空）
```

#### 状态机迁移规则（照搬原行为）

| 当前态 | 操作 | 目标态 | 副作用 |
| --- | --- | --- | --- |
| idle | `startRecording()` | recording | 置 `isRecordingFlag=true`、`recordingStart=now`、`errorCount=recoverableErrorCount=0` |
| recording | `pauseRecording()` | paused | 置 `isPausedFlag=true`、`pauseStart=now` |
| paused | `resumeRecording()` | recording | `totalPauseDuration += now - pauseStart`、`pauseStart=nil`、`isPausedFlag=false` |
| recording/paused | `stopRecording()` | idle | 清三个标志与 `pauseStart`；置空 `audioContinuation`、`microphoneDevice`、`systemDevice`、`disconnectedDevice` |
| 非 recording | `pauseRecording()` | — | 抛 Err（未录） |
| 非 paused | `resumeRecording()` | — | 抛 Err（未暂停） |

#### 关键行为与边界

- **`stopRecording` 的副作用至关重要**：除清标志外，必须把 `audioContinuation`、`microphoneDevice`、`systemDevice`、`disconnectedDevice` 全部置 `nil`（continuation 调 `.finish()`）。原因：①调 `audioContinuation.finish()` 才能让管线消费循环在处理完剩余块后正常退出（`for await chunk in stream` 自然结束）；②置空设备引用才能真正释放麦克风——否则残留的 `AudioDevice` 强引用会让 `AVAudioEngine`/`SCStream` 一直处于活动状态，麦克风指示灯不灭。
- **`sendAudioChunk` 的暂停语义**：`isPaused` 为真时直接 `return`（静默丢弃，不入队）——这是「暂停」真正阻断录音/转录的实现点；否则 `audioContinuation?.yield(chunk)` 并更新 `stats.chunksProcessed += 1`、`stats.lastActivity = Date()`。`audioContinuation == nil` 时 `throw AudioError.channelClosed`（对应原 `"Audio pipeline not ready"`）。
- **`reportError` 的熔断阈值（硬编码常量，照搬）**：
  - 可恢复错误：`recoverableErrorCount += 1`；当 **≥ 10** 时调用 `stopRecording()`。
  - 不可恢复错误：立即 `stopRecording()`。
  - 总 `errorCount`（每次都 +1）**≥ 15** 时也强制 `stopRecording()`（兜底）。
  - 每次都更新 `lastError` 并回调 `errorCallback?(error)`（若已设置）。
- **时长算法**：
  - `getRecordingDuration` = `now - recordingStart`（含暂停的墙钟）。
  - `getActiveRecordingDuration` = `(now - recordingStart) - totalPauseDuration - 当前未结束暂停时长`（若正暂停则减 `now - pauseStart`）。
  - `getCurrentPauseDuration` = 正暂停时 `now - pauseStart`，否则 `nil`。
- `hasFatalError` = 存在 `lastError` 且其 `isRecoverable == false` 且 `errorCount > 0`。

---

### 7.2 RecordingStateModel（@MainActor @Observable）— UI 镜像

为驱动 SwiftUI（`RecordingControlsView` 等，§18），用一个 `@MainActor @Observable` 类镜像 `RecordingState` 的可观察子集（对应原 React `RecordingStateContext`，见奠基 §2.2）。`RecordingState`（actor）是真相源，`RecordingStateModel` 是供 UI 读取/绑定的主线程投影；`RecordingManager` 在状态迁移时更新它。

```swift
@MainActor @Observable final class RecordingStateModel {
    enum Phase: Sendable { case idle, recording, paused }
    var phase: Phase = .idle
    var elapsed: TimeInterval = 0          // 有效录音时长（秒），由 1s 定时器从 RecordingState 拉取刷新
    var meetingName: String?
    var meetingFolderURL: URL?
    var isReconnecting: Bool = false
    var lastErrorMessage: String?
    var transcriptionStatus: TranscriptionStatus = .init()

    var isRecording: Bool { phase != .idle }
    var isPaused: Bool { phase == .paused }
}
```

- `elapsed` 用一个 `Timer`/`Task` 每秒从 actor `getActiveRecordingDuration()` 拉取（不在 UI 侧自行累加，保证与真相源一致）。
- `transcriptionStatus` 见 §7.3 `TranscriptionStatus`。
- 录音控制 UI 通过 `await recordingManager.start/stop/pause/resume(...)` 改变状态，再由 manager 回填本模型。

---

### 7.3 RecordingManager（actor）— 高层编排

`RecordingManager` 把状态、捕获流、管线、保存器、设备监控聚合为一个对象，对 UI 层（替代原 `recording_commands.rs`，映射见奠基 §1.6「录音控制」）提供「开始/停止/暂停/恢复/重连/查询」的统一入口。它是单例 `actor`（替代原全局 `static RECORDING_MANAGER: Mutex<Option<RecordingManager>>`），由根 `AppModel` 持有保活（见 §17）。

```swift
actor RecordingManager {
    private let state = RecordingState()
    private let captureService: AudioCaptureService     // §5：AVAudioEngine 麦克风 + SCStream/CoreAudio tap
    private let pipeline: AudioPipeline                  // §6：vDSP 混音/ducking/limiter + VAD
    private let saver = RecordingSaver()
    private var deviceMonitor: AudioDeviceMonitor?       // §4/§5：热插拔
    private var deviceEvents: AsyncStream<DeviceEvent>?  // 替代 mpsc::UnboundedReceiver<DeviceEvent>
    private weak var stateModel: RecordingStateModel?    // UI 镜像（§7.2）

    init(stateModel: RecordingStateModel) { ... }
}
```

#### 公共类型

```swift
// 替代原 RecordingArgs { save_path }（见下「save_path 澄清」）
struct TranscriptionStatus: Sendable {
    var chunksInQueue: Int = 0
    var isProcessing: Bool = false
    var lastActivityMs: UInt64 = 0
}
```

> **关于 `savePath` 的重要澄清（复刻者必读）**：原 `stop_recording` 入参 `RecordingArgs { save_path }` 中的 `save_path` **并不决定录音的实际落盘位置**。原 Rust 实现里函数体从不读取它，真正的落盘目录始终由 saver 经 `RecordingPreferences.defaultRecordingsFolder()` 自行决定（见 §7.4 `initializeMeetingFolder`）。Swift 版**直接不引入 `savePath` 参数**——`stop()` 无需此参数。原实现中 `save_path` 唯一的副作用（在薄包装层对其父目录 `create_dir_all`）与录音文件实际写到哪里毫无关系，Swift 版不复刻该副作用。

#### start：完整启动流程

映射原 `start_recording_with_devices_and_meeting`（奠基 §1.6：`start(mic:system:meetingName:)`）。

```swift
func start(mic: AudioDevice?, system: AudioDevice?, meetingName: String?) async throws
```

启动流程（复刻关键，照搬步骤与顺序）：

```
1. 若 state.isRecording 为真 → throw "Recording already in progress"
2. 模型就绪校验：try await TranscriptionService.validateModelReady()
   失败时把错误以 transcriptionError 流（{error, userMessage, actionable:false}）推给 UI 并 rethrow
   （对应原 emit "transcription-error"，见 §9 模型校验）
3. 加载偏好：let prefs = RecordingPreferences.load()
   读 (autoSave, preferredMic, preferredSystem)；读取失败回退 (true, nil, nil)
4. 麦克风解析：入参 mic ?? 按 preferredMic 名解析 ?? 默认输入设备；
   全失败 → throw（麦克风必须存在）
5. 系统音频解析：入参 system ?? 按 preferredSystem 名解析 ?? 默认输出设备；
   全失败 → nil（系统音频可选）
6. effectiveMeetingName = meetingName ?? "Meeting \(now, format: yyyy-MM-dd_HH-mm-ss)"
   await saver.setMeetingName(effectiveMeetingName)
7. 推断设备类型：对 mic/system 用 InputDeviceKind.detect(name:, frame:512, sampleRate:48000)
   推断蓝牙/有线/未知；缺省名 "No Microphone" / "No System Audio"，kind=.unknown
   await saver.setDeviceInfo(mic: micName, system: sysName)   // 写入 metadata 设备信息
8. 建录音落盘通道：recordingStream = await saver.startAccumulation(autoSave: autoSave)
   （AsyncStream<AudioChunk>，预混音音频的接收端；替代原 recording_sender）
9. 建转录通道 + 在 state 上挂 continuation：
   let (transcriptionStream, txContinuation) = AsyncStream<AudioChunk>.makeStream()
   await state.setAudioContinuation(txContinuation)
10. try await state.startRecording()      // 置状态、记起始时刻
11. await state.setErrorCallback { [weak self] e in /* 推 recordingError 给 UI，见下 */ }
12. 启动管线（§6）：把麦克风+系统音「专业混音」后送 recordingStream（录音路径），
    并对 VAD 过滤后的语音段经 state.sendAudioChunk 送转录路径：
    try await pipeline.start(
        state: state, transcriptionContinuation: txContinuation,
        sampleRate: 48000, recordingSink: recordingStream 的写入端,
        micName: micName, micKind: micKind, sysName: sysName, sysKind: sysKind)
13. try await Task.sleep(for: .milliseconds(50))   // 给管线初始化时间
14. try await captureService.startStreams(mic: mic, system: system)   // 启动捕获（送原始未混音块给管线，§5）
15. deviceMonitor?.startMonitoring(mic: mic, system: system)   // 失败仅记 warn，非致命
16. 启动转录任务：consume(transcriptionStream)，把段经 TranscriptionService 转成 TranscriptSegment
    再 await saver.addTranscriptSegment(...) 增量落盘 + 推送给 UI（§9/§18）
17. 更新 UI：await MainActor.run { stateModel.phase = .recording; stateModel.meetingName = effectiveMeetingName }
    reset speech-detected flag（§6 VAD）
    （对应原 emit "recording-started"{message, devices, workers:3}）
```

设计要点：管线同时做两件事——把麦克风+系统音专业混音后送录音路径（`recordingStream`），并对 VAD 过滤后的语音段送转录路径。**捕获流只产出原始未混音块**，混音与分发都在管线内完成（详见 §6）。

> 等价便捷入口：原 `start_recording`/`start_recording_with_meeting_name`/`start_recording_with_devices`（奠基 §1.6 全部映射到 `start(mic:system:meetingName:)`）。当两个设备入参都为 `nil` 时，走偏好/默认解析（步骤 4-5）；任一非 nil 则直接用该设备（解析失败抛 Err）。
>
> 原 `start_recording_with_defaults_and_auto_save` 的 macOS 蓝牙智能回退保留：若解析出的麦克风/扬声器是蓝牙设备（`transportType == Bluetooth`，见 §4），独立地各自回退到内建有线设备。原因：macOS 上蓝牙设备采样率可变，会让 Core Audio/ScreenCaptureKit 输出变速率流，导致 mic+system 混音不同步；内建设备采样率固定。用户仍通过蓝牙听声（播放路径），但录音走稳定有线路径。麦克风缺失则抛 Err。此回退由 §5 的 `safeRecordingDevices()` 提供，本章在步骤 4-5 调用。

#### stop：分阶段优雅关闭（保证零转录丢失）

映射原 `stop_recording`（奠基 §1.6：`stop(savePath:)`，但 savePath 不使用，见上澄清）。原实现分阶段 `emit "recording-shutdown-progress"{stage, message, progress}`；Swift 版把进度推给一个 `AsyncStream<ShutdownProgress>` 或回填 `RecordingStateModel`（供 UI 显示关闭进度）。

```swift
struct ShutdownProgress: Sendable { var stage: String; var message: String; var progress: Int }

func stop() async throws -> (folderURL: URL?, meetingName: String?)
```

分阶段流程（照搬阶段名/进度数/超时常量）：

```
阶段1  (progress 20, stage="stopping_audio")
  - 若 state.isRecording 为假 → 直接 return (nil, nil)
  - await stopStreamsAndForceFlush()   // 强制冲刷管线积累音频，消除 30s checkpoint 延迟
阶段1.5
  - 停止转录段监听任务（释放麦克风的关键一步之一；原 app.unlisten("transcript-update")）
阶段2  (progress 40, stage="processing_transcripts")
  - 启动每 500ms 推送详细进度的子任务
  - withThrowingTaskGroup + 超时 600s 等待转录任务把队列里所有块处理完
    超时仅 warn 后继续（宁可丢少量块也不无限挂起）；结束后取消进度子任务
阶段3  (progress 70, stage="unloading_model")
  - 超时 30s：读 transcript_settings.provider
    provider=="parakeet" → 卸载 ParakeetEngine 模型；否则默认卸载 WhisperEngine 模型（§9/§10）
阶段3.5  分析埋点
  - 先从 actor 同步提取所有数据（时长/暂停/段数/是否致命错误/设备名/已处理块数）再做埋点调用
  - classify(deviceName)：按关键词 bluetooth/airpods/beats/headphones/"bt "/wireless 判 "Bluetooth"，否则 "Wired"
    （隐私安全，不上报真实设备名）
  - AnalyticsService.trackMeetingEnded(...)（§16）
阶段4  (progress 90, stage="finalizing")
  - 提取 meetingFolder / meetingName
  - 超时 300s：let audioPath = try await saver.stopAndSave(recordingDuration: 有效时长)（落盘音频+转写+元数据）
  - state 已在阶段1 stop；置 stateModel.phase=.idle
  - 注意：本层不写数据库；把 folderURL/meetingName 返回给上层（UI/根模型），
    由 UI 在转录全部显示后再保存到 GRDB（meetings/transcripts 表，§3）
阶段5  (progress 100, stage="complete")
  - 推送 "recording-stopped"{message, folderURL, meetingName} 等价事件
  - 返回 (folderURL, meetingName)
```

即使中途失败，也应清理：置 `stateModel.phase = .idle`、调 `state.cleanup()`（对应原薄包装「即使失败也清 flag」）。

`stopStreamsAndForceFlush()` 顺序（注释强调顺序很重要，照搬）：

```
1. 先停 deviceMonitor（避免设备枚举/轮询拖慢关闭）
2. await state.stopRecording()             // 清设备引用，立刻释放麦克风
3. await captureService.stopStreams()      // §5
4. await pipeline.forceFlushAndStop()      // 强制冲刷管线内已积累音频（消除 30s checkpoint 延迟），§6
5. await state.cleanup()                   // 释放全部资源
```

其它停止粒度（保留语义）：
```swift
func stopStreamsOnly() async throws        // 停监控→停状态→停流→停管线（不保存、不强冲刷）
func saveRecordingOnly() async throws -> URL?   // 流已停后单独落盘
func cleanupWithoutSave() async            // 退出/异常时不保存清理（只调 state.cleanup()）
```

#### pause / resume

```swift
func pause() async throws    // 推 "recording-paused"；置 stateModel.phase=.paused
func resume() async throws   // 推 "recording-resumed"；置 stateModel.phase=.recording
```

`state.isRecording` 为假时抛 `"No recording is currently active"`。暂停的真正阻断点在 `state.sendAudioChunk`（暂停时静默丢弃，见 §7.1）。

#### 查询/转发方法（薄封装到 state 或 saver）

```swift
var isRecording: Bool { get async }
var isPaused: Bool { get async }
var isActive: Bool { get async }
func getStats() async -> RecordingStats
func getRecordingDuration() async -> Double?
func getActiveRecordingDuration() async -> Double?
func getTotalPauseDuration() async -> Double
func getCurrentPauseDuration() async -> Double?
func getErrorInfo() async -> (UInt32, AudioError?)
func getRecordingStats() async -> (checkpointCount: Int, sampleRate: Int)   // 转发 saver
var hasFatalError: Bool { get async }
func setMeetingName(_ name: String?) async               // 转发 saver
func addTranscriptSegment(_ segment: TranscriptSegment) async
func addTranscriptChunk(_ text: String) async
func getTranscriptSegments() async -> [TranscriptSegment]
func getMeetingName() async -> String?
func getMeetingFolder() async -> URL?
func transcriptHistory() async -> [TranscriptSegment]    // 页面刷新后同步用
var transcriptionStatus: TranscriptionStatus { get async }
```

`getTranscriptionStatus` 返回 `TranscriptionStatus{ chunksInQueue, isProcessing, lastActivityMs }`（供 UI 显示转录积压）。

#### 设备断开/重连编排

映射奠基 §1.6「设备热插拔/蓝牙 → AudioDeviceMonitor」。

```swift
func deviceEventsStream() -> AsyncStream<DeviceEvent>    // 替代 poll_audio_device_events（原前端每 1-2s 轮询）
func attemptDeviceReconnect(deviceName: String, type: DeviceMonitorType) async throws -> Bool
func handleDeviceDisconnect(deviceName: String, type: DeviceMonitorType) async
func handleDeviceReconnect(deviceName: String, type: DeviceMonitorType) async throws
var isReconnecting: Bool { get async }
func getReconnectionStatus() async -> ReconnectionStatus
func getActiveAudioOutput() async throws -> AudioOutputInfo   // 蓝牙播放告警（§5 playbackMonitor）
```

- `attemptDeviceReconnect`：`captureService.listAudioDevices()` 找同名设备；找到后按类型停旧流 → `Task.sleep(for: .milliseconds(100))` → 用新设备重启 `startStreams`（保持另一路设备不变）→ 更新 `state` 中对应设备引用，返回 `true`；未找到返回 `false`。Swift actor 已串行化，无需原 Rust `spawn_blocking + block_on` 绕 `MutexGuard` 不能跨 `.await` 的限制。
- `handleDeviceDisconnect`：仅把 `state` 标记为「正在重连」（`startReconnecting`，保持录音存活、进入等待态），**不立即停录**。
- `DeviceEvent → DeviceEventResponse` 映射（供 UI），保留三种事件：

```swift
enum DeviceEventResponse: Sendable {
    case deviceDisconnected(deviceName: String, deviceType: String)
    case deviceReconnected(deviceName: String, deviceType: String)
    case deviceListChanged
}
struct ReconnectionStatus: Sendable {
    var isReconnecting: Bool
    var disconnectedDevice: DisconnectedDeviceInfo?
}
struct DisconnectedDeviceInfo: Sendable { var name: String; var deviceType: String }
```

`attemptDeviceReconnect` 的 `deviceType` 字符串仅接受 `"Microphone"`/`"SystemAudio"`（否则抛 Err）。

#### 错误回调 → UI

`state.setErrorCallback` 里把 `AudioError.userMessage` 推给 UI（对应原 emit `"recording-error"`，载荷是 `userMessage` 英文串）。`RecordingStateModel.lastErrorMessage` 接收。

---

### 7.4 RecordingSaver（actor）— 会话落盘协调

`RecordingSaver` 协调一次录音会话的三类落盘产物：**音频（委派给 IncrementalSaver）**、**transcripts.json（转写段）**、**metadata.json（会议元数据）**，并暴露增量更新与最终保存。

```swift
actor RecordingSaver {
    private var incrementalSaver: IncrementalSaver?       // 仅 autoSave 时存在
    private var meetingFolder: URL?
    private var meetingName: String?
    private var metadata: MeetingMetadata?
    private var transcriptSegments: [TranscriptSegment] = []
    private var isSaving = false
}
```

序列化数据结构（`Codable`，复刻照抄字段顺序与类型/键名）：

```swift
struct TranscriptSegment: Codable, Sendable {
    var id: String
    var text: String
    var audioStartTime: Double      // 距录音起始秒（回放同步，对齐 §3.2 transcripts 表）
    var audioEndTime: Double
    var duration: Double
    var displayTime: String         // 形如 "[02:15]"
    var confidence: Float
    var sequenceID: UInt64
}

struct MeetingMetadata: Codable, Sendable {
    var version: String             // "1.0"
    var meetingID: String?          // 由上层（GRDB 写入后）回填
    var meetingName: String?
    var createdAt: String           // ISO 8601 / RFC3339
    var completedAt: String?
    var durationSeconds: Double?
    var devices: DeviceInfo
    var audioFile: String           // "audio.caf" 或 ""（不存音频时）
    var transcriptFile: String      // "transcripts.json"
    var sampleRate: Int             // 48000
    var status: String              // "recording" | "completed" | "error"
}

struct DeviceInfo: Codable, Sendable {
    var microphone: String?
    var systemAudio: String?
}
```

> 与原实现差异：原 `audio_file: "audio.mp4"`（FFmpeg AAC），Swift 版改为 **`audio.caf`**（AVAudioFile 写 Float32 PCM 到 CAF 容器，奠基铁律 #7）。JSON 字段名沿用原命名约定，但 Swift `Codable` 默认输出 camelCase；若要与原 `snake_case`（`audio_start_time` 等）保持磁盘兼容，给 `TranscriptSegment`/`MeetingMetadata` 配 `CodingKeys` 显式映射到 snake_case，**键名照搬原文件**（`audio_start_time`/`audio_end_time`/`sequence_id`/`display_time`/`meeting_id`/`meeting_name`/`created_at`/`completed_at`/`duration_seconds`/`audio_file`/`transcript_file`/`sample_rate`/`system_audio`）。

方法签名形态：

```swift
init() {}
func setMeetingName(_ name: String?)
func setDeviceInfo(mic: String?, system: String?)        // 更新 metadata 并落盘
func addTranscriptSegment(_ segment: TranscriptSegment)   // 按 sequenceID upsert + 增量写盘
func addTranscriptChunk(_ text: String)                   // 旧法：构造最简 segment(seq=0)
func startAccumulation(autoSave: Bool) -> AsyncStream<AudioChunk>   // 返回录音落盘通道
func getStats() -> (checkpointCount: Int, sampleRate: Int)          // (checkpoint 数, 48000)
func stopAndSave(recordingDuration: Double?) async throws -> String?   // 返回最终音频路径字符串
func getMeetingFolder() -> URL?
func getTranscriptSegments() -> [TranscriptSegment]
func getMeetingName() -> String?
// 私有
private func initializeMeetingFolder(meetingName: String, createCheckpoints: Bool) throws
private func writeMetadata(folder: URL, metadata: MeetingMetadata) throws
private func writeTranscriptsJSON(folder: URL) throws
```

#### startAccumulation 行为

- 建 `AsyncStream<AudioChunk>.makeStream()`，把 continuation 内部保存、stream 返回给调用方（即管线的录音路径写入端，替代原 `recording_sender`）。
- 调 `initializeMeetingFolder(name, createCheckpoints: autoSave)`：**无论 autoSave 真假都建会议文件夹**（用于转写/元数据）；仅 `autoSave=true` 时才建 `.checkpoints/` 子目录并初始化 `IncrementalSaver`。
- 启动一个累积 `Task`：`for await chunk in stream { ... }`；每次先检查 `isSaving`（false 则 break）；若 `autoSave` 为真则把块送给 `incrementalSaver.addChunk(chunk)`；为假则丢弃（转录已在更早的管线阶段完成）。
- 置 `isSaving = true`。

#### initializeMeetingFolder

- 基目录 = `RecordingPreferences.defaultRecordingsFolder()`（**注意：此处用的是默认目录函数，未读用户在偏好里改过的 `saveFolder`**——复刻须保持一致，这是当前实现的实际行为；见 §7.6）。
- 调 `createMeetingFolder(base:name:createCheckpoints:)`（文件名清洗规则见 §7.8）。
- 若 `createCheckpoints` 为真：`IncrementalSaver(meetingFolder:, sampleRate: 48000)`。
- 构造初始 `MeetingMetadata`（`version:"1.0"`, `status:"recording"`, `audioFile = createCheckpoints ? "audio.caf" : ""`, `transcriptFile:"transcripts.json"`, `sampleRate:48000`, `createdAt = ISO8601(now)`），写 `metadata.json`。

#### 原子写盘（两个 writer 共用模式）

`writeMetadata` 与 `writeTranscriptsJSON` 均采用「写临时文件 → rename 原子替换」（用 `FileManager.replaceItemAt(_:withItemAt:)` 或先写 `.tmp` 再 `moveItem`）：

- metadata：写 `.metadata.json.tmp` → 替换成 `metadata.json`。
- transcripts：先克隆 `transcriptSegments`（actor 内已天然隔离，无需额外锁）→ 组 JSON `{version, segments, last_updated, total_segments}` → `JSONEncoder`（`.prettyPrinted`）→ 写 `.transcripts.json.tmp` → 校验 tmp 存在 → 替换成 `transcripts.json`。每步失败抛带上下文的错误。

`transcripts.json` 落盘的完整结构（照抄）：

```json
{
  "version": "1.0",
  "segments": [ /* TranscriptSegment[] */ ],
  "last_updated": "2025-10-03T08:25:23.123Z",
  "total_segments": 12
}
```

`addTranscriptSegment`：按 `sequenceID` 在内存数组中查找——存在则替换（更新），否则 append（新增）；随后若已有 `meetingFolder` 立即调 `writeTranscriptsJSON` 做增量落盘。

#### stopAndSave 行为

```
1. isSaving = false；try await Task.sleep(for: .milliseconds(200)) 等最后几个块落地
2. shouldSaveAudio = (incrementalSaver != nil)
   若否 → return nil（autoSave 关闭，转写/元数据已增量保存）
3. let finalAudioPath = try await incrementalSaver.finalize()   // 合并所有 checkpoint 为 audio.caf
4. writeTranscriptsJSON 并校验文件存在
5. 更新 metadata：status="completed"、completedAt=now、
   durationSeconds = recordingDuration ?? 最后一个段的 audioEndTime；写盘
6. 推送 "recording-saved"{audioFile, transcriptFile, meetingName, meetingFolder} 等价事件
7. 清空 transcriptSegments
8. return finalAudioPath
```

---

### 7.5 IncrementalSaver（actor）— 增量保存与崩溃恢复

`IncrementalSaver` 每累积约 30 秒音频就写一个 checkpoint 文件，降低内存占用并支持崩溃恢复；结束时把所有 checkpoint 合并为单一 `audio.caf`。原 Rust 用 FFmpeg `concat -c copy` 合并 mp4；Swift 版用 **AVAudioFile** 顺序读各 checkpoint、写入合并文件（Float32 PCM 直拷，无重编码，见下）。

```swift
actor IncrementalSaver {
    private var checkpointBuffer: [Float] = []                 // 只存混音后单流（原 AudioData{ data:[f32] }）
    private let checkpointIntervalSamples: Int                 // = sampleRate * 30 = 1_440_000 @48kHz
    private var checkpointCount: UInt32 = 0
    private let checkpointsDir: URL                            // meetingFolder/.checkpoints
    private let meetingFolder: URL
    private let sampleRate: Int

    init(meetingFolder: URL, sampleRate: Int) throws           // .checkpoints 不存在则尝试创建；失败抛 Err
    func addChunk(_ chunk: AudioChunk) throws
    func finalize() async throws -> URL                        // 返回 audio.caf 路径
    private func mergeCheckpoints(output: URL) async throws
    private func saveCheckpoint() throws
    func getMeetingFolder() -> URL { meetingFolder }
    func getCheckpointCount() -> UInt32 { checkpointCount }
}
```

关键算法/常量（照搬）：

- **checkpoint 阈值**：`checkpointBuffer` 累计样本数 **≥ `sampleRate * 30`**（48kHz 即 30 秒、**1,440,000 样本**）时触发 `saveCheckpoint` 并清空缓冲。
- **checkpoint 文件名**：`audio_chunk_%03d.caf`（三位零填充，从 000 起），存于 `.checkpoints/`。（原为 `.mp4`，Swift 版改 `.caf`。）
- **checkpoint 编码**：把缓冲 `[Float]`（单声道、48kHz）写入一个 `AVAudioFile(forWriting: settings:)`，settings 用 `AVFormatIDKey: kAudioFormatLinearPCM`、`AVSampleRateKey: 48000`、`AVNumberOfChannelsKey: 1`、`AVLinearPCMBitDepthKey: 32`、`AVLinearPCMIsFloatKey: true`、`AVLinearPCMIsNonInterleaved: false`，容器为 CAF（文件扩展名 `.caf`）。空缓冲跳过。把 `[Float]` 填进 `AVAudioPCMBuffer` 后 `try file.write(from: buffer)`。
- **finalize**：先保存残余缓冲（非空则再写一个 checkpoint）；`checkpointCount == 0` → 抛 `"No audio checkpoints to merge"`；否则 `mergeCheckpoints` 到 `meetingFolder/audio.caf`，成功后删 `.checkpoints` 目录（`removeItem`，失败仅记 warn）。
- **mergeCheckpoints**：列出 `.checkpoints/` 下所有 `.caf`，**按文件名升序排序**（`audio_chunk_000`<`001`<…）；建一个目标 `AVAudioFile(forWriting:)`（同上 CAF Float32 mono 48k 设置）；对每个 checkpoint 顺序 `AVAudioFile(forReading:)` → 循环 `read(into: buffer)` → `outputFile.write(from: buffer)` 直拷样本（同格式无需转换，等价原 `-c copy` 的「不重编码」语义，合并极快）。任一源文件读失败则抛 Err。
  > 与原差异：原用 `ffmpeg -f concat -safe 0 -i concat_list.txt -c copy -y audio.mp4`，并生成 `concat_list.txt`（每行 `file '<canonicalize 绝对路径>'`）。Swift 版无外部进程、无 `concat_list.txt`，直接用 AVAudioFile 串接。若希望保留 mp4(AAC) 产物可另开 `AVAssetWriter`/`AVAssetExportSession`，但**基线落盘格式为 CAF**（铁律 #7）。

#### 崩溃恢复接口（映射奠基 §1.6「音频恢复/checkpoint → IncrementalSaver」）

```swift
struct AudioRecoveryStatus: Codable, Sendable {
    var status: String                  // "success" | "partial" | "failed" | "none"
    var chunkCount: UInt32
    var estimatedDurationSeconds: Double
    var audioFilePath: String?
    var message: String
}

// 静态/独立函数（无需活动会话，传 meetingFolder 路径即可）
static func recoverAudioFromCheckpoints(meetingFolder: URL) async -> AudioRecoveryStatus
static func cleanupCheckpoints(meetingFolder: URL) throws
static func hasAudioCheckpoints(meetingFolder: URL) -> Bool
```

- `recoverAudioFromCheckpoints`：`.checkpoints` 不存在或无 `.caf` → 返回 `status:"none"`；否则扫描所有 `.caf`、**按文件名排序**、估算时长 = `chunkCount * 30.0`、用 AVAudioFile 串接合并到 `meetingFolder/audio.caf`；成功返回 `"success"`，合并失败返回 `"failed"`（**不抛 Err，把错误塞进 message**）。
- `cleanupCheckpoints`：`.checkpoints` 存在则 `removeItem`。
- `hasAudioCheckpoints`：`.checkpoints` 存在且含 `.caf` 则 `true`。
- **单元测试（建议保留作正确性校验，照搬原测）**：`testCheckpointCreation`——120 个 0.5s/24000 样本块（共 60s）应产生 **2 个 checkpoint** 并验证合并成功；`testEmptyRecording`——空录音 `finalize` 应抛 Err。

---

### 7.6 RecordingPreferences — 录音偏好持久化

偏好结构（`Codable`）。macOS-only，无 Windows/Linux 分支；`systemAudioBackend` 始终有意义（系统音频后端选择）。

```swift
struct RecordingPreferences: Codable, Sendable {
    var saveFolder: URL
    var autoSave: Bool
    var fileFormat: String                  // 默认 "caf"（原为 "mp4"）
    var preferredMicDevice: String?
    var preferredSystemDevice: String?
    var systemAudioBackend: String?         // "screencapturekit" | "coreaudio"
}
```

`默认值`：`saveFolder = defaultRecordingsFolder()`、`autoSave = true`、`fileFormat = "caf"`、首选设备 `nil`；`systemAudioBackend = "screencapturekit"`（奠基铁律 #3：系统音频默认走 ScreenCaptureKit，Core Audio process tap 仅备选；原 Rust 默认 `"coreaudio"`，Swift 版改默认 `"screencapturekit"`）。

**默认录音目录** —— `static func defaultRecordingsFolder() -> URL`（macOS only）：

```
~/Movies/meetily-recordings
  = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
    .appendingPathComponent("meetily-recordings")
  回退：.documentDirectory；再兜底 URL(fileURLWithPath: ".")
```

> 子目录名 `meetily-recordings` 沿用原命名（不改成 my-meeting，保持磁盘兼容与可发现性）。

辅助函数与文件名生成：

```swift
static func ensureRecordingsDirectory(_ url: URL) throws       // 不存在则 createDirectory(withIntermediateDirectories:)
static func generateRecordingFilename(format: String) -> String  // "recording_{yyyyMMdd_HHmmss}.{format}"
static func load() -> RecordingPreferences                      // 读 UserDefaults；失败/缺失返回默认值
static func save(_ prefs: RecordingPreferences) throws
```

**持久化位置**：用 `UserDefaults`（替代原 `tauri_plugin_store` 的 `recording_preferences.json`），键 `"recording.preferences"`，值是整个 `RecordingPreferences` 的 JSON（`JSONEncoder`/`JSONDecoder`）。轻量布尔/字符串项也可用 `@AppStorage` 直接绑 UI。读时若缺失/反序列化失败 → 返回默认值。`load` 时把 `systemAudioBackend` 同步成当前实际 backend；`save` 时若给了 backend 字符串则调 `AudioCaptureService.setCurrentBackend(...)`（§5），并 `ensureRecordingsDirectory(saveFolder)`。

> **复刻一致性提醒**：尽管偏好里有 `saveFolder`，但 `RecordingSaver.initializeMeetingFolder` 当前用的是 `defaultRecordingsFolder()`（不读 `saveFolder`），见 §7.4。这是原实现的真实行为，照搬即可（不要「顺手修正」成读 `saveFolder`）。

服务方法（映射奠基 §1.6「录音偏好 → RecordingPreferences」）：

```swift
func getRecordingPreferences() -> RecordingPreferences
func setRecordingPreferences(_ prefs: RecordingPreferences) throws
func getDefaultRecordingsFolderPath() -> String
func openRecordingsFolder()                         // NSWorkspace.shared.open(saveFolder)（替代 explorer/open/xdg-open）
func selectRecordingFolder() async -> URL?          // NSOpenPanel(canChooseDirectories:true)（原恒返回 nil 未实现；Swift 版可实接）
// 音频捕获后端选择
func getAvailableAudioBackends() -> [String]        // ["screencapturekit", "coreaudio"]
func getCurrentAudioBackend() -> String
func setAudioBackend(_ backend: String) throws
func getAudioBackendInfo() -> [BackendInfo]         // BackendInfo { id, name, description }
```

后端选择（macOS，见奠基铁律 #3 与 §4/§5）：
- `screencapturekit`：ScreenCaptureKit 系统音频捕获（**默认**，更稳）。
- `coreaudio`：Core Audio process tap（备选；macOS 14.4+ 需「Audio Capture」权限）。

`setAudioBackend` 把字符串经 `AudioCaptureBackend(rawValue:)` 解析（仅接受上述两值，无效则抛 Err）；切到 CoreAudio 时若权限未授予，尝试打开「系统设置」（`NSWorkspace.open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")`）并返回提示性 Err。`BackendInfo` 用于 UI 展示后端名与说明（如 `{ id:"screencapturekit", name:"ScreenCaptureKit", description:"System-level audio mixing (recommended)" }`）。

---

### 7.7 电平监控（交互层，复用 §6 LevelMonitor）

原 `level_monitor.rs` 的 `AudioLevelMonitor` 在本章仅作交互层提及——实际录音控制 UI 的电平指示**复用 §6 的 `LevelMonitor`**（管线侧电平监控），不在本章重新实现。映射奠基 §1.6：`start/stop/is_audio_level_monitoring → LevelMonitor.start()/stop()/var isMonitoring`。

保留的对外数据形态与行为约定（供 UI；具体实现见 §6）：

```swift
struct AudioLevelData: Sendable {
    var deviceName: String
    var deviceType: String       // "input" | "output"
    var rmsLevel: Float          // clamp 0–1
    var peakLevel: Float         // clamp 0–1
    var isActive: Bool           // = rmsLevel > 0.001（噪声门限）
}
struct AudioLevelUpdate: Sendable { var timestamp: UInt64; var levels: [AudioLevelData] }
```

交互要点（照搬魔法常量）：
- 电平更新经 `AsyncStream<AudioLevelUpdate>` 每 **100ms** 推一次（替代原 emit `audio-levels` 事件）。
- 电平算法：转单声道后用 `vDSP_rmsqv` 算 RMS、`vDSP_maxmgv` 算 peak（均 clamp 到 0–1，见 §4 DSP），`isActive = rms > 0.001`。
- 仅支持输入设备实时监控；输出设备需 loopback，返回「not supported」。
- 全局开关用一个 `actor`/`@Observable` 的 `isMonitoring` 标志（替代原 `lazy_static + AtomicBool`）。

---

### 7.8 落盘产物总览与跨章交互点

一次启用 autoSave 的会议在磁盘上的结构：

```
<saveFolder 默认 ~/Movies/meetily-recordings>/
└── <SanitizedMeetingName>_<YYYY-MM-DD_HH-MM>/        # createMeetingFolder 生成
    ├── audio.caf                                       # finalize 合并产物（Float32 PCM, 单声道, 48kHz, CAF 容器）
    ├── transcripts.json                                # 转写段（增量更新，原子写）
    ├── metadata.json                                   # 会议元数据（原子写）
    └── .checkpoints/                                   # 仅录制中存在，finalize 后删除
        ├── audio_chunk_000.caf
        ├── audio_chunk_001.caf
        └── ...
```

文件名规则（照搬）：`sanitizeFilename` 把 `/ \ : * ? " < > |` 与控制字符替换为 `_` 并 `trim`；文件夹时间戳格式 `yyyy-MM-dd_HH-mm`；自动会议名格式 `Meeting yyyy-MM-dd_HH-mm-ss`（用本地时区）。音频落盘由 AVAudioFile 完成：**Float32 PCM → CAF 容器**（不写 WAV，奠基铁律 #7）。原 FFmpeg AAC 编码（`-c:a aac -b:a 192k -profile:a aac_low -movflags +faststart -f mp4`）与 `concat_list.txt` 均不复刻。

> 与原差异（删除清单）：原 `.mp4`（AAC-LC 192k）→ `.caf`（Float32 PCM）；checkpoint `audio_chunk_NNN.mp4` → `.caf`；无 `concat_list.txt`；无 FFmpeg。

**状态/事件流清单（替代原 Tauri 事件，载荷形态保留）**——Swift 版经 `AsyncStream` 或 `@Observable` 属性推给 UI：

| 事件/流 | 触发处 | 载荷要点 | Swift 承载 |
| --- | --- | --- | --- |
| `transcriptUpdate` | 转录任务（§9） | `{ text, timestamp, source, sequenceID, chunkStartTime, isPartial, confidence, audioStartTime, audioEndTime, duration }`；start 时消费以累积 segment | `AsyncStream<TranscriptUpdate>` |
| `recordingStarted` | `start()` | `{ message, devices, workers:3 }` | `stateModel.phase=.recording` |
| `recordingStopped` | `stop()` | `{ message, folderURL, meetingName }` | `stop()` 返回值 |
| `recordingShutdownProgress` | `stop()` 各阶段 | `{ stage, message, progress }`（stage ∈ stopping_audio/processing_transcripts/unloading_model/finalizing/complete） | `AsyncStream<ShutdownProgress>` |
| `recordingSaved` | `saver.stopAndSave` | `{ audioFile, transcriptFile, meetingName, meetingFolder }` | `AsyncStream` |
| `recordingPaused` / `recordingResumed` | `pause()`/`resume()` | `{ message }` | `stateModel.phase` |
| `recordingError` | errorCallback | 字符串 `AudioError.userMessage` | `stateModel.lastErrorMessage` |
| `transcriptionError` | 模型校验/初始化失败 | `{ error, userMessage, actionable }` | `AsyncStream` / UI alert |
| `audioLevels` | LevelMonitor（每 100ms，§6/§7.7） | `AudioLevelUpdate{ timestamp, levels }` | `AsyncStream<AudioLevelUpdate>` |

**与其他章节的交互点**：

- **§5（捕获/设备）**：`AudioCaptureService`（`startStreams`/`stopStreams`/`listAudioDevices`/`setCurrentBackend`）、`AudioDevice`/设备解析（默认输入/输出、首选名解析、`safeRecordingDevices()` 蓝牙回退）、`AudioDeviceMonitor`/`DeviceEvent`/`DeviceMonitorType`、`InputDeviceKind.detect`、`AudioCaptureBackend`、`playbackMonitor`（蓝牙播放告警）。电平监控复用 §6 `LevelMonitor`。
- **§6（管线）**：`AudioPipeline.{start, stop, forceFlushAndStop}`；管线把预混音流送录音路径、把 VAD 后语音段送转录路径。
- **§9-§12（转录）**：`TranscriptionService.{validateModelReady, startTranscriptionTask, resetSpeechDetectedFlag}`、`TranscriptUpdate`；停录时按 `transcript_settings.provider` 卸载 WhisperEngine（§9）或 ParakeetEngine（§10）模型。
- **§3（数据层）**：停录时本层**不写数据库**，仅把 `folderURL`/`meetingName` 返回给上层，由 UI 在转录全部显示后再保存到 GRDB（`meetings`/`transcripts` 表，命名参数字典写法见奠基铁律 #1）。读 `transcript_settings`/`settings` 用于卸载模型与埋点。
- **§8（导入/恢复）**：崩溃恢复 `recoverAudioFromCheckpoints`/`cleanupCheckpoints`/`hasAudioCheckpoints` 可由首启检测调用（§8 导入/恢复入口）。
- **§16（通知/分析）**：`AnalyticsService.trackMeetingEnded(...)` 上报隐私安全的会议结束埋点；`NotificationService` 发录制开始/停止通知（由 UI/根模型在状态变化时触发，替代原托盘刷新 `tray::update_tray_menu`）。
- **§17（应用骨架）**：录音状态变化经 `MenuBarExtra`（替代托盘）反映；`RecordingManager`/`RecordingStateModel` 由根 `AppModel` 持有保活（替代原全局 `static RECORDING_MANAGER`）。
