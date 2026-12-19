import AVFoundation
import Foundation
import Speech
import Synchronization
import VoxCore
import XCTest
@testable import VoxSpeech

final class HotwordPassthroughTests: XCTestCase {
    func testAppleSpeechTranscriberInjectsDynamicHotwordsIntoContextualStrings() async throws {
        let recorder = SpyAudioBufferSource()
        let recognizer = SpySpeechRecognizer()
        let auth = AlwaysAuthorizedSpeechProvider()
        let provider = MutableHotwordProvider(["VoxKit", "SwiftUI"])

        let transcriber = AppleSpeechTranscriber(
            recorder: recorder,
            speechRecognizer: recognizer,
            speechAuthorizationProvider: auth,
            hintsProvider: provider,
            storageLocations: testStorageLocations
        )

        try await transcriber.start(language: Locale(identifier: "zh-Hans"))
        await transcriber.stop()

        provider.update(["UpdatedTerm", "CodeSwitch"])
        try await transcriber.start(language: Locale(identifier: "zh-Hans"))
        await transcriber.stop()

        let captured = recognizer.capturedContextualStrings
        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[0], ["VoxKit", "SwiftUI"])
        XCTAssertEqual(captured[1], ["UpdatedTerm", "CodeSwitch"])
    }

    func testHybridWhisperTranscriberPropagatesHintsToAppleRealtimeAndBatchFallback() async throws {
        let recorder = SpyAudioBufferSource()
        let recognizer = SpySpeechRecognizer(emitOnStart: "apple preview")
        let auth = AlwaysAuthorizedSpeechProvider()
        let batch = SpyBatchTranscriber(result: "batch fallback result")
        let realtimeMaker = SpyRealtimeSessionMaker(failFinish: true)
        let provider = MutableHotwordProvider(["VoxKit", "SeedASR"])
        let realtimeConfig = try AzureRealtimeTranscriptionConfig(
            endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "fixture-key"),
            deployment: "live"
        )

        let transcriber = HybridWhisperTranscriber(
            recorder: recorder,
            speechRecognizer: recognizer,
            speechAuthorizationProvider: auth,
            whisperEngine: batch,
            realtimeSessionMaker: realtimeMaker,
            realtimeConfig: realtimeConfig,
            hintsProvider: provider,
            storageLocations: testStorageLocations
        )

        let coordinator = AsyncTestCoordinator.wrap(transcriber)
        let finals = Mutex<[String]>([])
        let sub = coordinator.observeFinals { result in
            finals.withLock { $0.append(result.text) }
        }
        defer { sub.cancel() }

        try await coordinator.start(language: Locale(identifier: "zh-Hans"))
        await coordinator.stop()
        await assertEventually { finals.withLock { !$0.isEmpty } }

        // 1. Apple Speech preview request received contextualStrings
        XCTAssertEqual(recognizer.capturedContextualStrings, [["VoxKit", "SeedASR"]])
        // 2. Realtime session maker received the dynamic hints provider
        XCTAssertEqual(realtimeMaker.capturedHotwords, [["VoxKit", "SeedASR"]])
        // 3. Batch fallback received the current RecognitionHints
        XCTAssertEqual(batch.capturedHotwords, [["VoxKit", "SeedASR"]])
        XCTAssertEqual(finals.withLock { $0.last }, "batch fallback result")
    }
}

private final class MutableHotwordProvider: RecognitionHintsProviding, Sendable {
    private let storage: Mutex<[String]>
    init(_ words: [String]) { self.storage = Mutex(words) }
    func update(_ words: [String]) { storage.withLock { $0 = words } }
    func currentRecognitionHints() -> RecognitionHints {
        let words = storage.withLock { $0 }
        return RecognitionHints(hotwords: words.map { HotwordEntry($0) }, maximumHotwords: max(words.count, 1))
    }
}

private struct AlwaysAuthorizedSpeechProvider: SpeechAuthorizationProviding {
    func requestSpeechAuthorization() async -> Bool { true }
    var speechAuthorizationStatus: SFSpeechRecognizerAuthorizationStatus { .authorized }
}

