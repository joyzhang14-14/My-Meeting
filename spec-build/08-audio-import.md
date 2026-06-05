## 8. 音频导入·重转录·解码

本章描述「批处理转录」子系统：把一个外部音频文件导入成一场新会议（import）、把一场已有会议的原始音频用新设置重新转录（re-transcription），以及二者共用的音频解码（decode）/重采样（resample）/VAD 切分（VAD，语音活动检测）。它与「实时录音转录」并行存在，复用同一批转录引擎（WhisperKit / FluidAudio Parakeet，详见 §9/§10），但走的是「整文件一次性处理」的路径而非「流式分块」的路径。

> 技术栈映射总览（详细映射见各小节）：原 Rust 侧的 `decoder.rs`（Symphonia 解封装 + 外部 FFmpeg 预转换 + sinc 重采样）→ AVFoundation 的 `AVAudioFile(forReading:)` / `AVAssetReader`（解码时由 `AVSampleRateKey:16000` 顺带重采样下混）；`common.rs`/`import.rs`/`retranscription.rs` → `AudioImportService` / `RetranscriptionService`（actor）；原 Tauri 命令（`#[tauri::command]`）+ 事件（`emit`/`listen`）→ actor 的 `async func` + `AsyncStream` 进度流 + `Task.cancel()` 取消。**已删除**：FFmpeg（`AVAssetReader` 原生支持的格式覆盖了导入需求，跨平台 mkv/webm/wma 的 FFmpeg 后备不复刻）、Symphonia/rubato（解码与重采样均由 AVFoundation/`AVAudioConverter` 提供）、Windows `CREATE_NO_WINDOW` 之类跨平台分支、原 `stt.rs` / `core-old.rs` / `recording_saver_old.rs` 等废弃文件。本章遵守 §0/§2 全部通用约定（Swift Concurrency、GRDB 铁律、命名、错误与日志），不再重复。

本章涉及的源码文件位置（按 §1.5 工程结构，均在 `MyMeeting/Audio/Import/` 下）：

- `AudioDecoder.swift`：解码音频文件为 f32 采样，并提供「转 16kHz 单声道」的转换（替代 `decoder.rs`）。
- `BatchTranscriptionSupport.swift`：import 与 retranscription 共用工具（替代 `common.rs`：建段、原子写 JSON、长段静音切分、批处理后卸载引擎）。
- `AudioImportService.swift`：把外部音频文件导入为新会议（替代 `import.rs`）。
- `RetranscriptionService.swift`：对已有会议的音频重新转录、覆盖旧结果（替代 `retranscription.rs`）。
- `BatchTranscriptionConstants.swift`：`audioExtensions` 支持格式常量、默认模型常量等（替代 `constants.rs`）。

> 转录抽象与实时工作线程池在 Swift 版**不在本章实现**：原 `transcription/`（provider 抽象 + engine 枚举 + worker 池）正是奠基 §1.6 中 `TranscriptionEngine` 统一协议的来源——它已上移到 §9（统一引擎协议 + actor 串行 + WhisperKit 内置 `.vad` 并发）。本章只说明 import/retranscription 如何**复用** §9 的抽象走批处理路径（见 §8.7）。原章节里描述 worker 池的部分作为「设计来由」并入 §9，本章不再展开实时转录消费端。

---

### 8.1 模块装配与常量（BatchTranscriptionConstants.swift）

Swift 版无「模块声明 + 再导出 + Tauri 命令注册」这一层（单进程、无 IPC）。原 `audio/mod.rs` 的 `pub mod` 声明、`transcription/mod.rs` 的再导出、`lib.rs` 的 `invoke_handler` 注册全部消失，取而代之的是两个 actor 服务（`AudioImportService` / `RetranscriptionService`）直接被 UI 状态模型（`ImportDialogModel` 等，见 §2.2、§21）以 `async func` 调用。

奠基 §1.6 给出的命令→方法映射在本章落地为：

```
start_retranscription_command            → RetranscriptionService.start(meetingID:folderURL:language:model:provider:)
cancel_retranscription_command           → RetranscriptionService.cancel()
is_retranscription_in_progress_command   → RetranscriptionService.isInProgress  (var, async get)
select_and_validate_audio_command        → AudioImportService.selectAndValidate()  (.fileImporter 结果)
validate_audio_file_command              → AudioImportService.validate(url:)
start_import_audio_command               → AudioImportService.start(sourceURL:title:language:model:provider:)
cancel_import_command                    → AudioImportService.cancel()
is_import_in_progress_command            → AudioImportService.isInProgress  (var, async get)
```

支持的音频扩展名常量（import 与 retranscription 共用）。原 Rust 的 `AUDIO_EXTENSIONS` 含 `mkv/webm/wma`（靠 FFmpeg 后备），Swift 版**删除这三个 FFmpeg-only 格式**，只保留 `AVAssetReader`/`AVAudioFile` 原生可解的容器：

```swift
enum BatchTranscriptionConstants {
    /// AVFoundation 原生可解的音频/容器格式（mp4/m4a/wav/mp3/flac/aac + ogg 视系统编解码可用性）
    /// 注意：原 Rust 版的 mkv/webm/wma 依赖 FFmpeg，Swift 版不复刻 FFmpeg，故移除。
    static let audioExtensions: [String] = ["mp4", "m4a", "wav", "mp3", "flac", "aac", "ogg"]

    /// 批处理 VAD 救赎时间（毫秒），见 §8.6。实时管线用 400ms，批处理用 2000ms。
    static let vadRedemptionTimeMs: UInt32 = 2000

    /// 导入文件大小上限：20GB，防 OOM（retranscription 无此校验，见 §8.5）。
    static let maxFileSizeBytes: UInt64 = 20 * 1024 * 1024 * 1024

    /// 单段超过此样本数（25 秒 @16kHz）就在静音处切分，见 §8.3.4。
    static let maxSegmentSamples: Int = 25 * 16_000

    /// VAD/Whisper 目标采样率。
    static let whisperSampleRate: Int = 16_000

    /// 数据库无 transcript_settings 配置时回退的默认模型（来自全局配置，见 §9/§10）。
    static let defaultWhisperModel = "large-v3-turbo"
    static let defaultParakeetModel = "parakeet-tdt-0.6b-v3-int8"
}
```

> `audioExtensions` 同时作为 `.fileImporter` 的 `allowedContentTypes` 来源（转成 `UTType(filenameExtension:)`，见 §8.4.10）。

---

### 8.2 解码与重采样（AudioDecoder.swift）

职责：把任意受支持的音频文件解码成原始 f32 采样，并提供「转 WhisperKit/Parakeet 需要的 16kHz 单声道 f32」的转换。原 Rust 用 Symphonia 解封装、对 Symphonia 解不了的 MKV/WebM/WMA 先用 FFmpeg 转临时 WAV；**Swift 版用 AVFoundation 原生解码，无 FFmpeg 预转换路径**——`AVAssetReader` / `AVAudioFile` 已覆盖 `audioExtensions` 全部格式。

#### 8.2.1 公共类型与签名（签名形态）

