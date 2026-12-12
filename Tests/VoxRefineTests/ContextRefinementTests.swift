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
        let repeated = IncrementalRefinementBuffer(previous: "I am moving. ", current: "I am moving. I am moving.")
        XCTAssertEqual(repeated.joinedText, "I am moving. I am moving.")
        let contextBuffer = IncrementalRefinementBuffer(previous: "一。二。三。四。", current: "一。二。三。四。五", maxPreceding: 240)
        XCTAssertEqual(contextBuffer.precedingContext, "三。四。")
        XCTAssertEqual(IncrementalRefinementBuffer.join("hello", "lo world"), "hello lo world")
        XCTAssertEqual(IncrementalRefinementBuffer.join("The train", "in Boston"), "The train in Boston")
        XCTAssertEqual(IncrementalRefinementBuffer.join("Hello.", "Hello. World"), "Hello. World")
        XCTAssertEqual(IncrementalRefinementBuffer.join("I am", "moving"), "I am moving")
        XCTAssertEqual(IncrementalRefinementBuffer.join("the cat", "ate dinner"), "the cat ate dinner")
        XCTAssertEqual(IncrementalRefinementBuffer.join("I am", "amazing"), "I am amazing")
        XCTAssertEqual(IncrementalRefinementBuffer.join("a dog", "ogre facts"), "a dog ogre facts")
        XCTAssertEqual(IncrementalRefinementBuffer.join("Please send", "end date"), "Please send end date")
        XCTAssertEqual(IncrementalRefinementBuffer.join("你好。", "世界"), "你好。世界")

        let validator = RefinementOutputValidator()
        XCTAssertEqual(validator.validated("{\"text\":\"fixed\"}", raw: "raw"), "fixed")
        XCTAssertEqual(validator.validated("not json", raw: "raw"), "raw")
        let longCandidate = String(repeating: "x", count: 48)
        XCTAssertEqual(
            RefinementOutputValidator(maximumDivergenceMultiplier: Int.max)
                .validated("{\"text\":\"\(longCandidate)\"}", raw: "raw"),
            longCandidate
        )
        let context = RefinementContext(
            matchedHotwords: [HotwordEntry("Swift"), HotwordEntry("swift")],
            secondaryTranscript: "left rail",
            recognitionHints: RecognitionHints(hotwords: [HotwordEntry("Swift")])
        )
        let prompt = RefinementPromptBuilder.build(request: RefinementRequest(text: "swfit", context: context))
        XCTAssertTrue(prompt.contains("secondaryTranscript"))
        XCTAssertTrue(prompt.contains("\"matchedHotwords\":[\"Swift\"]"))
    }

    func testPromptFormatMatchesValidationContract() {
        let plainRequest = RefinementRequest(text: "raw", customPrompt: "Keep it plain")
        let plainPrompt = RefinementPromptBuilder.build(request: plainRequest)
        XCTAssertFalse(plainPrompt.contains("输出严格 JSON"))
        XCTAssertEqual(RefinementOutputValidator().validated("corrected", raw: "raw"), "raw")

        let contextRequest = RefinementRequest(text: "raw", context: RefinementContext(secondaryTranscript: "left"))
        let jsonPrompt = RefinementPromptBuilder.build(request: contextRequest)
        XCTAssertTrue(jsonPrompt.contains("输出严格 JSON"))
        XCTAssertEqual(RefinementOutputValidator().validated("{\"text\":\"corrected\"}", raw: "raw"), "corrected")
    }

    func testIncrementalBufferUsesFullStablePrefixPreservesDeltaAndClampsLimits() {
        let first = String(repeating: "a", count: 500) + "。"
        let second = first + String(repeating: "b", count: 1_100)
        let buffer = IncrementalRefinementBuffer(previous: first, current: second, maxDelta: 100, maxPreceding: 0)
        XCTAssertEqual(buffer.frozenPrefix, first)
        XCTAssertEqual(buffer.precedingContext, "")
        XCTAssertEqual(buffer.delta.count, 100)
        XCTAssertEqual(buffer.remainingDelta.count, 1_000)
        XCTAssertEqual(buffer.unprocessedDelta, buffer.remainingDelta)

        let zero = IncrementalRefinementBuffer(previous: "a。", current: "a。b", maxDelta: 0, maxPreceding: 0)
        XCTAssertEqual(zero.delta, "")
        XCTAssertEqual(zero.remainingDelta, "b")
        XCTAssertNoThrow(_ = IncrementalRefinementBuffer(previous: "a。", current: "a。b", maxDelta: -1, maxPreceding: -1))
    }

    func testFuzzyMatcherRejectsUnrelatedTextAtThreshold() {
        let matcher = DictionaryFuzzyMatcher(entries: [HotwordEntry("Swift")])
        XCTAssertTrue(matcher.matches(for: "completely unrelated", maximumScore: 0.45).isEmpty)
    }

    func testEditLearner() {
        var learner = DictionaryEditLearner()
        learner.record(from: "swfit", to: "Swift")
        learner.record(from: "swfit", to: "Swift")
        XCTAssertEqual(learner.suggestedAliases(for: "Swift", minimumCount: 2), ["swfit"])
    }
}
