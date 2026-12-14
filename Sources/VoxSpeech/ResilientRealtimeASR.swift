import Foundation
import Synchronization
import VoxCore

public struct ReplayAudioChunk: Sendable, Equatable {
    public let sequence: UInt64
    public let pcm: Data
    public init(sequence: UInt64, pcm: Data) { self.sequence = sequence; self.pcm = pcm }
}

/// Retention is independent of acknowledgements. A cursor, not the entire ring, can have a gap.
public final class RingAudioReplayBuffer: Sendable {
    private struct State {
        var chunks: [ReplayAudioChunk] = []
        var next: UInt64 = 0
        var bytes = 0
        var confirmed: [String: UInt64] = [:]
        var oldest: UInt64 { chunks.first?.sequence ?? next }
    }
    private let state = Mutex(State())
    private let maximumBytes: Int

    public init(seconds: TimeInterval = 60, sampleRate: Int = 24_000, channels: Int = 1) {
        // Invalid dimensions retain the minimum window rather than trapping or allocating an unbounded ring.
        let (samples, samplesOverflow) = sampleRate.multipliedReportingOverflow(by: channels)
        let (bytesPerSecond, bytesOverflow) = samples.multipliedReportingOverflow(by: 2)
        guard seconds.isFinite, seconds > 0, sampleRate > 0, channels > 0,
              !samplesOverflow, !bytesOverflow,
              let capacity = Int(exactly: (seconds * Double(bytesPerSecond)).rounded(.down)) else {
            maximumBytes = 1
            return
        }
        maximumBytes = max(1, capacity)
    }

    @discardableResult
    public func append(_ pcm: Data) -> UInt64 {
        state.withLock { s in
            guard !pcm.isEmpty else { return s.next }
            let sequence = s.next
            s.next += 1
            s.chunks.append(.init(sequence: sequence, pcm: pcm))
            s.bytes += pcm.count
            while s.bytes > maximumBytes { s.bytes -= s.chunks.removeFirst().pcm.count }
            return sequence
        }
    }

    public var oldestRetainedSequence: UInt64 { state.withLock { $0.oldest } }
    public var nextSequence: UInt64 { state.withLock { $0.next } }
    public func canResumeFrom(_ requestedCursor: UInt64) -> Bool {
        state.withLock { ($0.oldest...$0.next).contains(requestedCursor) }
    }
    public var hasUnrecoverableGap: Bool { !canResumeFrom(confirmedCursor) }
    public var count: Int { state.withLock { $0.chunks.count } }
    public var bufferedBytes: Int { state.withLock { $0.bytes } }
    public var latestSequence: UInt64? { state.withLock { $0.next == 0 ? nil : $0.next - 1 } }
    public func contains(sequence: UInt64) -> Bool { state.withLock { ($0.oldest..<$0.next).contains(sequence) } }
    public var confirmedCursor: UInt64 { state.withLock { $0.confirmed.values.min() ?? 0 } }
    public func confirmedCursor(consumer: String) -> UInt64 { state.withLock { $0.confirmed[consumer] ?? 0 } }

    @discardableResult
    public func confirm(upTo sequence: UInt64, consumer: String = "default") -> Bool {
        state.withLock { s in
            guard sequence < s.next else { return false }
            s.confirmed[consumer] = max(s.confirmed[consumer] ?? 0, sequence + 1)
            return true
        }
    }

    public func confirmThroughLatest(consumer: String = "default") {
        state.withLock { $0.confirmed[consumer] = $0.next }
    }

