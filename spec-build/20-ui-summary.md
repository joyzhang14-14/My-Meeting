## 20. SwiftUI：AI 摘要·富文本编辑器·侧边栏·会议详情

本章覆盖 Meetily「会议内容呈现层」的 SwiftUI 重写：把摘要服务（§15）返回的结构化摘要数据渲染成可编辑文档、全局会议列表与录音状态侧边栏、应用主框架布局，以及会议详情页的两块面板（摘要 + 转录）与其上的各按钮组（生成摘要、保存/复制、转录复制、重转录）。

原项目这一层是 Next.js/React + BlockNote（ProseMirror 块编辑器）实现，所有数据靠 `invoke('api_*')` 经 Tauri 转发到 FastAPI 后端。Swift 版**没有 HTTP、没有 BlockNote/ProseMirror/Remirror/Tiptap、没有 React Context**：

- 所有 `invoke('api_*')` → 直接 `await someRepository.method(...)` / `await summaryService.method(...)`（见 §3 Repository、§15 SummaryService、§13/§14 摘要 provider）。
- BlockNote 富文本块编辑器 → **SwiftUI 数据驱动的结构化编辑**（奠基 §4.6）：`List { ForEach($sections) { Section { ForEach($blocks) { BlockRow } } } }`，每块按 `BlockType` switch 渲染，编辑直接回写 `@Observable` 结构化数据（single source of truth），无中间 ProseMirror 文档模型。
- legacy 块编辑器渲染路径 → **只读 Markdown 渲染视图**（`Text(AttributedString(markdown:))` 或 swift-markdown-ui）。
- React Context（SidebarProvider）→ `@Observable` 模型 + GRDB `ValueObservation`（会议列表自动刷新，无 5 秒轮询拉列表）。
- Tauri 事件（重转录进度）→ `AsyncStream`。

本章映射原 §21 的全部 UI/交互/状态/魔法常量，删去 BlockNote/ProseMirror、HTTP 轮询、跨平台分支与「死代码 import」陷阱（Swift 版全新实现，无历史包袱）。

> **类型来源统一**：原项目有「两套不同含义的 `Summary` 类型」+ 一套 BlockNote 类型，是最大踩坑点。Swift 版**全部收口到奠基 §3.3 的单一契约**（`SummaryResponse` / `Section` / `Block` / `BlockType` / `MeetingNotes` / `People`），不再有两套 `Summary`、也不再有 `BlockNoteBlock`。详见 §20.2。

### 20.1 目录结构与装配总览

涉及文件（均在 `MyMeeting/Views/` 与 `MyMeeting/Models/`、`MyMeeting/App/` 下）：

```text
MyMeeting/Models/
└── SummaryContracts.swift          # §3.3 的 SummaryResponse/Section/Block/BlockType/MeetingNotes/People（奠基已定义，本章引用）
                                    # 另：AggregatedSummary（整篇聚合结果，含 _section_order）、SummaryStatus 枚举

MyMeeting/Views/Summary/
├── SummaryView.swift               # 摘要渲染总入口（原 BlockNoteSummaryView 角色）：按 SummaryStatus 三态分发 + 结构化/markdown 两种内容
├── RichTextBlockEditor.swift       # 数据驱动结构化富文本编辑器（原 BlockNoteEditor.Editor 角色）
├── BlockRow.swift                  # 单块渲染/编辑行（原 Block.tsx 角色）：按 BlockType switch
├── MarkdownSummaryView.swift       # 只读 Markdown 渲染（原 legacy AISummary 的「只读兜底」+ markdown 路径）
├── EmptyStateSummaryView.swift     # 无摘要空状态卡片（含 Generate Summary 按钮）
└── EditableTitleView.swift         # 可编辑标题（被摘要面板与编辑器分区复用）

MyMeeting/Views/MeetingDetail/
├── MeetingDetailView.swift         # 会议详情容器（NavigationSplitView 右栏；内部转录/摘要/笔记 tab）
├── SummaryPanel.swift              # 摘要面板（标题区 + 按钮组 + SummaryView）
├── SummaryGeneratorButtonGroup.swift  # 生成/停止摘要 + AI 模型设置 + 模板选择
├── SummaryUpdaterButtonGroup.swift    # 保存 / 复制
├── TranscriptPanel.swift           # 转录面板（虚拟化转录视图 + 自定义 prompt 输入）
├── TranscriptButtonGroup.swift     # 复制转录 / 打开录音文件夹 / 重转录（beta，Enhance）
└── MeetingNotesPanel.swift         # 会议手记 tab（Markdown 编辑，落 meeting_notes 表）

MyMeeting/Views/Sidebar/
└── SidebarView.swift               # 会议列表树 + 搜索 + 录音按钮 + 设置 + 增删改会议（NavigationSplitView 左栏）

MyMeeting/Views/Framework/
├── BrandLogoView.swift             # 品牌 Logo（点击弹 About）
├── AppInfoButton.swift             # About 入口按钮
└── AboutView.swift                 # About 内容（版本/许可/链接）

MyMeeting/App/
├── RootView.swift                  # NavigationSplitView 装配（SidebarView | MeetingDetailView），见 §17
└── AppModel.swift                  # 根状态聚合（见 §17）；SidebarModel/MeetingDetailModel 为其子模型
```

> 注：原 `BasicBlockNoteTest.tsx`（未挂载的 BlockNote demo）、`MainContent`/`MainNav`（处理侧栏折叠左边距、极简标题条的 React 布局壳）在 Swift 版被 `NavigationSplitView` 原生侧栏折叠与窗口标题栏取代，**不单独建文件**。`RetranscribeDialog` 的实现归 §8（音频导入·重转录），本章只在 §20.6.5 给出它在详情页的挂载点与对外形态。

#### 装配关系（状态模型与视图挂载点）

原 React 用多层嵌套 Provider（`SidebarProvider` 依赖外层 `RecordingStateContext`/`ConfigContext`）。Swift 版用一个根 `AppModel`（`@MainActor @Observable`，见 §17）聚合各子模型，`RootView` 用 `.environment(appModel)` 注入，子视图 `@Environment(...)` 读取：

```swift
@main struct MyMeetingApp: App {
    @State private var appModel = AppModel()   // 内含 recordingModel/configModel/sidebarModel/...
    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appModel)
                .environment(appModel.recordingModel)   // 录音状态唯一真源（§17）
                .environment(appModel.configModel)       // betaFeatures/语言/转录模型配置（§17）
                .environment(appModel.sidebarModel)      // 本章侧边栏状态（§20.7）
        }
        Settings { SettingsRootView() }                  // §19
        MenuBarExtra(...) { ... }                        // §17
    }
}

struct RootView: View {
    @Environment(SidebarModel.self) private var sidebar
    var body: some View {
        NavigationSplitView(columnVisibility: $sidebar.columnVisibility) {
            SidebarView()                                // 左栏（§20.7）
        } detail: {
            if let id = sidebar.currentMeetingID {
                MeetingDetailView(meetingID: id)         // 右栏（§20.6）
            } else {
                HomeRecordingView()                       // 首页录音入口（§18）
            }
        }
    }
}
```

要点对照：
- 原 `SidebarProvider` 必须包在使用 `useSidebar()` 的组件外层、且依赖更外层 `RecordingStateContext` → Swift 版 `SidebarModel` 是 `AppModel` 的子模型，构造时持有 `recordingModel`/`configModel` 引用，无嵌套顺序问题。
- 原侧栏折叠 = `isCollapsed` + `MainContent` 调左边距 → Swift 版用 `NavigationSplitView` 的 `columnVisibility`（`.detailOnly` ≈ 折叠、`.all` ≈ 展开），原生过渡，不需手算 `ml-16`/`ml-64` 与 300ms 动画。
- 详情页 props（原 `meeting-details/page-content.tsx` 用 hooks 拼装后透传给 SummaryPanel/TranscriptPanel）→ Swift 版由 `MeetingDetailModel`（`@Observable`，§20.6）持有全部状态与方法，面板视图 `@Bindable`/`@Environment` 直接读写，**不再 lift state up + props 回调**。

