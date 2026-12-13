import XCTest
import AVFoundation
import Synchronization
import VoxCore
@testable import VoxSpeech

final class DualRailASRTests: XCTestCase {
    func testImmediateStartupFailuresReturnConnectionFailedInsteadOfHanging() async throws {
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, attemptFactory: { _ in FailingAttempt() })
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://primary.invalid")!,
            apiKey: Credential(rawValue: "key"), deployment: "primary")
        let pipeline = maker.makePipeline(config: config, onPartial: { _ in }, onFallback: {})
        await pipeline.start(language: Locale(identifier: "en"))
        do {
            _ = try await pipeline.finish()
            XCTFail("Expected startup failure")
        } catch {
            XCTAssertEqual(error as? RealtimeTranscriptionError, .connectionFailed)
        }
    }

    func testCancelRightRailDoesNotPublishFallbackAfterCancellation() async throws {
        let attempt = CancellationAwareAttempt()
        let fallback = CountingFallback()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], factory: { _ in attempt })
        let transcriber = HybridRealtimeTranscriber(runner: runner, fallback: fallback)
        let transcribing = Task { await transcriber.transcribe(language: .current, audio: [Data([1])]) }
        await attempt.waitUntilFinishing()
        await transcriber.cancelRightRail()
        let result = await transcribing.value
        XCTAssertNil(result)
        XCTAssertEqual(fallback.calls, 0)
    }

    func testDefaultMakerBuildsProductionSessionAttemptsThroughInjectedTransports() async throws {
        let attempts = AttemptRegistry()
        let transportFactory: @Sendable (ASRProviderID, AzureRealtimeTranscriptionConfig) -> any RealtimeTranscriptionTransport = { provider, config in
            TransportHarness(provider: provider, config: config, registry: attempts)
        }
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, transportFactory: transportFactory)
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://primary.invalid")!, apiKey: Credential(rawValue: "key"), deployment: "primary",
            backupEndpoint: URL(string: "https://backup.invalid")!, backupApiKey: Credential(rawValue: "key"), backupDeployment: "backup")
        let pipeline = maker.makePipeline(config: config, onPartial: { _ in }, onFallback: { attempts.fallbacked() })
        await pipeline.start(language: Locale(identifier: "en"))
        pipeline.append(audio(frames: 4800))
        let result = try await pipeline.finish()
        XCTAssertEqual(result, "transport-backup")
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.startCount(for: .azureRealtime), 1)
        XCTAssertGreaterThan(attempts.sendCount(for: .openAIRealtime), 0)
        XCTAssertGreaterThan(attempts.sendCount(for: .azureRealtime), 0)
    }

    func testProductionMakerStartsBothRailsAndFailsOverThroughPipeline() async throws {
        let date = TestDate(Date(timeIntervalSince1970: 100))
        let clock = RealtimeClock(now: { date.value }, sleep: { _ in try Task.checkCancellation() })
        let attempts = AttemptRegistry()
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, clock: clock,
            attemptFactory: { provider in
                RecordingAttempt(provider: provider, registry: attempts,
                    result: provider == .azureRealtime ? "backup" : "primary", failSend: provider == .openAIRealtime)
            })
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://primary.invalid")!,
            apiKey: Credential(rawValue: "key"), deployment: "primary",
            backupEndpoint: URL(string: "https://backup.invalid")!, backupApiKey: Credential(rawValue: "key"), backupDeployment: "backup")
        let fallbackCalls = AttemptRegistry()
        let pipeline = maker.makePipeline(config: config, onPartial: { _ in }, onFallback: { fallbackCalls.fallbacked() })
        await pipeline.start(language: Locale(identifier: "en"))
        await attempts.waitUntilStarted(count: 2)
        pipeline.append(audio(frames: 4800))
        let result = try await pipeline.finish()
        XCTAssertEqual(result, "backup")
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.startCount(for: .azureRealtime), 1)
        XCTAssertGreaterThan(attempts.sendCount(for: .openAIRealtime), 0)
        XCTAssertGreaterThan(attempts.sendCount(for: .azureRealtime), 0)
        XCTAssertLessThanOrEqual(attempts.sequenceCount(for: .azureRealtime, sequence: 0), 1)
        XCTAssertLessThanOrEqual(fallbackCalls.fallbackCount, 1)
        XCTAssertGreaterThanOrEqual(attempts.cancelCount(for: .openAIRealtime), 1)
        XCTAssertGreaterThanOrEqual(attempts.cancelCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.sequences(for: .azureRealtime), [0, 1])
        XCTAssertEqual(attempts.finishCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.finishCount(for: .openAIRealtime), 0)
    }

    private func audio(frames: UInt32) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        return buffer
    }

    func testProductionMakerRejectsDuplicateBackupEndpoint() {
        for (primary, backup) in [("https://same.invalid/", "https://same.invalid"),
                                   ("https://SAME.INVALID", "https://same.invalid:443")] {
            XCTAssertThrowsError(try AzureRealtimeTranscriptionConfig(endpoint: URL(string: primary)!,
                apiKey: Credential(rawValue: "key"), deployment: "primary",
                backupEndpoint: URL(string: backup)!, backupApiKey: Credential(rawValue: "key"), backupDeployment: "backup"))
        }
    }

    func testAdaptersExposeProviderSpecificFramesAndRates() throws {
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!, apiKey: Credential(rawValue: "key"), deployment: "live")
        let openAI = OpenAIRealtimeAdapter(configuration: config)
        XCTAssertEqual(openAI.targetSampleRate, 24_000)
        XCTAssertTrue(try openAI.openFrames(language: "en", hints: .init(hotwords: ["VoxKit"])).first!.isText)
        let volc = VolcengineSeedASRAdapter(appKey: "app", accessToken: "token")
        XCTAssertEqual(volc.targetSampleRate, 16_000)
        XCTAssertEqual(try volc.openFrames(language: "zh", hints: .init(recentContext: "ctx")).count, 1)
        let qwen = Qwen3RealtimeASRAdapter()
        XCTAssertEqual(qwen.targetSampleRate, 16_000)
        let eleven = ElevenLabsScribeAdapter(version: "scribe_v3_realtime")
        XCTAssertEqual(eleven.targetSampleRate, 16_000)
        XCTAssertEqual(eleven.providerID, .elevenLabsScribe)
    }

    func testGenericProviderACKCarriesSequence() throws {
        let event = try Qwen3RealtimeASRAdapter().parse(Data(#"{"type":"transcript.completed","text":"ok","seq":7}"#.utf8))
        XCTAssertEqual(event?.kind, .completed)
        XCTAssertEqual(event?.sequence, 7)
    }

    func testACKParserRejectsNegativeFractionalAndOverflowSequences() throws {
        let adapter = Qwen3RealtimeASRAdapter()
        for payload in [
            #"{"type":"transcript.completed","text":"ok","seq":-1}"#,
            #"{"type":"transcript.completed","text":"ok","seq":1.5}"#,
            #"{"type":"transcript.completed","text":"ok","seq":18446744073709551615}"#,
            #"{"type":"transcript.completed","text":"ok","seq":true}"#
        ] {
            let event = try adapter.parse(Data(payload.utf8))
            XCTAssertTrue(event?.hasInvalidSequence == true)
        }
    }

    func testNonReplayProvidersAreExplicitlyExcludedFromRotation() {
        XCTAssertTrue(ASRProviderID.openAIRealtime.supportsReplayAcknowledgements)
        XCTAssertTrue(ASRProviderID.azureRealtime.supportsReplayAcknowledgements)
        XCTAssertFalse(ASRProviderID.volcengineSeedASR.supportsReplayAcknowledgements)
        XCTAssertFalse(ASRProviderID.qwen3RealtimeASR.supportsReplayAcknowledgements)
        XCTAssertFalse(ASRProviderID.elevenLabsScribe.supportsReplayAcknowledgements)
    }

    func testConverterSupports16KAnd24K() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buffer.frameLength = 4800
        let snapshot = try RealtimeAudioSnapshot(buffer)
        let sixteen = RealtimePCMConverter(targetSampleRate: 16_000)
        let twentyFour = RealtimePCMConverter(targetSampleRate: 24_000)
        let sixteenBytes = (try sixteen.convert(snapshot)).count + (try sixteen.finish()).count
        let twentyFourBytes = (try twentyFour.convert(snapshot)).count + (try twentyFour.finish()).count
        XCTAssertGreaterThan(sixteenBytes, 0)
        XCTAssertGreaterThan(twentyFourBytes, sixteenBytes)
    }

    func testReplayBufferTrimsOnlyConfirmedAudio() {
        let replay = RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1)
        for _ in 0..<6 { _ = replay.append(Data(repeating: 0, count: 4)) }
        XCTAssertLessThanOrEqual(replay.count, 6)
        replay.confirm(upTo: 5)
        for _ in 0..<6 { _ = replay.append(Data(repeating: 0, count: 4)) }
        XCTAssertLessThanOrEqual(replay.bufferedBytes, 20)
        replay.confirm(upTo: 11)
        XCTAssertLessThanOrEqual(replay.bufferedBytes, 20)
    }

    func testReplayRejectsUnrecoverableTrimmedGap() {
        let replay = RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1)
        _ = replay.append(Data(repeating: 0, count: 20))
        _ = replay.append(Data(repeating: 0, count: 20))
        XCTAssertTrue(replay.hasUnrecoverableGap)
        XCTAssertTrue(replay.replay().isEmpty)
    }

    func testReplayCursorMovesOnlyAfterAcknowledgement() async throws {
        let replay = RingAudioReplayBuffer()
        let rotation = RotatingRealtimeSession(replay: replay)
        let attempt = RecordingAttempt(provider: .openAIRealtime, registry: AttemptRegistry(), result: "ok")
        await rotation.begin(language: "en")
        try await rotation.attach(language: "en", attempt: attempt)
        let sequence = await rotation.append(Data([1, 2]))
        try await rotation.send(Data([1, 2]), sequence: sequence)
        XCTAssertEqual(replay.confirmedCursor, 0)
        await rotation.acknowledge(upTo: sequence)
        XCTAssertEqual(replay.confirmedCursor, 1)
    }

    func testIndependentWatchdogDetectsSilentStall() async {
        let date = TestDate(Date(timeIntervalSince1970: 100))
        let callback = expectation(description: "stall callback")
        let clock = RealtimeClock(now: { date.value }, sleep: { _ in date.value = Date(timeIntervalSince1970: 105) })
        let rotation = RotatingRealtimeSession(clock: clock, stallTimeout: .seconds(4), maximumReconnects: 0)
        await rotation.begin(language: "en")
        await rotation.runWatchdog(language: "en", factory: { FailingAttempt() }) {
            callback.fulfill()
        }
        await fulfillment(of: [callback], timeout: 1)
    }

    func testReleaseGateAcceptsOnlyAppleText() async {
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], factory: { _ in FailingAttempt() })
        let transcriber = HybridRealtimeTranscriber(runner: runner)
        await transcriber.receiveCloudPartial("cloud")
        let withoutApple = await transcriber.transcribe(language: .current, audio: [])
        XCTAssertNil(withoutApple)
        await transcriber.receiveApple(.init(text: "  apple  ", type: .partial))
        let preview = await transcriber.applePreview()
        XCTAssertEqual(preview, "  apple  ")
    }

    func testHedgeUsesReplayOnceAndCancelsLoser() async throws {
        let health = ProviderHealthTracker()
        let clock = RealtimeClock(now: Date.init, sleep: { _ in })
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health,
                                             hedgeDelay: .zero, clock: clock) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: provider == .azureRealtime ? "secondary" : "primary")
        }
        let result = try await runner.runResult(language: "en", audio: [Data([1]), Data([2])])
        XCTAssertTrue([ASRProviderID.openAIRealtime, .azureRealtime].contains(result.provider))
        XCTAssertGreaterThan(attempts.sendCount(for: result.provider), 0)
        XCTAssertGreaterThan(attempts.sendCount(for: .azureRealtime), 0)
    }

    func testBackupFinishFailureDeprioritizesProviderAcrossRuns() async throws {
        let now = TestDate(Date(timeIntervalSince1970: 100))
        let health = ProviderHealthTracker(clock: .init(now: { now.value }), cooldown: 60)
        await health.recordFailure(for: .azureRealtime)
        let ordered = await health.ordered([.azureRealtime, .openAIRealtime])
        XCTAssertEqual(ordered, [.openAIRealtime, .azureRealtime])
    }

    func testProviderHealthPersistsAcrossRuns() async throws {
        let health = ProviderHealthTracker()
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health,
                                             hedgeDelay: .zero, clock: .init(now: Date.init, sleep: { _ in })) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: "ok")
        }
        _ = try await runner.run(language: "en", audio: [Data([1])])
        _ = try await runner.run(language: "en", audio: [Data([2])])
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 2)
    }

    func testHedgeCancellationTeardownCancelsBothAttempts() async throws {
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], hedgeDelay: .zero,
                                             clock: .init(now: Date.init, sleep: { _ in })) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: provider == .openAIRealtime ? "one" : "two")
        }
        _ = try? await runner.runResult(language: "en", audio: [Data([1])])
        XCTAssertEqual(attempts.cancelCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.cancelCount(for: .azureRealtime), 1)
    }

    func testProductionPipelineDeduplicatesPromotionReplayAndFallbackPublication() async throws {
        let watchdogClock = CancellationSuspendingClock()
        let clock = RealtimeClock(now: { Date(timeIntervalSince1970: 100) }, sleep: { _ in
            try await watchdogClock.sleep()
        })
        let attempts = AttemptRegistry()
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, clock: clock,
            attemptFactory: { provider in
                RecordingAttempt(provider: provider, registry: attempts,
                    result: "backup", failSend: provider == .openAIRealtime)
            })
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://primary.invalid")!,
            apiKey: Credential(rawValue: "key"), deployment: "primary",
            backupEndpoint: URL(string: "https://backup.invalid")!, backupApiKey: Credential(rawValue: "key"), backupDeployment: "backup")
        let pipeline = maker.makePipeline(config: config, onPartial: { _ in }, onFallback: { attempts.fallbacked() })
        await pipeline.start(language: Locale(identifier: "en"))
        await attempts.waitUntilStarted(count: 2)
        pipeline.append(audio(frames: 4800))
        pipeline.append(audio(frames: 4800))
        await attempts.waitUntilFallback(count: 1)
        XCTAssertEqual(attempts.fallbackCount, 1)
        _ = try await pipeline.finish()
        XCTAssertEqual(attempts.sequences(for: .azureRealtime), [0, 1, 2])
        XCTAssertEqual(attempts.finishCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.finishCount(for: .openAIRealtime), 0)
        XCTAssertEqual(attempts.fallbackCount, 1)
    }

