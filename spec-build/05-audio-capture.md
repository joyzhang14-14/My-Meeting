## 5. 音频捕获与音频流

本章描述 MyMeeting 如何从**麦克风**和**系统音频**（system audio，即扬声器输出的混音——会议另一方的声音、视频播放声等）捕获原始 PCM 样本，并把它们送进音频管线（pipeline，混音/VAD/电平监控见 §6）。范围限定在「捕获层」：`AVAudioEngine` 麦克风 tap 的建立、系统音频两条后端（**默认 ScreenCaptureKit**、**备选 Core Audio process tap**）、捕获后端的全局选择与持久化、重采样发生的位置，以及承载样本的核心数据结构 `AudioChunk`。

捕获层**不做混音、不做 VAD**；它只负责「把声音变成 `[Float]` 样本流并喂给下游 `AudioCapturePipeline`（§6）」。下游随后做单声道折叠、重采样、麦克风增强，再把 `AudioChunk` 发往录音编排（§7）的内部通道。

> 与原 Rust 版的总体映射（一句带过，后文不再重复）：原 `cpal` 输入流 → `AVAudioEngine.inputNode.installTap`；原 `cidre` Core Audio tap → Swift 直接调 CoreAudio C API（`CATapDescription` + `AudioHardwareCreateProcessTap` + `AudioHardwareCreateAggregateDevice` + `AudioDeviceCreateIOProcIDWithBlock`）；原 `rubato::SincFixedIn` 重采样 → `AVAudioConverter`；原 Tauri `emit/listen` 事件 → `AsyncStream`；原 `tokio::mpsc` 通道 → `AsyncStream.Continuation`。被删除/无需的依赖：`cpal`、`rubato`、`ringbuf`、`cidre`、`futures`，以及 Windows（WASAPI）/Linux（ALSA）所有跨平台分支、`audio_v2/` 与 `system_audio_stream.rs` 等废弃文件——全部不实现。本章只在「映射/删除说明」处一句带过这些名字。

### 5.1 目录结构与编译装配

捕获相关源码位于 `MyMeeting/Audio/Capture/`（§1.5 模块布局）：

```
MyMeeting/Audio/Capture/
├── AudioChunk.swift                 # AudioChunk / DeviceType / AudioError 数据结构（§5.2）
├── MicrophoneCaptureService.swift   # AVAudioEngine 麦克风 tap（§5.3）
├── SystemAudioService.swift         # 系统音频协议 + 公共入口（跨平台外观，§5.4）
├── SCKSystemAudioService.swift      # 默认后端：ScreenCaptureKit SCStream（§5.5）
├── CoreAudioTapService.swift        # 备选后端：Core Audio process tap（§5.6）
├── AudioBackend.swift               # 后端枚举 + 偏好存储（§5.8）
├── SystemAudioMonitor.swift         # 系统音频「监控」探测器 + 事件流（§5.9）
└── ObjCExceptionCatcher.{h,m}       # ObjC try/catch helper（兜 NSException，§5.3）
```

> **装配铁律**：每新增/删除/重命名上述任一 `.swift` 文件后，必须重跑 `xcodegen generate`（见奠基铁律 #11）。`ObjCExceptionCatcher` 作为独立 ObjC 文件，在 `project.yml` 里通过 bridging header 或独立 module 暴露给 Swift（与参考工程 My-Portrait 的 `MyPortraitObjC` 同款）。

捕获层向上游暴露的统一抽象：每个捕获服务都产出**一条 `AsyncStream<AudioChunk>`**（替代原 `mpsc::UnboundedSender<AudioChunk>`）。录音编排（§7）持有麦克风服务与系统音频服务两个实例，`for await chunk in service.chunks` 各自消费，再在 §6 做 50ms 窗口对齐与混音。

> 原 Rust 版的两个废弃文件（`microphone.rs` 占位、`system_audio_stream.rs` 早期 Core Audio 增强流）与整个 `audio_v2/` 目录在 Swift 版**不存在**（全新实现，无历史包袱），不复刻。

### 5.2 核心数据结构：`AudioChunk` 与相关类型

定义在 `AudioChunk.swift`，是捕获层向管线传递音频的唯一载荷类型。全部为值类型 `struct`/`enum`，天然 `Sendable`，可安全跨并发边界（actor / `AsyncStream`）传递。

```swift
/// 设备类型（用于区分混音两路；只有这两个变体，不要加 Output/Input）
enum DeviceType: String, Sendable {
    case microphone   // 麦克风
    case system       // 系统音频（扬声器输出混音）
}

/// 捕获产出的音频块（带元数据）。Sendable 值类型。
struct AudioChunk: Sendable {
    var samples: [Float]        // 单声道 Float32 样本，范围约 [-1.0, 1.0]
    var sampleRate: Int         // 此 chunk 的采样率（经重采样后通常为 48000）
    var timestamp: Double       // 相对录制起点的时间戳（秒）—— 用于对齐与回放同步，绝不可丢
    var chunkID: UInt64         // 单调递增的块序号（每个捕获服务各自计数）
    var deviceType: DeviceType
}

/// 经 VAD 处理后用于「录音保存路径」的块（管线产物，§6，非本章重点）
struct ProcessedAudioChunk: Sendable {
    var samples: [Float]
    var sampleRate: Int
    var timestamp: Double
    var deviceType: DeviceType
}
```

