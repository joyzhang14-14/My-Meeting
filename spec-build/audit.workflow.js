export const meta = {
  name: 'meetily-swift-gap-audit',
  description: '审计 CC 已建 Swift 项目，对照规格找出缺失/桩/损坏的功能，重点 UI',
  phases: [{ title: 'Audit', detail: '6 审计员并行深读代码+规格，产出结构化缺口' }],
}

const CODE = '/Users/joyzhang14/Projects/My-Meeting/MyMeeting'
const SPEC = '/Users/joyzhang14/Projects/My-Meeting/spec-build'
const BUILDLOG = '/Users/joyzhang14/Projects/My-Meeting/BUILD-LOG.md'

const GAP_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  properties: {
    area: { type: 'string' },
    gaps: {
      type: 'array',
      items: {
        type: 'object',
        additionalProperties: false,
        properties: {
          id: { type: 'string' },
          title: { type: 'string' },
          severity: { type: 'string', enum: ['P0', 'P1', 'P2'] },
          status: { type: 'string', enum: ['missing', 'stub', 'incomplete', 'broken'] },
          specRef: { type: 'string' },
          expected: { type: 'string' },
          current: { type: 'string' },
          implementation: { type: 'string' },
        },
        required: ['id', 'title', 'severity', 'status', 'specRef', 'expected', 'current', 'implementation'],
      },
    },
    notes: { type: 'string' },
  },
  required: ['area', 'gaps'],
}

