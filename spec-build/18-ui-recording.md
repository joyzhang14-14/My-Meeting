## 18. SwiftUI：录音控制与转录展示

本章覆盖原 `frontend/src/components/` 中所有与「录音控制」「设备/语言/后端选择」「实时转录展示」相关的视图，以及页面级装配视图 `TranscriptPanel`。Swift 版把每个 React 客户端组件改写为一个 SwiftUI `View`，**保留全部布局、交互、状态机与魔法常量**，仅把技术栈换成原生等价物：

- React `useState`/`useEffect` 局部状态 → `@State`/`@Observable` 视图模型属性。
- React Context 共享态 → `@Observable` 模型，用 `@Environment(XxxModel.self)` 读、`@Bindable` 双向绑（映射见 §2.2）。本章用到三个：`RecordingStateModel`（原 `RecordingStateContext`：`isRecording`/`isPaused`/`activeDuration`）、`TranscriptModel`（原 `TranscriptContext`：当前会议 transcript 段集合）、`ConfigModel`（原 `ConfigContext`：`transcriptModelConfig`/`setSelectedLanguage`）。
- Tauri `invoke('<command>')` → 某服务/状态模型上的 `async` 方法（映射见 §1.6）。
- Tauri `listen('<event>')` → `AsyncStream`/`AsyncSequence`（`for await x in stream`）或 `@Observable` 属性变更。本章涉及的事件流：转录追加（`TranscriptModel` 提供）、转录错误、语音检测、电平更新。
- `framer-motion` 动画 → SwiftUI `withAnimation`/`.transition`/`.animation`；`@tanstack/react-virtual` 虚拟化 → `List`/`LazyVStack` + `ScrollViewReader`；`sonner` toast → 统一 `ToastModel`（见 §17）；`lucide-react` 图标 → SF Symbols；`@tauri-apps/plugin-store` 偏好 → `@AppStorage`/`UserDefaults`/GRDB。

录音「开始/停止」按钮只是 UI 触发器，真正的业务编排逻辑在 `RecordingManager`（actor）与对应的编排方法（原 hooks `useRecordingStart`/`useRecordingStop`，详见 §22）。本章只描述 UI 行为与它如何调用回调/服务方法。统一 transcript 段类型复用 §3.2 的 `Transcript`（GRDB Record）与下文 §18.9 的展示用 `TranscriptSegmentData`，置信度对齐 WhisperKit 的 `avgLogprob` / FluidAudio 的 `confidence`（见 §9/§10）。

> 跨平台分支已删除：原组件中所有 `useIsLinux()` / `navigator.userAgent` 平台判定不存在（本应用目标平台唯一为 macOS 26，见 §1）；mkv/webm/wma 的 FFmpeg 解码路径删除，导入解码统一走 AVFoundation（见 §8）。

### 18.0 视图清单与装配概览

```
MyMeeting/Views/Recording/
├── RecordingControlsView.swift        # 录音主控按钮组（开始/暂停/恢复/停止 + 波形条）
├── RecordingSettingsView.swift        # 录音偏好设置面板（自动保存、文件夹、默认设备）
├── RecordingStatusBar.swift           # 录音中状态条（红点 + 时长 MM:SS）
├── DeviceSelectionView.swift          # 麦克风/系统音频设备下拉 + 电平监测
├── AudioBackendSelectorView.swift     # 系统音频捕获后端单选（screencapturekit / coreaudio）
├── AudioLevelMeterView.swift          # 音频电平条（标准版 + 紧凑版 CompactAudioLevelMeter）
├── LanguageSelectionView.swift        # 转录语言选择（99 种语言 + auto/auto-translate，共 101 条）
├── Constants/Languages.swift          # 语言常量（长表 101 条 + 短表 37 条）
├── Constants/AudioFormats.swift       # 音频格式常量
├── TranscriptListView.swift           # 转录展示（非虚拟化，含打字机流式效果，对应原 TranscriptView）
├── VirtualizedTranscriptView.swift    # 转录展示（List/LazyVStack 虚拟化，生产使用）
├── TranscriptSettingsView.swift       # 转录模型/提供商选择面板
├── ChunkProgressView.swift            # 分块处理进度面板（含 Mini 版 ChunkProgressMini，未挂载）
├── ConfidenceIndicator.swift          # 转录置信度小圆点
├── PermissionWarningView.swift        # 麦克风/屏幕录制权限缺失警告
├── BluetoothPlaybackWarningView.swift # 蓝牙回放失真警告（未挂载）
├── ComplianceNotificationView.swift   # 录音合规提示气泡
├── EditableTitle.swift                # 可编辑标题（点击转 TextEditor）
├── MessageToast.swift                 # 3 秒自动消失的简易内联消息
└── TranscriptPanel.swift              # 装配 VirtualizedTranscriptView + PermissionWarningView
```

**装配关系（谁用谁）**：
- `RecordingControlsView` 被主录音界面（`ContentView`/根导航，见 §17）使用。
- `DeviceSelectionView` 内部组合 `AudioLevelMeterView` / `CompactAudioLevelMeter` 与 `AudioBackendSelectorView`；`RecordingSettingsView` 内部嵌入 `DeviceSelectionView`。
- `TranscriptPanel` 内部组合 `VirtualizedTranscriptView` 与 `PermissionWarningView`，并消费三个 `@Observable` 模型。
- `TranscriptListView`、`VirtualizedTranscriptView` 都引用 `ConfidenceIndicator` 与 `RecordingStatusBar`（录音中粘顶显示）。
- `TranscriptSettingsView` 被设置界面（§17/§19）引用；它内部组合 `WhisperModelManagerView` 与 `ParakeetModelManagerView`（见 §19）。
- `LanguageSelectionView`、`RecordingSettingsView` 被设置界面引用。
- `ComplianceNotificationView`、`MessageToast` 被侧边栏（§20）引用。
- `EditableTitle` 被摘要侧（AISummary / SummaryPanel，见 §20）复用（非录音核心，本章描述其 API）。
- `ChunkProgressView` 与 `BluetoothPlaybackWarningView` 已实现但当前未挂载（复刻时照实现，不必接线）。

---

### 18.1 RecordingControlsView —— 录音主控按钮组

**职责**：渲染录音控制条（白色圆角药丸容器 + 阴影）。根据录音状态显示「开始」单按钮，或「暂停/恢复 + 停止」双按钮，并在右侧渲染一组动态波形条。监听转录错误与语音检测事件，处理设备错误提示。它本身不直接调用 `RecordingManager.start(...)`——开始动作委托给父级传入的 `onRecordingStart` 闭包（内部做模型校验等）；但停止/暂停/恢复直接调用 `RecordingManager` 方法。

**输入（原 Props → SwiftUI 属性，签名形态）**：

```swift
struct RecordingControlsView: View {
    let isRecording: Bool
    let barHeights: [CGFloat]                 // 波形条高度数组（点单位），由父级按电平计算
    let onRecordingStop: (_ callService: Bool) -> Void
    let onRecordingStart: () async -> Void    // 父级回调：做模型校验 + 真正启动（async 抛错由内部 catch）
    let onTranscriptReceived: (SummaryResponse) -> Void
    var onTranscriptionError: ((String) -> Void)? = nil
    var onStopInitiated: (() -> Void)? = nil  // 点击停止时立即调用（让父级先更新 UI）
    let isRecordingDisabled: Bool
    let isParentProcessing: Bool
    var selectedDevices: SelectedDevices? = nil   // { micDevice, systemDevice }
    var meetingName: String? = nil
}
```

**内部状态（`@State`）**：`showPlayback`、`recordingPath: String?`、`transcript`、`isProcessing`、`isStarting`、`isStopping`、`isPausing`、`isResuming`、`transcriptionErrors`（Int 计数）、`isValidatingModel`、`speechDetected`、`deviceError: DeviceError?`（`struct DeviceError { var title: String; var message: String }`）。暂停态 `isPaused` 不在本视图存，而是读自 `@Environment(RecordingStateModel.self)`，以便与菜单栏/系统操作同步。`currentTime`/`duration`/`isPlaying`/`progress` 是写死为 0 的回放占位（回放 UI 当前禁用）。