> **时间戳语义（保留原文契约）**：`timestamp` 是「相对录制起点的秒数」，由捕获服务在收到首个缓冲时记 `recordingStartHostTime`，之后每块用 `(当前主机时钟 - 起点) / 时基` 计算。它最终落进 `transcripts` 表的 `audio_start_time`（§3.1），用于「点击 transcript 文字跳到对应音频位置」的回放同步（§1.3 洞见 2）。**不要**用 chunk 计数 × 块时长来近似时间戳——蓝牙抖动会让它漂移；以主机时钟为准。

`DeviceType` 严格只有 `.microphone` 与 `.system` 两个变体（与原 `recording_state.rs` 一致）。原废弃代码里的 `Output`/`Input` 变体**不要**加入。

**`AudioError` 错误分类**（同文件），覆盖捕获/录制全链路，与捕获相关的有：

```swift
enum AudioError: Error, Sendable {
    case deviceDisconnected      // 设备热拔（可恢复）
    case streamFailed(String)    // 流建立/运行失败（可恢复）
    case permissionDenied        // TCC 权限被拒（不可恢复）
    case sampleRateUnsupported   // 采样率不支持（可恢复）
    case bufferOverflow          // 缓冲溢出（可恢复）

    var isRecoverable: Bool { /* 见下表 */ }
    var userMessage: String { /* 面向用户的中文说明 */ }
}
```

错误累计与自动停止的**魔法常量（照搬）**由录音状态机（§7）持有：录制过程中 `reportError` 累计——**可恢复错误累计到 10、总错误累计到 15** 即自动调用 `stop()`；**不可恢复错误（如 `permissionDenied`）立即停止**。本章捕获服务遇错只负责 `throw`/`yield` 错误事件，累计判定在 §7。

**捕获层出口的边界行为**（原 `send_audio_chunk` 语义，由捕获服务的 `emit(_:)` 内部方法实现）：

```swift
private func emit(_ chunk: AudioChunk) {
    guard isRecording else { return }     // 未录制：静默丢弃
    guard !isPaused else { return }       // 暂停态：静默丢弃，不报错（保留原契约）
    continuation.yield(chunk)             // 正常：投进 AsyncStream
}
```

`isPaused` 时**静默丢弃该块**（不报错、不中断流）——这与原 Rust `send_audio_chunk` 在暂停态返回 `Ok(())` 而丢弃的行为一致。

### 5.3 麦克风捕获：`MicrophoneCaptureService`

麦克风**永远**走这条路，与系统音频后端的选择无关（原契约：`device_type == Microphone` 永远走 cpal，Swift 版即永远走 `AVAudioEngine` tap）。本服务用 `actor` 包裹（串行化 start/stop，避免重入崩溃）。

```swift
actor MicrophoneCaptureService {
    // chunks：稳定的输出流，消费方订阅它即可，跨设备热插拔不断（见 §5.3.5）
    nonisolated let chunks: AsyncStream<AudioChunk>

    func start() async throws        // 触发麦克风权限弹窗 + 建 engine + installTap
    func stop() async                // 停 engine + removeTap + 释放 engine
    var isRunning: Bool { get }
}
```

#### 5.3.1 懒构造 `AVAudioEngine`（必须遵守）

**`AVAudioEngine` 必须懒构造**：仅 `AVAudioEngine()` 这一步就会拉起 Audio Toolbox 的 `caulk.messenger` XPC 通道；该通道一旦活着，进程里其他无关代码（如 SCK 回调、Combine sink）撞错队列时会触发 `dispatch_assert_queue_fail` 把整个进程 abort。**唯一不崩的姿势就是「不录音时从不构造 `AVAudioEngine`」**——只在真正要录的那一刻才 `engine = AVAudioEngine()`，停止时把 `engine`/`converter`/`targetFormat` 全置 `nil` 让 ARC 回收（否则内部 AUHAL 仍持麦克风硬件连接，macOS 把 app 当「正在录」，蓝牙耳机会被强切到 HFP 低音质）。代价：下次 `start()` 重建 engine ~50ms 开销，可接受。

`actor` 字段：

```swift
private var engine: AVAudioEngine?           // 懒构造、停止时置 nil
private var targetFormat: AVAudioFormat?     // 16k mono Float32 目标
private var converter: AVAudioConverter?     // 输入原生格式 → 目标
private var tapInstalled: Bool = false       // 是否真装过 tap（stop 时据此决定 removeTap）
private var starting: Bool = false           // 重入闸（见下）
private var continuation: AsyncStream<AudioChunk>.Continuation?
private var chunkCounter: UInt64 = 0
private var deviceListenerBlock: AudioObjectPropertyListenerBlock?  // 热插拔监听
private var restartTask: Task<Void, Never>?  // 设备变更防抖重启
```

#### 5.3.2 `start()`：权限 + 重入闸 + 配置

```
1. guard engine == nil（或 !isRunning）, !starting else return
2. starting = true; defer { starting = false }      // 同步置位，作重入闸
3. granted = await AVCaptureDevice.requestAccess(for: .audio)
   if !granted: log + return（麦克风权限被拒 → 捕获禁用）
4. try configureEngineAndStartTap()
5. registerDeviceChangeListener()                    // 热插拔（§5.3.5）
```

