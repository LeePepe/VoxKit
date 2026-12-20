import Foundation
import VoxCore

/// 豆包 / 火山引擎 Seed-ASR（SAUC v3 流式语音识别）实时转写配置。
///
/// 遵循 R1/R3 凭据与隐私红线：仅接收宿主显式注入的值类型配置，绝不读取环境或本地存储；
/// `description` / `debugDescription` / `customMirror` 严格脱敏，绝不泄露 AppID、AccessToken 或端点信息。
public struct VolcengineRealtimeTranscriptionConfig: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// 火山引擎 SAUC v3 异步大模型流式识别默认 WebSocket 端点。
    public static let defaultEndpoint = URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!
    /// 火山引擎 SAUC v3 默认 Resource ID（宿主可显式传入控制台对应的 Resource ID，如 `volc.bigasr.sauc.duration` / `volc.seedasr.sauc.duration`）。
    public static let defaultResourceID = VolcengineSAUCConfiguration.defaultResourceID

    public let endpoint: URL
    public let appID: Credential
    public let accessToken: Credential
    public let resourceID: String
    /// 当为 `true` 时，省略 `audio.language` 让豆包自动中英混说检测。
    public let autoDetectLanguage: Bool
    /// 静态热词列表；在未提供外部 `hintsProvider` 或外部为空时注入 `corpus.context`。
    public let hotwords: [String]
    /// 可选的火山引擎控制台热词表名称（注入 `corpus.boosting_table_name`）。
    public let boostingTableName: String?
    /// 是否对 SAUC v3 二进制帧 payload 启用 gzip 压缩（默认开启）。
    public let useGzip: Bool

    public init(
        endpoint: URL = VolcengineRealtimeTranscriptionConfig.defaultEndpoint,
        appID: Credential,
        accessToken: Credential,
        resourceID: String = VolcengineRealtimeTranscriptionConfig.defaultResourceID,
        hotwords: [String] = [],
        boostingTableName: String? = nil,
        autoDetectLanguage: Bool = true,
        useGzip: Bool = true
    ) throws {
        try self.init(
            validatedEndpoint: endpoint,
            appID: appID,
            accessToken: accessToken,
            resourceID: resourceID,
            hotwords: hotwords,
            boostingTableName: boostingTableName,
            autoDetectLanguage: autoDetectLanguage,
            useGzip: useGzip
        )
    }

    public init(
        endpoint: URL = VolcengineRealtimeTranscriptionConfig.defaultEndpoint,
        appID: String,
        accessToken: String,
        resourceID: String = VolcengineRealtimeTranscriptionConfig.defaultResourceID,
        hotwords: [String] = [],
        boostingTableName: String? = nil,
        autoDetectLanguage: Bool = true,
        useGzip: Bool = true
    ) throws {
        try self.init(
            validatedEndpoint: endpoint,
            appID: Credential(rawValue: appID),
            accessToken: Credential(rawValue: accessToken),
            resourceID: resourceID,
            hotwords: hotwords,
            boostingTableName: boostingTableName,
            autoDetectLanguage: autoDetectLanguage,
            useGzip: useGzip
        )
    }

    public func withHotwords(_ hotwords: [String]) -> VolcengineRealtimeTranscriptionConfig {
        VolcengineRealtimeTranscriptionConfig(
            trustedEndpoint: endpoint,
            appID: appID,
            accessToken: accessToken,
            resourceID: resourceID,
            hotwords: hotwords,
            boostingTableName: boostingTableName,
            autoDetectLanguage: autoDetectLanguage,
            useGzip: useGzip
        )
    }

    public func withAutoDetectLanguage(_ enabled: Bool) -> VolcengineRealtimeTranscriptionConfig {
        VolcengineRealtimeTranscriptionConfig(
            trustedEndpoint: endpoint,
            appID: appID,
            accessToken: accessToken,
            resourceID: resourceID,
            hotwords: hotwords,
            boostingTableName: boostingTableName,
            autoDetectLanguage: enabled,
            useGzip: useGzip
        )
    }

    public func withBoostingTableName(_ boostingTableName: String?) -> VolcengineRealtimeTranscriptionConfig {
        let normalized = boostingTableName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (normalized?.isEmpty == false) ? normalized : nil
        return VolcengineRealtimeTranscriptionConfig(
            trustedEndpoint: endpoint,
            appID: appID,
            accessToken: accessToken,
            resourceID: resourceID,
            hotwords: hotwords,
            boostingTableName: effective,
            autoDetectLanguage: autoDetectLanguage,
            useGzip: useGzip
        )
    }

    public func withUseGzip(_ enabled: Bool) -> VolcengineRealtimeTranscriptionConfig {
        VolcengineRealtimeTranscriptionConfig(
            trustedEndpoint: endpoint,
            appID: appID,
            accessToken: accessToken,
            resourceID: resourceID,
            hotwords: hotwords,
            boostingTableName: boostingTableName,
            autoDetectLanguage: autoDetectLanguage,
            useGzip: enabled
        )
    }

    /// 构造指向 `endpoint` 并携带 `X-Api-App-Key`、`X-Api-Access-Key`、`X-Api-Resource-Id`、`X-Api-Connect-Id` 的 WebSocket `URLRequest`。
    public func makeWebSocketRequest(connectID: UUID = UUID()) -> URLRequest {
        makeWebSocketRequest(connectIDString: connectID.uuidString.lowercased())
    }

    func makeWebSocketRequest(connectIDString: String) -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        if components?.scheme?.lowercased() == "https" {
            components?.scheme = "wss"
        }
        let targetURL = components?.url ?? endpoint
        var request = URLRequest(url: targetURL)
        request.timeoutInterval = 8
        let headers = VolcengineSAUCConfiguration.headers(
            appKey: appID.rawValue,
            accessToken: accessToken.rawValue,
            resourceID: resourceID,
            connectID: connectIDString
        )
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    public var description: String {
        "VolcengineRealtimeTranscriptionConfig(configured: true, autoDetectLanguage: \(autoDetectLanguage), useGzip: \(useGzip))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "configured": true,
            "autoDetectLanguage": autoDetectLanguage,
            "useGzip": useGzip
        ])
    }

    private init(
        validatedEndpoint endpoint: URL,
        appID: Credential,
        accessToken: Credential,
        resourceID: String,
        hotwords: [String],
        boostingTableName: String?,
        autoDetectLanguage: Bool,
        useGzip: Bool
    ) throws {
        let scheme = endpoint.scheme?.lowercased()
        let rawAppID = appID.rawValue
        let rawToken = accessToken.rawValue
        let trimmedResourceID = resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAppID = rawAppID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTable = boostingTableName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTable = (trimmedTable?.isEmpty == false) ? trimmedTable : nil

        guard (scheme == "wss" || scheme == "https"),
              let host = endpoint.host, !host.isEmpty,
              endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil,
              !trimmedAppID.isEmpty, rawAppID.count <= 8192,
              !rawAppID.contains("\r"), !rawAppID.contains("\n"),
              !trimmedToken.isEmpty, rawToken.count <= 8192,
              !rawToken.contains("\r"), !rawToken.contains("\n"),
              !trimmedResourceID.isEmpty, resourceID.count <= 256,
              !resourceID.contains("\r"), !resourceID.contains("\n"),
              boostingTableName.map({ !$0.contains("\r") && !$0.contains("\n") }) ?? true else {
            throw RealtimeTranscriptionError.invalidConfiguration
        }

        var canonicalComponents = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        if canonicalComponents?.scheme?.lowercased() == "https" {
            canonicalComponents?.scheme = "wss"
        }
        guard let resolvedURL = canonicalComponents?.url else {
            throw RealtimeTranscriptionError.invalidConfiguration
        }

        self.endpoint = resolvedURL
        self.appID = Credential(rawValue: trimmedAppID)
        self.accessToken = Credential(rawValue: trimmedToken)
        self.resourceID = trimmedResourceID
        self.hotwords = hotwords
        self.boostingTableName = normalizedTable
        self.autoDetectLanguage = autoDetectLanguage
        self.useGzip = useGzip
    }

    private init(
        trustedEndpoint endpoint: URL,
        appID: Credential,
        accessToken: Credential,
        resourceID: String,
        hotwords: [String],
        boostingTableName: String?,
        autoDetectLanguage: Bool,
        useGzip: Bool
    ) {
        self.endpoint = endpoint
        self.appID = appID
        self.accessToken = accessToken
        self.resourceID = resourceID
        self.hotwords = hotwords
        self.boostingTableName = boostingTableName
        self.autoDetectLanguage = autoDetectLanguage
        self.useGzip = useGzip
    }
}
