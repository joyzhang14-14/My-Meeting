
### UI：会议详情 + 侧边栏 + 会议列表操作

> **本区评估**：本区整体完成度评估：会议详情/侧边栏/列表操作仅完成约 25%——只有「列表展示 + 选中查看 + 一次性生成摘要 + 只读块渲染」可用，用户重点抱怨的删除、打开原数据文件夹、改名、搜索、复制/导出、笔记、音频回放、停止/重生成、可编辑摘要等 12 项几乎全缺，且绝大多数对应的 Repository/Service 方法（deleteMeeting/updateMeetingTitle/searchTranscripts/MeetingNoteRepository/SummaryService.cancel/result_backup 回退/updateMeetingSummary）后端均已就绪，缺口集中在 UI 接线层，补全成本主要在 SwiftUI 视图。需人工复核的点：(1) UI-SPEAKER-LABEL——录音链路是否真把 mic/system 写入 transcripts.speaker（BUILD-LOG 阶段3采样率统一16k、管线直产转录段，speaker 是否被实际填充未确认，若恒为 nil 则该项降为 P2 且需后端补标注）；(2) UI-AUDIO-PLAYBACK——音频统一 16k mono CAF 可回放，但导入会议(import 路径)是否生成 folderPath/audio.caf 需确认，若导入不落音频文件则导入会议无法回放；(3) MeetingDetails 未携带 folderPath，所有依赖文件夹路径的功能（打开文件夹/音频回放）须额外调 getMeetingMetadata 取 Meeting.folderPath，建议补全 MeetingDetails 或在 model 层合并。

#### `P0` UI-DETAIL-DELETE — 会议删除功能完全缺失（侧边栏右键/滑动删除 + 详情页删除 + 确认弹窗）
- **状态**：缺失　**规格**：§20.7.2（原 §21）会议增删改 handleDelete + §20.6 MeetingDetailModel
- **期望**：侧边栏每个会议项支持删除（hover 删除按钮 / .contextMenu / 滑动删除），走 confirmationDialog 二次确认；详情页也可删除；调用 MeetingRepository.deleteMeeting(id:)（ON DELETE CASCADE 自动清 transcripts/summary）；删当前选中会议则 selectedMeetingID=nil；ValueObservation 自动从列表移除。
- **现状**：SidebarView.swift:41-50 ForEach 仅渲染一个 Button(openMeeting) + listRowBackground，无任何删除入口、无 .contextMenu、无 .swipeActions、无 confirmationDialog。MeetingDetailView.swift 无删除按钮。AppModel.swift 无 deleteMeeting 包装方法。
- **补全做法**：MeetingRepository.deleteMeeting(id:) async throws -> Bool 已存在（Persistence/MeetingRepository.swift:78）。在 AppModel 加 func deleteMeeting(_ id:String) async（调 repo，删的是 selectedMeetingID 时 openHome()）。SidebarView 给 meeting Button 加 .contextMenu{ Button("Delete",role:.destructive) } 或 .swipeActions，用 @State deleteTarget + .confirmationDialog 二次确认。详情页 toolbar 加删除菜单项。删除后列表由现有 startMeetingsObservation 的 ValueObservation 自动刷新，无需手动 filter。

#### `P0` UI-DETAIL-OPEN-FOLDER — 查看原数据/打开录音文件夹/定位音频按钮缺失（open_meeting_folder 语义）
- **状态**：缺失　**规格**：§20.6.5 TranscriptButtonGroup「Recording」按钮 + §20.6 MeetingDetailModel.openMeetingFolder
- **期望**：详情页转录区按钮组含「Recording」按钮，用 NSWorkspace 打开会议录音文件夹（folderPath），便于查看原始 transcript/定位 audio.caf 音频文件。
- **现状**：MeetingDetailView.swift 无任何打开文件夹/定位音频按钮。全工程仅 App/AppConstants.swift 提到 NSWorkspace，Views/ 下零处使用。另注：MeetingDetails（Models/Meeting.swift:17）未携带 folderPath 字段，详情页 getMeeting 拿不到路径。
- **补全做法**：录音文件夹路径在 Meeting.folderPath（Models/Meeting.swift:10），音频固定为 {folderPath}/audio.caf（Audio/Recording/IncrementalSaver.swift:45）。MeetingDetails 不含 folderPath，需在详情页另调 MeetingRepository.getMeetingMetadata(id:)（已存在，MeetingRepository.swift:34）取 Meeting.folderPath。加按钮 Button{ if let p=meta.folderPath { NSWorkspace.shared.open(URL(fileURLWithPath:p)) } }。folderPath 为空（导入/旧会议）时禁用按钮。

#### `P1` UI-AUDIO-PLAYBACK — 音频回放 + 点击转写段跳转(seek)缺失（audioStartTime 已存但无播放器）
- **状态**：缺失　**规格**：§20.6.4 转录段 timestamp=audioStartTime + 原 §21 音频回放
- **期望**：详情页提供音频回放控件，点击某转写段按其 audioStartTime seek 到对应播放位置。
- **现状**：MeetingDetailView.swift:62 仅把 audioStartTime 格式化为时间戳 Text 展示，不可点；全工程无 AVAudioPlayer/AVPlayer/AudioPlayer（grep 零命中）。
- **补全做法**：录音音频在 {Meeting.folderPath}/audio.caf（IncrementalSaver.swift:45）。新建轻量 @Observable AudioPlayerModel 包 AVAudioPlayer(contentsOf:)，暴露 play/pause/seek(to:Double)。转录段 Text 改为 Button{ player.seek(to: t.audioStartTime ?? 0) }。导入会议无 folderPath 时隐藏播放器。需 import AVFoundation（系统框架，无新第三方依赖）。注意：当前音频统一 16k mono CAF（BUILD-LOG 阶段3 偏离3），可正常回放。

#### `P1` UI-DETAIL-EDITABLE-TITLE — 可编辑标题 EditableTitle 缺失（当前只读 Text，无法双击改名）
- **状态**：缺失　**规格**：§20.2.4 EditableTitleView + §20.6 MeetingDetailModel.saveTitle
- **期望**：详情页标题可编辑：hover 显示编辑笔→进入 TextField(axis:.vertical) 编辑态，失焦或回车提交→调 updateMeetingTitle 落库；禁空标题。
- **现状**：MeetingDetailView.swift:41 Text(d.title).font(.largeTitle.bold()) 纯只读；navigationTitle 也只读。无 EditableTitleView 文件，无编辑态、无提交回调。
- **补全做法**：MeetingRepository.updateMeetingTitle(id:newTitle:) async throws -> Bool 已存在（MeetingRepository.swift:53）。新建 Views 中 EditableTitleView（@Binding isEditing + onCommit），或直接在 MeetingDetailView 用 @State editing/@State titleDraft + 条件渲染 TextField；onSubmit 时 trim 非空校验后 await repo.updateMeetingTitle，并刷新 details。改完触发 ValueObservation 同步侧栏标题。

#### `P1` UI-DETAIL-EXPORT-COPY — 导出摘要(.md)与复制摘要/复制转录按钮缺失
- **状态**：缺失　**规格**：§20.6.3 SummaryUpdaterButtonGroup（Save/Copy）+ §20.5 exportMarkdown + §20.6.5 复制转录
- **期望**：摘要面板有 Copy 按钮（整篇 Markdown 写 NSPasteboard）；详情页/转录区有 Copy Transcript 按钮；摘要支持 .fileExporter 导出 .md（convertToMarkdown 规则：分区→## title、heading1→###、heading2→####、bullet→-、text→段落）。
- **现状**：MeetingDetailView.swift 无 Copy/Export 按钮，转录区（:59-69）无复制入口。全 Views/ 无 NSPasteboard / fileExporter / exportMarkdown。
- **补全做法**：无现成 exportMarkdown，需按 §20.5 规则在 SummaryResponse/SummaryContentView 侧实现一个 markdown 拼接函数（纯本地，无依赖）。Copy：NSPasteboard.general.clearContents();setString(md,forType:.string)。转录复制：把 d.transcripts.map 拼 "[MM:SS] text" \n 连接写剪贴板。导出：.fileExporter(isPresented:document:contentType:.plainText)。均为新建 UI + 本地字符串处理，无新依赖。

#### `P1` UI-NOTES-TAB — 笔记 tab 完全缺失（meeting_notes 表与 Repository 已就绪，零 UI）
- **状态**：缺失　**规格**：§20.6.0 注 + §20.1 MeetingNotesPanel（落 meeting_notes 表）
- **期望**：详情页含「笔记」分区/tab，用 TextEditor 编辑 Markdown，双存 notes_markdown/notes_json 落 meeting_notes 表（原 /notes/[id]）。
- **现状**：MeetingDetailView.swift 无笔记入口、无 TextEditor、无 MeetingNoteRepository 引用（grep 命中的 'MeetingNote' 实为 SummaryResponse.MeetingNotes，非笔记表）。
- **补全做法**：MeetingNoteRepository.getNote(meetingID:)/saveNote(meetingID:markdown:json:) 均已存在（Persistence/MeetingNoteRepository.swift:8/13），MeetingNote 模型已就绪（Models/MeetingNote.swift）。新建 MeetingNotesPanel：onAppear 调 getNote 装载 notesMarkdown，TextEditor 编辑，失焦/保存按钮调 saveNote。挂到 §UI-DETAIL-TABS 的分段控件下。无新依赖。

#### `P1` UI-SIDEBAR-RENAME-MENU — 会议重命名 + 右键上下文菜单缺失
- **状态**：缺失　**规格**：§20.7.2 handleEditConfirm 改标题 + 会议项 hover/右键菜单
- **期望**：侧边栏会议项支持重命名（hover 编辑按钮 / contextMenu，受控 sheet 或内联 TextField，回车保存 Esc 取消，禁空标题）→ updateMeetingTitle；上下文菜单聚合重命名/删除/打开文件夹等操作。
- **现状**：SidebarView.swift:41-50 会议项无 .contextMenu、无 hover 操作按钮、无 renameTarget/重命名 sheet。
- **补全做法**：MeetingRepository.updateMeetingTitle(id:newTitle:)（MeetingRepository.swift:53）已存在。给会议 Button 加 .contextMenu{ Button("Rename"); Button("Delete",role:.destructive); Button("Open Folder") }；renameTarget:Meeting? 驱动 .sheet 内 TextField 编辑（trim 非空校验）。复用 UI-DETAIL-DELETE/OPEN-FOLDER 的方法。注：排序/分组规格未要求（仅 created_at desc 单根文件夹），不构成缺口。

#### `P1` UI-SIDEBAR-SEARCH — 侧边栏转录搜索缺失（FTS5 searchTranscripts 后端已就绪，UI 无搜索框）
- **状态**：缺失　**规格**：§20.7.1 SidebarModel.search + §20.7.2 搜索框 + §3.5 FTS5
- **期望**：侧边栏顶部搜索框，输入触发 searchTranscripts，结果在列表中过滤/高亮 matchContext 并可点击跳转到命中会议。
- **现状**：SidebarView.swift 无 TextField 搜索框、无 searchQuery 状态、无 searchResults 渲染。AppModel 无 search 方法。
- **补全做法**：TranscriptRepository.searchTranscripts(query:) async throws -> [TranscriptSearchResult]（FTS5Pattern+MATCH）已存在（Persistence/TranscriptRepository.swift:46），返回含 matchContext。在 AppModel 加 searchQuery/searchResults/isSearching + func search(_:)；SidebarView 顶部加 TextField(.onChange→Task search)，结果区渲染命中会议（高亮 matchContext）点击 openMeeting。无新依赖。

#### `P1` UI-SUMMARY-EDITABLE — 富文本可编辑摘要缺失（当前只读块渲染，无法编辑/保存回结构化数据）
- **状态**：不完整　**规格**：§20.5 RichTextBlockEditor（List/ForEach($sections)+BlockRow）+ §20.4 SummaryView + §20.6 saveSummary
- **期望**：摘要为结构化数据驱动可编辑：List{ForEach($sections){Section{ForEach($blocks){BlockRow(TextField/TextEditor)}}}}，编辑回写 @Observable，Save 按钮（脏时变绿）→ toResultJSON 落 summary_processes.result；含加块/加分区/删除/重排/撤销重做。
- **现状**：MeetingDetailView.swift:117-169 SummaryContentView 是纯只读渲染（Text/blockView switch），无任何 TextField/TextEditor 绑定、无 Save、无 isDirty、无 AggregatedSummary 可观察模型、无 toResultJSON。
- **补全做法**：落库侧 SummaryRepository.updateMeetingSummary(meetingID:summary:) / updateProcessCompleted（Persistence/SummaryRepository.swift:101/49）已存在可承接保存。需新建 §20.2.2 AggregatedSummary(@Observable, sections:[SummarySectionVM]) + fromResultJSON/toResultJSON、§20.5 RichTextBlockEditor、§20.5.1 BlockRow（TextField(axis:.vertical) 绑 $block.content）、Save 按钮（isDirty 变绿，调 updateMeetingSummary）。撤销重做用 @Environment(\.undoManager)。工作量最大。无新第三方依赖（macOS26 TextEditor/TextField 即可，富文本 AttributedString 可选）。

#### `P1` UI-SUMMARY-REGEN-CANCEL — 重新生成摘要 / 取消生成缺失（无 Stop 按钮、无 regenerate、不利用 result_backup 回退）
- **状态**：不完整　**规格**：§20.6.2 Generate/Stop + §20.6 regenerateSummary（result_backup 回退）
- **期望**：生成中显示「Stop」按钮调 cancel；有摘要时可「Regenerate」重生成，失败/取消时从 summary_processes.result_backup 回退上一版。
- **现状**：MeetingDetailView.swift:23-33 toolbar 只有一次性「Generate Summary」按钮，generating 时仅禁用+转圈，无 Stop/取消入口；无 Regenerate 按钮；generate() 用本地 180 次轮询（:98-108），未接 SummaryService.cancel。
- **补全做法**：SummaryService.cancel(meetingID:)（Summary/SummaryService.swift:56）已存在并已写 updateProcessCancelled；SummaryRepository 的 createOrResetProcess 已自动把旧 result 备份到 result_backup，updateProcessCancelled/Failed 已 COALESCE(result_backup,result) 回退（SummaryRepository.swift:39/75/90）——回退链路后端已具备，缺的是 UI。加 Stop 按钮（generating 时调 model.summary.cancel(meetingID:)）；加 Regenerate 按钮（再次走 generate 即触发 createOrReset 的备份逻辑）。无新依赖。

