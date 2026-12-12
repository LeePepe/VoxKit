import Foundation

/// Deterministic sentence-aware accumulator for partial dictation.
public struct IncrementalRefinementBuffer: Sendable, Equatable {
    public let frozenPrefix: String
    public let precedingContext: String
    public let delta: String
    public let remainingDelta: String

    public init(previous: String = "", current: String, maxDelta: Int = 600, maxPreceding: Int = 240) {
        let normalizedPrevious = Self.normalize(previous)
        let normalizedCurrent = Self.normalize(current)
        let deltaLimit = max(0, maxDelta)
        let precedingLimit = max(0, maxPreceding)
        let common = Self.commonPrefix(normalizedPrevious, normalizedCurrent)
        let freezeAt = Self.lastBoundary(in: common)
        let prefix = String(common.prefix(freezeAt))
        let suffix = String(normalizedCurrent.dropFirst(prefix.count))
        self.frozenPrefix = prefix
        self.precedingContext = Self.lastSentences(in: prefix, maximumCharacters: precedingLimit)
        self.delta = String(suffix.prefix(deltaLimit))
        self.remainingDelta = String(suffix.dropFirst(deltaLimit))
    }

    public var unprocessedDelta: String { remainingDelta }
    public var joinedText: String { frozenPrefix + delta + remainingDelta }

    public static func join(_ prefix: String, _ suffix: String) -> String {
        let left = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty else { return right }
        guard !right.isEmpty else { return left }
        let overlap: Int? = min(left.count, right.count) >= 2
            ? (2...min(left.count, right.count)).reversed().first { n in
                left.suffix(n).caseInsensitiveCompare(right.prefix(n)) == .orderedSame &&
                Self.hasReliableOverlapEvidence(left: left, right: right, length: n)
            }
            : nil
        if let overlap {
            return left + String(right.dropFirst(overlap))
        }
        let needsSpace = left.last.map { !Self.isCJK($0) } == true && right.first.map { !Self.isCJK($0) } == true
        return left + (needsSpace ? " " : "") + right
    }

    private static func hasReliableOverlapEvidence(left: String, right: String, length: Int) -> Bool {
        let rightAfter = right.dropFirst(length).first
        let rightBoundary = rightAfter == nil || rightAfter?.isWhitespace == true || rightAfter?.isPunctuation == true
        guard rightBoundary else { return false }

        // A multi-character word fragment embedded in the left token is too
        // ambiguous to treat as retransmission: "end" is a valid suffix of
        // "send", not evidence that "end date" repeats text. Keep the
        // two-character fragment case for common chunk boundaries such as
        // "hello" + "lo world".
        let leftBefore = left.dropLast(length).last
        let leftBoundary = leftBefore == nil || leftBefore?.isWhitespace == true || leftBefore?.isPunctuation == true
        return leftBoundary || length <= 2
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x2E80...0x9FFF).contains(scalar.value) ||
            (0xF900...0xFAFF).contains(scalar.value) ||
            (0x20000...0x2FA1F).contains(scalar.value)
        }
    }

    private static func normalize(_ value: String) -> String { value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func commonPrefix(_ lhs: String, _ rhs: String) -> String {
        String(zip(lhs, rhs).prefix { $0 == $1 }.map { $0.0 })
    }
    private static func lastBoundary(in value: String) -> Int {
        let boundaries = value.enumerated().filter { ".!?。！？\n".contains($0.element) }.map { $0.offset + 1 }
        return boundaries.last ?? 0
    }

    private static func lastSentences(in value: String, maximumCharacters: Int) -> String {
        let bounded = String(value.suffix(max(0, maximumCharacters)))
        let boundaries = bounded.enumerated().filter { ".!?。！？\n".contains($0.element) }.map { $0.offset + 1 }
        guard boundaries.count > 2 else { return bounded }
        let start = boundaries[boundaries.count - 3]
        return String(bounded.dropFirst(start))
    }
}
