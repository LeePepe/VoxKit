import Foundation
import Synchronization
import VoxSpeech
import VoxCore
import XCTest
@testable import VoxSpeechWhisperKit

final class WhisperKitTranscriberBehaviorTests: XCTestCase {
    func testProviderTypeIsWhisper() {
        let sut = AsyncTestCoordinator.wrap(WhisperKitTranscriber(
            config: LocalWhisperKitConfig(preloadOnStart: false),
            logger: NoopVoxLogger(),
            recorder: MicrophoneRecorder(logger: NoopVoxLogger(), storageLocations: testStorageLocations),
            telemetry: NoopVoxTelemetry(),
            engineFactory: { _, _ in FakeLocalWhisperEngine() }
        ))
        XCTAssertEqual(sut.core.providerKind, .whisper)
    }

    func testStartThenStopChangesState() async throws {
        let sut = AsyncTestCoordinator.wrap(WhisperKitTranscriber(
            config: .default,
            logger: NoopVoxLogger(),
            recorder: MicrophoneRecorder(logger: NoopVoxLogger(), storageLocations: testStorageLocations),
            telemetry: NoopVoxTelemetry(),
            permissionRequester: { true },
            hasPermissionProvider: { true },
            engineFactory: { _, _ in FakeLocalWhisperEngine() },
            autoPreload: true
        ))

        try await sut.start(language: Locale(identifier: "zh-Hans"))
        XCTAssertTrue(sut.isTranscribing)

        await sut.stop()
        XCTAssertFalse(sut.isTranscribing)
    }

    func testStopKeepsBestPartialWhenLaterUpdateRegressesToShorterText() async throws {
        let engine = ScriptedLocalWhisperEngine()
        let sut = AsyncTestCoordinator.wrap(WhisperKitTranscriber(
            config: LocalWhisperKitConfig(preloadOnStart: false),
            logger: NoopVoxLogger(),
            recorder: MicrophoneRecorder(logger: NoopVoxLogger(), storageLocations: testStorageLocations),
            telemetry: NoopVoxTelemetry(),
            permissionRequester: { true },
            hasPermissionProvider: { true },
            engineFactory: { _, _ in engine },
            autoPreload: false
        ))

        let finalTexts = Mutex<[String]>([])
        let cancellable = sut.observeFinals({ result in finalTexts.withLock { $0.append(result.text) } }
        )
        defer { cancellable.cancel() }

        try await sut.start(language: Locale(identifier: "zh-Hans"))
        await engine.emitPartial("这个模型不错但是加载时间太久了有没有什么不错的")
        await engine.emitPartial("这个模型不错")
        await sut.stop()

        await assertEventually { finalTexts.withLock { $0.last } == "这个模型不错但是加载时间太久了有没有什么不错的" }
        XCTAssertEqual(finalTexts.withLock { $0.last }, "这个模型不错但是加载时间太久了有没有什么不错的")
    }

    func testLiveResultStripsWaitingForSpeechPlaceholder() async throws {
        let engine = ScriptedLocalWhisperEngine()
        let sut = AsyncTestCoordinator.wrap(WhisperKitTranscriber(
            config: LocalWhisperKitConfig(preloadOnStart: false),
            logger: NoopVoxLogger(),
            recorder: MicrophoneRecorder(logger: NoopVoxLogger(), storageLocations: testStorageLocations),
            telemetry: NoopVoxTelemetry(),
            permissionRequester: { true },
            hasPermissionProvider: { true },
            engineFactory: { _, _ in engine },
            autoPreload: false
        ))

        let liveTexts = Mutex<[String]>([])
        let cancellable = sut.observePartials({ result in liveTexts.withLock { $0.append(result.text) } }
        )
        defer { cancellable.cancel() }

        try await sut.start(language: Locale(identifier: "zh-Hans"))
        await engine.emitPartial("这个模型不错 Waiting for speech...")

        await assertEventually { liveTexts.withLock { $0.last } == "这个模型不错" }
        XCTAssertEqual(liveTexts.withLock { $0.last }, "这个模型不错")
    }

