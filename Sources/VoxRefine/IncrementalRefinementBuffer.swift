import Foundation

/// Deterministic sentence-aware accumulator for partial dictation.
public struct IncrementalRefinementBuffer: Sendable, Equatable {
    public let frozenPrefix: String
    public let precedingContext: String
    public let delta: String

    public init(previous: String = "", current: String, maxDelta: Int = 600, maxPreceding: Int = 240) {
        let normalizedPrevious = Self.normalize(previous)
        let normalizedCurrent = Self.normalize(current)
        let common = Self.commonPrefix(normalizedPrevious, normalizedCurrent)
        let freezeAt = Self.lastBoundary(in: String(common.prefix(min(common.count, maxPreceding))))
        let prefix = String(common.prefix(freezeAt))
        let suffix = String(normalizedCurrent.dropFirst(prefix.count))
        self.frozenPrefix = prefix
        self.precedingContext = String(prefix.suffix(max(0, maxPreceding)))
        self.delta = String(suffix.prefix(max(0, maxDelta)))
    }

    public var joinedText: String { Self.join(frozenPrefix, delta) }

    public static func join(_ prefix: String, _ suffix: String) -> String {
        let left = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty else { return right }
        guard !right.isEmpty else { return left }
        let overlap = (1...min(left.count, right.count)).reversed().first { n in left.suffix(n).caseInsensitiveCompare(right.prefix(n)) == .orderedSame }
        return left + (overlap.map { String(right.dropFirst($0)) } ?? (left.last?.isPunctuation == true ? right : " " + right))
    }

    private static func normalize(_ value: String) -> String { value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func commonPrefix(_ lhs: String, _ rhs: String) -> String {
        String(zip(lhs, rhs).prefix { $0 == $1 }.map { $0.0 })
    }
    private static func lastBoundary(in value: String) -> Int {
        let boundaries = value.enumerated().filter { ".!?。！？\n".contains($0.element) }.map { $0.offset + 1 }
        return boundaries.last ?? 0
    }
}
