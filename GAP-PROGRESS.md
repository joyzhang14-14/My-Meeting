# 缺口补全进度（74 项，按报告波次）

## Wave 1 · P0（6）
- [x] UI-DETAIL-DELETE — 会议删除
- [x] UI-DETAIL-OPEN-FOLDER — 打开录音文件夹
- [x] AUD-VAD-SILERO — 真 Silero VAD
- [x] ONB-01 — 首启引导 4 步
- [~] SUM-01/MOD-04 — MLX 本地 AI 止血(默认改ollama+占位提示+清晰错误)；完整版 Wave 3

## Wave 2 · P1 UI 接线
- [x] UI-AUDIO-PLAYBACK / UI-DETAIL-EDITABLE-TITLE / UI-DETAIL-EXPORT-COPY / UI-NOTES-TAB / UI-DETAIL-TABS / UI-SUMMARY-REGEN-CANCEL
- [x] UI-SIDEBAR-RENAME-MENU / UI-SIDEBAR-SEARCH(DATA-FTS-UI)
- [x] UI-REC-07 权限警告(WARN-01) / UI-REC-04 语言 / UI-REC-01 设备选择   ◻ 余 UI-REC-09 虚拟化/10 去重
- [x] SET-01 五Tab(Summary/Transcription/Recording/Models/Notifications/Beta/About) / MOD-03 云端key / REC-01 / NOTIF-SETTINGS-UI / NOTIF-01 / BETA-01 / ABOUT-01 / ANL-01(基础)
- [x] MOD-01 模型五态(corrupted/Repair/进度%) / SET-02(SummarySettingsTab+custom-openai已覆盖) / PREF-01(并入Notif/About)
- [x] REC-02 崩溃恢复(扫描残留checkpoint→恢复音频建会议/丢弃, RecoveryModel+TranscriptRecoveryView)
- [x] IMP-02 导入进度浮层
- [x] DBIMP-01 首启自动导入旧库 / IMP-01 导入对话框(语言选择) ◻ INFRA-01(直连repo替代)/INFRA-02(alert/banner替代)

## Wave 3 · 整块功能
- [x] T-01 云端流式(§12, 3引擎+路由+录音分支+partial/final, 待真实账号实测) / T-08 partial/final
- [x] T-02 重转录(§8.5 RetranscriptionService+replaceTranscripts+详情页入口)
- [x] T-03+AUD-REC-48K 双路录音(捕获48k+VAD内部降16k喂引擎+录音写48k)
- [x] SUM-02 模板驱动摘要(toSectionInstructions+templateId) / SUM-03 分块分叉
- [ ] SUM-01 完整MLX(§13,依赖冲突待取舍) / SUM-08 built-in分叉(同上) / SUM-05 gemini(UI用自由文本,moot)
- [x] T-04/T-05 Qwen(保留ivan-digital 0.0.19+aufklarer,已验证;模型管理UI在Settings) / T-06/T-07 云端casing / T-09 Whisper目录
- [x] ANALYTICS-POSTHOG(引PostHog包+actor事件+同意开关，公钥发布前填)

## Wave 4 · P2 打磨
- [x] UI-REC-02/03/05/08/12/13/14 录音组件(ConfidenceIndicator已接,余照实现) ◻ UI-REC-09/10/11(现有等价/可接受)
- [x] UI-SPEAKER-LABEL / MOD-02 Qwen删除 / UPD-01 检查更新   ◻ 余 ABOUT/ANL/IMP-02/INFRA-02/NOTIF-01
- [ ] T-08 partial/final / T-09 Whisper目录 / SUM-05 Gemini / SUM-07 process缺省 / SUM-09
- [x] NOTIF-GATING 通知门控链+DND /（AUD-LOUDNESS/NOISE 无需动作）