    public func replay(from sequence: UInt64? = nil, consumer: String = "default") -> [ReplayAudioChunk] {
        state.withLock { s in
            let cursor = sequence ?? s.confirmed[consumer] ?? 0
            guard (s.oldest...s.next).contains(cursor) else { return [] }
            return Array(s.chunks.dropFirst(Int(cursor - s.oldest)))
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

func isASRCancellation(_ error: Error) -> Bool {
    Task.isCancelled || error is CancellationError || (error as? RealtimeTranscriptionError) == .cancelled
}

/// Single owner of both live slots. A provider can have many successive wire identities.
public actor RotatingRealtimeSession {
    private struct Attempt {
        let attemptID: UUID
        let provider: ASRProviderID
        let transport: any RealtimeASRAttempt
        let startedAt: Date
        var lastProgress: Date
        var retryBudget: Int
        var nextToSend: UInt64 = 0
        var confirmedExclusive: UInt64 = 0
        var liveHealthy = false
    }
    package typealias Factory = @Sendable (ASRProviderID, UUID) -> any RealtimeASRAttempt
    private let clock: RealtimeClock
    private let replay: RingAudioReplayBuffer
    private var health: ProviderHealthTracker?
    private var factory: Factory?
    private var onPartial: @Sendable (String) -> Void = { _ in }
    private var onFallback: (@Sendable () -> Void)?
    private var language = ""
    private var stallDetectionEnabled = true
    private var beganAt: Date?
    private var attempts: [UUID: Attempt] = [:]
    private var active: UUID?
    private var attaching = false
    private var backup: UUID?
    private var starting: Set<UUID> = []
    private var startupWaiter: CheckedContinuation<Void, Never>?
    private var cancelledStarts = 0
    private var children: [Task<Void, Never>] = []
    private var watchdog: Task<Void, Never>?
    private var backupPump: Task<Void, Never>?
    private var teardown: Task<Void, Never>?
    private var finishing = false
    private var pumping = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    public let softRotation: Duration
    public let hardRotation: Duration
    public let stallTimeout: Duration
    public let maximumReconnects: Int

    public init(replay: RingAudioReplayBuffer = RingAudioReplayBuffer(seconds: 165), clock: RealtimeClock = .init(),
                softRotation: Duration = .seconds(150), hardRotation: Duration = .seconds(165),
                stallTimeout: Duration = .seconds(4), maximumReconnects: Int = 3) {
        self.replay = replay; self.clock = clock; self.softRotation = softRotation; self.hardRotation = hardRotation
        self.stallTimeout = stallTimeout; self.maximumReconnects = maximumReconnects
    }

    public func begin(language: String = "", stallDetectionEnabled: Bool = true) {
        beganAt = clock.now()
        self.language = language
        self.stallDetectionEnabled = stallDetectionEnabled
    }

    private func register(_ id: UUID, _ provider: ASRProviderID, _ transport: any RealtimeASRAttempt, budget: Int) {
        let now = clock.now()
        attempts[id] = Attempt(attemptID: id, provider: provider, transport: transport, startedAt: now,
                               lastProgress: now, retryBudget: budget)
    }

    package func start(language: String, providers: [ASRProviderID], health: ProviderHealthTracker,
                       onPartial: @escaping @Sendable (String) -> Void, onFallback: @escaping @Sendable () -> Void,
                       factory: @escaping Factory) async throws {
        try checkLive()
        begin(language: language, stallDetectionEnabled: false)
        self.health = health; self.factory = factory; self.onPartial = onPartial; self.onFallback = onFallback
        let candidates = Array(providers.prefix(2))
        let deferCoolingBackup: Bool
        if candidates.count == 2 {
            let primaryHealthy = await health.isHealthy(candidates[0])
            let backupHealthy = await health.isHealthy(candidates[1])
            deferCoolingBackup = primaryHealthy && !backupHealthy
        } else {
            deferCoolingBackup = false
        }
        try checkLive()
        func launch(_ provider: ASRProviderID) {
            let id = UUID()
            let transport = factory(provider, id)
            register(id, provider, transport, budget: maximumReconnects)
            starting.insert(id)
            children.append(Task {
                do {
                    try Task.checkCancellation()
                    try await transport.start(language: language)
                    await started(id, error: nil)
                } catch { await started(id, error: error) }
            })
        }
        if deferCoolingBackup {
            launch(candidates[0])
            try await waitForCandidate()
            if active == nil {
                launch(candidates[1])
                try await waitForCandidate()
            } else {
                // Keep the backup warm without letting a cooling provider win the active slot.
                launch(candidates[1])
            }
        } else {
            for provider in candidates { launch(provider) }
            try await waitForCandidate()
        }
        guard active != nil else {
            // Only classify cancellation here; promotion must preserve the active attempt's failure.
            if !candidates.isEmpty, cancelledStarts == candidates.count { throw CancellationError() }
            throw RealtimeTranscriptionError.connectionFailed
        }
    }

    private func started(_ id: UUID, error: Error?) async {
        guard teardown == nil, starting.remove(id) != nil, let attempt = attempts[id] else { return }
        if let error {
            attempts[id] = nil
            let cancelled = isASRCancellation(error)
            if cancelled { cancelledStarts += 1 }
            startupWaiter?.resume(); startupWaiter = nil
            await attempt.transport.cancel()
            if !cancelled { await health?.recordFailure(for: attempt.provider) }
            return
        }
        attempts[id]?.liveHealthy = true
        if active == nil {
            active = id
            armWatchdog(id)
        } else {
            backup = id
            scheduleBackup()
        }
        startupWaiter?.resume(); startupWaiter = nil
    }

    private func waitForCandidate() async throws {
        while active == nil && backup == nil && !starting.isEmpty {
            try checkLive()
            await withCheckedContinuation { startupWaiter = $0 }
        }
        try checkLive()
    }

    private func checkLive() throws {
        guard teardown == nil, !Task.isCancelled else { throw CancellationError() }
    }

    // Actor reentrancy alone cannot serialize a transport await. Hand the pump directly to
    // the next caller so reconnect takes its watermark only after any in-flight send drains.
    private func acquire() async {
        if pumping { await withCheckedContinuation { queue.append($0) } }
        else { pumping = true }
    }
    private func release() {
        if queue.isEmpty { pumping = false } else { queue.removeFirst().resume() }
    }

    public func send(_ pcm: Data) async throws {
        await acquire(); defer { release() }
        try checkLive()
        guard !finishing, let id = active else { throw RealtimeTranscriptionError.connectionFailed }
        guard !pcm.isEmpty else { return }
        let sequence = replay.append(pcm)
        scheduleBackup()
        do { try await deliver(.init(sequence: sequence, pcm: pcm), to: id) }
        catch { try await promote(after: error, retiring: id) }
    }

    private func deliver(_ chunk: ReplayAudioChunk, to id: UUID) async throws {
        try checkLive()
        guard let attempt = attempts[id], attempt.liveHealthy, attempt.nextToSend == chunk.sequence else {
            throw RealtimeTranscriptionError.protocolRejected
        }
        try await attempt.transport.send(chunk.pcm, sequence: chunk.sequence)
        try checkLive()
        guard attempts[id] != nil else { throw CancellationError() }
        attempts[id]?.nextToSend += 1
    }

    private func catchUp(_ id: UUID, through watermark: UInt64) async throws {
        guard let cursor = attempts[id]?.nextToSend, replay.canResumeFrom(cursor) else {
            throw RealtimeTranscriptionError.protocolRejected
        }
        for chunk in replay.replay(from: cursor) where chunk.sequence < watermark {
            try await deliver(chunk, to: id)
        }
        guard attempts[id]?.nextToSend == watermark else { throw RealtimeTranscriptionError.protocolRejected }
    }

    // The standby has one cursor and at most one writer. A slow standby never gates a healthy finish.
    private func scheduleBackup() {
        guard let id = backup, backupPump == nil, teardown == nil, !finishing else { return }
        backupPump = Task {
            do {
                while backup == id, attempts[id]?.nextToSend != replay.nextSequence {
                    try await catchUp(id, through: replay.nextSequence)
                }
            } catch {
                if teardown == nil, backup == id, let failed = attempts.removeValue(forKey: id) {
                    backup = nil
                    await failed.transport.cancel()
                    if !isASRCancellation(error) { await health?.recordFailure(for: failed.provider) }
                }
            }
            backupPump = nil
        }
    }

    private func promote(after error: Error, retiring id: UUID, primaryError: Error? = nil) async throws {
        try checkLive()
        let fallbackError = primaryError ?? (isASRCancellation(error) ? RealtimeTranscriptionError.connectionFailed : error)
        guard active == id, let old = attempts.removeValue(forKey: id) else { throw error }
        watchdog?.cancel(); watchdog = nil
        active = nil
        publishFallback()
        await old.transport.cancel()
        await health?.recordFailure(for: old.provider)
        try await waitForCandidate()
        await backupPump?.value
        try checkLive()
        // A late startup may already occupy the vacant active slot. It still owes the prefix.
        guard let candidate = backup ?? active, attempts[candidate]?.liveHealthy == true else {
            try checkLive()
            throw fallbackError
        }
        backup = nil
        active = candidate
        do {
            try await catchUp(candidate, through: replay.nextSequence)
        } catch let catchUpError {
            try checkLive()
            if isASRCancellation(catchUpError) {
                throw fallbackError
            }
            throw catchUpError
        }
        armWatchdog(candidate)
    }

    package func publishFallback() {
        guard teardown == nil, !Task.isCancelled else { return }
        let callback = onFallback; onFallback = nil; callback?()
    }

    public func finish() async throws -> String {
        await acquire(); defer { release() }
        try checkLive()
        guard !finishing else { throw RealtimeTranscriptionError.protocolRejected }
        finishing = true
        watchdog?.cancel()
        var primaryFailure: Error?
        while let id = active, let attempt = attempts[id], attempt.nextToSend == replay.nextSequence {
            do {
                let text = try await attempt.transport.finish()
                try checkLive()
                guard active == id else { throw CancellationError() }
                replay.confirmThroughLatest(consumer: id.uuidString)
                await health?.recordSuccess(for: attempt.provider)
                return text
            } catch {
                if primaryFailure == nil, !isASRCancellation(error) { primaryFailure = error }
                try await promote(after: error, retiring: id, primaryError: primaryFailure)
            }
        }
        throw RealtimeTranscriptionError.connectionFailed
    }

    package var activeAttemptID: UUID? { active }
    package func partial(_ text: String, attemptID: UUID) {
        guard teardown == nil, active == attemptID, attempts[attemptID]?.liveHealthy == true else { return }
        onPartial(text)
    }
    package func progress(attemptID: UUID) {
        guard teardown == nil, attempts[attemptID]?.liveHealthy == true else { return }
        attempts[attemptID]?.lastProgress = clock.now()
    }
    @discardableResult
    package func acknowledge(upTo sequence: UInt64, attemptID: UUID) -> Bool {
        guard teardown == nil, let attempt = attempts[attemptID], attempt.liveHealthy,
              sequence < attempt.nextToSend, sequence >= attempt.confirmedExclusive else { return false }
        attempts[attemptID]?.confirmedExclusive = sequence + 1
        progress(attemptID: attemptID)
        return replay.confirm(upTo: sequence, consumer: attemptID.uuidString)
    }
    @discardableResult
    public func acknowledge(upTo sequence: UInt64) -> Bool {
        guard let active else { return false }
        return acknowledge(upTo: sequence, attemptID: active)
    }

    public func attach(language: String, attempt: any RealtimeASRAttempt, alreadyStarted: Bool = false,
                       consumer: String = "default") async throws {
        try checkLive()
        guard active == nil, !attaching, !finishing else { throw RealtimeTranscriptionError.protocolRejected }
        attaching = true
        defer { attaching = false }
        let id = UUID()
        register(id, ASRProviderID(consumer), attempt, budget: maximumReconnects)
        do {
            if !alreadyStarted { try await attempt.start(language: language) }
            try checkLive()
            guard active == nil, !finishing else { throw RealtimeTranscriptionError.protocolRejected }
            attempts[id]?.liveHealthy = true
            active = id
        } catch {
            // Once teardown starts, it owns cancellation of all registered attempts.
            if teardown == nil, attempts.removeValue(forKey: id) != nil { await attempt.cancel() }
            throw error
        }
    }

    private var current: Attempt? { active.flatMap { attempts[$0] } }
    public func shouldSoftRotate() -> Bool { elapsed(since: current?.startedAt ?? beganAt) >= softRotation }
    public func shouldHardRotate() -> Bool { elapsed(since: current?.startedAt ?? beganAt) >= hardRotation }
    public func isStalled() -> Bool { stallDetectionEnabled && elapsed(since: current?.lastProgress ?? beganAt) >= stallTimeout }
    public func canReconnect() -> Bool { (current?.retryBudget ?? maximumReconnects) > 0 && replay.canResumeFrom(0) }
    private func elapsed(since date: Date?) -> Duration {
        guard let date else { return .zero }
        return .milliseconds(Int(clock.now().timeIntervalSince(date) * 1000))
    }

    package func reconnect(language: String, factory: @Sendable () -> any RealtimeASRAttempt) async throws {
        await acquire(); defer { release() }
        try await replace(language: language, factory: { _ in factory() })
    }

    private func replace(language: String, factory: @Sendable (UUID) -> any RealtimeASRAttempt) async throws {
        try checkLive()
        guard !finishing, let old = current, canReconnect() else { throw RealtimeTranscriptionError.connectionFailed }
        let watermark = replay.nextSequence
        let id = UUID()
        let replacement = factory(id)
        register(id, old.provider, replacement, budget: old.retryBudget - 1)
        attempts[old.attemptID]?.retryBudget -= 1
        do {
            try await replacement.start(language: language)
            try checkLive()
            attempts[id]?.liveHealthy = true
            // No resume token exists on these protocols. An ACK never transfers to a new socket.
            try await catchUp(id, through: watermark)
            try checkLive()
            active = id
            attempts[old.attemptID] = nil
            armWatchdog(id)
            await old.transport.cancel()
        } catch {
            if attempts.removeValue(forKey: id) != nil { await replacement.cancel() }
            throw error
        }
    }

    private func armWatchdog(_ id: UUID) {
        guard !finishing, teardown == nil, let factory, let provider = attempts[id]?.provider else { return }
        watchdog?.cancel()
        let task = Task {
            while !Task.isCancelled, active == id {
                do { try await clock.sleep(stallDetectionEnabled ? stallTimeout : hardRotation) } catch { return }
                guard !Task.isCancelled, active == id, !finishing else { return }
                // Finish-only streams can remain silent indefinitely. Never discard a healthy
                // socket when the retained window no longer covers a fresh connection.
                guard isStalled() || (shouldHardRotate() && canReconnect()) else { continue }
                await acquire(); defer { release() }
                guard !Task.isCancelled, active == id, !finishing else { return }
                do { try await replace(language: language, factory: { factory(provider, $0) }) }
                catch { if !canReconnect() { return } }
            }
        }
        watchdog = task
        children.append(task)
    }

    package func runWatchdog(language: String, factory: @Sendable () -> any RealtimeASRAttempt,
                             onStall: @escaping @Sendable () async -> Void) async {
        while !Task.isCancelled, teardown == nil {
            do { try await clock.sleep(stallTimeout) } catch { return }
            guard isStalled() || (shouldHardRotate() && canReconnect()) else { continue }
            do { try await reconnect(language: language, factory: factory) }
            catch { if !isASRCancellation(error) { await onStall() }; return }
        }
    }

    public func cancel() async {
        if let teardown { await teardown.value; return }
        let tasks = children + [backupPump].compactMap { $0 }
        let transports = attempts.values.map(\.transport)
        let cleanup = Task {
            tasks.forEach { $0.cancel() }
            await withTaskGroup(of: Void.self) { group in
                for transport in transports { group.addTask { await transport.cancel() } }
            }
            startupWaiter?.resume(); startupWaiter = nil
            queue.forEach { $0.resume() }; queue.removeAll()
            for task in tasks { await task.value }
            attempts.removeAll(); starting.removeAll(); children.removeAll()
            active = nil; backup = nil; backupPump = nil; watchdog = nil; factory = nil; onFallback = nil
        }
        teardown = cleanup
        await cleanup.value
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

private actor HedgeCleanup {
    private var closing: Task<Void, Never>?
    func close(_ attempts: [any RealtimeASRAttempt]) async {
        if let closing { await closing.value; return }
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                for attempt in attempts { group.addTask { await attempt.cancel() } }
            }
        }
        closing = task
        await task.value
    }
}

public struct HedgedRealtimeASRRunner: Sendable {
    package typealias AttemptFactory = @Sendable (ASRProviderID) -> any RealtimeASRAttempt
    private let health: ProviderHealthTracker
    private let chain: [ASRProviderID]
    private let factory: AttemptFactory
    private let clock: RealtimeClock
    private let replay: RingAudioReplayBuffer
    public let hedgeDelay: Duration

    package init(chain: [ASRProviderID], health: ProviderHealthTracker = ProviderHealthTracker(),
                 hedgeDelay: Duration = .milliseconds(1500), clock: RealtimeClock = .init(),
                 replay: RingAudioReplayBuffer = RingAudioReplayBuffer(), factory: @escaping AttemptFactory) {
        self.chain = chain; self.health = health; self.hedgeDelay = hedgeDelay; self.clock = clock
        self.replay = replay; self.factory = factory
    }

    public func run(language: String, audio: [Data]) async throws -> String {
        try await runResult(language: language, audio: audio).text
    }

    public func runResult(language: String, audio: [Data]) async throws -> HedgedRealtimeResult {
        let providers = Array(await health.ordered(chain).prefix(2))
        try Task.checkCancellation()
        let attempts = providers.map(factory)
        let cleanup = HedgeCleanup()
        let nonEmptyAudio = audio.filter { !$0.isEmpty }
        for pcm in nonEmptyAudio { replay.append(pcm) }
        enum Outcome: Sendable { case win(HedgedRealtimeResult), cancelled, failed }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Outcome.self) { group in
                for (index, provider) in providers.enumerated() {
                    let attempt = attempts[index]
                    group.addTask {
                        do {
                            if index > 0, hedgeDelay > .zero { try await clock.sleep(hedgeDelay) }
                            try Task.checkCancellation()
                            try await attempt.start(language: language)
                            for (sequence, pcm) in nonEmptyAudio.enumerated() {
                                try Task.checkCancellation()
                                try await attempt.send(pcm, sequence: UInt64(sequence))
                            }
                            try Task.checkCancellation()
                            let finished = try await attempt.finish()
                            guard !finished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                throw RealtimeTranscriptionError.emptyTranscript
                            }
                            return .win(.init(provider: provider, text: finished))
                        } catch {
                            if Task.isCancelled { throw CancellationError() }
                            await health.recordFailure(for: provider)
                            return isASRCancellation(error) ? .cancelled : .failed
                        }
                    }
                }
                do {
                    var sawCancellation = false
                    var sawNonCancellationFailure = false
                    while let outcome = try await group.next() {
                        switch outcome {
                        case .win(let winner):
                            group.cancelAll()
                            await cleanup.close(attempts)
                            try Task.checkCancellation()
                            replay.confirmThroughLatest()
                            await health.recordSuccess(for: winner.provider)
                            return winner
                        case .cancelled:
                            sawCancellation = true
                        case .failed:
                            sawNonCancellationFailure = true
                        }
                    }
                    if sawCancellation && !sawNonCancellationFailure { throw CancellationError() }
                    throw RealtimeTranscriptionError.connectionFailed
                } catch {
                    group.cancelAll()
                    await cleanup.close(attempts)
                    if isASRCancellation(error) { throw CancellationError() }
                    throw error
                }
            }
        } onCancel: { Task { await cleanup.close(attempts) } }
    }
}

