import Foundation
import VoxCore

public struct DictionaryFuzzyMatcher: Sendable {
    public struct Match: Sendable, Equatable {
        public let entry: HotwordEntry
        public let distance: Int
        public let score: Double
        public init(entry: HotwordEntry, distance: Int, score: Double) {
            self.entry = entry; self.distance = distance; self.score = score
        }
    }

    private let entries: [HotwordEntry]
    public init(entries: [HotwordEntry]) { self.entries = entries }

    public func matches(for text: String, limit: Int = 12, maximumScore: Double = 0.45) -> [Match] {
        let queryForms = Self.forms(for: text)
        guard !queryForms.isEmpty else { return [] }
        let scoreLimit = min(1, max(0, maximumScore))
        var candidates: [Match] = []
        for entry in entries {
            for entryForm in entry.allForms.flatMap(Self.forms) {
                let match = Self.match(entry: entry, form: entryForm, queries: queryForms)
                if match.score <= scoreLimit { candidates.append(match) }
            }
        }
        return candidates.sorted { lhs, rhs in lhs.score == rhs.score ? lhs.entry.phrase < rhs.entry.phrase : lhs.score < rhs.score }
            .reduce(into: [Match]()) { result, match in
                guard result.count < max(0, limit), !result.contains(where: { $0.entry == match.entry }) else { return }
                result.append(match)
            }
    }

    private static func match(entry: HotwordEntry, form: String, queries: [String]) -> Match {
        let normalizedForm = normalized(form)
        let best = queries.map { query in
            let distance = Self.distance(query, normalizedForm)
            let length = Swift.max(1, Swift.max(query.count, normalizedForm.count))
            return (distance: distance, score: Double(distance) / Double(length))
        }.min { $0.score < $1.score } ?? (distance: normalizedForm.count, score: 1)
        return Match(entry: entry, distance: best.distance, score: best.score)
    }

    public static func normalized(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    /// Returns ordinary normalized text and a deterministic Latin/pinyin form when available.
    public static func forms(for value: String) -> [String] {
        let ordinary = normalized(value)
        let pinyin = normalized(value.applyingTransform(.toLatin, reverse: false) ?? value)
        return Array(Set([ordinary, pinyin].filter { !$0.isEmpty })).sorted()
    }

    private static func distance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs), b = Array(rhs)
        var row = Array(0...b.count)
        for i in 1...a.count {
            var next = [i]
            for j in 1...b.count { next.append(min(next[j - 1] + 1, row[j] + 1, row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))) }
            row = next
        }
        return row[b.count]
    }
}
