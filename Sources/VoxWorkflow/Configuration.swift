import Foundation
import VoxCore
import VoxLLM
import VoxRefine
import VoxSpeech

public struct WorkflowExecutionConfiguration: Sendable {
    public let azureFoundryConfig: LLMProviderConfig?
    public let openAICompatibleLLMConfig: OpenAICompatibleLLMConfig?
    public let whisperConfig: AzureWhisperConfig?
    public let realtimeConfig: AzureRealtimeTranscriptionConfig?
    public let volcengineRealtimeConfig: VolcengineRealtimeTranscriptionConfig?
    public let hintsProvider: any RecognitionHintsProviding
    public let logger: any VoxLogger
    public let telemetry: any VoxTelemetry
    public let storageLocations: VoxStorageLocations?
    package let providers: [LLMProviderType: any LLMProvider]
    package let merger: (any TranscriptionMerger)?
    package let speechFactories: [NodeKindID: any SpeechSessionFactory]

    public init(azureFoundryConfig: LLMProviderConfig? = nil,
                openAICompatibleLLMConfig: OpenAICompatibleLLMConfig? = nil,
                whisperConfig: AzureWhisperConfig? = nil,
                realtimeConfig: AzureRealtimeTranscriptionConfig? = nil,
                volcengineRealtimeConfig: VolcengineRealtimeTranscriptionConfig? = nil,
                hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
                logger: any VoxLogger = NoopVoxLogger(), telemetry: any VoxTelemetry = NoopVoxTelemetry(),
                storageLocations: VoxStorageLocations? = nil) {
        self.azureFoundryConfig = azureFoundryConfig
        self.openAICompatibleLLMConfig = openAICompatibleLLMConfig
        self.whisperConfig = whisperConfig
        self.realtimeConfig = realtimeConfig
        self.volcengineRealtimeConfig = volcengineRealtimeConfig
        self.hintsProvider = hintsProvider
        self.logger = logger
        self.telemetry = telemetry
        self.storageLocations = storageLocations
        var providers: [LLMProviderType: any LLMProvider] = [.appleIntelligence: AppleIntelligenceProvider(logger: logger)]
        if let azureFoundryConfig { providers[.azureFoundry] = AzureFoundryProvider(config: azureFoundryConfig, logger: logger) }
        if let openAICompatibleLLMConfig { providers[.openAICompatible] = OpenAICompatibleLLMProvider(config: openAICompatibleLLMConfig, logger: logger) }
        self.providers = providers
        self.merger = Self.makeMerger(providers: providers, logger: logger)
        speechFactories = [:]
    }

    package init(providers: [LLMProviderType: any LLMProvider], merger: (any TranscriptionMerger)? = nil,
                 speechFactories: [NodeKindID: any SpeechSessionFactory] = [:],
                 hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
                 logger: any VoxLogger = NoopVoxLogger(), telemetry: any VoxTelemetry = NoopVoxTelemetry()) {
        azureFoundryConfig = nil
        openAICompatibleLLMConfig = nil
        whisperConfig = nil
        realtimeConfig = nil
        volcengineRealtimeConfig = nil
        self.hintsProvider = hintsProvider
        storageLocations = nil
        self.providers = providers
        self.merger = merger ?? Self.makeMerger(providers: providers, logger: logger)
        self.speechFactories = speechFactories
        self.logger = logger
        self.telemetry = telemetry
    }

    private static func makeMerger(providers: [LLMProviderType: any LLMProvider], logger: any VoxLogger) -> any TranscriptionMerger {
        let service = DefaultLLMService(providers: providers, logger: logger)
        let provider: LLMProviderType
        if providers[.azureFoundry] != nil {
            provider = .azureFoundry
        } else if providers[.openAICompatible] != nil {
            provider = .openAICompatible
        } else {
            provider = .appleIntelligence
        }
        try? service.setProvider(LLMProviderConfig(providerType: provider, modelIdentifier: "workflow"))
        return LLMTranscriptionMerger(llmService: service, logger: logger)
    }

    package func speechSource(for kind: NodeKindID) async throws -> any SpeechSessionSource {
        if let factory = speechFactories[kind] { return try await factory.makeSource() }
        guard let storageLocations else { throw WorkflowRuntimeError.nodeFailed }
        switch kind {
        case .speechApple:
            return AppleSpeechTranscriber(logger: logger, hintsProvider: hintsProvider, storageLocations: storageLocations)
        case .speechAzureBatch:
            guard let whisperConfig else { throw WorkflowRuntimeError.nodeFailed }
            return AzureWhisperTranscriber(config: whisperConfig, logger: logger, hintsProvider: hintsProvider,
                                           storageLocations: storageLocations)
        case .speechAzureRealtime:
            guard let whisperConfig, let realtimeConfig else { throw WorkflowRuntimeError.nodeFailed }
            return HybridWhisperTranscriber(whisperConfig: whisperConfig, realtimeConfig: realtimeConfig,
                                           logger: logger, hintsProvider: hintsProvider, storageLocations: storageLocations)
        case .speechVolcengineRealtime:
            guard let volcengineRealtimeConfig else { throw WorkflowRuntimeError.nodeFailed }
            return VolcengineHybridTranscriber(config: volcengineRealtimeConfig, logger: logger,
                                               merger: merger, hintsProvider: hintsProvider,
                                               storageLocations: storageLocations)
        default: throw WorkflowRuntimeError.nodeFailed
        }
    }
}
