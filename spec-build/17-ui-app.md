## 17. SwiftUI：应用框架·导航·全局状态模型

本章覆盖 Swift 原生版的「应用外壳」与「全局状态层」两大部分：`MyMeeting/App/`（`@main App` 入口、Scene 组合、根 `AppModel` 装配、窗口/菜单栏/拖拽导入）与各 `@Observable @MainActor` 状态模型（对应原项目七个 React Context）。它说明应用整体视图骨架如何搭起来、状态模型以什么顺序注入、每个模型管理什么 state、暴露什么属性/方法、绑定哪些服务（actor）调用与事件流。

这是原 Next.js App Router 外壳的 Swift 原生重写：原「Provider 树嵌套」→ `@main App` 的 `.environment(_:)` 注入根 `AppModel`（聚合各 `@Observable`）；原「路由页面」→ SwiftUI 视图层级 + `NavigationSplitView`（侧边栏 + 详情）导航；原 `invoke('command')` → `await someService.method(...)`；原 `listen('event')` → `AsyncStream` / `@Observable` 属性 + GRDB `ValueObservation`（并发与映射规则见 §0/§2）。本章引用但不在范围内的视图（`SidebarView`、`RecordingControlsView`、`VirtualizedTranscriptView`、`MeetingDetailView` 私有子组件、`OnboardingView` 各步、各设置面板）由其它章节负责（详见 §18-§21），这里只描述它们在装配/数据流中的角色。

阅读前的背景约定：

- 所有状态模型是 `@MainActor @Observable final class XxxModel`，状态变更自动在主线程驱动 SwiftUI 刷新（对应原 Client Component + React Context，奠基 §2.2）。
- 与服务层的两种通信：`await service.method(args)`（调 actor/服务的 `async` 方法，对应原 `invoke`）与 `for await event in service.stream`（订阅 `AsyncStream`，对应原 `listen`）。具体服务实现见对应章节（录音 §7、转录 §9-§12、摘要 §13-§15、通知/分析 §16、引导/导入 §21）。
- 原项目「浏览器 localStorage / IndexedDB / sessionStorage」三类存储在 Swift 版的映射：localStorage 轻量偏好 → `@AppStorage`/`UserDefaults`；IndexedDB 崩溃恢复缓冲 → GRDB（转录段实时写 `transcripts` 表 + checkpoint，见 §7 增量恢复，原 IndexedDB 的「未保存到 SQLite」语义由录音中落盘 + `IncrementalSaver` 承担）；sessionStorage 会话标记 → 进程内 `@Observable` 属性（进程生命周期即会话）。

### 17.1 目录结构

```
MyMeeting/
├── App/
│   ├── MyMeetingApp.swift              # @main App：Scene 组合（WindowGroup/Settings/MenuBarExtra）+ 根 AppModel 注入
│   ├── AppDelegate.swift               # @NSApplicationDelegateAdaptor：生命周期、托盘深控、右键菜单策略
│   ├── AppModel.swift                  # 根聚合模型：持有全部 @Observable 子模型 + 全局服务句柄
│   ├── RootView.swift                  # 根视图：onboarding 切换 + NavigationSplitView(Sidebar + Detail) + 拖拽导入叠层
│   └── AppRoute.swift                  # 导航路由枚举（替代 URL 路由）：home / meetingDetail(id) / settings / note(id)
├── Models/                             # State 模型（@Observable @MainActor），对应原 contexts/
│   ├── ConfigModel.swift               # 17.3 全部配置：模型/设备/语言/Beta/偏好/各 provider key
│   ├── TranscriptModel.swift           # 17.4 实时转写缓冲、排序、去重、持久化
│   ├── RecordingStateModel.swift       # 17.5 录音生命周期状态机（与服务层同步）
│   ├── OllamaDownloadModel.swift       # 17.6 Ollama 模型下载进度（全局持久）
│   ├── OnboardingModel.swift           # 17.7 首启引导步骤、模型下载、权限
│   ├── ImportDialogModel.swift         # 17.8 打开「导入音频」弹窗的全局入口
│   └── PostProcessingModel.swift       # 17.9 监听「录音停止完成」并触发统一收尾
└── Views/
    ├── RecordingHomeView.swift         # 17.10 路由 home：主录音页（薄视图 + 厚模型/服务）
    ├── MeetingDetail/
    │   ├── MeetingDetailView.swift     # 17.11 会议详情外壳（数据加载）
    │   └── MeetingDetailContentView.swift  # 17.11 会议详情双栏（转写 + 摘要）
    ├── Home/                           # 主录音页私有子视图（17.12）
    │   ├── SettingsSheets.swift        # SettingsSheets：所有设置/告警 sheet 集合
    │   ├── StatusOverlaysView.swift    # StatusOverlaysView：底部「处理中/保存中」状态浮层
    │   └── HomeTranscriptPanel.swift   # HomeTranscriptPanel：实时转写面板（录音页用）
    ├── SettingsView.swift              # 17.13 设置 Scene（标签页式）
    ├── NoteView.swift                  # 17.14 静态示例笔记视图（演示/占位）
    └── Theme/
        └── Theme.swift                 # 17.15 颜色/字体/主题 + Liquid Glass 封装（替代 globals.css）
```

> 说明：原项目 `metadata.ts`/`metadata.tsx`（App Router 静态 metadata，因根布局是 client component 而未生效的废弃文件）在 Swift 版**不存在**——窗口标题/应用名由 `Info.plist`（`CFBundleDisplayName`）与 `WindowGroup` 标题决定，无需占位文件。

### 17.2 应用入口 `App/MyMeetingApp.swift`（@main App + Scene 组合）

这是整个应用的入口外壳，对应原 `app/layout.tsx`（RootLayout）。它做四件事：（1）创建并持有根 `AppModel`，向整棵视图树注入；（2）组合 Scene（主窗口 + 设置窗口 + 菜单栏）；（3）根据 onboarding（首次启动引导）是否完成，在「引导流程」与「主应用」之间由 `RootView` 二选一渲染；（4）通过 `AppDelegate` 处理托盘录音切换、右键菜单策略等 AppKit 集成。

#### 17.2.1 字体与全局样式

原项目用 `next/font/google` 的 `Source_Sans_3`（400/500/600/700 字重）。Swift 版：

- 字体在 `Theme`（§17.15）集中定义，默认用系统字体（macOS 26 SF Pro），若坚持 Source Sans 3 则把 TTF 加入 `Resources/Fonts/` 并在 `Info.plist` 的 `ATSApplicationFontsPath` 声明，由 `Font.custom("Source Sans 3", size:)` 引用。基线**用系统字体即可**（macOS 原生观感优先），不强制引第三方字体。
- 全局样式（`globals.css`）整体由 §17.15 的 `Theme` + SwiftUI 修饰符替代，无单独 CSS 文件。

#### 17.2.2 根模型注入（替代 Provider 树）

原项目用约十层 Provider 自外向内嵌套，且嵌套顺序有硬约束（因为内层 `useXxx()` 读取外层 Context）。Swift 版**没有嵌套层级问题**：所有状态模型聚合进一个根 `AppModel`，用一次 `.environment(appModel)` 注入，子视图各取所需。原 Provider 之间的依赖关系改为「`AppModel` 初始化时按依赖序构造各子模型并互相传引用」。

`@main App` 签名形态：

```swift
@main
struct MyMeetingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appModel = AppModel()        // 进程级单例，App 持有
    private let updaterController = SPUStandardUpdaterController(   // Sparkle，见 §2
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appModel)                  // 注入根模型；子视图 @Environment(AppModel.self)
                .environment(\.appModel, appModel)      // 也可挂自定义 EnvironmentKey 便于细粒度子模型读取
                .frame(minWidth: 900, minHeight: 600)
                .task { await appModel.bootstrap() }    // 启动检查（onboarding 状态 + 后端绑定）
        }
        .windowStyle(.hiddenTitleBar)                   // 无边框/自定义标题栏（对应 .titlebar 拖拽区）
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { updaterController.updater.checkForUpdates(nil) }
            }
        }

        Settings { SettingsView() }                     // ⌘, 打开；对应原 /settings 路由（§17.13）
            .environment(appModel)

        MenuBarExtra("MyMeeting", systemImage: "waveform") {
            MenuBarContentView()                        // 录音切换/打开窗口/退出（深控用 NSStatusItem）
                .environment(appModel)
        }
        .menuBarExtraStyle(.window)
    }
}
```

复刻要点（替代原 Provider 嵌套顺序约束的来由）：

- 原约束「`RecordingStateProvider` 必须在 `TranscriptProvider` 之外」（因 `TranscriptProvider` 内 `useRecordingState()`）→ Swift 版改为：`AppModel` 先构造 `recordingState`，再把它作为构造参数传给 `transcript`（`TranscriptModel(recordingState: recordingState)`），见 §17.4 依赖。
- 原约束「`ConfigProvider` 必须在 `ImportDialogProvider` 之外」（后者读 `betaFeatures`）→ Swift 版：`ImportDialogModel(config: config)` 持引用，见 §17.8。
- 原 `Toaster`（sonner，`position="bottom-center" richColors closeButton`）→ Swift 版用全局 toast 服务：根视图叠一层 `ToastHostView`（自实现的底部居中临时提示），或直接用 `.alert`/简短浮层。本章用 `ToastCenter`（`@Observable`，`func success(_:)` / `func error(_:description:)`）表示，由 `RootView` 顶层渲染队列。

#### 17.2.3 根聚合模型 `AppModel`

`AppModel` 聚合全部子状态模型与全局服务句柄，是 `.environment` 注入的唯一对象（子视图可 `@Environment(AppModel.self) var app` 后访问 `app.config` 等，或为高频子模型挂独立 `EnvironmentKey` 直读）。签名形态：