```swift
/// 长任务进度回调：(进度 0...100, 消息)。映射原 Rust 的 ProgressCallback = Box<dyn Fn(u32,&str)+Send>。
typealias ProgressHandler = @Sendable (Int, String) -> Void

struct DecodedAudio: Sendable {
    var samples: [Float]        // 原始采样（立体声时为交错存放，与原 Rust 一致）
    var sampleRate: Int         // 解出的采样率
    var channels: Int           // 1=单声道 2=立体声
    var durationSeconds: Double // 时长（秒）

    /// 转 16kHz 单声道 f32（无进度版 = progress 传 nil）。
    func toWhisperFormat() -> [Float]
    func toWhisperFormat(progress: ProgressHandler?) -> [Float]
}

enum AudioDecoder {
    /// 解码音频文件（无进度版）。
    static func decode(url: URL) throws -> DecodedAudio
    /// 解码音频文件（带进度回调）。CPU 密集，调用方应放后台（见 §8.4 的 Task 调度）。
    static func decode(url: URL, progress: ProgressHandler?) throws -> DecodedAudio
}
```

模块私有辅助（复刻需一并实现）：

```swift
private func normalizeAudioSamples(_ samples: [Float]) -> [Float]        // 归一化，见 §8.2.5
private func chunkedResample(_ input: [Float], from: Int, to: Int,       // 并行分块 sinc，见 §8.2.6
                             progress: ProgressHandler?) -> [Float]
```

依赖的底层音频工具（来自 §6 音频管线对外暴露，签名形态）：

```swift
func audioToMono(_ audio: [Float], channels: Int) -> [Float]            // 交错多声道平均下混为单声道
func resample(_ input: [Float], from: Int, to: Int) throws -> [Float]   // 高质量 sinc（AVAudioConverter），可能抛错
func resampleAudio(_ input: [Float], from: Int, to: Int) -> [Float]     // 单趟 sinc，内部兜底永不抛错
```

> 映射注记：原 `audio_processing.rs::resample`（高质量、可失败）/ `resample_audio`（单趟、永不失败）在 Swift 版统一由 `AVAudioConverter` 实现（`AVAudioFormat(commonFormat:.pcmFormatFloat32, sampleRate:16000, channels:1, interleaved:false)`，一步完成重采样+位深+下混）。`resampleAudio` 的「永不失败」语义靠 catch 后回退到无重采样的拷贝或 `vDSP` 线性兜底实现。**禁止**回退到无抗混叠的线性插值做主路径（见 §8.2.4 设计注记）。

#### 8.2.2 decode(url:progress:) 算法

Swift 版无 FFmpeg 分支（原算法第 1 步删除）。其余保留 Symphonia 等价的「解封装→取首条音频轨→逐包解码→以实际 spec 校正声道→进度上报→容错」语义，落到 `AVAssetReader`：

```text
1. 用 AVURLAsset(url:) 打开；asset.tracks(withMediaType:.audio) 取首条音频轨。
   无音频轨 → 抛 AudioDecodeError.noAudioTrack
2. 从 track.formatDescriptions 读 ASBD：拿 sampleRate（缺失 → 抛 .unknownSampleRate）、
   channels（缺失默认 1）。
3. 建 AVAssetReader(asset:)；建 AVAssetReaderTrackOutput(track:, outputSettings:)，
   outputSettings 指定线性 PCM Float32、交错（interleaved）、保持原 sampleRate 与原 channels：
     AVFormatIDKey            = kAudioFormatLinearPCM
     AVLinearPCMBitDepthKey   = 32
     AVLinearPCMIsFloatKey    = true
     AVLinearPCMIsNonInterleaved = false   // 交错，与原 Rust copy_interleaved_ref 一致
   ——此处只解码不重采样（重采样留给 toWhisperFormat，与原 Rust 分两步一致）。
4. reader.startReading()；用 track.totalSampleCount 估算 expectedSamples 以便算进度。
5. 循环 readerOutput.copyNextSampleBuffer()：
   - 返回 nil 且 reader.status == .completed → 正常结束 break
   - reader.status == .failed → 记 warning 后 break（已解出的样本仍返回，对齐原「非 EOF 错误直接 break」）
   - 取 CMSampleBuffer 的 CMBlockBuffer，CMBlockBufferGetDataPointer 拿到 Float32 字节，
     append 进 allSamples（首个有效 buffer 时按其 ASBD 的 channelsPerFrame 校正 channels，
     对齐原「以实际解码出的 spec 为准而非元数据」）
   - 每跨过 10% 触发一次进度回调（"Decoding audio: N%"）
6. 始终回调一次 (100, "Decoding complete")
7. allSamples 为空 → 抛 .noSamplesDecoded（"No audio samples decoded from file"）
8. totalFrames = allSamples.count / channels；duration = totalFrames / sampleRate
9. 返回 DecodedAudio{ samples, sampleRate, channels, durationSeconds }
```

> 简化路径（可选实现）：对 `wav/m4a/mp3/flac/aac/mp4` 这类 `AVAudioFile` 可直接打开的文件，可改用 `AVAudioFile(forReading:)` + `AVAudioPCMBuffer` 一次性读到 `processingFormat`（Float32），再读 `fileFormat.sampleRate/channelCount`、`length`。但**进度上报**与「逐 buffer 容错」更适合 `AVAssetReader` 流式读，建议统一用 `AVAssetReader`。两条路径产出的 `DecodedAudio` 必须等价。

边界/容错要点（照搬原语义）：单个 sample buffer 读取异常只记 warning 不中断；reader 进入 `.failed` 直接 break（已解出样本仍返回）；声道数以「实际解码出的 ASBD」为准而非容器元数据。

#### 8.2.3 删除：FFmpeg 预转换

原 `convert_to_wav_with_ffmpeg`（FFmpeg `-i <in> -vn -acodec pcm_s16le -y <out>`、临时文件、Windows `CREATE_NO_WINDOW`、退出码/字节数校验）整段**不复刻**。原因：Swift 版 `audioExtensions` 已剔除 `mkv/webm/wma` 三个 FFmpeg-only 格式，`AVAssetReader` 原生覆盖其余全部，无需外部进程。若未来确需支持这些容器，应优先评估 `AVAssetReader` 对该容器的系统编解码支持，而非引入 FFmpeg（与奠基「不引入未提到的新依赖」一致）。`needs_ffmpeg_conversion` / `FFMPEG_ONLY_EXTENSIONS` / `find_ffmpeg_path()` 一并删除。

#### 8.2.4 toWhisperFormat(progress:)（转 16kHz 单声道）算法

```text
1. channels > 1 → audioToMono(samples, channels:) 下混单声道；否则拷贝原样本
2. normalizeAudioSamples() 归一化（见 §8.2.5）
3. sampleRate != 16000（whisperSampleRate）：
     LARGE_FILE_THRESHOLD = 14_400_000 样本
     - 样本数 > 阈值 → chunkedResample(progress:)（并行分块 sinc，见 §8.2.6）
     - 否则        → resampleAudio(from: sampleRate, to: 16000)（单趟 sinc）
     重采样后逐样本 clamp 到 [-1.0, 1.0]（sinc 可能因 Gibbs 现象轻微越界，
     否则下游 VAD 会因「Float sample must be in the range -1.0 to 1.0」拒收）
   否则直接返回单声道样本
```

> 设计注记（必须遵守，勿优化掉）：曾用线性插值快速重采样，但它没有抗混叠滤波，长录音会产生混叠伪影，导致 VAD 漏掉约 99% 的语音——因此一律用 sinc 重采样（`AVAudioConverter` 默认即抗混叠的高质量重采样）。复刻时不要为了「快」回退到线性插值主路径。

#### 8.2.5 normalizeAudioSamples

