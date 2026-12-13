import Foundation
import XCTest
import VoxCore
@testable import VoxSpeech

final class DualRailReliabilityTests: XCTestCase {
    func testIndependentAttemptCursorsDoNotAdvanceTogether() async throws {
        let replay = RingAudioReplayBuffer()
        let rotation = RotatingRealtimeSession(replay: replay)
        await rotation.begin(language: "en")
        let primary = TestAttempt()
        try await rotation.attach(language: "en", attempt: primary, alreadyStarted: true, consumer: ASRProviderID.openAIRealtime.rawValue)
        let sequence = await rotation.append(Data([1, 2]))
        let primaryAck = await rotation.acknowledge(upTo: sequence, consumer: ASRProviderID.openAIRealtime.rawValue)
        let backupAck = await rotation.acknowledge(upTo: sequence, consumer: ASRProviderID.azureRealtime.rawValue)
        XCTAssertTrue(primaryAck)
        XCTAssertTrue(backupAck)
        XCTAssertEqual(replay.replay(consumer: "new-attempt").map(\.sequence), [sequence])
    }

    func testDisabledStallDetectionAllowsFinishOnlyStreaming() async {
        let date = Date(timeIntervalSince1970: 100)
        let rotation = RotatingRealtimeSession(clock: RealtimeClock(now: { date }, sleep: { _ in }), stallTimeout: .seconds(4), maximumReconnects: 0)
        await rotation.begin(language: "en", stallDetectionEnabled: false)
        let stalled = await rotation.isStalled()
        XCTAssertFalse(stalled)
    }

    private struct TestAttempt: RealtimeASRAttempt {
        func start(language: String) async throws {}
        func send(_ pcm: Data) async throws {}
        func send(_ pcm: Data, sequence: UInt64) async throws {}
        func finish() async throws -> String { "ok" }
        func cancel() async {}
    }
}
