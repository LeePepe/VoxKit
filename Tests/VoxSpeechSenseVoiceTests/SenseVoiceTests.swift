import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import VoxSpeechSenseVoice
import VoxCore
import VoxSpeech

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

    func testConcurrentEnginePrepareCoalescesRuntimeLoadAndReusesReadyRuntime() async throws {
        let runtime = CountingRuntime()
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: URL(fileURLWithPath: "/sensevoice-test"), downloader: TestDownloader(), fileSystem: TestFileSystem())
        let engine = SherpaOnnxSenseVoiceEngine(store: store, runtime: runtime)
        async let first = engine.prepare()
        async let second = engine.prepare()
        try await first
        try await second
        try await engine.prepare()
        XCTAssertEqual(runtime.loadCount, 1)
    }

    func testConcurrentEnginePrepareFailureCanRetryWithoutStaleCleanup() async throws {
        let runtime = RetryRuntime()
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: URL(fileURLWithPath: "/sensevoice-test"), downloader: TestDownloader(), fileSystem: TestFileSystem())
        let engine = SherpaOnnxSenseVoiceEngine(store: store, runtime: runtime)
        let first = Task { try await engine.prepare() }
        await runtime.waitForFirstLoad()
        let second = Task {
            try await engine.prepareForTesting(existingLoadObserved: { runtime.recordExistingLoadObservation() })
        }
        await runtime.waitForSecondLoad()
        runtime.failFirstLoad()
        do { try await first.value; XCTFail("Expected first prepare failure") }
        catch is CancellationError { XCTFail("First prepare unexpectedly cancelled") }
        catch { }
        do { try await second.value; XCTFail("Expected concurrent prepare failure") }
        catch is CancellationError { XCTFail("Second prepare unexpectedly cancelled") }
        catch { }
        let retry = Task { try await engine.prepare() }
        await runtime.waitForRetryLoad()
        runtime.releaseRetryLoad()
        try await retry.value
        XCTAssertEqual(runtime.loadCount, 2)
        XCTAssertEqual(engine.runtimeReadiness.modelLoadingState, .ready)
    }

    func testEngineCancellationAfterRuntimeLoadCommitsCoherentReadiness() async throws {
        let runtime = CancellationRuntime()
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: URL(fileURLWithPath: "/sensevoice-test"), downloader: TestDownloader(), fileSystem: TestFileSystem())
        let engine = SherpaOnnxSenseVoiceEngine(store: store, runtime: runtime)
        let preparation = Task { try await engine.prepare() }
        await runtime.waitForLoad()
        preparation.cancel()
        runtime.releaseLoad()
        do {
            try await preparation.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(engine.runtimeReadiness.modelLoadingState, .ready)
        try await engine.prepare()
        XCTAssertEqual(runtime.loadCount, 1)
    }

    func testCancelledSecondaryPrepareWaiterDoesNotReturnReadySuccessfully() async throws {
        let runtime = CancellationRuntime()
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: URL(fileURLWithPath: "/sensevoice-test"), downloader: TestDownloader(), fileSystem: TestFileSystem())
        let engine = SherpaOnnxSenseVoiceEngine(store: store, runtime: runtime)
        let first = Task { try await engine.prepare() }
        await runtime.waitForLoad()
        let second = Task {
            try await engine.prepareForTesting(existingLoadObserved: { runtime.recordSecondaryJoin() })
        }
        await runtime.waitForSecondaryJoin()
        second.cancel()
        runtime.releaseLoad()
        try await first.value
        do {
            try await second.value
            XCTFail("Expected secondary cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(engine.runtimeReadiness.modelLoadingState, .ready)
        XCTAssertEqual(runtime.loadCount, 1)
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
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.modelURL.deletingLastPathComponent().path))

        let second = SenseVoiceModelStore(manifest: manifest, cacheDirectory: root, downloader: downloader, fileSystem: fileSystem)
        let secondPaths = try await second.prepare()
        XCTAssertEqual(secondPaths, paths)
        XCTAssertEqual(downloader.downloadCount, 2)

        let corruptModel = Data("corrupt-model".utf8)
        try corruptModel.write(to: paths.modelURL, options: .atomic)
        let repaired = SenseVoiceModelStore(manifest: manifest, cacheDirectory: root, downloader: downloader, fileSystem: fileSystem)
        let repairedPaths = try await repaired.prepare()
        XCTAssertNotEqual(repairedPaths.modelURL, paths.modelURL)
        XCTAssertNotEqual(repairedPaths.tokensURL, paths.tokensURL)
        XCTAssertEqual(try Data(contentsOf: paths.modelURL), corruptModel)
        XCTAssertEqual(try Data(contentsOf: repairedPaths.modelURL), modelBytes)
        XCTAssertEqual(try Data(contentsOf: repairedPaths.tokensURL), tokensBytes)
        XCTAssertEqual(downloader.downloadCount, 4)

        let corruptTokens = Data("corrupt-tokens".utf8)
        try corruptTokens.write(to: repairedPaths.tokensURL, options: .atomic)
        let repairedTokens = SenseVoiceModelStore(manifest: manifest, cacheDirectory: root, downloader: downloader, fileSystem: fileSystem)
        let repairedTokenPaths = try await repairedTokens.prepare()
        XCTAssertNotEqual(repairedTokenPaths.modelURL, repairedPaths.modelURL)
        XCTAssertNotEqual(repairedTokenPaths.tokensURL, repairedPaths.tokensURL)
        XCTAssertEqual(try Data(contentsOf: repairedPaths.tokensURL), corruptTokens)
        XCTAssertEqual(try Data(contentsOf: repairedTokenPaths.modelURL), modelBytes)
        XCTAssertEqual(try Data(contentsOf: repairedTokenPaths.tokensURL), tokensBytes)
        XCTAssertEqual(downloader.downloadCount, 6)
    }

    func testCorruptInstalledPairIsReplacedBeforeReuse() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sensevoice-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let modelBytes = Data("model-bytes".utf8)
        let tokensBytes = Data("tokens-bytes".utf8)
        let modelHash = sha256(modelBytes)
        let tokensHash = sha256(tokensBytes)
        let manifest = SenseVoiceModelManifest(modelURL: URL(string: "https://example.invalid/model")!, tokensURL: URL(string: "https://example.invalid/tokens")!, modelSHA256: modelHash, tokensSHA256: tokensHash)
        let downloader = RealTemporaryDownloader(modelBytes: modelBytes, tokensBytes: tokensBytes)
        let fileSystem = SystemSenseVoiceFileSystem()
        let store = SenseVoiceModelStore(manifest: manifest, cacheDirectory: root, downloader: downloader, fileSystem: fileSystem)
        let paths = try await store.prepare()
        try Data("corrupt-pair".utf8).write(to: paths.modelURL, options: .atomic)
        try Data("corrupt-pair".utf8).write(to: paths.tokensURL, options: .atomic)
        let repaired = try await SenseVoiceModelStore(manifest: manifest, cacheDirectory: root, downloader: downloader, fileSystem: fileSystem).prepare()
        XCTAssertEqual(try Data(contentsOf: repaired.modelURL), modelBytes)
        XCTAssertEqual(try Data(contentsOf: repaired.tokensURL), tokensBytes)
        XCTAssertEqual(downloader.downloadCount, 4)
    }

    func testConcurrentManifestInstallationsRemainImmutableAndDistinct() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sensevoice-manifests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstModel = Data("first-model".utf8)
        let firstTokens = Data("first-tokens".utf8)
        let secondModel = Data("second-model".utf8)
        let secondTokens = Data("second-tokens".utf8)
        let downloader = ManifestDownloader(files: [
            "https://example.invalid/first-model": firstModel,
            "https://example.invalid/first-tokens": firstTokens,
            "https://example.invalid/second-model": secondModel,
            "https://example.invalid/second-tokens": secondTokens
        ])
        let first = SenseVoiceModelManifest(modelFileName: "first.onnx", tokensFileName: "first.tokens",
            modelURL: URL(string: "https://example.invalid/first-model")!, tokensURL: URL(string: "https://example.invalid/first-tokens")!,
            modelSHA256: sha256(firstModel), tokensSHA256: sha256(firstTokens))
        let second = SenseVoiceModelManifest(modelFileName: "second.onnx", tokensFileName: "second.tokens",
            modelURL: URL(string: "https://example.invalid/second-model")!, tokensURL: URL(string: "https://example.invalid/second-tokens")!,
            modelSHA256: sha256(secondModel), tokensSHA256: sha256(secondTokens))
        let firstStore = SenseVoiceModelStore(manifest: first, cacheDirectory: root, downloader: downloader)
        let secondStore = SenseVoiceModelStore(manifest: second, cacheDirectory: root, downloader: downloader)
        async let firstPaths = firstStore.prepare()
        async let secondPaths = secondStore.prepare()
        let paths = try await (firstPaths, secondPaths)
        XCTAssertNotEqual(paths.0.modelURL, paths.1.modelURL)
        XCTAssertEqual(try Data(contentsOf: paths.0.modelURL), firstModel)
        XCTAssertEqual(try Data(contentsOf: paths.1.modelURL), secondModel)
        XCTAssertEqual(try Data(contentsOf: paths.0.tokensURL), firstTokens)
        XCTAssertEqual(try Data(contentsOf: paths.1.tokensURL), secondTokens)
    }

    func testPrepareQuickRecordingUsesOneReadinessTransitionForRailAndSource() throws {
        let local = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let readiness = TransitioningModelLoadingState([.ready, .idle])
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple, localLoading: readiness)

        try source.prepareQuickRecording()
        _ = try source.freezeQuickRecordingRelease()

        XCTAssertEqual(local.prepareCount, 1)
        XCTAssertEqual(apple.prepareCount, 0)
        XCTAssertEqual(local.freezeCount, 1)
        XCTAssertEqual(apple.freezeCount, 0)
    }

    func testCompletingQuickReleaseClearsPreparedRailBeforeNextSession() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: false)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)
        local.setLoadingState(.idle)

        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in session.events() {}
        XCTAssertEqual(local.startCount, 0)
        XCTAssertEqual(apple.startCount, 1)
    }

    func testPreparedAppleRailSurvivesStreamFinishingBeforeFreeze() async throws {
        let local = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let apple = FakeSpeechSource(state: .ready, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in session.events() {}
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.quickReleaseCompletions, 0)
        XCTAssertEqual(apple.quickReleaseCompletions, 1)
    }

    func testPreparedLocalRailSurvivesStreamFinishingBeforeFreeze() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: false)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in session.events() {}
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.quickReleaseCompletions, 1)
        XCTAssertEqual(apple.quickReleaseCompletions, 0)
    }

    func testStopClearsAbandonedPreparedRailAfterReadinessChange() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: false)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        local.setLoadingState(.idle)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        await session.stop()
        let later = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in later.events() {}
        XCTAssertEqual(local.startCount, 1)
        XCTAssertEqual(apple.startCount, 1)
    }

    func testCancelClearsAbandonedPreparedRailAfterReadinessChange() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: false)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        local.setLoadingState(.idle)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        await session.cancel()
        let later = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in later.events() {}
        XCTAssertEqual(local.startCount, 1)
        XCTAssertEqual(apple.startCount, 1)
    }

    func testManifestRejectsPathComponentsAndDuplicates() async throws {
        for names in [("../model.onnx", "tokens.txt"), ("model.onnx", "nested/tokens.txt"), ("same", "same")] {
            let invalid = SenseVoiceModelManifest(modelFileName: names.0, tokensFileName: names.1, modelURL: manifest.modelURL, tokensURL: manifest.tokensURL, modelSHA256: manifest.modelSHA256, tokensSHA256: manifest.tokensSHA256)
            let store = SenseVoiceModelStore(manifest: invalid, cacheDirectory: URL(fileURLWithPath: "/sensevoice-invalid"), downloader: TestDownloader(), fileSystem: TestFileSystem())
            do { _ = try await store.prepare(); XCTFail("Expected invalid manifest") }
            catch let error as SenseVoiceModelStoreError { XCTAssertEqual(error, .invalidManifest) }
        }
    }

    func testURLSessionDownloadFailureDoesNotLeakSignedQuery() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SignedQueryFailingURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let source = URL(string: "https://example.invalid/model?sig=private-signed-query")!
        do {
            try await URLSessionSenseVoiceModelDownloader(session: session).download(
                from: source,
                to: URL(fileURLWithPath: "/sensevoice-destination"),
                progress: { _, _ in }
            )
            XCTFail("Expected download failure")
        } catch let error as SenseVoiceModelStoreError {
            XCTAssertEqual(error, .downloadFailed)
            XCTAssertFalse(String(describing: error).contains("private-signed-query"))
        }
    }

    func testURLSessionDownloadPreservesCancelledURLError() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CancelledURLProtocol.self]
        do {
            try await URLSessionSenseVoiceModelDownloader(session: URLSession(configuration: configuration)).download(
                from: URL(string: "https://example.invalid/model")!,
                to: URL(fileURLWithPath: "/sensevoice-destination"),
                progress: { _, _ in }
            )
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testURLSessionDownloadPreservesCancellationError() async throws {
        let downloader = URLSessionSenseVoiceModelDownloader(
            session: .shared,
            transport: CancellationErrorTransport()
        )
        do {
            try await downloader.download(from: URL(string: "https://example.invalid/model")!,
                                           to: URL(fileURLWithPath: "/sensevoice-destination"),
                                           progress: { _, _ in })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testModelMutationDuringTokensDownloadDoesNotBecomeReady() async throws {
        let root = URL(fileURLWithPath: "/sensevoice-mutated-model")
        let manifest = SenseVoiceModelManifest(
            modelURL: URL(string: "https://example.invalid/model")!,
            tokensURL: URL(string: "https://example.invalid/tokens")!,
            modelSHA256: SenseVoiceTestsModelHash.value,
            tokensSHA256: SenseVoiceTestsTokensHash.value
        )
        let store = SenseVoiceModelStore(
            manifest: manifest, cacheDirectory: root,
            downloader: TestDownloader(),
            fileSystem: MutatingFileSystem()
        )

        do {
            _ = try await store.prepare()
            XCTFail("Expected model mutation to invalidate installation")
        } catch let error as SenseVoiceModelStoreError {
            XCTAssertEqual(error, .invalidChecksum(file: .model))
        }
        XCTAssertNotEqual(store.modelLoadingState, .ready)
        XCTAssertNil(store.installedPaths())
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

    func testCaptureAndLevelStreamsSwitchToAppleAfterLocalRecovery() async throws {
        let localSession = LifecycleSpeechSession()
        let local = CaptureSwitchingSpeechSource(state: .ready, session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = CaptureSwitchingSpeechSource(state: .idle, session: appleSession)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        var captureIterator = source.captureStates().makeAsyncIterator()
        var levelIterator = source.audioLevels().makeAsyncIterator()

        local.emit(.recording)
        local.emit(level: 0.25)
        let localCapture = await captureIterator.next()
        let localLevel = await levelIterator.next()
        XCTAssertEqual(localCapture, .recording)
        XCTAssertEqual(localLevel, 0.25)

        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task { for try await _ in session.events() {} }
        await localSession.waitForEvents()
        localSession.fail()
        await appleSession.waitForEvents()
        apple.emit(.paused)
        apple.emit(level: 0.75)
        let appleCapture = await captureIterator.next()
        let appleLevel = await levelIterator.next()
        XCTAssertEqual(appleCapture, .paused)
        XCTAssertEqual(appleLevel, 0.75)
        local.finishStreams()
        apple.finishStreams()
        await session.cancel()
        _ = try? await consumer.value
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
        XCTAssertEqual(local.startCount, 1)
    }

    func testPreparedLocalRailRemainsLocalWhenRecoveryPublishesLatestPreview() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: true)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        local.setLoadingState(.idle)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)
        for try await _ in session.events() {}
        XCTAssertEqual(local.quickReleaseCompletions, 1)
        XCTAssertEqual(apple.quickReleaseCompletions, 0)
        XCTAssertEqual(apple.startCount, 0)
    }

    func testStreamRecoveryTransfersPreparedRailToAppleBeforeFinishedStreamFreeze() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: true, emitPreviewBeforeFailure: false)
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in session.events() {}
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.quickReleaseCompletions, 1) // Discarded during handoff.
        XCTAssertEqual(apple.quickReleaseCompletions, 1)
        XCTAssertEqual(apple.startCount, 1)
    }

    func testStartupFallbackTransfersPreparedRailToAppleBeforeFinishedStreamFreeze() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: false, startError: NSError(domain: "startup", code: 1))
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in session.events() {}
        let snapshot = try source.freezeQuickRecordingRelease()
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.quickReleaseCompletions, 1) // Discarded during handoff.
        XCTAssertEqual(apple.quickReleaseCompletions, 1)
        XCTAssertEqual(local.startCount, 1)
        XCTAssertEqual(apple.startCount, 1)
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

    func testRecoveryDoesNotStartAfterStopBegins() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = LifecycleSpeechSource(session: appleSession, blocksStart: true)
        let arrival = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let teardown = TeardownBarrier()
        let source = SenseVoiceAppleFallbackSource(
            local: local,
            apple: apple,
            beforeRecoveryStart: {
                arrival.continuation.yield(())
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
            },
            didBeginTeardown: { teardown.enter() }
        )
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task { for try await _ in session.events() {} }
        await localSession.waitForEvents()
        localSession.fail()
        var arrivalIterator = arrival.stream.makeAsyncIterator()
        _ = await arrivalIterator.next()
        let stopper = Task { await session.stop() }
        await teardown.wait()
        release.continuation.yield(())
        await stopper.value
        _ = try? await consumer.value
        XCTAssertEqual(apple.startCount, 0)
        XCTAssertEqual(appleSession.cancelCount, 0)
        XCTAssertEqual(localSession.stopCount, 1)
    }

    func testFailedRecoveryClearsOwnershipForReadyLocalNewSession() async throws {
        let local = FakeSpeechSource(state: .ready, failureAfterPartial: true, emitPreviewBeforeFailure: false)
        let secretURL = "https://example.invalid/secret-canary"
        let transcript = "private transcript canary"
        let apple = FakeSpeechSource(state: .idle, failureAfterPartial: false,
                                     startError: NSError(domain: "recovery", code: 1, userInfo: [
                                         NSURLErrorKey: URL(string: secretURL)!,
                                         NSLocalizedDescriptionKey: transcript
                                     ]))
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        do {
            for try await _ in session.events() {}
            XCTFail("Expected recovery failure")
        } catch {
            guard case .unavailable? = error as? SenseVoiceEngineError else {
                return XCTFail("Expected sanitized unavailable error")
            }
            XCTAssertNotEqual((error as NSError).domain, "recovery")
            let rendered = String(reflecting: error) + error.localizedDescription + String(reflecting: (error as NSError).userInfo)
            XCTAssertFalse(rendered.contains(secretURL))
            XCTAssertFalse(rendered.contains(transcript))
        }
        local.failureAfterPartial = false
        apple.startError = nil

        let later = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in later.events() {}

        XCTAssertEqual(local.startCount, 2)
        XCTAssertEqual(apple.startCount, 1)
    }

    func testCancelledRecoveryClearsOwnershipForReadyLocalNewSession() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = LifecycleSpeechSource(session: appleSession, blocksStart: true)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task { for try await _ in session.events() {} }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()
        await session.cancel()
        _ = try? await consumer.value

        let later = try await source.startSession(language: Locale(identifier: "en-US"))
        for try await _ in later.events() {}

        XCTAssertEqual(local.startCount, 2)
        XCTAssertEqual(apple.startCount, 1)
    }

    func testTeardownRejectsRecoveredSessionWithExactlyOneCancellation() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = LifecycleSpeechSource(session: appleSession, blocksStart: true, ignoresCancellation: true)
        let hook = AsyncStream<Void>.makeStream()
        let proceed = AsyncStream<Void>.makeStream()
        let teardown = TeardownBarrier()
        let source = SenseVoiceAppleFallbackSource(
            local: local,
            apple: apple,
            beforeRecoveryInstall: {
                hook.continuation.yield(())
                var iterator = proceed.stream.makeAsyncIterator()
                _ = await iterator.next()
            },
            didBeginTeardown: { teardown.enter() }
        )
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task { for try await _ in session.events() {} }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()
        apple.releaseBlockedStart()
        var hookIterator = hook.stream.makeAsyncIterator()
        _ = await hookIterator.next()

        let stopper = Task { await session.stop() }
        await teardown.wait()
        proceed.continuation.yield(())
        await stopper.value
        _ = try? await consumer.value

        XCTAssertEqual(appleSession.cancelCount, 1)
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
        await apple.waitForStartCancellation()
        apple.releaseBlockedStart()
        await stopper.value
        _ = try? await consumer.value
        await appleSession.waitForCancellation()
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

    func testBlockedAppleRecoveryFreezeUsesAppleProviderAndSnapshotOwnership() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = AppleLifecycleSpeechSource(session: appleSession, blocksStart: true, ignoresCancellation: true)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let events = session.events()
        let consumer = Task {
            for try await _ in events {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()

        // Handoff discards the local quick recording, before the user releases Apple.
        XCTAssertEqual(local.freezeCount, 1)
        XCTAssertEqual(local.completedEligibility, [false])
        XCTAssertEqual(apple.prepareCount, 1)
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        XCTAssertEqual(local.freezeCount, 1)
        XCTAssertEqual(apple.freezeCount, 1)
        try await source.completeQuickRecordingRelease(snapshot)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completeCount, 1)
        XCTAssertEqual(apple.completedEligibility, [true])

        let next = try await source.startSession(language: Locale(identifier: "en-US"))
        XCTAssertEqual(local.startCount, 2)
        XCTAssertEqual(apple.startCount, 1)
        await apple.waitForStartCancellation()
        apple.releaseBlockedStart()
        _ = try? await consumer.value
        XCTAssertEqual(appleSession.cancelCount, 1)
        await next.cancel()
    }

    func testOldStartupFailureDoesNotEraseNewPrepare() async throws {
        let local = FakeSpeechSource(state: .idle, failureAfterPartial: false)
        let apple = LifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true, ignoresCancellation: true)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let oldStart = Task { try await source.startSession(language: Locale(identifier: "en-US")) }
        await apple.waitForStart()
        local.setLoadingState(.ready)
        try source.prepareQuickRecording()
        apple.releaseBlockedStart(throwing: SenseVoiceEngineError.unavailable)
        do {
            _ = try await oldStart.value
            XCTFail("Expected old startup to fail")
        } catch {
            guard case .unavailable? = error as? SenseVoiceEngineError else {
                return XCTFail("Expected unavailable error")
            }
        }
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertFalse(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.quickReleaseCompletions, 1)
    }

    func testStrictProviderRequiresPreparationAndNonAppleCannotSupplyEligibility() async throws {
        let local = LifecycleSpeechSource(session: LifecycleSpeechSession())
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        XCTAssertThrowsError(try apple.freezeQuickRecordingRelease())
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        try source.prepareQuickRecording()
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertFalse(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completedEligibility, [false])
    }

    func testPrepareCannotSupersedePendingUncompletedReleaseOnSameProvider() async throws {
        let local = LifecycleSpeechSource(session: LifecycleSpeechSession())
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertThrowsError(try source.prepareQuickRecording()) { error in
            XCTAssertEqual(error as? QuickRecordingReleaseError, .noPreparedSession)
        }
        XCTAssertEqual(local.prepareCount, 1)

        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completeCount, 1)

        try source.prepareQuickRecording()
        XCTAssertEqual(local.prepareCount, 2)
    }

    func testFreezeDuringSwitchToAppleClaimsEligiblePriorSnapshotWithoutDiscardingIt() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        let captured = Mutex<QuickRecordingReleaseSnapshot?>(nil)
        localSession.setOnStop {
            let frozen = try? source.freezeQuickRecordingRelease()
            captured.withLock { $0 = frozen }
        }

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let events = session.events()
        let consumer = Task {
            for try await _ in events {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        _ = try? await consumer.value

        let snapshot = try XCTUnwrap(captured.withLock { $0 })
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        XCTAssertEqual(local.freezeCount, 1)
        XCTAssertEqual(local.completeCount, 0)
        XCTAssertEqual(apple.prepareCount, 0)

        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completedEligibility, [true])
    }

    func testSystemSenseVoiceFileSystemSanitizesDirectErrorsWithoutLeakingPaths() throws {
        let fileSystem = SystemSenseVoiceFileSystem()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("secret-canary-path-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let blockingFile = root.appendingPathComponent("blocking-file")
        try Data("x".utf8).write(to: blockingFile)
        let missing = root.appendingPathComponent("missing-secret-file")

        XCTAssertThrowsError(try fileSystem.createDirectory(at: blockingFile.appendingPathComponent("child"))) { error in
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .unavailable)
            XCTAssertFalse(String(describing: error).contains("secret-canary-path"))
        }
        XCTAssertThrowsError(try fileSystem.sha256(of: missing)) { error in
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .unavailable)
            XCTAssertFalse(String(describing: error).contains("secret-canary-path"))
        }
        XCTAssertThrowsError(try fileSystem.atomicallyInstallImmutable(
            model: missing,
            tokens: missing,
            in: root,
            modelFileName: "model.onnx",
            tokensFileName: "tokens.txt",
            modelSHA256: "00",
            tokensSHA256: "00"
        )) { error in
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .unavailable)
            XCTAssertFalse(String(describing: error).contains("secret-canary-path"))
        }
    }

    func testFallbackDisposalCancelsLateRecoverySession() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = LifecycleSpeechSource(session: appleSession, blocksStart: true, ignoresCancellation: true)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        var session: (any SpeechSession)? = try await source.startSession(language: Locale(identifier: "en-US"))
        weak let disposed: AnyObject? = session as AnyObject?
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()
        session = nil
        XCTAssertNil(disposed)

        apple.releaseBlockedStart()
        await appleSession.waitForCancellation()
    }

    func testHybridPrepareModelAndBatchAdapterSanitizeEngineErrors() async throws {
        let canary = "https://example.invalid/signed?sig=SECRET_TOKEN&transcript=PRIVATE_SPEECH"
        let failingEngine = LeakyPrepareEngine(message: canary)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let storage = VoxStorageLocations(temporaryAudio: tmp, modelCache: tmp)
        let store = SenseVoiceModelStore(
            manifest: manifest,
            cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            downloader: TestDownloader(),
            fileSystem: TestFileSystem()
        )
        let hybrid = HybridLocalSenseVoiceTranscriber(
            modelStore: store,
            engine: failingEngine,
            storageLocations: storage
        )
        do {
            try await hybrid.prepareModel()
            XCTFail("Expected sanitized error from prepareModel")
        } catch {
            XCTAssertEqual(error as? SenseVoiceEngineError, .unavailable)
            XCTAssertFalse(String(reflecting: error).contains("SECRET_TOKEN"))
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE_SPEECH"))
        }

        let adapter = SenseVoiceBatchAdapter(engine: failingEngine)
        do {
            _ = try await adapter.transcribe(
                fileURL: URL(fileURLWithPath: "/tmp/nonexistent.wav"),
                language: Locale(identifier: "zh-Hans")
            )
            XCTFail("Expected sanitized error from SenseVoiceBatchAdapter")
        } catch {
            XCTAssertEqual(error as? SenseVoiceEngineError, .unavailable)
            XCTAssertFalse(String(reflecting: error).contains("SECRET_TOKEN"))
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE_SPEECH"))
        }
    }

    func testReleaseClaimAllowsDiscardDowngradeAndRejectsUpgrade() async throws {
        let localTrue = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        localTrue.freezeHasRecognizedSpeech = true
        let sourceTrue = SenseVoiceAppleFallbackSource(
            local: localTrue,
            apple: AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        )
        try sourceTrue.prepareQuickRecording()
        let authenticTrue = try sourceTrue.freezeQuickRecordingRelease()
        XCTAssertTrue(authenticTrue.hasRecognizedSpeech)
        // Contract allows explicit true -> false discard downgrade and frees the rail.
        try await sourceTrue.completeQuickRecordingRelease(.init(sessionID: authenticTrue.sessionID, hasRecognizedSpeech: false))
        XCTAssertEqual(localTrue.completedEligibility, [false])
        try sourceTrue.prepareQuickRecording()

        let localFalse = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        localFalse.freezeHasRecognizedSpeech = false
        let sourceFalse = SenseVoiceAppleFallbackSource(
            local: localFalse,
            apple: AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        )
        try sourceFalse.prepareQuickRecording()
        let authenticFalse = try sourceFalse.freezeQuickRecordingRelease()
        XCTAssertFalse(authenticFalse.hasRecognizedSpeech)
        // Upgraded snapshot must NOT claim or consume authentic false release.
        try await sourceFalse.completeQuickRecordingRelease(.init(sessionID: authenticFalse.sessionID, hasRecognizedSpeech: true))
        XCTAssertEqual(localFalse.completeCount, 0)
        try await sourceFalse.completeQuickRecordingRelease(authenticFalse)
        XCTAssertEqual(localFalse.completedEligibility, [false])
    }

    func testFallbackStopDrainsFinalFromOpenEndedAppleRelayWithoutHanging() async throws {
        final class OpenRelayAppleSession: SpeechSession, @unchecked Sendable {
            private let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
            private let eventsGate = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            func events() -> AsyncThrowingStream<TranscriptionEvent, Error> {
                eventsGate.continuation.yield()
                return pair.stream
            }
            func waitForEvents() async {
                var iterator = eventsGate.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            func pause() async {}
            func resume() async {}
            func stop() async {
                // Mirror AppleSpeechTranscriber: emit .final WITHOUT closing the relay.
                pair.continuation.yield(.final(.init(
                    text: "open relay apple final",
                    type: .final,
                    confidence: nil,
                    timestamp: Date(),
                    locale: Locale(identifier: "zh-Hans")
                )))
            }
            func cancel() async { pair.continuation.finish(throwing: CancellationError()) }
        }
        final class OpenRelaySource: SpeechSessionSource, @unchecked Sendable {
            let session: OpenRelayAppleSession
            init(session: OpenRelayAppleSession) { self.session = session }
            var providerKind: ASRProviderType { .apple }
            var isSpeechAvailable: Bool { true }
            var supportedLanguages: [Locale] { [Locale(identifier: "zh-Hans")] }
            var isActive: Bool { false }
            var hasMicrophonePermission: Bool { true }
            var hasSpeechPermission: Bool { true }
            func requestMicrophonePermission() async -> Bool { true }
            func requestSpeechPermission() async -> Bool { true }
            func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.yield(.idle); $0.finish() } }
            func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
            func startSession(language: Locale) async throws -> any SpeechSession { session }
        }
        let appleSession = OpenRelayAppleSession()
        let source = SenseVoiceAppleFallbackSource(
            local: FakeSpeechSource(state: .idle, failureAfterPartial: false),
            apple: OpenRelaySource(session: appleSession)
        )
        let session = try await source.startSession(language: Locale(identifier: "zh-Hans"))
        let events = session.events()
        let consumer = Task { () -> [TranscriptionEvent] in
            var received: [TranscriptionEvent] = []
            for try await event in events { received.append(event) }
            return received
        }
        await appleSession.waitForEvents()
        await session.stop()
        let received = try await consumer.value
        XCTAssertTrue(received.contains {
            if case .final(let r) = $0 { return r.text == "open relay apple final" }
            return false
        })
    }

    func testFallbackStopCompletesWhenOpenRelayDeliveredFinalBeforeStopAndConcurrentStopJoinsDrain() async throws {
        final class ControllableOpenRelaySession: SpeechSession, @unchecked Sendable {
            private let pair = AsyncThrowingStream<TranscriptionEvent, Error>.makeStream()
            private let eventsGate = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            private let stopEntered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            private let releaseStopGate = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            private let suspendStop: Bool
            init(suspendStop: Bool = false) { self.suspendStop = suspendStop }
            func events() -> AsyncThrowingStream<TranscriptionEvent, Error> {
                eventsGate.continuation.yield()
                return pair.stream
            }
            func waitForEvents() async { var it = eventsGate.stream.makeAsyncIterator(); _ = await it.next() }
            func waitForStopEntered() async { var it = stopEntered.stream.makeAsyncIterator(); _ = await it.next() }
            func releaseStop() { releaseStopGate.continuation.yield() }
            func yieldFinal(_ text: String) {
                pair.continuation.yield(.final(.init(
                    text: text, type: .final, confidence: nil, timestamp: Date(), locale: Locale(identifier: "zh-Hans")
                )))
            }
            func pause() async {}
            func resume() async {}
            func stop() async {
                stopEntered.continuation.yield()
                if suspendStop {
                    var it = releaseStopGate.stream.makeAsyncIterator()
                    _ = await it.next()
                    yieldFinal("joined drain final")
                }
            }
            func cancel() async { pair.continuation.finish(throwing: CancellationError()) }
        }
        final class OpenSource: SpeechSessionSource, @unchecked Sendable {
            let session: ControllableOpenRelaySession
            init(session: ControllableOpenRelaySession) { self.session = session }
            var providerKind: ASRProviderType { .apple }
            var isSpeechAvailable: Bool { true }
            var supportedLanguages: [Locale] { [Locale(identifier: "zh-Hans")] }
            var isActive: Bool { false }
            var hasMicrophonePermission: Bool { true }
            var hasSpeechPermission: Bool { true }
            func requestMicrophonePermission() async -> Bool { true }
            func requestSpeechPermission() async -> Bool { true }
            func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.yield(.idle); $0.finish() } }
            func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
            func startSession(language: Locale) async throws -> any SpeechSession { session }
        }

        // Case A: Apple emits .final BEFORE stop() on an open relay -> stop() completes cleanly without hanging or erroring.
        let beforeSession = ControllableOpenRelaySession(suspendStop: false)
        let beforeSource = SenseVoiceAppleFallbackSource(
            local: FakeSpeechSource(state: .idle, failureAfterPartial: false),
            apple: OpenSource(session: beforeSession)
        )
        let s1 = try await beforeSource.startSession(language: Locale(identifier: "zh-Hans"))
        let firstFinalSeen = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let consumer1 = Task { () -> [TranscriptionEvent] in
            var values: [TranscriptionEvent] = []
            for try await event in s1.events() {
                values.append(event)
                if case .final = event { firstFinalSeen.continuation.yield() }
            }
            return values
        }
        await beforeSession.waitForEvents()
        beforeSession.yieldFinal("early open final")
        var it1 = firstFinalSeen.stream.makeAsyncIterator()
        _ = await it1.next()
        await s1.stop()
        let v1 = try await consumer1.value
        XCTAssertTrue(v1.contains { if case .final(let r) = $0 { return r.text == "early open final" }; return false })

        // Case B: Concurrent second stop() joins the first drain without cancelling the pump or dropping .final.
        let joinSession = ControllableOpenRelaySession(suspendStop: true)
        let joinedGate = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let joinSource = SenseVoiceAppleFallbackSource(
            local: FakeSpeechSource(state: .idle, failureAfterPartial: false),
            apple: OpenSource(session: joinSession),
            didJoinInFlightStop: { joinedGate.continuation.yield() }
        )
        let s2 = try await joinSource.startSession(language: Locale(identifier: "zh-Hans"))
        let consumer2 = Task { () -> [TranscriptionEvent] in
            var values: [TranscriptionEvent] = []
            for try await event in s2.events() { values.append(event) }
            return values
        }
        await joinSession.waitForEvents()
        let stop1 = Task { await s2.stop() }
        await joinSession.waitForStopEntered()
        let stop2 = Task { await s2.stop() }
        var joinIt = joinedGate.stream.makeAsyncIterator()
        _ = await joinIt.next()
        joinSession.releaseStop()
        await stop1.value
        await stop2.value
        let v2 = try await consumer2.value
        XCTAssertTrue(v2.contains { if case .final(let r) = $0 { return r.text == "joined drain final" }; return false })
    }

    func testModelStoreRejectsSymlinkedInstallationsAncestorDirectory() async throws {
        func sha256Hex(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sv-ancestor-\(UUID().uuidString)", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let modelBytes = Data("model-bytes".utf8)
        let tokensBytes = Data("tokens-bytes".utf8)
        let manifest = SenseVoiceModelManifest(
            modelURL: URL(string: "https://example.invalid/model.onnx")!,
            tokensURL: URL(string: "https://example.invalid/tokens.txt")!,
            modelSHA256: sha256Hex(modelBytes),
            tokensSHA256: sha256Hex(tokensBytes)
        )
        // Populate a valid generation inside `outside` and symlink `cache/installations` -> `outside`.
        let identity = "\(manifest.modelFileName)\0\(manifest.tokensFileName)\0\(manifest.modelSHA256)\0\(manifest.tokensSHA256)"
        let key = sha256Hex(Data(identity.utf8))
        let outsideGen = outside.appendingPathComponent(key, isDirectory: true).appendingPathComponent("gen-1", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideGen, withIntermediateDirectories: true)
        try modelBytes.write(to: outsideGen.appendingPathComponent(manifest.modelFileName))
        try tokensBytes.write(to: outsideGen.appendingPathComponent(manifest.tokensFileName))
        try FileManager.default.createSymbolicLink(
            at: cache.appendingPathComponent("installations"),
            withDestinationURL: outside
        )

        struct InlineDownloader: SenseVoiceModelDownloading {
            let model: Data
            let tokens: Data
            func download(from source: URL, to destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
                let bytes = source.lastPathComponent.hasSuffix(".onnx") ? model : tokens
                try bytes.write(to: destination)
                progress(Int64(bytes.count), Int64(bytes.count))
            }
        }
        let store = SenseVoiceModelStore(
            manifest: manifest,
            cacheDirectory: cache,
            downloader: InlineDownloader(model: modelBytes, tokens: tokensBytes)
        )
        XCTAssertEqual(store.modelLoadingState, ModelLoadingState.idle)
        do {
            _ = try await store.prepare()
            XCTFail("Expected symlinked installations ancestor to be rejected")
        } catch {
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .unavailable)
        }

        // Also verify an EMPTY symlink target stays completely empty (no directory created through symlink).
        let emptyOutside = root.appendingPathComponent("empty-outside", isDirectory: true)
        let cache2 = root.appendingPathComponent("cache2", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyOutside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache2, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: cache2.appendingPathComponent("installations"),
            withDestinationURL: emptyOutside
        )
        let store2 = SenseVoiceModelStore(
            manifest: manifest,
            cacheDirectory: cache2,
            downloader: InlineDownloader(model: modelBytes, tokens: tokensBytes)
        )
        do {
            _ = try await store2.prepare()
            XCTFail("Expected symlinked empty installations ancestor to be rejected before creating child")
        } catch {
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .unavailable)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: emptyOutside.path).isEmpty)
    }

    func testSwitchToAppleCancelsPriorSessionWhenReleaseCompletionThrows() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = false
        local.completeError = NSError(domain: "test", code: 9, userInfo: [NSLocalizedDescriptionKey: "SECRET_HANDOFF"])
        let appleSession = LifecycleSpeechSession()
        let apple = AppleLifecycleSpeechSource(session: appleSession)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let events = session.events()
        let consumer = Task {
            for try await _ in events {}
        }
        await localSession.waitForEvents()
        localSession.fail()

        do {
            try await consumer.value
            XCTFail("Expected sanitized error when release completion throws during handoff")
        } catch {
            XCTAssertEqual(error as? SenseVoiceEngineError, .unavailable)
            XCTAssertFalse(String(reflecting: error).contains("SECRET_HANDOFF"))
        }
        XCTAssertEqual(localSession.stopCount + localSession.cancelCount, 1)
        XCTAssertEqual(apple.startCount, 0)
        XCTAssertEqual(apple.prepareCount, apple.completeCount)
    }

    func testFreezeConcurrentWithSwitchToAppleRejectsInsteadOfDroppingEvidence() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = true
        let appleSession = LifecycleSpeechSession()
        let apple = AppleLifecycleSpeechSource(session: appleSession)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let freezeRejectedDuringSwitch = Mutex(false)
        local.onFreeze = { [weak source] in
            guard let source else { return }
            do {
                _ = try source.freezeQuickRecordingRelease()
            } catch QuickRecordingReleaseError.noPreparedSession {
                freezeRejectedDuringSwitch.withLock { $0 = true }
            } catch {}
        }

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        await appleSession.waitForEvents()

        XCTAssertTrue(freezeRejectedDuringSwitch.withLock { $0 })
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completeCount, 1)
        XCTAssertEqual(apple.completeCount, 1)
        await session.cancel()
        _ = try? await consumer.value
    }

    func testTeardownDuringSwitchToAppleCompletesPendingSwitchRelease() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        let appleSession = LifecycleSpeechSession()
        let apple = AppleLifecycleSpeechSource(session: appleSession)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let stopEntered = AsyncStream<Void>.makeStream()
        localSession.setOnStop { stopEntered.continuation.yield(()) }

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()

        var stopIterator = stopEntered.stream.makeAsyncIterator()
        _ = await stopIterator.next()
        await session.cancel()
        _ = try? await consumer.value

        XCTAssertEqual(local.completeCount, 1)
        XCTAssertEqual(local.completedEligibility, [false])
    }

    func testSystemSenseVoiceFileSystemRejectsTraversalFilenamesBeforeCreatingStaging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sv-fs-validate-\(UUID().uuidString)")
        let modelSrc = root.appendingPathComponent("src-model.onnx")
        let tokensSrc = root.appendingPathComponent("src-tokens.txt")
        let installDir = root.appendingPathComponent("install-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("model".utf8).write(to: modelSrc)
        try Data("tokens".utf8).write(to: tokensSrc)

        let fs = SystemSenseVoiceFileSystem()
        let badPairs: [(String, String)] = [
            ("../escape.onnx", "tokens.txt"),
            ("model.onnx", "../escape.txt"),
            ("sub/model.onnx", "tokens.txt"),
            ("model.onnx", "sub\\tokens.txt"),
            ("", "tokens.txt"),
            (".", "tokens.txt"),
            ("..", "tokens.txt"),
            ("same.bin", "same.bin"),
            ("bad\0.onnx", "tokens.txt")
        ]
        for (modelName, tokensName) in badPairs {
            XCTAssertThrowsError(
                try fs.atomicallyInstallImmutable(
                    model: modelSrc,
                    tokens: tokensSrc,
                    in: installDir,
                    modelFileName: modelName,
                    tokensFileName: tokensName,
                    modelSHA256: "0",
                    tokensSHA256: "0"
                )
            ) { error in
                XCTAssertEqual(error as? SenseVoiceModelStoreError, .invalidManifest)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: installDir.path))
        }
    }

    func testFreezeConcurrentWithInitialPrepareRejectsAndPreservesOwnership() async throws {
        let local = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let freezeRejectedDuringPrepare = Mutex(false)
        local.onPrepare = { [weak source] in
            guard let source else { return }
            do {
                _ = try source.freezeQuickRecordingRelease()
            } catch QuickRecordingReleaseError.noPreparedSession {
                freezeRejectedDuringPrepare.withLock { $0 = true }
            } catch {}
        }

        try source.prepareQuickRecording()
        XCTAssertTrue(freezeRejectedDuringPrepare.withLock { $0 })
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completeCount, 1)
    }

    func testURLSessionDownloaderSanitizesMoveFailureWithoutLeakingPaths() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sv-secret-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tempFile = dir.appendingPathComponent("PRIVATE_TEMP_SECRET.tmp")
        let existingDest = dir.appendingPathComponent("PRIVATE_DEST_SECRET.onnx")
        try Data("temp".utf8).write(to: tempFile)
        try Data("existing".utf8).write(to: existingDest)

        let downloader = URLSessionSenseVoiceModelDownloader(session: .shared, transport: StaticFileDownloadTransport(fileURL: tempFile))
        do {
            try await downloader.download(from: URL(string: "https://example.invalid/model.onnx")!, to: existingDest) { _, _ in }
            XCTFail("Expected sanitized downloadFailed error when moveItem fails")
        } catch {
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .downloadFailed)
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE_TEMP_SECRET"))
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE_DEST_SECRET"))
        }
    }

    func testRecoveredAppleTeardownForwardsTerminalCaptureStateWhileLocalIsReady() async throws {
        let localSession = LifecycleSpeechSession()
        let appleSession = LifecycleSpeechSession()
        let local = CaptureSwitchingSpeechSource(state: .ready, session: localSession)
        let apple = CaptureSwitchingSpeechSource(state: .idle, session: appleSession)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        var captureIterator = source.captureStates().makeAsyncIterator()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        await appleSession.waitForEvents()

        apple.emit(.recording)
        let recording = await captureIterator.next()
        XCTAssertEqual(recording, .recording)

        let terminalObserved = Task { await captureIterator.next() }
        appleSession.setOnStop { apple.emit(.idle) }
        await session.stop()
        let terminal = await terminalObserved.value
        XCTAssertEqual(terminal, .idle)

        local.finishStreams()
        apple.finishStreams()
        _ = try? await consumer.value
    }

    func testURLSessionDownloaderRejectsUnsuccessfulHTTPStatusAndRemovesTempFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sv-http-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for statusCode in [404, 500] {
            let tempFile = dir.appendingPathComponent("temp-\(statusCode).tmp")
            let destFile = dir.appendingPathComponent("dest-\(statusCode).onnx")
            try Data("error-body".utf8).write(to: tempFile)
            let progressCalled = Mutex(false)
            let downloader = URLSessionSenseVoiceModelDownloader(
                session: .shared,
                transport: HTTPStatusDownloadTransport(fileURL: tempFile, statusCode: statusCode)
            )
            do {
                try await downloader.download(from: URL(string: "https://example.invalid/model.onnx")!, to: destFile) { _, _ in
                    progressCalled.withLock { $0 = true }
                }
                XCTFail("Expected downloadFailed for HTTP \(statusCode)")
            } catch {
                XCTAssertEqual(error as? SenseVoiceModelStoreError, .downloadFailed)
            }
            XCTAssertFalse(progressCalled.withLock { $0 })
            XCTAssertFalse(FileManager.default.fileExists(atPath: tempFile.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destFile.path))
        }
    }

    func testAtomicallyInstallImmutableRejectsMismatchedChecksumBeforePublishing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sv-checksum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("model.onnx")
        let tokensURL = dir.appendingPathComponent("tokens.txt")
        let modelBytes = Data("model-data".utf8)
        let tokensBytes = Data("tokens-data".utf8)
        try modelBytes.write(to: modelURL)
        try tokensBytes.write(to: tokensURL)

        let fs = SystemSenseVoiceFileSystem()
        let installDir = dir.appendingPathComponent("installations", isDirectory: true)
        let wrongHash = String(repeating: "0", count: 64)

        XCTAssertThrowsError(try fs.atomicallyInstallImmutable(
            model: modelURL, tokens: tokensURL, in: installDir,
            modelFileName: "model.onnx", tokensFileName: "tokens.txt",
            modelSHA256: wrongHash, tokensSHA256: sha256(tokensBytes)
        )) { error in
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .invalidChecksum(file: .model))
        }
        XCTAssertTrue(fs.subdirectories(at: installDir).filter { !$0.lastPathComponent.hasPrefix(".") }.isEmpty)

        XCTAssertThrowsError(try fs.atomicallyInstallImmutable(
            model: modelURL, tokens: tokensURL, in: installDir,
            modelFileName: "model.onnx", tokensFileName: "tokens.txt",
            modelSHA256: sha256(modelBytes), tokensSHA256: wrongHash
        )) { error in
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .invalidChecksum(file: .tokens))
        }
        XCTAssertTrue(fs.subdirectories(at: installDir).filter { !$0.lastPathComponent.hasPrefix(".") }.isEmpty)
    }

    func testFreezeLosingRaceToTeardownCompletesUnderlyingProviderSnapshot() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        let teardownStarted = DispatchSemaphore(value: 0)
        let source = SenseVoiceAppleFallbackSource(
            local: local,
            apple: apple,
            didBeginTeardown: { teardownStarted.signal() }
        )
        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))

        let prepareRejectedDuringFreezeGap = Mutex(false)
        local.onFreeze = { [weak source] in
            Task { await session.cancel() }
            _ = teardownStarted.wait(timeout: .now() + 2)
            if let source {
                do {
                    try source.prepareQuickRecording()
                } catch QuickRecordingReleaseError.noPreparedSession {
                    prepareRejectedDuringFreezeGap.withLock { $0 = true }
                } catch {}
            }
        }

        XCTAssertThrowsError(try source.freezeQuickRecordingRelease()) { error in
            XCTAssertTrue(error is CancellationError)
        }
        await local.waitForComplete()
        XCTAssertTrue(prepareRejectedDuringFreezeGap.withLock { $0 })
        XCTAssertEqual(local.prepareCount, 1)
        XCTAssertEqual(local.completeCount, 1)
        XCTAssertEqual(local.completedEligibility, [false])
    }

    func testFailedHandoffReservesAppleRailDuringCleanup() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        local.completeError = SenseVoiceEngineError.unavailable
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        let readiness = TransitioningModelLoadingState([.ready, .idle])
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple, localLoading: readiness)
        let prepareRejected = Mutex(false)
        apple.onFreeze = { [weak source] in
            guard let source else { return }
            do {
                try source.prepareQuickRecording()
            } catch QuickRecordingReleaseError.noPreparedSession {
                prepareRejected.withLock { $0 = true }
            } catch {}
        }

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        _ = try? await consumer.value

        XCTAssertTrue(prepareRejected.withLock { $0 })
        XCTAssertEqual(apple.freezeCount, 1)
        XCTAssertEqual(apple.completedEligibility, [false])
    }

    func testStickyHandoffPreservesAndFinalizesPriorEligibleReleaseWhenAppleHasNoSpeech() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = true
        let appleSession = LifecycleSpeechSession()
        let apple = AppleLifecycleSpeechSource(session: appleSession, blocksStart: true, ignoresCancellation: true)
        apple.freezeHasRecognizedSpeech = false
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()

        XCTAssertEqual(local.freezeCount, 1)
        XCTAssertEqual(local.completeCount, 0)
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(apple.completedEligibility, [false])
        XCTAssertEqual(local.completedEligibility, [true])

        await apple.waitForStartCancellation()
        apple.releaseBlockedStart()
        _ = try? await consumer.value
    }

    func testFailedAppleRecoveryRetainsPreservedEligiblePriorForUserRelease() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = true
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true)
        apple.freezeHasRecognizedSpeech = false
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()
        apple.releaseBlockedStart(throwing: SenseVoiceEngineError.unavailable)
        do {
            try await consumer.value
            XCTFail("Expected Apple recovery start failure")
        } catch {
            XCTAssertEqual(error as? SenseVoiceEngineError, .unavailable)
        }

        XCTAssertEqual(local.completeCount, 0)
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(apple.completedEligibility, [false])
        XCTAssertEqual(local.completedEligibility, [true])
    }

    func testFailedApplePrepareDuringRecoveryRetainsEligiblePriorSnapshotForRelease() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = true
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        apple.prepareError = SenseVoiceEngineError.unavailable
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        do {
            try await consumer.value
            XCTFail("Expected Apple prepare failure")
        } catch {
            XCTAssertEqual(error as? SenseVoiceEngineError, .unavailable)
        }

        XCTAssertEqual(local.completeCount, 0)
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completedEligibility, [true])
    }

    func testHandoffKeepsLocalRailReservedWhileCompletingPriorLocalSnapshot() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = false
        let appleSession = LifecycleSpeechSession()
        let apple = AppleLifecycleSpeechSource(session: appleSession)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)
        let prepareRejectedDuringCleanup = Mutex(false)
        local.onComplete = { [weak source] in
            guard let source else { return }
            do {
                try source.prepareQuickRecording()
            } catch QuickRecordingReleaseError.noPreparedSession {
                prepareRejectedDuringCleanup.withLock { $0 = true }
            } catch {}
        }

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task {
            for try await _ in session.events() {}
        }
        await localSession.waitForEvents()
        localSession.fail()
        await appleSession.waitForEvents()
        await session.stop()
        _ = try? await consumer.value

        XCTAssertTrue(prepareRejectedDuringCleanup.withLock { $0 })
        XCTAssertEqual(local.prepareCount, 1)
        XCTAssertEqual(local.completedEligibility, [false])
    }

    func testStartupFallbackFailureRetainsEligiblePriorSnapshotForRelease() async throws {
        let local = AppleLifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true)
        local.freezeHasRecognizedSpeech = true
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        apple.prepareError = SenseVoiceEngineError.unavailable
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let starting = Task { try await source.startSession(language: Locale(identifier: "en-US")) }
        await local.waitForStart()
        local.releaseBlockedStart(throwing: SenseVoiceEngineError.unavailable)
        do {
            _ = try await starting.value
            XCTFail("Expected startup fallback failure")
        } catch {
            XCTAssertEqual(error as? SenseVoiceEngineError, .unavailable)
        }

        XCTAssertEqual(local.completeCount, 0)
        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(local.completedEligibility, [true])
    }

    func testAtomicallyInstallImmutableSkipsGenerationWithEscapingSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sensevoice-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let installDir = root.appendingPathComponent("install", isDirectory: true)
        let poisoned = installDir.appendingPathComponent("generation-poisoned", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: poisoned, withIntermediateDirectories: true)

        let modelBytes = Data("valid-model-bytes".utf8)
        let tokensBytes = Data("valid-tokens-bytes".utf8)
        let externalModel = outside.appendingPathComponent("model.onnx")
        let externalTokens = outside.appendingPathComponent("tokens.txt")
        try modelBytes.write(to: externalModel)
        try tokensBytes.write(to: externalTokens)

        try FileManager.default.createSymbolicLink(at: poisoned.appendingPathComponent("model.onnx"), withDestinationURL: externalModel)
        try tokensBytes.write(to: poisoned.appendingPathComponent("tokens.txt"))

        let fs = SystemSenseVoiceFileSystem()
        let installed = try fs.atomicallyInstallImmutable(
            model: externalModel,
            tokens: externalTokens,
            in: installDir,
            modelFileName: "model.onnx",
            tokensFileName: "tokens.txt",
            modelSHA256: sha256(modelBytes),
            tokensSHA256: sha256(tokensBytes)
        )
        XCTAssertNotEqual(installed.standardizedFileURL, poisoned.standardizedFileURL)
        let resolvedModel = installed.appendingPathComponent("model.onnx").standardizedFileURL.resolvingSymlinksInPath()
        let resolvedGen = installed.standardizedFileURL.resolvingSymlinksInPath()
        XCTAssertTrue(resolvedModel.path.hasPrefix(resolvedGen.path + "/"))
    }

    func testAtomicallyInstallImmutableRejectsSymlinkSourceInputs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sensevoice-symlink-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let installDir = root.appendingPathComponent("install", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let modelBytes = Data("model-data".utf8)
        let tokensBytes = Data("tokens-data".utf8)
        let realModel = outside.appendingPathComponent("real-model.onnx")
        let linkModel = root.appendingPathComponent("link-model.onnx")
        let realTokens = root.appendingPathComponent("tokens.txt")
        try modelBytes.write(to: realModel)
        try tokensBytes.write(to: realTokens)
        try FileManager.default.createSymbolicLink(at: linkModel, withDestinationURL: realModel)

        let fs = SystemSenseVoiceFileSystem()
        XCTAssertThrowsError(try fs.atomicallyInstallImmutable(
            model: linkModel,
            tokens: realTokens,
            in: installDir,
            modelFileName: "model.onnx",
            tokensFileName: "tokens.txt",
            modelSHA256: sha256(modelBytes),
            tokensSHA256: sha256(tokensBytes)
        )) { error in
            XCTAssertEqual(error as? SenseVoiceModelStoreError, .missingInstalledFile(file: .model))
        }
        XCTAssertTrue(fs.subdirectories(at: installDir).filter { !$0.lastPathComponent.hasPrefix(".") }.isEmpty)
    }

    func testStartupFallbackDoesNotStartAppleIfReleasedDuringPriorCleanup() async throws {
        let local = LifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true)
        local.freezeHasRecognizedSpeech = false
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        apple.freezeHasRecognizedSpeech = false
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        let released = DispatchSemaphore(value: 0)
        local.onComplete = { [weak source] in
            guard let source else { return }
            if let snap = try? source.freezeQuickRecordingRelease() {
                Task {
                    try? await source.completeQuickRecordingRelease(snap)
                    released.signal()
                }
                _ = released.wait(timeout: .now() + 2)
            }
        }

        try source.prepareQuickRecording()
        let starting = Task { try await source.startSession(language: Locale(identifier: "en-US")) }
        await local.waitForStart()
        local.releaseBlockedStart(throwing: SenseVoiceEngineError.unavailable)
        do {
            _ = try await starting.value
            XCTFail("Expected CancellationError after release during startup fallback cleanup")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(apple.startCount, 0)
    }

    func testNonAppleReplacementCannotStealEligibilityFromPreservedPrior() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = true
        let replacement = LifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true, ignoresCancellation: true)
        replacement.freezeHasRecognizedSpeech = true
        let source = SenseVoiceAppleFallbackSource(local: local, apple: replacement)

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task { for try await _ in session.events() {} }
        await localSession.waitForEvents()
        localSession.fail()
        await replacement.waitForStart()

        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        XCTAssertEqual(replacement.completedEligibility, [false])
        XCTAssertEqual(local.completedEligibility, [true])

        await replacement.waitForStartCancellation()
        replacement.releaseBlockedStart()
        _ = try? await consumer.value
    }

    func testQuickReleaseCancelsSuspendedInitialStartSession() async throws {
        let local = AppleLifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true)
        local.freezeHasRecognizedSpeech = false
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession())
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let starting = Task { try await source.startSession(language: Locale(identifier: "en-US")) }
        await local.waitForStart()

        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertFalse(snapshot.hasRecognizedSpeech)
        try await source.completeQuickRecordingRelease(snapshot)
        await local.waitForStartCancellation()
        do {
            _ = try await starting.value
            XCTFail("Expected CancellationError when quick release retires suspended initial start")
        } catch is CancellationError {
            // expected
        }
    }

    func testModelStoreFastPathRejectsInGenerationSymlink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sensevoice-fastpath-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let modelBytes = Data("fastpath-model".utf8)
        let tokensBytes = Data("fastpath-tokens".utf8)
        let testManifest = SenseVoiceModelManifest(
            modelURL: URL(string: "https://example.invalid/model.onnx")!,
            tokensURL: URL(string: "https://example.invalid/tokens.txt")!,
            modelSHA256: sha256(modelBytes),
            tokensSHA256: sha256(tokensBytes)
        )
        let downloader = RealTemporaryDownloader(modelBytes: modelBytes, tokensBytes: tokensBytes)
        let store = SenseVoiceModelStore(manifest: testManifest, cacheDirectory: root, downloader: downloader)

        let firstPaths = try await store.prepare()
        XCTAssertEqual(downloader.downloadCount, 2)
        let genDir = firstPaths.modelURL.deletingLastPathComponent()
        let backupModel = genDir.appendingPathComponent("real-model.bin")
        try FileManager.default.moveItem(at: firstPaths.modelURL, to: backupModel)
        try FileManager.default.createSymbolicLink(at: firstPaths.modelURL, withDestinationURL: backupModel)

        let freshStore = SenseVoiceModelStore(manifest: testManifest, cacheDirectory: root, downloader: downloader)
        let secondPaths = try await freshStore.prepare()
        XCTAssertEqual(downloader.downloadCount, 4)
        XCTAssertNotEqual(secondPaths.modelURL.deletingLastPathComponent(), genDir)
    }

    func testFailedAppleStartupAfterNonStickyHandoffCleansUpPreparedAppleProvider() async throws {
        let localSession = LifecycleSpeechSession()
        let local = LifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = false
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true)
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task { for try await _ in session.events() {} }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()
        apple.releaseBlockedStart(throwing: SenseVoiceEngineError.unavailable)
        _ = try? await consumer.value

        XCTAssertEqual(local.completedEligibility, [false])
        XCTAssertEqual(apple.prepareCount, 1)
        XCTAssertEqual(apple.freezeCount, 1)
        XCTAssertEqual(apple.completedEligibility, [false])
    }

    func testReplacementCleanupErrorStillFinalizesPreservedEligiblePrior() async throws {
        let localSession = LifecycleSpeechSession()
        let local = AppleLifecycleSpeechSource(session: localSession)
        local.freezeHasRecognizedSpeech = true
        let apple = AppleLifecycleSpeechSource(session: LifecycleSpeechSession(), blocksStart: true, ignoresCancellation: true)
        apple.freezeHasRecognizedSpeech = false
        apple.completeError = SenseVoiceEngineError.unavailable
        let source = SenseVoiceAppleFallbackSource(local: local, apple: apple)

        try source.prepareQuickRecording()
        let session = try await source.startSession(language: Locale(identifier: "en-US"))
        let consumer = Task { for try await _ in session.events() {} }
        await localSession.waitForEvents()
        localSession.fail()
        await apple.waitForStart()

        let snapshot = try source.freezeQuickRecordingRelease()
        XCTAssertTrue(snapshot.hasRecognizedSpeech)
        do {
            try await source.completeQuickRecordingRelease(snapshot)
            XCTFail("Expected replacement cleanup error")
        } catch {
            XCTAssertEqual(error as? SenseVoiceEngineError, .unavailable)
        }
        XCTAssertEqual(apple.completedEligibility, [false])
        XCTAssertEqual(local.completedEligibility, [true])

        await apple.waitForStartCancellation()
        apple.releaseBlockedStart()
        _ = try? await consumer.value
    }

    private var manifest: SenseVoiceModelManifest {
        SenseVoiceModelManifest(modelURL: URL(string: "https://example.invalid/model")!, tokensURL: URL(string: "https://example.invalid/tokens")!, modelSHA256: TestFileSystem.modelHash, tokensSHA256: TestFileSystem.tokensHash)
    }
}

