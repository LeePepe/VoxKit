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
    private let beforeRecoveryStart: (@Sendable () async -> Void)?
    private let beforeRecoveryInstall: (@Sendable () async -> Void)?
    private let rail = RailState()

    public convenience init(local: any SpeechSessionSource, apple: any SpeechSessionSource,
                             localLoading: (any ModelLoadingStateProviding)? = nil) {
        self.init(local: local, apple: apple, localLoading: localLoading,
                  beforeRecoveryInstall: nil)
    }

    package init(local: any SpeechSessionSource, apple: any SpeechSessionSource,
                 localLoading: (any ModelLoadingStateProviding)? = nil,
                 beforeRecoveryStart: (@Sendable () async -> Void)? = nil,
                 beforeRecoveryInstall: (@Sendable () async -> Void)? = nil) {
        self.local = local
        self.apple = apple
        self.localLoading = localLoading ?? (local as? any ModelLoadingStateProviding) ?? IdleModelLoadingState()
        self.beforeRecoveryStart = beforeRecoveryStart
        self.beforeRecoveryInstall = beforeRecoveryInstall
    }

    private var preferredRail: Rail {
        localLoading.modelLoadingState == .ready ? .local : .apple
    }

    private var activeSource: any SpeechSessionSource {
        switch rail.activeRail(preferred: preferredRail) {
        case .local: return local
        case .apple: return apple
        }
    }

    private func localSourceFailed(_ error: Error, selected: Rail) -> Bool {
        selected == .local && !(error is CancellationError)
    }

    public var providerKind: ASRProviderType { activeSource.providerKind }
    public var supportedLanguages: [Locale] { activeSource.supportedLanguages }
    public var isActive: Bool { activeSource.isActive }
    public var hasMicrophonePermission: Bool { activeSource.hasMicrophonePermission }
    public var hasSpeechPermission: Bool { activeSource.hasSpeechPermission }
    public func requestMicrophonePermission() async -> Bool { await activeSource.requestMicrophonePermission() }
    public func requestSpeechPermission() async -> Bool { await activeSource.requestSpeechPermission() }
    public func captureStates() -> AsyncStream<AudioCaptureState> {
        forwardingStream(local: { self.local.captureStates() }, apple: { self.apple.captureStates() })
    }

    public func audioLevels() -> AsyncStream<Float> {
        forwardingStream(local: { self.local.audioLevels() }, apple: { self.apple.audioLevels() })
    }

    private func forwardingStream<Element: Sendable>(
        local: @escaping @Sendable () -> AsyncStream<Element>,
        apple: @escaping @Sendable () -> AsyncStream<Element>
    ) -> AsyncStream<Element> {
        let pair = AsyncStream<Element>.makeStream()
        let rail = self.rail
        let forwardingOwner = rail.beginForwarding()
        let localLoading = self.localLoading
        let preferred: @Sendable () -> Rail = {
            localLoading.modelLoadingState == .ready ? .local : .apple
        }
        let continuation = pair.continuation
        let localStream = local()
        let appleStream = apple()
        let taskBox = ForwardingTaskBox()
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await value in localStream {
                        guard !Task.isCancelled else { return }
                        if rail.activeRail(preferred: preferred()) == .local { continuation.yield(value) }
                    }
                }
                group.addTask {
                    for await value in appleStream {
                        guard !Task.isCancelled else { return }
                        if rail.activeRail(preferred: preferred()) == .apple { continuation.yield(value) }
                    }
                }
                await group.waitForAll()
            }
            rail.clearForwardingIfCurrent(forwardingOwner)
            continuation.finish()
        }
        taskBox.store(task)
        pair.continuation.onTermination = { _ in taskBox.cancel() }
        return pair.stream
    }

    public func startSession(language: Locale) async throws -> any SpeechSession {
        let token = rail.sessionToken(preferred: preferredRail)
        let selected = token.rail
        let owner = token.owner
        let generation = token.generation
        let source: any SpeechSessionSource = selected == .local ? local : apple
        rail.activate(selected, owner: owner)
        do {
            let session = try await source.startSession(language: language)
            return FallbackSpeechSession(primary: session, primaryRail: selected, language: language, apple: apple,
                                          rail: rail, owner: owner, generation: generation, beforeRecoveryStart: beforeRecoveryStart,
                                          beforeRecoveryInstall: beforeRecoveryInstall)
        } catch {
            guard localSourceFailed(error, selected: selected) else {
                rail.clearCurrent(owner: owner)
                rail.clearPrepared(owner: owner, generation: generation)
                throw error
            }
            guard rail.canMutate(owner: owner, generation: generation) else { throw error }
            rail.transfer(from: .local, to: .apple)
            rail.activate(.apple, owner: owner)
            do {
                let session = try await apple.startSession(language: language)
                return FallbackSpeechSession(primary: session, primaryRail: .apple, language: language, apple: apple,
                                              rail: rail, owner: owner, generation: generation, beforeRecoveryStart: beforeRecoveryStart,
                                              beforeRecoveryInstall: beforeRecoveryInstall)
            } catch {
                rail.clearCurrent()
                rail.clearPrepared()
                throw error
            }
        }
    }

    public func prepareQuickRecording() throws {
        let owner = UUID()
        let selected = preferredRail
        let source: (any QuickRecordingReleaseControlling)? = selected == .local
            ? (local as? any QuickRecordingReleaseControlling)
            : (apple as? any QuickRecordingReleaseControlling)
        do {
            try source?.prepareQuickRecording()
        } catch {
            rail.clearCurrent()
            rail.clearPrepared()
            throw error
        }
        _ = rail.prepare(selected, owner: owner)
    }

    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        try rail.freeze(
            preferred: preferredRail,
            local: local as? any QuickRecordingReleaseControlling,
            apple: apple as? any QuickRecordingReleaseControlling
        )
    }

    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        let recorded = rail.recorded(snapshot.sessionID)
        let selected = recorded?.rail ?? rail.activeRail(preferred: preferredRail)
        let source: (any QuickRecordingReleaseControlling)? = selected == .local
            ? (local as? any QuickRecordingReleaseControlling)
            : (apple as? any QuickRecordingReleaseControlling)
        guard let source else { throw QuickRecordingReleaseError.unsupported }
        defer {
            rail.remove(snapshot.sessionID)
            if let recorded,
               rail.matchesRelease(owner: recorded.owner, generation: recorded.generation) {
                rail.clearCurrent(owner: recorded.owner)
                rail.clearPrepared(owner: recorded.owner)
            }
        }
        try await source.completeQuickRecordingRelease(snapshot)
    }

    public var modelLoadingState: ModelLoadingState { localLoading.modelLoadingState }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> { localLoading.modelLoadingStates() }
}

