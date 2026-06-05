## 21. SwiftUI：首启引导·导入·更新·基础组件

本章覆盖 Meetily 的一批「非主工作流」SwiftUI 视图与状态模型：首次启动引导（onboarding）多步流程、音频文件导入对话框与拖拽放置覆盖层、旧版/Homebrew 数据库迁移、崩溃后 transcript 恢复弹窗、应用自更新（Sparkle）、使用分析（analytics）同意 UI，以及一套自定义/原生混合的基础 SwiftUI 组件库。

这些视图被装配在根 App 与根状态模型上（编排关系见 §17）。本章只描述视图本身的职责、对外接口、状态机、与各服务 `async` 方法/`AsyncStream` 事件的呼应；它们依赖的服务（`DatabaseSetup` §3、`IncrementalSaver` §7、`AudioImportService`/`RetranscriptionService` §8、`BuiltInAIService` §13、`AnalyticsService`/`NotificationService` §16、`ParakeetEngine` §10、`WhisperEngine` §9）以及 `OnboardingModel` 完整实现，分别在各章展开，此处给出交互契约。

> 通用约定（架构、并发映射、`@Observable` 状态、GRDB 铁律、Keychain、权限请求 API、Info.plist/entitlements、Sparkle 速查）见 §0–§2 与 §4，本章不重复，引用即可。原 React 层基于 Radix UI（无样式无障碍原语库）+ shadcn/ui + Tailwind 的组件库**整体不复刻**，全部替换为 SwiftUI 原生控件 + 少量自定义视图（见 §21.12）；原 Tauri updater 替换为 **Sparkle**；原浏览器 IndexedDB 崩溃恢复替换为 §7 的 checkpoint 文件恢复。

---

### 21.1 目录结构

Swift 版本章相关视图与状态模型按子目录分组，放在 `MyMeeting/Views/` 与 `MyMeeting/Services/` 下：

```
MyMeeting/
├── Services/
│   ├── OnboardingModel.swift                # 引导状态机（@MainActor @Observable）；§2.2 列在状态模型表
│   ├── ImportDialogModel.swift              # 导入对话框打开入口（@Observable）
│   └── UpdaterController.swift              # Sparkle SPUStandardUpdaterController 封装（§21.9）
├── Views/
│   ├── Onboarding/
│   │   ├── OnboardingView.swift             # 步骤路由器：按 currentStep 渲染对应步骤视图
│   │   ├── OnboardingContainer.swift        # 每步共用外壳（标题/进度条/导航箭头）的 ViewModifier/容器
│   │   ├── Steps/
│   │   │   ├── WelcomeStepView.swift        # 第1步：欢迎/特性介绍
│   │   │   ├── SetupOverviewStepView.swift  # 第2步：安装概览（需下载转录+摘要两个模型）
│   │   │   ├── DownloadProgressStepView.swift # 第3步：下载 Parakeet + Gemma 双进度
│   │   │   └── PermissionsStepView.swift     # 第4步：申请麦克风+系统音频权限（macOS）
│   │   └── Shared/
│   │       ├── ProgressIndicatorView.swift  # 步骤圆点进度条（可点击回跳）
│   │       ├── PermissionRowView.swift      # 单条权限行（图标+状态+Enable 按钮）
│   │       └── StatusDotView.swift          # 小圆点状态指示（idle/checking/success/error）
│   ├── Import/
│   │   ├── ImportAudioDialog.swift          # 导入音频对话框（选文件→配置→进度→完成）
│   │   └── ImportDropOverlay.swift          # 全屏拖拽放置提示覆盖层
│   ├── DatabaseImport/
│   │   ├── LegacyDatabaseImportView.swift   # 旧版数据库手动浏览导入对话框
│   │   └── HomebrewDatabaseDetectorView.swift # Homebrew 安装数据库自动检测内嵌卡片
│   ├── Recovery/
│   │   └── TranscriptRecoveryView.swift     # 崩溃后从 checkpoint 恢复未保存会议的弹窗
│   ├── Update/
│   │   └── UpdateView.swift                 # Sparkle 驱动的更新菜单项/状态（多数 UI 由 Sparkle 自带）
│   ├── About/
│   │   └── AboutView.swift                  # 关于页（版本、特性、手动检查更新、分析开关）
│   ├── Analytics/
│   │   ├── AnalyticsConsentSwitchView.swift # 分析开关 + 用户ID展示 + 隐私链接
│   │   └── AnalyticsDataSheet.swift         # "我们收集什么"透明度模态（关闭分析前展示）
│   ├── PermissionWarningBar.swift           # 主界面权限缺失告警条
│   └── Components/                          # 基础 SwiftUI 组件库（见 §21.12）
└── ...
```

> 与原 React 版的差异：① 没有独立的 `OnboardingContext.tsx`/`ImportDialogContext.tsx`，对应为 `@MainActor @Observable` 的 `OnboardingModel`/`ImportDialogModel`，用 `.environment(_:)` 注入（§17）。② 原 `ConsoleToggle`（开发者控制台显隐）按奠基 §1.8 整体删除——Swift 版用统一 `os.Logger`，无独立控制台窗口。③ 原 `CustomDialog`（包裹 SettingTabs 的设置弹窗壳）在 SwiftUI 里用原生 `Settings{}` Scene + `.sheet`/`Window` 替代，不单独建组件。④ `UpdateDialog`/`UpdateNotification`/`UpdateCheckProvider` 三件套坍缩为 Sparkle 自带 UI + 一个薄 `UpdaterController`（§21.9）。⑤ `ConfirmationModel/confirmation-modal.tsx` 对应 §21.11 的 `ConfirmationDialog`。本章范围内无任何 `_old`/`-old`/废弃文件。

---

### 21.2 引导流程类型定义

引导流程的类型基础（照抄类型形态，标识符英文原样）。原 TypeScript 联合类型 `1 | 2 | 3 | 4` 与字符串字面量联合，映射为 Swift `enum`：

```swift
/// 引导步骤：约束为 1–4，对应「4 步推荐模型」流程。
enum OnboardingStep: Int, CaseIterable, Sendable {
    case welcome = 1        // 第1步：欢迎/特性
    case setupOverview = 2  // 第2步：安装概览
    case downloadProgress = 3 // 第3步：下载模型
    case permissions = 4    // 第4步：权限（仅 macOS；本项目目标即 macOS，始终启用）
}

/// 单项权限四态。
enum PermissionStatus: String, Sendable {
    case checking         // 检查中
    case notDetermined    // 未决定（初始态）— 持久化键名仍写 'not_determined'
    case authorized       // 已授权
    case denied           // 被拒绝
}

/// 引导期三类权限（screenRecording 字段保留但在 4 步流程中不驱动 UI；
/// 注意：Swift 版系统音频走 ScreenCaptureKit，系统音频与屏幕录制本质同一 TCC 权限，见下文）。
struct OnboardingPermissions: Sendable {
    var microphone: PermissionStatus = .notDetermined
    var systemAudio: PermissionStatus = .notDetermined
    var screenRecording: PermissionStatus = .notDetermined
}

/// 状态点视图的四态（§21.4 StatusDotView 用）。
enum StatusDotState: Sendable { case idle, checking, success, error }
```

要点说明：
- `OnboardingStep` 把步骤约束为 1–4，对应「4 步系统推荐模型」流程；`rawValue` 即原 `current_step` 数字，持久化照搬。
- `PermissionStatus` 四态语义：`checking`（检查中）、`notDetermined`（未决定，初始态）、`authorized`（已授权）、`denied`（被拒绝）。持久化/日志里的字符串保持原拼写 `not_determined`。
- `OnboardingPermissions` 含三类权限。当前流程实际只用 `microphone` 与 `systemAudio`（`screenRecording` 保留兼容）。Swift 版的「系统音频」=ScreenCaptureKit 捕获权限（TCC 屏幕录制），见 §5/§21.5。
- 原 `OnboardingContainerProps`/`PermissionRowProps`/`StatusIndicatorProps` 这些 React props 接口，在 SwiftUI 里直接体现为各视图的初始化参数与 `@State`/`@Binding`，不单独定义类型（见 §21.4 各视图签名）。

---

### 21.3 引导状态机（`OnboardingModel` 契约）

引导流程是一个由 `OnboardingModel`（`@MainActor @Observable final class`，§2.2 状态模型表里对应原 `OnboardingContext`）驱动的有限状态机。本节给出对外契约；下游下载/数据库检测/推荐模型分别绑到 §10（`ParakeetEngine`）、§13（`BuiltInAIService`）、§3（`DatabaseSetup`）。

