## 6. 音频管线：混音·VAD·电平监控

本章覆盖 `Audio/Pipeline/` 目录下负责「数字信号处理（DSP，Digital Signal Processing）」的一组类型。它们位于设备捕获（capture，见 §5）与录音保存 / 转录引擎（见 §7、§9）之间，承担三件事：

1. 把异步到达、采样率各异、分别来自麦克风与系统音频的原始 PCM（脉冲编码调制，未压缩的浮点采样）对齐、混成一路；
2. 对混音结果做 VAD（语音活动检测，Voice Activity Detection），只把「确实是人在说话」的语音段送给转录引擎，借此声称降低约 70% 的转录负载；
3. 计算电平（RMS / Peak）供 UI 实时显示，以及收集运行期诊断指标（缓冲大小、丢块、间隙等）。

**技术栈映射总览（本章把原 Rust DSP 换成 Swift 原生）**：原项目用 cpal 回调 + tokio `mpsc` 通道 + rubato 重采样 + silero-rs VAD + ebur128 响度归一化 + nnnoiseless 降噪 + ffmpeg 编码。Swift 版全部替换为：

- 设备回调与重采样在 §5（AVFoundation `AVAudioEngine` + `ScreenCaptureKit` + `AVAudioConverter`）完成，本章拿到的是**已 mono 化、已重采样**的 Float32 样本。
- 两路捕获 → 管线的通道用 Swift Concurrency 的 `AsyncStream<AudioChunk>`（替代 tokio `mpsc::UnboundedChannel`）；管线本体是一个 `actor AudioPipeline`（替代「单消费者 tokio 任务」）。
- DSP（RMS / 混音 / 增益 / 防削波）用 **Accelerate vDSP**（`vDSP_rmsqv` / `vDSP_vadd` / `vDSP_vsmul` / `vDSP_vclip`），替代逐样本 Rust 循环。
- VAD 用 **FluidAudio `VadManager`**（Silero CoreML/ANE，见 §4.2），替代 silero-rs；模型未就绪时退化为 vDSP RMS 能量门限 VAD。
- 响度归一化（EBU R128 / LUFS）用 vDSP 近似实现，或参考 SignalKit BS.1770（**非基线必需**，下文标注）。降噪（原 RNNoise/nnnoiseless）**默认关闭**，可选 DeepFilterNet3 CoreML（非基线必需）。
- 文件编码不再用 ffmpeg：落盘由 §7 用 `AVAudioFile` 原生完成。本章只产出混音后的 Float32 样本，不写文件。

> **删除说明（一句带过，不实现）**：跨平台分支（Windows/Linux）、ffmpeg 可执行文件定位/自动安装（原 `ffmpeg.rs`，AVFoundation 原生解码无需 ffmpeg）、cpal/rubato/silero-rs/ebur128/nnnoiseless/ringbuf 依赖、`async_logger.rs`（用 `os.Logger` 替代）、已废弃文件（`core-old`/`lib_old_complex` 等）均不复刻。`ffmpeg_mixer.rs` 的「带 ducking 的自适应混音器」保留为**离线/导入混音器**（用 vDSP），但**不接入实时管线**（实时仍用 `ProfessionalAudioMixer`，见 §6.6）。

本章涉及的 Swift 类型与职责一览（对应原 Rust 模块）：

```
Audio/Pipeline/
├── AudioPipeline.swift           # 核心：actor AudioPipeline(混音+VAD分发) + AudioPipelineManager(编排)  ← 原 pipeline.rs
├── AudioMixerRingBuffer.swift    # 环形缓冲对齐（600ms 窗）                                  ← 原 pipeline.rs 内部
├── ProfessionalAudioMixer.swift  # 实际使用的混音器（vDSP 相加 + 软限幅）                      ← 原 pipeline.rs 内部
├── DSP.swift                     # vDSP 工具箱：RMS/mono/混音/归一化/高通/limiter             ← 原 audio_processing.rs
├── VoiceActivityDetector.swift   # ContinuousVadProcessor：FluidAudio VadManager + RMS 兜底     ← 原 vad.rs
├── OfflineAudioMixer.swift       # 保留的自适应混音器（含 RMS ducking），离线/导入用，不接实时   ← 原 ffmpeg_mixer.rs
├── LevelMonitor.swift            # 电平监控（vDSP RMS→dB）+ SimpleLevelMonitor（伪造电平测 UI）  ← 原 level_monitor.rs / simple_level_monitor.rs
├── AudioBufferPool.swift         # Float32 缓冲复用（可选，ContiguousArray）                    ← 原 buffer_pool.rs
├── AudioDiagnostics.swift        # 设备能力/缓冲健康/混音器状态/性能汇总日志                     ← 原 diagnostics.rs
├── AudioMetricsBatcher.swift     # 指标批处理（不逐块打日志）                                   ← 原 batch_processor.rs
└── TranscriptPostProcessor.swift # 转录文本后处理（去重/去填充词/规范化标点）                    ← 原 post_processor.rs
```

> **重要前提（与复刻强相关的「现状真相」，照搬原项目）**：
> - **实时录音管线里真正使用的混音器是 `ProfessionalAudioMixer`**，它做的是「直接相加 + 比例软限幅」，**没有 ducking（压低系统音）**，尽管其文件注释里残留了「RMS-based ducking」字样。
> - `OfflineAudioMixer`（原 `ffmpeg_mixer.rs`）里那个带 RMS ducking 的混音器**不被实时管线调用**。复刻时把它作为「离线/导入混音器」保留，但不要接进 `AudioPipeline`。它还导出一个常量 `rnnoiseApplyEnabled`（原 `RNNOISE_APPLY_ENABLED`），被管线用于决定是否做降噪，默认 `false`。
> - 电平监控命令实际路由到 **`SimpleLevelMonitor`**，它发的是 `sin()` 伪造电平，仅用于驱动 UI。真实的 `LevelMonitor` 也要存在，但默认不接命令（接 `SimpleLevelMonitor`），保持与原项目一致。
> - 环形缓冲窗口注释写「50ms」，**实际常量是 600ms**（见 `AudioMixerRingBuffer.init` 里 `windowMs = 600.0`）。以代码为准。

### 6.1 双路并行管线总览

录音会话启动后，每个输入设备（麦克风、系统音频）各自由 §5 的捕获层产出 Float32 样本。§5 的捕获回调（`AVAudioEngine` tap / `SCStreamOutput`）已完成「mono 化 → 重采样到 48kHz」（用 `AVAudioConverter`），把得到的 `AudioChunk` 通过 `AudioPipelineManager` 暴露的 `AsyncStream<AudioChunk>.Continuation.yield(_:)` 投递进管线（替代原 cpal 回调 + `RecordingState::send_audio_chunk` + tokio `mpsc::UnboundedChannel`）。

通道的唯一消费者是 `actor AudioPipeline` 的 `run()` 方法（在一个 `Task` 里 `for await chunk in stream`）。它把两路 chunk 喂进 `AudioMixerRingBuffer` 对齐成等长窗口，用 `ProfessionalAudioMixer` 混成单路，然后**一份混音同时走两条下游路径**：

```
设备回调(mic)            设备回调(system)        ← §5 捕获层（AVAudioEngine tap / SCStream）
     │                        │
     ▼                        ▼
AVAudioConverter         AVAudioConverter        ← 单路：mono化 + 重采样48k（§5 完成）
     │                        │
     └──── AudioChunk (AsyncStream<AudioChunk>) ──┐
                                                  ▼
                                  actor AudioPipeline.run()  (单消费者：for await chunk in stream)
                                                  │
                                  AudioMixerRingBuffer (600ms 窗对齐)
                                                  │
                                  ProfessionalAudioMixer (vDSP 相加 + 软限幅)
                                                  │
                        ┌─────────────────────────┴─────────────────────────┐
                        ▼                                                     ▼
            转录路径 (VAD 过滤)                                       录音路径 (预混音)
            vad.process(mixedWithGain)                              recordingContinuation.yield(...)
             → 仅语音段 → transcriptionContinuation                  → 完整混音 → RecordingManager 落盘
             (16kHz, ≥800 samples)                                  (48kHz, AVAudioFile/CAF, 见 §7)
```

