## 16. 通知与分析

> 本章对应原文档 §16.4（通知子系统 `notifications/`）与 §16.5（分析埋点子系统 `analytics/`）。原 §16.1 的「共享状态 AppState / DatabaseManager」在 Swift 版**不复刻为单一全局状态对象**——它已被各 `@MainActor @Observable` Model（§17）+ GRDB Repository（§3）替代：数据库连接池由 `DatabasePool`（`Sendable`）直接注入 Repository，UI 状态由各 Model 持有，不存在「Tauri managed state 未 manage 就崩」的复刻陷阱。原 §16.6 的「控制台桥接 `console_utils/`」整体删除——Swift 版统一用 `os.Logger`（§2.4），不提供独立控制台开关命令；用户若需看实时日志，用 Console.app 或 `log stream --predicate 'subsystem == "com.meetily.ai"'`，不再由 app 内命令驱动。

> 通用约定遵守奠基文档：并发模型见 §2.1（原 Tauri command → `async func`、原 `emit/listen` → `AsyncStream`/`@Observable`），权限请求见 §2.5，命名/Keychain 见 §2.6，系统集成（UserNotifications、Focus/DND 降级、PostHog）见 §4.6。本章只描述本子系统**特有**的行为契约：通知的文案/优先级/超时常量、设置默认值、门控判定链、分析事件名与属性、硬编码 PostHog 公钥、隐私同意语义。

被删除/被替换的原依赖（仅一句带过，不实现）：`tauri-plugin-notification`（→ `UserNotifications`）、`posthog-rs`（→ PostHog Swift 包或 `URLSession` 自报）、`dirs`（→ `FileManager.url(for: .applicationSupportDirectory)`）、`tokio::sync::RwLock`/`std::sync::Mutex`（→ `actor` 串行化）、`console_utils`（→ `os.Logger`，整体删除）、`AppState`/`DatabaseManager`（→ `@Observable` Model + Repository）。

---

### 16.1 通知子系统：NotificationService

技术栈映射：原 `tauri-plugin-notification 2.3.1` → `UserNotifications`（`UNUserNotificationCenter`）；原 `dirs::config_dir()` 落盘 JSON → `FileManager` 定位 Application Support；原 `tokio::sync::RwLock` 包裹的可变状态 → 用一个 `actor NotificationService` 串行化访问内部状态（settings、是否已初始化），避免数据竞争。原项目把通知拆成 `types.rs`/`settings.rs`/`system.rs`/`manager.rs`/`commands.rs` 五个文件 + 14 个 Tauri 命令；Swift 版**坍缩成一个 `actor NotificationService`**（含值类型 `Notification`/`NotificationSettings` 等模型），原命令变成它的 `async` 方法（§2.1 映射），原「内部辅助自由函数」（`show_recording_started_notification` 等）变成 service 上同名方法，由录音生命周期（§7）调用。

文件布局（§1.5）：`MyMeeting/Notifications/`
```
NotificationService.swift     # actor，协调器（原 NotificationManager + commands + system handler 合并）
NotificationModels.swift      # Notification / NotificationType / NotificationSettings / ... 值类型 + 工厂
NotificationConsentStore.swift# 设置落盘（原 ConsentManager），读写 Application Support 下的 notifications.json
```

#### 16.1.1 通知模型与工厂（NotificationModels.swift）

原 `types.rs` 的类型逐一转写为 Swift 值类型（`Codable, Sendable`），枚举与字段命名保留：

```swift
struct Notification: Codable, Sendable {
    var id: String?
    var title: String
    var body: String
    var notificationType: NotificationType
    var priority: NotificationPriority      // default .normal
    var timeout: NotificationTimeout        // default .default
    var icon: String?
    var sound: Bool                         // default true
    var actions: [NotificationAction]       // default []
}

enum NotificationType: Codable, Sendable, Equatable {
    case recordingStarted
    case recordingStopped
    case recordingPaused
    case recordingResumed
    case transcriptionComplete
    case meetingReminder(UInt64)            // 关联值：分钟
    case systemError(String)
    case test
}

enum NotificationPriority: Codable, Sendable { case low, normal, high, critical }   // Default = .normal
enum NotificationTimeout: Codable, Sendable { case never, seconds(UInt64), `default` } // Default = .default

struct NotificationAction: Codable, Sendable {
    var id: String
    var title: String
    var actionType: NotificationActionType
}
enum NotificationActionType: Codable, Sendable { case button, reply }
```