```swift
@MainActor @Observable final class OnboardingModel {
    // —— 步骤 ——
    private(set) var currentStep: OnboardingStep = .welcome

    // —— 转录引擎（Parakeet）——
    var parakeetDownloaded: Bool = false
    var parakeetProgress: Double = 0           // 0...1
    var parakeetProgressInfo = DownloadProgressInfo()   // {percent, downloadedMb, totalMb, speedMbps}

    // —— 摘要模型（Gemma，本地 MLX）——
    var summaryModelDownloaded: Bool = false
    var summaryModelProgress: Double = 0
    var summaryModelProgressInfo = DownloadProgressInfo()
    var selectedSummaryModel: String = "gemma3:1b"   // 默认 'gemma3:1b'，按内存推荐为 'gemma3:4b'

    // —— 数据库 / 后台下载 / 权限 ——
    var databaseExists: Bool = false
    var isBackgroundDownloading: Bool = false
    var permissions = OnboardingPermissions()
    var permissionsSkipped: Bool = false

    // —— 步骤导航（内部 clamp 到 [1,4]）——
    func goToStep(_ step: Int)                 // clamp 到 [1,4]
    func goNext()                              // +1，封顶 4
    func goPrevious()                          // -1，下限 1

    // —— 下载编排 ——
    func startBackgroundDownloads(includeGemma: Bool) async
    func retryParakeetDownload() async
    func completeOnboarding() async throws

    // —— 生命周期 ——
    func onAppear() async                       // 挂载初始化（见下文「挂载时」）
}

/// 下载进度信息（对齐原 { percent, downloadedMb, totalMb, speedMbps }）。
struct DownloadProgressInfo: Sendable {
    var percent: Double = 0
    var downloadedMb: Double = 0
    var totalMb: Double = 0
    var speedMbps: Double = 0
}
```

> 魔法常量（照搬）：
> - `PARAKEET_MODEL = "parakeet-tdt-0.6b-v3-int8"`（转录引擎模型名，对齐 §10）。
> - 摘要模型候选：`selectedSummaryModel` 默认 `'gemma3:1b'`，内存充足时推荐 `'gemma3:4b'`（由 §13 `BuiltInAIService.recommendedModel()` 给出）。
> - Parakeet 优先于 Gemma 下载的延迟 **3000ms**；重试节流 **2000ms**；自动保存防抖 **1000ms**。

状态机关键行为（复刻者须实现的语义）：

- **挂载时（`onAppear()`）**：并行执行三件事——
  1. `loadOnboardingStatus()`：读取持久化进度并据磁盘实际情况校正（见下「不轻信持久化」）。
  2. `checkDatabaseStatus()`：经 §3 `DatabaseSetup.checkFirstLaunch()` 判定是否已有库。
  3. `initializeDatabaseInBackground()`：数据库自动检测/导入（见 §21.6）。
  同时调用 §13 `BuiltInAIService.recommendedModel()` 设置 `selectedSummaryModel`。
  原 React 用 Tauri 命令；Swift 版全部是对各服务 actor 的 `async` 方法调用，用 `async let`/`TaskGroup` 并行。

- **持久化状态结构**：存到 `UserDefaults`（轻量，用 `@AppStorage` 或 `Codable` JSON 落 `UserDefaults`，键 `onboardingStatus`），结构照搬原 `OnboardingStatus`：

```swift
struct OnboardingStatus: Codable, Sendable {
    var version: String                 // 当前写入 "1.0"
    var completed: Bool
    var current_step: Int               // 持久化键名照搬 snake_case
    var model_status: ModelStatus
    var last_updated: String            // ISO 8601
    struct ModelStatus: Codable, Sendable {
        var parakeet: String            // "downloaded" | "not_downloaded"
        var summary: String             // "downloaded" | "not_downloaded"
    }
}
```

  对应原 Rust 命令 `save_onboarding_status_cmd` / `get_onboarding_status` / `reset_onboarding_status_cmd` / `complete_onboarding` → `OnboardingModel` 的 `saveOnboardingStatus()` / `loadOnboardingStatus()` / `resetOnboardingStatus()` / `completeOnboarding()`（§2.1 命令映射）。

- **不轻信持久化（`verifyModelStatus()`）**：加载后实地校验——
  - Parakeet 是否真在磁盘：经 §10 `ParakeetEngine.hasAvailableModels()`（对应原 `parakeet_init` + `parakeet_has_available_models`）。
  - 摘要模型是否存在：经 §13 `BuiltInAIService.availableSummaryModel()`（对应原 `builtin_ai_get_available_summary_model`，返回 `String?`）。
  - 保存的 `current_step` 若 > 4 则 clamp 回 3（下载步）。
  - `completed` 字段被信任（下载在后台继续，不因模型未下完而回退完成态）。

- **防抖自动保存**：`currentStep`/`parakeetDownloaded`/`summaryModelDownloaded`/`completed` 变化时，**1000ms** 防抖后调用 `saveOnboardingStatus()`；但若 `completed == true` 或正在 `completeOnboarding`（用内部 `isCompleting` 标志）则跳过——避免下载完成事件触发的保存覆盖掉「已完成」状态（竞态保护）。Swift 实现：用一个 `Task` + `try await Task.sleep(for: .milliseconds(1000))`，每次变更前 `cancel()` 上一个 Task 实现防抖。

- **下载进度（替换原 Tauri 事件）**：原监听 `parakeet-model-download-progress`/`-complete`/`-error` 与 `builtin-ai-download-progress` 事件。Swift 版改为 `for await` 各引擎暴露的 `AsyncStream<DownloadEvent>`：
  - `ParakeetEngine.downloadProgress(modelName:) -> AsyncThrowingStream<DownloadEvent, Error>`（§10），事件含 `modelName`、`progress`、`downloadedMb`、`totalMb`、`speedMbps`、`status`。只处理 `modelName == PARAKEET_MODEL`。
  - `BuiltInAIService.downloadProgress(model:) -> AsyncThrowingStream<DownloadEvent, Error>`（§13），事件含 `model`、`progress`、`status`。只处理 `model` 等于 `selectedSummaryModel`/`'gemma3:1b'`/`'gemma3:4b'`。
  - 收尾判定：`status == .completed` 或 `progress >= 1.0`（原 `progress >= 100`，Swift 用 0...1 归一）时置对应 `*Downloaded = true`。

- **`startBackgroundDownloads(includeGemma:)`**：
  1. 先发起 Parakeet 下载：`Task { try? await parakeetEngine.downloadModel(PARAKEET_MODEL) }`（不 await，错误记日志）。
  2. 若 `includeGemma == true`，**延迟 3000ms** 再发起摘要模型下载：`Task { try? await Task.sleep(for: .milliseconds(3000)); try? await builtinAI.downloadModel(selectedSummaryModel ?? "gemma3:1b") }`——延迟是为了让 Parakeet 优先占用带宽（魔法常量 3000ms）。
  设 `isBackgroundDownloading = true`。

- **`completeOnboarding()`**：设内部 `isCompleting = true` → 取消待执行的自动保存 Task → 调 §13 `BuiltInAIService.markOnboardingComplete(model: selectedSummaryModel)`（对应原 `complete_onboarding`）→ 写持久化 `completed = true`。失败时重置标志并 `throw`（让 `PermissionsStepView` 处理）。完成后由 `OnboardingModel.completed` 置真，根 App（§17）观察到后切换出引导进入主界面——**替换**原 `window.location.reload()`：SwiftUI 不重载页面，根 App 根据 `onboardingModel.completed`（或 `databaseExists`）条件渲染主视图。

- **`retryParakeetDownload()`**：调 §10 `ParakeetEngine.retryDownload(PARAKEET_MODEL)`（对应原 `parakeet_retry_download`）。

---

### 21.4 引导外壳与共享视图

#### `OnboardingContainer`

每个引导步骤共用的全屏外壳。原 React 用 `fixed inset-0 ... z-50` 全屏遮罩。SwiftUI 版用一个独立 `Window`/`WindowGroup`（或根 App 在引导期只渲染此容器，占满窗口），居中一个 `maxWidth: 640`（对应 `max-w-2xl`）的 `VStack`，分三区：进度条区（可选）、标题/描述区（固定）、内容区（`ScrollView` 可滚动）。