> **重入闸 `starting`（保留原修法）**：第 3 步的 `await requestAccess` 是 actor 让位点；在它返回前，若另一次 `start()` 入队，仅靠「engine == nil」判断会误以为「没在跑」放它进去，跑到 `installTap` 时撞 `nullptr == Tap()` 崩。必须在第一个 `await` **之前同步**置 `starting = true`。

#### 5.3.3 `configureEngineAndStartTap()`：读真实 inputFormat + 建 tap

关键：**读 `inputNode.outputFormat(forBus: 0)` 拿设备真实输入格式**（采样率/声道数由硬件决定，蓝牙常报 8k/16k/44.1k，内置麦常 48k/96k），不强制 48k；重采样推迟到下游或 converter 完成。

```
1. engine = AVAudioEngine()（懒构造，仅此刻）
2. （可选）绑定用户在设置里锁定的输入设备 UID：
   inputNode.auAudioUnit.setDeviceID(deviceID)
   —— 必须在读 outputFormat / installTap **之前**（之后 AU 已 initialize，改设备会被静默忽略）。
   空 UID = follow system default，跳过。设备发现/UID 查询见 §4。
3. inputFormat = inputNode.outputFormat(forBus: 0)
   guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else throw streamFailed
   —— 设备切换瞬间 outputFormat 会是 sampleRate=0 的无效格式，
      直接 installTap 会抛 NSException → SIGABRT 闪退。前置挡掉，优雅失败。
4. targetFormat = AVAudioFormat(commonFormat:.pcmFormatFloat32,
                                sampleRate:16_000, channels:1, interleaved:false)
5. converter = AVAudioConverter(from: inputFormat, to: targetFormat)
6. bufferSize：蓝牙输入（投递抖动 ±200ms）用 8192，否则 4096（魔法常量，照搬）
7. inputNode.removeTap(onBus:0); tapInstalled = false   // 防御：install 前先清残留 tap
8. installTap + engine.start()，整段用 ObjC try/catch 兜 NSException（见 §5.3.4）
9. 成功后 tapInstalled = true
```

> **判蓝牙选 bufferSize（保留原契约）**：读 tap **实际绑定**的设备（AUHAL `kAudioOutputUnitProperty_CurrentDevice`）的 `kAudioDevicePropertyTransportType`，命中 `kAudioDeviceTransportTypeBluetooth` / `…BluetoothLE` → bufferSize 8192 吸收抖动，否则 4096。注意是判「绑定的设备」而非「系统默认」（用户锁了非默认设备时后者会判错）。

#### 5.3.4 `installTap` / `engine.start()` 的 NSException 兜底（必须）

`installTap` 与 `engine.start()` 在格式不匹配 / 聚合设备异常时用 **NSException** 报错，Swift 的 `do/catch` **接不住** → 直接 `SIGABRT` 闪退（线上崩溃栈正是 `installTap → NSException → abort`）。必须用 ObjC try/catch helper（`ObjCExceptionCatcher.m`，签名见下）兜住，转成 Swift `Error` 让 `start()` 优雅失败。

```objc
// ObjCExceptionCatcher.h —— 跑 block，捕获 NSException 转 NSError 返回（nil = 正常）
NSError * _Nullable ObjCTryCatch(NS_NOESCAPE dispatch_block_t block);
```

```swift
var startError: Error?
let nsErr: NSError? = ObjCTryCatch {
    inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) {
        [weak self] buffer, _ in
        guard let self else { return }
        Task { await self.performConversion(buffer: buffer) }   // 转换在 actor 上做
    }
    do { try engine.start() } catch { startError = error }
}
if let nsErr {                         // 抛过异常 → 回滚 tap，转 Swift error
    inputNode.removeTap(onBus: 0); tapInstalled = false
    throw AudioError.streamFailed("tap/engine NSException: \(nsErr.localizedDescription)")
}
if let startError { inputNode.removeTap(onBus: 0); tapInstalled = false; throw startError }
tapInstalled = true
```

`ObjCTryCatch` 的 block 只碰局部变量（避开 actor 隔离），`tapInstalled` 在成功后于 block 外置位。

#### 5.3.5 tap 回调里的流式转换：`AVAudioConverter` 必踩坑（必须照搬）

tap 回调拿到设备原生格式的 `AVAudioPCMBuffer`，用持久化的 `converter` 转成 16kHz mono Float32。**`AVAudioConverter.convert(to:error:withInputFrom:)` 的输入块闭包要求「喂一次返回 `.haveData`，之后返回 `.noDataNow`，绝不返回 `.endOfStream`」**——`.endOfStream` 会**永久终结**转换器，导致第二个缓冲起所有 convert 全失败（返回 0 帧）。这是流式复用 converter 的头号坑。

Swift 6 严格并发不接受闭包内 `var` 捕获（算 data race），故借一个 `class` 引用作一次性消费 token：