**魔法常量**：`MIN_RECORDING_DURATION = 2000`（2 秒最短录音时长，定义但当前逻辑未强制使用）。

**与服务层的交互**（原 Tauri 命令 → `RecordingManager` 方法，见 §1.6 / §7）：
- 出现（`.task`/`.onAppear`）时调 `await recordingManager.isRecording`（原 `is_recording`）探测服务是否就绪，失败则用 `ToastModel`/alert 提示（不再用 `alert()` 浏览器弹窗）。
- 停止动作 `stopRecordingAction`：用录音数据目录拼出 `${dataDir}/recording-${timestamp}.wav`，`timestamp` 由 `ISO8601DateFormatter` 输出后把 `:`/`.` 替换为 `-`（等价原 `new Date().toISOString().replace(/[:.]/g, '-')`）；调 `await recordingManager.stop(savePath:)`（原 `stop_recording`，参数 `save_path`）。成功后 `Analytics.trackTranscriptionSuccess()` 并 `onRecordingStop(true)`；失败时若错误信息含 `"No recording in progress"` 则静默返回，否则 `onRecordingStop(false)`。
  > 落盘格式遵循 §7 铁律：Float32 PCM 落盘用 CAF/AIFC 容器；要 WAV 则写 Int16（路径仍叫 `.wav`，保留原命名习惯）。
- 暂停：`await recordingManager.pause()`（原 `pause_recording`）；恢复：`await recordingManager.resume()`（原 `resume_recording`）。这两者不本地翻转 `isPaused`——暂停态由 `RecordingStateModel` 通过事件统一管理（`RecordingManager` 状态变化驱动 `@Observable` 属性，对应原事件机制）。
- 监听事件（原 `listen`，Swift 用 `.task { for await x in stream { ... } }` 统一订阅，视图消失时 `Task` 自动取消即反注册）：
  - 转录错误流 `transcriptErrors: AsyncStream<String>`（原 `'transcript-error'`，payload 字符串）。计数 +1，`isProcessing = false`，`onRecordingStop(false)`，并调 `onTranscriptionError`。
  - 转录错误流 `transcriptionErrors: AsyncStream<TranscriptionErrorPayload>`（原 `'transcription-error'`，payload 可能是 `{ error, userMessage, actionable }` 结构或字符串）。取 `userMessage ?? error` 作为信息，`actionable` 标记可操作错误。同样计数 +1、停止处理、`onRecordingStop(false)`。注意：此监听器**不**调用 `onTranscriptionError`（避免与全局 toast 重复弹窗，相关回调代码保留注释）。
  - 语音检测流 `speechDetected: AsyncStream<Void>`（原 `'speech-detected'`）：仅置 `speechDetected = true`，用于 UX 反馈。

  ```swift
  // TranscriptionErrorPayload（对应原 transcription-error 事件结构）
  struct TranscriptionErrorPayload: Sendable {
      var error: String
      var userMessage: String?
      var actionable: Bool
  }
  ```

**启动流程（UI 视角）**：`handleStartRecording()` 在 `isStarting || isValidatingModel` 时早退；清空 `showPlayback`/`transcript`/`speechDetected`，`await onRecordingStart()`。若抛错，按错误文本关键字归类设置 `deviceError`（用 `localizedDescription`.lowercased() 做 `contains` 判定）：含 `microphone`/`mic`/`input` → 「Microphone Not Available」；含 `system audio`/`speaker`/`output` → 「System Audio Not Available」；含 `permission` → 「Permission Required」；否则通用「Recording Failed」。每条 `message` 用 `\n` 分行，渲染时按行拆分（`message.split(separator: "\n")` 逐行 `Text`）。

**停止流程（UI 视角）**：`handleStopRecording()` 在 `!isRecording || isStarting || isStopping` 时早退；先调 `onStopInitiated?()`（父级立即更新 UI），`isStopping = true`，再 `await stopRecordingAction()`。

**UI 渲染要点（SwiftUI 等价）**：
- 整体用 `.help(...)`（替代 `Tooltip`）为各按钮提供悬浮提示。
- `isProcessing && !isParentProcessing` 时显示「Processing recording...」旋转 `ProgressView()`（替代 spinner）。
- 未录音：单个红色圆形麦克风按钮（SF Symbol `mic.fill`），`isValidatingModel` 时叠加白色 `ProgressView()`，`.disabled(isStarting || isProcessing || isRecordingDisabled || isValidatingModel)`。
- 录音中：左边暂停/恢复按钮（`isPaused` 显示 `play.fill` 否则 `pause.fill`，按钮上方浮出「Pausing...」/「Resuming...」小字），右边红色停止方块（`stop.fill` 或圆角 `Rectangle`，停止中浮出「Stopping...」）。
- 波形条：`ForEach(barHeights.indices, id: \.self)`，每条宽 `4`（原 `w-1`）圆角竖条（`RoundedRectangle`），颜色 `isPaused ? .orange : .red`；高度在 `isRecording && !isPaused` 时用 `barHeights[i]`，否则固定 `4`；暂停时 `.opacity(0.6)`。用 `.animation(.easeInOut, value:)` 平滑过渡。
- 设备错误用红底警告卡片（`.background(Color.red.opacity(...))`，替代 `Alert variant="destructive"`），带右上角关闭按钮（SF Symbol `xmark`）。
- 每个按钮点击都先调 `Analytics.trackButtonClick(action, "recording_controls")`（action 取 `start_recording`/`pause_recording`/`resume_recording`/`stop_recording`）。

---

### 18.2 RecordingSettingsView —— 录音偏好设置面板

**职责**：设置界面中的「Recording Settings」区块。管理自动保存开关、保存文件夹、录音开始通知开关，以及默认麦克风/系统音频设备（内嵌 `DeviceSelectionView`）。

**对外类型与输入（签名形态）**：

```swift
struct RecordingPreferences: Codable, Sendable {
    var saveFolder: String                    // 列 save_folder
    var autoSave: Bool                         // auto_save，默认 true
    var fileFormat: String                     // file_format，默认 "mp4"
    var preferredMicDevice: String?            // preferred_mic_device
    var preferredSystemDevice: String?         // preferred_system_device
}

struct RecordingSettingsView: View {
    var onSave: ((RecordingPreferences) -> Void)? = nil
}
```

**内部状态（`@State`）**：`preferences`（初值 `RecordingPreferences(saveFolder: "", autoSave: true, fileFormat: "mp4", preferredMicDevice: nil, preferredSystemDevice: nil)`）、`loading`、`saving`、`showRecordingNotification`（默认 true）。

**服务交互**（原 Tauri 命令 → `RecordingPreferences` 服务，见 §1.6 / §7）：
- 出现时 `await recordingPrefsService.get()`（原 `get_recording_preferences`）；失败则 `await recordingPrefsService.defaultRecordingsFolderPath()`（原 `get_default_recordings_folder_path`）兜底写入 `saveFolder`。
- 通知偏好用 `@AppStorage("show_recording_notification")`（替代 Tauri Store 插件 `preferences.json`），缺省 `?? true`。
- 保存偏好：`await recordingPrefsService.set(prefs)`（原 `set_recording_preferences`），成功用 `ToastModel.success(...)`（替代 `sonner`），失败 `ToastModel.error(...)`。
- 打开文件夹：`NSWorkspace.shared.open(folderURL)`（原 `open_recordings_folder`）。
- 切换通知：写 `@AppStorage` 即持久化，并 toast。

**埋点**：`auto_save_recording_toggled`、`default_devices_changed`、`recording_notification_preference_changed`（均经 `Analytics.track`）。

**UI 要点**：`loading` 时显示骨架屏（用 `.redacted(reason: .placeholder)` 或灰块脉冲动画，替代 `animate-pulse`）。自动保存为 `Toggle`（替代 `Switch`）；开时显示保存位置卡片（含「Open Folder」按钮）与文件格式提示（文件名模板 `recording_YYYYMMDD_HHMMSS.{fileFormat}`）；关时显示黄色提示。底部「Default Audio Devices」区块嵌 `DeviceSelectionView`，其 `onDeviceChange` 把 `micDevice`/`systemDevice` 写回 `preferredMicDevice`/`preferredSystemDevice` 并保存。

