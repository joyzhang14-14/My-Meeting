import SwiftUI
import Observation
import GRDB
import OSLog
import AVFoundation

/// 云端自测用线程安全收集器。
actor CloudCollector { private var t: [String] = []; func add(_ s: String) { t.append(s) }; func all() -> [String] { t } }

/// 根状态聚合（替代原 7 个 React Context）。所有设置/转译/操作均经主窗口，不依赖独立 Settings Scene。
@MainActor @Observable
final class AppModel {
    let database: AppDatabase
    let onboarding = OnboardingModel()
    let updater = UpdaterService()
    let recordingState: RecordingStateModel
    let transcription: TranscriptionService
    let recordingManager: RecordingManager
    let summary: SummaryService
    let notifications = NotificationService()
    let analytics = AnalyticsService()
    let importService = AudioImportService()
    let retranscriptionService = RetranscriptionService()   // §8.5
    let recovery = RecoveryModel()                            // REC-02
    var showRecovery = false
    var retranscribing = false
    var languagePreference: String = UserDefaults.standard.string(forKey: "primaryLanguage") ?? "auto"
    var transcriptProvider: String = ConfigStore.shared.config.transcription.provider   // 当前转录引擎（语言选项据此过滤）
    var selectedLanguages: [String] = ConfigStore.shared.config.transcription.languages   // 卡片多选语言(有序,首个=主语言;空=Auto Detect)

    // 导航（in-window）
    enum Route: Equatable { case home, meeting(String), settings }
    var selectedMeetingID: String?
    var showSettings = false
    var showOnboarding = false
    var meetings: [Meeting] = []
    var searchText = ""
    var searchResults: [TranscriptSearchResult] = []
    var selectedMic: AudioDevice?       // UI-REC-01；nil=默认
    var selectedSystem: AudioDevice?
    var expectedSpeakerIDs: Set<String> = []   // 会前选的预期与会者（声纹 id），空=匹配全部已录
    var micEnabled = true                       // 录麦克风（false=Off，只录系统声音）
    var systemEnabled = true                    // 录系统声音（false=Off，只录麦克风）
    var transcriptConfigTick = 0                // 套用模板后 +1 → 卡片引擎区据此从 ConfigStore 同步显示
    var pendingTemplate: RecordingTemplate?     // 本次录音/导入来自哪个模板（存 template_name + 自动摘要设置）

    // 瞬时状态
    var statusMessage: String?
    var errorMessage: String?
    var importing = false
    var importProgress: Double?
    var modelDownloadProgress: Double?
    var transcriptionModelReady = false
    var startingRecording = false       // 启动录音中（模型加载可能耗时）；防重复点击 + UI 反馈
    var stoppingRecording = false       // 停止录音中（flush 较慢）；防连点导致重复保存

    var dbPool: DatabasePool { database.dbPool }
    private let log = Logger(subsystem: AppConstants.bundleID, category: "app")
    private var meetingsObservation: AnyDatabaseCancellable?

    init() {
        _ = ConfigStore.shared   // 早期初始化：读 ~/.mymeeting/config.toml → 填充快照（供后续设置读取）
        do {
            self.database = try DatabaseSetup.bootstrap()
        } catch {
            Logger(subsystem: AppConstants.bundleID, category: "app").fault("db bootstrap failed: \(error.localizedDescription, privacy: .public)")
            fatalError("Database bootstrap failed: \(error)")
        }
        let sm = RecordingStateModel()
        self.recordingState = sm
        let ts = TranscriptionService(dbPool: database.dbPool)
        self.transcription = ts
        self.recordingManager = RecordingManager(stateModel: sm, transcription: ts)
        self.summary = SummaryService(dbPool: database.dbPool)
        AppRuntime.model = self
        startMeetingsObservation()
    }