```swift
final class ConverterInputState: @unchecked Sendable { var consumed = false }

private func performConversion(buffer: AVAudioPCMBuffer) {
    guard let converter, let targetFormat, let continuation else { return }
    let outCap = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 256
    guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }

    var error: NSError?
    let state = ConverterInputState()
    let status = converter.convert(to: output, error: &error) { _, statusPtr in
        if state.consumed {
            statusPtr.pointee = .noDataNow      // ⚠️ 必须 .noDataNow，绝不 .endOfStream
            return nil
        }
        state.consumed = true
        statusPtr.pointee = .haveData
        return buffer
    }
    guard status != .error, error == nil, output.frameLength > 0,
          let ch = output.floatChannelData else { return }
    let samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(output.frameLength)))
    emit(makeChunk(samples: samples, sampleRate: 16_000, device: .microphone))
}
```

> **重采样位置注记**：此处麦克风 tap 回调里的 `AVAudioConverter` 是**转录路径**所需的「重采样到 16k mono」（送转录引擎 §9）。录音保存路径对采样率的处理见 §5.7——两条路径目标不同，**不要**把 16k 当成录音落盘采样率。

> **设备热插拔（与 §4 衔接）**：AirPods 等切换会改 `AVAudioEngine` 的输入格式。`registerDeviceChangeListener()` 用 `AudioObjectAddPropertyListenerBlock` 监听 `kAudioHardwarePropertyDefaultInputDevice` 与 `kAudioHardwarePropertyDevices` 两个属性；回调里**防抖 1 秒**合并连续事件，再决定是否 `stop()`+`start()`（removeTap → 按新格式 installTap → 重启）。follow-system 模式要过滤 `AVAudioEngine` 自建聚合设备（`CADefaultDeviceAggregate`）反复建毁引发的设备列表抖动（比对真实默认 UID，没变就不重启）。重启前重确认录音主开关仍开着（`stop→start` 非原子，期间用户可能已停录）。详细热插拔策略属 §4，本章只接线。

#### 5.3.6 `stop()`：Apple 标准释放顺序

```
1. restartTask?.cancel(); 取消设备监听
2. guard let engine else { return }   // 从没构造过 engine → 直接退（避免 lazy 触发构造）
3. if engine.isRunning { engine.stop() }                 // 先停 engine
4. if tapInstalled { engine.inputNode.removeTap(onBus:0); tapInstalled = false }
   —— ⚠️ 只在装过 tap 时才 removeTap，否则 AudioToolbox 抛 -10877
      (kAudioUnitErr_InvalidElement) → caulk 投递回进程时撞 dispatch_assert → 整进程崩
5. continuation?.finish()（或保留稳定流，仅停内部转发）
6. engine = nil; converter = nil; targetFormat = nil   // 让 ARC 回收，释放硬件占用
```

### 5.4 系统音频公共入口（跨平台外观）：`SystemAudioService`

`SystemAudioService` 是一个**协议**，把「具体后端」（SCK / Core Audio tap）藏在统一接口后，供录音编排（§7）与后端选择（§5.8）调用。它替代原 `system.rs` 的「跨平台外观」与三个自由函数（`start_system_audio_capture` / `list_system_audio_devices` / `check_system_audio_permissions`）。

```swift
protocol SystemAudioService: Actor {
    nonisolated var chunks: AsyncStream<AudioChunk> { get }
    func start() async throws
    func stop() async
    var isRunning: Bool { get }
}

/// 命令章节（§7/§19）挂钩的三个静态入口（原三个自由函数）
enum SystemAudio {
    /// 「能否捕获系统音频」近似判断 = 屏幕录制权限是否就绪（SCK 路径）。
    /// 原 Rust 以「能否枚举输出设备」近似；Swift 版以 TCC 屏幕录制权限近似。
    static func checkPermissions() -> Bool {
        CGPreflightScreenCaptureAccess()
    }
    /// 列系统音频「设备」——SCK 无传统设备概念，返回可分享内容里的应用/显示器
    /// 名列表（或固定 ["System Audio"]）。Core Audio 后端下列输出设备名。
    static func listDevices() async throws -> [String]
    /// 工厂：按当前后端偏好（§5.8）建对应服务实例。
    static func makeService(backend: AudioBackend) -> any SystemAudioService
}
```

> 真正的系统音频捕获权限：SCK 路径走**屏幕录制 TCC**（`CGRequestScreenCaptureAccess()` 请求 / `CGPreflightScreenCaptureAccess()` 查，或首次 `SCStream.startCapture` 触发系统弹窗），依赖 Info.plist 的 `NSAudioCaptureUsageDescription`（见奠基 §2.5）。Core Audio process tap 路径在 macOS 26 上**无公开权限请求 API**（奠基铁律 #3），这也是它只作备选的原因之一。

### 5.5 默认后端：ScreenCaptureKit：`SCKSystemAudioService`

**系统音频默认走 ScreenCaptureKit**（奠基铁律 #3）。SCK 在「系统混音」层抓音频（路由到输出设备之前），**完全设备无关**：锚的是显示器而非输出设备，蓝牙怎么切都不影响；比 Core Audio process tap 稳。

```swift
actor SCKSystemAudioService: SystemAudioService {
    private var stream: SCStream?
    private let output = SCKAudioOutput()                 // NSObject, SCStreamOutput
    private let sampleQueue = DispatchQueue(
        label: "com.meetily.sysaudio.sck", qos: .userInitiated)  // SCK 音频回调串行 queue
    private var restartTask: Task<Void, Never>?
    private var isRunningFlag = false
    nonisolated let chunks: AsyncStream<AudioChunk>
}
```

