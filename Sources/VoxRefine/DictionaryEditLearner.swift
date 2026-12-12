import Foundation
import VoxCore

public struct DictionaryEditLearner: Sendable {
    private var counts: [String: Int]
    public init() { counts = [:] }
    public mutating func record(from: String, to: String) {
        let key = DictionaryFuzzyMatcher.normalized(from) + "->" + DictionaryFuzzyMatcher.normalized(to)
        guard !key.hasPrefix("->") && !key.hasSuffix("->") else { return }
        counts[key, default: 0] += 1
    }
    public func suggestedAliases(for phrase: String, minimumCount: Int = 1) -> [String] {
        let canonical = DictionaryFuzzyMatcher.normalized(phrase)
        return counts.compactMap { key, count in
            guard count >= minimumCount else { return nil }
            let parts = key.components(separatedBy: "->")
            guard parts.count == 2, parts[1] == canonical else { return nil }
            return parts[0]
        }.sorted()
    }
}