    func testLivePartialAcceptsLocalConvergenceCorrectionToShorterText() async throws {
        let engine = ScriptedLocalWhisperEngine()
        let sut = AsyncTestCoordinator.wrap(WhisperKitTranscriber(
            config: LocalWhisperKitConfig(preloadOnStart: false),
            logger: NoopVoxLogger(),
            recorder: MicrophoneRecorder(logger: NoopVoxLogger(), storageLocations: testStorageLocations),
            telemetry: NoopVoxTelemetry(),
            permissionRequester: { true },
            hasPermissionProvider: { true },
            engineFactory: { _, _ in engine },
            autoPreload: false
        ))

        let liveTexts = Mutex<[String]>([])
        let finalTexts = Mutex<[String]>([])
        let partialSub = sut.observePartials({ result in liveTexts.withLock { $0.append(result.text) } })
        let finalSub = sut.observeFinals({ result in finalTexts.withLock { $0.append(result.text) } })
        defer {
            partialSub.cancel()
            finalSub.cancel()
        }

        try await sut.start(language: Locale(identifier: "zh-Hans"))
        await engine.emitPartial("今天今天天气真好")
        await assertEventually { liveTexts.withLock { $0.last } == "今天今天天气真好" }

        await engine.emitPartial("今天天气真好")
        await assertEventually { liveTexts.withLock { $0.last } == "今天天气真好" }

        await engine.emitPartial("我们今天今天下午开会讨论一下方案")
        await assertEventually { liveTexts.withLock { $0.last } == "我们今天今天下午开会讨论一下方案" }

        await engine.emitPartial("我们今天下午开会讨论一下方案")
        await assertEventually { liveTexts.withLock { $0.last } == "我们今天下午开会讨论一下方案" }

        await sut.stop()
        await assertEventually { finalTexts.withLock { $0.last } == "我们今天下午开会讨论一下方案" }
        XCTAssertEqual(finalTexts.withLock { $0.last }, "我们今天下午开会讨论一下方案")
    }

    func testLivePartialRejectsCliffTruncationOnLongHypothesis() async throws {
        let engine = ScriptedLocalWhisperEngine()
        let sut = AsyncTestCoordinator.wrap(WhisperKitTranscriber(
            config: LocalWhisperKitConfig(preloadOnStart: false),
            logger: NoopVoxLogger(),
            recorder: MicrophoneRecorder(logger: NoopVoxLogger(), storageLocations: testStorageLocations),
            telemetry: NoopVoxTelemetry(),
            permissionRequester: { true },
            hasPermissionProvider: { true },
            engineFactory: { _, _ in engine },
            autoPreload: false
        ))

        let liveTexts = Mutex<[String]>([])
        let finalTexts = Mutex<[String]>([])
        let partialSub = sut.observePartials({ result in liveTexts.withLock { $0.append(result.text) } })
        let finalSub = sut.observeFinals({ result in finalTexts.withLock { $0.append(result.text) } })
        defer {
            partialSub.cancel()
            finalSub.cancel()
        }

        try await sut.start(language: Locale(identifier: "zh-Hans"))
        // 12 chars (>= 12 threshold): 6 chars is >= 12 / 2 (accepted), 5 chars is < 12 / 2 (rejected)
        await engine.emitPartial("一二三四五六七八九十甲乙")
        await assertEventually { liveTexts.withLock { $0.last } == "一二三四五六七八九十甲乙" }

        await engine.emitPartial("一二三四五")
        await sut.stop()

        await assertEventually { finalTexts.withLock { $0.last } == "一二三四五六七八九十甲乙" }
        XCTAssertEqual(finalTexts.withLock { $0.last }, "一二三四五六七八九十甲乙")
        XCTAssertFalse(liveTexts.withLock { $0.contains("一二三四五") })
    }