### 20.2 数据模型：统一到 §3.3 单一契约

原项目最易踩坑处：两个同名 `Summary`（块结构 vs 扁平字符串数组）+ BlockNote 类型。Swift 版**全部废弃，统一用奠基 §3.3 契约**。复刻者只需引用 §3.3，不要重新发明类型。

#### 20.2.1 结构化摘要类型（来自 §3.3，本章直接复用）

```swift
// 均定义于 §3.3，本章引用即可
enum BlockType: String, Codable, Sendable { case text, bullet, heading1, heading2 }   // 四值，UI 只按这四种渲染
struct Block:   Codable, Identifiable, Sendable { var id: String; var type: BlockType; var content: String; var color: String }  // color 仅 "gray" 或 ""
struct Section: Codable, Sendable { var title: String; var blocks: [Block] }
struct People:  Codable, Sendable { var title: String; var blocks: [Block] }           // 与 Section 同形
struct MeetingNotes: Codable, Sendable { var meeting_name: String; var sections: [Section] }
struct SummaryResponse: Codable, Sendable {   // 单个 chunk 的 LLM 结果（六大类 + MeetingNotes）
    var MeetingName: String
    var People: People
    var SessionSummary: Section
    var CriticalDeadlines: Section
    var KeyItemsDecisions: Section
    var ImmediateActionItems: Section
    var NextSteps: Section
    var MeetingNotes: MeetingNotes
}
```

> 键名 PascalCase（`MeetingName`/`SessionSummary`/`People`…）大小写与拼写**不可改**（奠基铁律 #8）；UI 按精确键名取分区。

原前端三套类型如何统一映射：
- 原 `@/types` 的「块结构 Summary」（`{ [sectionKey]: Section }`，Section=`{title, blocks}`）→ 本章用于 **UI 渲染/编辑的整篇聚合结果**，下面定义 `AggregatedSummary` 承载。
- 原 `@/types/summary` 的「扁平 Summary」（`{ key_points: string[], action_items: string[], ... }`）→ **整体删除**。它原本只在 SummaryPanel 一个永不命中的浮层里被访问（`summaryResponse.summary.key_points.blocks` 这种历史混合形态，运行路径上恒为 `null`）。Swift 版**不复刻该浮层**，不需要这套类型。
- 原 `BlockNoteBlock`（ProseMirror 块）+ `SummaryFormat = 'legacy'|'markdown'|'blocknote'` + `SummaryDataResponse` → **删除**。Swift 版摘要数据只有两种实际形态：①结构化（`AggregatedSummary`，可编辑）②纯 Markdown 字符串（只读）。判定见 §20.4。

#### 20.2.2 整篇聚合摘要（UI 渲染/编辑的单一事实源）

摘要服务（§15）把多个 chunk 的 `SummaryResponse` 聚合成整篇会议纪要，存入 `summary_processes.result`（JSON 字符串，§3.1）。UI 用一个有序分区结构承载，便于 `ForEach` 渲染与编辑回写：

```swift
struct SummarySectionVM: Identifiable, Sendable {     // 一个可编辑分区（对应原 Section）
    var id: String          // 分区 key，如 "SessionSummary" / "ImmediateActionItems" / 自定义 "section1"
    var title: String       // 分区显示标题
    var blocks: [Block]     // §3.3 Block；编辑直接改这里
}

@MainActor @Observable
final class AggregatedSummary: Identifiable {          // 整篇摘要，UI single source of truth
    var meetingName: String = ""
    var sections: [SummarySectionVM] = []              // 有序；顺序即 _section_order
    // 从 summary_processes.result JSON 装载 / 序列化回 JSON：
    init(fromResultJSON json: String?) { /* 解析聚合 result（含 MeetingName + 六大类 + MeetingNotes.sections + _section_order），见 §15 聚合规则 */ }
    func toResultJSON() -> String { /* 序列化回 summary_processes.result 的形状 */ }
    var hasContent: Bool { sections.contains { !$0.blocks.isEmpty } }   // 任一分区有非空块
}
```

> `_section_order`（原 `SummaryDataResponse._section_order` / legacy 分区顺序）在 Swift 版即 `sections` 数组顺序，序列化时随 result JSON 一并存（聚合形状与排序规则归 §15）。

#### 20.2.3 摘要状态机 SummaryStatus

贯穿本章的摘要状态联合类型（原 `useSummaryGeneration` 的 `SummaryStatus`），Swift 版定义在摘要服务侧（§15），本章引用：

```swift
enum SummaryStatus: String, Sendable {
    case idle, processing, summarizing, regenerating, completed, error
}
```

- `processing | summarizing | regenerating` 三态统一视为「加载中」（`isSummaryLoading`）：SummaryView、SummaryPanel、SummaryGeneratorButtonGroup 都用这条判定切到 loading UI。
- `getSummaryStatusMessage(_ status:) -> String` 把状态映射为人类可读文案（`processing`→"分析转录中…"、`summarizing`→"生成摘要中…"、`regenerating`→"重新生成中…"、`completed`→"完成"、`error`→"出错"，`idle`→空串）。实现归 §15，本章按字段名调用。

> 状态来源（重要差异）：原项目用 `SidebarProvider` 每 5000ms `invoke('api_get_summary')` 轮询后端进程状态。Swift 版摘要服务（§15）是**进程内 `async` 任务 + `@Observable` 状态属性**，UI 直接观察 `meetingDetailModel.summaryStatus`，**没有轮询**。原轮询的边界语义（completed/error/failed/cancelled 终态、超时保护 MAX_POLLS=200≈16.5 分钟、5 秒间隔）由 §15 的任务状态机/超时取代，本章不再实现轮询。

#### 20.2.4 EditableTitleView（被摘要面板与编辑器分区复用）

```swift
struct EditableTitleView: View {
    let title: String
    @Binding var isEditing: Bool
    let onCommit: (String) -> Void          // 失焦或非 Shift 回车提交
    var onDelete: (() -> Void)? = nil       // 可选删除
    // body：isEditing 时 TextField(自动随内容增高，axis:.vertical)，.onSubmit { onCommit } + 失焦提交；
    //       否则 Text 大标题，hover 显示「编辑笔」按钮（设 isEditing=true）与可选「删除」按钮。
}
```

行为对照原 `EditableTitle`：编辑态用可多行增高的 `TextField(text:, axis: .vertical)`（替代原 auto-resize `<textarea>`，SwiftUI 原生支持随内容增高，无需手算 `scrollHeight`）；非编辑态用 `Text` + hover 浮现的编辑/删除按钮（`.onHover` 控制可见）。回车提交：`.onSubmit { onCommit(text) }`，Shift+Enter 换行由 `axis:.vertical` 的 TextField 原生处理。

### 20.3 只读 Markdown 渲染（取代 legacy 块编辑器）

原 `AISummary`（index.tsx）+ `Section.tsx` + `Block.tsx` 是一个 Notion 式可编辑块文档，仅在格式判定为 `legacy` 时使用，内部含大量 DOM 级交互（slash 命令、多块拖选、撤销重做、右键菜单、回车分块、退格合并）。

Swift 版**不复刻 legacy 可编辑块编辑器**：所有「可编辑」需求由 §20.5 的 `RichTextBlockEditor`（数据驱动结构化编辑）统一承担，能力更强且无 DOM 黑魔法。原 legacy 路径在 Swift 版退化为**只读 Markdown 渲染兜底**（当摘要数据是纯 Markdown 字符串、或聚合数据需快速预览时）。

```swift
struct MarkdownSummaryView: View {
    let markdown: String
    var body: some View {
        ScrollView {
            // 优先 Text(AttributedString(markdown:options:)) 渲染（支持加粗/斜体/列表/标题的基础子集）；
            // 富排版（多级标题、代码块、表格）用 swift-markdown-ui 的 Markdown(markdown)（若引入该包）。
            if let attr = try? AttributedString(markdown: markdown,
                   options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                Text(attr).textSelection(.enabled)
            } else {
                Text(markdown).textSelection(.enabled)
            }
        }
    }
}
```

