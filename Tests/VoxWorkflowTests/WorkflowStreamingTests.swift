import Foundation
import Testing
import VoxCore
import VoxLLM
import VoxRefine
@testable import VoxWorkflow

private actor WorkflowChunkGate {
    let firstChunk: String?
    let trailingChunk: String?
    var continuation: AsyncThrowingStream<String, Error>.Continuation?
    var finished = false
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    init(firstChunk: String? = "first", trailingChunk: String? = "second") {
        self.firstChunk = firstChunk
        self.trailingChunk = trailingChunk
    }

    func stream() -> AsyncThrowingStream<String, Error> {
        let pair = AsyncThrowingStream<String, Error>.makeStream()
        continuation = pair.continuation
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        if let firstChunk { pair.continuation.yield(firstChunk) }
        return pair.stream
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finish() {
        finished = true
        if let trailingChunk { continuation?.yield(trailingChunk) }
        continuation?.finish()
    }
}

private final class WorkflowStreamingProvider: LLMProvider, Sendable {
    let base = WorkflowProvider(.appleIntelligence, calls: WorkflowCalls())
    let gate: WorkflowChunkGate
    init(gate: WorkflowChunkGate) { self.gate = gate }
    var providerType: LLMProviderType { .appleIntelligence }
    var isAvailable: Bool { true }
    var config: LLMProviderConfig { base.config }
    func complete(prompt: String) async throws -> String { try await base.complete(prompt: prompt) }
    func completeStreaming(prompt: String) async throws -> AsyncThrowingStream<String, Error> { await gate.stream() }
    func analyze(_ request: AnalysisRequest, steps: Set<AnalysisStep>) async throws -> PartialAnalysis { try await base.analyze(request, steps: steps) }
    func refine(_ request: RefinementRequest) async throws -> RefinementResponse { try await base.refine(request) }
    func refineStreaming(_ request: RefinementRequest) async throws -> AsyncThrowingStream<String, Error> { await gate.stream() }
    func validate() async throws {}
    func cancel() {}
}

@Test(.timeLimit(.minutes(1))) func testBuiltInRefinementStreamsChunksBeforeProviderCompletion() async throws {
    let gate = WorkflowChunkGate()
    let runtime = WorkflowRuntime(configuration: WorkflowExecutionConfiguration(providers: [.appleIntelligence: WorkflowStreamingProvider(gate: gate)]))
    var chunks: [String] = []
    for try await chunk in try await runtime.refineStreaming(RefinementRequest(text: "input"), preset: .appleSpeech) {
        chunks.append(chunk)
        if chunk == "first" { #expect(await !gate.finished); await gate.finish() }
    }
    #expect(chunks == ["first", "firstsecond"])
    #expect(await gate.finished)
}

@Test(.timeLimit(.minutes(1))) func testCancellationAfterNormalProviderEndDoesNotEmitStructuredChunk() async throws {
    let gate = WorkflowChunkGate(firstChunk: nil, trailingChunk: nil)
    let runtime = WorkflowRuntime(configuration: WorkflowExecutionConfiguration(providers: [.appleIntelligence: WorkflowStreamingProvider(gate: gate)]))
    let stream = try await runtime.refineStreaming(RefinementRequest(text: "raw", context: RefinementContext()), preset: .appleSpeech)
    await gate.waitUntilStarted()
    runtime.cancel()
    await gate.finish()

    var chunks: [String] = []
    do {
        for try await chunk in stream { chunks.append(chunk) }
    } catch is CancellationError {
        // The workflow is expected to finish with cancellation after the provider stream ends.
    }
    #expect(chunks.isEmpty)
}

private final class ScriptedStreamingProvider: LLMProvider, Sendable {
    let providerType: LLMProviderType
    let streamingChunksAreCumulative: Bool
    let chunks: [String]
    var config: LLMProviderConfig { .init(providerType: providerType, modelIdentifier: "scripted-stream") }
    var isAvailable: Bool { true }

    init(type: LLMProviderType, cumulative: Bool, chunks: [String]) {
        self.providerType = type
        self.streamingChunksAreCumulative = cumulative
        self.chunks = chunks
    }

    func complete(prompt: String) async throws -> String {
        streamingChunksAreCumulative ? (chunks.last ?? "") : chunks.joined()
    }

    func completeStreaming(prompt: String) async throws -> AsyncThrowingStream<String, Error> {
        let chunks = self.chunks
        return AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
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

private final class MockSSEURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, [Data]))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, chunks) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Test(.timeLimit(.minutes(1))) func testDeltaStreamingProviderEmitsCumulativeSnapshotsAndSkipsEmptyOrDuplicateSnapshots() async throws {
    let provider = ScriptedStreamingProvider(
        type: .openAICompatible,
        cumulative: false,
        chunks: ["", "今天", "", "天气", "很好", "。"]
    )
    let runtime = WorkflowRuntime(configuration: WorkflowExecutionConfiguration(providers: [.openAICompatible: provider]))
    let preset = Preset.default.overriding(["analysis.skip": "true", "refine.provider": "openAICompatible"])
    let request = RefinementRequest(text: "今天天气很好", customPrompt: "Polish")

    let chunks = try await Array(runtime.refineStreaming(request, preset: preset))
    #expect(chunks == ["今天", "今天天气", "今天天气很好", "今天天气很好。"])
    #expect(chunks.last == "今天天气很好。")
}

@Test(.timeLimit(.minutes(1))) func testCumulativeStreamingProviderEmitsDeduplicatedNonEmptyCumulativeSnapshots() async throws {
    let provider = ScriptedStreamingProvider(
        type: .appleIntelligence,
        cumulative: true,
        chunks: ["", "今天", "今天", "今天天气", "今天天气很好。"]
    )
    let runtime = WorkflowRuntime(configuration: WorkflowExecutionConfiguration(providers: [.appleIntelligence: provider]))
    let preset = Preset.appleSpeech.overriding(["analysis.skip": "true", "refine.provider": "appleIntelligence"])
    let request = RefinementRequest(text: "今天天气很好", customPrompt: "Polish")

    let chunks = try await Array(runtime.refineStreaming(request, preset: preset))
    #expect(chunks == ["今天", "今天天气", "今天天气很好。"])
    #expect(chunks.last == "今天天气很好。")
}

@Test(.timeLimit(.minutes(1))) func testOpenAICompatibleSSEWorkflowRefineStreamingEmitsCumulativeSnapshotsThroughLastPunctuationToken() async throws {
    defer { MockSSEURLProtocol.handler = nil }
    MockSSEURLProtocol.handler = { request in
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        let sseFrames = [
            "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"internal thought\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"   \\n今天\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"天气\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"很好\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"。\"},\"finish_reason\":\"stop\"}]}\n\n",
            "data: [DONE]\n\n",
        ].map { Data($0.utf8) }
        return (response, sseFrames)
    }

    let sessionConfig = URLSessionConfiguration.ephemeral
    sessionConfig.protocolClasses = [MockSSEURLProtocol.self]
    let session = URLSession(configuration: sessionConfig)
    defer { session.invalidateAndCancel() }

    let openAIConfig = OpenAICompatibleLLMConfig(
        baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
        model: "qwen3:4b"
    )
    let provider = OpenAICompatibleLLMProvider(config: openAIConfig, session: session)
    let runtime = WorkflowRuntime(configuration: WorkflowExecutionConfiguration(providers: [.openAICompatible: provider]))
    let preset = Preset.default.overriding(["analysis.skip": "true", "refine.provider": "openAICompatible"])
    let request = RefinementRequest(text: "今天天气很好", customPrompt: "Polish")

    let chunks = try await Array(runtime.refineStreaming(request, preset: preset))
    #expect(chunks == ["今天", "今天天气", "今天天气很好", "今天天气很好。"])
    #expect(chunks.last == "今天天气很好。")

    let structuredRequest = RefinementRequest(
        text: "今天天气很好",
        context: RefinementContext(secondaryTranscript: "今天天气很好")
    )
    MockSSEURLProtocol.handler = { request in
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        let sseFrames = [
            "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"text\\\":\\\"今天\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"天气很好。\\\"}\"},\"finish_reason\":\"stop\"}]}\n\n",
            "data: [DONE]\n\n",
        ].map { Data($0.utf8) }
        return (response, sseFrames)
    }
    let structuredChunks = try await Array(runtime.refineStreaming(structuredRequest, preset: preset))
    #expect(structuredChunks == ["今天天气很好。"])
}
