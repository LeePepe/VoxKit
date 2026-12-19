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
    private enum PreparationState: Sendable { case idle, preparing, ready }
    private let preparationState = Mutex<PreparationState>(.idle)
    public let merger: (any TranscriptionMerger)?

    public init(
        modelStore: SenseVoiceModelStore,
        engine: any SenseVoiceEngine,
        logger: any VoxLogger = NoopVoxLogger(),
        merger: (any TranscriptionMerger)? = nil,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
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
            hintsProvider: hintsProvider,
            storageLocations: storageLocations
        )
        fallback = SenseVoiceAppleFallbackSource(
            local: core,
            apple: AppleSpeechTranscriber(locale: Locale(identifier: "zh-Hans"), logger: logger,
                                          hintsProvider: hintsProvider,
                                          storageLocations: storageLocations),
            localLoading: engineReadiness
        )
    }

    init(
        modelStore: SenseVoiceModelStore,
        engine: any SenseVoiceEngine,
        localRecorder: any AudioBufferSource,
        localRecognizer: any SpeechRecognizing,
        appleRecorder: any AudioBufferSource,
        appleRecognizer: any SpeechRecognizing,
        speechAuthorizationProvider: any SpeechAuthorizationProviding,
        logger: any VoxLogger = NoopVoxLogger(),
        merger: (any TranscriptionMerger)? = nil,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        storageLocations: VoxStorageLocations
    ) {
        self.store = modelStore
        self.engine = engine
        self.fallbackReadiness = SenseVoiceRuntimeReadiness()
        self.engineReadiness = (engine as? any SenseVoiceRuntimeReadinessProviding)?.runtimeReadiness ?? fallbackReadiness
        self.merger = merger
        core = HybridWhisperTranscriber(
            recorder: localRecorder,
            speechRecognizer: localRecognizer,
            speechAuthorizationProvider: speechAuthorizationProvider,
            whisperEngine: SenseVoiceBatchAdapter(engine: engine),
            realtimeSessionMaker: DefaultRealtimeSessionMaker(),
            logger: logger,
            merger: merger,
            hintsProvider: hintsProvider,
            storageLocations: storageLocations
        )
        fallback = SenseVoiceAppleFallbackSource(
            local: core,
            apple: AppleSpeechTranscriber(
                recorder: appleRecorder,
                speechRecognizer: appleRecognizer,
                speechAuthorizationProvider: speechAuthorizationProvider,
                logger: logger,
                hintsProvider: hintsProvider,
                storageLocations: storageLocations
            ),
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
        do {
            try await engine.prepare()
            preparationState.withLock { $0 = .ready }
            if runtimeReadiness == nil { fallbackReadiness.update(.ready) }
        } catch is CancellationError {
            preparationState.withLock { $0 = .idle }
            throw CancellationError()
        } catch {
            preparationState.withLock { $0 = .idle }
            throw sanitizedSenseVoiceError(error)
        }
    }

    public func startModelPreloadIfNeeded() {
        let state = engineReadiness.modelLoadingState
        let shouldStart = preparationState.withLock { current -> Bool in
            guard current == .idle, !state.isInProgress else { return false }
            current = .preparing
            return true
        }
        guard shouldStart else { return }
        Task { [engine, fallbackReadiness] in
            do {
                try await engine.prepare()
                preparationState.withLock { $0 = .ready }
                if runtimeReadiness == nil { fallbackReadiness.update(.ready) }
            } catch {
                preparationState.withLock { $0 = .idle }
            }
        }
    }
}
