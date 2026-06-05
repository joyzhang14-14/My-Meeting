## 4. 音频设备发现与硬件检测

本章覆盖 macOS 原生 Swift 侧「音频设备」相关的全部能力：设备类型定义、设备枚举、默认设备获取、麦克风权限触发、蓝牙设备识别、设备热插拔监控、系统音频活动检测，以及硬件能力检测（用于自适应转录配置）。这些代码全部位于 `MyMeeting/Audio/Devices/` 下（见 §1.5 工程结构）。

> 与原 Rust 版相比，本章做了如下技术栈替换（仅在此一句带过，正文不再重复）：原跨平台 `cpal` 设备枚举/流构建、`cidre`（Apple 框架 Rust 绑定）→ 直接用 **Core Audio**（`AudioObjectGetPropertyData` / `AudioObjectAddPropertyListenerBlock`）+ **AVFoundation**（`AVCaptureDevice` 权限）；原 Windows（WASAPI）/Linux（ALSA/PulseAudio）平台分支、`[patch.crates-io]` 的 cpal git rev、`get_windows_device` 三级回退、GPU feature 矩阵（Cuda/Vulkan/OpenCL）、`MEMORY_GB`/`CUDA_PATH` 环境变量探测 **全部删除**——目标平台唯一为 macOS 26 + Apple Silicon，硬件探测改读 `ProcessInfo`/`sysctl`。原 Tauri 命令 `get_audio_devices` / `trigger_microphone_permission` → `AudioDeviceService` 方法（见 §1.6）。原"业务层 emit/listen 设备事件"→ `AsyncStream<DeviceEvent>`。

涉及的 Swift 文件（与原 Rust 文件一一对应，去掉跨平台分支后合并）：

```
MyMeeting/Audio/Devices/
├── AudioDeviceTypes.swift        # AudioDevice / DeviceType / DeviceControl / 采样率配置等（对应 configuration.rs）
├── AudioDeviceService.swift      # 设备枚举 + 权限触发（对应 discovery.rs，§1.6 命令落地点）
├── DefaultDevices.swift          # 默认/内置麦克风与扬声器（对应 microphone.rs + speakers.rs）
├── CoreAudioDevice.swift         # Core Audio 属性读取封装（设备列表/UID/名字/TransportType；对应 platform/macos.rs + cidre 用法）
├── InputDeviceKind.swift         # 蓝牙/有线识别 + 自适应缓冲超时（对应 device_detection.rs）
├── AudioDeviceMonitor.swift      # 热插拔监控（对应 device_monitor.rs）
├── DeviceFallback.swift          # 蓝牙→内置回退策略（对应 fallback.rs）
├── SystemAudioDetector.swift     # 系统音频活动检测（对应 system_detector.rs）
└── HardwareProfile.swift         # 硬件能力检测 + 自适应转录配置（对应 hardware_detector.rs）
```

依赖：本章不引入任何 SPM 第三方包，全部用系统框架。各文件 `import` 如下：

```swift
import Foundation        // 全部文件
import CoreAudio         // CoreAudioDevice / InputDeviceKind / AudioDeviceMonitor / SystemAudioDetector
import AVFoundation      // AudioDeviceService（AVCaptureDevice 权限）
import AppKit            // SystemAudioDetector（NSRunningApplication 取 App 本地化名）
import OSLog             // 全部文件，按子系统建 category（见 §2.4）
```

> 命名约定承袭原章：本章是设备的**底层枚举层**，类型上用物理方向命名 `DeviceType.input`（输入/麦克风）与 `DeviceType.output`（输出/扬声器，用于「系统音频」捕获目标）。业务上层（录音、监控）改用语义命名 `microphone` / `systemAudio`（见 §4.8 的 `DeviceMonitorType`）。复刻者需注意这两套命名都存在且各有其层：底层设备层用 input/output，业务层用 microphone/system。

---

### 4.1 Core Audio 属性读取封装（CoreAudioDevice.swift）

Core Audio 是 C API，所有设备查询都走同一个范式：构造 `AudioObjectPropertyAddress`（selector + scope + element），先用 `AudioObjectGetPropertyDataSize` 取字节数，再 `AudioObjectGetPropertyData` 读出值。本节把这套范式封装成一组 Swift 帮助函数，供本章其余各节复用。原 Rust 版用 `cidre::core_audio::hardware::System::devices()` / `transport_type()` 拿到的，本节用裸 Core Audio 等价实现。

#### 设备标识与属性地址

```swift
typealias AudioDeviceID = AudioObjectID   // Core Audio 的设备 ID 即 AudioObjectID(UInt32)

enum CoreAudioDevice {
    // 统一构造 AudioObjectPropertyAddress 的便捷函数（签名形态）
    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress

    // 泛型读取标量属性（如 TransportType:UInt32、IsRunningSomewhere:UInt32）
    static func value<T>(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress) throws -> T

    // 读取字符串属性（CFString → String，如设备名、UID）
    static func string(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress) throws -> String

    // 读取数组属性（如系统全部设备 ID 列表）
    static func array<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> [T]
}
```

读取范式（`value`/`array` 的伪代码，照此实现）：

```
1. size: UInt32 = 0
2. AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size)
   → 非 noErr 抛 AudioDeviceError.propertyUnavailable
3. value 标量：var v = T 零值; AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &v) → 返回 v
   array 数组：count = size / MemoryLayout<T>.stride
              var buf = [T](repeating: 零值, count: count)
              AudioObjectGetPropertyData(..., &size, &buf) → 返回 buf
4. string：先按 CFString 读出 Unmanaged<CFString>，takeRetainedValue() as String
```

#### 系统设备列表与默认设备

以下三个属性是本章设备枚举的入口，selector 直接照抄 Core Audio 常量（魔法常量，不可改）：

```swift
extension CoreAudioDevice {
    // 系统全部音频设备 ID（对象为 kAudioObjectSystemObject）
    // selector = kAudioHardwarePropertyDevices
    static func allDeviceIDs() throws -> [AudioDeviceID]

    // 默认输入设备 ID
    // selector = kAudioHardwarePropertyDefaultInputDevice
    static func defaultInputDeviceID() throws -> AudioDeviceID

    // 默认输出设备 ID
    // selector = kAudioHardwarePropertyDefaultOutputDevice
    static func defaultOutputDeviceID() throws -> AudioDeviceID
}
```

- `allDeviceIDs()`：对 `kAudioObjectSystemObject`（值为 `1`）读 `kAudioHardwarePropertyDevices` 的数组，元素类型 `AudioDeviceID`。
- `defaultInputDeviceID()` / `defaultOutputDeviceID()`：对系统对象读 `kAudioHardwarePropertyDefaultInputDevice` / `kAudioHardwarePropertyDefaultOutputDevice` 的标量 `AudioDeviceID`；若返回 `kAudioObjectUnknown`（0）视为无默认设备。

#### 单设备属性读取

