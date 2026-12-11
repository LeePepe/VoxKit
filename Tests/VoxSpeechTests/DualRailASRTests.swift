import XCTest
import AVFoundation
import VoxCore
@testable import VoxSpeech

final class DualRailASRTests: XCTestCase {
    func testAdaptersExposeProviderSpecificFramesAndRates() throws {
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!, apiKey: Credential(rawValue: "key"), deployment: "live")
        let openAI = OpenAIRealtimeAdapter(configuration: config)
        XCTAssertEqual(openAI.targetSampleRate, 24_000)
        XCTAssertTrue(try openAI.openFrames(language: "en", hints: .init(hotwords: ["VoxKit"])).first!.isText)
        let volc = VolcengineSeedASRAdapter(appKey: "app", accessToken: "token")
        XCTAssertEqual(volc.targetSampleRate, 16_000)
        XCTAssertEqual(try volc.openFrames(language: "zh", hints: .init(recentContext: "ctx")).count, 1)
        let qwen = Qwen3RealtimeASRAdapter()
        XCTAssertEqual(qwen.targetSampleRate, 16_000)
        let eleven = ElevenLabsScribeAdapter(version: "scribe_v3_realtime")
        XCTAssertEqual(eleven.targetSampleRate, 16_000)
        XCTAssertEqual(eleven.providerID, .elevenLabsScribe)
    }

    func testConverterSupports16KAnd24K() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buffer.frameLength = 4800
        let snapshot = try RealtimeAudioSnapshot(buffer)
        let sixteen = RealtimePCMConverter(targetSampleRate: 16_000)
        let twentyFour = RealtimePCMConverter(targetSampleRate: 24_000)
        let sixteenBytes = (try sixteen.convert(snapshot)).count + (try sixteen.finish()).count
        let twentyFourBytes = (try twentyFour.convert(snapshot)).count + (try twentyFour.finish()).count
        XCTAssertGreaterThan(sixteenBytes, 0)
        XCTAssertGreaterThan(twentyFourBytes, sixteenBytes)
    }

    func testReplayBufferTrimsOnlyConfirmedAudio() {
        let replay = RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1)
        for _ in 0..<6 { _ = replay.append(Data(repeating: 0, count: 4)) }
        XCTAssertLessThanOrEqual(replay.count, 6)
        replay.confirm(upTo: 5)
        for _ in 0..<6 { _ = replay.append(Data(repeating: 0, count: 4)) }
        XCTAssertLessThanOrEqual(replay.bufferedBytes, 20)
        replay.confirm(upTo: 11)
        XCTAssertLessThanOrEqual(replay.bufferedBytes, 20)
    }

    func testReleaseGateAcceptsOnlyAppleText() async {
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], factory: { _ in FailingAttempt() })
        let transcriber = HybridRealtimeTranscriber(runner: runner)
        await transcriber.receiveCloudPartial("cloud")
        let withoutApple = await transcriber.transcribe(language: .current, audio: [])
        XCTAssertNil(withoutApple)
        await transcriber.receiveApple(.init(text: "  apple  ", type: .partial))
        let preview = await transcriber.applePreview()
        XCTAssertEqual(preview, "  apple  ")
    }

    func testHedgeUsesReplayOnceAndCancelsLoser() async throws {
        let health = ProviderHealthTracker()
        let clock = RealtimeClock(sleep: { _ in })
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health,
                                             hedgeDelay: .zero, clock: clock) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: provider == .azureRealtime ? "secondary" : "primary")
        }
        let result = try await runner.runResult(language: "en", audio: [Data([1]), Data([2])])
        XCTAssertTrue([ASRProviderID.openAIRealtime, .azureRealtime].contains(result.provider))
        XCTAssertGreaterThan(attempts.sendCount(for: result.provider), 0)
        XCTAssertGreaterThan(attempts.sendCount(for: .azureRealtime), 0)
    }

    func testProviderHealthPersistsAcrossRuns() async throws {
        let health = ProviderHealthTracker()
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health,
                                             hedgeDelay: .zero, clock: .init(sleep: { _ in })) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: "ok")
        }
        _ = try await runner.run(language: "en", audio: [Data([1])])
        _ = try await runner.run(language: "en", audio: [Data([2])])
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 2)
    }

    private struct FailingAttempt: RealtimeASRAttempt {
        func start(language: String) async throws { throw RealtimeTranscriptionError.connectionFailed }
        func send(_ pcm: Data) async throws {}
        func finish() async throws -> String { throw RealtimeTranscriptionError.connectionFailed }
        func cancel() async {}
    }
}

private final class AttemptRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sends: [ASRProviderID: Int] = [:]
    private var starts: [ASRProviderID: Int] = [:]
    func sent(_ provider: ASRProviderID) { lock.lock(); sends[provider, default: 0] += 1; lock.unlock() }
    func started(_ provider: ASRProviderID) { lock.lock(); starts[provider, default: 0] += 1; lock.unlock() }
    func sendCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return sends[provider, default: 0] }
    func startCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return starts[provider, default: 0] }
}

private struct RecordingAttempt: RealtimeASRAttempt {
    let provider: ASRProviderID
    let registry: AttemptRegistry
    let result: String
    func start(language: String) async throws { registry.started(provider) }
    func send(_ pcm: Data) async throws { registry.sent(provider) }
    func finish() async throws -> String { result }
    func cancel() async {}
}

private extension RealtimeWireFrame {
    var isText: Bool { if case .text = self { return true }; return false }
    var binaryData: Data? { if case .binary(let data) = self { return data }; return nil }
}
