## 2. 应用骨架·依赖装配·权限·分发·CI

本章是 Swift 版的「总装配层」：应用入口（`@main App`）、Scene 组合、启动序列、菜单栏控制（替代系统托盘）、首启引导持久化、全局状态注入，以及非源代码资产（`project.yml`、`Info.plist`、`entitlements`、`Signing.xcconfig`、模板/图标资源）、自动更新（Sparkle）、与 GitHub Actions 发布流水线。

本层关键不在算法，而在「装配的精确性」——启动各任务的先后与是否阻塞、状态注入的时机、退出清理顺序、菜单状态机的过渡态、引导持久化的「先写库后置完成位」顺序。任何遗漏都会导致功能在运行时不可用或崩溃。

> 本章对应原文档的 Tauri 入口（原 §6）、Tauri 配置/构建脚本（原 §17）、前端构建/脚本（原 §24）、根工程/CI（原 §25）四章。通用约定（并发模型、GRDB 铁律、权限 API、Keychain、章节地图）见奠基 §1/§2/§4，本章不重复，引用即可。
>
> **被删除/合并的整层**（仅此一句带过，正文不再出现）：Tauri `Builder`/插件/IPC/updater 插件、`tauri.conf.json`/`Cargo.toml`/`.cargo/config.toml`、`build.rs`+`build/ffmpeg.rs`（ffmpeg 构建期下载）、`config/backend_config.json`、Windows `sign-windows.ps1`/DigiCert KeyLocker、`lib_old_complex.rs`、Next.js 前端整套（`package.json`/`next.config.js`/Tailwind/PostCSS/ESLint/shadcn/BlockNote/scripts GPU 探测）、Cargo workspace（根 `Cargo.toml`）、`llama-helper` crate（本地 LLM 改为**进程内 MLX**，详见 §13）、whisper.cpp 子模块、跨平台（Windows/Linux）签名与打包、Docker、GPU feature 矩阵（metal/cuda/vulkan/hipblas/openblas）、PostHog-rs（改 posthog-ios 或自写 URLSession，见 §16）。原 `console_utils`（show/hide/toggle_console）→ 统一 `os.Logger`，无独立控制台窗口。

---

### 2.1 目录与文件职责（本章范围）

构建方式见奠基 §1.5：维护一份 `project.yml`，跑 `xcodegen generate` 生成 `MyMeeting.xcodeproj`。本章覆盖仓库根的装配文件与 `App/` 子目录：

```
MyMeeting/                              # 仓库根
├── project.yml                         # XcodeGen 唯一事实源（改 .swift 后必跑 xcodegen generate）
├── MyMeeting.xcodeproj                 # xcodegen 生成，不手编、不入库（.gitignore）
├── CLAUDE.md                           # 工程指南（含 xcodegen 规则）；不入库（.gitignore）
├── .gitignore                          # 见 2.9
├── Support/
│   ├── Info.plist                      # 见 2.6
│   ├── MyMeeting.entitlements          # 见 2.7
│   ├── Signing.xcconfig                # 默认签名/团队（入库）；见 2.8
│   └── Signing.local.xcconfig          # contributor 本地覆盖（不入库）；见 2.8
├── MyMeeting/App/                      # 本章主源码
│   ├── MyMeetingApp.swift              # @main App 入口 + Scene 组合（2.2/2.3）
│   ├── AppDelegate.swift               # NSApplicationDelegate：启动序列 + 退出清理（2.4）
│   ├── AppModel.swift                  # 根状态聚合（@Observable，注入 .environment）（2.3）
│   ├── AppConstants.swift             # 跨模块常量（DEFAULT_WHISPER_MODEL 等）（2.10）
│   ├── MenuBarController.swift         # MenuBarExtra 内容 + RecordingState 机（2.5）
│   ├── OnboardingModel.swift           # 引导状态持久化（2.11）
│   └── UpdaterService.swift            # Sparkle 封装（2.12）
├── MyMeeting/Resources/
│   ├── templates/                      # 6 个内置摘要模板 JSON（2.13，文件名照搬，含 psychatric 拼写）
│   └── Assets.xcassets/AppIcon         # 应用图标（2.13）
└── .github/workflows/
    └── release.yml                     # macOS 构建/签名/公证/发布 + appcast（2.14）
```

> 原项目「两套数据库 / HTTP 桥接 api 模块 / ffmpeg / GPU feature 矩阵 / 废弃文件」均不复刻。原 `state.rs`（`AppState{db_manager}`）→ Swift 版数据库句柄由 `AppModel` 持有的 `DatabasePool`（`Sendable`，详见 §3），无须像 Rust 那样延迟注入全局 State。

---

### 2.2 应用入口 MyMeetingApp.swift

原 `main.rs`（设 `RUST_LOG`、`env_logger::init`、打印 "Starting application…"、调 `app_lib::run()`）整体被 `@main struct MyMeetingApp: App` 取代。日志改用 `os.Logger`（奠基 §2.4），无需手动初始化后端；按子系统建 category（如 `Logger(subsystem: "com.meetily.ai", category: "app")`）。

入口职责：① 用 `@NSApplicationDelegateAdaptor` 接管 AppKit 生命周期（启动序列、退出清理放 `AppDelegate`，见 2.4）；② 构造根状态 `AppModel`，`.environment(_:)` 注入全 Scene；③ 组合 Scene（见 2.3）。

```swift
import SwiftUI

@main
struct MyMeetingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()                 // @MainActor @Observable

    var body: some Scene {
        WindowGroup { ... }            // 主窗口
        Settings { ... }               // 设置窗口（⌘,）
        MenuBarExtra(...) { ... }      // 菜单栏控制（替代 tray）
    }
}
```

> 注意：原 `main.rs` 顶部 `#![cfg_attr(... windows_subsystem = "windows")]`（Windows 隐藏控制台）与 release/debug 日志分支属跨平台细节，Swift 版**不存在**。原 `perf_debug!`/`perf_trace!`（debug 输出、release 零开销宏）→ 用 `Logger.debug`/`Logger.trace`，release 构建中 `OSLog` 的 debug/trace 级别默认不持久化，等价达到「热路径低开销」（无需手写两个 cfg 分支）。

---

### 2.3 Scene 组合（替代 tauri::Builder 整套装配）

原 `tauri::Builder::default()` 的 `.plugin().manage().setup().invoke_handler().build().run()` 链整体映射为 SwiftUI `Scene` 组合 + `AppDelegate` 启动序列 + `AppModel` 状态注入。三个 Scene：

```swift
var body: some Scene {
    // ① 主窗口：原 tauri.conf.json app.windows[0]
    WindowGroup {
        RootView()
            .environment(model)
            .frame(minWidth: 1100, minHeight: 700)   // 原 width:1100 height:700
    }
    .defaultSize(width: 1100, height: 700)
    .windowResizability(.contentSize)                 // 原 resizable:true

    // ② 设置窗口（替代前端 /settings 路由 + 托盘 Settings 项）
    Settings {
        SettingsView().environment(model)
    }

    // ③ 菜单栏控制（替代 tray.rs，见 2.5）
    MenuBarExtra("Meetily", systemImage: "waveform") {
        MenuBarContent().environment(model)
    }
    .menuBarExtraStyle(.window)                        // .window 风格，可放复杂内容
}
```