```swift
extension CoreAudioDevice {
    // 设备显示名：selector = kAudioObjectPropertyName（CFString）
    static func name(of device: AudioDeviceID) throws -> String

    // 设备 UID（稳定唯一标识，重启/重连后不变，优于名字做匹配）：
    // selector = kAudioDevicePropertyDeviceUID（CFString）
    static func uid(of device: AudioDeviceID) throws -> String

    // 传输类型（蓝牙/USB/内置/聚合 等）：
    // selector = kAudioDevicePropertyTransportType（UInt32），scope = global
    static func transportType(of device: AudioDeviceID) throws -> UInt32

    // 某 scope 下的通道数（用于判定该设备是否能输入/输出）：
    // selector = kAudioDevicePropertyStreamConfiguration，读 AudioBufferList，累加各 buffer 的 mNumberChannels
    static func channelCount(of device: AudioDeviceID, scope: AudioObjectPropertyScope) throws -> Int

    // 设备是否正在某处出声（系统音频活动检测用，§4.10）：
    // selector = kAudioDevicePropertyDeviceIsRunningSomewhere（UInt32，!=0 即活跃）
    static func isRunningSomewhere(_ device: AudioDeviceID) throws -> Bool
}
```

- **区分输入/输出设备**：一个 Core Audio 设备可能同时有输入与输出流。判定方式：`channelCount(of:scope: kAudioObjectPropertyScopeInput) > 0` 即可作输入设备；`channelCount(of:scope: kAudioObjectPropertyScopeOutput) > 0` 即可作输出设备。`AudioDevice` 枚举时据此把同一物理设备拆成 input/output 两条（若两个 scope 都有通道）。
- `transportType` 取值映射（Core Audio 常量，§4.7 蓝牙判定用）：`kAudioDeviceTransportTypeBluetooth`、`kAudioDeviceTransportTypeBluetoothLE`、`kAudioDeviceTransportTypeUSB`、`kAudioDeviceTransportTypeBuiltIn`、`kAudioDeviceTransportTypeAggregate`、`kAudioDeviceTransportTypeVirtual` 等。

#### 错误类型

```swift
enum AudioDeviceError: Error {
    case propertyUnavailable(selector: AudioObjectPropertySelector, status: OSStatus)
    case deviceNotFound(name: String)        // "Device not found: {name}"
    case noDefaultInputDevice                // "No default input device found"
    case noDefaultOutputDevice               // "No default output device found"
    case emptyDeviceName                     // "Device name cannot be empty"
    case deviceTypeNotSpecified              // "Device type (input/output) not specified in the name"
}
```

错误文案照抄原 Rust 字符串（用于日志一致性）。

---

### 4.2 核心类型定义（AudioDeviceTypes.swift）

对应原 `configuration.rs`。把 Rust 的类型转写为 Swift `struct`/`enum`，保留**序列化形态**与**前端/UI 约定**。

#### DeviceType

```swift
enum DeviceType: String, Codable, Hashable, Sendable {
    case input  = "Input"
    case output = "Output"
}
```

- **序列化必须是首字母大写字符串 `"Input"` / `"Output"`**（原 serde 默认行为）。UI 设备选择视图（对应原 `DeviceSelection.tsx`）正是按此判定过滤：输入设备 `device.deviceType == .input`，输出设备 `.output`。**不可改成小写或加自定义编码，否则 UI 过滤失效。** Swift 用 `String` 原始值 + `Codable` 即自动得到这个 JSON 形态。

#### AudioDevice

```swift
struct AudioDevice: Codable, Hashable, Sendable, Identifiable {
    var name: String
    var deviceType: DeviceType

    var id: String { "\(name)|\(deviceType.rawValue)" }   // Identifiable 派生键

    init(name: String, deviceType: DeviceType)
    init(fromName name: String) throws    // 从带后缀字符串解析
}
```

- JSON 形态：`{ "name": "<设备名>", "deviceType": "Input" | "Output" }`，数组由 `AudioDeviceService.availableDevices()` 返回（见 §4.3）。
- `init(name:deviceType:)`：直接构造。
- `init(fromName:)`：从带后缀的字符串解析，规则照抄原 `from_name`：
  - 名字 `trimmingCharacters(in: .whitespaces)` 后为空 → 抛 `AudioDeviceError.emptyDeviceName`。
  - 名字（`lowercased()` 后）以 `(input)` 结尾 → 去掉该后缀并 `trim`，类型 `.input`。
  - 名字（`lowercased()` 后）以 `(output)` 结尾 → 去掉该后缀并 `trim`，类型 `.output`。
  - 否则抛 `AudioDeviceError.deviceTypeNotSpecified`。
  - 边界（照抄原实现的微妙不对称）：判断后缀用 `lowercased()`，但实际去后缀用原始大小写常量 `"(input)"` / `"(output)"`（`hasSuffix` 大小写敏感）。即预期输入为小写后缀。复刻照此实现即可。
- `description`（`CustomStringConvertible`）输出 `"\(name) (\(deviceType == .input ? "input" : "output"))"`——注意这里括号内是**小写** `input`/`output`，与序列化的大写枚举不同，仅用于日志/字符串显示。

#### DeviceControl

```swift
struct DeviceControl: Sendable {
    var isRunning: Bool
    var isPaused: Bool
}
```

简单的运行/暂停标志结构（被上层录音状态使用，见 §7），本章只负责定义。

#### AudioTranscriptionEngine（设备配置历史遗留枚举）

转写引擎枚举（在本文件内定义，因为原项目历史上与设备配置同处一文件）。注意：Swift 版的转录引擎统一抽象见 §9（`protocol TranscriptionEngine`），此枚举仅为兼容保留原"设备配置文件携带的引擎标识"语义：

```swift
enum AudioTranscriptionEngine: String, Codable, Sendable {
    case deepgram
    case whisperTiny
    case whisperDistilLargeV3
    case whisperLargeV3Turbo
    case whisperLargeV3
}
```

- `displayName`：注意 `whisperDistilLargeV3` 的显示字符串是 `"WhisperLarge"`（**不是** `"WhisperDistilLargeV3"`），其余按变体名输出（`"Deepgram"`、`"WhisperTiny"`、`"WhisperLargeV3Turbo"`、`"WhisperLargeV3"`）。
- 默认值：`AudioTranscriptionEngine.whisperLargeV3Turbo`（在需要默认值处用此常量）。

#### LAST_AUDIO_CAPTURE 全局时间戳

原 Rust 用 `lazy_static! + AtomicU64` 记录「最近一次音频捕获的 UNIX 秒时间戳」。Swift 等价：

```swift
// 进程级原子，初值为进程启动时的 UNIX 秒时间戳
enum LastAudioCapture {
    private static let _value = OSAllocatedUnfairLock(initialState: UInt64(Date().timeIntervalSince1970))
    static var seconds: UInt64 { _value.withLock { $0 } }
    static func update(to ts: UInt64 = UInt64(Date().timeIntervalSince1970)) {
        _value.withLock { $0 = ts }
    }
}
```

- 初值为进程启动时的 UNIX 秒时间戳（`Date().timeIntervalSince1970`，对应原 `SystemTime::now().duration_since(UNIX_EPOCH)`）。供上层记录「最近一次音频捕获时间」，本章只负责定义与初始化。
- 实现可用 `OSAllocatedUnfairLock<UInt64>`（轻量锁）或 `ManagedAtomic`（若已引入 swift-atomics）；本项目不为此单独引依赖，用锁封装即可。

#### 设备 + 采样率配置解析（原 get_device_and_config）

