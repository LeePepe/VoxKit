import Foundation
import VoxCore

package protocol LiveAttemptCoordinator: Sendable {
    func start(language: String) async throws
    func send(_ pcm: Data) async throws
    func finish() async throws -> String
    func cancel() async
}

package struct ProviderLiveAttemptCoordinator: LiveAttemptCoordinator, Sendable {
    private let attempt: any RealtimeASRAttempt
    package init(attempt: any RealtimeASRAttempt) { self.attempt = attempt }
    package func start(language: String) async throws { try await attempt.start(language: language) }
    package func send(_ pcm: Data) async throws { try await attempt.send(pcm) }
    package func finish() async throws -> String { try await attempt.finish() }
    package func cancel() async { await attempt.cancel() }
}