保留的原 legacy 行为中仍有价值的部分（迁移到别处，不在本视图）：
- **导出 Markdown**（原 `convertToMarkdown()` + `handleExport()`）→ 迁到 `RichTextBlockEditor.exportMarkdown()`（§20.5）与详情页导出按钮（§20.6）。映射规则照搬：分区标题 → `## title`；块按 type：`heading1`→`### `、`heading2`→`#### `、`bullet`→`- `、`text`→纯段落；文档首行带会议 id/title/日期。
- **复制选中内容**（原 Cmd+C 把所选块用 `\n` 连接写剪贴板）→ 结构化编辑器用系统多选 + 复制，或详情页「复制摘要」按钮整篇复制（§20.6.3）。

被删除（不复刻）的原 legacy 细节：slash 命令菜单（`/` 触发，`COMMANDS` 四项 text/bullet/h1/h2）改由 §20.5 工具栏「加块菜单」承担；多块鼠标拖选（`getBlockRange`/`getAllBlocks` 跨分区扁平区间）、撤销重做历史（`history`/`currentHistoryIndex`，Cmd+Z/Cmd+Shift+Z）、右键上下文菜单（160×80 坐标夹取）、`generateUniqueId(sectionKey)`=`${key}-${Date.now()}-${random.substr(2,9)}`、`data-block-id` querySelector 聚焦、`sr-only` textarea 承载复制——这些都是 DOM/contenteditable 特有的 workaround，SwiftUI 不需要（块有原生 `id`、`@FocusState` 管焦点、`ForEach` 数据驱动，撤销重做用 `UndoManager` 见 §20.5）。

### 20.4 SummaryView（摘要渲染总入口，状态三态分发）

`SummaryView` 是会议详情**实际使用的摘要渲染入口**（SummaryPanel 引用它，对应原 `BlockNoteSummaryView`）。它按 `SummaryStatus` 与摘要数据形态分发。

```swift
struct SummaryView: View {
    // 输入（由 MeetingDetailModel 提供，§20.6）
    @Bindable var summary: AggregatedSummary       // 结构化数据，single source of truth（可空内容用 hasContent 判断）
    let markdownFallback: String?                  // 当摘要为纯 Markdown 文本时（无结构化）
    let status: SummaryStatus
    let error: String?
    let meeting: MeetingHeader                      // { id, title, createdAt }
    let onSave: () async -> Void                    // 保存（落 summary_processes.result）
    let onRegenerate: () async -> Void
    @Binding var isDirty: Bool                       // 编辑脏标志，回传父级

    var body: some View {
        if let error { errorCard(error) }                                  // 错误卡片
        else if status == .processing || status == .summarizing
                 || status == .regenerating { loadingCard(status) }        // 加载三态：蓝色 + spinner + 文案
        else if let md = markdownFallback, !md.isEmpty {                    // 纯 Markdown：只读渲染
            MarkdownSummaryView(markdown: md)
        } else if summary.hasContent {                                     // 结构化：可编辑
            RichTextBlockEditor(summary: summary, isDirty: $isDirty)
        } else if status == .completed {                                   // 完成但空：空内容卡片
            noContentCard()                                                 // 「No summary content」
        } else {                                                           // idle 且无内容
            EmptyStateSummaryView(...)                                      // §20.8（由父级也可直接放）
        }
    }
}
```

格式判定（取代原 `detectSummaryFormat` 的三态优先级判定）：Swift 版只有两种内容形态，判定大幅简化——
- 有结构化数据（`summary.hasContent`）→ `RichTextBlockEditor`（可编辑）。对应原 `blocknote`/`legacy`（可编辑）两路合并。
- 否则有 `markdownFallback` 非空 → `MarkdownSummaryView`（只读）。对应原 `markdown` 路（原是「把 markdown 解析成 BlockNote 块再渲染」，Swift 版直接渲染 Markdown，不需要中间块模型）。
- 都没有 → 按 status 显示空内容/空状态卡。

脏标志机制（对照原 `isDirty`/`currentBlocks`/`isContentLoaded`）：
- 结构化编辑直接改 `AggregatedSummary`（@Observable）。`RichTextBlockEditor` 内用一个标志区分「初始装载」与「用户编辑」：初次绑定/重新装载数据后，用一次性 `Task { try? await Task.sleep(for: .milliseconds(100)); contentLoaded = true }` 把 `contentLoaded` 置 true，**之后**才允许编辑回调置 `isDirty = true`（避免初始渲染误判为编辑）。对应原 `setTimeout(...,100)` + `isContentLoaded.current`。
- `isDirty` 通过 `@Binding` 上抛父级（替代原 `onDirtyChange` 回调），驱动 SummaryUpdaterButtonGroup 的 Save 按钮变绿。

命令式接口（原 `BlockNoteSummaryViewRef`：`saveSummary()`/`getMarkdown()`/`isDirty`）→ Swift 版**不用 ref**：保存与取 Markdown 都由 `MeetingDetailModel` 的方法承担（数据本就在 `AggregatedSummary`，父级直接调用）：
- 原 `saveSummary()` → `MeetingDetailModel.saveSummary()`：若不脏直接返回；否则 `summary.toResultJSON()` → 落 `summary_processes.result`（§3/§15），清 `isDirty`；失败弹错误 alert。
- 原 `getMarkdown()` → `AggregatedSummary` 上的 `func exportMarkdown() -> String`（同 §20.5 导出，供复制/导出按钮用）。

### 20.5 RichTextBlockEditor（数据驱动结构化富文本编辑器）

取代原 `BlockNoteEditor/Editor.tsx`（BlockNote/ProseMirror 封装）。Swift 版是**纯 SwiftUI 数据驱动结构化编辑**（奠基 §4.6），编辑直接回写 `@Observable` 结构化数据，无中间富文本文档模型。

```swift
struct RichTextBlockEditor: View {
    @Bindable var summary: AggregatedSummary       // single source of truth
    @Binding var isDirty: Bool
    @FocusState private var focusedBlock: String?  // 当前聚焦块 id（替代原 querySelector 聚焦）
    @State private var contentLoaded = false       // 初始装载完成标志（见 §20.4 脏标志）
    @Environment(\.undoManager) private var undoManager   // 撤销重做（替代原自研 history 栈）

    var body: some View {
        List {
            ForEach($summary.sections) { $section in
                Section {
                    ForEach($section.blocks) { $block in
                        BlockRow(block: $block, isFocused: focusedBlock == $block.id,
                                 onEdit: { markDirty() })
                            .focused($focusedBlock, equals: block.id)
                    }
                    .onMove   { from, to in section.blocks.move(fromOffsets: from, toOffset: to); markDirty() }
                    .onDelete { idx in section.blocks.remove(atOffsets: idx); markDirty() }
                } header: {
                    SectionHeaderRow(section: $section,
                                     onAddBlock: { type in addBlock(to: $section, type: type) },
                                     onDeleteSection: { deleteSection(id: section.id) })
                }
            }
            .onMove { from, to in summary.sections.move(fromOffsets: from, toOffset: to); markDirty() }
        }
        .listStyle(.inset)
        .toolbar { /* 加分区、加块（菜单选 type）、撤销/重做 */ }
    }

    private func markDirty() { if contentLoaded { isDirty = true } }
}
```

要点（保留原编辑器的「核心能力」，去掉 DOM 实现）：

1. **三层结构 `List → Section → BlockRow`**：对应原 `AISummary → Section → BlockComponent` 三层，但纯数据驱动。`$summary.sections` / `$section.blocks` 用 binding 直写，编辑即改 `@Observable`，自动驱动渲染与脏标志（single source of truth）。

2. **块按 `BlockType` switch 渲染**：交给 `BlockRow`（§20.5.1）。

