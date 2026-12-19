import Foundation

/// Provider-neutral hints passed to speech recognizers.
public struct RecognitionHints: Sendable, Codable, Equatable {
    public let hotwords: [HotwordEntry]
    public let locale: Locale?
    public let maximumHotwords: Int

    private enum CodingKeys: String, CodingKey { case hotwords, locale, maximumHotwords }

    public init(hotwords: [HotwordEntry] = [], locale: Locale? = nil, maximumHotwords: Int = 12) {
        self.hotwords = Array(hotwords.prefix(max(0, maximumHotwords)))
        self.locale = locale
        self.maximumHotwords = max(0, maximumHotwords)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let maximumHotwords = max(0, try container.decodeIfPresent(Int.self, forKey: .maximumHotwords) ?? 12)
        self.init(
            hotwords: try container.decodeIfPresent([HotwordEntry].self, forKey: .hotwords) ?? [],
            locale: try container.decodeIfPresent(Locale.self, forKey: .locale),
            maximumHotwords: maximumHotwords
        )
    }

    /// Returns the bounded provider payload while preserving declaration order.
    public func boundedHotwords(limit: Int) -> [HotwordEntry] {
        Array(hotwords.prefix(max(0, limit)))
    }

    /// Provider-specific, bounded strings suitable for request payloads. The limit applies
    /// after aliases are expanded, so no provider receives more than the requested count.
    public func providerWords(limit: Int = 12, maximumCharacters: Int = 64) -> [String] {
        hotwords.flatMap { entry in
            entry.allForms.map { String($0.prefix(max(0, maximumCharacters))) }
        }.filter { !$0.isEmpty }.prefix(max(0, limit)).map { $0 }
    }
}

/// Supplies the latest provider-neutral recognition hints for each speech session or request.
///
/// Hosts can inject a concrete implementation so hotword updates take effect on subsequent
/// sessions without rebuilding long-lived transcribers or engines.
public protocol RecognitionHintsProviding: Sendable {
    func currentRecognitionHints() -> RecognitionHints
}

/// Fixed recognition hints provider backed by an immutable `RecognitionHints` snapshot.
public struct StaticRecognitionHintsProvider: RecognitionHintsProviding, Sendable, Equatable {
    public let hints: RecognitionHints

    public init(hints: RecognitionHints = RecognitionHints()) {
        self.hints = hints
    }

    public init(hotwords: [String], locale: Locale? = nil) {
        let entries = hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { HotwordEntry($0) }
        self.hints = RecognitionHints(
            hotwords: entries,
            locale: locale,
            maximumHotwords: entries.count
        )
    }

    public func currentRecognitionHints() -> RecognitionHints {
        hints
    }
}
