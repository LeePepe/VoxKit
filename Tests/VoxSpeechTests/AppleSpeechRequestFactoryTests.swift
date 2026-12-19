import VoxCore
import Speech
import XCTest
@testable import VoxSpeech

final class AppleSpeechRequestFactoryTests: XCTestCase {
    func testRequestEnablesAutomaticPunctuation() {
        let request = DefaultAppleSpeechRequestFactory.makeRequest()

        XCTAssertTrue(request.addsPunctuation)
    }

    func testRequestPreservesLiveResultsAndRecognitionPolicy() {
        let request = DefaultAppleSpeechRequestFactory.makeRequest()

        XCTAssertTrue(request.shouldReportPartialResults)
        XCTAssertFalse(request.requiresOnDeviceRecognition)
    }

    func testRequestsDoNotShareMutableConfiguration() {
        let first = DefaultAppleSpeechRequestFactory.makeRequest()
        first.addsPunctuation = false
        first.shouldReportPartialResults = false

        let second = DefaultAppleSpeechRequestFactory.makeRequest()

        XCTAssertFalse(first === second)
        XCTAssertTrue(second.addsPunctuation)
        XCTAssertTrue(second.shouldReportPartialResults)
    }

    func testRequestWithHotwordsDeduplicatesTrimsAndCapsAt100() {
        var words = ["  VoxKit  ", "voxkit", "", "   ", "SwiftUI"]
        words.append(contentsOf: (0..<120).map { "Term-\($0)" })
        let request = DefaultAppleSpeechRequestFactory.makeRequestWithHotwords(words)

        XCTAssertEqual(request.contextualStrings.count, DefaultAppleSpeechRequestFactory.maximumContextualStrings)
        XCTAssertEqual(request.contextualStrings.prefix(3), ["VoxKit", "SwiftUI", "Term-0"])
    }

    func testRequestWithHintsExpandsEntriesAndCapsAt100() {
        let hints = RecognitionHints(
            hotwords: [HotwordEntry("VoxKit", aliases: ["vox kit"]), HotwordEntry("WhisperKit")],
            maximumHotwords: 20
        )
        let request = DefaultAppleSpeechRequestFactory.makeRequestWithHints(hints)
        XCTAssertEqual(request.contextualStrings, ["VoxKit", "vox kit", "WhisperKit"])
    }
}
