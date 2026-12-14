import AVFoundation
import Foundation
import Synchronization
import XCTest
import VoxCore
@testable import VoxSpeech

/// Sticky barrier: no missed wakeups, no polling. A blocked wire can deliberately require close().
actor RailBarrier {
    private var result: Result<Void, Error>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    func open() { resolve(.success(())) }
    func close() { resolve(.failure(CancellationError())) }
    private func resolve(_ value: Result<Void, Error>) {
        guard result == nil else { return }
        result = value
        waiters.values.forEach { $0.resume(with: value) }
        waiters.removeAll()
    }
    private func expire(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        XCTFail("Rail barrier timed out")
        waiter.resume(throwing: RealtimeTranscriptionError.timeout)
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
    func wait(requiresClose: Bool = false) async throws {
        if let result { return try result.get() }
        let id = UUID()
        let timer = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            expire(id)
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled && !requiresClose { continuation.resume(throwing: CancellationError()) }
                else { waiters[id] = continuation }
            }
        } onCancel: {
            if !requiresClose { Task { await self.cancel(id) } }
        }
    }
}

final class DualRailReliabilityTests: XCTestCase {
    private func config() throws -> AzureRealtimeTranscriptionConfig {
        try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "fixture"), deployment: "live")
    }

    func testProductionFrameSenderPreservesSocketCancellationWithoutTaskCancellation() async throws {
        let transport = DefaultRealtimeTranscriptionTransport(socket: CancellingSocket())
        for frame in [RealtimeWireFrame.text(Data("fixture".utf8)), .binary(Data([1]))] {
            do {
                try await transport.send(frame)
                XCTFail("Expected socket cancellation")
            } catch is CancellationError {
                XCTAssertFalse(Task.isCancelled)
            }
        }
        await transport.close()
    }

    func testProductionSessionPreservesTransportCancellationWithoutTaskCancellation() async throws {
        for stage in CancellingTransport.Stage.allCases {
            let transport = CancellingTransport(stage)
            let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: transport, onPartial: { _ in })
            do {
                try await session.open(language: "en")
                try await session.append(Data(repeating: 0, count: DefaultRealtimeTranscriptionSession.minimumAudioBytes))
                _ = try await session.finish()
                XCTFail("Expected cancellation at \(stage)")
            } catch is CancellationError {
                XCTAssertFalse(Task.isCancelled)
                let closed = await transport.closed
                XCTAssertTrue(closed)
            }
        }
    }

    func testInvalidSnapshotFailsInsteadOfFinalizingTruncatedAudio() async throws {
        let fallbacks = Mutex(0)
        let pipeline = DualRailRealtimePipeline(config: try config(), onPartial: { _ in },
            onFallback: { fallbacks.withLock { $0 += 1 } }, attemptFactory: { _ in TestAttempt() })
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        await pipeline.start(language: .current)
        buffer.frameLength = 4800
        pipeline.append(buffer)
        buffer.frameLength = 0
        pipeline.append(buffer)
        do {
            _ = try await pipeline.finish()
            XCTFail("Rejected audio must fail the realtime stream")
        } catch {
            XCTAssertEqual(error as? RealtimeTranscriptionError, .unsupportedAudio)
        }
        XCTAssertEqual(fallbacks.withLock { $0 }, 1)
    }

    func testInvalidReplayDimensionsUseMinimumCapacity() {
        let dimensions: [(TimeInterval, Int, Int)] = [
            (.nan, 1, 1), (.infinity, 1, 1), (.greatestFiniteMagnitude, 1, 1),
            (Double(Int.max), 1, 1), (1, .max, 1), (1, 2, .max), (1, .max, .max),
            (0, 1, 1), (-1, 1, 1), (1, 0, 1), (1, 1, -1)
        ]
        for (seconds, rate, channels) in dimensions {
            let replay = RingAudioReplayBuffer(seconds: seconds, sampleRate: rate, channels: channels)
            replay.append(Data([1])); replay.append(Data([2]))
            XCTAssertEqual(replay.bufferedBytes, 1)
            XCTAssertEqual(replay.replay(from: 1).map(\.pcm), [Data([2])])
        }
    }

    func testIndependentAttemptCursorsDoNotAdvanceTogether() throws {
        let replay = RingAudioReplayBuffer(seconds: 1, sampleRate: 1)
        replay.append(Data([1, 2]))
        XCTAssertTrue(replay.confirm(upTo: 0, consumer: "primary"))
        XCTAssertEqual(replay.replay(consumer: "backup").map(\.sequence), [0])
        replay.append(Data([3, 4]))
        XCTAssertEqual(replay.oldestRetainedSequence, 1)
        XCTAssertFalse(replay.canResumeFrom(replay.confirmedCursor(consumer: "backup")))
        XCTAssertTrue(replay.canResumeFrom(replay.confirmedCursor(consumer: "primary")))
        XCTAssertEqual(replay.replay(consumer: "primary").map(\.sequence), [1])
        XCTAssertFalse(replay.canResumeFrom(3))
    }

    func testFinishOnlyStreamOutlives165SecondHistoryWithoutStallOrReconnect() async throws {
        let time = Mutex(Date(timeIntervalSince1970: 0))
        let replay = RingAudioReplayBuffer(seconds: 165)
        let sleeping = RailBarrier(), wake = RailBarrier(), rearmed = RailBarrier(), parked = RailBarrier()
        let sleeps = Mutex(0), starts = Mutex(0)
        let rotation = RotatingRealtimeSession(replay: replay, clock: .init(now: { time.withLock { $0 } },
            sleep: { duration in
                XCTAssertEqual(duration, .seconds(165))
                let first = sleeps.withLock { $0 += 1; return $0 == 1 }
                if first {
                    await sleeping.open()
                    try await wake.wait()
                } else {
                    await rearmed.open()
                    try await parked.wait()
                }
            }))
        let live = TestAttempt()
        try await rotation.start(language: "en", providers: [.openAIRealtime], health: .init(),
            onPartial: { _ in }, onFallback: { XCTFail("Healthy stream should not fall back") }) { _, _ in
                starts.withLock { $0 += 1 }
                return live
            }
        try await sleeping.wait()
        for _ in 0..<170 {
            try await rotation.send(Data(repeating: 0, count: 48_000))
            time.withLock { $0.addTimeInterval(1) }
        }
        await wake.open()
        try await rearmed.wait()
        XCTAssertEqual(starts.withLock { $0 }, 1)
        let stalled = await rotation.isStalled()
        let eligible = await rotation.canReconnect()
        XCTAssertFalse(stalled)
        XCTAssertFalse(eligible)
        XCTAssertEqual(replay.oldestRetainedSequence, 5)
        let text = try await rotation.finish()
        XCTAssertEqual(text, "ok")
        XCTAssertEqual(live.sent.withLock { $0 }, Array(UInt64(0)..<170))
        await rotation.cancel()
    }

    func testReconnectReplaysAcknowledgedPrefixAndRejectsStaleAttemptEvents() async throws {
        let replay = RingAudioReplayBuffer()
        let rotation = RotatingRealtimeSession(replay: replay)
        let old = TestAttempt(), fresh = TestAttempt()
        let partials = Mutex<[String]>([])
        try await rotation.start(language: "en", providers: [.openAIRealtime], health: .init(),
            onPartial: { text in partials.withLock { $0.append(text) } }, onFallback: {}) { _, _ in old }
        try await rotation.send(Data([1, 2]))
        let first = await rotation.activeAttemptID
        let oldID = try XCTUnwrap(first)
        let ack = await rotation.acknowledge(upTo: 0, attemptID: oldID)
        XCTAssertTrue(ack)
        try await rotation.reconnect(language: "en", factory: { fresh })
        let second = await rotation.activeAttemptID
        let newID = try XCTUnwrap(second)
        XCTAssertNotEqual(oldID, newID)
        XCTAssertEqual(fresh.sent.withLock { $0 }, [0])
        try await rotation.send(Data([3, 4]))
        let stale = await rotation.acknowledge(upTo: 1, attemptID: oldID)
        XCTAssertFalse(stale)
        await rotation.partial("stale", attemptID: oldID)
        await rotation.partial("active", attemptID: newID)
        XCTAssertEqual(partials.withLock { $0 }, ["active"])
        XCTAssertEqual(replay.confirmedCursor(consumer: newID.uuidString), 0)
        let valid = await rotation.acknowledge(upTo: 1, attemptID: newID)
        XCTAssertTrue(valid)
        XCTAssertEqual(replay.confirmedCursor(consumer: newID.uuidString), 2)
        await rotation.cancel()
    }

    func testReconnectHandoffSerializesLiveIngressWithoutDuplicates() async throws {
        let rotation = RotatingRealtimeSession()
        let gate = RailBarrier(), entered = RailBarrier()
        let old = TestAttempt(), fresh = TestAttempt(startGate: gate, entered: entered)
        try await rotation.attach(language: "en", attempt: old)
        try await rotation.send(Data([1, 2]))
        let reconnect = Task { try await rotation.reconnect(language: "en", factory: { fresh }) }
        try await entered.wait()
        let ingress = Task { try await rotation.send(Data([3, 4])) }
        await gate.open()
        try await reconnect.value
        try await ingress.value
        try await rotation.send(Data([5, 6]))
        XCTAssertEqual(old.sent.withLock { $0 }, [0])
        XCTAssertEqual(fresh.sent.withLock { $0 }, [0, 1, 2])
        await rotation.cancel()
    }

    func testStartupCancellationDoesNotSuppressBatchFallbackAfterActiveFinishFailure() async throws {
        let startupRetired = RailBarrier()
        let cancelled = TestAttempt(startError: CancellationError(), didCancel: startupRetired)
        // The owner retires the cancelled candidate before allowing the other to start.
        let active = TestAttempt(startGate: startupRetired, finishError: RealtimeTranscriptionError.invalidEvent)
        let fallbacks = Mutex(0)
        let pipeline = DualRailRealtimePipeline(config: try config(), onPartial: { _ in },
            onFallback: { fallbacks.withLock { $0 += 1 } },
            attemptFactory: { $0 == .openAIRealtime ? cancelled : active })
        let batch = BatchSpy()
        await pipeline.start(language: .current)
        do {
            _ = try await pipeline.finish()
            XCTFail("Expected active finish failure")
        } catch {
            guard !isASRCancellation(error) else { throw error }
            XCTAssertEqual(error as? RealtimeTranscriptionError, .invalidEvent)
            _ = try await batch.transcribe(audio: Data(), language: .current)
        }
        XCTAssertEqual(fallbacks.withLock { $0 }, 1)
        XCTAssertEqual(batch.calls.withLock { $0 }, 1)
    }

    func testCancellationFromAttemptNeverInvokesBatchOrAppleFinal() async throws {
        let fallback = BatchSpy()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime]) { _ in TestAttempt(finishError: CancellationError()) }
        let transcriber = HybridRealtimeTranscriber(runner: runner, fallback: fallback)
        let session = await transcriber.beginRecording()
        await transcriber.receiveApple(.init(text: "synthetic apple", type: .partial), sessionID: session)
        let result = await transcriber.transcribe(language: .current, audio: [Data([1, 2])], sessionID: session)
        XCTAssertNil(result)
        XCTAssertEqual(fallback.calls.withLock { $0 }, 0)
    }

    private struct CancellingSocket: RealtimeWebSocket {
        func send(_ message: URLSessionWebSocketTask.Message) async throws { throw CancellationError() }
        func receive() async throws -> URLSessionWebSocketTask.Message { throw RealtimeTranscriptionError.invalidEvent }
        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}
    }

    private actor CancellingTransport: RealtimeTranscriptionTransport {
        enum Stage: CaseIterable { case open, append, commit }
        let stage: Stage
        private var ready = false
        private(set) var closed = false
        private let blocked = RailBarrier()
        init(_ stage: Stage) { self.stage = stage }
        func connect(request: URLRequest) async throws {
            if stage == .open { throw CancellationError() }
        }
        func send(_ data: Data) async throws {
            let payload = String(decoding: data, as: UTF8.self)
            if (stage == .append && payload.contains("input_audio_buffer.append")) ||
               (stage == .commit && payload.contains("input_audio_buffer.commit")) {
                throw CancellationError()
            }
        }
        func receive() async throws -> Data {
            if !ready {
                ready = true
                return Data(#"{"type":"session.updated"}"#.utf8)
            }
            try await blocked.wait()
            throw CancellationError()
        }
        func close() async { closed = true; await blocked.close() }
    }

    private final class BatchSpy: HybridBatchFallback {
        let calls = Mutex(0)
        func transcribe(audio: Data, language: Locale) async throws -> String {
            calls.withLock { $0 += 1 }; return "unexpected"
        }
    }

    private final class TestAttempt: RealtimeASRAttempt {
        let sent = Mutex<[UInt64]>([])
        let startGate: RailBarrier?
        let entered: RailBarrier?
        let startError: (any Error)?
        let finishError: (any Error)?
        let didCancel: RailBarrier?
        init(startGate: RailBarrier? = nil, entered: RailBarrier? = nil, startError: (any Error)? = nil,
             finishError: (any Error)? = nil, didCancel: RailBarrier? = nil) {
            self.startGate = startGate; self.entered = entered; self.startError = startError
            self.finishError = finishError; self.didCancel = didCancel
        }
        func start(language: String) async throws {
            await entered?.open()
            try await startGate?.wait()
            if let startError { throw startError }
        }
        func send(_ pcm: Data) async throws { XCTFail("Expected sequenced ingress") }
        func send(_ pcm: Data, sequence: UInt64) async throws { sent.withLock { $0.append(sequence) } }
        func finish() async throws -> String {
            if let finishError { throw finishError }
            return "ok"
        }
        func cancel() async { await startGate?.close(); await didCancel?.open() }
    }
}