---

### 18.3 RecordingStatusBar —— 录音状态条

**职责**：录音进行中显示的小条：一个状态圆点（录音红色脉冲 / 暂停橙色）+ 文本「Recording • MM:SS」或「Paused • MM:SS」。

**输入**：`var isPaused: Bool = false`。

**数据来源**：从 `@Environment(RecordingStateModel.self)` 取 `activeDuration`（秒，`RecordingManager` 每 500ms 同步）与 `isRecording`。用 `@State var displaySeconds` 存 `Int(activeDuration.rounded(.down))`（`onChange(of: activeDuration)` 更新），避免小数抖动。`formatDuration(_ seconds: Int) -> String` 把秒转 `MM:SS`（两位补零）。整条用 `.transition(.move(edge: .top).combined(with: .opacity))` + `withAnimation(.easeInOut(duration: 0.2))` 做淡入上滑（替代 `framer-motion`）。被 `TranscriptListView`/`VirtualizedTranscriptView` 以粘顶方式置顶（SwiftUI 用 `.safeAreaInset(edge: .top)` 或叠加 + `pinnedViews`）。

---

### 18.4 DeviceSelectionView —— 设备选择 + 电平监测

**职责**：列出麦克风（Input）与系统音频（Output）设备下拉，提供刷新按钮、（被注释掉的）测试麦克风按钮、电平条，以及内嵌 `AudioBackendSelectorView`。

**对外类型（签名形态）**：

```swift
struct AudioDevice: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var deviceType: DeviceType                // 列 device_type: "Input" | "Output"
    var id: String { "\(name) (\(deviceType.rawValue.lowercased()))" }
}
enum DeviceType: String, Codable, Sendable { case input = "Input", output = "Output" }

struct SelectedDevices: Sendable, Equatable {
    var micDevice: String?
    var systemDevice: String?
}
struct AudioLevelData: Sendable {
    var deviceName: String                    // device_name
    var deviceType: String                    // device_type
    var rmsLevel: Double                       // rms_level
    var peakLevel: Double                      // peak_level
    var isActive: Bool                         // is_active
}
struct AudioLevelUpdate: Sendable {
    var timestamp: TimeInterval
    var levels: [AudioLevelData]
}

struct DeviceSelectionView: View {
    let selectedDevices: SelectedDevices
    let onDeviceChange: (SelectedDevices) -> Void
    var disabled: Bool = false
}
```

**内部状态（`@State`）**：`devices: [AudioDevice]`、`loading`、`error: String?`、`refreshing`、`audioLevels: [String: AudioLevelData]`（按设备名索引）、`isMonitoring`、`showLevels`。`inputDevices`/`outputDevices` 由 `devices` 按 `deviceType` 过滤计算属性而来。

**服务交互**（原 Tauri 命令 → `AudioDeviceService` + `LevelMonitor`，见 §1.6 / §4 / §6）：
- `fetchDevices()`：`await audioDeviceService.availableDevices()`（原 `get_audio_devices`），出现时调用一次；失败设 `error`。
- 订阅电平流 `levelMonitor.levelUpdates: AsyncStream<AudioLevelUpdate>`（原 `'audio-levels'` 事件），把每个 level 按 `deviceName` 存进 `audioLevels`。
- `levelMonitor.start(deviceNames:)`（原 `start_audio_level_monitoring`，参数只传输入设备名）/ `levelMonitor.stop()`（原 `stop_audio_level_monitoring`）。`toggleAudioLevelMonitoring()` 在两者间切换（注：触发它的「Test Mic」按钮在原 JSX 中被注释，监测默认不开，照此保留）。

**设备元数据辅助**：`getDeviceMetadata(_ deviceName: String) -> (isBluetooth: Bool, category: String)`。蓝牙判定：名称 `lowercased()` 包含 `airpods` / `bluetooth` / `wireless` / `wh-`（Sony WH 系列）/ `bt `（注意尾随空格）。`category` 取值：`default`（名为 `"default"`）/ `airpods` / `bluetooth` / 否则 `wired`。
> Swift 版另可用 Core Audio `kAudioDevicePropertyTransportType == kAudioDeviceTransportTypeBluetooth` 做更可靠的蓝牙判定（见 §4），但展示层仍保留上述按名称的启发式作为兜底，文案与埋点字段不变。

**选择回调**：`handleMicDeviceChange(_:)` / `handleSystemDeviceChange(_:)` 把选中值写回 `selectedDevices`（特殊值 `"default"` 映射为 `nil`），并 `Analytics.track("microphone_selected" / "system_audio_selected", [...])`（含 `device_category`、`is_bluetooth` 等）。

**关键细节**：下拉项的底层 `value` 不是裸设备名，而是 `"\(device.name) (\(device.deviceType.rawValue.lowercased()))"`（带类型后缀，即上面 `AudioDevice.id`），显示文本仅为 `device.name`。每个下拉都含一个 `value == "default"` 的「Default ...」项。SwiftUI 用 `Picker` + `.tag(id)`，或自绘下拉菜单（`Menu`）。

**UI 组合**：`loading` 时骨架屏；麦克风区下方在 `showLevels && !inputDevices.isEmpty` 时为每个输入设备渲染 `CompactAudioLevelMeter` + `AudioLevelMeterView`（size `.small`），数据取自 `audioLevels[device.name]`。系统音频区下方在 `!disabled` 时渲染 `AudioBackendSelectorView`。底部有彩色提示文字。

---

### 18.5 AudioBackendSelectorView —— 系统音频后端选择

**职责**：在多个系统音频捕获后端之间单选。仅当后端数量 > 1 时才渲染（否则视图体返回 `EmptyView()`）。

**对外类型与输入（签名形态）**：

```swift
struct BackendInfo: Codable, Identifiable, Sendable {
    var id: String                            // "screencapturekit" | "coreaudio"
    var name: String
    var description: String
}

struct AudioBackendSelectorView: View {
    var currentBackend: String? = nil
    var onBackendChange: ((String) -> Void)? = nil
    var disabled: Bool = false
}
```

**内部状态（`@State`）**：`backends: [BackendInfo]`、`currentBackend`（默认 `"coreaudio"`）、`loading`、`error: String?`、`showTooltip`。

**服务交互**（原 Tauri 命令 → `RecordingPreferences`/`SystemAudioService`，见 §1.6 / §5）：出现时 `await backendService.audioBackendInfo()`（原 `get_audio_backend_info`）；若未通过参数传入 `currentBackend` 则再 `await backendService.currentAudioBackend()`（原 `get_current_audio_backend`）。切换时 `await backendService.setAudioBackend(backendId)`（原 `set_audio_backend`），成功更新本地态并调 `onBackendChange`。

**关键业务规则（语义保留，但默认值反转）**：原项目把 `"screencapturekit"` 选项强制禁用、默认 `coreaudio`。**Swift 版按奠基铁律 #3：系统音频默认走 ScreenCaptureKit，Core Audio process tap 仅作可切换的备选后端**（见 §5）。因此本视图改为：两个后端选项均可选，默认选中并推荐 `"screencapturekit"`；`"coreaudio"`（process tap）保留为可选项但标注其在 macOS 26 上对部分会议 App 有「采样变全零/恒静音」风险（备选后端须配「全零检测自动回退 SCK」，见 §5）。每个选项渲染为单选行（`Toggle`/自绘 radio，`name`/`description`），当前选中项带蓝色「Active」标签，禁用项带灰「Disabled」标签。`Info`（SF Symbol `info.circle`）`.help(...)` 出说明，列出各后端 `name: description`。底部固定说明：后端仅影响系统音频捕获、麦克风始终用默认方式、更改对新会话生效。
> 这是本章相对原文的**唯一行为反转**，原因是奠基铁律 #3 的硬约束；UI 结构（单选列表 + Active/Disabled 标签 + 底部说明）与交互完全保留。

---

### 18.6 AudioLevelMeterView —— 电平条（标准 + 紧凑）

