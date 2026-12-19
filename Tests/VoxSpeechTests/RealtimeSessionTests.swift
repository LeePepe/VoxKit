import VoxCore
import Foundation
import Synchronization
import XCTest
@testable import VoxSpeech

actor FakeRealtimeTransport: RealtimeTranscriptionTransport {
    private var pending: [Data] = []
    private var waiting: [CheckedContinuation<Data, Error>] = []
    private var closed = false
    private let acknowledge: Bool
    private let completeOnCommit: Bool
    private(set) var sent: [String] = []
    private(set) var sentPayloads: [Data] = []
    private var commitSent = false
    private var commitWaiters: [CheckedContinuation<Void, Never>] = []

    init(acknowledge: Bool = true, completeOnCommit: Bool = true) {
        self.acknowledge = acknowledge
        self.completeOnCommit = completeOnCommit
    }
    func connect(request: URLRequest) async throws {}
    func send(_ data: Data) async throws {
        sentPayloads.append(data)
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let type = object["type"] as! String
        sent.append(type)
        if type == "session.update", acknowledge {
            enqueue(#"{"type":"session.updated"}"#)
        } else if type == "input_audio_buffer.append" {
            enqueue(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"one","delta":"你好"}"#)
        } else if type == "input_audio_buffer.commit" {
            commitSent = true
            let waiters = commitWaiters; commitWaiters.removeAll()
            waiters.forEach { $0.resume() }
            enqueue(#"{"type":"input_audio_buffer.committed","item_id":"one","sequence":0}"#)
            if completeOnCommit {
                enqueue(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"one","transcript":"你好世界。"}"#)
            }
        }
    }
    func waitForCommit() async {
        if commitSent { return }
        await withCheckedContinuation { commitWaiters.append($0) }
    }
    func receive() async throws -> Data {
        if !pending.isEmpty { return pending.removeFirst() }
        if closed { throw RealtimeTranscriptionError.connectionFailed }
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func close() async {
        closed = true
        let continuations = waiting; waiting.removeAll()
        continuations.forEach { $0.resume(throwing: RealtimeTranscriptionError.connectionFailed) }
    }
    func enqueue(_ json: String) {
        let data = Data(json.utf8)
        if !waiting.isEmpty { waiting.removeFirst().resume(returning: data) }
        else { pending.append(data) }
    }
}

private struct NormalizingACKAdapter: RealtimeProtocolAdapter {
    let base: OpenAIRealtimeAdapter
    init() { base = OpenAIRealtimeAdapter(configuration: try! AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!, apiKey: Credential(rawValue: "key"), deployment: "live")) }
    var providerID: ASRProviderID { base.providerID }
    var targetSampleRate: Int { base.targetSampleRate }
    func openFrames(language: String, hints: RealtimeProviderHints) throws -> [RealtimeWireFrame] { try base.openFrames(language: language, hints: hints) }
    func audioFrame(_ pcm16: Data) -> RealtimeWireFrame { base.audioFrame(pcm16) }
    func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame { base.audioFrame(pcm16, sequence: sequence) }
    func commitFrames() -> [RealtimeWireFrame] { base.commitFrames() }
    func parse(_ frame: Data) throws -> RealtimeProtocolEvent? {
        guard let event = try base.parse(frame) else { return nil }
        return event.kind == .completed ? .init(kind: event.kind, text: event.text, itemID: event.itemID, sequence: 7) : event
    }
    func acknowledgementSequence(from event: RealtimeProtocolEvent) -> UInt64? { event.sequence.map { $0 + 35 } }
}

final class RealtimeSessionTests: XCTestCase {
    private func config() throws -> AzureRealtimeTranscriptionConfig {
        try .init(endpoint: URL(string: "https://example.invalid")!, apiKey: Credential(rawValue: "synthetic-key"), deployment: "live")
    }

    func testAcknowledgementHookControlsReplaySequence() async throws {
        let socket = FakeRealtimeTransport()
        let received = Mutex<[UInt64]>([])
        let adapter = NormalizingACKAdapter()
        let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket, adapter: adapter,
            onPartial: { _ in }, onAcknowledgement: { sequence in received.withLock { $0.append(sequence) } })
        try await session.open(language: "zh")
        try await session.append(Data(repeating: 0, count: 4800))
        _ = try await session.finish()
        XCTAssertEqual(received.withLock { $0 }, [42])
    }

    func testSessionUpdateOmitsUnsupportedDelayForMAIAndGPTCompatibility() async throws {
        let socket = FakeRealtimeTransport()
        let sessionConfig = try AzureRealtimeTranscriptionConfig(
            endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "synthetic-key"),
            deployment: "example-mai-transcribe-2"
        )
        let session = DefaultRealtimeTranscriptionSession(config: sessionConfig, transport: socket, onPartial: { _ in })
        try await session.open(language: "zh-Hans")

        let payloads = await socket.sentPayloads
        let updatePayload = try XCTUnwrap(payloads.first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: updatePayload) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "session.update")
        let sessionDict = try XCTUnwrap(object["session"] as? [String: Any])
        let audioDict = try XCTUnwrap(sessionDict["audio"] as? [String: Any])
        let inputDict = try XCTUnwrap(audioDict["input"] as? [String: Any])
        let transcriptionDict = try XCTUnwrap(inputDict["transcription"] as? [String: Any])
        XCTAssertEqual(Set(transcriptionDict.keys), ["model", "language"])
        XCTAssertEqual(transcriptionDict["model"] as? String, "example-mai-transcribe-2")
        XCTAssertEqual(transcriptionDict["language"] as? String, "zh")
        XCTAssertNil(transcriptionDict["delay"])
    }

    func testSessionOpenPassesStaticAndDynamicRealtimeHintsToAdapter() async throws {
        let socket = FakeRealtimeTransport()
        let session = DefaultRealtimeTranscriptionSession(
            config: try config(),
            transport: socket,
            hints: RealtimeProviderHints(hotwords: ["VoxKit", "SwiftUI", "voxkit"], recentContext: "recent-turn"),
            onPartial: { _ in }
        )
        try await session.open(language: "en-US")

        let payloads = await socket.sentPayloads
        let updatePayload = try XCTUnwrap(payloads.first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: updatePayload) as? [String: Any])
        let sessionDict = try XCTUnwrap(object["session"] as? [String: Any])
        let audioDict = try XCTUnwrap(sessionDict["audio"] as? [String: Any])
        let inputDict = try XCTUnwrap(audioDict["input"] as? [String: Any])
        let transcriptionDict = try XCTUnwrap(inputDict["transcription"] as? [String: Any])
        XCTAssertEqual(transcriptionDict["language"] as? String, "en")
        XCTAssertEqual(transcriptionDict["prompt"] as? String, "VoxKit, SwiftUI")
        XCTAssertEqual(transcriptionDict["context"] as? String, "recent-turn")
    }

    func testOpenAIAndAzureAdaptersOmitLanguageForAutoDetectAndNormalizeRegionalCodes() throws {
        let baseConfig = try config()
        let autoConfig = baseConfig.withAutoDetectLanguage(true)
        let adapters: [any RealtimeProtocolAdapter] = [
            OpenAIRealtimeAdapter(configuration: baseConfig),
            AzureRealtimeAdapter(configuration: baseConfig)
        ]

        for adapter in adapters {
            for autoValue in ["", "   ", "auto", "AUTO"] {
                let frame = try XCTUnwrap(adapter.openFrames(language: autoValue, hints: .init(hotwords: ["VoxKit"])).first)
                guard case .text(let data) = frame else { return XCTFail("Expected text frame") }
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let transcription = try XCTUnwrap((((object["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"] as? [String: Any])
                XCTAssertNil(transcription["language"], "Expected omitted language for '\(autoValue)'")
                XCTAssertEqual(transcription["prompt"] as? String, "VoxKit")
            }

            let regionalFrame = try XCTUnwrap(adapter.openFrames(language: "zh-Hans", hints: .init()).first)
            guard case .text(let regionalData) = regionalFrame else { return XCTFail("Expected text frame") }
            let regionalObject = try XCTUnwrap(JSONSerialization.jsonObject(with: regionalData) as? [String: Any])
            let regionalTranscription = try XCTUnwrap((((regionalObject["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"] as? [String: Any])
            XCTAssertEqual(regionalTranscription["language"] as? String, "zh")
        }

        let nilLanguageOpenAI = try XCTUnwrap(OpenAIRealtimeAdapter(configuration: baseConfig).openFrames(language: nil).first)
        if case .text(let data) = nilLanguageOpenAI {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let transcription = try XCTUnwrap((((object["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"] as? [String: Any])
            XCTAssertNil(transcription["language"])
        } else {
            XCTFail("Expected text frame")
        }

        let autoFlagFrame = try XCTUnwrap(AzureRealtimeAdapter(configuration: autoConfig).openFrames(language: "zh-Hans").first)
        if case .text(let data) = autoFlagFrame {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let transcription = try XCTUnwrap((((object["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"] as? [String: Any])
            XCTAssertNil(transcription["language"])
        } else {
            XCTFail("Expected text frame")
        }
    }

    func testPartialArrivesBeforeFinishAndFinishCommitsOnce() async throws {
        let socket = FakeRealtimeTransport()
        let partial = expectation(description: "partial before stop")
        let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket) { text in
            if text == "你好" { partial.fulfill() }
        }
        try await session.open(language: "zh")
        try await session.append(Data(repeating: 0, count: 4800))
        await fulfillment(of: [partial], timeout: 1)
        let beforeStop = await socket.sent
        XCTAssertFalse(beforeStop.contains("input_audio_buffer.commit"))
        let first = try await session.finish()
        let second = try await session.finish()
        XCTAssertEqual(first, "你好世界。")
        XCTAssertEqual(second, first)
        let messages = await socket.sent
        XCTAssertEqual(messages.filter { $0 == "input_audio_buffer.commit" }.count, 1)
    }

    func testSessionTimeoutClosesWithoutLeakingProviderMessages() async throws {
        let socket = FakeRealtimeTransport(acknowledge: false)
        let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket,
                                                         timeout: .milliseconds(25), onPartial: { _ in })
        do { try await session.open(language: "zh"); XCTFail("Expected timeout") }
        catch { XCTAssertEqual(error as? RealtimeTranscriptionError, .timeout) }
    }

    func testProviderErrorBodyIsNeverPropagated() async throws {
        let socket = FakeRealtimeTransport(acknowledge: false)
        await socket.enqueue(#"{"type":"error","error":{"message":"PRIVATE_SENTINEL"}}"#)
        let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket, onPartial: { _ in })
        do { try await session.open(language: "zh"); XCTFail("Expected error") }
        catch {
            XCTAssertEqual(error as? RealtimeTranscriptionError, .protocolRejected)
            XCTAssertFalse(error.localizedDescription.contains("PRIVATE_SENTINEL"))
        }
    }

    func testCancellationReleasesFinalWaiter() async throws {
        let socket = FakeRealtimeTransport(completeOnCommit: false)
        let (registeredStream, registeredSignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let session = DefaultRealtimeTranscriptionSession(
            config: try config(),
            transport: socket,
            onPartial: { _ in },
            onFinalWaiterRegistered: { registeredSignal.yield() }
        )
        try await session.open(language: "zh")
        try await session.append(Data(repeating: 0, count: 4800))
        let finishing = Task { try await session.finish() }
        var iterator = registeredStream.makeAsyncIterator()
        _ = await iterator.next()
        await session.cancel()
        do { _ = try await finishing.value; XCTFail("Expected cancellation") }
        catch { XCTAssertEqual(error as? RealtimeTranscriptionError, .cancelled) }
    }

    func testCompletionOrderAndDuplicatesDoNotCorruptTranscript() throws {
        var buffer = RealtimeTranscriptBuffer()
        try buffer.commit(itemID: "first")
        try buffer.commit(itemID: "second")
        try buffer.complete(itemID: "second", text: "第二句。")
        XCTAssertNil(buffer.finalText)
        try buffer.append(itemID: "first", delta: "第一")
        try buffer.complete(itemID: "first", text: "第一句。")
        try buffer.complete(itemID: "first", text: "第一句。")
        try buffer.append(itemID: "first", delta: "晚到的旧片段")
        XCTAssertEqual(buffer.finalText, "第一句。第二句。")
    }

    func testTranscriptBoundIsGlobalAndContradictoryFinalFails() throws {
        var buffer = RealtimeTranscriptBuffer()
        try buffer.append(itemID: "one", delta: String(repeating: "a", count: 600_000))
        XCTAssertThrowsError(try buffer.append(itemID: "two", delta: String(repeating: "b", count: 600_000)))
        try buffer.complete(itemID: "one", text: "final")
        XCTAssertThrowsError(try buffer.complete(itemID: "one", text: "different"))
    }

    func testLateEventsFromCancelledSessionCannotAffectNewSession() async throws {
        let oldSocket = FakeRealtimeTransport()
        let oldValues = Mutex<[String]>([])
        let old = DefaultRealtimeTranscriptionSession(config: try config(), transport: oldSocket) { text in
            oldValues.withLock { $0.append(text) }
        }
        try await old.open(language: "zh")
        await old.cancel()
        await oldSocket.enqueue(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"old","delta":"旧文字"}"#)
        let newSocket = FakeRealtimeTransport()
        let new = DefaultRealtimeTranscriptionSession(config: try config(), transport: newSocket, onPartial: { _ in })
        try await new.open(language: "zh")
        try await new.append(Data(repeating: 0, count: 4800))
        let result = try await new.finish()
        XCTAssertEqual(result, "你好世界。")
        XCTAssertTrue(oldValues.withLock { $0.isEmpty })
    }

    func testFinalResponseTimeoutIsBounded() async throws {
        let socket = FakeRealtimeTransport(completeOnCommit: false)
        let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket,
                                                         timeout: .milliseconds(30), onPartial: { _ in })
        try await session.open(language: "zh")
        try await session.append(Data(repeating: 0, count: 4800))
        do { _ = try await session.finish(); XCTFail("Expected timeout") }
        catch { XCTAssertEqual(error as? RealtimeTranscriptionError, .timeout) }
    }

    func testOversizedFrameThrowsInvalidEventWhileActiveAndTerminalPhaseIgnoresFrame() async throws {
        let socket = FakeRealtimeTransport()
        let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket, onPartial: { _ in })
        try await session.open(language: "zh")
        let oversized = Data(repeating: 0x41, count: 1_048_577)
        do {
            try await session.receive(oversized)
            XCTFail("Expected invalidEvent for oversized frame")
        } catch {
            XCTAssertEqual(error as? RealtimeTranscriptionError, .invalidEvent)
        }

        await session.cancel()
        try await session.receive(oversized)
    }

    func testTransportMalformedJSONAndMissingItemIDFailWithInvalidEvent() async throws {
        for payload in ["not-json{", #"{"type":"conversation.item.input_audio_transcription.delta","delta":"missing-id"}"#] {
            let socket = FakeRealtimeTransport(completeOnCommit: false)
            let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket, onPartial: { _ in })
            try await session.open(language: "zh")
            try await session.append(Data(repeating: 0, count: 4800))
            await socket.enqueue(payload)
            do {
                _ = try await session.finish()
                XCTFail("Expected invalidEvent for payload \(payload)")
            } catch {
                XCTAssertEqual(error as? RealtimeTranscriptionError, .invalidEvent)
            }
        }
    }

    func testSequenceFreeCommitResponseStillCompletesSession() async throws {
        let socket = SequenceFreeCommitTransport()
        let session = DefaultRealtimeTranscriptionSession(config: try config(), transport: socket, onPartial: { _ in })
        try await session.open(language: "zh")
        try await session.append(Data(repeating: 0, count: 4800))
        let result = try await session.finish()
        XCTAssertEqual(result, "完成。")
    }
}

private actor SequenceFreeCommitTransport: RealtimeTranscriptionTransport {
    private var pending: [Data] = []
    private var waiting: [CheckedContinuation<Data, Error>] = []
    private var closed = false

    func connect(request: URLRequest) async throws {}
    func send(_ data: Data) async throws {
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let type = object["type"] as! String
        if type == "session.update" {
            enqueue(#"{"type":"session.updated"}"#)
        } else if type == "input_audio_buffer.commit" {
            enqueue(#"{"type":"input_audio_buffer.committed","item_id":"seq-free"}"#)
            enqueue(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"seq-free","transcript":"完成。"}"#)
        }
    }
    func receive() async throws -> Data {
        if !pending.isEmpty { return pending.removeFirst() }
        if closed { throw RealtimeTranscriptionError.connectionFailed }
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func close() async {
        closed = true
        let continuations = waiting; waiting.removeAll()
        continuations.forEach { $0.resume(throwing: RealtimeTranscriptionError.connectionFailed) }
    }
    private func enqueue(_ json: String) {
        let data = Data(json.utf8)
        if !waiting.isEmpty { waiting.removeFirst().resume(returning: data) }
        else { pending.append(data) }
    }
}