private final class RailState: Sendable {
    private struct State: Sendable {
        var current: SenseVoiceAppleFallbackSource.Rail?
        var currentOwner: UUID?
        var prepared: SenseVoiceAppleFallbackSource.Rail?
        var recovering: SenseVoiceAppleFallbackSource.Rail?
        var forwardingOwner: UUID?
        var preparedOwner: UUID?
        var generation: UInt64 = 0
        var releases: [UUID: (rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID?, generation: UInt64)] = [:]
    }
    private let state = Mutex(State(current: nil, prepared: nil))

    func activeRail(preferred: SenseVoiceAppleFallbackSource.Rail) -> SenseVoiceAppleFallbackSource.Rail {
        state.withLock { state in state.current ?? state.prepared ?? preferred }
    }

    func sessionToken(preferred: SenseVoiceAppleFallbackSource.Rail) -> (rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID, generation: UInt64) {
        state.withLock { state in
            let selected = state.current ?? state.prepared ?? state.recovering ?? preferred
            let owner = state.preparedOwner ?? state.currentOwner ?? UUID()
            if state.prepared == selected { state.preparedOwner = owner }
            return (selected, owner, state.generation)
        }
    }

    func canMutate(owner: UUID, generation: UInt64) -> Bool {
        state.withLock { state in
            state.generation == generation && (state.currentOwner == owner || state.preparedOwner == owner)
        }
    }