设计要点（复刻者必须保留的洞见）：
- **录音路径拿到的是「完整、连续」的混音**（不丢任何窗口），保证回放完整。
- **转录路径拿到的是「被 VAD 切出的语音段」**，静音/纯噪声不进入转录引擎，这就是「降低约 70% 负载」的来源。
- 两条路径共用同一份混音样本（`mixedWithGain`），录音路径用值拷贝（Swift `Array` 写时复制，`yield` 一份独立副本）；保证「你录到的」和「被转录的」声学内容一致。
- **原始单路音频不写入录音文件**（避免 echo / 重复录制），只有混音后的结果写文件。

数据类型 `AudioChunk`（定义在 §5/§7 的 `RecordingState` 相关类型里，本章引用即可，签名形态）：

```swift
struct AudioChunk: Sendable {
    var data: [Float]          // Float32 PCM（mono）
    var sampleRate: Int        // 48000（捕获/混音）或 16000（VAD 输出转录段）
    var timestamp: Double      // 全局录音相对时间戳（秒）
    var chunkID: UInt64        // 原子自增；UInt64.max-10..max 区间为 flush 哨兵
    var deviceType: DeviceType // .microphone | .system
}
enum DeviceType: Sendable { case microphone, system }
```

### 6.2 `AudioMixerRingBuffer`（环形缓冲对齐）

职责：把异步、变长到达的 mic / system 采样累积起来，按固定窗口切出等长片段供混音。是 `AudioPipeline` 的内部结构（`struct`，非 `Sendable` 跨界，由 actor 独占持有）。

Swift 用两个 `ContiguousArray<Float>` 当队列（替代 Rust `VecDeque<f32>`；从头部 drain 用 `removeFirst(_:)` 或维护一个 `head` 偏移索引避免 O(n) 搬移——实现细节自定，语义照搬）：

```swift
struct AudioMixerRingBuffer {
    var micBuffer: ContiguousArray<Float>        // 麦克风累积缓冲
    var systemBuffer: ContiguousArray<Float>     // 系统音频累积缓冲
    let windowSizeSamples: Int                   // 固定混音窗口样本数
    let maxBufferSize: Int                        // 安全上限（防溢出）
    private var sampleCounter: Int = 0           // 日志节流计数（替代原 static mut SAMPLE_COUNTER）
}
```

构造 `init(sampleRate: Int)` 的关键常量与算法（**照抄**）：
- `windowMs = 600.0`（注释说 50ms，实为 600ms，以代码为准）；`windowSizeSamples = sampleRate * 600 / 1000`（48kHz 下 = 28800 样本）。
- `maxBufferSize = windowSizeSamples * 8`（即 4800ms，注释里又写 400ms / 200ms，均不准；按 `*8` 计算即可）。把上限设这么大是为了容忍系统音频（尤其 macOS 音频路径）的抖动 + 处理延迟。
- 用 `reserveCapacity(maxBufferSize)` 预分配两个缓冲。

方法签名与行为（**照搬逻辑**）：

```swift
mutating func addSamples(_ deviceType: DeviceType, _ samples: [Float])
func canMix() -> Bool
mutating func extractWindow() -> (mic: [Float], system: [Float])?
```

- `addSamples`：按 `deviceType` 把样本 `append(contentsOf:)` 进对应缓冲；每累计 200 次调用（`sampleCounter` 自增取模）打一条缓冲状态 debug 日志（用 `os.Logger` 替代原 `unsafe static mut` 计数）。**溢出处理**：若任一缓冲长度超过 `maxBufferSize`，先 `logger.warning`（mic）/ `logger.error`（system，消息含 "THIS CAUSES DISTORTION!"），再 `while count > maxBufferSize { removeFirst() }` 循环丢弃最旧样本（实现上一次性 `removeFirst(count - maxBufferSize)` 等价更高效）。
- `canMix`：**只要 mic 或 system 任一缓冲达到 `windowSizeSamples` 就返回 true**（逻辑或，不是与）。这意味着即使只有一路有数据也会触发混音（另一路靠零填充）。
- `extractWindow`：对 mic、sys 各执行同一套「取窗或零填充」逻辑——
  1. 若该缓冲 ≥ 窗口大小：取出前 `windowSizeSamples` 个样本（`Array(prefix(windowSizeSamples))` 后 `removeFirst(windowSizeSamples)`）；
  2. 若有数据但不足：取出全部，再用**零（静音）填充**到窗口长度（`Array(buf) + [Float](repeating: 0, count: windowSizeSamples - buf.count)`，清空原缓冲）；
  3. 若为空：返回 `[Float](repeating: 0, count: windowSizeSamples)`（整窗静音）。
  - 注释强调：**用零填充而非「last-sample-hold（保持最后一个采样）」**，因为零填充在 48kHz 下不可闻，能避免「重复伪影 / repetition artifacts」。
  - 返回值的判定与 `canMix` 配合：`canMix() == false` 时不调用 `extractWindow`；调用时至少一路有满窗数据。

### 6.3 `ProfessionalAudioMixer`（实际使用的混音器）

这是一个**零字段**结构 `struct ProfessionalAudioMixer { init(sampleRate: Int) {} }`，不存任何状态（构造参数被忽略，对齐原 `fn new(_sample_rate: u32)`）。

核心方法：

```swift
func mixWindow(_ micWindow: [Float], _ sysWindow: [Float]) -> [Float]
```

算法（**用 vDSP 向量化，等价原逐样本循环**）：

```
maxLen = max(micWindow.count, sysWindow.count)
// 两路补零到 maxLen（短的一路用 0 填充）
micPadded = micWindow padded to maxLen with 0.0
sysPadded = sysWindow padded to maxLen with 0.0
// sys_scaled = sys * 1.0（注释说 70%/0.7，代码实为 *1.0 不缩放）
// 直接相加，无 ducking：
sum = micPadded + sysPadded            // vDSP_vadd(micPadded, 1, sysPadded, 1, &sum, 1, maxLen)
// 比例软限幅（soft scaling）：和超过 ±1.0 时按比例缩回，避免硬削波（hard clip）的 "radio breaks" 失真
// 逐样本：mixed = if abs(sum) > 1.0 { sum / abs(sum) }（等价于把样本钳到 ±1.0，保留符号）else { sum }
mixed = vDSP_vclip(sum, low: -1.0, high: 1.0)   // 钳到 [-1,1]，与「abs>1 时 sum/abs(sum)」数学等价
return mixed
```

要点 / 魔法常量（**照搬**）：
- `sysScaled = sys * 1.0`：系统音不缩放（注释里残留 0.7 的说法不成立，实现就是不乘）。原 `_mic_scaled = mic * 0.8` 计算了但**未使用**（标注「Reserved for future」）——Swift 版可直接省略此死代码，仅在注释保留说明。
- **无 ducking**：mic 与 sys 等权相加。麦克风此前已被响度归一化到 -23 LUFS（见 §6.4 `LoudnessNormalizer`），系统音保持自然电平，故不再做 RMS 压制。
- 软限幅：`abs(sum) > 1.0` 时把单样本钳到 ±1（保号），否则原样保留。用 `vDSP_vclip(_:_:&low,&high,_:_:_:)` 把整段钳到 `[-1.0, 1.0]`——这与「`sum / abs(sum)`，仅在 `abs > 1` 触发」逐样本完全等价（`sum/abs(sum)` 在 `|sum|>1` 时即 `±1`，`|sum|≤1` 时 `vclip` 不改）。

