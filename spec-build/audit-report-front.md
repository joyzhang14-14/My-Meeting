# Meetily Swift 项目 · 功能缺口审计与补全报告

> 审计对象：CC 按《Meetily Swift 复刻规格说明》复刻出的 Swift 项目（`/Users/joyzhang14/Projects/My-Meeting`，92 个 .swift / 7808 行）。
> 审计方法：6 名代码审计员**逐文件深读实际代码**，对照规格各章 + CC 的 `BUILD-LOG.md`，精确判定每个功能点是「缺失 / 桩 / 不完整 / 损坏」并给出可直接实施的补全做法（精确到 `文件:行` 与可复用的已有方法）。
> 共发现 **74 个缺口**（P0 核心 6 · P1 重要 34 · P2 打磨 34）。

---

## 一、执行摘要

### 总体判断

| 层 | 完成度 | 评价 |
|---|---|---|
| **后端 / 服务层**（数据 GRDB、音频管线/录音、转录引擎、摘要、云端 provider、通知后端） | 约 **70–80%** | 大体正确、能编译、跑通"导入→转写→落库→摘要"闭环。**多数功能的后端方法已就绪**（删除/改名/搜索/笔记/取消/备份回退等）。 |
| **UI 层**（§17–§21） | 约 **25%** | **全项目最弱**。`Views/` 只有 6 个文件，原项目几十个组件大量未建。你抱怨的删除/查看原数据/改名/搜索/导出/笔记/回放等全部确认缺失。 |
| **整块缺失的子系统** | — | 本地 MLX built-in AI（§13）、云端流式转录（§12）、重转录（§8）、首启引导 UI（§21）、真 Silero VAD、双路 48k 录音。 |

**核心结论**：问题**不在于后端没做**，而在于 **UI 没把已经做好的后端能力接出来**，外加几个整块子系统被 CC 主动延后。**好消息**：74 个缺口里大量 UI 项的后端方法（`MeetingRepository.deleteMeeting/updateMeetingTitle`、`TranscriptRepository.searchTranscripts`、`MeetingNoteRepository`、`SummaryService` 取消/`result_backup` 回退等）**都已存在**，补全主要是写 SwiftUI 视图 + 接线，**成本低、见效快**。

### 缺口分布

| 审计区 | P0 | P1 | P2 | 小计 |
|---|---|---|---|---|
| UI：会议详情 + 侧边栏 + 列表操作（**你的重点**） | 2 | 8 | 2 | 12 |
| UI：录音主页 + 实时转录 + 设备/电平/语言/警告 | 0 | 5 | 9 | 14 |
| UI：设置 + 模型管理 + 引导 + 导入 + 更新 | 2 | 11 | 8 | 21 |
| 转录引擎完整性（Qwen3/云端流式/重转录/双路） | 0 | 3 | 6 | 9 |
| 摘要 + 本地 LLM(MLX) + 模板 + 结构化输出 | 1 | 4 | 4 | 9 |
| 音频深度 + 数据接线 + 通知 + 分析 | 1 | 3 | 5 | 9 |
| **合计** | **6** | **34** | **34** | **74** |

### P0 缺口（核心，必须先补）

| ID | 缺口 | 一句话 |
|---|---|---|
| `UI-DETAIL-DELETE` | 会议删除完全缺失 | 侧边栏/详情页均无删除入口（`deleteMeeting` 后端已就绪，缺 UI） |
| `UI-DETAIL-OPEN-FOLDER` | 查看原数据/打开录音文件夹缺失 | 无 `NSWorkspace.open(folderPath)` 跳转，看不到原始 transcript/音频 |
| `ONB-01` | 首启引导 4 步 UI 全缺 | 只有状态机 `OnboardingModel`，无任何引导视图 |
| `MOD-04` | Built-in AI(MLX) 模型管理 UI 与入口缺失 | 设置里无内置 AI 模型下载/管理 |
| `SUM-01` | 整块本地 MLX 内置 AI 缺失 | 默认 provider `builtin-ai` 不可用，需手动改云端/Ollama |
| `AUD-VAD-SILERO` | 真 Silero VAD 缺失 | 全程用 RMS 能量门限兜底——**正是你反馈"转写部分杂乱"的根因** |

---

## 二、给 CC 的补全指令（可直接复制）

把本报告（`Meetily Swift 缺口补全报告.md`）连同规格 `SPEC.md` 一起交给 CC，用下面这段：

```
请阅读项目根的「Meetily Swift 缺口补全报告.md」和 SPEC.md。本项目后端大体可用，但 UI 严重不全、有几块子系统缺失。请按报告把 74 个缺口逐项补全。

执行规则：
1. **先 P0、再 P1、最后 P2**，按报告「三、补全路线图」的波次顺序做。每补一个缺口就提交一次（git commit，type(scope): subject）。
2. **优先接线、不要重造**：报告每条「补全做法」都标了可复用的**已存在**的 Repository/Service/Engine 方法和 文件:行。补 UI 前先 grep 确认该方法签名，直接调用，不要重写后端。
3. **每补完一个模块就编译自检**：`xcodegen generate` 后跑 `xcodebuild -scheme MyMeeting -destination 'platform=macOS' build`，自己修编译错误再继续。**新增/删除/重命名 .swift 文件后必跑 xcodegen generate**。
4. 遵守 SPEC.md 的全部铁律（GRDB 字典命名参数、不可重入、SCK 默认、XcodeGen、非沙盒、macOS 26 + Apple Silicon）。
5. 报告里标「需人工复核」的点（见第四节），先按报告的合理假设实现并在 commit message 注明，遇到真冲突再停下问我。
6. 整块缺失的子系统（MLX 本地 AI §13、云端流式 §12、重转录 §8）按 SPEC.md 对应章节实现；MLX 涉及 4 个重型依赖，先确认 project.yml 能解析编译通过再写逻辑。Canary-Qwen 保持占位跳过。

每完成一个波次，简要汇报：补了哪些缺口、编译是否通过、哪些做了假设。P0 波次做完先让我验收再继续。
```

---