3. **块增删/重排**：
   - 重排：`ForEach(...).onMove`（块在分区内移动、分区整体移动），替代原跨分区鼠标拖选 + `getBlockRange`。
   - 删除：`.onDelete`（左滑或编辑模式删除），替代原退格删除/批量删除。
   - 加块：分区头工具栏「加块菜单」（菜单四项 text/bullet/heading1/heading2，对应原 slash `COMMANDS`），`addBlock(to:type:)` 在分区末尾或当前块后插入新块（新 `id = UUID().uuidString`，`color = ""`，新块 type=所选）。回车在某块尾部新建块也可走此路径（见 §20.5.1）。
   - 加分区：工具栏「加分区」→ `summary.sections.append(SummarySectionVM(id:"section\(N)", title:"", blocks:[空 text 块]))`，对应原 `handleAddSection()` 的 `section{N}` + 一个空 text 块。
   - 删分区：分区头删除按钮 → `deleteSection(id:)`，对应原 `handleSectionDelete`。

4. **撤销/重做**：用系统 `@Environment(\.undoManager)`（Cmd+Z/Cmd+Shift+Z 系统默认绑定），在每次结构变更前 `undoManager?.registerUndo(...)`，替代原自研 `history: Summary[]` + `currentHistoryIndex` + `isUndoRedoing` 三状态与手动快捷键绑定。

5. **分区标题**：`SectionHeaderRow` 内用 `EditableTitleView`（§20.2.4）显示/编辑分区标题，旁边删除按钮（`onDeleteSection`）。对应原 Section.tsx 的 `EditableTitle` + 「Delete」按钮。原 framer-motion 错峰淡入动画（`delay: index*0.1`）→ SwiftUI 可选 `.transition(.opacity)` + `.animation`，非必需。

6. **导出 Markdown**（保留原 `convertToMarkdown` 语义）：

```swift
extension AggregatedSummary {
    func exportMarkdown(meeting: MeetingHeader) -> String {
        var out = "# \(meeting.title)\n\n_\(meeting.id) · \(meeting.createdAt)_\n\n"
        for s in sections where !s.blocks.isEmpty {
            out += "## \(s.title)\n\n"
            for b in s.blocks {
                switch b.type {
                case .heading1: out += "### \(b.content)\n\n"
                case .heading2: out += "#### \(b.content)\n\n"
                case .bullet:   out += "- \(b.content)\n"
                case .text:     out += "\(b.content)\n\n"
                }
            }
            out += "\n"
        }
        return out
    }
}
```

> 保存机制：编辑器本身**不直接落库**，只改 `AggregatedSummary`（@Observable）。最终由 `MeetingDetailModel.saveSummary()`（§20.6）`summary.toResultJSON()` → 写 `summary_processes.result`（§3/§15）。对应原「Editor 上抛 currentBlocks → BlockNoteSummaryView.saveSummary 生成 {markdown, summary_json} → onSave 落库」，Swift 版链路更短（数据本就是结构化的）。

#### 20.5.1 BlockRow（单块渲染/编辑行）

取代原 `Block.tsx`（`BlockComponent`）。按 `BlockType` switch 渲染，块内文本用 macOS 26 富文本 `TextEditor` 或 `TextField`。

```swift
struct BlockRow: View {
    @Binding var block: Block
    var isFocused: Bool
    let onEdit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            switch block.type {
            case .heading1:
                blockTextField().font(.title).fontWeight(.bold)
            case .heading2:
                blockTextField().font(.title2).fontWeight(.semibold)
            case .bullet:
                HStack(alignment: .top) {
                    Text("•").foregroundStyle(.secondary)
                    blockTextField()
                }
            case .text:
                blockTextField().font(.body)
            }
        }
        .foregroundStyle(block.color == "gray" ? .secondary : .primary)   // color=="gray" 灰字
    }

    @ViewBuilder private func blockTextField() -> some View {
        // macOS 26：块内富文本用 TextEditor(text: $attributedString) 富文本绑定；
        // 纯文本场景用多行增高 TextField，随内容增高（替代原 auto-resize textarea）。
        TextField("", text: $block.content, axis: .vertical)
            .textFieldStyle(.plain)
            .focused($focused)
            .onChange(of: block.content) { _, _ in onEdit() }   // 编辑即置脏
    }
}
```

保留的原 `BlockComponent` 行为（SwiftUI 等价）：
- **按 type 套字号字重**：`heading1`→`.title`+`.bold`、`heading2`→`.title2`+`.semibold`、`bullet`→前置「•」、`text`→`.body`；`color=="gray"` 渲染次要色。对应原 Tailwind `text-xl font-bold` 等。
- **自动增高输入**：`TextField(axis: .vertical)` 随内容增高（替代原每次 content 变化置 `height=auto` 再设 `scrollHeight`）。
- **聚焦**：`@FocusState`（替代原 `isSelected` 自动 `focus()` + 光标置 0、`data-block-id` querySelector）。
- **富文本内嵌**：奠基 §4.6 指定块内可用 macOS 26 `TextEditor(text: $attributedString)` 承载富文本（加粗/斜体等内联样式）；若块只需纯文本，用上面的 `TextField`。`Block.content` 为纯文本时直接存字符串；需富文本时块内维护 `AttributedString` 并在保存时序列化（基础实现可只用纯文本 + Markdown 内联标记）。

被删除（DOM/contenteditable 特有，SwiftUI 不需要）：slash 命令菜单（`/` 触发的 `COMMANDS` 下拉，方向键高亮 + `scrollIntoView` + Esc 删 `/`）→ 改由编辑器工具栏「加块菜单」与「转换块类型」菜单承担；回车按光标拆分块（`onCreateNewBlock(光标后文本, type, 光标前文本)`）、退格块首合并到上一块（`dataset.mergeContent`）、光标块首/块尾上下导航（`onNavigate`）—这些靠 `selectionStart===0`/contenteditable 光标的交互在 SwiftUI 用更简单的方式：回车新建块走工具栏/快捷键，块合并/删除走 `.onDelete`，块间导航走 Tab/方向键 + `@FocusState`。`substr(2,9)` 随机 id → `UUID().uuidString`；`setTimeout(...,0)` 聚焦 → `@FocusState` 直接赋值；`w-64` 菜单宽、`animate-in fade-in` 动画 → SwiftUI 默认尺寸/`.transition`。

### 20.6 会议详情容器与面板

会议详情页（`MeetingDetailView`）是 `NavigationSplitView` 的右栏（detail），承载转录、摘要、笔记。原项目是「左 TranscriptPanel + 右 SummaryPanel」横向两栏；Swift 版保留两栏布局，并增加「笔记」入口（对应 `meeting_notes` 表，§3）。所有状态由 `MeetingDetailModel` 持有。

```swift
@MainActor @Observable
final class MeetingDetailModel {
    let meetingID: String
    var meeting: MeetingHeader = .placeholder           // { id, title, createdAt }
    var meetingTitle: String = ""                       // 可编辑标题
    var isEditingTitle = false
    var isTitleDirty = false

    var transcripts: [Transcript] = []                  // §3.2；ValueObservation 自动刷新
    var summary = AggregatedSummary(fromResultJSON: nil)
    var summaryMarkdownFallback: String? = nil
    var summaryStatus: SummaryStatus = .idle
    var summaryError: String? = nil
    var isSummaryDirty = false
    var isSaving = false

    var customPrompt: String = ""                       // AI 摘要上下文（参会人/背景/目标）
    var modelConfig: ModelConfig = .default             // §19/§13 摘要模型配置
    var isModelConfigLoading = false
    var availableTemplates: [SummaryTemplate] = []      // §13 模板：{ id, name, description }
    var selectedTemplate: String = ""

    // 方法（取代原 hooks：useMeetingData/useSummaryGeneration/useMeetingOperations/
    //                    useModelConfiguration/useTemplates/useCopyOperations）
    func load() async { /* 读 meeting + transcripts(ValueObservation) + summary(result JSON) + 模型配置 + 模板 */ }
    func saveTitle() async                              // api_save_meeting_title → MeetingRepository（§3）
    func saveSummary() async                            // 落 summary_processes.result（§15）
    func saveAll() async                                // 标题 + 摘要一并保存
    func generateSummary(customPrompt: String) async    // §15 SummaryService.process(...)（含模型就绪检查，见 §20.6.2）
    func stopGeneration()                               // Task.cancel()（§2.1 取消语义）
    func regenerateSummary() async                      // 重生成（失败/取消保留上版 → summary_processes.result_backup，§3）
    func copySummary() async                            // 整篇 Markdown 写剪贴板（NSPasteboard）
    func copyTranscript()                               // 转录文本写剪贴板
    func openMeetingFolder() async                      // NSWorkspace 打开录音文件夹
    func exportSummaryMarkdown() async                  // .fileExporter 导出 .md（§4.6）
    func saveModelConfig(_ config: ModelConfig?) async  // §19
    func selectTemplate(id: String, name: String)       // §13
}
```

