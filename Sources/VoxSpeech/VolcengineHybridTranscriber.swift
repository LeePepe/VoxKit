import AVFoundation
import Foundation
import Speech
import Synchronization
import VoxCore

/// 豆包 / 火山引擎 Seed-ASR（SAUC v3 16kHz 实时流式）+ 可选 Apple Speech 预览与兜底混合转录器。
///
/// - **主轨**：`VolcengineSeedASR` 16kHz PCM16 SAUC v3 WebSocket 实时流式识别，通过 `hintsProvider` 动态读取共享热词注入 `corpus.context`；
/// - **预览 & 兜底**（`enableAppleSpeechFallback == true` 时）：并行运行 Apple `SFSpeechRecognizer`（同样注入 `hintsProvider`）提供本地低延迟预览，并在豆包连接失败/鉴权失败/错误帧 `0xF` 时自动回退到 Apple Speech 识别结果；
/// - **零 Azure 强依赖**：只配置豆包凭据即可独立完成录音、实时字幕、最终收口与失败回退。
public final class VolcengineHybridTranscriber: NSObject, @unchecked Sendable { // Sendable: Apple Speech (SFSpeechRecognizer/SFSpeechAudioBufferRecognitionRequest/SFSpeechRecognitionTask) callback boundary; all mutable state is guarded by stateMutex.

    // MARK: - Dependencies

    fileprivate let recorder: any AudioBufferSource
    private let config: VolcengineRealtimeTranscriptionConfig
    private let enableAppleSpeechFallback: Bool
    fileprivate let speechRecognizerProvider: any SpeechRecognizing
    fileprivate let speechAuthorizationProvider: any SpeechAuthorizationProviding
    private let transportFactory: @Sendable () -> any RealtimeTranscriptionTransport
    private let sessionTimeout: Duration
    private struct State: @unchecked Sendable { // Sendable: Apple Speech request/task callback references are guarded by stateMutex.
        var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
        var recognitionTask: (any SpeechRecognitionTasking)?
        var appleFinalWaiter: CheckedContinuation<Void, Never>?
        var appleFinalReceived = false
    }
    private let stateMutex = Mutex(State())
    private struct RelayBindingState: Sendable { var relayID: UUID? }
    private let relayBindingMutex = Mutex(RelayBindingState())

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest? {
        get { stateMutex.withLock { $0.recognitionRequest } }
        set { stateMutex.withLock { $0.recognitionRequest = newValue } }
    }
    private var recognitionTask: (any SpeechRecognitionTasking)? {
        get { stateMutex.withLock { $0.recognitionTask } }
        set { stateMutex.withLock { $0.recognitionTask = newValue } }
    }

    // MARK: - Publishers

    package let sessionRelay = SpeechSessionRelay()
    fileprivate let captureStateSubject = AsyncValueRelay<AudioCaptureState>(.idle)

    // MARK: - State

    private let temporaryAudioStore: TemporaryAudioStore?
    private let logger: any VoxLogger
    private let hintsProvider: any RecognitionHintsProviding
    private let recording = HybridRecordingLifecycle()
    private let appleFallbackGracePeriod: Duration

    /// 可选的 LLM 合并器；当开启 Apple Speech 预览且配置了合并器时，可与云端结果合并。
    public let merger: (any TranscriptionMerger)?

    // MARK: - Public Initializers

