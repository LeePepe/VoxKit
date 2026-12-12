import Foundation

/// Accumulates a stream according to the provider's explicit chunk contract.
public struct RefinementStreamAccumulator: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case delta
        case cumulative
    }

    public private(set) var text: String
    private let mode: Mode

    public init(mode: Mode = .delta) {
        text = ""
        self.mode = mode
    }

    public mutating func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        guard mode == .cumulative else {
            text += chunk
            return
        }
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
    public init(maximumDivergenceMultiplier: Int = 3) {
        self.maximumDivergenceMultiplier = max(0, maximumDivergenceMultiplier)
    }

    public func validated(_ output: String, raw: String) -> String {
        let candidate = Self.extractText(output)
        guard !candidate.isEmpty else { return raw }
        let maximumLength: Int
        if maximumDivergenceMultiplier == 0 {
            maximumLength = 0
        } else if raw.count > Int.max / maximumDivergenceMultiplier {
            maximumLength = Int.max
        } else {
            maximumLength = max(1, raw.count * maximumDivergenceMultiplier)
        }
        guard candidate.count < 48 || candidate.count <= maximumLength else { return raw }
        return candidate
    }

    private static func extractText(_ output: String) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) else { return "" }
        if let value = object as? [String: Any], let text = value["text"] as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return ""
    }
}
