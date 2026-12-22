import Foundation
import Synchronization
import VoxCore
import VoxRefine
import XCTest
@testable import VoxLLM

final class OpenAICompatibleLLMProviderTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        var value: T?
    }

    private enum MockBehavior: Sendable {
        case response(HTTPURLResponse, Data)
        case redirect(statusCode: Int, location: URL)
        case chunks(HTTPURLResponse, [Data], delayNs: UInt64)
        case failure(any Error)
        case hangUntilCancelled
    }

    private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> MockBehavior)?
        nonisolated(unsafe) static var onStopLoading: (@Sendable () -> Void)?
        private let loadingTask = Mutex<Task<Void, Never>?>(nil)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }

            do {
                let behavior = try handler(request)
                switch behavior {
                case .response(let response, let data):
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                case .redirect(let statusCode, let location):
                    let response = HTTPURLResponse(
                        url: request.url!,
                        statusCode: statusCode,
                        httpVersion: nil,
                        headerFields: ["Location": location.absoluteString]
                    )!
                    var redirectedRequest = request
                    redirectedRequest.url = location
                    client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                case .chunks(let response, let chunks, let delayNs):
                    let task = Task<Void, Never> { @Sendable [weak self] in
                        guard let self else { return }
                        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        for chunk in chunks {
                            if Task.isCancelled { return }
                            if delayNs > 0 {
                                try? await Task.sleep(nanoseconds: delayNs)
                            }
                            if Task.isCancelled { return }
                            self.client?.urlProtocol(self, didLoad: chunk)
                        }
                        if !Task.isCancelled {
                            self.client?.urlProtocolDidFinishLoading(self)
                        }
                    }
                    loadingTask.withLock { $0 = task }
                case .failure(let error):
                    client?.urlProtocol(self, didFailWithError: error)
                case .hangUntilCancelled:
                    let response = HTTPURLResponse(
                        url: request.url!,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "text/event-stream"]
                    )!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    let task = Task<Void, Never> {
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                    }
                    loadingTask.withLock { $0 = task }
                }
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {
            loadingTask.withLock { task in
                task?.cancel()
                task = nil
            }
            Self.onStopLoading?()
        }
    }

    override func tearDown() {
        super.tearDown()
        MockURLProtocol.handler = nil
        MockURLProtocol.onStopLoading = nil
    }

    // MARK: - Config URL Policy & Normalization

    func testChatCompletionsURLNormalization() {
        let cases: [(String, String)] = [
            ("http://127.0.0.1:11434", "http://127.0.0.1:11434/v1/chat/completions"),
            ("http://127.0.0.1:11434/", "http://127.0.0.1:11434/v1/chat/completions"),
            ("http://127.0.0.1:11434/v1", "http://127.0.0.1:11434/v1/chat/completions"),
            ("http://127.0.0.1:11434/v1/", "http://127.0.0.1:11434/v1/chat/completions"),
            ("http://127.0.0.1:11434/v1/chat/completions", "http://127.0.0.1:11434/v1/chat/completions"),
            ("http://localhost:1234/v1/chat/completions/", "http://localhost:1234/v1/chat/completions"),
            ("https://api.example.invalid/proxy", "https://api.example.invalid/proxy/v1/chat/completions"),
            ("https://api.example.invalid/proxy/v1", "https://api.example.invalid/proxy/v1/chat/completions"),
            ("https://api.example.invalid/proxy/v1/chat/completions", "https://api.example.invalid/proxy/v1/chat/completions"),
        ]

        for (raw, expected) in cases {
            let config = OpenAICompatibleLLMConfig(
                baseURL: URL(string: raw)!,
                model: "qwen3:4b"
            )
            XCTAssertEqual(config.chatCompletionsURL().absoluteString, expected, "Failed for \(raw)")
        }
    }

    func testSecurityPolicyAllowsHTTPSAndLoopbackHTTPAndRejectsRemoteHTTP() {
        let allowedLoopback = [
            "http://localhost:11434",
            "http://127.0.0.1:11434/v1",
            "http://[::1]:11434/v1/chat/completions",
            "HTTP://LOCALHOST:8080",
        ]
        for raw in allowedLoopback {
            let config = OpenAICompatibleLLMConfig(baseURL: URL(string: raw)!, model: "qwen3:4b")
            XCTAssertTrue(config.isLoopbackEndpoint, "Expected loopback for \(raw)")
            XCTAssertTrue(config.isValid, "Expected valid for \(raw)")
            let provider = OpenAICompatibleLLMProvider(config: config)
            XCTAssertTrue(provider.isAvailable, "Expected available for \(raw)")
        }

        let allowedRemoteHTTPS = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "https://api.example.invalid/v1")!,
            model: "gpt-4o-mini"
        )
        XCTAssertFalse(allowedRemoteHTTPS.isLoopbackEndpoint)
        XCTAssertTrue(allowedRemoteHTTPS.isValid)
        XCTAssertTrue(OpenAICompatibleLLMProvider(config: allowedRemoteHTTPS).isAvailable)

        let rejected = [
            "http://example.invalid/v1",
            "http://192.168.1.10:11434/v1",
            "http://10.0.0.2:11434",
            "http://127.0.0.2:11434",
            "http://user:pass@localhost:11434",
            "https://user:pass@api.example.invalid/v1",
            "ftp://localhost:11434",
        ]
        for raw in rejected {
            let config = OpenAICompatibleLLMConfig(baseURL: URL(string: raw)!, model: "qwen3:4b")
            XCTAssertFalse(config.isValid, "Expected invalid for \(raw)")
            let provider = OpenAICompatibleLLMProvider(config: config)
            XCTAssertFalse(provider.isAvailable, "Expected unavailable for \(raw)")
        }

        let emptyModel = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "   "
        )
        XCTAssertFalse(emptyModel.isValid)
        XCTAssertFalse(OpenAICompatibleLLMProvider(config: emptyModel).isAvailable)
    }

    func testConfigDescriptionAndMirrorRedactAPIKey() {
        let secret = "sk-synthetic-secret-key-99999"
        let withKey = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "https://api.example.invalid/v1")!,
            model: "qwen3:4b",
            apiKey: Credential(rawValue: secret)
        )
        XCTAssertFalse(withKey.description.contains(secret))
        XCTAssertFalse(withKey.debugDescription.contains(secret))
        XCTAssertTrue(withKey.description.contains("<redacted>"))
        let mirrorText = withKey.customMirror.children.map { "\($0.label ?? ""):\($0.value)" }.joined(separator: ",")
        XCTAssertFalse(mirrorText.contains(secret))
        XCTAssertTrue(mirrorText.contains("<redacted>"))

        let withoutKey = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "qwen3:4b",
            apiKey: nil as Credential?
        )
        XCTAssertTrue(withoutKey.description.contains("apiKey: none"))
        XCTAssertNil(withoutKey.effectiveAPIKey)

        let whitespaceKey = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "qwen3:4b",
            apiKey: "   \n  "
        )
        XCTAssertNil(whitespaceKey.effectiveAPIKey)
    }

    func testProviderConfigRoundTrip() {
        let original = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b",
            apiKey: Credential(rawValue: "synthetic-token"),
            timeoutInterval: 45,
            maxTokens: 1024,
            temperature: 0.1
        )
        let providerConfig = original.providerConfig
        XCTAssertEqual(providerConfig.providerType, .openAICompatible)
        let restored = OpenAICompatibleLLMConfig(providerConfig: providerConfig)
        XCTAssertEqual(restored, original)
    }

    // MARK: - Non-Streaming Completion

    func testCompleteWithoutAPIKeyOmitsAuthorizationHeaderAndUsesStandardFields() async throws {
        let capturedRequest = Box<URLRequest>()
        let capturedBody = Box<Data>()

        MockURLProtocol.handler = { request in
            capturedRequest.value = request
            capturedBody.value = Self.extractBody(from: request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"choices":[{"finish_reason":"stop","message":{"content":"今天天气不错。"}}]}"#
            return .response(response, Data(payload.utf8))
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "qwen3:4b",
            apiKey: nil as Credential?,
            timeoutInterval: 25,
            maxTokens: 512,
            temperature: 0.15
        )
        let logger = CanaryLogger()
        let provider = OpenAICompatibleLLMProvider(config: config, logger: logger, session: makeSession())
        let prompt = "PRIVATE_USER_PROMPT_SENTINEL"
        let output = try await provider.complete(prompt: prompt)

        XCTAssertEqual(output, "今天天气不错。")
        let request = try XCTUnwrap(capturedRequest.value)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.timeoutInterval, 25, accuracy: 0.1)

        let bodyData = try XCTUnwrap(capturedBody.value)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "qwen3:4b")
        XCTAssertEqual(json["max_tokens"] as? Int, 512)
        XCTAssertEqual(try XCTUnwrap(json["temperature"] as? Double), 0.15, accuracy: 0.0001)
        XCTAssertNil(json["max_completion_tokens"])
        XCTAssertNil(json["reasoning_effort"])
        XCTAssertNil(json["stream"])

        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"] as? String, "system")
        XCTAssertEqual(messages[1]["role"] as? String, "user")
        XCTAssertEqual(messages[1]["content"] as? String, prompt)

        XCTAssertTrue(logger.assertNoCanaryLeak(canaryStrings: [prompt, output]))
    }

    func testCompleteWithAPIKeySendsBearerHeaderAndStripsThinkTagsAndSupportsArrayContent() async throws {
        let capturedRequest = Box<URLRequest>()
        let secret = "sk-synthetic-bearer-token"

        MockURLProtocol.handler = { request in
            capturedRequest.value = request
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"choices":[{"finish_reason":"stop","message":{"content":[{"type":"text","text":"<think>internal reasoning</think>\n"},{"type":"text","text":"精炼后的最终文本。"}]}}]}"#
            return .response(response, Data(payload.utf8))
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "https://api.example.invalid/v1")!,
            model: "qwen3:4b",
            apiKey: Credential(rawValue: secret)
        )
        let logger = CanaryLogger()
        let provider = OpenAICompatibleLLMProvider(config: config, logger: logger, session: makeSession())
        let output = try await provider.complete(prompt: "raw speech")

        XCTAssertEqual(output, "精炼后的最终文本。")
        XCTAssertEqual(capturedRequest.value?.value(forHTTPHeaderField: "Authorization"), "Bearer \(secret)")
        XCTAssertTrue(logger.assertNoCanaryLeak(canaryStrings: [secret, "raw speech", "精炼后的最终文本。", "internal reasoning"]))
    }

    // MARK: - SSE Streaming

    func testCompleteStreamingParsesChunkedSSEStripsThinkTagsAndStopsAtDone() async throws {
        let capturedRequest = Box<URLRequest>()
        let capturedBody = Box<Data>()

        MockURLProtocol.handler = { request in
            capturedRequest.value = request
            capturedBody.value = Self.extractBody(from: request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            let sseChunks = [
                "data: {\"choices\":[{\"delta\":{\"content\":\"<thi\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"nk>secret thought</th\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"ink>\\n你好\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"，世界\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"！\"}}]}\n\n",
                "data: [DONE]\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"SHOULD_NOT_APPEAR\"}}]}\n\n",
            ].map { Data($0.utf8) }
            return .chunks(response, sseChunks, delayNs: 5_000_000)
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://localhost:11434/v1")!,
            model: "qwen3:4b"
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())
        let stream = try await provider.completeStreaming(prompt: "hello")

        var chunks: [String] = []
        for try await chunk in stream {
            chunks.append(chunk)
        }

        XCTAssertEqual(chunks.joined(), "你好，世界！")
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertEqual(capturedRequest.value?.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let body = try XCTUnwrap(capturedBody.value)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["stream"] as? Bool, true)
    }

    func testCompleteStreamingSupportsTaskCancellation() async throws {
        let stopExpectation = expectation(description: "URLProtocol stopLoading invoked on cancellation")
        let fulfilled = Mutex(false)
        MockURLProtocol.onStopLoading = {
            let shouldFulfill = fulfilled.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            if shouldFulfill {
                stopExpectation.fulfill()
            }
        }
        MockURLProtocol.handler = { _ in
            .hangUntilCancelled
        }

        let session = makeSession()
        defer {
            MockURLProtocol.onStopLoading = nil
            session.invalidateAndCancel()
        }
        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "qwen3:4b"
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: session)
        let stream = try await provider.completeStreaming(prompt: "cancel me")

        let consumer = Task {
            for try await _ in stream {}
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        consumer.cancel()

        await fulfillment(of: [stopExpectation], timeout: 3.0)
        do {
            try await consumer.value
        } catch is CancellationError {
            // Expected cancellation.
        }
    }

    func testAnalyzeIntentAndToneWithThinkTagStripping() async throws {
        let callIndex = Mutex(0)
        MockURLProtocol.handler = { request in
            let current = callIndex.withLock { idx -> Int in
                defer { idx += 1 }
                return idx
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload: String
            if current == 0 {
                payload = #"{"choices":[{"finish_reason":"stop","message":{"content":"<think>analyzing intent</think>```json\n{\"intent\":\"polish\",\"confidence\":0.9,\"params\":{\"targetLanguage\":null},\"entities\":[\"VoxKit\"],\"tags\":[\"tech\"]}\n```"}}]}"#
            } else {
                payload = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"tone\":\"formal\",\"confidence\":0.85}"}}]}"#
            }
            return .response(response, Data(payload.utf8))
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "qwen3:4b"
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())
        let analysis = try await provider.analyze(
            AnalysisRequest(text: "请润色这段技术文档"),
            steps: Set(AnalysisStep.allCases)
        )

        XCTAssertEqual(analysis.intent?.intent, .polish)
        XCTAssertEqual(analysis.entities, ["VoxKit"])
        XCTAssertEqual(analysis.tags, ["tech"])
        XCTAssertEqual(analysis.tone?.tone, .formal)
    }

    func testThinkTagStreamFilterPreservesAngleBracketsAndDropsUnclosedThink() {
        var filter = OpenAICompatibleLLMProvider.ThinkTagStreamFilter()
        let pieces = ["a <", " b <", "c", " <think>hidden", " still hidden"]
        let emitted = pieces.map { filter.process($0) }.joined() + filter.finish()
        XCTAssertEqual(emitted, "a < b <c ")

        var trailingBracket = OpenAICompatibleLLMProvider.ThinkTagStreamFilter()
        let emitted2 = trailingBracket.process("x <") + trailingBracket.finish()
        XCTAssertEqual(emitted2, "x <")
    }

    func testBatchAndStreamingRejectHTTPRedirectsWithoutFollowingDestination() async throws {
        let visitedURLs = Mutex<[String]>([])
        MockURLProtocol.handler = { request in
            let urlString = request.url?.absoluteString ?? ""
            visitedURLs.withLock { $0.append(urlString) }
            if urlString.contains("127.0.0.1") {
                return .redirect(
                    statusCode: 307,
                    location: URL(string: "http://example.invalid/v1/chat/completions")!
                )
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return .response(response, Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"should not follow"}}]}"#.utf8))
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "qwen3:4b",
            apiKey: Credential(rawValue: "sk-secret")
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())

        do {
            _ = try await provider.complete(prompt: "PRIVATE_TEXT")
            XCTFail("Expected batch redirect rejection")
        } catch let error as VoxKitError {
            XCTAssertEqual(error, .llmRequestFailed(reason: .reason("redirect_rejected")))
        }

        do {
            let stream = try await provider.completeStreaming(prompt: "PRIVATE_TEXT")
            for try await _ in stream {}
            XCTFail("Expected streaming redirect rejection")
        } catch let error as VoxKitError {
            XCTAssertEqual(error, .llmRequestFailed(reason: .reason("redirect_rejected")))
        }

        let urls = visitedURLs.withLock { $0 }
        XCTAssertFalse(urls.contains { $0.contains("example.invalid") })
    }

    func testStreamingRejectsUnsuccessfulFinishReasonsAndPrematureEOF() async throws {
        let invalidStreams: [(String, [String])] = [
            (
                "length finish_reason",
                [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n",
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\n",
                    "data: [DONE]\n\n",
                ]
            ),
            (
                "content_filter finish_reason",
                [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n",
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}]}\n\n",
                    "data: [DONE]\n\n",
                ]
            ),
            (
                "premature EOF without finish_reason or [DONE]",
                [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n",
                ]
            ),
            (
                "empty stream with only [DONE]",
                [
                    "data: [DONE]\n\n",
                ]
            ),
        ]

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b"
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())

        for (label, lines) in invalidStreams {
            MockURLProtocol.handler = { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return .chunks(response, lines.map { Data($0.utf8) }, delayNs: 0)
            }

            do {
                let stream = try await provider.completeStreaming(prompt: "hello")
                for try await _ in stream {}
                XCTFail("Expected llmResponseInvalid for \(label)")
            } catch let error as VoxKitError {
                XCTAssertEqual(error, .llmResponseInvalid, "Unexpected error for \(label)")
            }
        }
    }

    func testStreamingAcceptsStopFinishReasonWithoutDoneSentinel() async throws {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            let lines = [
                "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"。\"},\"finish_reason\":\"stop\"}]}\n\n",
            ]
            return .chunks(response, lines.map { Data($0.utf8) }, delayNs: 0)
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b"
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())
        let stream = try await provider.completeStreaming(prompt: "hello")
        var collected = ""
        for try await chunk in stream {
            collected += chunk
        }
        XCTAssertEqual(collected, "你好。")
    }

    func testStreamingIgnoresReasoningContentEmptyDeltasLeadingWhitespaceAndPreservesTrailingPunctuation() async throws {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            let lines = [
                "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"先思考一下\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"   \\n\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"  今天\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"天气\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"很好\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"。\"},\"finish_reason\":\"stop\"}]}\n\n",
                "data: [DONE]\n\n",
            ]
            return .chunks(response, lines.map { Data($0.utf8) }, delayNs: 0)
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b"
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())
        let stream = try await provider.completeStreaming(prompt: "今天天气很好")
        var chunks: [String] = []
        for try await chunk in stream {
            chunks.append(chunk)
        }
        XCTAssertEqual(chunks, ["今天", "天气", "很好", "。"])
        XCTAssertEqual(chunks.joined(), "今天天气很好。")
    }

    // MARK: - Error Mapping & Privacy

    func testHTTPAndTransportErrorMappingDoesNotLeakBodyOrSecret() async throws {
        let secret = "sk-do-not-leak-in-error"
        let privateEcho = "PRIVATE_USER_ECHO_BODY"

        let cases: [(MockBehavior, VoxKitError)] = [
            (
                .response(
                    HTTPURLResponse(url: URL(string: "http://127.0.0.1:11434/v1/chat/completions")!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                    Data("{\"error\":\"\(privateEcho) \(secret)\"}".utf8)
                ),
                .llmInvalidAPIKey
            ),
            (
                .response(
                    HTTPURLResponse(url: URL(string: "http://127.0.0.1:11434/v1/chat/completions")!, statusCode: 403, httpVersion: nil, headerFields: nil)!,
                    Data("{\"error\":\"\(privateEcho)\"}".utf8)
                ),
                .llmInvalidAPIKey
            ),
            (
                .response(
                    HTTPURLResponse(url: URL(string: "http://127.0.0.1:11434/v1/chat/completions")!, statusCode: 404, httpVersion: nil, headerFields: nil)!,
                    Data("{\"error\":\"model missing \(privateEcho)\"}".utf8)
                ),
                .llmRequestFailed(reason: .reason("model_not_found"))
            ),
            (
                .response(
                    HTTPURLResponse(url: URL(string: "http://127.0.0.1:11434/v1/chat/completions")!, statusCode: 429, httpVersion: nil, headerFields: nil)!,
                    Data("{\"error\":\"\(privateEcho)\"}".utf8)
                ),
                .llmQuotaExceeded
            ),
            (
                .failure(URLError(.cannotConnectToHost)),
                .llmRequestFailed(reason: .reason("connection_refused"))
            ),
            (
                .failure(URLError(.timedOut)),
                .llmOperationTimeout
            ),
        ]

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            model: "missing-model",
            apiKey: Credential(rawValue: secret)
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())

        for (behavior, expectedError) in cases {
            MockURLProtocol.handler = { _ in behavior }
            do {
                _ = try await provider.complete(prompt: privateEcho)
                XCTFail("Expected error \(expectedError)")
            } catch let error as VoxKitError {
                XCTAssertEqual(error, expectedError)
                XCTAssertFalse(String(describing: error).contains(privateEcho))
                XCTAssertFalse(String(describing: error).contains(secret))
                XCTAssertFalse((error.errorDescription ?? "").contains(privateEcho))
                XCTAssertFalse((error.errorDescription ?? "").contains(secret))
            } catch {
                XCTFail("Unexpected error type: \(error)")
            }
        }
    }

    func testDefaultLLMServiceRoutesToOpenAICompatibleAndSupportsHotwordRefinementAndMerger() async throws {
        let capturedPrompt = Box<String>()
        MockURLProtocol.handler = { request in
            if let data = Self.extractBody(from: request),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let messages = json["messages"] as? [[String: Any]],
               let userContent = messages.last?["content"] as? String {
                capturedPrompt.value = userContent
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"text\":\"使用 VoxKit 本地精炼。\"}"}}]}"#
            return .response(response, Data(payload.utf8))
        }

        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b"
        )
        let provider = OpenAICompatibleLLMProvider(config: config, session: makeSession())
        let service = DefaultLLMService(providers: [.openAICompatible: provider])
        try service.setProvider(config.providerConfig)
        service.setSkipContentAnalysis(true)

        XCTAssertEqual(service.currentProviderType, .openAICompatible)
        let valid = await service.validateCurrentProvider()
        XCTAssertTrue(valid)

        let request = RefinementRequest(
            text: "使用 vox kit 本地精炼",
            context: RefinementContext(matchedHotwords: [HotwordEntry("VoxKit")])
        )
        let refined = try await service.refine(request)
        XCTAssertEqual(refined.refinedText, "使用 VoxKit 本地精炼。")
        XCTAssertTrue(capturedPrompt.value?.contains("VoxKit") == true)

        // Verify LLMTranscriptionMerger works seamlessly with OpenAICompatibleLLMProvider.
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"choices":[{"finish_reason":"stop","message":{"content":"我们需要接入 Swift 包。"}}]}"#
            return .response(response, Data(payload.utf8))
        }
        let merger = LLMTranscriptionMerger(provider: provider)
        let merged = try await merger.merge(appleSpeech: "我们需要接入手飞特包", whisper: "我们需要接入斯威夫特包")
        XCTAssertEqual(merged, "我们需要接入 Swift 包。")
    }

    // MARK: - Helpers

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func extractBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }

        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read < 0 { return nil }
            if read == 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