#### `P2` UI-DETAIL-TABS — 转写/摘要/笔记 多 tab 或分区切换缺失（当前单页竖排堆叠）
- **状态**：不完整　**规格**：§20.6.0 MeetingDetailView（转录|摘要|笔记 Picker/TabView）+ §20.6.1/20.6.4 两栏
- **期望**：详情页用分段控件（Picker/TabView：转录|摘要|笔记）或左转录右摘要两栏布局切换三块内容。
- **现状**：MeetingDetailView.swift:37-75 把摘要卡片与转录卡片竖向堆在一个 ScrollView 里，无 tab/分段切换、无笔记区、无 HSplitView 两栏。
- **补全做法**：用 @State selectedTab + Picker(.segmented) 或 TabView 切换 SummaryPanel/TranscriptPanel/MeetingNotesPanel；或按 §20.6.0 用 HSplitView 左右两栏。纯 SwiftUI 重构，依赖前述 UI-NOTES-TAB。

#### `P2` UI-SPEAKER-LABEL — 说话人标注未在 UI 区分（speaker mic/system 字段被忽略）
- **状态**：不完整　**规格**：§20.6.4 转录段 + §3.2 speaker 字段（M8）
- **期望**：转录段按 speaker（'mic'|'system'）在 UI 区分显示（颜色/标签/对齐）。
- **现状**：MeetingDetailView.swift:60-67 ForEach 渲染转录时只用 audioStartTime+text，未读取 t.speaker。TranscriptItem.speaker 已由 getMeeting 填充（MeetingRepository.swift:26）但 UI 丢弃。
- **补全做法**：数据已就绪（TranscriptItem.speaker，Models/Meeting.swift:32）。在转录行加一个 speaker 标签/色块：speaker=="system" 用一种色、"mic" 另一种。纯 UI，无需后端改动。注意：当前录音链路是否真写入 mic/system 区分需人工复核（见 notes）。


### UI: 录音主页 + 实时转录展示 + 设备/电平/语言/权限警告 (spec §18)

> **本区评估**：本区整体完成度评估：约 25%——闭环可跑通（录音→实时段→落库），但 §18 规定的 20+ 组件目录 MyMeeting/Views/Recording/ 整个不存在，仅在 RecordingHomeView/SettingsView 内塞了最小内联实现；设备选择、电平条、后端选择、权限警告卡、合规/蓝牙提示、虚拟化/流式/分页转录视图、99 语言长表、缓冲去重算法均缺失。底层服务层多已就绪（AudioDeviceService.availableDevices、LevelMonitor/SimpleLevelMonitor 电平流、AudioBackendStore、PermissionService、RecordingManager pause/resume/stop 均存在），UI 补全大多是「绑已有服务」而非从零造服务，这点降低了补全难度。

需人工复核的不确定点：(1) UI-REC-10 实时去重算法——当前靠 saver 的 sequenceID 去重，BUILD-LOG 第264行提到「部分杂乱」，是否需重建 §17.4.5 完整缓冲算法取决于实测重复/乱序段是否成问题，建议先实测再决定优先级。(2) UI-REC-04 语言切换即时同步——TranscriptionService 无 setLanguagePreference 方法，录音中切语言能否生效需确认引擎是否每段读最新偏好。(3) RecordingStateModel.Phase 只有 3 态 vs spec §17.5 的 7 态 RecordingStatus，UI-REC-11/05 的 stopping/processing/saving 过渡态需先扩展状态模型才能做；这跨 §17/§18 边界，可能与「§17 状态模型」审计区重叠，避免重复补。(4) 多处类型缺失（SelectedDevices/TranscriptSegmentData/AudioOutputInfo/ChunkStatus），补 UI 前需先建对应类型。

#### `P1` UI-REC-01 — DeviceSelectionView 设备选择 UI 完全缺失
- **状态**：缺失　**规格**：§18.4 (原 §19)
- **期望**：麦克风/系统音频两个设备下拉 (Picker/Menu)，刷新按钮，蓝牙/类别元数据标注，内嵌电平条与 AudioBackendSelectorView，onDeviceChange 回写 SelectedDevices(micDevice/systemDevice)。下拉项 value 用带后缀 id '\(name) (input)'，'default' 映射为 nil。
- **现状**：无此文件 (MyMeeting/Views/Recording/ 整个目录不存在)。RecordingHomeView.swift 录音控制条只有会议名输入框 + Start 按钮，无任何设备选择。AppModel.startRecording 第119行写死 recordingManager.start(mic: nil, system: nil, …)，永远用默认设备。
- **补全做法**：新建 MyMeeting/Views/Recording/DeviceSelectionView.swift。数据源调用已存在的 AudioDeviceService.availableDevices() throws -> [AudioDevice] (Audio/Devices/AudioDeviceService.swift:11)；AudioDevice 已有 .input/.output 与 id (Audio/Devices/AudioDeviceTypes.swift)。蓝牙判定可复用 InputDeviceKind 的 kAudioDeviceTransportTypeBluetooth (Audio/Devices/InputDeviceKind.swift:28) 或按名称启发式。需新增 AppModel.selectedDevices: SelectedDevices 状态并让 startRecording 把选中设备 resolve 后传入 recordingManager.start(mic:system:)（注意 start 签名收 AudioDevice? 而非名称）。SelectedDevices 类型当前不存在，需新建。

#### `P1` UI-REC-04 — LanguageSelectionView 99 语言长表缺失，当前仅 9 项硬编码
- **状态**：不完整　**规格**：§18.7 / §18.8 (原 §19)
- **期望**：Languages.long 共 101 条 (99 语言 + auto + auto-translate)，独立 LanguageSelectionView，Parakeet provider 时过滤为仅 auto/auto-translate 并显示提示，选中说明区 (auto 黄/auto-translate 蓝/具体语言提示)，切换调 setSelectedLanguage 同步转录服务 + 埋点 + toast。
- **现状**：SettingsView.swift:95-105 TranscriptionSettingsTab 内联 languages 数组只有 9 条 (auto/zh/en/ja/ko/es/fr/de/auto-translate)，远少于规格要求的 101 条；无 Languages 常量文件；无 provider 过滤；无独立视图；切换只调 model.setLanguage (SettingsView.swift:128) 写 UserDefaults，未同步转录服务内存态 (TranscriptionService 无 setLanguagePreference 方法)。BUILD-LOG 第203行自述「语言固定 auto-translate」（导入路径）。
- **补全做法**：新建 MyMeeting/Views/Recording/Constants/Languages.swift（照 §18.7 精确顺序抄全 99 语言 code→name）+ LanguageSelectionView.swift。复用已存在的 resolveTranscriptionLanguage (Transcription/TranscriptionEngine.swift:9) 做三态映射。切换写 AppModel.setLanguage (AppModel.swift:99 已存在)。注意：spec 要求切语言即时同步转录服务，但 TranscriptionService 当前无 setLanguagePreference，录音中切语言不会生效——需评估是否补该方法或仅录音前生效。

#### `P1` UI-REC-07 — PermissionWarningView 权限缺失警告缺失（仅有阻塞式中文 alert）
- **状态**：缺失　**规格**：§18.14 / §18.19 (原 §19)
- **期望**：麦克风/屏幕录制权限缺失时琥珀色警告卡片，标题随缺失项变化，'Open Microphone Settings'/'Open Screen Recording Settings' 跳系统设置，始终有 Recheck 按钮，排查清单。双权限齐备不显示。由 TranscriptPanel 在非录音时渲染。
- **现状**：无此文件。仅 AppModel.startRecording (AppModel.swift:108-111) 在点 Start 后用阻塞式中文 errorMessage alert 提示缺麦克风权限；屏幕录制权限静默请求 (第112行 _ = requestScreenRecording())，从不警告用户。无非阻塞的常驻权限警告卡片、无跳系统设置按钮、无 Recheck。
- **补全做法**：新建 MyMeeting/Views/Recording/PermissionWarningView.swift。权限查询复用已存在的 PermissionService.microphoneStatus()/screenRecordingGranted() (Services/PermissionService.swift:10,24)。跳系统设置用 NSWorkspace.shared.open(URL(string: 'x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone')) / Privacy_ScreenCapture。挂到 RecordingHomeView 转写区顶部或新建 TranscriptPanel。onRecheck 重新调 PermissionService 查询并刷新 @State。

#### `P1` UI-REC-09 — VirtualizedTranscriptView 虚拟化转录视图缺失（无阈值切换/分页/点击跳转/流式）
- **状态**：不完整　**规格**：§18.11 / §18.10 (原 §19)
- **期望**：VirtualizedTranscriptView：>=10 段用 List/虚拟化分支、<10 用动画 LazyVStack；ScrollViewReader 自动滚底；流式打字机 (enableStreaming)；无限滚动分页 (onLoadMore/hasMore，会议详情用)；onSegmentTap 点击跳音频位置；cleanStopWords 清洗 + [Silence] 处理；'Listening...' 指示器；'Showing X of Y' 计数。
- **现状**：无此文件。RecordingHomeView.swift:86-106 transcriptArea 直接用 ScrollView+LazyVStack(ForEach rs.liveSegments)，仅 onChange(count) 滚到底。缺：虚拟化阈值切换、流式打字机、停用词清洗、[Silence] 处理、分页加载、onSegmentTap 点击跳转、Listening 指示器、计数文案。BUILD-LOG 第160行自述「用 liveSegments 直接显示」。
- **补全做法**：新建 MyMeeting/Views/Recording/VirtualizedTranscriptView.swift + TranscriptListView.swift。输入用 TranscriptSegmentData (spec §18.9，当前不存在，需新建该精简类型) 或直接复用 TranscriptSegment (Models/TranscriptSegment.swift)。cleanStopWords/cleanRepetitions/formatRecordingTime 纯函数放工具文件。自动滚动用 ScrollViewReader（RecordingHomeView 已有雏形可参考）。分页/点击跳转仅会议详情用，可后置但需留接口。

#### `P1` UI-REC-10 — 实时转写去重/确认段缓冲算法 (TranscriptModel) 未重建
- **状态**：缺失　**规格**：§17.4.5 / §18 概述 (原 TranscriptContext)
- **期望**：TranscriptModel：transcriptBuffer[sequenceId] 缓冲、连续序列取出、按 chunkStartTime+sequenceId 排序、staleThreshold=100ms 年龄分流、forceFlush、去重 (sequenceId Set 过滤)、10ms 防抖 processBufferedTranscripts、flushBuffer。
- **现状**：无 TranscriptModel 文件。AppModel 持有的是 §7 的 RecordingStateModel（thin），其 liveSegments 由 RecordingManager 直接 append（去重靠 saver 的 sequenceID，见 BUILD-LOG 第161行）。无 §17.4.5 的缓冲/乱序重排/年龄分流/防抖去重算法。BUILD-LOG 第158行明确「不重建 §17 富 TranscriptModel 缓冲去重算法」。
- **补全做法**：新建 MyMeeting/Models/TranscriptModel.swift 按 §17.4.5 实现 transcriptBuffer 缓冲去重算法，消费 RecordingManager/TranscriptionService 的转录段流。需先确认转录段携带 sequenceId/chunkStartTime（TranscriptSegment 字段需核对——可能缺 sequenceId）。这是较大的状态层工作，非纯 UI；可标注「若实时转写质量/重复段问题暴露再优先」。属人工复核项：当前 saver 去重是否已够用需实测。

#### `P2` UI-REC-02 — AudioBackendSelectorView 音频后端选择器缺失
- **状态**：缺失　**规格**：§18.5 (原 §19)
- **期望**：SCK vs CoreAudio tap 单选列表，默认推荐 screenCaptureKit，Active/Disabled 标签，info.circle 说明，底部固定说明文案；切换写偏好并对新会话生效。
- **现状**：无此文件。后端存储 AudioBackendStore.shared (Audio/Capture/AudioBackend.swift:33) 已存在且 current 默认 .screenCaptureKit，但没有任何 UI 暴露切换；用户无法改后端。
- **补全做法**：新建 MyMeeting/Views/Recording/AudioBackendSelectorView.swift。直接绑定已存在的 AudioBackendStore.shared.current (get/set 已实现) 与 AudioBackend.available / .name / .description (AudioBackend.swift)。无需新服务方法。按 §18.5 行为反转：两项均可选、SCK 推荐。可内嵌进 UI-REC-01 的设备视图系统音频区下方。

#### `P2` UI-REC-03 — AudioLevelMeterView 电平条 (标准+紧凑) 缺失
- **状态**：缺失　**规格**：§18.6 (原 §19)
- **期望**：AudioLevelMeterView(rms/peak/isActive/deviceName/size) 与 CompactAudioLevelMeter。对数缩放 logLevel=log10(level*9+1)，颜色阈值 <0.3 绿 <0.7 黄 否则红，活动脉冲点、峰值竖线、刻度线、百分比文字，.animation(.linear(0.15))。
- **现状**：无此文件。电平数据源 LevelMonitor.start(deviceNames:) -> AsyncStream<AudioLevelUpdate> 与 SimpleLevelMonitor 均已实现 (Audio/Pipeline/LevelMonitor.swift)，AudioLevelData/AudioLevelUpdate 类型已存在，但无视图消费这些流。
- **补全做法**：新建 MyMeeting/Views/Recording/AudioLevelMeterView.swift。用 GeometryReader+RoundedRectangle 绘制。绑定已存在的 LevelMonitor 或 SimpleLevelMonitor 的 AsyncStream（注意 LevelMonitor.start 是 throws，SimpleLevelMonitor.start 非 throws，二者都返回 AsyncStream<AudioLevelUpdate>）。AudioLevelData.rmsLevel/peakLevel 是 Float (LevelMonitor.swift:13)，spec 写 Double，实现时直接用 Float 即可。被 DeviceSelectionView 组合。

#### `P2` UI-REC-05 — RecordingStatusBar 录音状态条缺失
- **状态**：缺失　**规格**：§18.3 (原 §19)
- **期望**：独立 RecordingStatusBar：状态圆点(录音红脉冲/暂停橙) + 'Recording • MM:SS'/'Paused • MM:SS'，读 RecordingStateModel.activeDuration，淡入上滑过渡，粘顶 (.safeAreaInset)。
- **现状**：无独立组件。RecordingHomeView.swift:52-54 控制条内直接显示 formatTimestamp(rs.elapsed) 计时与会议名，无状态圆点脉冲、无 'Recording •' 文案、无粘顶状态条、无暂停态橙色文案样式。RecordingStateModel 只有 elapsed (TimeInterval)，无 spec 的 activeDuration 区分。
- **补全做法**：新建 MyMeeting/Views/Recording/RecordingStatusBar.swift，读 RecordingStateModel.elapsed/phase (Audio/Recording/RecordingStateModel.swift)。phase 已有 .recording/.paused，可直接驱动颜色。formatTimestamp 工具已在 RecordingHomeView 用到（确认其定义位置）。粘顶用 .safeAreaInset(edge: .top) 挂到 transcriptArea。

