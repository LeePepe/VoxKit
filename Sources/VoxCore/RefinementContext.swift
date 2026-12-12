import Foundation

/// Identifies the app and window receiving the refined text.
public struct ActiveAppContext: Sendable, Codable, Equatable, Hashable {
    public let bundleIdentifier: String?
    public let applicationName: String?
    public let windowTitle: String?

    public init(bundleIdentifier: String? = nil, applicationName: String? = nil, windowTitle: String? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.windowTitle = windowTitle
    }
}

/// Text surrounding the insertion point; preceding text is required, following text is optional.
public struct CursorSurroundingContext: Sendable, Codable, Equatable, Hashable {
    public let precedingText: String
    public let followingText: String?

    public init(precedingText: String = "", followingText: String? = nil) {
        self.precedingText = precedingText
        self.followingText = followingText
    }
}

/// Non-sensitive context for improving a transcription without logging its contents.
public struct RefinementContext: Sendable, Codable, Equatable {
    public let matchedHotwords: [HotwordEntry]
    public let secondaryTranscript: String?
    public let precedingRefinedText: String?
    public let userInstructions: String?
    public let activeApp: ActiveAppContext?
    public let cursor: CursorSurroundingContext?
    public let recognitionHints: RecognitionHints?

    public init(
        matchedHotwords: [HotwordEntry] = [],
        secondaryTranscript: String? = nil,
        precedingRefinedText: String? = nil,
        userInstructions: String? = nil,
        activeApp: ActiveAppContext? = nil,
        cursor: CursorSurroundingContext? = nil,
        recognitionHints: RecognitionHints? = nil
    ) {
        self.matchedHotwords = matchedHotwords
        self.secondaryTranscript = secondaryTranscript
        self.precedingRefinedText = precedingRefinedText
        self.userInstructions = userInstructions
        self.activeApp = activeApp
        self.cursor = cursor
        self.recognitionHints = recognitionHints
    }
}
