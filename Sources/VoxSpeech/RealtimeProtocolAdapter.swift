import Foundation
import VoxCore

public struct RealtimeProviderHints: Sendable, Equatable {
    public let hotwords: [String]
    public let recentContext: String?
    /// Optional provider-managed boosting table identifier (e.g. Volcengine SAUC `corpus.boosting_table_name`).
    public let boostingTableName: String?

    public init(hotwords: [String] = [], recentContext: String? = nil, boostingTableName: String? = nil) {
        self.hotwords = hotwords
        self.recentContext = recentContext
        self.boostingTableName = boostingTableName
    }

    public init(recognitionHints: RecognitionHints, recentContext: String? = nil, boostingTableName: String? = nil,
                maximumHotwords: Int = 100) {
        let effectiveLimit = min(max(0, maximumHotwords), recognitionHints.maximumHotwords)
        let words = DefaultAppleSpeechRequestFactory.normalizedHotwords(
            recognitionHints.providerWords(limit: effectiveLimit),
            limit: effectiveLimit
        )
        self.init(hotwords: words, recentContext: recentContext, boostingTableName: boostingTableName)
    }
}

/// Normalizes a requested ASR language identifier for cloud realtime providers.
///
/// - Returns `nil` for auto-detect / code-switching (`nil`, empty, whitespace, or `"auto"`),
///   signaling adapters to omit the single-language lock field.
/// - Converts regional BCP-47 tags such as `"zh-Hans"`, `"zh-CN"`, `"en-US"` to ISO-639-1
///   codes (`"zh"`, `"en"`) when `iso639Only` is enabled.
enum RealtimeLanguageResolver {
    static func normalized(_ raw: String?, iso639Only: Bool) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "auto" else {
            return nil
        }
        guard iso639Only else { return trimmed }
        let normalizedTag = trimmed.replacingOccurrences(of: "_", with: "-")
        let primary = normalizedTag.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        guard !primary.isEmpty, primary != "auto", primary != "und" else { return nil }
        return primary
    }
    /// Maps regional BCP-47 tags to Volcengine SAUC accepted locale codes (e.g. `zh-Hans` -> `zh-CN`).
    /// Returns `nil` for auto-detect / code-switching (`nil`, empty, whitespace, or `"auto"`).
    static func normalizedForVolcengine(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "auto" else {
            return nil
        }
        let normalizedTag = trimmed.replacingOccurrences(of: "_", with: "-")
        let lower = normalizedTag.lowercased()
        switch lower {
        case "zh", "zh-hans", "zh-hans-cn", "zh-cn", "zh-sg", "zh-hans-sg":
            return "zh-CN"
        case "zh-hant", "zh-hant-tw", "zh-tw":
            return "zh-TW"
        case "zh-hant-hk", "zh-hk", "zh-yue":
            return "zh-HK"
        case "en", "en-us":
            return "en-US"
        case "en-gb":
            return "en-GB"
        case "ja", "ja-jp":
            return "ja-JP"
        case "ko", "ko-kr":
            return "ko-KR"
        case "und":
            return nil
        default:
            return normalizedTag
        }
    }
}

/// Public protocol constants and header builder for Volcengine Seed-ASR SAUC v3 WebSocket connections.
/// Never stores or logs secret credentials.
public enum VolcengineSAUCConfiguration: Sendable {
    public static let defaultEndpoint = URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!
    public static let legacyBigmodelEndpoint = URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel")!
    public static let defaultResourceID = "volc.bigasr.sauc.duration"

    public static func headers(
        appKey: String,
        accessToken: String,
        resourceID: String = defaultResourceID,
        connectID: String = UUID().uuidString
    ) -> [String: String] {
        [
            "X-Api-App-Key": appKey,
            "X-Api-Access-Key": accessToken,
            "X-Api-Resource-Id": resourceID,
            "X-Api-Connect-Id": connectID
        ]
    }
}

public enum RealtimeWireFrame: Sendable, Equatable {
    case text(Data)
    case binary(Data)
}

public protocol RealtimeProtocolAdapter: Sendable {
    var providerID: ASRProviderID { get }
    var targetSampleRate: Int { get }
    /// Whether the session must wait for an explicit `.ready` event from the server before streaming audio.
    /// OpenAI/Azure require `session.updated`; Volcengine SAUC v3 allows immediate audio streaming after the full-client request.
    var awaitsServerReady: Bool { get }
    func openFrames(language: String, hints: RealtimeProviderHints) throws -> [RealtimeWireFrame]
    func audioFrame(_ pcm16: Data) -> RealtimeWireFrame
    func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame
    func commitFrames() -> [RealtimeWireFrame]
    func parse(_ frame: Data) throws -> RealtimeProtocolEvent?
    func acknowledgementSequence(from event: RealtimeProtocolEvent) -> UInt64?
}

