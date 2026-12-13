import Foundation
import AVFoundation
import VoxCore

public struct ReplayAudioChunk: Sendable, Equatable {
    public let sequence: UInt64
    public let pcm: Data
    public init(sequence: UInt64, pcm: Data) { self.sequence = sequence; self.pcm = pcm }
}

/// Bounded PCM replay for reconnects. Confirmed audio is retained until explicitly acknowledged.
public final class RingAudioReplayBuffer: @unchecked Sendable { // Sendable: all mutable replay state is protected by lock.
    private struct State {
        var chunks: [ReplayAudioChunk] = []
        var next: UInt64 = 0
        var confirmed: UInt64 = 0
        var confirmedByConsumer: [String: UInt64] = [:]
        var hasGap = false
    }
    private let lock = NSLock()
    private var state = State()
    private let maximumBytes: Int
    private let bytesPerSecond: Int

    public init(seconds: TimeInterval = 60, sampleRate: Int = 24_000, channels: Int = 1) {
        bytesPerSecond = sampleRate * channels * 2
        maximumBytes = max(1, Int(seconds * Double(bytesPerSecond)))
    }

    @discardableResult
    public func append(_ pcm: Data) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let chunk = ReplayAudioChunk(sequence: state.next, pcm: pcm.prefix(maximumBytes))
        state.next += 1
        state.chunks.append(chunk)
        trim()
        return chunk.sequence
    }

    @discardableResult
    public func confirm(upTo sequence: UInt64) -> Bool {
        confirm(upTo: sequence, consumer: "default")
    }

    @discardableResult
    public func confirm(upTo sequence: UInt64, consumer: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard sequence < state.next, sequence < UInt64.max else { return false }
        let cursor = max(state.confirmedByConsumer[consumer, default: 0], sequence + 1)
        state.confirmedByConsumer[consumer] = cursor
        state.confirmed = state.confirmedByConsumer.values.min() ?? cursor
        trim()
        return true
    }

    /// Marks every currently buffered chunk as committed by the active provider.
    /// Callers use this only after a provider has returned a committed final result.
    public func confirmThroughLatest() {
        confirmThroughLatest(consumer: "default")
    }

    public func confirmThroughLatest(consumer: String) {
        lock.lock(); defer { lock.unlock() }
        guard state.next > 0 else { return }
        state.confirmedByConsumer[consumer] = max(state.confirmedByConsumer[consumer, default: 0], state.next)
        state.confirmed = state.confirmedByConsumer.values.min() ?? state.next
        trim()
    }

    public func contains(sequence: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return state.chunks.contains { $0.sequence == sequence }
    }

    public var latestSequence: UInt64? {
        lock.lock(); defer { lock.unlock() }
        return state.next == 0 ? nil : state.next - 1
    }

    public func replay(from sequence: UInt64? = nil) -> [ReplayAudioChunk] {
        replay(from: sequence, consumer: "default")
    }

    public func replay(from sequence: UInt64? = nil, consumer: String) -> [ReplayAudioChunk] {
        lock.lock(); defer { lock.unlock() }
        let start = sequence ?? state.confirmedByConsumer[consumer, default: 0]
        guard !state.hasGap else { return [] }
        if start < state.next, state.chunks.first?.sequence != nil, state.chunks.first!.sequence > start {
            return []
        }
        return state.chunks.filter { $0.sequence >= start }
    }

    public var hasUnrecoverableGap: Bool { lock.lock(); defer { lock.unlock() }; return state.hasGap }

    /// The next sequence accepted by the right rail. This cursor survives trimming.
    public var confirmedCursor: UInt64 { lock.lock(); defer { lock.unlock() }; return state.confirmed }

    /// The next sequence accepted by one consumer. Consumers must not share an
    /// acknowledgement cursor: a delayed backup still needs its own prefix.
    public func confirmedCursor(consumer: String) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return state.confirmedByConsumer[consumer, default: 0]
    }

    public var count: Int { lock.lock(); defer { lock.unlock() }; return state.chunks.count }
    public var bufferedBytes: Int { lock.lock(); defer { lock.unlock() }; return state.chunks.reduce(0) { $0 + $1.pcm.count } }

    private func trim() {
        var bytes = state.chunks.reduce(0) { $0 + $1.pcm.count }
        while bytes > maximumBytes, let first = state.chunks.first {
            state.chunks.removeFirst()
            bytes -= first.pcm.count
            if first.sequence >= state.confirmed { state.hasGap = true }
        }
    }
}