```text
1. 求所有有限样本的最大绝对值 maxAbs（vDSP_maxmgv 取最大幅值，忽略 NaN/Inf）
2. maxAbs > 1.0 → 按 1/maxAbs 整体缩放（vDSP_vsmul，保留相对动态）
3. 逐样本：非有限（NaN/Inf）→ 置 0；否则 clamp 到 [-1.0, 1.0]（vDSP_vclip）
```

#### 8.2.6 chunkedResample（并行分块 sinc + 交叉淡化）

魔法常量与算法照搬（rayon 并行 → Swift `withTaskGroup` 或 `DispatchQueue.concurrentPerform`；各块独立、CPU 密集）：

```text
chunkSamples   = from * 60         // 每块 60 秒（按源采样率）
overlapInput   = from / 10         // 100ms 输入重叠
ratio          = to / from
overlapOutput  = overlapInput * ratio
estimatedOutput = input.count * ratio + 1024

边界条件：input 为空 或 from == to → 直接返回 input 拷贝

1. 构造重叠块区间：start 步进 chunkSamples，每块 end = min(start + chunkSamples + overlapInput, count)
2. 并行对每块调 resample(from:to:)（各块独立、纯 CPU；结果按块索引归位）
3. 顺序合并（有序、必须串行）：
     - 第 0 块直接 append
     - 其后块：取 fadeLen = min(overlapOutput, 本块长, 已输出长)
       对重叠区做线性交叉淡化 out[i]*(1-t) + new[i]*t（t = i/fadeLen），再 append 剩余部分
4. 任一块 resample() 抛错 → 整体回退到 resampleAudio(input, from:to:)（单趟，永不失败）
5. 进度回调按已完成块数百分比上报（每 10 块或末块打 info 日志）
```

为什么并行：每块的 sinc 重采样彼此独立、纯 CPU，适合数据并行；交叉淡化消除块边界的不连续。Swift 实现注意：`withTaskGroup` 收集 `(index, [Float])` 后按 index 排序再串行合并，保证淡化顺序正确。

---

### 8.3 共用工具（BatchTranscriptionSupport.swift）

import 与 retranscription 共用。原 Rust `common.rs` 的 crate 私有函数 → Swift 一组 `internal`/无访问修饰的 `Sendable` 工具（无状态，放入枚举命名空间或顶层 `func`）。签名形态：

```swift
enum BatchTranscriptionSupport {
    /// 批处理结束后卸载引擎（实时录音中则跳过）。见 §8.3.1。
    static func unloadEngineAfterBatch(useParakeet: Bool) async

    /// 把 (text, startMs, endMs) 列表转成 TranscriptSegment（§3.2 的统一段类型）。见 §8.3.2。
    static func createTranscriptSegments(_ transcripts: [(text: String, startMs: Double, endMs: Double)]) -> [TranscriptSegment]

    /// 原子写 <folder>/transcripts.json。见 §8.3.3。
    static func writeTranscriptsJSON(folder: URL, segments: [TranscriptSegment]) throws

    /// 把超长语音段在静音处切分。见 §8.3.4。
    static func splitSegmentAtSilence(_ segment: SpeechSegment, maxSamples: Int) -> [SpeechSegment]
}
```

`TranscriptSegment` 即 §3.2 / §9 的统一段类型（对齐 `transcripts` 表与 `TranscriptionEngine` 协议输出）。原 Rust 的 `crate::api::TranscriptSegment` 字段映射如下（注意 JSON 落盘键名仍用 snake_case，见 §8.3.3 的 `Codable` 键映射）：

```swift
struct TranscriptSegment: Codable, Identifiable, Sendable {
    var id: String                 // "transcript-<uuid>"
    var text: String
    var timestamp: String          // ISO 8601 / RFC3339 字符串
    var audioStartTime: Double?    // 录音起点偏移（秒）
    var audioEndTime: Double?
    var duration: Double?
    var speaker: String?           // 'mic' | 'system'，批处理导入时通常为 nil（单文件无来源区分）
    var confidence: Double?        // Whisper 真实置信度；Parakeet 统一 0.9
}
```

`SpeechSegment` 即 §6 VAD 对外暴露的语音段类型（来自 `crate::audio::vad`）：

```swift
struct SpeechSegment: Sendable {
    var samples: [Float]
    var startTimestampMs: Double
    var endTimestampMs: Double
    var confidence: Float
}
```

#### 8.3.1 unloadEngineAfterBatch

```text
1. 若 RecordingManager.shared.isRecording == true → 直接返回
   （实时录音与批处理共用同一全局引擎 actor，录音中不能卸——对齐原「is_recording → return」）
2. useParakeet 时取 Parakeet 引擎 actor，否则取 Whisper 引擎 actor（均为 §9/§10 的全局单例 actor）
3. 若引擎已加载模型 → await engine.unloadModel()
```

> 映射注记：原 Rust 用 `Mutex<Option<Arc<...>>>` 全局单例 + 中毒锁处理（`lock().unwrap_or_else(|e| e.into_inner())`）。Swift 版引擎本就是 §9/§10 的全局 `actor`（串行访问，无锁中毒问题），`unloadEngineAfterBatch` 只需 `await` 其 `unloadModel()`。

#### 8.3.2 createTranscriptSegments

把 `(text, startMs, endMs)` 列表逐条转 `TranscriptSegment`：
- `id = "transcript-\(UUID().uuidString)"`
- `text` 去首尾空白（`.trimmingCharacters(in: .whitespacesAndNewlines)`）
- `timestamp = ISO8601DateFormatter().string(from: Date())`（每段取当前时刻，对齐原 `Utc::now().to_rfc3339()`）
- `audioStartTime = startMs / 1000`，`audioEndTime = endMs / 1000`，`duration = (endMs - startMs) / 1000`（秒）
- `speaker = nil`，`confidence` 由调用方在 run 流程里另填（见 §8.4.6）

#### 8.3.3 writeTranscriptsJSON（原子写）

写到 `<folder>/transcripts.json`，**先写 `.transcripts.json.tmp` 再 `FileManager.replaceItemAt` / `moveItem`** 完成原子替换（对齐原「写 tmp 再 rename」）。落盘 JSON 形态**复刻者照抄**（`segments[]` 按入参顺序，`sequence_id` 为下标）。注意磁盘键名是 snake_case，需用自定义 `CodingKeys` 或 `JSONEncoder.keyEncodingStrategy = .convertToSnakeCase`，且 `audio_start_time/audio_end_time/duration` 为 `nil` 时**省略**（对齐原 `skip_serializing_if = Option::is_none`）；`sequence_id` 为额外注入字段：

```json
{
  "version": "1.0",
  "last_updated": "<ISO8601 now>",
  "total_segments": 2,
  "segments": [
    {
      "id": "transcript-<uuid>",
      "text": "Hello world",
      "timestamp": "<ISO8601>",
      "audio_start_time": 0.0,
      "audio_end_time": 1.5,
      "duration": 1.5,
      "sequence_id": 0
    }
  ]
}
```

> 实现提示：定义一个落盘专用的 `TranscriptsFileDTO`（含 `version/last_updated/total_segments/segments`），段用一个带 `sequence_id` 的内层 DTO，`Optional` 字段用 `encodeIfPresent`。**不要**直接编码 §3.2 的 `TranscriptSegment`（它含 `speaker/confidence` 等不属于磁盘契约的字段）。

#### 8.3.4 splitSegmentAtSilence（长段在静音处切分）

