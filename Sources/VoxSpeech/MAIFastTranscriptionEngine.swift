import Foundation
import VoxCore

/// Azure Speech Fast Transcription 支持的 MAI-Transcribe 模型版本。
public enum MAIFastTranscriptionModel: String, Sendable, Equatable, CaseIterable {
    case maiTranscribe2 = "MAI-Transcribe-2"
    case maiTranscribe25 = "MAI-Transcribe-2.5"

    /// 各版本允许的关键词偏置（phraseList.phrases）上限。
    public var maxPhraseCount: Int {
        switch self {
        case .maiTranscribe2: return 200
        case .maiTranscribe25: return 10_000
        }
    }
}

/// MAI-Transcribe 输出文本风格。
public enum MAITranscribeStyle: String, Sendable, Equatable, CaseIterable {
    /// 逐字稿，保留口癖、语气词和重复。
    case verbatim
    /// 清理版，自动去除口癖并规整标点。
    case clean
}

/// MAI-Transcribe 时间戳粒度。
public enum MAITimestampGranularity: String, Sendable, Equatable, CaseIterable {
    case none
    case segment
    case word
}

/// Azure Speech Fast Transcription（MAI-Transcribe-2 / 2.5）配置。
///
/// 遵循隐私与凭据红线：`description` 绝不包含 endpoint 或密钥。
public struct MAIFastTranscriptionConfig: Sendable, CustomStringConvertible {
    public static let defaultAPIVersion = "2025-10-15"

    /// 资源根 URL（如 `https://example.invalid`）或完整 Fast Transcription URL。
    public let endpoint: URL
    /// Azure Speech 订阅密钥（通过 `Ocp-Apim-Subscription-Key` 请求头发送）。
    public let apiKey: Credential
    public let model: MAIFastTranscriptionModel
    public let transcribeStyle: MAITranscribeStyle
    public let timestamps: MAITimestampGranularity
    public let diarizationEnabled: Bool
    /// 关键词偏置列表，作为软提示发送，绝不写入日志。
    public let hotwords: [String]
    /// 可选单语言强制提示（缺省为空，启用多语自动识别）。
    public let forceLocale: String?
    public let apiVersion: String

    public init(
        endpoint: URL,
        apiKey: Credential,
        model: MAIFastTranscriptionModel = .maiTranscribe25,
        transcribeStyle: MAITranscribeStyle = .clean,
        timestamps: MAITimestampGranularity = .none,
        diarizationEnabled: Bool = false,
        hotwords: [String] = [],
        forceLocale: String? = nil,
        apiVersion: String = MAIFastTranscriptionConfig.defaultAPIVersion
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.model = model
        self.transcribeStyle = transcribeStyle
        self.timestamps = timestamps
        self.diarizationEnabled = diarizationEnabled
        self.hotwords = hotwords
        self.forceLocale = forceLocale
        self.apiVersion = apiVersion
    }

    public func withHotwords(_ hotwords: [String]) -> MAIFastTranscriptionConfig {
        MAIFastTranscriptionConfig(
            endpoint: endpoint,
            apiKey: apiKey,
            model: model,
            transcribeStyle: transcribeStyle,
            timestamps: timestamps,
            diarizationEnabled: diarizationEnabled,
            hotwords: hotwords,
            forceLocale: forceLocale,
            apiVersion: apiVersion
        )
    }

    public func withForceLocale(_ forceLocale: String?) -> MAIFastTranscriptionConfig {
        MAIFastTranscriptionConfig(
            endpoint: endpoint,
            apiKey: apiKey,
            model: model,
            transcribeStyle: transcribeStyle,
            timestamps: timestamps,
            diarizationEnabled: diarizationEnabled,
            hotwords: hotwords,
            forceLocale: forceLocale,
            apiVersion: apiVersion
        )
    }

    public var description: String {
        "MAIFastTranscriptionConfig(model: \(model.rawValue), style: \(transcribeStyle.rawValue), configured: true)"
    }