    func activate(_ rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID? = nil) {
        state.withLock { state in
            state.current = rail
            state.currentOwner = owner
        }
    }

    func prepare(_ rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID? = nil) -> UInt64 {
        state.withLock { state in
            state.generation &+= 1
            state.prepared = rail
            state.preparedOwner = owner
            state.current = rail
            state.currentOwner = owner
            return state.generation
        }
    }

    func clearPrepared(owner: UUID? = nil, generation: UInt64? = nil) {
        state.withLock { state in
            if let owner { guard state.preparedOwner == owner else { return } }
            if let generation { guard state.generation == generation else { return } }
            state.prepared = nil
            state.preparedOwner = nil
            if state.recovering != nil, state.currentOwner == owner { state.recovering = nil }
        }
    }

    func beginRecovery(from source: SenseVoiceAppleFallbackSource.Rail, to target: SenseVoiceAppleFallbackSource.Rail, owner: UUID, generation: UInt64) -> Bool {
        state.withLock { state in
            guard state.generation == generation,
                  state.currentOwner == owner || state.preparedOwner == owner else { return false }
            state.recovering = target
            if state.current == source { state.current = target }
            if state.prepared == source { state.prepared = target }
            return true
        }
    }

    func finishRecovery(_ rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID, generation: UInt64) -> Bool {
        state.withLock { state in
            guard state.generation == generation,
                  state.currentOwner == owner || state.preparedOwner == owner else { return false }
            if state.recovering == rail { state.recovering = nil }
            state.current = rail
            state.currentOwner = owner
            return true
        }
    }

    func transfer(from source: SenseVoiceAppleFallbackSource.Rail, to target: SenseVoiceAppleFallbackSource.Rail) {
        state.withLock { state in
            if state.prepared == source { state.prepared = target }
            if state.current == source { state.current = target }
        }
    }

    func freeze(
        preferred: SenseVoiceAppleFallbackSource.Rail,
        local: (any QuickRecordingReleaseControlling)?,
        apple: (any QuickRecordingReleaseControlling)?
    ) throws -> QuickRecordingReleaseSnapshot {
        try state.withLock { state in
            let selected = state.current ?? state.prepared ?? state.recovering ?? preferred
            let source = selected == .local ? local : apple
            guard let source else { throw QuickRecordingReleaseError.unsupported }
            let snapshot = try source.freezeQuickRecordingRelease()
            state.releases[snapshot.sessionID] = (selected, state.currentOwner ?? state.preparedOwner, state.generation)
            return snapshot
        }
    }

    func record(_ id: UUID, rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID? = nil) {
        state.withLock { $0.releases[id] = (rail, owner, $0.generation) }
    }
    func recorded(_ id: UUID) -> (rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID?, generation: UInt64)? {
        state.withLock { $0.releases[id] }
    }
    func remove(_ id: UUID) { _ = state.withLock { $0.releases.removeValue(forKey: id) } }
    func beginForwarding() -> UUID {
        state.withLock { state in
            let owner = UUID()
            state.forwardingOwner = owner
            return owner
        }
    }

    func matchesRelease(owner: UUID?, generation: UInt64) -> Bool {
        state.withLock { state in
            state.generation == generation && (state.preparedOwner == owner || state.currentOwner == owner)
        }
    }

    func clearForwardingIfCurrent(_ owner: UUID? = nil) {
        state.withLock { state in
            if let owner {
                guard state.forwardingOwner == owner else { return }
            }
            state.forwardingOwner = nil
        }
    }

