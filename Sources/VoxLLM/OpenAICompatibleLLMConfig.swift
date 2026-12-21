import Foundation
import VoxCore

/// Configuration for an OpenAI-compatible HTTP Chat Completions LLM endpoint
/// (for example a local Ollama, LM Studio, LiteLLM, or reverse-proxy gateway,
/// or a remote HTTPS OpenAI-compatible endpoint).
///
/// Follows R1/R3 security & privacy red lines:
/// - Accepts explicit host-provided values only (never reads env/files/defaults).
/// - Allows `https://` for any valid host, and allows plaintext `http://`
///   strictly for local loopback hosts (`localhost`, `127.0.0.1`, `::1` / `[::1]`).
/// - Redacts `apiKey` in `description`, `debugDescription`, and `customMirror`.
public struct OpenAICompatibleLLMConfig: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let baseURL: URL
    public let model: String
    public let apiKey: Credential?
    public let timeoutInterval: TimeInterval
    public let maxTokens: Int
    public let temperature: Double

    public init(
        baseURL: URL,
        model: String,
        apiKey: Credential? = nil,
        timeoutInterval: TimeInterval = 30,
        maxTokens: Int = 2048,
        temperature: Double = 0.2
    ) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.timeoutInterval = timeoutInterval
        self.maxTokens = maxTokens
        self.temperature = temperature
    }

    public init(
        baseURL: URL,
        model: String,
        apiKey: String?,
        timeoutInterval: TimeInterval = 30,
        maxTokens: Int = 2048,
        temperature: Double = 0.2
    ) {
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let credential = (trimmed?.isEmpty == false) ? trimmed.map(Credential.init(rawValue:)) : nil
        self.init(
            baseURL: baseURL,
            model: model,
            apiKey: credential,
            timeoutInterval: timeoutInterval,
            maxTokens: maxTokens,
            temperature: temperature
        )
    }

    /// Returns `true` when `baseURL` points to a local loopback host
    /// (`localhost`, `127.0.0.1`, `::1` / `[::1]`).
    public var isLoopbackEndpoint: Bool {
        Self.isLoopbackURL(baseURL)
    }

    /// Returns `true` when `baseURL` satisfies the transport security policy
    /// (`https` for any valid host, or `http` strictly for loopback hosts,
    /// without embedded userinfo), `model` is non-empty, and numeric limits are valid.
    public var isValid: Bool {
        Self.isAllowedEndpointURL(baseURL)
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && timeoutInterval > 0
            && timeoutInterval.isFinite
            && maxTokens > 0
            && temperature.isFinite
    }

    /// Normalized `/v1/chat/completions` URL derived from `baseURL`:
    /// - If the path already ends with `/chat/completions`, keeps it as-is.
    /// - If the path ends with `/v1`, appends `/chat/completions`.
    /// - Otherwise appends `/v1/chat/completions`.
    public func chatCompletionsURL() -> URL {
        Self.normalizedChatCompletionsURL(from: baseURL)
    }

    /// Converts this configuration into a generic `LLMProviderConfig`.
    public var providerConfig: LLMProviderConfig {
        LLMProviderConfig(
            providerType: .openAICompatible,
            apiKey: effectiveAPIKey,
            baseURL: baseURL,
            modelIdentifier: model,
            options: [
                "openai_compatible.timeout_interval": String(timeoutInterval),
                "openai_compatible.max_tokens": String(maxTokens),
                "openai_compatible.temperature": String(temperature),
            ]
        )
    }

    /// Non-empty trimmed API key credential if configured, otherwise `nil`.
    public var effectiveAPIKey: Credential? {
        guard let apiKey else { return nil }
        let trimmed = apiKey.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Credential(rawValue: trimmed)
    }

    /// Builds an `OpenAICompatibleLLMConfig` from a generic `LLMProviderConfig`, if `baseURL` is present.
    public init?(providerConfig: LLMProviderConfig) {
        guard providerConfig.providerType == .openAICompatible,
              let baseURL = providerConfig.baseURL else {
            return nil
        }
        let timeout = providerConfig.options["openai_compatible.timeout_interval"]
            .flatMap(TimeInterval.init) ?? 30
        let maxTokens = providerConfig.options["openai_compatible.max_tokens"]
            .flatMap(Int.init) ?? 2048
        let temperature = providerConfig.options["openai_compatible.temperature"]
            .flatMap(Double.init) ?? 0.2
        self.init(
            baseURL: baseURL,
            model: providerConfig.modelIdentifier,
            apiKey: providerConfig.apiKey,
            timeoutInterval: timeout,
            maxTokens: maxTokens,
            temperature: temperature
        )
    }

    public var description: String {
        let keySummary = effectiveAPIKey == nil ? "none" : "<redacted>"
        let scheme = baseURL.scheme?.lowercased() ?? "unknown"
        let host = baseURL.host ?? "unknown"
        let port = baseURL.port.map { ":\($0)" } ?? ""
        return "OpenAICompatibleLLMConfig(endpoint: \(scheme)://\(host)\(port), loopback: \(isLoopbackEndpoint), model: \(model), apiKey: \(keySummary), timeout: \(timeoutInterval)s)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                ("scheme", baseURL.scheme?.lowercased() ?? "unknown"),
                ("host", baseURL.host ?? "unknown"),
                ("port", baseURL.port as Any),
                ("isLoopbackEndpoint", isLoopbackEndpoint),
                ("model", model),
                ("apiKey", effectiveAPIKey == nil ? "none" : "<redacted>"),
                ("timeoutInterval", timeoutInterval),
                ("maxTokens", maxTokens),
                ("temperature", temperature),
            ]
        )
    }

    // MARK: - URL Policy & Normalization Helpers

    static func isLoopbackURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawHost = components.host, !rawHost.isEmpty else {
            return false
        }
        return isLoopbackHost(rawHost)
    }

    static func isLoopbackHost(_ rawHost: String) -> Bool {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let unbracketed: String
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            unbracketed = String(trimmed.dropFirst().dropLast())
        } else {
            unbracketed = trimmed
        }
        let normalized = unbracketed.hasSuffix(".") ? String(unbracketed.dropLast()) : unbracketed
        return normalized == "localhost"
            || normalized == "127.0.0.1"
            || normalized == "::1"
    }

    static func isAllowedEndpointURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http" {
            return isLoopbackHost(host)
        }
        return false
    }

    static func normalizedChatCompletionsURL(from baseURL: URL) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let segments = trimmedPath.isEmpty ? [] : trimmedPath.split(separator: "/").map(String.init)
        let lowerSegments = segments.map { $0.lowercased() }

        let finalSegments: [String]
        if lowerSegments.count >= 2
            && lowerSegments[lowerSegments.count - 2] == "chat"
            && lowerSegments[lowerSegments.count - 1] == "completions" {
            finalSegments = segments
        } else if lowerSegments.last == "v1" {
            finalSegments = segments + ["chat", "completions"]
        } else {
            finalSegments = segments + ["v1", "chat", "completions"]
        }

        components.path = "/" + finalSegments.joined(separator: "/")
        return components.url ?? baseURL
    }
}
