import VoxCore
import Foundation

public enum RealtimeTranscriptionError: String, Error, Sendable, LocalizedError {
    case invalidConfiguration, connectionFailed, protocolRejected, invalidEvent
    case timeout, cancelled, audioOverflow, unsupportedAudio, emptyTranscript

    public var errorDescription: String? { "实时转写不可用（\(rawValue)）。" }
}

/// 实时部署独立配置，不从文件转写部署名猜测实时能力；description 不含凭据或端点。
public struct AzureRealtimeTranscriptionConfig: Sendable, CustomStringConvertible {
    let endpoint: URL
    let apiKey: Credential
    let deployment: String
    let backupEndpoint: URL?
    let backupApiKey: Credential?
    let backupDeployment: String?
    /// 当为 `true` 时，向实时转写端点省略 `language` 字段，启用多语/中英混合自动识别。
    public let autoDetectLanguage: Bool
    /// 可选热词列表，在未通过外部 `hintsProvider` 动态注入时作为静态提示。
    public let hotwords: [String]

    public init(endpoint: URL, apiKey: Credential, deployment: String) throws {
        try self.init(
            validatedEndpoint: endpoint,
            apiKey: apiKey,
            deployment: deployment,
            backupEndpoint: nil,
            backupApiKey: nil,
            backupDeployment: nil,
            autoDetectLanguage: false,
            hotwords: []
        )
    }

    public static func withBackup(
        endpoint: URL, apiKey: Credential, deployment: String,
        backupEndpoint: URL?, backupApiKey: Credential?, backupDeployment: String?
    ) throws -> AzureRealtimeTranscriptionConfig {
        try AzureRealtimeTranscriptionConfig(
            validatedEndpoint: endpoint,
            apiKey: apiKey,
            deployment: deployment,
            backupEndpoint: backupEndpoint,
            backupApiKey: backupApiKey,
            backupDeployment: backupDeployment,
            autoDetectLanguage: false,
            hotwords: []
        )
    }

    public func withAutoDetectLanguage(_ enabled: Bool) -> AzureRealtimeTranscriptionConfig {
        AzureRealtimeTranscriptionConfig(
            trustedEndpoint: endpoint,
            apiKey: apiKey,
            deployment: deployment,
            backupEndpoint: backupEndpoint,
            backupApiKey: backupApiKey,
            backupDeployment: backupDeployment,
            autoDetectLanguage: enabled,
            hotwords: hotwords
        )
    }

    public func withHotwords(_ hotwords: [String]) -> AzureRealtimeTranscriptionConfig {
        AzureRealtimeTranscriptionConfig(
            trustedEndpoint: endpoint,
            apiKey: apiKey,
            deployment: deployment,
            backupEndpoint: backupEndpoint,
            backupApiKey: backupApiKey,
            backupDeployment: backupDeployment,
            autoDetectLanguage: autoDetectLanguage,
            hotwords: hotwords
        )
    }

    private init(validatedEndpoint endpoint: URL, apiKey: Credential, deployment: String,
                 backupEndpoint: URL?, backupApiKey: Credential?,
                 backupDeployment: String?, autoDetectLanguage: Bool, hotwords: [String]) throws {
        guard endpoint.scheme == "https", endpoint.host?.isEmpty == false,
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              endpoint.path.isEmpty || endpoint.path == "/",
              !apiKey.isEmpty, apiKey.rawValue.count <= 8192,
              !apiKey.rawValue.contains("\r"), !apiKey.rawValue.contains("\n"),
              deployment.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil,
              !deployment.contains("\r"), !deployment.contains("\n"),
              (backupEndpoint == nil) == (backupApiKey == nil),
              (backupEndpoint == nil) == (backupDeployment == nil) else {
            throw RealtimeTranscriptionError.invalidConfiguration
        }
        if let backupEndpoint, let backupApiKey, let backupDeployment {
            guard Self.canonicalEndpoint(endpoint) != Self.canonicalEndpoint(backupEndpoint), backupEndpoint.scheme == "https", backupEndpoint.host?.isEmpty == false,
                  backupEndpoint.user == nil, backupEndpoint.password == nil, backupEndpoint.query == nil, backupEndpoint.fragment == nil,
                  backupEndpoint.path.isEmpty || backupEndpoint.path == "/", !backupApiKey.isEmpty,
                  backupApiKey.rawValue.count <= 8192, !backupApiKey.rawValue.contains("\r"), !backupApiKey.rawValue.contains("\n"),
                  backupDeployment.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil,
                  !backupDeployment.contains("\r"), !backupDeployment.contains("\n") else {
                throw RealtimeTranscriptionError.invalidConfiguration
            }
        }
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.deployment = deployment
        self.backupEndpoint = backupEndpoint
        self.backupApiKey = backupApiKey
        self.backupDeployment = backupDeployment
        self.autoDetectLanguage = autoDetectLanguage
        self.hotwords = hotwords
    }

    private init(trustedEndpoint endpoint: URL, apiKey: Credential, deployment: String,
                 backupEndpoint: URL?, backupApiKey: Credential?,
                 backupDeployment: String?, autoDetectLanguage: Bool, hotwords: [String]) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.deployment = deployment
        self.backupEndpoint = backupEndpoint
        self.backupApiKey = backupApiKey
        self.backupDeployment = backupDeployment
        self.autoDetectLanguage = autoDetectLanguage
        self.hotwords = hotwords
    }

    public var description: String { "AzureRealtimeTranscriptionConfig(configured: true)" }

    private static func canonicalEndpoint(_ endpoint: URL) -> String {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.scheme = "wss"
        if let host = components?.host { components?.host = host.lowercased() }
        if components?.port == 443 { components?.port = nil }
        components?.path = "/openai/v1/realtime"
        components?.queryItems = [URLQueryItem(name: "intent", value: "transcription")]
        return components?.url?.absoluteString ?? endpoint.absoluteString
    }

    func request() throws -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.scheme = "wss"
        components?.path = "/openai/v1/realtime"
        components?.queryItems = [URLQueryItem(name: "intent", value: "transcription")]
        guard let url = components?.url else { throw RealtimeTranscriptionError.invalidConfiguration }
        var request = URLRequest(url: url)
        request.setValue(apiKey.rawValue, forHTTPHeaderField: "api-key")
        request.timeoutInterval = 8
        return request
    }
}