    func resolvedRequestURL() throws -> URL {
        guard endpoint.scheme == "https",
              let host = endpoint.host, !host.isEmpty,
              endpoint.user == nil, endpoint.password == nil, endpoint.fragment == nil,
              !apiKey.isEmpty,
              !apiKey.rawValue.contains("\r"), !apiKey.rawValue.contains("\n") else {
            throw NSError(
                domain: "MAIFastTranscriptionEngine",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "MAI-Transcribe 配置缺失或无效"]
            )
        }
        if endpoint.path.isEmpty || endpoint.path == "/" {
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
            components?.path = "/speechtotext/transcriptions:transcribe"
            components?.queryItems = [URLQueryItem(name: "api-version", value: apiVersion)]
            guard let url = components?.url else {
                throw NSError(
                    domain: "MAIFastTranscriptionEngine",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "MAI-Transcribe 配置缺失或无效"]
                )
            }
            return url
        }
        return endpoint
    }
}

/// Azure Speech Fast Transcription（MAI-Transcribe-2 / 2.5）同步批量转写引擎。
///
/// 纯 HTTP 客户端：接收本地 WAV 文件或音频字节，调用
/// `/speechtotext/transcriptions:transcribe?api-version=2025-10-15`，返回转写文本。
public struct MAIFastTranscriptionEngine: Sendable, BatchTranscribing {
    private let config: MAIFastTranscriptionConfig
    private let session: URLSession
    private let logger: any VoxLogger
    private let temporaryAudioStore: TemporaryAudioStore
    private let hintsProvider: (any RecognitionHintsProviding)?

    public init(
        config: MAIFastTranscriptionConfig,
        session: URLSession = .shared,
        logger: any VoxLogger = NoopVoxLogger(),
        hintsProvider: (any RecognitionHintsProviding)? = nil,
        storageLocations: VoxStorageLocations
    ) {
        self.config = config
        self.session = session
        self.logger = logger
        self.hintsProvider = hintsProvider
        self.temporaryAudioStore = TemporaryAudioStore(storageLocations: storageLocations)
    }

    /// 返回携带更新后热词列表的轻量引擎视图，无需重新配置底层传输与存储。
    public func withHotwords(_ hotwords: [String]) -> MAIFastTranscriptionEngine {
        MAIFastTranscriptionEngine(
            config: config.withHotwords(hotwords),
            session: session,
            logger: logger,
            hintsProvider: nil,
            temporaryAudioStore: temporaryAudioStore
        )
    }

    private init(
        config: MAIFastTranscriptionConfig,
        session: URLSession,
        logger: any VoxLogger,
        hintsProvider: (any RecognitionHintsProviding)?,
        temporaryAudioStore: TemporaryAudioStore
    ) {
        self.config = config
        self.session = session
        self.logger = logger
        self.hintsProvider = hintsProvider
        self.temporaryAudioStore = temporaryAudioStore
    }

    public func transcribe(fileURL: URL, language: Locale) async throws -> String {
        try await transcribe(fileURL: fileURL, language: language, hints: nil)
    }

    public func transcribe(fileURL: URL, language: Locale, hints: RecognitionHints) async throws -> String {
        try await transcribe(fileURL: fileURL, language: language, hints: Optional(hints))
    }

    public func transcribe(fileURL: URL, language: Locale, hotwords: [String]) async throws -> String {
        try await transcribe(fileURL: fileURL, language: language,
                             hints: StaticRecognitionHintsProvider(hotwords: hotwords).currentRecognitionHints())
    }

    private func transcribe(fileURL: URL, language: Locale, hints: RecognitionHints?) async throws -> String {
        let requestURL = try config.resolvedRequestURL()
        let audioData = try temporaryAudioStore.read(from: fileURL)
        return try await performTranscription(audioData: audioData, requestURL: requestURL, language: language, hints: hints)
    }

    public func transcribe(audioData: Data, language: Locale) async throws -> String {
        try await transcribe(audioData: audioData, language: language, hints: nil)
    }

    public func transcribe(audioData: Data, language: Locale, hints: RecognitionHints) async throws -> String {
        try await transcribe(audioData: audioData, language: language, hints: Optional(hints))
    }

    public func transcribe(audioData: Data, language: Locale, hotwords: [String]) async throws -> String {
        try await transcribe(audioData: audioData, language: language,
                             hints: StaticRecognitionHintsProvider(hotwords: hotwords).currentRecognitionHints())
    }