原 `get_device_and_config` 把 `AudioDevice` 解析为 `cpal::Device + SupportedStreamConfig`，供捕获流构建。Swift 版捕获流由 AVAudioEngine（麦克风）/ ScreenCaptureKit（系统音频）构建（见 §5），不再需要 cpal 设备句柄；本节改为「按 `AudioDevice` 定位 Core Audio 设备 ID 并读出其标称采样率」，供 §5 捕获与 §6 管线选缓冲：

```swift
struct ResolvedDevice: Sendable {
    var deviceID: AudioDeviceID
    var uid: String
    var nominalSampleRate: Double   // kAudioDevicePropertyNominalSampleRate
    var channelCount: Int
}

extension AudioDeviceService {
    // 按名字 + 方向在 Core Audio 设备里精确匹配，读出 ID / UID / 采样率 / 通道数
    func resolve(_ device: AudioDevice) throws -> ResolvedDevice
}
```

行为（替代原平台分支，只保留 macOS 语义）：

```
1. ids = CoreAudioDevice.allDeviceIDs()
2. scope = (device.deviceType == .input) ? Input : Output
3. 遍历 ids，对每个 id 取 name(of:)，与 device.name 精确相等匹配，
   且 channelCount(of:scope:) > 0（确认该方向可用）
4. 命中 → 读 nominalSampleRate（kAudioDevicePropertyNominalSampleRate, Float64）、UID、通道数，返回 ResolvedDevice
5. 全部未命中 → 抛 AudioDeviceError.deviceNotFound(name)
```

> 说明（保留原注释洞见）：macOS 上系统音频实际由 ScreenCaptureKit（默认）/ Core Audio process tap（备选）捕获，不经此处的设备句柄；`resolve` 对 `.output` 设备只用于**配置探测**（读采样率以便混音对齐），不用于真正开输出捕获流。详见 §5。

---

### 4.3 设备枚举与权限触发（AudioDeviceService.swift）

对应原 `discovery.rs`。这是 §1.6 中 `AudioDeviceService.availableDevices()` 与 `requestMicrophoneAccess()` 的落地点。

```swift
struct AudioDeviceService: Sendable {
    func availableDevices() throws -> [AudioDevice]          // 原 list_audio_devices / get_audio_devices
    func requestMicrophoneAccess() async -> Bool            // 原 trigger_audio_permission / trigger_microphone_permission
    func resolve(_ device: AudioDevice) throws -> ResolvedDevice   // 见 §4.2
}
```

#### availableDevices（设备枚举）

替代原 `list_audio_devices` + 平台 `configure_*_audio`。算法（删除 Windows/Linux 分支，仅 macOS）：

```
1. ids = CoreAudioDevice.allDeviceIDs()
2. devices: [AudioDevice] = []
3. 对每个 id：
     name = CoreAudioDevice.name(of: id)（读不到则跳过）
     若 channelCount(of: id, scope: Input)  > 0 → devices.append(AudioDevice(name, .input))
     若 channelCount(of: id, scope: Output) > 0 且 shouldIncludeOutputDevice(name) → devices.append(AudioDevice(name, .output))
4. 按 name 去重（仅按 name+deviceType 字符串比较）
5. 返回 devices
```

`shouldIncludeOutputDevice(name)` 规则照抄原 `configure_macos_audio` 的 `should_include_output_device`：

- **仅当名字（`lowercased()`）不包含 `"speakers"` 时才包含**——即过滤掉 macOS 内置「Speakers」，因为内置扬声器通常无法正确捕获系统音频。
- AirPods 等蓝牙设备**现在允许**进入列表（由 §4.8 的设备监控处理断连），不再被过滤。

> 与原 Rust 版的差异：原版还有"步骤 3 把 `host.devices()` 里未被平台枚举覆盖的设备一律当 Output 加入"的粗略兜底（cpal 的 host.devices() 行为）。macOS Core Audio 直接枚举即可同时拿到输入/输出，无此兜底需求，故删除该步骤。去重仍仅按 `name`（+方向）字符串比较。

#### requestMicrophoneAccess（触发系统权限弹窗）

原 `trigger_audio_permission` 通过 cpal 真正开一条输入流 + sleep 500ms 来触发 macOS 麦克风权限弹窗。Swift 版有官方权限 API，直接用 `AVCaptureDevice`，**不需要**开流 hack：

```swift
func requestMicrophoneAccess() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return true
    case .notDetermined:
        return await AVCaptureDevice.requestAccess(for: .audio)   // 弹系统权限对话框
    case .denied, .restricted: return false
    @unknown default: return false
    }
}
```

返回语义照抄原 `Ok(true)`=已授予 / `Ok(false)`=被拒或不可用。

> 删除说明：原 §7.3 的「开空回调流 + `std::thread::sleep(500ms)` + drop(stream)」hack 及其 500ms 魔法常量在 Swift 版**不需要**——`AVCaptureDevice.requestAccess(for:)` 是官方异步权限 API，会自动弹窗并 `await` 用户决定。屏幕录制权限（系统音频前置）的请求见 §2.5 与 §5（走 `CGRequestScreenCaptureAccess()` / `SCShareableContent` 探针，由 `PermissionService` 负责，不在本服务内）。

---

### 4.4 默认麦克风与内置麦克风（DefaultDevices.swift · 麦克风部分）

对应原 `microphone.rs`。

#### defaultInputDevice

```swift
func defaultInputDevice() throws -> AudioDevice
```

取 `CoreAudioDevice.defaultInputDeviceID()`；若为 `kAudioObjectUnknown` 抛 `AudioDeviceError.noDefaultInputDevice`（文案 `"No default input device found"`）；否则用其 `name(of:)` 构造 `AudioDevice(name, .input)`。

#### findBuiltinInputDevice —— 找「内置/有线」麦克风（规避蓝牙）

```swift
func findBuiltinInputDevice() throws -> AudioDevice?
```

用途：蓝牙麦克风采样率不稳定，录音/混音时需要稳定有线设备。算法：枚举所有输入设备（`allDeviceIDs()` 中 `channelCount(input)>0` 者），对每个设备名做 `lowercased()` 匹配以下**内置模式列表**，命中后再排除蓝牙关键词，命中且非蓝牙则返回该设备；全部未命中返回 `nil`（并 `logger.warning`）。

内置麦克风模式（macOS only，全部小写匹配，照抄）：

```
"macbook"
"built-in microphone"
"internal microphone"
```

排除关键词（命中任意一个则跳过该设备）：

```
"bluetooth"
"airpods"
"wireless"
```

> 删除说明：原版的 Windows（`"microphone array"`/`"realtek"`/`"conexant"`）、Linux（`"hda intel"`/`"built-in audio"`）模式分支已删，仅保留 macOS 三模式。

---

### 4.5 默认扬声器与内置扬声器（DefaultDevices.swift · 扬声器部分）

对应原 `speakers.rs`。

#### defaultOutputDevice

```swift
func defaultOutputDevice() throws -> AudioDevice
```

取 `CoreAudioDevice.defaultOutputDeviceID()`；若为 `kAudioObjectUnknown` 抛 `AudioDeviceError.noDefaultOutputDevice`（文案 `"No default output device found"`）；否则构造 `AudioDevice(name, .output)`。