private struct TestRuntime: SherpaOnnxSenseVoiceRuntime {
    func load(modelURL: URL, tokensURL: URL) async throws {}
    func transcribe(pcm16: [Float], sampleRate: Int) async throws -> String { "ok" }
}

private struct LeakyPrepareEngine: SenseVoiceEngine {
    let message: String
    func prepare() async throws {
        throw NSError(domain: "LeakyPrepareEngine", code: 42, userInfo: [NSLocalizedDescriptionKey: message])
    }
    func transcribe(pcm16: [Float], sampleRate: Double) async throws -> String { _ = (pcm16, sampleRate); return "unused" }
}

private struct HTTPStatusDownloadTransport: SenseVoiceModelDownloadTransport {
    let fileURL: URL
    let statusCode: Int
    func download(from source: URL, using session: URLSession) async throws -> (URL, URLResponse) {
        let response = HTTPURLResponse(url: source, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (fileURL, response)
    }
}

private struct StaticFileDownloadTransport: SenseVoiceModelDownloadTransport {
    let fileURL: URL
    func download(from url: URL, using session: URLSession) async throws -> (URL, URLResponse) {
        _ = session
        return (fileURL, URLResponse(url: url, mimeType: nil, expectedContentLength: 4, textEncodingName: nil))
    }
}

private final class CountingRuntime: SherpaOnnxSenseVoiceRuntime, @unchecked Sendable {
    private let count = Mutex(0)
    var loadCount: Int { count.withLock { $0 } }
    func load(modelURL: URL, tokensURL: URL) async throws { count.withLock { $0 += 1 } }
    func transcribe(pcm16: [Float], sampleRate: Int) async throws -> String { "ok" }
}

private final class RetryRuntime: SherpaOnnxSenseVoiceRuntime, @unchecked Sendable {
    private struct Failure: Error {}
    private let count = Mutex(0)
    private let joinCount = Mutex(0)
    private let joinSignal: AsyncStream<Void>.Continuation
    private let joinStream: AsyncStream<Void>
    private let signals: [(AsyncStream<Void>.Continuation, AsyncStream<Void>)]
    private let continuations = Mutex<[CheckedContinuation<Void, Error>?]>([nil, nil])

