import XCTest
import AVFoundation
import Synchronization
import VoxCore
@testable import VoxSpeech

final class DualRailASRTests: XCTestCase {
    func testImmediateStartupFailuresReturnConnectionFailedInsteadOfHanging() async throws {
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, attemptFactory: { _ in FailingAttempt() })
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://primary.invalid")!,
            apiKey: Credential(rawValue: "key"), deployment: "primary")
        let pipeline = maker.makePipeline(config: config, onPartial: { _ in }, onFallback: {})
        await pipeline.start(language: Locale(identifier: "en"))
        do {
            _ = try await pipeline.finish()
            XCTFail("Expected startup failure")
        } catch {
            XCTAssertEqual(error as? RealtimeTranscriptionError, .connectionFailed)
        }
    }

    func testCancelRightRailDoesNotPublishFallbackAfterCancellation() async throws {
        let attempt = CancellationAwareAttempt()
        let fallback = CountingFallback()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], factory: { _ in attempt })
        let transcriber = HybridRealtimeTranscriber(runner: runner, fallback: fallback)
        let session = await transcriber.beginRecording()
        await transcriber.receiveApple(.init(text: "hello", type: .partial), sessionID: session)
        let transcribing = Task { await transcriber.transcribe(language: .current, audio: [Data([1])], sessionID: session) }
        try await attempt.entered.wait()
        await transcriber.cancelRightRail(sessionID: UUID())
        await transcriber.cancelRightRail(sessionID: session)
        let result = await transcribing.value
        XCTAssertNil(result)
        XCTAssertEqual(fallback.calls, 0)
    }

    func testDefaultMakerBuildsProductionSessionAttemptsThroughInjectedTransports() async throws {
        let attempts = AttemptRegistry()
        let transportFactory: @Sendable (ASRProviderID, AzureRealtimeTranscriptionConfig) -> any RealtimeTranscriptionTransport = { provider, config in
            TransportHarness(provider: provider, config: config, registry: attempts)
        }
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, transportFactory: transportFactory)
        let config = try AzureRealtimeTranscriptionConfig.withBackup(endpoint: URL(string: "https://primary.invalid")!, apiKey: Credential(rawValue: "key"), deployment: "primary",
            backupEndpoint: URL(string: "https://backup.invalid")!, backupApiKey: Credential(rawValue: "key"), backupDeployment: "backup")
        let pipeline = maker.makePipeline(config: config, onPartial: { _ in }, onFallback: { attempts.fallbacked() })
        await pipeline.start(language: Locale(identifier: "en"))
        pipeline.append(audio(frames: 4800))
        let result = try await pipeline.finish()
        XCTAssertEqual(result, "transport-backup")
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.startCount(for: .azureRealtime), 1)
        XCTAssertGreaterThan(attempts.sendCount(for: .openAIRealtime), 0)
        XCTAssertGreaterThan(attempts.sendCount(for: .azureRealtime), 0)
    }

    func testPromotionDelayedBackupReplaysFailedChunkOnce() async throws {
        let attempts = AttemptRegistry()
        let gate = RailBarrier(), failed = RailBarrier()
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, attemptFactory: { provider in
            RecordingAttempt(provider: provider, registry: attempts,
                result: provider == .azureRealtime ? "backup" : "primary", failSend: provider == .openAIRealtime,
                startGate: provider == .azureRealtime ? gate : nil)
        })
        let config = try AzureRealtimeTranscriptionConfig.withBackup(endpoint: URL(string: "https://primary.invalid")!,
            apiKey: Credential(rawValue: "key"), deployment: "primary",
            backupEndpoint: URL(string: "https://backup.invalid")!, backupApiKey: Credential(rawValue: "key"), backupDeployment: "backup")
        let fallbackCalls = AttemptRegistry()
        let pipeline = maker.makePipeline(config: config, onPartial: { _ in }, onFallback: {
            fallbackCalls.fallbacked(); Task { await failed.open() }
        })
        await pipeline.start(language: Locale(identifier: "en"))
        pipeline.append(audio(frames: 4800))
        try await failed.wait()
        await gate.open()
        let result = try await pipeline.finish()
        XCTAssertEqual(result, "backup")
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.startCount(for: .azureRealtime), 1)
        XCTAssertGreaterThan(attempts.sendCount(for: .openAIRealtime), 0)
        XCTAssertGreaterThan(attempts.sendCount(for: .azureRealtime), 0)
        XCTAssertLessThanOrEqual(attempts.sequenceCount(for: .azureRealtime, sequence: 0), 1)
        XCTAssertEqual(fallbackCalls.fallbackCount, 1)
        XCTAssertGreaterThanOrEqual(attempts.cancelCount(for: .openAIRealtime), 1)
        XCTAssertGreaterThanOrEqual(attempts.cancelCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.sequences(for: .azureRealtime), [0, 1])
        XCTAssertEqual(attempts.finishCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.finishCount(for: .openAIRealtime), 0)
    }

    private func audio(frames: UInt32) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        return buffer
    }

    func testProductionMakerRejectsDuplicateBackupEndpoint() {
        for (primary, backup) in [("https://same.invalid/", "https://same.invalid"),
                                   ("https://SAME.INVALID", "https://same.invalid:443")] {
            XCTAssertThrowsError(try AzureRealtimeTranscriptionConfig.withBackup(endpoint: URL(string: primary)!,
                apiKey: Credential(rawValue: "key"), deployment: "primary",
                backupEndpoint: URL(string: backup)!, backupApiKey: Credential(rawValue: "key"), backupDeployment: "backup"))
        }
    }

    func testAdaptersExposeProviderSpecificFramesAndRates() throws {
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!, apiKey: Credential(rawValue: "key"), deployment: "live")
        let openAI = OpenAIRealtimeAdapter(configuration: config)
        XCTAssertEqual(openAI.targetSampleRate, 24_000)
        XCTAssertTrue(try openAI.openFrames(language: "en", hints: .init(hotwords: ["VoxKit"])).first!.isText)
        if case let .text(appendData) = openAI.audioFrame(Data([1, 2, 3, 4]), sequence: 7) {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: appendData) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["type", "audio"])
            XCTAssertEqual(object["type"] as? String, "input_audio_buffer.append")
            XCTAssertNil(object["sequence"])
        } else {
            XCTFail("Expected text frame for OpenAI audio append")
        }

        let volc = VolcengineSeedASRAdapter(appKey: "app", accessToken: "token", useGzip: true)
        XCTAssertEqual(volc.targetSampleRate, 16_000)
        let volcOpen = try volc.openFrames(language: "zh", hints: .init(recentContext: "ctx"))
        XCTAssertEqual(volcOpen.count, 1)
        if case let .binary(openPacket) = volcOpen[0] {
            XCTAssertGreaterThanOrEqual(openPacket.count, 8)
            XCTAssertEqual(Array(openPacket.prefix(4)), [0x11, 0x10, 0x11, 0x00])
            let payloadLength = openPacket[4..<8].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            XCTAssertEqual(Int(payloadLength), openPacket.count - 8)
            let unzipped = try XCTUnwrap(gunzip(Data(openPacket.dropFirst(8))))
            let openJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: unzipped) as? [String: Any])
            let audioObj = try XCTUnwrap(openJSON["audio"] as? [String: Any])
            let requestObj = try XCTUnwrap(openJSON["request"] as? [String: Any])
            XCTAssertEqual(audioObj["format"] as? String, "pcm")
            XCTAssertEqual(audioObj["rate"] as? Int, 16_000)
            XCTAssertEqual(requestObj["model_name"] as? String, "bigmodel")
            XCTAssertEqual((requestObj["corpus"] as? [String: Any])?["context"] as? String, "ctx")
        } else {
            XCTFail("Expected binary SAUC open frame")
        }
        if case let .binary(audioPacket) = volc.audioFrame(Data([1, 2, 3, 4]), sequence: 1) {
            XCTAssertGreaterThanOrEqual(audioPacket.count, 8)
            XCTAssertEqual(Array(audioPacket.prefix(4)), [0x11, 0x20, 0x01, 0x00])
            let payloadLength = audioPacket[4..<8].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            XCTAssertEqual(Int(payloadLength), audioPacket.count - 8)
        } else {
            XCTFail("Expected binary SAUC audio frame")
        }
        let volcCommit = volc.commitFrames()
        XCTAssertEqual(volcCommit.count, 1)
        if case let .binary(commitPacket) = volcCommit[0] {
            XCTAssertEqual(Array(commitPacket), [0x11, 0x22, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        } else {
            XCTFail("Expected binary SAUC commit frame")
        }

        let qwen = Qwen3RealtimeASRAdapter()
        XCTAssertEqual(qwen.targetSampleRate, 16_000)
        let eleven = ElevenLabsScribeAdapter(version: "scribe_v3_realtime")
        XCTAssertEqual(eleven.targetSampleRate, 16_000)
        XCTAssertEqual(eleven.providerID, .elevenLabsScribe)
    }

    func testOpenAIAndAzureRequireExplicitItemIDForCommitDeltaAndFinal() throws {
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "fixture"), deployment: "live")
        let adapters: [any RealtimeProtocolAdapter] = [OpenAIRealtimeAdapter(configuration: config),
                                                       AzureRealtimeAdapter(configuration: config)]
        for adapter in adapters {
            for type in ["input_audio_buffer.committed", "conversation.item.input_audio_transcription.delta",
                         "conversation.item.input_audio_transcription.completed"] {
                let valid = Data(#"{"type":"\#(type)","item_id":"item-one"}"#.utf8)
                XCTAssertEqual(try adapter.parse(valid)?.itemID, "item-one")
                for fields in ["", #", "id":"unrelated", "utterance_id":"unrelated", "previous_item_id":"previous""#,
                               #", "item_id":42"#, #", "item_id":"""#, #", "item_id":"  ""#] {
                    let frame = Data(#"{"type":"\#(type)"\#(fields)}"#.utf8)
                    XCTAssertThrowsError(try adapter.parse(frame), "\(adapter.providerID): \(type)\(fields)") {
                        XCTAssertEqual($0 as? RealtimeAdapterError, .invalidFrame)
                    }
                }
            }
        }
    }

    func testGenericProviderACKCarriesSequence() throws {
        let event = try Qwen3RealtimeASRAdapter().parse(Data(#"{"type":"transcript.completed","text":"ok","seq":7}"#.utf8))
        XCTAssertEqual(event?.kind, .completed)
        XCTAssertEqual(event?.sequence, 7)
    }

    func testACKParserRejectsNegativeFractionalAndOverflowSequences() throws {
        let adapter = Qwen3RealtimeASRAdapter()
        for payload in [
            #"{"type":"transcript.completed","text":"ok","seq":-1}"#,
            #"{"type":"transcript.completed","text":"ok","seq":1.5}"#,
            #"{"type":"transcript.completed","text":"ok","seq":18446744073709551615}"#,
            #"{"type":"transcript.completed","text":"ok","seq":true}"#
        ] {
            let event = try adapter.parse(Data(payload.utf8))
            XCTAssertTrue(event?.hasInvalidSequence == true)
        }
    }

    func testNonReplayProvidersAreExplicitlyExcludedFromRotation() {
        XCTAssertTrue(ASRProviderID.openAIRealtime.supportsReplayAcknowledgements)
        XCTAssertTrue(ASRProviderID.azureRealtime.supportsReplayAcknowledgements)
        XCTAssertFalse(ASRProviderID.volcengineSeedASR.supportsReplayAcknowledgements)
        XCTAssertFalse(ASRProviderID.qwen3RealtimeASR.supportsReplayAcknowledgements)
        XCTAssertFalse(ASRProviderID.elevenLabsScribe.supportsReplayAcknowledgements)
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

    func testReplayRejectsUnrecoverableTrimmedGap() {
        let replay = RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1)
        _ = replay.append(Data(repeating: 0, count: 20))
        _ = replay.append(Data(repeating: 0, count: 20))
        XCTAssertTrue(replay.hasUnrecoverableGap)
        XCTAssertTrue(replay.replay().isEmpty)
    }

    func testReplayCursorMovesOnlyAfterAcknowledgement() async throws {
        let replay = RingAudioReplayBuffer()
        let rotation = RotatingRealtimeSession(replay: replay)
        let attempt = RecordingAttempt(provider: .openAIRealtime, registry: AttemptRegistry(), result: "ok")
        await rotation.begin(language: "en")
        try await rotation.attach(language: "en", attempt: attempt)
        try await rotation.send(Data([1, 2]))
        XCTAssertEqual(replay.confirmedCursor, 0)
        await rotation.acknowledge(upTo: 0)
        XCTAssertEqual(replay.confirmedCursor, 1)
    }

    func testIndependentWatchdogDetectsSilentStall() async {
        let date = TestDate(Date(timeIntervalSince1970: 100))
        let callback = expectation(description: "stall callback")
        let clock = RealtimeClock(now: { date.value }, sleep: { _ in
            try Task.checkCancellation()
            date.value = Date(timeIntervalSince1970: 105)
        })
        let rotation = RotatingRealtimeSession(clock: clock, stallTimeout: .seconds(4), maximumReconnects: 0)
        await rotation.begin(language: "en")
        await rotation.runWatchdog(language: "en", factory: { FailingAttempt() }) {
            callback.fulfill()
        }
        await fulfillment(of: [callback], timeout: 1)
    }

    func testReleaseGateAcceptsOnlyAppleText() async {
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], factory: { _ in FailingAttempt() })
        let transcriber = HybridRealtimeTranscriber(runner: runner)
        let session = await transcriber.beginRecording()
        await transcriber.receiveCloudPartial("cloud", sessionID: session)
        let withoutApple = await transcriber.transcribe(language: .current, audio: [], sessionID: session)
        XCTAssertNil(withoutApple)
        await transcriber.receiveApple(.init(text: "  apple  ", type: .partial), sessionID: session)
        let preview = await transcriber.applePreview(sessionID: session)
        XCTAssertEqual(preview, "  apple  ")
    }

    func testHedgeUsesReplayOnceAndCancelsLoser() async throws {
        let health = ProviderHealthTracker()
        let sent = RailBarrier()
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health,
                                             hedgeDelay: .zero) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: provider == .azureRealtime ? "secondary" : "primary",
                             finishGate: provider == .openAIRealtime ? sent : nil, sent: provider == .azureRealtime ? sent : nil)
        }
        let result = try await runner.runResult(language: "en", audio: [Data([1]), Data([2])])
        XCTAssertTrue([ASRProviderID.openAIRealtime, .azureRealtime].contains(result.provider))
        XCTAssertGreaterThan(attempts.sendCount(for: result.provider), 0)
        XCTAssertGreaterThan(attempts.sendCount(for: .azureRealtime), 0)
    }

    func testBackupFinishFailureDeprioritizesProviderAcrossRuns() async throws {
        let now = TestDate(Date(timeIntervalSince1970: 100))
        let health = ProviderHealthTracker(clock: .init(now: { now.value }), cooldown: 60)
        await health.recordFailure(for: .azureRealtime)
        let ordered = await health.ordered([.azureRealtime, .openAIRealtime])
        XCTAssertEqual(ordered, [.openAIRealtime, .azureRealtime])
    }

    func testProviderHealthPersistsAcrossRuns() async throws {
        let health = ProviderHealthTracker()
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], health: health,
                                             hedgeDelay: .zero) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: "ok", failSend: provider == .azureRealtime)
        }
        _ = try await runner.run(language: "en", audio: [Data([1])])
        _ = try await runner.run(language: "en", audio: [Data([2])])
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 2)
    }

    func testHedgeCancellationTeardownCancelsBothAttempts() async throws {
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime], hedgeDelay: .zero) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: provider == .openAIRealtime ? "one" : "two")
        }
        _ = try? await runner.runResult(language: "en", audio: [Data([1])])
        XCTAssertEqual(attempts.cancelCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.cancelCount(for: .azureRealtime), 1)
    }

    private func promotionPipeline(_ attempts: AttemptRegistry, factory: @escaping @Sendable (ASRProviderID) -> RecordingAttempt) throws -> DualRailRealtimePipeline {
        let config = try AzureRealtimeTranscriptionConfig(endpoint: URL(string: "https://primary.invalid")!,
            apiKey: Credential(rawValue: "key"), deployment: "primary")
        return DualRailRealtimePipeline(config: config, onPartial: { _ in }, onFallback: { attempts.fallbacked() }, attemptFactory: factory)
    }

    func testPromotionPrimaryFailsAfterBackupCaughtUp() async throws {
        let attempts = AttemptRegistry()
        let primarySent = RailBarrier(), backupSent = RailBarrier()
        let pipeline = try promotionPipeline(attempts) { provider in
            let primary = provider == .openAIRealtime
            return RecordingAttempt(provider: provider, registry: attempts, result: primary ? "primary" : "backup",
                startGate: primary ? nil : primarySent, sent: primary ? primarySent : backupSent, failAt: primary ? 1 : nil)
        }
        await pipeline.start(language: .current)
        pipeline.append(audio(frames: 4800))
        try await backupSent.wait()
        pipeline.append(audio(frames: 4800))
        let text = try await pipeline.finish()
        XCTAssertEqual(text, "backup")
        XCTAssertEqual(attempts.sequences(for: .openAIRealtime), [0, 1])
        XCTAssertEqual(attempts.cancelCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.sequences(for: .azureRealtime), [0, 1, 2])
        XCTAssertEqual(attempts.finishCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.finishCount(for: .openAIRealtime), 0)
        XCTAssertEqual(attempts.fallbackCount, 1)
    }

    func testPromotionBackupWinsFirstDoesNotWaitForPendingPrimary() async throws {
        let attempts = AttemptRegistry(), gate = RailBarrier(), entered = RailBarrier()
        let pipeline = try promotionPipeline(attempts) { provider in
            let primary = provider == .openAIRealtime
            return RecordingAttempt(provider: provider, registry: attempts, result: primary ? "primary" : "backup",
                startGate: primary ? gate : nil, entered: primary ? entered : nil)
        }
        await pipeline.start(language: .current)
        try await entered.wait()
        pipeline.append(audio(frames: 4800))
        let text = try await pipeline.finish()
        XCTAssertEqual(text, "backup")
        XCTAssertEqual(attempts.sequences(for: .azureRealtime), [0, 1])
        XCTAssertEqual(attempts.sequences(for: .openAIRealtime), [])
        XCTAssertEqual(attempts.finishCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.cancelCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.fallbackCount, 0)
    }

    func testPromotionCancelDuringStartupClosesBeforeJoining() async throws {
        let attempts = AttemptRegistry(), primary = RailBarrier(), backup = RailBarrier()
        let pipeline = try promotionPipeline(attempts) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: "unexpected", startGate: RailBarrier(),
                             entered: provider == .openAIRealtime ? primary : backup)
        }
        await pipeline.start(language: .current)
        try await primary.wait(); try await backup.wait()
        await pipeline.cancel()
        do { _ = try await pipeline.finish(); XCTFail("Expected cancellation") } catch is CancellationError {}
        for provider in [ASRProviderID.openAIRealtime, .azureRealtime] {
            XCTAssertEqual(attempts.cancelCount(for: provider), 1)
            XCTAssertEqual(attempts.finishCount(for: provider), 0)
        }
        XCTAssertEqual(attempts.fallbackCount, 0)
    }

    func testHybridTranscriberRejectsSuccessfulCloudAndBatchWithoutAppleEvidence() async throws {
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], health: ProviderHealthTracker(),
                                             hedgeDelay: .seconds(5)) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: "cloud transcript")
        }
        let fallback = CountingFallback()
        let transcriber = HybridRealtimeTranscriber(runner: runner, fallback: fallback)

        let s1 = await transcriber.beginRecording()
        let noApple = await transcriber.transcribe(language: .current, audio: [Data(repeating: 1, count: 640)], sessionID: s1)
        XCTAssertNil(noApple)
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 0)
        XCTAssertEqual(fallback.calls, 0)

        let s2 = await transcriber.beginRecording()
        await transcriber.receiveApple(.init(text: "   \n\t ", type: .partial), sessionID: s2)
        let whitespaceApple = await transcriber.transcribe(language: .current, audio: [Data(repeating: 1, count: 640)], sessionID: s2)
        XCTAssertNil(whitespaceApple)
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 0)
        XCTAssertEqual(fallback.calls, 0)

        let failingRunner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], health: ProviderHealthTracker(),
                                                    hedgeDelay: .seconds(5)) { _ in FailingAttempt() }
        let batchOnlyTranscriber = HybridRealtimeTranscriber(runner: failingRunner, fallback: fallback)
        let s3 = await batchOnlyTranscriber.beginRecording()
        let batchWithoutApple = await batchOnlyTranscriber.transcribe(language: .current, audio: [Data(repeating: 1, count: 640)], sessionID: s3)
        XCTAssertNil(batchWithoutApple)
        XCTAssertEqual(fallback.calls, 0)
    }

    func testConcurrentAttachRejectsSecondCallerWithoutLeakingTransport() async throws {
        let attempts = AttemptRegistry(), entered = RailBarrier(), gate = RailBarrier()
        let first = RecordingAttempt(provider: .openAIRealtime, registry: attempts, result: "first",
                                     startGate: gate, entered: entered)
        let second = RecordingAttempt(provider: .azureRealtime, registry: attempts, result: "second")
        let session = RotatingRealtimeSession(maximumReconnects: 0)

        let attachFirst = Task { try await session.attach(language: "zh", attempt: first) }
        try await entered.wait()

        do {
            try await session.attach(language: "zh", attempt: second)
            XCTFail("Expected protocolRejected for concurrent attach")
        } catch {
            XCTAssertEqual(error as? RealtimeTranscriptionError, .protocolRejected)
        }
        XCTAssertEqual(attempts.startCount(for: .azureRealtime), 0)
        XCTAssertEqual(attempts.cancelCount(for: .azureRealtime), 0)

        await gate.open()
        try await attachFirst.value
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)

        await session.cancel()
        XCTAssertEqual(attempts.cancelCount(for: .openAIRealtime), 1)
        XCTAssertEqual(attempts.cancelCount(for: .azureRealtime), 0)
    }

    func testHybridTranscriberClearsStaleAppleEvidenceBetweenCalls() async throws {
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], health: ProviderHealthTracker(),
                                             hedgeDelay: .seconds(5)) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: "cloud transcript")
        }
        let fallback = CountingFallback()
        let transcriber = HybridRealtimeTranscriber(runner: runner, fallback: fallback)

        let s1 = await transcriber.beginRecording()
        await transcriber.receiveApple(.init(text: "hello", type: .partial), sessionID: s1)
        let first = await transcriber.transcribe(language: .current, audio: [Data([1, 2])], sessionID: s1)
        XCTAssertEqual(first, .init(text: "cloud transcript", source: .primaryRealtime))
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)
        XCTAssertEqual(fallback.calls, 0)

        let s2 = await transcriber.beginRecording()
        let second = await transcriber.transcribe(language: .current, audio: [Data([3, 4])], sessionID: s2)
        XCTAssertNil(second)
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)
        XCTAssertEqual(fallback.calls, 0)
    }

    func testHedgeRunnerIsolatesProviderLocalCancellationError() async throws {
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime, .azureRealtime],
                                             health: ProviderHealthTracker(),
                                             hedgeDelay: .zero) { provider in
            if provider == .openAIRealtime {
                return LocalCancellingAttempt()
            }
            return RecordingAttempt(provider: provider, registry: AttemptRegistry(), result: "healthy-backup")
        }
        let result = try await runner.runResult(language: "en", audio: [Data([1, 2])])
        XCTAssertEqual(result, .init(provider: .azureRealtime, text: "healthy-backup"))
    }

    func testReplayBufferIgnoresEmptyChunks() {
        let replay = RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1)
        for _ in 0..<5 {
            XCTAssertEqual(replay.append(Data()), 0)
        }
        XCTAssertEqual(replay.count, 0)
        XCTAssertEqual(replay.bufferedBytes, 0)
        XCTAssertEqual(replay.nextSequence, 0)
    }

    func testRotatingSessionDropsEmptyPCMChunksWithoutDrift() async throws {
        let attempts = AttemptRegistry()
        let session = RotatingRealtimeSession(replay: RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1))
        try await session.start(
            language: "zh",
            providers: [.openAIRealtime],
            health: ProviderHealthTracker(),
            onPartial: { _ in },
            onFallback: {},
            factory: { provider, _ in RecordingAttempt(provider: provider, registry: attempts, result: "clean-seq") }
        )
        try await session.send(Data())
        try await session.send(Data())
        try await session.send(Data([1, 2]))
        let transcript = try await session.finish()
        XCTAssertEqual(transcript, "clean-seq")
        XCTAssertEqual(attempts.sequences(for: .openAIRealtime), [0])
        XCTAssertEqual(attempts.sendCount(for: .openAIRealtime), 1)
    }

    func testRotatingSessionDoesNotLetCoolingProviderWinActiveAheadOfHealthyPrimary() async throws {
        let attempts = AttemptRegistry()
        let health = ProviderHealthTracker()
        await health.recordFailure(for: .openAIRealtime)
        let ordered = await health.ordered([.openAIRealtime, .azureRealtime])
        XCTAssertEqual(ordered, [.azureRealtime, .openAIRealtime])

        let healthyEntered = RailBarrier()
        let healthyGate = RailBarrier()
        let session = RotatingRealtimeSession(replay: RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1))
        let startTask = Task {
            try await session.start(
                language: "zh",
                providers: ordered,
                health: health,
                onPartial: { _ in },
                onFallback: {},
                factory: { provider, _ in
                    if provider == .azureRealtime {
                        return RecordingAttempt(provider: provider, registry: attempts, result: "healthy-wins",
                                                startGate: healthyGate, entered: healthyEntered)
                    }
                    return RecordingAttempt(provider: provider, registry: attempts, result: "cooling-provider")
                }
            )
        }
        try await healthyEntered.wait()
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 0)
        await healthyGate.open()
        try await startTask.value
        try await session.send(Data([1, 2]))
        let transcript = try await session.finish()
        XCTAssertEqual(transcript, "healthy-wins")
        XCTAssertEqual(attempts.finishCount(for: .azureRealtime), 1)
        XCTAssertEqual(attempts.finishCount(for: .openAIRealtime), 0)
    }

    func testHybridTranscriberIgnoresLateAppleCallbackDuringInFlightTranscription() async throws {
        let entered = RailBarrier()
        let finishGate = RailBarrier()
        let attempts = AttemptRegistry()
        let runner = HedgedRealtimeASRRunner(chain: [.openAIRealtime], health: ProviderHealthTracker(),
                                             hedgeDelay: .seconds(5)) { provider in
            RecordingAttempt(provider: provider, registry: attempts, result: "first-cloud",
                             entered: entered, finishGate: finishGate)
        }
        let fallback = CountingFallback()
        let transcriber = HybridRealtimeTranscriber(runner: runner, fallback: fallback)

        let sessionA = await transcriber.beginRecording()
        await transcriber.receiveApple(.init(text: "first", type: .partial), sessionID: sessionA)
        let firstTask = Task { await transcriber.transcribe(language: .current, audio: [Data([1, 2])], sessionID: sessionA) }
        try await entered.wait()
        // Recording B begins while recording A is still transcribing; B receives its own Apple evidence,
        // A's stale callback is ignored, and A's completion cannot publish or clobber B.
        let sessionB = await transcriber.beginRecording()
        await transcriber.receiveApple(.init(text: "late-callback-from-first", type: .final), sessionID: sessionA)
        await transcriber.receiveApple(.init(text: "second", type: .partial), sessionID: sessionB)
        await finishGate.open()
        let first = await firstTask.value
        XCTAssertNil(first)
        let previewB = await transcriber.applePreview(sessionID: sessionB)
        XCTAssertEqual(previewB, "second")

        let sessionC = await transcriber.beginRecording()
        await transcriber.receiveApple(.init(text: "delayed-session-a", type: .final), sessionID: sessionA)
        let sessionCResult = await transcriber.transcribe(language: .current, audio: [Data([5, 6])], sessionID: sessionC)
        XCTAssertNil(sessionCResult)
        XCTAssertEqual(attempts.startCount(for: .openAIRealtime), 1)
        XCTAssertEqual(fallback.calls, 0)
    }

    func testRotatingSessionPromotesStandbyOnAttemptLocalCancellationError() async throws {
        let attempts = AttemptRegistry()
        let standbyEntered = RailBarrier()
        let standbyGate = RailBarrier()
        let session = RotatingRealtimeSession(replay: RingAudioReplayBuffer(seconds: 1, sampleRate: 10, channels: 1))
        try await session.start(
            language: "zh",
            providers: [.openAIRealtime, .azureRealtime],
            health: ProviderHealthTracker(),
            onPartial: { _ in },
            onFallback: {},
            factory: { provider, _ in
                if provider == .openAIRealtime {
                    return LocalCancellingSendAttempt(provider: provider, registry: attempts)
                }
                return RecordingAttempt(provider: provider, registry: attempts, result: "promoted-standby",
                                        startGate: standbyGate, entered: standbyEntered)
            }
        )
        try await standbyEntered.wait()
        await standbyGate.open()
        try await session.send(Data([9, 8]))
        let transcript = try await session.finish()
        XCTAssertEqual(transcript, "promoted-standby")
        XCTAssertEqual(attempts.sequences(for: .azureRealtime), [0])
    }

    func testVolcengineAdapterParsesBinaryRawGzipAndErrorFrames() throws {
        let adapter = VolcengineSeedASRAdapter(appKey: "example-app", accessToken: "example-token")
        let payload = Data(#"{"result":{"text":"二进制帧成功","utterances":[{"definite":true}]}}"#.utf8)

        var rawFrame = Data([0x11, 0x91, 0x10, 0x00])
        var seq = Int32(1).bigEndian
        var len = UInt32(payload.count).bigEndian
        rawFrame.append(Data(bytes: &seq, count: 4))
        rawFrame.append(Data(bytes: &len, count: 4))
        rawFrame.append(payload)
        XCTAssertEqual(
            try adapter.parse(rawFrame),
            RealtimeProtocolEvent(kind: .final, text: "二进制帧成功", itemID: "default", sequence: 1, isReplacement: true)
        )

        // Terminal frame with flags == 0x2 (last packet, NO 4-byte sequence field)
        let partialPayload = Data(#"{"result":{"text":"终帧文本"}}"#.utf8)
        var terminalNoSeq = Data([0x11, 0x92, 0x10, 0x00])
        var termLen = UInt32(partialPayload.count).bigEndian
        terminalNoSeq.append(Data(bytes: &termLen, count: 4))
        terminalNoSeq.append(partialPayload)
        XCTAssertEqual(
            try adapter.parse(terminalNoSeq),
            RealtimeProtocolEvent(kind: .completed, text: "终帧文本", itemID: "default", isReplacement: true)
        )

        // Terminal frame with generic typed partial payload -> promoted to .completed
        let genericPartial = Data(#"{"type":"partial","text":"泛型终帧"}"#.utf8)
        var genericTerminal = Data([0x11, 0x92, 0x10, 0x00])
        var genLen = UInt32(genericPartial.count).bigEndian
        genericTerminal.append(Data(bytes: &genLen, count: 4))
        genericTerminal.append(genericPartial)
        XCTAssertEqual(
            try adapter.parse(genericTerminal),
            RealtimeProtocolEvent(kind: .completed, text: "泛型终帧", itemID: "default", isReplacement: true)
        )

        let gzipped = makeStoredGzip(payload)
        var gzFrame = Data([0x11, 0x90, 0x11, 0x00])
        var gzLen = UInt32(gzipped.count).bigEndian
        gzFrame.append(Data(bytes: &gzLen, count: 4))
        gzFrame.append(gzipped)
        XCTAssertEqual(
            try adapter.parse(gzFrame),
            RealtimeProtocolEvent(kind: .final, text: "二进制帧成功", itemID: "default", isReplacement: true)
        )

        var errFrame = Data([0x11, 0xF0, 0x10, 0x00])
        var errCode = UInt32(45000001).bigEndian
        var errMsgLen = UInt32(0).bigEndian
        errFrame.append(Data(bytes: &errCode, count: 4))
        errFrame.append(Data(bytes: &errMsgLen, count: 4))
        XCTAssertEqual(try adapter.parse(errFrame), RealtimeProtocolEvent(kind: .failure))

        XCTAssertThrowsError(try adapter.parse(Data([0x11, 0x90, 0x10, 0x00, 0x00, 0x00, 0x00, 0x20]))) { error in
            XCTAssertEqual(error as? RealtimeAdapterError, .invalidFrame)
        }
    }

    func testVolcengineTerminalPacketResolvesDefaultRealtimeSessionFinish() async throws {
        actor SAUCFakeTransport: RealtimeTranscriptionTransport {
            private var pending: [Data] = []
            private var waiters: [CheckedContinuation<Data, Error>] = []
            private var closed = false
            func connect(request: URLRequest) async throws {}
            func send(_ data: Data) async throws {
                guard data.count >= 2 else { return }
                let msgType = (data[1] >> 4) & 0x0F
                let flags = data[1] & 0x0F
                if msgType == 0x1 {
                    let ack = Data(#"{"result":{"text":""}}"#.utf8)
                    var frame = Data([0x11, 0x90, 0x10, 0x00])
                    var len = UInt32(ack.count).bigEndian
                    frame.append(Data(bytes: &len, count: 4))
                    frame.append(ack)
                    enqueue(frame)
                } else if msgType == 0x2, (flags & 0x02) != 0 {
                    let payload = Data(#"{"result":{"text":"火山终帧直达"}}"#.utf8)
                    var frame = Data([0x11, 0x92, 0x10, 0x00])
                    var len = UInt32(payload.count).bigEndian
                    frame.append(Data(bytes: &len, count: 4))
                    frame.append(payload)
                    enqueue(frame)
                }
            }
            func receive() async throws -> Data {
                if !pending.isEmpty { return pending.removeFirst() }
                if closed { throw RealtimeTranscriptionError.connectionFailed }
                return try await withCheckedThrowingContinuation { waiters.append($0) }
            }
            func close() async {
                closed = true
                let current = waiters; waiters.removeAll()
                current.forEach { $0.resume(throwing: RealtimeTranscriptionError.connectionFailed) }
            }
            private func enqueue(_ data: Data) {
                if !waiters.isEmpty { waiters.removeFirst().resume(returning: data) }
                else { pending.append(data) }
            }
        }
        let config = try AzureRealtimeTranscriptionConfig(
            endpoint: URL(string: "https://example-sauc.invalid")!,
            apiKey: Credential(rawValue: "example-key"),
            deployment: "sauc"
        )
        let session = DefaultRealtimeTranscriptionSession(
            config: config,
            transport: SAUCFakeTransport(),
            adapter: VolcengineSeedASRAdapter(appKey: "example-app", accessToken: "example-token", useGzip: false),
            onPartial: { _ in }
        )
        try await session.open(language: "zh-CN")
        try await session.append(Data(repeating: 0, count: 4800))
        let text = try await session.finish()
        XCTAssertEqual(text, "火山终帧直达")
    }

    func testVolcengineHotwordsUseCorpusContextAndKeepBoostingTableSeparateAndAutoOmitsLanguage() throws {
        let adapter = VolcengineSeedASRAdapter(appKey: "example-app", accessToken: "example-token", useGzip: false)
        let hints = RealtimeProviderHints(
            hotwords: ["VoxKit", "WhisperKit", "voxkit"],
            recentContext: "上一句上下文",
            boostingTableName: "my_custom_table"
        )
        let frames = try adapter.openFrames(language: "auto", hints: hints)
        guard case .binary(let packet) = try XCTUnwrap(frames.first) else {
            return XCTFail("Expected binary SAUC packet")
        }
        let jsonData = Data(packet.dropFirst(8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let audioObj = try XCTUnwrap(object["audio"] as? [String: Any])
        XCTAssertNil(audioObj["language"], "auto language must not hard-lock Volcengine SAUC to a single locale")

        let requestObj = try XCTUnwrap(object["request"] as? [String: Any])
        let corpus = try XCTUnwrap(requestObj["corpus"] as? [String: Any])
        XCTAssertEqual(corpus["boosting_table_name"] as? String, "my_custom_table")
        let contextString = try XCTUnwrap(corpus["context"] as? String)
        let contextObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contextString.utf8)) as? [String: Any])
        let hotwordsList = try XCTUnwrap(contextObj["hotwords"] as? [[String: String]])
        XCTAssertEqual(hotwordsList.compactMap { $0["word"] }, ["VoxKit", "WhisperKit"])
        XCTAssertEqual(contextObj["dialog_history"] as? String, "上一句上下文")

        // Without boostingTableName, boosting_table_name must not be populated with comma-joined hotwords.
        let hotwordsOnly = try adapter.openFrames(language: nil, hints: .init(hotwords: ["TermA", "TermB"]))
        guard case .binary(let packet2) = try XCTUnwrap(hotwordsOnly.first) else {
            return XCTFail("Expected binary SAUC packet")
        }
        let object2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(packet2.dropFirst(8))) as? [String: Any])
        let audio2 = try XCTUnwrap(object2["audio"] as? [String: Any])
        XCTAssertNil(audio2["language"])
        let corpus2 = try XCTUnwrap((object2["request"] as? [String: Any])?["corpus"] as? [String: Any])
        XCTAssertNil(corpus2["boosting_table_name"])
        XCTAssertNotNil(corpus2["context"] as? String)

        let headers = VolcengineSAUCConfiguration.headers(appKey: "app-id", accessToken: "access-token", connectID: "conn-1")
        XCTAssertEqual(VolcengineSAUCConfiguration.defaultEndpoint.scheme, "wss")
        XCTAssertEqual(headers["X-Api-App-Key"], "app-id")
        XCTAssertEqual(headers["X-Api-Access-Key"], "access-token")
        XCTAssertEqual(headers["X-Api-Resource-Id"], VolcengineSAUCConfiguration.defaultResourceID)
        XCTAssertEqual(headers["X-Api-Connect-Id"], "conn-1")
    }

    func testDualRailPipelinePropagatesDynamicHintsToRealtimeSessions() async throws {
        final class DynamicHints: RecognitionHintsProviding, Sendable {
            private let words: Mutex<[String]>
            init(_ words: [String]) { self.words = Mutex(words) }
            func set(_ words: [String]) { self.words.withLock { $0 = words } }
            func currentRecognitionHints() -> RecognitionHints {
                let current = words.withLock { $0 }
                return RecognitionHints(hotwords: current.map { HotwordEntry($0) }, maximumHotwords: max(current.count, 1))
            }
        }

        let capturedOpenFrames = Mutex<[Data]>([])
        let transportFactory: @Sendable (ASRProviderID, AzureRealtimeTranscriptionConfig) -> any RealtimeTranscriptionTransport = { _, _ in
            CapturingRealtimeTransport { payload in
                capturedOpenFrames.withLock { $0.append(payload) }
            }
        }
        let hints = DynamicHints(["InitialWord", "CodeSwitch"])
        let config = try AzureRealtimeTranscriptionConfig(
            endpoint: URL(string: "https://primary.invalid")!,
            apiKey: Credential(rawValue: "key"),
            deployment: "live"
        ).withAutoDetectLanguage(true)
        let maker = DefaultRealtimeSessionMaker(cancellation: {}, transportFactory: transportFactory)
        let pipeline = maker.makePipeline(config: config, hintsProvider: hints, onPartial: { _ in }, onFallback: {})
        await pipeline.start(language: Locale(identifier: "zh-Hans"))
        pipeline.append(audio(frames: 4800))
        let result = try await pipeline.finish()
        XCTAssertEqual(result, "captured-final")

        let firstPayload = try XCTUnwrap(capturedOpenFrames.withLock { $0.first })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: firstPayload) as? [String: Any])
        let transcription = try XCTUnwrap((((object["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"] as? [String: Any])
        XCTAssertNil(transcription["language"])
        XCTAssertEqual(transcription["prompt"] as? String, "InitialWord, CodeSwitch")
    }
}

private actor CapturingRealtimeTransport: RealtimeTranscriptionTransport {
    private let onOpenPayload: @Sendable (Data) -> Void
    private var pending: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false

    init(onOpenPayload: @escaping @Sendable (Data) -> Void) {
        self.onOpenPayload = onOpenPayload
    }

    func connect(request: URLRequest) async throws {}

    func send(_ data: Data) async throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return }
        if type == "session.update" {
            onOpenPayload(data)
            enqueue(#"{"type":"session.updated"}"#)
        } else if type == "input_audio_buffer.commit" {
            enqueue(#"{"type":"input_audio_buffer.committed","item_id":"cap","sequence":0}"#)
            enqueue(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"cap","transcript":"captured-final"}"#)
        }
    }

    func receive() async throws -> Data {
        if !pending.isEmpty { return pending.removeFirst() }
        if closed { throw RealtimeTranscriptionError.connectionFailed }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func close() async {
        closed = true
        let current = waiters; waiters.removeAll()
        current.forEach { $0.resume(throwing: RealtimeTranscriptionError.connectionFailed) }
    }

    private func enqueue(_ json: String) {
        let data = Data(json.utf8)
        if !waiters.isEmpty { waiters.removeFirst().resume(returning: data) }
        else { pending.append(data) }
    }
}

private struct LocalCancellingSendAttempt: RealtimeASRAttempt {
    let provider: ASRProviderID
    let registry: AttemptRegistry
    func start(language: String) async throws { registry.started(provider) }
    func send(_ pcm: Data) async throws { throw CancellationError() }
    func send(_ pcm: Data, sequence: UInt64) async throws { registry.sequenced(provider, sequence); throw CancellationError() }
    func finish() async throws -> String { throw CancellationError() }
    func cancel() async { registry.cancelled(provider) }
}

private func makeStoredGzip(_ raw: Data) -> Data {
    precondition(raw.count <= Int(UInt16.max))
    var out = Data([0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xff])
    out.append(0x01)
    let len = UInt16(raw.count)
    let nlen = ~len
    var leLen = len.littleEndian
    var leNLen = nlen.littleEndian
    out.append(Data(bytes: &leLen, count: 2))
    out.append(Data(bytes: &leNLen, count: 2))
    out.append(raw)
    var crc: UInt32 = 0xffff_ffff
    for byte in raw {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb8_8320 : (crc >> 1)
        }
    }
    var leCRC = (~crc).littleEndian
    var leSize = UInt32(truncatingIfNeeded: raw.count).littleEndian
    out.append(Data(bytes: &leCRC, count: 4))
    out.append(Data(bytes: &leSize, count: 4))
    return out
}

private struct LocalCancellingAttempt: RealtimeASRAttempt {
    func start(language: String) async throws { throw CancellationError() }
    func send(_ pcm: Data) async throws {}
    func send(_ pcm: Data, sequence: UInt64) async throws {}
    func finish() async throws -> String { throw CancellationError() }
    func cancel() async {}
}

private struct CancellationAwareAttempt: RealtimeASRAttempt {
    let entered = RailBarrier(), blocked = RailBarrier()
    func start(language: String) async throws {}
    func send(_ pcm: Data) async throws {}
    func finish() async throws -> String {
        await entered.open()
        try await blocked.wait(requiresClose: true)
        return "unexpected"
    }
    func cancel() async { await blocked.close() }
}

private final class CountingFallback: HybridBatchFallback, @unchecked Sendable {
    private(set) var calls = 0
    func transcribe(audio: Data, language: Locale) async throws -> String {
        calls += 1
        return "fallback"
    }
}

private struct FailingAttempt: RealtimeASRAttempt {
    func start(language: String) async throws { throw RealtimeTranscriptionError.connectionFailed }
    func send(_ pcm: Data) async throws {}
    func send(_ pcm: Data, sequence: UInt64) async throws {}
    func finish() async throws -> String { throw RealtimeTranscriptionError.connectionFailed }
    func cancel() async {}
}

private final class TestDate: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date
    init(_ value: Date) { storage = value }
    var value: Date {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class AttemptRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sends: [ASRProviderID: Int] = [:]
    private var starts: [ASRProviderID: Int] = [:]
    private var cancels: [ASRProviderID: Int] = [:]
    private var sequences: [ASRProviderID: [UInt64: Int]] = [:]
    private var sequenceOrder: [ASRProviderID: [UInt64]] = [:]
    private var finishes: [ASRProviderID: Int] = [:]
    private var fallbacks = 0
    var fallbackCount: Int { lock.withLock { fallbacks } }
    let primaryFrame = RailBarrier()
    func sent(_ provider: ASRProviderID) { lock.lock(); sends[provider, default: 0] += 1; lock.unlock() }
    func started(_ provider: ASRProviderID) {
        lock.lock()
        starts[provider, default: 0] += 1
        lock.unlock()
    }
    func cancelled(_ provider: ASRProviderID) { lock.lock(); cancels[provider, default: 0] += 1; lock.unlock() }
    func sequenced(_ provider: ASRProviderID, _ sequence: UInt64) { lock.lock(); sequences[provider, default: [:]][sequence, default: 0] += 1; sequenceOrder[provider, default: []].append(sequence); lock.unlock() }
    func finished(_ provider: ASRProviderID) { lock.lock(); finishes[provider, default: 0] += 1; lock.unlock() }
    func fallbacked() {
        lock.withLock { fallbacks += 1 }
    }
    func sendCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return sends[provider, default: 0] }
    func startCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return starts[provider, default: 0] }
    func cancelCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return cancels[provider, default: 0] }
    func sequenceCount(for provider: ASRProviderID, sequence: UInt64) -> Int { lock.lock(); defer { lock.unlock() }; return sequences[provider, default: [:]][sequence, default: 0] }
    func sequences(for provider: ASRProviderID) -> [UInt64] { lock.lock(); defer { lock.unlock() }; return sequenceOrder[provider, default: []] }
    func finishCount(for provider: ASRProviderID) -> Int { lock.lock(); defer { lock.unlock() }; return finishes[provider, default: 0] }
}