    public init(
        config: VolcengineRealtimeTranscriptionConfig,
        enableAppleSpeechFallback: Bool = true,
        logger: any VoxLogger = NoopVoxLogger(),
        merger: (any TranscriptionMerger)? = nil,
        hotwords: [String] = [],
        storageLocations: VoxStorageLocations
    ) {
        let initialWords = hotwords.isEmpty ? config.hotwords : hotwords
        let effectiveConfig = initialWords.isEmpty ? config : config.withHotwords(initialWords)
        self.config = effectiveConfig
        self.enableAppleSpeechFallback = enableAppleSpeechFallback
        self.recorder = MicrophoneRecorder(logger: logger, storageLocations: storageLocations)
        self.temporaryAudioStore = TemporaryAudioStore(storageLocations: storageLocations)
        self.speechRecognizerProvider = SystemSpeechRecognizer(locale: Locale(identifier: "zh-Hans"))
        self.speechAuthorizationProvider = SystemSpeechAuthorizationProvider()
        self.transportFactory = { DefaultRealtimeTranscriptionTransport() }
        self.sessionTimeout = .seconds(8)
        self.appleFallbackGracePeriod = .milliseconds(800)
        self.logger = logger
        self.hintsProvider = StaticRecognitionHintsProvider(hotwords: initialWords)
        self.merger = merger
        super.init()
    }

    public init(
        config: VolcengineRealtimeTranscriptionConfig,
        enableAppleSpeechFallback: Bool = true,
        logger: any VoxLogger = NoopVoxLogger(),
        merger: (any TranscriptionMerger)? = nil,
        recognitionHints: RecognitionHints,
        storageLocations: VoxStorageLocations
    ) {
        self.config = config
        self.enableAppleSpeechFallback = enableAppleSpeechFallback
        self.recorder = MicrophoneRecorder(logger: logger, storageLocations: storageLocations)
        self.temporaryAudioStore = TemporaryAudioStore(storageLocations: storageLocations)
        self.speechRecognizerProvider = SystemSpeechRecognizer(locale: Locale(identifier: "zh-Hans"))
        self.speechAuthorizationProvider = SystemSpeechAuthorizationProvider()
        self.transportFactory = { DefaultRealtimeTranscriptionTransport() }
        self.sessionTimeout = .seconds(8)
        self.appleFallbackGracePeriod = .milliseconds(800)
        self.logger = logger
        self.hintsProvider = StaticRecognitionHintsProvider(hints: recognitionHints)
        self.merger = merger
        super.init()
    }

    public init(
        config: VolcengineRealtimeTranscriptionConfig,
        enableAppleSpeechFallback: Bool = true,
        logger: any VoxLogger = NoopVoxLogger(),
        merger: (any TranscriptionMerger)? = nil,
        hintsProvider: any RecognitionHintsProviding,
        storageLocations: VoxStorageLocations
    ) {
        self.config = config
        self.enableAppleSpeechFallback = enableAppleSpeechFallback
        self.recorder = MicrophoneRecorder(logger: logger, storageLocations: storageLocations)
        self.temporaryAudioStore = TemporaryAudioStore(storageLocations: storageLocations)
        self.speechRecognizerProvider = SystemSpeechRecognizer(locale: Locale(identifier: "zh-Hans"))
        self.speechAuthorizationProvider = SystemSpeechAuthorizationProvider()
        self.transportFactory = { DefaultRealtimeTranscriptionTransport() }
        self.sessionTimeout = .seconds(8)
        self.appleFallbackGracePeriod = .milliseconds(800)
        self.logger = logger
        self.hintsProvider = hintsProvider
        self.merger = merger
        super.init()
    }

    // MARK: - Internal / Testable Seams

    init(
        config: VolcengineRealtimeTranscriptionConfig,
        enableAppleSpeechFallback: Bool = true,
        recorder: any AudioBufferSource,
        speechRecognizer: any SpeechRecognizing,
        speechAuthorizationProvider: any SpeechAuthorizationProviding,
        transportFactory: @escaping @Sendable () -> any RealtimeTranscriptionTransport,
        sessionTimeout: Duration = .seconds(8),
        appleFallbackGracePeriod: Duration = .milliseconds(800),
        logger: any VoxLogger = NoopVoxLogger(),
        merger: (any TranscriptionMerger)? = nil,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        storageLocations: VoxStorageLocations
    ) {
        self.config = config
        self.enableAppleSpeechFallback = enableAppleSpeechFallback
        self.recorder = recorder
        self.temporaryAudioStore = TemporaryAudioStore(storageLocations: storageLocations)
        self.speechRecognizerProvider = speechRecognizer
        self.speechAuthorizationProvider = speechAuthorizationProvider
        self.transportFactory = transportFactory
        self.sessionTimeout = sessionTimeout
        self.appleFallbackGracePeriod = appleFallbackGracePeriod
        self.logger = logger
        self.hintsProvider = hintsProvider
        self.merger = merger
        super.init()
    }
}

