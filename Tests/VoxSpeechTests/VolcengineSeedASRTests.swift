import AVFoundation
import Foundation
import Speech
import Synchronization
import VoxCore
import XCTest
@testable import VoxSpeech

final class VolcengineSeedASRTests: XCTestCase {

    // MARK: - 1. Configuration, Headers & Redaction

    func testConfigDefaultsHeadersAndRedaction() throws {
        let config = try VolcengineRealtimeTranscriptionConfig(
            appID: Credential(rawValue: "synthetic-app-secret-001"),
            accessToken: Credential(rawValue: "synthetic-token-secret-002")
        )
        XCTAssertEqual(config.endpoint.absoluteString, "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")
        XCTAssertEqual(VolcengineSAUCConfiguration.defaultEndpoint.absoluteString, "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")
        XCTAssertEqual(config.resourceID, VolcengineSAUCConfiguration.defaultResourceID)
        XCTAssertTrue(config.autoDetectLanguage)
        XCTAssertTrue(config.useGzip)
        XCTAssertTrue(config.hotwords.isEmpty)
        XCTAssertNil(config.boostingTableName)

        let connectID = UUID()
        let request = config.makeWebSocketRequest(connectID: connectID)
        XCTAssertEqual(request.url?.absoluteString, "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-App-Key"), "synthetic-app-secret-001")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Access-Key"), "synthetic-token-secret-002")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Resource-Id"), VolcengineSAUCConfiguration.defaultResourceID)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Connect-Id"), connectID.uuidString.lowercased())

        // Redaction checks across description, debugDescription, String(reflecting:), and Mirror
        let representations = [
            config.description,
            config.debugDescription,
            String(describing: config),
            String(reflecting: config),
            Mirror(reflecting: config).children.map { "\($0.label ?? ""):\($0.value)" }.joined(separator: ",")
        ]
        for text in representations {
            XCTAssertFalse(text.contains("synthetic-app-secret-001"), "Leaked appID in: \(text)")
            XCTAssertFalse(text.contains("synthetic-token-secret-002"), "Leaked accessToken in: \(text)")
            XCTAssertFalse(text.contains("openspeech.bytedance.com"), "Leaked endpoint in: \(text)")
        }
    }

    func testConfigFluentModifiersAndCustomEndpointAndResourceID() throws {
        let customEndpoint = URL(string: "https://example-sauc.invalid/api/v3/sauc/bigmodel")!
        let config = try VolcengineRealtimeTranscriptionConfig(
            endpoint: customEndpoint,
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            resourceID: "volc.seedasr.sauc.duration"
        )
        .withHotwords(["VoxKit", "SeedASR"])
        .withBoostingTableName("custom_table")
        .withAutoDetectLanguage(false)
        .withUseGzip(false)

        XCTAssertEqual(config.endpoint.absoluteString, "wss://example-sauc.invalid/api/v3/sauc/bigmodel")
        XCTAssertEqual(config.resourceID, "volc.seedasr.sauc.duration")
        XCTAssertEqual(config.hotwords, ["VoxKit", "SeedASR"])
        XCTAssertEqual(config.boostingTableName, "custom_table")
        XCTAssertFalse(config.autoDetectLanguage)
        XCTAssertFalse(config.useGzip)

        let request = config.makeWebSocketRequest()
        XCTAssertEqual(request.url?.scheme, "wss")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Resource-Id"), "volc.seedasr.sauc.duration")
    }

    func testConfigRejectsInvalidEndpointsAndCredentials() {
        let invalidEndpoints = [
            "http://example.invalid/api/v3/sauc/bigmodel_async",
            "ws://example.invalid/api/v3/sauc/bigmodel_async",
            "wss://user:pass@example.invalid/api/v3/sauc/bigmodel_async",
            "wss://example.invalid/api/v3/sauc/bigmodel_async?token=secret",
            "wss://example.invalid/api/v3/sauc/bigmodel_async#frag"
        ]
        for raw in invalidEndpoints {
            XCTAssertThrowsError(try VolcengineRealtimeTranscriptionConfig(
                endpoint: URL(string: raw)!,
                appID: "app",
                accessToken: "token"
            )) { error in
                XCTAssertEqual(error as? RealtimeTranscriptionError, .invalidConfiguration)
            }
        }
        XCTAssertThrowsError(try VolcengineRealtimeTranscriptionConfig(appID: "  ", accessToken: "token"))
        XCTAssertThrowsError(try VolcengineRealtimeTranscriptionConfig(appID: "app", accessToken: ""))
        XCTAssertThrowsError(try VolcengineRealtimeTranscriptionConfig(appID: "app\n", accessToken: "token"))
        XCTAssertThrowsError(try VolcengineRealtimeTranscriptionConfig(appID: "app", accessToken: "token", resourceID: " "))
    }

    // MARK: - 2. Language Mapping, Auto-Detect, Hotwords & Full-Client Request

    func testAdapterLanguageNormalizationAndAutoDetectAndHotwords() throws {
        let autoConfig = try VolcengineRealtimeTranscriptionConfig(
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            hotwords: ["FallbackTerm"],
            boostingTableName: "default_table",
            autoDetectLanguage: true,
            useGzip: false
        )
        let autoAdapter = VolcengineSeedASRAdapter(configuration: autoConfig)
        XCTAssertEqual(autoAdapter.targetSampleRate, 16_000)
        XCTAssertFalse(autoAdapter.awaitsServerReady)

        // autoDetectLanguage == true omits audio.language even when locale is zh-Hans
        let autoFrame = try XCTUnwrap(autoAdapter.openFrames(
            language: "zh-Hans",
            hints: RealtimeProviderHints(hotwords: ["VoxKit", "SeedASR", "voxkit"], recentContext: "上下文")
        ).first)
        let autoPayload = try decodeOpenFrameJSON(autoFrame)
        let autoAudio = try XCTUnwrap(autoPayload["audio"] as? [String: Any])
        XCTAssertEqual(autoAudio["rate"] as? Int, 16_000)
        XCTAssertNil(autoAudio["language"])

        let autoRequest = try XCTUnwrap(autoPayload["request"] as? [String: Any])
        XCTAssertEqual(autoRequest["show_utterances"] as? Bool, true)
        XCTAssertEqual(autoRequest["result_type"] as? String, "full")
        let corpus = try XCTUnwrap(autoRequest["corpus"] as? [String: Any])
        XCTAssertEqual(corpus["boosting_table_name"] as? String, "default_table")
        let contextStr = try XCTUnwrap(corpus["context"] as? String)
        let contextObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contextStr.utf8)) as? [String: Any])
        let hotwords = try XCTUnwrap(contextObj["hotwords"] as? [[String: String]])
        XCTAssertEqual(hotwords.compactMap { $0["word"] }, ["VoxKit", "SeedASR"])
        XCTAssertEqual(contextObj["dialog_history"] as? String, "上下文")

        // autoDetectLanguage == false normalizes zh-Hans -> zh-CN, en-US -> en-US, auto/nil -> omitted
        let explicitAdapter = VolcengineSeedASRAdapter(configuration: autoConfig.withAutoDetectLanguage(false))
        let zhFrame = try XCTUnwrap(explicitAdapter.openFrames(language: "zh-Hans").first)
        let zhAudio = try XCTUnwrap(try decodeOpenFrameJSON(zhFrame)["audio"] as? [String: Any])
        XCTAssertEqual(zhAudio["language"] as? String, "zh-CN")

        let zhHantFrame = try XCTUnwrap(explicitAdapter.openFrames(language: "zh-Hant").first)
        let zhHantAudio = try XCTUnwrap(try decodeOpenFrameJSON(zhHantFrame)["audio"] as? [String: Any])
        XCTAssertEqual(zhHantAudio["language"] as? String, "zh-TW")

        let autoStringFrame = try XCTUnwrap(explicitAdapter.openFrames(language: "auto").first)
        let autoStringAudio = try XCTUnwrap(try decodeOpenFrameJSON(autoStringFrame)["audio"] as? [String: Any])
        XCTAssertNil(autoStringAudio["language"])
    }

    // MARK: - 3. SAUC v3 Replacement Semantics, Multi-Sentence Definite & Immediate Audio Without Ready Ack

    func testSAUCFullReplacementDoesNotConcatenateAndHandlesMultiSentenceDefiniteThroughLastPacket() async throws {
        let transport = MockSAUCTransport(behavior: .multiSentenceNoReadyAck)
        let partials = Mutex<[String]>([])
        let config = try VolcengineRealtimeTranscriptionConfig(
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            useGzip: false
        )
        let session = DefaultRealtimeTranscriptionSession(
            config: config,
            transport: transport,
            onPartial: { text in
                partials.withLock { $0.append(text) }
            }
        )

        // Open succeeds immediately without waiting 8s for an empty server ack
        try await session.open(language: "zh-Hans")

        // Verify real WebSocket request headers were passed to transport.connect
        let connectedRequest = await transport.capturedRequest
        XCTAssertEqual(connectedRequest?.url?.absoluteString, "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")
        XCTAssertEqual(connectedRequest?.value(forHTTPHeaderField: "X-Api-App-Key"), "synthetic-app")
        XCTAssertEqual(connectedRequest?.value(forHTTPHeaderField: "X-Api-Access-Key"), "synthetic-token")
        XCTAssertEqual(connectedRequest?.value(forHTTPHeaderField: "X-Api-Resource-Id"), VolcengineSAUCConfiguration.defaultResourceID)
        XCTAssertNotNil(connectedRequest?.value(forHTTPHeaderField: "X-Api-Connect-Id"))

        // 16kHz minimum audio is 3200 bytes (100ms) — send 3200 bytes
        try await session.append(Data(repeating: 0, count: 3200))

        // Simulate SAUC v3 cumulative replacement packets:
        // 1) Partial 1: "今天"
        // 2) Partial 2: "今天天气不错" (must replace, NOT become "今天今天天气不错")
        // 3) Sentence 1 definite=true: "今天天气不错。"
        // 4) Sentence 2 partial: "今天天气不错。我们去散步"
        // 5) Sentence 2 definite=true: "今天天气不错。我们去散步吧。"
        await transport.enqueueSAUCJSON(#"{"result":{"text":"今天","utterances":[{"text":"今天","definite":false}]}}"#, flags: 0x0)
        await transport.enqueueSAUCJSON(#"{"result":{"text":"今天天气不错","utterances":[{"text":"今天天气不错","definite":false}]}}"#, flags: 0x0)
        await transport.enqueueSAUCJSON(#"{"result":{"text":"今天天气不错。","utterances":[{"text":"今天天气不错。","definite":true}]}}"#, flags: 0x0)
        await transport.enqueueSAUCJSON(#"{"result":{"text":"今天天气不错。我们去散步","utterances":[{"text":"今天天气不错。","definite":true},{"text":"我们去散步","definite":false}]}}"#, flags: 0x0)
        await transport.enqueueSAUCJSON(#"{"result":{"text":"今天天气不错。我们去散步吧。","utterances":[{"text":"今天天气不错。","definite":true},{"text":"我们去散步吧。","definite":true}]}}"#, flags: 0x0)

        let finalResult = try await session.finish()
        XCTAssertEqual(finalResult, "今天天气不错。我们去散步吧。")

        let observed = partials.withLock { $0 }
        XCTAssertTrue(observed.contains("今天"))
        XCTAssertTrue(observed.contains("今天天气不错"))
        XCTAssertTrue(observed.contains("今天天气不错。"))
        XCTAssertTrue(observed.contains("今天天气不错。我们去散步"))
        XCTAssertTrue(observed.contains("今天天气不错。我们去散步吧。"))
        XCTAssertFalse(observed.contains { $0.contains("今天今天") }, "Replacement partial must never concatenate: \(observed)")
    }

    func testRealtimeAudioPipelineResamplesTo16kHzForVolcengine() async throws {
        let transport = MockSAUCTransport(behavior: .echoFinal("16k 重采样成功"))
        let config = try VolcengineRealtimeTranscriptionConfig(
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            useGzip: false
        )
        let session = DefaultRealtimeTranscriptionSession(
            config: config,
            transport: transport,
            onPartial: { _ in }
        )
        let pipeline = RealtimeAudioPipeline(session: session)

        // Feed 0.25s of 48kHz stereo Float32 audio (12000 frames) -> expect ~8000 bytes of 16kHz mono PCM16 (0.25 * 16000 * 2)
        for _ in 0..<12 {
            pipeline.append(makePCMBuffer(rate: 48_000, channels: 2, frames: 1000))
        }
        XCTAssertTrue(pipeline.hasMinimumAudio)
        pipeline.start(language: "zh-Hans")
        let result = try await pipeline.finish()
        XCTAssertEqual(result, "16k 重采样成功")

        let sentPCMBytes = await transport.totalAudioPayloadBytes
        // 12000 frames @ 48kHz = 0.25s -> 16kHz mono PCM16 = 8000 bytes (tolerance for converter priming)
        XCTAssertEqual(Double(sentPCMBytes), 8_000, accuracy: 256)
    }

    // MARK: - 4. VolcengineHybridTranscriber End-to-End & Fallback

    func testVolcengineHybridTranscriberStreamsUpdatesAndFinalizesWithDynamicHotwords() async throws {
        let transport = MockSAUCTransport(behavior: .streamingWithFinal("今天讨论 VoxKit 架构。"))
        let recorder = MockAudioSource()
        let recognizer = MockSpeechRecognizer(emitOnStart: "今天讨论")
        let auth = MockSpeechAuth(authorized: true)
        let hints = DynamicHintsBox(["VoxKit", "SeedASR"])
        let config = try VolcengineRealtimeTranscriptionConfig(
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            useGzip: false
        )

        let transcriber = VolcengineHybridTranscriber(
            config: config,
            enableAppleSpeechFallback: true,
            recorder: recorder,
            speechRecognizer: recognizer,
            speechAuthorizationProvider: auth,
            transportFactory: { transport },
            hintsProvider: hints,
            storageLocations: testStorageLocations
        )

        let session = try await transcriber.startSession(language: Locale(identifier: "zh-Hans"))
        let partials = Mutex<[String]>([])
        let finals = Mutex<[String]>([])
        let consumer = Task {
            for try await event in session.events() {
                switch event {
                case .partial(let r): partials.withLock { $0.append(r.text) }
                case .final(let r): finals.withLock { $0.append(r.text) }
                default: break
                }
            }
        }

        // Feed audio buffers (48kHz stereo, 0.25s total)
        for _ in 0..<12 {
            recorder.emit(makePCMBuffer(rate: 48_000, channels: 2, frames: 1000))
        }
        await transport.waitForOpenFrame()

        await session.stop()
        try await consumer.value

        XCTAssertEqual(finals.withLock { $0 }, ["今天讨论 VoxKit 架构。"])
        XCTAssertEqual(recognizer.capturedContextualStrings, [["VoxKit", "SeedASR"]])
        let rawOpenPayload = await transport.capturedOpenPayload
        let openPayload = try XCTUnwrap(rawOpenPayload.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let corpus = try XCTUnwrap((openPayload["request"] as? [String: Any])?["corpus"] as? [String: Any])
        let contextStr = try XCTUnwrap(corpus["context"] as? String)
        XCTAssertTrue(contextStr.contains("VoxKit"))
        XCTAssertTrue(contextStr.contains("SeedASR"))
        let audioObj = try XCTUnwrap(openPayload["audio"] as? [String: Any])
        XCTAssertNil(audioObj["language"])
    }

    func testVolcengineHybridTranscriberFallsBackToAppleSpeechOnErrorFrame0xFAndAwaitsFinalUpdate() async throws {
        let transport = MockSAUCTransport(behavior: .serverErrorFrame0xF)
        let recorder = MockAudioSource()
        let recognizer = MockSpeechRecognizer(
            emitOnStart: "苹果本地兜底",
            emitFinalAfterStop: "苹果本地兜底完整终稿。"
        )
        let auth = MockSpeechAuth(authorized: true)
        let config = try VolcengineRealtimeTranscriptionConfig(
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            useGzip: false
        )

        let transcriber = VolcengineHybridTranscriber(
            config: config,
            enableAppleSpeechFallback: true,
            recorder: recorder,
            speechRecognizer: recognizer,
            speechAuthorizationProvider: auth,
            transportFactory: { transport },
            appleFallbackGracePeriod: .milliseconds(500),
            storageLocations: testStorageLocations
        )

        let session = try await transcriber.startSession(language: Locale(identifier: "zh-Hans"))
        let finals = Mutex<[String]>([])
        let consumer = Task {
            for try await event in session.events() {
                if case .final(let r) = event {
                    finals.withLock { $0.append(r.text) }
                }
            }
        }

        for _ in 0..<12 {
            recorder.emit(makePCMBuffer(rate: 48_000, channels: 2, frames: 1000))
        }
        await transport.waitForOpenFrame()
        let stopTask = Task { await session.stop() }
        await recorder.waitForStop()
        // Deliver Apple Speech's late final update after microphone capture ended
        recognizer.deliverLateFinal()
        await stopTask.value
        try await consumer.value

        XCTAssertEqual(finals.withLock { $0 }, ["苹果本地兜底完整终稿。"])
    }

    func testVolcengineHybridTranscriberWorksWithoutAppleSpeechFallback() async throws {
        let transport = MockSAUCTransport(behavior: .streamingWithFinal("纯豆包模式识别成功。"))
        let recorder = MockAudioSource()
        let recognizer = MockSpeechRecognizer(available: false)
        let auth = MockSpeechAuth(authorized: false)
        let config = try VolcengineRealtimeTranscriptionConfig(
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            useGzip: false
        )

        let transcriber = VolcengineHybridTranscriber(
            config: config,
            enableAppleSpeechFallback: false,
            recorder: recorder,
            speechRecognizer: recognizer,
            speechAuthorizationProvider: auth,
            transportFactory: { transport },
            storageLocations: testStorageLocations
        )

        XCTAssertTrue(transcriber.hasSpeechPermission)
        XCTAssertTrue(transcriber.isSpeechAvailable)

        let session = try await transcriber.startSession(language: Locale(identifier: "zh-Hans"))
        let finals = Mutex<[String]>([])
        let consumer = Task {
            for try await event in session.events() {
                if case .final(let r) = event {
                    finals.withLock { $0.append(r.text) }
                }
            }
        }

        for _ in 0..<12 {
            recorder.emit(makePCMBuffer(rate: 48_000, channels: 2, frames: 1000))
        }
        await transport.waitForOpenFrame()
        await session.stop()
        try await consumer.value

        XCTAssertEqual(finals.withLock { $0 }, ["纯豆包模式识别成功。"])
        XCTAssertTrue(recognizer.capturedContextualStrings.isEmpty)
    }

    func testRealtimeTranscriptBufferReplaceHandlesMultiSentenceUpdatesAndBounds() throws {
        var buffer = RealtimeTranscriptBuffer()
        try buffer.replace(itemID: "default", text: "第一句", isFinal: false)
        XCTAssertEqual(buffer.partialText, "第一句")
        try buffer.replace(itemID: "default", text: "第一句完整。", isFinal: true)
        XCTAssertEqual(buffer.partialText, "第一句完整。")
        // Next sentence arrives on the same itemID without throwing invalidEvent
        try buffer.replace(itemID: "default", text: "第一句完整。第二句", isFinal: false)
        XCTAssertEqual(buffer.partialText, "第一句完整。第二句")
        try buffer.replace(itemID: "default", text: "第一句完整。第二句也完成。", isFinal: true)
        try buffer.commit(itemID: "default")
        XCTAssertEqual(buffer.finalText, "第一句完整。第二句也完成。")

        // Empty last packet preserves previously finalized cumulative transcript
        var emptyTail = RealtimeTranscriptBuffer()
        try emptyTail.replace(itemID: "default", text: "已识别终稿。", isFinal: true)
        try emptyTail.commit(itemID: "default")
        try emptyTail.finalizeReplacement(itemID: "default", text: "")
        XCTAssertEqual(emptyTail.finalText, "已识别终稿。")
    }

    func testVolcengineHybridTranscriberSupportsOptionalEmptyAckHandshakeAndGzipFrames() async throws {
        let transport = MockSAUCTransport(behavior: .emptyAckThenGzipFinal("gzip 压缩帧收发成功。"))
        let recorder = MockAudioSource()
        let recognizer = MockSpeechRecognizer(available: false)
        let auth = MockSpeechAuth(authorized: false)
        let config = try VolcengineRealtimeTranscriptionConfig(
            appID: "synthetic-app",
            accessToken: "synthetic-token",
            useGzip: true
        )

        let transcriber = VolcengineHybridTranscriber(
            config: config,
            enableAppleSpeechFallback: false,
            recorder: recorder,
            speechRecognizer: recognizer,
            speechAuthorizationProvider: auth,
            transportFactory: { transport },
            storageLocations: testStorageLocations
        )

        let session = try await transcriber.startSession(language: Locale(identifier: "zh-Hans"))
        let finals = Mutex<[String]>([])
        let consumer = Task {
            for try await event in session.events() {
                if case .final(let r) = event {
                    finals.withLock { $0.append(r.text) }
                }
            }
        }

        for _ in 0..<12 {
            recorder.emit(makePCMBuffer(rate: 48_000, channels: 2, frames: 1000))
        }
        await transport.waitForOpenFrame()
        await session.stop()
        try await consumer.value

        XCTAssertEqual(finals.withLock { $0 }, ["gzip 压缩帧收发成功。"])
    }

    // MARK: - Helpers

    private func decodeOpenFrameJSON(_ frame: RealtimeWireFrame) throws -> [String: Any] {
        guard case .binary(let packet) = frame else {
            XCTFail("Expected binary frame")
            throw RealtimeAdapterError.invalidFrame
        }
        let jsonData = Data(packet.dropFirst(8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
    }

    private func makePCMBuffer(rate: Double, channels: UInt32, frames: UInt32) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for ch in 0..<Int(channels) {
            for frame in 0..<Int(frames) {
                buffer.floatChannelData![ch][frame] = sin(Float(frame) * 0.08) * 0.15
            }
        }
        return buffer
    }
}

// MARK: - Deterministic Test Doubles

private actor MockSAUCTransport: RealtimeTranscriptionTransport {
    enum Behavior: Sendable {
        case multiSentenceNoReadyAck
        case echoFinal(String)
        case streamingWithFinal(String)
        case emptyAckThenGzipFinal(String)
        case serverErrorFrame0xF
    }

    private let behavior: Behavior
    private var pending: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false
    private(set) var capturedRequest: URLRequest?
    private(set) var receivedOpenFrame = false
    private(set) var capturedOpenPayload: Data?
    private(set) var totalAudioPayloadBytes = 0
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    init(behavior: Behavior) {
        self.behavior = behavior
    }

    func waitForOpenFrame() async {
        if receivedOpenFrame { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func connect(request: URLRequest) async throws {
        capturedRequest = request
    }

    func send(_ data: Data) async throws {
        guard data.count >= 8 else { return }
        let msgType = (data[1] >> 4) & 0x0F
        let flags = data[1] & 0x0F
        let payloadLen = Int(
            (UInt32(data[4]) << 24)
            | (UInt32(data[5]) << 16)
            | (UInt32(data[6]) << 8)
            | UInt32(data[7])
        )
        let payload = data.count >= 8 + payloadLen ? Data(data[8..<(8 + payloadLen)]) : Data()

        if msgType == 0x1 {
            receivedOpenFrame = true
            let compression = data[2] & 0x0F
            capturedOpenPayload = (compression == 0x1) ? (gunzip(payload) ?? payload) : payload
            let waiters = openWaiters
            openWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if case .emptyAckThenGzipFinal = behavior {
                enqueueSAUCJSON(#"{"result":{"text":""}}"#, flags: 0x0, compressed: true)
            } else if case .serverErrorFrame0xF = behavior {
                var errFrame = Data([0x11, 0xF0, 0x10, 0x00])
                var errCode = UInt32(45000001).bigEndian
                var errLen = UInt32(0).bigEndian
                errFrame.append(Data(bytes: &errCode, count: 4))
                errFrame.append(Data(bytes: &errLen, count: 4))
                enqueueRaw(errFrame)
            }
        } else if msgType == 0x2, (flags & 0x02) == 0 {
            totalAudioPayloadBytes += payload.count
            if case .streamingWithFinal = behavior, totalAudioPayloadBytes == payload.count {
                enqueueSAUCJSON(#"{"result":{"text":"今天讨论 VoxKit","utterances":[{"text":"今天讨论 VoxKit","definite":false}]}}"#, flags: 0x0)
            }
        } else if msgType == 0x2, (flags & 0x02) != 0 {
            switch behavior {
            case .multiSentenceNoReadyAck:
                enqueueSAUCJSON(#"{"result":{"text":"今天天气不错。我们去散步吧。","utterances":[{"text":"今天天气不错。","definite":true},{"text":"我们去散步吧。","definite":true}]}}"#, flags: 0x2)
            case .echoFinal(let text), .streamingWithFinal(let text):
                let escaped = text.replacingOccurrences(of: "\"", with: "\\\"")
                enqueueSAUCJSON("{\"result\":{\"text\":\"\(escaped)\",\"utterances\":[{\"text\":\"\(escaped)\",\"definite\":true}]}}", flags: 0x2)
            case .emptyAckThenGzipFinal(let text):
                let escaped = text.replacingOccurrences(of: "\"", with: "\\\"")
                enqueueSAUCJSON("{\"result\":{\"text\":\"\(escaped)\",\"utterances\":[{\"text\":\"\(escaped)\",\"definite\":true}]}}", flags: 0x2, compressed: true)
            case .serverErrorFrame0xF:
                break
            }
        }
    }

    func receive() async throws -> Data {
        if !pending.isEmpty { return pending.removeFirst() }
        if closed { throw RealtimeTranscriptionError.connectionFailed }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func close() async {
        closed = true
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume(throwing: RealtimeTranscriptionError.connectionFailed) }
    }

    func enqueueSAUCJSON(_ json: String, flags: UInt8, compressed: Bool = false) {
        let rawPayload = Data(json.utf8)
        let payload = compressed ? gzip(rawPayload) : rawPayload
        var frame = Data([0x11, 0x90 | (flags & 0x0F), compressed ? 0x11 : 0x10, 0x00])
        var length = UInt32(payload.count).bigEndian
        frame.append(Data(bytes: &length, count: 4))
        frame.append(payload)
        enqueueRaw(frame)
    }

    private func enqueueRaw(_ data: Data) {
        if !waiters.isEmpty {
            waiters.removeFirst().resume(returning: data)
        } else {
            pending.append(data)
        }
    }
}

private final class DynamicHintsBox: RecognitionHintsProviding, Sendable {
    private let words: Mutex<[String]>
    init(_ initial: [String]) { self.words = Mutex(initial) }
    func currentRecognitionHints() -> RecognitionHints {
        let list = words.withLock { $0 }
        return RecognitionHints(hotwords: list.map { HotwordEntry($0) }, maximumHotwords: max(list.count, 1))
    }
}

private struct MockSpeechAuth: SpeechAuthorizationProviding {
    let authorized: Bool
    func requestSpeechAuthorization() async -> Bool { authorized }
    var speechAuthorizationStatus: SFSpeechRecognizerAuthorizationStatus { authorized ? .authorized : .denied }
}

private final class MockSpeechRecognizer: SpeechRecognizing, Sendable {
    private struct CallbackState: Sendable {
        var handler: (@Sendable (RecognitionUpdate) -> Void)?
        var cancelled = false
    }
    private let available: Bool
    private let emitOnStart: String?
    private let emitFinalAfterStop: String?
    private let captured = Mutex<[[String]]>([])
    private let callbackState = Mutex(CallbackState())

    init(available: Bool = true, emitOnStart: String? = nil, emitFinalAfterStop: String? = nil) {
        self.available = available
        self.emitOnStart = emitOnStart
        self.emitFinalAfterStop = emitFinalAfterStop
    }

    var isAvailable: Bool { available }
    func isAvailable(for locale: Locale) -> Bool { available }
    var capturedContextualStrings: [[String]] { captured.withLock { $0 } }

    func recognitionTask(locale: Locale, request: SFSpeechAudioBufferRecognitionRequest,
                         handler: @escaping @Sendable (RecognitionUpdate) -> Void) throws -> any SpeechRecognitionTasking {
        captured.withLock { $0.append(request.contextualStrings) }
        callbackState.withLock { $0.handler = handler; $0.cancelled = false }
        if let emitOnStart {
            handler(RecognitionUpdate(text: emitOnStart, isFinal: false))
        }
        return MockSpeechTask(onCancel: { [weak self] in
            self?.callbackState.withLock { $0.cancelled = true }
        })
    }

    func deliverLateFinal() {
        let (handler, cancelled) = callbackState.withLock { ($0.handler, $0.cancelled) }
        guard !cancelled, let emitFinalAfterStop else { return }
        handler?(RecognitionUpdate(text: emitFinalAfterStop, isFinal: true))
    }
}

private final class MockSpeechTask: SpeechRecognitionTasking, Sendable {
    private let onCancel: @Sendable () -> Void
    init(onCancel: @escaping @Sendable () -> Void = {}) { self.onCancel = onCancel }
    func finish() {}
    func cancel() { onCancel() }
}

private final class MockAudioSource: AudioBufferSource, @unchecked Sendable { // Sendable: test double guards handler and state with NSLock.
    private struct BufferCallbackBox: @unchecked Sendable { // Sendable: test-only synchronous audio buffer callback box.
        let call: (AVAudioPCMBuffer) -> Void
    }
    private struct State: Sendable {
        var captureState: AudioCaptureState = .idle
        var handler: BufferCallbackBox?
        var stopped = false
        var stopWaiters: [CheckedContinuation<Void, Never>] = []
    }
    private let stateBox = Mutex(State())
    var state: AudioCaptureState { stateBox.withLock { $0.captureState } }
    var hasPermission: Bool { true }
    func requestPermission() async -> Bool { true }
    func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
    func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.finish() } }

    func waitForStop() async {
        await withCheckedContinuation { continuation in
            let alreadyStopped = stateBox.withLock { state -> Bool in
                if state.stopped { return true }
                state.stopWaiters.append(continuation)
                return false
            }
            if alreadyStopped { continuation.resume() }
        }
    }

    func start(bufferHandler: ((AVAudioPCMBuffer) -> Void)?) async throws {
        let box = bufferHandler.map(BufferCallbackBox.init)
        stateBox.withLock { $0.captureState = .recording; $0.handler = box; $0.stopped = false }
    }

    func startIfAllowed(shouldStart: @escaping @Sendable () -> Bool, bufferHandler: ((AVAudioPCMBuffer) -> Void)?) async throws {
        guard shouldStart() else { throw CancellationError() }
        let box = bufferHandler.map(BufferCallbackBox.init)
        stateBox.withLock { $0.captureState = .recording; $0.handler = box; $0.stopped = false }
    }

    func emit(_ buffer: AVAudioPCMBuffer) {
        let box = stateBox.withLock { $0.handler }
        box?.call(buffer)
    }

    func pause() { stateBox.withLock { $0.captureState = .paused } }
    func resume() { stateBox.withLock { $0.captureState = .recording } }

    func stop() -> URL? {
        let waiters = stateBox.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.captureState = .idle
            state.handler = nil
            state.stopped = true
            let w = state.stopWaiters
            state.stopWaiters.removeAll()
            return w
        }
        waiters.forEach { $0.resume() }
        return testStorageLocations.temporaryAudio.appendingPathComponent("mock-volc-\(UUID().uuidString).wav")
    }
}