#### `P2` UI-REC-06 — RecordingSettingsView 录音偏好设置面板缺失
- **状态**：缺失　**规格**：§18.2 (原 §19)
- **期望**：设置面板：自动保存开关、保存文件夹卡片(Open Folder)、录音开始通知开关、默认麦克风/系统设备(内嵌 DeviceSelectionView)、文件格式提示、骨架屏，保存调 recordingPrefsService.set。
- **现状**：无此文件。SettingsView.swift 只有 Summary/Transcription/Models 三个标签页，无 Recording 标签页。RecordingPreferences 结构体与 load()/save() 已存在 (Audio/Recording/RecordingPreferences.swift)，但无 UI 读写偏好（saveFolder/autoSave/preferredMicDevice 等）。
- **补全做法**：新建 MyMeeting/Views/Recording/RecordingSettingsView.swift，或在 SettingsPage.Section 加 .recording 标签页。绑定已存在的 RecordingPreferences.load()/save(_:) (静态方法)。打开文件夹用 NSWorkspace.shared.open。通知开关用 @AppStorage('show_recording_notification')。内嵌 UI-REC-01。

#### `P2` UI-REC-08 — ConfidenceIndicator 置信度指示器不符规格（阈值/提示错误）
- **状态**：不完整　**规格**：§18.12 (原 §19)
- **期望**：独立 ConfidenceIndicator(confidence: Double, showIndicator: Bool)：8x8 圆点，4 档阈值 >=0.8 绿/High >=0.7 黄/Good >=0.4 橙/Medium 否则红/Low，.help/.accessibilityLabel 显示 'NN% confidence - <label>'，受 showConfidenceIndicator 偏好控制。
- **现状**：RecordingHomeView.swift:119-123 TranscriptRow 内联画圆点，但只有 3 档 (>=0.6 绿/>=0.3 黄/否则红)，与规格 4 档不符；无 tooltip/百分比/无障碍标签；不是独立可复用组件；无 showConfidenceIndicator 偏好开关控制显隐 (AppModel 无此偏好)。
- **补全做法**：新建 MyMeeting/Views/Recording/ConfidenceIndicator.swift 按 §18.12 4 档阈值。替换 TranscriptRow 第119-123行内联实现。TranscriptSegment.confidence 已是 Double? (使用处见 TranscriptRow)。新增 @AppStorage('showConfidenceIndicator') 偏好（spec §17.3 默认 true）控制显隐。

#### `P2` UI-REC-11 — 暂停/恢复 UI 状态反馈不完整 + 无 'Pausing/Resuming/Stopping' 过渡
- **状态**：不完整　**规格**：§18.1 (原 §19)
- **期望**：录音中按钮：暂停/恢复按钮上方浮出 'Pausing...'/'Resuming...' 小字，停止按钮浮出 'Stopping...'，Processing 旋转指示，波形条暂停时橙色 .opacity(0.6)，设备错误红底卡片含关闭按钮，按错误关键字归类 DeviceError。
- **现状**：RecordingHomeView.swift:44-60 录音中只有静态 Resume/Pause 文字按钮 + Stop，无 Pausing/Resuming/Stopping 过渡态文案，无 Processing 旋转指示，无 isStopping/isPausing 中间态，无设备错误归类卡片（错误统一走 AppModel.errorMessage 全局 alert）。波形仅顶部一个 symbolEffect 图标，无 barHeights 多条波形。
- **补全做法**：增强 RecordingHomeView.swift 控制条或新建 RecordingControlsView.swift (§18.1)。需在 RecordingStateModel 补 .stopping 等中间态（当前 Phase 只有 idle/recording/paused，无 stopping/processing/saving；spec §17.5 RecordingStatus 有 7 态）。pause/resume/stop 方法已存在 (RecordingManager.swift:158/166/112)。波形 barHeights 需父级按电平计算（依赖 UI-REC-03 电平流）。

#### `P2` UI-REC-12 — ComplianceNotificationView 录音合规提示缺失
- **状态**：缺失　**规格**：§18.16 (原 §19)
- **期望**：录音按钮上方浮出气泡，提醒告知参会者正在录音 (美国合规)，Later/Done 动作，按 anchorRect 定位 (按钮上方 100pt 居中)，0.3s 过渡，handleClose 延迟 200ms 调 onClose。
- **现状**：无此文件。代码中无任何合规/告知提示相关实现 (grep Compliance 无结果)。
- **补全做法**：新建 MyMeeting/Views/Recording/ComplianceNotificationView.swift。纯 UI 浮层，用 .overlay + GeometryReader 取按钮全局 frame。被侧边栏/录音按钮区使用。无需后端服务。可低优先（合规打磨项）。

#### `P2` UI-REC-13 — BluetoothPlaybackWarningView 蓝牙回放失真警告缺失（且无支撑 API）
- **状态**：缺失　**规格**：§18.15 (原 §19)
- **期望**：回放/详情场景周期检测当前音频输出设备，蓝牙则显示黄色警告，可关闭，checkInterval 默认 5s，蓝牙判定用 kAudioDevicePropertyTransportType。spec 标注「已实现未挂载，照实现」。
- **现状**：无此文件。且 AudioDeviceService 无 activeAudioOutput()/getActiveOutput 方法 (grep 无结果)——支撑该视图的「查当前输出设备」服务方法也缺失。AudioOutputInfo 类型不存在。
- **补全做法**：新建 MyMeeting/Views/Recording/BluetoothPlaybackWarningView.swift + 在 AudioDeviceService 补 activeAudioOutput() -> AudioOutputInfo（用 CoreAudioDevice 读默认输出设备 + kAudioDevicePropertyTransportType；InputDeviceKind.swift:28 已有蓝牙 transport 判定可参考）。spec 说未挂载，可仅实现不接线，最低优先。

#### `P2` UI-REC-14 — ChunkProgressView 分块处理进度面板缺失
- **状态**：缺失　**规格**：§18.13 (原 §19)
- **期望**：ChunkProgressView + ChunkProgressMini：进度条、四类统计 (Completed/Processing/Pending/Failed)、剩余时间估计、最近 10 个分块状态卡、暂停/恢复/取消按钮。spec 标注「已实现未挂载，照实现即可」。
- **现状**：无此文件。ChunkStatus/ProcessingProgress 类型不存在。
- **补全做法**：新建 MyMeeting/Views/Recording/ChunkProgressView.swift 按 §18.13 照实现（含 ChunkStatus/ProcessingProgress 类型）。spec 说未挂载，不必接线。纯 UI + 照搬算法 (completionPercentage/formatDuration)。最低优先。


### UI：设置面板 + 模型管理 + 首启引导 + 导入对话框 + 更新

> **本区评估**：整体完成度评估：本审计区（设置/模型管理/引导/导入/更新）是全项目完成度最低的区块之一——除一个三段式简版 SettingsView 外，规格 §19/§21 描述的几乎所有视图（独立五-Tab 设置、完整摘要 provider 配置、五态模型管理器、Built-in AI 管理、录音/通用偏好、beta/分析/通知设置、四步首启引导、数据库导入、音频导入对话框、崩溃恢复、关于页、权限告警条、更新入口）均缺失或仅桩，BUILD-LOG『文档化延后』段已自述 §21 整章 + §19 完整设置面板延后。\n\n需人工复核/不确定点：①spec 设的下载事件流统一为 AsyncStream(downloadEvents)，但实际引擎(Whisper/Parakeet/Qwen)用 progress 闭包回调——补 UI 时按现状用闭包即可，但 DownloadProgressToast/五态节流逻辑需相应改写，是否要把引擎改造成 AsyncStream 属架构取舍，建议人工确认。②多处 DatabaseSetup 方法名与 spec 不一致（importLegacy vs importAndInitialize、isFirstLaunch vs checkFirstLaunch），按实际方法接线即可，无功能缺口。③MOD-04(Built-in AI)、MOD-03(云端流式)、REC-02 的 transcript 预览依赖各自引擎/服务层(§13/§12/§7)落地，属引擎审计员判定范围，本清单仅标 UI 侧缺口与交叉依赖。④ONB-01 中 OnboardingModel 精简版与 §21.3 契约差距极大，补全工作量大且与 §13 摘要模型下载耦合（Gemma 下载在 MLX 未实现时需降级）。⑤严重度排序：MOD-04 与 ONB-01 标 P0（默认摘要 provider 不可用 + 首启无引导直接影响开箱），其余设置/导入/恢复类多为 P1。

#### `P0` MOD-04 — Built-in AI(MLX) 摘要模型管理 UI 与入口缺失
- **状态**：缺失　**规格**：§19.6（原 §20.6）/§13
- **期望**：摘要 provider==builtin-ai 时内嵌 BuiltInModelManagerView（列表/下载进度含 MB+速度/取消/删除/重试/五态），由 BuiltInAIService.listModels()/download/cancelDownload/delete + downloadEvents 驱动；provider 下拉含 builtin-ai 默认项（文案 'Built-in AI (Offline, No API needed)'）。
- **现状**：无 BuiltInModelManagerView 文件；无 BuiltInAIService（grep 全工程 0 命中）。SummarySettingsTab providers 数组无 builtin-ai。OnboardingModel.completeOnboarding 写 provider="builtin-ai" 但运行时无对应引擎/UI——默认摘要 provider 不可用（BUILD-LOG 确认 §13 MLX 延后）。
- **补全做法**：依赖 §13 BuiltInAIService 落地（重型 MLX 依赖，BUILD-LOG 标延后），属引擎审计范围。UI 侧：建 MyMeeting/Views/Settings/BuiltInModelManagerView.swift（五态卡片 + DownloadProgressInfo MB/速度），并在 SummaryModelConfigView provider 下拉加 builtin-ai。在引擎未就绪前，至少给 builtin-ai 一个占位入口提示『需先实现本地 AI』，避免默认 provider 静默不可用。标 P0 因默认摘要 provider 不可用直接影响开箱体验。

#### `P0` ONB-01 — 首启引导 4 步 UI 全部缺失（仅有状态机无任何视图）
- **状态**：缺失　**规格**：§21.2-§21.5（原 §22.2-22.5）
- **期望**：OnboardingView 步骤路由 + OnboardingContainer 外壳 + 四步视图（WelcomeStepView/SetupOverviewStepView/DownloadProgressStepView 双进度/PermissionsStepView 麦克风+系统音频）+ 共享视图（ProgressIndicatorView/PermissionRowView/StatusDotView）；根 App 据 onboardingModel.completed/databaseExists 条件渲染引导 vs 主界面。
- **现状**：无 Views/Onboarding/ 目录（任何文件）。OnboardingModel.swift 仅 33 行精简版：只有 statusOrDefault/loadStatus/saveStatus/resetStatus/completeOnboarding，无 currentStep/goNext/goPrevious/startBackgroundDownloads/permissions/onAppear/databaseExists 等 §21.3 契约字段方法。RootView.swift 直接渲染主界面，从不显示引导（无 completed 判定）。MyMeetingApp.swift 无引导分支。
- **补全做法**：新建 MyMeeting/Views/Onboarding/ 全套（OnboardingView/OnboardingContainer/Steps/Shared 按 §21.1 目录）。并大幅扩充 OnboardingModel（补 §21.3 全部字段/方法：currentStep+导航 clamp、startBackgroundDownloads(includeGemma:)、retryParakeetDownload、permissions 状态、onAppear 并行 loadStatus/checkDatabaseStatus/initializeDatabaseInBackground）。下载走 ParakeetEngine.downloadModel/retryDownload（已存在，progress 闭包）；摘要模型依赖 §13 BuiltInAIService（缺，见 MOD-04，可降级跳过 Gemma 下载）。权限走 PermissionService（Services/PermissionService.swift 已存在）。RootView/MyMeetingApp 加 if !onboarding.completed 渲染 OnboardingView 分支。标 P0：首启无引导，用户无模型下载/权限引导直接进主界面。

#### `P1` BETA-01 — Beta 功能开关 UI（BetaSettingsView）与 BetaFeatures 持久化缺失
- **状态**：缺失　**规格**：§19.8.2 / §19.11.2（原 §20.8.2）
- **期望**：BetaSettingsView：遍历 BetaFeatureCatalog 渲染功能卡（图标 + BETA 徽章 + 描述 + Toggle）；BetaFeatures(importAndRetranscribe:true) 经 @AppStorage("betaFeatures") 持久化。importAndRetranscribe 默认开启，控制音频导入入口可见性。
- **现状**：无 BetaSettingsView，无 BetaFeatures/BetaFeatureKey/BetaFeatureCatalog 类型（grep 0 命中）。SidebarView 的 Import Audio 按钮（SidebarView.swift:21）始终显示，未受 beta flag 门控。
- **补全做法**：新建 MyMeeting/Models/BetaFeatures.swift（照搬 §19.11.2 类型）+ MyMeeting/Views/Settings/BetaSettingsView.swift。@AppStorage 持久化。导入入口（SSidebarView + 拖拽）需读 betaFeatures.importAndRetranscribe 门控（对齐 ImportDialogModel.openImportDialog 的 beta 检查）。

#### `P1` DBIMP-01 — 数据库导入 UI（旧库检测→选择导入 vs 新建）缺失
- **状态**：缺失　**规格**：§21.6（原 §22.6）
- **期望**：LegacyDatabaseImportView（手动浏览导入：Browse/Import/Start Fresh，.sheet + interactiveDismissDisabled）+ HomebrewDatabaseDetectorView（自动检测双 Homebrew 路径，蓝色卡片 Yes,Import/No,Browse）；OnboardingModel.initializeDatabaseInBackground 静默自动检测旧库。
- **现状**：无 Views/DatabaseImport/ 目录。后端方法齐备但 UI 完全缺：DatabaseSetup 有 detectLegacyDatabase(selectedPath:)/checkDefaultLegacyDatabase()/checkHomebrewDatabase(path:)->DatabaseCheckResult?/importLegacy(mainDBURL:legacyDBURL:)/initializeFresh(mainDBURL:)（Persistence/DatabaseSetup.swift:71/85/91/42/31 确认）。BUILD-LOG §3 假设6 明示『引导 UI 选择导入 vs 新建在 §21 接入，届时改造 bootstrap』——当前 bootstrap 首启直接 initializeFresh，无选择。无 selectLegacyDatabasePath（NSOpenPanel）封装。
- **补全做法**：新建 MyMeeting/Views/DatabaseImport/LegacyDatabaseImportView.swift + HomebrewDatabaseDetectorView.swift。复用 DatabaseSetup 上述方法（注意 spec 命名 importAndInitialize/checkFirstLaunch 与实际 importLegacy/isFirstLaunch 不一致，按实际方法接线）。Browse 需补 NSOpenPanel 选择（DatabaseSetup 当前无 selectLegacyDatabasePath，需新增封装或 UI 内用 NSOpenPanel）。挂到 OnboardingModel/引导第3步前后。