#### 5.5.1 `buildStream()`：SCStream 配置（魔法常量照搬）

```swift
private func buildStream() async throws {
    // 取一个显示器——系统音频是系统级混音，锚哪个显示器结果一样
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let mainID = CGMainDisplayID()
    guard let display = content.displays.first(where: { $0.displayID == mainID })
            ?? content.displays.first else { throw AudioError.streamFailed("no SCK display") }

    let filter = SCContentFilter(display: display, excludingWindows: [])
    let cfg = SCStreamConfiguration()
    cfg.capturesAudio = true
    cfg.sampleRate = 48_000           // 系统音频采集采样率（照搬）
    cfg.channelCount = 2              // 立体声采集（照搬）
    cfg.excludesCurrentProcessAudio = true   // 不录我们自己的播放，避免回环
    cfg.width = 2; cfg.height = 2     // 视频不消费，给极小尺寸压开销
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
    cfg.showsCursor = false
    cfg.queueDepth = 5

    let s = SCStream(filter: filter, configuration: cfg, delegate: output)
    try s.addStreamOutput(output, type: .audio, sampleHandlerQueue: sampleQueue)
    try await s.startCapture()        // 首次触发屏幕录制 TCC 弹窗
    stream = s
}
```

> macOS 15+ 还可设 `cfg.captureMicrophone = true` 让同一条 SCStream 同时交付麦克风（两路分开交付、共享时钟，对齐最省心）。本基线保持麦克风走 §5.3 的 `AVAudioEngine`、系统音频走 SCK，两路独立；若改走单流双路属优化，不在基线。

#### 5.5.2 `SCKAudioOutput`：CMSampleBuffer → 16k mono

输出对象不是 actor（`SCStreamOutput` 要 `NSObject`，在 `sampleQueue` 串行回调）。它在 queue 上把 `CMSampleBuffer`（SCK 一般 48k stereo Float32）转成 16kHz mono Float32 `[Float]`，经 `continuation` 交给 actor。`continuation` / `onStopped` 在 `startCapture` **之前**由 actor 设好（之后只读），`converter` 只在 queue 上用 → queue-confined，故 `@unchecked Sendable` 成立。

```swift
final class SCKAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var continuation: AsyncStream<[Float]>.Continuation?
    var onStopped: (@Sendable (String) -> Void)?
    private let target = AVAudioFormat(commonFormat:.pcmFormatFloat32,
                                       sampleRate:16_000, channels:1, interleaved:false)!
    private var converter: AVAudioConverter?

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, sb.numSamples > 0 else { return }
        guard let samples = convert(sb), !samples.isEmpty else { return }
        continuation?.yield(samples)
    }
    func stream(_ s: SCStream, didStopWithError error: Error) { onStopped?(String(describing: error)) }
}
```

`convert(_:)`：`sb.withAudioBufferList { abl, _ in ... }` 拿 `audioStreamBasicDescription` → `AVAudioFormat(streamDescription:)` → `AVAudioPCMBuffer(pcmFormat:bufferListNoCopy:)`，再用 `AVAudioConverter` 转 16k mono。converter **按真实输入格式懒建 / 输入格式变化时重建**（`converter == nil || converter?.inputFormat != inBuf.format`）。转换闭包同 §5.3.5：**首次 `.haveData`，之后 `.noDataNow`，绝不 `.endOfStream`**（复用 converter 的同一坑，同一修法）。结果 `Array(UnsafeBufferPointer(...))` 拷贝出闭包仍有效。

#### 5.5.3 自动重建

`output.onStopped`（流被系统/设备移除停掉）→ actor 的 `handleStreamStopped`：若仍 `isRunning`，**延迟 1 秒**后 `rebuild()`（`stopCapture` 旧流 + `buildStream` 新流）。1 秒延迟是去抖动魔法常量。`stop()` 里 `output.onStopped = nil` + `output.continuation = nil` 先断回调，再 `try? await stream.stopCapture()`。

### 5.6 备选后端：Core Audio process tap：`CoreAudioTapService`

仅作**可切换的备选**（奠基铁律 #3：macOS 26 上 process tap 对部分会议类 App 有「运行几分钟后采样变全零」「对 Teams 等恒静音」的报告，且无公开权限请求 API，故默认不用）。它通过 CoreAudio C API 建「聚合设备 + 进程 tap」直采系统输出，延迟比 SCK 更低、控制更细。**Core Audio tap 是 MONO（单声道），不是 stereo**——下游声道数硬编码为 1。

> Swift 调 CoreAudio C API 全程要用 `withUnsafeMutablePointer`/`&` 传指针，且很多接口要桥接 `CFDictionary`/`CFString`。下面给签名形态与算法步骤；具体指针管理以 Xcode 实测为准。

```swift
actor CoreAudioTapService: SystemAudioService {
    private var tapID: AudioObjectID = 0          // AudioHardwareCreateProcessTap 产出
    private var aggregateID: AudioDeviceID = 0    // AudioHardwareCreateAggregateDevice 产出
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AudioStreamBasicDescription = .init()  // 读 kAudioTapPropertyFormat
    private var isRunningFlag = false
    nonisolated let chunks: AsyncStream<AudioChunk>
    // 全零检测自动回退 SCK 用：
    private var allZeroWindowCount = 0
    private var fallbackHandler: (() -> Void)?    // 触发切到 SCKSystemAudioService
}
```

