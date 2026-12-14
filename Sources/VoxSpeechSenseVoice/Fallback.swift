import Foundation
import Synchronization
import VoxCore
import VoxSpeech

internal func sanitizedSenseVoiceError(_ error: Error) -> Error {
    switch error {
    case is CancellationError, is SenseVoiceModelStoreError, is SenseVoiceEngineError, is VoxKitError:
        return error
    default:
        return SenseVoiceEngineError.unavailable
    }
}

// Only these adapters derive eligibility from HybridRecordingLifecycle.receiveApple.
// Neither a transcription event nor an arbitrary injected provider is Apple evidence.
protocol AppleCallbackReleaseSource: QuickRecordingReleaseControlling {}
extension HybridWhisperTranscriber: AppleCallbackReleaseSource {}
extension AppleSpeechTranscriber: AppleCallbackReleaseSource {}

public final class SenseVoiceAppleFallbackSource: SpeechSessionSource, ModelLoadingStateProviding,
    QuickRecordingReleaseControlling, Sendable {
    private enum Rail { case local, apple }
    private enum Phase { case initialPreparing, prepared, starting, running, switchingToApple, recovering, ended }
    private struct PendingSwitchRelease: Sendable {
        let rail: Rail
        let source: any QuickRecordingReleaseControlling
        let snapshot: QuickRecordingReleaseSnapshot
    }
    private struct Recording: Sendable {
        let token = UUID()
        var rail: Rail
        var phase: Phase
        var quick: (any QuickRecordingReleaseControlling)?
        var appleEvidence = false
        var freezing = false
        var frozen: QuickRecordingReleaseSnapshot?
        var pendingSwitchRelease: PendingSwitchRelease?
        var preservedEligiblePrior: PendingSwitchRelease?
        var session: (any SpeechSession)?
        // The stream pump itself performs recovery, including the suspended Apple start.
        var pump: Task<Void, Never>?
        var output: AsyncThrowingStream<TranscriptionEvent, Error>.Continuation?
        var receivedFinal = false
        var startupTask: Task<any SpeechSession, Error>?
    }
    private struct Release: Sendable {
        let rail: Rail
        let snapshot: QuickRecordingReleaseSnapshot
        let source: any QuickRecordingReleaseControlling
        let providerSnapshot: QuickRecordingReleaseSnapshot?
        var preservedEligiblePrior: PendingSwitchRelease? = nil
        var completing = false
    }
    private struct State: Sendable {
        var current: Recording?
        var releases: [UUID: Release] = [:]
        var activeFreezeReservations: [UUID: Rail] = [:]
        var activeTeardownReservations: [UUID: Rail] = [:]
        var applePreparationOwner: UUID?
        var lastRail: Rail?

        func isRailReserved(_ rail: Rail) -> Bool {
            if current?.pendingSwitchRelease?.rail == rail { return true }
            if current?.preservedEligiblePrior?.rail == rail { return true }
            if activeFreezeReservations.values.contains(rail) { return true }
            if activeTeardownReservations.values.contains(rail) { return true }
            return releases.values.contains {
                ($0.rail == rail && $0.providerSnapshot != nil) || $0.preservedEligiblePrior?.rail == rail
            }
        }

        mutating func retire(_ token: UUID) -> Recording? {
            guard current?.token == token else { return nil }
            defer { current = nil }
            return current
        }

        mutating func retireAndReserveCleanups(_ token: UUID) -> (Recording, [(UUID, PendingSwitchRelease)], (UUID, any QuickRecordingReleaseControlling)?, UUID?)? {
            guard let retired = retire(token) else { return nil }
            var cleanups: [(UUID, PendingSwitchRelease)] = []
            for pending in [retired.pendingSwitchRelease, retired.preservedEligiblePrior].compactMap({ $0 }) {
                let id = UUID()
                releases[id] = Release(rail: pending.rail, snapshot: pending.snapshot,
                                       source: pending.source, providerSnapshot: pending.snapshot,
                                       completing: true)
                cleanups.append((id, pending))
            }
            let preparedCleanup: (UUID, any QuickRecordingReleaseControlling)?
            if let quick = retired.quick,
               !retired.freezing,
               retired.frozen == nil,
               retired.session == nil,
               retired.phase != .initialPreparing,
               retired.phase != .switchingToApple {
                let id = UUID()
                let placeholder = QuickRecordingReleaseSnapshot(sessionID: retired.token, hasRecognizedSpeech: false)
                releases[id] = Release(rail: retired.rail, snapshot: placeholder,
                                       source: quick, providerSnapshot: placeholder,
                                       completing: true)
                preparedCleanup = (id, quick)
            } else {
                preparedCleanup = nil
            }
            let sessionTeardownID: UUID?
            if retired.session != nil {
                let id = UUID()
                activeTeardownReservations[id] = retired.rail
                sessionTeardownID = id
            } else {
                sessionTeardownID = nil
            }
            return (retired, cleanups, preparedCleanup, sessionTeardownID)
        }
    }
    private let state = Mutex(State())
    private let local: any SpeechSessionSource
    private let apple: any SpeechSessionSource
    private let localLoading: any ModelLoadingStateProviding
    private let beforeRecoveryStart: (@Sendable () async -> Void)?
    private let beforeRecoveryInstall: (@Sendable () async -> Void)?
    private let didBeginTeardown: (@Sendable () -> Void)?
    fileprivate let didJoinInFlightStop: (@Sendable () -> Void)?

    public convenience init(local: any SpeechSessionSource, apple: any SpeechSessionSource,
                            localLoading: (any ModelLoadingStateProviding)? = nil) {
        self.init(local: local, apple: apple, localLoading: localLoading, beforeRecoveryInstall: nil)
    }

    package init(local: any SpeechSessionSource, apple: any SpeechSessionSource,
                 localLoading: (any ModelLoadingStateProviding)? = nil,
                 beforeRecoveryStart: (@Sendable () async -> Void)? = nil,
                 beforeRecoveryInstall: (@Sendable () async -> Void)? = nil,
                 didBeginTeardown: (@Sendable () -> Void)? = nil,
                 didJoinInFlightStop: (@Sendable () -> Void)? = nil) {
        self.local = local
        self.apple = apple
        self.localLoading = localLoading ?? (local as? any ModelLoadingStateProviding) ?? IdleModelLoadingState()
        self.beforeRecoveryStart = beforeRecoveryStart
        self.beforeRecoveryInstall = beforeRecoveryInstall
        self.didBeginTeardown = didBeginTeardown
        self.didJoinInFlightStop = didJoinInFlightStop
    }

    private var preferredRail: Rail { localLoading.modelLoadingState == .ready ? .local : .apple }
    private var activeRail: Rail { state.withLock { $0.current?.rail } ?? preferredRail }
    private var streamRail: Rail { state.withLock { $0.current?.rail ?? $0.lastRail } ?? preferredRail }
    private func provider(_ rail: Rail) -> any SpeechSessionSource { rail == .local ? local : apple }
    private var activeSource: any SpeechSessionSource { provider(activeRail) }
    public var providerKind: ASRProviderType { activeSource.providerKind }
    public var supportedLanguages: [Locale] { activeSource.supportedLanguages }
    public var isActive: Bool { activeSource.isActive }
    public var hasMicrophonePermission: Bool { activeSource.hasMicrophonePermission }
    public var hasSpeechPermission: Bool { activeSource.hasSpeechPermission }
    public func requestMicrophonePermission() async -> Bool { await activeSource.requestMicrophonePermission() }
    public func requestSpeechPermission() async -> Bool { await activeSource.requestSpeechPermission() }
    public var modelLoadingState: ModelLoadingState { localLoading.modelLoadingState }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> { localLoading.modelLoadingStates() }
    public func captureStates() -> AsyncStream<AudioCaptureState> {
        forwardingStream(local.captureStates(), apple.captureStates())
    }
    public func audioLevels() -> AsyncStream<Float> {
        forwardingStream(local.audioLevels(), apple.audioLevels())
    }

    private func forwardingStream<Element: Sendable>(_ local: AsyncStream<Element>,
                                                     _ apple: AsyncStream<Element>) -> AsyncStream<Element> {
        let pair = AsyncStream<Element>.makeStream()
        let task = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for (rail, stream) in [(Rail.local, local), (.apple, apple)] {
                    group.addTask { [weak self] in
                        for await value in stream {
                            guard !Task.isCancelled, let self else { return }
                            if self.streamRail == rail { pair.continuation.yield(value) }
                        }
                    }
                }
            }
            pair.continuation.finish()
        }
        pair.continuation.onTermination = { _ in task.cancel() }
        return pair.stream
    }

    private typealias RetiredCleanup = (Recording, [(UUID, PendingSwitchRelease)], (UUID, any QuickRecordingReleaseControlling)?, UUID?)

    // Never call a provider, resume a waiter, or cancel a task while holding the lifecycle lock.
    private func replace(with next: Recording) throws {
        let previous = try state.withLock { state -> RetiredCleanup? in
            let sameRailBusy = state.current.map { current in
                guard current.rail == next.rail else { return false }
                let activeLifecycle = current.phase == .starting || current.phase == .running || current.phase == .recovering
                let needsPreparedCleanup = current.quick != nil && current.frozen == nil && current.session == nil
                return activeLifecycle || needsPreparedCleanup
            } ?? false
            guard state.current?.freezing != true,
                  state.current?.phase != .initialPreparing,
                  state.current?.phase != .switchingToApple,
                  state.applePreparationOwner == nil,
                  !sameRailBusy,
                  !state.isRailReserved(next.rail) else {
                throw QuickRecordingReleaseError.noPreparedSession
            }
            let previous = state.current.flatMap { state.retireAndReserveCleanups($0.token) }
            state.current = next
            state.lastRail = next.rail
            return previous
        }
        dispose(previous)
    }

    private func dispose(_ retired: RetiredCleanup?) {
        guard let (recording, cleanups, preparedCleanup, sessionTeardownID) = retired else { return }
        recording.startupTask?.cancel()
        recording.pump?.cancel()
        if let session = recording.session {
            Task {
                defer {
                    if let sessionTeardownID {
                        state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: sessionTeardownID) }
                    }
                }
                await session.cancel()
            }
        } else if let sessionTeardownID {
            state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: sessionTeardownID) }
        }
        for (cleanupID, pending) in cleanups {
            Task {
                defer { state.withLock { _ = $0.releases.removeValue(forKey: cleanupID) } }
                try? await pending.source.completeQuickRecordingRelease(.init(sessionID: pending.snapshot.sessionID, hasRecognizedSpeech: false))
            }
        }
        if let (cleanupID, quick) = preparedCleanup {
            Task {
                defer { state.withLock { _ = $0.releases.removeValue(forKey: cleanupID) } }
                if let frozen = try? quick.freezeQuickRecordingRelease() {
                    try? await quick.completeQuickRecordingRelease(.init(sessionID: frozen.sessionID, hasRecognizedSpeech: false))
                }
            }
        }
    }

    public func prepareQuickRecording() throws {
        let selected = preferredRail
        guard let source = provider(selected) as? any QuickRecordingReleaseControlling else {
            throw QuickRecordingReleaseError.unsupported
        }
        let recording = Recording(rail: selected, phase: .initialPreparing, quick: source)
        try replace(with: recording)
        do {
            try source.prepareQuickRecording()
            let committed = state.withLock { state -> Bool in
                guard state.current?.token == recording.token, state.current?.phase == .initialPreparing else { return false }
                state.current?.phase = .prepared
                return true
            }
            if !committed {
                if let frozen = try? source.freezeQuickRecordingRelease() {
                    Task { try? await source.completeQuickRecordingRelease(.init(sessionID: frozen.sessionID, hasRecognizedSpeech: false)) }
                }
                throw QuickRecordingReleaseError.noPreparedSession
            }
        } catch {
            dispose(state.withLock { $0.retireAndReserveCleanups(recording.token) })
            throw sanitizedSenseVoiceError(error)
        }
    }

    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        let (current, claimedSwitch, freezeReservationID) = try state.withLock { state -> (Recording, PendingSwitchRelease?, UUID?) in
            guard let current = state.current, current.quick != nil, !current.freezing,
                  current.phase != .initialPreparing else {
                throw QuickRecordingReleaseError.noPreparedSession
            }
            if current.frozen == nil { state.current?.freezing = true }
            let claimed: PendingSwitchRelease?
            let reservationID: UUID?
            let canClaimSwitch = current.phase == .switchingToApple
                || (current.phase == .ended && state.current?.pendingSwitchRelease != nil)
            if current.frozen == nil, canClaimSwitch {
                claimed = state.current?.pendingSwitchRelease
                state.current?.pendingSwitchRelease = nil
                if let claimed {
                    let id = UUID()
                    state.activeFreezeReservations[id] = claimed.rail
                    reservationID = id
                } else {
                    reservationID = nil
                }
            } else if current.frozen == nil {
                claimed = nil
                let id = UUID()
                state.activeFreezeReservations[id] = current.rail
                reservationID = id
            } else {
                claimed = nil
                reservationID = nil
            }
            return (current, claimed, reservationID)
        }
        if let frozen = current.frozen { return frozen }
        guard let currentQuick = current.quick else {
            if let freezeReservationID { state.withLock { _ = $0.activeFreezeReservations.removeValue(forKey: freezeReservationID) } }
            throw QuickRecordingReleaseError.noPreparedSession
        }
        // A release racing the handoff cannot wait for Apple startup or infer speech
        // from local text. Only evidence already captured for this token survives,
        // and claiming pendingSwitchRelease preserves the owning provider snapshot.
        let releaseSource: any QuickRecordingReleaseControlling
        let releaseRail: Rail
        let underlying: QuickRecordingReleaseSnapshot?
        var claimedPreservedFallback = false
        if current.phase == .switchingToApple || claimedSwitch != nil {
            if let claimedSwitch {
                releaseSource = claimedSwitch.source
                releaseRail = claimedSwitch.rail
                underlying = claimedSwitch.snapshot
            } else {
                releaseSource = currentQuick
                releaseRail = current.rail
                underlying = nil
            }
        } else {
            do {
                underlying = try currentQuick.freezeQuickRecordingRelease()
                releaseSource = currentQuick
                releaseRail = current.rail
            } catch {
                // If Apple replacement discarded its prep on failed recovery, fall back
                // directly to any preserved eligible prior snapshot rather than stranding it.
                let fallbackPrior = state.withLock { state -> PendingSwitchRelease? in
                    guard state.current?.token == current.token,
                          let prior = state.current?.preservedEligiblePrior else {
                        if let freezeReservationID { _ = state.activeFreezeReservations.removeValue(forKey: freezeReservationID) }
                        if state.current?.token == current.token { state.current?.freezing = false }
                        return nil
                    }
                    state.current?.preservedEligiblePrior = nil
                    if let freezeReservationID { state.activeFreezeReservations[freezeReservationID] = prior.rail }
                    return prior
                }
                guard let fallbackPrior else {
                    throw sanitizedSenseVoiceError(error)
                }
                claimedPreservedFallback = true
                releaseSource = fallbackPrior.source
                releaseRail = fallbackPrior.rail
                underlying = fallbackPrior.snapshot
            }
        }
        let evidence = underlying != nil && (claimedPreservedFallback || current.appleEvidence || (releaseSource is any AppleCallbackReleaseSource && underlying?.hasRecognizedSpeech == true))
        let snapshot = QuickRecordingReleaseSnapshot(sessionID: current.token, hasRecognizedSpeech: evidence)
        let (committed, lostRaceCleanupID) = state.withLock { state -> (Bool, UUID?) in
            if let freezeReservationID { _ = state.activeFreezeReservations.removeValue(forKey: freezeReservationID) }
            guard state.current?.token == current.token else {
                guard let underlying else { return (false, nil) }
                let cleanupID = UUID()
                state.releases[cleanupID] = Release(rail: releaseRail, snapshot: underlying,
                                                    source: releaseSource, providerSnapshot: underlying,
                                                    completing: true)
                return (false, cleanupID)
            }
            let preserved = state.current?.preservedEligiblePrior
            state.current?.preservedEligiblePrior = nil
            state.current?.freezing = false
            state.current?.frozen = snapshot
            state.releases[current.token] = Release(rail: releaseRail, snapshot: snapshot, source: releaseSource,
                                                    providerSnapshot: underlying, preservedEligiblePrior: preserved)
            return (true, nil)
        }
        guard committed else {
            if let lostRaceCleanupID, let underlying {
                Task {
                    defer { state.withLock { _ = $0.releases.removeValue(forKey: lostRaceCleanupID) } }
                    try? await releaseSource.completeQuickRecordingRelease(.init(sessionID: underlying.sessionID, hasRecognizedSpeech: false))
                }
            }
            throw CancellationError()
        }
        return snapshot
    }

    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        let claim = state.withLock { state -> (Release, RetiredCleanup?)? in
            guard var release = state.releases[snapshot.sessionID],
                  !release.completing,
                  !snapshot.hasRecognizedSpeech || release.snapshot.hasRecognizedSpeech else { return nil }
            if release.providerSnapshot == nil {
                state.releases.removeValue(forKey: snapshot.sessionID)
            } else {
                release.completing = true
                state.releases[snapshot.sessionID] = release
            }
            let retired = state.retireAndReserveCleanups(snapshot.sessionID)
            if let retired { state.lastRail = retired.0.rail }
            return (release, retired)
        }
        guard let (release, retired) = claim else { return }
        let recording = retired?.0
        func releaseDrainTeardownReservation() {
            if let sessionTeardownID = retired?.3, recording?.phase == .running {
                state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: sessionTeardownID) }
            }
        }
        // An installed stream can still drain its final. A pending startup or recovery cannot install.
        recording?.startupTask?.cancel()
        if recording?.phase == .recovering || recording?.phase == .switchingToApple { recording?.pump?.cancel() }
        guard let frozen = release.providerSnapshot else {
            dispose(retired)
            return
        }
        defer { state.withLock { _ = $0.releases.removeValue(forKey: snapshot.sessionID) } }
        let appleEligible = snapshot.hasRecognizedSpeech
            && (release.source is any AppleCallbackReleaseSource)
            && frozen.hasRecognizedSpeech
        if let prior = release.preservedEligiblePrior, snapshot.hasRecognizedSpeech && !appleEligible {
            // Prior recording is the sole owner of Apple speech evidence; finalize it
            // independently so replacement cleanup failures cannot discard it.
            var replacementError: Error?
            do {
                try await release.source.completeQuickRecordingRelease(.init(sessionID: frozen.sessionID,
                    hasRecognizedSpeech: false))
            } catch {
                replacementError = error
            }
            do {
                try await prior.source.completeQuickRecordingRelease(.init(sessionID: prior.snapshot.sessionID,
                    hasRecognizedSpeech: true))
            } catch {
                dispose(retired)
                throw sanitizedSenseVoiceError(error)
            }
            if let replacementError {
                dispose(retired)
                throw sanitizedSenseVoiceError(replacementError)
            }
            releaseDrainTeardownReservation()
            return
        }
        do {
            try await release.source.completeQuickRecordingRelease(.init(sessionID: frozen.sessionID,
                hasRecognizedSpeech: appleEligible))
            if let prior = release.preservedEligiblePrior {
                try await prior.source.completeQuickRecordingRelease(.init(sessionID: prior.snapshot.sessionID,
                    hasRecognizedSpeech: false))
            }
            releaseDrainTeardownReservation()
        } catch {
            if let prior = release.preservedEligiblePrior {
                try? await prior.source.completeQuickRecordingRelease(.init(sessionID: prior.snapshot.sessionID, hasRecognizedSpeech: false))
            }
            dispose(retired)
            throw sanitizedSenseVoiceError(error)
        }
    }

    private func begin() throws -> Recording {
        if let prepared = state.withLock({ state -> Recording? in
            guard state.current?.phase == .prepared, state.current?.frozen == nil,
                  state.current?.freezing == false else { return nil }
            state.current?.phase = .starting
            return state.current
        }) { return prepared }
        let recording = Recording(rail: preferredRail, phase: .starting)
        try replace(with: recording)
        return recording
    }

    private func startTrackedSession(
        on rail: Rail,
        token: UUID,
        language: Locale,
        expected: Phase = .starting
    ) async throws -> (any SpeechSession, UUID) {
        let selectedSource = provider(rail)
        let (gateStream, gateSignal) = AsyncStream<Void>.makeStream()
        let startTask = Task<any SpeechSession, Error> {
            var iterator = gateStream.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
            return try await selectedSource.startSession(language: language)
        }
        let startReserveID = state.withLock { state -> UUID? in
            guard !Task.isCancelled, let current = state.current, current.token == token,
                  current.phase == expected, current.rail == rail,
                  current.frozen == nil, !current.freezing else { return nil }
            state.current?.startupTask = startTask
            let reserveID = UUID()
            state.activeTeardownReservations[reserveID] = rail
            return reserveID
        }
        guard let startReserveID else {
            startTask.cancel()
            gateSignal.finish()
            if let late = try? await startTask.value { await late.cancel() }
            throw CancellationError()
        }
        gateSignal.yield(())
        gateSignal.finish()
        do {
            let candidate = try await withTaskCancellationHandler {
                try await startTask.value
            } onCancel: {
                startTask.cancel()
            }
            state.withLock { if $0.current?.token == token { $0.current?.startupTask = nil } }
            // Keep startReserveID held until the caller either installs or cancels candidate.
            return (candidate, startReserveID)
        } catch {
            // If the provider ignored cancellation and still produced a session, wait for it
            // and cancel it before releasing the rail reservation.
            if let late = try? await startTask.value {
                await late.cancel()
            }
            state.withLock { state in
                if state.current?.token == token { state.current?.startupTask = nil }
                _ = state.activeTeardownReservations.removeValue(forKey: startReserveID)
            }
            throw error
        }
    }

    public func startSession(language: Locale) async throws -> any SpeechSession {
        try Task.checkCancellation()
        let recording = try begin()
        let token = recording.token
        do {
            try Task.checkCancellation()
            var rail = recording.rail
            let candidate: any SpeechSession
            let startReserveID: UUID
            do {
                (candidate, startReserveID) = try await startTrackedSession(on: rail, token: token, language: language)
            } catch {
                guard rail == .local, !(error is CancellationError), !Task.isCancelled else { throw error }
                try await switchToApple(token, recovery: false)
                rail = .apple
                (candidate, startReserveID) = try await startTrackedSession(on: .apple, token: token, language: language)
            }
            let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
            let selected = rail
            let (pumpGateStream, pumpGateSignal) = AsyncStream<Void>.makeStream()
            let pump = Task {
                var iterator = pumpGateStream.makeAsyncIterator()
                _ = await iterator.next()
                guard !Task.isCancelled else {
                    pair.continuation.finish(throwing: CancellationError())
                    return
                }
                await forward(candidate, rail: selected, token: token, language: language, output: pair.continuation)
            }
            let installed = install(candidate, pump: pump, token: token, rail: rail, expected: .starting, releasingReservation: startReserveID)
            guard installed else {
                pump.cancel()
                pumpGateSignal.finish()
                await candidate.cancel()
                state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: startReserveID) }
                throw CancellationError()
            }
            pumpGateSignal.yield(())
            pumpGateSignal.finish()
            return FallbackSpeechSession(source: self, token: token, stream: pair.stream, pump: pump)
        } catch {
            let retired = state.withLock { state -> RetiredCleanup? in
                let retainsEligiblePrior = state.current?.preservedEligiblePrior != nil
                    || (state.current?.appleEvidence == true && state.current?.pendingSwitchRelease != nil)
                if state.current?.token == token,
                   retainsEligiblePrior,
                   state.current?.frozen == nil,
                   !Task.isCancelled,
                   !(error is CancellationError) {
                    state.current?.session = nil
                    state.current?.pump = nil
                    state.current?.startupTask = nil
                    state.current?.phase = .ended
                    return nil
                }
                return state.retireAndReserveCleanups(token)
            }
            dispose(retired)
            throw sanitizedSenseVoiceError(error)
        }
    }

    // A candidate belongs to its caller until this transaction succeeds. After
    // that only the transaction retiring the recording may dispose the session.
    private func install(
        _ candidate: any SpeechSession,
        pump: Task<Void, Never>? = nil,
        token: UUID,
        rail: Rail,
        expected: Phase,
        releasingReservation reservationID: UUID? = nil
    ) -> Bool {
        state.withLock { state in
            guard !Task.isCancelled, let current = state.current, current.token == token,
                  current.phase == expected, current.rail == rail, current.frozen == nil, !current.freezing else { return false }
            state.current?.session = candidate
            if let pump { state.current?.pump = pump }
            state.current?.phase = .running
            if let reservationID { _ = state.activeTeardownReservations.removeValue(forKey: reservationID) }
            return true
        }
    }

    private func reclaimAndReserveSwitchRelease(for token: UUID) -> (UUID, PendingSwitchRelease)? {
        state.withLock { state in
            guard state.current?.token == token, let pending = state.current?.pendingSwitchRelease else { return nil }
            state.current?.pendingSwitchRelease = nil
            let cleanupID = UUID()
            state.releases[cleanupID] = Release(rail: pending.rail, snapshot: pending.snapshot,
                                                source: pending.source, providerSnapshot: pending.snapshot,
                                                completing: true)
            return (cleanupID, pending)
        }
    }

    private func completeReservedSwitchRelease(_ entry: (UUID, PendingSwitchRelease)?) async {
        guard let (cleanupID, pending) = entry else { return }
        defer { state.withLock { _ = $0.releases.removeValue(forKey: cleanupID) } }
        try? await pending.source.completeQuickRecordingRelease(.init(sessionID: pending.snapshot.sessionID, hasRecognizedSpeech: false))
    }

    private func switchToApple(_ token: UUID, recovery: Bool) async throws {
        let (prior, switchFreezeID, handoffStopID) = try state.withLock { state -> (Recording, UUID?, UUID?) in
            guard !Task.isCancelled, let current = state.current, current.token == token,
                  current.rail == .local, !current.freezing, current.frozen == nil else { throw CancellationError() }
            state.current?.freezing = true
            state.current?.session = nil
            state.current?.phase = .switchingToApple
            let reservationID: UUID?
            if current.quick != nil {
                let id = UUID()
                state.activeFreezeReservations[id] = current.rail
                reservationID = id
            } else {
                reservationID = nil
            }
            let stopReserveID: UUID?
            if current.session != nil {
                let id = UUID()
                state.activeTeardownReservations[id] = .local
                stopReserveID = id
            } else {
                stopReserveID = nil
            }
            return (current, reservationID, stopReserveID)
        }
        let previous = try? prior.quick?.freezeQuickRecordingRelease()
        let sticky = prior.quick is any AppleCallbackReleaseSource && previous?.hasRecognizedSpeech == true
        let (stillActive, lostSwitchCleanupID) = state.withLock { state -> (Bool, UUID?) in
            if let switchFreezeID { _ = state.activeFreezeReservations.removeValue(forKey: switchFreezeID) }
            guard state.current?.token == token, state.current?.frozen == nil else {
                if state.current?.token == token { state.current?.freezing = false }
                guard let priorQuick = prior.quick, let previous else { return (false, nil) }
                let id = UUID()
                state.releases[id] = Release(rail: prior.rail, snapshot: previous,
                                             source: priorQuick, providerSnapshot: previous,
                                             completing: true)
                return (false, id)
            }
            state.current?.freezing = false
            state.current?.appleEvidence = sticky
            if let priorQuick = prior.quick, let previous {
                state.current?.pendingSwitchRelease = PendingSwitchRelease(rail: prior.rail, source: priorQuick, snapshot: previous)
            }
            return (true, nil)
        }
        if !stillActive {
            if let lostSwitchCleanupID, let previous {
                defer { state.withLock { _ = $0.releases.removeValue(forKey: lostSwitchCleanupID) } }
                try? await prior.quick?.completeQuickRecordingRelease(.init(sessionID: previous.sessionID, hasRecognizedSpeech: false))
            }
            await prior.session?.cancel()
            if let handoffStopID {
                state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: handoffStopID) }
            }
            throw CancellationError()
        }
        await prior.session?.stop()
        if let handoffStopID {
            state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: handoffStopID) }
        }
        if Task.isCancelled {
            await completeReservedSwitchRelease(reclaimAndReserveSwitchRelease(for: token))
            throw CancellationError()
        }
        let quick = apple as? any QuickRecordingReleaseControlling
        if prior.quick != nil {
            guard let quick else {
                if !sticky {
                    await completeReservedSwitchRelease(reclaimAndReserveSwitchRelease(for: token))
                }
                throw QuickRecordingReleaseError.unsupported
            }
            let reserved = state.withLock { state -> Bool in
                guard state.current?.token == token, state.current?.frozen == nil,
                      state.current?.freezing == false, state.applePreparationOwner == nil,
                      !state.isRailReserved(.apple) else { return false }
                state.applePreparationOwner = token
                return true
            }
            guard reserved else {
                await completeReservedSwitchRelease(reclaimAndReserveSwitchRelease(for: token))
                throw CancellationError()
            }
            do {
                try quick.prepareQuickRecording()
            } catch {
                let isCancel = Task.isCancelled || error is CancellationError
                let cleanup = state.withLock { state -> (UUID, PendingSwitchRelease)? in
                    if state.applePreparationOwner == token { state.applePreparationOwner = nil }
                    guard state.current?.token == token, let pending = state.current?.pendingSwitchRelease else { return nil }
                    if sticky, !isCancel, state.current?.frozen == nil {
                        return nil
                    }
                    state.current?.pendingSwitchRelease = nil
                    let cleanupID = UUID()
                    state.releases[cleanupID] = Release(rail: pending.rail, snapshot: pending.snapshot,
                                                        source: pending.source, providerSnapshot: pending.snapshot,
                                                        completing: true)
                    return (cleanupID, pending)
                }
                await completeReservedSwitchRelease(cleanup)
                throw sanitizedSenseVoiceError(error)
            }
            let (accepted, unclaimedPrior) = state.withLock { state -> (Bool, (UUID, PendingSwitchRelease)?) in
                guard state.current?.token == token, state.current?.frozen == nil, state.current?.freezing == false else {
                    guard state.current?.token == token, let pending = state.current?.pendingSwitchRelease else {
                        return (false, nil)
                    }
                    state.current?.pendingSwitchRelease = nil
                    let id = UUID()
                    state.releases[id] = Release(rail: pending.rail, snapshot: pending.snapshot,
                                                 source: pending.source, providerSnapshot: pending.snapshot,
                                                 completing: true)
                    return (false, (id, pending))
                }
                let unclaimed = state.current?.pendingSwitchRelease
                state.current?.pendingSwitchRelease = nil
                if sticky, let unclaimed {
                    state.current?.preservedEligiblePrior = unclaimed
                }
                let reservedPrior: (UUID, PendingSwitchRelease)?
                if !sticky, let unclaimed {
                    let id = UUID()
                    state.releases[id] = Release(rail: unclaimed.rail, snapshot: unclaimed.snapshot,
                                                 source: unclaimed.source, providerSnapshot: unclaimed.snapshot,
                                                 completing: true)
                    reservedPrior = (id, unclaimed)
                } else {
                    reservedPrior = nil
                }
                state.current?.rail = .apple
                state.current?.quick = quick
                state.current?.phase = recovery ? .recovering : .starting
                state.lastRail = .apple
                state.applePreparationOwner = nil
                return (true, reservedPrior)
            }
            if !accepted {
                if let frozen = try? quick.freezeQuickRecordingRelease() {
                    try? await quick.completeQuickRecordingRelease(.init(sessionID: frozen.sessionID, hasRecognizedSpeech: false))
                }
                state.withLock { if $0.applePreparationOwner == token { $0.applePreparationOwner = nil } }
                await completeReservedSwitchRelease(unclaimedPrior)
                throw CancellationError()
            }
            if let (priorCleanupID, priorRelease) = unclaimedPrior {
                do {
                    defer { state.withLock { _ = $0.releases.removeValue(forKey: priorCleanupID) } }
                    try await priorRelease.source.completeQuickRecordingRelease(.init(sessionID: priorRelease.snapshot.sessionID, hasRecognizedSpeech: false))
                } catch {
                    let appleCleanupID = state.withLock { state -> UUID? in
                        guard let current = state.current, current.token == token,
                              current.frozen == nil, !current.freezing else { return nil }
                        _ = state.retire(token)
                        let id = UUID()
                        let placeholder = QuickRecordingReleaseSnapshot(sessionID: token, hasRecognizedSpeech: false)
                        state.releases[id] = Release(rail: .apple, snapshot: placeholder,
                                                     source: quick, providerSnapshot: placeholder,
                                                     completing: true)
                        return id
                    }
                    if let appleCleanupID {
                        defer { state.withLock { _ = $0.releases.removeValue(forKey: appleCleanupID) } }
                        if let appleFrozen = try? quick.freezeQuickRecordingRelease() {
                            try? await quick.completeQuickRecordingRelease(.init(sessionID: appleFrozen.sessionID, hasRecognizedSpeech: false))
                        }
                    }
                    throw sanitizedSenseVoiceError(error)
                }
            }
        } else {
            let accepted = state.withLock { state -> Bool in
                guard state.current?.token == token, state.current?.frozen == nil,
                      state.current?.freezing == false, state.applePreparationOwner == nil,
                      !state.isRailReserved(.apple) else { return false }
                state.current?.rail = .apple
                state.current?.quick = nil
                state.current?.phase = recovery ? .recovering : .starting
                state.lastRail = .apple
                return true
            }
            guard accepted else { throw CancellationError() }
        }
    }

    private typealias Output = AsyncThrowingStream<TranscriptionEvent, Error>.Continuation
    private func forward(_ primary: any SpeechSession, rail: Rail, token: UUID, language: Locale, output: Output) async {
        state.withLock { state in
            if state.current?.token == token { state.current?.output = output }
        }
        var preview: TranscriptionResult?
        var yieldedFinal = false
        do {
            do {
                for try await event in primary.events() {
                    try Task.checkCancellation()
                    if case .partial(let result) = event { preview = result }
                    output.yield(event)
                    if case .final = event {
                        yieldedFinal = true
                        let retired = state.withLock { state -> Bool in
                            guard state.current?.token == token else { return true }
                            state.current?.receivedFinal = true
                            return false
                        }
                        if retired { break }
                    }
                }
            } catch {
                guard rail == .local, !(error is CancellationError), !Task.isCancelled else { throw error }
                if let preview, !preview.text.isEmpty {
                    let (session, previewStopID) = state.withLock { state -> ((any SpeechSession)?, UUID?) in
                        guard state.current?.token == token else { return (nil, nil) }
                        let existing = state.current?.session
                        state.current?.session = nil
                        guard existing != nil else { return (nil, nil) }
                        let id = UUID()
                        state.activeTeardownReservations[id] = .local
                        return (existing, id)
                    }
                    defer {
                        if let previewStopID {
                            state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: previewStopID) }
                        }
                    }
                    await session?.stop()
                    try Task.checkCancellation()
                    output.yield(.final(.init(text: preview.text, type: .final, confidence: preview.confidence,
                                              timestamp: Date(), locale: preview.locale)))
                } else {
                    try await switchToApple(token, recovery: true)
                    await beforeRecoveryStart?()
                    try Task.checkCancellation()
                    let (candidate, recoveryReserveID) = try await startTrackedSession(
                        on: .apple,
                        token: token,
                        language: language,
                        expected: .recovering
                    )
                    await beforeRecoveryInstall?()
                    guard install(candidate, token: token, rail: .apple, expected: .recovering, releasingReservation: recoveryReserveID) else {
                        await candidate.cancel()
                        state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: recoveryReserveID) }
                        throw CancellationError()
                    }
                    for try await event in candidate.events() {
                        try Task.checkCancellation()
                        output.yield(event)
                        if case .final = event {
                            yieldedFinal = true
                            let retired = state.withLock { state -> Bool in
                                guard state.current?.token == token else { return true }
                                state.current?.receivedFinal = true
                                return false
                            }
                            if retired { break }
                        }
                    }
                }
            }
            state.withLock { state in
                guard state.current?.token == token else { return }
                if state.current?.quick == nil { _ = state.retire(token) }
                else {
                    state.current?.phase = .ended
                    state.current?.session = nil
                    state.current?.pump = nil
                }
            }
            output.finish()
        } catch {
            let (cleanups, preparedCleanup, sessionTeardownID, sessionToCancel) = state.withLock { state -> ([(UUID, PendingSwitchRelease)], (UUID, any QuickRecordingReleaseControlling)?, UUID?, (any SpeechSession)?) in
                let retainsEligiblePrior = state.current?.preservedEligiblePrior != nil
                    || (state.current?.appleEvidence == true && state.current?.pendingSwitchRelease != nil)
                if state.current?.token == token,
                   retainsEligiblePrior,
                   state.current?.frozen == nil,
                   !Task.isCancelled,
                   !(error is CancellationError) {
                    let existingSession = state.current?.session
                    var teardownID: UUID?
                    if existingSession != nil, let rail = state.current?.rail {
                        let id = UUID()
                        state.activeTeardownReservations[id] = rail
                        teardownID = id
                    }
                    state.current?.session = nil
                    state.current?.pump = nil
                    state.current?.phase = .ended
                    return ([], nil, teardownID, existingSession)
                }
                guard let (retired, cleanups, preparedCleanup, teardownID) = state.retireAndReserveCleanups(token) else { return ([], nil, nil, nil) }
                return (cleanups, preparedCleanup, teardownID, retired.session)
            }
            defer {
                if let sessionTeardownID {
                    state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: sessionTeardownID) }
                }
            }
            await sessionToCancel?.cancel()
            for (cleanupID, pending) in cleanups {
                defer { state.withLock { _ = $0.releases.removeValue(forKey: cleanupID) } }
                try? await pending.source.completeQuickRecordingRelease(.init(sessionID: pending.snapshot.sessionID, hasRecognizedSpeech: false))
            }
            if let (cleanupID, quick) = preparedCleanup {
                defer { state.withLock { _ = $0.releases.removeValue(forKey: cleanupID) } }
                if let frozen = try? quick.freezeQuickRecordingRelease() {
                    try? await quick.completeQuickRecordingRelease(.init(sessionID: frozen.sessionID, hasRecognizedSpeech: false))
                }
            }
            if yieldedFinal && (error is CancellationError || Task.isCancelled) {
                output.finish()
            } else {
                output.finish(throwing: sanitizedSenseVoiceError(error))
            }
        }
    }

    fileprivate func session(for token: UUID) -> (any SpeechSession)? {
        state.withLock { $0.current?.token == token ? $0.current?.session : nil }
    }
    fileprivate func abandon(_ token: UUID) { dispose(state.withLock { $0.retireAndReserveCleanups(token) }) }
    fileprivate func teardown(_ token: UUID, cancel: Bool) async -> Bool {
        guard let (recording, cleanups, preparedCleanup, sessionTeardownID) = state.withLock({ state -> RetiredCleanup? in
            guard let result = state.retireAndReserveCleanups(token) else { return nil }
            state.lastRail = result.0.rail
            return result
        }) else { return false }
        defer {
            if let sessionTeardownID {
                state.withLock { _ = $0.activeTeardownReservations.removeValue(forKey: sessionTeardownID) }
            }
        }
        didBeginTeardown?()
        recording.startupTask?.cancel()
        if cancel || recording.session == nil { recording.pump?.cancel() }
        if cancel {
            await recording.session?.cancel()
        } else {
            await recording.session?.stop()
            if recording.receivedFinal {
                recording.output?.finish()
                recording.pump?.cancel()
            }
        }
        for (cleanupID, pending) in cleanups {
            defer { state.withLock { _ = $0.releases.removeValue(forKey: cleanupID) } }
            try? await pending.source.completeQuickRecordingRelease(.init(sessionID: pending.snapshot.sessionID, hasRecognizedSpeech: false))
        }
        if let (cleanupID, quick) = preparedCleanup {
            defer { state.withLock { _ = $0.releases.removeValue(forKey: cleanupID) } }
            if let frozen = try? quick.freezeQuickRecordingRelease() {
                try? await quick.completeQuickRecordingRelease(.init(sessionID: frozen.sessionID, hasRecognizedSpeech: false))
            }
        }
        return true
    }
}