#### `P1` IMP-01 — 音频导入对话框（选文件→配置语言/模型→进度→完成）缺失
- **状态**：不完整　**规格**：§21.8（原 §22.8）
- **期望**：ImportAudioDialog：文件卡（名/时长/大小/格式）+ 可编辑标题 + Advanced Options（语言 Picker + 模型 Picker，parakeet 强制 auto 禁用语言）+ 进度态（ProgressView+stage+%+message + Cancel）+ 错误态 Try Again；ImportDialogModel（beta 门控的打开入口）；ImportDropOverlay 拖拽覆盖层。
- **现状**：无 Views/Import/ 目录、无 ImportDialogModel、无 ImportDropOverlay。导入仅 SidebarView.swift:55 .fileImporter 选文件 → AppModel.importAudio（AppModel.swift:152）直接跑，无标题编辑、无语言/模型选择（语言固定走 languagePreference，BUILD-LOG §8『语言固定 auto-translate』）、无拖拽覆盖层、无 beta 门控。AudioImportService 有 validate/cancel/start(progress:) 但无 selectAndValidate/isImporting。
- **补全做法**：新建 MyMeeting/Views/Import/ImportAudioDialog.swift + ImportDropOverlay.swift + MyMeeting/Services/ImportDialogModel.swift（@Observable，beta 门控 openImportDialog）。复用 AudioImportService.validate/cancel/start(...progress:)（Audio/Import/AudioImportService.swift:14/18/21 确认）。模型列表走 TranscriptionService（discoverModels）。根 App .sheet + 根视图 .onDrop([.fileURL]) 接 ImportDropOverlay。AUDIO_EXTENSIONS 照搬 §21.8。进度态已有 importProgress（AppModel）可复用。

#### `P1` INFRA-01 — ConfigModel（设置/偏好/beta 跨视图状态模型）缺失
- **状态**：缺失　**规格**：§17 / §19.12（原 §20.12）
- **期望**：ConfigModel(@MainActor @Observable)：modelConfig/providerApiKeys/updateProviderApiKey/betaFeatures/toggleBetaFeature/isAutoSummary/notificationSettings/storageLocations/loadPreferences/updateNotificationSettings/transcriptModelConfig/modelConfigUpdates/broadcastModelConfig 等，经 .environment 注入，被本审计区几乎所有设置视图依赖。
- **现状**：无 ConfigModel（grep 0 命中）。BUILD-LOG 阶段5 偏离3 明示『§17 的 7 个 Context 模型未全建（ConfigModel/OllamaDownload/ImportDialog/PostProcessing 留待 §19/§21）』。现有设置视图直接 new SettingsRepository(dbPool:) 读写，无共享状态。
- **补全做法**：新建 MyMeeting/App/ConfigModel.swift（@MainActor @Observable）。聚合 SettingsRepository（已存在全部读写方法）+ Keychain（Services/Keychain.swift 已存在）+ NotificationService + BetaFeatures（@AppStorage）。在 MyMeetingApp/RootView 经 .environment 注入。这是 SET-02/PREF-01/BETA-01 等多项的前置依赖。

#### `P1` MOD-01 — 转录模型管理器五态卡片/取消/重试/校验 UI 缺失（Whisper/Parakeet/Qwen 共用规范）
- **状态**：不完整　**规格**：§19.4 / §19.4.1 / §19.5（原 §20.4/20.5）
- **期望**：ModelManagerView(Whisper)/ParakeetModelManagerView/Qwen3ASRModelManagerView：ModelCardView 按五态（available/missing/downloading/error/corrupted）渲染；含 Cancel 下载、Retry、Delete/Re-download（corrupted）、进度条文案『已下载MB/总MB』、300ms/5% 进度节流、Basic/Advanced 分组（Whisper）、Recommended 徽章、displayName 映射表。
- **现状**：SettingsView.swift:158-246 ModelsSettingsTab 单一 row()：仅三态（进度条/Ready+Delete/Download），无 error/corrupted 态、无 Cancel、无 Retry、无校验/重下载、无节流、无 Basic/Advanced 分组、无 Recommended 徽章、无 displayName 短名映射。
- **补全做法**：拆分新建 MyMeeting/Views/Settings/WhisperModelManagerView.swift（导出类型名 ModelManagerView）/ParakeetModelManagerView.swift/Qwen3ASRModelManagerView.swift + 共用 ModelCardView。注意：引擎当前用 progress 回调闭包（WhisperEngine.downloadModel(_:progress:)、ParakeetEngine.downloadModel(_:progress:)、QwenEngine.downloadModel(_:progress:)）而非 spec 描述的 downloadEvents AsyncStream——可保留闭包形态，但需补 error/corrupted 态展示。删除走 WhisperEngine.deleteModel/ParakeetEngine.deleteModel（已存在）。Parakeet 有 retryDownload(_:progress:)（已存在）；Whisper 无 cancelDownload/deleteCorruptedModel/retry——需在 WhisperEngine 补或 UI 内用重新 download 兜底（属引擎侧，标注交叉）。

#### `P1` MOD-03 — 转录 provider 云端流式（ElevenLabs/AssemblyAI/Deepgram）API Key 输入 UI 缺失
- **状态**：缺失　**规格**：§19.4.x（原 §20.4.x）/§12
- **期望**：TranscriptSettingsView 的 provider 选择含云端流式 elevenlabs/assemblyai/deepgram，三家无模型管理器而是 API Key 输入区（SecureField + 显隐 + 非空校验），保存调 saveTranscriptConfig + key 落 Keychain（saveTranscriptApiKey）。
- **现状**：SettingsView.swift:110-114 转录 provider Picker 仅 parakeet/qwen3-asr/localWhisper 三项，无任何云端 provider 选项与 key 输入。云端 provider 仅存在于数据/设备层（TranscriptSettings.swift/SettingsRepository.swift），UI 完全无入口。
- **补全做法**：在新 TranscriptSettingsView 的 provider Picker 增 elevenlabs/assemblyai/deepgram 三项；选中时渲染 API Key 输入区。复用已存在的 SettingsRepository.saveTranscriptApiKey(provider:apiKey:)/getTranscriptApiKey(provider:)（Persistence/SettingsRepository.swift:104/109 确认）。注：§12 流式转录引擎本身 BUILD-LOG 标延后，UI 侧 key 录入可先落库（引擎接入由引擎审计员跟踪）。

#### `P1` PREF-01 — General/偏好设置 UI（PreferenceSettingsView：通知开关/存储位置/分析授权）缺失
- **状态**：缺失　**规格**：§19.8.1（原 §20.8.1）
- **期望**：PreferenceSettingsView：通知开关（showRecordingStarted&&Stopped 联动 + updateNotificationSettings）、数据存储位置卡（Meeting Recordings 路径 + Open Folder）、内嵌 AnalyticsConsentSwitchView。
- **现状**：无 PreferenceSettingsView 文件。无 ConfigModel 提供 notificationSettings/storageLocations/loadPreferences/updateNotificationSettings。NotificationService（actor）已存在但无设置 UI 绑定通知开关。
- **补全做法**：新建 MyMeeting/Views/Settings/PreferenceSettingsView.swift。通知开关写 NotificationService 的 setConsent/show* 偏好（Notifications/NotificationService.swift 已有 consent/settings 落盘，BUILD-LOG §16）；存储位置用 DatabaseSetup.databaseDirectory()/openDatabaseFolder()（Persistence/DatabaseSetup.swift:101/104 确认）+ 录音目录 RecordingPreferences；内嵌 AnalyticsConsentSwitchView（见 ANL-01）。需 ConfigModel 或直接调服务。

#### `P1` REC-01 — 录音偏好设置 UI（RecordingSettingsView）缺失
- **状态**：缺失　**规格**：§19.1（.recording Tab）/§7
- **期望**：RecordingSettingsView：录音目录选择/打开（NSOpenPanel/NSWorkspace）、音频后端选择、通知相关开关等录音偏好。
- **现状**：无 RecordingSettingsView 文件，设置面板无 Recordings Tab。后端 RecordingPreferences.swift + AudioBackend(+Store) 已存在（Audio/Recording/、Audio/Capture/AudioBackend.swift），但无任何 UI 暴露。
- **补全做法**：新建 MyMeeting/Views/Settings/RecordingSettingsView.swift。读写 RecordingPreferences（目录）+ AudioBackendStore（后端选择，BUILD-LOG §5 确认 UserDefaults 直存）。目录打开走 NSWorkspace.shared.open/activateFileViewerSelecting。属本审计区（§19.1 .recording → RecordingSettingsView）。

#### `P1` REC-02 — 崩溃恢复 UI（checkpoint 恢复对话框）缺失
- **状态**：缺失　**规格**：§21.7（原 §22.7）
- **期望**：TranscriptRecoveryView（左列可恢复会议 + 右栏预览前10条 + Recover/Delete/Cancel）+ RecoveryModel（recoverableMeetings/recover/delete/loadPreview）；根 App 在 recoverableMeetings>0 时弹 .sheet；恢复后 cleanupCheckpoints。
- **现状**：无 Views/Recovery/ 目录、无 RecoveryModel。IncrementalSaver 有静态 recoverAudioFromCheckpoints(meetingFolder:)/cleanupCheckpoints(meetingFolder:)/hasAudioCheckpoints(meetingFolder:)（Audio/Recording/IncrementalSaver.swift:111/132/139）但只恢复音频，无『跨会议枚举可恢复列表 + transcript 预览』能力（BUILD-LOG §7 确认增量恢复为音频合并）。App 启动从不检查/弹恢复。
- **补全做法**：新建 MyMeeting/Views/Recovery/TranscriptRecoveryView.swift + MyMeeting/Services/RecoveryModel.swift。RecoveryModel 需遍历录音根目录下各会议文件夹调 IncrementalSaver.hasAudioCheckpoints/recoverAudioFromCheckpoints 聚合列表（当前 IncrementalSaver 按单 meetingFolder，需在 RecoveryModel 内扫描目录）。transcript 预览（StoredTranscript）当前无 checkpoint 落盘（仅音频 checkpoint），预览能力需引擎/录音侧补 transcript checkpoint 或降级仅展示音频可恢复性。根 App .task 检测 + .sheet 装配。标 P1：崩溃后录音无法恢复入口。

#### `P1` SET-01 — 完整设置 Tab 结构缺失（五 Tab SettingsRootView + 旧弹窗 SettingTabsView）
- **状态**：不完整　**规格**：§19.1（原 §20.1）
- **期望**：独立设置视图 SettingsRootView 含固定五 Tab（general/recording/Transcriptionmodels/summaryModels/beta），自绘 Tab 条 + matchedGeometryEffect 蓝色下划线动画 + @AppStorage("settings.activeTab") 记忆；另有旧式弹窗容器 SettingTabsView（transcriptSettings/modelSettings/recordingSettings/about 四 Tab，被会议详情/侧边栏复用）。
- **现状**：MyMeeting/Views/SettingsView.swift:10-39 仅 SettingsPage（Summary/Transcription/Models 三段 Picker），无 general/recording/beta Tab，无独立 Settings{} Scene/⌘,（MyMeetingApp.swift 只有 main WindowGroup + MenuBarExtra），无 SettingTabsView。
- **补全做法**：新建 MyMeeting/Views/Settings/SettingsRootView.swift：定义 SettingsTab enum（rawValue 照搬 §19.1.1）+ 自绘 Tab 条（@Namespace + matchedGeometryEffect）。各 Tab 路由到 PreferenceSettingsView/RecordingSettingsView/TranscriptSettingsView/SummaryModelSettingsView/BetaSettingsView。可保留现有 SettingsPage 作为过渡，但补齐五 Tab 内容。SettingTabsView 可后置（P2）。挂载 .task 调 SettingsRepository(dbPool:).getTranscriptConfig() 回填。

#### `P1` SET-02 — 摘要 provider 完整配置视图 SummaryModelConfigView 缺失
- **状态**：不完整　**规格**：§19.2 / §19.3（原 §20.2/20.3）
- **期望**：完整 SummaryModelConfigView：provider 下拉（builtin-ai/claude/custom-openai/groq/ollama/openai/openrouter）+ 可搜索 model 组合框 + fallback 模型清单 + 在线 listModels 拉取 + requiresApiKey 的 SecureField（显隐/锁定/抖动）+ ollama 自定义端点（500ms 防抖校验 + Fetch Models + 列表 + 下载 gemma3:1b）+ custom-openai 区（endpoint/model/key/Advanced maxTokens/temperature/topP + Test Connection）+ handleSave（写 providerModelMap、custom-openai 落 saveCustomOpenAIConfig、key 落 Keychain）。SummaryModelSettingsView 含 Auto Summary 开关 + 跨视图配置同步流。
- **现状**：SettingsView.swift:41-88 SummarySettingsTab 仅 6 个固定 provider 字符串 + 单 TextField(Model) + 单 SecureField(API Key) + Save。无 model 在线列表/可搜索下拉、无 fallback 清单、无 ollama 端点配置/校验/Fetch、无 custom-openai 区与 Test Connection、无 builtin-ai 入口、无锁定/显隐、无 providerModelMap、无 gemini 选项（providers 数组虽含 gemini 但无专属逻辑）。
- **补全做法**：新建 MyMeeting/Views/Settings/SummaryModelConfigView.swift + SummaryModelSettingsView.swift。复用已存在方法：SettingsRepository.getModelConfig()/saveModelConfig(provider:model:whisperModel:ollamaEndpoint:)/getApiKey/saveApiKey/getCustomOpenAIConfig()/saveCustomOpenAIConfig(_:)（均已在 Persistence/SettingsRepository.swift 确认）；在线模型走 OllamaProvider/OpenAICompatibleProvider/AnthropicProvider 的 listModels()（Summary/Providers/ 已存在）；Test Connection 走 OpenAICompatibleProvider；ollama pull/delete 走 OllamaProvider.pull/delete（BUILD-LOG §14 确认存在）。需先建 ConfigModel/ToastCenter（见 INFRA-01/02）或先用 @State + 简化 toast。builtin-ai 入口依赖 §13 MLX（见 MOD-04）。

#### `P2` ABOUT-01 — 关于页 AboutView 缺失
- **状态**：缺失　**规格**：§21.11（原 §22.11）
- **期望**：AboutView：版本号（CFBundleShortVersionString）+ Check for Updates 按钮 + 特性网格 + CTA 外链 + 内嵌 AnalyticsConsentSwitchView。作为设置 about Tab/SettingTabsView 一项。
- **现状**：无 Views/About/ 目录、无 AboutView。设置面板无 About 入口。
- **补全做法**：新建 MyMeeting/Views/About/AboutView.swift。版本读 Bundle.main.infoDictionary。Check for Updates 调 UpdaterService.checkForUpdates。外链 NSWorkspace.shared.open。内嵌 AnalyticsConsentSwitchView（依赖 ANL-01）。

#### `P2` ANL-01 — 分析同意开关 + 透明度页 UI（AnalyticsConsentSwitchView/AnalyticsDataSheet）缺失
- **状态**：缺失　**规格**：§21.10（原 §22.10）
- **期望**：AnalyticsConsentSwitchView（Toggle + 用户ID展示/Copy + 隐私链接 + 关闭前弹 AnalyticsDataSheet）+ AnalyticsDataSheet（采集/不采集清单 + 示例事件 JSON + Keep/Confirm-Disable 按钮）。
- **现状**：无 Analytics 相关 View。AnalyticsService.swift 为桩：无 persistentUserId、无 start()/disable()、无 trackTransparencyViewed()，track 为 no-op 日志，identify 空实现（BUILD-LOG §16 确认 PostHog 未引）。AppModel 仅 setConsent(true) 硬编码。
- **补全做法**：新建 MyMeeting/Views/Analytics/AnalyticsConsentSwitchView.swift + AnalyticsDataSheet.swift。绑 UserDefaults["analyticsOptedIn"] + AnalyticsService。需先在 AnalyticsService 补 isOptedIn/persistentUserId/disable/trackTransparencyViewed（属 §16 桩补全，标注交叉）。隐私链接走 NSWorkspace.shared.open。埋点为桩可暂记日志。