public extension RealtimeProtocolAdapter {
    var awaitsServerReady: Bool { true }

    func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame { audioFrame(pcm16) }

    /// Generic providers must return an explicit sequence on an acknowledgement
    /// event before their replay cursor can advance.
    func acknowledgementSequence(from event: RealtimeProtocolEvent) -> UInt64? { event.sequence }
}

public struct RealtimeProtocolEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case ready, partial, final, completed, failure }
    public let kind: Kind
    public let text: String?
    public let itemID: String?
    public let sequence: UInt64?
    public let hasInvalidSequence: Bool
    /// When `true`, `text` is a full replacement snapshot for the current session/utterance rather than an incremental delta to append.
    public let isReplacement: Bool

    public init(kind: Kind, text: String? = nil, itemID: String? = nil, sequence: UInt64? = nil,
                hasInvalidSequence: Bool = false, isReplacement: Bool = false) {
        self.kind = kind; self.text = text; self.itemID = itemID; self.sequence = sequence
        self.hasInvalidSequence = hasInvalidSequence
        self.isReplacement = isReplacement
    }
}

public enum RealtimeAdapterError: Error, Sendable, Equatable {
    case invalidFrame
    case unsupportedAudio
    case invalidConfiguration
}

private func jsonData(_ object: [String: Any]) throws -> Data {
    guard JSONSerialization.isValidJSONObject(object) else { throw RealtimeAdapterError.invalidConfiguration }
    return try JSONSerialization.data(withJSONObject: object)
}

private func stableItemID(_ object: [String: Any]) -> String {
    (object["item_id"] as? String) ?? (object["utterance_id"] as? String) ?? (object["id"] as? String) ?? "default"
}

private func sequence(_ object: [String: Any]) -> (value: UInt64?, invalid: Bool) {
    for key in ["sequence", "audio_sequence", "chunk_sequence", "seq", "audio_seq"] {
        guard let number = object[key] as? NSNumber else { continue }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return (nil, true) }
        let value = number.int64Value
        guard value >= 0, number.doubleValue.rounded() == number.doubleValue,
              number.doubleValue <= Double(UInt64.max) else { return (nil, true) }
        return (UInt64(value), false)
    }
    return (nil, false)
}

private func parseOpenAI(_ data: Data) throws -> RealtimeProtocolEvent? {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = object["type"] as? String else { throw RealtimeAdapterError.invalidFrame }
    func requiredItemID() throws -> String {
        guard let id = object["item_id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RealtimeAdapterError.invalidFrame
        }
        return id
    }
    let parsedSequence = sequence(object)
    switch type {
    case "session.updated": return .init(kind: .ready, sequence: parsedSequence.value, hasInvalidSequence: parsedSequence.invalid)
    case "conversation.item.input_audio_transcription.delta":
        return .init(kind: .partial, text: object["delta"] as? String, itemID: try requiredItemID(), sequence: parsedSequence.value, hasInvalidSequence: parsedSequence.invalid)
    case "conversation.item.input_audio_transcription.completed":
        return .init(kind: .final, text: object["transcript"] as? String, itemID: try requiredItemID(), sequence: parsedSequence.value, hasInvalidSequence: parsedSequence.invalid)
    case "input_audio_buffer.committed": return .init(kind: .completed, itemID: try requiredItemID(), sequence: parsedSequence.value, hasInvalidSequence: parsedSequence.invalid)
    case "error", "conversation.item.input_audio_transcription.failed": return .init(kind: .failure, itemID: object["item_id"] as? String)
    default: return nil
    }
}

public struct OpenAIRealtimeAdapter: RealtimeProtocolAdapter {
    public let providerID = ASRProviderID.openAIRealtime
    public let targetSampleRate = 24_000
    public let configuration: AzureRealtimeTranscriptionConfig

    public init(configuration: AzureRealtimeTranscriptionConfig) { self.configuration = configuration }

    public func openFrames(language: String, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        try openFrames(language: Optional(language), hints: hints)
    }

