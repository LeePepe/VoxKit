import Foundation
import XCTest
@testable import VoxLLM
import VoxCore
import VoxRefine

final class StructuredCompletionTests: XCTestCase {
    func testDefaultStructuredCompletionDecodesJSONAndPrewarmIsNoOp() async throws {
        let provider = StructuredProvider()
        try await provider.prewarm(systemPrompt: "system", staticContext: "static", cacheKey: "test")
        let value: Payload = try await provider.completeJSON(prompt: "prompt", as: Payload.self)
        XCTAssertEqual(value.text, "decoded")
    }
}

private struct Payload: Codable, Sendable { let text: String }

private final class StructuredProvider: LLMProvider, Sendable {
    let providerType: LLMProviderType = .appleIntelligence
    let isAvailable = true
    let config = LLMProviderConfig(providerType: .appleIntelligence, modelIdentifier: "test")
    func complete(prompt: String) async throws -> String { "{\"text\":\"decoded\"}" }
    func completeStreaming(prompt: String) async throws -> AsyncThrowingStream<String, Error> { fatalError() }
    func analyze(_ request: AnalysisRequest, steps: Set<AnalysisStep>) async throws -> PartialAnalysis { PartialAnalysis() }
    func refine(_ request: RefinementRequest) async throws -> RefinementResponse { fatalError() }
    func refineStreaming(_ request: RefinementRequest) async throws -> AsyncThrowingStream<String, Error> { fatalError() }
    func validate() async throws {}
    func cancel() {}
}
