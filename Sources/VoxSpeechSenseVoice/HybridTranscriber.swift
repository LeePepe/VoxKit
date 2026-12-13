import Foundation
import Synchronization
import VoxCore
import VoxSpeech

public final class HybridLocalSenseVoiceTranscriber: SpeechAvailabilityProviding, SpeechSessionSource,
    MultiRecognizerSpeechSource, ModelLoadingStateProviding, QuickRecordingReleaseControlling, Sendable {
    private let core: HybridWhisperTranscriber
    private let fallback: SenseVoiceAppleFallbackSource
    private let store: SenseVoiceModelStore
    private let engine: any SenseVoiceEngine
    private let fallbackReadiness: SenseVoiceRuntimeReadiness
    private let engineReadiness: any ModelLoadingStateProviding
    private let preparationState = Mutex(false)
    public let merger: (any TranscriptionMerger)?

    public init(
        modelStore: SenseVoiceModelStore,
        engine: any SenseVoiceEngine,
        logger: any VoxLogger = NoopVoxLogger(),
        merger: (any TranscriptionMerger)? = nil,
        storageLocations: VoxStorageLocations
    ) {
        self.store = modelStore
        self.engine = engine
        self.fallbackReadiness = SenseVoiceRuntimeReadiness()
        self.engineReadiness = (engine as? any SenseVoiceRuntimeReadinessProviding)?.runtimeReadiness ?? fallbackReadiness
        self.merger = merger
        core = HybridWhisperTranscriber(
            recorder: MicrophoneRecorder(logger: logger, storageLocations: storageLocations),
            speechRecognizer: SystemSpeechRecognizer(locale: Locale(identifier: "zh-Hans")),
            speechAuthorizationProvider: SystemSpeechAuthorizationProvider(),
            whisperEngine: SenseVoiceBatchAdapter(engine: engine),
            realtimeSessionMaker: DefaultRealtimeSessionMaker(),
            logger: logger,
            merger: merger,
            storageLocations: storageLocations
        )
        fallback = SenseVoiceAppleFallbackSource(
            local: core,
            apple: AppleSpeechTranscriber(locale: Locale(identifier: "zh-Hans"), logger: logger,
                                          storageLocations: storageLocations),
            localLoading: engineReadiness
        )
    }

    public var isSpeechAvailable: Bool { core.isSpeechAvailable }
    public var providerKind: ASRProviderType { .custom }
    public var supportedLanguages: [Locale] { Locale.availableIdentifiers.map(Locale.init(identifier:)) }
    public var isActive: Bool { fallback.isActive }
    public var hasMicrophonePermission: Bool { fallback.hasMicrophonePermission }
    public var hasSpeechPermission: Bool { fallback.hasSpeechPermission }
    public func requestMicrophonePermission() async -> Bool { await fallback.requestMicrophonePermission() }
    public func requestSpeechPermission() async -> Bool { await fallback.requestSpeechPermission() }
    public func captureStates() -> AsyncStream<AudioCaptureState> { fallback.captureStates() }
    public func audioLevels() -> AsyncStream<Float> { fallback.audioLevels() }
    public func startSession(language: Locale) async throws -> any SpeechSession { try await fallback.startSession(language: language) }

    private var runtimeReadiness: (any ModelLoadingStateProviding)? {
        (engine as? any SenseVoiceRuntimeReadinessProviding)?.runtimeReadiness
    }
    public var modelLoadingState: ModelLoadingState { engineReadiness.modelLoadingState }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> {
        engineReadiness.modelLoadingStates()
    }

    public func prepareQuickRecording() throws { try fallback.prepareQuickRecording() }
    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot { try fallback.freezeQuickRecordingRelease() }
    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        try await fallback.completeQuickRecordingRelease(snapshot)
    }

    public func prepareModel() async throws {
        try await engine.prepare()
        preparationState.withLock { $0 = true }
        if runtimeReadiness == nil { fallbackReadiness.update(.ready) }
    }

    public func startModelPreloadIfNeeded() {
        let state = engineReadiness.modelLoadingState
        guard !preparationState.withLock({ $0 }) && !state.isInProgress else { return }
        preparationState.withLock { $0 = true }
        Task { [engine, fallbackReadiness] in
            do {
                try await engine.prepare()
                if runtimeReadiness == nil { fallbackReadiness.update(.ready) }
            } catch { }
        }
    }
}