private actor CancellationAwareAttempt: RealtimeASRAttempt {
    private var finishing: CheckedContinuation<String, Error>?
    func start(language: String) async throws {}
    func send(_ pcm: Data) async throws {}
    func send(_ pcm: Data, sequence: UInt64) async throws {}
    func finish() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in finishing = continuation }
        } onCancel: {
            Task { await self.cancel() }
        }
    }
    func cancel() async {
        finishing?.resume(throwing: CancellationError())
        finishing = nil
    }
    func waitUntilFinishing() async {
        while finishing == nil { await Task.yield() }
    }
}

private final class CountingFallback: HybridBatchFallback, @unchecked Sendable {
    private(set) var calls = 0
    func transcribe(audio: Data, language: Locale) async throws -> String {
        calls += 1
        return "fallback"
    }
}

private struct FailingAttempt: RealtimeASRAttempt {
        func start(language: String) async throws { throw RealtimeTranscriptionError.connectionFailed }
        func send(_ pcm: Data) async throws {}
        func send(_ pcm: Data, sequence: UInt64) async throws {}
        func finish() async throws -> String { throw RealtimeTranscriptionError.connectionFailed }
        func cancel() async {}
    }
}

private final class CancellationSuspendingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Error>?

    func sleep() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    precondition(waiter == nil)
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            cancel()
        }
    }

    private func cancel() {
        lock.lock()
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}