    init() {
        signals = (0..<2).map { _ in
            let pair = AsyncStream<Void>.makeStream()
            return (pair.continuation, pair.stream)
        }
        let join = AsyncStream<Void>.makeStream()
        joinSignal = join.continuation
        joinStream = join.stream
    }

    var loadCount: Int { count.withLock { $0 } }

    func recordExistingLoadObservation() {
        let joined = joinCount.withLock { count in
            count += 1
            return count == 1
        }
        if joined { joinSignal.yield(()) }
    }

    func load(modelURL: URL, tokensURL: URL) async throws {
        let index = count.withLock { value -> Int in defer { value += 1 }; return value }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            continuations.withLock { $0[index] = continuation }
            signals[index].0.yield(())
        }
    }

    func waitForFirstLoad() async { await wait(for: 0) }
    func waitForSecondLoad() async {
        var iterator = joinStream.makeAsyncIterator()
        _ = await iterator.next()
    }
    func waitForRetryLoad() async { await wait(for: 1) }
    func failFirstLoad() { resume(index: 0, error: Failure()) }
    func releaseRetryLoad() { resume(index: 1) }

    private func wait(for index: Int) async {
        var iterator = signals[index].1.makeAsyncIterator()
        _ = await iterator.next()
    }

    private func resume(index: Int, error: Error? = nil) {
        let continuation = continuations.withLock { values in
            defer { values[index] = nil }
            return values[index]
        }
        if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume() }
    }

    func transcribe(pcm16: [Float], sampleRate: Int) async throws -> String { "ok" }
}