构造与建造者（builder）（签名形态）：`Notification.init(title:body:type:)` 给默认值（priority `.normal`，timeout `.default`，sound `true`，actions 空）；链式 `withPriority(_:)`/`withTimeout(_:)`/`withSound(_:)`/`withIcon(_:)`/`withId(_:)`/`addAction(_:)`（每个返回修改后的副本）。

**工厂方法（文案/优先级/超时是产品行为，逐字照抄）**——这些是会议助手对外的「人格」，标题统一 `"Meetily"`（系统错误例外）：

| 工厂方法（签名形态） | priority | timeout | 文案 |
|---|---|---|---|
| `recordingStarted(meetingName: String?)` | `.high` | `.seconds(5)` | 有名字：`"Recording started for meeting: {name}"`；无名字：提示「请告知与会者你正在录音」。标题 `"Meetily"` |
| `recordingStopped()` | `.normal` | `.seconds(3)` | `"Recording has been stopped and saved"` |
| `recordingPaused()` | `.normal` | `.seconds(3)` | — |
| `recordingResumed()` | `.normal` | `.seconds(3)` | — |
| `transcriptionComplete(filePath: String?)` | `.normal` | `.seconds(5)` | — |
| `meetingReminder(minutesUntil: UInt64, meetingTitle: String?)` | `.high` | `.seconds(10)` | — |
| `systemError(_ error: String)` | `.critical` | `.never` | 标题 `"Meetily Error"` |
| `testNotification()` | `.normal` | `.seconds(5)` | — |

`NotificationTimeout` → 投递时长的换算（原 `From<NotificationTimeout> for Option<Duration>`）：`.never` → 不自动消失（无 timeout）；`.seconds(n)` → n 秒；`.default` → **5 秒**。macOS 上 `UserNotifications` 不提供「N 秒后自动撤回」的公开 API（横幅消失时机由系统控制），因此这个 timeout 在 Swift 版主要作为**语义保留**：可在投递后用一个 `Task.sleep(for: .seconds(n))` 调 `removeDeliveredNotifications(withIdentifiers:)` 模拟「N 秒后清除」，`.never` 则不安排清除。复刻者保留这套常量映射，实现方式标注为「best-effort，受系统横幅行为限制」。

#### 16.1.2 设置与持久化（NotificationConsentStore + NotificationSettings）

原 `settings.rs` 的两个结构体逐字转写（`Codable, Sendable`，camelCase 字段名沿用原 snake_case 语义）：

```swift
struct NotificationSettings: Codable, Sendable {
    var recordingNotifications: Bool
    var timeBasedReminders: Bool
    var meetingReminders: Bool
    var respectDoNotDisturb: Bool
    var notificationSound: Bool
    var systemPermissionGranted: Bool
    var consentGiven: Bool
    var manualDndMode: Bool
    var notificationPreferences: NotificationPreferences
}

struct NotificationPreferences: Codable, Sendable {
    var showRecordingStarted: Bool
    var showRecordingStopped: Bool
    var showRecordingPaused: Bool
    var showRecordingResumed: Bool
    var showTranscriptionComplete: Bool
    var showMeetingReminders: Bool
    var showSystemErrors: Bool
    var meetingReminderMinutes: [UInt64]
}
```

