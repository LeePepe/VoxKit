import AVFoundation
import Foundation
import Synchronization
import VoxCore

package final class DualRailRealtimePipeline: RealtimePipelining, Sendable {
    private let config: AzureRealtimeTranscriptionConfig
    private let onPartial: @Sendable (String) -> Void
    private let onFallback: @Sendable () -> Void
    private let replay = RingAudioReplayBuffer()
    private let worker = Mutex(State())

    private struct State {
        var snapshots: [RealtimeAudioSnapshot] = []
        var task: Task<String, Error>?
        var cancelled = false
        var capturedBytes: Double = 0
    }

    package init(config: AzureRealtimeTranscriptionConfig,
                 onPartial: @escaping @Sendable (String) -> Void,
                 onFallback: @escaping @Sendable () -> Void) {
        self.config = config
        self.onPartial = onPartial
        self.onFallback = onFallback
    }

    package var hasMinimumAudio: Bool {
        worker.withLock { $0.capturedBytes >= Double(DefaultRealtimeTranscriptionSession.minimumAudioBytes) }
    }

    package func start(language: Locale) async {
        worker.withLock { state in
            guard state.task == nil, !state.cancelled else { return }
            let snapshots = state.snapshots
            state.task = Task { [config, onPartial, replay] in
                let converter = RealtimePCMConverter(targetSampleRate: 24_000)
                let chunks = try snapshots.map { try converter.convert($0) } + [try converter.finish()]
                for chunk in chunks where !chunk.isEmpty { _ = replay.append(chunk) }
                let health = ProviderHealthTracker()
                let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health, replay: replay) { provider in
                    let session = DefaultRealtimeTranscriptionSession(config: config, onPartial: onPartial)
                    return SessionAttempt(session: session)
                }
                do { return try await runner.run(language: language.identifier, audio: replay.replay(from: replay.confirmedCursor).map(\.pcm)) }
                catch {
                    onFallback()
                    throw error
                }
            }
        }
    }

    package func append(_ buffer: AVAudioPCMBuffer) {
        guard let snapshot = try? RealtimeAudioSnapshot(buffer) else { return }
        worker.withLock { state in
            guard !state.cancelled else { return }
            state.snapshots.append(snapshot)
            let increment = Double(snapshot.frames) * 48_000 / snapshot.sampleRate
            state.capturedBytes = min(Double(DefaultRealtimeTranscriptionSession.minimumAudioBytes), state.capturedBytes + increment)
        }
    }

    package func finish() async throws -> String {
        guard let task = worker.withLock({ $0.task }) else { throw RealtimeTranscriptionError.cancelled }
        return try await task.value
    }

    package func cancel() async {
        let task = worker.withLock { state in
            state.cancelled = true
            return state.task
        }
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
