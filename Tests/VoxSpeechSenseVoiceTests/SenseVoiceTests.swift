import CryptoKit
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

    func testStoreVerifiesBothFilesBeforeReady() async throws {
        let fileSystem = TestFileSystem()
        let downloader = TestDownloader(fileSystem: fileSystem)
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: URL(fileURLWithPath: "/sensevoice-test"), downloader: downloader, fileSystem: fileSystem)
        let paths = try await store.prepare()
        XCTAssertEqual(store.modelLoadingState, .ready)
        XCTAssertEqual(paths.modelURL.lastPathComponent, "sensevoice-small-int8.onnx")
        XCTAssertEqual(downloader.downloaded, ["model", "tokens"])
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
        url.lastPathComponent.contains("model") ? expectedModelHash : Self.tokensHash
    }
}
