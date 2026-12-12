import AVFoundation
import Foundation
import Synchronization
import VoxCore

package final class DualRailRealtimePipeline: RealtimePipelining, Sendable {
    private let config: AzureRealtimeTranscriptionConfig
    private let replay = RingAudioReplayBuffer(seconds: 165)
    private let onPartial: @Sendable (String) -> Void
    private let onFallback: @Sendable () -> Void
    private let health: ProviderHealthTracker
    private let clock: RealtimeClock
    private let attemptFactory: (@Sendable (ASRProviderID) -> any RealtimeASRAttempt)?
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

    package init(config: AzureRealtimeTranscriptionConfig,
                 onPartial: @escaping @Sendable (String) -> Void,
                 onFallback: @escaping @Sendable () -> Void,
                 health: ProviderHealthTracker = ProviderHealthTracker(),
                 clock: RealtimeClock = .init(),
                 attemptFactory: (@Sendable (ASRProviderID) -> any RealtimeASRAttempt)? = nil) {
        self.config = config
        self.onPartial = onPartial
        self.onFallback = onFallback
        self.health = health
        self.clock = clock
        self.attemptFactory = attemptFactory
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
                func teardown() async {
                    await rotation.cancel()
                    for attempt in attempts { await attempt.cancel() }
                }
                do {
                    await rotation.begin(language: language.identifier)
                    let ordered = await health.ordered([.openAIRealtime, .azureRealtime])
                    let injectedFactory = attemptFactory
                    let make: @Sendable (ASRProviderID) -> any RealtimeASRAttempt = { provider in
                        if let injectedFactory { return injectedFactory(provider) }
                        let adapter: any RealtimeProtocolAdapter = provider == .openAIRealtime
                            ? OpenAIRealtimeAdapter(configuration: config)
                            : AzureRealtimeAdapter(configuration: config)
                        return SessionAttempt(session: DefaultRealtimeTranscriptionSession(
                            config: config, adapter: adapter, onPartial: onPartial,
                            onAcknowledgement: { sequence in await rotation.acknowledge(upTo: sequence) }))
                    }
                    let candidates = ordered.map(make)
                    attempts.append(contentsOf: candidates)
                    let started = await withTaskGroup(of: (ASRProviderID, any RealtimeASRAttempt, Bool).self) { group in
                        for (provider, candidate) in zip(ordered, candidates) {
                            group.addTask {
                                do {
                                    try await candidate.start(language: language.identifier)
                                    return (provider, candidate, true)
                                } catch {
                                    return (provider, candidate, false)
                                }
                            }
                        }
                        var results: [(ASRProviderID, any RealtimeASRAttempt, Bool)] = []
                        for await result in group { results.append(result) }
                        return results
                    }
                    for (provider, _, succeeded) in started where !succeeded {
                        await health.recordFailure(for: provider)
                    }
                    let successful = ordered.compactMap { provider in
                        started.first { $0.0 == provider && $0.2 }.map { (provider: $0.0, attempt: $0.1) }
                    }
                    guard let primary = successful.first else { throw RealtimeTranscriptionError.connectionFailed }
                    let activeID = primary.provider
                    let active = primary.attempt
                    var backup = successful.dropFirst().first?.attempt
                    var backupID = successful.dropFirst().first?.provider
                    try await rotation.attach(language: language.identifier, attempt: active, alreadyStarted: true)
                    let watchdog = Task { [rotation, continuation, fallback] in
                        await rotation.runWatchdog(language: language.identifier, factory: { make(activeID) }) {
                            fallback.call()
                            continuation.finish(throwing: RealtimeTranscriptionError.connectionFailed)
                        }
                    }
                    defer { watchdog.cancel() }
                    var activeFailed = false
                    var backupSequences = Set<UInt64>()
                    var backupHealthy = backup != nil
                    func sendToBackup(_ attempt: any RealtimeASRAttempt, _ pcm: Data, sequence: UInt64) async throws {
                        guard backupSequences.insert(sequence).inserted else { return }
                        do { try await attempt.send(pcm, sequence: sequence) }
                        catch { backupSequences.remove(sequence); throw error }
                    }
                    func markBackupFailed() async {
                        if let backupID { await health.recordFailure(for: backupID) }
                        backupHealthy = false
                        backup = nil
                        backupID = nil
                    }
                    do {
                        for try await snapshot in stream {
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
                                    guard let backup else { throw error }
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
                                    if let backup { try await sendToBackup(backup, tail, sequence: sequence) } else { throw error }
                                }
                                if let backup, backupHealthy {
                                    do { try await sendToBackup(backup, tail, sequence: sequence) }
                                    catch { await markBackupFailed() }
                                }
                            }
                        }
                        let result: String
                        if activeFailed {
                            guard let backup else { throw RealtimeTranscriptionError.connectionFailed }
                            do {
                                result = try await backup.finish()
                                await health.recordSuccess(for: backupID ?? .azureRealtime)
                            } catch {
                                if let backupID { await health.recordFailure(for: backupID) }
                                throw error
                            }
                        } else {
                            result = try await rotation.finish()
                            await health.recordSuccess(for: activeID)
                            if let backup {
                                do { _ = try await backup.finish() }
                                catch { if let backupID { await health.recordFailure(for: backupID) } }
                            }
                        }
                        await teardown()
                        return result
                    } catch {
                        await teardown()
                        throw error
                    }
                } catch {
                    await teardown()
                    if !(error is CancellationError) { fallback.call() }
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
        return try await task.value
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
