import Foundation
import Synchronization
import VoxCore
import VoxSpeech
@testable import VoxSpeechSenseVoice

final class FakeSpeechSource: SpeechSessionSource, ModelLoadingStateProviding, QuickRecordingReleaseControlling, @unchecked Sendable {
    private let loadingState: Mutex<ModelLoadingState>
    var failureAfterPartial: Bool
    let emitPreviewBeforeFailure: Bool
    var startError: Error?
    var quickReleaseCompletions = 0
    var prepareCount = 0
    var freezeCount = 0
    var startCount = 0
    init(state: ModelLoadingState, failureAfterPartial: Bool, emitPreviewBeforeFailure: Bool = true, startError: Error? = nil) {
        loadingState = Mutex(state)
        self.failureAfterPartial = failureAfterPartial
        self.emitPreviewBeforeFailure = emitPreviewBeforeFailure
        self.startError = startError
    }
    func setLoadingState(_ state: ModelLoadingState) { loadingState.withLock { $0 = state } }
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
        if let startError { throw startError }
        return FakeSpeechSession(failureAfterPartial: failureAfterPartial, emitPreviewBeforeFailure: emitPreviewBeforeFailure)
    }
    var modelLoadingState: ModelLoadingState { loadingState.withLock { $0 } }
    func modelLoadingStates() -> AsyncStream<ModelLoadingState> {
        let state = modelLoadingState
        return AsyncStream { $0.yield(state); $0.finish() }
    }
    func prepareQuickRecording() throws { prepareCount += 1 }
    func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        freezeCount += 1
        return .init(sessionID: UUID(), hasRecognizedSpeech: true)
    }
    func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws { quickReleaseCompletions += 1 }
}