**职责**：把 0–1 的 RMS/峰值音频电平可视化为彩色进度条。本文件导出两个视图：`AudioLevelMeterView`（标准）与 `CompactAudioLevelMeter`（紧凑）。Swift 用 `Canvas`/`Shape`（`Rectangle`/`RoundedRectangle` 叠加）绘制；电平数据可经 `AsyncStream` 绑定（见 §18.4 的 `levelUpdates`）。

**输入（签名形态）**：

```swift
enum LevelMeterSize { case small, medium, large }   // 默认 .medium

struct AudioLevelMeterView: View {
    let rmsLevel: Double                       // 0.0–1.0
    let peakLevel: Double                      // 0.0–1.0
    let isActive: Bool
    let deviceName: String
    var size: LevelMeterSize = .medium
}
struct CompactAudioLevelMeter: View {
    let rmsLevel: Double
    let peakLevel: Double
    let isActive: Bool
}
```

**算法 / 魔法常量（照搬）**：
- 先 `max(0, min(1, level))` 钳制到 0–1。
- **对数缩放**让小电平更可见：`logLevel = level > 0 ? log10(level * 9 + 1) : 0`（输入 0→0，1→1，呈对数曲线）。百分比 = `Int((logLevel * 100).rounded())`。
- **颜色阈值**（按 `logLevel`）：`< 0.3` 绿、`< 0.7` 黄、否则红（紧凑版用浅一档色阶 `*-400` 等价，标准版用 `*-500` 等价）。
- 标准版：左侧活动指示圆点（`isActive` 绿色脉冲 / 灰），中间背景条上画 RMS 主条（宽度按 `rmsPercent%`）；当 `peakPercent > rmsPercent` 时叠加一条 `0.5` 宽的峰值竖线；背景叠 25%/50%/75% 三条刻度线；右侧显示 `\(rmsPercent)%`（等宽字体 `.monospacedDigit()`）。`size` 表给出 small/medium/large 三档容器/文字/条高（如 small≈`h-1`、medium≈`h-2`、large≈`h-3` 等价点高）。过渡 `.animation(.linear(duration: 0.15), value: rmsLevel)`（替代 `transition-all duration-150`）。
- 紧凑版：仅活动小圆点 + 宽 `32`（原 `w-8`）迷你 RMS 条。

实现提示：用 `GeometryReader` 取容器宽度，RMS 主条 = `RoundedRectangle().frame(width: width * rmsPercent/100)`；峰值竖线 = `Rectangle().frame(width: 0.5).offset(x: width * peakPercent/100)`；脉冲点 = `Circle()` + `.scaleEffect` 重复动画（`isActive` 时）。

---

### 18.7 LanguageSelectionView —— 转录语言选择

**职责**：用 `Picker` 让用户选转录语言（替代原生 `<select>`）。语言列表内嵌于本文件对应的常量（注意：与短表 §18.8 `Languages.short` 内容部分重叠，但**本视图用的是长表**）。

**列表精确条数（务必照抄，复刻者别凭印象写）**：本视图用的 `Languages.long: [Language]` 常量共 **101 条**，即 **99 种实际语言 + `auto` + `auto-translate`**（不是 98 种）。这 101 条远多于短表的 37 条。头两项为特殊条目（见下），其余 99 项为 Whisper 支持的 ISO 639-1 语言码，从 `en`（English）/`zh`（Chinese）开始，一直排到 `su`（Sundanese）结尾。复刻时必须逐条抄全这 99 种语言（顺序：`en, zh, de, es, ru, ko, fr, ja, pt, tr, pl, ca, nl, ar, sv, it, id, hi, fi, vi, he, uk, el, ms, cs, ro, da, hu, ta, no, th, ur, hr, bg, lt, la, mi, ml, cy, sk, te, fa, lv, bn, sr, az, sl, kn, et, mk, br, eu, is, hy, ne, mn, bs, kk, sq, sw, gl, mr, pa, si, km, sn, yo, so, af, oc, ka, be, tg, sd, gu, am, yi, lo, uz, fo, ht, ps, tk, nn, mt, sa, lb, my, bo, tl, mg, as, tt, haw, ln, ha, ba, jw, su`，注意末段含三字母码 `haw`），照 98 抄会少一条语言。完整 `code → name` 映射见 §18.8 的 `Languages.long`。

**对外类型与输入（签名形态）**：

```swift
struct Language: Codable, Identifiable, Hashable, Sendable {
    var code: String
    var name: String
    var id: String { code }
}
enum TranscriptProvider: String, Codable, Sendable {
    case localWhisper, parakeet, deepgram, elevenLabs, groq, openai
}

struct LanguageSelectionView: View {
    let selectedLanguage: String
    let onLanguageChange: (String) -> Void
    var disabled: Bool = false
    var provider: TranscriptProvider = .localWhisper
}
```

**特殊条目**：列表头两项是 `Language(code: "auto", name: "Auto Detect (Original Language)")` 与 `Language(code: "auto-translate", name: "Auto Detect (Translate to English)")`。对应 WhisperKit 解码（见 §9）：`auto` → `DecodingOptions(task: .transcribe, language: nil)`；`auto-translate` → `DecodingOptions(task: .translate, language: nil)`；具体语言 → `task: .transcribe, language: "<code>"`。

**Parakeet 限制**：当 `provider == .parakeet` 时，可选项被过滤为只剩 `auto` 与 `auto-translate`（Parakeet 只支持自动检测，不支持手动指定语言，见 §10），并显示琥珀色提示框。

**行为**：`handleLanguageChange(_ code: String)` 调用 `configModel.setSelectedLanguage(code)`（写持久化并同步转录服务的 `TranscriptionSettings.languagePreference`，见 §22）+ 父级 `onLanguageChange(code)`，`Analytics.track("language_selected", [...])`，并 `ToastModel.success(...)`。`Picker` 选项文本：非 auto 类追加 ` (code)`。当前选中说明区：`auto` 显示黄色「可能不准」提示；`auto-translate` 显示蓝色「翻译为英文」提示；具体语言显示「将针对 X 优化」。

---

### 18.8 Constants/Languages.swift 与 Constants/AudioFormats.swift

**Languages.swift**：定义两份常量，二者并存、互不替代、条数各自准确。

```swift
enum Languages {
    /// 长表：LanguageSelectionView 用，共 101 条 = 99 种语言 + auto + auto-translate。
    /// 头两条 auto / auto-translate，其余 99 条按 §18.7 列出的精确顺序与 code。
    static let long: [Language] = [
        Language(code: "auto", name: "Auto Detect (Original Language)"),
        Language(code: "auto-translate", name: "Auto Detect (Translate to English)"),
        Language(code: "en", name: "English"),
        Language(code: "zh", name: "Chinese"),
        // … de, es, ru, ko, fr, ja, pt, tr, pl, ca, nl, ar, sv, it, id, hi, fi, vi,
        //   he, uk, el, ms, cs, ro, da, hu, ta, no, th, ur, hr, bg, lt, la, mi, ml,
        //   cy, sk, te, fa, lv, bn, sr, az, sl, kn, et, mk, br, eu, is, hy, ne, mn,
        //   bs, kk, sq, sw, gl, mr, pa, si, km, sn, yo, so, af, oc, ka, be, tg, sd,
        //   gu, am, yi, lo, uz, fo, ht, ps, tk, nn, mt, sa, lb, my, bo, tl, mg, as,
        //   tt, haw, ln, ha, ba, jw, su（每条 { code, name } 照抄 Whisper 标准语言名）
    ]   // 总计 101 条

    /// 短表：供其他模块复用，共 37 条，ISO 639-1，开头两条同为 auto / auto-translate，
    /// 其余为 en/zh/de/… 到 lt（与原 constants/languages.ts 内容一致）。
    static let short: [Language] = [
        Language(code: "auto", name: "Auto Detect (Original Language)"),
        Language(code: "auto-translate", name: "Auto Detect (Translate to English)"),
        // … en, zh, de, … 到 lt，共 37 条
    ]
}
```
> 长表 99 种语言的 `name` 用 Whisper 标准英文语言名（English/Chinese/German/Spanish/Russian/Korean/French/Japanese/Portuguese/Turkish/…/Sundanese），复刻时逐条照源补全。

**AudioFormats.swift**：照搬原 `audioFormats.ts`（删除「mkv/webm/wma 走 FFmpeg」注释——Swift 版统一用 AVFoundation 解码，见 §8；扩展名列表本身完整保留）。

