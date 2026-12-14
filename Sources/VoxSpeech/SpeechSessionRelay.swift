import Foundation
import Synchronization
import VoxCore

package final class SpeechSessionRelay: Sendable {
    private struct State {
        var id = UUID()
        var continuation: AsyncThrowingStream<TranscriptionEvent, Error>.Continuation?
    }
    private let state = Mutex(State())
    package init() {}
    package struct StagedRelay: Sendable {
        package let id: UUID
        package let stream: AsyncThrowingStream<TranscriptionEvent, Error>
        fileprivate let continuation: AsyncThrowingStream<TranscriptionEvent, Error>.Continuation
    }

    package func stage() -> StagedRelay {
        let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
        return StagedRelay(id: UUID(), stream: pair.stream, continuation: pair.continuation)
    }

    package func commit(_ staged: StagedRelay) {
        let old = state.withLock { state in
            let old = state.continuation
            state = State(id: staged.id, continuation: staged.continuation)
            return old
        }
        old?.finish()
    }

    package func abort(_ staged: StagedRelay, throwing error: (any Error)? = nil) {
        staged.continuation.finish(throwing: error)
    }

    package func open() -> (UUID, AsyncThrowingStream<TranscriptionEvent, Error>) {
        let staged = stage()
        commit(staged)
        return (staged.id, staged.stream)
    }
    package func isCurrent(_ id: UUID) -> Bool { state.withLock { $0.id == id && $0.continuation != nil } }
    @discardableResult
    package func withCurrent(_ id: UUID, _ action: () -> Void) -> Bool {
        state.withLock {
            guard $0.id == id, $0.continuation != nil else { return false }
            action()
            return true
        }
    }
    package func send(_ event: TranscriptionEvent) { state.withLock { $0.continuation }?.yield(event) }
    package func send(_ event: TranscriptionEvent, id: UUID) {
        let current = state.withLock { state in state.id == id ? state.continuation : nil }
        current?.yield(event)
    }
    package func finish(id: UUID? = nil, throwing error: (any Error)? = nil) {
        let current = state.withLock { state -> AsyncThrowingStream<TranscriptionEvent, Error>.Continuation? in
            guard id == nil || state.id == id else { return nil }
            defer { state.continuation = nil }
            return state.continuation
        }
        current?.finish(throwing: error)
    }
}

package protocol SessionDriving: SpeechSessionSource {
    var sessionRelay: SpeechSessionRelay { get }
    func sessionFinalizationPolicy(for id: UUID) -> SpeechFinalizationPolicy
    func bindSessionID(_ id: UUID)
    func setSessionFinalizationPolicy(_ policy: SpeechFinalizationPolicy, id: UUID)
    var finishesRelayOnStopReturn: Bool { get }
    var isBusyStarting: Bool { get }
    func start(language: Locale) async throws
    func start(language: Locale, relayID: UUID) async throws
    func start(language: Locale, staged: SpeechSessionRelay.StagedRelay) async throws
    func stop() async
    func cancel(relayID: UUID) async
    func pause() async
    func resume() async
    func captureDeviceStates() -> AsyncStream<AudioCaptureState>
    func interruptCapture() async
}

extension SessionDriving {
    package func sessionFinalizationPolicy(for id: UUID) -> SpeechFinalizationPolicy { .directAppleFallback }
    package func bindSessionID(_ id: UUID) {}
    package func setSessionFinalizationPolicy(_ policy: SpeechFinalizationPolicy, id: UUID) {}
    package var finishesRelayOnStopReturn: Bool { false }
    package var isBusyStarting: Bool { false }
    package func start(language: Locale, relayID: UUID) async throws {
        bindSessionID(relayID)
        try await start(language: language)
    }
    package func start(language: Locale, staged: SpeechSessionRelay.StagedRelay) async throws {
        sessionRelay.commit(staged)
        try await start(language: language, relayID: staged.id)
    }
    package func cancel(relayID: UUID) async { await stop() }
    package func captureDeviceStates() -> AsyncStream<AudioCaptureState> { captureStates() }
    package func interruptCapture() async {
        await stop()
        sessionRelay.send(.state(.interrupted))
    }
    public func startSession(language: Locale) async throws -> any SpeechSession {
        if isBusyStarting { throw RealtimeTranscriptionError.protocolRejected }
        if isActive { await stop() }
        if isBusyStarting { throw RealtimeTranscriptionError.protocolRejected }
        let staged = sessionRelay.stage()
        let session = DrivenSpeechSession(source: self, id: staged.id, stream: staged.stream, levels: audioLevels())
        do {
            try await start(language: language, staged: staged)
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled { await cancel(relayID: staged.id) }
            if sessionRelay.isCurrent(staged.id) {
                sessionRelay.finish(id: staged.id, throwing: error)
            } else {
                sessionRelay.abort(staged, throwing: error)
            }
            throw error
        }
        return session
    }
}

private final class DrivenSpeechSession: SpeechSession {
    private let source: any SessionDriving
    private let id: UUID
    private let stream: AsyncThrowingStream<TranscriptionEvent, Error>
    private let levels: Task<Void, Never>
    private let interruptions: Task<Void, Never>
    init(source: any SessionDriving, id: UUID, stream: AsyncThrowingStream<TranscriptionEvent, Error>, levels: AsyncStream<Float>) {
        self.source = source
        self.id = id
        self.stream = stream
        let deviceStates = source.captureDeviceStates()
        let levelsTask = Task { [relay = source.sessionRelay] in
            var initial = true
            for await level in levels {
                if initial { initial = false; continue }
                guard !Task.isCancelled, relay.isCurrent(id) else { return }
                relay.send(.level(level), id: id)
            }
        }
        self.levels = levelsTask
        self.interruptions = Task { [levelsTask] in
            for await state in deviceStates {
                guard !Task.isCancelled, source.sessionRelay.isCurrent(id) else { return }
                if state == .interrupted {
                    levelsTask.cancel()
                    await source.interruptCapture()
                    source.sessionRelay.finish(id: id)
                    return
                }
            }
        }
    }
    deinit { levels.cancel(); interruptions.cancel() }
    var finalizationPolicy: SpeechFinalizationPolicy { source.sessionFinalizationPolicy(for: id) }
    func updateFinalizationPolicy(_ policy: SpeechFinalizationPolicy) { source.setSessionFinalizationPolicy(policy, id: id) }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { stream }
    func pause() async { if source.sessionRelay.isCurrent(id) { await source.pause() } }
    func resume() async { if source.sessionRelay.isCurrent(id) { await source.resume() } }
    func stop() async {
        guard source.sessionRelay.isCurrent(id) else { return }
        levels.cancel()
        interruptions.cancel()
        await source.stop()
        if source.finishesRelayOnStopReturn { source.sessionRelay.finish(id: id) }
    }
    func cancel() async {
        guard source.sessionRelay.isCurrent(id) else { return }
        levels.cancel()
        interruptions.cancel()
        source.sessionRelay.finish(id: id, throwing: CancellationError())
        await source.cancel(relayID: id)
    }
}
