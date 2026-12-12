import Foundation

/// Normalizes providers that emit cumulative snapshots with providers that emit deltas.
public struct RefinementStreamAccumulator: Sendable, Equatable {
    public private(set) var text: String

    public init() { text = "" }

    public mutating func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        if text.isEmpty {
            text = chunk
        } else if chunk.hasPrefix(text) {
            text = chunk
        } else if text.hasPrefix(chunk) {
            return
        } else {
            text += chunk
        }
    }
}

public struct RefinementOutputValidator: Sendable {
    public let maximumDivergenceMultiplier: Int
    public init(maximumDivergenceMultiplier: Int = 3) { self.maximumDivergenceMultiplier = maximumDivergenceMultiplier }

    public func validated(_ output: String, raw: String) -> String {
        let candidate = Self.extractText(output)
        guard !candidate.isEmpty else { return raw }
        guard candidate.count < 48 || candidate.count <= max(1, raw.count * maximumDivergenceMultiplier) else { return raw }
        return candidate
    }

    private static func extractText(_ output: String) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) else { return "" }
        if let value = object as? [String: Any], let text = value["text"] as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return ""
    }
}