private final class SpyAudioBufferSource: AudioBufferSource, Sendable {
    private let _state = Mutex<AudioCaptureState>(.idle)
    var state: AudioCaptureState { _state.withLock { $0 } }
    var hasPermission: Bool { true }
    func requestPermission() async -> Bool { true }
    func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
    func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.finish() } }
    func start(bufferHandler: ((AVAudioPCMBuffer) -> Void)?) async throws {
        _state.withLock { $0 = .recording }
    }
    func startIfAllowed(shouldStart: @escaping @Sendable () -> Bool, bufferHandler: ((AVAudioPCMBuffer) -> Void)?) async throws {
        guard shouldStart() else { throw CancellationError() }
        _state.withLock { $0 = .recording }
    }
    func pause() { _state.withLock { $0 = .paused } }
    func resume() { _state.withLock { $0 = .recording } }
    func stop() -> URL? {
        _state.withLock { $0 = .idle }
        return testStorageLocations.temporaryAudio.appendingPathComponent("spy-\(UUID().uuidString).wav")
    }
}

private final class SpySpeechTask: SpeechRecognitionTasking, Sendable {
    func finish() {}
    func cancel() {}
}

private final class SpySpeechRecognizer: SpeechRecognizing, Sendable {
    private let captured = Mutex<[[String]]>([])
    private let emitOnStart: String?

    init(emitOnStart: String? = nil) {
        self.emitOnStart = emitOnStart
    }

    var isAvailable: Bool { true }
    func isAvailable(for locale: Locale) -> Bool { true }

    var capturedContextualStrings: [[String]] {
        captured.withLock { $0 }
    }

    func recognitionTask(locale: Locale, request: SFSpeechAudioBufferRecognitionRequest,
                         handler: @escaping @Sendable (RecognitionUpdate) -> Void) throws -> any SpeechRecognitionTasking {
        captured.withLock { $0.append(request.contextualStrings) }
        if let emitOnStart {
            handler(RecognitionUpdate(text: emitOnStart, isFinal: false))
        }
        return SpySpeechTask()
    }
}

private final class SpyBatchTranscriber: BatchTranscribing, Sendable {
    private let result: String
    private let captured = Mutex<[[String]]>([])

    init(result: String) { self.result = result }

    var capturedHotwords: [[String]] { captured.withLock { $0 } }

    func transcribe(fileURL: URL, language: Locale) async throws -> String {
        captured.withLock { $0.append([]) }
        return result
    }

    func transcribe(fileURL: URL, language: Locale, hints: RecognitionHints) async throws -> String {
        captured.withLock { $0.append(hints.providerWords(limit: hints.maximumHotwords)) }
        return result
    }
}

private final class SpyRealtimePipeline: RealtimePipelining, Sendable {
    let failFinish: Bool
    init(failFinish: Bool) { self.failFinish = failFinish }
    var hasMinimumAudio: Bool { true }
    func start(language: Locale) async {}
    func append(_ buffer: AVAudioPCMBuffer) {}
    func finish() async throws -> String {
        if failFinish { throw RealtimeTranscriptionError.connectionFailed }
        return "realtime ok"
    }
    func cancel() async {}
    func cancelQuickRecording() async {}
}

private final class SpyRealtimeSessionMaker: RealtimeSessionMaking, Sendable {
    private let failFinish: Bool
    private let captured = Mutex<[[String]]>([])

    init(failFinish: Bool) { self.failFinish = failFinish }

    var capturedHotwords: [[String]] { captured.withLock { $0 } }

    func makePipeline(config: AzureRealtimeTranscriptionConfig,
                      onPartial: @escaping @Sendable (String) -> Void,
                      onFallback: @escaping @Sendable () -> Void) -> any RealtimePipelining {
        captured.withLock { $0.append([]) }
        return SpyRealtimePipeline(failFinish: failFinish)
    }

    func makePipeline(config: AzureRealtimeTranscriptionConfig,
                      hintsProvider: any RecognitionHintsProviding,
                      onPartial: @escaping @Sendable (String) -> Void,
                      onFallback: @escaping @Sendable () -> Void) -> any RealtimePipelining {
        let hints = hintsProvider.currentRecognitionHints()
        captured.withLock { $0.append(hints.providerWords(limit: hints.maximumHotwords)) }
        return SpyRealtimePipeline(failFinish: failFinish)
    }
}
