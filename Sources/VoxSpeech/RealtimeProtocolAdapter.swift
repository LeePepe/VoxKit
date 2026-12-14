import Foundation
import VoxCore

public struct RealtimeProviderHints: Sendable, Equatable {
    public let hotwords: [String]
    public let recentContext: String?

    public init(hotwords: [String] = [], recentContext: String? = nil) {
        self.hotwords = hotwords
        self.recentContext = recentContext
    }
}

public enum RealtimeWireFrame: Sendable, Equatable {
    case text(Data)
    case binary(Data)
}

public protocol RealtimeProtocolAdapter: Sendable {
    var providerID: ASRProviderID { get }
    var targetSampleRate: Int { get }
    func openFrames(language: String, hints: RealtimeProviderHints) throws -> [RealtimeWireFrame]
    func audioFrame(_ pcm16: Data) -> RealtimeWireFrame
    func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame
    func commitFrames() -> [RealtimeWireFrame]
    func parse(_ frame: Data) throws -> RealtimeProtocolEvent?
    func acknowledgementSequence(from event: RealtimeProtocolEvent) -> UInt64?
}

public extension RealtimeProtocolAdapter {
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

    public init(kind: Kind, text: String? = nil, itemID: String? = nil, sequence: UInt64? = nil,
                hasInvalidSequence: Bool = false) {
        self.kind = kind; self.text = text; self.itemID = itemID; self.sequence = sequence
        self.hasInvalidSequence = hasInvalidSequence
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
        var transcription: [String: Any] = ["model": configuration.deployment, "language": language]
        if !hints.hotwords.isEmpty { transcription["prompt"] = hints.hotwords.joined(separator: ", ") }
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

public struct VolcengineSeedASRAdapter: RealtimeProtocolAdapter {
    public let providerID = ASRProviderID.volcengineSeedASR
    public let targetSampleRate = 16_000
    public let appKey: String
    public let accessToken: String
    public let useGzip: Bool

    public init(appKey: String, accessToken: String, useGzip: Bool = true) {
        self.appKey = appKey; self.accessToken = accessToken; self.useGzip = useGzip
    }
    public func openFrames(language: String, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        var requestObj: [String: Any] = [
            "model_name": "bigmodel",
            "enable_itn": true,
            "enable_punc": true,
            "result_type": "single"
        ]
        var corpus: [String: Any] = [:]
        if let recentContext = hints.recentContext, !recentContext.isEmpty {
            corpus["context"] = recentContext
        }
        if !hints.hotwords.isEmpty {
            corpus["boosting_table_name"] = hints.hotwords.joined(separator: ",")
        }
        if !corpus.isEmpty {
            requestObj["corpus"] = corpus
        }
        let audioObj: [String: Any] = [
            "format": "pcm",
            "codec": "raw",
            "rate": targetSampleRate,
            "bits": 16,
            "channel": 1,
            "language": language
        ]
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
            if kind != event.kind || seq != event.sequence {
                return .init(
                    kind: kind,
                    text: event.text,
                    itemID: event.itemID,
                    sequence: seq,
                    hasInvalidSequence: event.hasInvalidSequence
                )
            }
            return event
        }
        guard let result = object["result"] as? [String: Any] else {
            throw RealtimeAdapterError.invalidFrame
        }
        let text = result["text"] as? String
        let utterances = result["utterances"] as? [[String: Any]] ?? []
        let hasDefinite = isLastPacket || utterances.contains { ($0["definite"] as? Bool) == true }
        let parsedSeq = sequence(object)
        let effectiveSeq = parsedSeq.value ?? envelopeSequence
        let itemID = stableItemID(object)
        if isLastPacket {
            return .init(kind: .completed, text: text, itemID: itemID, sequence: effectiveSeq, hasInvalidSequence: parsedSeq.invalid)
        }
        if hasDefinite {
            return .init(kind: .final, text: text, itemID: itemID, sequence: effectiveSeq, hasInvalidSequence: parsedSeq.invalid)
        }
        if let text, !text.isEmpty {
            return .init(kind: .partial, text: text, itemID: itemID, sequence: effectiveSeq, hasInvalidSequence: parsedSeq.invalid)
        }
        return .init(kind: .ready, itemID: itemID, sequence: effectiveSeq, hasInvalidSequence: parsedSeq.invalid)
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
