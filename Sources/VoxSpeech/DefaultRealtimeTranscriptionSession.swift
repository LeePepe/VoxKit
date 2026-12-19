import VoxCore
import Foundation

/// 一次录音一个 session。调用方串行提供 PCM；服务器文本仅经回调/返回值传出，不进入日志。
actor DefaultRealtimeTranscriptionSession {
    static let minimumAudioBytes = 4800
    private enum Phase { case idle, configuring, streaming, finishing, completed, failed }
    private let config: AzureRealtimeTranscriptionConfig
    private let adapter: any RealtimeProtocolAdapter
    private let transport: any RealtimeTranscriptionTransport
    private let hintsProvider: @Sendable () -> RealtimeProviderHints
    private let onPartial: @Sendable (String) async -> Void
    private let timeout: Duration
    private let onAcknowledgement: @Sendable (UInt64) async -> Void
    private let onProgress: @Sendable () async -> Void
    private let onFinalWaiterRegistered: (@Sendable () -> Void)?
    private var phase: Phase = .idle
    private var failure: RealtimeTranscriptionError?
    private var receiver: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    private var finalWaiters: [CheckedContinuation<String, Error>] = []
    private var transcript = RealtimeTranscriptBuffer()
    private var audioBytes = 0
    private var output: String?

    init(config: AzureRealtimeTranscriptionConfig,
         transport: any RealtimeTranscriptionTransport = DefaultRealtimeTranscriptionTransport(),
         adapter: (any RealtimeProtocolAdapter)? = nil,
         hints: RealtimeProviderHints = .init(),
         hintsProvider: (@Sendable () -> RealtimeProviderHints)? = nil,
         timeout: Duration = .seconds(8),
         onPartial: @escaping @Sendable (String) async -> Void,
         onAcknowledgement: @escaping @Sendable (UInt64) async -> Void = { _ in },
         onProgress: @escaping @Sendable () async -> Void = {},
         onFinalWaiterRegistered: (@Sendable () -> Void)? = nil) {
        self.config = config
        self.adapter = adapter ?? OpenAIRealtimeAdapter(configuration: config)
        self.transport = transport
        self.hintsProvider = hintsProvider ?? { hints }
        self.timeout = timeout
        self.onPartial = onPartial
        self.onAcknowledgement = onAcknowledgement
        self.onProgress = onProgress
        self.onFinalWaiterRegistered = onFinalWaiterRegistered
    }

    func open(language: String, hints: RealtimeProviderHints? = nil) async throws {
        guard phase == .idle else { throw RealtimeTranscriptionError.protocolRejected }
        phase = .configuring
        armDeadline()
        do {
            try await transport.connect(request: config.request())
            guard phase == .configuring else { throw failure ?? RealtimeTranscriptionError.cancelled }
            startReceiver()
            let effectiveHints = hints ?? hintsProvider()
            for frame in try adapter.openFrames(language: language, hints: effectiveHints) {
                try await send(frame)
            }
            try await waitUntilReady()
        } catch let error as CancellationError {
            await fail(.cancelled)
            throw error
        } catch {
            let safeError = failure ?? (error as? RealtimeTranscriptionError) ?? .connectionFailed
            await fail(safeError)
            throw safeError
        }
    }

    func append(_ pcm: Data) async throws {
        try await append(pcm, sequence: nil)
    }

    func append(_ pcm: Data, sequence: UInt64?) async throws {
        guard phase == .streaming else { throw failure ?? RealtimeTranscriptionError.protocolRejected }
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 65_536 else {
            throw RealtimeTranscriptionError.unsupportedAudio
        }
        audioBytes += pcm.count
        do {
            let frame = sequence.map { adapter.audioFrame(pcm, sequence: $0) } ?? adapter.audioFrame(pcm)
            try await send(frame)
        } catch let error as CancellationError {
            await fail(.cancelled)
            throw error
        } catch { await fail(.connectionFailed); throw failure ?? RealtimeTranscriptionError.connectionFailed }
    }

    func finish() async throws -> String {
        if let output { return output }
        if let failure { throw failure }
        guard phase == .streaming || phase == .finishing else { throw RealtimeTranscriptionError.protocolRejected }
        if phase == .streaming {
            guard audioBytes >= Self.minimumAudioBytes else { await fail(.emptyTranscript); throw RealtimeTranscriptionError.emptyTranscript }
            phase = .finishing
            armDeadline()
            do {
                for frame in adapter.commitFrames() { try await send(frame) }
            } catch let error as CancellationError {
                await fail(.cancelled)
                throw error
            } catch { await fail(.connectionFailed) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            if let output { continuation.resume(returning: output) }
            else if let failure { continuation.resume(throwing: failure) }
            else { finalWaiters.append(continuation); onFinalWaiterRegistered?() }
        }
    }

    func cancel() async { await fail(.cancelled) }

    private func send(_ frame: RealtimeWireFrame) async throws {
        try await transport.send(frame)
    }

    private func startReceiver() {
        let transport = self.transport
        receiver = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let data = try await transport.receive()
                    guard let self else { return }
                    try await self.receive(data)
                }
            } catch is CancellationError {
                await self?.fail(.cancelled)
            } catch { await self?.fail((error as? RealtimeTranscriptionError) ?? .connectionFailed) }
        }
    }

    func receive(_ data: Data) async throws {
        guard phase != .completed, phase != .failed else { return }
        guard data.count <= 1_048_576 else { throw RealtimeTranscriptionError.invalidEvent }
        let parsed: RealtimeProtocolEvent?
        do {
            parsed = try adapter.parse(data)
        } catch {
            throw RealtimeTranscriptionError.invalidEvent
        }
        guard let event = parsed else { return }
        switch event.kind {
        case .ready:
            guard phase == .configuring else { return }
            phase = .streaming
            deadline?.cancel(); deadline = nil
            let waiters = readyWaiters; readyWaiters.removeAll()
            waiters.forEach { $0.resume() }
        case .failure:
            throw RealtimeTranscriptionError.protocolRejected
        case .completed:
            guard phase == .finishing, let id = event.itemID, !event.hasInvalidSequence else { throw RealtimeTranscriptionError.invalidEvent }
            await onProgress()
            if let sequence = adapter.acknowledgementSequence(from: event) { await onAcknowledgement(sequence) }
            guard phase == .finishing else { return }
            try transcript.commit(itemID: id)
            if let text = event.text {
                try transcript.complete(itemID: id, text: text)
                await onPartial(transcript.partialText)
            }
        case .partial:
            guard let id = event.itemID, let text = event.text else { throw RealtimeTranscriptionError.invalidEvent }
            await onProgress()
            guard phase != .completed, phase != .failed else { return }
            try transcript.append(itemID: id, delta: text)
            await onPartial(transcript.partialText)
        case .final:
            guard let id = event.itemID, let text = event.text, !event.hasInvalidSequence else { throw RealtimeTranscriptionError.invalidEvent }
            await onProgress()
            if let sequence = adapter.acknowledgementSequence(from: event) { await onAcknowledgement(sequence) }
            guard phase != .completed, phase != .failed else { return }
            try transcript.complete(itemID: id, text: text)
            await onPartial(transcript.partialText)
        }
        await finishIfComplete()
    }

    private func finishIfComplete() async {
        guard phase == .finishing, transcript.commitCount == 1, let final = transcript.finalText else { return }
        guard !final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { await fail(.emptyTranscript); return }
        output = final
        phase = .completed
        deadline?.cancel(); deadline = nil
        receiver?.cancel(); receiver = nil
        let waiters = finalWaiters; finalWaiters.removeAll()
        await transport.close()
        waiters.forEach { $0.resume(returning: final) }
    }

    private func waitUntilReady() async throws {
        try await withCheckedThrowingContinuation { continuation in
            if phase == .streaming { continuation.resume() }
            else if let failure { continuation.resume(throwing: failure) }
            else { readyWaiters.append(continuation) }
        }
    }

    private func armDeadline() {
        deadline?.cancel()
        let timeout = self.timeout
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.fail(.timeout)
        }
    }

    private func fail(_ error: RealtimeTranscriptionError) async {
        guard phase != .completed, phase != .failed else { return }
        phase = .failed; failure = error
        deadline?.cancel(); deadline = nil
        receiver?.cancel(); receiver = nil
        let ready = readyWaiters; readyWaiters.removeAll()
        let final = finalWaiters; finalWaiters.removeAll()
        await transport.close()
        ready.forEach { $0.resume(throwing: error) }
        final.forEach { $0.resume(throwing: error) }
    }
}