**默认值（逐项照抄，不要改）**——`NotificationSettings` 默认：`recordingNotifications`/`timeBasedReminders`/`meetingReminders`/`respectDoNotDisturb`/`notificationSound` 均 `true`；`systemPermissionGranted`/`consentGiven`/`manualDndMode` 均 `false`。`NotificationPreferences` 默认：
```
showRecordingStarted     = false
showRecordingStopped     = false
showRecordingPaused      = true
showRecordingResumed     = true
showTranscriptionComplete= true
showMeetingReminders     = true
showSystemErrors         = true
meetingReminderMinutes   = [15, 5]      // 会前 15 分钟、5 分钟提醒
```

`NotificationConsentStore`（替代原 `ConsentManager<R>`）：负责把 `NotificationSettings` 落盘到 JSON 文件。原路径是 `dirs::config_dir()/meetily/notifications.json`；Swift 版改为
`FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask) → <bundleID>/notifications.json`（与分析子系统的存储同目录但不同文件；§2.6 路径约定）。读写用 `JSONEncoder(outputFormatting: .prettyPrinted)`（对应原 `to_string_pretty`）/`JSONDecoder`。签名形态（全部 `async throws`，由 `actor` 串行化）：

```swift
struct NotificationConsentStore: Sendable {
    private let settingsURL: URL                         // 构造时确保父目录存在 (createDirectory withIntermediateDirectories)
    init() throws
    func loadSettings() throws -> NotificationSettings   // 文件不存在 → 返回 .default
    func saveSettings(_ settings: NotificationSettings) throws
    func hasConsent() throws -> Bool
    func hasSystemPermission() throws -> Bool
    func setConsent(_ consent: Bool) throws
    func setSystemPermission(_ granted: Bool) throws
    func updatePreferences(_ prefs: NotificationPreferences) throws
    func setDndMode(_ enabled: Bool) throws
    func shouldShowNotifications() throws -> Bool         // consentGiven && systemPermissionGranted && !manualDndMode
    func initializeOnFirstLaunch() throws -> NotificationSettings
    func getSettingsWithMigration() throws -> NotificationSettings  // 读旧文件 → merge 默认补齐缺字段
}
```

模块级辅助（原自由函数）：
- `defaultNotificationSettings() -> NotificationSettings`（= `NotificationSettings.default`）。
- `validateSettings(_:) throws`——**唯一规则**：`meetingReminderMinutes` 任一元素 `> 1440`（24 小时）则抛错（`NotificationError.reminderTooFar`）。
- `mergeWithDefaults(_ partial: NotificationSettings) -> NotificationSettings`——把缺省/未设字段用默认补齐（迁移用）。

#### 16.1.3 系统投递与权限（并入 NotificationService）

原 `system.rs` 的 `SystemNotificationHandler` 在 Swift 版不单独成类，其职责并入 `NotificationService`，用 `UNUserNotificationCenter.current()` 实现。关键行为映射：

- **投递**：原 `app_handle.notification().builder().title().body().show()` → 构造 `UNMutableNotificationContent`（`content.title`、`content.body`、`content.sound = notification.sound ? .default : nil`），用 `UNNotificationRequest(identifier:content:trigger:)`（`trigger: nil` 即立即投递；identifier 用 `notification.id ?? UUID().uuidString`），`await center.add(request)`。`actions` 映射为 `UNNotificationCategory` + `UNNotificationAction`（`.button` → `UNNotificationAction`，`.reply` → `UNTextInputNotificationAction`），category 在 service 初始化时 `center.setNotificationCategories(...)` 注册一次。
- **权限**：原 `request_permission() → Ok(true)`（Tauri 自动处理）→ Swift 实打实请求：`try await center.requestAuthorization(options: [.alert, .sound, .badge])`，返回 `Bool`（与原「恒 true」不同——这是真实平台行为，复刻者据此把结果写回 `setSystemPermission(_:)`）。
- **DND / Focus（如实标注此降级，见 §4.6）**：**macOS 无公开 Focus/DND 查询 API**。因此：
  - `isDndActive()` 与 `getSystemDndStatus()` **不查真实系统 Focus**——`getSystemDndStatus()` 恒返回 `false`（语义上「unknown，按 false 处理」，与原 Rust 硬编码 false 一致）；`isDndActive()` 返回**仅由 app 内部标志 `manualDndMode` 决定**（manual 优先；`respectDoNotDisturb` 为真时本应查系统，但因无 API，退化为同样返回 `manualDndMode`）。
  - `setManualDnd(_ enabled:)` 走 **app 内部标志**（写 `manualDndMode`），不调任何系统 API。
  - **不靠检测 DND 来抑制通知**，而是用**投递降级**：当 `respectDoNotDisturb == true` 时，把 `content.interruptionLevel = .passive`（`UNNotificationInterruptionLevel.passive`），让系统 Focus 自行决定是否静默展示，而非 app 主动判断 DND。`.critical` 优先级的通知使用 `.timeSensitive`（或保持 `.active`）以尽量穿透。这是对原「`should_respect_dnd`：Critical 不受 DND 约束」语义的等价实现：**用系统 Focus 过滤 + interruptionLevel 降级，替代不可用的 DND 检测**。
  - 复刻者须在代码注释里写明：「macOS 无 Focus 查询 API，DND 检测为降级实现，`getSystemDndStatus` 恒 false」。