const auditors = [
  {
    label: 'UI-detail-sidebar',
    area: 'UI：会议详情 + 侧边栏 + 会议列表操作（用户重点抱怨区）',
    read: `${CODE}/Views/MeetingDetailView.swift, ${CODE}/Views/SidebarView.swift, ${CODE}/Views/RootView.swift, ${CODE}/Views/Theme/Theme.swift, ${CODE}/App/AppModel.swift`,
    spec: `${SPEC}/20-ui-summary.md, ${SPEC}/17-ui-app.md`,
    focus: `用户明确反馈这块缺陷最多。逐项核对原项目（规格 §20 会议详情面板与按钮组 + Sidebar；§17 路由/全局状态）应有但当前缺失/简化的功能：① **会议删除按钮**（侧边栏右键菜单/滑动删除 + 详情页删除，调 MeetingRepository.deleteMeeting，含确认弹窗）；② **查看原数据/跳转按钮**（打开会议文件夹 NSWorkspace.open、查看原始 transcript JSON、查看/定位音频文件、open_meeting_folder 语义）；③ **可编辑标题** EditableTitle（当前是只读 Text，应可双击改名→saveMeetingTitle）；④ **导出摘要**（markdown 导出/另存）与 **复制**；⑤ **笔记 tab**（meeting_notes 表已存在但无 UI；原有 notes/[id] 笔记编辑）；⑥ **转写/摘要/笔记 多 tab 或分区切换**；⑦ **音频回放 + 点击转写段跳转**（audioStartTime 已存但无 AudioPlayer/seek）；⑧ **说话人标注显示**（speaker 字段 mic/system 未在 UI 区分）；⑨ **侧边栏搜索**（FTS5 search-transcripts 后端有，UI 无；应有搜索框→searchTranscripts→结果跳转）；⑩ **重命名/排序/分组/右键上下文菜单**；⑪ **重新生成摘要/取消生成**（当前只有一次性 Generate，无 regenerate/cancel/result_backup 回退）；⑫ **富文本可编辑摘要**（当前只读块渲染，原 BlockNote 可编辑并保存回结构化数据，对应规格 §20 数据驱动结构化编辑 List/ForEach($sections)+BlockRow+macOS26 TextEditor）。对每条判断 status(missing/stub/incomplete/broken) 并给 SwiftUI 实施指引（具体视图/调用哪个已存在的 Repository/Service 方法）。`,
  },
  {
    label: 'UI-recording-transcript',
    area: 'UI：录音主页 + 实时转录展示 + 设备/电平/语言/权限警告',
    read: `${CODE}/Views/RecordingHomeView.swift, ${CODE}/Views/RootView.swift, ${CODE}/App/AppModel.swift, ${CODE}/App/MenuBarController.swift`,
    spec: `${SPEC}/18-ui-recording.md, ${SPEC}/17-ui-app.md`,
    focus: `对照规格 §18（录音控制与转录展示，原 §19 的 20+ 组件）核对缺失/简化：① **设备选择 UI** DeviceSelection（麦克风/系统音频设备下拉 + 实时电平，绑 AudioDeviceService）；② **音频后端选择器** AudioBackendSelector（SCK vs CoreAudio tap 切换）；③ **电平条** AudioLevelMeter（标准+紧凑，绑 LevelMonitor 的电平流）；④ **语言选择** LanguageSelection（转录语言下拉，99 种 + auto-translate；当前 BUILD-LOG 说语言固定 auto-translate）；⑤ **录音状态条** RecordingStatusBar（计时/状态/转录队列）；⑥ **录音偏好设置面板** RecordingSettings；⑦ **权限缺失警告** PermissionWarning（麦克风/屏幕录制未授权时提示+跳系统设置）；⑧ **蓝牙回放失真警告** BluetoothPlaybackWarning；⑨ **录音合规提示** ComplianceNotification；⑩ **置信度指示** ConfidenceIndicator（transcript 段置信度小圆点）；⑪ **分块处理进度** ChunkProgressDisplay；⑫ **虚拟化转录视图** VirtualizedTranscriptView（长列表性能；当前用 LazyVStack 直显 liveSegments，dedup/虚拟化是否足够）；⑬ **实时转写去重/确认段算法**（原 TranscriptContext 缓冲去重，BUILD-LOG 说未重建）；⑭ **暂停/恢复录音 UI**、**会议命名**。给每条 status + SwiftUI 实施指引。`,
  },
  {
    label: 'UI-settings-models-onboarding',
    area: 'UI：设置面板 + 模型管理 + 首启引导 + 导入对话框 + 更新',
    read: `${CODE}/Views/SettingsView.swift, ${CODE}/App/OnboardingModel.swift, ${CODE}/App/AppModel.swift, ${CODE}/App/UpdaterService.swift`,
    spec: `${SPEC}/19-ui-settings.md, ${SPEC}/21-ui-onboarding.md`,
    focus: `对照规格 §19（模型管理与设置，原 §20）+ §21（引导/导入/更新，原 §22）核对：① **完整设置 Tab 结构**（当前 SettingsView 只有 Summary/Transcription/Models 简版）；② **转录模型管理器** Whisper/Parakeet 各自的列表/下载进度条/删除/重试/取消/校验 UI（绑 WhisperEngine/ParakeetEngine）；③ **Qwen3-ASR 模型管理 UI**（§11，引擎本身是否接入待引擎审计员判定，UI 侧是否有入口）；④ **Built-in AI(MLX) 模型管理 UI**（§13，当前 MLX 未实现，UI 是否有占位/入口）；⑤ **摘要 provider 完整配置**（Ollama/Claude/Groq/OpenAI/OpenRouter/Gemini/自定义 OpenAI 端点测试，API key 输入存 Keychain）；⑥ **转录 provider 配置**（含云端流式 ElevenLabs/AssemblyAI/Deepgram 的 API key 输入，§12）；⑦ **录音偏好 UI**（目录选择/打开/音频后端/通知开关）；⑧ **通知设置 UI**（consent/勿扰/测试通知）；⑨ **分析同意 + 透明页 UI**；⑩ **beta 功能开关**；⑪ **首启引导 4 步 UI**（当前只有 OnboardingModel 无视图：权限/模型下载/数据库导入选择/偏好）；⑫ **数据库导入 UI**（首启检测旧库→选择导入 vs 新建，DatabaseSetup 后端已有，UI 缺）；⑬ **音频导入进度 UI**（当前仅 importing 标志无进度条）；⑭ **崩溃恢复 UI**（IncrementalSaver checkpoint 恢复对话框）；⑮ **更新 UI**（Sparkle 检查更新入口；BUILD-LOG 说移除了菜单栏更新入口）。给每条 status + 实施指引。`,
  },
  {
    label: 'engine-completeness',
    area: '转录引擎完整性：Qwen3-ASR / 云端流式 / 重转录 / 双路 / 实时事件',
    read: `${CODE}/Transcription/TranscriptionService.swift, ${CODE}/Transcription/TranscriptionEngine.swift, ${CODE}/Transcription/Qwen3ASR/QwenEngine.swift, ${CODE}/Transcription/Whisper/WhisperEngine.swift, ${CODE}/Transcription/Parakeet/ParakeetEngine.swift, ${CODE}/Audio/Import/AudioImportService.swift, ${CODE}/Audio/Recording/RecordingManager.swift`,
    spec: `${SPEC}/09-whisper.md, ${SPEC}/11-local-asr-extra.md, ${SPEC}/12-cloud-streaming.md, ${SPEC}/08-audio-import.md`,
    focus: `BUILD-LOG 明示多项延后。核对：① **Qwen3-ASR 引擎**（QwenEngine.swift 存在 102 行——判断是真实接入 soniqo/speech-swift 还是桩/未注册到 TranscriptionService 路由；依赖是否在 project.yml）；② **云端流式转录全缺失**（§12 ElevenLabs Scribe v2 / AssemblyAI Universal-3 / Deepgram，URLSessionWebSocketTask + StreamingTranscriptionEngine 协议；当前无 CloudStreaming 目录）——这是整块 missing，给完整实施清单（三家端点/鉴权/消息协议见规格 §12）；③ **重转录 RetranscriptionService 缺失**（§8，对已录会议换引擎/语言重转）；④ **双路录音 48k/16k 未实现**（BUILD-LOG 阶段3.7：录音被简化为 16k mono CAF，规格要求录音保留 48k 全量 + 转录 16k 双路）；⑤ **实时转录事件流/确认段**是否完整（RecordingManager 如何把段推 UI）；⑥ **引擎路由**（TranscriptionService 按 transcript_settings.provider 分发，parakeet 是否真接入、是否回退 whisper）；⑦ **语言/翻译**（auto-translate 固定 vs 可选语言）；⑧ **WhisperKit 模型 discoverModels 嵌套目录 bug**（BUILD-LOG 已知未改）。给每条 status + 实施指引（引用规格 §N.x）。`,
  },
  {
    label: 'summary-mlx-templates',
    area: '摘要 + 本地 LLM(MLX) + 模板系统 + 结构化输出',
    read: `${CODE}/Summary/SummaryService.swift, ${CODE}/Summary/Providers/SummaryProvider.swift, ${CODE}/Summary/Providers/AnthropicProvider.swift, ${CODE}/Summary/Providers/OpenAICompatibleProvider.swift, ${CODE}/Summary/Providers/OllamaProvider.swift, ${CODE}/Summary/Templates/TemplateService.swift`,
    spec: `${SPEC}/13-summary-engine.md, ${SPEC}/14-cloud-llm.md, ${SPEC}/15-summary-service.md`,
    focus: `核对：① **MLX 本地 built-in AI 全缺失**（§13，进程内 MLX 摘要 + MLXStructured 约束解码 + swift-huggingface 模型下载/管理；当前无 Summary/BuiltInAI，默认 provider builtin-ai 不可用需用户改云端）——整块 missing，给实施清单（mlx-swift-lm/mlx-swift-structured/swift-huggingface/swift-transformers 四依赖 + LLMRegistry 候选模型 + 模型管理）；② **结构化输出强制**是否到位（OpenAI/Groq response_format json_schema strict、Anthropic output_config.format/tool_use、Ollama format=schema；BUILD-LOG 说 streamNotes 是非流式回退）；③ **模板驱动摘要塑形未接入**（§13，按模板 section 定制 prompt/schema；当前固定 SummaryResponse）；④ **摘要 取消/备份/重生成**（api_cancel_summary、result_backup 回退、regenerate；SummaryService 是否实现 cancel）；⑤ **自定义 OpenAI 端点 + Gemini**（custom 返回 nil、gemini 用 OpenAI 兼容待实测）；⑥ **聚合正确性**（多 chunk 同名分区累加 + People 去重，§15.7）；⑦ **流式摘要**（云端 streamNotes 非流式回退是否影响体验）。给每条 status + 实施指引。`,
  },
  {
    label: 'audio-data-notif-analytics',
    area: '音频系统深度 + 数据层接线 + 通知 + 分析',
    read: `${CODE}/Audio/Pipeline/VoiceActivityDetector.swift, ${CODE}/Audio/Pipeline/AudioPipeline.swift, ${CODE}/Audio/Recording/RecordingSaver.swift, ${CODE}/Persistence/TranscriptRepository.swift, ${CODE}/Persistence/MeetingRepository.swift, ${CODE}/Notifications/NotificationService.swift, ${CODE}/Analytics/AnalyticsService.swift`,
    spec: `${SPEC}/06-audio-pipeline.md, ${SPEC}/07-recording.md, ${SPEC}/16-notifications-analytics.md, ${SPEC}/03-persistence.md`,
    focus: `核对实现深度与接线：① **真 Silero VAD 缺失**（BUILD-LOG：当前用 RMS 能量门限兜底 0.02/0.01，规格要求 FluidAudio VadManager Silero CoreML；影响转写质量，用户已反馈"部分杂乱"）；② **双路录音落盘**（RecordingSaver 是否只存 16k mono，规格要 48k 全量录音）；③ **回放同步时间戳**（audioStartTime/audioEndTime/duration/speaker 是否完整写库供回放跳转）；④ **FTS5 搜索接线到 UI**（TranscriptRepository.searchTranscripts 是否实现 + 是否有 UI 调用）；⑤ **PostHog 分析真接入 vs 桩**（BUILD-LOG：AnalyticsService 是本地日志桩，无 PostHog 依赖；全部 track_* 事件是否真从 UI 触发）；⑥ **通知设置/勿扰/测试通知 是否有 UI 触发**（NotificationService 后端在，UI 入口）；⑦ **降噪 NoiseSuppressor 透传**（rnnoiseApplyEnabled=false，DeepFilterNet3 可选未接）；⑧ **响度归一化/limiter 为 vDSP 近似**（非精确，是否影响录音质量）。给每条 status + 实施指引。`,
  },
]