> 原详情页（`page-content.tsx`）用 6 个 hook 计算状态后 props 透传给两个面板。Swift 版全收口到 `MeetingDetailModel`，面板视图 `@Bindable`/`@Environment` 直接读写，**取消 lift state up + props 回调链**。原 `invoke('api_*')` 映射：`api_get_meeting`/`api_get_meeting_transcripts`→Repository（§3）；`api_save_meeting_title`/`api_save_meeting_summary`→Repository（§3/§15）；`api_process_transcript`/`api_get_summary`/`api_cancel_summary`→SummaryService（§15）；`api_list_templates`→TemplateService（§13）；`api_get/save_model_config`/`api_get_api_key`→SettingsRepository + Keychain（§14/§19）。

#### 20.6.0 MeetingDetailView（容器）

```swift
struct MeetingDetailView: View {
    let meetingID: String
    @State private var model: MeetingDetailModel
    var body: some View {
        @Bindable var m = model
        HSplitView {                       // 左转录 / 右摘要（替代原 md:w-1/4 lg:w-1/3 响应式两栏）
            TranscriptPanel(model: m)
            SummaryPanel(model: m)
        }
        .navigationTitle(m.meetingTitle)
        .task(id: meetingID) { await model.load() }
        .toolbar { /* 标题编辑、导出 .md、复制摘要 等也可放此处 */ }
    }
}
```

> 会议手记 tab（`MeetingNotesPanel`，对应 `meeting_notes` 表）可作为右栏内的分段控件（`Picker`/`TabView`：转录 | 摘要 | 笔记），或独立路由（原侧栏对「无 `-` 的 id」会 `router.push('/notes/<id>')`）。笔记编辑用 `TextEditor` 双存 `notes_markdown`/`notes_json`，落 `meeting_notes` 表（§3.1）。

#### 20.6.1 SummaryPanel（摘要面板，三大状态分支）

对应原 `SummaryPanel.tsx`。

```swift
struct SummaryPanel: View {
    @Bindable var model: MeetingDetailModel
    private var isSummaryLoading: Bool {
        [.processing, .summarizing, .regenerating].contains(model.summaryStatus)
    }
    var body: some View {
        VStack(spacing: 0) {
            header()   // 标题区（EditableTitleView + 按钮组）
            content()
        }
    }
    @ViewBuilder private func content() -> some View {
        if isSummaryLoading {
            SummaryGeneratorButtonGroup(model: model)      // 可点 Stop
            Spacer(); ProgressView("Generating AI Summary..."); Spacer()
        } else if !model.summary.hasContent && model.summaryMarkdownFallback == nil {
            SummaryGeneratorButtonGroup(model: model)
            EmptyStateSummaryView(hasModel: model.modelConfig.hasModel,
                                  isGenerating: false,
                                  onGenerate: { Task { await model.generateSummary(customPrompt: model.customPrompt) } })
        } else {
            HStack {                                        // 标题区两个按钮组：左 Generator、右 Updater
                SummaryGeneratorButtonGroup(model: model)
                Spacer()
                SummaryUpdaterButtonGroup(model: model)
            }
            SummaryView(summary: $model.summary, markdownFallback: model.summaryMarkdownFallback,
                        status: model.summaryStatus, error: model.summaryError,
                        meeting: model.meeting,
                        onSave: { await model.saveSummary() },
                        onRegenerate: { await model.regenerateSummary() },
                        isDirty: $model.isSummaryDirty)
            if model.summaryStatus != .idle { statusBar(model.summaryStatus) }   // error 红/completed 绿/其余蓝
        }
    }
}
```

三大状态分支（照搬原 SummaryPanel）：
- **加载中**（status ∈ {processing, summarizing, regenerating}）：上方 `SummaryGeneratorButtonGroup`（可点 Stop），下方居中 `ProgressView` + 「Generating AI Summary...」。
- **无摘要**（无结构化内容也无 markdown）：上方居中 `SummaryGeneratorButtonGroup`，下方 `EmptyStateSummaryView`（`hasModel = modelConfig.provider != nil && modelConfig.model != nil`，点击 `generateSummary(customPrompt)`）。
- **有摘要**：标题区两个按钮组（左 Generator、右 Updater），内容区 `SummaryView`；底部若 `summaryStatus != .idle` 显示状态条（error 红、completed 绿、其余蓝，文案 `getSummaryStatusMessage`）。

> **删除**：原 SummaryPanel 底部那个 `summaryResponse` 非 null 时 `fixed` 渲染的 Key Points/Action Items/Decisions/Main Topics 四宫格浮层（混合历史形态、运行路径恒为 null、永不出现）—— Swift 版**不复刻**，连带删除扁平 `summary.ts` 类型（§20.2.1）。

#### 20.6.2 SummaryGeneratorButtonGroup（生成/停止 + 模型设置 + 模板）

对应原同名组件。职责：生成/停止摘要、AI 模型设置弹窗、摘要模板下拉。

```swift
struct SummaryGeneratorButtonGroup: View {
    @Bindable var model: MeetingDetailModel
    @State private var showModelSettings = false
    var body: some View {
        if model.transcripts.isEmpty { EmptyView() }       // hasTranscripts==false → 整组件不渲染
        else {
            HStack {
                if [.processing,.summarizing,.regenerating].contains(model.summaryStatus) {
                    Button("Stop", role: .destructive) { model.stopGeneration() }   // 红橙渐变
                } else {
                    Button("Generate Summary") { Task { await checkModelsAndGenerate() } }
                }
                Button { showModelSettings = true } label: { Label("AI Model", systemImage: "gearshape") }
                if !model.availableTemplates.isEmpty {       // 模板下拉
                    Menu("Template") {
                        ForEach(model.availableTemplates) { t in
                            Button { model.selectTemplate(id: t.id, name: t.name) } label: {
                                Label(t.name, systemImage: model.selectedTemplate == t.id ? "checkmark" : "")
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showModelSettings) { ModelSettingsView(model: model) }   // §19 ModelSettingsModal 等价
        }
    }
}
```

关键交互（生成前的模型就绪检查，照搬原 `checkOllamaModelsAndGenerate`，但 `invoke` → 服务调用）：

```swift
func checkModelsAndGenerate() async {
    let cfg = model.modelConfig
    switch cfg.provider {
    case "builtin-ai":                                   // 进程内 MLX（§13）
        guard let name = cfg.model, !name.isEmpty else { /* toast：先选模型 */ return }
        if await builtInAIService.isModelReady(modelName: name, refresh: true) {
            await model.generateSummary(customPrompt: model.customPrompt)
        } else {
            let info = await builtInAIService.modelInfo(modelName: name)   // BuiltInModelInfo
            switch info.status {                          // 按 status.type 给不同提示
            case .downloading:  /* toast：下载中，显示进度 */ break
            case .notDownloaded, .corrupted, .error: /* toast 报错 + 打开模型设置 sheet */ showModelSettings = true
            }
        }
    case "ollama":                                       // 本地 HTTP（§14）
        do {
            let models = try await ollamaProvider.listModels(endpoint: cfg.ollamaEndpoint)
            if models.isEmpty { /* toast：提示下载 gemma2:2b + 打开设置 */ showModelSettings = true }
            else { await model.generateSummary(customPrompt: model.customPrompt) }
        } catch {
            if OllamaError.isNotInstalled(error) {        // isOllamaNotInstalledError 等价
                // toast 带「Download」动作 → NSWorkspace.open("https://ollama.com/download")
            }
        }
    default:                                              // 云端 provider（claude/groq/openai/openrouter/gemini）
        await model.generateSummary(customPrompt: model.customPrompt)   // 非 ollama/builtin-ai 直接生成
    }
}
```