> 实现提示：`vDSP_vadd`/`vDSP_vclip` 接 `UnsafePointer<Float>`；用 `withUnsafeBufferPointer`/`withUnsafeMutableBufferPointer` 取指针。补零可先分配 `maxLen` 的目标数组并把短路拷进去。

### 6.4 `DSP.swift`（vDSP 工具箱）

纯函数 + 几个有状态处理器，被 `AudioPipeline`、`LevelMonitor`、§7 录音保存、§8 导入/重转录共用。对应原 `audio_processing.rs`，但**重采样、mono 化、文件写出已移交 §5/§7 的 AVFoundation**，本章只保留实时 DSP 与归一化/降噪/滤波处理器。

公开自由函数（签名形态）：

```swift
enum DSP {
    static func rms(_ samples: [Float]) -> Float            // vDSP_rmsqv
    static func peak(_ samples: [Float]) -> Float           // vDSP_maxmgv（取绝对值最大）
    static func mix(_ a: [Float], _ b: [Float]) -> [Float]  // vDSP_vadd（等长相加）
    static func gain(_ samples: [Float], _ scalar: Float) -> [Float]   // vDSP_vsmul（标量乘）
    static func clip(_ samples: [Float], low: Float, high: Float) -> [Float]  // vDSP_vclip
    static func normalizeV2(_ audio: [Float]) -> [Float]    // 静态 RMS+Peak 归一化（工具函数，实时不走）
}
```

关键算法 / 常量（**照搬**）：
- `rms`：`vDSP_rmsqv(ptr, 1, &result, count)` 直接得 `sqrt(mean(x²))`。
- `peak`：`vDSP_maxmgv(ptr, 1, &result, count)` 得 `max(|x|)`（带符号取绝对值最大幅度）。
- `mix`：等长两路相加，`vDSP_vadd(a, 1, b, 1, &out, 1, n)`。不等长时由调用方先补零（见 §6.3）。
- `gain`：`vDSP_vsmul(ptr, 1, &scalar, &out, 1, n)`，用于 ducking 增益/统一增益。
- `clip`：`vDSP_vclip(ptr, 1, &low, &high, &out, 1, n)`，硬限幅/防削波。
- `normalizeV2`：静态 RMS+Peak 归一化。`targetRMS = 0.9`，`targetPeak = 0.95`，`minScaling = 1.5`（对很安静的音频强制至少 1.5x 增益）；`rmsScaling = targetRMS / rms`，`peakScaling = targetPeak / peak`，缩放因子取 `max(min(rmsScaling, peakScaling), minScaling)`；输出在 ±0.95 处软削波（超出部分按 0.05 斜率压缩）。注：这是工具函数，**实时管线没走它**（实时走的是 `LoudnessNormalizer`）。
- 原 `spectral_subtraction`（基于 realfft 的谱减降噪，`windowSize = 1600` 即 16kHz 下 100ms，增益 `g = sqrt(max(0, 1 - d/|Y|²))`）**非基线必需**：若实现降噪走 DeepFilterNet3 CoreML，此谱减函数可省略；若保留作工具，用 `vDSP` 的 FFT（`vDSP.FFT` / `vDSP_fft_zrip`）实现，常量照搬。
- 原 `average_noise_spectrum`、`sanitize_filename`、`create_meeting_folder`、`audio_to_mono`、`resample` / `resample_audio`、`write_audio_to_file*` / `write_transcript_to_file` / `write_transcript_json_to_file` 在 Swift 版**不在本章**：mono 化/重采样在 §5（`AVAudioConverter`），文件名净化/会议文件夹创建/文件写出在 §7（`AVAudioFile` + `FileManager`）。其中 transcript JSON 的结构（导出契约）由 §7 维护，形如：

```json
{
  "version": "1.0",
  "recording_duration": 0.0,
  "audio_file": "<filename>",
  "sample_rate": 48000,
  "created_at": "<RFC3339 时间>",
  "meeting_name": "<可空>",
  "segments": []
}
```

有状态处理器（供 §5 麦克风增强链 / 本章管线使用；麦克风路在 §5 捕获后、入管线前应用，顺序固定，**照搬原顺序**：高通 → 降噪(可选) → 归一化）：

**1. `TruePeakLimiter`（10ms 前瞻限幅器）**

```swift
struct TruePeakLimiter {
    init(sampleRate: Int)
    mutating func process(_ samples: [Float]) -> [Float]
}
```
- `lookaheadMS = 10`；`lookaheadSamples = max(1, sampleRate * 10 / 1000)`。环形 `buffer` + `gainReduction` 数组；每样本若 `abs(x) > limit` 记录 `reduction = limit / abs(x)`，输出延迟一个前瞻位置的样本乘以其对应增益缩减。look-ahead limiter 可参考 SignalKit 实现（非必需精确复刻，常量照搬）。

**2. `LoudnessNormalizer`（EBU R128 响度归一化，有状态、累积）**

```swift
struct LoudnessNormalizer {
    init(channels: Int, sampleRate: Int)
    mutating func normalizeLoudness(_ samples: [Float]) -> [Float]
}
```
- 常量（**照搬**）：`targetLUFS = -23.0`（广播标准），`truePeakLimit = pow(10, -1.0/20)`（即 -1 dBTP），`analyzeChunkSize = 512`。
- 原 Rust 用 ebur128 crate 的门控 LUFS（`Mode::I | Mode::TRUE_PEAK`）。Swift 版**无现成 ebur128 包**，两种落地（**非基线必需**，二选一）：
  - **(a) vDSP 近似**：用 K-weighting 滤波（两级 IIR：高频搁架 + 高通）+ 块 RMS 积分近似积分响度（integrated loudness）。逐样本累积进 `loudnessBuffer`，每满 512 样本算一次当前响度（dB）；若有限且 `< 0`，更新 `gainDB = targetLUFS - currentLUFS`，`gainLinear = pow(10, gainDB/20)`；每样本 `amplified = sample * gainLinear` 后过 `TruePeakLimiter` 防削波。
  - **(b) 参考 SignalKit BS.1770**：若引入 SignalKit（**非基线依赖，需用户确认**），用其 BS.1770 响度测量。
- 若两者都不实现，可退化为 `DSP.normalizeV2` 的静态 RMS+Peak 归一化（精度略降，行为可接受）；本字段在签名上保留，便于后续接入。LUFS = Loudness Units relative to Full Scale（相对满量程的响度单位）。

**3. 降噪 `NoiseSuppressor`（可选，默认关闭）**

```swift
struct NoiseSuppressor {                       // 仅当 rnnoiseApplyEnabled == true 时创建
    init(sampleRate: Int) throws               // 须 48000
    mutating func process(_ samples: [Float]) -> [Float]
    func bufferedSamples() -> Int
    mutating func flush() -> [Float]
}
```
- 原 Rust 用 nnnoiseless（RNNoise），`frameSize = 480`（48kHz 下 10ms），按整帧处理，不足帧留到下次。**Swift 版默认不实现降噪**（`rnnoiseApplyEnabled = false`，转录引擎自带噪声鲁棒性）。若实现，用 **DeepFilterNet3 CoreML**（非基线必需），保留同样的「按帧/留余」缓冲语义与 `flush` 行为（残余零填充到一帧处理后只截取原长度返回）。
- `bufferedSamples`/`flush` 接口保留：管线每 100 块检查 `bufferedSamples() > 1000` 警告「延迟堆积」，长度差 > 50 警告（见 §6.5 增强链监控）。

**4. `HighPassFilter`（一阶 IIR 高通，去隆隆）**