```swift
enum AudioFormats {
    static let extensions: [String] = [
        "mp4", "m4a", "wav", "mp3", "flac", "ogg", "aac", "mkv", "webm", "wma"
    ]
    static func isAudioExtension(_ ext: String) -> Bool {
        extensions.contains(ext.lowercased())
    }
    static let displayNames: [String: String] = [
        "mp4": "MP4", "m4a": "M4A", "wav": "WAV", "mp3": "MP3", "flac": "FLAC",
        "ogg": "OGG", "aac": "AAC", "mkv": "MKV", "webm": "WebM", "wma": "WMA"
    ]
    /// 逗号拼接显示名（等价原 getAudioFormatsDisplayList）。
    static func displayList() -> String {
        extensions.compactMap { displayNames[$0] }.joined(separator: ", ")
    }
}
```
> 此列表须与音频导入/解码模块（§8）支持的扩展名保持同步（原注释要求与 Rust `audio/constants.rs` 同步，Swift 版改为与 §8 的 `AudioImportService` 同步）。

---

### 18.9 转录相关类型（本章引用部分）

统一转录段类型复用 §3.2 的 `Transcript`（GRDB Record）；本章展示层另用一个精简的 `TranscriptSegmentData`，以及实时追加事件 payload `TranscriptUpdate`（原 Rust→前端事件，Swift 版由 `TranscriptionService` → `TranscriptModel` 推送，见 §9/§22）。

```swift
// 实时追加事件 payload（原 transcript-update 事件；Swift 版经 AsyncStream/@Observable 流入 TranscriptModel）
struct TranscriptUpdate: Sendable {
    var text: String
    var timestamp: String                 // 墙钟时间字符串，如 "14:30:05"
    var source: String                    // "mic" | "system"（对应 §3.2 speaker）
    var sequenceId: Int
    var chunkStartTime: Double            // 旧字段
    var isPartial: Bool
    var confidence: Double
    var audioStartTime: Double            // 距录音起点秒数（回放同步）
    var audioEndTime: Double
    var duration: Double
}

// 虚拟化视图用的精简段（点击跳音频位置用 timestamp = audioStartTime）
struct TranscriptSegmentData: Identifiable, Sendable {
    let id: String
    let timestamp: Double                 // = audioStartTime，秒
    var endTime: Double?                  // = audioEndTime，秒
    let text: String
    var confidence: Double?
}

// 分页加载响应（会议详情页无限滚动用）
struct PaginatedTranscriptsResponse: Sendable {
    var transcripts: [Transcript]
    var totalCount: Int
    var hasMore: Bool
}
```
> `Transcript`（§3.2）含 `audioStartTime/audioEndTime/duration/speaker`；展示层把它映射成 `TranscriptSegmentData`（§18.19）。`confidence` 在 §3.2 Record 中未持久化为列，但实时事件携带（来自 WhisperKit `avgLogprob` 归一或 FluidAudio `confidence`，见 §9/§10），展示层用其驱动 `ConfidenceIndicator`。

---

### 18.10 TranscriptListView —— 非虚拟化转录视图

**职责**：渲染整段转录列表，带录音中状态条、打字机流式效果、置信度指示、停用词清理与「[Silence]」处理。这是较早的实现；生产页面用 `VirtualizedTranscriptView`（经 `TranscriptPanel`），但本视图保留完整逻辑。

**输入（签名形态）**：

```swift
struct TranscriptListView: View {
    let transcripts: [Transcript]
    var isRecording: Bool = false
    var isPaused: Bool = false
    var isProcessing: Bool = false        // 处理/收尾中，隐藏 "Listening..."
    var isStopping: Bool = false          // 停止中，立即反馈
    var enableStreaming: Bool = false     // 开启流式打字机
}
```

**文本清理算法（照搬，纯函数，放工具文件）**：
- `cleanRepetitions(_ text: String) -> String`：去连续重复词。逐词扫描统计同词（小写比较）连续次数：长度 ≤ 2 的短词重复 ≥ 2 次只保留 1 个（如 "I I I I"→"I"）；长词重复 ≥ 3 次才折叠为 1 个。
- `cleanStopWords(_ text: String) -> String`：先 `cleanRepetitions`，再删填充词 `["uh", "um", "er", "ah", "hmm", "hm", "eh", "oh"]`（用 `\b<word>\b[,\s]*` 全局忽略大小写正则替换为空格，Swift 用 `NSRegularExpression` 或 `Regex`），最后 `\s+` → 单空格并 `trimmingCharacters(in: .whitespacesAndNewlines)`。注意更激进的词（like/you know 等）保留为未启用注释。
- `formatRecordingTime(_ seconds: Double?) -> String`：`nil` → `"[--:--]"`，否则 `[MM:SS]`（两位补零）。

**流式打字机效果**（`enableStreaming && isRecording` 时）：用 `onChange(of: transcripts)` 监视，取最后一条（`transcripts.last`），若其 `id` ≠ `@State lastStreamedId` 则启动一次动画（用 `Task` + `Task.sleep` 替代 `setInterval`，视图消失时取消）：
- 魔法常量：`TOTAL_DURATION_MS = 800`、`INTERVAL_MS = 15`、`totalTicks = 800 / 15 ≈ 53`、`charsPerTick = max(2, Int(ceil(Double(fullText.count) / Double(totalTicks))))`、`INITIAL_CHARS = min(5, len)`。
- 每 15ms `charIndex += charsPerTick` 截取子串更新 `@State streamingText`（对应原 `streamingTranscript.visibleText`）；到尾后清空状态（`streamingText = nil`）。

**置信度偏好**：`@AppStorage("showConfidenceIndicator")` 初值 `?? true`（替代 `localStorage` + `window` 自定义事件 `'confidenceIndicatorChanged'`；`@AppStorage` 跨视图自动同步，无需手动监听事件）。

**事件**：`isRecording` 时用 `.task` 订阅语音检测流（原 `'speech-detected'`，payload `{ message }`）置 `speechDetected = true`；非录音时复位。

**渲染细节（SwiftUI 等价）**：
- 录音中在顶部粘顶处（`.safeAreaInset(edge: .top)` 或 `ScrollView` 顶部叠加）渲染 `RecordingStatusBar`。
- 每条转录用 `.transition(.opacity)` + `withAnimation(.easeIn(duration: 0.15))` 淡入。时间戳列优先用 `formatRecordingTime(transcript.audioStartTime)`，否则回退 `transcript.timestamp`；`.help(...)`/弹出层显示 `String(format: "%.1fs", duration)` + `ConfidenceIndicator`。
- 「[Silence]」逻辑：仅当**原始** `text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty` 且非流式时才显示 `[Silence]`（不是清理后变空就显示）。
- 流式时为避免高度抖动：用 ZStack 叠「隐形 sizer（`.hidden()` 撑出最终高度的占位文本）+ 真实文本」，或固定行高（SwiftUI 中也可用 `.frame(minHeight:)` 配合完整文本预测高度）。
- 流式中文本放进灰底圆角气泡（`.background(.gray.opacity(...), in: RoundedRectangle(...))`），普通态为纯文本 `Text`。
- 末尾「Listening...」指示器条件：`!isStopping && isRecording && !isPaused && !isProcessing && !transcripts.isEmpty`。
- 空状态：录音中显示「Listening for speech...」/暂停显示「Recording paused」；未录音显示「Welcome to meetily!」。

---

### 18.11 VirtualizedTranscriptView —— 虚拟化转录视图（生产使用）

**职责**：高性能转录列表，支持大列表虚拟化、自动滚动到底、流式打字机、无限滚动分页加载，并支持点击某段跳到对应音频位置（用 `audioStartTime`）。是 `TranscriptPanel` 实际渲染的视图。

**虚拟化技术映射**：原用 `@tanstack/react-virtual`；SwiftUI 用 **`List`**（自带 cell 复用/惰性渲染，最贴近"虚拟化"语义）或 **`ScrollView { LazyVStack { ForEach } }`**（惰性创建子视图）。自动滚动到底用 **`ScrollViewReader`** + `proxy.scrollTo(lastID, anchor: .bottom)`。实时追加 transcript 段时，在 `onChange(of: segments.count)` 里触发滚动（录音中、非暂停、未禁用自动滚动时）。