- **清除**：原 `clear_notifications`「仅记录日志，未实现平台清理」→ Swift 版可**真正实现**：`center.removeAllDeliveredNotifications()` + `center.removeAllPendingNotificationRequests()`。

#### 16.1.4 协调器 actor NotificationService（原 NotificationManager + commands）

```swift
actor NotificationService {
    private let center = UNUserNotificationCenter.current()
    private let consentStore: NotificationConsentStore
    private var settings: NotificationSettings
    private var initialized: Bool = false

    init() async throws            // 构造时 consentStore.getSettingsWithMigration() 载入 settings
}
```

公开方法（原 14 个 Tauri 命令 + 8 个 manager 方法合并去重；签名形态，均 `async`，错误用 `throws`）：

```swift
func initialize() async throws            // 幂等：首次 requestAuthorization → 写回 systemPermissionGranted；置 initialized=true
func isReady() -> Bool                     // == initialized（原未初始化命令返回 Ok(false) 的语义）

// —— 设置 ——
func getSettings() -> NotificationSettings
func updateSettings(_ new: NotificationSettings) async throws   // validateSettings → 落盘 → 更新内存
func setConsent(_ consent: Bool) async throws
func requestPermission() async throws -> Bool                   // requestAuthorization + 写回 settings

// —— DND（降级，见 16.1.3）——
func isDndActive() -> Bool                 // manualDndMode 优先；无系统 API
func getSystemDndStatus() -> Bool          // 恒 false（unknown→false）
func setManualDnd(_ enabled: Bool) async throws  // 仅写内部标志

// —— 投递 ——
func show(_ notification: Notification) async throws            // 经门控判定 shouldShow 后投递
func showRecordingStarted(meetingName: String?) async throws
func showRecordingStopped() async throws
func showRecordingPaused() async throws
func showRecordingResumed() async throws
func showTranscriptionComplete(filePath: String?) async throws
func showMeetingReminder(minutesUntil: UInt64, meetingTitle: String?) async throws
func showSystemError(_ error: String) async throws
func showTestNotification() async throws
func testWithAutoConsent() async throws    // 自动 setConsent(true) + initialize 后发 testNotification（原 test_notification_with_auto_consent）
func clearNotifications() async throws     // removeAll delivered + pending

// —— 统计 ——
func getStats() -> NotificationStats
```

```swift
struct NotificationStats: Codable, Sendable {
    var consentGiven: Bool
    var systemPermissionGranted: Bool
    var manualDndActive: Bool
    var systemDndActive: Bool                 // 恒 false
    var recordingNotificationsEnabled: Bool
    var meetingRemindersEnabled: Bool
}
```

