import AVFoundation
import Foundation
import Synchronization
import VoxCore

package final class DualRailRealtimePipeline: RealtimePipelining, Sendable {
    private let config: AzureRealtimeTranscriptionConfig
    private let onPartial: @Sendable (String) -> Void
    private let onFallback: @Sendable () -> Void
    private let health: ProviderHealthTracker
    private let replay = RingAudioReplayBuffer()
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
                 health: ProviderHealthTracker = ProviderHealthTracker()) {
        self.config = config
        self.onPartial = onPartial
        self.onFallback = onFallback
        self.health = health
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
            state.task = Task { [config, onPartial, onFallback, health, replay, stream] in
                let converter = RealtimePCMConverter(targetSampleRate: 24_000)
                let rotation = RotatingRealtimeSession(replay: replay)
                let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health, replay: replay, rotation: rotation) { provider in
                    let adapter: any RealtimeProtocolAdapter = provider == .azureRealtime
                        ? AzureRealtimeAdapter(configuration: config)
                        : OpenAIRealtimeAdapter(configuration: config)
                    let session = DefaultRealtimeTranscriptionSession(config: config, adapter: adapter, onPartial: onPartial)
                    return SessionAttempt(session: session)
                }
                do {
                    for try await snapshot in stream {
                        try Task.checkCancellation()
                        let chunk = try converter.convert(snapshot)
                        if !chunk.isEmpty { _ = replay.append(chunk) }
                    }
                    let tail = try converter.finish()
                    if !tail.isEmpty { _ = replay.append(tail) }
                    return try await runner.run(language: language.identifier, audio: replay.replay(from: replay.confirmedCursor).map(\.pcm))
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