把超过 `maxSamples` 的语音段在「最低能量窗口（静音）」处切开，避免硬切丢词。魔法常量与算法照搬（能量/RMS 计算可用 `vDSP_rmsqv`）：

```text
SAMPLE_RATE           = 16000
ENERGY_WINDOW         = SAMPLE_RATE/10   // 100ms 能量窗（1600 样本）
SEARCH_RADIUS         = SAMPLE_RATE*3    // 目标点 ±3 秒搜索
SILENCE_RMS_THRESHOLD = 0.02             // 低于此 RMS 视为静音
FALLBACK_OVERLAP      = SAMPLE_RATE      // 找不到静音时 1 秒重叠

若 total <= maxSamples → 原样返回 [segment]
msPerSample = (endMs - startMs) / total
pos = 0；while pos < total：
  remaining = total - pos
  若 remaining <= maxSamples → 把 [pos...] 作为最后一块（endMs 用原段 endMs），break
  target = pos + maxSamples
  searchStart = max(target - SEARCH_RADIUS, pos + SAMPLE_RATE)        // 至少离 pos 1 秒
  searchEnd   = min(target + SEARCH_RADIUS, total - ENERGY_WINDOW)
  在 [searchStart, searchEnd] 内以 10ms（160 样本）步长滑 100ms 窗，
    记录 RMS 最小的窗，bestSplit = 该窗中心；找不到则 bestSplit = target
  若 bestRMS <= SILENCE_RMS_THRESHOLD：在 bestSplit 处净切（chunkEnd = bestSplit）
    否则：chunkEnd = min(bestSplit + FALLBACK_OVERLAP, total)（带 1 秒重叠以防切词）
  推入子段（时间戳按 msPerSample 线性换算：subStartMs = startMs + pos*msPerSample，
                                       subEndMs   = startMs + chunkEnd*msPerSample）
  pos = chunkEnd            // 静音切则不重叠；重叠切则 pos 跳到含重叠的末尾
```

---

### 8.4 音频文件导入（AudioImportService.swift）

职责：选择/校验一个外部音频文件 → 拷进新会议文件夹 → 解码 → 重采样到 16kHz 单声道 → VAD 切分 → 逐段转录 → 建会议 + 写库 + 写 transcripts.json/metadata.json。全程通过进度流向 UI 汇报，可取消。UI 侧按 `ConfigModel.betaFeatures` 做 Beta 门控（见 §17/§21）。

#### 8.4.1 并发护栏与取消模型

原 Rust 用 `static AtomicBool` + RAII `ImportGuard`（CAS false→true，`Drop` 清标志）保证「同一时刻只允许一个导入」。Swift 版用 **actor 隔离的状态 + Task 取消**等价实现：

```swift
@globalActor actor AudioImportService {
    static let shared = AudioImportService()

    private var currentTask: Task<ImportResult, Error>?   // 当前导入任务；非 nil = 进行中（等价 IMPORT_IN_PROGRESS）

    /// 进度流（替代 Tauri import-progress 事件）。
    private var progressContinuations: [UUID: AsyncStream<ImportProgress>.Continuation] = [:]

    var isInProgress: Bool { currentTask != nil }         // 等价 is_import_in_progress

    func cancel()                                         // currentTask?.cancel()（等价 IMPORT_CANCELLED 置位）
}
```

要点：
- actor 隔离保证 `start()` 入口处「若 `currentTask != nil` → 抛 `.alreadyInProgress`（"Import already in progress"）」是原子的（替代 CAS）。
- 取消信号 = `Task.cancel()`；流程各阶段以 `try Task.checkCancellation()` 检查（替代原各阶段开头读 `IMPORT_CANCELLED`）。`Task` 结束（成功/失败/取消）后在 `defer` 里把 `currentTask = nil`（等价 `Drop` 清标志），保证即使抛错也清。
- 原「CPU 密集步骤放 `tokio::task::spawn_blocking`」→ Swift 把解码/重采样/VAD 放到 actor 外的后台执行（`Task.detached` 或专用串行队列 / `nonisolated` 工具函数），避免阻塞，并在每步后 `await` 回 actor 推进度。

#### 8.4.2 对外数据结构（进度/结果/错误事件载荷）

```swift
struct AudioFileInfo: Sendable { var path: String; var filename: String; var durationSeconds: Double; var sizeBytes: UInt64; var format: String }
struct ImportProgress: Sendable { var stage: String; var progressPercentage: Int; var message: String } // stage: copying/decoding/resampling/vad/transcribing/saving/complete
struct ImportResult: Sendable { var meetingID: String; var title: String; var segmentsCount: Int; var durationSeconds: Double }
struct ImportWarning: Sendable { var warning: String; var details: String? }
// ImportError/ImportStarted 在 Swift 版直接用 throws + AsyncStream 终止表达，无需独立类型（见 §8.4.5）
```

> 映射：原 6 个 serde 结构里，`ImportError`（`{error}`）→ Swift `throws` 抛出的 `ImportError: Error` 枚举；`ImportStarted`（`{message}`）→ `start()` 是 `async` 直接返回 `ImportResult` 或在「立即返回 + 后台跑」模式下返回一个进度 `AsyncStream`（见 §8.4.10）。`ImportWarning`（0 段语音时）作为进度流里一个特殊事件或单独 `warnings` 回调。

#### 8.4.3 公共/内部方法签名（签名形态）

```swift
extension AudioImportService {
    func isInProgressValue() async -> Bool                    // = isInProgress
    func cancel()
    nonisolated func validate(url: URL) throws -> AudioFileInfo       // 见 §8.4.4
    private nonisolated func extractDurationFromMetadata(url: URL) throws -> Double  // 只探元数据，不全解码

    /// 启动导入：返回进度流；最终结果/错误经流终止 + 一个 result 回调或 await 句柄传出。
    func start(sourceURL: URL, title: String,
               language: String?, model: String?, provider: String?) -> AsyncThrowingStream<ImportProgress, Error>

    private func runImport(sourceURL: URL, title: String,
                           language: String?, model: String?, provider: String?,
                           emit: @escaping @Sendable (ImportProgress) -> Void) async throws -> ImportResult

    private func createMeetingWithTranscripts(title: String, segments: [TranscriptSegment], folderPath: String) async throws -> String
    private func writeImportMetadata(folder: URL, meetingID: String, title: String,
                                     durationSeconds: Double, audioFilename: String, source: String) throws
}
```

> 引擎初始化 `get_or_init_whisper` / `get_or_init_parakeet` / `get_configured_model` 在 Swift 版**不在本服务内重复实现**——它们已是 §9/§10 引擎 actor 的职责。本服务通过 §9 的 `TranscriptionService.engine(for:requestedModel:)` 拿到已加载的引擎（见 §8.7）。

#### 8.4.4 validate(url:)（校验 + 取信息）

```text
1. 文件不存在（FileManager.fileExists）→ 抛 .fileNotFound
2. 扩展名小写后不在 audioExtensions → 抛 .unsupportedFormat（错误信息列出支持格式）
3. attributesOfItem 取 sizeBytes
4. sizeBytes > maxFileSizeBytes → 抛 .fileTooLarge（提示最大 20GB）
5. filename = url.deletingPathExtension().lastPathComponent（无扩展名的文件名）；空则 "Imported Audio"
6. duration：先 extractDurationFromMetadata(url:)（快路径）；失败则 warn 后退化为
   AudioDecoder.decode(url:) 全解码取 durationSeconds
7. 返回 AudioFileInfo{ path, filename, durationSeconds, sizeBytes, format = 扩展名大写 }
```