// MARK: - SpeechSessionSource / SessionDriving

extension VolcengineHybridTranscriber: SpeechAvailabilityProviding, SessionDriving, MultiRecognizerSpeechSource {

    package func sessionFinalizationPolicy(for id: UUID) -> SpeechFinalizationPolicy {
        recording.session(forRelay: id)?.finalizationPolicy ?? .directAppleFallback
    }
    package func bindSessionID(_ id: UUID) { relayBindingMutex.withLock { $0.relayID = id } }
    public func updateFinalizationPolicy(_ policy: SpeechFinalizationPolicy) {
        let relayID = relayBindingMutex.withLock { $0.relayID }
        guard let relayID else { return }
        _ = recording.setFinalizationPolicyForRelay(policy, relayID: relayID)
    }
    package func setSessionFinalizationPolicy(_ policy: SpeechFinalizationPolicy, id: UUID) {
        _ = recording.setFinalizationPolicyForRelay(policy, relayID: id)
    }

    public var isSpeechAvailable: Bool {
        if enableAppleSpeechFallback {
            return hasSpeechPermission && speechRecognizerProvider.isAvailable
        }
        return true
    }

    public var providerKind: ASRProviderType { .custom }
    public var supportedLanguages: [Locale] { SFSpeechRecognizer.supportedLocales().map { $0 } }
    public var isActive: Bool { isTranscribing }
    package var isBusyStarting: Bool { recording.isStartingAny }
    public var hasMicrophonePermission: Bool { recorder.hasPermission }
    public var hasSpeechPermission: Bool {
        enableAppleSpeechFallback ? (speechAuthorizationProvider.speechAuthorizationStatus == .authorized) : true
    }
    public func requestMicrophonePermission() async -> Bool { await recorder.requestPermission() }
    public func requestSpeechPermission() async -> Bool {
        enableAppleSpeechFallback ? await speechAuthorizationProvider.requestSpeechAuthorization() : true
    }
    public func captureStates() -> AsyncStream<AudioCaptureState> { captureStateSubject.stream() }
    public func audioLevels() -> AsyncStream<Float> { recorder.audioLevels() }
    package func captureDeviceStates() -> AsyncStream<AudioCaptureState> { recorder.captureStates() }
    package func interruptCapture() async {
        await stop()
        captureStateSubject.send(.interrupted)
        sessionRelay.send(.state(.interrupted))
    }

    public var isTranscribing: Bool { recording.isRecording }

    public func start(language: Locale) async throws {
        try await startInternal(language: language, relayID: nil, stagedRelay: nil)
    }

    package func start(language: Locale, relayID: UUID) async throws {
        try await startInternal(language: language, relayID: relayID, stagedRelay: nil)
    }

    package func start(language: Locale, staged: SpeechSessionRelay.StagedRelay) async throws {
        try await startInternal(language: language, relayID: staged.id, stagedRelay: staged)
    }

    private func startInternal(language: Locale, relayID: UUID?, stagedRelay: SpeechSessionRelay.StagedRelay?) async throws {
        logger.info("volcengine.start()", fields: [.label("provider", .provider("volcengine")), .label("language", .source("locale"))])

        let id = try recording.begin(locale: language, relayID: relayID)
        if let stagedRelay { sessionRelay.commit(stagedRelay) }
        if let relayID { bindSessionID(relayID) }
        do {
            try await startRecording(language: language, id: id)
        } catch {
            if let snapshot = recording.session(id) { try? await discardRecording(snapshot) }
            recording.complete(id)
            throw error
        }
    }

