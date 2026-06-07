import SwiftUI
import AppKit

/// 一个可连接的供应商（仿 My-Portrait Integration）。
struct Connection: Identifiable, Hashable {
    let id: String            // provider id
    let name: String
    let assetName: String?    // Assets.xcassets imageset（品牌 logo）
    let iconSymbol: String?   // SF Symbol 兜底
    let letter: String        // 字母兜底
    let accent: Color
    let kind: Kind
    enum Kind: Hashable { case cli, summaryKey, transcriptKey, ollama, customOpenAI }

    init(_ id: String, _ name: String, asset: String? = nil, symbol: String? = nil,
         letter: String = "?", accent: Color, kind: Kind) {
        self.id = id; self.name = name; self.assetName = asset; self.iconSymbol = symbol
        self.letter = letter; self.accent = accent; self.kind = kind
    }
}

/// 供应商头像：品牌 logo（白底）→ SF Symbol → 字母（品牌色底）。
struct ConnectionIcon: View {
    let conn: Connection
    var size: CGFloat = 26
    private var nsImg: NSImage? { conn.assetName.flatMap { NSImage(named: $0) } }
    var body: some View {
        ZStack {
            if let img = nsImg {
                RoundedRectangle(cornerRadius: size * 0.22).fill(.white)
                Image(nsImage: img).resizable().interpolation(.high).scaledToFit().padding(size * 0.12)
            } else {
                RoundedRectangle(cornerRadius: size * 0.22).fill(conn.accent)
                if let s = conn.iconSymbol {
                    Image(systemName: s).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.white)
                } else {
                    Text(conn.letter).font(.system(size: size * 0.5, weight: .bold, design: .rounded)).foregroundStyle(.white)
                }
            }
        }.frame(width: size, height: size)
    }
}