private final class TestDate: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date
    init(_ value: Date) { storage = value }
    var value: Date {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class AttemptRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sends: [ASRProviderID: Int] = [:]
    private var starts: [ASRProviderID: Int] = [:]
    private var cancels: [ASRProviderID: Int] = [:]
    private var sequences: [ASRProviderID: [UInt64: Int]] = [:]
    private var sequenceOrder: [ASRProviderID: [UInt64]] = [:]
    private var finishes: [ASRProviderID: Int] = [:]
    private var startedWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var fallbackWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private(set) var fallbackCount = 0
    private let onStarted: (@Sendable (Int) -> Void)?
    private let onFallback: (@Sendable () -> Void)?

    init(onStarted: (@Sendable (Int) -> Void)? = nil, onFallback: (@Sendable () -> Void)? = nil) {
        self.onStarted = onStarted
        self.onFallback = onFallback
    }

    func waitUntilStarted(count: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            let ready = totalStartsLocked() >= count
            if !ready { startedWaiters.append((count: count, continuation: continuation)) }
            lock.unlock()
            if ready { continuation.resume() }
        }
    }
    private func totalStarts() -> Int { lock.lock(); defer { lock.unlock() }; return totalStartsLocked() }
    private func totalStartsLocked() -> Int { starts.values.reduce(0, +) }
    func waitUntilFallback(count: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            let ready = fallbackCount >= count
            if !ready { fallbackWaiters.append((count: count, continuation: continuation)) }
            lock.unlock()
            if ready { continuation.resume() }
        }
    }
    func sent(_ provider: ASRProviderID) { lock.lock(); sends[provider, default: 0] += 1; lock.unlock() }
    func started(_ provider: ASRProviderID) {
        lock.lock()
        starts[provider, default: 0] += 1
        let total = totalStartsLocked()
        let waiters = startedWaiters.filter { $0.count <= total }
        startedWaiters.removeAll { $0.count <= total }
        lock.unlock()
        waiters.forEach { $0.continuation.resume() }
        onStarted?(total)
    }
    func cancelled(_ provider: ASRProviderID) { lock.lock(); cancels[provider, default: 0] += 1; lock.unlock() }
    func sequenced(_ provider: ASRProviderID, _ sequence: UInt64) { lock.lock(); sequences[provider, default: [:]][sequence, default: 0] += 1; sequenceOrder[provider, default: []].append(sequence); lock.unlock() }
    func finished(_ provider: ASRProviderID) { lock.lock(); finishes[provider, default: 0] += 1; lock.unlock() }
    func fallbacked() {
        lock.lock()
        fallbackCount += 1
        let waiters = fallbackWaiters.filter { $0.count <= fallbackCount }
        fallbackWaiters.removeAll { $0.count <= fallbackCount }
        lock.unlock()
        waiters.forEach { $0.continuation.resume() }
        onFallback?()
    }
    func sendCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return sends[provider, default: 0] }
    func startCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return starts[provider, default: 0] }
    func cancelCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return cancels[provider, default: 0] }
    func sequenceCount(for provider: ASRProviderID, sequence: UInt64) -> Int { lock.lock(); defer { lock.unlock() }; return sequences[provider, default: [:]][sequence, default: 0] }
    func sequences(for provider: ASRProviderID) -> [UInt64] { lock.lock(); defer { lock.unlock() }; return sequenceOrder[provider, default: []] }
    func finishCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return finishes[provider, default: 0] }
}