public struct RealtimeClock: Sendable {
    package let now: @Sendable () -> Date
    package let sleep: @Sendable (Duration) async throws -> Void
    public init() {
        self.now = Date.init
        self.sleep = { try await Task.sleep(for: $0) }
    }
    package init(now: @escaping @Sendable () -> Date,
                 sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.now = now; self.sleep = sleep
    }
}

public protocol RealtimeASRAttempt: Sendable {
    func start(language: String) async throws
    func send(_ pcm: Data) async throws
    func send(_ pcm: Data, sequence: UInt64) async throws
    func finish() async throws -> String
    func cancel() async
}

public extension RealtimeASRAttempt {
    func send(_ pcm: Data, sequence: UInt64) async throws { try await send(pcm) }
}

public struct HedgedRealtimeASRRunner: Sendable {
    package typealias AttemptFactory = @Sendable (ASRProviderID) -> any RealtimeASRAttempt
    private let health: ProviderHealthTracker
    private let chain: [ASRProviderID]
    private let factory: AttemptFactory
    private let clock: RealtimeClock
    private let replay: RingAudioReplayBuffer
    private let rotation: RotatingRealtimeSession?
    public let hedgeDelay: Duration

    package init(chain: [ASRProviderID], health: ProviderHealthTracker = ProviderHealthTracker(),
                 hedgeDelay: Duration = .milliseconds(1500), clock: RealtimeClock = .init(),
                 replay: RingAudioReplayBuffer = RingAudioReplayBuffer(),
                 rotation: RotatingRealtimeSession? = nil,
                 factory: @escaping AttemptFactory) {
        self.chain = chain; self.health = health; self.hedgeDelay = hedgeDelay; self.clock = clock
        self.replay = replay; self.rotation = rotation; self.factory = factory
    }