```swift
@MainActor @Observable final class AppModel {
    // —— 子状态模型（对应原各 Context，构造顺序即依赖序）——
    let recordingState: RecordingStateModel
    let transcript: TranscriptModel          // 依赖 recordingState
    let config: ConfigModel
    let ollamaDownload: OllamaDownloadModel
    let onboarding: OnboardingModel
    let importDialog: ImportDialogModel       // 依赖 config（Beta 守卫）
    let postProcessing: PostProcessingModel   // 仅副作用（监听录音停止完成）
    let toast: ToastCenter

    // —— 全局导航与外壳状态 ——
    var route: AppRoute = .home               // 当前选中路由（替代 URL，§17.2.4）
    var showOnboarding = false                // onboarding 切换（§17.2.5）
    var sidebarCollapsed = false              // 侧边栏折叠（NavigationSplitView columnVisibility）

    // —— 拖拽导入外壳状态（§17.2.7）——
    var showDropOverlay = false
    var showImportDialog = false
    var importFilePath: URL? = nil

    // —— 全局服务句柄（actor/Sendable 服务，业务在对应章节）——
    let recordingManager: RecordingManager    // §7
    let importService: AudioImportService     // §8
    let onboardingService: OnboardingService  // §21
    let analytics: AnalyticsService           // §16

    init() {
        // 按依赖序构造：recordingState → transcript(依赖 recordingState) → config → …
        recordingState = RecordingStateModel(recordingManager: …)
        transcript     = TranscriptModel(recordingState: recordingState, …)
        config         = ConfigModel(…)
        ollamaDownload = OllamaDownloadModel(…)
        onboarding     = OnboardingModel(onboardingService: …)
        importDialog   = ImportDialogModel(config: config, onOpen: { … })  // onOpen 回调见 §17.8
        postProcessing = PostProcessingModel(recordingManager: …)
        toast          = ToastCenter()
        // recordingManager / importService / … 注入到需要它们的子模型
    }

    func bootstrap() async { … }   // §17.2.5：查 onboarding 状态 + 各子模型挂载副作用
}
```

> 并发说明：`AppModel` 与全部子模型都 `@MainActor`；后台工作（录音/转录/摘要/数据库）在各自 `actor`/服务里跑，子模型通过 `await` 调用、用 `Task { for await … }` 消费事件流回写 `@MainActor` 属性（奠基 §2.1）。

#### 17.2.4 导航路由 `AppRoute`（替代 URL 路由）

原项目用 Next.js URL 路由（`/`、`/settings`、`/meeting-details?id=...&source=...`、`/notes/[id]`）。Swift 版用 `NavigationSplitView` + 一个路由枚举驱动详情列：

```swift
enum AppRoute: Hashable {
    case home                                          // 原 "/"，主录音页
    case meetingDetail(id: String, source: DetailSource = .normal)  // 原 "/meeting-details?id=&source="
    case note(id: String)                              // 原 "/notes/[id]"，静态示例页
    // settings 不进 route：它是独立 Settings Scene（⌘,），见 §17.13
}
enum DetailSource: Hashable { case normal, recording } // source=recording → 触发自动摘要（§17.11）
```

- 侧边栏选中会议 → `app.route = .meetingDetail(id:)`；录音停止收尾导航 → `app.route = .meetingDetail(id:, source: .recording)`（对应原 `router.push('/meeting-details?id=...&source=recording')`）。
- `NavigationSplitView { SidebarView() } detail: { detailView(for: app.route) }`，`detailView` 按 `route` switch 渲染 `RecordingHomeView` / `MeetingDetailView` / `NoteView`。

#### 17.2.5 onboarding 切换逻辑

- 状态：`AppModel.showOnboarding`（初值 `false`）。原项目另有 `onboardingCompleted`，Swift 版无需单独保存（完成后直接置 `showOnboarding=false` 并刷新模型）。
- `bootstrap()`（对应原挂载 `useEffect`）：`await onboardingService.status()` 取 `OnboardingStatus?`；若 `status?.completed == true` 进入主应用，否则置 `showOnboarding = true`；`catch`（无法查询）默认显示引导（`showOnboarding = true`）。
- `onOnboardingComplete()`（无参）：置 `showOnboarding = false`。原项目用 `window.location.reload()` 强制整页刷新以重建全部状态——Swift 版**无整页刷新概念**，改为：清理并重建受 onboarding 影响的子模型状态（重新拉一次 config/偏好/模型列表），即 `await config.reloadAll()`。`OnboardingView` 的完成回调绑定到它。

#### 17.2.6 托盘录音切换

原项目：Rust 发 `request-recording-toggle` 事件 → layout 转 `window` 自定义事件 `start-recording-from-sidebar` → `useRecordingStart` 消费。Swift 版无需「事件转事件」桥接，菜单栏直接调模型方法：

- `MenuBarContentView` 的「开始/停止录音」按钮：若 `app.showOnboarding`（仍在引导）则 `app.toast.error("Please complete setup first")`；否则 `await app.recordingState.toggleRecordingFromMenuBar()`（内部走与主界面相同的录音启动/停止编排，见 §17.5 / §18）。
- 这是「菜单栏点击录音」→「启动/停止录音」的直接桥接，无 `CustomEvent` 中转。

#### 17.2.7 生产环境右键禁用

原项目在 `NODE_ENV === 'production'` 时给 `document` 加 `contextmenu` 监听并 `preventDefault()`（禁用右键菜单），开发环境保留。Swift 版：

- macOS 原生无「整页右键菜单」概念；默认 SwiftUI 视图无右键菜单。**此逻辑基本无需复刻**——不主动加 `.contextMenu` 即等价于「禁用右键」。若需对特定文本视图禁用复制菜单可逐处控制。Release/Debug 区分用 `#if DEBUG`（仅在开发期挂调试用 `.contextMenu`）。

#### 17.2.8 拖拽音频文件导入

围绕 Beta 功能 `importAndRetranscribe`（导入音频并重新转写，§8）实现拖放。原项目用 Tauri 三个拖放事件（`tauri://drag-enter/leave/drop`）；Swift 版用 SwiftUI 原生 `.onDrop` / `.dropDestination`：

- 外壳状态在 `AppModel`：`showDropOverlay`、`showImportDialog`、`importFilePath: URL?`。
- 根视图（`RootView`）加拖放接收：

```swift
RootView()
  .dropDestination(for: URL.self) { urls, _ in
      guard !app.showOnboarding else { return false }      // 引导阶段不处理拖放
      return app.handleFileDrop(urls)                       // 见下
  } isTargeted: { hovering in
      app.showDropOverlay = hovering && app.config.betaFeatures.importAndRetranscribe
  }
```

- `AppModel.handleFileDrop(_ urls: [URL]) -> Bool`（对应原 `handleFileDrop`）：直接读 `config.betaFeatures.importAndRetranscribe`（Swift 版 `config` 已注入，无原项目「在 ConfigProvider 之外只能读 localStorage」的限制）；未启用则 `toast.error(...)` 提示去 Settings > Beta 开启，返回 `false`。随后用 `AudioFormats.isAudioExtension(url.pathExtension)`（来自 §8/§22 的音频格式常量）找出第一个音频文件：找到则设 `importFilePath` 并 `showImportDialog = true`，返回 `true`；若有文件但无音频则 toast 提示支持格式（`AudioFormats.displayList()`）。
- `onImportDialogClose()`：关闭时清空 `importFilePath`。
- `openImportDialog(filePath: URL?)`：供 `ImportDialogModel` 的 `onOpen` 回调使用（设文件路径并打开弹窗，让任意子视图能触发导入，见 §17.8）。

> 原项目 18.2.7 的「`ConditionalImportDialog` 定义在模块顶层以保证组件类型引用稳定」是 React 重渲染陷阱，**Swift 无此问题**——SwiftUI 视图是值类型、无「函数类型每次重建导致卸载/重挂」问题。Swift 版直接：`if app.config.betaFeatures.importAndRetranscribe { ImportAudioSheet(...) }`（未启用则整个 sheet 及其内部 `.task`/事件监听都不会挂载，与原 `return null` 行为等价）。

### 17.3 `Models/ConfigModel.swift`（ConfigModel，对应 ConfigContext）

应用最大的配置中枢，集中管理「摘要模型配置、转写模型配置、音频设备、语言、UI 偏好、Beta 开关、各 Provider API Key、通知设置、存储路径」。原 `ConfigContext`（最大的 Provider）→ `@MainActor @Observable final class ConfigModel`。

#### 17.3.1 对外类型（模型形态）

原项目对外接口 `ConfigContextType` 的 setter/getter 在 Swift 版统一为「`var` 属性（直接读写，`@Bindable` 双向绑定）+ 必要的 `func`（带副作用的写）」。相关嵌套类型（`Codable, Sendable`）：

```swift
struct OllamaModel: Codable, Sendable, Identifiable {
    var name: String; var id: String; var size: String; var modified: String
}
struct StorageLocations: Codable, Sendable {
    var database: String; var models: String; var recordings: String
}
struct NotificationSettings: Codable, Sendable {           // 键名照搬原 snake_case（与 §16 通知服务契约一致）
    var recordingNotifications: Bool       // recording_notifications
    var timeBasedReminders: Bool           // time_based_reminders
    var meetingReminders: Bool             // meeting_reminders
    var respectDoNotDisturb: Bool          // respect_do_not_disturb
    var notificationSound: Bool            // notification_sound
    var systemPermissionGranted: Bool      // system_permission_granted
    var consentGiven: Bool                 // consent_given
    var manualDndMode: Bool                // manual_dnd_mode
    var notificationPreferences: NotificationPreferences   // notification_preferences
}
struct NotificationPreferences: Codable, Sendable {
    var showRecordingStarted: Bool
    var showRecordingStopped: Bool
    var showRecordingPaused: Bool
    var showRecordingResumed: Bool
    var showTranscriptionComplete: Bool
    var showMeetingReminders: Bool
    var showSystemErrors: Bool
    var meetingReminderMinutes: [Int]      // meeting_reminder_minutes
}
```

`ModelConfig`（摘要 provider/模型，对应 settings 表 + custom-openai）、`TranscriptModelConfig`（转写 provider/模型，对应 transcript_settings 表）、`SelectedDevices`、`BetaFeatures` 等类型定义见 §22（类型契约）与各对应章节，本章按引用处理。

`ConfigModel` 暴露的状态属性（对应原 context 字段）：

```swift
@MainActor @Observable final class ConfigModel {
    var modelConfig: ModelConfig                 // 摘要模型配置（§13）
    var transcriptModelConfig: TranscriptModelConfig  // 转写模型配置（§9-§12）
    var selectedDevices: SelectedDevices         // 麦克风/系统音频设备
    var selectedLanguage: String                 // 语言偏好
    var showConfidenceIndicator: Bool            // 显示置信度指示
    var betaFeatures: BetaFeatures               // Beta 开关
    var models: [OllamaModel] = []               // 当前 Ollama 模型列表（动态）
    var error: String = ""                       // Ollama 加载错误
    var isAutoSummary: Bool                       // 自动摘要开关
    var providerApiKeys: [String: String?]       // claude/groq/openai/openrouter -> key（运行时只读 Keychain）
    var notificationSettings: NotificationSettings?  // 懒加载
    var storageLocations: StorageLocations?          // 懒加载
    var isLoadingPreferences: Bool = false

    // 计算属性 modelOptions（§17.3.4）
    // 方法（§17.3.5）
}
```

