import VoxCore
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