`extractDurationFromMetadata`：用 `AVURLAsset(url:)`，读 `asset.load(.duration)`（或同步 `asset.duration` 取 `CMTime`）→ `CMTimeGetSeconds`。若 `duration` 不可用/为 0 则抛错，由上层触发全解码后备。注意：某些 MP3 的容器时长不可靠或缺失，会走后备全解码——这是预期行为（对齐原 Symphonia 读 `n_frames` 缺失走后备）。

> 映射：原 `extract_duration_from_metadata` 用 Symphonia probe 读 `sample_rate` 与 `n_frames` 算时长。Swift 版直接用 `AVAsset.duration`（`CMTime`），更简单且无需读帧数。

#### 8.4.5 start（编排 + 收尾 + 终态）

```text
1. 若 isInProgress（currentTask != nil）→ 抛 .alreadyInProgress（"Import already in progress"）
2. useParakeet = (provider == "parakeet")
3. 建进度 AsyncThrowingStream；currentTask = Task { try await runImport(... emit: 推进度 ...) }
4. defer-on-completion：Task 结束后（成功/失败/取消）：
   - await BatchTranscriptionSupport.unloadEngineAfterBatch(useParakeet:)  // 无论成功/失败/取消都卸（除非录音中）
   - currentTask = nil
5. 终态映射（替代 import-complete / import-error 事件）：
   - 成功 → runImport 返回 ImportResult；进度流以 .finish() 正常终止；result 经 await 句柄/回调传出
   - 失败/取消 → 进度流以 .finish(throwing: error) 终止（取消时 error = CancellationError → 上层转 "Import cancelled"）
```

> 对齐原 `start_import`：第 5 步「无论成功/失败/取消都卸引擎」必须放在 `runImport` 之后、终态判定之前，且录音中跳过卸载（由 `unloadEngineAfterBatch` 内部判断）。

#### 8.4.6 runImport 全流程（含进度百分比映射）

每个阶段开头先 `try Task.checkCancellation()`（替代读 `IMPORT_CANCELLED`）；取消时若已建文件夹会 `FileManager.removeItem(at:)` 清理，再抛 `CancellationError`。CPU 密集步骤（拷贝/解码/重采样/VAD）在后台执行（actor 外），避免阻塞。

```text
[5%]  copying    "Creating meeting folder..."
       base = RecordingPreferences.defaultRecordingsFolder()         // §7
       meetingFolder = AudioFileLayout.createMeetingFolder(base: base, title: title, isRecording: false)  // §7
[10%] copying    "Copying audio file..."
       destFilename = "audio.\(原扩展名 ?? "mp4")"
       后台 FileManager.copyItem(at: sourceURL, to: meetingFolder/destFilename)
[15%] decoding   "Decoding audio file..."
       后台 AudioDecoder.decode(url: dest, progress: cb)
       进度映射：overall = 15 + Int(decodePct * 0.05)  → 15..20
[20%] resampling "Converting audio format..."
       后台 decoded.toWhisperFormat(progress: cb)
       进度映射：overall = 20 + Int(resamplePct * 0.05) → 20..25
[25%] vad        "Detecting speech segments..."
       后台 VAD.getSpeechChunks(samples16kMono, redemptionTimeMs: vadRedemptionTimeMs, progress: cb)  // §6/§8.6
       进度映射：overall = 25 + Int(vadPct * 0.05)      → 25..30
       cb 返回 !Task.isCancelled 作为「是否继续」给 VAD（VAD 阶段也可取消，见 §8.6）
       —— 记录段时长分布诊断日志（avg/min/max/总语音占比，前 10 段细节）
       —— 若 0 段：经进度流发一个 ImportWarning（"No speech detected"），仍建空会议，不报错
[30%] transcribing "Loading transcription engine..."
       engine = await TranscriptionService.shared.batchEngine(useParakeet: useParakeet, requestedModel: model)  // §8.7
       长段切分：对每个 samples.count > maxSegmentSamples(25s) 的段调 splitSegmentAtSilence
       得到 processableSegments
[30..80%] 逐段转录：
       progress = 30 + Int(Double(i)/Double(processableCount) * 50)
       跳过 < 1600 样本（<100ms）的段
       parakeet：text = try await engine.transcribe(seg.samples, language: nil, task: .transcribe).first?.text；conf 记 0.9
       whisper ：segs = try await engine.transcribe(seg.samples, language: language, task: 见 §9);
                  text = 拼接；conf = avg(置信度)
       text 去空白后非空才收进 allTranscripts:(text, startMs, endMs)，并累计 conf
[85%] saving     "Creating meeting..."
       segments = BatchTranscriptionSupport.createTranscriptSegments(allTranscripts)（再回填 confidence）
       meetingID = try await createMeetingWithTranscripts(title:, segments:, folderPath:)
[90%] saving     "Writing transcript files..."
       try? BatchTranscriptionSupport.writeTranscriptsJSON(folder:, segments:)   // 失败仅 warn
       try? writeImportMetadata(folder:, meetingID:, title:, durationSeconds:, audioFilename: destFilename, source: "import")  // 失败仅 warn
[100%] complete  "Import complete"
       返回 ImportResult{ meetingID, title, segmentsCount: segments.count, durationSeconds }
```

要点（照搬）：
- 拷贝目标固定命名 `audio.<ext>`，扩展名取不到时用 `mp4`。
- 转录引擎只初始化/加载一次（不是每段重载）——由 §8.7 的 `batchEngine` 保证。
- Whisper 段有真实置信度；Parakeet 不提供置信度，统一记 `0.9`。
- 语言 `language` 只传给 Whisper；Parakeet 不接受语言参数（`transcribe` 的 `language: nil`，见 §10）。
- 0 段语音不是错误（与 retranscription 不同，见 §8.5），导入仍成功，发 `ImportWarning`。

#### 8.4.7 createMeetingWithTranscripts（建会议 + 事务写库）

`meetingID = "meeting-\(UUID().uuidString)"`，`now = ISO8601 字符串`。在**一个 GRDB 写事务**里完成（遵守 §2.3 铁律：闭包内只用 `db`，不再调 `dbPool`；命名参数字典）：

```swift
try await dbPool.write { db in
    try db.execute(sql: """
        INSERT INTO meetings (id, title, created_at, updated_at, folder_path)
        VALUES (:id, :title, :createdAt, :updatedAt, :folderPath)
        """, arguments: ["id": meetingID, "title": title, "createdAt": now,
                         "updatedAt": now, "folderPath": folderPath])
    for seg in segments {
        try db.execute(sql: """
            INSERT INTO transcripts (id, meeting_id, transcript, timestamp, audio_start_time, audio_end_time, duration)
            VALUES (:id, :meetingId, :transcript, :timestamp, :start, :end, :duration)
            """, arguments: ["id": seg.id, "meetingId": meetingID, "transcript": seg.text,
                             "timestamp": seg.timestamp, "start": seg.audioStartTime,
                             "end": seg.audioEndTime, "duration": seg.duration])
    }
}
```

> 对齐原绑定顺序：meeting 用 `(meetingID, title, now, now, folderPath)`；transcript 用 `(segment.id, meetingID, segment.text, segment.timestamp, audio_start_time, audio_end_time, duration)`。整个 `dbPool.write` 闭包本身即事务（提交在闭包正常返回时自动发生），等价原 `tx.commit()`。**禁止**用数组位置参数（铁律 #1）。