#### 17.3.2 初始 state 与默认值（魔法常量，照搬）

- `modelConfig` 初值：`ModelConfig(provider: "ollama", model: "llama3.2:latest", whisperModel: "large-v3", ollamaEndpoint: nil)`。
- `transcriptModelConfig` 初值：`TranscriptModelConfig(provider: "parakeet", model: "parakeet-tdt-0.6b-v3-int8", apiKey: nil)`。
- `providerApiKeys` 初值：四个 key（`claude`/`groq`/`openai`/`openrouter`）全为 `nil`（Gemini 暂未纳入 UI）。
- `models = []`、`error = ""`。
- `selectedDevices` 初值 `SelectedDevices(micDevice: nil, systemDevice: nil)`。
- `selectedLanguage`：从 `@AppStorage("primaryLanguage")` 读，缺省 `"auto"`（替代原 `localStorage.getItem('primaryLanguage')`）。
- `showConfidenceIndicator`：`@AppStorage("showConfidenceIndicator")`，缺省 `true`。
- `isAutoSummary`：`@AppStorage("isAutoSummary")`，缺省 `false`。
- `betaFeatures`：`BetaFeatures.load()`（§17.3.6，从 `UserDefaults` 读，缺省合并 `DEFAULT_BETA_FEATURES`）。
- 懒加载相关：`notificationSettings = nil`、`storageLocations = nil`、`isLoadingPreferences = false`；外加两个内部标志 `preferencesLoaded`（是否已加载过）、`isLoadingPreferencesInFlight`（是否正在加载，防并发）。

> `@AppStorage` 属性写在 `ConfigModel` 上需注意：`@Observable` 类不直接支持 `@AppStorage` 属性包装器，改为「普通 `var` + 在 `didSet`/方法里手动 `UserDefaults.standard.set(...)`」，或初始化时从 `UserDefaults` 读入。本章用「读 `UserDefaults` 初始化 + 写时同步 `UserDefaults`」表示。

#### 17.3.3 挂载时的副作用（与服务层绑定）

`ConfigModel` 提供 `func attach() async`（由 `AppModel.bootstrap()` 调，对应原 `ConfigProvider` 的多个挂载 `useEffect`），并发执行：

1. **加载 Ollama 模型**（依赖 `modelConfig.ollamaEndpoint`，endpoint 变化后重跑——用 `Task { for await _ in observe(\.modelConfig.ollamaEndpoint) }` 或在 `setOllamaEndpoint` 后主动重拉）：`models = try await ollamaProvider.listModels(endpoint:)`（对应原 `invoke('get_ollama_models')`，§14），失败写 `error`。
2. **加载转写配置**（一次）：`if let cfg = try? await settingsRepository.transcriptConfig() { transcriptModelConfig = cfg }`（缺省回落 `parakeet` / `parakeet-tdt-0.6b-v3-int8`）。
3. **同步语言到转录服务**（一次）：若 `selectedLanguage` 非空，`await transcriptionService.setLanguagePreference(selectedLanguage)`（对应原 `invoke('set_language_preference')`），修复启动时偏好与服务内存态不一致。
4. **加载摘要模型配置**（一次）：`if let cfg = try? await settingsRepository.modelConfig() { … }`。若 `provider == "custom-openai"`，额外 `await settingsRepository.customOpenAIConfig()` 合并 `customOpenAIEndpoint/customOpenAIModel/customOpenAIApiKey/maxTokens/temperature/topP`；否则只设基础字段。两条路径都把当前 `provider→model` 写入 `UserDefaults["providerModelMap"]`（按 provider 缓存上次选过的模型）。
5. **加载所有 Provider API Key**（一次）：对 `["claude","groq","openai","openrouter"]` 并发 `await settingsRepository.apiKey(for:)`（实际从 Keychain，§12/§14），每个失败容错为 `nil`，结果写入 `providerApiKeys`。

   ```swift
   await withTaskGroup(of: (String, String?).self) { group in
       for p in ["claude","groq","openai","openrouter"] {
           group.addTask { (p, try? await settingsRepository.apiKey(for: p)) }
       }
       for await (p, key) in group { providerApiKeys[p] = key }
   }
   ```
6. **监听模型配置更新事件**（一次）：原项目用 `listen('model-config-updated')` 接收别处（如会议详情页保存模型设置）发出的配置变更。Swift 版**无独立事件总线**——会议详情页保存配置后直接 `appModel.config.applyModelConfig(_:)`（同一进程内方法调用即闭环，见 §17.11.2）。若需解耦可用 `ConfigModel` 内置 `AsyncStream<ModelConfig>` 通道，但基线用直接方法调用。同步逻辑保留：写入 `modelConfig`，若新配置含 `apiKey` 且 provider 非 `custom-openai`，调 `updateProviderApiKey(provider:apiKey:)` 同步该 provider 的 key。
7. **加载设备偏好**（一次）：`if let prefs = try? await recordingPreferences.get() { selectedDevices = SelectedDevices(mic: prefs.preferredMicDevice, system: prefs.preferredSystemDevice) }`。

#### 17.3.4 计算值 `modelOptions`

每次访问根据 `models` 计算各 provider 的可选模型列表（`ollama` 动态，其余照搬硬编码常量）：

```swift
var modelOptions: [String: [String]] {
    [
        "ollama": models.map(\.name),
        "claude": ["claude-3-5-sonnet-latest"],
        "groq": ["llama-3.3-70b-versatile"],
        "openrouter": [],
        "openai": ["gpt-4", "gpt-4-turbo", "gpt-3.5-turbo"],
        "builtin-ai": [],
        "custom-openai": [],
    ]
}
```

> 这些是 UI 下拉默认候选；实际最新模型由各 provider `listModels()` 拉取（§14），此表为静态回退。

#### 17.3.5 暴露的方法（签名形态 + 行为）

- `func toggleConfidenceIndicator(_ checked: Bool)`：设 `showConfidenceIndicator` + 写 `UserDefaults["showConfidenceIndicator"]`。原项目还 `window.dispatchEvent(CustomEvent('confidenceIndicatorChanged'))` 通知其它组件——Swift 版无需：`@Observable` 属性变更自动驱动所有读它的视图刷新（这正是 `@Observable` 替代「手动事件广播」的价值）。
- `func toggleIsAutoSummary(_ checked: Bool)`：设 `isAutoSummary` + 写 `UserDefaults["isAutoSummary"]`。
- `func toggleBetaFeature(_ key: BetaFeatureKey, enabled: Bool)`：更新 `betaFeatures`、`betaFeatures.save()` 持久化、`analytics.track("beta_feature_toggled", ["feature": key.rawValue, "enabled": enabled])`（§16）。
- `func updateProviderApiKey(provider: String, apiKey: String?)`：仅更新内存 `providerApiKeys[provider]`（真实 key 的持久化在 Keychain，由设置面板保存时写，§12）。
- `func loadPreferences() async`：懒加载偏好；用 `preferencesLoaded`/`isLoadingPreferencesInFlight` 双重保护避免重复/并发加载。内部 `notificationSettings = try await notificationService.settings()`（对应原 `get_notification_settings`，§16），再并发取三个路径组成 `storageLocations`：

  ```swift
  async let db = databaseSetup.databaseDirectory()          // get_database_directory
  async let models = whisperEngine.modelsDirectory()        // whisper_get_models_directory
  async let recs = recordingPreferences.defaultRecordingsFolder()  // get_default_recordings_folder_path
  storageLocations = StorageLocations(database: try await db, models: try await models, recordings: try await recs)
  preferencesLoaded = true
  ```
- `func updateNotificationSettings(_ settings: NotificationSettings) async throws`：`try await notificationService.setSettings(settings)`（对应 `set_notification_settings`）成功后写本地 `notificationSettings`；失败 re-throw 让调用方处理。
- `func setSelectedLanguage(_ lang: String) async`（原 `handleSetSelectedLanguage`）：设 `selectedLanguage` + 写 `UserDefaults["primaryLanguage"]` + `await transcriptionService.setLanguagePreference(lang)` 同步服务（保证录音中切语言即时生效）。

> 原项目 context value 用 `useMemo` 包裹 + undefined 时抛 `'useConfig must be used within a ConfigProvider'`。Swift 版无此校验需求：`@Environment(AppModel.self)` 返回的模型一定存在（注入了就有），无「未被 Provider 包裹」错误。

#### 17.3.6 关联类型 `BetaFeatures`（被 ConfigModel 与 App 外壳依赖）

对应原 `types/betaFeatures.ts`，需一并实现（默认 `importAndRetranscribe: true` 照搬）：

```swift
struct BetaFeatures: Codable, Sendable { var importAndRetranscribe: Bool }
extension BetaFeatures {
    static let `default` = BetaFeatures(importAndRetranscribe: true)   // DEFAULT_BETA_FEATURES
    static func load() -> BetaFeatures {                               // 从 UserDefaults["betaFeatures"] 读并与 default 合并
        guard let data = UserDefaults.standard.data(forKey: "betaFeatures"),
              let v = try? JSONDecoder().decode(BetaFeatures.self, from: data) else { return .default }
        return v
    }
    func save() {                                                     // 写 UserDefaults["betaFeatures"]
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "betaFeatures") }
    }
}
enum BetaFeatureKey: String { case importAndRetranscribe }
// 显示文案（照搬）
let BETA_FEATURE_NAMES: [BetaFeatureKey: String] = [.importAndRetranscribe: "Import Audio & Retranscribe"]
let BETA_FEATURE_DESCRIPTIONS: [BetaFeatureKey: String] = [
    .importAndRetranscribe: "Import audio files to transcribe or retranscribe existing meetings with different language settings."]
```

### 17.4 `Models/TranscriptModel.swift`（TranscriptModel，对应 TranscriptContext）

负责「实时转写」的缓冲、去重、按序合并、自动滚动、与崩溃恢复持久化。原项目用浏览器 IndexedDB 做崩溃恢复缓冲；Swift 版用 **GRDB**：转录段在录音中实时写 `transcripts` 表（+ §7 的 checkpoint），「未保存」语义改为「会议元数据的 saved 标志」。它依赖 `RecordingStateModel`，因此构造时注入（对应原必须嵌套在 `RecordingStateProvider` 内，§17.2.2）。