private final class CancellationRuntime: SherpaOnnxSenseVoiceRuntime, @unchecked Sendable {
    private let count = Mutex(0)
    private let loadSignal: AsyncStream<Void>.Continuation
    private let loadStream: AsyncStream<Void>
    private let secondarySignal: AsyncStream<Void>.Continuation
    private let secondaryStream: AsyncStream<Void>
    private let release: Mutex<CheckedContinuation<Void, Never>?>

    init() {
        let pair = AsyncStream<Void>.makeStream()
        loadSignal = pair.continuation
        loadStream = pair.stream
        let secondary = AsyncStream<Void>.makeStream()
        secondarySignal = secondary.continuation
        secondaryStream = secondary.stream
        release = Mutex(nil)
    }

    var loadCount: Int { count.withLock { $0 } }

    func load(modelURL: URL, tokensURL: URL) async throws {
        count.withLock { $0 += 1 }
        await withCheckedContinuation { continuation in
            release.withLock { $0 = continuation }
            loadSignal.yield(())
        }
    }

    func waitForLoad() async {
        var iterator = loadStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func recordSecondaryJoin() { secondarySignal.yield(()) }

    func waitForSecondaryJoin() async {
        var iterator = secondaryStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func releaseLoad() {
        let continuation = release.withLock { value in
            defer { value = nil }
            return value
        }
        continuation?.resume()
    }

    func transcribe(pcm16: [Float], sampleRate: Int) async throws -> String { "ok" }
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class ManifestDownloader: SenseVoiceModelDownloading, @unchecked Sendable {
    private let files: [String: Data]
    init(files: [String: Data]) { self.files = files }
    func download(from source: URL, to destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        guard let data = files[source.absoluteString] else { throw SenseVoiceModelStoreError.unavailable }
        try data.write(to: destination, options: .atomic)
        progress(Int64(data.count), Int64(data.count))
    }
}

private final class SignedQueryFailingURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost,
                            userInfo: ["failingURL": request.url as Any])
        client?.urlProtocol(self, didFailWithError: error)
    }
    override func stopLoading() {}
}