**输入（签名形态）**：

```swift
struct VirtualizedTranscriptView: View {
    let segments: [TranscriptSegmentData]
    var isRecording: Bool = false
    var isPaused: Bool = false
    var isProcessing: Bool = false
    var isStopping: Bool = false
    var enableStreaming: Bool = false
    var showConfidence: Bool = true
    var disableAutoScroll: Bool = false       // 会议详情页用
    var hasMore: Bool = false
    var isLoadingMore: Bool = false
    var totalCount: Int? = nil
    var loadedCount: Int? = nil
    var onLoadMore: (() -> Void)? = nil
    var onSegmentTap: ((TranscriptSegmentData) -> Void)? = nil  // 点击跳音频位置（用 timestamp = audioStartTime）
}
```

**魔法常量**：`VIRTUALIZATION_THRESHOLD = 10`（段数 ≥ 10 才用虚拟化/`List`，否则用带动画的 `LazyVStack` 简单渲染）。`estimateSize = 60`（每段估高 60 点，`List`/`LazyVStack` 自动量高，此常量用于滚动距离估算与回退场景）、`overscan = 10`（视口外多渲染 10 项——`List`/`LazyVStack` 内建惰性渲染，此值仅在自定义滚动逻辑中参考）。

**内部辅助**：
- `cleanStopWords(_:)`：此处是**简化版**——只删 `["uh", "um", "er", "ah", "hmm", "hm", "eh", "oh"]`（无 `cleanRepetitions`），再压空格 trim。
- `formatRecordingTime(_:)` 同 §18.10。
- 段子视图 `TranscriptSegmentRow`（独立 `View`，`Equatable` + `.equatable()` 以减少重绘，等价原 `React.memo`），输入 `{ id, timestamp, text, confidence?, isStreaming, showConfidence, onTap }`；显示文本 = `cleanStopWords(text)` 非空则用，否则 `text.trimmingCharacters(...).isEmpty ? "[Silence]" : text`；流式时放气泡，时间戳处 `.help`/弹层显示 `ConfidenceIndicator`（仅当 `confidence != nil && showConfidence`）。整行 `.onTapGesture { onTap() }` 触发跳转，容器可标 `.id("segment-\(id)")` 供 `ScrollViewReader` 定位。

**自动滚动机制**（替代原 `useAutoScroll` hook，逻辑见 §22）：
- 用 `ScrollViewReader` 包裹；`onChange(of: segments.last?.id)` 时，若 `isRecording && !isPaused && !disableAutoScroll` 则 `withAnimation { proxy.scrollTo(segments.last!.id, anchor: .bottom) }`。
- 段数 < `VIRTUALIZATION_THRESHOLD` 用简单渲染分支时同样支持滚到底。

**流式效果**（替代原 `useTranscriptStreaming` hook，见 §22）：服务返回 `{ streamingSegmentId, getDisplayText }`——`streamingSegmentId` 标记最后一段正在流式输出，`getDisplayText(segment)` 返回当前应显示的（可能是部分）文本。本视图据此把对应行标 `isStreaming = (segment.id == streamingSegmentId)`。

**无限滚动（双重保险，仅会议详情/非录音时启用）**：
1. 主：在底部放一个「加载更多触发器」视图，用 `.onAppear { onLoadMore?() }`（等价原 `IntersectionObserver` + `rootMargin: 100px`）。前置条件：`onLoadMore != nil && hasMore && !isLoadingMore && !isRecording && !segments.isEmpty`。
2. 回退：监听 `ScrollView` 的内容偏移（`GeometryReader` + `PreferenceKey` 读 contentOffset），当距底 `< 200` 点时触发 `onLoadMore`。录音中不启用分页（避免与实时追加冲突）。

**渲染分支**：
- 空 → 空状态（文案同 §18.10）。
- `segments.count >= 10` → 虚拟化分支（`List` 或 `ScrollView+LazyVStack`，每行 `TranscriptSegmentRow`，惰性渲染 + cell 复用替代原"绝对定位 + translateY + measureElement"）。
- 否则 → 简单渲染（每段 `LazyVStack` 内 `.transition(.opacity)` + `withAnimation(.easeIn(duration: 0.15))` 淡入）。
- 两分支底部都渲染「Showing \(loadedCount) of \(totalCount) segments」/「Loading more...」与「Listening...」指示器（条件同 §18.10）。录音中外层加顶部内边距（原 `pt-2`）防与粘顶状态条重叠。

---

### 18.12 ConfidenceIndicator —— 置信度小圆点

**职责**：把 0–1 置信度渲染为一个带颜色的小圆点（`Circle().frame(width: 8, height: 8)`，原 `w-2 h-2`），并通过 `.help(...)`/`.accessibilityLabel(...)` 提供百分比与描述。绑定来源是各引擎的置信度（WhisperKit `avgLogprob` 归一 / FluidAudio `confidence`，见 §9/§10）。

**输入**：`let confidence: Double` + `var showIndicator: Bool = true`。`showIndicator == false` 时视图体返回 `EmptyView()`。

**阈值（魔法常量，照搬）**：`>= 0.8` 绿「High confidence」；`>= 0.7` 黄「Good confidence」；`>= 0.4` 橙「Medium confidence」；否则红「Low confidence」。提示文本形如 `"85% confidence - High confidence"`（`"\(Int((confidence*100).rounded()))% confidence - \(label)"`）。

---

### 18.13 ChunkProgressView —— 分块处理进度（含 Mini 版）

**职责**：展示音频分块转录的进度面板，含进度条、四类统计、剩余时间估计、最近 10 个分块的状态卡，以及暂停/恢复/取消按钮。本文件导出 `ChunkProgressView` 与紧凑版 `ChunkProgressMini`。

> 现状：已实现、当前未被任何界面挂载。复刻时实现即可，无需强行接线。数据来源对接 WhisperKit `.vad` 分块并发的进度语义（见 §9，原自研并行子系统由 `chunkingStrategy: .vad + concurrentWorkerCount` 替代）。

**对外类型与输入（签名形态）**：

```swift
struct ChunkStatus: Identifiable, Sendable {
    var chunkId: Int                          // chunk_id
    var id: Int { chunkId }
    var status: Status                        // pending | processing | completed | failed
    var startTime: Double?
    var endTime: Double?
    var durationMs: Double?
    var textPreview: String?
    var errorMessage: String?
    enum Status: String, Sendable { case pending, processing, completed, failed }
}
struct ProcessingProgress: Sendable {
    var totalChunks: Int
    var completedChunks: Int
    var processingChunks: Int
    var failedChunks: Int
    var estimatedRemainingMs: Double?
    var chunks: [ChunkStatus]
}
struct ChunkProgressView: View {
    let progress: ProcessingProgress
    var onPause: (() -> Void)? = nil
    var onResume: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil
    var isPaused: Bool = false
}
struct ChunkProgressMini: View {
    let progress: ProcessingProgress
}
```

**关键逻辑（照搬）**：
- `completionPercentage = totalChunks > 0 ? Int((Double(completedChunks)/Double(totalChunks)*100).rounded()) : 0`。
- `formatDuration(_ ms: Double) -> String`：转成 `Xh Ym Zs` / `Ym Zs` / `Zs`。`formatTimeRemaining(_ ms: Double?) -> String`：无值或 ≤0 显示「Calculating...」。
- 分块状态图标：completed `✅`、processing `⚡`、failed `❌`、pending `⏳`；对应配色（绿/蓝/红/灰）。
- 统计四格：Completed / Processing / Pending（`totalChunks - completedChunks - processingChunks - failedChunks`）/ Failed。
- 「Recent Chunks」：`Array(progress.chunks.suffix(10).reversed())`（最近 10 个、最新在前），每卡显示图标、`Chunk \(id)`、时长、processing 时旋转 `ProgressView()`、`textPreview`（截断）、`errorMessage`。
- 全部完成（`completedChunks == totalChunks && totalChunks > 0`）显示绿色「Processing completed!」。
- Mini 版：仅标题 + 细进度条 + `\(completedChunks) / \(totalChunks) chunks (\(processingChunks) processing)`。