> 删除说明：原版 macOS/Windows(WASAPI)/Linux 三分支已合并为单一 Core Audio 默认输出查询。原注释保留洞见：macOS 上系统音频实际由 ScreenCaptureKit 从输出设备采集，不走此设备句柄（详见 §5）。

#### findBuiltinOutputDevice —— 找「内置/有线」扬声器

```swift
func findBuiltinOutputDevice() throws -> AudioDevice?
```

用途：macOS 上系统音频经 ScreenCaptureKit 从输出设备采集，使用内置扬声器可获得 Core Audio 一致采样率，便于与麦克风混音。算法与 §4.4 同构（枚举输出设备，`lowercased()` 匹配模式，排除关键词后返回），但模式列表更长且**额外排除虚拟设备**。

内置扬声器模式（macOS only，小写匹配，照抄）：

```
"macbook"
"built-in speakers"
"built-in output"
"internal speakers"
```

排除关键词：

- 蓝牙：`"bluetooth"`、`"airpods"`、`"wireless"`
- 虚拟音频设备（要的是真实硬件给 ScreenCaptureKit）：`"blackhole"`、`"vb-audio"`、`"virtual"`、`"loopback"`

全部未命中返回 `nil`（并 `logger.warning`）。

> 删除说明：原版 Windows（`"speakers"`/`"realtek"`/`"conexant"`/`"high definition audio"`）、Linux（`"hda intel"`/`"built-in audio"`/`"analog output"`）模式分支已删，仅保留 macOS 四模式。

---

### 4.6 平台实现归并说明（原 platform/{macos,windows,linux}.rs）

原 `platform/` 目录下三平台实现（`configure_macos_audio` / `configure_windows_audio` + `get_windows_device` / `configure_linux_audio`）在 Swift 版：

- **macOS 实现** → 其逻辑（输入设备全收、输出设备经 `shouldIncludeOutputDevice` 过滤、AirPods 放行）已**直接并入** §4.3 的 `availableDevices()`，不再单列文件。
- **Windows 实现**（`configure_windows_audio` 三级 WASAPI 回退、`get_windows_device` 的 F32+立体声+最大采样率优先选配置逻辑、256 行）→ **删除**（目标平台唯一为 macOS）。
- **Linux 实现**（`configure_linux_audio` 的 ALSA host + `"monitor"` 命名识别 PulseAudio 回环源）→ **删除**。

> 本节不产生新代码，仅声明删除与并归关系，供复刻者对照原文件确认无遗漏行为（macOS 行为已全部在 §4.3/§4.2 体现）。

---

### 4.7 蓝牙/有线设备识别与自适应缓冲（InputDeviceKind.swift）

对应原 `device_detection.rs`。提供「设备是蓝牙还是有线」的判定，为不同延迟特性的设备选择**自适应缓冲超时**（adaptive buffering）。蓝牙设备延迟高且抖动大，需要更大缓冲窗口。

#### InputDeviceKind 类型

```swift
enum InputDeviceKind: Sendable, Equatable {
    case wired       // 有线（内置/USB），低延迟 5-10ms
    case bluetooth   // 蓝牙（AirPods/耳机），高延迟 50-120ms 带抖动
    case unknown     // 未知，保守处理（按蓝牙特性对待）
}
```

#### 三层检测策略 detect

```swift
extension InputDeviceKind {
    static func detect(deviceName: String, bufferSize: UInt32, sampleRate: UInt32) -> InputDeviceKind
}
```

```
Layer 1（最高准确度，平台原生 API）: detectMacOSNative(deviceName)  // Core Audio Transport Type，命中即返回
Layer 2（跨平台名字启发式）:          detectByName(deviceName)
Layer 3（缓冲大小启发式）:            detectByBufferSize(bufferSize, sampleRate)
全部未命中 → 返回 .unknown（保守, 当作类蓝牙处理）, 并 logger.warning。
```

> 删除说明：原 Layer 1 的 Windows（`detect_windows_native`，WASAPI 命名前缀）与 Linux（`detect_linux_native`，BlueZ/PulseAudio 命名）分支已删，仅保留 macOS 原生判定。

**Layer 1 - macOS（`detectMacOSNative`）**：枚举 `CoreAudioDevice.allDeviceIDs()`，按 `name(of:)` 精确匹配找到设备，读其 `transportType(of:)`，按 Core Audio 传输类型常量映射（替代原 cidre `DeviceTransportType`）：

```
kAudioDeviceTransportTypeBluetooth    → .bluetooth
kAudioDeviceTransportTypeBluetoothLE  → .bluetooth
kAudioDeviceTransportTypeUSB          → .wired
kAudioDeviceTransportTypeBuiltIn      → .wired
其它/查询失败                          → nil（落到下一层）
```

这是 macOS 上最准的判定（直接问硬件传输类型）。

**Layer 2（`detectByName`，名字启发式）**：分三档蓝牙模式 + 一档虚拟设备模式，全部 `lowercased()` 匹配，命中即返回。**魔法模式列表与日志级别照抄**：

```
Tier1（99% 把握, info 日志）: "airpods", "airpods pro", "airpods max" → .bluetooth
Tier2（95% 把握, info 日志）: "bluetooth", "wh-1000xm", "quietcomfort",
        "freebuds", "galaxy buds", "surface headphones", "beats",
        "jabra", "plantronics" → .bluetooth
Tier3（85% 把握, warning 日志）: "bt ", " bt", "wireless" → .bluetooth
虚拟设备（当作有线, info 日志）: "blackhole", "vb-audio", "virtual",
        "loopback", "monitor" → .wired
都不匹配 → nil
```

**Layer 3（`detectByBufferSize`，缓冲大小启发式）**：

```
若 sampleRate == 0 或 bufferSize == 0 → nil
baseLatencyMs = (Double(bufferSize) / Double(sampleRate)) * 1000
若 > 50.0ms → .bluetooth（warning）
若 < 20.0ms → .wired（debug）
20~50ms 模糊区间 → nil（无法判定）
```

#### 自适应缓冲超时范围 bufferTimeout

```swift
extension InputDeviceKind {
    var bufferTimeout: (min: Duration, max: Duration)   // 返回 (最小, 最大)
}
```

返回（魔法常量照抄，用 `.milliseconds(_:)`）：

```
.wired     → (20ms, 50ms)
.bluetooth → (80ms, 200ms)
.unknown   → (80ms, 180ms)   // 保守，按蓝牙特性
```

#### 辅助谓词

```swift
var isBluetooth: Bool { self == .bluetooth }
var isWired: Bool { self == .wired }
```

#### calculateBufferTimeout（自由函数）

```swift
func calculateBufferTimeout(
    deviceKind: InputDeviceKind,
    bufferSize: UInt32,
    sampleRate: UInt32
) -> Duration
```

算法（注释称参考 Cap 的策略：基础延迟 ×2 头余量，再夹到设备区间）：

```
(min, max) = deviceKind.bufferTimeout
若 sampleRate == 0 或 bufferSize == 0 → 返回 min
base = Duration（秒）= bufferSize / sampleRate
withHeadroom = base * 2.0
返回 clampDuration(withHeadroom, min, max)
```

`clampDuration(d, min, max)` 为私有辅助：低于 min 返回 min，高于 max 返回 max，否则返回 d。

#### 已验证的单元测试断言（复刻时作为正确性锚点，照抄）