    func clearCurrent(owner: UUID? = nil) {
        state.withLock { state in
            if let owner {
                guard state.currentOwner == owner else { return }
            }
            state.current = nil
            state.currentOwner = nil
        }
    }

    func clearRecovery(_ rail: SenseVoiceAppleFallbackSource.Rail, owner: UUID, generation: UInt64) {
        state.withLock { state in
            if state.recovering == rail,
               state.generation == generation,
               state.currentOwner == owner || state.preparedOwner == owner {
                state.recovering = nil
            }
        }
    }
}

private func finishForwardingIfNeeded<Element>(_ remaining: borrowing Mutex<Int>, rail: RailState, owner: UUID, continuation: AsyncStream<Element>.Continuation) {
    let last = remaining.withLock { count in
        count -= 1
        return count == 0
    }
    if last {
        rail.clearForwardingIfCurrent(owner)
        continuation.finish()
    }
}

private final class ForwardingTaskBox: Sendable {
    private let task = Mutex<[Task<Void, Never>]>([])

    func store(_ value: Task<Void, Never>) { task.withLock { $0.append(value) } }
    func cancel() { task.withLock { values in values.forEach { $0.cancel() } } }
}

private final class IdleModelLoadingState: ModelLoadingStateProviding, Sendable {
    var modelLoadingState: ModelLoadingState { .idle }
    func modelLoadingStates() -> AsyncStream<ModelLoadingState> { AsyncStream { $0.yield(.idle); $0.finish() } }
}

private final class ActiveSpeechSession: Sendable {
    private struct State: Sendable {
        var session: (any SpeechSession)?
        var tearingDown = false
    }
    private let state: Mutex<State>

    init(_ session: any SpeechSession) { state = Mutex(State(session: session)) }

    func current() -> (any SpeechSession)? { state.withLock { $0.session } }
    func isTearingDown() -> Bool { state.withLock { $0.tearingDown } }

    func install(_ session: any SpeechSession) async -> Bool {
        let accepted = state.withLock { state in
            guard !state.tearingDown else { return false }
            state.session = session
            return true
        }
        if !accepted { await session.cancel() }
        return accepted
    }

    func beginTeardown() -> (any SpeechSession)? {
        state.withLock { state in
            state.tearingDown = true
            return state.session
        }
    }

    func clear() { state.withLock { $0.session = nil } }
}

private final class RecoveryTaskState: Sendable {
    private struct State: Sendable {
        var task: Task<any SpeechSession, Error>?
        var generation: UInt64 = 0
        var cancellationRequested = false
    }
    private let state = Mutex(State(task: nil))

    @discardableResult
    func install(_ task: Task<any SpeechSession, Error>) -> UInt64 {
        let result = state.withLock { state in
            state.generation &+= 1
            state.task = task
            return (state.generation, state.cancellationRequested)
        }
        if result.1 { task.cancel() }
        return result.0
    }

    func clear(ifGeneration generation: UInt64) {
        state.withLock { state in
            if state.generation == generation { state.task = nil }
        }
    }

    deinit { cancel() }

    @discardableResult
    func cancel() -> Bool {
        let task = state.withLock { state in
            state.cancellationRequested = true
            return state.task
        }
        task?.cancel()
        return task != nil
    }
}

private final class FallbackSpeechSession: SpeechSession, Sendable {
    private let stream: AsyncThrowingStream<TranscriptionEvent, Error>
    private let active: ActiveSpeechSession
    private let task: Task<Void, Never>
    private let recoveryTask: RecoveryTaskState
    private let rail: RailState
    private let owner: UUID
    private let generation: UInt64
    private let beforeRecoveryStart: (@Sendable () async -> Void)?
    private let beforeRecoveryInstall: (@Sendable () async -> Void)?