    func testAutoDetectLanguagePassesNilLanguageCodeToStreamingAndAccumulatedDecode() async throws {
        let engine = LanguageCapturingWhisperEngine()
        let sut = AsyncTestCoordinator.wrap(WhisperKitTranscriber(
            config: LocalWhisperKitConfig(preloadOnStart: false, autoDetectLanguage: true),
            logger: NoopVoxLogger(),
            recorder: MicrophoneRecorder(logger: NoopVoxLogger(), storageLocations: testStorageLocations),
            telemetry: NoopVoxTelemetry(),
            permissionRequester: { true },
            hasPermissionProvider: { true },
            engineFactory: { _, _ in engine },
            autoPreload: false
        ))

        try await sut.start(language: Locale(identifier: "zh-Hans"))
        await sut.stop()

        XCTAssertEqual(engine.capturedStartLanguages, [nil])
        XCTAssertEqual(engine.capturedAccumulatedLanguages, [nil])
    }
}

private final class LanguageCapturingWhisperEngine: LocalWhisperEngine {
    private let state = Mutex<(start: [String?], accumulated: [String?])>(([], []))
    var capturedStartLanguages: [String?] { state.withLock { $0.start } }
    var capturedAccumulatedLanguages: [String?] { state.withLock { $0.accumulated } }

    func prepare(onProgress: (@Sendable (Double) -> Void)?) async throws {}

    func startStreaming(
        languageCode: String?,
        onPartial: @escaping @Sendable (String) -> Void,
        onAudioLevel: @escaping @Sendable (Float) -> Void
    ) async throws {
        state.withLock { $0.start.append(languageCode) }
    }

    func stopStreaming() async {}
    func pauseStreaming() async {}
    func resumeStreaming() async {}

    func transcribeAccumulatedAudio(languageCode: String?) async throws -> String? {
        state.withLock { $0.accumulated.append(languageCode) }
        return "auto-detect result"
    }

    func transcribeAudioFile(atPath path: String, languageCode: String?) async throws -> String? { nil }
}

private final class FakeLocalWhisperEngine: LocalWhisperEngine {
    func prepare(onProgress: (@Sendable (Double) -> Void)?) async throws {
        _ = onProgress
    }

    func startStreaming(
        languageCode: String?,
        onPartial: @escaping @Sendable (String) -> Void,
        onAudioLevel: @escaping @Sendable (Float) -> Void
    ) async throws {
        _ = languageCode
        onAudioLevel(0.2)
    }

    func stopStreaming() async {}
    func pauseStreaming() async {}
    func resumeStreaming() async {}
    func transcribeAccumulatedAudio(languageCode: String?) async throws -> String? { nil }
    func transcribeAudioFile(atPath path: String, languageCode: String?) async throws -> String? { nil }
}

private final class ScriptedLocalWhisperEngine: LocalWhisperEngine {
    private actor State {
        var onPartial: (@Sendable (String) -> Void)?
        var onAudioLevel: (@Sendable (Float) -> Void)?

        func setCallbacks(
            onPartial: @escaping @Sendable (String) -> Void,
            onAudioLevel: @escaping @Sendable (Float) -> Void
        ) {
            self.onPartial = onPartial
            self.onAudioLevel = onAudioLevel
        }

        func emitPartial(_ text: String) {
            onPartial?(text)
        }
    }

    private let state = State()

    func prepare(onProgress: (@Sendable (Double) -> Void)?) async throws {
        onProgress?(1.0)
    }

    func startStreaming(
        languageCode: String?,
        onPartial: @escaping @Sendable (String) -> Void,
        onAudioLevel: @escaping @Sendable (Float) -> Void
    ) async throws {
        _ = languageCode
        await state.setCallbacks(onPartial: onPartial, onAudioLevel: onAudioLevel)
        onAudioLevel(0.2)
    }

    func stopStreaming() async {}
    func pauseStreaming() async {}
    func resumeStreaming() async {}
    func transcribeAccumulatedAudio(languageCode: String?) async throws -> String? { nil }
    func transcribeAudioFile(atPath path: String, languageCode: String?) async throws -> String? { nil }

    func emitPartial(_ text: String) async {
        await state.emitPartial(text)
    }
}