**门控判定链 `shouldShow(_ notification:) -> Bool`（核心逻辑，逐条照抄）**——`show(_:)` 投递前先过这条链，不通过则静默丢弃（不抛错）：
1. 若 `!settings.consentGiven || !settings.systemPermissionGranted` → **不显示**。
2. 若 DND 活跃（`manualDndMode` 为真，或 `respectDoNotDisturb` 为真——后者因无系统 API 实际等同 manual）→ **仅 `.critical` 优先级放行**，其它一律不显示。（注：实现层另用 `interruptionLevel.passive` 让系统 Focus 兜底，见 16.1.3。）
3. 否则按通知类型查对应 `notificationPreferences.show*` 开关：`recordingStarted→showRecordingStarted`、`recordingStopped→showRecordingStopped`、`recordingPaused→showRecordingPaused`、`recordingResumed→showRecordingResumed`、`transcriptionComplete→showTranscriptionComplete`、`meetingReminder→showMeetingReminders`、`systemError→showSystemErrors`；**`.test` 类型恒返回 true**（绕过开关，用于测试按钮）。

各 `show*` 便捷方法在调用 `show(_:)` 前**先各自查一次对应 `show*` 开关做快速短路**（与门控链第 3 步重复但保留，原项目即如此）；`showMeetingReminder` 还会**检查 `meetingReminderMinutes` 是否包含该分钟数**（不包含则不发）。

**录音生命周期兜底逻辑（照抄原 `show_recording_started/stopped_notification` 的降级）**：`showRecordingStarted`/`showRecordingStopped` 由录音编排（§7）在录制开始/结束时调用。若此时 `initialized == false`，先尝试现场 `try await initialize()` 并写回状态；若连初始化都失败，则**在尊重设置开关的前提下**，直接走 `UNUserNotificationCenter.add(_:)` 发一条原生通知作为最终降级（不经完整门控，仅查对应 `show*` 开关）。这保证「即便 service 未就绪，录音开始/结束的关键提醒也尽量送达」。

#### 16.1.5 装配与生命周期（在 §17 App 装配处）

原 lib.rs 把通知 manager 作为 `Arc<RwLock<Option<…>>>` 先 manage 一个 `None`，再在 setup 钩子里 spawn 异步初始化（`set_consent(true)` + `request_permission()`）。Swift 版等价做法（详见 §17 应用框架）：

- `NotificationService` 由根 `AppModel`（§17）持有，作为 `let notifications: NotificationService`（actor，`Sendable`）。
- App 启动后在一个 `Task { }` 里调 `try await notifications.initialize()`；按原行为，**首次初始化时 `setConsent(true)`**（原 setup 钩子 `set_consent(true)` + `request_permission()`，即默认给予通知同意，再请求系统权限）。注意：这里的「consent 默认 true」是**通知子系统**的默认（与分析子系统「默认不采集」相反，见 §16.2）。
- 录音生命周期（§7 `RecordingManager`）在 start/stop/pause/resume 节点 `await appModel.notifications.showRecording*()`；转录完成时 `showTranscriptionComplete(filePath:)`；致命错误时 `showSystemError(_:)`。
- 前端事件契约 `database-initialized`/`first-launch-detected`（原 setup emit）在 Swift 版由 §17 的 `@Observable` 状态属性 + §21 首启引导流程承担，不再是字符串事件。

---

### 16.2 分析埋点子系统：AnalyticsService

技术栈映射：原 `posthog-rs 0.3.7` → **PostHog Swift 包**（`PostHog/posthog-ios`，macOS 兼容，`import PostHog`）**或**用 `URLSession` 直接打 PostHog `POST https://us.i.posthog.com/i/v0/e/`（`/capture`）自报（二选一，见 16.2.4）；原 `uuid`（session id）→ `UUID()`；原 `chrono`（时间戳）→ `ISO8601DateFormatter` / `Date`；原 `tokio::sync::Mutex` + `std::sync::Mutex<Option<Arc<…>>>` 全局单例 → 一个 `actor AnalyticsService`（内部状态串行化），由根 `AppModel`（§17）持有单一实例（替代全局静态单例）。原 `analytics.rs` + `commands.rs` 两文件合并成 `AnalyticsService.swift`。

