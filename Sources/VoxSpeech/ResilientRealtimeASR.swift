import Foundation
import AVFoundation
import VoxCore

public struct ReplayAudioChunk: Sendable, Equatable {
    public let sequence: UInt64
    public let pcm: Data
    public init(sequence: UInt64, pcm: Data) { self.sequence = sequence; self.pcm = pcm }
}

/// Bounded PCM replay for reconnects. Confirmed audio is retained until explicitly acknowledged.
public final class RingAudioReplayBuffer: @unchecked Sendable {
    private struct State { var chunks: [ReplayAudioChunk] = []; var next: UInt64 = 0; var confirmed: UInt64 = 0 }
    private let lock = NSLock()
    private var state = State()
    private let maximumBytes: Int
    private let bytesPerSecond: Int

    public init(seconds: TimeInterval = 60, sampleRate: Int = 24_000, channels: Int = 1) {
        bytesPerSecond = sampleRate * channels * 2
        maximumBytes = max(bytesPerSecond, Int(seconds * Double(bytesPerSecond)))
    }

    @discardableResult
    public func append(_ pcm: Data) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let chunk = ReplayAudioChunk(sequence: state.next, pcm: pcm)
        state.next += 1
        state.chunks.append(chunk)
        trim()
        return chunk.sequence
    }

    public func confirm(upTo sequence: UInt64) {
        lock.lock(); defer { lock.unlock() }
        state.confirmed = max(state.confirmed, sequence + 1)
        trim()
    }

    public func replay(from sequence: UInt64? = nil) -> [ReplayAudioChunk] {
        lock.lock(); defer { lock.unlock() }
        let start = sequence ?? state.confirmed
        return state.chunks.filter { $0.sequence >= start }
    }

    public var count: Int { lock.lock(); defer { lock.unlock() }; return state.chunks.count }
    public var bufferedBytes: Int { lock.lock(); defer { lock.unlock() }; return state.chunks.reduce(0) { $0 + $1.pcm.count } }

    private func trim() {
        while state.chunks.reduce(0, { $0 + $1.pcm.count }) > maximumBytes,
              let first = state.chunks.first, first.sequence < state.confirmed { state.chunks.removeFirst() }
    }
}

public struct RealtimeClock: Sendable {
    public let now: @Sendable () -> Date
    public let sleep: @Sendable (Duration) async throws -> Void
    public init(now: @escaping @Sendable () -> Date = Date.init,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now; self.sleep = sleep
    }
}

public protocol RealtimeASRAttempt: Sendable {
    func start(language: String) async throws
    func send(_ pcm: Data) async throws
    func finish() async throws -> String
    func cancel() async
}

public struct HedgedRealtimeASRRunner: Sendable {
    public typealias AttemptFactory = @Sendable (ASRProviderID) -> any RealtimeASRAttempt
    private let health: ProviderHealthTracker
    private let chain: [ASRProviderID]
    private let factory: AttemptFactory
    private let clock: RealtimeClock
    public let hedgeDelay: Duration

    public init(chain: [ASRProviderID], health: ProviderHealthTracker = ProviderHealthTracker(),
                hedgeDelay: Duration = .milliseconds(1500), clock: RealtimeClock = .init(),
                factory: @escaping AttemptFactory) {
        self.chain = chain; self.health = health; self.hedgeDelay = hedgeDelay; self.clock = clock; self.factory = factory
    }

    public func run(language: String, audio: [Data]) async throws -> String {
        let providers = await health.ordered(chain)
        guard let primary = providers.first else { throw RealtimeTranscriptionError.connectionFailed }
        let first = factory(primary)
        do {
            try await first.start(language: language)
            for pcm in audio { try await first.send(pcm) }
            return try await first.finish()
        } catch {
            await health.recordFailure(for: primary)
            await first.cancel()
        }
        for provider in providers.dropFirst() {
            let attempt = factory(provider)
            do {
                try await attempt.start(language: language)
                for pcm in audio { try await attempt.send(pcm) }
                let result = try await attempt.finish()
                await health.recordSuccess(for: provider)
                return result
            } catch {
                await health.recordFailure(for: provider)
                await attempt.cancel()
            }
        }
        throw RealtimeTranscriptionError.connectionFailed
    }
}