#### `P2` IMP-02 — 音频导入进度 UI 仅有标志无对话框内进度条/阶段/取消
- **状态**：不完整　**规格**：§21.8（原 §22.8）
- **期望**：导入进度在对话框内显示蓝色 ProgressView(value:) + stage + 百分比 + message + Cancel 按钮（importModel.cancelImport）。
- **现状**：AppModel.swift:160-170 importing/importProgress/statusMessage 已设并随 start 回调更新，但无任何 UI 消费这些进度（RootView 仅 alert 错误）。BUILD-LOG §8 明示『导入进度未在 UI 显示进度条（仅 importing 标志）』。
- **补全做法**：随 IMP-01 的 ImportAudioDialog 一并实现进度态视图，绑 AppModel.importProgress/statusMessage 或新 ImportAudioModel。Cancel 调 AudioImportService.cancel()（已存在）。

#### `P2` INFRA-02 — ToastCenter + DownloadProgressToast（全局提示/下载吐司）缺失
- **状态**：缺失　**规格**：§19.7.2 / §22（原 §20.7.2）
- **期望**：ToastCenter(@Observable，替代 sonner.toast，支持 .topTrailing/duration/action)；DownloadProgressToastModel 订阅 Parakeet/Built-in AI 下载事件渲染全局浮层。
- **现状**：无 ToastCenter、无 DownloadProgressToast（grep 0 命中）。当前下载/错误反馈仅靠 AppModel.errorMessage 的 alert 与 SettingsView 内 @State 局部提示。spec 大量视图签名依赖 @Environment(ToastCenter.self)。
- **补全做法**：新建 MyMeeting/App/ToastCenter.swift（轻量 @Observable 浮层管理）。DownloadProgressToast 依赖 Parakeet downloadEvents（当前为 progress 闭包，非 AsyncStream）+ §13 BuiltInAIService（缺），可先实现 ToastCenter 基础设施，下载吐司随引擎事件流改造后补。属打磨项 P2，但为多视图 @Environment 依赖，建议早建以解锁其它视图编译。

#### `P2` MOD-02 — Qwen3-ASR 模型删除为空操作（UI 入口存在但删除不可用）
- **状态**：损坏　**规格**：§19.5.x（原 §20.5.x）/§11
- **期望**：Qwen3-ASR 模型卡片支持删除（清理 HF 缓存目录）；available 时显示 Ready + 可删除。
- **现状**：SettingsView.swift:204『if kind != .qwen { Button("Delete") }』故意不给 Qwen 删除按钮，且 :240『case .qwen: break』delete 直接 no-op。QwenEngine.swift 无 deleteModel 方法（仅 isOnDisk/downloadModel）。
- **补全做法**：在 Transcription/Qwen3ASR/QwenEngine.swift 补 deleteModel(modelId:)（删 isOnDisk 对应缓存目录，参考 isOnDisk 的路径推导），再在模型卡片放开删除按钮。属引擎+UI 交叉，UI 侧仅需放开按钮并调用新方法。注意 QwenEngine 引擎是否真正接入转录由引擎审计员判定，此处仅修 UI 删除链路。

#### `P2` NOTIF-01 — 通知设置 UI（consent/测试通知/勿扰）缺失
- **状态**：缺失　**规格**：§19.8.1 / §16
- **期望**：通知开关 UI（consent 授权请求 + 录音开始/结束通知开关）；后端已有 consent/DND 查询能力，UI 应暴露开关与（可选）测试通知。
- **现状**：无通知设置 UI。AppModel.bootstrap 启动时硬编码 notifications.setConsent(true)+requestAuthorization（AppModel.swift:62-64），用户无法在设置里管理。NotificationService.swift 有 consent store/DND 返回 manualDndMode（BUILD-LOG §16）。
- **补全做法**：并入 PreferenceSettingsView（PREF-01）。绑 NotificationService 的 consent/show 偏好开关。测试通知可调 NotificationService 的 show* 工厂方法之一。DND 为只读展示（macOS 无公开 API）。

#### `P2` UPD-01 — 检查更新入口缺失（菜单/关于页均无 Check for Updates）
- **状态**：缺失　**规格**：§21.9 / §21.11 AboutView（原 §22.9）
- **期望**：菜单命令 CommandGroup(after:.appInfo){ Button("Check for Updates…") } + MenuBarExtra 项 + AboutView 内 Check for Updates 按钮，调 updater.checkForUpdates()，.disabled(!canCheckForUpdates)。
- **现状**：MyMeetingApp.swift 无 .commands（无 Check for Updates 菜单项）；MenuBarController.swift 有 Settings/Quit 但无更新项；无 AboutView。BUILD-LOG 调试段明示『UpdaterService 仅当配真实 feed 才启动；否则…菜单项移除』——即更新入口被刻意移除。UpdaterService.swift 本身有 checkForUpdates()/canCheckForUpdates 已就绪。
- **补全做法**：在 MyMeetingApp.swift 加 .commands { CommandGroup(after:.appInfo){ Button("Check for Updates…"){ model.updater.checkForUpdates() }.disabled(!model.updater.canCheckForUpdates) } }，并在 MenuBarContent/AboutView 加同款按钮。UpdaterService 已提供方法。注意 isConfigured=false 时按钮 disabled 即可（无需移除），保留入口比隐藏更符合 spec。属打磨项 P2（发布前需配 feed 才真正可用）。

#### `P2` WARN-01 — 主界面权限缺失告警条 PermissionWarningBar 缺失
- **状态**：缺失　**规格**：§21.11（原 §22.11）
- **期望**：PermissionWarningBar：麦克风/系统音频缺失时主界面顶部琥珀色告警条（Open Microphone/Screen Recording Settings + Recheck），齐全时 EmptyView。
- **现状**：无 PermissionWarningBar。AppModel.startRecording 仅在缺权限时 errorMessage 弹 alert（AppModel.swift:108-112），主界面无常驻告警条。PermissionService 已存在可查询权限。
- **补全做法**：新建 MyMeeting/Views/PermissionWarningBar.swift。查询 PermissionService 麦克风/屏幕录制状态，缺失时 RootView 顶部渲染。系统设置 URL 用 AppConstants 已有的 x-apple.systempreferences 拼接（AppConstants.swift:24 确认）。


### 转录引擎完整性：Qwen3-ASR / 云端流式 / 重转录 / 双路 / 实时事件

> **本区评估**：本区整体完成度评估：四本地引擎中 Whisper/Parakeet 真实可用、Qwen3-ASR 引擎本体已真实接入（非桩，仅依赖坐标/版本与规格 soniqo 0.0.20 不符 + 模型管理不全），但「云端流式（§12 整块）」「重转录（§8.5）」「双路 48k/16k 录音」三大块完全缺失，且实时转录无 partial/final 语义、云端 provider 在 UI/列映射/casing 上未接线——云端转录目前从配置到引擎到落库全链路不可用。

需人工复核的点：(1) BUILD-LOG「延后清单」称 §11 Qwen3-ASR 整块延后，但 project.yml(qwen3-asr-swift 0.0.19) + QwenEngine.swift(102行真实实现) + TranscriptionService 路由 + 设置 UI 选项均显示 Qwen 已实际接入——我以代码现状为准判为 incomplete（非 missing），请确认是否 BUILD-LOG 未及时更新。(2) project.yml 用 ivan-digital/qwen3-asr-swift，规格 §11.2 称已改名 soniqo/speech-swift——这两个是否同一仓库的新旧别名需联网/Xcode 核对，若 ivan-digital 仍可解析则 T-04 可降级为仅版本号对齐(0.0.19→0.0.20)。(3) T-03 双路录音改动跨 §5/§6/§7 影响面大，且与全局指令「不做未要求重构」冲突，建议补全前先与用户确认优先级（它是 T-02 重转录的音频源前提）。(4) §11.6 catalog 各 Qwen 模型精确 modelId/sizeMB/HF repo 形态为 §11 标注的「待 Xcode + HF 实测」项，补 T-05 时需实测定稿。

#### `P1` T-01 — 云端流式转录引擎整块缺失（ElevenLabs / AssemblyAI / Deepgram）
- **状态**：缺失　**规格**：§12（§12.1–§12.7）
- **期望**：按 §12 实现 StreamingTranscriptionEngine 协议 + 三家 actor 引擎，纯 URLSessionWebSocketTask 长连接（无新 SPM 依赖）：建连/鉴权/握手、push(pcm16) 上行封帧（EL 文本帧 base64 / AAI+DG 裸二进制）、partial/final 判定、flush/finish 结束握手、Deepgram 3–5s KeepAlive 心跳、时间轴归一化（AAI 毫秒÷1000、DG/EL 秒）+ accumulatedOffset 断流重连、speaker 归一化、仅 final 落库；由 TranscriptionService 按 provider.isStreaming 分发，pcm16Data(from:) Float32→Int16 小端转换；key 从 Keychain 取（§12.7）。
- **现状**：Transcription/CloudStreaming/ 目录存在但为空（0 文件）。全工程 grep StreamingTranscriptionEngine / EngineState / SegmentKind / webSocketTask / URLSessionWebSocket 均无任何命中。TranscriptionService.validateModelReady (TranscriptionService.swift:39-40) 对 'elevenlabs'/'assemblyai'/'deepgram' 仅 return 占位，无实际引擎；RecordingManager 只调 engine.transcribe（批量），无流式消费路径。
- **补全做法**：新建 MyMeeting/Transcription/CloudStreaming/ 下：StreamingTranscriptionEngine.swift（协议 + EngineState/SegmentKind/TranscriptWord/StreamingConfig/StreamTimeline + pcm16Data(from:)）、ElevenLabsStreamingEngine.swift、AssemblyAIStreamingEngine.swift、DeepgramStreamingEngine.swift（伪代码见 §12.2.5/§12.3.5/§12.4.5，可直接照写）。TranscriptionService 增 isStreaming(provider) 判定 + resolveStreamingEngine()，连接前用已存在的 SettingsRepository.getTranscriptApiKey(provider:)（SettingsRepository.swift:109，从 Keychain account='transcript:<provider>' 读）取 key；RecordingManager.start 在 provider 为云端时改走「连接 WebSocket + 把 §6 管线 16k Float32 块经 pcm16Data 推 push() + 消费 engine.segments AsyncStream，仅 final 经 saver.addTranscriptSegment 落库 + liveSegments 显示 partial」分支。新增 project.yml 依赖：无需（纯 URLSession）。注意先解决 T-07 的 provider 名 casing。需真实账号实测 §12.8.3 待实测项。

#### `P1` T-02 — 重转录服务 RetranscriptionService 完全缺失
- **状态**：缺失　**规格**：§8.5（§8.5.1–§8.5.8）
- **期望**：actor RetranscriptionService：对已存在会议找音频文件（findAudioFile，§8.5.4）→ 解码→重采样→VAD(2000ms 救赎)→长段切分→逐段换引擎/语言重转→在单个 GRDB 写事务内 DELETE 旧 transcripts 再 INSERT 新（§8.5.5 覆盖写）→ writeTranscriptsJSON + writeRetranscriptionMetadata（保留已有字段，§8.5.7）。0 段语音视为错误（与 import 不同）。Whisper 路径在 provider 非 Whisper 时报错（§8.5.6 requireWhisperProvider）。配 cancel()/isInProgress/进度 AsyncStream。
- **现状**：无此文件（Audio/Import/ 下只有 BatchTranscriptionConstants/AudioDecoder/AudioImportService，无 RetranscriptionService.swift）。AudioImportService.swift:6 注释自述「RetranscriptionService 结构同构，基线暂未单建」。BUILD-LOG 阶段7/延后清单均确认延后。UI 无任何重转录入口。
- **补全做法**：新建 MyMeeting/Audio/Import/RetranscriptionService.swift（actor），结构照搬 AudioImportService 并加差异点。复用已存在方法：AudioDecoder.decode16kMono(url:)（AudioImportService.swift:29 已在用）、VoiceActivityDetector.speechChunks(_:redemptionTimeMs:)、engine.transcribe(_:language:task:)。覆盖写库需用 dbPool.write{ db in DELETE FROM transcripts WHERE meeting_id=:mid; 逐段 INSERT }（命名参数，§2.3 铁律；注意现有 TranscriptRepository 无 delete+overwrite 方法，需新增 repo 方法或在服务内直接写事务）。meetings.folder_path 取自 MeetingRepository。UI 在 MeetingDetailView 加「重新转录」入口（选语言/引擎），AppModel 加 retranscribe(meetingID:) 方法。BatchTranscriptionSupport（§8.3，writeTranscriptsJSON/createTranscriptSegments/splitSegmentAtSilence/unloadEngineAfterBatch）当前也不存在，需一并补（import 当前直接落库未写 transcripts.json）。

#### `P1` T-03 — 双路录音 48k 全量 + 16k 转录未实现，录音被简化为 16k mono CAF
- **状态**：不完整　**规格**：§7 / 奠基 §1.3（双路）；本审计 §20.4
- **期望**：录音路径保留 48kHz 全量音频落盘（回放/重转录用），转录路径用 16kHz 下采样并行喂引擎——同一采集源两条路径（录音 + 转录），见 §1.3「双路：录音路径 + 转录路径同源」。
- **现状**：RecordingManager.swift:9 pipelineSampleRate = 16_000，全链路 16k；BUILD-LOG 阶段3.7 明示「采样率统一 16k：§5 捕获统一输出 16k mono → 管线/录音全链路 16k；规格的录音48k/转录16k双路未实现，录音为 16k mono CAF。待优化」。pipelineManager.start 传 sampleRate: Self.pipelineSampleRate（16k）同时作录音与转录通道采样率。
- **补全做法**：在 AudioCaptureService/AudioPipelineManager 分出两条采样率：录音通道写 48k（recordingContinuation），转录通道下采样 16k（transcriptionContinuation）。需改 §5 捕获层输出 48k 原始、§6 管线对转录路径加 48k→16k 重采样（已有 resample 工具，见 §8.2.1 audioToMono/resample），RecordingManager.start 传两个采样率。影响面较大（跨 §5/§6/§7），属重构项，建议先评估再动；与重转录(T-02)强相关——重转录需要 48k 全量音频源。注意 §1 的「不做未要求重构」约束，此项需用户确认优先级。