    public func run(language: String, audio: [Data]) async throws -> String {
        try await runResult(language: language, audio: audio).text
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
    private var lastRecognitionAt: Date?
    private var lastRecognitionAtByConsumer: [String: Date] = [:]
    private var reconnects = 0
    private var active: (any RealtimeASRAttempt)?
    private var activeConsumer = "default"
    private var language = ""
    private var stallDetectionEnabled = true
    private struct PendingSend {
        let pcm: Data
        let sequence: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }
    private var reconnecting = false
    private var pendingSends: [PendingSend] = []
    private var inFlightSends = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelled = false

    public init(replay: RingAudioReplayBuffer = RingAudioReplayBuffer(seconds: 165), clock: RealtimeClock = .init(),
                softRotation: Duration = .seconds(150), hardRotation: Duration = .seconds(165),
                stallTimeout: Duration = .seconds(4), maximumReconnects: Int = 3) {
        self.replay = replay; self.clock = clock; self.softRotation = softRotation; self.hardRotation = hardRotation
        self.stallTimeout = stallTimeout; self.maximumReconnects = maximumReconnects
    }

    public func begin(language: String = "", stallDetectionEnabled: Bool = true) { let now = clock.now(); startedAt = now; lastRecognitionAt = now; lastRecognitionAtByConsumer.removeAll(); self.stallDetectionEnabled = stallDetectionEnabled; reconnects = 0; reconnecting = false; cancelled = false; self.language = language }
    @discardableResult
    public func append(_ pcm: Data) -> UInt64 {
        replay.append(pcm)
    }

    public func send(_ pcm: Data) async throws {
        let sequence = append(pcm)
        try await send(pcm, sequence: sequence)
    }

    public func send(_ pcm: Data, sequence: UInt64) async throws {
        try await send(pcm, sequence: sequence, consumer: "default")
    }

    public func send(_ pcm: Data, sequence: UInt64, consumer: String) async throws {
        guard !cancelled else { throw RealtimeTranscriptionError.cancelled }
        if reconnecting {
            try await withCheckedThrowingContinuation { continuation in
                pendingSends.append(PendingSend(pcm: pcm, sequence: sequence, continuation: continuation))
            }
            return
        }
        guard !cancelled else { throw RealtimeTranscriptionError.cancelled }
        inFlightSends += 1
        defer {
            inFlightSends -= 1
            if inFlightSends == 0 {
                let waiters = drainWaiters
                drainWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        try await active?.send(pcm, sequence: sequence)
    }

    private func drainInFlightSends() async {
        guard inFlightSends > 0 else { return }
        await withCheckedContinuation { continuation in
            drainWaiters.append(continuation)
        }
    }

    public func markRecognitionProgress() {
        let now = clock.now()
        lastRecognitionAt = now
        lastRecognitionAtByConsumer[activeConsumer] = now
    }

    public func markRecognitionProgress(consumer: String) {
        let now = clock.now()
        lastRecognitionAtByConsumer[consumer] = now
        if consumer == activeConsumer { lastRecognitionAt = now }
    }

    package func sendWithMaintenance(_ pcm: Data, language: String, factory: @Sendable () -> any RealtimeASRAttempt) async throws {
        if shouldHardRotate() || isStalled() {
            try await reconnect(language: language, factory: factory)
        }
        try await send(pcm)
    }
    public func confirm(upTo sequence: UInt64) { replay.confirm(upTo: sequence) }
    public func replayChunks(from sequence: UInt64? = nil) -> [ReplayAudioChunk] { replay.replay(from: sequence) }
    public func shouldSoftRotate() -> Bool { elapsed(since: startedAt) >= softRotation }
    public func shouldHardRotate() -> Bool { elapsed(since: startedAt) >= hardRotation }
    public func isStalled() -> Bool {
        guard stallDetectionEnabled else { return false }
        let progress = lastRecognitionAtByConsumer[activeConsumer] ?? lastRecognitionAt
        return elapsed(since: progress) >= stallTimeout
    }
    public func canReconnect() -> Bool { reconnects < maximumReconnects }
    public func markReconnect() { reconnects += 1 }
    public func resetReconnects() { reconnects = 0 }

    /// Performs the right-rail maintenance action when a hard limit or VAD-only stall is reached.
    package func reconnectIfNeeded(language: String, factory: @Sendable () -> any RealtimeASRAttempt) async throws -> Bool {
        guard shouldHardRotate() || isStalled() else { return false }
        try await reconnect(language: language, factory: factory)
        return true
    }

    package func reconnect(language: String, factory: @Sendable () -> any RealtimeASRAttempt) async throws {
        guard !cancelled, canReconnect(), !replay.hasUnrecoverableGap else { throw RealtimeTranscriptionError.connectionFailed }
        markReconnect()
        let previous = active
        let previousConsumer = activeConsumer
        reconnecting = true
        await drainInFlightSends()
        let bufferedAtHandoff = replay.replay(from: replay.confirmedCursor(consumer: previousConsumer), consumer: previousConsumer)
        await previous?.cancel()
        let replacement = factory()
        do {
            try await replacement.start(language: language)
            for chunk in bufferedAtHandoff {
                try await replacement.send(chunk.pcm, sequence: chunk.sequence)
            }
            guard !cancelled else {
                await replacement.cancel()
                throw RealtimeTranscriptionError.cancelled
            }
            while !pendingSends.isEmpty {
                let pending = pendingSends
                pendingSends.removeAll()
                for item in pending {
                    do {
                        try await replacement.send(item.pcm, sequence: item.sequence)
                        item.continuation.resume()
                    } catch {
                        item.continuation.resume(throwing: error)
                    }
                }
            }
            active = replacement
            activeConsumer = previousConsumer
            reconnecting = false
            let now = clock.now()
            startedAt = now
            lastRecognitionAt = now
        } catch {
            reconnecting = false
            let pending = pendingSends
            pendingSends.removeAll()
            pending.forEach { $0.continuation.resume(throwing: error) }
            await replacement.cancel()
            throw error
        }
    }

    package func runWatchdog(language: String, factory: @Sendable () -> any RealtimeASRAttempt,
                              onStall: @escaping @Sendable () async -> Void) async {
        while !Task.isCancelled {
            do { try await clock.sleep(stallTimeout) } catch { return }
            guard !Task.isCancelled, shouldHardRotate() || isStalled() else { continue }
            if canReconnect() {
                do { try await reconnect(language: language, factory: factory) }
                catch { await onStall(); return }
            } else {
                await onStall()
                return
            }
        }
    }

    public func attach(language: String, attempt: any RealtimeASRAttempt) async throws {
        try await attach(language: language, attempt: attempt, alreadyStarted: false)
    }

    public func attach(language: String, attempt: any RealtimeASRAttempt, alreadyStarted: Bool) async throws {
        try await attach(language: language, attempt: attempt, alreadyStarted: alreadyStarted, consumer: "default")
    }

    public func attach(language: String, attempt: any RealtimeASRAttempt, alreadyStarted: Bool, consumer: String) async throws {
        guard !cancelled else { throw RealtimeTranscriptionError.cancelled }
        if !alreadyStarted { try await attempt.start(language: language) }
        guard !cancelled else { await attempt.cancel(); throw RealtimeTranscriptionError.cancelled }
        active = attempt
        activeConsumer = consumer
        lastRecognitionAt = clock.now()
    }

    @discardableResult
    public func acknowledge(upTo sequence: UInt64) -> Bool {
        acknowledge(upTo: sequence, consumer: activeConsumer)
    }

    @discardableResult
    public func acknowledge(upTo sequence: UInt64, consumer: String) -> Bool {
        replay.confirm(upTo: sequence, consumer: consumer)
    }

    public func finish() async throws -> String {
        // Finalization commits the provider's own stream and does not require
        // replay history; only reconnect/promotion needs a gap-free prefix.
        guard let active else { throw RealtimeTranscriptionError.cancelled }
        let result = try await active.finish()
        replay.confirmThroughLatest(consumer: activeConsumer)
        return result
    }

    public func cancel() async {
        cancelled = true
        reconnecting = false
        let pending = pendingSends
        pendingSends.removeAll()
        pending.forEach { $0.continuation.resume(throwing: RealtimeTranscriptionError.cancelled) }
        await active?.cancel(); active = nil
    }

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

public struct HedgedRealtimeResult: Sendable, Equatable {
    public let provider: ASRProviderID
    public let text: String
    public init(provider: ASRProviderID, text: String) { self.provider = provider; self.text = text }
}

private enum HedgeTaskOutcome: Sendable {
    case success(HedgedRealtimeResult)
    case failure(provider: ASRProviderID)
}

public extension HedgedRealtimeASRRunner {
    func runResult(language: String, audio: [Data]) async throws -> HedgedRealtimeResult {
        let providers = await healthForResult()
        guard let primaryID = providers.first else { throw RealtimeTranscriptionError.connectionFailed }
        let secondaryID = providers.dropFirst().first
        let primary = factoryForResult(primaryID)
        let secondary = secondaryID.map { factoryForResult($0) }
        await rotation?.begin(language: language)
        let winner: HedgedRealtimeResult? = await withTaskGroup(of: HedgeTaskOutcome.self) { group -> HedgedRealtimeResult? in
            if let secondary, let secondaryID {
                group.addTask {
                    do { try await self.clockForResult().sleep(self.hedgeDelay); try Task.checkCancellation() }
                    catch { return .failure(provider: secondaryID) }
                    do { try await secondary.start(language: language) }
                    catch { return .failure(provider: secondaryID) }
                    return await self.runOutcome(secondary, provider: secondaryID, language: language, audio: audio, recordAudio: false, alreadyStarted: true)
                }
            }
            group.addTask {
                do { try await primary.start(language: language) }
                catch { return .failure(provider: primaryID) }
                return await self.runOutcome(primary, provider: primaryID, language: language, audio: audio, recordAudio: true, alreadyStarted: true)
            }
            let expected = secondary == nil ? 1 : 2
            var completed = 0
            while completed < expected, let outcome = await group.next() {
                completed += 1
                switch outcome {
                case .success(let result):
                    group.cancelAll()
                    await primary.cancel()
                    if let secondary { await secondary.cancel() }
                    return result
                case .failure(let provider):
                    await health.recordFailure(for: provider)
                }
            }
            group.cancelAll()
            await primary.cancel()
            if let secondary { await secondary.cancel() }
            return nil
        }
        guard let winner else { throw RealtimeTranscriptionError.connectionFailed }
        return winner
    }

    private func healthForResult() async -> [ASRProviderID] { await health.ordered(chain) }
    private func factoryForResult(_ id: ASRProviderID) -> any RealtimeASRAttempt { factory(id) }
    private func clockForResult() -> RealtimeClock { clock }
    private func replayForResult() -> [Data] { replay.replay(from: replay.confirmedCursor).map(\.pcm) }
    private func runOutcome(_ attempt: any RealtimeASRAttempt, provider: ASRProviderID, language: String, audio: [Data], recordAudio: Bool, alreadyStarted: Bool = false) async -> HedgeTaskOutcome {
        do { return .success(try await executeResult(attempt, provider: provider, language: language, audio: audio, recordAudio: recordAudio, alreadyStarted: alreadyStarted)) }
        catch { return .failure(provider: provider) }
    }

    private func executeResult(_ attempt: any RealtimeASRAttempt, provider: ASRProviderID, language: String, audio: [Data], recordAudio: Bool = true, alreadyStarted: Bool = false) async throws -> HedgedRealtimeResult {
        if !alreadyStarted { try await attempt.start(language: language) }
        for pcm in audio {
            if recordAudio, rotation == nil { _ = replay.append(pcm) }
            try await attempt.send(pcm)
        }
        await Task.yield()
        let result = try await attempt.finish()
        if rotation == nil { replay.confirmThroughLatest() }
        await health.recordSuccess(for: provider)
        return .init(provider: provider, text: result)
    }
}

public actor HybridRealtimeTranscriber {
    private let runner: HedgedRealtimeASRRunner
    private let fallback: (any HybridBatchFallback)?
    private var appleText = ""
    private var cloudText = ""
    private var rightRailCancelled = false
    private var inFlight: Task<HybridRealtimeTranscriptionResult?, Never>?

    public init(runner: HedgedRealtimeASRRunner, fallback: (any HybridBatchFallback)? = nil) {
        self.runner = runner; self.fallback = fallback
    }

    public func receiveApple(_ result: TranscriptionResult) {
        if !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { appleText = result.text }
    }
    public func receiveCloudPartial(_ text: String) { guard !rightRailCancelled else { return }; cloudText = text }
    public func applePreview() -> String { appleText }
    public func cancelRightRail() {
        rightRailCancelled = true
        inFlight?.cancel(); inFlight = nil
    }
    public func transcribe(language: Locale, audio: [Data]) async -> HybridRealtimeTranscriptionResult? {
        guard !rightRailCancelled else { return nil }
        let task = Task { [runner, fallback, appleText] () -> HybridRealtimeTranscriptionResult? in
            do {
                let result = try await runner.runResult(language: language.identifier, audio: audio)
                let source: HybridRealtimeTranscriptionResult.Source = result.provider == .openAIRealtime ? .primaryRealtime : .secondaryRealtime
                return .init(text: result.text, source: source)
            } catch is CancellationError { return nil }
            catch {
                guard !Task.isCancelled else { return nil }
                if let fallback {
                    do { return .init(text: try await fallback.transcribe(audio: audio.reduce(into: Data(), { $0.append($1) }), language: language), source: .batchFallback) } catch { }
                }
                guard !Task.isCancelled, !appleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return .init(text: appleText, source: .appleFinal)
            }
        }
        inFlight = task
        let result = await task.value
        inFlight = nil
        guard !rightRailCancelled else { return nil }
        return result
    }
}