窗口属性映射（原 `tauri.conf.json` → SwiftUI）：

| 原 tauri.conf.json | 值 | Swift 等价 |
|---|---|---|
| `productName` | `meetily` | `project.yml` `CFBundleName=MyMeeting`/`CFBundleDisplayName` |
| `identifier` | `com.meetily.ai` | `PRODUCT_BUNDLE_IDENTIFIER`（2.8） |
| `version` | `0.3.0` | `MARKETING_VERSION`（2.5/2.8） |
| `windows[0].title` | `meetily` | 窗口标题（`RootView` 的 `.navigationTitle` 或 `WindowGroup(id:)`） |
| `width/height` | 1100×700 | `.defaultSize(width:1100,height:700)` |
| `resizable` | true | `.windowResizability(.contentSize)` |
| `fullscreen` | false | 默认非全屏 |
| `theme` | "Light" | macOS 26 默认跟随系统；如需强制浅色 `.preferredColorScheme(.light)` |
| `decorations` | true | 默认带系统窗饰 |
| `macOSPrivateApi` | true | macOS 26 原生效果直接可用（Liquid Glass `.glassEffect()`），无需私有 API |

**原 4 个 `.manage` 全局 State** → Swift 版**全部并入根 `AppModel`**（`@MainActor @Observable`），用 `.environment(model)` 注入，子模型用 `@Environment(...self)` 取：

| 原 .manage State | Swift 版归属 |
|---|---|
| `ParallelProcessorState`（并行转写） | 删除——WhisperKit 内置 `chunkingStrategy:.vad` + `concurrentWorkerCount` 替代（见 §9） |
| `NotificationManagerState`（启动为 None，setup 异步初始化） | `AppModel.notifications: NotificationService`（见 §16） |
| 系统音频状态 | `AppModel.audio` 下属的 `SystemAudioService`（见 §5） |
| `ModelManagerState`（摘要引擎，启动 None，惰性初始化） | `AppModel.summary: SummaryService`（含 MLX ModelManager；失败降级惰性，见 §13） |
| `AppState{db_manager}`（数据库） | `AppModel.db: DatabasePool`（建库即注入，见 §3；无 Rust 的延迟/`try_state` 复杂度） |

`AppModel` 形态（签名形态；子模型聚合，全部 `@Observable`）：

```swift
@MainActor @Observable
final class AppModel {
    let db: DatabasePool                  // §3，启动时建好
    let recording: RecordingStateModel    // §7/§18
    let transcription: TranscriptionService
    let summary: SummaryService           // §13，含 MLX ModelManager
    let notifications: NotificationService // §16
    let analytics: AnalyticsService        // §16
    let onboarding: OnboardingModel        // 2.11
    let updater: UpdaterService            // 2.12
    var languagePreference: String = "auto-translate"   // 见 2.3.1
}
```

#### 2.3.1 全局语言偏好（替代 LANGUAGE_PREFERENCE 静态量）

原 `static LANGUAGE_PREFERENCE: LazyLock<Mutex<String>>`（**默认 `"auto-translate"`**，命令 `set_language_preference` 写、内部 `get_language_preference_internal` 读）→ Swift 版 `AppModel.languagePreference: String`（默认 `"auto-translate"`），转录引擎据此决定 transcribe/translate（`auto-translate` = `task:.translate, language:nil`，见奠基 §4.1）。持久化进 `transcript_settings.languagePreference` 或 `@AppStorage`。原 `RECORDING_FLAG: AtomicBool`（辅助标志，触发托盘刷新）→ Swift 版直接以 `recording.isRecording`（`@Observable` 属性）为权威，菜单栏读它自动刷新，无须辅助原子布尔。

---

### 2.4 启动序列与退出清理（AppDelegate）

替代原 `run()` 的 `.setup(|_app|{...})` 钩子与 `RunEvent::Exit` 退出钩子。原 setup「插件恰好 5 个 / `.manage` 恰好 4 个 / 第 8 步阻塞建库 + 失败 panic / 引擎用 spawn 异步不阻塞窗口」的语义，在 Swift 版改写为如下启动序列。

```swift
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification)
    func applicationWillTerminate(_ notification: Notification)
}
```

**启动序列**（`applicationDidFinishLaunching`，对应原 setup 1–9 步，去掉跨平台/废弃项）：

```text
1. 建 GRDB 库（阻塞，失败致命）：
   - 解析 Application Support/<bundleID>/meeting_minutes.sqlite 路径（§3）
   - 跑 DatabaseMigrator 全部 migrations（奠基 §3.1 的 10 个 registerMigration）
   - 失败 → 弹 NSAlert 并 fatalError（等价原 setup 第 8 步 block_on + expect(panic)）
   - 这是启动序列里**唯一同步阻塞**项；建好后 AppModel.db 即就绪，下游全依赖它
   - 首启检测：库文件不存在 → 走首启引导（导入旧库/新建），见 §3 与 2.11；
     不再像 Rust 那样「延迟 500ms 发 first-launch-detected 事件 + 延迟注入 AppState」
2. 请求通知授权（异步，不阻塞）：
   await UNUserNotificationCenter.current().requestAuthorization([.alert,.sound,.badge])
   首启默认 consent=true（对齐原 setup 第 3 步 set_consent(true)+request_permission），见 §16
3. 预热转录引擎（异步，不阻塞窗口）：
   Task.detached { try? await transcription.prewarm() }
   - WhisperKit 用 prewarm:true 触发 CoreML specialization（奠基铁律 #5）
   - 对齐原 setup 第 4/5 步 set_models_directory + spawn whisper_init/parakeet_init
   - 模型目录指向 Application Support/<bundleID>/models（统一存储）
4. 初始化摘要 ModelManager（异步，失败降级惰性）：
   Task.detached { await summary.initModelManager() }   // 失败只 log.warning，留首次使用时惰性初始化
   - 对齐原 setup 第 6 步 init_model_manager_at_startup（失败只 warn）
5. 解析内置模板目录（同步，容错）：
   templateService.setBundledTemplatesDir(Bundle.main.resourceURL?/"templates")
   - 对齐原 setup 第 9 步 set_bundled_templates_dir；解析失败只 log.warning
   - （原 setup 第 7 步「macOS 系统音频权限启动触发」源码即被注释，Swift 版同样不在启动触发）
6. 菜单栏：MenuBarExtra 由 Scene 声明式创建（见 2.5），无须像 create_tray 命令式构建
```

> 关键差异（复刻必读）：第 1 步建库**阻塞**，其余 2–5 步是 `Task.detached`（不阻塞窗口出现），与原 setup「只有数据库阻塞、引擎用 spawn」的意图完全一致——目的是别让模型加载拖慢窗口。建库失败致命（等价 Rust panic），引擎/摘要失败只降级不致命。

**退出清理**（`applicationWillTerminate`，对应原 `RunEvent::Exit`）：

```text
on terminate:
    1. await db.close() 之前确保 WAL checkpoint：
       try await db.writeWithoutTransaction { db in
           try db.checkpoint(.truncate)        // 对齐原 db_manager.cleanup()：检查点 WAL + 关连接
       }
    2. （原「force_shutdown_sidecar 关本地 LLM 子进程」删除——本地 LLM 是进程内 MLX，
        随进程退出自动释放，无子进程可关，见 §13）
    log "cleanup complete"
```

