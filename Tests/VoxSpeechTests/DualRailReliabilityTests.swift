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
        let rotation = RotatingRealtimeSession(replay: replay, clock: .init(now: { time.withLock { $0 } },
            sleep: { try await Task.sleep(for: $0) }))
        let live = TestAttempt()
        await rotation.begin(language: "en", stallDetectionEnabled: false)
        try await rotation.attach(language: "en", attempt: live)
        for _ in 0..<170 {
            try await rotation.send(Data(repeating: 0, count: 48_000))
            time.withLock { $0.addTimeInterval(1) }
        }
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

    func testCancellationFromAttemptNeverInvokesBatchOrAppleFinal() async throws {
        let fallback = BatchSpy()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime]) { _ in TestAttempt(cancelFinish: true) }
        let transcriber = HybridRealtimeTranscriber(runner: runner, fallback: fallback)
        await transcriber.receiveApple(.init(text: "synthetic apple", type: .partial))
        let result = await transcriber.transcribe(language: .current, audio: [Data([1, 2])])
        XCTAssertNil(result)
        XCTAssertEqual(fallback.calls.withLock { $0 }, 0)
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
        let cancelFinish: Bool
        init(startGate: RailBarrier? = nil, entered: RailBarrier? = nil, cancelFinish: Bool = false) {
            self.startGate = startGate; self.entered = entered; self.cancelFinish = cancelFinish
        }
        func start(language: String) async throws { await entered?.open(); try await startGate?.wait() }
        func send(_ pcm: Data) async throws { XCTFail("Expected sequenced ingress") }
        func send(_ pcm: Data, sequence: UInt64) async throws { sent.withLock { $0.append(sequence) } }
        func finish() async throws -> String {
            if cancelFinish { throw CancellationError() }
            return "ok"
        }
        func cancel() async { await startGate?.close() }
    }
}