#### `P2` T-04 — Qwen3-ASR 包版本未 pin 到规格要求的 soniqo/speech-swift 0.0.20
- **状态**：不完整　**规格**：§11.2 / §11.0
- **期望**：§11.2 明确：包 soniqo/speech-swift exact 0.0.20（原 ivan-digital/qwen3-asr-swift 已改名/迁移），import Qwen3ASR，0.0.x churn 快必须 pin 死。
- **现状**：project.yml:29-31 用旧仓库 url https://github.com/ivan-digital/qwen3-asr-swift.git，exactVersion: 0.0.19（非规格要求的 soniqo/speech-swift 0.0.20）。QwenEngine.swift 本身已真实接入（actor、fromPretrained/transcribe/MLX.GPU 控制、catalog、isOnDisk 判定、已注册到 TranscriptionService.swift:15 qwen + ensureQwenReady 路由 + 设置 UI SettingsView.swift:112 选项），实现是完整的，仅依赖坐标/版本与规格不符。
- **补全做法**：在 project.yml 把 qwen3-asr-swift 改为 url https://github.com/soniqo/speech-swift（或核对 ivan-digital 是否确为该仓库的旧别名）、exactVersion: 0.0.20，product 仍为 Qwen3ASR。改后 Xcode 实测 fromPretrained(modelId:offlineMode:progressHandler:) / transcribe(audio:sampleRate:language:maxTokens:context:) 签名是否与 QwenEngine.swift:54/93 一致（§11 反复提示 0.0.x 签名以 Quick Help 实测为准）。注意：BUILD-LOG「延后清单」称 §11 Qwen 延后，但代码与 project.yml 显示已实际接入——以代码为准，此项仅版本对齐，非新建。

#### `P2` T-05 — Qwen3-ASR catalog 与 §11.6 模型 id/管理（discoverModels/下载/删除/损坏校验）形态不符
- **状态**：不完整　**规格**：§11.6（§11.6.1–§11.6.7）
- **期望**：§11.6.1 catalog modelId 为 '0.6B' / 'mlx-community/Qwen3-ASR-1.7B-8bit' 等四档；完整模型管理 discoverModels→ModelInfo（available/missing/downloading/corrupted 四态 + 0.9 损坏阈值）、downloadModel 进度节流、cancelDownload 删目录、deleteModel、retryDownload、openModelsFolder，与 §9/§10 对称。
- **现状**：QwenEngine.swift:19-22 catalog 只有两档且 modelId 用 'aufklarer/Qwen3-ASR-1.7B-MLX-8bit'（与 §11.6.1 的 mlx-community 命名不一致）；hasAvailableModels/isOnDisk 仅判 model.safetensors 单文件存在，无 §11.6.3 的多文件完整性 + 90% 字节阈值损坏校验；无 discoverModels()→[ModelInfo]、无 cancelDownload/deleteModel/retryDownload/openModelsFolder；downloadModel 有（QwenEngine.swift:76）但无进度节流/并发保护/取消语义。设置 UI ModelManagerSection（SettingsView.swift:164 Kind.qwen）只有 whisper/parakeet 列表，Qwen 模型下载/删除入口不完整。
- **补全做法**：按 §11.6 补 QwenEngine 的 discoverModels()（复用 ModelInfo/WhisperModelStatus 形态，对齐 §10 Parakeet 骨架）、cancelDownload/deleteModel/retryDownload/openModelsFolder，downloadModel 加 activeDownloads 并发保护 + 进度节流。catalog modelId 与 AppConstants.defaultQwenModel(AppConstants.swift:8 'aufklarer/...') 须与包实际可加载 repo 对齐（Xcode 实测 + HF repo 核对，§11.6.1 待人工确认）。SettingsView ModelManagerSection 加 Qwen 档列表 + 下载/删除按钮（复用现有 ModelRow）。

#### `P2` T-06 — 云端流式 provider 无设置 UI 入口 / 无 key 录入
- **状态**：缺失　**规格**：§12.7 / §22 设置；本审计 §20.6
- **期望**：设置「转录」面板能选 elevenlabs/assemblyai/deepgram provider 并录入 API key（存 Keychain），供 §12 引擎读取。
- **现状**：SettingsView.swift:110-113 TranscriptionSection 的 Picker 只列 parakeet / qwen3-asr / localWhisper 三个本地 provider，无任何云端 provider 选项、无 API key 输入框。即便 T-01 引擎建成也无法在 UI 选用/配置。
- **补全做法**：在 SettingsView TranscriptionSection Picker 加 elevenlabs/assemblyai/deepgram 三项 + 各自 key 输入框（仅云端 provider 显示），保存调已存在的 SettingsRepository.saveTranscriptApiKey(provider:apiKey:)（SettingsRepository.swift:104，写 Keychain account='transcript:<provider>'）。注意 saveTranscriptApiKey 的 transcriptColumn 映射（SettingsRepository.swift:130-138）目前无 'assemblyai'/'elevenlabs'(小写) 项，需先补映射（见 T-07）否则 assemblyai 会 return（无列）跳过、elevenlabs 小写会抛 invalidInput。

#### `P2` T-07 — 云端 provider 名 casing 不一致 + assemblyai 列映射缺失（接线错误）
- **状态**：损坏　**规格**：§12（合法值 'elevenlabs'/'assemblyai'/'deepgram'）/ §12.7
- **期望**：provider 字符串在全栈统一（TranscriptionService 分发、SettingsRepository 列映射、设置 UI、Keychain account）一致，且 assemblyai 无专列时复用 whisperApiKey/仅作存在性标记、key 实际只读 Keychain（§12.7）。
- **现状**：TranscriptionService.swift:39 用小写 'elevenlabs'，而 SettingsRepository.transcriptColumn (SettingsRepository.swift:135) 用驼峰 'elevenLabs' → 同一 provider 两处字符串不一致，调 getTranscriptApiKey('elevenlabs') 会因 transcriptColumn 抛 invalidInput；transcriptColumn 完全无 'assemblyai' case（default 分支抛 invalidInput）→ AssemblyAI key 无法存取。
- **补全做法**：统一 provider 标识（建议全用小写 'elevenlabs'/'assemblyai'/'deepgram'，与 §12 一致）：改 SettingsRepository.transcriptColumn(SettingsRepository.swift:130-138) 的 case 标签为小写并加 'assemblyai' 复用 'whisperApiKey'（按 §12.7 约定 DB 列仅作存在性标记，key 实读 Keychain）。本项与 T-01/T-06 同批修，否则云端 key 读取链路必然报错。

#### `P2` T-08 — 实时录音转录走批量 transcribe，无真流式/partial 替换/确认段语义
- **状态**：不完整　**规格**：§12.1.1（partial 仅 UI、final 落库）/ §11.5.6 / 奠基 worker 池
- **期望**：实时转录区分中间段（partial，整体替换驱动 UI）与定稿段（final，落库）；云端引擎天然有 partial/final，本地引擎经 worker/VAD 逐段产 final。partial 不落库、被后续同 turn 结果整体替换。
- **现状**：RecordingManager.handleTranscription (RecordingManager.swift:200-220) 对每个 chunk 一律 engine.transcribe → 直接 saver.addTranscriptSegment 落库 + liveSegments.append，无 partial/final 区分、无整体替换语义（每段都当 final 追加落库）。对本地引擎（Whisper/Parakeet/Qwen 批量）这是可接受简化；但 T-01 云端引擎接入后，必须有 partial/final 分流，否则 partial 会被错误落库。BUILD-LOG 阶段5 自述「复用 RecordingStateModel，不重建 §17 富缓冲去重算法」。
- **补全做法**：作为 T-01 的一部分：RecordingManager 增云端分支消费 engine.segments AsyncStream，按 SegmentKind 分流——partial 仅更新 stateModel 的「当前活跃 partial」（被下一个同 turn partial/final 整体替换，不落库），final 才 saver.addTranscriptSegment + 转入 liveSegments。本地引擎路径可保持现状（VAD 段即 final）。RecordingStateModel 需加 activePartial 字段供 UI 显示中间结果。

#### `P2` T-09 — WhisperKit discoverModels 嵌套目录命名 bug（模型已下载却判 missing）
- **状态**：损坏　**规格**：§9 模型发现 / BUILD-LOG「已知待改进」
- **期望**：discoverModels 应能识别 WhisperKit 实际下载的目录布局，已下载模型判为 .available。
- **现状**：WhisperEngine.discoverModels (WhisperEngine.swift:56-69) 按 catalog entry.variant 短名直接拼 modelsDir/<variant> 目录算 directorySize 判状态；BUILD-LOG「已知待改进」明示「WhisperKit 下载到嵌套目录，与 catalog 短名不一致」导致检测失配。WhisperKit.download(variant:downloadBase:) 实际会建 argmaxinc/whisperkit-coreml/openai_whisper-<variant> 这类嵌套子目录，computeStatus 在错误路径 statvfs 得 0 → 判 .missing/.corrupted。
- **补全做法**：修 WhisperEngine.computeStatus/discoverModels：用递归查找真实模型目录（在 modelsDir 下搜含 <variant> 的子目录，或对齐 WhisperKitConfig(downloadBase:) 的实际落盘布局），而非直接拼短名。可用 FileManager.enumerator 找名含 variant 的叶子目录后再算 directorySize。需 Xcode 实测 WhisperKit 1.0.0 download 的真实目录层级（BUILD-LOG 待实测项）。Parakeet 默认不受影响（默认 provider）。


### 摘要 + 本地 LLM(MLX) + 模板系统 + 结构化输出

> **本区评估**：本区整体完成度：云端 LLM 客户端层（Anthropic/OpenAI/Groq/OpenRouter/Ollama 五家 + 统一抽象 + 结构化强制 + Keychain）与底层 SummaryRepository 备份/恢复/取消机制实现得相当完整正确，但「本地内置 AI(MLX)」整块缺失、模板未驱动摘要、云端分块策略未分叉、MeetingService/状态机/transform 未建——约完成 55%。已正确实现、未列入缺口的部分：①结构化强制三路到位（OpenAI/Groq response_format json_schema strict OpenAICompatibleProvider.swift:112、Anthropic output_config.format + tool_use 文本提取 AnthropicProvider.swift:52/88-97、Ollama format=schema OllamaProvider.swift:146），均收口 JSONDecoder().decode(SummaryResponse.self)；②取消（SummaryService.cancel + updateProcessCancelled 从备份恢复）；③result_backup 重生成保护（Repository 层完整）；④聚合（§15.7.2 同名分区累加 + MeetingNotes 镜像按 title 合并 + People 按 title 不按人名去重 + MeetingName 后块覆盖，SummaryService.swift:177-208 正确）；⑤模板加载三处（bundle+用户目录，6 个 JSON 含 psychatric 拼写已照搬）。需人工复核点：①审计要点提到「BUILD-LOG 说 streamNotes 是非流式回退」——经核实云端 streamNotes 确为非流式回退（包 generateNotes 一次性 yield），但 §13.5/§15.7 明确「仅 Ollama 真流式、云端本就非流式」，Ollama 的 streamNotes 是真 NDJSON 流式（OllamaProvider.swift:164-194 正确），且当前 UI 无任何 streamNotes 调用方（grep 确认仅协议/实现，无 caller），故云端非流式回退不影响体验、未单列为缺口，若产品要云端流式进度才需补；②结构化「重试 ≤2」：§14/§15 要求 provider 内部 decode 失败重试 2 次，当前各 provider generateNotes 解码失败直接抛、无 2 次重试（仅 chunk 级 continue 容错），是否算缺口取决于是否严格要求 result_retries=2，本次按「P2 打磨、未单列」处理，补全 SUM-01 时可一并加；③§13.4 取消错误信息含「cancelled」分流、§15.10 双重序列化兼容兜底等细节因 MeetingService/状态机未建（SUM-04）而连带缺失，已并入 SUM-04。

#### `P0` SUM-01 — 整块本地内置 AI（进程内 MLX）全缺失：默认 provider builtin-ai 不可用
- **状态**：缺失　**规格**：§13.7 / §13.8 / §13.7b / §13.8b（原 §13 BuiltInAI）
- **期望**：Summary/BuiltInAI/ 下应有 BuiltInAIService（actor：懒加载 MLX ModelContainer + MLXStructured 约束解码生成 SummaryResponse + 模型管理门面）、BuiltInModelRegistry（候选模型注册表 + recommendedModel 按内存挑 + availableSummaryModel 按优先级挑）、BuiltInModelDownloader（swift-huggingface 下载 + CryptoKit.SHA256 校验 + DownloadProgress 节流上报 + ModelStatus 状态机）。ProviderRegistry 对 .builtinAI 应能返回可用后端，SummaryService 逐块调用走进程内 MLX，完全绕开网络。需引 mlx-swift-lm / mlx-swift-structured / swift-huggingface / swift-transformers 四依赖。
- **现状**：完全无 Summary/BuiltInAI/ 目录（find 确认只有 Providers/ 与 Templates/）。ProviderRegistry.provider(for: .builtinAI) 直接 return nil（Summary/Providers/SummaryProvider.swift:87）。OnboardingModel.completeOnboarding 把摘要默认 provider 写成 "builtin-ai"（App/OnboardingModel.swift:56），但该 provider 无实现——新用户走完引导后默认摘要后端不可用，process 会因 ProviderRegistry 返回 nil 抛 unsupportedProvider。BUILD-LOG 第197/223-224 行自述 MLX built-in AI 延后未实现。
- **补全做法**：新建 Summary/BuiltInAI/{BuiltInAIService.swift, BuiltInModelRegistry.swift, BuiltInModelDownloader.swift}。1) project.yml 加四依赖（mlx-swift-lm 的 MLXLLM/MLXLMCommon、mlx-swift-structured 的 MLXStructured、swift-huggingface、swift-transformers），entitlements 加 com.apple.security.cs.allow-jit 与 disable-library-validation（奠基 §2.5），Metal shader 须 Xcode 构建（注意版本冲突 + Metal 长编译风险，见 BUILD-LOG）。2) BuiltInModelRegistry.all 照 §13.8 表填 4 个候选（qwen3:1.7b/qwen3:4b/gemma3:1b/llama3.2:3b，registryKey 对应 LLMRegistry 常量需 Xcode 实测填实），DEFAULT_MAX_TOKENS=4096。3) BuiltInAIService.generateNotes(modelName:messages:) 走 §13.7 步骤：isModelReady→loadContainer→约束解码（generateStructured(schema: SummaryResponse.self)）+ withMLXMemoryScope（autoreleasepool+GPU.clearCache）+ Task.checkCancellation + ≤2 重试兜底。4) 模型管理门面 listModels/modelInfo/isModelReady/availableSummaryModel/recommendedModel(ProcessInfo.physicalMemory>16GB→qwen3:4b 否则 qwen3:1.7b)/downloadModel/cancelDownload/deleteModel（§13.8b 映射原 8 个 builtin_ai_* 命令）。5) BuiltInModelDownloader 用 HuggingFace.downloadSnapshot + SHA256 校验 + 进度节流（percent 增长或 ≥500ms）+ activeDownloads 防重 + 取消置 notDownloaded。6) ProviderRegistry 改为可注入 BuiltInAIService 或由 SummaryService 在 .builtinAI 分支直接调（SummaryService 现按 SummaryProvider 协议分发，需补一条 built-in 分叉，见 SUM-08）。下游：新建模型管理 UI（@Observable BuiltInDownloadModel，参考已有 OllamaDownloadProgress 模式）。