private final class FakeSpeechSession: SpeechSession, @unchecked Sendable {
    let failureAfterPartial: Bool
    let emitPreviewBeforeFailure: Bool
    init(failureAfterPartial: Bool, emitPreviewBeforeFailure: Bool = true) {
        self.failureAfterPartial = failureAfterPartial
        self.emitPreviewBeforeFailure = emitPreviewBeforeFailure
    }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> {
        AsyncThrowingStream { continuation in
            if !failureAfterPartial || emitPreviewBeforeFailure {
                continuation.yield(.partial(.init(text: failureAfterPartial ? "live preview" : "apple preview", type: .partial)))
            }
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

struct TeardownBarrier: Sendable {
    private let signal = AsyncStream<Void>.makeStream()

    func enter() { signal.continuation.yield(()) }

    func wait() async {
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}

class LifecycleSpeechSource: SpeechSessionSource, ModelLoadingStateProviding, QuickRecordingReleaseControlling, @unchecked Sendable {
    private struct QuickState: Sendable {
        var prepareCount = 0
        var freezeCount = 0
        var completeCount = 0
        var completedEligibility: [Bool] = []
        var preparedID: UUID?
        var prepareError: Error?
        var completeError: Error?
        var freezeHasRecognizedSpeech = true
        var onPrepare: (@Sendable () -> Void)?
        var onFreeze: (@Sendable () -> Void)?
        var onComplete: (@Sendable () -> Void)?
    }

    let session: LifecycleSpeechSession
    private let counters = Mutex((starts: 0, cancellations: 0))
    private let quickState = Mutex(QuickState())
    var startCount: Int { counters.withLock { $0.starts } }
    var startCancellationCount: Int { counters.withLock { $0.cancellations } }
    var prepareCount: Int { quickState.withLock { $0.prepareCount } }
    var freezeCount: Int { quickState.withLock { $0.freezeCount } }
    var completeCount: Int { quickState.withLock { $0.completeCount } }
    var completedEligibility: [Bool] { quickState.withLock { $0.completedEligibility } }
    private let gate: Mutex<CheckedContinuation<any SpeechSession, Error>?>
    private let startSignal: AsyncStream<Void>.Continuation
    private let startStream: AsyncStream<Void>
    private let cancellationSignal: AsyncStream<Void>.Continuation
    private let cancellationStream: AsyncStream<Void>
    private let completeSignal: AsyncStream<Void>.Continuation
    private let completeStream: AsyncStream<Void>
    let blocksStart: Bool
    let ignoresCancellation: Bool
    var prepareError: Error? {
        get { quickState.withLock { $0.prepareError } }
        set { quickState.withLock { $0.prepareError = newValue } }
    }
    var completeError: Error? {
        get { quickState.withLock { $0.completeError } }
        set { quickState.withLock { $0.completeError = newValue } }
    }
    var freezeHasRecognizedSpeech: Bool {
        get { quickState.withLock { $0.freezeHasRecognizedSpeech } }
        set { quickState.withLock { $0.freezeHasRecognizedSpeech = newValue } }
    }
    var onPrepare: (@Sendable () -> Void)? {
        get { quickState.withLock { $0.onPrepare } }
        set { quickState.withLock { $0.onPrepare = newValue } }
    }
    var onFreeze: (@Sendable () -> Void)? {
        get { quickState.withLock { $0.onFreeze } }
        set { quickState.withLock { $0.onFreeze = newValue } }
    }
    var onComplete: (@Sendable () -> Void)? {
        get { quickState.withLock { $0.onComplete } }
        set { quickState.withLock { $0.onComplete = newValue } }
    }

    init(session: LifecycleSpeechSession, blocksStart: Bool = false, ignoresCancellation: Bool = false) {
        self.session = session
        self.blocksStart = blocksStart
        self.ignoresCancellation = ignoresCancellation
        gate = Mutex(nil)
        let pair = AsyncStream<Void>.makeStream()
        startSignal = pair.continuation
        startStream = pair.stream
        let cancellationPair = AsyncStream<Void>.makeStream()
        cancellationSignal = cancellationPair.continuation
        cancellationStream = cancellationPair.stream
        let completePair = AsyncStream<Void>.makeStream()
        completeSignal = completePair.continuation
        completeStream = completePair.stream
    }

    var providerKind: ASRProviderType { .custom }
    var supportedLanguages: [Locale] { [Locale(identifier: "en-US")] }
    var isActive: Bool { true }
    var hasMicrophonePermission: Bool { true }
    var hasSpeechPermission: Bool { true }
    func requestMicrophonePermission() async -> Bool { true }
    func requestSpeechPermission() async -> Bool { true }
    func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.finish() } }
    func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
    func startSession(language: Locale) async throws -> any SpeechSession {
        counters.withLock { $0.starts += 1 }
        if blocksStart {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let cancelled = gate.withLock { slot in
                        if Task.isCancelled && !ignoresCancellation { return true }
                        slot = continuation
                        return false
                    }
                    if cancelled { continuation.resume(throwing: CancellationError()) }
                    startSignal.yield(())
                }
            } onCancel: {
                counters.withLock { $0.cancellations += 1 }
                cancellationSignal.yield(())
                guard !ignoresCancellation else { return }
                let continuation = gate.withLock { value in
                    defer { value = nil }
                    return value
                }
                continuation?.resume(throwing: CancellationError())
            }
        }
        return session
    }
    func waitForStart() async {
        var iterator = startStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func waitForStartCancellation() async {
        var iterator = cancellationStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func releaseBlockedStart(throwing error: Error? = nil) {
        let continuation = gate.withLock { value in
            defer { value = nil }
            return value
        }
        if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume(returning: session) }
    }
    func waitForComplete() async {
        var iterator = completeStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func prepareQuickRecording() throws {
        let (hook, err) = quickState.withLock { ($0.onPrepare, $0.prepareError) }
        hook?()
        if let err { throw err }
        quickState.withLock { state in
            state.prepareCount += 1
            state.preparedID = UUID()
        }
    }
    func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        let hook = quickState.withLock { $0.onFreeze }
        hook?()
        return try quickState.withLock { state in
            guard let preparedID = state.preparedID else { throw QuickRecordingReleaseError.noPreparedSession }
            state.freezeCount += 1
            return .init(sessionID: preparedID, hasRecognizedSpeech: state.freezeHasRecognizedSpeech)
        }
    }
    func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        let hook = quickState.withLock { $0.onComplete }
        hook?()
        let errorToThrow = try quickState.withLock { state -> Error? in
            guard snapshot.sessionID == state.preparedID else { throw QuickRecordingReleaseError.noPreparedSession }
            state.preparedID = nil
            state.completeCount += 1
            state.completedEligibility.append(snapshot.hasRecognizedSpeech)
            return state.completeError
        }
        completeSignal.yield(())
        if let errorToThrow { throw errorToThrow }
    }
    var modelLoadingState: ModelLoadingState { .ready }
    func modelLoadingStates() -> AsyncStream<ModelLoadingState> { AsyncStream { $0.yield(.ready); $0.finish() } }
}

final class AppleLifecycleSpeechSource: LifecycleSpeechSource, AppleCallbackReleaseSource, @unchecked Sendable {}

final class CaptureSwitchingSpeechSource: SpeechSessionSource, ModelLoadingStateProviding, @unchecked Sendable {
    private let loadingState: Mutex<ModelLoadingState>
    private let session: any SpeechSession
    private let capture: AsyncStream<AudioCaptureState>.Continuation
    private let levels: AsyncStream<Float>.Continuation
    private let captureStream: AsyncStream<AudioCaptureState>
    private let levelsStream: AsyncStream<Float>
    private let subscriptionSignal: AsyncStream<Void>.Continuation
    private let subscriptionStream: AsyncStream<Void>

