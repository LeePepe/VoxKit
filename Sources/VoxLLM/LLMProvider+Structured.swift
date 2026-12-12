import Foundation
import VoxCore

public extension LLMProvider {
    func prewarm(systemPrompt: String, staticContext: String? = nil, cacheKey: String = "") async throws {}

    func completeJSON<T: Decodable & Sendable>(prompt: String, as type: T.Type) async throws -> T {
        let output = try await complete(prompt: prompt)
        guard let data = output.data(using: .utf8) else { throw VoxKitError.llmResponseInvalid }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw VoxKitError.llmResponseInvalid }
    }
}