```
detect("AirPods Pro", 0, 0)          == .bluetooth
detect("MacBook Pro Microphone",0,0) == .unknown   // 无蓝牙模式且无缓冲信息
detect("Unknown Device", 3840,48000) == .bluetooth // 3840/48000=80ms
detect("Unknown Device", 512,48000)  == .wired     // 512/48000≈10.67ms
detect("BlackHole 2ch", 0, 0)        == .wired
calculateBufferTimeout(.bluetooth, 3840, 48000) == 160ms // 80ms*2 夹在 80~200
calculateBufferTimeout(.wired, 512, 48000) ∈ [20ms, 50ms]
```

> 注意：`detect("MacBook Pro Microphone",0,0)` 期望 `.unknown` 的前提是该名字在 Layer 1 的 Core Audio 设备列表里查不到（CI/无该设备环境）。复刻时保持测试现状即可。

#### 该模块的消费方（交互点）

- §4.9 的 `DeviceFallback` 用 `InputDeviceKind.detect(name, 512, 48000)` 判断默认设备是否蓝牙。
- §7 录音编排用 `InputDeviceKind.detect(mic.name, 512, 48000)` 与 `sys.name` 判定设备类型。
- §6 音频管线（混音/VAD）用 `InputDeviceKind.detect(device.name, 512, sampleRate)` 选缓冲策略。

---

### 4.8 设备热插拔监控（AudioDeviceMonitor.swift）

对应原 `device_monitor.rs`。`AudioDeviceMonitor` 检测正在使用的设备断开/重连，并把事件以 `AsyncStream<DeviceEvent>` 暴露给上层（替代原 `mpsc::UnboundedReceiver` 通道 / Tauri `poll_audio_device_events` 命令，见 §1.6）。

> **实现策略升级**：原 Rust 版用「固定 2s 定时轮询设备列表」检测增删。Swift 版**主路径改用 Core Audio 事件监听**（`AudioObjectAddPropertyListenerBlock` 监听 `kAudioHardwarePropertyDevices` 设备增删、`kAudioHardwarePropertyDefaultInputDevice`/`DefaultOutputDevice` 默认切换），事件驱动、零轮询延迟。**但仍保留原轮询算法的语义**（`consecutiveMissing` 计数、`disconnectThreshold` 阈值、蓝牙宽限期、防抖），用于把"监听器触发的一次设备列表变化"折算成针对**正在监控的特定 mic/system 设备**的断连/重连判定——因为监听器只告诉你"设备集合变了"，具体哪个被监控设备掉了仍需对照计数。下文同时给出事件监听挂载与计数语义。

#### 对外类型

```swift
enum DeviceEvent: Sendable {
    case deviceDisconnected(deviceName: String, deviceType: DeviceMonitorType)
    case deviceReconnected(deviceName: String, deviceType: DeviceMonitorType)
    case deviceListChanged   // 设备总数变化（新增或移除）
    case defaultDeviceChanged(deviceType: DeviceMonitorType, newDeviceName: String?)  // 见下文 AirPods 切换
}

enum DeviceMonitorType: Sendable, Equatable {   // 业务层语义命名
    case microphone
    case systemAudio
}
```

> 新增 `defaultDeviceChanged`：原 Rust 轮询版不区分"默认设备切换"，但 Swift 用 Core Audio 监听天然能拿到默认输入/输出切换事件，AirPods 接入/断开会触发它，是热插拔重配（见下文输入格式重挂）的关键信号。它不替代原三事件，仅补充。

#### 内部状态 MonitoredDevice（私有）

```swift
private struct MonitoredDevice {
    var name: String
    var deviceType: DeviceMonitorType
    var consecutiveMissing: UInt32   // 连续缺失轮数/检查次数
    var isBluetooth: Bool

    init(name: String, deviceType: DeviceMonitorType)
    var disconnectThreshold: UInt32 { isBluetooth ? 3 : 2 }
    var reconnectInterval: Duration { isBluetooth ? .seconds(5) : .seconds(3) }  // 当前未驱动循环，保留
}
```

- `init(name:deviceType:)`：通过名字 `lowercased()` 包含 `"airpods"` / `"bluetooth"` / `"wireless"` 判定 `isBluetooth`（这是独立于 §4.7 的一个**更简单**的启发式，照抄原 `MonitoredDevice::new`）。
- `disconnectThreshold`：蓝牙返回 `3`（注释：3 个检查周期≈6-15 秒，给蓝牙更长宽限期，因为蓝牙会短暂掉线），非蓝牙返回 `2`（≈4-10 秒）。
- `reconnectInterval`：蓝牙 5s、有线 3s（原标 `#[allow(dead_code)]`，当前未实际驱动循环间隔，照抄保留）。

#### AudioDeviceMonitor 公共 API

```swift
final class AudioDeviceMonitor: @unchecked Sendable {
    // 暴露事件流（替代原 mpsc receiver）
    var deviceEvents: AsyncStream<DeviceEvent> { get }

    init()
    func startMonitoring(microphone: AudioDevice?, systemAudio: AudioDevice?) throws
    func stopMonitoring() async
}
```

- `init()`：建立 `AsyncStream<DeviceEvent>`（保存其 `continuation`），不挂监听器。
- `startMonitoring(microphone:systemAudio:)`：
  - 若已在监控（监听器已挂）→ `logger.warning` 并直接返回（不重复启动），对齐原"已有 handle 则 warn 返回 Ok"。
  - 把传入的 mic/system 转成 `MonitoredDevice` 列表；若两者都为 `nil`（列表为空）→ 抛错 `"No devices to monitor"`。
  - 用 `AudioObjectAddPropertyListenerBlock` 在 `kAudioObjectSystemObject` 上挂三个监听（block 投递到一个专用串行 `DispatchQueue`）：
    - `kAudioHardwarePropertyDevices`（设备增删）→ 触发 `reconcile()`（设备对账，见下）。
    - `kAudioHardwarePropertyDefaultInputDevice` → 发 `defaultDeviceChanged(.microphone, 新默认名)`。
    - `kAudioHardwarePropertyDefaultOutputDevice` → 发 `defaultDeviceChanged(.systemAudio, 新默认名)`。
- `stopMonitoring()`：用 `AudioObjectRemovePropertyListenerBlock` 卸载全部监听（block 引用须与挂载时同一个，保存它），并 `continuation.finish()`。
- 析构（`deinit`）：调用 `stopMonitoring` 的同步卸载部分，确保监听器不泄漏（对齐原 `Drop` 发停止信号）。

#### reconcile —— 设备对账（保留原 monitor_loop 计数语义）

每当 `kAudioHardwarePropertyDevices` 监听触发时调用一次（替代原固定 2s 轮询体内每轮的对账逻辑）。计数/阈值/防抖语义照抄原 `monitor_loop`：

```
current = availableDevices()  // 失败 → logger.error, 返回
若 current.count != lastDeviceCount:
   logger.debug + 发 DeviceEvent.deviceListChanged
lastDeviceCount = current.count
对每个 monitored（mic/system）:
   found = current 里有同名设备（d.name == monitored.name 精确相等）
   若 found:
      若之前 consecutiveMissing > 0 → 发 deviceReconnected(name, type), 重置 consecutiveMissing = 0
   否则:
      consecutiveMissing += 1
      当 consecutiveMissing == disconnectThreshold（只在恰好等于时触发一次, 用 == 非 >=）
         → logger.warning + 发 deviceDisconnected(name, type)
```