    public func openFrames(language: String?, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        var transcription: [String: Any] = ["model": configuration.deployment]
        if !configuration.autoDetectLanguage,
           let resolvedLanguage = RealtimeLanguageResolver.normalized(language, iso639Only: true) {
            transcription["language"] = resolvedLanguage
        }
        let effectiveHotwords = hints.hotwords.isEmpty ? configuration.hotwords : hints.hotwords
        let words = DefaultAppleSpeechRequestFactory.normalizedHotwords(effectiveHotwords)
        if !words.isEmpty { transcription["prompt"] = words.joined(separator: ", ") }
        if let recentContext = hints.recentContext, !recentContext.isEmpty { transcription["context"] = recentContext }
        let object: [String: Any] = ["type": "session.update", "session": ["type": "transcription", "audio": ["input": ["format": ["type": "audio/pcm", "rate": targetSampleRate], "turn_detection": NSNull(), "transcription": transcription]]]]
        return [.text(try jsonData(object))]
    }

    public func audioFrame(_ pcm16: Data) -> RealtimeWireFrame {
        audioFrame(pcm16, sequence: 0)
    }

    public func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame {
        .text((try? jsonData(["type": "input_audio_buffer.append", "audio": pcm16.base64EncodedString()])) ?? Data())
    }

    public func commitFrames() -> [RealtimeWireFrame] {
        [.text((try? jsonData(["type": "input_audio_buffer.commit"])) ?? Data())]
    }

    public func parse(_ frame: Data) throws -> RealtimeProtocolEvent? { try parseOpenAI(frame) }
}