phase('Audit')

const buildPrompt = (a) => `你是资深 macOS Swift 代码审计师 + 项目规划师。任务：审计一个由 AI（CC）按规格复刻的 Swift 项目，找出**原项目应有、但当前实现缺失 / 仅桩 / 不完整 / 损坏**的功能，输出结构化缺口清单，供另一个 CC 实例据此逐项补全。

审计范围（本次你只负责这一块）：**${a.area}**

## 必读
1. 当前已建代码（逐个 Read，判断真实实现程度，不要只看文件名）：
   ${a.read}
2. 对应的 Swift 复刻规格（"应有的功能"权威参考；注意「原 §N」指更早的 Tauri/Next 文档）：
   ${a.spec}
3. 构建日志（CC 自述做了/延后了什么，含已知 bug 与务实简化）：${BUILDLOG}
   —— 重点看与本审计区相关的"假设/偏离""延后""待实测""已知待改进"段落。

## 审计要点（逐项核对）
${a.focus}

## 判定与输出
- 对每个功能点，**实际打开代码确认**后判定 status：
  - missing = 完全没有对应代码/文件；
  - stub = 有壳但空实现/返回空/return []/TODO；
  - incomplete = 有实现但缺关键能力/分支/UI 入口；
  - broken = 有实现但接线错误/不会被触发/会报错。
- 不要把"已正确实现"的列进来。只列真实缺口。
- severity：P0=核心功能不可用或用户已抱怨（如会议删除、查看原数据、本地AI不可用、转写质量）；P1=重要功能缺失影响体验；P2=打磨项。
- specRef 给本文档新章号（如 §20.6）并可附「原 §21.6」。
- current 要具体到 文件:行 或「无此文件」。
- implementation 要可执行：指明新建/改哪个 SwiftUI 视图或服务、调用哪个**已存在**的 Repository/Service/Engine 方法（先 grep 确认方法已存在）、关键 API、是否需新依赖。

把所有缺口通过 StructuredOutput 返回（area + gaps[] + notes）。notes 里写：本区整体完成度评估（一句话）+ 是否有你不确定需人工复核的点。`

const results = await parallel(auditors.map((a) => () =>
  agent(buildPrompt(a), {
    label: a.label,
    phase: 'Audit',
    agentType: 'general-purpose',
    schema: GAP_SCHEMA,
  })
))

const ok = results.filter(Boolean)
const totalGaps = ok.reduce((n, r) => n + (r.gaps ? r.gaps.length : 0), 0)
log(`审计完成：${ok.length}/${auditors.length} 区，共 ${totalGaps} 个缺口`)
return { audits: ok }
