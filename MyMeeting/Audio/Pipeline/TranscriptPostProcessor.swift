import Foundation
import OSLog

struct PostProcessRequest: Sendable {
    var sequenceID: UInt32
    var rawText: String
    var isPartial: Bool
    var timestamp: String
}

struct PostProcessResponse: Sendable {
    var sequenceID: UInt32
    var processedText: String
    var confidence: Float
    var isPartial: Bool
    var timestamp: String
    var processingTimeMs: UInt64
}

/// 转录文本后处理（去重/去填充词/规范化标点）。对应 post_processor.rs。
actor TranscriptPostProcessor {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "transcript.post")
    private let fillers: Set<String> = ["uh", "um", "er", "ah", "oh", "hm", "hmm", "uhh", "umm", "err", "ahh", "ohh"]
    private let contractions: [String: String] = [
        "cant": "can't", "dont": "don't", "wont": "won't", "isnt": "isn't", "arent": "aren't",
        "wasnt": "wasn't", "werent": "weren't", "havent": "haven't", "hasnt": "hasn't",
        "didnt": "didn't", "doesnt": "doesn't", "couldnt": "couldn't", "wouldnt": "wouldn't",
        "shouldnt": "shouldn't", "im": "I'm", "ive": "I've", "id": "I'd", "ill": "I'll",
        "youre": "you're", "youve": "you've", "theyre": "they're", "thats": "that's",
    ]

    init() {}

    func process(_ request: PostProcessRequest) async -> PostProcessResponse {
        let start = ContinuousClock.now
        let text = request.rawText
        var confidence: Float = request.isPartial ? 0.8 : 0.95
        var output = text
        if text.count >= 3 {
            output = processText(text, isPartial: request.isPartial)
        }
        let elapsed = ContinuousClock.now - start
        let ms = UInt64(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        if ms > 100 { log.warning("post-process slow: \(ms)ms"); confidence = output.isEmpty ? 0.5 : confidence }
        return PostProcessResponse(sequenceID: request.sequenceID, processedText: output,
                                   confidence: confidence, isPartial: request.isPartial,
                                   timestamp: request.timestamp, processingTimeMs: ms)
    }

    private func processText(_ text: String, isPartial: Bool) -> String {
        var t = cleanRepetitiveText(text)
        t = removeArtifacts(t)
        t = normalizeText(t)
        if !isPartial { t = applyContextualImprovements(t) }
        return t
    }

    private func cleanRepetitiveText(_ text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return text }
        var out: [String] = []
        for w in words where out.last?.lowercased() != w.lowercased() {
            out.append(w)
        }
        return out.joined(separator: " ")
    }

    private func removeArtifacts(_ text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        let kept = words.filter { w in
            let lw = w.lowercased().trimmingCharacters(in: .punctuationCharacters)
            return !(fillers.contains(lw) && lw.count <= 3)
        }
        return kept.joined(separator: " ")
    }

    private func normalizeText(_ text: String) -> String {
        var t = text.replacingOccurrences(of: " ,", with: ",")
                    .replacingOccurrences(of: " .", with: ".")
                    .replacingOccurrences(of: " ?", with: "?")
                    .replacingOccurrences(of: " !", with: "!")
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        t = t.trimmingCharacters(in: .whitespaces)
        if let first = t.first { t.replaceSubrange(t.startIndex...t.startIndex, with: String(first).uppercased()) }
        return t
    }

    private func applyContextualImprovements(_ text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        let fixed = words.map { w -> String in
            let lw = w.lowercased()
            return contractions[lw] ?? w
        }
        return fixed.joined(separator: " ")
    }
}