    private func transcribe(audioData: Data, language: Locale, hints: RecognitionHints?) async throws -> String {
        let requestURL = try config.resolvedRequestURL()
        return try await performTranscription(audioData: audioData, requestURL: requestURL, language: language, hints: hints)
    }

    private func performTranscription(audioData: Data, requestURL: URL, language: Locale, hints: RecognitionHints?) async throws -> String {
        logger.debug("MAI fast transcription started", fields: [.int("byte_count", audioData.count), .label("language", .source("locale"))])

        let definitionJSON = try buildDefinitionJSON(hints: hints)
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.appendFormField(
            name: "audio",
            filename: "audio.wav",
            contentType: "audio/wav",
            data: audioData,
            boundary: boundary
        )
        body.appendTextField(name: "definition", value: definitionJSON, boundary: boundary)
        body.append("--\(boundary)--\r\n".utf8Data)

        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(config.apiKey.rawValue, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.httpBody = body

        let started = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as CancellationError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            logger.error("MAI fast transcription transport failed")
            throw NSError(
                domain: "MAIFastTranscriptionEngine",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "MAI-Transcribe 网络请求失败"]
            )
        }

        guard let http = response as? HTTPURLResponse else {
            throw NSError(
                domain: "MAIFastTranscriptionEngine",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无效的 HTTP 响应"]
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            logger.error("MAI fast transcription failed", fields: [.int("http_status", http.statusCode)])
            throw NSError(
                domain: "MAIFastTranscriptionEngine",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "MAI-Transcribe API 错误 \(http.statusCode)"]
            )
        }

        let transcript = try Self.decodeTranscript(from: data)
        logger.log(
            .info,
            "MAI fast transcription succeeded",
            fields: [
                .durationMs("duration_ms", Date().timeIntervalSince(started) * 1000),
                .int("text_length", transcript.count)
            ]
        )
        return transcript
    }

    func buildDefinitionJSON(hints: RecognitionHints? = nil) throws -> String {
        let effectiveHints = hints ?? hintsProvider?.currentRecognitionHints()
        let overridePhrases: [String] = effectiveHints.map {
            let cap = min($0.maximumHotwords, config.model.maxPhraseCount)
            return $0.providerWords(limit: cap)
        } ?? []
        let sourcePhrases = overridePhrases.isEmpty ? config.hotwords : overridePhrases

        var enhancedMode: [String: Any] = [
            "enabled": true,
            "model": config.model.rawValue
        ]
        var modelOptions: [String: Any] = [
            "transcribeStyle": config.transcribeStyle.rawValue
        ]
        if config.timestamps != .none {
            modelOptions["timestamps"] = config.timestamps.rawValue
        }
        enhancedMode["modelOptions"] = modelOptions

        var definition: [String: Any] = ["enhancedMode": enhancedMode]
        if config.diarizationEnabled {
            definition["diarization"] = ["enabled": true]
        }
        let trimmedPhrases = DefaultAppleSpeechRequestFactory.normalizedHotwords(
            sourcePhrases,
            limit: config.model.maxPhraseCount
        )
        if !trimmedPhrases.isEmpty {
            definition["phraseList"] = [
                "phrases": trimmedPhrases
            ]
        }
        if let locale = config.forceLocale?.trimmingCharacters(in: .whitespacesAndNewlines),
           !locale.isEmpty,
           locale.lowercased() != "auto" {
            definition["locales"] = [locale]
        }

        let encoded = try JSONSerialization.data(withJSONObject: definition, options: [.sortedKeys])
        guard let json = String(data: encoded, encoding: .utf8) else {
            throw NSError(
                domain: "MAIFastTranscriptionEngine",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "MAI-Transcribe 请求编码失败"]
            )
        }
        return json
    }

    private struct FastTranscriptionResponse: Decodable {
        struct Phrase: Decodable { let text: String }
        let combinedPhrases: [Phrase]?
        let phrases: [Phrase]?
    }

    static func decodeTranscript(from data: Data) throws -> String {
        let decoded = try JSONDecoder().decode(FastTranscriptionResponse.self, from: data)
        if let combined = decoded.combinedPhrases, !combined.isEmpty {
            return combined.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let phrases = decoded.phrases, !phrases.isEmpty {
            return phrases.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }
}