```swift
struct HighPassFilter {
    init(sampleRate: Int, cutoffHz: Float)     // 实时麦克风路用 (48000, 80.0)
    mutating func process(_ samples: [Float]) -> [Float]
    mutating func reset()
}
```
- 系数（**照搬**）：`rc = 1 / (2 * .pi * cutoffHz)`，`dt = 1 / sampleRate`，`alpha = rc / (rc + dt)`。差分方程 `y[n] = alpha * (y[n-1] + x[n] - x[n-1])`。实时管线用 80Hz 截止（`HighPassFilter(sampleRate: 48000, cutoffHz: 80.0)`），去 <80Hz 隆隆声。逐样本递归，无法 vDSP 向量化（状态依赖），直接 Swift 循环。

> 麦克风增强链装配位置：原项目在 `AudioCapture::process_audio_data`（单路）里按「高通 → 降噪(可选) → 归一化」处理麦克风。Swift 版把这条增强链放在 §5 捕获回调（拿到 mono+48k 样本后、`yield` 进管线前）应用，**仅对麦克风**（系统音被视为「已干净」，不增强）。本章 `DSP.swift` 提供这三个处理器类型，§5 持有 mic 路的实例并调用。处理顺序、每 100/200 块的诊断日志、增益「在混音之后才加」（避免放大系统音串扰 bleed-through）等规则照搬。

### 6.5 `AudioPipeline`（混音 + VAD 分发，actor 单消费者）

对应原 `pipeline.rs::AudioPipeline`。Rust 版是「单消费者 tokio 任务」，Swift 版用 `actor` 独占可变状态 + 一个 `Task` 跑 `run()`（`for await chunk in stream`）。

```swift
actor AudioPipeline {
    private var ringBuffer: AudioMixerRingBuffer
    private let mixer: ProfessionalAudioMixer
    private let vad: VoiceActivityDetector
    private let sampleRate: Int
    private var chunkIDCounter: UInt64 = 0
    private var processedChunks: UInt64 = 0
    private var lastSummaryTime: ContinuousClock.Instant
    private var metricsBatcher: AudioMetricsBatcher?

    // 入口：捕获 → 管线
    private let inputStream: AsyncStream<AudioChunk>
    // 出口：转录路径
    private let transcriptionContinuation: AsyncStream<AudioChunk>.Continuation
    // 出口：录音路径（由 manager 在 start 时注入；nil 表示尚未接通）
    private var recordingContinuation: AsyncStream<AudioChunk>.Continuation?
}
```

构造（对齐原 `AudioPipeline::new`，去掉被忽略/仅日志的形参语义）：

```swift
init(
    inputStream: AsyncStream<AudioChunk>,
    transcriptionContinuation: AsyncStream<AudioChunk>.Continuation,
    sampleRate: Int,
    targetChunkDurationMs: Int,            // 被忽略（VAD 控制切分）
    micDeviceName: String,                 // 仅用于日志（自适应缓冲预留）
    micDeviceKind: InputDeviceKind,        // 仅日志
    systemDeviceName: String,              // 仅日志
    systemDeviceKind: InputDeviceKind      // 仅日志
) async throws
```
- **VAD redemption time（赎回时间，桥接自然停顿的窗口）**：`let redemptionTime = 400`（注释提到 macOS 曾用 900ms、Windows 400ms，但现统一 400ms，无平台分支）。用它构造 `VoiceActivityDetector(sampleRate: sampleRate, redemptionTimeMs: redemptionTime)`，失败则 `throw`（原 Rust 是 `panic!`，Swift 改为 throwing init，由 manager 处理）。
- `targetChunkDurationMs` 形参被显式忽略，因为切分完全由 VAD 决定，不再做基于时间的累积。
- 设备名/类型仅用于日志，为「未来自适应缓冲」预留。
- 初始化 `metricsBatcher = AudioMetricsBatcher()`；`recordingContinuation` 初始为 `nil`，由 manager 在 `start` 时注入（`func attachRecordingSink(_:)`）。

主循环 `func run() async`（伪代码，**照搬逻辑与所有边界**）：

```
for await chunk in inputStream {
    if chunk.chunkID >= UInt64.max - 10 {        // flush 哨兵（见 §6.7）
        flushRemainingAudio()
        continue
    }
    processedChunks += 1
    metricsBatcher?.addMetric(chunkID: chunk.chunkID, sampleCount: chunk.data.count,
                              durationMs: ..., averageLevel: ...)   // 收集指标，不逐块打日志
    每 200 块或每 60s：打一条汇总 debug 日志（用 lastSummaryTime 节流；release 可降级为 trace）
    // STEP1: 入环形缓冲
    ringBuffer.addSamples(chunk.deviceType, chunk.data)
    // STEP2: 有足够数据就反复混音
    while ringBuffer.canMix() {
        guard let (micWin, sysWin) = ringBuffer.extractWindow() else { break }
        let mixedClean = mixer.mixWindow(micWin, sysWin)
        let mixedWithGain = mixedClean           // 不再额外加增益（归一化已到 -23 LUFS）
        // STEP3: 转录路径 — VAD
        for segment in try await vad.process(mixedWithGain) {
            if segment.samples.count >= 800 {     // 16kHz 下 50ms 下限
                transcriptionContinuation.yield(AudioChunk(
                    data: segment.samples, sampleRate: 16000,
                    timestamp: segment.startTimestampMs / 1000,
                    chunkID: chunkIDCounter, deviceType: .microphone))
                chunkIDCounter += 1
            } else {
                logger.debug("drop short segment …")
            }
        }
        // STEP4: 录音路径 — 完整混音
        recordingContinuation?.yield(AudioChunk(
            data: mixedWithGain, sampleRate: sampleRate,    // 48kHz，值拷贝
            timestamp: chunk.timestamp, chunkID: chunkIDCounter,
            deviceType: .microphone))
    }
}
// 通道关闭（inputStream 结束）→ 正常结束。收尾：
flushRemainingAudio()
```

关键设计 / 边界（**照搬，这些是原项目踩坑后的修复**）：
- **循环条件是「stream 是否结束」而非「是否仍在录音」**：原项目记录这是一处重要修复。早先用 `while state.is_recording()` 会在停止录音时提前退出，丢掉 flush 信号和管线里残留的 chunk，导致会议「过早完成」。Swift 版 `for await chunk in inputStream` 天然「只要还能收就处理」，对应原修复后的语义（不要把 `isRecording` 当循环条件）。
- 原 Rust 用 `timeout(50ms, receiver.recv())`：超时（无数据）就 `continue`（不做时间累积，VAD 负责切分）。Swift `AsyncStream` 的 `for await` 不需要显式 50ms 超时——无数据时自然挂起等待，等价于「无累积」语义。50ms 仅是原实现的轮询粒度，Swift 版可省。
- 转录段与录音段都把 `deviceType` 标成 `.microphone`（语义上是「混音结果」）；转录段固定 `sampleRate: 16000`（VAD 输出已是 16kHz），录音段用 `self.sampleRate`（48kHz）。
- **最短段阈值 800 样本**（16kHz 下 = 50ms），注释「matches Parakeet capability」。短于此的语音段被丢弃，避免转录引擎因过短输入产生幻觉/拒绝。
- 退出前必 `flushRemainingAudio()`，把 VAD 里残留的语音段冲出。

`func flushRemainingAudio()`（**照搬**）：调用 `vad.flush()`，对返回的每个段同样做 `count >= 800` 过滤后 `transcriptionContinuation.yield(...)`（`sampleRate: 16000`，`deviceType: .microphone`）。

### 6.6 `AudioPipelineManager`（编排者）

对应原 `pipeline.rs::AudioPipelineManager`。负责建通道、起任务、停任务、flush。Rust 暴露 `JoinHandle` + sender；Swift 用 `Task` 句柄 + `AsyncStream.Continuation`。