    /// 启动：请求权限（弹窗）、预热、刷新模型就绪状态。
    func bootstrap() async {
        if let liveFile = ProcessInfo.processInfo.environment["MEETILY_SELFTEST_LIVE"] {
            await runSelfTestLive(file: liveFile)   // 无头验证实时管线
            return
        }
        if let cloud = ProcessInfo.processInfo.environment["MEETILY_SELFTEST_CLOUD"] {
            await runSelfTestCloud(provider: cloud)  // 无头验证云端流式链路(指向本地 mock)
            return
        }
        if let testFile = ProcessInfo.processInfo.environment["MEETILY_SELFTEST_IMPORT"] {
            await runSelfTest(file: testFile)   // 自测跳过权限弹窗（导入不需要）
            return
        }
        await notifications.initialize()
        // 提前请求权限：屏幕录制先行（避免麦克风弹窗阻塞），让 app 注册进 TCC 列表，不被引导拦截。
        _ = await PermissionService.requestScreenRecording()
        _ = await PermissionService.requestMicrophone()
        // 首启引导：未完成则进引导。
        let status = await onboarding.statusOrDefault()
        if !status.completed {
            showOnboarding = true
            await refreshModelReady()
            return
        }
        requestNotificationsInBackground()    // 通知可选，后台异步，不阻塞启动
        await refreshModelReady()
        recovery.scan()                       // REC-02：检测崩溃残留录音
        showRecovery = !recovery.items.isEmpty
        try? await transcription.prewarm()
    }

    /// 完成首启引导：写默认配置 + 退出引导 + 预热。
    func finishOnboarding() async {
        try? await onboarding.completeOnboarding(model: "gemma3:1b", db: dbPool)
        showOnboarding = false                 // 先退出引导，绝不被通知授权阻塞（通知可有可无）
        await refreshModelReady()
        requestNotificationsInBackground()     // 后台异步，hang/拒绝都不影响进主界面
        try? await transcription.prewarm()
    }

    /// 通知授权后台触发（可选功能；不 await，避免授权挂起卡住流程）。
    private func requestNotificationsInBackground() {
        Task { await notifications.setConsent(true); _ = await notifications.requestAuthorization() }
    }

    /// 调试自测（env MEETILY_SELFTEST_IMPORT 驱动）：确保模型→导入→记日志。
    private func runSelfTest(file: String) async {
        let env = ProcessInfo.processInfo.environment
        let provider = env["MEETILY_SELFTEST_PROVIDER"] ?? "parakeet"
        if let lang = env["MEETILY_SELFTEST_LANGUAGE"] { setLanguage(lang) }
        let modelId: String
        switch provider {
        case "localWhisper": modelId = AppConstants.defaultWhisperModel
        case "qwen3-asr": modelId = env["MEETILY_SELFTEST_QWEN_MODEL"] ?? AppConstants.defaultQwenModel
        default: modelId = AppConstants.defaultParakeetModel
        }
        print("SELFTEST start provider=\(provider) lang=\(languagePreference) model=\(modelId)")
        try? await SettingsRepository(dbPool: dbPool).saveTranscriptConfig(provider: provider, model: modelId)
        if !(await transcription.isModelAvailable()) {
            print("SELFTEST downloading \(modelId)…")
            if provider == "qwen3-asr" {
                try? await transcription.qwen.downloadModel(modelId, progress: { p in
                    if Int(p * 100) % 10 == 0 { print("SELFTEST qwen download \(Int(p*100))%") }
                })
            } else {
                await downloadTranscriptionModel()
            }
        }
        await refreshModelReady()
        print("SELFTEST modelReady=\(transcriptionModelReady)")
        await importAudio(url: URL(fileURLWithPath: file))
        print("SELFTEST done meetings=\(meetings.count) selected=\(selectedMeetingID ?? "nil") error=\(errorMessage ?? "none")")
    }

