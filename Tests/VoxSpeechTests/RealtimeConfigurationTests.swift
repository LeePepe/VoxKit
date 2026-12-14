import VoxCore
import Foundation
import Speech
import XCTest
@testable import VoxSpeech

final class RealtimeConfigurationTests: XCTestCase {
    func testDedicatedTranscriptionURLAndHeaderKeepSecretsOutOfURLAndDescription() throws {
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "synthetic-secret"), deployment: "speech-live")
        let request = try config.request()
        XCTAssertEqual(request.url?.absoluteString, "wss://example.invalid/openai/v1/realtime?intent=transcription")
        XCTAssertEqual(request.value(forHTTPHeaderField: "api-key"), "synthetic-secret")
        XCTAssertFalse(config.description.contains("synthetic-secret"))
        XCTAssertFalse(config.description.contains("example.invalid"))
    }

    func testRejectsUnsafeEndpointAndDeploymentWithoutEchoingInput() {
        for raw in ["http://example.invalid", "https://user:pass@example.invalid", "https://example.invalid/a",
                    "https://example.invalid?token=secret", "https://example.invalid#secret"] {
            XCTAssertThrowsError(try AzureRealtimeTranscriptionConfig(endpoint: URL(string: raw)!,
                apiKey: Credential(rawValue: "key"), deployment: "live")) { error in
                XCTAssertEqual(error as? RealtimeTranscriptionError, .invalidConfiguration)
                XCTAssertFalse(error.localizedDescription.contains("secret"))
            }
        }
        for name in ["", "../live", "live\n", "a/b"] {
            XCTAssertThrowsError(try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!,
                apiKey: Credential(rawValue: "key"), deployment: name))
        }
    }

    func testThreeArgumentInitializerFunctionValueRemainsSourceCompatible() throws {
        let makeConfig: (URL, Credential, String) throws -> AzureRealtimeTranscriptionConfig =
            AzureRealtimeTranscriptionConfig.init(endpoint:apiKey:deployment:)
        let config = try makeConfig(
            URL(string: "https://example.invalid")!,
            Credential(rawValue: "synthetic-secret"),
            "speech-live"
        )
        XCTAssertEqual(config.deployment, "speech-live")
        XCTAssertEqual(config.endpoint.absoluteString, "https://example.invalid")

        let makeWhisper: (URL, Credential, TimeInterval, Float) -> AzureWhisperConfig =
            AzureWhisperConfig.init(endpoint:apiKey:autoStopSilenceDuration:silenceThreshold:)
        let whisper = makeWhisper(URL(string: "https://example.invalid")!, Credential(rawValue: "synthetic-secret"), 2.5, 0.02)
        XCTAssertTrue(whisper.hotwords.isEmpty)

        let inferredFactory = DefaultAppleSpeechRequestFactory.makeRequest
        XCTAssertTrue(inferredFactory().contextualStrings.isEmpty)
        XCTAssertEqual(DefaultAppleSpeechRequestFactory.makeRequestWithHotwords(["VoxKit"]).contextualStrings, ["VoxKit"])
    }
}