#### `P1` SUM-02 — 模板驱动摘要塑形未接入：摘要不读模板、固定写死六大 Section
- **状态**：不完整　**规格**：§13.5 / §13.1（模板 toSectionInstructions 并入 prompt）
- **期望**：processTranscript 应接收 templateId（缺省 "daily_standup"），SummaryService 用 TemplateService.template(for:) 取模板，在 SummaryPromptBuilder 里把 template.toSectionInstructions()（含主标题指令 + 每 section 逐节指令 + item_format 行）并入 prompt 第 5 段「自定义上下文」，引导模型在 MeetingNotes.sections 按模板分节组织。Template 需有 toSectionInstructions()/toMarkdownStructure() 方法。
- **现状**：SummaryService.process 签名无 templateId 参数（SummaryService.swift:39-41），buildPrompt(SummaryService.swift:151) 只拼固定文本 + customPrompt，从不调用 TemplateService。TemplateService 也未提供 toSectionInstructions()/toMarkdownStructure()（Templates/TemplateService.swift 只有 list/get/validate）。AppModel.generateSummary（AppModel.swift:199-208）也不传模板。BUILD-LOG 第196行自述「模板驱动摘要塑形未接入；摘要仍用固定 SummaryResponse 契约」。
- **补全做法**：1) 给 Templates/TemplateService.swift 的 MeetingTemplate 加 toSectionInstructions()（§13.9：首行固定主标题指令逐字照抄，每 section 一行 `- **For the '<title>' section:** <instruction>.`，有 item_format/example_item_format 再追加缩进两空格的格式行）与 toMarkdownStructure()。2) SummaryService.process 加 templateId 参数（缺省 "daily_standup"），runChunks/buildPrompt 把模板指令并入 prompt 第 5 段（template 经 TemplateService().getTemplate(templateId) 取，已存在该方法）。3) AppModel.generateSummary 从 settings 或 UI 传 templateId。注意：基线结构化输出仍固定 §3.3 六大 Section，模板只影响 prompt 自由分节，schema 不变。

#### `P1` SUM-03 — 云端 vs 本地分块策略分叉缺失：所有 provider 都按 5000 字符多块分割
- **状态**：不完整　**规格**：§13.1 / §13.4（resolveTokenThreshold + decideChunks 单遍/多块判定）
- **期望**：只有 ollama 与 builtin-ai 这两种本地/受限上下文 provider 且转录超阈值时才多块（multi-chunk）；其它云端 provider（OpenAI/Claude/Groq/OpenRouter/Gemini/Custom）阈值固定 100000、视为单遍（single-pass，chunks=[整段]）。判定：(非 ollama 且非 builtin) 或 totalLength<threshold → 单遍。Ollama 阈值取模型 contextSize-300（OllamaProvider.modelContext 已有），builtin 取 registry contextSize-300。
- **现状**：SummaryService.runChunks（SummaryService.swift:119-122）对所有 provider 一律 chunkText(text, cs, ov)，cloud provider chunkSize 仍是默认 5000（process 默认入参 chunkSize:5000，SummaryService.swift:40），只有 ollama 分支覆盖了 cs/ov（SummaryService.swift:111-113）。云端长转录被切成大量 5000 字符块，逐块各发一次 LLM 请求——成本/延迟暴增且割裂上下文，与「云端单遍」契约相悖。无 resolveTokenThreshold、无 decideChunks 单遍判定。
- **补全做法**：在 SummaryService.runChunks 分块前加 decideChunks 逻辑（§13.4/§13.1）：provider 非本地或 text.count<threshold → chunks=[text]（单遍）。补 resolveTokenThreshold：ollama 走 OllamaProvider().modelContext(modelName:endpoint:)-300（方法已存在 OllamaProvider.swift:128）、builtin 走 BuiltInModelRegistry.model(named:)?.contextSize-300（待 SUM-01 建表）、其余固定 100000。Ollama 的 phi4/llama→10000、其它→30000 覆盖保留（现 SummaryService.swift:112-113 已有，挪进 decideChunks 即可）。

#### `P1` SUM-04 — MeetingService 门面与 get-summary 状态机/transform 全缺失
- **状态**：缺失　**规格**：§15.2 / §15.10（SummaryStatus 状态机 + transform 生成 _section_order）
- **期望**：应有 MeetingService（§15.2 把原 15 个 HTTP 端点并入的 async 门面：getMeetings/getMeeting/saveMeetingTitle/deleteMeeting/saveTranscript/getModelConfig/saveModelConfig/getTranscriptConfig/.../saveMeetingSummary/searchTranscripts），以及 SummaryService.summary(meetingID:) 返回 enum SummaryStatus（notFound/processing/failed/completed/internalError）+ transform(AggregatedSummaryJSON)→TransformedSummaryData（_section_order + title 经 lower()+" & "→"_"+" "→"_" 的 snake_case 键 + 下标后缀去重）+ 双重序列化兼容兜底。
- **现状**：无 MeetingService（grep 确认无 struct/class/actor MeetingService）。无 enum SummaryStatus、无 transform、无 TransformedSummaryData/_section_order（grep 全部 0 命中）。SummaryService 只有 process/cancel，无 summary(meetingID:) 状态查询方法。BUILD-LOG 第180行自述「MeetingService/SummaryStatus 状态机/transform 未单建（UI 直接读 SummaryProcess.status/result）」。当前 UI 直接读裸 SummaryProcess 行，前端拿不到 _section_order 有序章节结构。
- **补全做法**：1) 新建 Summary/MeetingService.swift（§15.2 端点映射，内部调已存在的 MeetingRepository/SummaryRepository/SettingsRepository/TranscriptChunkRepository 等）。2) SummaryService 加 summary(meetingID:) async throws -> SummaryStatus（§15.10：调 SummaryRepository.getSummaryData(已存在)，status.lowercased() 比较，PENDING/processing/started→processing，failed→failed，completed→transform 后 completed，否则 internalError）。3) 实现 transform（§15.10：MeetingNotes.sections → snake_case 键 + _section_order + 下标后缀去重，section_mapping 留空）。若富文本块渲染（§20）要消费有序章节，此为前置依赖。

#### `P1` SUM-08 — BuiltInAI 推理分叉未接：SummaryService 仅按 SummaryProvider 协议分发，built-in 无路径
- **状态**：缺失　**规格**：§13.6 generateNotes(backend:)（SummaryBackend.cloud/.builtIn 分叉）
- **期望**：逐块生成应有 SummaryBackend 二分叉：.cloud(provider).generateNotes(...) 与 .builtIn → BuiltInAIService.generateNotes(...)。SummaryService 解析 provider 字符串后决定走云端 HTTP 还是进程内 MLX。
- **现状**：SummaryService.runChunks 只通过 registry.provider(for:) 取 SummaryProvider 实例并调 provider.generateNotes（SummaryService.swift:115-126）；builtinAI 返回 nil 即抛错。无 SummaryBackend 枚举、无 built-in 推理分叉。即便 SUM-01 建好 BuiltInAIService，SummaryService 也没有调用它的接线点。
- **补全做法**：与 SUM-01 联动：在 SummaryService 引入 SummaryBackend.resolve（§13.1）或在 runChunks 增加 if kind==.builtinAI 分支调 builtInAI.generateNotes(modelName:messages:)。需把 BuiltInAIService 注入 SummaryService（当前 SummaryService.init 只收 dbPool，SummaryService.swift:35）。