> 原 Rust 用 `try_state::<AppState>()` 容忍「首启时 AppState 尚未注入」的情形；Swift 版 `AppModel.db` 在第 1 步就建好（或首启引导后建好），退出时一定存在，无须容错分支。`applicationWillTerminate` 内的 `await` 需用同步等待（如 `DispatchSemaphore` 或在 `applicationShouldTerminate` 返回 `.terminateLater` 后异步完成再 `reply(toApplicationShouldTerminate:)`），保证 checkpoint 跑完再退出。

---

### 2.5 菜单栏控制 MenuBarExtra（替代 tray.rs）

托盘让用户不打开主窗口也能控制录音，并把录音状态实时反映到菜单。Swift 版用 `MenuBarExtra(...).menuBarExtraStyle(.window)`；需要更深控制（动态图标/点击行为）时配 `NSStatusItem` 或 `MenuBarExtraAccess`（社区库，可选）。菜单内容由 `@Environment(AppModel.self)` 读 `recording` 状态自动刷新——**无须**原 `update_tray_menu` 的「spawn 异步 + sleep(100ms) + set_menu」命令式刷新。

#### 2.5.1 RecordingState 状态机（照搬）

```swift
enum RecordingState: Sendable {
    case stopped, starting, recording, pausing, paused, resuming, stopping
}
```

语义照搬：`starting`/`pausing`/`resuming`/`stopping` 是**过渡态**——用户点击后立即切到这些（含「…」字样、禁用点击）给即时反馈，异步操作完成后刷新成最终态；`stopped`/`recording`/`paused` 是**稳定态**，由真实状态查询得出。该状态机由 `RecordingStateModel`（`@MainActor @Observable`，见 §7）的 `var state: RecordingState` 持有，菜单栏直接绑定它。

#### 2.5.2 菜单内容构建（照搬 build_menu 逻辑）

`MenuBarContent` 据 `recording.state` 与 `canRecord`（见 2.5.4）决定显示项（照搬原 `build_menu`）：

```text
若 canRecord == false（引导未完成且转写模型未就绪）：
    显示禁用项 "⏳ Downloading transcription model..."，不提供任何录音操作
否则按 state：
    .stopped  → "Start Recording"            （action: toggleRecording）
    .starting → 禁用 "🔄 Starting Recording..."
    .recording→ "⏸ Pause Recording"(pause) + "⏹ Stop Recording"(stop)
    .pausing  → 禁用 "⏸ Pausing..." + "⏹ Stop Recording"(stop)
    .paused   → "▶ Resume Recording"(resume) + "⏹ Stop Recording"(stop)
    .resuming → 禁用 "▶ Resuming..." + "⏹ Stop Recording"(stop)
    .stopping → 禁用 "⏹ Stopping..."
固定尾部（所有情况追加）：
    Divider()
    "Open Main Window"        （openWindow）
    "Settings"                （打开 Settings 场景）
    "Check for Updates"       （updater.checkForUpdates()，见 2.12）
    Divider()
    "Quit"                    （NSApplication.shared.terminate(nil)）
```

文案 emoji 与字样照搬。SwiftUI 中每项是 `Button`，禁用项用 `.disabled(true)`。

#### 2.5.3 菜单动作处理（照搬 handle_menu_event）

原 `handle_menu_event` 按 `item_id` match → Swift 版每个 `Button` 的 action 调 `AppModel`/`RecordingStateModel` 方法。行为照搬，但**简化掉 Tauri IPC**（原通过 `emit("recording-stop-complete")` + `sessionStorage` 标志 + `window.location.assign` 与前端联动；Swift 单进程直接调方法、改 `@Observable` 状态驱动导航）：

```text
toggleRecording:
    先把主窗口前置聚焦（focusMainWindow，见 2.5.5）
    Task {
        if recording.isRecording {
            recording.state = .stopping                         // 立即过渡态
            let url = recordingsDir/"recording-\(timestamp).caf" // 时间戳 "yyyy-MM-dd'T'HH-mm-ss"
            do { try await recording.stop(savePath: url) }       // 成功后由 RecordingManager 落库/导航（§7）
            catch { recording.state = await recording.currentState() }  // 失败回滚到真实态
        } else {
            recording.state = .starting                          // 立即过渡态
            try await recording.start(mic:nil, system:nil, meetingName:nil)  // 直接调，不靠 sessionStorage 标志
        }
    }
pause:   recording.state = .pausing;  Task { try? await recording.pause();  // 失败回滚 }
resume:  recording.state = .resuming; Task { try? await recording.resume(); // 失败回滚 }
stop:    同 toggleRecording 的停止分支
openWindow:   focusMainWindow()
settings:     打开 Settings 场景（NSApp.sendAction(Selector(("showSettingsWindow:")),...) 或 openSettings env action）
checkUpdates: updater.checkForUpdates()                         // 替代原 CustomEvent('check-updates-from-tray')
quit:         NSApplication.shared.terminate(nil)               // 原 app.exit(0)
```

> 落盘文件后缀：原项目托盘生成 `recording-{timestamp}.wav`；Swift 版 Float32 PCM 落盘用 **CAF** 容器（奠基铁律 #7），故为 `.caf`（若导出 WAV 需写 Int16，见 §7）。时间戳格式 `yyyy-MM-dd'T'HH-mm-ss` 照搬原 `%Y-%m-%dT%H-%M-%S`。

#### 2.5.4 canRecord 判定（照搬 check_can_record）

照搬原逻辑：**先**读引导状态——若 `onboarding.completed == true` 直接 `true`（用户已完成引导，可能偏好 Whisper 或自带转写方案，不再限制）；**仅在引导未完成时**才检查 Parakeet 转写模型是否已下载（`parakeet.hasAvailableModels()`，见 §10），就绪才 `true`。读取失败采「安全默认」：引导状态读不出按已完成（`true`）；模型检查失败按未就绪（`false`）。这与 2.5.2 的 `!canRecord` 分支配合，实现「引导期模型未下完时禁止录音」。

```swift
func canRecord() async -> Bool {
    if (await onboarding.statusOrDefault()).completed { return true }   // 读不出按 true
    return (try? await parakeet.hasAvailableModels()) ?? false          // 检查失败按 false
}
```

#### 2.5.5 主窗口聚焦（照搬 focus_main_window）

原 `focus_main_window` 依次 `unminimize/show/set_focus`。Swift 版：

```swift
func focusMainWindow() {
    NSApplication.shared.activate(ignoringOtherApps: true)
    if let win = NSApplication.shared.windows.first(where: { $0.canBecomeMain }) {
        win.deminiaturize(nil); win.makeKeyAndOrderFront(nil)
    }
}
```

> 状态联动：原 `update_tray_menu`（同步入口 spawn 异步 + sleep 100ms + `update_tray_menu_async`）、`set_tray_state`（立即设过渡态）全部**不需要**——SwiftUI 中菜单内容是 `recording.state`（`@Observable`）的纯函数，状态一变菜单自动重渲染。复刻者只需保证 2.5.3 在动作开始时立即写过渡态、完成/失败后写最终/回滚态。