    private func startRecording(language: Locale, id: UUID) async throws {
        var appleRequest: SFSpeechAudioBufferRecognitionRequest?
        if enableAppleSpeechFallback {
            let authorized = await speechAuthorizationProvider.requestSpeechAuthorization()
            try Task.checkCancellation()
            guard recording.isStarting(id) else { throw CancellationError() }
            if authorized && speechRecognizerProvider.isAvailable(for: language) {
                recognitionTask?.finish()
                recognitionTask = nil
                let request = DefaultAppleSpeechRequestFactory.makeRequestWithHints(hintsProvider.currentRecognitionHints())
                recognitionRequest = request
                appleRequest = request
            } else {
                logger.warning("Apple Speech fallback unavailable; continuing with Volcengine Seed-ASR only")
            }
        } else {
            try Task.checkCancellation()
            guard recording.isStarting(id) else { throw CancellationError() }
        }

        let (pipeline, cancelRealtime) = makeRealtime(language: language, id: id)
        try recording.attach(pipeline, id: id, cancelRealtime: cancelRealtime)

        let capturedRequest = appleRequest
        try await recorder.startIfAllowed(shouldStart: { [recording] in recording.isStarting(id) }) { buffer in
            capturedRequest?.append(buffer)
            pipeline.append(buffer)
        }
        try Task.checkCancellation()

        if let appleRequest {
            do {
                try startAppleTask(request: appleRequest, language: language, id: id)
            } catch {
                recognitionRequest = nil
                recognitionTask = nil
                logger.warning("Apple Speech preview start failed; continuing with Volcengine Seed-ASR")
            }
        }

        await pipeline.start(language: language)
        try recording.didStart(id)
        captureStateSubject.send(.recording)
        sessionRelay.send(.state(.recording))
        logger.info("Volcengine Seed-ASR recording started", fields: [.label("provider", .provider("volcengine"))])
    }

    private func makeRealtime(language: Locale, id: UUID) -> (any RealtimePipelining, @Sendable () async -> Void) {
        let config = self.config
        let hintsProvider = self.hintsProvider
        let transport = transportFactory()
        let adapter = VolcengineSeedASRAdapter(configuration: config)
        let session = DefaultRealtimeTranscriptionSession(
            config: config,
            transport: transport,
            adapter: adapter,
            hintsProvider: {
                RealtimeProviderHints(
                    recognitionHints: hintsProvider.currentRecognitionHints(),
                    boostingTableName: config.boostingTableName
                )
            },
            timeout: sessionTimeout,
            onPartial: { [weak self] text in
                self?.receiveCloudText(text, id: id, locale: language)
            }
        )
        let pipeline = RealtimeAudioPipeline(
            session: session,
            onFailure: { [weak self] in
                guard let self, let text = self.recording.restoreApplePreview(id), !text.isEmpty else { return }
                self.sessionRelay.send(.partial(TranscriptionResult(
                    text: text, type: .partial, confidence: nil,
                    timestamp: Date(), locale: language
                )))
            }
        )
        let adapterPipeline = RealtimePipelineAdapter(pipeline: pipeline, session: session)
        let cancel: @Sendable () async -> Void = {
            await adapterPipeline.cancelQuickRecording()
        }
        return (adapterPipeline, cancel)
    }

    private func startAppleTask(request: SFSpeechAudioBufferRecognitionRequest,
                                language: Locale, id: UUID) throws {
        stateMutex.withLock {
            $0.appleFinalReceived = false
            $0.appleFinalWaiter = nil
        }
        recognitionTask = try speechRecognizerProvider.recognitionTask(locale: language, request: request) { [weak self] update in
            guard let self else { return }
            if let text = update.text {
                self.receiveAppleResult(
                    TranscriptionResult(
                        text: text,
                        type: update.isFinal ? .final : .partial,
                        confidence: update.confidence.map(Double.init),
                        timestamp: Date(),
                        locale: language
                    ),
                    id: id
                )
            }
            if let recognitionError = update.error {
                self.logger.error("Apple Speech failed", fields: [.int("error_code", (recognitionError as NSError).code)])
            }
            if update.isFinal || update.error != nil {
                self.signalAppleFinalized()
            }
        }
    }