#### 5.6.1 `start()` 算法步骤（含关键修复，照搬意图）

```
1. 取默认输出设备 deviceID（AudioObjectGetPropertyData(kAudioHardwarePropertyDefaultOutputDevice)），
   读其 UID（kAudioDevicePropertyDeviceUID）。失败即 throw。
2. 建 MONO global tap，不排除任何进程：
   let desc = CATapDescription(stereoMixdownOfProcesses: [])   // 或 monoGlobalTapButExcludeProcesses:[]
   desc.isPrivate = true; desc.isExclusive = false
   AudioHardwareCreateProcessTap(desc, &tapID)
   —— ⚠️ 创建 tap 触发 macOS 14.4+ 音频捕获权限弹窗（依赖 NSAudioCaptureUsageDescription）。
      若用户拒绝，tap 返回静音（全 0）而非报错 → 由 §5.6.4 全零检测兜底回退 SCK。
   读 tap 的真实格式：AudioObjectGetPropertyData(tapID, kAudioTapPropertyFormat) → tapFormat（ASBD）。
3. 构造聚合设备描述字典（CFDictionary，键值对——关键修复）：
   kAudioAggregateDeviceIsPrivateKey    = true
   kAudioAggregateDeviceIsStackedKey    = false
   kAudioAggregateDeviceTapAutoStartKey = true
   kAudioAggregateDeviceNameKey         = "meetily-audio-tap"
   kAudioAggregateDeviceMainSubDeviceKey= <output device UID>
   kAudioAggregateDeviceUIDKey          = <新 UUID 字符串>
   kAudioAggregateDeviceTapListKey      = [{ kAudioSubTapUIDKey: <tap UID> }]
   —— ⚠️ 必须**只放 tap_list，不放 sub_device_list**（输出设备本身）。
      早期同时放 sub_device_list（输出设备）和 tap_list（同一设备的 tap）会导致
      音频被重复捕获产生回声（YouTube 音频出现两遍）。tap 本身已含全部系统音频。
4. AudioHardwareCreateAggregateDevice(aggDict, &aggregateID)
5. 注册 IOProc：AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, ioQueue) { ... }
   （回调内逻辑见 §5.6.2）
6. AudioDeviceStart(aggregateID, ioProcID)，记日志读回 nominal sample rate。
```

#### 5.6.2 IO proc 回调（实时音频线程）

回调运行在实时音频线程，**禁止分配/加锁/await**；只读 `AudioBufferList`、转 `[Float]`、投进一个**无锁/有界**通道（用 `DispatchQueue` 串行投递或预分配环形缓冲；原 Rust 用 `ringbuf::HeapRb<f32>` 容量 `1024 * 128`，Swift 版用等容量预分配缓冲或直接 `continuation.yield`，避免实时线程阻塞）：

```
1. 读设备 nominal_sample_rate，与缓存比对，变化则更新（支持运行中切输出设备/采样率）。
2. 从 AudioBufferList 第 0 个 buffer 取 Float32 切片：
   优先 AVAudioPCMBuffer(... bufferListNoCopy:) 零拷贝；失败且格式为 PcmF32 时
   回退手动 unsafe 切片（裸指针按 byte_count / MemoryLayout<Float>.size 重建 [Float]）。
3. 把 &[Float] 投进通道；满则按背压策略丢弃（见 §5.6.3）。
```

#### 5.6.3 背压策略（魔法常量照搬）

下游读不动时不能无限堆积：

```
pushed = 投进通道的样本数
if pushed < data.count:                  // 缓冲满，发生丢弃
    consecutiveDrops += 1
    if consecutiveDrops > 10:            // 连续丢弃 > 10 → 终止流（魔法常量 10）
        shouldTerminate = true; return
else:
    consecutiveDrops = 0
```

消费端（async 侧）每凑满 **chunk = 1024** 个样本就成块（原 `frames_per_chunk = 1024`），`emit(makeChunk(samples:sampleRate:tapFormat.mSampleRate, device:.system))`；声道数按 mono 处理。任务结束时把残余 buffer 也处理掉。

#### 5.6.4 全零检测自动回退 SCK（奠基铁律 #3）

Core Audio tap 在 macOS 26 上对部分会议 App 会「运行几分钟后采样变全零」或「恒静音」。备选后端**必须**加全零检测：

```
每收到一块（或每 N 块组成一个监测窗口），算该窗口 RMS（vDSP_rmsqv，§6 速查）：
  if rms < 1e-7（近似全零阈值）:
      allZeroWindowCount += 1
  else:
      allZeroWindowCount = 0
  if allZeroWindowCount >= 全零窗口阈值（建议 N 使累计约 3-5 秒持续全零）:
      log("Core Audio tap delivering all-zero — falling back to ScreenCaptureKit")
      await self.stop()
      fallbackHandler?()   // 由 §5.8 后端选择层切到 SCKSystemAudioService 并持久化偏好为 .screenCaptureKit
```

> **待人工确认**：全零阈值 `1e-7` 与「累计 3-5 秒」窗口数是合理工程默认（原文未给具体数值，此处为新增的回退保护）；macOS 26 上具体多久会变全零需 Xcode 实测调参。

#### 5.6.5 `stop()`

