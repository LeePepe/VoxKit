import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import VoxSpeechSenseVoice
import VoxCore
import VoxWorkflow
import VoxWorkflowSenseVoice

final class SenseVoiceTests: XCTestCase {
    func testManifestAndEngineRejectNonFiniteAudio() async throws {
        let runtime = TestRuntime()
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: URL(fileURLWithPath: "/sensevoice-test"), downloader: TestDownloader(), fileSystem: TestFileSystem())
        let engine = SherpaOnnxSenseVoiceEngine(store: store, runtime: runtime)
        try await engine.prepare()
        do {
            _ = try await engine.transcribe(pcm16: [.nan], sampleRate: 16_000)
            XCTFail("Expected invalid audio")
        } catch let error as SenseVoiceEngineError {
            XCTAssertEqual(error, .invalidAudio)
        }
    }

    func testStoreUsesRealTemporaryDirectoryAndReusesVerifiedActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sensevoice-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let modelBytes = Data("model-bytes".utf8)
        let tokensBytes = Data("tokens-bytes".utf8)
        let modelHash = SHA256.hash(data: modelBytes).map { String(format: "%02x", $0) }.joined()
        let tokensHash = SHA256.hash(data: tokensBytes).map { String(format: "%02x", $0) }.joined()
        let manifest = SenseVoiceModelManifest(modelURL: URL(string: "https://example.invalid/model")!, tokensURL: URL(string: "https://example.invalid/tokens")!, modelSHA256: modelHash, tokensSHA256: tokensHash)
        let downloader = RealTemporaryDownloader(modelBytes: modelBytes, tokensBytes: tokensBytes)
        let fileSystem = SystemSenseVoiceFileSystem()
        let first = SenseVoiceModelStore(manifest: manifest, cacheDirectory: root, downloader: downloader, fileSystem: fileSystem)
        let paths = try await first.prepare()
        XCTAssertEqual(try Data(contentsOf: paths.modelURL), modelBytes)
        XCTAssertEqual(try Data(contentsOf: paths.tokensURL), tokensBytes)
        XCTAssertEqual(first.modelLoadingState, .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("active").path))

        let second = SenseVoiceModelStore(manifest: manifest, cacheDirectory: root, downloader: downloader, fileSystem: fileSystem)
        _ = try await second.prepare()
        XCTAssertEqual(downloader.downloadCount, 2)
    }

    func testManifestRejectsPathComponentsAndDuplicates() async throws {
        for names in [("../model.onnx", "tokens.txt"), ("model.onnx", "nested/tokens.txt"), ("same", "same")] {
            let invalid = SenseVoiceModelManifest(modelFileName: names.0, tokensFileName: names.1, modelURL: manifest.modelURL, tokensURL: manifest.tokensURL, modelSHA256: manifest.modelSHA256, tokensSHA256: manifest.tokensSHA256)
            let store = SenseVoiceModelStore(manifest: invalid, cacheDirectory: URL(fileURLWithPath: "/sensevoice-invalid"), downloader: TestDownloader(), fileSystem: TestFileSystem())
            do { _ = try await store.prepare(); XCTFail("Expected invalid manifest") }
            catch let error as SenseVoiceModelStoreError { XCTAssertEqual(error, .invalidManifest) }
        }
    }

    func testWorkflowPresetRegistersSenseVoiceKind() {
        XCTAssertEqual(NodeKindID.speechSenseVoiceLocal.rawValue, "speech.sensevoice.local")
        let registry = NodeRegistry(registerBuiltIns: false)
        let label = WorkflowSenseVoice.registerNodes(in: registry)
        XCTAssertEqual(label, .custom(index: 0))
        XCTAssertNotNil(registry.signature(for: .speechSenseVoiceLocal))
    }

    func testBadChecksumDoesNotBecomeReady() async throws {
        let fileSystem = TestFileSystem(modelHash: String(repeating: "c", count: 64))
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: URL(fileURLWithPath: "/sensevoice-test"), downloader: TestDownloader(), fileSystem: fileSystem)
        do { _ = try await store.prepare(); XCTFail("Expected checksum failure") }
        catch let error as SenseVoiceModelStoreError { XCTAssertEqual(error, .invalidChecksum(file: .model)) }
        XCTAssertNotEqual(store.modelLoadingState, .ready)
    }

    func testInputRequiresMono16k() {
        XCTAssertThrowsError(try SenseVoicePCM16(samples: [0], sampleRate: 8_000))
        XCTAssertThrowsError(try SenseVoicePCM16(samples: [0], sampleRate: 16_000, channelCount: 2))
        let converted = try? LinearSenseVoiceAudioConverter().convert(monoSamples: [0, 1, 0], sampleRate: 48_000)
        XCTAssertEqual(converted?.count, 1)
    }

    func testAppleFailureDoesNotStartAppleRecovery() async throws {
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: true)
        let source = SenseVoiceAppleFallbackSource(local: FakeSpeechSource(state: .idle, failureAfterPartial: false), apple: apple)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        var events: [TranscriptionEvent] = []
        do { for try await event in session.events() { events.append(event) } }
        catch { XCTAssertTrue(events.contains { if case .partial = $0 { return true }; return false }) }
        XCTAssertEqual(apple.startCount, 1)
    }

    func testLocalFailureFallsBackToAppleAfterLivePreviewAndKeepsQuickRelease() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: true)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)

        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        var events: [TranscriptionEvent] = []
        do {
            for try await event in session.events() {
                events.append(event)
            }
        } catch { XCTFail("fallback stream should complete after Apple recovery: \(error)") }

        XCTAssertTrue(events.contains { if case .partial(let result) = $0 { return result.text == "live preview" }; return false })
        XCTAssertTrue(events.contains { if case .final(let result) = $0 { return result.text == "live preview" }; return false })
        XCTAssertEqual(local.quickReleaseCompletions, 1)
        XCTAssertEqual(apple.startCount, 0)
    }

    func testMidRecordingFreezeKeepsAppleRailThroughLocalRecovery() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: true)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)
        for try await _ in session.events() {}
        XCTAssertEqual(local.quickReleaseCompletions, 1)
        XCTAssertEqual(apple.quickReleaseCompletions, 0)
        XCTAssertEqual(apple.startCount, 0)
    }

    func testFallbackStopDrainsFinalBeforeReturning() async throws {
        let localSession = LifecycleSpeechSession(finalOnStop: true)
        let local = LifecycleSpeechSource(session: localSession)
        let apple = LifecycleSpeechSource(session: LifecycleSpeechSession())
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let events = session.events()
        let consumer = Task { () -> [TranscriptionEvent] in
            var values: [TranscriptionEvent] = []
            for try await event in events { values.append(event) }
            return values
        }
        await localSession.waitForEvents()
        await session.stop()
        let values = (try? await consumer.value) ?? []
        XCTAssertTrue(values.contains { if case .final(let result) = $0 { return result.text == "stop final" }; return false })
        XCTAssertEqual(localSession.stopCount, 1)
    }

    func testFallbackStopDisposesLateRecoverySessionWhenStartIgnoresCancellation() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = LifecycleSpeechSource(session: appleSession, blocksStart: true, ignoresCancellation: true)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let events = session.events()
        let consumer = Task { () -> [TranscriptionEvent] in
            var values: [TranscriptionEvent] = []
            for try await event in events { values.append(event) }
            return values
        }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()
        let stopper = Task { await session.stop() }
        await Task.yield()
        apple.releaseBlockedStart()
        await stopper.value
        _ = try? await consumer.value
        XCTAssertEqual(appleSession.cancelCount, 1)
    }

    func testFallbackCancelDuringRecoveryCancelsAppleSession() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = LifecycleSpeechSource(session: appleSession, blocksStart: true)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let events = session.events()
        let consumer = Task { () -> [TranscriptionEvent] in
            var values: [TranscriptionEvent] = []
            for try await event in events { values.append(event) }
            return values
        }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()
        await session.cancel()
        _ = try? await consumer.value
        XCTAssertEqual(apple.startCancellationCount, 1)
        XCTAssertEqual(appleSession.cancelCount, 0)
    }

    private var manifest: SenseVoiceModelManifest {
        SenseVoiceModelManifest(modelURL: URL(string: "https://example.invalid/model")!, tokensURL: URL(string: "https://example.invalid/tokens")!, modelSHA256: TestFileSystem.modelHash, tokensSHA256: TestFileSystem.tokensHash)
    }
}

