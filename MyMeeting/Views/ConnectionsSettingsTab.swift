import SwiftUI
import AppKit
import GRDB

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
    @State private var connecting: String?
    @State private var connectError: String?
    @State private var backend = AudioBackendStore.shared.current

    private static func cliConnected(_ id: String) -> Bool { UserDefaults.standard.bool(forKey: "conn.cli.\(id)") }
    private static func setCLIConnected(_ id: String, _ v: Bool) { UserDefaults.standard.set(v, forKey: "conn.cli.\(id)") }

    static let summary: [Connection] = [
        Connection("claude-code", "Claude Code", symbol: "terminal.fill", accent: Color(red: 0.85, green: 0.46, blue: 0.21), kind: .cli),
        Connection("codex", "Codex", asset: "Codex", accent: Color(red: 0.06, green: 0.65, blue: 0.51), kind: .cli),
        Connection("claude", "Anthropic API", asset: "Anthropic", accent: Color(red: 0.85, green: 0.46, blue: 0.21), kind: .summaryKey),
        Connection("openai", "OpenAI", asset: "OpenAI", accent: Color(white: 0.12), kind: .summaryKey),
        Connection("gemini", "Gemini", asset: "Gemini", accent: Color(red: 0.26, green: 0.52, blue: 0.96), kind: .summaryKey),
        Connection("groq", "Groq", symbol: "bolt.fill", letter: "G", accent: Color(red: 0.95, green: 0.36, blue: 0.20), kind: .summaryKey),
        Connection("openrouter", "OpenRouter", symbol: "arrow.triangle.branch", letter: "OR", accent: Color(red: 0.40, green: 0.42, blue: 0.92), kind: .summaryKey),
        Connection("ollama", "Ollama", asset: "Ollama", accent: Color(white: 0.92), kind: .ollama),
        Connection("custom-openai", "Custom API", symbol: "server.rack", accent: Color(white: 0.35), kind: .customOpenAI),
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
        let isConn = connected[c.id] == true
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ConnectionIcon(conn: c, size: 20)
                Text(c.name).font(.headline)
                if isConn {
                    Text("Connected").font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.green.opacity(0.18), in: Capsule()).foregroundStyle(.green)
                }
                Spacer()
                Button { withAnimation { selectedId = nil } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
            Text(description(c)).font(.caption).foregroundStyle(.secondary)
            if let e = connectError { Text(e).font(.caption).foregroundStyle(.red) }

            if isConn {
                Button("Disconnect", role: .destructive) { Task { await disconnect(c) } }.controlSize(.small)
            } else {
                switch c.kind {
                case .summaryKey, .transcriptKey: SecureField("API Key", text: $keyDraft)
                case .ollama: TextField("Endpoint (default http://localhost:11434/v1)", text: $endpointDraft)
                case .customOpenAI:
                    TextField("Endpoint (https://host/v1)", text: $endpointDraft)
                    SecureField("API Key", text: $keyDraft)
                case .cli: EmptyView()
                }
                Button { Task { await connect(c) } } label: {
                    HStack(spacing: 6) {
                        if connecting == c.id { ProgressView().controlSize(.small) }
                        else { Image(systemName: connectIcon(c)).font(.system(size: 11, weight: .semibold)) }
                        Text(connectLabel(c))
                    }
                }
                .buttonStyle(.borderedProminent).disabled(connecting != nil)
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.5)))
    }

    private func description(_ c: Connection) -> String {
        switch c.kind {
        case .cli: return c.id == "codex" ? "Sign in to Codex (opens your browser via `codex login`)."
                                          : "Connect verifies Claude Code by sending it a test message (uses your terminal `claude login`)."
        case .summaryKey, .transcriptKey: return "Paste your API key to connect."
        case .ollama: return "Local Ollama server endpoint (no key needed)."
        case .customOpenAI: return "Any OpenAI-compatible endpoint + API key."
        }
    }
    private func connectLabel(_ c: Connection) -> String {
        switch c.kind {
        case .cli: return c.id == "codex" ? "Log in" : "Connect (send test message)"
        default: return "Connect"
        }
    }
    private func connectIcon(_ c: Connection) -> String {
        switch c.kind {
        case .cli: return c.id == "codex" ? "person.badge.key.fill" : "paperplane.fill"
        default: return "link"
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
        selectedId = c.id; connectError = nil; keyDraft = ""; endpointDraft = ""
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

    private func connect(_ c: Connection) async {
        connectError = nil; connecting = c.id; defer { connecting = nil }
        let repo = SettingsRepository(dbPool: model.dbPool)
        switch c.kind {
        case .cli:
            let ok = c.id == "codex" ? await CodexProvider.login() : await ClaudeCodeProvider.verify()
            if ok { Self.setCLIConnected(c.id, true) }
            else { connectError = c.id == "codex" ? "Couldn't sign in. Run `codex login` in Terminal, then Connect again."
                                                  : "Claude Code didn't respond. Run `claude login` in Terminal, then Connect again." }
        case .summaryKey:
            guard !keyDraft.isEmpty else { connectError = "Enter an API key."; return }
            try? await repo.saveApiKey(provider: c.id, apiKey: keyDraft)
        case .transcriptKey:
            guard !keyDraft.isEmpty else { connectError = "Enter an API key."; return }
            try? await repo.saveTranscriptApiKey(provider: c.id, apiKey: keyDraft)
        case .ollama:
            let e = endpointDraft.trimmingCharacters(in: .whitespaces)
            ConfigStore.shared.update { $0.summary.ollamaEndpoint = e.isEmpty ? "http://localhost:11434/v1" : e }
        case .customOpenAI:
            guard !endpointDraft.isEmpty else { connectError = "Enter an endpoint."; return }
            let existing = try? await repo.getCustomOpenAIConfig()
            try? await repo.saveCustomOpenAIConfig(CustomOpenAIConfig(endpoint: endpointDraft, apiKey: keyDraft, model: existing?.model ?? "",
                                                                      maxTokens: existing?.maxTokens, temperature: existing?.temperature, topP: existing?.topP))
        }
        await refreshConnected()
    }

    private func disconnect(_ c: Connection) async {
        let repo = SettingsRepository(dbPool: model.dbPool)
        switch c.kind {
        case .cli: Self.setCLIConnected(c.id, false)
        case .summaryKey: try? await repo.saveApiKey(provider: c.id, apiKey: "")
        case .transcriptKey: try? await repo.saveTranscriptApiKey(provider: c.id, apiKey: "")
        case .ollama: ConfigStore.shared.update { $0.summary.ollamaEndpoint = nil }
        case .customOpenAI: try? await repo.saveCustomOpenAIConfig(CustomOpenAIConfig(endpoint: "", apiKey: "", model: "", maxTokens: nil, temperature: nil, topP: nil))
        }
        keyDraft = ""; endpointDraft = ""; connectError = nil
        await refreshConnected()
    }

    private func refreshConnected() async {
        connected = await Self.computeConnected(dbPool: model.dbPool)
    }

    /// 各供应商是否已连接（CLI=显式连过；API=有 key；ollama/custom=有 endpoint/key）。供 Models 页复用。
    static func computeConnected(dbPool: DatabasePool) async -> [String: Bool] {
        var m: [String: Bool] = [:]
        m["claude-code"] = cliConnected("claude-code")
        m["codex"] = cliConnected("codex")
        let repo = SettingsRepository(dbPool: dbPool)
        for c in summary where c.kind == .summaryKey {
            let k = ((try? await repo.getApiKey(provider: c.id)) ?? nil) ?? ""
            m[c.id] = !k.isEmpty
        }
        for c in transcription {
            let k = ((try? await repo.getTranscriptApiKey(provider: c.id)) ?? nil) ?? ""
            m[c.id] = !k.isEmpty
        }
        if let cfg = try? await repo.getCustomOpenAIConfig() { m["custom-openai"] = !cfg.apiKey.isEmpty || !cfg.endpoint.isEmpty }
        m["ollama"] = !(ConfigStore.snapshot.summary.ollamaEndpoint ?? "").isEmpty
        return m
    }
}