签名形态（对应原 `OnboardingContainerProps`，作为 SwiftUI 视图参数）：

```swift
struct OnboardingContainer<Content: View>: View {
    let title: String
    var description: AnyView? = nil          // 原 description?: React.ReactNode
    var step: Int? = nil
    var totalSteps: Int = 5                   // 默认 5，但各步实际传 4（macOS）
    var stepOffset: Int = 0
    var hideProgress: Bool = false
    var showNavigation: Bool = false
    var canGoNext: Bool = true
    var canGoPrevious: Bool = true
    var onNext: (() -> Void)? = nil
    var onPrevious: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    @Environment(OnboardingModel.self) private var model
    var body: some View { /* 见下 */ }
}
```

行为要点：
- 从 `@Environment(OnboardingModel.self)` 取 `goToStep`/`goPrevious`/`goNext`。
- 导航按钮（`showNavigation == true` 时显示）：左右两个圆形箭头，用 SF Symbols `chevron.left`/`chevron.right`（替代 lucide-react `ChevronLeft`/`ChevronRight`），分别调用 `onPrevious ?? model.goPrevious` 与 `onNext ?? model.goNext`；左按钮在 `step == 1` 时禁用并 `.opacity(0)`（隐隐），右按钮在 `step == totalSteps` 时同理；`canGoPrevious`/`canGoNext` 控制 `.disabled(...)`。
- 进度条：当 `step != nil` 且 `!hideProgress` 时渲染 `ProgressIndicatorView(current: step!, total: totalSteps) { s in model.goToStep(s + stepOffset) }`（`onStepClick(s)` 跳转到 `s + stepOffset`）。
- `totalSteps` 默认 5，但实际各步传 4（macOS 始终是 4 步，因目标平台唯一）。

#### `OnboardingView`（步骤路由器）

替代原 `OnboardingFlow.tsx`。无需检测 isMac（目标即 macOS，始终 4 步）。从 `@Environment(OnboardingModel.self)` 取 `currentStep`，按 `switch` 渲染：

```swift
struct OnboardingView: View {
    @Environment(OnboardingModel.self) private var model
    var body: some View {
        switch model.currentStep {
        case .welcome:          WelcomeStepView()
        case .setupOverview:    SetupOverviewStepView()
        case .downloadProgress: DownloadProgressStepView()
        case .permissions:      PermissionsStepView()   // macOS 始终显示（原非 macOS 跳过此步）
        }
    }
    // .task { await model.onAppear() }  // 挂载初始化
}
```

> 「完成」语义：原 React 各步内部 `completeOnboarding()` + `window.location.reload()`。Swift 版改为各步 `await model.completeOnboarding()`，根 App（§17）观察 `model.completed`/`databaseExists` 切换到主界面，**不重载**。

#### `ProgressIndicatorView`

步骤圆点进度条。参数：`current: Int`、`total: Int`、`onStepClick: ((Int) -> Void)? = nil`。渲染 `total` 个圆形按钮，圆点间用连接线（`Rectangle`/`Divider`）。每个圆点状态：
- 已完成（`step < current`）：绿色填充（对应 `bg-green-600`），显示 SF Symbol `checkmark`，可点击（若提供 `onStepClick`）回跳。
- 当前（`step == current`）：深色填充（`bg-gray-900` → `Color(white: 0.1)`），显示步骤图标。
- 未到达：灰色（`bg-gray-300`），小尺寸步骤图标。

步骤图标数组（魔法映射，lucide-react → SF Symbols）：

```swift
// 原 stepIcons = [Lock, BrainCircuit, Download]
let stepIcons = ["lock.fill", "brain.head.profile", "arrow.down.circle.fill"]
// 分别对应 1.Welcome、2.Setup Overview、3.Download；
// 第 4 步（Permissions）无图标，越界时回退 "checkmark.circle.fill"（原 CheckCircle2）。
```

#### `PermissionRowView`

单条权限行。参数（对应原 `PermissionRowProps`）：

```swift
struct PermissionRowView: View {
    let icon: Image
    let title: String
    let description: String
    let status: PermissionStatus
    var isPending: Bool = false
    let onAction: () -> Void
}
```

三态外观（由 `status` 驱动，照搬原文案）：
- `.authorized`：深边框灰底，右侧绿色 `checkmark.circle.fill` 圆章，描述显示绿色 **"Access Granted"**，不显示按钮。
- `.denied`：红边框红底，描述显示红色 **"Access Denied - Please grant in System Settings"**，按钮变红色（destructive，原 `destructive` 变体）、文案 **"Open Settings"**。
- 其它（含 `.notDetermined`/`.checking`）：白底，显示传入的 `description`，按钮 outline 样式（`.buttonStyle(.bordered)`）、文案 **"Enable"**。

`isPending == true` 时按钮显示旋转的 `ProgressView()`（替代 lucide `Loader2`）+ **"Checking..."** 文案并 `.disabled(true)`。

#### `StatusDotView`

极简状态小圆点。参数：`state: StatusDotState`、`size: ComponentSize = .md`（`.sm/.md/.lg`）。尺寸映射 `sm/md/lg → 8/12/16 pt`（原 `w-2/w-3/w-4` ≈ 0.5/0.75/1rem）；颜色映射：
- `.idle → Color(white: 0.82)`（`bg-neutral-300`）
- `.checking → .yellow` 并 `.opacity` 脉冲动画（原 `bg-yellow-400 animate-pulse`，用 `.symbolEffect`/重复动画）
- `.success → .green`（`bg-green-500`）
- `.error → .red`（`bg-red-500`）

渲染单个 `Circle().frame(width:height:)`。

---

### 21.5 四步引导各步详解

#### Step 1 — `WelcomeStepView`

纯展示页。`OnboardingContainer(hideProgress: true, step: 1, ...)`。标题 **"Welcome to Meetily"**，描述 **"Record. Transcribe. Summarize. All on your device."**。展示三条特性卡（图标 lucide → SF Symbols）：
- `lock.fill`（原 `Lock`）— **"Your data never leaves your device"**
- `sparkles`（原 `Sparkles`）— **"Intelligent summaries & insights"**
- `cpu`（原 `Cpu`）— **"Works offline, no cloud required"**

底部一个 **"Get Started"** 主按钮调用 `model.goNext()`，副文案 **"Takes less than 3 minutes"**。

#### Step 2 — `SetupOverviewStepView`

安装概览，告知用户必须下载转录与摘要两个 AI 模型。`OnboardingContainer(step: 2, totalSteps: 4, ...)`。`.task` 挂载时：
- 调 §13 `BuiltInAIService.recommendedModel()`（对应原 `builtin_ai_get_recommended_model`）取推荐模型，据此设置展示用的模型体积：`'gemma3:4b' → "~2.5 GB"`，否则 `"~806 MB"`。
- （无需检测 isMac；总步数固定 4。）

正文列出两个步骤卡（**Step 1: Download Transcription Engine** / **Step 2: Download Summarization Engine**），后者旁有一个信息提示（SF Symbol `info.circle`，原 lucide `Info`）的 SwiftUI `.help(...)` 或 popover：提示 **"You can also select external AI providers like OpenAI, Claude, or Ollama for summary generation in settings."**。底部 **"Let's Go"** 按钮调用 `model.goNext()`，并附 GitHub 反馈链接 `https://github.com/Zackriya-Solutions/meeting-minutes`（用 `Link(_:destination:)` 或 `NSWorkspace.shared.open(_:)`）。

> 注：本步不发起数据库初始化（该逻辑在 `OnboardingModel.initializeDatabaseInBackground`，见 §21.6）。

#### Step 3 — `DownloadProgressStepView`（核心步骤）

同时下载 Parakeet（转录引擎）与 Gemma（摘要引擎）并展示双进度卡。`OnboardingContainer(step: 3, totalSteps: 4, ...)`。

本地下载状态类型（照搬，含初值魔法常量）：

```swift
enum DownloadStatus: Sendable { case waiting, downloading, completed, error }
struct DownloadState: Sendable {
    var status: DownloadStatus = .waiting
    var progress: Double = 0       // 0...1
    var downloadedMb: Double = 0
    var totalMb: Double            // Parakeet 初值 670，Gemma 初值 806（1b 模型大小）
    var speedMbps: Double = 0
    var error: String? = nil
}
// @State private var parakeetState = DownloadState(totalMb: 670)
// @State private var gemmaState    = DownloadState(totalMb: 806)
```