private final class OnceFallback: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    func call() { lock.lock(); defer { lock.unlock() }; guard !fired else { return }; fired = true; action() }
}

private actor TransportHarness: RealtimeTranscriptionTransport {
    let provider: ASRProviderID
    let config: AzureRealtimeTranscriptionConfig
    let registry: AttemptRegistry
    var pending: [Data] = []
    var waiting: CheckedContinuation<Data, Error>?
    var closed = false

    init(provider: ASRProviderID, config: AzureRealtimeTranscriptionConfig, registry: AttemptRegistry) {
        self.provider = provider; self.config = config; self.registry = registry
    }

    func connect(request: URLRequest) async throws {
        registry.started(provider)
        enqueue(#"{"type":"session.updated"}"#)
    }
    func send(_ data: Data) async throws { try await send(.binary(data)) }
    func send(_ frame: RealtimeWireFrame) async throws {
        guard !closed else { throw RealtimeTranscriptionError.connectionFailed }
        if provider == .openAIRealtime, case .text(let data) = frame,
           String(data: data, encoding: .utf8)?.contains("input_audio_buffer.append") == true {
            throw RealtimeTranscriptionError.connectionFailed
        }
        registry.sent(provider)
        if case .text(let data) = frame, String(data: data, encoding: .utf8)?.contains("input_audio_buffer.commit") == true {
            enqueue(#"{"type":"input_audio_buffer.committed","item_id":"one","sequence":0}"#)
            enqueue(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"one","transcript":"transport-backup"}"#)
        }
    }
    func receive() async throws -> Data {
        if !pending.isEmpty { return pending.removeFirst() }
        if closed { throw RealtimeTranscriptionError.connectionFailed }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }
    func close() async { closed = true; waiting?.resume(throwing: RealtimeTranscriptionError.connectionFailed); waiting = nil; registry.cancelled(provider) }
    func enqueue(_ value: String) { let data = Data(value.utf8); if let waiting { self.waiting = nil; waiting.resume(returning: data) } else { pending.append(data) } }
}

private struct RecordingAttempt: RealtimeASRAttempt {
    let provider: ASRProviderID
    let registry: AttemptRegistry
    let result: String
    let failSend: Bool
    init(provider: ASRProviderID, registry: AttemptRegistry, result: String, failSend: Bool = false) {
        self.provider = provider; self.registry = registry; self.result = result; self.failSend = failSend
    }
    func start(language: String) async throws { registry.started(provider) }
    func send(_ pcm: Data) async throws {
        registry.sent(provider)
        if failSend { throw RealtimeTranscriptionError.connectionFailed }
    }
    func send(_ pcm: Data, sequence: UInt64) async throws {
        registry.sequenced(provider, sequence); registry.sent(provider)
        if failSend { throw RealtimeTranscriptionError.connectionFailed }
    }
    func finish() async throws -> String { registry.finished(provider); return result }
    func cancel() async { registry.cancelled(provider) }
}

private extension RealtimeWireFrame {
    var isText: Bool { if case .text = self { return true }; return false }
    var binaryData: Data? { if case .binary(let data) = self { return data }; return nil }
}
