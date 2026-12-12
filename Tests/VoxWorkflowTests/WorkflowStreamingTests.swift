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
    #expect(chunks == ["first", "second"])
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