private final class IdleModelLoadingState: ModelLoadingStateProviding, Sendable {
    var modelLoadingState: ModelLoadingState { .idle }
    func modelLoadingStates() -> AsyncStream<ModelLoadingState> { AsyncStream { $0.yield(.idle); $0.finish() } }
}

private final class FallbackSpeechSession: SpeechSession {
    let source: SenseVoiceAppleFallbackSource
    let token: UUID
    let stream: AsyncThrowingStream<TranscriptionEvent, Error>
    let pump: Task<Void, Never>
    private let stopTask = Mutex<Task<Void, Never>?>(nil)
    init(source: SenseVoiceAppleFallbackSource, token: UUID,
         stream: AsyncThrowingStream<TranscriptionEvent, Error>, pump: Task<Void, Never>) {
        self.source = source
        self.token = token
        self.stream = stream
        self.pump = pump
    }
    deinit { source.abandon(token); pump.cancel() }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { stream }
    func pause() async { await source.session(for: token)?.pause() }
    func resume() async { await source.session(for: token)?.resume() }
    func stop() async {
        let (task, joined) = stopTask.withLock { current -> (Task<Void, Never>, Bool) in
            if let current { return (current, true) }
            let created = Task { [source, token, pump] in
                let owned = await source.teardown(token, cancel: false)
                if !owned { pump.cancel() }
                await pump.value
            }
            current = created
            return (created, false)
        }
        if joined { source.didJoinInFlightStop?() }
        await task.value
    }
    func cancel() async {
        _ = await source.teardown(token, cancel: true)
        pump.cancel()
        await pump.value
    }
}
