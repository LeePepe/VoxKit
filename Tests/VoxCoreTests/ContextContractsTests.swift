import Foundation
import Testing
@testable import VoxCore

@Test func contextContractsBoundHintsAndForwardFrames() throws {
    let entries = (0..<20).map { HotwordEntry("word\($0)", aliases: ["alias\($0)"]) }
    let hints = RecognitionHints(hotwords: entries, locale: Locale(identifier: "en-US"), maximumHotwords: 12)
    #expect(hints.hotwords.count == 12)
    #expect(hints.boundedHotwords(limit: 3).count == 3)
    #expect(hints.providerWords(limit: 1) == ["word0"])
    #expect(hints.providerWords(limit: 3) == ["word0", "alias0", "word1"])

    let context = RefinementContext(
        matchedHotwords: [entries[0]], secondaryTranscript: "secondary",
        precedingRefinedText: "preceding", userInstructions: "correct only",
        activeApp: ActiveAppContext(bundleIdentifier: "com.example.app", applicationName: "Example"),
        cursor: CursorSurroundingContext(precedingText: "before", followingText: "after"),
        recognitionHints: hints
    )
    let decoded = try JSONDecoder().decode(RefinementContext.self, from: JSONEncoder().encode(context))
    #expect(decoded == context)
    let oversized = try JSONDecoder().decode(RecognitionHints.self, from: Data(#"{"hotwords":[{"phrase":"a","aliases":[],"weight":1},{"phrase":"b","aliases":[],"weight":1}],"maximumHotwords":1}"#.utf8))
    #expect(oversized.hotwords.map(\.phrase) == ["a"])
    let negative = try JSONDecoder().decode(RecognitionHints.self, from: Data(#"{"hotwords":[{"phrase":"a","aliases":[],"weight":1}],"maximumHotwords":-1}"#.utf8))
    #expect(negative.hotwords.isEmpty)
    #expect(PassthroughAudioFrameGate().shouldForward(frameIndex: 0, timestamp: 0))

    let staticProvider = StaticRecognitionHintsProvider(hotwords: ["  VoxKit  ", "", "SwiftUI"])
    #expect(staticProvider.currentRecognitionHints().providerWords(limit: 10) == ["VoxKit", "SwiftUI"])
}