---

### 18.14 PermissionWarningView —— 权限缺失警告

**职责**：当麦克风或屏幕录制（系统音频前置）权限/设备缺失时显示琥珀色警告卡片，提供跳转系统设置与重新检测按钮。双权限都具备时不显示。

> 跨平台分支删除：原 `useIsLinux()` 不存在；本应用唯一目标 macOS（见 §1），永远走 macOS 渲染路径。

**输入（签名形态）**：

```swift
struct PermissionWarningView: View {
    let hasMicrophone: Bool
    let hasSystemAudio: Bool
    let onRecheck: () -> Void
    var isRechecking: Bool = false
}
```

**服务交互**（原 Tauri `open_system_settings` → `NSWorkspace` + URL scheme，见 §1.6 / §2.5）：
- 打开麦克风设置：`NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)`（原 `open_system_settings { preferencePane: 'Privacy_Microphone' }`）。
- 打开屏幕录制设置：`...?Privacy_ScreenCapture`（原 `preferencePane: 'Privacy_ScreenCapture'`）。
> 权限查询本身用 §2.5 的原生 API：麦克风 `AVCaptureDevice.authorizationStatus(for: .audio)`；屏幕录制 `CGPreflightScreenCaptureAccess()`。`onRecheck` 触发 `PermissionService` 重新检测（原 `usePermissionCheck`，见 §22）。

**渲染**：标题随缺失项变化（两者缺→「Permissions Required」；仅麦→「Microphone Permission Required」；仅系统→「System Audio Permission Required」）。按钮区按缺失项显示「Open Microphone Settings」「Open Screen Recording Settings」，外加始终存在的「Recheck」（`onRecheck`，`isRechecking` 时显示旋转 `ProgressView()` 并 `.disabled`）。描述区针对麦克风/系统音频分别给排查清单。
> 系统音频排查清单：macOS 版改为「授予屏幕录制权限（系统音频走 ScreenCaptureKit，见 §5）」「确认应用在 系统设置 › 隐私与安全性 › 屏幕录制 中已勾选」「若用备选 Core Audio tap 后端则检查相应设置」。删除原文中 BlackHole 2ch / Audio MIDI Setup 虚拟声卡步骤——Swift 版默认 SCK 在系统混音层捕获，无需安装第三方虚拟声卡（铁律 #3）。

---

### 18.15 BluetoothPlaybackWarningView —— 蓝牙回放失真警告

**职责**：在回放/会议详情场景轮询检测当前音频输出设备，若为蓝牙则显示黄色警告（蓝牙回放可能失真/变速），可关闭。

> 现状：已实现、未挂载。

**输入（签名形态）**：

```swift
struct BluetoothPlaybackWarningView: View {
    var checkInterval: TimeInterval = 5.0     // 秒（原 5000 ms）
    var enabled: Bool = true
}
```

**内部状态（`@State`）**：`isBluetoothActive`、`deviceName: String?`、`isDismissed`。

**服务交互**（原 Tauri `get_active_audio_output` → `AudioDeviceService`，见 §1.6 / §4）：

```swift
struct AudioOutputInfo: Sendable {
    var deviceName: String                    // device_name
    var isBluetooth: Bool                     // is_bluetooth
    var sampleRate: Double?                    // sample_rate（可空）
    var deviceType: String                    // device_type
}
```
出现时查一次 `await audioDeviceService.activeAudioOutput()`，之后用 `Timer`/`Task` 周期查（间隔 `checkInterval`，视图消失时取消）；蓝牙判定用 Core Audio `kAudioDevicePropertyTransportType == kAudioDeviceTransportTypeBluetooth`（见 §4）。切回非蓝牙时复位 `isDismissed = false`；查询失败静默（不显示警告）。`!enabled || !isBluetoothActive || isDismissed` 时视图体返回 `EmptyView()`。文末保留一个指向项目内蓝牙回放说明文档的链接占位（仓库现状 URL 含占位段，照保留）。

---

### 18.16 ComplianceNotificationView —— 录音合规提示气泡

**职责**：在录音按钮上方浮出一个小气泡，提醒用户告知参会者正在录音（美国合规）。带「Later」「Done」两个动作。被侧边栏（§20）使用。

**输入（签名形态）**：

```swift
struct ComplianceNotificationView: View {
    let isOpen: Bool
    let onClose: () -> Void
    let onAcknowledge: () -> Void
    var anchorRect: CGRect? = nil             // 录音按钮在全局坐标的 frame（替代 React ref + getBoundingClientRect）
}
```

**定位算法（照搬，SwiftUI 用 overlay/`GeometryReader` + 全局坐标）**：`isOpen` 时若有 `anchorRect`，计算：`notificationWidth = buttonWidth * 1.5`，`top = buttonRect.minY - 100`（按钮上方 100 点），`left = buttonRect.minX + (buttonWidth - notificationWidth)/2`（相对按钮居中）；无 `anchorRect` 时回退到屏幕右下角（`top = screenHeight - 200`，`left = screenWidth - 250`，`width = 192`）。用浮层（`.overlay`/窗口级 `ZStack`，高优先级，等价 `fixed z-50`），靠 `@State isVisible` 切换 `.opacity` + `.offset` 做 `0.3s` 过渡。`handleClose()` 先 `isVisible = false`，`0.2s` 后调 `onClose`（`Task { try? await Task.sleep(for: .milliseconds(200)); onClose() }`）；`handleAcknowledge()` 先 `onAcknowledge` 再 `handleClose()`。
> 获取录音按钮全局 frame 用 `GeometryReader` + `.coordinateSpace(.global)` 上报到 `anchorRect`（替代 `React.RefObject` + `getBoundingClientRect()`）。

---

### 18.17 EditableTitle / MessageToast —— 通用小组件

**EditableTitle**：可点击切换为可编辑的标题。主要被摘要相关视图（AISummary / SummaryPanel，见 §20）复用。

```swift
struct EditableTitle: View {
    let title: String
    let isEditing: Bool
    let onStartEditing: () -> Void
    let onFinishEditing: () -> Void
    let onChange: (String) -> Void
    var onDelete: (() -> Void)? = nil
}
```
编辑态渲染自动增高的 `TextEditor`（替代 `textarea`；用 `.frame(minWidth: 300, minHeight: 40)`，内容增长时 `TextEditor` 自适应或按行数估高，`@FocusState` 设 `autoFocus`）；按 Enter（无 Shift）触发 `onFinishEditing`，Shift+Enter 换行（用 `.onKeyPress(.return)` 检测 modifier，或 `onSubmit`），失焦（`@FocusState` 变 false / `.onChange`）也提交。非编辑态渲染标题文本（点击进入编辑），hover（`.onHover`）出现编辑铅笔图标（SF Symbol `pencil`）与（若传 `onDelete`）红色删除图标（`trash`）。

**MessageToast**：极简内联消息。被侧边栏（§20）使用。

```swift
enum ToastKind: Sendable { case success, error }
struct MessageToast: View {
    let message: String
    let type: ToastKind
    @Binding var show: Bool
}
```
出现即起 `Task { try? await Task.sleep(for: .seconds(3)); show = false }`（3 秒后自动隐藏，仅运行一次——用 `.task` 修饰符，绑定到稳定标识避免重复触发）；`show` 为真时渲染一个 `Text`，`success` 绿字 / `error` 红字。

> 注：原 `AudioPlayer.tsx` 为 0 字节空文件、无引用——Swift 版直接省略，不创建对应文件，也不臆造实现（播放逻辑在 §22 的播放服务/hook）。

---

### 18.18 TranscriptSettingsView —— 转录模型/提供商设置

**职责**：选择转录提供商（Parakeet / Local Whisper），并根据选择渲染对应的模型管理器或 API Key 输入。云端选项（deepgram/elevenLabs/groq/openai）在类型中保留但 UI 当前仅暴露两项本地 provider（与原一致）。

**对外类型（签名形态）**：

