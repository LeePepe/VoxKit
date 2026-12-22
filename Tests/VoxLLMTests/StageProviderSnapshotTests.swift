import VoxCore
import VoxRefine
import Foundation
import Synchronization
import XCTest
@testable import VoxLLM

final class StageProviderSnapshotTests: XCTestCase {
    func testMergerNeverLogsInputPromptOrOutputContent() async throws {
        let logger = CanaryLogger()
        let provider = FakeStageProvider(type: .appleIntelligence)
        let service = DefaultLLMService(providers: [.appleIntelligence: provider], logger: logger)
        let merger = LLMTranscriptionMerger(llmService: service, logger: logger)
        let apple = "PRIVATE_APPLE_SENTINEL"
        let whisper = "PRIVATE_WHISPER_SENTINEL"
        let output = try await merger.merge(appleSpeech: apple, whisper: whisper)
        XCTAssertEqual(output, "appleIntelligence")
        XCTAssertFalse(logger.recordedMessages.isEmpty)
        XCTAssertTrue(logger.assertNoCanaryLeak(canaryStrings: [apple, whisper, output]))
    }

    func testAnalysisEntityAndTagContentNeverEntersLogs() async throws {
        let logger = FakeStageLogger()
        let provider = FakeStageProvider(type: .appleIntelligence)
        let service = DefaultLLMService(providers: [.appleIntelligence: provider], logger: logger)
        _ = try await service.refine(.init(text: "PRIVATE_INPUT_SENTINEL"))
        XCTAssertFalse(logger.messages.withLock { $0.isEmpty })
        XCTAssertFalse(logger.messages.withLock { $0.contains { $0.contains("PRIVATE_") } })
    }

    func testProviderChangeDuringAnalysisDoesNotChangeInFlightRefinement() async throws {
        let gate = FakeAnalysisGate()
        let apple = FakeStageProvider(type: .appleIntelligence, gate: gate)
        let azure = FakeStageProvider(type: .azureFoundry)
        let service = DefaultLLMService(providers: [.appleIntelligence: apple, .azureFoundry: azure])
        let operation = Task {
            let stream = try await service.refineStreaming(.init(text: "synthetic input"))
            var result = ""
            for try await chunk in stream { result += chunk }
            return result
        }
        await gate.entered()
        try service.setProvider(.init(providerType: .azureFoundry, modelIdentifier: "fixture"))
        await gate.release()
        let result = try await operation.value
        XCTAssertEqual(result, "appleIntelligence")
        service.setSkipContentAnalysis(true)
        let next = try await service.refine(.init(text: "synthetic input"))
        XCTAssertEqual(next.refinedText, "azureFoundry")
    }

    func testStreamAccumulatorModesPreserveDeltaChunksAndNormalizeCumulativeSnapshots() {
        var cumulative = RefinementStreamAccumulator(mode: .cumulative)
        for chunk in ["{\"text\":\"", "{\"text\":\"corrected", "{\"text\":\"corrected\"}"] { cumulative.append(chunk) }
        XCTAssertEqual(cumulative.text, "{\"text\":\"corrected\"}")
        cumulative.append("{\"text\":\"revised\"}")
        cumulative.append("{\"text\":\"rev\"}")
        XCTAssertEqual(cumulative.text, "{\"text\":\"rev\"}")
        XCTAssertEqual(RefinementOutputValidator().validated(cumulative.text, raw: "raw"), "rev")
        cumulative = RefinementStreamAccumulator(mode: .cumulative)
        cumulative.append("{\"text\":\"corrected\"}")
        cumulative.append("")
        XCTAssertEqual(cumulative.text, "")
        XCTAssertEqual(RefinementOutputValidator().validated(cumulative.text, raw: "raw"), "raw")
        cumulative.append("{\"text\":\"corrected\"}")
        XCTAssertEqual(RefinementOutputValidator().validated(cumulative.text, raw: "raw"), "corrected")

        var deltas = RefinementStreamAccumulator(mode: .delta)
        for chunk in ["ha", "ha", "ha"] { deltas.append(chunk) }
        XCTAssertEqual(deltas.text, "hahaha")
        for chunk in ["{\"text\":\"", "corrected", "\"}"] { deltas.append(chunk) }
        XCTAssertEqual(deltas.text, "hahaha{\"text\":\"corrected\"}")
    }

    func testValidatorHandlesExtremeMultiplierWithoutOverflow() {
        let candidate = String(repeating: "x", count: 48)
        let output = "{\"text\":\"\(candidate)\"}"
        XCTAssertEqual(RefinementOutputValidator(maximumDivergenceMultiplier: Int.max).validated(output, raw: "raw"), candidate)
        XCTAssertEqual(RefinementOutputValidator(maximumDivergenceMultiplier: -1).maximumDivergenceMultiplier, 0)
    }

    func testContextRefinementUsesJSONValidationForBatchAndStreaming() async throws {
        let provider = FakeStageProvider(type: .appleIntelligence, completionResult: "{\"text\":\"corrected\"}")
        let service = DefaultLLMService(providers: [.appleIntelligence: provider])
        let request = RefinementRequest(text: "raw", context: RefinementContext(secondaryTranscript: "left"))
        let response = try await service.refine(request)
        XCTAssertEqual(response.refinedText, "corrected")
        let chunks = try await Array(service.refineStreaming(request))
        XCTAssertEqual(chunks, ["corrected"])
    }

