import Foundation
import XCTest
@testable import VoxRefine
import VoxCore

final class ContextRefinementTests: XCTestCase {
    func testMatcherBufferValidatorAndPromptContext() {
        let matcher = DictionaryFuzzyMatcher(entries: [HotwordEntry("Swift", aliases: ["swfit"]), HotwordEntry("Claude"), HotwordEntry("苹果")])
        XCTAssertEqual(matcher.matches(for: "swfit", limit: 1).first?.entry.phrase, "Swift")
        XCTAssertEqual(matcher.matches(for: "ping guo", limit: 1).first?.entry.phrase, "苹果")

        let buffer = IncrementalRefinementBuffer(previous: "第一句。第二句", current: "第一句。第二句新增", maxDelta: 600, maxPreceding: 240)
        XCTAssertEqual(buffer.frozenPrefix, "第一句。")
        XCTAssertEqual(buffer.joinedText, "第一句。第二句新增")
        let contextBuffer = IncrementalRefinementBuffer(previous: "一。二。三。四。", current: "一。二。三。四。五", maxPreceding: 240)
        XCTAssertEqual(contextBuffer.precedingContext, "三。四。")
        XCTAssertEqual(IncrementalRefinementBuffer.join("hello", "lo world"), "hello world")

        let validator = RefinementOutputValidator()
        XCTAssertEqual(validator.validated("{\"text\":\"fixed\"}", raw: "raw"), "fixed")
        XCTAssertEqual(validator.validated("not json", raw: "raw"), "raw")
        let context = RefinementContext(
            matchedHotwords: [HotwordEntry("Swift"), HotwordEntry("swift")],
            secondaryTranscript: "left rail",
            recognitionHints: RecognitionHints(hotwords: [HotwordEntry("Swift")])
        )
        let prompt = RefinementPromptBuilder.build(request: RefinementRequest(text: "swfit", context: context))
        XCTAssertTrue(prompt.contains("secondaryTranscript"))
        XCTAssertTrue(prompt.contains("\"matchedHotwords\":[\"Swift\"]"))
    }

    func testEditLearner() {
        var learner = DictionaryEditLearner()
        learner.record(from: "swfit", to: "Swift")
        learner.record(from: "swfit", to: "Swift")
        XCTAssertEqual(learner.suggestedAliases(for: "Swift", minimumCount: 2), ["swfit"])
    }
}