---

### 2.6 Info.plist（完整 keys）

`Support/Info.plist`（部分键也可由 `project.yml` 的 `info.properties` 注入，见 2.5；二者择一或互补，最终合并进 bundle）。完整 keys（照抄类）：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- 基本标识 -->
    <key>CFBundleName</key>                  <string>MyMeeting</string>
    <key>CFBundleDisplayName</key>           <string>Meetily</string>
    <key>CFBundleIdentifier</key>            <string>com.meetily.ai</string>
    <key>CFBundleShortVersionString</key>    <string>$(MARKETING_VERSION)</string>
    <key>CFBundleVersion</key>               <string>$(CURRENT_PROJECT_VERSION)</string>
    <key>CFBundlePackageType</key>           <string>APPL</string>
    <key>LSMinimumSystemVersion</key>        <string>26.0</string>
    <key>NSHighResolutionCapable</key>       <true/>

    <!-- 隐私用途说明（缺失会崩或被拒；文案照搬原 Info.plist） -->
    <key>NSMicrophoneUsageDescription</key>
    <string>This application needs access to your microphone to record meeting audio.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>This application needs permission to capture system audio output for meeting transcription and recording.</string>
    <!-- 屏幕录制：ScreenCaptureKit 捕获系统音频前置（TCC） -->
    <key>NSScreenCaptureUsageDescription</key>
    <string>This application needs screen recording permission to capture system audio during meetings.</string>

    <!-- Sparkle 自动更新（见 2.12） -->
    <key>SUFeedURL</key>            <string>https://&lt;你的发布域&gt;/appcast.xml</string>
    <key>SUPublicEDKey</key>        <string>&lt;EdDSA 公钥 base64，generate_keys 产物&gt;</string>
    <key>SUEnableAutomaticChecks</key>  <true/>
    <key>SUEnableInstallerLauncherService</key> <true/>
</dict>
</plist>
```

> 说明：原 Info.plist 还有 `<key>com.apple.security.device.audio-input</key><true/>`——那是 entitlement 误写进 Info.plist，Swift 版**移到 entitlements**（2.7），Info.plist 不放安全授权键。屏幕录制无单独 plist key 触发请求，走 TCC 系统弹窗（`CGRequestScreenCaptureAccess()` 或首次 `SCStream.startCapture`，见奠基 §2.5）。`NSAudioCaptureUsageDescription` 对应 ScreenCaptureKit 音频捕获。

---

### 2.7 entitlements（完整，Hardened Runtime 非沙盒）

`Support/MyMeeting.entitlements`，由 `project.yml` 的 `CODE_SIGN_ENTITLEMENTS` 引用（2.5）。**不开 App Sandbox**（Developer ID 直分发，奠基铁律 #10，可用 `Foundation.Process` 代启动 `ollama serve`、灵活选音频后端）：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- 加载 WhisperKit/MLX/FluidAudio 的非 Apple 签名 framework/dylib -->
    <key>com.apple.security.cs.disable-library-validation</key> <true/>
    <!-- MLX Metal shader JIT -->
    <key>com.apple.security.cs.allow-jit</key>                  <true/>
    <!-- 麦克风 -->
    <key>com.apple.security.device.audio-input</key>           <true/>
    <!-- 不开 com.apple.security.app-sandbox -->
</dict>
</plist>
```

> 与原 `entitlements.plist`（audio-input/audio-output/microphone/screen-capture 四项设备权限）的差异：原四项是 Tauri/沙盒模型下的设备授权；Swift 非沙盒 Hardened Runtime 下，麦克风用 `device.audio-input`，屏幕录制（系统音频）走 TCC 弹窗不需 entitlement，故只保留 `audio-input` + 两项 Hardened Runtime 放行（library-validation/allow-jit，加载 MLX/WhisperKit 必需）。`ENABLE_HARDENED_RUNTIME = YES`（在 `project.yml` settings.base，见 2.5）。

---

### 2.8 Signing.xcconfig 形态与 xcconfig 优先级铁律

签名/团队相关 build settings **必须写在 `Support/Signing.xcconfig`，不能写进 `project.yml` 的 `settings.base`**——因为 `settings.base` 在 XcodeGen/Xcode 里**优先级高于 xcconfig**，写在 base 会盖掉 contributor 的本地覆盖。`Signing.xcconfig`（入库，给默认值）+ `Signing.local.xcconfig`（不入库，用 `#include?` 选择性覆盖）。该模式与参考项目 My-Portrait 完全一致。

`Support/Signing.xcconfig`（入库，形态）：

```xcconfig
// 默认签名配置（contributor 可用 Signing.local.xcconfig 覆盖）
PRODUCT_BUNDLE_IDENTIFIER = com.meetily.ai
CODE_SIGN_STYLE = Manual
// Developer ID Application（非 App Store 分发；CI 用 Apple 证书）
CODE_SIGN_IDENTITY = Developer ID Application
DEVELOPMENT_TEAM = <你的 TeamID>
// 选择性覆盖（文件不存在则忽略，不报错）
#include? "Signing.local.xcconfig"
```

`Support/Signing.local.xcconfig`（**不入库**，每个开发者本地写自己的证书/团队，例）：

```xcconfig
DEVELOPMENT_TEAM = ABCDE12345
CODE_SIGN_IDENTITY = Apple Development
CODE_SIGN_STYLE = Automatic
```

> 铁律：`settings.base` 里**绝不**写 `DEVELOPMENT_TEAM`/`CODE_SIGN_IDENTITY`/`CODE_SIGN_STYLE`，否则盖掉 xcconfig。`project.yml` 的 target 用 `configFiles:` 引用 `Signing.xcconfig`（见 2.5）。原 Tauri `bundle.macOS.signingIdentity="-"`（ad-hoc）+ Windows `signCommand`（DigiCert）→ 删除；macOS 走 Developer ID + Hardened Runtime + 公证（2.14）。原自更新 `TAURI_SIGNING_PRIVATE_KEY/_PASSWORD`（minisign）→ Sparkle EdDSA 私钥（CI secret，2.14）。

---

### 2.9 .gitignore（完整）

`CLAUDE.md` 与 `*.xcodeproj` 均加入 `.gitignore`（奠基 §1.5 铁律：`.xcodeproj` 由 `project.yml` 生成不入库；`CLAUDE.md` 是个人工程指南不入库）。完整 `.gitignore`（照抄类）：

```gitignore
# XcodeGen 生成物（由 project.yml 生成，不手编不入库）
*.xcodeproj
*.xcworkspace

# 工程指南（个人，不入库）
CLAUDE.md

# 本地签名覆盖（每人自己的证书/团队，不入库）
Support/Signing.local.xcconfig

# Xcode 派生数据与构建
DerivedData/
build/
*.xcuserstate
*.xcscmblueprint
xcuserdata/

# SwiftPM
.build/
.swiftpm/

# 模型/录音/数据库（大文件，不入库）
*.sqlite
*.sqlite-wal
*.sqlite-shm
*.caf
*.wav
*.m4a
models/
**/models/

# 公证/分发产物
*.dmg
*.zip
*.app

# Sparkle 密钥（绝不入库）
*.pem
dsa_priv.pem
ed25519_priv.key

# macOS / 编辑器杂项
.DS_Store
.idea/
.vscode/
*.swp
```