    init(state: ModelLoadingState, session: any SpeechSession) {
        loadingState = Mutex(state)
        self.session = session
        let capturePair = AsyncStream<AudioCaptureState>.makeStream()
        capture = capturePair.continuation
        captureStream = capturePair.stream
        let levelsPair = AsyncStream<Float>.makeStream()
        levels = levelsPair.continuation
        levelsStream = levelsPair.stream
        let subscription = AsyncStream<Void>.makeStream()
        subscriptionSignal = subscription.continuation
        subscriptionStream = subscription.stream
    }

    var providerKind: ASRProviderType { .custom }
    var supportedLanguages: [Locale] { [Locale(identifier: "en-US")] }
    var isActive: Bool { true }
    var hasMicrophonePermission: Bool { true }
    var hasSpeechPermission: Bool { true }
    func requestMicrophonePermission() async -> Bool { true }
    func requestSpeechPermission() async -> Bool { true }
    func captureStates() -> AsyncStream<AudioCaptureState> { captureStream }
    func audioLevels() -> AsyncStream<Float> { levelsStream }
    func waitForSubscriptions(_ count: Int) async {
        var iterator = subscriptionStream.makeAsyncIterator()
        for _ in 0..<count { _ = await iterator.next() }
    }

    func finishStreams() {
        capture.finish()
        levels.finish()
        subscriptionSignal.finish()
    }
    func startSession(language: Locale) async throws -> any SpeechSession { session }
    var modelLoadingState: ModelLoadingState { loadingState.withLock { $0 } }
    func modelLoadingStates() -> AsyncStream<ModelLoadingState> {
        let state = modelLoadingState
        return AsyncStream { $0.yield(state); $0.finish() }
    }
    func emit(_ state: AudioCaptureState) { capture.yield(state) }
    func emit(level: Float) { levels.yield(level) }
}

final class TransitioningModelLoadingState: ModelLoadingStateProviding, @unchecked Sendable {
    private let states: Mutex<[ModelLoadingState]>

    init(_ states: [ModelLoadingState]) { self.states = Mutex(states) }

    var modelLoadingState: ModelLoadingState {
        states.withLock { values in
            if values.count > 1 { return values.removeFirst() }
            return values.first ?? .idle
        }
    }

    func modelLoadingStates() -> AsyncStream<ModelLoadingState> {
        let state = modelLoadingState
        return AsyncStream { $0.yield(state); $0.finish() }
    }
}

final class LifecycleSpeechSession: SpeechSession, @unchecked Sendable {
    private struct State {
        var continuation: AsyncThrowingStream<TranscriptionEvent, Error>.Continuation?
        var stopped = false
        var cancelled = false
        var stopCount = 0
        var cancelCount = 0
        var finalOnStop = false
        var streaming = false
        var onStop: (@Sendable () -> Void)?
    }
    private let state: Mutex<State>
    private let eventsSignal: AsyncStream<Void>.Continuation
    private let eventsStream: AsyncStream<Void>
    private let cancellationSignal: AsyncStream<Void>.Continuation
    private let cancellationStream: AsyncStream<Void>

    init(finalOnStop: Bool = false) {
        state = Mutex(State(finalOnStop: finalOnStop))
        let pair = AsyncStream<Void>.makeStream()
        eventsSignal = pair.continuation
        eventsStream = pair.stream
        let cancellation = AsyncStream<Void>.makeStream()
        cancellationSignal = cancellation.continuation
        cancellationStream = cancellation.stream
    }

    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> {
        let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
        let finish = state.withLock { state in
            state.continuation = pair.continuation
            state.streaming = true
            return state.stopped || state.cancelled
        }
        if finish { pair.continuation.finish() }
        eventsSignal.yield(())
        return pair.stream
    }

    func waitForEvents() async {
        var iterator = eventsStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func send(_ event: TranscriptionEvent) {
        _ = state.withLock { $0.continuation?.yield(event) }
    }

    func fail() {
        state.withLock { $0.continuation?.finish(throwing: TestFailure()) }
    }

    func pause() async {}
    func resume() async {}
    func setOnStop(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onStop = handler }
    }

    func stop() async {
        let result = state.withLock { state in
            state.stopped = true
            state.stopCount += 1
            return (state.continuation, state.finalOnStop, state.onStop)
        }
        result.2?()
        if result.1 {
            result.0?.yield(.final(.init(text: "stop final", type: .final)))
        }
        result.0?.finish()
    }
    func cancel() async {
        let continuation = state.withLock { state in
            state.cancelled = true
            state.cancelCount += 1
            return state.continuation
        }
        continuation?.finish()
        cancellationSignal.yield(())
    }

    func waitForCancellation() async {
        var iterator = cancellationStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    var stopCount: Int { state.withLock { $0.stopCount } }
    var cancelCount: Int { state.withLock { $0.cancelCount } }
    var isStreaming: Bool { state.withLock { $0.streaming } }
}
