import Foundation
import VoxCore
import VoxSpeech
@testable import VoxSpeechSenseVoice

final class FakeSpeechSource: SpeechSessionSource, ModelLoadingStateProviding, QuickRecordingReleaseControlling, @unchecked Sendable {
    let state: ModelLoadingState
    let failureAfterPartial: Bool
    var quickReleaseCompletions = 0
    var startCount = 0
    init(state: ModelLoadingState, failureAfterPartial: Bool) { self.state = state; self.failureAfterPartial = failureAfterPartial }
    var providerKind: ASRProviderType { .custom }
    var supportedLanguages: [Locale] { [Locale(identifier: "en-US")] }
    var isActive: Bool { false }
    var hasMicrophonePermission: Bool { true }
    var hasSpeechPermission: Bool { true }
    func requestMicrophonePermission() async -> Bool { true }
    func requestSpeechPermission() async -> Bool { true }
    func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.finish() } }
    func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
    func startSession(language: Locale) async throws -> any SpeechSession {
        startCount += 1
        return FakeSpeechSession(failureAfterPartial: failureAfterPartial)
    }
    var modelLoadingState: ModelLoadingState { state }
    func modelLoadingStates() -> AsyncStream<ModelLoadingState> { AsyncStream { $0.yield(state); $0.finish() } }
    func prepareQuickRecording() throws {}
    func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot { .init(sessionID: UUID(), hasRecognizedSpeech: true) }
    func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws { quickReleaseCompletions += 1 }
}

private final class FakeSpeechSession: SpeechSession, @unchecked Sendable {
    let failureAfterPartial: Bool
    init(failureAfterPartial: Bool) { self.failureAfterPartial = failureAfterPartial }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.partial(.init(text: failureAfterPartial ? "live preview" : "apple preview", type: .partial)))
            if failureAfterPartial { continuation.finish(throwing: TestFailure()) }
            else {
                continuation.yield(.final(.init(text: "apple final", type: .final)))
                continuation.finish()
            }
        }
    }
    func pause() async {}
    func resume() async {}
    func stop() async {}
    func cancel() async {}
}

private struct TestFailure: Error {}