    /// 无头自测：验证「实时」转录链路（非导入），env MEETILY_SELFTEST_LIVE 驱动。
    private func runSelfTestLive(file: String) async {
        let env = ProcessInfo.processInfo.environment
        let provider = env["MEETILY_SELFTEST_PROVIDER"] ?? "localWhisper"
        if let lang = env["MEETILY_SELFTEST_LANGUAGE"] { setLanguage(lang) }
        let modelId: String
        switch provider {
        case "qwen3-asr": modelId = AppConstants.defaultQwenModel
        case "parakeet": modelId = AppConstants.defaultParakeetModel
        default: modelId = AppConstants.defaultWhisperModel
        }
        try? await SettingsRepository(dbPool: dbPool).saveTranscriptConfig(provider: provider, model: modelId)
        if !(await transcription.isModelAvailable()) { print("SELFTEST-LIVE downloading \(modelId)…"); await downloadTranscriptionModel() }
        await refreshModelReady()
        guard let samples = Self.decode48kMono(URL(fileURLWithPath: file)) else { print("SELFTEST-LIVE decode failed"); return }
        print("SELFTEST-LIVE start provider=\(provider) lang=\(languagePreference) samples=\(samples.count)")
        let lang = resolveTranscriptionLanguage(languagePreference).language
        let texts = await recordingManager.selfTestLivePipeline(samples48k: samples, language: lang)
        let report = "provider=\(provider) segs=\(texts.count)\n" + texts.map { "LIVE| \($0)" }.joined(separator: "\n") + "\n"
        try? report.write(to: URL(fileURLWithPath: "/tmp/mm_live_result.txt"), atomically: true, encoding: .utf8)
        print("SELFTEST-LIVE done segs=\(texts.count)")
    }

    /// 无头自测：验证云端流式链路（连接→发PCM→收响应→解析→出段），指向本地 mock WS（env MEETILY_SELFTEST_CLOUD）。
    private func runSelfTestCloud(provider: String) async {
        let urlStr = ProcessInfo.processInfo.environment["MEETILY_SELFTEST_CLOUD_URL"] ?? "ws://127.0.0.1:8765"
        let cfg = StreamingConfig(apiKey: "test-key", language: nil, region: nil, overrideURL: URL(string: urlStr))
        let engine: any StreamingTranscriptionEngine
        switch provider {
        case "assemblyai": engine = AssemblyAIStreamingEngine()
        case "elevenlabs": engine = ElevenLabsStreamingEngine()
        default: engine = DeepgramStreamingEngine()
        }
        let box = CloudCollector()
        let stream = engine.segments
        let collect = Task { for await s in stream { await box.add("\(s.kind.rawValue):\(s.text)") } }
        do { try await engine.connect(config: cfg) }
        catch { try? "connect failed: \(error.localizedDescription)".write(toFile: "/tmp/mm_cloud_result.txt", atomically: true, encoding: .utf8); return }
        let pcm = pcm16Data(from: [Float](repeating: 0.05, count: 1600))
        for _ in 0..<6 { await engine.push(pcm16: pcm); try? await Task.sleep(for: .milliseconds(60)) }
        await engine.flush()
        try? await Task.sleep(for: .seconds(3))
        await engine.finish()
        collect.cancel()
        let got = await box.all()
        let report = "provider=\(provider) segs=\(got.count)\n" + got.joined(separator: "\n") + "\n"
        try? report.write(toFile: "/tmp/mm_cloud_result.txt", atomically: true, encoding: .utf8)
        print("SELFTEST-CLOUD done segs=\(got.count)")
    }