文件布局（§1.5）：`MyMeeting/Analytics/`
```
AnalyticsService.swift   # actor，客户端 + 配置 + session + 全部 track_* 事件方法
```

#### 16.2.1 配置、会话与客户端

```swift
struct AnalyticsConfig: Sendable {
    var apiKey: String                  // default ""
    var host: String?                   // default "https://us.i.posthog.com"
    var enabled: Bool                   // default false
}

struct UserSession: Sendable {
    var sessionId: String               // "session_{uuid_v4}"
    var userId: String
    var startTime: Date
    var isActive: Bool
    init(userId: String)                // sessionId = "session_" + UUID().uuidString
    var durationSeconds: Int            // Int((Date.now - startTime))（向下取整秒）
}
```

```swift
actor AnalyticsService {
    private var client: PostHogSDK?          // 仅当 enabled && apiKey 非空才构造；否则 nil（所有 track 安全空转）
    private var config: AnalyticsConfig
    private var userId: String?              // identify 后才有值
    private var currentSession: UserSession?
    init(config: AnalyticsConfig) async      // enabled && !apiKey.isEmpty → 构造 client；否则 client=nil
}
```

**核心隐私设计（必须照实现）**：
- 只有 `config.enabled && !config.apiKey.isEmpty` 才构造真实 client；否则 `client == nil`，**所有 track 方法安全空转**（直接 `return`，不报错）。
- `isEnabled() -> Bool` == `config.enabled && client != nil`。
- **`trackEvent` 在 `userId` 尚未设置（未 identify）时不创建匿名用户**——记一条 `logger.warning("identify before track")` 并直接返回。即「在用户身份确定前不发任何业务事件」。`identify(userId:properties:)` 把 `userId` 存入内部状态，作为后续所有事件的归属（`distinct_id`）。
- `trackEvent` 给每条事件**自动附加**：`app_version`（= app 的 `CFBundleShortVersionString`，对应原 `env!("CARGO_PKG_VERSION")` 编译期版本）；若有活跃 session，再附 `session_id` 与 `session_duration`。

#### 16.2.2 通用方法与事件清单

通用方法（签名形态；事件用 PostHog `capture`，identify 用 `$identify`，set 用 `$set`）：

```swift
func identify(userId: String, properties: [String: String]? = nil) async    // $identify；存 userId
func trackEvent(_ eventName: String, properties: [String: String]? = nil) async  // userId 为 nil 则 warn 后 return
func startSession(userId: String) async -> String     // 建 UserSession，发 session_started，返回 sessionId
func endSession() async                                // 发 session_ended（带 session_id, session_duration），清 currentSession
func trackDailyActiveUser() async
func trackUserFirstLaunch() async
func getCurrentSession() -> UserSession?
func isSessionActive() -> Bool                         // currentSession?.isActive == true
func isEnabled() -> Bool                               // config.enabled && client != nil
func setUserProperties(_ properties: [String: String]) async   // $set
```

业务事件方法 → **事件名 + 关键属性（每条都自动带 `timestamp` = `Date.now` 的 RFC3339 字符串，对应原 `Utc::now().to_rfc3339()`；事件名与属性名逐字照抄）**：