#### 17.4.1 对外类型

`Transcript`、`TranscriptUpdate` 类型见 §3.2/§22。本章用到的关键字段：`id`、`text`、`timestamp`、`sequenceId`、`chunkStartTime`、`isPartial`、`confidence`、`audioStartTime`、`audioEndTime`、`duration`。

```swift
@MainActor @Observable final class TranscriptModel {
    var transcripts: [Transcript] = []
    var meetingTitle: String = "+ New Call"        // 初值字面量照搬
    var currentMeetingId: String? = nil
    // 内部缓冲/排序状态见 §17.4.5（非对外）
    private let recordingState: RecordingStateModel   // 依赖注入
    init(recordingState: RecordingStateModel, …) { self.recordingState = recordingState; … }
}
```

> 原项目还暴露 `transcriptsRef`/`transcriptContainerRef`（React DOM ref，用于 hook 同步读取与滚动容器）。Swift 版**无 DOM ref**：`transcripts` 直接可读（`@MainActor` 同步访问），滚动用 SwiftUI `ScrollViewReader` + `.scrollTo(_:)`（见 §17.4.3）。`finalFlushRef`（外部触发最终 flush 的函数引用）→ Swift 版直接调 `flushBuffer()` 方法。

#### 17.4.2 state 与内部缓冲

- `transcripts`（初 `[]`）、`meetingTitle`（初 `"+ New Call"`）、`currentMeetingId`（初 `nil`）。
- 内部缓冲状态（私有）：`transcriptCounter: Int`、`transcriptBuffer: [Int: Transcript]`（按 `sequenceId` 缓冲，对应原 `Map`）、`lastProcessedSequence: Int`、`processingTask: Task<Void, Never>?`（防抖定时器，对应原 `processingTimer`）、`isUserAtBottom: Bool`（初 `true`）。

#### 17.4.3 自动滚动

原项目用 `scroll` 监听 + `scrollTop + clientHeight >= scrollHeight - 10`（10px 容差）判断用户是否在底部，并在新条目后 `setTimeout(…, 150)` 平滑滚到底（150ms 与 Framer Motion 入场动画对齐）。Swift 版用 SwiftUI 滚动 API：

- 列表容器用 `ScrollViewReader { proxy in ScrollView { LazyVStack { … } } }`。
- 监听是否在底部：用 `.onScrollGeometryChange(for:)`（macOS 26 可用）或 `GeometryReader` 比较 `contentOffset + viewportHeight >= contentHeight - 10`，更新 `isUserAtBottom`。
- 新条目入场后滚到底：`onChange(of: transcripts.count)` 时若 `isUserAtBottom`，`Task { try? await Task.sleep(for: .milliseconds(150)); withAnimation { proxy.scrollTo(transcripts.last?.id, anchor: .bottom) } }`（150ms 容差保留，等列表布局含新条目完整高度后再滚）。

#### 17.4.4 录音开始/停止监听与持久化（依赖 currentMeetingId）

原项目在 `useEffect` 内 `indexedDBService.init()` 后注册两个录音事件回调。Swift 版用 `Task { for await event in recordingManager.lifecycleEvents }` 消费录音生命周期 `AsyncStream`：

- **录音开始**（`.started`）：生成 `meetingId = "meeting-\(Int(Date().timeIntervalSince1970 * 1000))"`（毫秒时间戳，照搬原 `meeting-${Date.now()}` 形态），写入 `currentMeetingId`；调 `await recordingManager.recordingMeetingName()` 取会议名（无则生成 `"Meeting \(ISO 时间，冒号替换为短横)"`，照搬原 `Meeting ${ISO}.replace(/:/g,'-')`）；`await transcriptStore.saveMeetingMetadata(id:title:transcriptCount:0, savedToSQLite:false)` 初始化元数据（Swift 版落 GRDB / 内存缓冲，替代 IndexedDB）；设 `meetingTitle = effectiveTitle`；再 `await recordingManager.meetingFolderURL()` 取录音文件夹路径写回元数据（非致命，失败忽略）。
- **录音停止**（`.stopped(payload)`）：若有 `currentMeetingId` 且 `payload.folderPath` 存在，更新元数据的 `folderPath`。

#### 17.4.5 转写缓冲核心算法（依赖 currentMeetingId）

本模型最复杂的部分，逻辑**完全照搬原算法与魔法常量**。Swift 版用 `Task { for await update in transcriptionService.updates }` 消费转录 `AsyncStream<TranscriptUpdate>`（替代原 `transcriptService.onTranscriptUpdate`）。

收到每条 `update`：

1. 若 `transcriptBuffer[update.sequenceId] != nil` 则判定重复，丢弃。
2. 构造 `newTranscript`（`id = "\(Int(Date().timeIntervalSince1970*1000))-\(transcriptCounter)"`，`transcriptCounter += 1`，拷贝 update 的全部时间/置信度字段），`transcriptBuffer[update.sequenceId] = newTranscript`。
3. 若有 `currentMeetingId`，`Task { await transcriptStore.saveTranscript(...) }` 非阻塞持久化（GRDB，替代 IndexedDB）。
4. 防抖：`processingTask?.cancel()`，`processingTask = Task { try? await Task.sleep(for: .milliseconds(10)); processBufferedTranscripts() }`（10ms，串行 worker 下顺序基本有序，极短延迟即可，照搬）。

`processBufferedTranscripts(forceFlush: Bool = false)` 步骤（伪代码，照搬原逻辑与魔法常量）：

```
// 1) 连续序列：从 lastProcessedSequence+1 起，连续命中的依次取出 → sortedTranscripts
var next = lastProcessedSequence + 1
while let t = transcriptBuffer[next] {
    sortedTranscripts.append(t); transcriptBuffer[next] = nil
    lastProcessedSequence = next; next += 1
}

// 2) 处理乱序残留，按"年龄"分流（魔法常量）
let staleThreshold = 100.0   // ms，超过 100ms 视为陈旧，作为安全网强制处理
let recentThreshold = 0.0    // ms，串行 worker 下立即处理，无需等待
for (sequenceId, t) in transcriptBuffer {
    if forceFlush { forceFlushTranscripts.append(t); transcriptBuffer[sequenceId] = nil }
    else {
        // 用 id 前缀的毫秒时间戳算年龄：t.id.split("-")[0]
        let createdMs = Double(t.id.split(separator: "-").first ?? "") ?? 0
        let age = Date().timeIntervalSince1970 * 1000 - createdMs
        if age > staleThreshold { staleTranscripts.append(t) }
        else if age >= recentThreshold { recentTranscripts.append(t) }
    }
}

// 3) 三组各自按 chunkStartTime、再按 sequenceId 排序（升序）
// 4) 合并顺序：sortedTranscripts + recent + stale + forceFlush

// 5) 写入 transcripts（去重 + 整体排序）：
//    - 用现有 transcripts 的 sequenceId 建 Set，过滤掉已存在的新条目
//    - 若无新唯一条目，原样保留 transcripts（不触发刷新）
//    - 否则 transcripts = (transcripts + unique).sorted { 先 chunkStartTime 升序，相等再 sequenceId 升序 }
```

`flushBuffer()` 直接调 `processBufferedTranscripts(forceFlush: true)`（录音停止时强制清空缓冲；替代原 `finalFlushRef`）。

#### 17.4.6 重载时从服务同步（依赖 recordingState.isRecording）

修复「录音中重启/恢复导致 state 丢失」（原项目场景是「刷新页面」，Swift 版场景是「应用重启后录音仍在/恢复会话」）：

- `Task { for await isRecording in observe(recordingState.isRecording) }`：若 `recordingState.isRecording == true` 且本地 `transcripts.isEmpty`，则 `let history = await transcriptionService.transcriptHistory()`（对应 `get_transcript_history`，§9）拉历史段，映射为 `[Transcript]`（`isPartial: false`、`timestamp` 用 `displayTime`、`chunkStartTime` 用 `audioStartTime`），写入 `transcripts`；并 `meetingTitle = await recordingManager.recordingMeetingName()` 恢复标题。

#### 17.4.7 其余方法

- `func addTranscript(_ update: TranscriptUpdate)`：手动追加（供录音控制视图等用），按 `text + timestamp` 去重，追加后按 `sequenceId` 排序。
- `func copyTranscript()`：把每条格式化为 `"[MM:SS] text"`（`MM:SS` 由 `audioStartTime` 算的录音相对时间，缺省 `"[--:--]"`），`\n` 连接，`NSPasteboard.general.clearContents(); NSPasteboard.general.setString(joined, forType: .string)`（替代 `navigator.clipboard.writeText`），`toast.success("Transcript copied to clipboard")`。
- `func clearTranscripts()`：`transcripts = []`（不清 `currentMeetingId`，它由录音开始事件重置）。
- `func markMeetingAsSaved() async`：取 `currentMeetingId`，`await transcriptStore.markMeetingSaved(id)`，成功后清空 `transcripts` 与内存中的 id（替代原 IndexedDB `markMeetingSaved` + sessionStorage 清理）。

### 17.5 `Models/RecordingStateModel.swift`（RecordingStateModel，对应 RecordingStateContext）

录音生命周期的「单一真相源」，与录音服务（`RecordingManager` actor，§7）通过事件流 + 轮询保持同步，解决「重启失同步、暂停态跨视图可见」等问题。

#### 17.5.1 状态枚举与类型

```swift
enum RecordingStatus: String, Sendable {
    case idle = "idle"
    case starting = "starting"
    case recording = "recording"
    case stopping = "stopping"
    case processingTranscripts = "processing"   // 注意原值是 'processing'（PROCESSING_TRANSCRIPTS）
    case saving = "saving"
    case completed = "completed"
    case error = "error"
}

@MainActor @Observable final class RecordingStateModel {
    var isRecording = false
    var isPaused = false
    var isActive: Bool { isRecording && !isPaused }   // recording && !paused（派生）
    var recordingDuration: Double? = nil               // 含暂停的总时长
    var activeDuration: Double? = nil                  // 不含暂停的有效时长
    var status: RecordingStatus = .idle
    var statusMessage: String? = nil

    // 派生（对应原 isStopping/isProcessing/isSaving）
    var isStopping: Bool { status == .stopping }
    var isProcessing: Bool { status == .processingTranscripts }
    var isSaving: Bool { status == .saving }

    private let recordingManager: RecordingManager
    private var pollingTask: Task<Void, Never>? = nil
}
```