    private func signalAppleFinalized() {
        let waiter = stateMutex.withLock { state -> CheckedContinuation<Void, Never>? in
            state.appleFinalReceived = true
            let waiter = state.appleFinalWaiter
            state.appleFinalWaiter = nil
            return waiter
        }
        waiter?.resume()
    }

    private func awaitAppleFinalization() async {
        let hasActiveTask = stateMutex.withLock { $0.recognitionTask != nil && !$0.appleFinalReceived }
        guard hasActiveTask else { return }

        let grace = appleFallbackGracePeriod
        let timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: grace) } catch { return }
            self?.signalAppleFinalized()
        }
        defer { timeoutTask.cancel() }

        await withCheckedContinuation { continuation in
            let alreadyDone = stateMutex.withLock { state -> Bool in
                if state.appleFinalReceived || state.recognitionTask == nil {
                    return true
                }
                state.appleFinalWaiter = continuation
                return false
            }
            if alreadyDone { continuation.resume() }
        }
    }

    private func finishAppleTask() {
        let (task, waiter) = stateMutex.withLock { state -> ((any SpeechRecognitionTasking)?, CheckedContinuation<Void, Never>?) in
            let task = state.recognitionTask
            let waiter = state.appleFinalWaiter
            state.recognitionRequest = nil
            state.recognitionTask = nil
            state.appleFinalWaiter = nil
            return (task, waiter)
        }
        waiter?.resume()
        task?.cancel()
    }

    private func receiveAppleResult(_ result: TranscriptionResult, id: UUID) {
        guard recording.receiveApple(result.text, id: id, allowDuringFinishing: true) else { return }
        sessionRelay.send(.partial(result))
    }

    private func receiveCloudText(_ text: String, id: UUID, locale: Locale) {
        let active = recording.receiveCloud(text, id: id, countsAsRecognizedSpeech: !enableAppleSpeechFallback)
        guard active, !text.isEmpty else { return }
        sessionRelay.send(.partial(TranscriptionResult(
            text: text, type: .partial, confidence: nil,
            timestamp: Date(), locale: locale
        )))
    }

    public func stop() async {
        switch recording.requestStop() {
        case .none: return
        case .cancelStart(let session):
            defer { if let relayID = session.relayID { sessionRelay.finish(id: relayID) } }
            await session.realtime?.cancel()
            await recording.waitForCleanup(session.id)
        case .finish(let session):
            defer { if let relayID = session.relayID { sessionRelay.finish(id: relayID) } }
            await finishRecording(session)
        case .discard(let session):
            defer { if let relayID = session.relayID { sessionRelay.finish(id: relayID) } }
            try? await discardRecording(session)
            recording.complete(session.id)
        }
    }

    package func cancel(relayID: UUID) async {
        defer { sessionRelay.finish(id: relayID, throwing: CancellationError()) }

        switch recording.requestCancel(forRelay: relayID) {
        case .none: return
        case .cancelStart(let session):
            await session.realtime?.cancel()
            await recording.waitForCleanup(session.id)
        case .discard(let session), .finish(let session):
            try? await discardRecording(session)
            recording.complete(session.id)
        }
    }

    private func finishRecording(_ snapshot: HybridRecordingLifecycle.Session) async {
        defer {
            finishAppleTask()
            recording.complete(snapshot.id)
        }
        let fileURL = await stopMicrophoneOnly()
        recognitionRequest?.endAudio()

        guard snapshot.shouldFinalize else {
            await snapshot.realtime?.cancel()
            finishAppleTask()
            logger.info("No speech or minimum audio captured → skipping Volcengine finalize")
            try? await removeAudio(fileURL)
            return
        }

        do {
            try Task.checkCancellation()
            guard let realtime = snapshot.realtime else {
                throw RealtimeTranscriptionError.connectionFailed
            }
            let cloudText = try await realtime.finish()
            try Task.checkCancellation()
            logger.info("ASR completed", fields: [
                .label("provider", .provider("volcengine")),
                .label("path", .source("realtime")),
                .int("text_length", cloudText.count)
            ])

            let appleSpeechText = recording.session(snapshot.id)?.appleText ?? snapshot.appleText
            finishAppleTask()
            let useMerger = merger != nil && !appleSpeechText.isEmpty && appleSpeechText != cloudText
            let finalText = await mergedTranscription(
                appleSpeech: appleSpeechText,
                whisper: cloudText,
                merger: merger
            )
            try Task.checkCancellation()
            let result = TranscriptionResult(
                text: finalText, type: .final,
                confidence: nil, timestamp: Date(), locale: snapshot.locale
            )
            if !useMerger { sessionRelay.send(.partial(result)) }
            sessionRelay.send(.final(result))
        } catch {
            if isASRCancellation(error) {
                await snapshot.realtime?.cancel()
                finishAppleTask()
                sessionRelay.finish(throwing: CancellationError())
                try? await removeAudio(fileURL)
                return
            }

            if enableAppleSpeechFallback {
                await awaitAppleFinalization()
            }
            let latestAppleText = recording.session(snapshot.id)?.appleText ?? snapshot.appleText
            finishAppleTask()

            let trimmedApple = latestAppleText.trimmingCharacters(in: .whitespacesAndNewlines)
            if enableAppleSpeechFallback && !trimmedApple.isEmpty {
                logger.warning("Volcengine Seed-ASR failed; falling back to Apple Speech", fields: [
                    .label("provider", .provider("volcengine")),
                    .label("path", .source("apple_fallback"))
                ])
                let result = TranscriptionResult(
                    text: latestAppleText, type: .final,
                    confidence: nil, timestamp: Date(), locale: snapshot.locale
                )
                sessionRelay.send(.partial(result))
                sessionRelay.send(.final(result))
            } else {
                logger.error("Volcengine Seed-ASR finalization failed", fields: [
                    .label("provider", .provider("volcengine"))
                ])
                sessionRelay.finish(throwing: error)
            }
        }

        try? await removeAudio(fileURL)
    }

    private func stopMicrophoneOnly() async -> URL? {
        await MainActor.run {
            let url = self.recorder.stop()
            self.captureStateSubject.send(.idle)
            self.sessionRelay.send(.state(.idle))
            return url
        }
    }

    private func stopCapture() async -> URL? {
        await MainActor.run { self.stopRecorder() }
    }

    private func discardRecording(_ snapshot: HybridRecordingLifecycle.Session) async throws {
        let file = await stopCapture()
        if let cancel = snapshot.cancelRealtime { await cancel() }
        else { await snapshot.realtime?.cancel() }
        try await removeAudio(file)
    }

    private func removeAudio(_ file: URL?) async throws {
        guard let file, let store = temporaryAudioStore else { return }
        try await Task.detached { try store.remove(file) }.value
    }

    @discardableResult
    private func stopRecorder() -> URL? {
        let url = recorder.stop()
        finishAppleTask()
        captureStateSubject.send(.idle)
        sessionRelay.send(.state(.idle))
        return url
    }

    public func pause() {
        recorder.pause()
        captureStateSubject.send(.paused)
        sessionRelay.send(.state(.paused))
    }

    public func resume() {
        recorder.resume()
        captureStateSubject.send(.recording)
        sessionRelay.send(.state(.recording))
    }
}

extension VolcengineHybridTranscriber: QuickRecordingReleaseControlling {
    public func prepareQuickRecording() throws { try recording.prepareQuickRecording() }

    public func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        try recording.freezeQuickRecordingRelease()
    }

    public func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        if snapshot.hasRecognizedSpeech { await recording.waitForStartup(snapshot.sessionID) }
        switch recording.claimQuickRelease(snapshot) {
        case .none: return
        case .cancelStart(let session):
            await recording.waitForCleanup(session.id)
        case .finish(let session):
            await finishRecording(session)
        case .discard(let session):
            defer { recording.complete(session.id) }
            try? await discardRecording(session)
        }
    }
}