public actor HybridRealtimeTranscriber {
    private struct SessionState {
        var appleText = ""
        var cloudText = ""
        var cancelled = false
        var inFlight: Task<HybridRealtimeTranscriptionResult?, Never>?
        var hasRecognizedSpeech: Bool { !appleText.isEmpty }
    }

    private let runner: HedgedRealtimeASRRunner
    private let fallback: (any HybridBatchFallback)?
    private var activeSessionID: UUID?
    private var sessions: [UUID: SessionState] = [:]

    public init(runner: HedgedRealtimeASRRunner, fallback: (any HybridBatchFallback)? = nil) {
        self.runner = runner; self.fallback = fallback
    }

    @discardableResult
    public func beginRecording() -> UUID {
        if let priorID = activeSessionID {
            sessions[priorID]?.cancelled = true
            sessions[priorID]?.inFlight?.cancel()
            sessions.removeValue(forKey: priorID)
        }
        let id = UUID()
        activeSessionID = id
        sessions[id] = SessionState()
        return id
    }

    public func receiveApple(_ result: TranscriptionResult, sessionID: UUID) {
        guard activeSessionID == sessionID,
              var session = sessions[sessionID],
              !session.cancelled,
              session.inFlight == nil else { return }
        if !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            session.appleText = result.text
            sessions[sessionID] = session
        }
    }

    public func receiveCloudPartial(_ text: String, sessionID: UUID) {
        guard activeSessionID == sessionID,
              var session = sessions[sessionID],
              !session.cancelled,
              session.inFlight == nil else { return }
        session.cloudText = text
        sessions[sessionID] = session
    }

    public func applePreview(sessionID: UUID) -> String {
        guard activeSessionID == sessionID else { return "" }
        return sessions[sessionID]?.appleText ?? ""
    }

    public func cancelRightRail(sessionID: UUID) async {
        guard activeSessionID == sessionID else { return }
        let task = sessions[sessionID]?.inFlight
        sessions[sessionID]?.cancelled = true
        sessions[sessionID]?.appleText = ""
        sessions[sessionID]?.cloudText = ""
        activeSessionID = nil
        task?.cancel()
        _ = await task?.value
        sessions.removeValue(forKey: sessionID)
    }

    public func transcribe(language: Locale, audio: [Data], sessionID: UUID) async -> HybridRealtimeTranscriptionResult? {
        guard activeSessionID == sessionID,
              var session = sessions[sessionID],
              session.hasRecognizedSpeech,
              !session.cancelled,
              !Task.isCancelled,
              session.inFlight == nil else { return nil }
        let capturedApple = session.appleText
        session.appleText = ""
        session.cloudText = ""
        let task = Task { [runner, fallback, capturedApple] () -> HybridRealtimeTranscriptionResult? in
            do {
                let result = try await runner.runResult(language: language.identifier, audio: audio)
                let source: HybridRealtimeTranscriptionResult.Source = result.provider == .openAIRealtime ? .primaryRealtime : .secondaryRealtime
                return .init(text: result.text, source: source)
            } catch {
                guard !isASRCancellation(error) else { return nil }
                if let fallback {
                    do {
                        let text = try await fallback.transcribe(audio: audio.reduce(into: Data(), { $0.append($1) }), language: language)
                        try Task.checkCancellation()
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            return .init(text: text, source: .batchFallback)
                        }
                    } catch { if isASRCancellation(error) { return nil } }
                }
                guard !Task.isCancelled else { return nil }
                return .init(text: capturedApple, source: .appleFinal)
            }
        }
        session.inFlight = task
        sessions[sessionID] = session
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        let stillOwner = activeSessionID == sessionID && sessions[sessionID]?.cancelled == false
        sessions.removeValue(forKey: sessionID)
        if activeSessionID == sessionID { activeSessionID = nil }
        guard stillOwner, !Task.isCancelled else { return nil }
        return result
    }
}