初值：除 `status: .idle` 外其它布尔为 `false`、时长为 `nil`、`statusMessage: nil`（照搬）。

#### 17.5.2 与服务的同步机制

- `func syncWithBackend() async`：`let s = await recordingManager.state`（取 `RecordingManager` 当前态：`isRecording/isPaused/isActive/recordingDuration/activeDuration`，对应原 `get_recording_state`），合并入本模型（**不动 `status` 字段**）；失败时保持现状不覆盖。
- 轮询：`startPolling()` / `stopPolling()` 用 `pollingTask` 持有；轮询间隔 **500ms**（照搬）：

  ```swift
  func startPolling() {
      stopPolling()
      pollingTask = Task { [weak self] in
          while !Task.isCancelled {
              await self?.syncWithBackend()
              try? await Task.sleep(for: .milliseconds(500))
          }
      }
  }
  func stopPolling() { pollingTask?.cancel(); pollingTask = nil }
  ```
- 事件监听（`attach()`，对应原空依赖 `useEffect`）：`Task { for await e in recordingManager.lifecycleEvents }` 消费录音生命周期事件：
  - `.started` → 置 `isRecording = true, isPaused = false, status = .recording`，并 `startPolling()`。
  - `.stopped(payload)` → 计算新 status：若当前已是 `.stopping`/`.processingTranscripts`/`.saving` 之一则保持，否则置 `.stopping`（`statusMessage = "Stopping recording..."`）；清零录音/有效时长与各布尔，`stopPolling()`。这保证菜单栏/快捷键触发的停止也有平滑 UI 过渡。
  - `.paused` → `isPaused = true`（`isActive` 自动派生为 false）。
  - `.resumed` → `isPaused = false`（`isActive` 自动派生为 true）。
- 另一处（`attach()` 内）：挂载即 `await syncWithBackend()` 一次——这是修复「应用重启后录音仍在但 UI 显示停止」的关键。

> 原项目「卸载时取消订阅 + stopPolling」→ Swift 版用 `Task` 取消：`attach()` 返回的监听 `Task` 由模型持有，模型销毁时自动取消；或在 `deinit`/显式 `detach()` 里 `pollingTask?.cancel()`。

#### 17.5.3 派生值与方法

- `func setStatus(_ status: RecordingStatus, message: String? = nil)`：用 `os.Logger`（§2.4）打 `旧→新` 状态切换日志（替代原 `console.log`），仅更新 `status`/`statusMessage`。
- 派生属性 `isStopping`/`isProcessing`/`isSaving` 已在类上作为计算属性定义（替代原 `useMemo` 派生），`@Observable` 自动随 `status` 变化驱动刷新。
- `func toggleRecordingFromMenuBar() async`：菜单栏录音切换入口（§17.2.6），内部按当前 `isRecording` 调 `RecordingManager.start/stop`（完整录音编排见 §18）。

### 17.6 `Models/OllamaDownloadModel.swift`（OllamaDownloadModel，对应 OllamaDownloadContext）

提供持久于应用生命周期的 Ollama 模型下载进度，解决「弹窗关闭后丢进度、重复下载请求、后台下载无反馈」。

#### 17.6.1 类型

```swift
@MainActor @Observable final class OllamaDownloadModel {
    var downloadProgress: [String: Int] = [:]   // modelName -> 0..100（原 Map<string,number>）
    var downloadingModels: Set<String> = []
    func isDownloading(_ modelName: String) -> Bool { downloadingModels.contains(modelName) }
    func progress(for modelName: String) -> Int? { downloadProgress[modelName] }
}
```

#### 17.6.2 事件监听（挂载一次，整应用生命周期存活）

原项目监听三个 Tauri 事件。Swift 版：`OllamaProvider`（§14）的 `pull(model:)` 暴露 `AsyncStream<OllamaPullEvent>`（`{ total, completed }` NDJSON 进度，对应 §4.5 `POST /api/pull`）；本模型在 `attach()` 里 `Task { for await e in ollamaProvider.downloadEvents }` 消费统一进度事件流，按事件类型分流：

- 进度事件（`.progress(modelName:percent:)`）：更新 `downloadProgress[modelName] = percent` 并把 `modelName` 加入 `downloadingModels`。
- 完成事件（`.complete(modelName:)`）：`toast.success("Model \(modelName) downloaded!")`，并从 `downloadProgress`/`downloadingModels` 移除该模型。
- 失败事件（`.error(modelName:message:)`）：`toast.error("Download failed: \(modelName)", description: message)`，并清理两个集合。

### 17.7 `Models/OnboardingModel.swift`（OnboardingModel，对应 OnboardingContext）

驱动首次启动引导：四步流程（1 欢迎 / 2 设置总览 / 3 下载进度 / 4 权限——macOS）、Parakeet（语音识别模型）与摘要模型的后台下载与进度、数据库初始化/迁移、权限态记录。

常量 `PARAKEET_MODEL = "parakeet-tdt-0.6b-v3-int8"`（照搬）。

#### 17.7.1 类型

```swift
struct OnboardingStatus: Codable, Sendable {
    var version: String
    var completed: Bool
    var currentStep: Int                 // current_step
    var modelStatus: ModelStatus         // model_status: { parakeet, summary }
    var lastUpdated: String              // last_updated（ISO）
}
struct ModelStatus: Codable, Sendable { var parakeet: String; var summary: String }
struct DownloadProgressInfo: Sendable {  // SummaryModelProgressInfo / ParakeetProgressInfo 同形
    var percent: Double; var downloadedMb: Double; var totalMb: Double; var speedMbps: Double
}

@MainActor @Observable final class OnboardingModel {
    var currentStep: Int = 1
    var parakeetDownloaded = false
    var parakeetProgress: Double = 0
    var parakeetProgressInfo = DownloadProgressInfo(percent: 0, downloadedMb: 0, totalMb: 0, speedMbps: 0)
    var summaryModelDownloaded = false
    var summaryModelProgress: Double = 0
    var summaryModelProgressInfo = DownloadProgressInfo(percent: 0, downloadedMb: 0, totalMb: 0, speedMbps: 0)
    var selectedSummaryModel: String = "gemma3:1b"      // 初值照搬
    var databaseExists = false
    var isBackgroundDownloading = false
    var permissions: OnboardingPermissions               // 三项均初 .notDetermined
    var permissionsSkipped = false
    // 内部：isCompleting（防完成竞态，对应原 isCompletingRef）、autoSaveTask（防抖）
}
```

`PermissionStatus`、`OnboardingPermissions`（`microphone`/`systemAudio`/`screenRecording`，初值均 `.notDetermined`）见 §21/§22。

#### 17.7.2 挂载时副作用

`attach() async`（对应原空依赖 `useEffect`）依次：`await loadOnboardingStatus()`、`await checkDatabaseStatus()`、`await initializeDatabaseInBackground()`，并 `selectedSummaryModel = (try? await builtInAIService.recommendedModel()) ?? "gemma3:1b"`（对应原 `builtin_ai_get_recommended_model`，失败保留默认）。

#### 17.7.3 数据库初始化/迁移流程

对应原项目通过 Tauri 命令做的旧库探测/导入；Swift 版调 `DatabaseSetup`（§3）的对应方法（无 HTTP、无 Homebrew sidecar 路径假设，但保留路径常量探测逻辑）：

- `initializeDatabaseInBackground() async`：`let firstLaunch = await databaseSetup.checkFirstLaunch()`（对应 `check_first_launch`），非首启则 `databaseExists = true` 直接返回；首启调 `performAutoDetection()`。
- `performAutoDetection() async`：
  - macOS 先查 Homebrew 路径 `"/usr/local/var/meetily/meeting_minutes.db"`：`if let info = await databaseSetup.checkHomebrewDatabase(path:)`，存在则 `await databaseSetup.importAndInitialize(legacyDbPath:)` 导入。
  - 再查默认旧库 `if let legacy = await databaseSetup.checkDefaultLegacyDatabase()`，存在则同样导入。
  - 都没有则 `await databaseSetup.initializeFreshDatabase()` 新建。每条成功后置 `databaseExists = true`。
- `checkDatabaseStatus() async`：`databaseExists = !(await databaseSetup.checkFirstLaunch())`（反向，照搬）。

#### 17.7.4 状态加载与磁盘校验

- `loadOnboardingStatus() async`：`let status = await onboardingService.status()`（对应 `get_onboarding_status`）；**不信任保存值**，调 `await verifyModelStatus(status)` 用磁盘实际情况校正，再设 `currentStep/completed/parakeetDownloaded/summaryModelDownloaded`，最后 `await checkActiveDownloads()`。
- `verifyModelStatus(_ saved: OnboardingStatus?) async`：`await parakeetEngine.initIfNeeded()` 后 `await parakeetEngine.hasAvailableModels()` 判 Parakeet 是否在盘（对应 `parakeet_init`/`parakeet_has_available_models`，§10）；`await builtInAIService.availableSummaryModel()` 判摘要模型是否存在（`builtin_ai_get_available_summary_model`，§13）。步数若 `> 4` 钳到 3（下载进度步）。`completed` 信任保存值（下载继续在后台，不因模型未下完而回退）。
- `checkActiveDownloads() async`：`let models = await parakeetEngine.availableModels()`，若某模型 status 为 `Downloading` 则置 `isBackgroundDownloading = true`（Swift 版 status 是强类型 `enum`，无需原项目「兼容对象/字符串两种形态」的容错）。

#### 17.7.5 自动保存（防抖 + 完成态保护）

`onChange`（对应原依赖 `[currentStep, parakeetDownloaded, summaryModelDownloaded, completed]`）：用 SwiftUI `.onChange` 或在各 `var` 的 `didSet` 触发——若 `completed` 或 `isCompleting` 为真则不保存（避免覆盖完成状态）；否则 `autoSaveTask?.cancel(); autoSaveTask = Task { try? await Task.sleep(for: .seconds(1)); await saveOnboardingStatus() }` 防抖 1 秒。`saveOnboardingStatus() async` 调 `await onboardingService.saveStatus(OnboardingStatus(version:"1.0", completed:, currentStep:, modelStatus: ModelStatus(parakeet:, summary:), lastUpdated: ISO8601))`（对应 `save_onboarding_status_cmd`），并在 `isCompleting` 为真时跳过（防竞态）。