public actor RotatingRealtimeSession {
    public let softRotation: Duration
    public let hardRotation: Duration
    public let stallTimeout: Duration
    public let maximumReconnects: Int
    private let clock: RealtimeClock
    private let replay: RingAudioReplayBuffer
    private var startedAt: Date?
    private var lastAudioAt: Date?
    private var reconnects = 0

    public init(replay: RingAudioReplayBuffer = RingAudioReplayBuffer(), clock: RealtimeClock = .init(),
                softRotation: Duration = .seconds(150), hardRotation: Duration = .seconds(165),
                stallTimeout: Duration = .seconds(4), maximumReconnects: Int = 3) {
        self.replay = replay; self.clock = clock; self.softRotation = softRotation; self.hardRotation = hardRotation
        self.stallTimeout = stallTimeout; self.maximumReconnects = maximumReconnects
    }

    public func begin() { let now = clock.now(); startedAt = now; lastAudioAt = now; reconnects = 0 }
    public func append(_ pcm: Data) -> UInt64 { lastAudioAt = clock.now(); return replay.append(pcm) }
    public func confirm(upTo sequence: UInt64) { replay.confirm(upTo: sequence) }
    public func replayChunks(from sequence: UInt64? = nil) -> [ReplayAudioChunk] { replay.replay(from: sequence) }
    public func shouldSoftRotate() -> Bool { elapsed(since: startedAt) >= softRotation }
    public func shouldHardRotate() -> Bool { elapsed(since: startedAt) >= hardRotation }
    public func isStalled() -> Bool { elapsed(since: lastAudioAt) >= stallTimeout }
    public func canReconnect() -> Bool { reconnects < maximumReconnects }
    public func markReconnect() { reconnects += 1 }
    public func resetReconnects() { reconnects = 0 }

    private func elapsed(since date: Date?) -> Duration {
        guard let date else { return .zero }
        return .milliseconds(Int(clock.now().timeIntervalSince(date) * 1000))
    }
}

public protocol HybridBatchFallback: Sendable {
    func transcribe(audio: Data, language: Locale) async throws -> String
}

public struct HybridRealtimeTranscriptionResult: Sendable, Equatable {
    public let text: String
    public let source: Source
    public enum Source: String, Sendable { case primaryRealtime, secondaryRealtime, batchFallback, appleFinal }
    public init(text: String, source: Source) { self.text = text; self.source = source }
}

public actor HybridRealtimeTranscriber {
    private let runner: HedgedRealtimeASRRunner
    private let fallback: (any HybridBatchFallback)?
    private var appleText = ""
    private var cloudText = ""
    private var rightRailCancelled = false

    public init(runner: HedgedRealtimeASRRunner, fallback: (any HybridBatchFallback)? = nil) {
        self.runner = runner; self.fallback = fallback
    }

    public func receiveApple(_ result: TranscriptionResult) {
        if !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { appleText = result.text }
    }
    public func receiveCloudPartial(_ text: String) { guard !rightRailCancelled else { return }; cloudText = text }
    public func applePreview() -> String { appleText }
    public func cancelRightRail() { rightRailCancelled = true }
    public func transcribe(language: Locale, audio: [Data], appleFinal: String? = nil) async -> HybridRealtimeTranscriptionResult? {
        guard !rightRailCancelled else { return nil }
        do {
            let text = try await runner.run(language: language.identifier, audio: audio)
            return .init(text: text, source: .primaryRealtime)
        } catch {
            if let fallback {
                do { return .init(text: try await fallback.transcribe(audio: audio.reduce(into: Data(), { $0.append($1) }), language: language), source: .batchFallback) } catch { }
            }
            let final = appleFinal ?? appleText
            guard !final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .init(text: final, source: .appleFinal)
        }
    }
}