```
AudioDeviceStop(aggregateID, ioProcID)
AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
AudioHardwareDestroyAggregateDevice(aggregateID)
AudioHardwareDestroyProcessTap(tapID)
全部句柄归零；continuation 收尾。
```

### 5.7 重采样发生在何处（关键）

照搬原文最重要的设计洞见：**录音路径与转录路径分离，重采样只发生在转录路径**。

- **录音保存路径（§7 落盘）**：**保留设备原生采样率/格式**。麦克风按 `inputFormat`、系统音频按 SCK 的 48k stereo（或 tap 的原生 mono），原样进入 §6 的混音与落盘（落盘容器：Float32 用 CAF，见奠基铁律 #7）。**不**在录音路径强制重采样到 16k——那会丢失音质且不可逆。
- **转录路径（§9 送引擎）**：**单独重采样到 16kHz mono Float32**——这正是 §5.3.5（麦克风 tap 回调）与 §5.5.2（SCK 输出）里那一步 `AVAudioConverter` 做的事。转录引擎（WhisperKit / Parakeet / Qwen3-ASR）要求 16k mono 输入。

实现要点：

- **一律用 `AVAudioConverter`** 做重采样（替代原 `rubato::SincFixedIn`）。`AVAudioConverter(from: inputFormat, to: 16kMonoF32)` **一步完成重采样 + 位深转换 + 多声道下混**，无需手写 sinc 分档（原文那套 `sinc_len ∈ {256,384,512}` / `Linear`/`Cubic` 分档、`RESAMPLER_CHUNK_SIZE = 512` 累积缓冲、「每块新建会放大能量到 173.5% RMS」的坑，全部由 `AVAudioConverter` 内部消化——**前提是整个会话复用同一个 converter 实例**，对应原文「持久化 resampler」的契约：converter 作为服务字段持有，不每块新建）。
- **converter 流式坑**：复用 converter 时输入块闭包必须 `.haveData → .noDataNow`（§5.3.5），等价于原文「持久化复用而非每块新建」的能量正确性保证。
- **下混到 mono**：`AVAudioConverter` 设目标 `channels: 1` 即自动下混，无需手写 `audio_to_mono(data, channels)`。
- **converter 创建失败兜底**：`AVAudioConverter(from:to:)` 返回 `nil` 时，记录错误并跳过该块（不崩），下次缓冲重试（对应原文「持久化 resampler 创建失败回退一次性重采样」）。
- **绝不在实时回调/render 线程里建 converter 或做重采样的重活**：放在 tap 回调（已是非实时投递）或专用串行队列（SCK 的 `sampleQueue`）。

> **麦克风专属增强链属 §6**：原文里的「高通 80Hz → RNNoise 降噪 → EBU R128 -23 LUFS」麦克风增强、单声道折叠、48k 目标采样率混音，全部属于音频管线（§6），不在捕获层。本章捕获只产出原生格式（录音路径）与 16k mono（转录路径）两种 `AudioChunk`。

### 5.8 捕获后端选择与持久化：`AudioBackend`

定义「用哪种系统音频捕获后端」的全局开关 + 偏好持久化（替代原 `backend_config.rs` 的 `AudioCaptureBackend` 枚举 + `BACKEND_CONFIG` 全局单例）。

```swift
enum AudioBackend: String, Codable, Sendable, CaseIterable {
    case screenCaptureKit   // 默认：ScreenCaptureKit（系统混音层，最稳）
    case coreAudioTap       // 备选：Core Audio process tap（低延迟直采）

    var name: String {           // "ScreenCaptureKit" / "Core Audio"
        self == .screenCaptureKit ? "ScreenCaptureKit" : "Core Audio"
    }
    var description: String { /* 面向用户的中文一句话说明 */ }

    static func from(string s: String) -> AudioBackend? {
        switch s.lowercased() {
        case "screencapturekit": return .screenCaptureKit
        case "coreaudio", "core_audio", "coreaudiotap": return .coreAudioTap
        default: return nil
        }
    }
    static var available: [AudioBackend] { [.screenCaptureKit, .coreAudioTap] }
}
```

**平台行为（魔法默认值——注意与原文的差异，照新约定）**：

- **可用后端**：`[.screenCaptureKit, .coreAudioTap]`（仅 Apple Silicon macOS 26，无跨平台分支）。
- **默认后端**：**`.screenCaptureKit`**。⚠️ 这是与原 Rust 版的**有意差异**——原文 macOS 默认 `CoreAudio`（低延迟），但奠基铁律 #3 因 macOS 26 上 process tap 的全零/静音问题，把默认改为 SCK。复刻者**必须**用 `.screenCaptureKit` 作默认。
- `from(string:)` 接受 `"screencapturekit"` / `"coreaudio"` / `"core_audio"`（大小写不敏感，先 `lowercased()`）。

**偏好存储与访问器**（原 `get_current_backend` / `set_current_backend` / `get_available_backends`，对应奠基 §1.6 录音偏好命令组的 `get/set_audio_backend`、`get_available_audio_backends`、`get_audio_backend_info`）：