#### `P2` SUM-05 — Gemini 通过 OpenAI 兼容端点接入但未实测，且 OpenRouter/Gemini 走错 listModels 分支
- **状态**：不完整　**规格**：§14.7（gemini 待确认） / §14.4
- **期望**：Gemini 作为 OpenAI 兼容端点复用 OpenAICompatibleProvider（baseURL=Google OpenAI 兼容路径，account=gemini），需 Xcode/联网实测确认 baseURL 与 chat/completions + response_format json_schema 是否被 Gemini 接受；若不兼容需单独实现。listModels 应走 openai 兜底分支。
- **现状**：ProviderRegistry 把 gemini 构造为 OpenAICompatibleProvider(baseURL: https://generativelanguage.googleapis.com/v1beta/openai, kind:.openai)（SummaryProvider.swift:82-84）。kind 传 .openai → 内部 self.kind=.openai（OpenAICompatibleProvider.swift:24-29 default 分支），listModels 走 openai 兜底返回 openaiFallback（gpt-5 等无效 Gemini 模型名）——Gemini 用户的模型下拉会显示一堆 GPT 模型。response_format strict json_schema 对 Gemini 兼容性未验证（BUILD-LOG 第172行标「gemini 用 OpenAI 兼容端点（待实测）」）。
- **补全做法**：实测确认：用真实 geminiApiKey 跑一次 generateNotes 验证 response_format json_schema strict 是否被接受（不接受则降级为 response_format json_object 或改 system prompt 强约束）；listModels 的 fallback 对 gemini 改为返回 Gemini 真实模型名列表（如 gemini-2.x 系列）而非 openaiFallback。属打磨项，云端摘要主路径（Claude/OpenAI/Groq/OpenRouter/Ollama）不受影响。

#### `P2` SUM-06 — Custom OpenAI 端点不可用：ProviderRegistry 返回 nil
- **状态**：桩　**规格**：§13.1 / §14.7（makeCustomOpenAI 从 customOpenAIConfig 读 endpoint/key）
- **期望**：provider=custom-openai 时应从 SettingsRepository 的 customOpenAIConfig JSON（endpoint/apiKey/model/maxTokens/temperature/topP，已有 CustomOpenAIConfig 类型 Models/CustomOpenAIConfig.swift 与 Settings.customOpenAIConfigValue()）造 OpenAICompatibleProvider(baseURL: cfg.endpoint, kind:.custom)，key 走 Keychain account=custom-openai。
- **现状**：ProviderRegistry.provider(for: .customOpenAI) return nil（SummaryProvider.swift:86，注释「需 customOpenAIConfig（§15 处理）」），但 SummaryService.runChunks 拿到 nil 直接抛 unsupportedProvider（SummaryService.swift:115-116）——自定义 OpenAI 端点完全不可用。CustomOpenAIConfig 类型与 Settings.customOpenAIConfigValue() 已存在但无人消费。BUILD-LOG 第180行「custom-openai endpoint 用默认」。
- **补全做法**：ProviderRegistry 需能读 customOpenAIConfig（注入 SettingsRepository 或改由 SummaryService 在 .customOpenAI 分支读 Settings().customOpenAIConfigValue() 后构造 provider）。OpenAICompatibleProvider 已支持 kind=.custom（init 映射存在），仅缺「从 config 读 baseURL/maxTokens/temperature/topP」的装配。max_tokens/temperature/top_p 当前在 OpenAICompatibleProvider.generateNotes 写死 4096/0.0/1.0（OpenAICompatibleProvider.swift:111），custom 应允许 config 覆盖。

#### `P2` SUM-07 — process 入口缺 meetingId 缺省生成 / customPrompt/templateId 缺省 / 单遍 result_backup 校验未对齐
- **状态**：不完整　**规格**：§13.2（processTranscript 步骤1-2）/ §15.6
- **期望**：processTranscript：meetingId 缺省生成 "meeting-\(UUID)"；customPrompt 缺省空串；templateId 缺省 "daily_standup"；chunkSize 缺省 40000、overlap 缺省 1000（仅用于存库，不用于实际 LLM 分块）。返回 ProcessTranscriptResponse(message:"Summary generation started", processId:)。
- **现状**：SummaryService.process 要求 meetingID 必传（无缺省生成，SummaryService.swift:39），无 templateId 参数，customPrompt 缺省是 "Generate a summary..."（应是空串，由 §13.5 prompt 第5段拼），chunkSize 缺省 5000（§13.2 规定存库用 40000；当前 5000 既存库又用于云端实际分块，叠加 SUM-03 问题），返回裸 String 而非 ProcessTranscriptResponse。
- **补全做法**：对齐 §13.2：process 加 meetingId 缺省 "meeting-\(UUID().uuidString)"、templateId 缺省 "daily_standup"、customPrompt 缺省 ""、存库 chunkSize 缺省 40000；实际 LLM 分块尺寸由 SUM-03 的 decideChunks 决定，与存库参数解耦。可选返回 ProcessTranscriptResponse。createOrResetProcess 的 result_backup 机制 Repository 层已正确实现（SummaryRepository.swift:28-46），无需改库。

#### `P2` SUM-09 — SettingsView 摘要 Provider 选择器不含 builtin-ai，且无模型下载/管理入口
- **状态**：不完整　**规格**：§13.8b / §13.10（builtin AI 模型管理 UI）
- **期望**：设置面板应能选 builtin-ai 并管理本地 MLX 模型（列模型/下载进度/删除/推荐模型提示），对齐已有 Ollama 模型管理交互。
- **现状**：SettingsView 摘要 providers 列表为 [claude, openai, groq, openrouter, ollama, gemini]（SettingsView.swift:48），不含 builtin-ai/custom-openai；无任何本地 MLX 模型下载/管理 UI。但 OnboardingModel 默认写 builtin-ai（OnboardingModel.swift:56）——用户无法在设置里看到或切回该默认 provider，只能改成别的云端。
- **补全做法**：依赖 SUM-01 落地后：SettingsView providers 加 "builtin-ai"（及可选 "custom-openai"）；新建本地模型管理子视图，调 BuiltInAIService.listModels/downloadModel(progress:)/deleteModel/recommendedModel。属 UI 打磨，需 SUM-01 先行。


### 音频系统深度 + 数据层接线 + 通知 + 分析

> **本区评估**：本区整体完成度评估：音频管线/录音落盘/数据层/通知后端骨架均已编译就绪且大部分正确，但有 1 个 P0（真 Silero VAD 缺失，直接拖累转写质量，用户已反馈）、3 个 P1（录音 16k 非 48k、speaker 未写库、FTS5 搜索无 UI），以及通知门控/分析 PostHog/各设置 UI 等 P2 打磨缺口——属『后端在、UI 与深度接线缺』的典型半成品状态。

需人工复核的不确定点：
1. AUD-VAD-SILERO 的 FluidAudio VadManager 流式 API 具体方法名（processStreamingChunk/makeStreamState）与返回值是否给概率——我按规格 §20.8 描述给出，但 BUILD-LOG 只核对了 AsrManager(ASR) 的真实 API、未核对 VadManager，需对照 FluidAudio 0.15.1 源码确认签名后再改。
2. DATA-SPEAKER：当前是『混音单流』架构（所有段标 .microphone），speaker 字段在此架构下只能填固定 'mic'；是否需要真正双路区分（需双路独立转录，改动大）属产品决策，需确认。
3. ANALYTICS-POSTHOG 与可选降噪/响度若要做需引入新依赖（PostHog / DeepFilterNet3 / SignalKit），按全局规则『不引入未提到的新依赖』，须先与用户确认。
4. 我修正了一处初判：audioStartTime/audioEndTime/duration 实际已正确写库（RecordingManager.swift:207-216 + SavedTranscriptSegment 含三字段），故审计要点③只剩 speaker 一项缺口，未整条列为缺失。
5. AUD-NOISE-SUPPRESS 与 AUD-LOUDNESS 经核对是 §20.4 显式允许的默认/近似实现，严格说不是缺口；为审计要点闭环仍列出并标注『无需动作』，下游 CC 可直接跳过。

#### `P0` AUD-VAD-SILERO — 真 Silero VAD 缺失，实时/导入全程用 RMS 能量门限兜底
- **状态**：不完整　**规格**：§20.8（原 §6.8）
- **期望**：VoiceActivityDetector 用 FluidAudio VadManager（Silero CoreML/ANE，512 样本/32ms 块）产出每块语音概率 p，驱动 positiveSpeechThreshold=0.50 / negativeSpeechThreshold=0.35 的进入/退出状态机；模型未就绪时才退化为 RMS 能量兜底（energyEnter 0.02 / energyExit 0.01）。
- **现状**：VoiceActivityDetector.swift:19-20,44,56 始终用 DSP.rms(chunk) 作为 p，能量阈值 0.02/0.01 是唯一判定源；从不构造 VadManager。状态机（process/step/endSpeech）完整且正确，但概率源是兜底路径。FluidAudio 已是 project.yml 依赖（line 23-24,51-52），无需新依赖。BUILD-LOG 阶段3§6 偏离1 与「调试反馈」均记录此为转写质量问题（用户反馈『部分杂乱』）。
- **补全做法**：在 VoiceActivityDetector actor 内新增可选 `private var vad: VadManager?` 与 `private var streamState`，init 里 `try? await VadManager(config: VadConfig(defaultThreshold: 0.75))` 成功则置位、失败保持 nil。改 process()：把 `p: DSP.rms(chunk)` 改为——若 vad!=nil 用 `try await vad.processStreamingChunk(chunk, state: &streamState)` 返回的语音概率作为 p，并把 step() 里的 energyEnter/energyExit 比较换成 positiveSpeechThreshold(0.50)/negativeSpeechThreshold(0.35)；vad==nil 时维持现有 RMS 阈值。状态机/补白/redemption/段长逻辑不变。需先确认 FluidAudio 实际暴露的流式 API 名（BUILD-LOG 已核对 AsrManager API，但 VadManager 的 processStreamingChunk/makeStreamState 形态需按 FluidAudio 0.15.1 源码核对——标待人工复核）。

#### `P1` AUD-REC-48K — 双路录音落盘缺失：录音文件为 16k mono，规格要 48k 全量
- **状态**：不完整　**规格**：§20.1/§20.5（原 §6.1/§6.5）+ §21.4/§21.5（原 §7.4/§7.5）
- **期望**：捕获层 mono 化并重采样到 48kHz；管线录音路径 yield 48kHz 完整混音；IncrementalSaver 以 48kHz 写 CAF；metadata.json sampleRate=48000。转录路径才是 16kHz（VAD 输出）。规格明确『录音路径 48kHz / 转录路径 16kHz』双采样率。
- **现状**：MicrophoneCaptureService.swift:30,44,104 与 SCKSystemAudioService.swift:11,109 捕获直接输出 16k mono；RecordingSaver.swift:67 pipelineSampleRate=16_000，metadata/IncrementalSaver 全链路 16k。BUILD-LOG 阶段3§7 偏离3 自述『采样率统一 16k……规格的录音48k/转录16k双路未实现，录音为 16k mono CAF。待优化』。回放音质受损（16k 上限 8kHz 带宽）。
- **补全做法**：两条路线之一：(a) 捕获层 target 改 48_000（MicrophoneCaptureService.swift:104、SCKSystemAudioService.swift:11 的 AVAudioFormat sampleRate），管线 sampleRate 传 48_000，VAD 内已有 resampleTo16k 把转录段降到 16k（VoiceActivityDetector.swift:38,94），RecordingSaver.pipelineSampleRate 改 48_000；(b) 维持捕获 16k 但单独再开一路 48k 录音 tap。推荐 (a)，改动最小且与 §20.1 一致。注意 AudioPipeline.run() 转录段已固定 sampleRate:16_000（AudioPipeline.swift:59），录音段用 self.sampleRate（line 66）——把 self.sampleRate 提到 48k 即可。属音质打磨，非功能阻断，故 P1。

#### `P1` DATA-FTS-UI — FTS5 全文搜索无 UI 入口，searchTranscripts 永不被调用
- **状态**：不完整　**规格**：§3.4.2/§3.5（searchTranscripts + FTS5）
- **期望**：用户可在会议列表/某处输入关键词，调用 TranscriptRepository.searchTranscripts(query:) 得到带上下文片段（matchContext）的结果并跳转到对应会议。
- **现状**：TranscriptRepository.searchTranscripts(:46-68) 与 makeMatchContext(:72) 实现完整正确（FTS5Pattern + MATCH + rank + 100字符上下文）；FTS5 表 M9 迁移已建（BUILD-LOG 阶段2）。但全仓库无任何 UI 调用：grep searchTranscripts 仅命中 Repository 自身；SidebarView 无 .searchable/TextField/onSubmit（确认无搜索框）。功能后端就绪但用户够不到。
- **补全做法**：在 SidebarView 顶部加 SwiftUI .searchable($searchText) 或 TextField + onSubmit；在 AppModel 加 `var searchResults: [TranscriptSearchResult]` 与 `func search(_ q: String) async { searchResults = (try? await TranscriptRepository(dbPool: dbPool).searchTranscripts(query: q)) ?? [] }`；结果点击调 openMeeting(result.id)。复用已存在的 TranscriptSearchResult(SearchTypes.swift)。无新依赖。

#### `P1` DATA-SPEAKER — 回放同步字段 speaker 全程为 nil，未写库
- **状态**：不完整　**规格**：§3.4.2 + §3.2 M8（transcripts.speaker 'mic'|'system'）
- **期望**：transcripts.speaker 写入 'mic' 或 'system'（M8 迁移列），供回放/UI 区分说话来源；audioStartTime/audioEndTime/duration 已要求完整写库。
- **现状**：TranscriptRepository.saveTranscript(:24) 写库时取 seg.speaker，但 RecordingManager.handleTranscription(:209-218) 构造的 SavedTranscriptSegment 无 speaker 字段，且 uiSeg(engine 段)的 speaker 从未赋值（TranscriptSegment.swift speaker 默认 nil，引擎 ParakeetEngine/WhisperEngine 不填）。故落库 speaker 恒 NULL。audioStartTime/audioEndTime/duration 已正确写入（RecordingManager.swift:207-216），SavedTranscriptSegment 也含这三字段——这部分不算缺口。
- **补全做法**：实时管线混音后所有段 deviceType 标 .microphone（§20.5），原项目混音流本就无法区分 mic/system，speaker 字段在『混音单流』架构下语义有限。最小修复：在 RecordingManager.handleTranscription 给 uiSeg.speaker = 'mic'（混音结果约定），并让落库段携带该值。若要真正区分需双路独立转录（超出当前架构）。建议先填固定 'mic' 满足 schema 非空语义，标人工确认是否需要双路。

#### `P2` ANALYTICS-POSTHOG — PostHog 分析为本地日志桩，仅 3 个事件且无 UI 同意开关
- **状态**：桩　**规格**：§16.2（AnalyticsService + PostHog）
- **期望**：AnalyticsService 为 actor，含 AnalyticsConfig/UserSession、initAnalytics()（硬编码公钥 phc_cohh…）/disableAnalytics()、identify/startSession/endSession、约 25 个 track_* 业务事件（meeting_started/recording_stopped/meeting_deleted/settings_changed/summary_generation_*/model_changed 等），经 PostHog Swift 包或 URLSession 自报；默认 enabled=false，未 identify 不发事件；设置面板有 Analytics 同意开关 + 透明页。
- **现状**：AnalyticsService.swift 是 @MainActor @Observable 本地日志桩：track() 仅 log.info（line 20-23），无 PostHog 依赖（project.yml 无 posthog），无 identify/session/initAnalytics/disableAnalytics，业务事件只有 trackMeetingEnded/trackRecordingStarted/trackSummaryGenerated 三个（line 28-32，签名也与 §16.2 不符）。调用点仅 AppModel.swift:121,207（trackRecordingStarted/trackSummaryGenerated）。BUILD-LOG 阶段7 偏离2 明示『本地日志桩（PostHog 依赖未引）』。无设置面板 Analytics 开关（SettingsPage 仅 Summary/Transcription/Models）。
- **补全做法**：若要真接入：project.yml 加 PostHog 包（PostHog/posthog-ios）；重写 AnalyticsService 为 actor + 完整事件清单（§16.2.2 表）+ initAnalytics/disableAnalytics（§16.2.3）；在 SettingsPage 加 Analytics 标签 Toggle（开→initAnalytics+trackAnalyticsEnabled，关→disableAnalytics+trackAnalyticsDisabled）+ 透明页(trackAnalyticsTransparencyViewed)；在 §7/§15/§19 各生命周期点补 track 调用。属隐私可选打磨项（默认就该关闭采集），故 P2。需新依赖 PostHog（或选 URLSession 方案免依赖）——标人工确认是否引入。

#### `P2` AUD-LOUDNESS — 响度归一化/limiter 为 vDSP 近似（规格允许，确认非缺口）
- **状态**：不完整　**规格**：§20.4 第2条（LoudnessNormalizer，EBU R128 近似允许）
- **期望**：LoudnessNormalizer 目标 -23 LUFS；规格明确『无现成 ebur128 包，vDSP 近似 或 SignalKit BS.1770 二选一，均非基线必需，可退化为 normalizeV2』。
- **现状**：BUILD-LOG 阶段3§6 偏离2『LoudnessNormalizer/TruePeakLimiter 为 vDSP 近似（非基线精确 EBU R128）』。常量(targetLUFS=-23、truePeakLimit)与处理器结构已就位。这是 §20.4 显式允许的实现路径，非偏离。列此仅为闭环：无需补全。
- **补全做法**：无需动作（符合规格『非基线必需，vDSP 近似可接受』）。若产品要求精确广播级响度，可引 SignalKit BS.1770（新依赖，需用户确认）替换近似算法；否则保持现状。不应主动改。

#### `P2` AUD-NOISE-SUPPRESS — 降噪 NoiseSuppressor 为透传，DeepFilterNet3 未接（规格内默认行为，确认非缺口）
- **状态**：不完整　**规格**：§20.4 第3条（NoiseSuppressor，rnnoiseApplyEnabled=false）
- **期望**：降噪默认关闭（rnnoiseApplyEnabled=false），转录引擎自带噪声鲁棒性；DeepFilterNet3 CoreML 为非基线可选项。
- **现状**：BUILD-LOG 阶段3§6 偏离2『NoiseSuppressor 透传（rnnoiseApplyEnabled=false）』。OfflineAudioMixer 导出 rnnoiseApplyEnabled=false 常量（已存在）。这是规格明确的默认/非基线行为，不是偏离——列此仅为审计闭环说明：无需补全，除非产品决定开启降噪。
- **补全做法**：无需动作（符合 §20.4『默认不实现降噪』）。若未来要降噪，引 DeepFilterNet3 CoreML（新依赖，需用户确认），按帧/留余/flush 语义实现 NoiseSuppressor.process，并在 §5 麦克风增强链按『高通→降噪→归一化』顺序接入、把 rnnoiseApplyEnabled 置 true。当前不应主动改。

#### `P2` NOTIF-GATING — 通知门控不完整：只查 consentGiven，忽略偏好开关/DND/系统权限
- **状态**：不完整　**规格**：§16.1.4 门控判定链 + §16.1.3 DND 降级
- **期望**：show() 前过完整 shouldShow 链：①!consentGiven||!systemPermissionGranted→不显示；②DND 活跃→仅 .critical 放行（其余用 interruptionLevel.passive 让系统 Focus 兜底）；③按类型查 notificationPreferences.show*（.test 恒 true）。并提供 showRecordingPaused/Resumed/TranscriptionComplete/MeetingReminder/setManualDnd 等方法。
- **现状**：NotificationService.show()(:49-69) 只 `guard settings.consentGiven`（不查 systemPermissionGranted、不查 notificationPreferences.show*、不查 respectDoNotDisturb/DND）；.critical 用 interruptionLevel.critical（line 55）但无 .passive 降级。缺 show 方法：无 showRecordingPaused/showRecordingResumed/showTranscriptionComplete/showMeetingReminder/setManualDnd/clearNotifications（仅有 started/stopped/test/systemError）。NotificationModels 也缺 recordingPaused/Resumed/meetingReminder 工厂。门控宽松导致用户关了某类通知仍会收到。
- **补全做法**：在 NotificationService 加 private func shouldShow(_:)->Bool 实现三步链（§16.1.4），show() 改为先过 shouldShow；DND 活跃且非 critical 时 return，否则按 respectDoNotDisturb 设 content.interruptionLevel=.passive。补 setManualDnd(写 settings.manualDndMode 并落盘)、showRecordingPaused/Resumed/TranscriptionComplete/showMeetingReminder、clearNotifications(center.removeAllDelivered/Pending)。NotificationModels 补对应工厂(recordingPaused/Resumed/meetingReminder)。无新依赖。当前 consentGiven 在 bootstrap 置 true 故通知能发，仅过滤精度问题，P2。

#### `P2` NOTIF-SETTINGS-UI — 通知设置/勿扰/测试通知无任何 UI 入口
- **状态**：缺失　**规格**：§16.1.4/§16.1.5（设置/DND/测试通知 UI 触发）
- **期望**：设置面板有通知开关组（recordingNotifications/各 show* 偏好/notificationSound/respectDoNotDisturb）、手动勿扰开关（setManualDnd）、『发送测试通知』按钮（testWithAutoConsent/showTestNotification）。
- **现状**：NotificationService 后端含 getSettings/setSettings/showTestNotification/isDNDActive（NotificationService.swift:43-44,47,73），但全仓库无 UI 调用：grep 仅命中 AppModel.bootstrap(initialize/setConsent/requestAuthorization) 与录音 start/stop 的 showRecordingStarted/Stopped。SettingsPage 无通知标签；无测试按钮；无 DND 开关。用户无法配置或验证通知。
- **补全做法**：在 SettingsPage 加 Notifications 标签：用 @State 加载 await notifications.getSettings()，Toggle 绑 NotificationSettings 各布尔 + NotificationPreferences.show*，改动后 await notifications.setSettings(s)；加手动勿扰 Toggle（需先在 service 补 setManualDnd，见 NOTIF-GATING）；加 Button『发送测试通知』→ await notifications.showTestNotification()。复用已存在的 NotificationSettings/NotificationService 方法。无新依赖。属打磨项 P2。
