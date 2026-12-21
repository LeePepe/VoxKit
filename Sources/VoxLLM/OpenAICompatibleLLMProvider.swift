import Foundation
import Synchronization
import VoxCore
import VoxRefine

/// Generic OpenAI-compatible Chat Completions LLM provider.
///
/// Works with local loopback HTTP gateways (`http://127.0.0.1:<port>`, `http://localhost:<port>`,
/// `http://[::1]:<port>` such as Ollama, LM Studio, LiteLLM, or a local reverse proxy) as well as
/// remote `https://` OpenAI-compatible endpoints.
///
/// - API key is optional: when omitted or empty, no `Authorization` header is sent.
/// - Sends standard OpenAI fields (`model`, `messages`, `temperature`, `max_tokens`, and `stream` when streaming).
/// - Supports both non-streaming (`complete` / `refine`) and SSE streaming (`completeStreaming` / `refineStreaming`).
/// - Strips `<think>...</think>` reasoning blocks so internal thinking never leaks to user output.
/// - Never logs or exposes API keys, user input text, or server response bodies in logs or errors.
public final class OpenAICompatibleLLMProvider: LLMProvider, Sendable {

    public let providerType: LLMProviderType = .openAICompatible
    public let config: LLMProviderConfig
    public let endpointConfig: OpenAICompatibleLLMConfig?

    private let logger: any VoxLogger
    private let session: URLSession
    private let redirectDelegate = RedirectBlockingDelegate()
    private let activeTasks = Mutex<[UUID: Task<Void, Never>]>([:])