对照原行为逐条保留：`builtin-ai` 先 `builtin_ai_is_model_ready(refresh:true)`，未就绪取 `builtin_ai_get_model_info` 按 `status.type`（downloading/not_downloaded/corrupted/error）分别提示（→ `BuiltInAIService`，§13）；`ollama` 先 `get_ollama_models(endpoint:)`，空列表提示下载 `gemma2:2b`，捕获未安装错误给带「Download」动作的提示（→ `OllamaProvider`/`NSWorkspace`，§14）；其余 provider 直接生成。原 `invoke('open_external_url')` → `NSWorkspace.shared.open(URL)`。`hasTranscripts==false → 返回 null` → `transcripts.isEmpty` 时整组件 `EmptyView()`。

> **删除/改写**：原 `onOpenModelSettings(openFn)` 回调注册模式（mount 时把「打开设置」函数注册回父级、父级保留引用以便外部触发）—— Swift 版不需要：模型设置 sheet 由本视图 `@State showModelSettings` 直接控制，外部若需触发（如菜单），由 `MeetingDetailModel` 暴露一个 `@Observable` 标志即可。Toast 用应用统一的轻提示组件（§16/§17）替代 `sonner`。

#### 20.6.3 SummaryUpdaterButtonGroup（保存 / 复制）

对应原同名组件。

```swift
struct SummaryUpdaterButtonGroup: View {
    @Bindable var model: MeetingDetailModel
    var hasSummary: Bool { model.summary.hasContent || model.summaryMarkdownFallback != nil }
    var body: some View {
        HStack {
            Button { Task { await model.saveAll() } } label: {
                Text(model.isSaving ? "Saving..." : "Save")
            }
            .disabled(model.isSaving)
            .tint(model.isSummaryDirty ? .green : nil)         // 脏时背景变绿提示有未保存改动
            Button { Task { await model.copySummary() } } label: { Label("Copy", systemImage: "doc.on.doc") }
                .disabled(!hasSummary)                          // 无摘要禁用
            // Find 按钮：原 UI 已整段注释（预留），Swift 版同样不渲染
        }
    }
}
```

行为照搬：Save 脏时变绿、`isSaving` 时显示「Saving...」并禁用、点击触发保存（标题+摘要，对应原 `onSaveAll`）；Copy 在无摘要时禁用，点击整篇 Markdown 写剪贴板（`NSPasteboard.general.setString(summary.exportMarkdown(...), forType: .string)`）。原 Find 按钮整段注释（预留）→ 不渲染。原 `onOpenFolder`（当前未在按钮中使用）、各点击前 `Analytics.trackButtonClick(...)`（§16）→ 保留埋点调用语义。

#### 20.6.4 TranscriptPanel（转录面板 + 自定义 prompt）

对应原同名组件。

```swift
struct TranscriptPanel: View {
    @Bindable var model: MeetingDetailModel
    @Environment(RecordingStateModel.self) private var recording   // isRecording（§17）
    var body: some View {
        VStack(spacing: 0) {
            TranscriptButtonGroup(model: model)
            VirtualizedTranscriptView(segments: convertedSegments)   // §18 虚拟化转录视图
            if !recording.isRecording && !model.transcripts.isEmpty {
                // 自定义 prompt 输入：占位提示填参会人/会议背景/目标，作为 AI 摘要上下文
                TextEditor(text: $model.customPrompt)
                    .frame(minHeight: 60)
                    .overlay(alignment: .topLeading) { /* 占位文案 */ }
            }
        }
        .frame(minWidth: 280, idealWidth: 360)   // 左栏宽（替代 md:w-1/4 lg:w-1/3）
    }
    private var convertedSegments: [TranscriptSegmentVM] {
        // 把 transcripts 映射为虚拟化视图段：{ id, timestamp: audioStartTime ?? 0, endTime: audioEndTime, text, confidence }
        model.transcripts.map { .init(id: $0.id, timestamp: $0.audioStartTime ?? 0,
                                      endTime: $0.audioEndTime, text: $0.transcript, confidence: nil) }
    }
}
```

行为照搬：左栏窄宽；顶部按钮组；中部 `VirtualizedTranscriptView`（§18）渲染段落，`convertedSegments` 由 `transcripts` 映射（`timestamp = audioStartTime ?? 0`、`endTime = audioEndTime`）；底部非录音中且有段落时显示自定义 prompt 输入（`value=customPrompt`，作 AI 摘要上下文）。原可选「分页/虚拟化」props（`usePagination`/`segments`/`hasMore`/`onLoadMore`）→ Swift 版转录段直接来自 GRDB `ValueObservation`（§3，自动刷新、天然「全量但虚拟化列表」），如需大会议懒加载用 `LazyVStack` + 分页查询（§18）。

#### 20.6.5 TranscriptButtonGroup（复制 / 打开文件夹 / 重转录 Enhance）

对应原同名组件。

```swift
struct TranscriptButtonGroup: View {
    @Bindable var model: MeetingDetailModel
    @Environment(ConfigModel.self) private var config       // betaFeatures.importAndRetranscribe（§17）
    @State private var showRetranscribe = false
    var body: some View {
        HStack {
            Button { model.copyTranscript() } label: { Label("Copy", systemImage: "doc.on.doc") }
                .disabled(model.transcripts.isEmpty)        // 0 段禁用
            Button { Task { await model.openMeetingFolder() } } label: { Label("Recording", systemImage: "folder") }
            if config.betaFeatures.importAndRetranscribe, model.meeting.folderPath != nil {
                Button { showRetranscribe = true } label: { Label("Enhance", systemImage: "wand.and.stars") }
            }
        }
        .sheet(isPresented: $showRetranscribe) {
            RetranscribeDialog(meetingID: model.meetingID,           // 实现见 §8
                               meetingFolderPath: model.meeting.folderPath,
                               onComplete: { Task { await model.load() } })   // 完成后刷新转录
        }
    }
}
```

行为照搬：Copy（0 段禁用）；「Recording」按钮（`NSWorkspace` 打开录音文件夹）；当 `betaFeatures.importAndRetranscribe`（§17 ConfigModel）且有 `folderPath` 时显示「Enhance」按钮 → 打开 `RetranscribeDialog`，完成后 `model.load()` 刷新转录。

#### 20.6.6 RetranscribeDialog（挂载点，实现归 §8）

`RetranscribeDialog` 的完整实现（语言/模型选择、进度/完成/错误、Parakeet 不选语言、closed→open 跃迁重置、取消保护、`AsyncStream` 进度）归 §8（音频导入·重转录·解码）。本章只给它在详情页的对外形态与挂载点。

```swift
struct RetranscribeDialog: View {
    let meetingID: String
    let meetingFolderPath: String?
    var onComplete: (() -> Void)? = nil
    // 内部状态/事件（详见 §8）：
    //   - 用 ConfigModel 取 selectedLanguage / transcriptModelConfig（§17）；用转录引擎注册表取 availableModels（§9-§12）
    //   - selectedModelKey 形如 "provider:name"，按首个 ':' 切分；isParakeet = (provider=="parakeet")，Parakeet 锁语言为 "auto"/null
    //   - 进度/完成/错误经 AsyncStream<RetranscriptionEvent> 推送（替代 Tauri 事件 retranscription-progress/complete/error）
    //   - 处理中禁止 Esc/点外部关闭（.interactiveDismissDisabled(isProcessing)）
    //   - 开始：await retranscriptionService.start(meetingID:folderPath:language:model:provider:)（替代 start_retranscription_command）
    //   - 取消：await retranscriptionService.cancel()（替代 cancel_retranscription_command）
}
```