#### 8.4.8 引擎与模型解析的差异（保留语义，落到 §8.7）

原 import 的 `get_or_init_whisper` / `get_or_init_parakeet` / `get_configured_model` 在 Swift 版由 §8.7 的 `batchEngine` + `configuredModel` 实现，**但 import 特有的回退语义必须保留**：

- `get_configured_model` 查库 `SELECT provider, model FROM transcript_settings WHERE id = '1'`（GRDB：`String.fetchOne` + 命名参数；这里 `id` 是字面量 `'1'`，照搬）：
  - 行存在且 `provider` 与请求类型匹配（whisper 对应 `localWhisper`/`whisper`，parakeet 对应 `parakeet`）→ 返回库里 `model`；
  - 否则（provider 不匹配 / 无行）→ **回退默认模型**（`defaultParakeetModel` 或 `defaultWhisperModel`），**不报错**。
- **与 retranscription 的关键差异**：import 在 provider 不匹配时「回退默认模型」不报错；retranscription 的 Whisper 版会在 provider 非 Whisper 时**报错**（见 §8.5.6）。这个差异必须保留。

#### 8.4.9 writeImportMetadata（原子写）

写 `<folder>/metadata.json`（先 `.metadata.json.tmp` 再原子替换）。完整 JSON（照抄；键名 snake_case）：

```json
{
  "version": "1.0",
  "meeting_id": "<meeting_id>",
  "meeting_name": "<title>",
  "created_at": "<ISO8601 now>",
  "completed_at": "<ISO8601 now>",
  "duration_seconds": 1800.0,
  "audio_file": "audio.mp4",
  "transcript_file": "transcripts.json",
  "status": "completed",
  "source": "import"
}
```

#### 8.4.10 import 的对外接口（替代 Tauri 命令）

原 5 个 `#[tauri::command]` → `AudioImportService` 方法 + UI 状态模型 `ImportDialogModel`（§2.2/§21）调用：

- `select_and_validate_audio_command` → 由 SwiftUI 视图用 `.fileImporter(isPresented:allowedContentTypes:)`（`allowedContentTypes` 由 `audioExtensions` 转 `UTType(filenameExtension:)`）弹文件选择；用户选定后调 `validate(url:)`；用户取消则 `.fileImporter` 返回 cancel（等价原 `Ok(None)`）。非沙盒分发无需 security-scoped bookmark（见 §4.6）。原 `tauri_plugin_dialog::blocking_pick_file` + `spawn_blocking` 不复刻。
- `validate_audio_file_command` → `validate(url:)`（用于拖拽导入：`.onDrop` 拿到 URL 后直接校验）。
- `start_import_audio_command` → `start(sourceURL:title:language:model:provider:)`：actor 内若已在进行直接抛错；否则建后台 `Task` 跑 `runImport`，**立即返回进度 `AsyncStream`**（等价原「立即返回 ImportStarted{"Import started"} + 后台 spawn + 事件汇报」）。UI `for try await p in stream { ... }` 消费进度，流终止即结束。
- `cancel_import_command` → `cancel()`：无进行中导入时可静默返回或抛 `.notInProgress`（对齐原「无进行中导入 → 报错」）；否则 `currentTask?.cancel()`。
- `is_import_in_progress_command` → `isInProgress`（actor 属性，`await` 读）。

---

### 8.5 重转录（RetranscriptionService.swift）

职责：对一场**已存在**会议，找到其文件夹里的原始音频，用（可能不同的）语言/模型/provider 重新转录，并**覆盖**该会议在数据库与磁盘上的旧转录。UI 同样按 Beta 门控暴露。整体流程与 import 极相似（解码→重采样→VAD→逐段转录→写），主要差异在「找音频」「覆盖而非新建」「0 段语音视为错误」。

#### 8.5.1 并发护栏与常量

```swift
@globalActor actor RetranscriptionService {
    static let shared = RetranscriptionService()
    private var currentTask: Task<RetranscriptionResult, Error>?   // 等价 RETRANSCRIPTION_IN_PROGRESS
    var isInProgress: Bool { currentTask != nil }
    func cancel()                                                  // currentTask?.cancel()（等价 RETRANSCRIPTION_CANCELLED）
}
// 复用 BatchTranscriptionConstants.vadRedemptionTimeMs (2000) 与 maxSegmentSamples (25*16000)
```

注意：retranscription **没有** `maxFileSizeBytes` 校验（音频是本地已录的，假定可信）。并发护栏、取消语义与 import 同构（actor 隔离 + Task 取消 + `defer` 清 `currentTask`）。

#### 8.5.2 对外数据结构

```swift
struct RetranscriptionProgress: Sendable { var meetingID: String; var stage: String; var progressPercentage: Int; var message: String } // stage: decoding/vad/transcribing/saving/complete
struct RetranscriptionResult: Sendable { var meetingID: String; var segmentsCount: Int; var durationSeconds: Double; var language: String? }
// RetranscriptionError{meetingID,error} → 抛出的 Error（流终止时携带 meetingID 上下文）
// RetranscriptionStarted{meetingID,message} → start() 立即返回的进度流 + meetingID
```

#### 8.5.3 方法签名（签名形态）

```swift
extension RetranscriptionService {
    func isInProgressValue() async -> Bool
    func cancel()
    func start(meetingID: String, folderURL: URL,
               language: String?, model: String?, provider: String?) -> AsyncThrowingStream<RetranscriptionProgress, Error>
    private nonisolated func findAudioFile(folder: URL) throws -> URL          // 见 §8.5.4
    private func runRetranscription(meetingID: String, folderURL: URL,
               language: String?, model: String?, provider: String?,
               emit: @escaping @Sendable (RetranscriptionProgress) -> Void) async throws -> RetranscriptionResult
    private func writeRetranscriptionMetadata(folder: URL, meetingID: String,
               durationSeconds: Double, audioFilename: String) throws
}
```

> 同 import：引擎初始化与「configured model」解析（含 Whisper 版的报错语义）落到 §8.7，但保留 §8.5.6 描述的差异。

#### 8.5.4 findAudioFile（在会议文件夹里找音频）

```text
1. 先按固定优先顺序试常见文件名（命中即返回，FileManager.fileExists）：
   "audio.mp4","audio.m4a","audio.wav","audio.mp3","audio.flac","audio.ogg",
   "recording.mp4","audio.mkv","audio.webm","audio.wma"
2. 否则扫描整个文件夹（contentsOfDirectory），返回第一个扩展名落在 audioExtensions 的文件
3. 都没有 → 抛 .noAudioFile（"No audio file found in: <folder>"）
```

> 注记：优先文件名列表里仍保留 `audio.mkv/webm/wma`「以防万一磁盘上有旧文件」，但第 2 步扫描只接受 `audioExtensions`（已不含 mkv/webm/wma）。若优先列表命中 mkv/webm/wma 而 `AVAssetReader` 解不了，会在解码阶段抛 `.noAudioTrack`/解码错误——这是可接受的边界（Swift 版不支持这三格式）。

#### 8.5.5 runRetranscription 全流程（与 import 的差异点）

进度区间与 import 不同（重转录没有 copying/resampling 单列阶段，解码与转换都归 decoding，转录占 25..80）。每阶段开头 `try Task.checkCancellation()`：

