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
    private let stream: AsyncThrowingStream<RealtimeAudioSnapshot, Error>
    private let continuation: AsyncThrowingStream<RealtimeAudioSnapshot, Error>.Continuation
    private let worker = Mutex(State())

    private struct State {
        var task: Task<String, Error>?
        var cancelled = false
        var capturedBytes: Double = 0
    }

    package init(config: AzureRealtimeTranscriptionConfig,
                 onPartial: @escaping @Sendable (String) -> Void,
                 onFallback: @escaping @Sendable () -> Void,
                 health: ProviderHealthTracker = ProviderHealthTracker(),
                 clock: RealtimeClock = .init()) {
        self.config = config
        self.onPartial = onPartial
        self.onFallback = onFallback
        self.health = health
        self.clock = clock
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
            state.task = Task { [config, onPartial, onFallback, health, clock, replay, stream] in
                let converter = RealtimePCMConverter(targetSampleRate: 24_000)
                let rotation = RotatingRealtimeSession(replay: replay, clock: clock)
                do {
                    await rotation.begin(language: language.identifier)
                    let primary = SessionAttempt(session: DefaultRealtimeTranscriptionSession(config: config, adapter: OpenAIRealtimeAdapter(configuration: config), onPartial: onPartial))
                    let secondary = SessionAttempt(session: DefaultRealtimeTranscriptionSession(config: config, adapter: AzureRealtimeAdapter(configuration: config), onPartial: onPartial))
                    let primaryStarted: Bool
                    do { try await primary.start(language: language.identifier); primaryStarted = true }
                    catch { await health.recordFailure(for: .openAIRealtime); primaryStarted = false }
                    let active: SessionAttempt
                    let backup: SessionAttempt?
                    if primaryStarted {
                        active = primary
                        backup = (try? await secondary.start(language: language.identifier)) == nil ? nil : secondary
                    } else {
                        try await secondary.start(language: language.identifier)
                        active = secondary
                        backup = nil
                    }
                    try await rotation.attach(language: language.identifier, attempt: active, alreadyStarted: true)
                    var primaryFailed = false
                    var fallbackPublished = false
                    func publishFallbackOnce() {
                        guard !fallbackPublished else { return }
                        fallbackPublished = true
                        onFallback()
                    }
                    do {
                        for try await snapshot in stream {
                            try Task.checkCancellation()
                            let chunk = try converter.convert(snapshot)
                            guard !chunk.isEmpty else { continue }
                            if primaryFailed {
                                guard let backup else { throw RealtimeTranscriptionError.connectionFailed }
                                try await backup.send(chunk)
                            } else {
                                do { try await rotation.send(chunk) }
                                catch {
                                    primaryFailed = true
                                    await health.recordFailure(for: .openAIRealtime)
                                    publishFallbackOnce()
                                    guard let backup else { throw error }
                                    try await backup.send(chunk)
                                }
                                if let backup { try? await backup.send(chunk) }
                            }
                            let stalled = await rotation.isStalled()
                            let hardRotate = await rotation.shouldHardRotate()
                            if !primaryFailed && (stalled || hardRotate) {
                                try await rotation.reconnect(language: language.identifier) {
                                    SessionAttempt(session: DefaultRealtimeTranscriptionSession(config: config, adapter: OpenAIRealtimeAdapter(configuration: config), onPartial: onPartial))
                                }
                            }
                        }
                        let tail = try converter.finish()
                        if !tail.isEmpty {
                            if primaryFailed {
                                if let backup { try await backup.send(tail) }
                            } else {
                                do { try await rotation.send(tail) }
                                catch {
                                    primaryFailed = true
                                    await health.recordFailure(for: .openAIRealtime)
                                    publishFallbackOnce()
                                    if let backup { try await backup.send(tail) } else { throw error }
                                }
                                if let backup { try? await backup.send(tail) }
                            }
                        }
                        let result: String
                        if primaryFailed {
                            guard let backup else { throw RealtimeTranscriptionError.connectionFailed }
                            result = try await backup.finish()
                        } else {
                            result = try await rotation.finish()
                            if let backup { _ = try? await backup.finish() }
                        }
                        await health.recordSuccess(for: primaryFailed ? .azureRealtime : .openAIRealtime)
                        return result
                    } catch {
                        if !(error is CancellationError) { publishFallbackOnce() }
                        throw error
                    }
                } catch {
                    if !(error is CancellationError) { onFallback() }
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
    func finish() async throws -> String { try await session.finish() }
    func cancel() async { await session.cancel() }
}
