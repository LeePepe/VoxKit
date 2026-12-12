import VoxCore
import VoxLLM
import VoxSpeech
import VoxWorkflow
import VoxSpeechSenseVoice

public extension NodeKindID {
    static let speechSenseVoiceLocal: Self = "speech.sensevoice.local"
}

public extension Preset {
    static let hybridSenseVoice = Preset(
        id: "hybrid.sensevoice",
        speech: WorkflowDefinition(entry: .speech) {
            NodeSpec(id: "capture", kind: .captureMicrophone)
            NodeSpec(id: "sensevoice", kind: .speechSenseVoiceLocal,
                     inputs: [PortRef(nodeID: "capture", port: "audio")])
            NodeSpec(id: "output", kind: .outputText,
                     inputs: [PortRef(nodeID: "sensevoice", port: "text")])
        },
        refine: Preset.appleSpeech.refine
    )
}

public struct SenseVoiceWorkflowConfiguration: Sendable {
    public let sourceFactory: any SpeechSessionFactory

    public init(sourceFactory: any SpeechSessionFactory) {
        self.sourceFactory = sourceFactory
    }

    public func speechFactories() -> [NodeKindID: any SpeechSessionFactory] {
        [.speechSenseVoiceLocal: sourceFactory]
    }

    public func makeRuntimeConfiguration(
        logger: any VoxLogger = NoopVoxLogger(),
        telemetry: any VoxTelemetry = NoopVoxTelemetry(),
        providers: [LLMProviderType: any LLMProvider] = [:],
        merger: (any TranscriptionMerger)? = nil
    ) -> WorkflowExecutionConfiguration {
        WorkflowExecutionConfiguration(providers: providers, merger: merger,
                                       speechFactories: speechFactories(), logger: logger, telemetry: telemetry)
    }
}

public enum WorkflowSenseVoice {
    @discardableResult
    public static func registerNodes(in registry: NodeRegistry) -> VoxLabel {
        registry.register(
            NodeSignature(kind: .speechSenseVoiceLocal, allowedEntries: [.speech], inputTypes: [.audio], outputType: .text),
            handler: SenseVoiceWorkflowNodeHandler())
    }
}

private struct SenseVoiceWorkflowNodeHandler: WorkflowNodeHandler {
    func execute(context: WorkflowNodeContext) async throws -> WorkflowNodeValue {
        guard context.configuration.speechFactories[.speechSenseVoiceLocal] != nil else {
            throw WorkflowRuntimeError.nodeFailed
        }
        return try await BuiltInWorkflowNodeHandler.transcribe(context: context)
    }
}