```text
[5%]  decoding "Decoding audio file..."    audioURL = findAudioFile(folder)
       后台 AudioDecoder.decode(url: audioURL)
[15%] decoding "Converting audio format..." 后台 decoded.toWhisperFormat()
[20%] vad      "Detecting speech segments..."
       后台 VAD.getSpeechChunks(samples, redemptionTimeMs: 2000, progress: cb)
       进度映射：overall = 20 + Int(vadPct * 0.05) → 20..25
       0 段 → 直接抛 .noSpeechDetected（"No speech detected in audio file")  // ★与 import 不同：这是错误
[25%] transcribing "Loading transcription engine..."
       useParakeet → batchEngine(useParakeet:true)；否则 batchEngine(useParakeet:false)
       长段切分（splitSegmentAtSilence, 25s）
[25..80%] 逐段转录：progress = 25 + Int(Double(i)/Double(processableCount) * 55)；其余逻辑同 import
[80%] saving "Saving transcripts..."
       segments = BatchTranscriptionSupport.createTranscriptSegments(...)
       —— 在一个写事务里：先 DELETE 旧转录，再逐段 INSERT 新转录（见下）
[90%] saving "Writing transcript files..."
       try? writeTranscriptsJSON(folder:, segments:)                         // 失败仅 warn
       try? writeRetranscriptionMetadata(folder:, meetingID:, durationSeconds:, audioFilename:)  // 失败仅 warn
[100%] complete "Retranscription complete"
       返回 RetranscriptionResult{ meetingID, segmentsCount, durationSeconds, language }
```

覆盖写库（**单个 GRDB 写事务**，防数据丢失；遵守 §2.3 铁律）：

```swift
try await dbPool.write { db in
    try db.execute(sql: "DELETE FROM transcripts WHERE meeting_id = :meetingId",
                   arguments: ["meetingId": meetingID])
    for seg in segments {
        try db.execute(sql: """
            INSERT INTO transcripts (id, meeting_id, transcript, timestamp, audio_start_time, audio_end_time, duration)
            VALUES (:id, :meetingId, :transcript, :timestamp, :start, :end, :duration)
            """, arguments: ["id": seg.id, "meetingId": meetingID, "transcript": seg.text,
                             "timestamp": seg.timestamp, "start": seg.audioStartTime,
                             "end": seg.audioEndTime, "duration": seg.duration])
    }
}
```

`start` 的收尾与 import 同构：算好 `useParakeet` → 跑 `runRetranscription` → `unloadEngineAfterBatch(useParakeet:)`（无论成败，录音中跳过）→ 据结果以进度流正常终止（携带 `RetranscriptionResult`，含 `meetingID/segmentsCount/durationSeconds/language`）或 `.finish(throwing:)`（携带 `meetingID` 上下文的错误，等价原 `retranscription-error`）。

#### 8.5.6 模型解析的差异（configuredWhisperModel / configuredParakeetModel）

二者都查 `SELECT provider, model FROM transcript_settings WHERE id = '1'`，但行为不同（这是 retranscription 与 import 的核心差异，必须保留）：

- **Whisper 版**：若库里 `provider ∈ {localWhisper, whisper}` → 返回库里 `model`；**若是其它 provider（如 parakeet）→ 抛错**「Retranscription requires Whisper. Current provider '…' does not support retranscription with language selection.」；无行 → 回退 `defaultWhisperModel` 并 warn。
- **Parakeet 版**：`provider == "parakeet"` → 返回库里 `model`；否则（含无行）→ 回退 `defaultParakeetModel` 并 warn（**不报错**）。

> 即：Whisper 重转录强制要求 provider 是 Whisper 系（因为带语言选择，只有 Whisper 支持 `transcribe/translate` + language），而 import 在 provider 不匹配时只是回退默认不报错。引擎初始化（`batchEngine`）与 import 共用 §8.7 逻辑：取全局引擎 actor → 决定目标模型（显式 `model` 优先，否则查库）→ 当前已加载模型不匹配则先 `discoverModels()`（失败仅 warn）后 `loadModel(target)`。

#### 8.5.7 writeRetranscriptionMetadata（合并更新已有 metadata）

写 `<folder>/metadata.json`（原子：`.metadata.json.tmp` → 替换）。与 import 不同，它**保留已有字段**：

```text
若 metadata.json 已存在：读出 JSON 对象（[String: Any] 或 JSONSerialization），插入/覆盖三键：
  "retranscribed_at": <ISO8601 now>
  "status": "completed"
  "transcript_file": "transcripts.json"
否则新建完整对象（见下）。
```

新建时的完整 JSON（照抄）：

```json
{
  "version": "1.0",
  "meeting_id": "<meeting_id>",
  "created_at": "<ISO8601 now>",
  "completed_at": "<ISO8601 now>",
  "retranscribed_at": "<ISO8601 now>",
  "duration_seconds": 1800.0,
  "audio_file": "audio.mp4",
  "transcript_file": "transcripts.json",
  "status": "completed",
  "source": "retranscription"
}
```

> 实现提示：「保留已有字段」用 `JSONSerialization.jsonObject(with:)` 读成 `[String: Any]`，改三键后 `JSONSerialization.data(withJSONObject:)` 写回（不要用强类型 `Codable` 模型，否则会丢未知字段）。新建路径才用强类型 DTO。

#### 8.5.8 retranscription 的对外接口（替代 Tauri 命令）

原 3 个 `#[tauri::command]` → `RetranscriptionService` 方法：

- `start_retranscription_command` → `start(meetingID:folderURL:language:model:provider:)`：actor 内若已在进行 → 抛错；否则建后台 `Task` 跑 `runRetranscription`，**立即返回进度 `AsyncStream`**（等价原「立即返回 RetranscriptionStarted{meetingID, "Retranscription started"} + 后台 spawn」）。
- `cancel_retranscription_command` → `cancel()`（无进行中则静默/抛 `.notInProgress`）。
- `is_retranscription_in_progress_command` → `isInProgress`。

上游触发：retranscription 由会议详情页（§20）触发，需传入 `meetingID` 与会议文件夹 URL（由 `meetings.folder_path` 取，见 §3）。import 由文件对话框/拖拽触发。

---

### 8.6 批处理 VAD 救赎时间（魔法常量解释）

import 与 retranscription 都用 `vadRedemptionTimeMs = 2000`（毫秒），而实时管线（§6）用 400ms。原因：批处理是「整文件一次性喂给 VAD」，自然的句子/话题停顿常达 500ms–2s；若仍用 400ms 的救赎时间，VAD 会在每个自然停顿处把语音切碎成大量小段，损害转录质量。2000ms 能跨过这些停顿、把连续讲话合并成更长的段。

VAD 函数签名（来自 §6 音频管线对外暴露；底层用 FluidAudio `VadManager` 的 Silero CoreML/ANE，见 §4.2 / §10）：

```swift
enum VAD {
    /// samples 须为 16kHz 单声道 f32。redemptionTimeMs 决定停顿容忍。
    /// progress 回调：(vadProgress 0...100, segmentsFound) -> Bool；返回 false 请求 VAD 提前停止。
    static func getSpeechChunks(_ samples: [Float],
                               redemptionTimeMs: UInt32,
                               progress: @escaping @Sendable (Int, Int) -> Bool) throws -> [SpeechSegment]
}
```

