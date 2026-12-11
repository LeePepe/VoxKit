import Foundation
import VoxCore
import VoxSpeech

public final class SenseVoiceAppleFallbackSource: SpeechSessionSource, ModelLoadingStateProviding, Sendable {
    private let local: any SpeechSessionSource
    private let apple: any SpeechSessionSource
    private let localLoading: (any ModelLoadingStateProviding)?

    public init(local: any SpeechSessionSource, apple: any SpeechSessionSource) {
        self.local = local
        self.apple = apple
        self.localLoading = local as? any ModelLoadingStateProviding
    }

    private var activeSource: any SpeechSessionSource {
        guard localLoading?.modelLoadingState == .ready else { return apple }
        return local
    }

    public var providerKind: ASRProviderType { activeSource.providerKind }
    public var supportedLanguages: [Locale] { activeSource.supportedLanguages }
    public var isActive: Bool { activeSource.isActive }
    public var hasMicrophonePermission: Bool { activeSource.hasMicrophonePermission }
    public var hasSpeechPermission: Bool { activeSource.hasSpeechPermission }
    public func requestMicrophonePermission() async -> Bool { await activeSource.requestMicrophonePermission() }
    public func requestSpeechPermission() async -> Bool { await activeSource.requestSpeechPermission() }
    public func captureStates() -> AsyncStream<AudioCaptureState> { activeSource.captureStates() }
    public func audioLevels() -> AsyncStream<Float> { activeSource.audioLevels() }

    public func startSession(language: Locale) async throws -> any SpeechSession {
        do { return try await local.startSession(language: language) }
        catch { return try await apple.startSession(language: language) }
    }

    public var modelLoadingState: ModelLoadingState { localLoading?.modelLoadingState ?? .idle }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> {
        localLoading?.modelLoadingStates() ?? AsyncStream { continuation in continuation.yield(.idle); continuation.finish() }
    }
}
