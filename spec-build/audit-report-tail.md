
---

## 三、补全路线图（按波次执行）

> 顺序原则：先做"用户立即可感 + 后端已就绪 + 低成本"的，再做"整块缺失"的重活。

### 波次 1 · P0（先补这 6 个，做完先验收）
- **`UI-DETAIL-DELETE` / `UI-DETAIL-OPEN-FOLDER`**：纯 UI 接线，后端方法（`deleteMeeting`/`getMeetingMetadata`+`NSWorkspace`）已就绪，**最快见效**，直接解决你点名的两大抱怨。
- **`AUD-VAD-SILERO`**：把兜底的 RMS 门限换成 FluidAudio `VadManager`（Silero CoreML，已有 FluidAudio 依赖）——**直接提升转写质量**，解决你反馈的"部分杂乱"。
- **`ONB-01`**：补首启引导 4 步 UI（权限/模型/数据库导入选择/偏好）。
- **`SUM-01` + `MOD-04`（MLX 本地 AI）**：两条路任选——(A) 完整实现进程内 MLX（§13，引 4 个依赖，工作量大）；或 (B) **先做优雅降级**：把默认 provider 从 `builtin-ai` 改为 Ollama/云端，并在设置里清晰提示"内置 AI 即将支持"，避免"开箱默认不可用"。**建议先 (B) 止血，(A) 放波次 3。**

### 波次 2 · P1 UI 接线（后端已就绪，性价比最高）
- **会议详情/侧边栏**：可编辑标题(`updateMeetingTitle`)、转录搜索(`searchTranscripts` FTS5)、复制/导出 Markdown、笔记 tab(`MeetingNoteRepository`)、音频回放+点击段 seek、重生成/取消摘要(`SummaryService` cancel + `result_backup` 回退)、右键上下文菜单。
- **录音主页**：设备选择 UI、电平条(`LevelMonitor`)、音频后端选择(SCK/CoreAudio tap)、语言选择(放开 auto-translate 固定)、权限缺失警告卡。
- **设置/模型管理**：完整摘要 provider 配置（含自定义 OpenAI 端点测试 + 各家 key 存 Keychain）、转录 provider 配置（含云端流式 key）、Whisper/Parakeet 模型管理器 UI（列表/下载进度/删除/重试/取消）、录音/通知/分析偏好 UI。

### 波次 3 · 整块功能补全
- **云端流式转录**（§12 ElevenLabs Scribe v2 / AssemblyAI Universal-3 / Deepgram，`URLSessionWebSocketTask`）。
- **重转录**（§8，对已录会议换引擎/语言重转）。
- **MLX 本地 built-in AI 完整版**（§13，若波次 1 选了降级）。
- **双路 48k/16k 录音**（录音保留 48k 全量，转录 16k）。
- **模板驱动摘要塑形**、**PostHog 真接入**、虚拟化转录视图。

### 波次 4 · P2 打磨
- 置信度指示、分块进度、合规/蓝牙提示、说话人标注显示、富文本可编辑摘要、其余 P2 项。

---

## 四、需人工复核的点（审计员标注的不确定项，补全时先确认）

1. **说话人是否真写库**：`transcripts.speaker`（mic/system）当前录音链路是否真填充（BUILD-LOG 阶段3 把采样率统一 16k、管线直产转录段）。若恒为 `nil`，`UI-SPEAKER-LABEL` 需先在录音/落盘侧补标注，UI 才有意义。
2. **导入会议有无音频文件**：`UI-AUDIO-PLAYBACK`/`UI-DETAIL-OPEN-FOLDER` 依赖 `{folderPath}/audio.caf`；需确认**导入路径**是否生成 `folderPath` 与音频文件，否则导入会议无法回放/打开文件夹（应禁用按钮）。
3. **MeetingDetails 不携带 folderPath**：所有依赖录音文件夹路径的功能须额外调 `getMeetingMetadata` 取 `Meeting.folderPath`，或建议给 `MeetingDetails` 补 `folderPath` 字段统一。
4. **Qwen3-ASR 依赖坐标**：引擎本体已真实接入（非桩），但依赖坐标/版本与规格的 `soniqo/speech-swift 0.0.20` 是否一致、模型管理是否完整，需核对（见引擎区缺口）。
5. **录音 16k vs 48k**：当前录音被简化为 16k mono CAF，可正常回放/转写；是否严格还原"录音 48k 全量"双路，按你对音频保真的要求决定（波次 3）。
6. **MLX 依赖风险**：内置 AI 需 `mlx-swift-lm` + `mlx-swift-structured` + `swift-huggingface` + `swift-transformers` 四依赖，存在版本冲突与 Metal shader 长编译风险，先确保 `project.yml` 能解析编译通过再写逻辑。

---

## 五、缺口明细（按区 + 按优先级 P0→P2）

下列每条含：**状态 · 规格出处 · 期望 · 现状(精确到 文件:行) · 补全做法(可复用的已有方法)**。这是给 CC 逐项实施的清单。