#### 17.7.6 下载进度监听

- Parakeet 进度（`attach()` 内 `Task { for await e in parakeetEngine.downloadEvents }`，对应原 `'parakeet-model-download-progress/complete/error'` 三事件）：仅当 `e.modelName == PARAKEET_MODEL` 时更新 `parakeetProgress`/`parakeetProgressInfo`（含 `progress/downloadedMb/totalMb/speedMbps`），status 为 `completed` 或 `progress >= 100` 置 `parakeetDownloaded = true`。
- 摘要模型进度（`Task { for await e in builtInAIService.downloadEvents }`，对应 `'builtin-ai-download-progress'`）：当 `e.model == selectedSummaryModel || "gemma3:1b" || "gemma3:4b"` 时更新 `summaryModelProgress`/`summaryModelProgressInfo`。

#### 17.7.7 完成与下载触发

- `completeOnboarding() async throws`：置 `isCompleting = true`、`autoSaveTask?.cancel()`（清待执行的自动保存），`try await onboardingService.complete(model: selectedSummaryModel)`（对应 `complete_onboarding`），置 `completed = true`，复位 `isCompleting`；失败复位并 re-throw。
- `startBackgroundDownloads(includeGemma: Bool) async`：置 `isBackgroundDownloading = true`；若 Parakeet 未下则 `Task { try? await parakeetEngine.downloadModel(PARAKEET_MODEL) }`（不 await，优先占带宽，对应 `parakeet_download_model`）；若 `includeGemma` 且摘要模型未下，**延迟 3000ms** 后 `try? await builtInAIService.downloadModel(selectedSummaryModel.isEmpty ? "gemma3:1b" : selectedSummaryModel)`（让 Parakeet 优先，照搬延迟常量）。
- `retryParakeetDownload() async`：`try await parakeetEngine.retryDownload(PARAKEET_MODEL)`（对应 `parakeet_retry_download`）。

#### 17.7.8 导航与权限

- `setPermissionStatus(_ permission: WritableKeyPath<OnboardingPermissions, PermissionStatus>, _ status: PermissionStatus)`：合并更新 `permissions[keyPath:]`。
- `goToStep(_ step: Int)`：`currentStep = max(1, min(step, 4))` 钳位 1..4。
- `goNext()` / `goPrevious()`：`+1` / `-1` 后同样钳在 1..4。

### 17.8 `Models/ImportDialogModel.swift`（ImportDialogModel，对应 ImportDialogContext）

把「打开导入音频弹窗」做成全局入口，并在入口处统一做 Beta 开关守卫。本模型不持有弹窗 state（state 在 `AppModel`，§17.2.8），而是通过注入的 `onOpen` 回调上抛。

```swift
@MainActor @Observable final class ImportDialogModel {
    private let config: ConfigModel              // 依赖 ConfigModel（读 betaFeatures）——构造序保证
    private let onOpen: (URL?) -> Void           // 由 AppModel 注入，指向 AppModel.openImportDialog
    init(config: ConfigModel, onOpen: @escaping (URL?) -> Void) { self.config = config; self.onOpen = onOpen }

    func openImportDialog(filePath: URL? = nil) {
        guard config.betaFeatures.importAndRetranscribe else {
            toast.error("Beta feature disabled")   // 照搬文案
            return
        }
        onOpen(filePath)
    }
}
```

- 这就是「`ImportDialogModel` 必须依赖（持有）`ConfigModel`」的原因（替代原「Provider 嵌套在 ConfigProvider 内」），构造顺序在 `AppModel.init` 中保证（§17.2.3）。
- `onOpen` 在 `AppModel` 中绑定到 `openImportDialog(filePath:)`（§17.2.8），设文件路径并打开弹窗，让任意子视图都能触发导入。

### 17.9 `Models/PostProcessingModel.swift`（对应 RecordingPostProcessingProvider）

一个仅有副作用、无对外属性的模型（对应原「`return <>{children}</>`」的纯副作用 Provider），用于在「录音从任意来源停止」（菜单栏 / 全局快捷键 / 浮层停止按钮 / 主界面停止按钮）时，无论用户当前在哪个路由，都触发统一收尾（保存到数据库、导航、埋点）。

- 复用 `RecordingStopCoordinator`（对应原 `useRecordingStop` hook 的收尾逻辑，见 §18），它只提供 `handleRecordingStop(callApi:)`（保存 → 导航到 `.meetingDetail(id:, source: .recording)` → 埋点）。原项目「传两个空函数（因全局 RecordingStateContext 已管状态，这里只取 handleRecordingStop）」→ Swift 版直接调协调器的 `handleRecordingStop`，状态由 `RecordingStateModel` 管，无需传空闭包。
- `attach()`：`Task { for await payload in recordingManager.stopCompleteEvents }`（对应原 `listen('recording-stop-complete')`）—— `payload` 是 `callApi: Bool`（正常停止为 `true`），收到即 `await coordinator.handleRecordingStop(callApi: payload)`。监听 `Task` 由模型持有，销毁时取消。

### 17.10 主录音页 `Views/RecordingHomeView.swift`（RecordingHomeView，路由 home）

主交互页，对应原 `app/page.tsx`（Home）。设计哲学照搬「薄视图 + 厚模型/服务」：视图只做编排，重逻辑委托给状态模型与服务层。

#### 17.10.1 消费的模型 / 服务

- 模型：`@Environment(AppModel.self)`，取 `app.transcript`（`meetingTitle`）、`app.config`（`transcriptModelConfig`、`selectedDevices`）、`app.recordingState`（`status/isStopping/isProcessing/isSaving/isRecording`）、`app.sidebarCollapsed`。
- 业务编排（对应原各 hook，Swift 版收敛进服务/协调器或视图内 `@State`）：`PermissionService.microphoneStatus()`（`hasMicrophone`，§5/§2.5）、弹窗开关与文案（视图内 `@State`）、录音启动/停止编排（`RecordingManager` + `RecordingStopCoordinator`，§18）、崩溃恢复（`RecoveryService`，§7）。
- 本地 `@State`：`isRecording`、`barHeights: [Double]`（录音波形条高度，初 `[0.58, 0.76, 0.58]`，对应原 `['58%','76%','58%']`）、`showRecoveryDialog`、各 sheet 开关、各 sheet 文案。

#### 17.10.2 启动检查与崩溃恢复

- `.task` 挂载即 `app.analytics.trackPageView("home")`（§16）。
- `performStartupChecks() async`（对应原依赖 `[recoverableTranscripts, isRecording, status]`）：录音中或处于 `.stopping`/`.processingTranscripts`/`.saving` 时跳过；否则 `await transcriptStore.deleteOldMeetings(days: 7)`（清 7 天以上旧会议）、`await transcriptStore.deleteSavedMeetings(hours: 24)`（清保存后 24 小时的已存会议），再 `await recoveryService.checkForRecoverableTranscripts()`（魔法常量 7 天 / 24 小时照搬，原 IndexedDB 清理改为 GRDB 清理）。
- `onChange(of: recoverableMeetings)`：有可恢复会议且本进程会话未弹过（用 `@State var recoveryDialogShown`（进程级会话标记，替代原 `sessionStorage['recovery_dialog_shown']`））则弹恢复对话框并标记。
- `handleRecovery(meetingId:) async`：`await recoveryService.recoverMeeting(meetingId)` 成功后 `toast.success(...)`（含「View Meeting」动作，点击 `app.route = .meetingDetail(id: meetingId)`），`await sidebar.refetchMeetings()`，2 秒后自动导航到该会议（`Task { try? await Task.sleep(for: .seconds(2)); app.route = .meetingDetail(id: meetingId) }`）。
- `handleDialogClose()`：关闭对话框，若已无可恢复会议则清 `recoveryDialogShown = false`。

#### 17.10.3 录音波形动画

- 录音时每 **300ms** 刷新三根条的高度（照搬周期）。原项目用 `Math.random()*20+10 + 'px'`（10..30px）。Swift 版用 `@State var barHeights` + 定时 `Task`：

  ```swift
  // recordingState.isRecording 为 true 时启动
  waveTask = Task {
      while !Task.isCancelled {
          withAnimation(.easeInOut(duration: 0.3)) {
              barHeights = (0..<3).map { _ in Double.random(in: 10...30) }   // 10..30 点高
          }
          try? await Task.sleep(for: .milliseconds(300))
      }
  }
  // isRecording 变 false 时 waveTask?.cancel()
  ```

#### 17.10.4 渲染结构

外层用入场过渡（原 Framer Motion：opacity 0→1、y 20→0、0.3s easeOut；Swift 版用 `.transition(.opacity.combined(with: .move(edge: .bottom)))` + `.animation(.easeOut(duration: 0.3))`），背景 `Color(.windowBackgroundColor)`（对应原 `bg-gray-50`，§17.15 主题）。内含：

- `SettingsSheets(modals:, messages:, onClose:)`（§17.12.1）——以 `.sheet`/`.popover` 形式挂在视图上。
- 恢复对话框 `RecoveryDialog(...)`（`.sheet(isPresented: $showRecoveryDialog)`）。
- 主体水平容器（`HStack`，对应原 `flex flex-1 overflow-hidden`）：
  - `HomeTranscriptPanel(isProcessingStop:, isStopping:, showModal:)`（§17.12.3）。其中 `isProcessingStop = recordingState.status == .processingTranscripts || recordingState.isProcessing`。
  - 录音控制条：仅当 `(hasMicrophone || isRecording)` 且 status 不是 `.processingTranscripts`/`.saving` 时渲染；用 `.overlay(alignment: .bottom)` 固定在底部（对应原 `fixed bottom-12`），底部留白随侧边栏折叠在「窄/宽」间过渡（对应原左边距 `4rem`/`16rem`，Swift 版由 `NavigationSplitView` 列宽自然处理，无需手算左边距）；内放 `RecordingControlsView`（传 `isRecording`、`onRecordingStop/Start`、`onStopInitiated: { recordingState.setStatus(.stopping) }`、`barHeights`、`onTranscriptionError: { showSheet(.errorAlert, message: $0) }`、`selectedDevices`、`meetingName: transcript.meetingTitle` 等，§18）。
  - `StatusOverlaysView(isProcessing:, isSaving:, sidebarCollapsed:)`（§17.12.2）——以 `.overlay(alignment: .bottom)` 叠加。