行为与算法：
- **挂载（`.task`）**：取推荐模型（`BuiltInAIService.recommendedModel()`，同时 `model.selectedSummaryModel = ...`）；用 `@State private var downloadStarted = false` 保证 `startDownloads()` 只执行一次（替代原 `downloadStartedRef`）。同时 `for await` 监听 §10/§13 的下载进度流，把事件映射进 `parakeetState`/`gemmaState`，完成时同步 `model.parakeetDownloaded = true` / `model.summaryModelDownloaded = true`。
- **`startDownloads()`**：若任一模型未下载，分别把对应卡片状态置 `.downloading`，然后调用 `await model.startBackgroundDownloads(includeGemma: true)`（始终下载两者）。
- **重试**：错误卡片显示 **"Try Again"** 按钮。
  - `handleRetryDownload()`（Parakeet）→ `await model.retryParakeetDownload()`（§10 `parakeet_retry_download`）。
  - `handleRetrySummaryDownload()`（Gemma）→ 直接 `await builtinAI.downloadModel(model.selectedSummaryModel)`（内置 AI 无专门重试命令，对应原 `builtin_ai_download_model`）。
  - 两者各用一个节流标志（`retryingParakeet`/`retryingSummary`）加 **2000ms** 节流防止并发重试（用 `Task` + `Task.sleep` 实现）。
- **`handleContinue()`**（点 **"Continue"**）：
  1. 真实可用性纠偏：调 §10 `ParakeetEngine.hasAvailableModels()`（原 `parakeet_init` + `parakeet_has_available_models`）；若实际可用但状态没更新则补置已完成；若实际不可用且当前是 `.error` 态，则弹错误提示并 `return`（阻止继续）。
  2. 若下载未全部完成，弹一个非阻断信息提示 **"Downloads will continue in the background"**（原 `toast.info`，duration 5000ms；SwiftUI 用一个临时 banner/`.alert` 或自定义 toast）。
  3. `model.goNext()`（进入权限步）。（原非 macOS 会直接 `completeOnboarding()` + reload；Swift 版目标即 macOS，始终进入权限步。）
- **门禁**：Continue 按钮在 `!model.parakeetDownloaded || model.isCompleting` 时 `.disabled(true)`（即「必须先下完转录引擎才能进入主应用」，摘要可后台继续）。当 Parakeet 已完成但摘要未完成时，用 SwiftUI 动画（`.transition`/`withAnimation`，替代 framer-motion）展示一条 **"You can continue while this finishes"** 提示卡。
- **进度卡 UI**：图标圆 + 标题 + 体积（Parakeet 固定 **"~670 MB"**；Gemma 据推荐模型 **"~2.5 GB"** 或 **"~806 MB"**），右侧按状态显示 **Waiting** / 旋转 `ProgressView()` / 绿色 `checkmark` / 红色 **"Failed"**；下方 `ProgressView(value:total:)`（渐变进度条）+ **"X MB / Y MB"** + 速度 + 百分比。

#### Step 4 — `PermissionsStepView`（macOS）

申请麦克风与系统音频权限。`OnboardingContainer(step: 4, hideProgress: true, showNavigation: allPermissionsGranted, canGoNext: allPermissionsGranted, ...)`。从 `@Environment(OnboardingModel.self)` 取 `permissions`/`completeOnboarding`，并通过 `model.setPermissionStatus(_:_:)`/`model.permissionsSkipped` 更新。

两条 `PermissionRowView`（权限 API 见 §2.5）：
- **麦克风**（`handleMicrophoneAction`）：
  - 若当前已 `.denied` → 打开系统设置：`NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)`（替代原 `invoke('open_system_settings')`，失败 fallback 弹提示）。
  - 否则请求授权：`let granted = await AVCaptureDevice.requestAccess(for: .audio)`（替代原 `trigger_microphone_permission`），按返回真假置 `.authorized`/`.denied`。
- **系统音频**（`handleSystemAudioAction`）：
  - 若 `.denied` → 同样打开系统设置，pane 用 `Privacy_ScreenCapture`（Swift 版系统音频走 ScreenCaptureKit，对应屏幕录制 TCC 权限）。
  - 否则请求授权：触发 ScreenCaptureKit 权限——`CGRequestScreenCaptureAccess()`（或探针 `SCShareableContent.current`，无权限抛错），再做一次短捕获验证不是恒静音（对应原 Rust「创建 Core Audio tap 录一小段验证非静音」的语义，§5）。`granted && 非静音 → .authorized`，否则 `.denied`。

底部按钮：
- **"Finish Setup"**（`handleFinish`）：`try await model.completeOnboarding()` → 根 App 观察 `completed` 切换主界面（替代 `window.location.reload()`）；仅在 `allPermissionsGranted`（麦克风与系统音频均 `.authorized`）时可点。
- **"I'll do this later"**（`handleSkip`）：`model.permissionsSkipped = true` 后走 `handleFinish`（允许跳过权限直接完成）。
- 未全部授权时显示提示 **"Recording won't work without permissions. You can grant them later in settings."**

> `checkPermissions()` 仅打印当前权限状态日志（`os.Logger`），**不**根据设备可用性自动设置权限——权限只能由用户点 Enable 显式触发后才被设置（避免误判已授权）。

---

### 21.6 数据库导入与迁移

Meetily 早期为 Python 后端版本，数据库文件可能遗留在旧位置。Swift 版在首启时自动检测并迁移历史数据（会议、transcript、摘要）。所有命令绑到 §3 `DatabaseSetup`。迁移有两条路径：**自动**（在 `OnboardingModel` 内静默进行）与**手动**（`LegacyDatabaseImportView` 对话框）。

> 命令映射（原 Tauri → §3 `DatabaseSetup` 方法）：`check_first_launch → checkFirstLaunch()`、`select_legacy_database_path → selectLegacyDatabasePath()`（用 `NSOpenPanel`，非沙盒无需 security-scoped）、`detect_legacy_database → detectLegacyDatabase(at:)`、`check_default_legacy_database → checkDefaultLegacyDatabase()`、`check_homebrew_database → checkHomebrewDatabase(path:)`、`import_and_initialize_database → importAndInitialize(legacyDbPath:)`、`initialize_fresh_database → initializeFresh()`、`get_database_directory → databaseDirectory()`、`open_database_folder → openDatabaseFolder()`（`NSWorkspace`）。旧库导入实现见 §3（同 schema 早期版用文件拷贝 + `migrator.migrate`；异 schema 用 `ATTACH DATABASE` + `INSERT OR IGNORE INTO ... SELECT ...`）。

#### 自动检测（`OnboardingModel.initializeDatabaseInBackground` / `performAutoDetection`）

挂载时静默执行（伪代码，目标即 macOS，无跨平台分支）：

```
isFirstLaunch = await dbSetup.checkFirstLaunch()
if !isFirstLaunch {            // 已有数据库
    databaseExists = true; return
}
// 首启 → 尝试自动检测旧库
performAutoDetection():
    homebrewDbPath = "/usr/local/var/meetily/meeting_minutes.db"
    if let check = await dbSetup.checkHomebrewDatabase(path: homebrewDbPath),  // → {exists, size}? 
       check.exists {
        try? await dbSetup.importAndInitialize(legacyDbPath: homebrewDbPath)
        databaseExists = true; return
    }
    if let legacyPath = await dbSetup.checkDefaultLegacyDatabase() {           // → String?
        try? await dbSetup.importAndInitialize(legacyDbPath: legacyPath)
        databaseExists = true; return
    }
    // 啥都没找到 → 全新初始化
    try? await dbSetup.initializeFresh()
    databaseExists = true
```

数据库初始化失败不阻断引导（仅记 `os.Logger`）。

> 注：原自动检测里 homebrew 路径在 mac 分支用 `/usr/local/var/...`（Intel）；完整双路径见下面 `HomebrewDatabaseDetectorView` 的 `HOMEBREW_PATHS`（含 Apple Silicon `/opt/homebrew/...`）。自动检测这条快路径沿用原文用 `/usr/local/var/...` 探一次，检测卡片再覆盖两路径。

#### `HomebrewDatabaseDetectorView`

内嵌在 `LegacyDatabaseImportView` 顶部的自动检测卡片。参数：`onImportSuccess: () -> Void`、`onDecline: () -> Void`。

`.task` 挂载时遍历 Homebrew 两个候选路径（魔法常量，按芯片架构不同）：