```swift
@MainActor
final class AudioBackendStore {
    static let shared = AudioBackendStore()
    @AppStorage("audioCaptureBackend") private var rawValue = AudioBackend.screenCaptureKit.rawValue

    var current: AudioBackend {
        get { AudioBackend(rawValue: rawValue) ?? .screenCaptureKit }
        set { rawValue = newValue.rawValue }      // 写日志「Switching backend ...」
    }
    func available() -> [AudioBackend] { AudioBackend.available }
    func info(_ b: AudioBackend) -> (name: String, description: String) { (b.name, b.description) }
    func reset() { current = .screenCaptureKit }
}
```

`current` 是 `SystemAudio.makeService(backend:)`（§5.4）分派系统音频后端的依据。§5.6.4 的全零回退会调 `set` 把偏好改回 `.screenCaptureKit` 并持久化，避免下次又选到坏后端。

> 命名澄清：枚举值叫 `screenCaptureKit`，在 Swift 版就是真用 `SCStream` 抓系统混音（不像原 Rust 版那样借 cpal+BlackHole 虚拟声卡）；`coreAudioTap` 才是直采 process tap。二者都最终产出统一的 `AudioChunk` 投进 §6 管线。

### 5.9 系统音频「监控」探测器与事件：`SystemAudioMonitor`

与捕获后端配套的**探测器**——不捕获音频内容，只「监控其他应用是否在播放系统音频」，用于 UI 提示「检测到系统音频，建议开启系统音频捕获」（替代原 `system_audio_commands.rs` 的监控命令 + 事件）。它对应奠基 §1.6 的 `start/stop/get_system_audio_monitoring_status` → `SystemAudioMonitor`。

```swift
/// 监控事件（原 SystemAudioEvent）
enum SystemAudioEvent: Sendable {
    case started(apps: [String])   // 检测到开始播放，携带应用名列表
    case stopped                   // 检测到停止播放
}

@MainActor
final class SystemAudioMonitor {
    private(set) var isMonitoring = false
    private var task: Task<Void, Never>?
    private var continuation: AsyncStream<SystemAudioEvent>.Continuation?

    /// 事件流（替代原 Tauri emit "system-audio-started" / "system-audio-stopped"）。
    /// 事件名语义保留：started 携带 [String] 应用名，stopped 无 payload。
    func events() -> AsyncStream<SystemAudioEvent>

    func start() throws            // 已在跑则 throw "already active"
    func stop()                    // 不在跑则 throw "not active"；take 探测器并停
    var status: Bool { isMonitoring }
}
```

**行为要点（保留原契约）**：

- `start()`：若已在监控则报「already active」；否则起一个轮询 `Task`，周期性探测「是否有进程在向输出设备播放音频」（macOS 上可读 `AudioObjectGetPropertyData` 的设备 `kAudioDevicePropertyDeviceIsRunningSomewhere`，或用 `SCShareableContent` 列出当前有音频的应用近似），状态从「无→有」时 `continuation.yield(.started(apps:))`，从「有→无」时 `.yield(.stopped)`。
- `stop()`：取消轮询 task、`continuation.finish()`；不在跑则报「not active」。
- `status`：返回 `isMonitoring`。

> **事件名/payload 形态保持兼容**：`.started` 的 payload 必须是 `[String]`（应用名列表），`.stopped` 无 payload——与原 `SystemAudioStartedPayload { apps: Vec<String> }` / `SystemAudioStoppedPayload`（unit）一致，便于 UI 层（§19）按相同形态消费。
>
> **待人工确认**：「探测某进程是否在播放系统音频」在 macOS 26 上无单一公开 API；上述 `kAudioDevicePropertyDeviceIsRunningSomewhere` / `SCShareableContent` 近似法需 Xcode 实测哪个更可靠，且「应用名列表」可能只能给出粗粒度（有/无），精确到具体应用名或受限。

### 5.10 与其他章节的交互点

- **§4 音频设备发现**：设备 UID 枚举、`kAudioDevicePropertyTransportType` 蓝牙识别、`auAudioUnit.setDeviceID(_:)` 绑定锁定设备、`AudioObjectAddPropertyListenerBlock` 热插拔监听由 §4 提供；本章 §5.3 的 tap 建立直接消费它们。
- **§6 音频管线**：单声道折叠、目标 48k 重采样（录音路径混音）、麦克风增强链（80Hz 高通 → 降噪 → -23 LUFS）、50ms 窗口对齐、`AudioChunk` → `ProcessedAudioChunk`、电平监控（`vDSP_rmsqv`）全在 §6；本章只产出捕获侧 `AudioChunk`（录音路径原生格式、转录路径 16k mono）。
- **§7 录音编排**：录音状态机持有麦克风服务 + 系统音频服务两实例，`for await chunk in service.chunks` 消费；录制/暂停标志门控 §5.2 的 `emit`（暂停态静默丢弃）；错误累计自动停止（可恢复 10 / 总 15 / 不可恢复立即）属 §7。
- **§9 转录引擎**：16k mono `AudioChunk` 经 §6 VAD 过滤后送转录；`timestamp` 语义贯通到 `transcripts.audio_start_time`（§3.1）做回放同步。
- **奠基 §2.5 权限/分发**：SCK 系统音频依赖 Info.plist 的 `NSAudioCaptureUsageDescription` + 屏幕录制 TCC；麦克风依赖 `NSMicrophoneUsageDescription` + `com.apple.security.device.audio-input` entitlement；非沙盒（Developer ID）才能灵活切系统音频后端。