### 17.11 会议详情路由 `Views/MeetingDetail/`

#### 17.11.1 `MeetingDetailView.swift`（会议详情外壳）

数据加载层，对应原 `meeting-details/page.tsx`。原项目用 `<Suspense>` 包裹（因内部用 `useSearchParams()`）；Swift 版**无 Suspense 概念**——加载状态用视图内 `@State var isLoading` + 占位视图（旋转 `ProgressView`）表示。

- 本地类型：`struct MeetingDetailsResponse: Sendable { var id; var title; var createdAt; var updatedAt; var transcripts: [Transcript]; var folderPath: String? }`（对应原 snake_case，§22）。
- 从 `app.route` 读 `id` 与 `source`（`.recording` 表示从录音结束跳转而来，触发自动摘要；替代原 URL query `?source=recording`）。
- 模型/服务：`@Environment(AppModel.self)`（取 `sidebar` 同步 `setCurrentMeeting/refetchMeetings/stopSummaryPolling`、`config.isAutoSummary`）、分页转写加载（`PaginatedTranscriptLoader(meetingId:)`，对应原 `usePaginatedTranscripts`，返回 `metadata/segments/transcripts/isLoading/isLoadingMore/hasMore/totalCount/loadedCount/loadMore/refetch/error`，实现见 §20）。
- 主要副作用与算法：
  - 把分页加载器的 `metadata` + `transcripts` 合成 `meetingDetails`，并 `await sidebar.setCurrentMeeting(id:, title:)` 同步侧边栏。
  - `id` 变化时（`.onChange(of: route)` 或 `.id(meetingId)` 强制重建视图）重置全部本地 `@State`；视图消失时 `await sidebar.stopSummaryPolling(meetingId)`（`.onDisappear`）。
  - **摘要获取与多格式解析**（`fetchMeetingSummary() async`，照搬解析优先级）：`let raw = await summaryService.summary(meetingId:)`（对应 `api_get_summary`，§15）；`status == "idle"` 或（无 data 且 status `"error"`）置 `summaryData = nil`；data 可能是双重编码 JSON 字符串需再 `JSONDecoder` 解一层；优先级：`summary_json`（结构化 blocks JSON）> `markdown` > legacy 分节格式（按 `_section_order` 或键顺序，逐节做严格空值检查，规整 `title/blocks`，每个 block 设 `color: "default"` 并 `trim` content）。
  - **自动生成摘要判定**（`setupAutoGeneration() async`，仅当 `source == .recording` 且 `config.isAutoSummary` 开启）：`let cfg = await settingsRepository.modelConfig()`（`api_get_model_config`），DB 已有模型则直接用；DB 空则 `let models = await ollamaProvider.listModels()` 查 `gemma3:1b` 是否存在，存在则 `await settingsRepository.saveModelConfig(ModelConfig(provider:"ollama", model:"", whisperModel:"large-v3", apiKey:nil, ollamaEndpoint:nil))` 写默认并置 `shouldAutoGenerate = true`。
  - `checkForGemmaModel() async -> Bool`：`(await ollamaProvider.listModels(endpoint: nil)).contains { $0.name == "gemma3:1b" }`。
- 渲染：错误态显示红字 + 「Go Back」（`app.route = .home`）；加载中显示旋转 `ProgressView`；就绪后渲染 `MeetingDetailContentView`，透传 `meeting/summaryData/shouldAutoGenerate/onAutoGenerateComplete/onMeetingUpdated/onRefetchTranscripts` 及分页 props（`segments/hasMore/isLoadingMore/totalCount/loadedCount/onLoadMore`）。

#### 17.11.2 `MeetingDetailContentView.swift`（会议详情双栏）

会议详情视图层，双栏布局（左转写、右摘要），对应原 `page-content.tsx`。原项目把状态拆给五个自定义 hook（`useMeetingData`/`useSummaryGeneration`/`useTemplates`/`useCopyOperations`/`useMeetingOperations`）；Swift 版收敛到一个视图模型 `MeetingDetailViewModel`（`@Observable`）或直接用对应服务（实现见 §20）。

- 模型/服务：`@Environment(AppModel.self)`（取 `sidebar.serverAddress` 等价物——Swift 版无独立 server，相关概念退化为本地配置；`config.modelConfig` 双向绑定）。
- `handleSaveModelConfig(_ config: ModelConfig?) async`：`await settingsRepository.saveModelConfig(config)`（`api_save_model_config`）持久化后，**直接** `app.config.applyModelConfig(config)`——这与 §17.3.3 第 6 条形成闭环，使 `ConfigModel` 同步（替代原 `emit('model-config-updated')` 事件，同进程内方法调用即可）；成功/失败各自 toast。
- 「打开模型设置弹窗」的反向触发：原项目用 `openModelSettingsRef` + 注册回调让错误处理能反向打开设置弹窗。Swift 版用 `@State var showModelSettings: Bool` 提升到本视图，子视图通过 `Binding` 或闭包触发——无需「注册函数引用」机制。
- 自动生成摘要（`onChange(of: shouldAutoGenerate)` 或 `.task(id: meeting.id)`）：当 `shouldAutoGenerate` 且有转写时自动 `await summaryGeneration.handleGenerateSummary("")`，完成后回调 `onAutoGenerateComplete()`；用 `Task` 取消（换会议/视图消失时 `task.cancel()`）防竞态（替代原 `cancelled` 标记）。
- 渲染：入场过渡（同主页）内一个双栏 `HStack`（或 `NavigationSplitView` 内的二级 `HSplitView`），左 `MeetingDetailTranscriptPanel`（开启分页、`disableAutoScroll`，传分页与重新转写 props），右 `SummaryPanelView`（传标题编辑、摘要生成/停止/重生成、模板选择、模型配置等，§20）。注意此处的转写面板与主页 `Home/HomeTranscriptPanel`（§17.12.3）是**不同文件**（一个分页只读、一个实时流式）。

### 17.12 主录音页私有子视图 `Views/Home/`

#### 17.12.1 `SettingsSheets.swift`（SettingsSheets）

把六种弹窗集中在一个视图（对应原 `SettingsModal.tsx`），自身从 `@Environment(AppModel.self)` 取数据，仅靠 props/绑定控制开关。Swift 版每个弹窗用 `.sheet(isPresented:)`（macOS 模态 sheet，替代原 `fixed inset-0` 半透明遮罩居中卡片 + `z-50`）。

```swift
enum HomeModalType { case modelSettings, deviceSettings, languageSettings, modelSelector, errorAlert, chunkDropWarning }

struct SettingsSheets: View {
    @Binding var modals: ModalFlags        // 六个 Bool：modelSettings/deviceSettings/languageSettings/modelSelector/errorAlert/chunkDropWarning
    var messages: ModalMessages            // errorAlert/chunkDropWarning/modelSelector 三段文案
    var onClose: (HomeModalType) -> Void
}
```

各弹窗（照搬职责）：

- `modelSettings`（「Preferences」遗留弹窗）：含 `PreferenceSettingsView` 与「AI Model Configuration」——provider 下拉（`builtin-ai`/`claude`/`groq`/`ollama`/`openrouter`/`openai`，切换时把 model 设为该 provider 的 `config.modelOptions[provider]?.first`）+ model 下拉；provider 为 `ollama` 时展示 `config.models` 卡片列表（点击选中）与 `config.error`。
- `deviceSettings`：`DeviceSelectionView(selectedDevices: $config.selectedDevices, disabled: recordingState.isRecording)`，Done 时 toast 已选设备。
- `languageSettings`：`LanguageSelectionView(selectedLanguage: $config.selectedLanguage, disabled: recordingState.isRecording, provider: config.transcriptModelConfig.provider)`（切语言走 `config.setSelectedLanguage`）。
- `modelSelector`：标题随 `messages.modelSelector` 在「Speech Recognition Setup Required」/「Transcription Model Settings」间切换；含 `TranscriptSettingsView` 与底部「Show Confidence Indicators」开关（`config.showConfidenceIndicator` / `config.toggleConfidenceIndicator`）。
- `errorAlert`：红色「Recording Stopped」告警，显示 `messages.errorAlert`，带 Dismiss。
- `chunkDropWarning`：黄色「Transcription Performance Warning」，显示 `messages.chunkDropWarning`，带 Dismiss。

#### 17.12.2 `StatusOverlaysView.swift`（StatusOverlaysView）

底部居中的转瞬状态浮层（对应原 `StatusOverlays.tsx`）。

```swift
struct StatusOverlaysView: View {
    var isProcessing: Bool; var isSaving: Bool; var sidebarCollapsed: Bool
}
```

- 内部私有 `StatusOverlay(show:message:sidebarCollapsed:)`：`show` 为假返回 `EmptyView()`；否则底部白卡片（`.background(.regularMaterial)` 或 `.glassEffect()`，§17.15），含旋转 `ProgressView()` + `message`。原项目按 `sidebarCollapsed` 设左边距 `4rem`/`16rem`——Swift 版在 `NavigationSplitView` 详情列内时由列宽自然居中，无需手算。
- `StatusOverlaysView` 渲染两个：`isProcessing` → "Finalizing transcription..."，`isSaving` → "Saving transcript..."（文案照搬）。

#### 17.12.3 `HomeTranscriptPanel.swift`（主录音页用，非会议详情那个）

实时转写面板（对应原 `_components/TranscriptPanel.tsx`），自身从环境取数据。

```swift
struct HomeTranscriptPanel: View {
    var isProcessingStop: Bool
    var isStopping: Bool
    var showModal: (HomeModalType, String?) -> Void
}
```

- 模型/服务：`@Environment(AppModel.self)`，取 `transcript`（`transcripts`、`copyTranscript`）、`config`（`transcriptModelConfig`）、`recordingState`（`isRecording/isPaused`）、`PermissionService`。原项目还用 `useIsLinux()` 做 Linux 分支——**Swift 版删除**（目标平台唯一 macOS，无跨平台分支）。
- 用 `let segments = transcripts.map { Segment(id: $0.id, timestamp: $0.audioStartTime ?? 0, endTime: $0.audioEndTime, text: $0.text, confidence: $0.confidence) }`（映射逻辑照搬）。
- 顶部固定工具条（`.toolbar` 或顶部 `HStack`）：有转写时显示 Copy 按钮（`transcript.copyTranscript`）；`config.transcriptModelConfig.provider == "localWhisper"` 时显示 Language 按钮（`showModal(.languageSettings, nil)`）。
- 非录音、非检查中时显示 `PermissionWarningView`（原 Linux 分支删除，macOS 始终可显示权限提示）。
- 主体渲染 `VirtualizedTranscriptView(segments:, isRecording:, isPaused:, isProcessing: isProcessingStop, isStopping:, enableStreaming: isRecording, showConfidence: config.showConfidenceIndicator)`（虚拟化列表 = SwiftUI `LazyVStack` in `ScrollView`，§18）。
- 容器与 `TranscriptModel` 的自动滚动协作：用共享的 `ScrollViewReader proxy`（§17.4.3），替代原 `transcriptContainerRef`。

