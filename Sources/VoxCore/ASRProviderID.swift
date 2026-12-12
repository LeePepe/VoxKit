import Foundation

/// Stable identifier for an ASR implementation. New providers can be added without
/// changing the legacy `ASRProviderType` enum.
public struct ASRProviderID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.init(rawValue: rawValue)
    }

    public init(providerType: ASRProviderType) {
        self.init(providerType)
    }

    public var description: String { rawValue }

    public static let apple = ASRProviderID("apple")
    public static let whisper = ASRProviderID("whisper")
    public static let openAIRealtime = ASRProviderID("openai.realtime")
    public static let azureRealtime = ASRProviderID("azure.realtime")
    public static let volcengineSeedASR = ASRProviderID("volcengine.seed-asr")
    public static let qwen3RealtimeASR = ASRProviderID("qwen3.realtime-asr")
    public static let elevenLabsScribe = ASRProviderID("elevenlabs.scribe")
    public static let openAI = openAIRealtime
    public static let volcengine = volcengineSeedASR
    public static let qwen3 = qwen3RealtimeASR
    public static let elevenLabs = elevenLabsScribe

    public init(_ type: ASRProviderType) {
        switch type {
        case .apple: self = .apple
        case .whisper: self = .whisper
        case .custom: self = ASRProviderID("custom")
        }
    }

    /// Providers with a wire-level sequence/ack contract are eligible for replay rotation.
    /// Other providers remain available as explicit non-rotating fallbacks.
    public var supportsReplayAcknowledgements: Bool {
        self == .openAIRealtime || self == .azureRealtime
    }

    public var legacyType: ASRProviderType {
        switch rawValue {
        case Self.apple.rawValue: return .apple
        case Self.whisper.rawValue, Self.openAIRealtime.rawValue, Self.azureRealtime.rawValue,
             Self.volcengineSeedASR.rawValue, Self.qwen3RealtimeASR.rawValue,
             Self.elevenLabsScribe.rawValue: return .whisper
        default: return .custom
        }
    }
}
