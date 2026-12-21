import Foundation
import Synchronization
import XCTest
import VoxLLM
import VoxCore
import VoxRefine

final class LLMKitTests: XCTestCase {
    func testPlaceholder() {
        XCTAssertTrue(true)
    }

    func testAzureFoundryProviderTypeIsSupported() {
        XCTAssertNotNil(LLMProviderType(rawValue: "azureFoundry"))
    }

    func testProviderTypesIncludeAppleAzureAndOpenAICompatible() {
        XCTAssertEqual(
            Set(LLMProviderType.allCases),
            Set([.appleIntelligence, .azureFoundry, .openAICompatible])
        )
        XCTAssertEqual(LLMProviderType(rawValue: "openAICompatible"), .openAICompatible)
    }

    func testAzureFoundryProviderValidateRequiresEndpointAndAPIKey() async {
        let provider = AzureFoundryProvider(
            config: LLMProviderConfig(
                providerType: .azureFoundry,
                modelIdentifier: "gpt-4.1-mini"
            )
        )

        do {
            try await provider.validate()
            XCTFail("Expected validation to fail for missing endpoint/API key")
        } catch VoxKitError.llmProviderNotConfigured {
            XCTAssertTrue(true)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testIntentAndToneAnalysis() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("FoundationModels assets unavailable on iOS Simulator")
        #endif
        let provider = AppleIntelligenceProvider()
        guard provider.isAvailable else {
            throw XCTSkip("Apple Intelligence 不可用，跳过 intent/tone 测试。")
        }

        let request = AnalysisRequest(text: "今天是周六不是周日")
        let partial = try await provider.analyze(request, steps: [.intent, .tone])

        XCTAssertNotNil(partial.intent)
        XCTAssertNotNil(partial.tone)
        if let confidence = partial.intent?.confidence {
            XCTAssertGreaterThanOrEqual(confidence, 0.0)
            XCTAssertLessThanOrEqual(confidence, 1.0)
        }
        if let confidence = partial.tone?.confidence {
            XCTAssertGreaterThanOrEqual(confidence, 0.0)
            XCTAssertLessThanOrEqual(confidence, 1.0)
        }
    }

    func testMergerPromptAllowsContextualCorrectionAndRelaxedLengthCap() async throws {
        let appleSpeech = "我们需要接入手飞特包和克劳德模型"
        let whisper = "我们需要接入斯威夫特包和克劳德模型"
        let expectedOutput = "我们需要接入 Swift 包和 Claude 模型。"
        let provider = StubMergerLLMProvider(result: .success(expectedOutput))
        let logger = CanaryLogger()
        let merger = LLMTranscriptionMerger(provider: provider, logger: logger)

        let merged = try await merger.merge(appleSpeech: appleSpeech, whisper: whisper)

        XCTAssertEqual(merged, expectedOutput)
        let prompt = try XCTUnwrap(provider.lastPrompt)
        let maxLen = max(appleSpeech.count, whisper.count)
        let expectedMaxAllowedLen = maxLen + max(12, maxLen / 5)
        XCTAssertFalse(prompt.contains("只能使用 A 和 B 中已有的词"))
        XCTAssertTrue(prompt.contains("同音错别字"))
        XCTAssertTrue(prompt.contains("专有名词"))
        XCTAssertTrue(prompt.contains("标点"))
        XCTAssertTrue(prompt.contains("严禁"))
        XCTAssertTrue(prompt.contains("\(expectedMaxAllowedLen)"))
        XCTAssertTrue(logger.assertNoCanaryLeak(canaryStrings: [appleSpeech, whisper, expectedOutput]))
    }

    func testMergerAcceptsOutputUpToMaxAllowedLengthAndRejectsLongerHallucination() async throws {
        let appleSpeech = String(repeating: "甲", count: 80)
        let whisper = String(repeating: "乙", count: 85)
        let maxAllowedLen = 85 + max(12, 85 / 5) // 102

        let boundaryOutput = String(repeating: "丙", count: maxAllowedLen)
        let okProvider = StubMergerLLMProvider(result: .success(boundaryOutput))
        let okLogger = CanaryLogger()
        let okMerger = LLMTranscriptionMerger(provider: okProvider, logger: okLogger)
        let accepted = try await okMerger.merge(appleSpeech: appleSpeech, whisper: whisper)
        XCTAssertEqual(accepted, boundaryOutput)

        let hallucinatedOutput = String(repeating: "丁", count: maxAllowedLen + 1)
        let tooLongProvider = StubMergerLLMProvider(result: .success(hallucinatedOutput))
        let tooLongLogger = CanaryLogger()
        let tooLongMerger = LLMTranscriptionMerger(provider: tooLongProvider, logger: tooLongLogger)
        let fallback = try await tooLongMerger.merge(appleSpeech: appleSpeech, whisper: whisper)
        XCTAssertEqual(fallback, whisper)
        XCTAssertTrue(tooLongLogger.recordedFields.contains { fields in
            fields.contains(.int("merged_length", maxAllowedLen + 1)) &&
            fields.contains(.int("max_allowed_length", maxAllowedLen))
        })
        XCTAssertTrue(tooLongLogger.assertNoCanaryLeak(canaryStrings: [appleSpeech, whisper, hallucinatedOutput]))
    }

    func testMergerLogsSanitizedErrorReasonAndFallsBackToWhisperOnFailure() async throws {
        let secretSentinel = "SECRET_TRANSCRIPT_SENTINEL"
        let appleSpeech = "apple_\(secretSentinel)"
        let whisper = "whisper_\(secretSentinel)"

        let voxErrorProvider = StubMergerLLMProvider(result: .failure(VoxKitError.llmQuotaExceeded))
        let voxErrorLogger = CanaryLogger()
        let voxErrorMerger = LLMTranscriptionMerger(provider: voxErrorProvider, logger: voxErrorLogger)
        let fallback1 = try await voxErrorMerger.merge(appleSpeech: appleSpeech, whisper: whisper)
        XCTAssertEqual(fallback1, whisper)
        XCTAssertTrue(voxErrorLogger.recordedFields.contains { fields in
            fields.contains(.label("error_kind", .reason("quota_exceeded")))
        })
        XCTAssertTrue(voxErrorLogger.assertNoCanaryLeak(canaryStrings: [secretSentinel]))

        let cancelProvider = StubMergerLLMProvider(result: .failure(CancellationError()))
        let cancelLogger = CanaryLogger()
        let cancelMerger = LLMTranscriptionMerger(provider: cancelProvider, logger: cancelLogger)
        let fallback2 = try await cancelMerger.merge(appleSpeech: appleSpeech, whisper: whisper)
        XCTAssertEqual(fallback2, whisper)
        XCTAssertTrue(cancelLogger.recordedFields.contains { fields in
            fields.contains(.label("error_kind", .reason("cancelled")))
        })

        let nsError = NSError(
            domain: "TestDomain",
            code: 429,
            userInfo: [NSLocalizedDescriptionKey: "leaked \(secretSentinel)"]
        )
        let nsErrorProvider = StubMergerLLMProvider(result: .failure(nsError))
        let nsErrorLogger = CanaryLogger()
        let nsErrorMerger = LLMTranscriptionMerger(provider: nsErrorProvider, logger: nsErrorLogger)
        let fallback3 = try await nsErrorMerger.merge(appleSpeech: appleSpeech, whisper: whisper)
        XCTAssertEqual(fallback3, whisper)
        XCTAssertTrue(nsErrorLogger.recordedFields.contains { fields in
            fields.contains(.label("error_kind", .reason("ns_error"))) &&
            fields.contains(.int("error_code", 429))
        })
        XCTAssertTrue(nsErrorLogger.assertNoCanaryLeak(canaryStrings: [secretSentinel, "TestDomain"]))
    }
}

private final class StubMergerLLMProvider: LLMProvider, Sendable {
    let config = LLMProviderConfig(providerType: .azureFoundry, modelIdentifier: "stub-merger")
    var providerType: LLMProviderType { .azureFoundry }
    var isAvailable: Bool { true }

    private let result: Result<String, any Error>
    private let capturedPrompt = Mutex<String?>(nil)

    var lastPrompt: String? {
        capturedPrompt.withLock { $0 }
    }

    init(result: Result<String, any Error>) {
        self.result = result
    }

    func complete(prompt: String) async throws -> String {
        capturedPrompt.withLock { $0 = prompt }
        return try result.get()
    }

    func completeStreaming(prompt: String) async throws -> AsyncThrowingStream<String, Error> {
        let text = try await complete(prompt: prompt)
        return AsyncThrowingStream { continuation in
            continuation.yield(text)
            continuation.finish()
        }
    }

    func analyze(_ request: AnalysisRequest, steps: Set<AnalysisStep>) async throws -> PartialAnalysis {
        PartialAnalysis()
    }

    func refine(_ request: RefinementRequest) async throws -> RefinementResponse {
        RefinementResponse(originalText: request.text, refinedText: try await complete(prompt: request.text))
    }

    func refineStreaming(_ request: RefinementRequest) async throws -> AsyncThrowingStream<String, Error> {
        try await completeStreaming(prompt: request.text)
    }

    func validate() async throws {}
    func cancel() {}
}
