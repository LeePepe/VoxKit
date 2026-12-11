import Foundation

/// Provider-neutral hints passed to speech recognizers.
public struct RecognitionHints: Sendable, Codable, Equatable {
    public let hotwords: [HotwordEntry]
    public let locale: Locale?
    public let maximumHotwords: Int

    public init(hotwords: [HotwordEntry] = [], locale: Locale? = nil, maximumHotwords: Int = 12) {
        self.hotwords = Array(hotwords.prefix(max(0, maximumHotwords)))
        self.locale = locale
        self.maximumHotwords = max(0, maximumHotwords)
    }

    /// Returns the bounded provider payload while preserving declaration order.
    public func boundedHotwords(limit: Int) -> [HotwordEntry] {
        Array(hotwords.prefix(max(0, limit)))
    }

    /// Provider-specific, bounded strings suitable for request payloads.
    public func providerWords(limit: Int = 12, maximumCharacters: Int = 64) -> [String] {
        boundedHotwords(limit: limit).flatMap { entry in
            entry.allForms.map { String($0.prefix(max(0, maximumCharacters))) }
        }.filter { !$0.isEmpty }
    }
}