边界/已知点（照抄原实现）：

- `deviceListChanged` 只看**数量**变化，不看名字变化（同时增删一个不会触发）。
- 断连事件**仅在 `consecutiveMissing` 恰好等于阈值的那一轮**发一次（`==` 而非 `>=`），避免重复刷事件。
- 设备识别靠**名字精确相等**（`d.name == monitored.name`）。
- 原注释提到的「按缺失状态调整轮询间隔」算出了 `nextInterval` 但未真正应用——Swift 事件驱动版无轮询间隔，此逻辑自然消失（保留 `reconnectInterval` 定义但不使用，对齐原现状）。

> **去抖补充（防蓝牙抖动）**：Core Audio 在蓝牙设备切换时可能短时间内连发多次 `kAudioHardwarePropertyDevices` 通知。`reconcile` 应做**轻量去抖**：在专用串行队列上 `asyncAfter(deadline: .now() + 0.5)` 合并同一批通知（魔法常量 **500ms**，与 §4.10 系统音频检测的 debounce 同值），避免一次物理切换被对账多次。这对齐原章"给蓝牙更长宽限期/避免重复刷事件"的意图。

#### AirPods 切换 → AVAudioEngine 输入格式重挂（关键热插拔重配）

原 Rust 版热插拔只负责"发事件给上层提示"。Swift 版多一个**音频引擎层面的硬约束**需在本章点明（实现落在 §5 捕获层，本节定义契约）：**AirPods 等蓝牙设备接入/切换会改变 AVAudioEngine 输入节点的格式（采样率/通道）**，正在运行的 tap 会因格式不匹配而停止吐数据或崩溃。处理流程（照搬原"防抖/蓝牙抖动过滤"意图）：

```
监听到 defaultDeviceChanged(.microphone, _)（或 inputNode 格式变化）时：
1. 去抖 500ms（合并蓝牙切换抖动期内的多次回调）
2. removeTap(onBus: 0)                       // 摘掉旧格式的 tap
3. newFormat = inputNode.outputFormat(forBus: 0)   // 读新输入格式
4. engine.stop()
5. installTap(onBus: 0, bufferSize: 4096, format: newFormat) { ... }   // 按新格式重挂
6. engine.start()                            // 重启引擎
（installTap/start 抛 NSException，须用 ObjC try/catch 兜住，见 §5）
```

- 去抖窗口 **500ms** 照搬原蓝牙宽限/防抖思路：蓝牙切换瞬间格式可能反复横跳，等稳定后再重挂，避免频繁拆装 tap。
- 上层（§7 录音编排）收到 `deviceDisconnected`/`defaultDeviceChanged` 后决定是否提示用户、是否暂停录音等。

#### 消费方（交互点）

§7 录音编排在创建录音管理器时 `AudioDeviceMonitor()` 取得 monitor，并在确定 mic/system 设备后调用 `startMonitoring(microphone:systemAudio:)`，再 `for await event in monitor.deviceEvents { ... }` 消费。上层据 `DeviceEvent` 决定是否提示用户、是否切换设备、是否触发输入格式重挂。

---

### 4.9 蓝牙→内置设备回退策略（DeviceFallback.swift）

对应原 `fallback.rs`。为解决「蓝牙默认设备导致 Core Audio 采样率不稳定 → 混音不同步」，本模块在录音开始前**自动把蓝牙的默认麦克风回退到内置设备**（扬声器不回退，见关键设计点）。

```swift
struct DeviceFallback: Sendable {
    // 返回 (microphone, systemAudio)
    func safeRecordingDevices() throws -> (microphone: AudioDevice?, systemAudio: AudioDevice?)
}
```

算法（mic 与 speaker **独立评估**，照抄原 `get_safe_recording_devices_macos`）：

```
1. defaultMic     = try? defaultInputDevice()
   defaultSpeaker = try? defaultOutputDevice()
2. 处理麦克风:
     若有 defaultMic:
       kind = InputDeviceKind.detect(mic.name, 512, 48000)  // 占位 buffer/采样率, 主要靠名字+Core Audio
       若 kind.isBluetooth:
          logger.warning 蓝牙麦克风
          switch findBuiltinInputDevice():
             .some(builtin) → 用内置 mic（info: 一致采样率便于混音）
             nil            → logger.warning 后仍用蓝牙 mic（可能有同步问题）
       否则 → 用原 mic
     否则 → finalMic = nil（warning 无默认麦克风）
3. 处理扬声器/系统音频（关键差异——不回退）:
     若有 defaultSpeaker:
       kind = InputDeviceKind.detect(speaker.name, 512, 48000)
       若 kind.isBluetooth:
          【保留蓝牙扬声器】——因为 macOS 上 ScreenCaptureKit 捕获的是
          送往输出设备的“数字流”（蓝牙编码之前），音频实际正在从蓝牙播放，
          必须保留蓝牙为系统设备, ScreenCaptureKit 才能在“音频真正去的地方”捕到声音；
          若强行换内置扬声器, 内置没有音频 → 捕到静音。
       否则 → 用原 speaker
     否则 → finalSpeaker = nil（warning 系统音频不可录）
4. 汇总日志（四种组合: 都有/只 mic/只 speaker/都无）
5. 返回 (finalMic, finalSpeaker)
```

**关键设计点（复刻必须保留这个不对称行为）**：麦克风蓝牙会回退到内置；但扬声器即便是蓝牙**也不回退**，因为 ScreenCaptureKit 从「音频实际流向的输出设备」捕获，回退会导致捕到静音。

> 删除说明：原 `get_safe_recording_devices`（非 macOS 版，不做回退、直接返回默认对）已删——目标平台唯一为 macOS，只保留回退逻辑这一条路径。占位参数 `512, 48000` 照抄（detect 主要靠名字 + Core Audio 传输类型，缓冲参数仅占位）。

#### 消费方

§7 录音编排在自动选设备路径上调用 `DeviceFallback().safeRecordingDevices()` 来确定最终录音设备对。

---

### 4.10 系统音频活动检测（SystemAudioDetector.swift）

对应原 `system_detector.rs`。`SystemAudioDetector` 监听 macOS Core Audio 的「默认输出设备是否正在播放声音」属性，并在状态切换时回调通知上层（用于「系统是否有声音/哪些 App 在出声」的提示）。

> 这是 §1.6 中 `SystemAudioMonitor` / `start/stop/get_system_audio_monitoring_status` 的落地点。原 Rust 版用 cidre + `extern "C-unwind"` 裸 C 回调；Swift 版用 `AudioObjectAddPropertyListenerBlock`（block 形态，无需手动管理裸指针生命周期，比原版安全）。

#### 对外类型与回调

```swift
enum SystemAudioEvent: Sendable {
    case systemAudioStarted(apps: [String])  // 正在使用系统音频的 App 名称列表
    case systemAudioStopped
}

final class SystemAudioDetector: @unchecked Sendable {
    var events: AsyncStream<SystemAudioEvent> { get }   // 替代原 SystemAudioCallback 闭包
    init()
    func start()
    func stop()
}
```