> 注意：原 Tauri `.gitignore` 的 `/target`、`/gen/schemas`、`Cargo.lock`、Next.js 的 `/out`、`/.next`、`pnpm-lock.yaml` 等均不适用（无 Rust/Node）。`Package.swift`（若保留以便 `swift build`/CI）**不忽略**；但 `.swift` 编译走 Xcode（MLX Metal shader 需 Xcode 构建，奠基 §4.2b/§4.3）。

---

### 2.10 应用常量 AppConstants.swift（照搬 config.rs）

原 `config.rs` 集中定义默认模型与 Whisper 目录表 → Swift `enum AppConstants`：

```swift
enum AppConstants {
    static let defaultWhisperModel  = "large-v3-turbo"               // 原 DEFAULT_WHISPER_MODEL
    static let defaultParakeetModel = "parakeet-tdt-0.6b-v3-int8"    // 原 DEFAULT_PARAKEET_MODEL（complete_onboarding 引用）
    // 原 WHISPER_MODEL_CATALOG: &[(name, filename, size_mb, accuracy, speed, description)]
    // → 完整目录见 §9（Whisper 引擎），此处仅给默认名
}
```

原 `utils.rs`：
- `format_timestamp(seconds: f64) -> String`（秒→`"HH:MM:SS"`，截断整数秒，格式 `{:02}:{:02}:{:02}`）→ Swift 工具函数 `func formatTimestamp(_ seconds: Double) -> String`（`Int(seconds)` 拆时/分/秒）。
- `open_system_settings(preference_pane)`（仅 macOS，打开 `x-apple.systempreferences:com.apple.preference.security?{pane}` 引导授权）→ `NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)`（奠基 §1.6）。

---

### 2.11 首启引导持久化 OnboardingModel（照搬 onboarding.rs）

引导 UI 在 SwiftUI（见 §21），本节只负责**状态持久化**与**完成时写库**。原用 `tauri_plugin_store` 存 `onboarding-status.json`（key `"status"`）→ Swift 用 **UserDefaults**（轻量）或 GRDB；推荐 UserDefaults（key `"onboardingStatus"` 存 JSON）。

#### 2.11.1 数据结构（照搬）

```swift
struct OnboardingStatus: Codable, Sendable {
    var version: String = "1.0"            // 默认 "1.0"
    var completed: Bool = false            // 默认 false
    var currentStep: Int = 1               // 默认 1
    var modelStatus: ModelStatus = .init()
    var lastUpdated: String                // RFC3339，每次保存更新
}
struct ModelStatus: Codable, Sendable {
    var parakeet: String = "not_downloaded"  // "downloaded"|"not_downloaded"|"downloading"
    var summary:  String = "not_downloaded"
}
```

`OnboardingStatus` 默认值照搬：`version="1.0"`、`completed=false`、`currentStep=1`、`modelStatus.parakeet/summary="not_downloaded"`、`lastUpdated=now(RFC3339)`。

#### 2.11.2 模型形态与方法

```swift
@MainActor @Observable
final class OnboardingModel {
    // 内部持久化（容错，永不抛——读不出回退默认值）
    func statusOrDefault() async -> OnboardingStatus
    // 区分「从未保存」vs「真实保存值」：从未存过返回 nil（前端据此判定首次进入引导）
    func loadStatus() async -> OnboardingStatus?
    func saveStatus(_ s: OnboardingStatus) async        // 更新 lastUpdated 后写 UserDefaults
    func resetStatus() async                            // 删除 key
    // 完成引导（先写库后置完成位，见 2.11.3）
    func completeOnboarding(model: String, db: DatabasePool) async throws
}
```

- `loadStatus` 对齐原 `get_onboarding_status`：UserDefaults 无 `"onboardingStatus"` key → 返回 `nil`（从未保存，首次进引导）；有则解码返回（解码失败回退 `nil`）。这是「区分默认值 vs 真实保存值」的关键设计。
- `statusOrDefault` 对齐原 `load_onboarding_status`：读不出/解码失败一律回退 `OnboardingStatus()` 默认值（容错，永不报错）。
- `saveStatus`：把 `lastUpdated` 更新为当前 RFC3339，编码写 UserDefaults。
- `resetStatus`：删 key。

#### 2.11.3 completeOnboarding（顺序很关键：先写库后置完成位）

照搬原 `complete_onboarding(model)` 的核心顺序（保证写库失败时引导不被错误标记完成，下次启动重新引导）：

```text
completeOnboarding(model, db):
    1. SettingsRepository.saveModelConfig(db, provider:"builtin-ai", model:model,
                                          whisperModel:"large-v3", apiKey:nil)
       // 引导固定用 builtin-ai（进程内 MLX 本地 LLM）做摘要；"large-v3" 为关联 Whisper 占位字段；
       //   model 是用户在引导里选的内置 AI 模型
    2. SettingsRepository.saveTranscriptConfig(db, provider:"parakeet",
                                               model: AppConstants.defaultParakeetModel)
       // 转写固定用 parakeet + 默认 Parakeet 模型 "parakeet-tdt-0.6b-v3-int8"
    3. 以上 DB 操作全部成功后，才：
       var s = await statusOrDefault()
       s.completed = true
       s.currentStep = 4               // macOS 含权限步=4，统一存最大步 4
       s.modelStatus.parakeet = "downloaded"
       s.modelStatus.summary  = "downloaded"
       await saveStatus(s)
```

> 原 `builtin-ai` provider 在 Rust 是经 `llama-helper` sidecar；Swift 版 `builtin-ai` = **进程内 MLX**（见 §13），provider 标识字符串不变（`SettingsRepository` 与 §13 按此名分发）。`SettingsRepository` 见 §3；API key 实际存 Keychain（奠基 §2.6/§4.5），settings 表 *ApiKey 列保留兼容但运行时不写真实 key。

---

### 2.12 自动更新 UpdaterService（Sparkle，替代 updater 插件）

原 `tauri_plugin_updater`（minisign 公钥 `pubkey` + GitHub Release `latest.json` endpoints + `createUpdaterArtifacts`）整体替换为 **Sparkle**（appcast.xml + EdDSA 签名）。SPM 依赖 `sparkle-project/Sparkle from "2.9.2"`（奠基 §1.4）。

```swift
import Sparkle

@MainActor @Observable
final class UpdaterService {
    private let controller: SPUStandardUpdaterController
    init() {
        controller = SPUStandardUpdaterController(startingUpdater: true,
                                                  updaterDelegate: nil, userDriverDelegate: nil)
    }
    var updater: SPUUpdater { controller.updater }
    func checkForUpdates() { updater.checkForUpdates() }   // 菜单栏 "Check for Updates" / 菜单命令调它
    var canCheckForUpdates: Bool { updater.canCheckForUpdates }
}
```

菜单集成（替代原托盘 `check_updates` / 前端 `CustomEvent('check-updates-from-tray')`）：在 App 的 `.commands` 里加

```swift
.commands {
    CommandGroup(after: .appInfo) {
        Button("检查更新…") { model.updater.checkForUpdates() }
            .disabled(!model.updater.canCheckForUpdates)
    }
}
```

