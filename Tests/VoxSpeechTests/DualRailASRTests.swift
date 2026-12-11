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
        XCTAssertNotEqual(volc.audioFrame(Data([1])).binaryData, Data([1]))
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

    private struct FailingAttempt: RealtimeASRAttempt {
        func start(language: String) async throws { throw RealtimeTranscriptionError.connectionFailed }
        func send(_ pcm: Data) async throws {}
        func finish() async throws -> String { throw RealtimeTranscriptionError.connectionFailed }
        func cancel() async {}
    }
}

private extension RealtimeWireFrame {
    var isText: Bool { if case .text = self { return true }; return false }
    var binaryData: Data? { if case .binary(let data) = self { return data }; return nil }
}