> 替代说明：原 `SystemAudioCallback = Arc<dyn Fn(SystemAudioEvent)>` + `new_system_audio_callback` 工厂在 Swift 版用 `AsyncStream<SystemAudioEvent>` 暴露（与本章其它事件流一致，对齐 §2.1）。如上层需回调形态，自行 `for await` 转发即可。原 `BackgroundTask`（oneshot 停止通道 + JoinHandle 封装）→ Swift 用监听器挂/卸 + `continuation.finish()`，无需单独后台任务封装。

#### 监听的 Core Audio 属性（魔法常量，照抄）

```swift
// 设备是否正在某处出声
let deviceIsRunningSomewhere = AudioObjectPropertyAddress(
    mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,   // 原 DEVICE_IS_RUNNING_SOMEWHERE
    mScope:    kAudioObjectPropertyScopeGlobal,                // 原 GLOBAL
    mElement:  kAudioObjectPropertyElementMain                 // 原 MAIN
)
// 默认输出设备本身变更
let defaultOutputDeviceAddr = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultOutputDevice,      // 原 HW_DEFAULT_OUTPUT_DEVICE
    mScope:    kAudioObjectPropertyScopeGlobal,
    mElement:  kAudioObjectPropertyElementMain
)
```

#### 实现要点（行为描述，照搬原逻辑）

- 在专门的串行 `DispatchQueue`（替代原"专门 OS 线程"）上向 Core Audio 注册两个监听 block：
  - **deviceListener**：监听**当前默认输出设备**的 `kAudioDevicePropertyDeviceIsRunningSomewhere`（是否正在出声，读出的 `UInt32 != 0` 即活跃）。
  - **systemListener**：监听 `kAudioHardwarePropertyDefaultOutputDevice`（默认输出设备本身变更）。变更时：摘掉旧设备上的 deviceListener，对**新默认输出设备**重新挂 deviceListener。
- **防抖（debounce）**：持有 `debounceDuration = 500ms`（魔法常量照抄）与 `lastState`/`lastChangeTime`；`shouldTrigger(newState:)` 规则——
  - 状态未变（`newState == lastState`）→ 返回 `false`；
  - 距上次变更不足 500ms → 返回 `false`；
  - 否则记录新状态/时间并返回 `true`。
  避免抖动导致频繁回调。
- 状态切到「活跃」时，调用 `listSystemAudioUsingApps()` 收集正在出声的 App 名，发 `systemAudioStarted(apps:)`；切到「不活跃」发 `systemAudioStopped`。

#### listSystemAudioUsingApps —— 收集正在出声的 App 名

原 Rust 用 `ca::System::processes()` + `is_running_output()` + `cidre::ns::RunningApp::with_pid(pid)`。Swift 等价（裸 Core Audio + AppKit）：

```
1. processIDs = 对 kAudioObjectSystemObject 读 kAudioHardwarePropertyProcessObjectList 的数组（AudioObjectID 列表）
   （macOS 14.2+ 提供 audio process object 枚举；若该 API 不可用见下方降级）
2. 对每个 process object:
     running = 读 kAudioProcessPropertyIsRunningOutput（UInt32 != 0）  // 替代 is_running_output()
     若 running:
        pid = 读 kAudioProcessPropertyPID（pid_t）
        name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Process \(pid)"  // 替代 RunningApp::with_pid
        收集 name
3. 返回 [String]
```

- 取本地化名失败时回退为 `"Process \(pid)"`，照抄原 `"Process {pid}"` 文案。
- **降级路径（需 Xcode 实测确认）**：若目标 SDK 上 `kAudioHardwarePropertyProcessObjectList` / `kAudioProcessProperty*` 不可用，则退化为只发 `systemAudioStarted(apps: [])`（空列表，仍能表达"系统正在出声"），不阻塞主功能。此为待实测点。

> 安全性提升说明：原 Rust 的 `extern "C-unwind"` 裸 C 回调 + `Box::into_raw(...) as *mut ()` 裸指针 client_data 在 Swift 版**不需要**——`AudioObjectAddPropertyListenerBlock` 接受 Swift 闭包（block），由 ARC 管理生命周期，卸载时 `AudioObjectRemovePropertyListenerBlock` 传入同一 block 引用即可。复刻时务必保存挂载用的 block 引用以便精确卸载（block 须 `@escaping` 且与挂载时是同一实例）。

---

### 4.11 硬件能力检测与自适应转录配置（HardwareProfile.swift）

对应原 `hardware_detector.rs`。`HardwareProfile` 检测 CPU 核数、芯片/GPU、内存，归类为性能档位，据此生成自适应转录配置。结果进程内缓存。

> **重要语境（按用户要求强调）**：WhisperKit 已内置 `chunkingStrategy: .vad` + `concurrentWorkerCount`（macOS 默认 16）自管并发（见 §9），**不需要** `HardwareProfile` 来算 worker 数或 beam size。因此本节产出的 `HardwareProfile` 在 Swift 版主要用于：① **Parakeet（FluidAudio）/ Qwen3-ASR(MLX)** 等未内置并发管理的引擎的资源约束与 chunk 时长建议；② 通用资源约束判断（能否实时、内存预算）。原 `AdaptiveWhisperConfig` 的 `beam_size`/`temperature` 等 Whisper 专属参数在 WhisperKit 路径上**不直接消费**，但保留类型与档位映射以指导其它引擎与资源策略。

> 删除说明：原版 GPU 类型矩阵（`Cuda`/`Vulkan`/`OpenCL`）、`CUDA_PATH`/`VULKAN_SDK` 环境变量探测、Windows 特例固定配置、`MEMORY_GB` 环境变量读内存 **全部删除**——目标平台唯一为 Apple Silicon，GPU 恒为 Metal，内存/核数改用 `ProcessInfo`/`sysctl` 真实探测。

#### 类型定义

```swift
struct HardwareProfile: Sendable, Equatable {
    var cpuCores: UInt8
    var hasGPUAcceleration: Bool   // Apple Silicon 恒 true
    var gpuType: GPUType           // 恒 .metal
    var memoryGB: UInt8
    var performanceTier: PerformanceTier
}

enum GPUType: Sendable, Equatable {
    case none, metal               // 仅保留 none/metal（删除 cuda/vulkan/openCL）
}

enum PerformanceTier: Sendable, Equatable {
    case low, medium, high, ultra
}

struct AdaptiveTranscriptionConfig: Sendable {   // 原 AdaptiveWhisperConfig，更名以反映"非 Whisper 专用"
    var beamSize: Int
    var temperature: Float
    var useGPU: Bool
    var maxThreads: Int?
    var chunkSizePreference: ChunkSizePreference
}

enum ChunkSizePreference: Sendable, Equatable {
    case fast, balanced, quality
}
```

#### 缓存与检测入口

```swift
enum HardwareProfileCache {
    static let shared: HardwareProfile = HardwareProfile.detect()   // 进程内一次性缓存
}

extension HardwareProfile {
    static func detect() -> HardwareProfile   // 首次计算, 记 info 日志
}
```

用全局 `let`（Swift 全局常量天然惰性 + 线程安全一次初始化，等价原 `OnceLock`）缓存，首次记 info 日志。

#### 各项检测逻辑（改用 ProcessInfo/sysctl，魔法常量照抄）