配置（`Info.plist`，见 2.6）：`SUFeedURL`=appcast.xml 地址、`SUPublicEDKey`=EdDSA 公钥 base64、`SUEnableAutomaticChecks=true`。EdDSA 密钥对由 Sparkle 的 `generate_keys` 生成：公钥进 `SUPublicEDKey`，**私钥进 Keychain / CI secret，绝不入库**。发布时用 `sign_update`（或 `generate_appcast`）对 .dmg/.zip 签名，把 `sparkle:edSignature` 写进 appcast.xml（见 2.14）。

> 原 updater `latest.json`（Tauri 格式：`version/notes/pub_date/platforms{darwin-aarch64:{signature,url}}`）+ `generate-update-manifest-github.js` + `test-update-locally.js`（本地 8080 端口测 OTA）→ 全部删除，改 Sparkle `appcast.xml`（RSS + `<enclosure url sparkle:version sparkle:edSignature>`）。Sparkle 的 `generate_appcast` 工具自动产出 appcast 并签名，CI 里直接用（2.14）。

---

### 2.13 资源：模板 JSON 与图标（Resources）

#### 2.13.1 摘要模板（templates/，文件名照搬含 psychatric 拼写）

原 `templates/*.json`（6 个 + README）经 `bundle.resources` 打包，运行时由摘要模块读取。Swift 版放 `MyMeeting/Resources/templates/`，由 `project.yml` 的 `sources`/资源规则纳入 bundle，运行时 `Bundle.main.resourceURL?.appendingPathComponent("templates")`（启动序列第 5 步注册，2.4）。文件名**照搬**（含拼写）：

```
standard_meeting.json
daily_standup.json
project_sync.json
retrospective.json
sales_marketing_client_call.json
psychatric_session.json      # 文件名拼写就是缺一个 i 的 psychatric（奠基铁律 #9），不要"修正"
README.md
```

模板 JSON schema（照搬，复刻者照抄各文件全文）：根级 `name`(必填)/`description`(必填)/`sections`(必填,array)；每个 section：`title`(必填)/`instruction`(必填,给 LLM 的抽取指令)/`format`(必填,`"paragraph"|"list"|"string"` 之一)/`item_format`(可选,list 项的 Markdown 格式提示,通常是表头用 `\n` 分隔表头行与分隔行)/`example_item_format`(可选,仅 `daily_standup.json` 用此键名,与 item_format 同功能)。

完整示例 `standard_meeting.json`（照抄）：

```json
{
  "name": "Standard Meeting Notes",
  "description": "A standard template for general meetings, focusing on key outcomes and actions.",
  "sections": [
    {
      "title": "Summary",
      "instruction": "Provide a brief, one-paragraph executive summary of the entire meeting.",
      "format": "paragraph"
    },
    {
      "title": "Key Decisions",
      "instruction": "List the most important decisions made during the meeting.",
      "format": "list"
    },
    {
      "title": "Action Items",
      "instruction": "List all assigned tasks with their owners and due date. Always add reference transcript segment and timestamp in the table.",
      "format": "list",
      "item_format": "| **Owner** | Task | Due | Reference Transcript Segment | Segment Time stamp |\n| --- | --- | --- | --- | --- |"
    },
    {
      "title": "Discussion Highlights",
      "instruction": "Summarize the main topics of discussion, key arguments, and important insights.",
      "format": "paragraph"
    }
  ]
}
```

其余 5 个模板章节构成（照抄各文件全文，仅 `name`/`description`/`sections` 不同，便于核对）：

- **daily_standup.json**（"Daily Standup"）：Date(string) / Attendees(list) / Yesterday(list, `example_item_format`) / Today(list, `example_item_format`) / Blockers(list, `item_format`) / Notes(paragraph)。
- **project_sync.json**（"Project Sync / Status Update"）：Meeting Date & Time(string) / Attendees(list) / Milestones & Status(list,表) / Progress Summary(paragraph) / Top Risks & Mitigations(list,表) / Key Decisions(list,表) / Action Items(list,表) / Related Documents(list,表)。
- **retrospective.json**（"Retrospective (Agile)"）：Sprint(string) / Attendance(list) / Start Doing(list,表) / Stop Doing(list,表) / Continue Doing(list,表) / Action Items(list,表) / Notes & Votes(paragraph)。
- **sales_marketing_client_call.json**（"Client / Sales Meeting"）：Meeting Metadata(string) / Attendees(list) / Client Goals & Success Criteria(paragraph) / Agreed Deliverables(list,表) / Commercial Terms Discussed(paragraph) / Risks & Concerns(list,表) / Next Steps(list,表)。
- **psychatric_session.json**（"Psychiatric Session Note (SOAP + AI Hybrid)"）：Session Metadata(string) / AI Session Summary(paragraph) / Subjective (S)(paragraph) / Objective (O)(paragraph) / Assessment (A)(paragraph) / Plan (P)(list,表) / Medications(list,表) / Diagnoses (DSM/ICD)(list,表) / Safety & Risk Management(paragraph) / Next Appointment(string) / Audit Trail(paragraph)。

> 用户可在 Application Support 的 `templates/` 子目录放同名 JSON 覆盖内置模板（macOS `~/Library/Application Support/Meetily/templates/`）。模板加载/校验函数（`getTemplate`/`listTemplates`/`validateTemplate`）见 §13 摘要模块。`format` 决定渲染段落/列表，`item_format`/`example_item_format` 决定列表项表格结构，`instruction` 作为提示词片段拼进 LLM 请求。

#### 2.13.2 图标（AppIcon）

原 `icons/`（全平台 .png/.icns/.ico + Windows Square*Logo）→ Swift 仅需 **macOS App Icon**：`Resources/Assets.xcassets/AppIcon.appiconset`（16/32/128/256/512 各 @1x/@2x png）。`project.yml` 的 `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`（见 2.5）。Windows Square*Logo/.ico 全部不需要。

---

### 2.14 完整 project.yml 骨架（XcodeGen）

唯一事实源。改 `.swift` 文件或本文件后**必跑 `xcodegen generate`**。`packages` 段列全部 SPM 依赖（照奠基 §1.4 版本）；签名走 `configFiles`（2.8）。