### 17.13 设置路由 `Views/SettingsView.swift`（SettingsView，独立 Settings Scene）

标签页式设置中心，对应原 `app/settings/page.tsx`。Swift 版**不进 `AppRoute`**，而是独立的 `Settings { SettingsView() }` Scene（系统 ⌘, 打开，§17.2.2），用 macOS 原生 `TabView(.tabViewStyle(...))` 或顶部 `Picker` 标签栏。

- 标签常量 `TABS`（照搬 value/label/icon，icon 用 SF Symbols 替代 Lucide）：
  - `general`（label "General"，systemImage `"gearshape"`，原 Settings2）
  - `recording`（"Recording"，`"mic"`，原 Mic）
  - `Transcriptionmodels`（"Transcription Models"，`"cylinder.split.1x2"`，原 Database；**键名 `Transcriptionmodels` 拼写照搬，不要改成 `transcriptionModels`**）
  - `summaryModels`（"Summary Models"，`"sparkles"`，原 Sparkle）
  - `beta`（"Beta"，`"flask"`，原 FlaskConical）
- 模型：`@Environment(AppModel.self)`（取 `config.transcriptModelConfig` 双向绑定）。
- 本地 `@State`：`activeTab`（初 `.general`）。原项目的 `tabRefs`/`underlineStyle` 滑动下划线动画（用 `motion.div` `layoutId="underline"` spring）→ Swift 版用 `Picker(...).pickerStyle(.segmented)` 或 `TabView`，原生切换动画即可，**无需手算下划线 `offsetLeft/offsetWidth`**。
- `.task` 挂载加载转写配置：`if let cfg = try? await settingsRepository.transcriptConfig() { config.transcriptModelConfig = cfg }`（对应 `api_get_transcript_config`，缺省回落 `localWhisper` / `large-v3`）。
- 各 tab 内容：general → `PreferenceSettingsView`，recording → `RecordingSettingsView`，Transcriptionmodels → `TranscriptSettingsView`，summaryModels → `SummaryModelSettingsView`，beta → `BetaSettingsView`（均见 §19）。

### 17.14 笔记路由 `Views/NoteView.swift`（NoteView，路由 note）

一个**静态示例/占位视图**，与真实会议数据无关（对应原 `app/notes/[id]/page.tsx`）。原项目是 App Router 动态路由的 Server Component；Swift 版就是一个普通视图，由 `AppRoute.note(id:)` 触发。

- 固定四个示例 id（照搬，对应原 `generateStaticParams()`）：`team-sync-dec-26`、`product-review`、`project-ideas`、`action-items`。
- 视图内硬编码 `let sampleData: [String: Note]`（`Note = { title; date; time?; attendees?; tags; content }`），按 `id` 取数据；找不到显示「Note not found」。
- 渲染会议元信息（日期/时间/与会者/标签）与正文。原项目用 `dangerouslySetInnerHTML` 把 Markdown 简易转 HTML——Swift 版用 `Text(AttributedString(markdown: content))` 或 `swift-markdown-ui` 渲染（§4.6）。
- 复刻提示：这是早期演示遗留页，未接入任何模型/服务，实际功能由 `MeetingDetailView`（§17.11）承担。复刻时照搬即可，无需为它接真实数据。

### 17.15 主题 `Views/Theme/Theme.swift`（颜色/字体/主题 + Liquid Glass，替代 globals.css）

原项目用 Tailwind + `globals.css`（CSS 变量主题、自定义动画、滚动条、BlockNote 覆盖）。Swift 版用 SwiftUI 颜色/字体 + macOS 26 Liquid Glass，集中在 `Theme`。**删除** Tailwind/shadcn CSS 变量/BlockNote 覆盖（无浏览器、无 Tailwind、无 BlockNote）。

#### 17.15.1 自定义动画

原项目自定义关键帧（`vibrate`/`fade-in`/`fade-in-up` + 延迟工具类 `delay-75/100/150`）→ Swift 版用 SwiftUI `Animation` + `.transition`：

- `vibrate`（0.3s linear 小幅抖动，错误反馈）→ `.modifier(ShakeEffect(...))`（自定义 `GeometryEffect` 做水平抖动）或 `withAnimation(.linear(duration: 0.3))` 配合临时偏移。
- `fade-in`（0.4s ease-out 下移淡入）/ `fade-in-up`（0.5s ease-out 上移淡入）→ `.transition(.opacity.combined(with: .move(edge: .top/.bottom)))` + `.animation(.easeOut(duration: 0.4/0.5))`。
- 延迟工具类 `delay-75/100/150`（75/100/150ms）→ `.animation(.easeOut.delay(0.075/0.1/0.15))` 或 `Task.sleep`。

#### 17.15.2 颜色主题（语义色 → SwiftUI Color）

原项目用 HSL CSS 变量（shadcn 风格 `:root` 亮色 + `.dark` 暗色两套，`--background`/`--foreground`/`--primary`/`--destructive`/`--border`/`--radius`/`--chart-1..5` 等）。Swift 版优先用**系统语义色**（自动适配明暗 + Liquid Glass + 无障碍），仅在需要精确还原时把 HSL 值转 `Color`：

```swift
enum Theme {
    // 优先系统语义色（自动明暗适配）
    static let background = Color(.windowBackgroundColor)      // 替代 --background / bg-gray-50
    static let foreground = Color(.labelColor)                // --foreground
    static let secondary  = Color(.secondaryLabelColor)
    static let destructive = Color.red                        // --destructive（0 84.2% 60.2%）
    static let border = Color(.separatorColor)                // --border
    static let cornerRadius: CGFloat = 8                      // --radius: 0.5rem = 8pt

    // 如需精确还原 HSL（照搬原值），用 Asset Catalog 定义亮/暗两套 + Color("name")，或：
    // static let chart1 = Color(hue: 12/360, saturation: 0.76, brightness: 0.61)  // --chart-1: 12 76% 61%
    // chart-1..5 亮/暗两套 HSL 值见原 §18.15.2（如需图表配色再补 Asset）
}
```

> 暗色模式：原项目用 `.dark` 类手动切换（Tailwind `darkMode: 'class'`）。Swift 版**自动跟随系统外观**（`Color(.windowBackgroundColor)` 等语义色随系统明暗变），无需手动切换类；若要强制某外观用 `.preferredColorScheme(_:)`。如需精确还原亮/暗两套 HSL 自定义色，在 Asset Catalog 里建「Any/Dark Appearance」两组，用名字引用。

#### 17.15.3 基础元素与窗口

原项目 `globals.css` 第二个 `@layer base` 的关键点在 Swift 版的对应：

- `body { overflow: hidden; height: 100% }`（桌面 App 不整页滚动，各面板内部各自滚动）→ Swift 版天然如此：各 `ScrollView` 只在面板内滚，窗口本身不滚。
- `.titlebar { -webkit-app-region: drag }` / `.no-drag`（无边框窗口拖拽控制）→ Swift 版用 `.windowStyle(.hiddenTitleBar)`（§17.2.2）+ 系统标题栏拖拽，自定义拖拽区用 `WindowDragGesture`（macOS 15+）或不需要。
- `.custom-scrollbar`（webkit 宽 6px、thumb `#d1d5db` hover `#9ca3af`、Firefox thin）→ Swift 版用系统原生滚动条（`.scrollIndicators(.automatic)`），不自定义（macOS 原生观感）。
- BlockNote 编辑器尺寸覆盖（`.bn-container`/`.ProseMirror` 等 `!important` 强制 `width:100%`）→ **整段删除**：Swift 版摘要编辑器是数据驱动的 SwiftUI `List`/`TextEditor`（§20），无 BlockNote、无此覆盖需求。
- Liquid Glass：部署目标 macOS 26.0，用 26 SDK 重编自动获得系统级 Liquid Glass；自定义视图（如状态浮层、sheet、工具条）按需 `.glassEffect()`（§4.6）。`Theme.cornerRadius`（8pt，对应 `--radius: 0.5rem`）作为统一圆角。

### 17.16 数据流小结（与其它章节的交互点）

照搬原项目数据流向，把 Tauri 事件/命令替换为 Swift 服务调用/AsyncStream：

- **录音启动**：菜单栏点击 → `RecordingStateModel.toggleRecordingFromMenuBar()`（§17.2.6，无原项目「事件转事件」桥接）→ `RecordingManager.start(...)`（§7）→ `RecordingManager` 发 `.started` 生命周期事件 → 被 `RecordingStateModel`（§17.5）与 `TranscriptModel`（§17.4）同时监听。
- **实时转写**：`TranscriptionService` 吐 `TranscriptUpdate`（`AsyncStream`，§9）→ `TranscriptModel` 缓冲排序去重（§17.4.5）→ `transcripts` → 主页 `HomeTranscriptPanel`（§17.12.3）→ `VirtualizedTranscriptView`。
- **录音停止收尾**：任意来源停止 → `RecordingManager` 发 `stopComplete` 事件 → `PostProcessingModel`（§17.9）调 `RecordingStopCoordinator.handleRecordingStop`（保存、导航到 `.meetingDetail(id:, source: .recording)`）。
- **配置同步闭环**：`MeetingDetailContentView` 保存模型配置后**直接** `app.config.applyModelConfig(_:)`（§17.11.2）→ `ConfigModel` 同步（§17.3.3 第 6 条；同进程方法调用，替代原 `emit('model-config-updated')`）。
- **崩溃恢复**：录音中转录段实时写 GRDB + checkpoint（§7/§17.4）→ 主页启动检查（§17.10.2）→ `RecoveryService` 弹恢复对话框。
- **首启引导**：`AppModel.bootstrap()` 查 `OnboardingService.status()`（§17.2.5）决定走 `OnboardingView`（由 `OnboardingModel` §17.7 驱动）还是主应用。