```swift
final class AudioPipelineManager: Sendable {     // 或 actor，视持有方而定
    private var pipelineTask: Task<Void, Never>?
    private var inputContinuation: AsyncStream<AudioChunk>.Continuation?

    init()

    func start(
        transcriptionContinuation: AsyncStream<AudioChunk>.Continuation,
        targetChunkDurationMs: Int,
        sampleRate: Int,
        recordingContinuation: AsyncStream<AudioChunk>.Continuation?,   // 录音路径出口
        micDeviceName: String, micDeviceKind: InputDeviceKind,
        systemDeviceName: String, systemDeviceKind: InputDeviceKind
    ) async throws -> AsyncStream<AudioChunk>.Continuation   // 返回「捕获→管线」的入口 continuation

    func stop() async
    func forceFlushAndStop() async
}
```
- `start`（对齐原逻辑）：用 `AsyncStream<AudioChunk>.makeStream()` 建立「捕获 → 管线」通道，拿到 `(stream, continuation)`；把 `continuation` 存入 `inputContinuation` 并**返回给调用方**（§5 捕获层用它 `yield` 投递每个 chunk，等价原 `state.set_audio_sender(...)`）；构造 `AudioPipeline(inputStream: stream, transcriptionContinuation:, sampleRate:, ...)`，调 `pipeline.attachRecordingSink(recordingContinuation)`；`pipelineTask = Task { await pipeline.run() }`。
- `stop`：`inputContinuation?.finish()`（结束 stream → `run()` 的 `for await` 退出，对齐原「drop 发送端 → `Ok(None)` 退出」）；`await pipelineTask?.value`。
- `forceFlushAndStop`（注释：消除 30+ 秒关机延迟，**照搬哨兵序列**）：先 `yield` 一个「flush 哨兵 chunk」（`data: []`，`chunkID: UInt64.max`，`sampleRate: 16000`），等 20ms，再补发 3 个（`chunkID = UInt64.max - i`，i=0..<3），等 10ms，最后调 `stop()`。`run()` 里靠 `chunk.chunkID >= UInt64.max - 10` 识别这些哨兵并触发 `flushRemainingAudio`。多次发送是为可靠地命中。（等待用 `try? await Task.sleep(for: .milliseconds(20))` / `.milliseconds(10))`。）

装配关系：本类对外暴露的就是 `AudioPipelineManager`（`AudioPipeline` / `AudioMixerRingBuffer` / `ProfessionalAudioMixer` 为模块内部类型，由 §5 捕获与 §7 录音保存通过 manager 间接使用）。原 `perf_debug!`/`perf_trace!` 条件宏（debug 展开、release 空）在 Swift 版用 `os.Logger` 的 `.debug`/`.trace` 级别替代（release 下这些级别默认不持久化，等价零开销）。

### 6.7 哨兵 flush 协议（force-flush 细节）

照搬原项目的「flush 哨兵」机制，保证停止录音时 VAD 内残留语音段被冲出、且管线快速退出：
- 哨兵 chunk 特征：`chunkID >= UInt64.max - 10`（即落在 `[UInt64.max-10, UInt64.max]` 区间），`data` 为空。
- `forceFlushAndStop` 共发 4 个哨兵（1 个 `max` + 3 个 `max-0/1/2`），分两批，中间各 sleep，确保至少一个被 `run()` 的 `for await` 收到并命中 `flushRemainingAudio`。
- `run()` 收到哨兵：`flushRemainingAudio()` 后 `continue`（不入环形缓冲、不混音）。

### 6.8 `VoiceActivityDetector`（连续语音活动检测）

对应原 `vad.rs::ContinuousVadProcessor`。底层从 silero-rs **换成 FluidAudio `VadManager`**（Silero CoreML/ANE，见 §4.2）。Silero VAD **强制 16kHz**。包成 `actor`（FluidAudio 引擎实例非 Sendable，串行访问）。

数据类型（照搬字段）：

```swift
struct SpeechSegment: Sendable {
    var samples: [Float]
    var startTimestampMs: Double
    var endTimestampMs: Double
    var confidence: Float
}
```

核心结构与方法：

```swift
actor VoiceActivityDetector {
    init(sampleRate inputSampleRate: Int, redemptionTimeMs: Int) async throws
    func process(_ samples: [Float]) async throws -> [SpeechSegment]
    func flush() async throws -> [SpeechSegment]
}
```

**FluidAudio VadManager 映射（核心改写）**：
- 原 silero-rs 用 `VadConfig{ sample_rate, positive_speech_threshold, negative_speech_threshold, redemption_time, pre_speech_pad, post_speech_pad, min_speech_time }` + `VadSession` 流式状态机，返回 `VadTransition{ SpeechStart, SpeechEnd }`。
- FluidAudio 的 `VadManager` API（§4.2）：`let vad = try await VadManager(config: VadConfig(defaultThreshold: 0.75)); var state = await vad.makeStreamState(); let r = try await vad.processStreamingChunk(chunk16kMonoF32_512samples, state: state)`，**块大小 512 样本（32ms @ 16kHz）**。离线用 `segmentSpeech(_:)`。
- 由于 FluidAudio 的流式 API 形态与 silero-rs 的「transition 事件」不同，**Swift 版自己维护进入/退出语音的状态机**（用 FluidAudio 每块返回的语音概率/判定 + 下面的阈值与连续帧计数），产出与原项目一致的 `SpeechSegment`。FluidAudio 的块是 **512 样本 / 32ms**（原 silero-rs 是 480 样本 / 30ms）——这是底层模型差异，照 FluidAudio 的 512 走；其余段长/阈值/补白逻辑照搬原状态机。

`init` 的 VAD 配置（魔法常量，**照搬**；映射到 Swift 状态机参数）：
- `vadSampleRate = 16000`；FluidAudio `VadConfig` 的 `sampleRate` 固定 16000。
- `positiveSpeechThreshold = 0.50`（进入语音的阈值，利于连续语音）。
- `negativeSpeechThreshold = 0.35`（退出语音阈值，允许自然停顿）。
- `redemptionTimeMs`（由调用方传入，实时管线为 400ms）：进入「疑似结束」后，需连续静音超过 `redemptionTimeMs` 才真正结束语音段（桥接句间停顿，避免把 5 秒话切成一堆 40ms 碎片）。按 512 样本/块换算成「连续静音帧数」`redemptionFrames = ceil(redemptionTimeMs / 32)`。
- `preSpeechPad = 300ms`（语音前补白，保留上下文）。
- `postSpeechPad = 400ms`（语音后补白）。
- `minSpeechTime = 250ms`（最短语音段，防止 40ms 碎片，确保段够长不被转录引擎拒）。
- VAD 处理块 `vadChunkSize = 512 样本`（32ms @ 16kHz；原 silero-rs 为 480/30ms，FluidAudio 为 512/32ms）。

`process` 流程（**照搬**）：
1. 若 `sampleRate == 16000` 直接用，否则 `resampleTo16k`（见下）；
2. 把结果追加进内部 `buffer`；
3. `while buffer.count >= vadChunkSize(512)`：取一块（前 512 样本）→ 喂 `vad.processStreamingChunk(chunk, state:)` → 更新状态机 → 把已完成的 `SpeechSegment` 收集返回。