    private final class RedirectBlockingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            // Reject all redirects so POST bodies and Authorization headers can never be
            // forwarded across schemes/hosts (e.g., loopback HTTP -> remote plaintext HTTP).
            completionHandler(nil)
        }
    }

    public init(
        config: OpenAICompatibleLLMConfig,
        logger: (any VoxLogger)? = nil,
        session: URLSession = .shared
    ) {
        self.endpointConfig = config
        self.config = config.providerConfig
        self.logger = logger ?? NoopVoxLogger()
        self.session = session
    }

    public init(
        config: LLMProviderConfig,
        logger: (any VoxLogger)? = nil,
        session: URLSession = .shared
    ) {
        self.config = config
        self.endpointConfig = OpenAICompatibleLLMConfig(providerConfig: config)
        self.logger = logger ?? NoopVoxLogger()
        self.session = session
    }

    public var isAvailable: Bool {
        endpointConfig?.isValid ?? false
    }

    public func validate() async throws {
        guard isAvailable else {
            throw VoxKitError.llmProviderNotConfigured
        }
    }

    public func cancel() {
        let tasks = activeTasks.withLock { storage -> [Task<Void, Never>] in
            let current = Array(storage.values)
            storage.removeAll()
            return current
        }
        for task in tasks {
            task.cancel()
        }
    }

    // MARK: - Completion

    public func complete(prompt: String) async throws -> String {
        try await validate()

        let instruction = "Based on the user's voice text, provide the actual needed text. Output only the processed text without any explanation."
        return try await requestChatCompletion(
            userPrompt: prompt,
            instruction: instruction,
            temperature: endpointConfig?.temperature ?? 0.2
        )
    }

    public func completeStreaming(prompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await validate()
        guard let endpointConfig else {
            throw VoxKitError.llmProviderNotConfigured
        }

        let instruction = "Based on the user's voice text, provide the actual needed text. Output only the processed text without any explanation."
        let request = try buildRequest(
            config: endpointConfig,
            userPrompt: prompt,
            instruction: instruction,
            temperature: endpointConfig.temperature,
            stream: true
        )

        logger.log(.debug, "OpenAI-compatible streaming request started", fields: [.int("prompt_length", prompt.count)])

        let taskID = UUID()
        let session = self.session
        let redirectDelegate = self.redirectDelegate
        let logger = self.logger

        return AsyncThrowingStream { continuation in
            let task = Task { @Sendable [weak self] in
                defer {
                    self?.unregisterTask(id: taskID)
                }
                do {
                    try Task.checkCancellation()
                    let (bytes, response) = try await Self.performBytes(
                        session: session,
                        request: request,
                        delegate: redirectDelegate
                    )
                    try Task.checkCancellation()

                    guard let http = response as? HTTPURLResponse else {
                        throw VoxKitError.llmRequestFailed(reason: .reason("invalid_http_response"))
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        throw Self.mapHTTPStatusError(http.statusCode)
                    }

                    var thinkFilter = ThinkTagStreamFilter()
                    var emittedAny = false
                    var sawDone = false
                    var sawStopFinishReason = false

                    for try await rawLine in bytes.lines {
                        try Task.checkCancellation()
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !line.isEmpty else { continue }
                        guard line.hasPrefix("data:") else { continue }

                        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" {
                            sawDone = true
                            break
                        }
                        guard let data = payload.data(using: .utf8) else { continue }
                        if let chunk = try? JSONDecoder().decode(ChatCompletionStreamChunk.self, from: data),
                           let choice = chunk.choices.first {
                            if let finishReason = choice.finish_reason, !finishReason.isEmpty {
                                guard finishReason == "stop" else {
                                    throw VoxKitError.llmResponseInvalid
                                }
                                sawStopFinishReason = true
                            }
                            if let deltaText = choice.delta?.resolvedText, !deltaText.isEmpty {
                                let filtered = thinkFilter.process(deltaText)
                                if !filtered.isEmpty {
                                    emittedAny = true
                                    continuation.yield(filtered)
                                }
                            }
                        }
                    }

                    try Task.checkCancellation()
                    guard sawDone || sawStopFinishReason else {
                        throw VoxKitError.llmResponseInvalid
                    }
                    let trailing = thinkFilter.finish()
                    if !trailing.isEmpty {
                        emittedAny = true
                        continuation.yield(trailing)
                    }

                    guard emittedAny else {
                        throw VoxKitError.llmResponseInvalid
                    }

                    logger.log(.info, "OpenAI-compatible streaming completed", fields: [])
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    let mapped = Self.mapTransportError(error)
                    logger.log(.error, "OpenAI-compatible streaming failed", fields: [])
                    continuation.finish(throwing: mapped)
                }
            }

            self.registerTask(id: taskID, task: task)
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                self?.unregisterTask(id: taskID)
            }
        }
    }

    // MARK: - Analysis

    public func analyze(_ request: AnalysisRequest, steps: Set<AnalysisStep>) async throws -> PartialAnalysis {
        try await validate()
        guard !steps.isEmpty else { return PartialAnalysis() }

        var result = PartialAnalysis()

        let intentRelatedSteps = steps.intersection([.intent, .entities, .tags, .params])
        if !intentRelatedSteps.isEmpty {
            let intent = try await analyzeIntent(request.text)
            if steps.contains(.intent) { result.intent = intent }
            if steps.contains(.entities) { result.entities = intent.entities }
            if steps.contains(.tags) { result.tags = intent.tags }
            if steps.contains(.params) { result.params = intent.params }
        }

        if steps.contains(.tone) {
            result.tone = try await analyzeTone(request.text)
        }

        return result
    }

    // MARK: - Refinement

    public func refine(_ request: RefinementRequest) async throws -> RefinementResponse {
        let refined = try await complete(prompt: request.text)
        return RefinementResponse(
            originalText: request.text,
            refinedText: refined,
            intentAnalysis: .init(),
            toneAnalysis: .init(),
            missingAnalysisSteps: Set(AnalysisStep.allCases)
        )
    }

    public func refineStreaming(_ request: RefinementRequest) async throws -> AsyncThrowingStream<String, Error> {
        try await completeStreaming(prompt: request.text)
    }

    // MARK: - Task Tracking

    private func registerTask(id: UUID, task: Task<Void, Never>) {
        activeTasks.withLock { $0[id] = task }
    }

    private func unregisterTask(id: UUID) {
        activeTasks.withLock { _ = $0.removeValue(forKey: id) }
    }

    // MARK: - Request / Response Types

    private struct ChatCompletionRequest: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }

        let model: String
        let messages: [Message]
        let temperature: Double
        let max_tokens: Int
        let stream: Bool?
    }

    private enum MessageContent: Decodable {
        case string(String)
        case parts([ContentPart])

        struct ContentPart: Decodable {
            let type: String?
            let text: String?
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                self = .string(text)
                return
            }
            if let parts = try? container.decode([ContentPart].self) {
                self = .parts(parts)
                return
            }
            if container.decodeNil() {
                self = .string("")
                return
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported content shape")
        }

        var textValue: String {
            switch self {
            case .string(let text):
                return text
            case .parts(let parts):
                return parts.compactMap(\.text).joined()
            }
        }
    }

    private struct ChatCompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: MessageContent?
                let contents: [MessageContent.ContentPart]?

                var resolvedText: String? {
                    if let contentText = content?.textValue, !contentText.isEmpty {
                        return contentText
                    }
                    if let contents {
                        let merged = contents.compactMap(\.text).joined()
                        if !merged.isEmpty { return merged }
                    }
                    return nil
                }
            }

            let message: Message
            let finish_reason: String?
        }

        let choices: [Choice]
    }

    private struct ChatCompletionStreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: MessageContent?

                var resolvedText: String? {
                    content?.textValue
                }
            }

            let delta: Delta?
            let finish_reason: String?
        }

        let choices: [Choice]
    }

    // MARK: - HTTP Execution

    private func buildRequest(
        config: OpenAICompatibleLLMConfig,
        userPrompt: String,
        instruction: String,
        temperature: Double,
        stream: Bool
    ) throws -> URLRequest {
        let endpoint = config.chatCompletionsURL()
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if stream {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        if let apiKey = config.effectiveAPIKey {
            request.setValue("Bearer \(apiKey.rawValue)", forHTTPHeaderField: "Authorization")
        }

        let payload = ChatCompletionRequest(
            model: config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            messages: [
                .init(role: "system", content: instruction),
                .init(role: "user", content: userPrompt),
            ],
            temperature: temperature,
            max_tokens: config.maxTokens,
            stream: stream ? true : nil
        )
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }

    private func requestChatCompletion(
        userPrompt: String,
        instruction: String,
        temperature: Double
    ) async throws -> String {
        guard let endpointConfig, endpointConfig.isValid else {
            throw VoxKitError.llmProviderNotConfigured
        }

        let request = try buildRequest(
            config: endpointConfig,
            userPrompt: userPrompt,
            instruction: instruction,
            temperature: temperature,
            stream: false
        )

        logger.log(.debug, "OpenAI-compatible completion request started", fields: [.int("prompt_length", userPrompt.count)])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: redirectDelegate)
        } catch {
            throw Self.mapTransportError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw VoxKitError.llmRequestFailed(reason: .reason("invalid_http_response"))
        }

        guard (200..<300).contains(http.statusCode) else {
            throw Self.mapHTTPStatusError(http.statusCode)
        }

        let decoded: ChatCompletionResponse
        do {
            decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        } catch {
            throw VoxKitError.llmResponseInvalid
        }

        guard let choice = decoded.choices.first else {
            throw VoxKitError.llmResponseInvalid
        }
        guard choice.finish_reason == nil || choice.finish_reason == "" || choice.finish_reason == "stop" else {
            throw VoxKitError.llmResponseInvalid
        }

        guard let rawText = choice.message.resolvedText else {
            throw VoxKitError.llmResponseInvalid
        }

        let cleaned = Self.stripThinkTags(rawText)
        guard !cleaned.isEmpty else {
            throw VoxKitError.llmResponseInvalid
        }

        logger.log(.info, "OpenAI-compatible completion succeeded", fields: [])
        return cleaned
    }

    private static func performBytes(
        session: URLSession,
        request: URLRequest,
        delegate: any URLSessionTaskDelegate
    ) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try await session.bytes(for: request, delegate: delegate)
    }

    // MARK: - Error Mapping (Privacy-Safe, No Server Body or Secrets)

    private static func mapHTTPStatusError(_ statusCode: Int) -> VoxKitError {
        switch statusCode {
        case 300..<400:
            return .llmRequestFailed(reason: .reason("redirect_rejected"))
        case 401, 403:
            return .llmInvalidAPIKey
        case 404:
            return .llmRequestFailed(reason: .reason("model_not_found"))
        case 408, 504:
            return .llmOperationTimeout
        case 429:
            return .llmQuotaExceeded
        case 500..<600:
            return .llmRequestFailed(reason: .reason("server_error"))
        default:
            return .llmRequestFailed(reason: .reason("http_status"))
        }
    }

    private static func mapTransportError(_ error: any Error) -> any Error {
        if error is CancellationError {
            return error
        }
        if let voxError = error as? VoxKitError {
            return voxError
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return CancellationError()
            case .timedOut:
                return VoxKitError.llmOperationTimeout
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed:
                return VoxKitError.llmRequestFailed(reason: .reason("connection_refused"))
            default:
                return VoxKitError.llmRequestFailed(reason: .reason("transport_error"))
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCancelled:
                return CancellationError()
            case NSURLErrorTimedOut:
                return VoxKitError.llmOperationTimeout
            case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost:
                return VoxKitError.llmRequestFailed(reason: .reason("connection_refused"))
            default:
                return VoxKitError.llmRequestFailed(reason: .reason("transport_error"))
            }
        }
        return VoxKitError.llmRequestFailed(reason: .reason("transport_error"))
    }

    // MARK: - Think Tag Sanitization

    /// Strips `<think>...</think>` reasoning blocks (including unclosed trailing `<think>...`)
    /// commonly emitted by reasoning models such as Qwen3 / DeepSeek-R1.
    static func stripThinkTags(_ input: String) -> String {
        var result = input
        while let start = result.range(of: "<think>", options: .caseInsensitive) {
            if let end = result.range(of: "</think>", options: .caseInsensitive, range: start.upperBound..<result.endIndex) {
                result.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                result.removeSubrange(start.lowerBound..<result.endIndex)
                break
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Incremental stream filter that suppresses `<think>...</think>` blocks across arbitrary SSE chunk boundaries.
    struct ThinkTagStreamFilter: Sendable {
        private static let openTag = "<think>"
        private static let closeTag = "</think>"

        private var buffer: String = ""
        private var insideThink: Bool = false
        private var hasEmittedContent: Bool = false

        mutating func process(_ chunk: String) -> String {
            buffer.append(chunk)
            var output = ""

            while !buffer.isEmpty {
                if insideThink {
                    if let closeRange = buffer.range(of: Self.closeTag, options: .caseInsensitive) {
                        buffer.removeSubrange(buffer.startIndex..<closeRange.upperBound)
                        insideThink = false
                        continue
                    }
                    // Retain only a potential partial closing tag suffix.
                    let keep = Self.longestPartialTagSuffixLength(in: buffer, tag: Self.closeTag)
                    if buffer.count > keep {
                        let dropCount = buffer.count - keep
                        buffer.removeFirst(dropCount)
                    }
                    break
                } else {
                    if let openRange = buffer.range(of: Self.openTag, options: .caseInsensitive) {
                        let before = String(buffer[buffer.startIndex..<openRange.lowerBound])
                        output.append(emit(before))
                        buffer.removeSubrange(buffer.startIndex..<openRange.upperBound)
                        insideThink = true
                        continue
                    }
                    let keep = Self.longestPartialTagSuffixLength(in: buffer, tag: Self.openTag)
                    let safeCount = buffer.count - keep
                    if safeCount > 0 {
                        let endIdx = buffer.index(buffer.startIndex, offsetBy: safeCount)
                        let safe = String(buffer[buffer.startIndex..<endIdx])
                        output.append(emit(safe))
                        buffer.removeSubrange(buffer.startIndex..<endIdx)
                    }
                    break
                }
            }

            return output
        }

        mutating func finish() -> String {
            defer { buffer = "" }
            guard !insideThink, !buffer.isEmpty else { return "" }
            return emit(buffer)
        }

        private mutating func emit(_ text: String) -> String {
            guard !text.isEmpty else { return "" }
            if !hasEmittedContent {
                let trimmed = String(text.drop { $0.isWhitespace || $0.isNewline })
                if trimmed.isEmpty {
                    return ""
                }
                hasEmittedContent = true
                return trimmed
            }
            return text
        }

        private static func longestPartialTagSuffixLength(in text: String, tag: String) -> Int {
            let lowerText = text.lowercased()
            let lowerTag = tag.lowercased()
            let maxLen = min(lowerText.count, lowerTag.count - 1)
            guard maxLen > 0 else { return 0 }
            for length in stride(from: maxLen, through: 1, by: -1) {
                let prefix = lowerTag.prefix(length)
                if lowerText.hasSuffix(prefix) {
                    return length
                }
            }
            return 0
        }
    }

    // MARK: - Analysis Helpers

    private func analyzeIntent(_ text: String) async throws -> IntentAnalysis {
        let prompt = #"""
        你是一个语音意图识别助手。分析文本并返回 JSON（只输出 JSON，不要解释）。

        可能的 intent:
        self_correction, translate, polish, correct, summarize, expand

        JSON 格式：
        {
          "intent": "self_correction",
          "confidence": 0.0,
          "params": {
            "targetLanguage": null
          },
          "entities": [],
          "tags": []
        }

        文本：
        """\#(text)"""
        """#

        let raw = try await requestChatCompletion(
            userPrompt: prompt,
            instruction: "Return valid JSON only.",
            temperature: 0
        )

        let cleaned = normalizeJSON(raw)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return IntentAnalysis(intent: .selfCorrection, confidence: 0.5)
        }

        let intent = mapIntent(json["intent"] as? String)
        let confidence = max(0, min((json["confidence"] as? Double) ?? 0.5, 1))
        let paramsDict = json["params"] as? [String: Any]
        let params = IntentParams(targetLanguage: paramsDict?["targetLanguage"] as? String)
        let entities = (json["entities"] as? [String]) ?? []
        let tags = (json["tags"] as? [String]) ?? []

        return IntentAnalysis(
            intent: intent,
            confidence: confidence,
            params: params,
            entities: entities,
            tags: tags
        )
    }

    private func analyzeTone(_ text: String) async throws -> ToneAnalysis {
        let prompt = #"""
        你是一个语气识别助手。分析文本并返回 JSON（只输出 JSON，不要解释）。

        可能 tone: neutral, casual, formal, urgent, polite, frustrated

        JSON 格式：
        {"tone":"neutral","confidence":0.0}

        文本：
        """\#(text)"""
        """#

        let raw = try await requestChatCompletion(
            userPrompt: prompt,
            instruction: "Return valid JSON only.",
            temperature: 0
        )

        let cleaned = normalizeJSON(raw)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ToneAnalysis(tone: .neutral, confidence: 0.5)
        }

        let tone = mapTone(json["tone"] as? String)
        let confidence = max(0, min((json["confidence"] as? Double) ?? 0.5, 1))
        return ToneAnalysis(tone: tone, confidence: confidence)
    }

    private func normalizeJSON(_ raw: String) -> String {
        var text = Self.stripThinkTags(raw)
        if text.hasPrefix("```") {
            text = text
                .replacingOccurrences(of: "```json", with: "")
                .replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private func mapIntent(_ raw: String?) -> IntentKind {
        switch raw?.lowercased() {
        case "translate": return .translate
        case "polish": return .polish
        case "correct": return .correct
        case "summarize": return .summarize
        case "expand": return .expand
        default: return .selfCorrection
        }
    }

    private func mapTone(_ raw: String?) -> ToneKind {
        switch raw?.lowercased() {
        case "neutral": return .neutral
        case "casual": return .casual
        case "formal": return .formal
        case "urgent": return .urgent
        case "polite": return .polite
        case "frustrated": return .frustrated
        default: return .neutral
        }
    }
}