    func testContextFreeRefinementKeepsProviderTextForBatchAndStreaming() async throws {
        let provider = FakeStageProvider(type: .appleIntelligence, completionResult: "plain corrected")
        let service = DefaultLLMService(providers: [.appleIntelligence: provider])
        let request = RefinementRequest(text: "raw")
        let response = try await service.refine(request)
        let chunks = try await Array(service.refineStreaming(request))
        XCTAssertEqual(response.refinedText, "plain corrected")
        XCTAssertEqual(chunks, ["plain corrected"])
    }

    func testDefaultLLMServiceRefineStreamingAccumulatesDeltaAndCumulativeChunksConsistently() async throws {
        let deltaProvider = FakeStageProvider(
            type: .openAICompatible,
            streamingChunks: ["", "今天", "", "天气", "很好", "。"],
            cumulativeStreaming: false
        )
        let deltaService = DefaultLLMService(providers: [.openAICompatible: deltaProvider])
        try deltaService.setProvider(.init(providerType: .openAICompatible, modelIdentifier: "fixture"))
        deltaService.setSkipContentAnalysis(true)

        let deltaChunks = try await Array(deltaService.refineStreaming(.init(text: "今天天气很好")))
        XCTAssertEqual(deltaChunks, ["今天", "今天天气", "今天天气很好", "今天天气很好。"])
        XCTAssertEqual(deltaChunks.last, "今天天气很好。")

        let cumulativeProvider = FakeStageProvider(
            type: .appleIntelligence,
            streamingChunks: ["", "今天", "今天", "今天天气", "今天天气很好。"],
            cumulativeStreaming: true
        )
        let cumulativeService = DefaultLLMService(providers: [.appleIntelligence: cumulativeProvider])
        cumulativeService.setSkipContentAnalysis(true)

        let cumulativeChunks = try await Array(cumulativeService.refineStreaming(.init(text: "今天天气很好")))
        XCTAssertEqual(cumulativeChunks, ["今天", "今天天气", "今天天气很好。"])
        XCTAssertEqual(cumulativeChunks.last, "今天天气很好。")

        let cumulativeComplete = try await cumulativeService.complete(prompt: "prompt")
        XCTAssertEqual(cumulativeComplete, "今天天气很好。")
    }

    func testIntentAndToneUseIndependentlySelectedProviders() async throws {
        let apple = FakeStageProvider(type: .appleIntelligence)
        let azure = FakeStageProvider(type: .azureFoundry)
        let service = DefaultLLMService(providers: [.appleIntelligence: apple, .azureFoundry: azure])
        try service.setProvider(.init(providerType: .azureFoundry, modelIdentifier: "fixture", options: [
            "analysis.intent.provider": "appleIntelligence", "analysis.tone.provider": "azureFoundry"
        ]))
        _ = try await service.refine(.init(text: "synthetic input"))
        XCTAssertTrue(apple.steps.contains(.intent))
        XCTAssertFalse(apple.steps.contains(.tone))
        XCTAssertTrue(azure.steps.contains(.tone))
        XCTAssertFalse(azure.steps.contains(.intent))
    }
}

private final class FakeStageProvider: LLMProvider, Sendable {
    let config: LLMProviderConfig
    private let captured = Mutex<Set<AnalysisStep>>([])
    private let gate: FakeAnalysisGate?
    var providerType: LLMProviderType { config.providerType }
    var isAvailable: Bool { true }
    var streamingChunksAreCumulative: Bool { cumulativeStreaming }
    var steps: Set<AnalysisStep> { captured.withLock { $0 } }
    private let completionResult: String
    private let streamingChunks: [String]?
    private let cumulativeStreaming: Bool
    init(
        type: LLMProviderType,
        gate: FakeAnalysisGate? = nil,
        completionResult: String? = nil,
        streamingChunks: [String]? = nil,
        cumulativeStreaming: Bool = false
    ) {
        config = .init(providerType: type, modelIdentifier: "fixture")
        self.gate = gate
        self.completionResult = completionResult ?? type.rawValue
        self.streamingChunks = streamingChunks
        self.cumulativeStreaming = cumulativeStreaming
    }
    func complete(prompt: String) async throws -> String { completionResult }
    func completeStreaming(prompt: String) async throws -> AsyncThrowingStream<String, Error> {
        let chunks = streamingChunks ?? [completionResult]
        return AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        }
    }
    func analyze(_ request: AnalysisRequest, steps: Set<AnalysisStep>) async throws -> PartialAnalysis {
        captured.withLock { $0.formUnion(steps) }
        await gate?.waitOnce()
        return PartialAnalysis(entities: ["PRIVATE_ENTITY_SENTINEL"], tags: ["PRIVATE_TAG_SENTINEL"])
    }
    func refine(_ request: RefinementRequest) async throws -> RefinementResponse {
        .init(originalText: request.text, refinedText: providerType.rawValue)
    }
    func refineStreaming(_ request: RefinementRequest) async throws -> AsyncThrowingStream<String, Error> {
        try await completeStreaming(prompt: request.text)
    }
    func validate() async throws {}
    func cancel() {}
}

private final class FakeStageLogger: VoxLogger, Sendable {
    func log(_ level: VoxLogLevel, _ message: StaticString, fields: [VoxLogField]) {
        let output = String(describing: message) + fields.map { $0.value.text }.joined(separator: " ")
        messages.withLock { $0.append(output) }
    }

    let messages = Mutex<[String]>([])
}

private actor FakeAnalysisGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []
    private var released = false
    func waitOnce() async {
        if released { return }
        await withCheckedContinuation { continuation in
            waiting = continuation
            observers.forEach { $0.resume() }; observers.removeAll()
        }
    }
    func entered() async {
        if waiting != nil { return }
        await withCheckedContinuation { observers.append($0) }
    }
    func release() { released = true; waiting?.resume(); waiting = nil }
}