状态机逻辑（用 FluidAudio 每块判定 + 上述阈值/帧计数，替代 silero-rs 的 transition 事件；**照搬语义**）：
- 维护 `inSpeech: Bool`、`currentSpeech: [Float]`、`processedSamples: Int`（16kHz 计数）、`speechStartSample: Int`、`silenceFrameRun: Int`（连续静音帧计数）、`lastLoggedState`（只在状态切换时打日志，降噪日志）。
- 每块得到语音概率 `p`（FluidAudio 返回；若只给二值，则用其判定 + 概率近似）：
  - 当 `!inSpeech` 且 `p >= positiveSpeechThreshold`：`inSpeech = true`，`speechStartSample = processedSamples - preSpeechPad样本数`（夹到 ≥0，保留前补白），清空 `currentSpeech`，`silenceFrameRun = 0`。
  - 当 `inSpeech`：把本块 `append` 进 `currentSpeech`。若 `p < negativeSpeechThreshold`：`silenceFrameRun += 1`；否则 `silenceFrameRun = 0`。当 `silenceFrameRun >= redemptionFrames`：结束语音段——若段时长 `≥ minSpeechTime`，按 `speechStartSample`/`processedSamples`（加 `postSpeechPad`）换算时间戳，压入 `SpeechSegment{ confidence: 0.9 }`；否则丢弃（太短）。`inSpeech = false`，清 `currentSpeech`。
- `currentSpeech` 超过 1,000,000 样本（约 62 秒）打内存警告。
- `processedSamples += 512`（每块）。

`resampleTo16k`（**自实现的轻量降采样**，对齐原 vad.rs 的「非 rubato 简单实现」；Swift 版用 `AVAudioConverter` 或下述简单法）：
- 优先用 §5 的 `AVAudioConverter`（48k→16k mono）一致重采样。若在纯样本数组层做：`ratio = inputRate / 16000`，`outputLen = count / ratio`；先过一个**简单移动平均低通**抗混叠（`cutoffFreq = 0.4` 归一化频率，滤波窗大小钳在 `[1, 5]`），再做**线性插值**降采样。原注释承认这是「基础」抗混叠。
- 实践建议：实时管线里送进 VAD 的 `mixedWithGain` 是 48kHz，先用 `AVAudioConverter` 转 16k 再喂 VAD，质量更好，行为等价。

`flush`（**照搬**）：处理 buffer 残余（不足 512 则零填充到一块跑完）；若仍 `inSpeech` 强制结束当前语音，按 `processedSamples`/`speechStartSample`（均为 16kHz 计数）换算时间戳，压入 `confidence: 0.8` 的段；最后返回全部段。

**RMS 能量 VAD 兜底（模型未就绪时的退化路径）**：
- 当 FluidAudio VAD 模型未下载/未加载就绪时（`init` 抛错或模型缺失），`VoiceActivityDetector` 退化为 **vDSP RMS 能量门限 VAD**：对每个 512 样本块算 `DSP.rms(chunk)`，`p ≈ rms`，用同一套 `positiveSpeechThreshold`/`negativeSpeechThreshold`（注意此时阈值语义从「概率」变「RMS 幅度」，需另设能量阈值，建议 `energyEnter = 0.02`、`energyExit = 0.01`，作为兜底近似；魔法常量可调）。段长/补白/redemption 逻辑不变。退化路径保证「无模型也能粗筛静音」，不阻塞录音/转录。

模块级辅助函数（供 §8 导入/重转录的批量场景，**照搬常量**）：

```swift
extension VoiceActivityDetector {
    // 大文件分块批处理；progress 回调返 false 取消
    static func speechChunks(_ samplesMono16k: [Float], redemptionTimeMs: Int) async throws -> [SpeechSegment]
    static func speechChunks(_ samplesMono16k: [Float], redemptionTimeMs: Int,
                             progress: @Sendable (Int /*0..100*/, Int /*segments*/) -> Bool) async throws -> [SpeechSegment]
    static func extractSpeech16k(_ samplesMono16k: [Float]) async throws -> [Float]   // 旧接口，实时管线未用
}
```
- `extractSpeech16k`：用 400ms redemption 跑全段，拼接所有语音样本；若结果 < 1600 样本（<100ms），用能量门限兜底——`rms < 0.2 || peak < 0.20` 判为静音/噪声返回空（防幻觉），否则返回原始输入。
- `speechChunks(...progress:)`：大文件分块处理。`largeFileThreshold = 960_000`（16kHz 下 60 秒），`chunkSize = 160_000`（10 秒）。超阈值按 10 秒块迭代，每块计时（>1s 警告），每 5% 调一次进度回调（回调返 false → 抛 "VAD processing cancelled" 错误，对应 Swift `Task` 取消可改用 `Task.isCancelled`）；否则一次性处理。

「降低约 70% 负载」的来源：转录路径只对 VAD 切出的语音段调转录引擎，静音/纯噪声窗被丢弃，配合 250ms 最短段和 800 样本下限，避免无效转录。

### 6.9 `OfflineAudioMixer`（保留的自适应混音器，未接入实时管线）

对应原 `ffmpeg_mixer.rs`。文件头注释自述实现「自适应缓冲策略」：每源独立缓冲、间隙检测、按设备类型自适应超时、时间戳感知混音、RMS ducking。**但实时管线不调用它**；它在 Swift 版的用途是**离线 / 导入混音**（§8 导入多路音频时合成单路），实现改用 vDSP（不用 ffmpeg）。

它还导出一个常量（**必须存在且默认 false**，被 §5/§6.4 用于决定是否做降噪）：

```swift
let rnnoiseApplyEnabled: Bool = false   // 默认关闭（转录引擎自带噪声鲁棒性）；原 RNNOISE_APPLY_ENABLED
```

文件内主要类型（复刻应原样保留，但不接进实时 `AudioPipeline`；DSP 用 vDSP）：

```swift
struct BufferStats: Sendable {
    var deviceName: String
    var deviceKind: InputDeviceKind
    var bufferSize: Int
    var bufferLatencyMs: Double
    var chunksReceived: UInt64
    var gapsDetected: UInt32
    var silenceInsertedMs: Double
}

struct OfflineAudioMixer {
    init(micDeviceName: String, micDeviceKind: InputDeviceKind,
         systemDeviceName: String, systemDeviceKind: InputDeviceKind, sampleRate: Int)
    mutating func pushMic(_ samples: [Float])
    mutating func pushSystem(_ samples: [Float])
    func hasDataReady() -> Bool
    mutating func popMixed() -> [Float]?
    func stats() -> (mic: BufferStats, system: BufferStats)
    func micBufferSize() -> Int
    func systemBufferSize() -> Int
}
```
- 内部 `SourceBuffer`（每源缓冲）要点（**照搬**）：构造时按 `deviceKind.bufferTimeout()`（见 §4）取超时（初始用 max 保守值）；`push` 时基于「距上一块时间 > 2× 预期块时长」做间隙检测（蓝牙 debug、有线 warn）；`hasData` 当最旧块的 `age() >= bufferTimeout` 才算就绪；`popSamples` 跨块拼出指定样本数，缓冲耗尽则补静音并累计 `silenceInsertedSamples`。
- 内部 `AudioMixer`（**这里才是真正带 ducking 的混音器**，照搬常量）：`micDucking = 1.0`，`systemDucking = 0.60`，`adaptiveDucking = true`。`mix` 算法：算 mic 的 RMS（`DSP.rms`），`speechThreshold = 0.01`，若 `micRMS > speechThreshold` 判为有语音 → 系统音乘 `systemDucking`（0.60，用 `DSP.gain`），否则乘 1.0；逐样本/向量化 `mic*micDucking + sys*systemGain`（`vDSP_vsmul` + `vDSP_vadd`）后 `clamp(-1.0, 1.0)`（`vDSP_vclip`）。`mixingWindowSamples = Int(Double(sampleRate) * 0.050)`（50ms，48kHz = 2400）。

> 复刻指引：把本类型当作「与活跃路径并存的备选/离线实现」原样落地，但实时 `AudioPipeline` 仍使用 §6.3 的 `ProfessionalAudioMixer`。§8（导入/重转录）若需把多路离线音频混成一路，用 `OfflineAudioMixer`。

### 6.10 电平监控：`LevelMonitor` 与 `SimpleLevelMonitor`

对应原 `level_monitor.rs` 与 `simple_level_monitor.rs`。前端载荷类型（两文件原本各自独立定义同名结构，Swift 版合并为一处共享）：

