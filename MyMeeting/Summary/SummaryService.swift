import Foundation
import GRDB
import OSLog

enum SummaryServiceError: Error, Sendable {
    case emptyTranscript(String)
    case invalidParam(String)
    case apiKeyMissing(String)
    case unsupportedProvider(String)
    case meetingNotFound
    case deleteFailed
    case decodeFailed(String)
}

/// 空聚合骨架（自由函数：避开 SummaryResponse 内 People/MeetingNotes 属性名遮蔽类型名）。
func makeEmptySummary() -> SummaryResponse {
    SummaryResponse(
        MeetingName: "",
        People: People(title: "People", blocks: []),
        SessionSummary: SummarySection(title: "Session Summary", blocks: []),
        CriticalDeadlines: SummarySection(title: "Critical Deadlines", blocks: []),
        KeyItemsDecisions: SummarySection(title: "Key Items & Decisions", blocks: []),
        ImmediateActionItems: SummarySection(title: "Immediate Action Items", blocks: []),
        NextSteps: SummarySection(title: "Next Steps", blocks: []),
        MeetingNotes: MeetingNotes(meeting_name: "", sections: []))
}

/// 摘要处理服务：分块清洗 + provider 分发 + 逐块循环 + 聚合 + 状态机编排。
actor SummaryService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "summary")
    let dbPool: DatabasePool
    private let registry = ProviderRegistry()
    private var backgroundTasks: [String: Task<Void, Never>] = [:]

    init(dbPool: DatabasePool) { self.dbPool = dbPool }

    /// 触发摘要（后台 Task），返回 meetingID 作 process 标识。
    @discardableResult
    func process(meetingID: String, text: String, provider: String, modelName: String,
                 chunkSize: Int = 40000, overlap: Int = 1000,    // SUM-07：存库缺省 40000；实际分块由 SUM-03 决定
                 customPrompt: String = "", templateId: String = "standard_meeting") async throws -> String {
        try await SummaryRepository(dbPool: dbPool).createOrResetProcess(meetingID: meetingID)
        try await TranscriptChunkRepository(dbPool: dbPool).saveTranscriptData(
            meetingID: meetingID, text: text, model: provider, modelName: modelName,
            chunkSize: chunkSize, overlap: overlap)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.processBackground(meetingID: meetingID, text: text, provider: provider,
                                         modelName: modelName, chunkSize: chunkSize, overlap: overlap,
                                         customPrompt: customPrompt, templateId: templateId)
        }
        backgroundTasks[meetingID] = task
        return meetingID
    }

    func cancel(meetingID: String) async {
        backgroundTasks[meetingID]?.cancel()
        backgroundTasks[meetingID] = nil
        try? await SummaryRepository(dbPool: dbPool).updateProcessCancelled(meetingID: meetingID)
    }

    private func processBackground(meetingID: String, text: String, provider: String, modelName: String,
                                   chunkSize: Int, overlap: Int, customPrompt: String, templateId: String) async {
        let summaryRepo = SummaryRepository(dbPool: dbPool)
        let start = Date()
        do {
            let (numChunks, allJSON) = try await runChunks(text: text, model: provider, modelName: modelName,
                                                           chunkSize: chunkSize, overlap: overlap,
                                                           customPrompt: customPrompt, templateId: templateId)
            let final = aggregate(allJSON)
            if !final.MeetingName.isEmpty {
                _ = try? await MeetingRepository(dbPool: dbPool).updateMeetingName(id: meetingID, newTitle: final.MeetingName)
            }
            if !allJSON.isEmpty {
                try await summaryRepo.updateProcessCompleted(meetingID: meetingID, result: final,
                                                            chunkCount: numChunks, processingTime: Date().timeIntervalSince(start))
            } else {
                try await summaryRepo.updateProcessFailed(meetingID: meetingID,
                    error: "Summary generation failed: No chunks were processed successfully. Check logs for specific errors.")
            }
        } catch {
            try? await summaryRepo.updateProcessFailed(meetingID: meetingID, error: "Processing error: \(error)")
        }
    }

    private func runChunks(text: String, model: String, modelName: String,
                           chunkSize: Int, overlap: Int, customPrompt: String, templateId: String) async throws -> (Int, [String]) {
        // SUM-02：模板分节指令并入 customPrompt（第 5 段）
        var customPrompt = customPrompt
        if let tpl = TemplateService().getTemplate(templateId) {
            let instr = tpl.toSectionInstructions()
            customPrompt = customPrompt.isEmpty ? instr : "\(customPrompt)\n\n\(instr)"
        }
        // 第一级清洗
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SummaryServiceError.emptyTranscript("Empty transcript text provided")
        }
        guard chunkSize > 0 else { throw SummaryServiceError.invalidParam("chunk_size must be positive") }
        guard overlap >= 0 else { throw SummaryServiceError.invalidParam("overlap must be non-negative") }
        var cs = chunkSize, ov = overlap
        if ov >= cs { ov = cs - 1 }
        if cs - ov <= 0 { cs = ov + 1 }

        guard let kind = ProviderKind.from(model) else {
            throw SummaryServiceError.unsupportedProvider("Unsupported model provider: \(model)")
        }
        // 本地内置 AI（MLX）暂未提供 → 清晰可操作的引导错误（SUM-01 止血，完整版见 Wave 3 §13）
        if kind == .builtinAI {
            throw SummaryServiceError.unsupportedProvider("The built-in local AI (MLX) is not available yet. Please go to Settings → Summary and choose Claude / OpenAI / Groq / OpenRouter / Ollama, then enter the corresponding API key (Ollama must be running locally).")
        }
        // 云端 key 校验
        switch kind {
        case .claude, .groq, .openai, .openrouter, .gemini:
            let key = try? await SettingsRepository(dbPool: dbPool).getApiKey(provider: model)
            if (key?.isEmpty ?? true) {
                let names = ["claude": "Anthropic", "groq": "Groq", "openai": "OpenAI", "openrouter": "OpenRouter", "gemini": "Gemini"]
                throw SummaryServiceError.apiKeyMissing("\(names[model] ?? model) API key not configured. Please set your API key in the model settings.")
            }
        default: break
        }
        // Ollama 按模型名覆盖分块
        if kind == .ollama {
            let ln = modelName.lowercased()
            if ln.hasPrefix("phi4") || ln.hasPrefix("llama") { cs = 10000; ov = 1000 } else { cs = 30000; ov = 1000 }
        }
        // provider 解析（SUM-06：custom-openai 从 config 装配）
        var effModel = modelName
        let provider: SummaryProvider
        if kind == .customOpenAI {
            guard let cfg = try? await SettingsRepository(dbPool: dbPool).getCustomOpenAIConfig(),
                  !cfg.endpoint.isEmpty, let url = URL(string: cfg.endpoint) else {
                throw SummaryServiceError.unsupportedProvider("Custom OpenAI endpoint is not configured (Settings → Summary)")
            }
            if !cfg.apiKey.isEmpty { _ = Keychain.set(cfg.apiKey, account: "custom-openai") }
            if !cfg.model.isEmpty { effModel = cfg.model }
            provider = OpenAICompatibleProvider(displayName: "Custom", baseURL: url,
                                                keychainAccount: "custom-openai", kind: .customOpenAI)
        } else if let p = registry.provider(for: kind) {
            provider = p
        } else {
            throw SummaryServiceError.unsupportedProvider("Provider not available: \(model)")
        }

        // SUM-03：仅本地受限上下文（ollama/builtin）才多块；云端 provider 一律单遍（§13.4）
        let chunks: [String]
        if kind == .ollama || kind == .builtinAI {
            chunks = chunkText(text, chunkSize: cs, overlap: ov)
        } else {
            chunks = [text]
        }
        var allJSON: [String] = []
        var lastError: Error?
        let schema = JSONSchema.forSummaryResponse()
        for c in chunks {
            do {
                let messages = [ChatMessage(role: kind == .ollama ? .system : .user,
                                            content: buildPrompt(chunk: c, customPrompt: customPrompt))]
                let m = effModel
                let resp = try await LLMRetry.run {
                    try await provider.generateNotes(model: m, messages: messages, schema: schema)
                }
                if let d = try? JSONEncoder().encode(resp), let s = String(data: d, encoding: .utf8) { allJSON.append(s) }
            } catch {
                lastError = error
                log.error("chunk failed: \(error.localizedDescription, privacy: .public)")
                continue
            }
        }
        // 全失败时把真实错误抛出去（否则 UI 只看到泛泛的 "No chunks…"）
        if allJSON.isEmpty, let lastError { throw lastError }
        return (chunks.count, allJSON)
    }

    /// 字符级滑动窗口（二次防御，魔法常量 100）。
    private func chunkText(_ text: String, chunkSize: Int, overlap: Int) -> [String] {
        var cs = chunkSize, ov = overlap
        var step = cs - ov
        if step <= 0 { ov = max(0, cs - 100); step = cs - ov }
        let chars = Array(text)
        var out: [String] = []
        var i = 0
        while i < chars.count {
            out.append(String(chars[i..<min(i + cs, chars.count)]))
            i += step
        }
        return out
    }

    private func buildPrompt(chunk: String, customPrompt: String) -> String {
        """
        You are given a meeting transcript. Write a concise, well-structured summary. \
        Output ONLY raw JSON — no prose, no explanation, no markdown code fences.

        Use exactly this JSON structure:
        {
          "MeetingName": "short meeting title",
          "People": {"title": "People", "blocks": []},
          "SessionSummary": {"title": "Session Summary", "blocks": []},
          "CriticalDeadlines": {"title": "Critical Deadlines", "blocks": []},
          "KeyItemsDecisions": {"title": "Key Items & Decisions", "blocks": []},
          "ImmediateActionItems": {"title": "Immediate Action Items", "blocks": []},
          "NextSteps": {"title": "Next Steps", "blocks": []},
          "MeetingNotes": {"meeting_name": "same as MeetingName", "sections": [{"title": "Section title", "blocks": [{"id": "1", "type": "bullet", "content": "...", "color": ""}]}]}
        }
        Each block is {"id": string, "type": "text"|"bullet"|"heading2", "content": string, "color": "" or "gray"}.
        Put ALL summary content into "MeetingNotes.sections" only, organized per the template in the additional context. \
        Leave every other key's "blocks" as an empty list []. Do NOT invent a list of people/attendees or a date.

        Transcript:
        ---
        \(chunk)
        ---

        The transcript may contain typos; correct them when needed. Be concise.

        Additional context:
        ---
        \(customPrompt)
        ---

        Output ONLY raw JSON matching the structure above.
        """
    }

    /// 聚合（§15.7.2）：顶层同名分区累加 + 镜像进 MeetingNotes.sections（按 title 去重合并）。
    private func aggregate(_ allJSON: [String]) -> SummaryResponse {
        var final = makeEmptySummary()
        for s in allJSON {
            guard let data = s.data(using: .utf8),
                  let chunk = try? JSONDecoder().decode(SummaryResponse.self, from: data) else { continue }
            if !chunk.MeetingName.isEmpty { final.MeetingName = chunk.MeetingName }
            merge(title: chunk.People.title, blocks: chunk.People.blocks, top: &final.People.blocks, notes: &final.MeetingNotes)
            merge(title: chunk.SessionSummary.title, blocks: chunk.SessionSummary.blocks, top: &final.SessionSummary.blocks, notes: &final.MeetingNotes)
            merge(title: chunk.CriticalDeadlines.title, blocks: chunk.CriticalDeadlines.blocks, top: &final.CriticalDeadlines.blocks, notes: &final.MeetingNotes)
            merge(title: chunk.KeyItemsDecisions.title, blocks: chunk.KeyItemsDecisions.blocks, top: &final.KeyItemsDecisions.blocks, notes: &final.MeetingNotes)
            merge(title: chunk.ImmediateActionItems.title, blocks: chunk.ImmediateActionItems.blocks, top: &final.ImmediateActionItems.blocks, notes: &final.MeetingNotes)
            merge(title: chunk.NextSteps.title, blocks: chunk.NextSteps.blocks, top: &final.NextSteps.blocks, notes: &final.MeetingNotes)
            for sec in chunk.MeetingNotes.sections {
                if let idx = final.MeetingNotes.sections.firstIndex(where: { $0.title == sec.title }) {
                    final.MeetingNotes.sections[idx].blocks.append(contentsOf: sec.blocks)
                } else {
                    final.MeetingNotes.sections.append(sec)
                }
            }
            if !chunk.MeetingNotes.meeting_name.isEmpty { final.MeetingNotes.meeting_name = chunk.MeetingNotes.meeting_name }
        }
        return final
    }

    private func merge(title: String, blocks: [Block], top: inout [Block], notes: inout MeetingNotes) {
        top.append(contentsOf: blocks)
        if let idx = notes.sections.firstIndex(where: { $0.title == title }) {
            notes.sections[idx].blocks.append(contentsOf: blocks)
        } else {
            notes.sections.append(SummarySection(title: title, blocks: blocks))
        }
    }
}