| 方法（签名形态） | event_name | 关键属性 |
|---|---|---|
| `trackMeetingStarted(meetingId:meetingTitle:)` | `meeting_started` | meeting_id, meeting_title |
| `trackRecordingStarted(meetingId:)` | `recording_started` | meeting_id |
| `trackRecordingStopped(meetingId:durationSeconds:)` （`durationSeconds: UInt64?`） | `recording_stopped` | meeting_id, [duration_seconds] |
| `trackMeetingDeleted(meetingId:)` | `meeting_deleted` | meeting_id |
| `trackSettingsChanged(settingType:newValue:)` | `settings_changed` | setting_type, new_value |
| `trackAppStarted(version:)` | `app_started` | app_version |
| `trackFeatureUsed(featureName:)` | `feature_used` | feature_name |
| `trackSummaryGenerationStarted(modelProvider:modelName:transcriptLength:)` | `summary_generation_started` | model_provider, model_name, transcript_length |
| `trackSummaryGenerationCompleted(modelProvider:modelName:success:durationSeconds:errorMessage:)` | `summary_generation_completed` | model_provider, model_name, success, [duration_seconds], [error_message] |
| `trackSummaryRegenerated(modelProvider:modelName:)` | `summary_regenerated` | model_provider, model_name |
| `trackModelChanged(oldProvider:oldModel:newProvider:newModel:)` | `model_changed` | old_provider, old_model, new_provider, new_model |
| `trackCustomPromptUsed(promptLength:)` | `custom_prompt_used` | prompt_length |
| `trackMeetingEnded(...)`（见下） | `meeting_ended` | 见下 |
| `trackAnalyticsEnabled()` | `analytics_enabled` | — |
| `trackAnalyticsDisabled()` | `analytics_disabled` | — |
| `trackAnalyticsTransparencyViewed()` | `analytics_transparency_viewed` | — |
| `startSession` | `session_started` | session_id |
| `endSession` | `session_ended` | session_id, session_duration |
| `trackDailyActiveUser` | `daily_active_user` | user_id, date（`YYYY-MM-DD`） |
| `trackUserFirstLaunch` | `user_first_launch` | app_version |

`trackMeetingEnded` 完整参数（「一次会议结束」的汇总埋点，**隐私安全：只上报设备「类型」而非设备名**，把布尔/数值转字符串放进属性）：

```swift
func trackMeetingEnded(
    transcriptionProvider: String, transcriptionModel: String,
    summaryProvider: String, summaryModel: String,
    totalDurationSeconds: Double?, activeDurationSeconds: Double, pauseDurationSeconds: Double,
    microphoneDeviceType: String, systemAudioDeviceType: String,
    chunksProcessed: UInt64, transcriptSegmentsCount: UInt64, hadFatalError: Bool
) async
```

#### 16.2.3 初始化、隐私同意与生命周期

原 `commands.rs` 用 `static ANALYTICS_CLIENT: std::sync::Mutex<Option<Arc<AnalyticsClient>>>` 全局单例，每个命令在短临界区取 `Arc` 克隆释放锁后再 `.await`（避免持锁跨 await）。Swift 版用 `actor AnalyticsService` 天然解决并发，**单一实例由 `AppModel` 持有**（§17），不用全局静态。原「未初始化返回 `Analytics client not initialized`」语义在 Swift 版变为：实例始终存在，但 `client == nil` 时空转。

**初始化命令 `initAnalytics()`（含硬编码 PostHog 公钥，照抄）**：

```swift
func initAnalytics() async    // 用固定配置重建 client：
//   apiKey = "phc_cohhHPgfQfnNWl33THRRpCftuRtWx2k5svtKrkpFb04"
//   host   = "https://us.i.posthog.com"
//   enabled = true
// → 重置 config 并构造真实 client（PostHog 包：PostHogSDK.shared.setup(PostHogConfig(apiKey:host:))）

func disableAnalytics() async // enabled=false 且 client=nil（关闭采集；原把单例置 None）
```

**隐私同意语义（与通知子系统相反）**：分析 `enabled` **默认 false，只有显式 `initAnalytics()` 才开启采集**——符合「隐私优先」定位。隐私同意开关的最终落点就是：
- 开启 = 调 `initAnalytics()`；关闭 = 调 `disableAnalytics()`。
- 配套**三条审计事件**：`trackAnalyticsEnabled()`（开启时）、`trackAnalyticsDisabled()`（关闭时）、`trackAnalyticsTransparencyViewed()`（用户查看「我们采集什么」透明页时）。
- 这套同意开关在 UI 上对应设置面板的「Analytics / Telemetry」开关（§19），默认关闭。

其余命令（原 `commands.rs` 与客户端方法一一对应，参数 `&str`→`String`）直接是 `AnalyticsService` 的方法：`trackEvent`、`identify`(→`identifyUser`)、`isEnabled`、`isSessionActive`、`startSession`、`endSession`、`trackDailyActiveUser`、`trackUserFirstLaunch`，以及 16.2.2 表中全部业务事件方法。

