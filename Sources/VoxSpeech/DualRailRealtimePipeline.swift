import AVFoundation
import Foundation
import Synchronization
import VoxCore

package final class DualRailRealtimePipeline: RealtimePipelining, Sendable {
    private let config: AzureRealtimeTranscriptionConfig
    private let onPartial: @Sendable (String) -> Void
    private let onFallback: @Sendable () -> Void
    private let health: ProviderHealthTracker
    private let owner: RotatingRealtimeSession
    private let hintsProvider: any RecognitionHintsProviding
    private let attemptFactory: (@Sendable (ASRProviderID) -> any RealtimeASRAttempt)?
    private let transportFactory: (@Sendable (ASRProviderID, AzureRealtimeTranscriptionConfig) -> any RealtimeTranscriptionTransport)?
    private let stream: AsyncThrowingStream<RealtimeAudioSnapshot, Error>
    private let continuation: AsyncThrowingStream<RealtimeAudioSnapshot, Error>.Continuation
    private let worker = Mutex(State())

    private struct State {
        var task: Task<String, Error>?
        var cancelled = false
        var capturedBytes: Double = 0
    }

    init(config: AzureRealtimeTranscriptionConfig,
         onPartial: @escaping @Sendable (String) -> Void,
         onFallback: @escaping @Sendable () -> Void,
         health: ProviderHealthTracker = ProviderHealthTracker(),
         clock: RealtimeClock = .init(),
         hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
         attemptFactory: (@Sendable (ASRProviderID) -> any RealtimeASRAttempt)? = nil,
         transportFactory: (@Sendable (ASRProviderID, AzureRealtimeTranscriptionConfig) -> any RealtimeTranscriptionTransport)? = nil) {
        self.config = config
        self.onPartial = onPartial
        self.onFallback = onFallback
        self.health = health
        self.hintsProvider = hintsProvider
        owner = RotatingRealtimeSession(clock: clock)
        self.attemptFactory = attemptFactory
        self.transportFactory = transportFactory
        let pair = AsyncThrowingStream<RealtimeAudioSnapshot, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        stream = pair.stream
        continuation = pair.continuation
    }

    package var hasMinimumAudio: Bool {
        worker.withLock { $0.capturedBytes >= Double(DefaultRealtimeTranscriptionSession.minimumAudioBytes) }
    }

    private func makeFactory() -> RotatingRealtimeSession.Factory {
        { [config, hintsProvider, attemptFactory, transportFactory, weak owner] provider, id in
            if let attemptFactory { return attemptFactory(provider) }
            let providerConfig: AzureRealtimeTranscriptionConfig
            if provider == .azureRealtime, let endpoint = config.backupEndpoint,
               let apiKey = config.backupApiKey, let deployment = config.backupDeployment {
                providerConfig = (try? AzureRealtimeTranscriptionConfig(endpoint: endpoint, apiKey: apiKey, deployment: deployment))?
                    .withAutoDetectLanguage(config.autoDetectLanguage)
                    .withHotwords(config.hotwords) ?? config
            } else {
                providerConfig = config
            }
            let adapter: any RealtimeProtocolAdapter = provider == .openAIRealtime
                ? OpenAIRealtimeAdapter(configuration: providerConfig)
                : AzureRealtimeAdapter(configuration: providerConfig)
            let transport = transportFactory?(provider, providerConfig) ?? DefaultRealtimeTranscriptionTransport()
            return SessionAttempt(session: DefaultRealtimeTranscriptionSession(
                config: providerConfig, transport: transport, adapter: adapter,
                hintsProvider: { RealtimeProviderHints(recognitionHints: hintsProvider.currentRecognitionHints()) },
                onPartial: { [weak owner] text in await owner?.partial(text, attemptID: id) },
                onAcknowledgement: { [weak owner] sequence in _ = await owner?.acknowledge(upTo: sequence, attemptID: id) },
                onProgress: { [weak owner] in await owner?.progress(attemptID: id) }))
        }
    }

    package func start(language: Locale) async {
        let factory = makeFactory()
        let hasBackup = attemptFactory != nil || (config.backupEndpoint != nil && config.backupApiKey != nil && config.backupDeployment != nil)
        worker.withLock { state in
            guard state.task == nil, !state.cancelled else { return }
            state.task = Task { [owner, stream, health, onPartial, onFallback, continuation] in
                defer { continuation.finish() }
                return try await withTaskCancellationHandler {
                    do {
                        let providers = await health.ordered(hasBackup ? [.openAIRealtime, .azureRealtime] : [.openAIRealtime])
                        try await owner.start(language: language.identifier, providers: providers, health: health,
                                              onPartial: onPartial, onFallback: onFallback, factory: factory)
                        let converter = RealtimePCMConverter(targetSampleRate: 24_000)
                        for try await snapshot in stream {
                            try Task.checkCancellation()
                            let chunk = try converter.convert(snapshot)
                            if !chunk.isEmpty { try await owner.send(chunk) }
                        }
                        try Task.checkCancellation()
                        let tail = try converter.finish()
                        if !tail.isEmpty { try await owner.send(tail) }
                        let result = try await owner.finish()
                        await owner.cancel()
                        try Task.checkCancellation()
                        return result
                    } catch {
                        if !isASRCancellation(error) { await owner.publishFallback() }
                        await owner.cancel()
                        if isASRCancellation(error) { throw CancellationError() }
                        throw error
                    }
                } onCancel: { Task { await owner.cancel() } }
            }
        }
    }

    package func append(_ buffer: AVAudioPCMBuffer) {
        let snapshot: RealtimeAudioSnapshot
        do { snapshot = try RealtimeAudioSnapshot(buffer) }
        catch {
            continuation.finish(throwing: error)
            return
        }
        worker.withLock { state in
            guard !state.cancelled else { return }
            let increment = Double(snapshot.frames) * 48_000 / snapshot.sampleRate
            state.capturedBytes = min(Double(DefaultRealtimeTranscriptionSession.minimumAudioBytes), state.capturedBytes + increment)
            if case .dropped = continuation.yield(snapshot) {
                continuation.finish(throwing: RealtimeTranscriptionError.audioOverflow)
            }
        }
    }

    package func finish() async throws -> String {
        continuation.finish()
        guard let task = worker.withLock({ $0.cancelled ? nil : $0.task }) else { throw CancellationError() }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }

    package func cancel() async {
        let task = worker.withLock { state in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
        continuation.finish(throwing: CancellationError())
        await owner.cancel()
        _ = await task?.result
        worker.withLock { $0.task = nil }
    }

    package func cancelQuickRecording() async { await cancel() }
    deinit { worker.withLock { $0.task }?.cancel() }
}

private struct SessionAttempt: RealtimeASRAttempt {
    let session: DefaultRealtimeTranscriptionSession
    func start(language: String) async throws { try await session.open(language: language) }
    func send(_ pcm: Data) async throws { try await session.append(pcm) }
    func send(_ pcm: Data, sequence: UInt64) async throws { try await session.append(pcm, sequence: sequence) }
    func finish() async throws -> String { try await session.finish() }
    func cancel() async { await session.cancel() }
}