```swift
struct AudioLevelData: Codable, Sendable {
    var deviceName: String
    var deviceType: String     // "input" | "output"
    var rmsLevel: Float        // 0.0..1.0
    var peakLevel: Float       // 0.0..1.0
    var isActive: Bool
}
struct AudioLevelUpdate: Codable, Sendable {
    var timestamp: UInt64      // 毫秒 Unix 时间
    var levels: [AudioLevelData]
}
```
原项目前端通过 Tauri 事件 `"audio-levels"` 接收 `AudioLevelUpdate`。Swift 版改为 **`AsyncStream<AudioLevelUpdate>`** 或 **`@Observable` 属性**推给 UI 电平条（§18），对齐 §2 的事件映射约定（`emit/listen` → `AsyncStream`）。

#### 6.10.1 `LevelMonitor`（真实监控，vDSP RMS→dB）

```swift
actor LevelMonitor {
    var isMonitoring: Bool { get }
    func start(deviceNames: [String]) async throws -> AsyncStream<AudioLevelUpdate>
    func stop() async
}
```
行为（映射原 cpal 监控到 AVFoundation；**照搬节流/门限**）：
- 用 §5 的捕获能力（`AVAudioEngine.inputNode.installTap` 给输入设备）按名字找设备，建输入 tap，回调里 `processAudioLevels` 计算 RMS 与 Peak。**输出设备不支持实时监控**（需 loopback，直接返回错误/跳过）。
- 一个 `Task` 每 **100ms** 通过 continuation `yield` 一次 `AudioLevelUpdate`（发后清空当批数据）。

> 节流说明（**照搬原「以代码为准」**）：项目说明里提到「电平监控节流到 60fps」，但**本实现实际是每 100ms（约 10fps）发一次**。以代码为准。

`func processAudioLevels(_ data: [Float], channels: Int, deviceName: String, deviceType: String, into levelData: inout [AudioLevelData])`（**照搬**）：mono 化 → `rms = DSP.rms(mono)`（vDSP_rmsqv）→ `peak = DSP.peak(mono)`（vDSP_maxmgv）→ `isActive = rms > 0.001`（噪声门限）；`rms`/`peak` 都 `min(1.0)` 钳到 [0,1]；先按 `deviceName` 去重再加入。Swift actor 天然串行，无需 Rust 的 `try_lock` 非阻塞技巧。

> dB 转换（可选，UI 若要 dB 刻度）：`db = 20 * log10(max(rms, 1e-7))`，钳到 `[-60, 0]` 显示。原始 payload 仍是线性 0..1。

#### 6.10.2 `SimpleLevelMonitor`（命令实际路由到此，发伪造数据）

```swift
actor SimpleLevelMonitor {
    var isMonitoring: Bool { get }
    func start(deviceNames: [String]) async -> AsyncStream<AudioLevelUpdate>
    func stop() async
}
```
- `start`（**照搬**）：先停旧任务、等 100ms、置位，然后起一个 `Task`：每 100ms `counter += 0.1`，`fakeLevel = abs(sin(counter)) * 0.8`，为每个设备造一条 `AudioLevelData`（`peakLevel = fakeLevel * 1.2`，`isActive = fakeLevel > 0.1`），`yield` 一个 `AudioLevelUpdate`。**注释明确「create fake level data to test the UI」**。
- 全局/实例 `isMonitoring` 状态由 actor 维护（替代原 `static AtomicBool`）。

装配（**照搬接线**）：§5/§18 暴露给 UI 的「开始/停止/查询电平监控」方法（对应原 Tauri 命令 `start/stop/is_audio_level_monitoring`，见 §1.6 映射到 `LevelMonitor.start()/stop()/isMonitoring`）实际接到 **`SimpleLevelMonitor`**。真实 `LevelMonitor` 作为可选实现存在，默认不接命令。复刻时务必保持这一接线（与原项目一致）。

### 6.11 `AudioBufferPool`（Float32 缓冲复用，可选）

对应原 `buffer_pool.rs`。减少录音热路径的内存分配。**Swift 版可选**：Swift `Array<Float>` 的写时复制 + ARC 已较高效，多数情况不需要显式池。若实现，用 `ContiguousArray<Float>` 复用（保留容量），签名形态：

```swift
actor AudioBufferPool {
    init(maxSize: Int, bufferCapacity: Int)
    func getBuffer() -> ContiguousArray<Float>          // 池空则新建并 reserveCapacity(bufferCapacity)
    func returnBuffer(_ buffer: ContiguousArray<Float>) // removeAll(keepingCapacity:true) 后归还；池满(>=maxSize)则丢弃
    var poolSize: Int { get }
    func clear()
}
```
- `getBuffer` 复用时先 `removeAll(keepingCapacity: true)` 再 `reserveCapacity(bufferCapacity)`，保留已分配容量。
- 原 Rust 的 `PooledBuffer`（RAII，Drop 时自动归还，`into_inner` 例外）Swift 版可用 `defer { await pool.returnBuffer(buf) }` 或一个 `withBuffer { buf in ... }` 借出/归还的闭包封装替代（Swift 无 RAII Drop，但有 `defer`/作用域）。**非基线必需**，可省略整个池。

### 6.12 `AudioDiagnostics`（诊断日志）

对应原 `diagnostics.rs`。一组**只打日志、无返回值（除计算外）**的纯函数，依赖 §4 的设备配置与 `InputDeviceKind`。用 `os.Logger`（category `"AudioDiagnostics"`）替代 Rust `log`。

```swift
enum AudioDiagnostics {
    static func logDeviceCapabilities(_ device: AudioDevice, config: AVAudioFormat, detectedKind: InputDeviceKind)
    static func logDetectionSummary(deviceName: String, detectedKind: InputDeviceKind, bufferSize: UInt32, sampleRate: UInt32)
    static func logBufferHealth(deviceName: String, deviceKind: InputDeviceKind, currentBufferSize: Int, maxBufferSize: Int, droppedFrames: UInt64)
    static func logMixerStatus(micBuffered: Int, systemBuffered: Int, gapsDetected: UInt32, silenceInsertedMs: Double)
    static func logPerformanceSummary(totalChunksProcessed: UInt64, averageLatencyMs: Double, bufferOverflows: UInt32, deviceReconnects: UInt32)
}
```
- `logDeviceCapabilities`（**照搬**）：从 `config`（Swift 用 `AVAudioFormat` / Core Audio `AudioStreamBasicDescription`）取采样率/声道/缓冲范围（取 max 作保守估计）/采样格式，算缓冲延迟 ms 与 `calculateBufferTimeout`（见 §4），打「Audio Device Diagnostics」框；含平台专属信息（macOS 用 Core Audio 查 transport/manufacturer/UID，见 §4）；最后 `checkForIssues`（蓝牙缓冲延迟 <50ms 警告、有线 >50ms 警告、非 48kHz 提示将重采样、多声道提示将转 mono）。**去掉 Windows/Linux 分支**（仅 macOS Core Audio）。
- `logBufferHealth`：`utilization = currentBufferSize / maxBufferSize * 100`，>80% 警告高占用（蓝牙再提示信号差），或缓冲 0 且有丢帧时警告下溢（underrun）。
- `logPerformanceSummary`：打会话级汇总框（处理块数、平均延迟、缓冲溢出数、设备重连数），溢出 >0 时列出可能原因。

这些函数为录音编排/混音器提供「指标」：缓冲大小、间隙检测数、插入静音时长、丢块/溢出告警。

### 6.13 `AudioMetricsBatcher`（指标批处理）

对应原 `batch_processor.rs`（通用 `BatchProcessor<T,R>` + 音频特化 + `batch_audio_metric!` 宏）。Swift 版**不做通用泛型批处理器**（原通用层仅服务于音频指标），直接给音频特化的 `actor`，把「收集每块指标但不逐块打日志」的语义实现到位。

