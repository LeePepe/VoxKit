import Foundation
import Synchronization
import VoxCore
import VoxSpeech

public final class SenseVoiceAppleFallbackSource: SpeechSessionSource, ModelLoadingStateProviding,
    QuickRecordingReleaseControlling, Sendable {
    fileprivate enum Rail: Sendable { case local, apple }
    private let local: any SpeechSessionSource
    private let apple: any SpeechSessionSource
    private let localLoading: any ModelLoadingStateProviding
    private let rail = RailState()

    public init(local: any SpeechSessionSource, apple: any SpeechSessionSource,
                localLoading: any ModelLoadingStateProviding? = nil) {
        self.local = local
        self.apple = apple
        self.localLoading = localLoading ?? (local as? any ModelLoadingStateProviding) ?? IdleModelLoadingState()
    }

    private var preferredSource: any SpeechSessionSource {
        guard localLoading.modelLoadingState == .ready else { return apple }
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
            return FallbackSpeechSession(primary: session, language: language, apple: apple, rail: rail)
        } catch {
            guard selected == .local, !(error is CancellationError) else { throw error }
            rail.value = .apple
            let session = try await apple.startSession(language: language)
            return FallbackSpeechSession(primary: session, language: language, apple: apple, rail: rail)
        }
    }

    public func prepareQuickRecording() throws {
        let source = preferredSource as? any QuickRecordingReleaseControlling
        let selected: Rail = source === (local as AnyObject) ? .local : .apple
        rail.value = selected
        try source?.prepareQuickRecording()
    }

    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        guard let source = activeSource as? any QuickRecordingReleaseControlling else {
            throw QuickRecordingReleaseError.unsupported
        }
        let snapshot = try source.freezeQuickRecordingRelease()
        rail.record(snapshot.sessionID, rail: rail.value ?? .apple)
        return snapshot
    }

    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        let selected = rail.recorded(snapshot.sessionID) ?? rail.value ?? .apple
        let source: (any QuickRecordingReleaseControlling)? = selected == .local
            ? (local as? any QuickRecordingReleaseControlling)
            : (apple as? any QuickRecordingReleaseControlling)
        guard let source else { throw QuickRecordingReleaseError.unsupported }
        defer { rail.remove(snapshot.sessionID) }
        try await source.completeQuickRecordingRelease(snapshot)
    }

    public var modelLoadingState: ModelLoadingState { localLoading.modelLoadingState }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> { localLoading.modelLoadingStates() }
}

private final class RailState: @unchecked Sendable {
    private struct State { var current: SenseVoiceAppleFallbackSource.Rail?; var releases: [UUID: SenseVoiceAppleFallbackSource.Rail] = [:] }
    private let state = Mutex(State(current: nil))
    var value: SenseVoiceAppleFallbackSource.Rail? {
        get { state.withLock { $0.current } }
        set { state.withLock { $0.current = newValue } }
    }
    func record(_ id: UUID, rail: SenseVoiceAppleFallbackSource.Rail) { state.withLock { $0.releases[id] = rail } }
    func recorded(_ id: UUID) -> SenseVoiceAppleFallbackSource.Rail? { state.withLock { $0.releases[id] } }
    func remove(_ id: UUID) { _ = state.withLock { $0.releases.removeValue(forKey: id) } }
}

private final class IdleModelLoadingState: ModelLoadingStateProviding, Sendable {
    var modelLoadingState: ModelLoadingState { .idle }
    func modelLoadingStates() -> AsyncStream<ModelLoadingState> { AsyncStream { $0.yield(.idle); $0.finish() } }
}

private final class FallbackSpeechSession: SpeechSession, @unchecked Sendable {
    private let stream: AsyncThrowingStream<TranscriptionEvent, Error>
    private let active = Mutex<any SpeechSession?>(nil)
    private var task: Task<Void, Never>!

    init(primary: any SpeechSession, language: Locale,
         apple: any SpeechSessionSource, rail: RailState) {
        let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
        stream = pair.stream
        active.withLock { $0 = primary }
        task = Task {
            var latestPreview: TranscriptionResult?
            do {
                for try await event in primary.events() {
                    if case .partial(let result) = event { latestPreview = result }
                    pair.continuation.yield(event)
                }
                pair.continuation.finish()
            } catch is CancellationError {
                pair.continuation.finish(throwing: CancellationError())
            } catch {
                await primary.stop()
                if let latestPreview, !latestPreview.text.isEmpty {
                    let final = TranscriptionResult(text: latestPreview.text, type: .final,
                                                     confidence: latestPreview.confidence,
                                                     timestamp: latestPreview.timestamp,
                                                     locale: latestPreview.locale)
                    pair.continuation.yield(.final(final))
                    pair.continuation.finish()
                } else {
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
    }

    deinit { task.cancel() }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { stream }
    func pause() async { await active.withLock { $0 }?.pause() }
    func resume() async { await active.withLock { $0 }?.resume() }
    func stop() async {
        task.cancel()
        let session = active.withLock { $0 }
        await session?.stop()
        active.withLock { $0 = nil }
    }
    func cancel() async {
        task.cancel()
        let session = active.withLock { $0 }
        await session?.cancel()
        active.withLock { $0 = nil }
    }
}