- `detectCPUCores() -> UInt8`：`ProcessInfo.processInfo.activeProcessorCount`（或 `sysctl hw.perflevel0.physicalcpu` 取性能核数），夹到 `min(255)`，失败默认 `4`（照抄原默认值）。
  > 备注：原 `available_parallelism()` 对应 `activeProcessorCount`。若想区分 P 核/E 核以更精细指导 Parakeet 并发，可用 `sysctlbyname("hw.perflevel0.physicalcpu", ...)`（性能核数）——此为可选增强，基线用 `activeProcessorCount` 即可。
- `detectGPU() -> (Bool, GPUType)`：**Apple Silicon 恒返回 `(true, .metal)`**。原 `has_metal_support()` 判定 `ARCH == "aarch64"`，本项目目标即 arm64，可直接硬编码 `(true, .metal)`（或保留 `#if arch(arm64)` 判断，非 arm64 返回 `(false, .none)`，但实际不会走到）。
- `detectMemoryGB() -> UInt8`：`ProcessInfo.processInfo.physicalMemory`（字节）→ 除以 `1024*1024*1024` 取整为 GB，夹到 `min(255)`；探测失败默认 `8`（照抄原保守默认值，替代原 `MEMORY_GB` 环境变量读法）。
- `calculatePerformanceTier(cpuCores:gpuType:memoryGB:) -> PerformanceTier`（档位阈值照抄；因 gpuType 恒 `.metal`，实际只会走第一分支，但保留完整映射以防未来）：

```
.metal（≈原 Metal 或 Cuda 分支）:
   memory>=16 且 cores>=8 → .ultra, 否则 .high
.none:
   cores>=8 且 memory>=16 → .medium, 否则 .low
（原 Vulkan/OpenCL 分支已删）
```

#### 由档位生成转录配置 transcriptionConfig

```swift
func transcriptionConfig() -> AdaptiveTranscriptionConfig
```

按 `performanceTier` 映射（数值照抄原非-Windows 分支；Windows 特例已删）：

```
.ultra:  beamSize=5, temp=0.1, useGPU=hasGPUAcceleration, threads=min(cores,8), .quality
.high:   beamSize=3, temp=0.2, useGPU=hasGPUAcceleration, threads=min(cores,6), .balanced
.medium: beamSize=2, temp=0.3, useGPU=hasGPUAcceleration, threads=min(cores,4), .balanced
.low:    beamSize=1, temp=0.4, useGPU=false,              threads=2,             .fast
         // Low 档强制 CPU, 避免弱硬件上 GPU 开销反而拖慢
```

> 注意（按用户要求）：上述 `beamSize`/`temperature` 在 WhisperKit 路径上不消费（WhisperKit 自管解码），主要供 Parakeet/Qwen3-ASR 等引擎或资源约束参考。保留数值以维持行为契约完整。

#### 其它推荐参数方法

```swift
func recommendedChunkDurationMs() -> UInt32
func canHandleRealtime(sampleRate: UInt32, channels: UInt16) -> Bool
```

`recommendedChunkDurationMs`（按档位，单位毫秒，照抄）：

```
.ultra=25000, .high=20000, .medium=15000, .low=10000
```

`canHandleRealtime`：`dataRate = sampleRate * channels`，按档位上限判断（照抄）：

```
.ultra  → dataRate <= 192000
.high   → dataRate <= 96000
.medium → dataRate <= 48000
.low    → dataRate <= 22050
```

#### 单元测试锚点（照抄）

```
calculatePerformanceTier(2, .none, 4)   == .low
calculatePerformanceTier(8, .metal, 16) == .ultra
transcriptionConfig().beamSize ∈ [1,5]; temperature ∈ [0.0,1.0]
```

---

### 4.12 暴露给上层的服务方法（原 Tauri 命令落地）

本章 API 通过服务方法暴露（替代原 `lib.rs` 的 `get_audio_devices` / `trigger_microphone_permission` 两个 Tauri 命令）。对齐 §1.6 映射：

```swift
// 设备枚举 + 权限（§1.6「音频设备与权限」组）
struct AudioDeviceService: Sendable {
    func availableDevices() throws -> [AudioDevice]   // 原 get_audio_devices；错误日志文案 "Failed to list audio devices: {e}"
    func requestMicrophoneAccess() async -> Bool      // 原 trigger_microphone_permission；"Failed to trigger microphone permission: {e}"
    func resolve(_ device: AudioDevice) throws -> ResolvedDevice
}

// 默认/内置设备（DefaultDevices.swift 提供，AudioDeviceService 可转发或独立调用）
func defaultInputDevice() throws -> AudioDevice
func findBuiltinInputDevice() throws -> AudioDevice?
func defaultOutputDevice() throws -> AudioDevice
func findBuiltinOutputDevice() throws -> AudioDevice?

// 热插拔（§1.6「设备热插拔/蓝牙」组）
final class AudioDeviceMonitor { var deviceEvents: AsyncStream<DeviceEvent> { get } /* ... */ }

// 系统音频活动（§1.6「音频设备与权限」组 SystemAudioMonitor）
final class SystemAudioDetector { var events: AsyncStream<SystemAudioEvent> { get } /* ... */ }

// 蓝牙回退
struct DeviceFallback { func safeRecordingDevices() throws -> (microphone: AudioDevice?, systemAudio: AudioDevice?) }

// 硬件画像
let hardwareProfile = HardwareProfileCache.shared
```

> 序列化约定再次印证（§4.2）：`AudioDevice` 的 JSON 形态为 `{ name, deviceType }`，`deviceType` 必须是大写字符串 `"Input"`/`"Output"`，UI 设备选择视图按此过滤。原"前端 `invoke('get_audio_devices')`"在 Swift 版变为 `try service.availableDevices()`（同进程 async 调用，无 IPC，见 §1.2）。

> 删除说明：原 §7.12 的「把命令加入 `invoke_handler` 列表否则前端报『命令未注册』」约束在 Swift 单进程版**不存在**（无命令字符串、无 IPC 注册表，见 §1.6）。

---

### 4.13 跨章交互小结

- 本章产出的 `AudioDevice` / `DeviceType` 是设备的基础类型，被 §5（音频捕获）、§6（管线混音/VAD）、§7（录音编排）广泛引用。
- `InputDeviceKind`（§4.7）与 `calculateBufferTimeout` 被 §6 管线与 §7 录音编排用来按设备类型选自适应缓冲；`DeviceFallback.safeRecordingDevices()`（§4.9）被 §7 录音编排用来做蓝牙回退。
- `AudioDeviceMonitor`（§4.8）由 §7 录音编排在录音期间运行，断连/重连/默认切换事件供上层向用户提示、切换设备，或触发 AVAudioEngine 输入格式重挂（实现见 §5）。
- `SystemAudioDetector`（§4.10）的系统音频活动事件供录音 UI 提示"系统正在出声/哪些 App 在出声"。
- `HardwareProfile`（§4.11）产出的 `AdaptiveTranscriptionConfig` 与 chunk 时长，供 §9（Whisper，主要走 WhisperKit 内置并发，本配置仅参考）、§10（Parakeet）、§11（Qwen3-ASR）按硬件档位配置或约束资源。
- `LastAudioCapture`（§4.2）的时间戳供 §7 录音编排与崩溃恢复记录"最近一次捕获时间"。