生命周期接入点（由各章在用户同意后调用）：
- App 启动（§17）：若用户此前已同意，则 `await analytics.initAnalytics()` → `identify(userId:)`（userId 取设备/安装级匿名 id，存 `@AppStorage`）→ `startSession(userId:)` → `trackAppStarted(version:)` / `trackDailyActiveUser()`；首启则 `trackUserFirstLaunch()`（§21 首启引导）。
- 录音生命周期（§7）：`trackRecordingStarted/Stopped`、会议结束 `trackMeetingEnded(...)`。
- 摘要流程（§15）：`trackSummaryGenerationStarted/Completed`、`trackSummaryRegenerated`、`trackCustomPromptUsed`。
- 设置变更（§19）：`trackSettingsChanged`、`trackModelChanged`、`trackFeatureUsed`。
- App 退出/会议关闭：`endSession()`。

#### 16.2.4 PostHog 包 vs URLSession 自报（实现二选一）

- **方案 A（推荐）：PostHog Swift 包**（`import PostHog`）。`initAnalytics` 调 `PostHogSDK.shared.setup(PostHogConfig(apiKey:host:))`；`trackEvent` → `PostHogSDK.shared.capture(_:properties:)`；`identify` → `PostHogSDK.shared.identify(_:userProperties:)`；`setUserProperties` → `capture("$set", properties: ["$set": props])` 或 SDK 的 `$set` 接口。注意把 PostHog SDK **自动采集（autocapture / session replay / 应用生命周期事件）全部关闭**，只发本规格列出的事件，以保持「只上报这些、隐私可控」的契约。
- **方案 B：URLSession 自报**（无第三方依赖）。`trackEvent` 拼 JSON `{"api_key": <key>, "event": <name>, "distinct_id": <userId>, "properties": {...}}`，`POST` 到 `https://us.i.posthog.com/i/v0/e/`（或 `/capture/`），`Content-Type: application/json`。`identify` 发 `event="$identify"` + `"$set"` 属性。失败静默（埋点不应影响主流程），可加最简重试/丢弃。

无论哪种方案，16.2.1–16.2.3 的**行为契约不变**：默认不采集、未 identify 不发事件、自动附加 `app_version`/`session_id`/`session_duration`/`timestamp`、事件名与属性名逐字照抄。

---

### 16.3 与其他章节的交互点

- **数据库根**：原 §16.1「AppState/DatabaseManager 是全应用持久化的根」→ Swift 版由 `DatabasePool`（§3）+ 各 Repository 承担，不存在单一全局状态对象，也无「未 manage 即崩」陷阱。设置（如 analytics 同意、通知设置）落盘见 §16.1.2（JSON 文件）与 §3（GRDB settings 表）/§19（设置 UI）。
- **录音生命周期（§7）** 触发本章通知（`showRecordingStarted/Stopped/Paused/Resumed`、`showTranscriptionComplete`、`showSystemError`）与分析事件（`trackRecordingStarted/Stopped`、`trackMeetingEnded`）。
- **摘要服务（§15）** 触发 `trackSummaryGeneration*`、`trackSummaryRegenerated`、`trackCustomPromptUsed`。
- **设置/模型管理（§19）** 触发 `trackSettingsChanged`、`trackModelChanged`、`trackFeatureUsed`，并提供分析同意开关与「透明页」（`trackAnalyticsTransparencyViewed`）。
- **首启引导（§21）** 触发 `trackUserFirstLaunch`，并承接原 setup 的 `first-launch-detected`/`database-initialized` 语义（改为 `@Observable` 状态，不是字符串事件）。
- **App 装配（§17）** 持有 `NotificationService` 与 `AnalyticsService` 两个 actor 单实例，负责启动时 `notifications.initialize()`（默认 consent=true）与（用户同意后）`analytics.initAnalytics()`。