回调返回 `false` 即请求 VAD 提前停止——import/retranscription 都把它接到 `Task.isCancelled` 上实现「VAD 阶段也可取消」（替代原各自的 `*_CANCELLED` 标志）：`progress: { _, _ in !Task.isCancelled }`。

> 实现注记：FluidAudio 的离线 `VadManager.segmentSpeech(_:)` 提供整段语音切分；「救赎时间」对应其 `VadConfig` 里的停顿/合并参数（**确切参数名以 Xcode Quick Help 实测为准**，见本章 notes）。若 FluidAudio 不暴露增量进度/可取消回调，则用「分块喂入 + 每块后检查 `Task.isCancelled`」自行实现进度与取消语义。

---

### 8.7 复用 §9 转录抽象（导入/重转录如何走批处理路径）

原 Rust 的 `transcription/`（`provider.rs` 的 `TranscriptionProvider` trait + `engine.rs` 的 `TranscriptionEngine` 枚举 + `worker.rs` 的实时并行工作线程池）是**统一转录抽象**的来源。在 Swift 版中，这一抽象**上移到 §9**：即奠基 §1.6 的 `protocol TranscriptionEngine`（统一 `loadModel/transcribe/stream`）+ 各引擎 `actor` 串行包裹 + WhisperKit 内置 `chunkingStrategy: .vad` + `concurrentWorkerCount` 并发。本节只说明 import/retranscription 如何**复用**它走「整文件批处理」路径。

关键点：**import/retranscription 不经过实时 worker 池**（原 `worker.rs` 服务的是实时录音消费端），而是「直接拿引擎 actor 逐段调用」的简化路径——与原 Rust 中 import/retranscription「直接拿 `WhisperEngine`/`ParakeetEngine` 逐段调」完全一致。

§9 给批处理暴露的入口（签名形态，落在 `TranscriptionService`）：

```swift
extension TranscriptionService {
    /// 批处理专用：取已加载目标模型的引擎 actor（whisper 或 parakeet），供 import/retranscription 逐段调。
    /// - 内部完成「configured model 解析（见 §8.4.8 / §8.5.6 的差异语义）→ 取全局引擎 actor →
    ///   当前模型 != 目标则 discoverModels()(失败仅 warn) + loadModel(target)」。
    /// - useParakeet 决定走 ParakeetEngine 还是 WhisperEngine。
    func batchEngine(useParakeet: Bool, requestedModel: String?, requireWhisperProvider: Bool = false) async throws -> any TranscriptionEngine
}
```

调用方差异通过参数表达：
- import 调 `batchEngine(useParakeet:requestedModel:)`（`requireWhisperProvider` 默认 `false` → provider 不匹配时回退默认，不报错）。
- retranscription 的 Whisper 路径调 `batchEngine(useParakeet:false, requestedModel:, requireWhisperProvider: true)`（provider 非 Whisper 时抛错，对齐 §8.5.6）。

引擎逐段调用对齐 §9/§10 的统一 `transcribe`：
- Whisper（§9）：`try await engine.transcribe(samples, language: language, task: 由语言偏好定 .transcribe/.translate) -> [TranscriptSegment]`；段携带真实置信度（`TranscriptionSegment.avgLogprob` 换算）。
- Parakeet（§10）：`try await engine.transcribe(samples, language: nil, task: .transcribe) -> [TranscriptSegment]`；无置信度，调用方统一记 `0.9`。

> 与 §9 的边界划分：本章只负责「批处理编排」（解码/VAD/逐段喂/写库/写盘/进度/取消）；「引擎如何加载模型、如何转录、置信度如何换算、`.vad` 并发」全在 §9/§10。两章的接缝就是上面的 `batchEngine` + 统一 `transcribe`。原 `engine.rs` 里 `get_or_init_whisper` 的复杂模型状态机（`ModelStatus` 的 `Available/Missing/Downloading/Error/Corrupted` 分支处理、目标不在列表取首个 `Available` 后备）属于 §9 的 Whisper 模型管理，本章不重复。

---

### 8.8 与录音落盘（§7）的关系（仅导入相关）

§7 的录音落盘器（`RecordingSaver` / `IncrementalSaver`，原 `recording_saver.rs`）是**实时录音**的落盘器，import/retranscription **不调用**它——它们用自己的 `writeImportMetadata` / `writeRetranscriptionMetadata` 和 `BatchTranscriptionSupport.writeTranscriptsJSON` 写盘。三者的关联仅在于**磁盘格式约定一致**，确保导入/重转录产出的会议文件夹与录音产出的看起来一样、能被同一套读取逻辑加载：

- 同样把音频文件放在会议文件夹（录音器命名见 §7；导入固定 `audio.<ext>`）。
- 同样写 `metadata.json` 与 `transcripts.json`，且都用「先写 `.<name>.tmp` 再原子替换」的写法。
- §7 的落盘器写出的 `metadata.json`（含 `transcript_file: "transcripts.json"`、`status`）与 `transcripts.json` 的键集合，与本章 import/retranscription 写出的对齐。

复刻者只需保证三条路径（录音 / 导入 / 重转录）产出的 `metadata.json` / `transcripts.json` schema 一致即可（分别见 §8.3.3、§8.4.9、§8.5.7，以及 §7 录音落盘）。

---

### 8.9 已废弃文件（不复刻）

原 Rust 的 `audio/stt.rs`（早期 screenpipe 风格 STT，依赖 deepgram/pyannote/screenpipe_core/candle_transformers，未在编译路径）、`audio/core-old.rs`、`audio/recording_saver_old.rs` 等废弃文件，在 Swift 版**不存在**（全新实现，无历史包袱）。复刻时忽略，对齐奠基 §1.5/§1.8「废弃文件不存在」的约定。

---

### 8.10 跨模块交互小结

- **上游输入**：import 由 SwiftUI `.fileImporter` / `.onDrop` 触发（UI 状态模型 `ImportDialogModel`，§21）；retranscription 由会议详情页（§20）触发，需传入 `meetingID` 与会议文件夹 URL（取自 `meetings.folder_path`，§3）。
- **解码与重采样**：二者都依赖 `AudioDecoder`（`AVAssetReader` 解码 + `AVAudioConverter` sinc 重采样下混，§8.2）与 §6 的 `audioToMono`/`resample`/`resampleAudio`。
- **VAD**：二者都调 §6 的 `VAD.getSpeechChunks`，救赎时间固定 2000ms（§8.6）。
- **转录引擎**：二者复用 §9/§10 的全局引擎 actor（`WhisperEngine`/`ParakeetEngine` 单例），逐段直接调统一 `transcribe`；批处理结束统一 `unloadEngineAfterBatch`（录音中则跳过卸载）。
- **落盘与入库**：二者都写 `transcripts.json` + `metadata.json`（原子写）并写 `meetings`/`transcripts` 表（import 是新建 + 事务插入，retranscription 是事务内 DELETE 后 INSERT 覆盖；均遵守 §2.3 GRDB 铁律）。
- **进度/取消通信**：import 经进度 `AsyncStream` 发 copying/decoding/resampling/vad/transcribing/saving/complete 各阶段；retranscription 发 decoding/vad/transcribing/saving/complete（均带 `meetingID`）。终态经流 `.finish()` / `.finish(throwing:)` 表达（替代原 complete/error/warning 事件）。命令均为「立即返回进度流 + 后台 Task + 流式汇报」的异步模式，并提供 `cancel()` 与 `isInProgress` 配套。