> 重转录进度事件原是 Tauri `retranscription-progress`/`-complete`/`-error`（按 `meeting_id` 过滤）→ Swift 版 `AsyncStream<RetranscriptionEvent>`（§2.1），`RetranscriptionEvent` 含 `.progress(stage, percentage, message)`/`.complete(segmentsCount, durationSeconds, language)`/`.error(message)`。原「`cleanedUpRef` + `unlisteners[]` + ref 持稳避免重复注册」的 React 竞态处理 → Swift 版 `for await ... in stream` + `Task` 取消天然不需要。

### 20.7 SidebarView（全局会议列表 + 状态）

取代原 `Sidebar/index.tsx` + `SidebarProvider.tsx`。`NavigationSplitView` 左栏，绑定 `SidebarModel`（`@MainActor @Observable`，`AppModel` 子模型）。会议列表用 GRDB `ValueObservation` 自动刷新（**取代原 `invoke('api_get_meetings')` 拉取与重建**）。

#### 20.7.1 SidebarModel（取代 SidebarContext）

```swift
@MainActor @Observable
final class SidebarModel {
    var currentMeetingID: String? = nil           // nil ≈ 首页/「+ New Call」占位（原 intro-call）
    var columnVisibility: NavigationSplitViewVisibility = .detailOnly   // 默认折叠（原 isCollapsed=true）
    var meetings: [Meeting] = []                  // ValueObservation 驱动（§3），自动刷新
    var searchQuery: String = ""
    var searchResults: [TranscriptSearchResult] = []   // { id, title, matchContext, timestamp }
    var isSearching = false
    var expandedFolders: Set<String> = ["meetings"]    // 默认展开根文件夹

    private let recordingModel: RecordingStateModel    // 录音状态唯一真源（§17），不在此维护
    private let repo: MeetingRepository                 // §3

    func startObserving()                          // ValueObservation.tracking { Meeting.order(createdAt desc).fetchAll }
    func search(_ query: String) async             // 空查询清空；否则 FTS5 搜索（§3.5），落 searchResults
    func handleRecordingToggle()                   // 仅未录音时生效，跳转首页并自动开录（见下）
    func deleteMeeting(id: String) async           // MeetingRepository.delete（§3）；删当前会议则 currentMeetingID=nil
    func renameMeeting(id: String, title: String) async   // 禁空标题；MeetingRepository.updateTitle（§3）
    func select(_ id: String?)                     // 设 currentMeetingID（驱动 detail 切换）
}
```

魔法常量/初值对照（保留）：
- `currentMeetingID` 初值 `nil`（对应原 `{ id:'intro-call', title:'+ New Call' }` 占位）。
- `columnVisibility` 初值 `.detailOnly`（对应原 `isCollapsed=true` 默认折叠）。
- `expandedFolders` 默认含 `"meetings"`（对应原默认展开根文件夹，且原用 effect 保证始终展开）。
- **删除**：原 `serverAddress='http://localhost:5167'`、`transcriptServerAddress='http://127.0.0.1:8178/stream'` 硬编码 —— Swift 版无 HTTP 后端，**不存在这两个地址**（数据直接走 Repository/SummaryService）。

关键行为：

1. **会议列表（取代 `fetchMeetings`/`refetchMeetings`）**：`startObserving()` 用 `ValueObservation.tracking { db in try Meeting.order(Column("created_at").desc).fetchAll(db) }.start(in: dbPool, scheduling: .immediate, onChange: { self.meetings = $0 })`（§3.4/§4.7）。增删改会议后自动刷新，**无需手动重新拉取、无需 `Analytics.trackBackendConnection`**（无后端连接概念）。树形结构（原 `sidebarItems`：单根文件夹 `meetings` + 各会议子项）由视图直接从 `meetings` 渲染（§20.7.2），不维护独立树状态。

2. **录音切换 `handleRecordingToggle`**：仅未录音时生效。原逻辑（首页则派发 `start-recording-from-sidebar` window 事件；否则 `sessionStorage('autoStartRecording')` + `router.push('/')`）→ Swift 版：`select(nil)` 切到首页（detail 显示 `HomeRecordingView`），并通过 `recordingModel` 或一个 `@Observable` 标志触发首页自动开录（§18）。打点 `start_recording`/sidebar（§16）。实际录音启停由 `RecordingManager`（§7）。

3. **转录搜索 `search`**：空查询清空 `searchResults`；否则 `isSearching=true`，FTS5 查询（§3.5：`FTS5Pattern` + `MATCH` + `ORDER BY rank`）落 `searchResults`，复位 `isSearching`。取代原 `invoke('api_search_transcripts')`。

4. **摘要轮询 → 删除**：原 `SidebarProvider` 的 `activeSummaryPolls: Map`、`startSummaryPolling`（5000ms `invoke('api_get_summary')`、终态 completed/error/failed/cancelled 停止、`MAX_POLLS=200`≈16.5 分钟超时）、`stopSummaryPolling`、卸载清空 —— **整体删除**。Swift 版摘要是进程内 `async` 任务 + `@Observable` 状态（§15），UI 直接观察，无轮询、无超时 Map。

> 录音状态不在 `SidebarModel` 维护：从 `recordingModel`（`RecordingStateModel`，§17，唯一真源）读 `isRecording`。

#### 20.7.2 SidebarView（视图）

```swift
struct SidebarView: View {
    @Bindable var sidebar: SidebarModel            // @Environment 注入
    @Environment(RecordingStateModel.self) private var recording
    @Environment(ConfigModel.self) private var config
    @State private var deleteTarget: Meeting? = nil
    @State private var renameTarget: Meeting? = nil

    var body: some View {
        VStack {
            BrandLogoView(isCollapsed: false)                       // 品牌 Logo（§20.8）
            // 搜索框（输入触发 sidebar.search，带清除按钮）
            TextField("Search transcripts", text: $sidebar.searchQuery)
                .onChange(of: sidebar.searchQuery) { _, q in Task { await sidebar.search(q) } }
            List(selection: Binding(get: { sidebar.currentMeetingID }, set: { sidebar.select($0) })) {
                NavigationLink(value: Optional<String>.none) { Label("Home", systemImage: "house") }   // 首页项
                DisclosureGroup(isExpanded: folderBinding("meetings")) {     // Meeting Notes 文件夹
                    ForEach(displayedMeetings) { m in
                        meetingRow(m)                                        // 含 hover 编辑/删除、搜索高亮
                            .tag(Optional(m.id))
                    }
                } label: { Label("Meeting Notes", systemImage: "folder") }
            }
            Spacer()
            // 底部：录音大按钮、(beta) Import Audio、Settings、Info、版本号 v0.3.0
            recordButton()
            if config.betaFeatures.importAudio { importAudioButton() }       // §21
            SettingsLink { Label("Settings", systemImage: "gearshape") }     // 打开 Settings 场景（§19）
            AppInfoButton(isCollapsed: false)                                // About（§20.8）
            Text("v0.3.0").font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog("Delete meeting?", isPresented: .constant(deleteTarget != nil)) { ... }  // 二次确认
        .sheet(item: $renameTarget) { m in renameSheet(m) }                  // 改标题
    }
}
```

