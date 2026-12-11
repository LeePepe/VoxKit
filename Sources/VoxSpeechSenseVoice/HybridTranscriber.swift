import Foundation
import VoxCore
import VoxSpeech

public final class HybridLocalSenseVoiceTranscriber: SpeechAvailabilityProviding, SpeechSessionSource,
    MultiRecognizerSpeechSource, ModelLoadingStateProviding, QuickRecordingReleaseControlling, Sendable {
    private let core: HybridWhisperTranscriber
    private let store: SenseVoiceModelStore
    private let engine: any SenseVoiceEngine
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
    }

    public var isSpeechAvailable: Bool { core.isSpeechAvailable }
    public var providerKind: ASRProviderType { .custom }
    public var supportedLanguages: [Locale] { Locale.availableIdentifiers.map(Locale.init(identifier:)) }
    public var isActive: Bool { core.isActive }
    public var hasMicrophonePermission: Bool { core.hasMicrophonePermission }
    public var hasSpeechPermission: Bool { core.hasSpeechPermission }
    public func requestMicrophonePermission() async -> Bool { await core.requestMicrophonePermission() }
    public func requestSpeechPermission() async -> Bool { await core.requestSpeechPermission() }
    public func captureStates() -> AsyncStream<AudioCaptureState> { core.captureStates() }
    public func audioLevels() -> AsyncStream<Float> { core.audioLevels() }
    public func startSession(language: Locale) async throws -> any SpeechSession { try await core.startSession(language: language) }

    public var modelLoadingState: ModelLoadingState { store.modelLoadingState }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> { store.modelLoadingStates() }

    public func prepareQuickRecording() throws { try core.prepareQuickRecording() }
    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot { try core.freezeQuickRecordingRelease() }
    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        try await core.completeQuickRecordingRelease(snapshot)
    }

    public func prepareModel() async throws {
        try await engine.prepare()
    }

    public func startModelPreloadIfNeeded() {
        guard store.modelLoadingState == .idle else { return }
        Task { [engine] in
            do { try await engine.prepare() }
            catch { }
        }
    }
}