```swift
struct AudioMetric: Sendable {
    var timestamp: ContinuousClock.Instant
    var chunkID: UInt64
    var sampleCount: Int
    var durationMs: Double
    var averageLevel: Float
}
struct AudioMetricsSummary: Sendable {
    var totalChunks: Int
    var totalSamples: Int
    var totalDurationMs: Double
    var averageLevel: Float
    var timespan: Duration
    var chunksPerSecond: Double
}
actor AudioMetricsBatcher {
    init()                                   // batchSize = 50, timeout = 5s
    func addMetric(chunkID: UInt64, sampleCount: Int, durationMs: Double, averageLevel: Float)
    func summaries() async -> [AudioMetricsSummary]
    func clearSummaries() async
}
```
- 行为（**照搬**）：累积 `AudioMetric` 到 batch；满 `batchSize=50` 立刻聚合成一条 `AudioMetricsSummary`；或距上次处理 ≥ `timeout=5s` 且 batch 非空则处理部分批；停止时处理剩余。原 Rust 用 `tokio::select!`（item / sleep），Swift 用 actor + 在 `addMetric` 内检查阈值 + 一个可选的定时 `Task` 触发超时刷写。
- 聚合函数：对一批 `AudioMetric` 求 `totalChunks`/`totalSamples`/`totalDurationMs`、平均 `averageLevel`、首尾 `timestamp` 之差为 `timespan`、`chunksPerSecond = totalChunks / timespanSeconds`。
- 原 `batch_audio_metric!` 宏（`AudioPipeline.run` 用它收集每块指标而不逐块打日志）→ Swift 直接 `metricsBatcher?.addMetric(...)` 方法调用（无需宏；§6.5 的主循环已用此调用）。

### 6.14 `TranscriptPostProcessor`（转录文本后处理，非音频 DSP）

对应原 `post_processor.rs`。注意：尽管在 audio 目录下，本类型处理的是**转录出来的文本字符串**，不碰音频样本。它是会议转录链路里「转录引擎出文本 → 清洗 → 显示/保存」的可选一环。Swift 版用 `actor` + `AsyncStream` 替代 Rust 的后台任务 + 双通道。

```swift
struct PostProcessRequest: Sendable {
    var sequenceID: UInt32
    var rawText: String
    var isPartial: Bool
    var timestamp: String
}
struct PostProcessResponse: Sendable {
    var sequenceID: UInt32
    var processedText: String
    var confidence: Float
    var isPartial: Bool
    var timestamp: String
    var processingTimeMs: UInt64
}
actor TranscriptPostProcessor {
    init()
    func process(_ request: PostProcessRequest) async -> PostProcessResponse
    var responses: AsyncStream<PostProcessResponse> { get }   // 或直接 await process(...) 取返回
}
```
- 处理后回 `PostProcessResponse`（**照搬置信度**：最终文本置信度 0.95、部分文本 0.8、失败回退原文置信度 0.5；处理 >100ms 警告）。
- `processText` 四步（**照搬**，文本 < 3 字直接返回原文）：
  1. `cleanRepetitiveText`：去掉相邻重复词、重复二元短语；
  2. `removeArtifacts`：去填充词（固定表 `uh / um / er / ah / oh / hm / hmm / uhh / umm / err / ahh / ohh`，但长度 > 3 的保留）；
  3. `normalizeText`：修标点前空格、句末单空格、首字母大写；
  4. `applyContextualImprovements`（**仅非 partial**）：缩写还原（一张固定表，如 `cant → can't`、`dont → don't` 等）。

### 6.15 与其他章节的交互点（供合并时对齐）

- **上游（捕获，§5）**：§5 的捕获回调（`AVAudioEngine` tap / `SCStreamOutput`）产出已 mono+48k 的 `AudioChunk`，通过 `AudioPipelineManager.start(...)` 返回的入口 `continuation.yield(...)` 投递进管线。麦克风增强链（`HighPassFilter` → 可选降噪 → `LoudnessNormalizer`）在 §5 捕获后、`yield` 前应用（仅 mic）。`InputDeviceKind` / `calculateBufferTimeout` / `bufferTimeout` 来自 §4。
- **下游（录音保存，§7）**：录音路径的 `recordingContinuation` 连到 §7 的 `RecordingManager`，写 `AVAudioFile`（Float32 用 CAF；m4a 用 AAC，见 §4.4 落盘规则）+ checkpoints。
- **下游（转录，§9/§10）**：转录路径的 `transcriptionContinuation` 连到 WhisperKit / FluidAudio Parakeet 引擎（16kHz、≥800 样本的语音段）。统一输出 `TranscriptSegment{ text, audioStartTime, audioEndTime, duration, speaker, confidence }`（见 §3.2）。
- **UI（电平条，§18）**：`LevelMonitor`/`SimpleLevelMonitor` 经 `AsyncStream<AudioLevelUpdate>` 推 UI（默认接 `SimpleLevelMonitor`）。
- **共享工具**：`DSP.swift` 的 `rms`/`peak`/`mix`/`gain`/`clip`、`VoiceActivityDetector` 的 `speechChunks*` 供 §8（导入/重转录）做批量 VAD；`OfflineAudioMixer` 供 §8 离线多路混音。`TranscriptPostProcessor` 供 §9/§10 转录链路清洗文本。
- **数据契约**：本章不直接写 GRDB；产物（转录段、录音文件路径、录音相对时间戳）由 §7 落库（`transcripts` 表的 `audio_start_time`/`audio_end_time`/`duration`/`speaker`，见 §3.1）。

### 6.16 复刻自检清单（本章关键不变量）

照此核对，确保行为契约不丢：
- [ ] 环形缓冲窗 = **600ms**（48kHz = 28800 样本），上限 = 窗 ×8（注释里的 50ms/400ms/200ms 都不对）。
- [ ] `canMix` 是**逻辑或**（任一路满窗即触发），`extractWindow` 用**零填充**而非 last-sample-hold。
- [ ] `ProfessionalAudioMixer`：系统音 ×**1.0**（不缩放）、**无 ducking**、软限幅钳到 ±1.0（vDSP_vclip）。
- [ ] 转录段固定 16kHz、`deviceType = .microphone`、**≥800 样本（50ms）**才送；录音段 48kHz、完整混音、不丢窗。
- [ ] 主循环条件是「**stream 是否结束**」不是「是否仍在录音」（避免会议过早完成）。
- [ ] force-flush 哨兵：`chunkID >= UInt64.max - 10`，共发 4 个分两批，命中即 `flushRemainingAudio`。
- [ ] VAD：FluidAudio `VadManager`（**512 样本 / 32ms**），阈值 enter **0.50** / exit **0.35**，redemption **400ms**，pre **300ms** / post **400ms** 补白，`minSpeechTime` **250ms**；模型未就绪退化为 vDSP RMS 能量 VAD。
- [ ] `rnnoiseApplyEnabled` 常量**存在且默认 false**；降噪默认不做（可选 DeepFilterNet3 CoreML）。
- [ ] `LoudnessNormalizer` 目标 **-23 LUFS**、真峰限 **-1 dBTP**、块 512；用 vDSP 近似或 SignalKit（非基线必需）。
- [ ] 电平监控命令接 **`SimpleLevelMonitor`**（伪造 sin 电平），`LevelMonitor` 为真实实现但默认不接命令；两者每 **100ms** 推一次。
- [ ] `TranscriptPostProcessor` 四步清洗 + 置信度（0.95/0.8/0.5）+ 填充词表照搬。
- [ ] `OfflineAudioMixer`（带 ducking：mic 1.0 / sys 0.60、`speechThreshold` 0.01、窗 50ms）保留为离线/导入用，**不接实时管线**。
