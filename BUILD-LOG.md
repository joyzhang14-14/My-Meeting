# BUILD-LOG · Meetily Swift 复刻构建日志

记录每阶段做了什么、做了哪些假设/偏离、哪些标「待 Xcode 实测确认」需后续验证。

环境：macOS 26.5 · Xcode 26.1.1 · Swift 6.2.1 · arm64 · xcodegen 已装。

---

## 阶段 1 · 脚手架（§2）

### 已做
- 建完整目录树（App/Models/Persistence/Audio/.../Views/Resources/Support）。
- 装配文件：`.gitignore`、`CLAUDE.md`（均按 §2.9/§2.15 照搬，且 .xcodeproj 与 CLAUDE.md 入 .gitignore）。
- `Support/Info.plist`、`Support/MyMeeting.entitlements`、`Support/Signing.xcconfig`（照搬 §2.6/§2.7/§2.8）。
- `project.yml`（XcodeGen，§2.14）。
- App 层源码：`MyMeetingApp.swift`（3 Scene + .commands）、`AppDelegate.swift`（启动序列骨架）、
  `AppModel.swift`（根状态，增量聚合）、`AppConstants.swift`、`OnboardingModel.swift`（§2.11 全量）、
  `UpdaterService.swift`（Sparkle，§2.12）、`MenuBarController.swift`（菜单栏）、
  `Views/RootView.swift` + `Views/SettingsView.swift`（占位）。

### 假设 / 偏离（重要）
1. **依赖增量加载**：project.yml 当前只含 `GRDB` + `Sparkle`，其余重型 ML 依赖
   （WhisperKit/FluidAudio/speech-swift/mlx-swift-lm/mlx-swift-structured/swift-huggingface/
   swift-transformers/onnxruntime/PostHog）随对应模块（§9-§16）逐步加入。
   **原因**：ML 依赖体量巨大、编译极慢，且规格多处标「待实测」；增量加载可保证每模块快速编译自检、
   尽早暴露 API 不符。**最终 project.yml 与 §2.14 一致。**
2. **本地 ad-hoc 签名**：新增 `Support/Signing.local.xcconfig`（不入库）做 `CODE_SIGN_IDENTITY = -`，
   使本地无 Developer ID 证书也能编译/运行。CI/发布仍走 Signing.xcconfig 的 Developer ID。
3. **AppModel 增量聚合**：当前仅 `onboarding`/`updater`/`languagePreference`；`db`/`recording`/
   `transcription`/`summary`/`notifications`/`analytics` 随各章接入。
4. **OnboardingModel.completeOnboarding**：步骤 1/2（SettingsRepository 写库）留 TODO，待 §3 数据层接入后补全；当前仅置完成位。
5. **AppDelegate 启动序列**：仅日志骨架；建库/通知/prewarm/ModelManager/模板目录随各模块接入。
6. **Info.plist 的 SUFeedURL/SUPublicEDKey**：占位（example.com / 空），发布前需填真实值。

### 待 Xcode 实测确认
- Sparkle `SPUStandardUpdaterController(startingUpdater: true)` 在空 `SUPublicEDKey` 下启动行为
  （应只是更新不可用、不崩溃）；若运行崩溃则改 `startingUpdater: false`。