```swift
struct TranscriptModelConfig: Codable, Sendable {
    var provider: TranscriptProvider          // localWhisper | parakeet | deepgram | elevenLabs | groq | openai
    var model: String
    var apiKey: String?
}
struct TranscriptSettingsView: View {
    @Binding var transcriptModelConfig: TranscriptModelConfig
    var onModelSelect: (() -> Void)? = nil    // 选定模型后回调（通常关弹窗）
}
```

**内部状态（`@State`）**：`apiKey: String?`、`showApiKey`、`isApiKeyLocked`（默认 true，锁定时输入框只读、点锁触发抖动 500ms）、`isLockButtonVibrating`、`uiProvider`（与 `transcriptModelConfig.provider` 同步的本地 UI 态）。两个 `onChange`：随 `transcriptModelConfig.provider` 变化同步 `uiProvider`；当 provider 是本地（`.localWhisper`/`.parakeet`）时把 `apiKey` 置 nil。

**服务交互**（原 Tauri `api_get_transcript_api_key` → `SettingsRepository`，密钥实际从 Keychain 读，见 §1.6 / §3 / §12/§14）：`fetchApiKey(_ provider:)` → `await settingsRepository.transcriptApiKey(for: provider)`（仅云端 provider 时拉取）。

**模型选项表**（照搬）：`modelOptions` 中 `.localWhisper`/`.parakeet` 为空数组（模型选择交给各自的 Manager 视图）；`.deepgram: ["nova-2-phonecall"]`、`.elevenLabs: ["eleven_multilingual_v2"]`、`.groq: ["llama-3.3-70b-versatile"]`、`.openai: ["gpt-4o"]`。`requiresApiKey` 在 provider 为 deepgram/elevenLabs/openai/groq 时为真。

**渲染分支**：provider `Picker` 当前只暴露两项——`.parakeet`（「⚡ Parakeet (Recommended - Real-time / Accurate)」）与 `.localWhisper`（「🏠 Local Whisper (High Accuracy)」）；云端项保留注释。`uiProvider == .localWhisper` → 渲染 `WhisperModelManagerView`（见 §19），`uiProvider == .parakeet` → 渲染 `ParakeetModelManagerView`（见 §19），两者都传 `autoSave: true` 与 `selectedModel`（仅当当前 provider 匹配时传 `model`）。选择模型回调 `handleWhisperModelSelect`/`handleParakeetModelSelect` 用对应 provider + 选中 model 更新 `transcriptModelConfig` 并调 `onModelSelect`。`requiresApiKey` 时渲染带锁/显隐切换的 API Key 输入框（SF Symbol `lock`/`lock.open`、`eye`/`eye.slash`；锁抖动用 `withAnimation` 重复 `.offset` 500ms）。

---

### 18.19 TranscriptPanel —— 转录面板装配

**职责**：页面级装配视图，把 `VirtualizedTranscriptView` 与 `PermissionWarningView` 组合，并从多个 `@Observable` 模型取数据，无需父级传太多参数。

**输入（签名形态）**：

```swift
struct TranscriptPanel: View {
    let isProcessingStop: Bool                // 停止收尾态（来自服务状态推导）
    let isStopping: Bool
    let showModal: (ModalType, String?) -> Void
}
```

**消费的模型 / 服务**（原 Context/hooks → §2.2 / §22）：
- `@Environment(TranscriptModel.self)` → `transcripts`、`copyTranscript()`（原 `useTranscripts`，`transcriptContainerRef` 在 SwiftUI 中改用 `ScrollViewReader`/容器内部管理，无需外部 ref）。
- `@Environment(ConfigModel.self)` → `transcriptModelConfig`（原 `useConfig`）。
- `@Environment(RecordingStateModel.self)` → `isRecording`、`isPaused`（原 `useRecordingState`）。
- `PermissionService`（原 `usePermissionCheck`）→ `checkPermissions()`、`isChecking`、`hasSystemAudio`、`hasMicrophone`（见 §22）。

**数据转换**：把 `[Transcript]` 映射为 `[TranscriptSegmentData]`（计算属性或 `@State` 缓存，等价原 `useMemo`）：
```swift
segments = transcripts.map {
    TranscriptSegmentData(
        id: $0.id,
        timestamp: $0.audioStartTime ?? 0,
        endTime: $0.audioEndTime,
        text: $0.transcript,
        confidence: nil   // confidence 若由实时事件携带则在 TranscriptModel 侧填充
    )
}
```

**渲染**：粘顶 header 内含按钮组：转录非空时显示「Copy」（调 `copyTranscript()`，底层用 `NSPasteboard`）；`transcriptModelConfig.provider == .localWhisper` 时显示「Language」（点击 `showModal(.languageSettings, nil)`）。`!isRecording && !isChecking` 时渲染 `PermissionWarningView`（传 `hasMicrophone`/`hasSystemAudio`/`onRecheck: checkPermissions`）。下方居中渲染 `VirtualizedTranscriptView`，参数：`segments`、`isRecording`、`isPaused`、`isProcessing: isProcessingStop`、`isStopping`、`enableStreaming: isRecording`、`showConfidence: true`、`onSegmentTap:` 跳到对应音频位置（用 `segment.timestamp == audioStartTime`，交给播放服务，见 §22）。宽度约束约 `2/3` 容器宽、`maxWidth: 750`（`.frame(maxWidth: 750)`）。
> 跨平台分支删除：原 `!isLinux` 条件去掉（恒为 macOS）。

---

### 18.20 与其他章节的交互点

- **§22（服务层·工具·类型契约，原 hooks/Contexts）**：`RecordingStateModel`（`isRecording`/`isPaused`/`activeDuration`）、`TranscriptModel`（transcript 段集合 + 实时追加 + `copyTranscript`）、`ConfigModel`（`transcriptModelConfig`/`setSelectedLanguage`）、`PermissionService`（权限检测）、自动滚动逻辑、流式打字机逻辑、`ModalType`/`showModal`、录音启动/停止编排（原 `useRecordingStart`/`useRecordingStop`）、播放服务（点击段跳音频位置）。
- **服务方法（原 Rust 命令，映射见 §1.6）**：本章视图直接 `await` 的方法有 `RecordingManager.isRecording`/`stop(savePath:)`/`pause()`/`resume()`、`recordingPrefsService.get()`/`set(_:)`/`defaultRecordingsFolderPath()`、`NSWorkspace` 打开文件夹/系统设置、`audioDeviceService.availableDevices()`/`activeAudioOutput()`、`levelMonitor.start(deviceNames:)`/`stop()`、`backendService.audioBackendInfo()`/`currentAudioBackend()`/`setAudioBackend(_:)`、`settingsRepository.transcriptApiKey(for:)`。具体实现见音频/设置相关章节（§4-§7、§3、§12/§14）。
- **事件流（原 Rust 事件 → AsyncStream/@Observable）**：转录错误流（原 `transcript-error`/`transcription-error`）、语音检测流（`speech-detected`）、电平更新流（`audio-levels`）。转录追加事件（原 `transcript-update`，对应 `TranscriptUpdate`）由 `TranscriptModel` 处理后流入本章视图。
- **§19（模型管理与设置）**：`TranscriptSettingsView` 组合 `WhisperModelManagerView`/`ParakeetModelManagerView`。
- **§9/§10/§11/§12（转录引擎）**：`auto`/`auto-translate`/具体语言 → WhisperKit `DecodingOptions(task:language:)`；置信度来自 WhisperKit `avgLogprob` / FluidAudio `confidence`；分块进度对接 WhisperKit `.vad` + `concurrentWorkerCount`。
- **分析埋点**：统一经 `Analytics`（`Analytics.track` / `trackButtonClick` / `trackTranscriptionSuccess` / `trackTranscriptionError`，见 §16）。
- **替换/删除的依赖（一句带过）**：`framer-motion` → SwiftUI 动画；`@tanstack/react-virtual` → `List`/`LazyVStack`+`ScrollViewReader`；`sonner` → `ToastModel`；`lucide-react` → SF Symbols；`@tauri-apps/plugin-store` → `@AppStorage`；浏览器 `localStorage`/`window` 自定义事件 → `@AppStorage`；FFmpeg（mkv/webm/wma）→ AVFoundation（§8）；BlackHole 虚拟声卡 → ScreenCaptureKit（§5，铁律 #3）。