private struct TestRuntime: SherpaOnnxSenseVoiceRuntime {
    func load(modelURL: URL, tokensURL: URL) async throws {}
    func transcribe(pcm16: [Float], sampleRate: Int) async throws -> String { "ok" }
}

private final class TestDownloader: SenseVoiceModelDownloading, @unchecked Sendable {
    private(set) var downloaded: [String] = []
    private let fileSystem: TestFileSystem?
    init(fileSystem: TestFileSystem? = nil) { self.fileSystem = fileSystem }
    func download(from source: URL, to destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let kind = source.absoluteString.contains("model") ? "model" : "tokens"
        downloaded.append(kind)
        fileSystem?.write(kind == "model" ? Data("model-bytes".utf8) : Data("tokens-bytes".utf8), to: destination)
        progress(1, 1)
    }
}

private final class RealTemporaryDownloader: SenseVoiceModelDownloading, @unchecked Sendable {
    private let modelBytes: Data
    private let tokensBytes: Data
    private(set) var downloadCount = 0
    init(modelBytes: Data, tokensBytes: Data) { self.modelBytes = modelBytes; self.tokensBytes = tokensBytes }
    func download(from source: URL, to destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let bytes = source.absoluteString.contains("model") ? modelBytes : tokensBytes
        try bytes.write(to: destination, options: .atomic)
        downloadCount += 1
        progress(Int64(bytes.count), Int64(bytes.count))
    }
}

private final class TestFileSystem: SenseVoiceFileSystem, @unchecked Sendable {
    static let modelHash = String(repeating: "a", count: 64)
    static let tokensHash = String(repeating: "b", count: 64)
    private let expectedModelHash: String
    private var installed = false
    init(modelHash: String = String(repeating: "a", count: 64)) { expectedModelHash = modelHash }
    func fileExists(at url: URL) -> Bool { installed }
    func createDirectory(at url: URL) throws {}
    func removeItem(at url: URL) throws { installed = false }
    func replaceItem(at destination: URL, with source: URL) throws { installed = true }
    func atomicallyActivate(model: URL, tokens: URL, in directory: URL, modelFileName: String, tokensFileName: String) throws { installed = true }
    func write(_ data: Data, to url: URL) { }
    func sha256(of url: URL) throws -> String {
        url.pathExtension == "onnx" ? expectedModelHash : Self.tokensHash
    }
}