public struct VolcengineSeedASRAdapter: RealtimeProtocolAdapter, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let providerID = ASRProviderID.volcengineSeedASR
    public let targetSampleRate = 16_000
    public let awaitsServerReady = false
    public let appKey: String
    public let accessToken: String
    public let useGzip: Bool
    public let autoDetectLanguage: Bool
    public let defaultHotwords: [String]
    public let defaultBoostingTableName: String?

    public var description: String {
        "VolcengineSeedASRAdapter(targetSampleRate: \(targetSampleRate), useGzip: \(useGzip), autoDetectLanguage: \(autoDetectLanguage))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: [
            "providerID": providerID,
            "targetSampleRate": targetSampleRate,
            "useGzip": useGzip,
            "autoDetectLanguage": autoDetectLanguage
        ])
    }

    public init(appKey: String, accessToken: String, useGzip: Bool = true) {
        self.appKey = appKey
        self.accessToken = accessToken
        self.useGzip = useGzip
        self.autoDetectLanguage = false
        self.defaultHotwords = []
        self.defaultBoostingTableName = nil
    }

    public init(configuration: VolcengineRealtimeTranscriptionConfig) {
        self.appKey = configuration.appID.rawValue
        self.accessToken = configuration.accessToken.rawValue
        self.useGzip = configuration.useGzip
        self.autoDetectLanguage = configuration.autoDetectLanguage
        self.defaultHotwords = configuration.hotwords
        self.defaultBoostingTableName = configuration.boostingTableName
    }

    public func openFrames(language: String, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        try openFrames(language: Optional(language), hints: hints)
    }

    public func openFrames(language: String?, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        var requestObj: [String: Any] = [
            "model_name": "bigmodel",
            "enable_itn": true,
            "enable_punc": true,
            "show_utterances": true,
            "result_type": "full"
        ]
        var corpus: [String: Any] = [:]
        let rawTable = hints.boostingTableName ?? defaultBoostingTableName
        if let tableName = rawTable?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tableName.isEmpty {
            corpus["boosting_table_name"] = tableName
        }
        let effectiveHotwords = hints.hotwords.isEmpty ? defaultHotwords : hints.hotwords
        let words = DefaultAppleSpeechRequestFactory.normalizedHotwords(effectiveHotwords)
        let trimmedContext = hints.recentContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !words.isEmpty {
            var contextObject: [String: Any] = [
                "hotwords": words.map { ["word": $0] }
            ]
            if !trimmedContext.isEmpty {
                contextObject["dialog_history"] = trimmedContext
            }
            let contextData = try jsonData(contextObject)
            if let contextJSON = String(data: contextData, encoding: .utf8) {
                corpus["context"] = contextJSON
            }
        } else if !trimmedContext.isEmpty {
            corpus["context"] = trimmedContext
        }
        if !corpus.isEmpty {
            requestObj["corpus"] = corpus
        }
        var audioObj: [String: Any] = [
            "format": "pcm",
            "codec": "raw",
            "rate": targetSampleRate,
            "bits": 16,
            "channel": 1
        ]
        if !autoDetectLanguage,
           let resolvedLanguage = RealtimeLanguageResolver.normalizedForVolcengine(language) {
            audioObj["language"] = resolvedLanguage
        }
        let json = try jsonData([
            "user": ["uid": "voxkit-client"],
            "audio": audioObj,
            "request": requestObj
        ])
        let payload = useGzip ? gzip(json) : json
        return [.binary(saucPacket(messageType: 0x1, flags: 0x0, serialization: 0x1, compression: useGzip ? 0x1 : 0x0, payload: payload))]
    }
    public func audioFrame(_ pcm16: Data) -> RealtimeWireFrame {
        audioFrame(pcm16, sequence: 0)
    }
    public func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame {
        let payload = useGzip ? gzip(pcm16) : pcm16
        return .binary(saucPacket(messageType: 0x2, flags: 0x0, serialization: 0x0, compression: useGzip ? 0x1 : 0x0, payload: payload))
    }
    public func commitFrames() -> [RealtimeWireFrame] {
        [.binary(saucPacket(messageType: 0x2, flags: 0x2, serialization: 0x0, compression: 0x0, payload: Data()))]
    }
    public func parse(_ frame: Data) throws -> RealtimeProtocolEvent? {
        if frame.first == UInt8(ascii: "{") {
            return try parseGeneric(frame)
        }
        let bytes = [UInt8](frame)
        guard bytes.count >= 8 else { throw RealtimeAdapterError.invalidFrame }
        let version = bytes[0] >> 4
        let headerSize = Int(bytes[0] & 0x0F) * 4
        guard version == 0x1, headerSize >= 4, bytes.count >= headerSize + 4 else {
            throw RealtimeAdapterError.invalidFrame
        }
        let messageType = bytes[1] >> 4
        let flags = bytes[1] & 0x0F
        let serialization = bytes[2] >> 4
        let compression = bytes[2] & 0x0F
        if messageType == 0xF {
            return .init(kind: .failure)
        }
        guard messageType == 0x9 else { throw RealtimeAdapterError.invalidFrame }
        var offset = headerSize
        var envelopeSequence: UInt64?
        if (flags & 0x1) != 0 {
            guard bytes.count >= offset + 8 else { throw RealtimeAdapterError.invalidFrame }
            let rawSeq = Int32(bitPattern:
                (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
            )
            if rawSeq >= 0 { envelopeSequence = UInt64(rawSeq) }
            offset += 4
        }
        guard bytes.count >= offset + 4 else { throw RealtimeAdapterError.invalidFrame }
        let payloadSize = Int(
            (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        )
        offset += 4
        guard payloadSize >= 0, bytes.count == offset + payloadSize else {
            throw RealtimeAdapterError.invalidFrame
        }
        let rawPayload = Data(bytes[offset..<(offset + payloadSize)])
        let decoded: Data
        switch compression {
        case 0x0:
            decoded = rawPayload
        case 0x1:
            guard let unzipped = gunzip(rawPayload) else { throw RealtimeAdapterError.invalidFrame }
            decoded = unzipped
        default:
            throw RealtimeAdapterError.invalidFrame
        }
        guard serialization == 0x1 else { throw RealtimeAdapterError.invalidFrame }
        let isLastPacket = (flags & 0x2) != 0
        guard let event = try parseVolcengineJSON(decoded, isLastPacket: isLastPacket, envelopeSequence: envelopeSequence) else {
            return nil
        }
        return event
    }

    private func parseVolcengineJSON(_ data: Data, isLastPacket: Bool, envelopeSequence: UInt64?) throws -> RealtimeProtocolEvent? {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RealtimeAdapterError.invalidFrame
        }
        if object["type"] is String {
            guard let event = try parseGeneric(data) else { return nil }
            let kind: RealtimeProtocolEvent.Kind = (isLastPacket && (event.kind == .partial || event.kind == .final)) ? .completed : event.kind
            let seq = event.sequence ?? envelopeSequence
            return .init(
                kind: kind,
                text: event.text,
                itemID: event.itemID,
                sequence: seq,
                hasInvalidSequence: event.hasInvalidSequence,
                isReplacement: true
            )
        }
        guard let result = object["result"] as? [String: Any] else {
            throw RealtimeAdapterError.invalidFrame
        }
        let utterances = result["utterances"] as? [[String: Any]] ?? []
        let resolvedText = resolvedVolcengineText(result: result, utterances: utterances)
        let hasDefinite = isLastPacket || utterances.contains { ($0["definite"] as? Bool) == true }
        let parsedSeq = sequence(object)
        let effectiveSeq = parsedSeq.value ?? envelopeSequence
        let itemID = stableItemID(object)
        if isLastPacket {
            return .init(
                kind: .completed,
                text: resolvedText,
                itemID: itemID,
                sequence: effectiveSeq,
                hasInvalidSequence: parsedSeq.invalid,
                isReplacement: true
            )
        }
        if hasDefinite {
            return .init(
                kind: .final,
                text: resolvedText,
                itemID: itemID,
                sequence: effectiveSeq,
                hasInvalidSequence: parsedSeq.invalid,
                isReplacement: true
            )
        }
        if let resolvedText, !resolvedText.isEmpty {
            return .init(
                kind: .partial,
                text: resolvedText,
                itemID: itemID,
                sequence: effectiveSeq,
                hasInvalidSequence: parsedSeq.invalid,
                isReplacement: true
            )
        }
        return .init(
            kind: .ready,
            itemID: itemID,
            sequence: effectiveSeq,
            hasInvalidSequence: parsedSeq.invalid,
            isReplacement: true
        )
    }

    private func resolvedVolcengineText(result: [String: Any], utterances: [[String: Any]]) -> String? {
        if let text = result["text"] as? String {
            if !text.isEmpty || utterances.isEmpty {
                return text
            }
        }
        let utteranceTexts = utterances.compactMap { $0["text"] as? String }.filter { !$0.isEmpty }
        if !utteranceTexts.isEmpty {
            return utteranceTexts.joined()
        }
        return result["text"] as? String
    }

    private func saucPacket(messageType: UInt8, flags: UInt8, serialization: UInt8, compression: UInt8, payload: Data) -> Data {
        var packet = Data([
            0x11,
            (messageType << 4) | (flags & 0x0F),
            (serialization << 4) | (compression & 0x0F),
            0x00
        ])
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }
}