```swift
let HOMEBREW_PATHS = [
    "/opt/homebrew/var/meetily/meeting_minutes.db",  // Apple Silicon (M1/M2/M3)
    "/usr/local/var/meetily/meeting_minutes.db",     // Intel Macs
]
```

对每个路径调 `dbSetup.checkHomebrewDatabase(path:)`（返回 `(exists: Bool, size: Int)?`），找到第一个 `exists && size > 0` 的即停。检测中（`@State isChecking`）、未找到、或已被用户驳回（`@State isDismissed`）时该视图渲染 `EmptyView()`（不占位）。

找到时渲染蓝色提示卡，展示检测到的路径与文件大小（`formatFileSize`：B/KB/MB，见 §21.12 工具），含两个按钮：
- **"Yes, Import"**（`handleYes`）：`try await dbSetup.importAndInitialize(legacyDbPath: detectedPath)` → 成功提示 → 回调 `onImportSuccess()`，由根 App 重新装配 DB 并进入主界面（替代原 `window.location.reload()`）。
- **"No, Browse Manually"**（`handleNo`）：`isDismissed = true` 并回调 `onDecline()`（隐藏卡片，让用户走手动浏览）。

#### `LegacyDatabaseImportView`

手动数据库迁移对话框。用 SwiftUI `.sheet`（禁止点外部关闭/Esc 关闭：`.interactiveDismissDisabled(true)`，替代原 Radix Dialog 的 `onPointerDownOutside` preventDefault + `onOpenChange={() => {}}`）。参数：`isOpen: Binding<Bool>`、`onComplete: () -> Void`。

本地状态机（照搬）：

```swift
enum ImportState: Sendable { case idle, selecting, detecting, importing, success, error }
// @State private var importState: ImportState = .idle
```

流程：
1. 顶部嵌 `HomebrewDatabaseDetectorView(onImportSuccess: onComplete, onDecline: { ... })`。
2. **"Browse for Database"**（`handleBrowse`）：`await dbSetup.selectLegacyDatabasePath()`（`NSOpenPanel` 文件选择器，返回路径或 `nil`）→ `await dbSetup.detectLegacyDatabase(at: selectedPath)`（在所选位置查找 db 文件，返回 db 路径或 `nil`）。找到则存 `detectedPath` 并显示绿色 **"Database found!"**；找不到则报错 **"No database found …（请选 Meetily 文件夹、backend 文件夹或 db 文件本身）"**，3 秒后回 `.idle`。
3. **"Import Database"**（`handleImport`，仅当 `detectedPath != nil` 且 `.idle` 时可点）：`try await dbSetup.importAndInitialize(legacyDbPath: detectedPath)` → 成功提示 → 回调 `onComplete()`（根 App 重装 DB 进入主界面）。
4. **"Start Fresh (No Import)"**（`handleStartFresh`）：`try await dbSetup.initializeFresh()` → 成功提示 → 回调 `onComplete()`。

> 装配现状（照搬原文）：本视图作为手动迁移入口存在，首启迁移默认走上面的自动路径；复刻时一并实现，调用相同的 `DatabaseSetup` 方法集。

---

### 21.7 崩溃恢复（`Recovery/`）

#### 设计背景（IndexedDB → checkpoint）

原 React 版录音过程中把 transcript 实时写入浏览器 IndexedDB（库名 `MeetilyRecoveryDB`），崩溃后下次启动从中恢复未保存到 SQLite 的会议。**Swift 版没有 IndexedDB**：等价能力由 §7 的 `IncrementalSaver`（增量保存/checkpoint）提供——录音期间 transcript 段与音频块定期写入 checkpoint 文件（落在录音会议文件夹下），崩溃后从 checkpoint 恢复未落 GRDB 的会议。

> 命令映射（原 Rust → §7 `IncrementalSaver`）：`has_audio_checkpoints → hasCheckpoints()`、`recover_audio_from_checkpoints → recoverFromCheckpoints()`、`cleanup_checkpoints → cleanupCheckpoints(meetingId:)`。原前端 `useTranscriptRecovery` hook + `indexedDBService` → §7 `IncrementalSaver` + 一个 `@MainActor @Observable` 的 `RecoveryModel`（暴露 `recoverableMeetings`/`recover(_:)`/`delete(_:)`/`loadPreview(_:)`）。

涉及的两个数据结构（语义照搬原 `MeetingMetadata`/`StoredTranscript`，键名保留 snake_case 兼容 checkpoint 序列化；字段类型映射到 Swift）：

```swift
struct RecoverableMeetingMetadata: Codable, Identifiable, Sendable {
    var meetingId: String        // 主键："meeting-{timestamp}"
    var title: String
    var startTime: Double         // Unix 毫秒时间戳
    var lastUpdated: Double       // Unix 毫秒时间戳
    var transcriptCount: Int
    var savedToSQLite: Bool        // 是否已落库
    var folderPath: String?        // 录音文件夹路径
    var id: String { meetingId }
}

struct StoredTranscript: Codable, Sendable {
    var id: Int?                   // 自增/序号
    var meetingId: String          // 关联会议
    var text: String
    var timestamp: String          // ISO 8601
    var confidence: Double         // 转录置信度
    var sequenceId: Int            // 排序序号
    var storedAt: Double           // 保存时 Unix 时间戳
    var audio_start_time: Double?  // 相对录音起点的秒（键名照搬）
    var audio_end_time: Double?
    var duration: Double?
    // 原 [key: string]: any 额外字段 → 用一个 var extra: [String: AnyCodable]? 兜底（或省略，非基线必需）
}
```

#### `TranscriptRecoveryView`

恢复弹窗（左侧会议列表 + 右侧预览）。用 `.sheet`，尺寸 `maxWidth: 896, minHeight: 80%`（对应 `max-w-4xl h-[80vh]`）。参数：

```swift
struct TranscriptRecoveryView: View {
    @Binding var isOpen: Bool
    let recoverableMeetings: [RecoverableMeetingMetadata]
    let onClose: () -> Void
    let onRecover: (String) async throws -> Void        // 恢复指定 meetingId
    let onDelete: (String) async throws -> Void
    let onLoadPreview: (String) async throws -> [StoredTranscript]
}
```

行为（照搬）：
- 打开时重置选择；若有可恢复会议则自动选中第一条（`handleMeetingSelect`）。
- `handleMeetingSelect(id)`：调 `onLoadPreview(id)`，**只取前 10 条**做预览（`Array(transcripts.prefix(10))`）。
- 左栏每条会议：标题、相对更新时间（用 `RelativeDateTimeFormatter`，替代 `date-fns` 的 `formatDistanceToNow`）、transcript 条数；右上角图标——有 `folderPath` 显示绿色 **"Audio available"**，否则黄色 **"No audio"**。
- 右栏预览：会议起始时间、条数、音频可用性，下方逐条 transcript。时间戳格式化兼容三种情况：合法 `timestamp` → 本地时间；非法但有 `audio_start_time` → `mm:ss`；都没有 → `"--:--"`。超过 10 条时显示 **"... and N more"**。
- 底部按钮：**Cancel**（`onClose`）、**Delete**（`handleDelete`，先用 `.confirmationDialog`/`.alert` 二次确认，替代 `window.confirm`，再 `try await onDelete`）、**Recover**（`handleRecover`，调 `try await onRecover` 成功后 `onClose`）。各按钮在 recovering/deleting 时 `.disabled(true)` 并显示 `ProgressView()` 旋转。

#### 装配

在根 App / 主界面（§17）通过 `RecoveryModel` 拿到 `recoverableMeetings`、`recover`、`delete`、`loadPreview`，当 `recoverableMeetings.count > 0` 时 `.sheet(isPresented:)` 打开 `TranscriptRecoveryView` 并接线到上述参数。恢复成功后调 §7 `IncrementalSaver.cleanupCheckpoints(meetingId:)` 清理。

---

### 21.8 音频文件导入

导入是 Beta 特性（feature flag `betaFeatures.importAndRetranscribe`），把已有音频文件导入为一场新会议并重新转录。本节描述 UI 层与装配；导入执行（解码/转码/转录）绑到 §8 `AudioImportService` + `RetranscriptionService`。

