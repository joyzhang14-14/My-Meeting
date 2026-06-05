# MyMeeting 复刻 TODO（按 SPEC §1.7 八阶段）

## 阶段 1 · 脚手架（§2）
- [x] 目录树 + .gitignore + CLAUDE.md + Support 配置（Info.plist/entitlements/Signing.xcconfig）
- [x] project.yml（XcodeGen，增量加依赖）
- [x] @main App 入口 + Scene 组合 + AppDelegate 启动序列骨架
- [x] AppModel / AppConstants / OnboardingModel / UpdaterService / MenuBarContent
- [x] 空窗口 + 菜单栏图标可编译启动（xcodegen generate + xcodebuild build）✅ BUILD SUCCEEDED

## 阶段 2 · 数据层 GRDB（§3）
- [x] DatabasePool + prepareDatabase（PRAGMA）
- [x] DatabaseMigrator 全部 10 个 migrations
- [x] Record 类型（Meeting/Transcript/SummaryProcess/TranscriptChunk/Settings/TranscriptSettings/MeetingNote）
- [x] Repository（Meeting/Profile/Settings…）+ FTS5 + ValueObservation
- [x] 首启检测/旧库导入（DatabaseSetup）
- [x] AppModel.db 接入 + AppDelegate 建库 + 退出 checkpoint + OnboardingModel 写库补全

## 阶段 3 · 音频系统（§4-§7）
- [x] §4 设备发现/热插拔/蓝牙/硬件画像
- [x] §5 捕获（AVAudioEngine 麦克风 + ScreenCaptureKit 系统音频 + AVAudioConverter）
- [x] §6 管线（vDSP 混音/ducking/limiter + VAD + 电平监控）
- [x] §7 录音编排/状态机/落盘 CAF/增量保存/偏好

## 阶段 4 · 转录引擎（§9-§10）
- [x] §9 TranscriptionEngine 协议 + WhisperKit 引擎 + 模型管理
- [x] §10 FluidAudio Parakeet 引擎 + 模型管理

## 阶段 5 · SwiftUI 实时闭环（§17-§18）
- [x] §17 App 框架/导航/全局状态模型
- [x] §18 录音控制 + TranscriptView 实时显示（录音→转录闭环）

## 阶段 6 · LLM 与摘要（§11-§15）
- [x] §14 云端 LLM provider 客户端 + 统一抽象 + Keychain
- [ ] §13 摘要引擎 + MLX built-in AI + 模板系统
- [x] §15 SummaryService 分块/结构化/聚合/状态
- [ ] §11 Qwen3-ASR（MLX）+ Canary（占位）
- [ ] §12 云端流式转录（ElevenLabs/AssemblyAI/Deepgram）
- [ ] §20 富文本摘要渲染/编辑器/侧边栏/会议详情

## 阶段 7 · 外围（§16, §19, §21, §8）
- [x] §16 通知（UserNotifications）+ 分析（consent-gated 日志桩）
- [ ] §19 模型管理与设置面板
- [ ] §21 首启引导/导入/更新/基础组件
- [x] §8 音频导入（解码/VAD/逐段转录/落库）+ 文件选择 UI
- [ ] §22 服务层/工具库/类型契约

## 阶段 8 · 打包与更新（§2 末）
- [ ] Sparkle 集成（已骨架）/ 签名 / 公证 / CI release.yml

## 最终验收
- [ ] 整个 app `xcodebuild` 成功
- [ ] 能启动
