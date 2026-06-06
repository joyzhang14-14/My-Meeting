import Foundation

/// LLM 输出 → JSON 抽取工具（移植自 My-Portrait）。
/// 模型常在 JSON 前后加废话 / 包 markdown fence(```json…```) / 尾部加注释，
/// 天真的 firstIndex(of:"{") 会把脏数据喂给 JSONSerialization。本工具做无损抽取 + 去 fence。
enum LLMJSON {
    enum Kind { case object, array }
    enum Failure: LocalizedError {
        case noJSON
        case unbalancedBrackets(opened: Int, closed: Int)
        var errorDescription: String? {
            switch self {
            case .noJSON: return "no JSON object/array found in LLM output"
            case let .unbalancedBrackets(o, c): return "JSON brackets unbalanced (opened=\(o), closed=\(c))"
            }
        }
    }

    /// 抽出第一个完整 balanced 的 JSON object 或 array 子串（跳过 fence、散文、字符串内的 brace）。
    static func extract(_ raw: String, expecting kind: Kind = .object) throws -> String {
        let stripped = stripMarkdownFence(raw)
        let openChar: Character = (kind == .object) ? "{" : "["
        let closeChar: Character = (kind == .object) ? "}" : "]"
        guard let startIdx = stripped.firstIndex(of: openChar) else {
            if kind == .object, let arrStart = stripped.firstIndex(of: "[") {
                return try scanBalanced(stripped, from: arrStart, open: "[", close: "]")
            }
            throw Failure.noJSON
        }
        return try scanBalanced(stripped, from: startIdx, open: openChar, close: closeChar)
    }

    /// 抽 + 解码到 Decodable。
    static func decode<T: Decodable>(_ type: T.Type, from raw: String, expecting kind: Kind = .object) throws -> T {
        let json = try extract(raw, expecting: kind)
        guard let data = json.data(using: .utf8) else { throw Failure.noJSON }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Internals

    /// 用栈扫平衡 bracket，尊重字符串字面量内的 brace。
    private static func scanBalanced(_ s: String, from start: String.Index,
                                     open: Character, close: Character) throws -> String {
        var depth = 0, inString = false, escape = false
        var i = start
        while i < s.endIndex {
            let ch = s[i]
            if escape { escape = false }
            else if inString {
                if ch == "\\" { escape = true } else if ch == "\"" { inString = false }
            } else {
                if ch == "\"" { inString = true }
                else if ch == open { depth += 1 }
                else if ch == close { depth -= 1; if depth == 0 { return String(s[start...i]) } }
            }
            i = s.index(after: i)
        }
        throw Failure.unbalancedBrackets(opened: depth + 1, closed: 0)
    }

    /// 去掉 ```json … ``` markdown fence。
    private static func stripMarkdownFence(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for f in ["```json\n", "```JSON\n", "```json", "```\n", "```"] where s.hasPrefix(f) {
            s = String(s.dropFirst(f.count)); break
        }
        for f in ["\n```", "```"] where s.hasSuffix(f) {
            s = String(s.dropLast(f.count)); break
        }
        return s
    }
}