> 命令映射（原 Tauri → §8）：`select_and_validate_audio_command → AudioImportService.selectAndValidate()`、`validate_audio_file_command → validate(url:)`、`start_import_audio_command → startImport(...)`、`cancel_import_command → cancelImport()`、`is_import_in_progress_command → var isImporting`。原 `useImportAudio` hook → `@MainActor @Observable` 的 `ImportAudioModel`（暴露 `status`/`fileInfo`/`progress`/`error`/`isProcessing`/`selectFile()`/`validateFile(_:)`/`startImport(...)`/`cancelImport()`/`reset()`）；原 `useTranscriptionModels` → §9 `TranscriptionService.availableModels(for:)`。

#### `ImportDialogModel`

提供「从任意子视图打开导入对话框」的入口（替代原 `ImportDialogContext`）。

```swift
@MainActor @Observable final class ImportDialogModel {
    var isPresented = false
    var preselectedFile: String? = nil
    func openImportDialog(filePath: String? = nil) {
        guard BetaFeatures.shared.importAndRetranscribe else {
            // 未开启 → 提示 "Beta feature disabled"（去 Settings > Beta 开启）并 return
            return
        }
        preselectedFile = filePath
        isPresented = true
    }
}
```

`openImportDialog` 先检查 `betaFeatures.importAndRetranscribe`，未开启则弹错误提示并 return，否则置 `preselectedFile` + `isPresented = true`。

#### `ImportDropOverlay`

全屏拖拽放置提示覆盖层。参数：`visible: Bool`。`visible == false` 时渲染 `EmptyView()`。可见时渲染半透明黑底毛玻璃遮罩（`.allowsHitTesting(false)`，不拦截事件，替代 `pointer-events-none`）+ 居中虚线框（`RoundedRectangle().strokeBorder(style: StrokeStyle(dash: [...]))`）+ `arrow.up.circle`（原 lucide `Upload`）+ **"Drop audio file to import"** + 支持格式列表（`audioFormatsDisplayList()`）。

支持的音频扩展名（照搬，须与 §8 解码层一致）：

```swift
let AUDIO_EXTENSIONS = [
    "mp4", "m4a", "wav", "mp3", "flac", "ogg", "aac", "mkv", "webm", "wma"
]
// 显示名："MP4, M4A, WAV, MP3, FLAC, OGG, AAC, MKV, WebM, WMA"
```

> Swift 版用 `AVAudioFile` / `AVAssetReader` 解码（§8）；`AVFoundation` 对部分容器（如 `ogg`/`webm`/`wma`）支持有限，§8 标注哪些实际可解、哪些需提示不支持——但扩展名清单照搬以保持 UI 一致。

拖拽接入：SwiftUI 用根视图 `.onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in ... }`（替代原 Tauri 原生事件 `tauri://drag-enter`/`drag-leave`/`drag-drop`）。`$isTargeted` 驱动 `ImportDropOverlay.visible`。drop 回调里用 `loadBetaFeatures()` 直读 flag、用 `isAudioExtension(_:)` 找首个音频文件，命中则 `importDialogModel.openImportDialog(filePath:)`，否则提示支持的格式。引导期间（`onboardingModel.completed == false`）不处理拖拽。

#### `ImportAudioDialog`

导入主对话框。参数：

```swift
struct ImportAudioDialog: View {
    @Binding var isPresented: Bool
    var preselectedFile: String? = nil    // 拖拽路径预填
    var onComplete: (() -> Void)? = nil
}
```

数据流：用 `@State private var importModel = ImportAudioModel(...)` 拿到导入状态机（`status`/`fileInfo`/`progress`/`error`/`isProcessing` + 方法，类型见 §8）；从 §9 取可选转录模型列表（`availableModels`/`selectedModelKey`）；从 `ConfigModel`（§17）取 `selectedLanguage`/`transcriptModelConfig`；从 `SidebarModel`（§20）取 `refetchMeetings()`。

完成回调 `handleImportComplete(result)`：成功提示（显示 `result.segmentsCount`）→ `refetchMeetings()` → `onComplete?()` → 关对话框 → 导航到会议详情 `meeting-details?id=result.meetingId`（SwiftUI 用 `NavigationPath`/选中态切换，替代 `router.push`）。

UI 流程（多态由 `isProcessing`/`error`/`status` 决定标题与内容）：
1. **初始化时机**：仅当对话框从「关→开」跳变时（用 `@State private var prevPresented` 判定，替代 `prevOpenRef`）才重置内部状态、`fetchModels()`、并对 `preselectedFile` 调 `validateFile(_:)`——避免对话框已开时 config 变化触发误重置（用 `.onChange(of: isPresented)`）。
2. **选文件**：无 `fileInfo` 时显示虚线框 + **"Select Audio File"** 按钮（`selectFile()` → §8 `selectAndValidate()`，内部用 `NSOpenPanel` 限定 `AUDIO_EXTENSIONS`）；有则显示文件卡（文件名、时长 `formatDuration`、大小 `formatFileSize`、格式）+ 可编辑标题（`TextField`）+ **"Choose Different File"**。
3. **Advanced Options（可折叠 `DisclosureGroup`）**：语言选择器（`Picker`，选项来自 §17 `LANGUAGES` 常量）+ 模型选择器（`availableModels`，选项 key 为 `"\(provider):\(name)"`）。若选中模型 `provider == "parakeet"`，则禁用语言选择并强制 `selectedLang = "auto"`（Parakeet 不支持指定语言，始终自动检测，对齐 §10）。
4. **导入**：`handleStartImport` 调 `await importModel.startImport(path: fileInfo.path, title: title.isEmpty ? fileInfo.filename : title, language: lang, modelName: selectedModel?.name, provider: selectedModel?.provider)`（Parakeet 时语言传 `nil`）。
5. **进度态**：显示蓝色 `ProgressView(value:)` + `progress.stage` + 百分比 + `progress.message`。处理中禁止关闭：`.interactiveDismissDisabled(importModel.isProcessing)`；**"Cancel"** 调 `importModel.cancelImport()`（§8 内部 `Task.cancel()`）。
6. **错误态**：红框显示错误，**"Try Again"** 调 `importModel.reset()`。

#### 装配（§17 根 App）

- `ImportDropOverlay` 与 `ImportAudioDialog`（仅在 `betaFeatures.importAndRetranscribe` 开启时挂载，对应原 `ConditionalImportDialog`）由 `ImportDialogModel` 经 `.environment(_:)` 注入后，在根视图用 `.sheet(isPresented: $importDialogModel.isPresented)` 呈现。
- SwiftUI 视图天然稳定身份，无需原文「`ConditionalImportDialog` 提到模块级以稳定引用」的技巧（那是 React 重渲染特有问题）；但仍要用 `.onChange(of:)` 守住「仅开→关跳变才重置」语义。

---

### 21.9 自动更新（Sparkle）

原 Tauri updater（minisign 公钥 + GitHub `latest.json`）**整体替换为 Sparkle**（`sparkle-project/Sparkle` v2.9.2，EdDSA 签名 + appcast.xml）。Sparkle 自带「有更新→弹窗→下载→进度→安装→重启」全套 UI，因此原 React 的 `UpdateDialog`/`UpdateNotification`/`UpdateCheckProvider`/`updateService`/`useUpdateCheck` 五件套坍缩为一个薄封装 + 菜单项。配置见 §2.5（Info.plist `SUFeedURL`/`SUPublicEDKey`/`SUEnableAutomaticChecks`）。

#### `UpdaterController`

```swift
import Sparkle
@MainActor final class UpdaterController {
    let controller: SPUStandardUpdaterController
    init() {
        // startingUpdater: true → 启动即按 SUEnableAutomaticChecks/SUScheduledCheckInterval 自动后台检查
        controller = SPUStandardUpdaterController(startingUpdater: true,
                                                  updaterDelegate: nil,
                                                  userDriverDelegate: nil)
    }
    var updater: SPUUpdater { controller.updater }
    func checkForUpdates() { updater.checkForUpdates() }                 // 手动检查（弹 Sparkle UI）
    var canCheckForUpdates: Bool { updater.canCheckForUpdates }
    var automaticallyChecksForUpdates: Bool {                            // 绑「自动检查」开关
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }
    var lastUpdateCheckDate: Date? { updater.lastUpdateCheckDate }
}
```