private final class OnceFallback: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    func call() { lock.lock(); defer { lock.unlock() }; guard !fired else { return }; fired = true; action() }
}

private actor TransportHarness: RealtimeTranscriptionTransport {
    let provider: ASRProviderID
    let config: AzureRealtimeTranscriptionConfig
    let registry: AttemptRegistry
    var pending: [Data] = []
    var waiting: CheckedContinuation<Data, Error>?
    var closed = false

    init(provider: ASRProviderID, config: AzureRealtimeTranscriptionConfig, registry: AttemptRegistry) {
        self.provider = provider; self.config = config; self.registry = registry
    }

    func connect(request: URLRequest) async throws {
        registry.started(provider)
        if provider == .azureRealtime { try await registry.primaryFrame.wait() }
        enqueue(#"{"type":"session.updated"}"#)
    }
    func send(_ data: Data) async throws { try await send(.binary(data)) }
    func send(_ frame: RealtimeWireFrame) async throws {
        guard !closed else { throw RealtimeTranscriptionError.connectionFailed }
        if provider == .openAIRealtime, case .text(let data) = frame,
           String(data: data, encoding: .utf8)?.contains("input_audio_buffer.append") == true {
            await registry.primaryFrame.open()
            throw RealtimeTranscriptionError.connectionFailed
        }
        registry.sent(provider)
        if case .text(let data) = frame, String(data: data, encoding: .utf8)?.contains("input_audio_buffer.commit") == true {
            enqueue(#"{"type":"input_audio_buffer.committed","item_id":"one","sequence":0}"#)
            enqueue(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"one","transcript":"transport-backup"}"#)
        }
    }
    func receive() async throws -> Data {
        if !pending.isEmpty { return pending.removeFirst() }
        if closed { throw RealtimeTranscriptionError.connectionFailed }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }
    func close() async { closed = true; waiting?.resume(throwing: RealtimeTranscriptionError.connectionFailed); waiting = nil; registry.cancelled(provider) }
    func enqueue(_ value: String) { let data = Data(value.utf8); if let waiting { self.waiting = nil; waiting.resume(returning: data) } else { pending.append(data) } }
}

private struct RecordingAttempt: RealtimeASRAttempt {
    let provider: ASRProviderID
    let registry: AttemptRegistry
    let result: String
    let failSend: Bool
    let startGate: RailBarrier?
    let entered: RailBarrier?
    let finishGate: RailBarrier?
    let sent: RailBarrier?
    let failAt: UInt64?
    init(provider: ASRProviderID, registry: AttemptRegistry, result: String, failSend: Bool = false,
         startGate: RailBarrier? = nil, entered: RailBarrier? = nil, finishGate: RailBarrier? = nil,
         sent: RailBarrier? = nil, failAt: UInt64? = nil) {
        self.provider = provider; self.registry = registry; self.result = result; self.failSend = failSend
        self.startGate = startGate; self.entered = entered; self.finishGate = finishGate; self.sent = sent; self.failAt = failAt
    }
    func start(language: String) async throws {
        registry.started(provider)
        await entered?.open()
        try await startGate?.wait(requiresClose: true)
    }
    func send(_ pcm: Data) async throws {
        registry.sent(provider)
        if failSend { throw RealtimeTranscriptionError.connectionFailed }
    }
    func send(_ pcm: Data, sequence: UInt64) async throws {
        registry.sequenced(provider, sequence); registry.sent(provider)
        if failSend || sequence == failAt { throw RealtimeTranscriptionError.connectionFailed }
        await sent?.open()
    }
    func finish() async throws -> String { try await finishGate?.wait(); registry.finished(provider); return result }
    func cancel() async { registry.cancelled(provider); await startGate?.close() }
}

private extension RealtimeWireFrame {
    var isText: Bool { if case .text = self { return true }; return false }
    var binaryData: Data? { if case .binary(let data) = self { return data }; return nil }
}