```yaml
name: MyMeeting

options:
  bundleIdPrefix: com.meetily
  deploymentTarget:
    macOS: "26.0"
  createIntermediateGroups: true
  generateEmptyDirectories: true

packages:
  WhisperKit:
    url: https://github.com/argmaxinc/argmax-oss-swift     # 旧名 WhisperKit；产品名仍 WhisperKit
    from: 1.0.0
  FluidAudio:
    url: https://github.com/FluidInference/FluidAudio
    from: 0.15.0
  speech-swift:                                            # Qwen3-ASR（import Qwen3ASR）
    url: https://github.com/soniqo/speech-swift
    exactVersion: 0.0.20
  mlx-swift-lm:                                            # built-in AI（MLXLLM/MLXLMCommon/MLXHuggingFace）+ Qwen3-ASR 依赖
    url: https://github.com/ml-explore/mlx-swift-lm
    from: 3.31.3
  mlx-swift-structured:                                    # MLXStructured：约束解码保证 JSON 合法
    url: https://github.com/petrukha-ivan/mlx-swift-structured
    from: 0.1.0
  swift-huggingface:                                       # HF 模型下载（精确进度），产品 HuggingFace
    url: https://github.com/huggingface/swift-huggingface
    from: 0.9.0
  swift-transformers:                                      # 分词器（MLX 依赖），产品 Tokenizers
    url: https://github.com/huggingface/swift-transformers
    from: 1.3.0
  GRDB:
    url: https://github.com/groue/GRDB.swift
    from: 7.11.0
  Sparkle:
    url: https://github.com/sparkle-project/Sparkle
    from: 2.9.2
  onnxruntime:                                             # 仅当需裸 Silero/Pyannote ONNX（FluidAudio 已封装，通常无需）
    url: https://github.com/microsoft/onnxruntime-swift-package-manager
    from: 1.24.0
  # PostHog（可选埋点，见 §16）：posthog-ios（Swift Package，macOS 兼容）
  PostHog:
    url: https://github.com/PostHog/posthog-ios
    from: 3.0.0

targets:
  MyMeeting:
    type: application
    platform: macOS
    sources:
      - path: MyMeeting
        excludes:
          - "**/README.md"
      # 如需 ObjC try/catch helper 兜 AVAudioEngine installTap/start 的 NSException（奠基 §4.4），
      # 直接挂到 app target，经 bridging header 暴露（参照 My-Portrait 的 MyPortraitObjC）
      # - path: MyMeeting/Support/ObjC
    dependencies:
      - package: WhisperKit
        product: WhisperKit
      # - package: WhisperKit          # 可选说话人区分
      #   product: SpeakerKit
      - package: FluidAudio
        product: FluidAudio
      - package: speech-swift
        product: Qwen3ASR
      - package: mlx-swift-lm
        product: MLXLLM
      - package: mlx-swift-lm
        product: MLXLMCommon
      - package: mlx-swift-lm
        product: MLXHuggingFace
      - package: mlx-swift-structured
        product: MLXStructured
      - package: swift-huggingface
        product: HuggingFace
      - package: swift-transformers
        product: Tokenizers
      - package: GRDB
        product: GRDB
      - package: Sparkle
        product: Sparkle
      - package: PostHog
        product: PostHog
      - sdk: libsqlite3.tbd
    # 签名走 xcconfig（base 优先级高于 xcconfig，签名设置写这里而非 settings.base）
    configFiles:
      Debug: Support/Signing.xcconfig
      Release: Support/Signing.xcconfig
    info:
      path: Support/Info.plist
      properties:
        CFBundleDisplayName: Meetily
        CFBundleName: MyMeeting
        CFBundleShortVersionString: $(MARKETING_VERSION)
        CFBundleVersion: $(CURRENT_PROJECT_VERSION)
        LSMinimumSystemVersion: "26.0"
        NSHighResolutionCapable: true
        NSMicrophoneUsageDescription: This application needs access to your microphone to record meeting audio.
        NSAudioCaptureUsageDescription: This application needs permission to capture system audio output for meeting transcription and recording.
        NSScreenCaptureUsageDescription: This application needs screen recording permission to capture system audio during meetings.
        SUFeedURL: https://<你的发布域>/appcast.xml
        SUPublicEDKey: <EdDSA 公钥 base64>
        SUEnableAutomaticChecks: true
        SUEnableInstallerLauncherService: true
    settings:
      base:
        ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
        SWIFT_VERSION: "6.0"              # Swift 6 严格并发（奠基 §1.4）
        ARCHS: arm64                      # Apple Silicon only（MLX/WhisperKit 依赖；奠基铁律 #6）
        MARKETING_VERSION: "0.3.0"
        CURRENT_PROJECT_VERSION: "1"
        ENABLE_HARDENED_RUNTIME: true     # 公证必需（2.7）
        CODE_SIGN_ENTITLEMENTS: Support/MyMeeting.entitlements
        ENABLE_TESTABILITY: true
        # 不在 base 写 DEVELOPMENT_TEAM/CODE_SIGN_IDENTITY/CODE_SIGN_STYLE（会盖掉 Signing.xcconfig）

schemes:
  MyMeeting:
    build:
      targets:
        MyMeeting: all
    run:
      config: Debug
```

工作流（写进项目根 `CLAUDE.md`，见 2.15）：**改任何 `.swift` 文件、增删/重命名文件、或改 `project.yml` 后，必跑 `xcodegen generate` 重新生成 `.xcodeproj`，否则 Xcode 看不到改动、编译失败。** MLX Metal shader 库需 **Xcode 构建**编进 `.app`（`swift build` CLI 不编，奠基 §4.2b）。

> 原 `build.rs`/`build/ffmpeg.rs`（GPU 探测 + 构建期下载 ffmpeg + `tauri_build::build()`）→ **无额外构建脚本、无 ffmpeg**：音频解码/重采样用 AVFoundation（`AVAudioFile`/`AVAssetReader`/`AVAudioConverter`，奠基 §4.4），无外部二进制。如需自定义 build phase（如 SwiftLint），在 `project.yml` 的 target 加 `preBuildScripts`/`postBuildScripts`，但本项目不需要。

---

### 2.15 项目根 CLAUDE.md 内容

`CLAUDE.md` 是个人工程指南（含 xcodegen 规则），**加入 `.gitignore` 不入库**（2.9）。内容骨架：

```markdown
# MyMeeting 工程指南（不入库）

## XcodeGen 铁律（最重要）
- 本项目用 XcodeGen：`project.yml` 是唯一事实源，`xcodegen generate` 生成 MyMeeting.xcodeproj。
- `.xcodeproj` 不手工编辑、不入库（已在 .gitignore）。
- **每次新增 / 删除 / 重命名任何 .swift 文件，或改动 project.yml 后，必须运行 `xcodegen generate`**，
  否则 Xcode 看不到文件变化、编译失败。
- SPM 依赖在 project.yml 的 packages: 段声明，target 在 dependencies: 段引用。
- 签名/公证写在 Support/Signing.xcconfig（可被 Support/Signing.local.xcconfig 用 #include? 覆盖），
  不要写进 project.yml 的 settings.base（base 优先级高于 xcconfig，会盖掉覆盖）。
- MLX Metal shader 必须用 Xcode 构建编进 .app（swift build CLI 不编）。

## 构建 / 运行
- 生成工程：`xcodegen generate`
- 用 Xcode 打开 MyMeeting.xcodeproj 编译运行（TCC 权限跨 rebuild 稳定）。
- 最低部署 macOS 26.0，arch arm64（Apple Silicon only）。

## GRDB 铁律
- arguments: 一律用字典命名参数（:name + ["name": value]），禁止数组位置参数。
- 不在 dbPool.write/read 闭包内再调 dbPool.write/read（不可重入）。

## <个人偏好占位>
（你的中文回复偏好、commit 规范 type(scope): subject、不引入未提依赖、不顺手重构等——见个人全局 CLAUDE.md）
```

> `Package.swift`（若保留以便 CI/`swift build`）与 `project.yml` 两套构建可并存（参照 My-Portrait）；但权威是 XcodeGen（TCC 跨 rebuild 稳定）。

---

### 2.16 GitHub Actions 发布工作流（macOS runner）