- **检查间隔**：Sparkle 用 `SUScheduledCheckInterval`（Info.plist，秒）调度后台检查，替代原 `CHECK_INTERVAL_MS = 24*60*60*1000`（24h），值设 `86400`。手动检查无节流。
- **更新清单**：原 `latest.json`（GitHub Releases latest）→ Sparkle **appcast.xml**（`SUFeedURL` 指向托管地址；CI 用 Sparkle `generate_appcast` 工具产出 + EdDSA 签名，见 §2 分发/CI）。
- 原 `UpdateInfo`/`UpdateProgress` 这些类型不再需要（Sparkle `SPUUpdater` + 内置 `SPUStandardUserDriver` 管理整个流程与进度 UI）。

#### 菜单项装配（§17）

在 App 的菜单命令里加「检查更新…」（替代原系统托盘菜单的 `check-updates-from-tray` 自定义事件）：

```swift
// @main struct MyMeetingApp: App 的 .commands 内：
CommandGroup(after: .appInfo) {
    Button("Check for Updates…") { updaterController.checkForUpdates() }
        .disabled(!updaterController.canCheckForUpdates)
}
```

- **有更新通知**：Sparkle 自动在发现更新时弹标准对话框，无需原 `showUpdateNotification` toast + `setUpdateDialogCallback` 全局回调机制。
- **下载/安装/重启**：Sparkle 内置进度 UI 与 `relaunch`，替代原 `update.downloadAndInstall` + `relaunch()`。
- `MenuBarExtra`（§17 菜单栏）也可放一个「Check for Updates…」项，同样调 `updaterController.checkForUpdates()`。

---

### 21.10 使用分析（analytics）UI

分析仅采集匿名使用数据，默认开启（opt-out 模式），由 §16 `AnalyticsService`（PostHog 风格）实现。开关持久化在 `UserDefaults`（键 `analyticsOptedIn`，默认 `true`；替代原 Tauri store 文件 `analytics.json`）。本节只给同意/透明度 UI，埋点逻辑与全部 `track_*` 事件见 §16。

> 命令映射（原 Tauri → §16 `AnalyticsService`）：`init_analytics → init()`、`disable_analytics → disable()`、`is_analytics_enabled → var isEnabled`、`track_analytics_enabled/disabled → trackAnalyticsEnabled()/Disabled()`、`track_analytics_transparency_viewed → trackTransparencyViewed()`、`identify_user → identify(_:_:)`、`open_external_url → NSWorkspace.shared.open(_:)`。原前端 `AnalyticsProvider` 初始化序列（取持久 userId → `init()` → 存设备信息 → 设首启日期 → `identify` → 启 session + `trackSessionStarted` → `checkAndTrackFirstLaunch`/`trackAppStarted`/`checkAndTrackDailyUsage` → 退出 `trackSessionEnded`+`cleanup`）整体移入 §16 `AnalyticsService.start()`，由根 App `.task` 在选入时调用；退出清理用 SwiftUI `.onChange`/`NSApplication` 终止通知（替代 `beforeunload`）。

#### `AnalyticsConsentSwitchView`

分析开关 UI。从 §16 `AnalyticsService`（经 `.environment` 注入）取开关状态 `isOptedIn`。

- 开启时加载并展示用户 ID（`AnalyticsService.persistentUserId`），提供 **"Copy"** 按钮（写 `NSPasteboard.general` + `analyticsService.track("user_id_copied", ...)`）。
- `handleToggle(enabled)`：
  - 若用户想**关闭** → 先弹 `AnalyticsDataSheet`（并 `analyticsService.trackTransparencyViewed()`），等模态确认。
  - 若**开启** → 立即 `performToggle(true)`。
- `performToggle(enabled)`：乐观更新 UI → 写 `UserDefaults["analyticsOptedIn"]` → 开启则完整初始化（`analyticsService.start()`）+ `trackAnalyticsEnabled()`；关闭则先 `trackAnalyticsDisabled()` 再 `analyticsService.disable()`。出错回滚。
- **隐私链接** 按钮：`NSWorkspace.shared.open(URL(string: "https://github.com/Zackriya-Solutions/meeting-minutes/blob/main/PRIVACY_POLICY.md")!)`。
- 关闭确认走 `AnalyticsDataSheet` 的 `onConfirmDisable`/`onClose`。

控件用 SwiftUI 原生 `Toggle`（替代 Radix `Switch`）。

#### `AnalyticsDataSheet`

关闭分析前的「透明度」模态。参数：`isPresented: Binding<Bool>`、`onConfirmDisable: () -> Void`。用 `.sheet`。展示五类采集内容（模型偏好、匿名会议指标、设备类型而非名称、应用使用模式、平台信息）、不采集清单、以及一段示例事件 JSON（仅展示用途，照抄）：

```json
{
  "event": "meeting_ended",
  "app_version": "0.3.0",
  "transcription_provider": "parakeet",
  "transcription_model": "parakeet-tdt-0.6b-v3-int8",
  "summary_provider": "ollama",
  "summary_model": "llama3.2:latest",
  "total_duration_seconds": "125.5",
  "microphone_device_type": "Wired",
  "system_audio_device_type": "Bluetooth",
  "chunks_processed": "150",
  "had_fatal_error": "false"
}
```

底部两个按钮：**"Keep Analytics Enabled"**（关闭 sheet）与红色 **"Confirm: Disable Analytics"**（`onConfirmDisable`）。

---

### 21.11 其它杂项视图

#### `AboutView`

关于页（设置内一个 tab，可滚动，`minHeight: 80%` 对应 `h-[80vh]`）。`.task` 挂载时取当前版本（`Bundle.main.infoDictionary?["CFBundleShortVersionString"]`，默认 `"0.3.0"`，替代原 Tauri `getVersion()`）。功能：
- **"Check for Updates"** 按钮：`updaterController.checkForUpdates()`（Sparkle 接管后续弹窗/无更新提示，替代原 `updateService.checkForUpdates(true)` + 手搓 `UpdateDialog`/"You are running the latest version" toast）。
- 特性网格（**Privacy-first** / **Use Any Model** / **Cost-Smart** / **Works everywhere**）、**"Coming soon"** 卡、CTA **"Chat with the Zackriya team"**（`NSWorkspace.shared.open(URL(string: "https://meetily.zackriya.com/#about")!)`，替代 `invoke('open_external_url')`）。
- 底部嵌 `AnalyticsConsentSwitchView`。

> 原 `ConsoleToggle`（开发者控制台显隐，调 `show/hide/toggle_console`）按奠基 §1.8 **删除**——Swift 版统一 `os.Logger`，无独立控制台窗口，About 页不含此开关。

#### `PermissionWarningBar`

主界面顶部权限缺失告警条（区别于引导期的 `PermissionsStepView`）。参数：`hasMicrophone: Bool`、`hasSystemAudio: Bool`、`onRecheck: () async -> Void`、`isRechecking: Bool = false`。两权限齐全时返回 `EmptyView()`。否则用一个琥珀色 destructive 告警条（替代 Radix `ui/alert` destructive 变体）展示缺失项标题（按缺失组合显示 **"Permissions Required"** / **"Microphone Permission Required"** / **"System Audio Permission Required"**）与说明清单。

按钮（macOS 专属，本项目目标即 macOS，始终显示；用 `x-apple.systempreferences:` URL 替代原 `invoke('open_system_settings', {preferencePane})`）：
- **"Open Microphone Settings"**：`NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)`。
- **"Open Screen Recording Settings"**：`...?Privacy_ScreenCapture`（系统音频走 ScreenCaptureKit）。
- **"Recheck"**：调 `onRecheck`（`isRechecking` 时旋转 `arrow.clockwise`（原 `RefreshCw`）并 `.disabled(true)`）。

macOS 系统音频缺失时给出操作指引——Swift 版主路径是 ScreenCaptureKit（只需授予「屏幕录制」权限即可拿系统音频），**不再需要原文的 BlackHole 2ch 虚拟设备 + Audio MIDI Setup 方案**（那是 Core Audio process tap 备选后端才可能涉及，见 §5）。指引文案据此简化为「请在系统设置 > 隐私与安全性 > 屏幕录制中授予 Meetily 权限」。

> 原 `useIsLinux()` 跨平台分支删除（目标唯一 macOS）。

#### `ConfirmationDialog`（通用删除确认）

对应原 `ConfirmationModel/confirmation-modal.tsx`（导出名 `ConfirmationModal`，目录拼写少了 a；Swift 版直接命名 `ConfirmationDialog`）。参数：`isPresented: Binding<Bool>`、`text: String`、`onConfirm: () -> Void`、`onCancel: () -> Void`。用 SwiftUI 原生 `.confirmationDialog(...)` 或 `.alert(...)`。固定标题 **"Confirm Delete"**，正文显示 `text`，两个按钮：**Cancel**（`onCancel`，`role: .cancel`）与红色 **Delete**（`onConfirm`，`role: .destructive`）。