/// Connections：供应商头像网格 + 点击展开连接面板（填 API / 连接 / 本地）。仿 My-Portrait。
struct ConnectionsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var selectedId: String?
    @State private var connected: [String: Bool] = [:]
    @State private var keyDraft = ""
    @State private var endpointDraft = ""
    @State private var saved = false
    @State private var backend = AudioBackendStore.shared.current

    static let summary: [Connection] = [
        Connection("claude-code", "Claude Code", symbol: "terminal.fill", accent: Color(red: 0.85, green: 0.46, blue: 0.21), kind: .cli),
        Connection("codex", "Codex", asset: "Codex", accent: Color(red: 0.06, green: 0.65, blue: 0.51), kind: .cli),
        Connection("claude", "Anthropic API", asset: "Anthropic", accent: Color(red: 0.85, green: 0.46, blue: 0.21), kind: .summaryKey),
        Connection("openai", "OpenAI", asset: "OpenAI", accent: Color(white: 0.12), kind: .summaryKey),
        Connection("gemini", "Gemini", asset: "Gemini", accent: Color(red: 0.26, green: 0.52, blue: 0.96), kind: .summaryKey),
        Connection("groq", "Groq", symbol: "bolt.fill", letter: "G", accent: Color(red: 0.95, green: 0.36, blue: 0.20), kind: .summaryKey),
        Connection("openrouter", "OpenRouter", symbol: "arrow.triangle.branch", letter: "OR", accent: Color(red: 0.40, green: 0.42, blue: 0.92), kind: .summaryKey),
        Connection("ollama", "Ollama", asset: "Ollama", accent: Color(white: 0.92), kind: .ollama),
        Connection("custom-openai", "Custom OpenAI", symbol: "server.rack", accent: Color(white: 0.35), kind: .customOpenAI),
    ]
    static let transcription: [Connection] = [
        Connection("elevenlabs", "ElevenLabs", symbol: "waveform", letter: "11", accent: Color(white: 0.10), kind: .transcriptKey),
        Connection("assemblyai", "AssemblyAI", symbol: "waveform.circle", letter: "A", accent: Color(red: 0.32, green: 0.40, blue: 0.95), kind: .transcriptKey),
        Connection("deepgram", "Deepgram", symbol: "waveform.path", letter: "D", accent: Color(red: 0.10, green: 0.78, blue: 0.60), kind: .transcriptKey),
    ]
    private var allConnections: [Connection] { Self.summary + Self.transcription }
    private let cols = [GridItem(.adaptive(minimum: 88), spacing: 10)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                grid("AI Summary", Self.summary)
                grid("Cloud Transcription", Self.transcription)
                audioBackend
            }
            .padding(20).frame(maxWidth: 840, alignment: .leading)
        }
        .task { await refreshConnected() }
    }

    // MARK: - 网格 + 面板

    @ViewBuilder
    private func grid(_ title: String, _ items: [Connection]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(items) { c in tile(c) }
            }
            if let id = selectedId, let c = items.first(where: { $0.id == id }) {
                panel(c).transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func tile(_ c: Connection) -> some View {
        Button { withAnimation(.easeInOut(duration: 0.15)) { select(c) } } label: {
            VStack(spacing: 6) {
                ConnectionIcon(conn: c, size: 26)
                Text(c.name).font(.system(size: 10.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 9).padding(.horizontal, 5)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(selectedId == c.id ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(
                        selectedId == c.id ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.22)))
            )
            .overlay(alignment: .topTrailing) {
                if connected[c.id] == true { Circle().fill(.green).frame(width: 7, height: 7).padding(6) }
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func panel(_ c: Connection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ConnectionIcon(conn: c, size: 20)
                Text(c.name).font(.headline)
                Spacer()
                Button { withAnimation { selectedId = nil } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
            switch c.kind {
            case .cli:
                let ok = connected[c.id] == true
                Text(ok ? "✓ Connected — uses your terminal login, no API key needed."
                        : "Not found. Install the CLI and run \(c.id == "codex" ? "`codex login`" : "`claude login`") in Terminal, then re-check.")
                    .font(.callout).foregroundStyle(ok ? .green : .orange)
                Button("Re-check") { Task { await refreshConnected() } }.controlSize(.small)
            case .summaryKey, .transcriptKey:
                SecureField("API Key", text: $keyDraft)
                saveRow { await saveKey(c) }
            case .ollama:
                TextField("Endpoint (default http://localhost:11434/v1)", text: $endpointDraft)
                saveRow { await saveOllama() }
            case .customOpenAI:
                TextField("Endpoint (https://host/v1)", text: $endpointDraft)
                SecureField("API Key", text: $keyDraft)
                saveRow { await saveCustom() }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.5)))
    }

    @ViewBuilder
    private func saveRow(_ action: @escaping () async -> Void) -> some View {
        HStack {
            Button("Save") { Task { await action(); saved = true; await refreshConnected() } }.buttonStyle(.borderedProminent)
            if saved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
        }
    }

    private var audioBackend: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("System Audio Backend").font(.headline)
            Picker("Backend", selection: $backend) {
                ForEach(AudioBackend.available, id: \.self) { Text($0.name).tag($0) }
            }.onChange(of: backend) { _, n in AudioBackendStore.shared.current = n }
            Text(backend.description).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - 连接状态 + 草稿加载/保存

    private func select(_ c: Connection) {
        if selectedId == c.id { selectedId = nil; return }
        selectedId = c.id; saved = false; keyDraft = ""; endpointDraft = ""
        Task { await loadDraft(c) }
    }

    private func loadDraft(_ c: Connection) async {
        let repo = SettingsRepository(dbPool: model.dbPool)
        switch c.kind {
        case .summaryKey: keyDraft = ((try? await repo.getApiKey(provider: c.id)) ?? nil) ?? ""
        case .transcriptKey: keyDraft = ((try? await repo.getTranscriptApiKey(provider: c.id)) ?? nil) ?? ""
        case .ollama: endpointDraft = ConfigStore.snapshot.summary.ollamaEndpoint ?? ""
        case .customOpenAI:
            if let cfg = try? await repo.getCustomOpenAIConfig() { endpointDraft = cfg.endpoint; keyDraft = cfg.apiKey }
        case .cli: break
        }
    }

    private func saveKey(_ c: Connection) async {
        let repo = SettingsRepository(dbPool: model.dbPool)
        guard !keyDraft.isEmpty else { return }
        if c.kind == .transcriptKey { try? await repo.saveTranscriptApiKey(provider: c.id, apiKey: keyDraft) }
        else { try? await repo.saveApiKey(provider: c.id, apiKey: keyDraft) }
    }
    private func saveOllama() async {
        let e = endpointDraft.trimmingCharacters(in: .whitespaces)
        ConfigStore.shared.update { $0.summary.ollamaEndpoint = e.isEmpty ? nil : e }
    }
    private func saveCustom() async {
        let repo = SettingsRepository(dbPool: model.dbPool)
        let existing = try? await repo.getCustomOpenAIConfig()
        try? await repo.saveCustomOpenAIConfig(CustomOpenAIConfig(endpoint: endpointDraft, apiKey: keyDraft, model: existing?.model ?? "",
                                                                  maxTokens: existing?.maxTokens, temperature: existing?.temperature, topP: existing?.topP))
    }

    private func refreshConnected() async {
        var m: [String: Bool] = [:]
        m["claude-code"] = await Task.detached { ClaudeCodeProvider.isInstalled }.value
        m["codex"] = await Task.detached { CodexProvider.isInstalled }.value
        let repo = SettingsRepository(dbPool: model.dbPool)
        for c in Self.summary where c.kind == .summaryKey {
            let k = ((try? await repo.getApiKey(provider: c.id)) ?? nil) ?? ""
            m[c.id] = !k.isEmpty
        }
        for c in Self.transcription {
            let k = ((try? await repo.getTranscriptApiKey(provider: c.id)) ?? nil) ?? ""
            m[c.id] = !k.isEmpty
        }
        if let cfg = try? await repo.getCustomOpenAIConfig() { m["custom-openai"] = !cfg.apiKey.isEmpty || !cfg.endpoint.isEmpty }
        m["ollama"] = !(ConfigStore.snapshot.summary.ollamaEndpoint ?? "").isEmpty
        connected = m
    }
}