    /// 解码任意音频文件为 48k 单声道 Float（自测用）。
    private static func decode48kMono(_ url: URL) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: f.processingFormat, to: target),
              let inBuf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        do { try f.read(into: inBuf) } catch { return nil }
        let outCap = AVAudioFrameCount(Double(inBuf.frameLength) * 48_000 / f.processingFormat.sampleRate) + 1024
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCap) else { return nil }
        var err: NSError?; var done = false
        conv.convert(to: outBuf, error: &err) { _, status in
            if done { status.pointee = .noDataNow; return nil }
            done = true; status.pointee = .haveData; return inBuf
        }
        guard err == nil, let ch = outBuf.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(outBuf.frameLength)))
    }

    func refreshModelReady() async {
        transcriptionModelReady = await transcription.isModelAvailable()
    }

    // MARK: - 导航

    func openHome() { selectedMeetingID = nil; showSettings = false }
    func openSettings() { showSettings = true; selectedMeetingID = nil }
    func openMeeting(_ id: String) { selectedMeetingID = id; showSettings = false }

    func setLanguage(_ lang: String) {
        languagePreference = lang
        UserDefaults.standard.set(lang, forKey: "primaryLanguage")
    }

    /// 卡片多选语言（有序，第一个=主语言；空=Auto Detect）。≥2 个=锁定在这些语言内，
    /// 引擎逐段在集合中检测、主语言粘滞（不冒第三种、减少中文夹英文词被误判成英文）。
    /// 落 config.transcription.languages（WhisperEngine 读取约束），派生单值给引擎参数（1个=强制，否则 auto）。
    func setLanguages(_ langs: [String]) {
        selectedLanguages = langs
        ConfigStore.shared.update { $0.transcription.languages = langs }   // 同步写，applyTemplate 后快照即时正确
        setLanguage(langs.count == 1 ? langs[0] : "auto")
    }

    /// 切换转录引擎后同步：更新当前 provider，并把不被新引擎支持的语言回落到 auto。
    func setTranscriptProvider(_ provider: String) {
        transcriptProvider = provider
        if !Languages.supported(for: provider).contains(where: { $0.code == languagePreference }) {
            setLanguage("auto")
        }
    }

    /// FTS5 全文搜索（DATA-FTS-UI / UI-SIDEBAR-SEARCH）。
    func search(_ q: String) async {
        let t = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { searchResults = []; return }
        searchResults = (try? await TranscriptRepository(dbPool: dbPool).searchTranscripts(query: t)) ?? []
    }

    /// 删除会议（ON DELETE CASCADE 自动清 transcripts/summary）；删当前选中则回首页。
    func deleteMeeting(_ id: String) async {
        do {
            _ = try await MeetingRepository(dbPool: dbPool).deleteMeeting(id: id)
            if selectedMeetingID == id { openHome() }
        } catch {
            errorMessage = "Delete failed: \(error.localizedDescription)"
        }
    }

    /// 改会议标题。
    func renameMeeting(_ id: String, to newTitle: String) async {
        let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        do { _ = try await MeetingRepository(dbPool: dbPool).updateMeetingTitle(id: id, newTitle: t) }
        catch { errorMessage = "Rename failed: \(error.localizedDescription)" }
    }

    // MARK: - 录音

    func startRecording(meetingName: String?) async {
        // 防重复 start：已在录音/正在启动（模型加载可能耗时十几秒）时忽略，避免 notIdle 报错。
        guard !startingRecording, recordingState.phase == .idle else { return }
        startingRecording = true
        defer { startingRecording = false }
        errorMessage = nil
        guard micEnabled || systemEnabled else {
            errorMessage = "Both microphone and system audio are off — enable at least one source."
            return
        }
        if micEnabled {   // 只录系统声音时不需要麦克风权限
            guard await PermissionService.requestMicrophone() else {
                errorMessage = "Microphone permission required. Please allow My Meeting in System Settings → Privacy & Security → Microphone."
                return
            }
        }
        if systemEnabled { _ = await PermissionService.requestScreenRecording() }
        guard await transcription.isModelAvailable() else {
            errorMessage = "No transcription model downloaded yet. Please download a model in Settings → Models."
            return
        }
        let (lang, task) = resolveTranscriptionLanguage(languagePreference)
        do {
            try await recordingManager.start(mic: selectedMic, system: selectedSystem,
                                             micEnabled: micEnabled, systemEnabled: systemEnabled,
                                             meetingName: meetingName, language: lang, task: task)
            await notifications.showRecordingStarted(meetingName: meetingName)
            analytics.trackRecordingStarted()
        } catch {
            errorMessage = "Unable to start recording: \(error.localizedDescription)"
        }
    }

    func pauseResume() async {
        do {
            if recordingState.isPaused { try await recordingManager.resume() }
            else { try await recordingManager.pause() }
        } catch { errorMessage = "\(error.localizedDescription)" }
    }

    func stopRecording() async {
        // 防重入：stop 较慢(flush+卸载模型)，连点两次会跑两遍→读到同一份 liveSegments→存出两个会议。
        guard !stoppingRecording, recordingState.phase != .idle else { return }
        stoppingRecording = true
        defer { stoppingRecording = false }
        let rs = recordingState
        let segs = rs.liveSegments
        let name = rs.meetingName ?? "Meeting"
        // 用 stop() 的返回值取 folder —— meetingFolderURL 是 stop() 内部才设的，提前读会是 nil（导致 folder_path 空、回放找不到音频）。
        let result = try? await recordingManager.stop()
        let folder = result?.folderURL?.path
        await notifications.showRecordingStopped()
        if !segs.isEmpty {
            if let mid = try? await TranscriptRepository(dbPool: dbPool)
                .saveTranscript(meetingTitle: name, segments: segs, folderPath: folder, templateName: pendingTemplate?.name) {
                openMeeting(mid)
                // 会后自动分组：仅在有音频 + 分离模型已下载时（否则留详情页手动）
                if folder != nil, DiarizationService.isDownloaded {
                    Task { await identifySpeakers(meetingID: mid) }
                }
                autoSummarizeIfNeeded(meetingID: mid, transcriptText: segs.map(\.text).joined(separator: "\n"))
            }
        }
        rs.liveSegments = []
        pendingTemplate = nil
    }

    // MARK: - 导入

    func importAudio(url: URL, languageOverride: String? = nil) async {
        errorMessage = nil
        guard importService.validate(url: url) else { errorMessage = "Unsupported audio format."; return }
        guard !importing else { return }
        guard await transcription.isModelAvailable() else {
            errorMessage = "No transcription model downloaded yet. Please download a model in Settings → Models."
            return
        }
        importing = true; importProgress = 0; statusMessage = "Decoding audio…"
        defer { importing = false; importProgress = nil; statusMessage = nil }
        let (lang, task) = resolveTranscriptionLanguage(languageOverride ?? languagePreference)
        do {
            let engine = try await transcription.resolveEngine()
            let mid = try await importService.start(
                sourceURL: url, title: nil, engine: engine, dbPool: dbPool,
                language: lang, task: task,
                progress: { pct, msg in
                    Task { @MainActor in self.importProgress = Double(pct) / 100; self.statusMessage = msg }
                })
            if let tn = pendingTemplate?.name { try? await MeetingRepository(dbPool: dbPool).setTemplateName(id: mid, name: tn) }
            openMeeting(mid)
            if pendingTemplate?.autoSummarize == true, let d = try? await MeetingRepository(dbPool: dbPool).getMeeting(id: mid) {
                autoSummarizeIfNeeded(meetingID: mid, transcriptText: d.transcripts.map(\.text).joined(separator: "\n"))
            }
        } catch {
            errorMessage = "Import failed: \(error.localizedDescription)"
        }
        pendingTemplate = nil
    }

    /// 重转录已有会议（§8.5）：用当前 provider + 指定语言对 audio.caf 重转并覆盖。
    func retranscribe(meetingID: String, language: String) async {
        guard !retranscribing else { return }
        errorMessage = nil; retranscribing = true; statusMessage = "Re-transcribing…"
        defer { retranscribing = false; statusMessage = nil; importProgress = nil }
        let (lang, task) = resolveTranscriptionLanguage(language)
        do {
            let engine = try await transcription.resolveEngine()
            try await retranscriptionService.start(
                meetingID: meetingID, dbPool: dbPool, engine: engine, language: lang, task: task,
                progress: { pct, msg in Task { @MainActor in self.importProgress = Double(pct)/100; self.statusMessage = msg } })
        } catch {
            errorMessage = "Re-transcription failed: \(error.localizedDescription)"
        }
    }

    // MARK: - 说话人识别（说话人分离 + 命名回溯）

    let speakerService = SpeakerIdentificationService()
    var identifyingSpeakers = false

    /// 对会议音频做说话人分离，给每段转写打 Speaker 标签。
    func identifySpeakers(meetingID: String) async {
        guard !identifyingSpeakers else { return }
        errorMessage = nil; identifyingSpeakers = true; statusMessage = "Identifying speakers…"
        defer { identifyingSpeakers = false; statusMessage = nil; importProgress = nil }
        do {
            let expected = expectedSpeakerIDs.isEmpty ? nil : Array(expectedSpeakerIDs)
            let n = try await speakerService.identify(
                meetingID: meetingID, dbPool: dbPool, expectedSpeakerIDs: expected,
                progress: { pct, msg in Task { @MainActor in self.importProgress = Double(pct) / 100; self.statusMessage = msg } })
            statusMessage = n > 0 ? "Found \(n) speaker(s)" : "No speakers detected"
        } catch {
            errorMessage = "Speaker identification failed: \(error.localizedDescription) (imported meetings without an audio file can't be analyzed)"
        }
    }

    /// 重命名某会议的说话人标签（把该说话人所有发言一起改）。
    func renameSpeaker(meetingID: String, from: String, to: String) async {
        try? await TranscriptRepository(dbPool: dbPool).renameSpeakerLabel(meetingID: meetingID, from: from, to: to)
        // 被动标注训练：从该说话人音频建/更新声纹 → 下次会议自动认出（当前模型已下载时；后台执行不阻塞）
        let m = ConfigStore.snapshot.general.speakerModel
        let ready = m == "fluidaudio" ? DiarizationService.isDownloaded : OnnxDiarizationService.isDownloaded(choice: m)
        if ready {
            let mid = meetingID, name = to
            Task { try? await self.speakerService.enrollFromMeeting(meetingID: mid, label: name, name: name, dbPool: self.dbPool) }
        }
    }

    // MARK: - 录音模板（可复用配置预设）

    func recordingTemplates() async -> [RecordingTemplate] {
        (try? await RecordingTemplateRepository(dbPool: dbPool).all()) ?? []
    }

    /// 套用模板：转写引擎/模型/VAD/语言/设备/开关/参会人一次性写入当前选择。
    func applyTemplate(_ t: RecordingTemplate) async {
        ConfigStore.shared.update { $0.transcription.model = t.transcriptModel; $0.transcription.vadMode = t.vadMode }  // 先写 ConfigStore，下面 tick 同步时读到的是新值
        setTranscriptProvider(t.transcriptProvider)
        try? await SettingsRepository(dbPool: dbPool).saveTranscriptConfig(provider: t.transcriptProvider, model: t.transcriptModel)
        setLanguages(t.languages)
        selectedMic = t.micDevice.flatMap { AudioDevice(id: $0) }
        selectedSystem = t.systemDevice.flatMap { AudioDevice(id: $0) }
        micEnabled = t.micEnabled
        systemEnabled = t.systemEnabled
        expectedSpeakerIDs = Set(t.attendeeIds)
        transcriptConfigTick &+= 1                                       // 触发卡片引擎选择器从 ConfigStore 同步（含 provider 相同时的 vad/model）
        await refreshModelReady()
    }

    /// 把当前选择存成模板（id=nil 新建；否则更新该模板，保留 createdAt）。摘要字段由编辑器传入。
    @discardableResult
    func saveTemplate(id: String?, name: String, createdAt: String? = nil,
                      autoSummarize: Bool = false, summaryProvider: String = "", summaryModel: String = "",
                      summaryLanguage: String = "", summaryDescription: String = "", summaryParticipants: [String] = []) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let cfg = ConfigStore.snapshot.transcription
        let t = RecordingTemplate(
            id: id ?? "tmpl-\(UUID().uuidString)",
            name: trimmed,
            transcriptProvider: transcriptProvider,
            transcriptModel: cfg.model,
            vadMode: cfg.vadMode,
            languages: selectedLanguages,
            systemEnabled: systemEnabled,
            systemDevice: selectedSystem?.id,
            micEnabled: micEnabled,
            micDevice: selectedMic?.id,
            attendeeIds: Array(expectedSpeakerIDs),
            createdAt: createdAt ?? ISO8601DateFormatter().string(from: Date()),
            autoSummarize: autoSummarize, summaryProvider: summaryProvider, summaryModel: summaryModel,
            summaryLanguage: summaryLanguage, summaryDescription: summaryDescription, summaryParticipants: summaryParticipants)
        try? await RecordingTemplateRepository(dbPool: dbPool).upsert(t)
        return true
    }

    /// 从模板开始录音：套用配置 + 记下模板（含自动摘要设置）→ 启动。
    func startRecordingFromTemplate(_ t: RecordingTemplate) async {
        await applyTemplate(t)
        pendingTemplate = t
        await startRecording(meetingName: nil)
    }

    /// 模板的摘要 prompt context（输出语言/简述/参会人）。
    static func summaryContext(language: String, description: String, participants: [String]) -> String {
        var lines: [String] = []
        if !language.isEmpty {
            lines.append("Write the summary primarily in \(Languages.name(for: language)). Keep technical terms, product names and proper nouns in their original language when a translation would be inaccurate.")
        }
        let d = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !d.isEmpty { lines.append("Meeting context: \(d)") }
        if !participants.isEmpty { lines.append("Participants: \(participants.joined(separator: ", ")).") }
        return lines.joined(separator: "\n")
    }

    /// 若模板开了自动摘要：用模板的摘要设置后台生成。
    private func autoSummarizeIfNeeded(meetingID: String, transcriptText: String) {
        guard let t = pendingTemplate, t.autoSummarize, !transcriptText.isEmpty else { return }
        let ctx = Self.summaryContext(language: t.summaryLanguage, description: t.summaryDescription, participants: t.summaryParticipants)
        let prov = t.summaryProvider.isEmpty ? nil : t.summaryProvider
        let mdl = t.summaryModel.isEmpty ? nil : t.summaryModel
        Task { await generateSummary(meetingID: meetingID, transcriptText: transcriptText, context: ctx, provider: prov, model: mdl) }
    }

    func deleteTemplate(id: String) async {
        try? await RecordingTemplateRepository(dbPool: dbPool).delete(id: id)
    }
    func renameTemplate(id: String, name: String) async {
        try? await RecordingTemplateRepository(dbPool: dbPool).rename(id: id, name: name)
    }

    // MARK: - 声纹库（训练 / 建档）

    let trainingRecorder = VoiceTrainingRecorder()
    var trainingProgress: Double?

    /// 用户点 Done → 提前结束训练录音。
    func stopTraining() async { await trainingRecorder.requestStop() }

    func enrolledSpeakers() async -> [SpeakerProfile] {
        (try? await SpeakerRepository(dbPool: dbPool).all()) ?? []
    }
    func deleteSpeakerProfile(id: String) async {
        try? await SpeakerRepository(dbPool: dbPool).delete(id: id)
        SpeakerTrainingAudioStore.delete(id)
    }
    func renameSpeakerProfile(id: String, name: String) async {
        try? await SpeakerRepository(dbPool: dbPool).rename(id: id, name: name)
    }
    /// 用现有会议录音里标注为该名字的发言，按当前模型重训声纹（换模型后免重录）。返回是否成功。
    @discardableResult
    func retrainSpeaker(name: String) async -> Bool {
        statusMessage = "Retraining \(name) from existing recordings…"
        defer { statusMessage = nil }
        do {
            let ok = try await speakerService.retrain(name: name, dbPool: dbPool)
            if !ok { errorMessage = "No saved audio for “\(name)” — record a new voice, or label them in a meeting first." }
            return ok
        } catch {
            errorMessage = "Retrain failed: \(error.localizedDescription)"
            return false
        }
    }

    /// 主动训练：录 `seconds` 秒 → 提声纹 → 存。
    func enrollByRecording(name: String, seconds: Double = 30) async throws {
        trainingProgress = 0
        defer { trainingProgress = nil }
        let samples = try await trainingRecorder.record(
            seconds: seconds, device: selectedMic,
            onProgress: { p in Task { @MainActor in self.trainingProgress = p * 0.7 } })
        guard samples.count >= 16_000 * 3 else { throw AudioError.configurationError }   // 至少 3s 有效音频
        trainingProgress = 0.85
        let vec = try await speakerService.extractEmbedding(samples16k: samples)
        let profile = SpeakerProfile(name: name, vector: vec, model: ConfigStore.snapshot.general.speakerModel, createdAt: ISO8601DateFormatter().string(from: Date()))
        try await SpeakerRepository(dbPool: dbPool).upsert(profile)
        SpeakerTrainingAudioStore.save(profile.id, samples: samples)   // 存原始音频供换模型后重训
    }

    /// 导入音频文件建档。
    func enrollByFile(url: URL, name: String) async throws {
        trainingProgress = 0.3
        defer { trainingProgress = nil }
        let samples = try AudioDecoder.decode16kMono(url: url)
        guard samples.count >= 16_000 else { throw AudioError.configurationError }
        trainingProgress = 0.7
        let vec = try await speakerService.extractEmbedding(samples16k: samples)
        let profile = SpeakerProfile(name: name, vector: vec, model: ConfigStore.snapshot.general.speakerModel, createdAt: ISO8601DateFormatter().string(from: Date()))
        try await SpeakerRepository(dbPool: dbPool).upsert(profile)
        SpeakerTrainingAudioStore.save(profile.id, samples: samples)   // 存原始音频供换模型后重训
    }

    // MARK: - 模型下载

    func downloadTranscriptionModel() async {
        let provider = (try? await SettingsRepository(dbPool: dbPool).getTranscriptConfig().provider) ?? "parakeet"
        errorMessage = nil
        modelDownloadProgress = 0
        defer { modelDownloadProgress = nil }
        let cb: @Sendable (Double) -> Void = { p in Task { @MainActor in self.modelDownloadProgress = p } }
        do {
            switch provider {
            case "localWhisper": try await transcription.whisper.downloadModel(AppConstants.defaultWhisperModel, progress: cb)
            case "qwen3-asr": try await transcription.qwen.downloadModel(AppConstants.defaultQwenModel, progress: cb)
            default: try await transcription.parakeet.downloadModel(AppConstants.defaultParakeetModel, progress: cb)
            }
            await refreshModelReady()
        } catch {
            errorMessage = "Model download failed: \(error.localizedDescription)"
        }
    }

    // MARK: - 摘要

    func generateSummary(meetingID: String, transcriptText: String, context: String = "",
                         provider: String? = nil, model: String? = nil) async {
        errorMessage = nil
        statusMessage = "Generating summary…"
        defer { statusMessage = nil }
        let cfg = try? await SettingsRepository(dbPool: dbPool).getModelConfig()
        let prov = provider ?? cfg?.provider ?? "claude"          // Summary 页选的优先，否则全局默认
        let modelName = model ?? cfg?.model ?? "claude-sonnet-4-6"
        _ = try? await summary.process(meetingID: meetingID, text: transcriptText, provider: prov,
                                       modelName: modelName, customPrompt: context)   // 用户三字段拼成的 context 进 prompt
        analytics.trackSummaryGenerated(provider: prov)
    }

    private func startMeetingsObservation() {
        let observation = ValueObservation.tracking { db in
            try Meeting.order(Column("created_at").desc).fetchAll(db)
        }
        meetingsObservation = observation.start(
            in: database.dbPool, scheduling: .immediate,
            onError: { _ in },
            onChange: { [weak self] meetings in MainActor.assumeIsolated { self?.meetings = meetings } })
    }
}
