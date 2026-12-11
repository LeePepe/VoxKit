import Foundation
import Synchronization
import VoxCore
import VoxSpeech

public final class SenseVoiceAppleFallbackSource: SpeechSessionSource, ModelLoadingStateProviding,
    QuickRecordingReleaseControlling, Sendable {
    fileprivate enum Rail: Sendable { case local, apple }
    private let local: any SpeechSessionSource
    private let apple: any SpeechSessionSource
    private let localLoading: (any ModelLoadingStateProviding)?
    private let rail = RailBox()

    public init(local: any SpeechSessionSource, apple: any SpeechSessionSource) {
        self.local = local
        self.apple = apple
        self.localLoading = local as? any ModelLoadingStateProviding
    }

    private var preferredSource: any SpeechSessionSource {
        guard localLoading?.modelLoadingState == .ready else { return apple }
        return local
    }

    private var activeSource: any SpeechSessionSource {
        rail.value == .local ? local : rail.value == .apple ? apple : preferredSource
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
        let source: any SpeechSessionSource = preferredSource
        let selected: Rail = source === (local as AnyObject) ? .local : .apple
        rail.value = selected
        do {
            let session = try await source.startSession(language: language)
            return FallbackSpeechSession(primary: session, language: language, local: local, apple: apple, rail: rail)
        } catch {
            guard selected == .local, !(error is CancellationError) else { throw error }
            rail.value = .apple
            let session = try await apple.startSession(language: language)
            return FallbackSpeechSession(primary: session, language: language, local: local, apple: apple, rail: rail)
        }
    }

    public func prepareQuickRecording() throws {
        let source = preferredSource as? any QuickRecordingReleaseControlling
        try source?.prepareQuickRecording()
    }

    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        guard let source = activeSource as? any QuickRecordingReleaseControlling else {
            throw QuickRecordingReleaseError.unsupported
        }
        return try source.freezeQuickRecordingRelease()
    }

    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        guard let source = activeSource as? any QuickRecordingReleaseControlling else {
            throw QuickRecordingReleaseError.unsupported
        }
        try await source.completeQuickRecordingRelease(snapshot)
    }

    public var modelLoadingState: ModelLoadingState { localLoading?.modelLoadingState ?? .idle }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> {
        localLoading?.modelLoadingStates() ?? AsyncStream { continuation in continuation.yield(.idle); continuation.finish() }
    }
}

private final class RailBox: @unchecked Sendable {
    var value: SenseVoiceAppleFallbackSource.Rail?
}

private final class FallbackSpeechSession: SpeechSession, @unchecked Sendable {
    private let stream: AsyncThrowingStream<TranscriptionEvent, Error>
    private let active = Mutex<any SpeechSession?>(nil)
    private var task: Task<Void, Never>!

    init(primary: any SpeechSession, language: Locale, local: any SpeechSessionSource,
         apple: any SpeechSessionSource, rail: RailBox) {
        let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
        stream = pair.stream
        active.withLock { $0 = primary }
        task = Task {
            do {
                for try await event in primary.events() { pair.continuation.yield(event) }
                pair.continuation.finish()
            } catch is CancellationError {
                pair.continuation.finish(throwing: CancellationError())
            } catch {
                do {
                    let fallback = try await apple.startSession(language: language)
                    rail.value = .apple
                    active.withLock { $0 = fallback }
                    for try await event in fallback.events() { pair.continuation.yield(event) }
                    pair.continuation.finish()
                } catch { pair.continuation.finish(throwing: error) }
            }
        }
    }

    deinit { task.cancel() }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { stream }
    func pause() async { await active.withLock { $0 }?.pause() }
    func resume() async { await active.withLock { $0 }?.resume() }
    func stop() async { task.cancel(); await active.withLock { $0 }?.stop() }
    func cancel() async { task.cancel(); await active.withLock { $0 }?.cancel() }
}
