import VoxCore
import Speech

/// 三条 Apple Speech 识别路径共用配置，避免实时识别行为不一致。
public enum DefaultAppleSpeechRequestFactory {
    /// Apple Speech `contextualStrings` 的合理上限，避免超大词表退化识别延迟。
    public static let maximumContextualStrings = 100

    public static func makeRequest() -> SFSpeechAudioBufferRecognitionRequest {
        makeRequestWithHotwords([])
    }

    public static func makeRequestWithHotwords(_ hotwords: [String]) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        let sanitized = normalizedHotwords(hotwords)
        if !sanitized.isEmpty { request.contextualStrings = sanitized }
        request.shouldReportPartialResults = true
        // 系统默认关闭自动标点，所有识别路径都需要显式开启。
        if #available(iOS 16, macOS 13, *) {
            request.addsPunctuation = true
        }
        request.requiresOnDeviceRecognition = false
        return request
    }

    public static func makeRequestWithHints(_ hints: RecognitionHints) -> SFSpeechAudioBufferRecognitionRequest {
        makeRequestWithHotwords(hints.providerWords(limit: maximumContextualStrings))
    }

    static func normalizedHotwords(_ hotwords: [String], limit: Int = maximumContextualStrings) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(hotwords.count, limit))
        for raw in hotwords {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(trimmed)
            if result.count == limit { break }
        }
        return result
    }
}
