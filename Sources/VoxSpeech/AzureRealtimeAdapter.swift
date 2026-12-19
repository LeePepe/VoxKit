import Foundation
import VoxCore

/// Azure's realtime deployment uses the OpenAI-compatible transcription wire contract.
public struct AzureRealtimeAdapter: RealtimeProtocolAdapter {
    private let base: OpenAIRealtimeAdapter
    public let providerID = ASRProviderID.azureRealtime
    public let targetSampleRate = 24_000

    public init(configuration: AzureRealtimeTranscriptionConfig) {
        base = OpenAIRealtimeAdapter(configuration: configuration)
    }

    public func openFrames(language: String, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        try base.openFrames(language: language, hints: hints)
    }

    public func openFrames(language: String?, hints: RealtimeProviderHints = .init()) throws -> [RealtimeWireFrame] {
        try base.openFrames(language: language, hints: hints)
    }

    public func audioFrame(_ pcm16: Data) -> RealtimeWireFrame { base.audioFrame(pcm16) }
    public func audioFrame(_ pcm16: Data, sequence: UInt64) -> RealtimeWireFrame { base.audioFrame(pcm16, sequence: sequence) }
    public func commitFrames() -> [RealtimeWireFrame] { base.commitFrames() }
    public func parse(_ frame: Data) throws -> RealtimeProtocolEvent? { try base.parse(frame) }
}