原 CI（`build.yml` 可复用核心 / `release.yml` / 四平台 matrix / DigiCert / FFmpeg 缓存 / sidecar 命名 / Linux AppImage 后处理）→ **坍缩为单一 macOS runner 工作流**：xcodegen generate → archive → Developer ID 签名（Hardened Runtime）→ 公证 → staple → 生成/上传 appcast。删除 Windows/Linux 签名脚本、Docker、GPU feature 矩阵、Cargo workspace、llama-helper 构建。仅手动触发（`workflow_dispatch`，对齐原项目所有工作流只手动触发）。

`.github/workflows/release.yml`（骨架）：

```yaml
name: Release
on:
  workflow_dispatch:
    inputs:
      version:
        description: "Marketing version (e.g. 0.3.0)"
        required: true

concurrency:
  group: release
  cancel-in-progress: false        # 宁可失败也不取消发布（对齐原 release.yml）

jobs:
  build:
    runs-on: macos-15              # macOS runner（含 macOS 26 SDK / Xcode 26）
    permissions:
      contents: write
    steps:
      - uses: actions/checkout@v4

      - name: Select Xcode 26
        run: sudo xcode-select -s /Applications/Xcode_26.app

      - name: Install XcodeGen & generate project
        run: |
          brew install xcodegen
          xcodegen generate            # 先生成 .xcodeproj（不入库）

      - name: Import Developer ID certificate
        env:
          APPLE_CERTIFICATE: ${{ secrets.APPLE_CERTIFICATE }}            # Developer ID Application .p12 (base64)
          APPLE_CERTIFICATE_PASSWORD: ${{ secrets.APPLE_CERTIFICATE_PASSWORD }}
          KEYCHAIN_PASSWORD: ${{ secrets.KEYCHAIN_PASSWORD }}
        run: |
          echo "$APPLE_CERTIFICATE" | base64 --decode > cert.p12
          security create-keychain -p "$KEYCHAIN_PASSWORD" build.keychain
          security default-keychain -s build.keychain
          security unlock-keychain -p "$KEYCHAIN_PASSWORD" build.keychain
          security import cert.p12 -k build.keychain -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
          security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" build.keychain

      - name: Archive & export (Developer ID + Hardened Runtime)
        run: |
          xcodebuild -project MyMeeting.xcodeproj -scheme MyMeeting \
            -configuration Release -archivePath build/MyMeeting.xcarchive \
            MARKETING_VERSION=${{ inputs.version }} archive
          xcodebuild -exportArchive -archivePath build/MyMeeting.xcarchive \
            -exportPath build/export -exportOptionsPlist Support/ExportOptions.plist
          # ExportOptions.plist: method=developer-id, signingStyle=manual, teamID=<TeamID>

      - name: Create DMG
        run: |
          hdiutil create -volname Meetily -srcfolder build/export/Meetily.app \
            -ov -format UDZO build/Meetily-${{ inputs.version }}.dmg

      - name: Notarize & staple
        env:
          AC_API_KEY_ID: ${{ secrets.AC_API_KEY_ID }}                  # App Store Connect API Key id
          AC_API_ISSUER: ${{ secrets.AC_API_ISSUER }}                  # issuer id
          AC_API_KEY: ${{ secrets.AC_API_KEY }}                        # .p8 私钥内容
        run: |
          echo "$AC_API_KEY" > AuthKey.p8
          xcrun notarytool submit build/Meetily-${{ inputs.version }}.dmg \
            --key AuthKey.p8 --key-id "$AC_API_KEY_ID" --issuer "$AC_API_ISSUER" --wait
          xcrun stapler staple build/Meetily-${{ inputs.version }}.dmg

      - name: Sign update & generate appcast (Sparkle EdDSA)
        env:
          SPARKLE_ED_PRIVATE_KEY: ${{ secrets.SPARKLE_ED_PRIVATE_KEY }} # EdDSA 私钥（generate_keys 产物）
        run: |
          echo "$SPARKLE_ED_PRIVATE_KEY" > ed25519_priv.key
          # 用 Sparkle 的 generate_appcast 对 build/ 下产物签名并产出 appcast.xml
          ./bin/generate_appcast --ed-key-file ed25519_priv.key build/
          # 产出 build/appcast.xml（含 sparkle:edSignature）

      - name: Publish release & upload appcast
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          gh release create v${{ inputs.version }} \
            build/Meetily-${{ inputs.version }}.dmg build/appcast.xml \
            --title "v${{ inputs.version }}" --generate-notes
          # appcast.xml 需托管在 SUFeedURL 指向的地址（GitHub Pages / Release asset / S3）
```

#### 2.16.1 所需 Secrets 清单

```text
# Sparkle 自动更新（EdDSA 签名）
SPARKLE_ED_PRIVATE_KEY            # generate_keys 产出的 EdDSA 私钥（公钥进 Info.plist SUPublicEDKey）

# macOS Developer ID 代码签名
APPLE_CERTIFICATE                 # Developer ID Application 证书 .p12（base64）
APPLE_CERTIFICATE_PASSWORD        # 证书密码
KEYCHAIN_PASSWORD                 # CI 临时 keychain 密码

# 公证（App Store Connect API Key）
AC_API_KEY_ID                     # API Key id
AC_API_ISSUER                     # issuer id
AC_API_KEY                        # .p8 私钥内容
```

> 与原 CI secrets 的差异：删除 `TAURI_SIGNING_PRIVATE_KEY/_PASSWORD`（minisign）→ `SPARKLE_ED_PRIVATE_KEY`（EdDSA）；删除 Windows DigiCert（`SM_*`）整组；删除许可证/Supabase（`MEETILY_RSA_PUBLIC_KEY`/`SUPABASE_*`，社区版不实现许可证校验，奠基 §1.8）；Apple 公证用 App Store Connect API Key（比原 `APPLE_ID`/`APPLE_ID_PASSWORD` 密码式更稳）。appcast.xml 托管处即 `Info.plist` 的 `SUFeedURL`（GitHub Pages 最简，参照 My-Portrait 用 `<user>.github.io/<repo>/appcast.xml`）。

---

### 2.17 与其他章节的交互点（速查）

- **§3 数据层**：启动序列第 1 步建 GRDB 库 + 跑全部 migrations；退出清理做 WAL checkpoint；`OnboardingModel.completeOnboarding` 经 `SettingsRepository` 写模型/转写配置；首启检测（库不存在）走引导。
- **§7/§18 录音**：菜单栏 toggle/pause/resume/stop 调 `RecordingStateModel`；过渡态/最终态由 `RecordingState` 机驱动；落盘 `recording-{timestamp}.caf`。
- **§9/§10 转录**：启动序列第 3 步 prewarm（WhisperKit `prewarm:true`）；`canRecord` 查 Parakeet 模型就绪。
- **§13 摘要/本地 LLM**：启动序列第 4 步初始化摘要 ModelManager（失败惰性）；built-in AI = 进程内 MLX（无 sidecar）；模板目录第 5 步注册；引导固定 `builtin-ai` provider。
- **§16 通知/分析**：启动序列第 2 步请求通知授权（首启默认 consent=true）；分析用 PostHog（posthog-ios）或自写 URLSession。
- **§21 引导 UI**：`OnboardingModel` 提供持久化；UI 流程（含权限步、模型下载）在该章。
