import AVFoundation
import Foundation
import Synchronization
import VoxCore

private actor StartupCoordinator {
    private let expected: Int
    private var completed = 0
    private var successes: [(ASRProviderID, any RealtimeASRAttempt)] = []
    private var firstWaiter: CheckedContinuation<(ASRProviderID, any RealtimeASRAttempt), Error>?
    private var additionalWaiter: CheckedContinuation<(ASRProviderID, any RealtimeASRAttempt), Error>?
    private var retired: Set<ASRProviderID> = []
    private var failureWaiter: CheckedContinuation<Void, Never>?
    private var cancelled = false

    init(expected: Int) { self.expected = expected }

    func report(provider: ASRProviderID, attempt: any RealtimeASRAttempt, succeeded: Bool) {
        guard !cancelled, completed < expected else { return }
        completed += 1
        if succeeded {
            guard !retired.contains(provider) else { return }
            successes.append((provider, attempt))
            if let firstWaiter, successes.count == 1 {
                self.firstWaiter = nil
                firstWaiter.resume(returning: (provider, attempt))
            } else if let additionalWaiter, successes.count == 2 {
                self.additionalWaiter = nil
                additionalWaiter.resume(returning: (provider, attempt))
            }
        }
        if completed == expected {
            if successes.isEmpty, let firstWaiter {
                self.firstWaiter = nil
                firstWaiter.resume(throwing: RealtimeTranscriptionError.connectionFailed)
            }
            if let additionalWaiter {
                self.additionalWaiter = nil
                additionalWaiter.resume(throwing: RealtimeTranscriptionError.connectionFailed)
            }
            failureWaiter?.resume()
            failureWaiter = nil
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        firstWaiter?.resume(throwing: RealtimeTranscriptionError.cancelled); firstWaiter = nil
        additionalWaiter?.resume(throwing: RealtimeTranscriptionError.cancelled); additionalWaiter = nil
        failureWaiter?.resume()
        failureWaiter = nil
    }

    func waitForFirst() async throws -> (ASRProviderID, any RealtimeASRAttempt) {
        if let first = successes.first { return first }
        if cancelled { throw RealtimeTranscriptionError.cancelled }
        if completed == expected { throw RealtimeTranscriptionError.connectionFailed }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let first = successes.first {
                    continuation.resume(returning: first)
                } else if cancelled {
                    continuation.resume(throwing: RealtimeTranscriptionError.cancelled)
                } else if completed == expected {
                    continuation.resume(throwing: RealtimeTranscriptionError.connectionFailed)
                } else {
                    firstWaiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func successful(excluding provider: ASRProviderID) -> [(ASRProviderID, any RealtimeASRAttempt)] {
        successes.filter { $0.0 != provider && !retired.contains($0.0) }
    }

    func retire(_ provider: ASRProviderID) {
        retired.insert(provider)
        successes.removeAll { $0.0 == provider }
    }

    func cancelAdditionalWaiter() {
        additionalWaiter?.resume(throwing: RealtimeTranscriptionError.cancelled)
        additionalWaiter = nil
    }

    func waitForAdditional(excluding provider: ASRProviderID) async throws -> (ASRProviderID, any RealtimeASRAttempt) {
        if let result = successes.first(where: { $0.0 != provider && !retired.contains($0.0) }) { return result }
        if cancelled { throw RealtimeTranscriptionError.cancelled }
        if completed == expected { throw RealtimeTranscriptionError.connectionFailed }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let result = successes.first(where: { $0.0 != provider && !retired.contains($0.0) }) {
                    continuation.resume(returning: result)
                } else if cancelled {
                    continuation.resume(throwing: RealtimeTranscriptionError.cancelled)
                } else if completed == expected {
                    continuation.resume(throwing: RealtimeTranscriptionError.connectionFailed)
                } else if Task.isCancelled {
                    continuation.resume(throwing: RealtimeTranscriptionError.cancelled)
                } else {
                    additionalWaiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelAdditionalWaiter() }
        }
    }

    func isComplete() -> Bool { completed == expected }

    func waitForCompletion() async throws {
        guard completed < expected else { return }
        try Task.checkCancellation()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancelled || completed == expected || Task.isCancelled {
                    continuation.resume()
                } else {
                    failureWaiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
        try Task.checkCancellation()
    }
}

package final class DualRailRealtimePipeline: RealtimePipelining, Sendable {
    private let config: AzureRealtimeTranscriptionConfig
    private let replay = RingAudioReplayBuffer(seconds: 165)
    private let onPartial: @Sendable (String) -> Void
    private let onFallback: @Sendable () -> Void
    private let health: ProviderHealthTracker
    private let clock: RealtimeClock
    private let attemptFactory: (@Sendable (ASRProviderID) -> any RealtimeASRAttempt)?
    private let transportFactory: (@Sendable (ASRProviderID, AzureRealtimeTranscriptionConfig) -> any RealtimeTranscriptionTransport)?
    private let stream: AsyncThrowingStream<RealtimeAudioSnapshot, Error>
    private let continuation: AsyncThrowingStream<RealtimeAudioSnapshot, Error>.Continuation
    private let worker = Mutex(State())

    private struct State {
        var task: Task<String, Error>?
        var cancelled = false
        var capturedBytes: Double = 0
    }

    private final class OnceAction: @unchecked Sendable { // Sendable: fired state is protected by lock.
        private let lock = NSLock()
        private var fired = false
        private let action: @Sendable () -> Void

        init(_ action: @escaping @Sendable () -> Void) { self.action = action }

        func call() {
            lock.lock(); defer { lock.unlock() }
            guard !fired else { return }
            fired = true
            action()
        }
    }

    init(config: AzureRealtimeTranscriptionConfig,
                 onPartial: @escaping @Sendable (String) -> Void,
                 onFallback: @escaping @Sendable () -> Void,
                 health: ProviderHealthTracker = ProviderHealthTracker(),
                 clock: RealtimeClock = .init(),
                 attemptFactory: (@Sendable (ASRProviderID) -> any RealtimeASRAttempt)? = nil,
                 transportFactory: (@Sendable (ASRProviderID, AzureRealtimeTranscriptionConfig) -> any RealtimeTranscriptionTransport)? = nil) {
        self.config = config
        self.onPartial = onPartial
        self.onFallback = onFallback
        self.health = health
        self.clock = clock
        self.attemptFactory = attemptFactory
        self.transportFactory = transportFactory
        let pair = AsyncThrowingStream<RealtimeAudioSnapshot, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        stream = pair.stream
        continuation = pair.continuation
    }

    package var hasMinimumAudio: Bool {
        worker.withLock { $0.capturedBytes >= Double(DefaultRealtimeTranscriptionSession.minimumAudioBytes) }
    }

    package func start(language: Locale) async {
        worker.withLock { state in
            guard state.task == nil, !state.cancelled else { return }
            let stream = self.stream
            let continuation = self.continuation
            state.task = Task { [config, onPartial, health, clock, replay, stream] in
                let converter = RealtimePCMConverter(targetSampleRate: 24_000)
                let rotation = RotatingRealtimeSession(replay: replay, clock: clock)
                let fallback = OnceAction(onFallback)
                var attempts: [any RealtimeASRAttempt] = []
                var startupTasks: [Task<Void, Never>] = []
                var startupCoordinator: StartupCoordinator?
                func cancelStartup() async {
                    await startupCoordinator?.cancel()
                    startupTasks.forEach { $0.cancel() }
                    for task in startupTasks { _ = await task.result }
                    for attempt in attempts { await attempt.cancel() }
                }
                func teardown() async {
                    await rotation.cancel()
                    for attempt in attempts { await attempt.cancel() }
                }
                do {
                    await rotation.begin(language: language.identifier, stallDetectionEnabled: false)
                    let ordered = await health.ordered([.openAIRealtime, .azureRealtime])
                    let injectedFactory = attemptFactory
                    let injectedTransportFactory = transportFactory
                    let make: @Sendable (ASRProviderID) -> any RealtimeASRAttempt = { provider in
                        if let injectedFactory { return injectedFactory(provider) }
                        let providerConfig: AzureRealtimeTranscriptionConfig
                        if provider == .azureRealtime, let endpoint = config.backupEndpoint,
                           let apiKey = config.backupApiKey, let deployment = config.backupDeployment {
                            providerConfig = (try? AzureRealtimeTranscriptionConfig(endpoint: endpoint, apiKey: apiKey, deployment: deployment)) ?? config
                        } else {
                            providerConfig = config
                        }
                        let adapter: any RealtimeProtocolAdapter = provider == .openAIRealtime
                            ? OpenAIRealtimeAdapter(configuration: providerConfig)
                            : AzureRealtimeAdapter(configuration: providerConfig)
                        let transport = injectedTransportFactory?(provider, providerConfig) ?? DefaultRealtimeTranscriptionTransport()
                        return SessionAttempt(session: DefaultRealtimeTranscriptionSession(
                            config: providerConfig, transport: transport, adapter: adapter, onPartial: onPartial,
                            onAcknowledgement: { [rotation] sequence in
                                guard sequence < UInt64.max else { return }
                                await rotation.acknowledge(upTo: sequence, consumer: provider.rawValue)
                            },
                            onProgress: { [rotation] in
                                await rotation.markRecognitionProgress(consumer: provider.rawValue)
                            }))
                    }
                    // Production opens both rails only when the configuration supplies a distinct backup endpoint.
                    let hasDistinctBackup = config.backupEndpoint != nil && config.backupApiKey != nil && config.backupDeployment != nil
                    let startupProviders = hasDistinctBackup || attemptFactory != nil ? ordered : Array(ordered.prefix(1))
                    let candidates = startupProviders.map(make)
                    attempts.append(contentsOf: candidates)
                    let coordinator = StartupCoordinator(expected: candidates.count)
                    startupCoordinator = coordinator
                    for (provider, candidate) in zip(startupProviders, candidates) {
                        startupTasks.append(Task {
                            do {
                                try await candidate.start(language: language.identifier)
                                await coordinator.report(provider: provider, attempt: candidate, succeeded: true)
                            } catch is CancellationError {
                                await coordinator.report(provider: provider, attempt: candidate, succeeded: false)
                            } catch {
                                await health.recordFailure(for: provider)
                                await coordinator.report(provider: provider, attempt: candidate, succeeded: false)
                            }
                        })
                    }
                    let primary = try await coordinator.waitForFirst()
                    var activeID = primary.0
                    let active = primary.1
                    try await rotation.attach(language: language.identifier, attempt: active, alreadyStarted: true, consumer: activeID.rawValue)
                    var backup: (any RealtimeASRAttempt)?
                    var backupID: ASRProviderID?
                    var retiredBackupID: ASRProviderID?
                    var watchdog: Task<Void, Never>?
                    func startWatchdog(for provider: ASRProviderID) {
                        watchdog = Task { [rotation, continuation, fallback] in
                            await rotation.runWatchdog(language: language.identifier, factory: { make(provider) }) {
                                fallback.call()
                                continuation.finish(throwing: RealtimeTranscriptionError.connectionFailed)
                            }
                        }
                    }
                    startWatchdog(for: activeID)
                    func stopWatchdog() async {
                        guard let watchdog else { return }
                        watchdog.cancel()
                        _ = await watchdog.result
                        selfWatchdogClear()
                    }
                    func selfWatchdogClear() { watchdog = nil }
                    func promoteWatchdog(to provider: ASRProviderID, attempt: any RealtimeASRAttempt) async throws {
                        await stopWatchdog()
                        try await rotation.attach(language: language.identifier, attempt: attempt,
                                                  alreadyStarted: true, consumer: provider.rawValue)
                        startWatchdog(for: provider)
                    }
                    var activeFailed = false
                    var backupSequences = Set<UInt64>()
                    var backupHealthy = false
                    func installBackup(_ secondary: (ASRProviderID, any RealtimeASRAttempt)) async throws {
                        guard !replay.hasUnrecoverableGap else { throw RealtimeTranscriptionError.replayGap }
                        for replayChunk in replay.replay(consumer: secondary.0.rawValue) {
                            guard backupSequences.insert(replayChunk.sequence).inserted else { continue }
                            do { try await secondary.1.send(replayChunk.pcm, sequence: replayChunk.sequence) }
                            catch {
                                backupSequences.remove(replayChunk.sequence)
                                throw error
                            }
                        }
                        backupID = secondary.0
                        backup = secondary.1
                        backupHealthy = true
                    }
                    func refreshBackup() async {
                        guard backup == nil else { return }
                        guard let secondary = await coordinator.successful(excluding: activeID).first,
                              secondary.0 != retiredBackupID else { return }
                        do { try await installBackup(secondary) }
                        catch { await retireBackup(secondary.0, secondary.1) }
                    }
                    func sendToBackup(_ attempt: any RealtimeASRAttempt, _ pcm: Data, sequence: UInt64) async throws {
                        guard backupSequences.insert(sequence).inserted else { return }
                        do { try await attempt.send(pcm, sequence: sequence) }
                        catch { backupSequences.remove(sequence); throw error }
                    }
                    func retireBackup(_ provider: ASRProviderID, _ attempt: (any RealtimeASRAttempt)? = nil) async {
                        await health.recordFailure(for: provider)
                        await coordinator.retire(provider)
                        await attempt?.cancel()
                        retiredBackupID = provider
                        backupSequences.removeAll()
                    }
                    func markBackupFailed() async {
                        if let backupID { await retireBackup(backupID, backup) }
                        backupHealthy = false
                        backup = nil
                        backupID = nil
                    }
                    do {
                        await refreshBackup()
                        for try await snapshot in stream {
                            await refreshBackup()
                            try Task.checkCancellation()
                            let chunk = try converter.convert(snapshot)
                            guard !chunk.isEmpty else { continue }
                            let sequence = await rotation.append(chunk)
                            if activeFailed {
                                guard let backup else { throw RealtimeTranscriptionError.connectionFailed }
                                try await sendToBackup(backup, chunk, sequence: sequence)
                            } else {
                                do { try await rotation.send(chunk, sequence: sequence) }
                                catch {
                                    activeFailed = true
                                    await health.recordFailure(for: activeID)
                                    fallback.call()
                                    if backup == nil {
                                        let secondary = try await coordinator.waitForAdditional(excluding: activeID)
                                        do {
                                            try await installBackup(secondary)
                                        }
                                        catch {
                                            await retireBackup(secondary.0, secondary.1)
                                            throw error
                                        }
                                    }
                                    guard let backup, let backupID else { throw error }
                                    try await promoteWatchdog(to: backupID, attempt: backup)
                                    activeID = backupID
                                    try await sendToBackup(backup, chunk, sequence: sequence)
                                }
                                if let backup, backupHealthy {
                                    do { try await sendToBackup(backup, chunk, sequence: sequence) }
                                    catch { await markBackupFailed() }
                                }
                            }
                        }
                        let tail = try converter.finish()
                        if !tail.isEmpty {
                            let sequence = await rotation.append(tail)
                            if activeFailed {
                                if let backup { try await sendToBackup(backup, tail, sequence: sequence) }
                            } else {
                                do { try await rotation.send(tail, sequence: sequence) }
                                catch {
                                    activeFailed = true
                                    await health.recordFailure(for: activeID)
                                    fallback.call()
                                    if backup == nil {
                                        let secondary = try await coordinator.waitForAdditional(excluding: activeID)
                                        do { try await installBackup(secondary) }
                                        catch {
                                            await retireBackup(secondary.0, secondary.1)
                                            throw error
                                        }
                                    }
                                    guard let backup, let backupID else { throw error }
                                    try await promoteWatchdog(to: backupID, attempt: backup)
                                    activeID = backupID
                                    try await sendToBackup(backup, tail, sequence: sequence)
                                }
                                if let backup, backupHealthy {
                                    do { try await sendToBackup(backup, tail, sequence: sequence) }
                                    catch { await markBackupFailed() }
                                }
                            }
                        }
                        await stopWatchdog()
                        try await coordinator.waitForCompletion()
                        await refreshBackup()
                        var backupFinalized = false
                        let result: String
                        if activeFailed {
                            guard let backup else { throw RealtimeTranscriptionError.connectionFailed }
                            do {
                                result = try await backup.finish()
                                backupFinalized = true
                                await health.recordSuccess(for: backupID ?? .azureRealtime)
                            } catch {
                                if let backupID { await health.recordFailure(for: backupID) }
                                throw error
                            }
                        } else {
                            do {
                                result = try await rotation.finish()
                                await health.recordSuccess(for: activeID)
                            } catch {
                                await health.recordFailure(for: activeID)
                                fallback.call()
                                guard let backup else { throw error }
                                do {
                                    result = try await backup.finish()
                                    backupFinalized = true
                                    await health.recordSuccess(for: backupID ?? .azureRealtime)
                                } catch {
                                    if let backupID { await health.recordFailure(for: backupID) }
                                    throw error
                                }
                            }
                            if let backup, !activeFailed, !backupFinalized {
                                do { _ = try await backup.finish() }
                                catch { if let backupID { await health.recordFailure(for: backupID) } }
                            }
                        }
                        await teardown()
                        return result
                    } catch {
                        await stopWatchdog()
                        await teardown()
                        throw error
                    }
                } catch {
                    await cancelStartup()
                    await teardown()
                    let cancelled = error is CancellationError || (error as? RealtimeTranscriptionError) == .cancelled
                    if !cancelled { fallback.call() }
                    throw error
                }
            }
        }
    }

    package func append(_ buffer: AVAudioPCMBuffer) {
        guard let snapshot = try? RealtimeAudioSnapshot(buffer) else { return }
        worker.withLock { state in
            guard !state.cancelled else { return }
            let increment = Double(snapshot.frames) * 48_000 / snapshot.sampleRate
            state.capturedBytes = min(Double(DefaultRealtimeTranscriptionSession.minimumAudioBytes), state.capturedBytes + increment)
        }
        if case .dropped = continuation.yield(snapshot) {
            continuation.finish(throwing: RealtimeTranscriptionError.audioOverflow)
        }
    }

    package func finish() async throws -> String {
        continuation.finish()
        guard let task = worker.withLock({ $0.task }) else { throw RealtimeTranscriptionError.cancelled }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await task.value
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    package func cancel() async {
        let task = worker.withLock { state in
            state.cancelled = true
            return state.task
        }
        continuation.finish(throwing: RealtimeTranscriptionError.cancelled)
        task?.cancel()
        _ = await task?.result
    }

    package func cancelQuickRecording() async { await cancel() }

    deinit { worker.withLock { $0.task }?.cancel() }
}

private struct SessionAttempt: RealtimeASRAttempt {
    let session: DefaultRealtimeTranscriptionSession
    func start(language: String) async throws { try await session.open(language: language) }
    func send(_ pcm: Data) async throws { try await session.append(pcm) }
    func send(_ pcm: Data, sequence: UInt64) async throws { try await session.append(pcm, sequence: sequence) }
    func finish() async throws -> String { try await session.finish() }
    func cancel() async { await session.cancel() }
}