UI 与导航（照搬原 Sidebar）：
- **折叠/展开**：原折叠态窄竖条图标（Logo/Home/录音/Import/Notes/Settings/Info，带 Tooltip）+ 展开态完整列表 —— Swift 版由 `NavigationSplitView` 原生侧栏折叠承担（`columnVisibility`）。折叠态的紧凑图标可由 `BrandLogoView(isCollapsed: true)` 等用 `isCollapsed` 切换（保留原 `renderCollapsedIcons` 的图标集合语义），但布局壳交给系统。
- **录音按钮**：录音中显 Square 且禁用（`recording.isRecording`），否则 Mic / Start Recording 大按钮，点击 `sidebar.handleRecordingToggle()`。
- **会议项渲染**（取代原递归 `renderItem`）：区分「真实会议」与「占位」——原 `isMeetingItem = item.id.includes('-') && !item.id.startsWith('intro-call')`（UUID 含 `-`），Swift 版会议 id 是 `UUID().uuidString`（恒含 `-`），首页占位用 `currentMeetingID == nil` 表示，无需字符串判断。hover 显示编辑/删除按钮（`.onHover`）；搜索命中时高亮（黄底）并显示 `matchContext` 片段。点击会议项 `sidebar.select(m.id)`（驱动 `MeetingDetailView`）。
- **路由规则**（原：`intro-call`→`/`、含 `-` 的会议→`/meeting-details?id=<id>`、否则→`/notes/<id>`）→ Swift 版统一为 `NavigationSplitView` 的 `currentMeetingID`：`nil`→首页、有 id→`MeetingDetailView`（含转录/摘要/笔记 tab，笔记即原 `/notes/<id>`）。

会议增删改（照搬）：
- **删除** `handleDelete`：`MeetingRepository.delete(id:)`（§3，`ON DELETE CASCADE` 自动清 transcripts/summary 等）；走 `confirmationDialog` 二次确认；删当前会议则 `select(nil)`。`ValueObservation` 自动从列表移除（无需手动 filter），toast 成功/失败（§16）。取代原 `invoke('api_delete_meeting')` + 本地 filter。
- **改标题** `handleEditConfirm`：禁空标题；`MeetingRepository.updateTitle(id:title:)`（§3）；受控 sheet 编辑，回车保存 / Esc 取消。取代原 `invoke('api_save_meeting_title')`。
- **搜索过滤** `displayedMeetings`：有搜索结果时按「会议命中转录 或 标题匹配」过滤；无转录结果退化为纯标题过滤；文件夹始终保留。

> **删除原「死代码」陷阱**：原 Sidebar 含一批「声明但从未渲染/接线」的死代码（未用 import `SettingTabs`/`MessageToast`/`ComplianceNotification`、未消费 state `showModelSettings`/`settingsSaveSuccess`、未接线 handler `handleSaveModelConfig`/`handleSaveTranscriptConfig`、`window.openSettings` 全局回调无可见效果）。这些是 React 1:1 复刻的历史陷阱，**Swift 版全新实现，不复刻任何死代码**。模型设置入口走 `SettingsLink`/Settings 场景（§19），不在侧栏内塞隐藏弹窗。

### 20.8 应用框架与品牌组件

原 `MainContent`（折叠左边距壳）、`MainNav`（极简标题条）由 `NavigationSplitView` 与窗口标题栏取代（§20.1），不单独实现。保留品牌组件。

#### 20.8.1 BrandLogoView（品牌 Logo）

对应原 `Logo.tsx`。点击弹出含 `AboutView` 的对话框。

```swift
struct BrandLogoView: View {
    let isCollapsed: Bool
    @State private var showAbout = false
    var body: some View {
        Button { showAbout = true } label: {
            if isCollapsed { Image("logo-collapsed").resizable().frame(width: 40, height: 32) }  // 折叠态图标
            else { /* 药丸状「Meetily」文字徽标 */ Text("Meetily").padding(...).background(Capsule()) }
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showAbout) { AboutView() }   // DialogTitle 用 VisuallyHidden → SwiftUI 无障碍标签
    }
}
```

#### 20.8.2 AppInfoButton（About 入口）

对应原 `Info.tsx`（`displayName = "About"`）。始终是一个「About」入口按钮（折叠态只图标 `Image(systemName: "info.circle")`、展开态图标+文字），点击弹 `AboutView`。

```swift
struct AppInfoButton: View {
    let isCollapsed: Bool
    @State private var showAbout = false
    var body: some View {
        Button { showAbout = true } label: {
            isCollapsed ? Image(systemName: "info.circle") : Label("About", systemImage: "info.circle")
        }
        .sheet(isPresented: $showAbout) { AboutView() }
    }
}
```

#### 20.8.3 EmptyStateSummaryView（无摘要空状态卡片）

对应原 `EmptyStateSummary.tsx`。

```swift
struct EmptyStateSummaryView: View {
    let hasModel: Bool
    var isGenerating: Bool = false
    let onGenerate: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.questionmark")                  // FileQuestion 等价
            Text("No summary yet")
            Button("Generate Summary", action: onGenerate)
                .disabled(!hasModel || isGenerating)               // 无模型或生成中禁用
                .help(hasModel ? "" : "Please select a model in Settings first")   // Tooltip
            if !hasModel { Text("Please select a model in Settings first").foregroundStyle(.yellow) }  // 黄色提示
        }
        // 入场动画可选 .transition(.opacity)（替代 framer-motion）
    }
}
```

行为照搬：FileQuestion 图标 + 文案 + 「Generate Summary」按钮（`!hasModel || isGenerating` 禁用；无模型时按钮带 Tooltip 与黄色提示「Please select a model in Settings first」）。

#### 20.8.4 AboutView

About 对话框内容（版本 `v0.3.0`、MIT 许可、项目链接）。原 `About` 组件归共用组件（§21 基础组件），本章只在 Logo/Info 处挂载。

### 20.9 与其他章节的交互点（复刻校验清单）

- **数据契约**：摘要类型 `SummaryResponse`/`Section`/`Block`/`BlockType`/`MeetingNotes`/`People` 全部来自 §3.3（不要新建）；会议/转录 Record（`Meeting`/`Transcript`）来自 §3.2。
- **§3（数据层）**：`MeetingRepository`（查会议、删会议 `ON DELETE CASCADE`、改标题）、FTS5 转录搜索（§3.5）、`ValueObservation` 会议列表自动刷新（§3.4/§4.7）、`summary_processes` 表（`result`/`result_backup` 落摘要）、`meeting_notes` 表（笔记双存）。
- **§13（摘要引擎/模板/built-in AI）**：`SummaryTemplate`（id/name/description）、`BuiltInAIService.isModelReady/modelInfo`、`ModelConfig`、`BuiltInModelInfo.status`。
- **§14（云端 LLM/Keychain）**：`OllamaProvider.listModels(endpoint:)`、`OllamaError.isNotInstalled`、各 provider；API key 走 Keychain。
- **§15（摘要处理服务）**：`SummaryService.process(...)`/取消/重生成、`SummaryStatus` 枚举、`getSummaryStatusMessage`、聚合规则与 `_section_order`、状态来源（进程内 @Observable，取代 5 秒轮询）。
- **§16（通知/分析）**：`Analytics.trackButtonClick`/`trackBackendConnection`(改为本地)等埋点、toast 轻提示组件。
- **§17（应用框架/全局状态）**：`RootView` 的 `NavigationSplitView`、`AppModel` 子模型装配、`RecordingStateModel`（录音唯一真源、`isRecording`）、`ConfigModel`（`betaFeatures.importAndRetranscribe`/`importAudio`、`selectedLanguage`、`transcriptModelConfig`）、`MenuBarExtra`、toast。
- **§18（录音/转录展示）**：`VirtualizedTranscriptView`、`TranscriptSegmentVM`、首页 `HomeRecordingView` 自动开录、录音相对时间戳 `audioStartTime`/`audioEndTime`。
- **§19（模型管理/设置）**：`ModelSettingsView`（取代 ModelSettingsModal）、`ModelConfig` 读写、Settings 场景入口（`SettingsLink`）。
- **§8（音频导入·重转录）**：`RetranscribeDialog` 实现、`RetranscriptionEvent` AsyncStream、`retranscriptionService.start/cancel`、转录引擎注册表（§9-§12）取 `availableModels`/`selectedModelKey`「provider:name」。
- **§21（基础组件）**：`AboutView`/`About`、可选 swift-markdown-ui（只读 Markdown 富排版）。
- **保存链路**：结构化编辑 → `AggregatedSummary`（@Observable，single source of truth）→ `MeetingDetailModel.saveSummary()` → `summary.toResultJSON()` → `summary_processes.result`（§3/§15）。无中间 BlockNote 文档、无 `{markdown, summary_json}` 双形态。