    init(primary: any SpeechSession, primaryRail: SenseVoiceAppleFallbackSource.Rail, language: Locale,
         apple: any SpeechSessionSource, rail: RailState, owner: UUID, generation: UInt64,
         beforeRecoveryStart: (@Sendable () async -> Void)? = nil,
         beforeRecoveryInstall: (@Sendable () async -> Void)? = nil) {
        let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
        let active = ActiveSpeechSession(primary)
        self.stream = pair.stream
        self.active = active
        self.recoveryTask = RecoveryTaskState()
        self.rail = rail
        self.owner = owner
        self.generation = generation
        self.beforeRecoveryStart = beforeRecoveryStart
        self.beforeRecoveryInstall = beforeRecoveryInstall
        let recoveryTask = self.recoveryTask
        self.task = Task {
            defer {
                rail.clearRecovery(.apple, owner: owner, generation: generation)
                rail.clearCurrent(owner: owner)
            }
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
                guard primaryRail == .local else {
                    pair.continuation.finish(throwing: error)
                    return
                }
                await primary.stop()
                if Task.isCancelled { pair.continuation.finish(throwing: CancellationError()); return }
                if let latestPreview, !latestPreview.text.isEmpty {
                    pair.continuation.yield(.final(TranscriptionResult(
                        text: latestPreview.text, type: .final, confidence: latestPreview.confidence,
                        timestamp: Date(), locale: latestPreview.locale)))
                    pair.continuation.finish()
                    return
                }
                guard rail.beginRecovery(from: .local, to: .apple, owner: owner, generation: generation) else {
                    pair.continuation.finish(throwing: CancellationError())
                    return
                }
                do {
                    if let beforeRecoveryStart { await beforeRecoveryStart() }
                    if Task.isCancelled || active.isTearingDown() {
                        pair.continuation.finish(throwing: CancellationError())
                        return
                    }
                    var recoverySucceeded = false
                    defer {
                        if !recoverySucceeded { rail.clearPrepared(owner: owner, generation: generation) }
                    }
                    let recovery = Task { () throws -> any SpeechSession in
                        let session = try await apple.startSession(language: language)
                        if Task.isCancelled {
                            await session.cancel()
                            throw CancellationError()
                        }
                        return session
                    }
                    let recoveryGeneration = recoveryTask.install(recovery)
                    let fallback: any SpeechSession
                    do {
                        fallback = try await recovery.value
                    } catch {
                        recoveryTask.clear(ifGeneration: recoveryGeneration)
                        throw error
                    }
                    recoveryTask.clear(ifGeneration: recoveryGeneration)
                    if Task.isCancelled { await fallback.cancel(); throw CancellationError() }
                    if let beforeRecoveryInstall { await beforeRecoveryInstall() }
                    guard await active.install(fallback) else {
                        pair.continuation.finish()
                        return
                    }
                    guard rail.finishRecovery(.apple, owner: owner, generation: generation) else {
                        await fallback.cancel()
                        pair.continuation.finish(throwing: CancellationError())
                        return
                    }
                    recoverySucceeded = true
                    if let latestPreview, !latestPreview.text.isEmpty {
                        pair.continuation.yield(.partial(latestPreview))
                    }
                    for try await event in fallback.events() { pair.continuation.yield(event) }
                    pair.continuation.finish()
                } catch is CancellationError {
                    pair.continuation.finish(throwing: CancellationError())
                } catch { pair.continuation.finish(throwing: error) }
            }
        }
    }

    deinit {
        recoveryTask.cancel()
        task.cancel()
    }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { stream }
    func pause() async { await active.current()?.pause() }
    func resume() async { await active.current()?.resume() }
    func stop() async {
        let session = active.beginTeardown()
        await session?.stop()
        let recoveryInFlight = recoveryTask.cancel()
        if recoveryInFlight { task.cancel() }
        await task.value
        rail.clearPrepared(owner: owner, generation: generation)
        active.clear()
    }
    func cancel() async {
        let session = active.beginTeardown()
        await session?.cancel()
        recoveryTask.cancel()
        task.cancel()
        await task.value
        rail.clearPrepared(owner: owner, generation: generation)
        active.clear()
    }
}