private final class CancelledURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)) }
    override func stopLoading() {}
}

private struct CancellationErrorTransport: SenseVoiceModelDownloadTransport {
    func download(from source: URL, using session: URLSession) async throws -> (URL, URLResponse) {
        throw CancellationError()
    }
}

private final class CancellationErrorURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: CancellationError()) }
    override func stopLoading() {}
}

private struct ThrowingDownloader: SenseVoiceModelDownloading {
    let error: Error
    func download(from source: URL, to destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        throw error
    }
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

private final class MutatingFileSystem: SenseVoiceFileSystem, @unchecked Sendable {
    private var hashCalls = 0
    func fileExists(at url: URL) -> Bool { true }
    func createDirectory(at url: URL) throws {}
    func removeItem(at url: URL) throws {}
    func subdirectories(at url: URL) -> [URL] { [] }
    func atomicallyInstallImmutable(model: URL, tokens: URL, in directory: URL, modelFileName: String, tokensFileName: String,
                                     modelSHA256: String, tokensSHA256: String) throws -> URL {
        directory.appendingPathComponent("generation-mutating")
    }
    func sha256(of url: URL) throws -> String {
        hashCalls += 1
        if hashCalls == 3 { return String(repeating: "c", count: 64) }
        return url.lastPathComponent.contains("tokens")
            ? SenseVoiceTestsTokensHash.value
            : SenseVoiceTestsModelHash.value
    }
}

private enum SenseVoiceTestsModelHash {
    static let value = String(repeating: "a", count: 64)
}

private enum SenseVoiceTestsTokensHash {
    static let value = String(repeating: "b", count: 64)
}

private final class TestFileSystem: SenseVoiceFileSystem, @unchecked Sendable {
    static let modelHash = String(repeating: "a", count: 64)
    static let tokensHash = String(repeating: "b", count: 64)
    private let expectedModelHash: String
    private var installed = false
    private var installedDirectory: URL?
    init(modelHash: String = String(repeating: "a", count: 64)) {
        expectedModelHash = modelHash
        installedDirectory = nil
    }
    func fileExists(at url: URL) -> Bool { installed }
    func createDirectory(at url: URL) throws {}
    func removeItem(at url: URL) throws { installed = false }
    func subdirectories(at url: URL) -> [URL] { installedDirectory.map { [$0] } ?? [] }
    func atomicallyInstallImmutable(model: URL, tokens: URL, in directory: URL, modelFileName: String, tokensFileName: String,
                                     modelSHA256: String, tokensSHA256: String) throws -> URL {
        let generation = directory.appendingPathComponent("generation-test")
        installedDirectory = generation
        installed = true
        return generation
    }
    func write(_ data: Data, to url: URL) { }
    func sha256(of url: URL) throws -> String {
        url.pathExtension == "onnx" ? expectedModelHash : Self.tokensHash
    }
}
