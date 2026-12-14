import Synchronization
import VoxCore
import VoxSpeech
import VoxWorkflow
import VoxWorkflowSenseVoice
import XCTest

final class SenseVoiceWorkflowTests: XCTestCase {
    func testWorkflowPresetExecutesWithInjectedFactory() async throws {
        let calls = SenseWorkflowCalls()
        let registry = NodeRegistry()
        _ = WorkflowSenseVoice.registerNodes(in: registry)
        let factory = SenseWorkflowFactory(source: SenseWorkflowSource(calls: calls))
        let runtime = WorkflowRuntime(registry: registry, configuration: WorkflowExecutionConfiguration(providers: [:], speechFactories: [.speechSenseVoiceLocal: factory]))
        let events = try await runtime.execute(Preset.hybridSenseVoice.speech)
        XCTAssertTrue(events.contains { if case .final(let result) = $0 { result.text == "sensevoice" } else { false } })
        XCTAssertEqual(calls.values, ["sensevoice"])
    }

    func testWorkflowPresetFailsWithoutSenseVoiceFactory() async throws {
        let registry = NodeRegistry()
        _ = WorkflowSenseVoice.registerNodes(in: registry)
        let runtime = WorkflowRuntime(registry: registry, configuration: WorkflowExecutionConfiguration(providers: [:]))
        do {
            _ = try await runtime.execute(Preset.hybridSenseVoice.speech)
            XCTFail("Expected missing SenseVoice factory failure")
        } catch { XCTAssertTrue(error is WorkflowRuntimeError) }
    }

    func testWorkflowPresetRegistersSenseVoiceKind() {
        XCTAssertEqual(NodeKindID.speechSenseVoiceLocal.rawValue, "speech.sensevoice.local")
        let registry = NodeRegistry(registerBuiltIns: false)
        let label = WorkflowSenseVoice.registerNodes(in: registry)
        XCTAssertEqual(label, .custom(index: 0))
        XCTAssertNotNil(registry.signature(for: .speechSenseVoiceLocal))
    }
}

private final class SenseWorkflowCalls: Sendable {
    private let valuesStorage = Mutex<[String]>([])
    func append(_ value: String) { valuesStorage.withLock { $0.append(value) } }
    var values: [String] { valuesStorage.withLock { $0 } }
}

private struct SenseWorkflowFactory: SpeechSessionFactory {
    let source: SenseWorkflowSource
    func makeSource() async throws -> any SpeechSessionSource { source }
}

private final class SenseWorkflowSource: SpeechSessionSource, Sendable {
    let calls: SenseWorkflowCalls
    init(calls: SenseWorkflowCalls) { self.calls = calls }
    var providerKind: ASRProviderType { .custom }
    var supportedLanguages: [Locale] { [] }
    var isActive: Bool { false }
    var hasMicrophonePermission: Bool { true }
    var hasSpeechPermission: Bool { true }
    func requestMicrophonePermission() async -> Bool { true }
    func requestSpeechPermission() async -> Bool { true }
    func captureStates() -> AsyncStream<AudioCaptureState> { AsyncStream { $0.finish() } }
    func audioLevels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
    func startSession(language: Locale) async throws -> any SpeechSession {
        calls.append("sensevoice")
        return SenseWorkflowSession()
    }
}

private struct SenseWorkflowSession: SpeechSession {
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.final(.init(text: "sensevoice", type: .final)))
            continuation.finish()
        }
    }
    func pause() async {}
    func resume() async {}
    func stop() async {}
    func cancel() async {}
}
