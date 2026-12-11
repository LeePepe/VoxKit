import Foundation

/// A vocabulary entry used to bias speech recognition and refinement.
public struct HotwordEntry: Sendable, Codable, Equatable, Hashable {
    public let phrase: String
    public let aliases: [String]
    public let weight: Double

    public init(phrase: String, aliases: [String] = [], weight: Double = 1) {
        self.phrase = phrase
        self.aliases = aliases
        self.weight = weight
    }

    public init(_ phrase: String, aliases: [String] = [], weight: Double = 1) {
        self.init(phrase: phrase, aliases: aliases, weight: weight)
    }

    public var allForms: [String] { [phrase] + aliases }
}
