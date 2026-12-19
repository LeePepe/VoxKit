import AVFoundation
import Foundation
import Speech
import Synchronization
import VoxCore
import VoxSpeech
import XCTest
@testable import VoxSpeechSenseVoice

final class SenseVoiceHintsForwardingTests: XCTestCase {
    func testHybridLocalSenseVoiceForwardsHintsToBothAppleFallbackAndHybridPreview() async throws {
        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("sensevoice-hints-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storageRoot) }
        let storageLocations = VoxStorageLocations(
            temporaryAudio: storageRoot.appendingPathComponent("audio", isDirectory: true),
            modelCache: storageRoot.appendingPathComponent("models", isDirectory: true)
        )

        let manifest = SenseVoiceModelManifest(
            modelURL: URL(string: "https://example.invalid/model")!,
            tokensURL: URL(string: "https://example.invalid/tokens")!,
            modelSHA256: String(repeating: "a", count: 64),
            tokensSHA256: String(repeating: "b", count: 64)
        )
        let store = SenseVoiceModelStore(
            manifest: manifest,
            cacheDirectory: storageLocations.modelCache
        )
        let engine = StubSenseVoiceEngine()
        let hintsProvider = MutableSenseVoiceHintsProvider(["VoxKit", "SenseVoice"])
        let localRecorder = HintsSpyAudioRecorder(storageLocations: storageLocations)
        let appleRecorder = HintsSpyAudioRecorder(storageLocations: storageLocations)
        let localRecognizer = HintsSpySpeechRecognizer()
        let appleRecognizer = HintsSpySpeechRecognizer()
        let auth = HintsAlwaysAuthorizedProvider()

        let transcriber = HybridLocalSenseVoiceTranscriber(
            modelStore: store,
            engine: engine,
            localRecorder: localRecorder,
            localRecognizer: localRecognizer,
            appleRecorder: appleRecorder,
            appleRecognizer: appleRecognizer,
            speechAuthorizationProvider: auth,
            hintsProvider: hintsProvider,
            storageLocations: storageLocations
        )

        // While engine readiness is idle (not ready), startSession routes to Apple fallback.
        let fallbackSession = try await transcriber.startSession(language: Locale(identifier: "zh-Hans"))
        await fallbackSession.cancel()
        XCTAssertEqual(appleRecognizer.capturedContextualStrings, [["VoxKit", "SenseVoice"]])
        XCTAssertTrue(localRecognizer.capturedContextualStrings.isEmpty)

        // Prepare model so readiness transitions to .ready, update hotwords, and verify hybrid core preview receives updated hints.
        try await transcriber.prepareModel()
        hintsProvider.update(["UpdatedHotword", "CodeSwitch"])
        let localSession = try await transcriber.startSession(language: Locale(identifier: "zh-Hans"))
        await localSession.cancel()
        XCTAssertEqual(localRecognizer.capturedContextualStrings, [["UpdatedHotword", "CodeSwitch"]])
    }
}

private final class MutableSenseVoiceHintsProvider: RecognitionHintsProviding, Sendable {
    private let words: Mutex<[String]>
    init(_ words: [String]) { self.words = Mutex(words) }
    func update(_ words: [String]) { self.words.withLock { $0 = words } }
    func currentRecognitionHints() -> RecognitionHints {
        let current = words.withLock { $0 }
        return RecognitionHints(hotwords: current.map { HotwordEntry($0) }, maximumHotwords: max(current.count, 1))
    }
}

private final class StubSenseVoiceEngine: SenseVoiceEngine, Sendable {
    func prepare() async throws {}
    func transcribe(pcm16: [Float], sampleRate: Double) async throws -> String { "stub transcript" }
}

private struct HintsAlwaysAuthorizedProvider: SpeechAuthorizationProviding {
    func requestSpeechAuthorization() async -> Bool { true }
    var speechAuthorizationStatus: SFSpeechRecognizerAuthorizationStatus { .authorized }
}

private final class HintsSpyAudioRecorder: AudioBufferSource, Sendable {
    private let storageLocations: VoxStorageLocations
    private let _state = Mutex<AudioCaptureState>(.idle)
    init(storageLocations: VoxStorageLocations) { self.storageLocations = storageLocations }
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
        return storageLocations.temporaryAudio.appendingPathComponent("spy-\(UUID().uuidString).wav")
    }
}

private final class HintsSpySpeechTask: SpeechRecognitionTasking, Sendable {
    func finish() {}
    func cancel() {}
}

private final class HintsSpySpeechRecognizer: SpeechRecognizing, Sendable {
    private let captured = Mutex<[[String]]>([])
    var isAvailable: Bool { true }
    func isAvailable(for locale: Locale) -> Bool { true }
    var capturedContextualStrings: [[String]] { captured.withLock { $0 } }
    func recognitionTask(locale: Locale, request: SFSpeechAudioBufferRecognitionRequest,
                         handler: @escaping @Sendable (RecognitionUpdate) -> Void) throws -> any SpeechRecognitionTasking {
        captured.withLock { $0.append(request.contextualStrings) }
        return HintsSpySpeechTask()
    }
}