public struct Qwen3RealtimeASRAdapter: RealtimeProtocolAdapter {
    public let providerID = ASRProviderID.qwen3RealtimeASR
    public let targetSampleRate = 16_000
    public init() {}
    public func openFrames(language: String, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        [.text(try jsonData(["type": "start", "language": language, "server_vad": true, "context": hints.recentContext ?? ""]))]
    }
    public func audioFrame(_ pcm16: Data) -> RealtimeWireFrame { audioFrame(pcm16, sequence: 0) }
    public func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame { .binary(pcm16) }
    public func commitFrames() -> [RealtimeWireFrame] { [.text(Data(#"{"type":"stop"}"#.utf8))] }
    public func parse(_ frame: Data) throws -> RealtimeProtocolEvent? { try parseGeneric(frame) }
}

public struct ElevenLabsScribeAdapter: RealtimeProtocolAdapter {
    public let providerID = ASRProviderID.elevenLabsScribe
    public let targetSampleRate = 16_000
    public let version: String
    public init(version: String = "scribe_v2_realtime") { self.version = version }
    public func openFrames(language: String, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        [.text(try jsonData(["type": "session.start", "model": version, "language": language, "keyterms": hints.hotwords]))]
    }
    public func audioFrame(_ pcm16: Data) -> RealtimeWireFrame { audioFrame(pcm16, sequence: 0) }
    public func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame { .binary(pcm16) }
    public func commitFrames() -> [RealtimeWireFrame] { [.text(Data(#"{"type":"session.end"}"#.utf8))] }
    public func parse(_ frame: Data) throws -> RealtimeProtocolEvent? { try parseGeneric(frame) }
}

private func parseGeneric(_ data: Data) throws -> RealtimeProtocolEvent? {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = object["type"] as? String else { throw RealtimeAdapterError.invalidFrame }
    let text = (object["text"] as? String) ?? (object["transcript"] as? String)
    let itemID = stableItemID(object)
    let eventSequence = sequence(object)
    if type.localizedCaseInsensitiveContains("error") { return .init(kind: .failure, itemID: itemID, sequence: eventSequence.value, hasInvalidSequence: eventSequence.invalid) }
    if type.localizedCaseInsensitiveContains("ready") || type.localizedCaseInsensitiveContains("started") { return .init(kind: .ready, itemID: itemID, sequence: eventSequence.value, hasInvalidSequence: eventSequence.invalid) }
    if type.localizedCaseInsensitiveContains("completed") {
        return .init(kind: .completed, text: text, itemID: itemID, sequence: eventSequence.value, hasInvalidSequence: eventSequence.invalid)
    }
    if type.localizedCaseInsensitiveContains("final") { return .init(kind: .final, text: text, itemID: itemID, sequence: eventSequence.value, hasInvalidSequence: eventSequence.invalid) }
    if text != nil { return .init(kind: .partial, text: text, itemID: itemID, sequence: eventSequence.value, hasInvalidSequence: eventSequence.invalid) }
    return nil
}