> Swift 版可直接用系统 `.alert("Confirm Delete", isPresented:) { Button("Delete", role: .destructive){...}; Button("Cancel", role: .cancel){...} } message: { Text(text) }`，无需自定义模态视图。

#### 原 `CustomDialog`（设置弹窗壳）

原 `CustomDialog.tsx`（`DialogTrigger asChild` 包裹触发组件 + `VisuallyHidden` 标题 + 渲染传入 `dialogContent`）在 SwiftUI 里**不单独建组件**：设置面板（§19 `SettingTabs` 对应视图）用原生 `Settings{}` Scene 或 `.sheet`/`Window` 直接呈现；无障碍标题用 `.accessibilityLabel(...)` 替代 `VisuallyHidden`。此处仅记录映射，不实现独立壳组件。

---

### 21.12 基础 SwiftUI 组件库（`Views/Components/*`）

原 React 版整套基础组件采用 **shadcn/ui 风格**（Radix UI 无样式原语 + Tailwind + CVA 变体 + `cn()` 类名合并 + `forwardRef`）。**Swift 版整体不复刻这套体系**——SwiftUI 自带等价原生控件，无需 Radix 的无障碍原语（SwiftUI 控件天生无障碍），无需 Tailwind/CVA/`cn()`。下表给出原组件 → SwiftUI 原生/自定义等价物的映射；**删除** `cmdk`（command palette）、`react-hook-form`（form）、`class-variance-authority`、`clsx`/`tailwind-merge` 等前端依赖，对应能力用 SwiftUI 原生实现或省略（本项目无 command palette 业务需求）。

| 原组件 | SwiftUI 等价 | 说明 |
|---|---|---|
| `accordion` | `DisclosureGroup` | 可折叠区块；Import 对话框 Advanced Options 用 |
| `alert` | 自定义 `BannerView`（圆角卡片 + 图标 + 文案）含 `destructive` 变体 | 告警条；`PermissionWarningBar` 用 |
| `button` / `button-group` | `Button` + `.buttonStyle`/`.controlSize`；组合用 `HStack` | 变体 default/destructive/outline/… → `.bordered`/`.borderedProminent` + `.tint(.red)`；尺寸 → `.controlSize(.small/.large)` |
| `command` / `command-dialog` | **删除**（无 command palette 需求） | 如需可搜索列表用 `List` + `.searchable` |
| `dialog` | `.sheet` / `.alert` / `Window` | 模态对话框；本章多处复用；禁止外部关闭用 `.interactiveDismissDisabled(true)` |
| `dropdown-menu` | `Menu` / `.contextMenu` | 下拉菜单；含 checkbox/radio item 用 `Toggle`/`Picker` in `Menu` |
| `form` | 原生 `Form` + `@State`/`@Binding` 校验 | 删 react-hook-form；SwiftUI `Form` + 手写校验 |
| `input` | `TextField` | 文本输入 |
| `input-group` | `HStack { Image/Text; TextField }` + 边框修饰 | 带前后缀输入组合 |
| `label` | `Text` / `LabeledContent` / Form row label | 表单标签 |
| `popover` | `.popover(isPresented:)` | 浮层气泡 |
| `progress` | `ProgressView(value:total:)` | 进度条；下载进度用 |
| `scroll-area` | `ScrollView` | 自定义滚动区；恢复弹窗/预览用 |
| `select` | `Picker`（`.menu`/`.segmented` 样式） | 下拉选择；语言/模型选择器用 |
| `separator` | `Divider` | 分隔线 |
| `sheet` | `.sheet` + `presentationDetents`，或侧滑用自定义 `transition(.move(edge:))` | 侧滑抽屉（原基于 Dialog） |
| `switch` | `Toggle` | 开关；分析开关用（原控制台开关已删） |
| `tabs` | `TabView` / 自定义分段 | 选项卡 |
| `textarea` | `TextEditor` | 多行输入 |
| `tooltip` | `.help(_:)` / `.popover` | 悬浮提示；`SetupOverviewStepView` 用 |
| `visually-hidden` | `.accessibilityLabel(_:)` / `.accessibilityHidden(false)` | 视觉隐藏但 VoiceOver 可读 |

> 复刻提示：变体样式（原 CVA `cva()`）在 SwiftUI 里用 `ButtonStyle`/`ViewModifier` 表达；类名合并（原 `cn()`）无对应概念，省略。若多处复用同一外观（如「destructive 红按钮」「卡片容器」），抽成 `ViewModifier` 或自定义 `ButtonStyle`/`View`，而非建对照表里全部组件——只实现项目实际用到的那些（按本章各视图的引用）。

#### 本章用到的格式化工具（照搬行为）

这些在原 React 散落于各组件的工具函数，Swift 版集中实现（放 §22 工具库或就近）：

```swift
/// 文件大小：B / KB / MB（HomebrewDatabaseDetectorView、ImportAudioDialog 用）
func formatFileSize(_ bytes: Int) -> String      // 1024 进制；< 1KB→"N B"，< 1MB→"N KB"，否则"N MB"

/// 时长 mm:ss（ImportAudioDialog 文件卡、恢复预览的 audio_start_time fallback 用）
func formatDuration(_ seconds: Double) -> String  // "mm:ss"

/// 相对时间（恢复弹窗左栏 lastUpdated）— 用 RelativeDateTimeFormatter（替代 date-fns formatDistanceToNow）
func relativeTime(_ date: Date) -> String

/// 字节数 B/KB/MB/GB（原 UpdateDialog formatBytes；Sparkle 接管后通常不需，保留以备自定义进度 UI）
func formatBytes(_ bytes: Int64) -> String
```

> `formatBytes`（原 UpdateDialog 用，B/KB/MB/GB）在 Sparkle 接管更新 UI 后一般用不到（Sparkle 自带进度显示），仅在需要自绘下载进度时保留。

---

### 21.13 与其它章节的交互点

- **§17（SwiftUI 应用框架/导航/全局状态）**：本章视图的挂载与注入——`OnboardingModel`/`ImportDialogModel`/`AnalyticsService`/`UpdaterController` 经 `.environment(_:)` 注入；根 App 据 `onboardingModel.completed`/`databaseExists` 条件渲染引导 vs 主界面（替代原 `window.location.reload()`）；拖拽 `.onDrop` 监听、菜单命令「Check for Updates…」、`MenuBarExtra` 项均在 §17 装配。
- **§3（数据层 GRDB）**：`DatabaseSetup` 的全部首启/导入方法（`checkFirstLaunch`/`checkHomebrewDatabase`/`checkDefaultLegacyDatabase`/`importAndInitialize`/`initializeFresh`/`selectLegacyDatabasePath`/`detectLegacyDatabase` 等）。
- **§7（录音编排/增量恢复）**：`IncrementalSaver` 的 checkpoint 恢复（`hasCheckpoints`/`recoverFromCheckpoints`/`cleanupCheckpoints`）驱动 §21.7 崩溃恢复。
- **§8（音频导入/重转录/解码）**：`AudioImportService`/`RetranscriptionService` 与 `ImportAudioModel`、`AUDIO_EXTENSIONS` 解码支持。
- **§9/§10（转录引擎）**：`WhisperEngine`/`ParakeetEngine` 的模型下载进度流（`downloadProgress`）、`hasAvailableModels`、`retryDownload`、`availableModels(for:)`。
- **§13（摘要/本地 MLX）**：`BuiltInAIService` 的推荐模型（`recommendedModel`）、可用摘要模型（`availableSummaryModel`）、下载（`downloadModel`/进度流）、`markOnboardingComplete`。
- **§16（通知与分析）**：`AnalyticsService` 的初始化序列、`track_*` 事件、同意/透明度埋点（`trackTransparencyViewed`/`trackAnalyticsEnabled`/`trackAnalyticsDisabled`）。
- **§2（应用骨架/分发/CI）**：Sparkle 装配（`SUFeedURL`/`SUPublicEDKey`/`SUScheduledCheckInterval`/`SUEnableAutomaticChecks`）、appcast.xml + EdDSA 签名生成、权限 API（`AVCaptureDevice.requestAccess`/`CGRequestScreenCaptureAccess`）。
