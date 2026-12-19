import Foundation
import Synchronization
import XCTest
import VoxCore
@testable import VoxSpeech

final class MAIFastTranscriptionEngineTests: XCTestCase {
    private var storageLocations: VoxStorageLocations!

    override func setUp() {
        super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MAIFastTranscriptionEngineTests-\(UUID().uuidString)", isDirectory: true)
        storageLocations = VoxStorageLocations(
            temporaryAudio: base.appendingPathComponent("tmp", isDirectory: true),
            modelCache: base.appendingPathComponent("cache", isDirectory: true)
        )
    }

    private func makeStubbedSession(
        statusCode: Int = 200,
        responseJSON: String = #"{"combinedPhrases":[{"text":"你好世界"}]}"#,
        onRequest: @escaping @Sendable (URLRequest, Data?) -> Void = { _, _ in }
    ) -> URLSession {
        MAIFastStubURLProtocol.handler.withLock {
            $0 = { request, body in
                onRequest(request, body)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: statusCode,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(responseJSON.utf8))
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MAIFastStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testBuildsFastTranscriptionRequestWithEnhancedModeStylePhraseListAndHeader() async throws {
        let captured = Mutex<(URL?, String?, String?)>((nil, nil, nil))
        let session = makeStubbedSession(
            responseJSON: #"{"combinedPhrases":[{"text":"测试转写文本"}]}"#
        ) { request, body in
            let bodyText = body.flatMap { String(data: $0, encoding: .utf8) }
            captured.withLock {
                $0 = (request.url, request.value(forHTTPHeaderField: "Ocp-Apim-Subscription-Key"), bodyText)
            }
        }

        let config = MAIFastTranscriptionConfig(
            endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "fixture-speech-key"),
            model: .maiTranscribe25,
            transcribeStyle: .clean,
            timestamps: .word,
            diarizationEnabled: true,
            hotwords: ["ExampleApp", "MAI-Transcribe"],
            forceLocale: "zh"
        )
        XCTAssertFalse(config.description.contains("fixture-speech-key"))
        XCTAssertFalse(config.description.contains("example.invalid"))

        let engine = MAIFastTranscriptionEngine(
            config: config,
            session: session,
            storageLocations: storageLocations
        )
        let text = try await engine.transcribe(audioData: Data([0x52, 0x49, 0x46, 0x46]), language: Locale(identifier: "zh-Hans"))
        XCTAssertEqual(text, "测试转写文本")

        let (url, keyHeader, bodyText) = captured.withLock { $0 }
        XCTAssertEqual(url?.absoluteString, "https://example.invalid/speechtotext/transcriptions:transcribe?api-version=2025-10-15")
        XCTAssertEqual(keyHeader, "fixture-speech-key")
        let multipart = try XCTUnwrap(bodyText)
        XCTAssertTrue(multipart.contains(#"name="audio"; filename="audio.wav""#))
        XCTAssertTrue(multipart.contains(#"name="definition""#))
        XCTAssertTrue(multipart.contains(#""model":"MAI-Transcribe-2.5""#))
        XCTAssertTrue(multipart.contains(#""transcribeStyle":"clean""#))
        XCTAssertTrue(multipart.contains(#""timestamps":"word""#))
        XCTAssertTrue(multipart.contains(#""diarization":{"enabled":true}"#))
        XCTAssertTrue(multipart.contains(#""phrases":["ExampleApp","MAI-Transcribe"]"#))
        XCTAssertTrue(multipart.contains(#""locales":["zh"]"#))
    }

    func testDecodesPhrasesFallbackWhenCombinedPhrasesAbsent() throws {
        let json = #"{"phrases":[{"text":"第一句"},{"text":"第二句"}]}"#
        let decoded = try MAIFastTranscriptionEngine.decodeTranscript(from: Data(json.utf8))
        XCTAssertEqual(decoded, "第一句 第二句")
    }

    func testRejectsInsecureEndpointOrEmptyKey() async {
        let insecure = MAIFastTranscriptionConfig(
            endpoint: URL(string: "http://example.invalid")!,
            apiKey: Credential(rawValue: "fixture-key")
        )
        let engine = MAIFastTranscriptionEngine(config: insecure, storageLocations: storageLocations)
        do {
            _ = try await engine.transcribe(audioData: Data([1, 2, 3]), language: Locale(identifier: "zh-Hans"))
            XCTFail("Expected insecure endpoint to throw")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "MAIFastTranscriptionEngine")
            XCTAssertEqual(error.code, -2)
        }
    }

    func testPropagatesHTTPStatusErrorWithoutLeakingBody() async {
        let session = makeStubbedSession(statusCode: 429, responseJSON: #"{"error":"rate limit secret-token"}"#)
        let config = MAIFastTranscriptionConfig(
            endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "fixture-key")
        )
        let engine = MAIFastTranscriptionEngine(config: config, session: session, storageLocations: storageLocations)
        do {
            _ = try await engine.transcribe(audioData: Data([1, 2, 3]), language: Locale(identifier: "zh-Hans"))
            XCTFail("Expected HTTP 429 to throw")
        } catch let error as NSError {
            XCTAssertEqual(error.code, 429)
            XCTAssertFalse(error.localizedDescription.contains("secret-token"))
        }
    }

    func testCapsPhraseListToModelMaximum() throws {
        let manyWords = (0..<250).map { "term-\($0)" }
        let config2 = MAIFastTranscriptionConfig(
            endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "fixture-key"),
            model: .maiTranscribe2,
            hotwords: manyWords
        )
        let engine2 = MAIFastTranscriptionEngine(config: config2, storageLocations: storageLocations)
        let json2 = try engine2.buildDefinitionJSON()
        XCTAssertTrue(json2.contains("term-199"))
        XCTAssertFalse(json2.contains("term-200"))
    }

    func testSupportsDynamicHintsProviderPerRequestHotwordsAndAutoLocaleOmission() async throws {
        final class MutableHintsProvider: RecognitionHintsProviding, Sendable {
            private let words: Mutex<[String]>
            init(_ words: [String]) { self.words = Mutex(words) }
            func update(_ next: [String]) { words.withLock { $0 = next } }
            func currentRecognitionHints() -> RecognitionHints {
                let current = words.withLock { $0 }
                return RecognitionHints(hotwords: current.map { HotwordEntry($0) }, maximumHotwords: max(current.count, 1))
            }
        }

        let bodies = Mutex<[String]>([])
        let session = makeStubbedSession { _, body in
            if let body, let text = String(data: body, encoding: .utf8) {
                bodies.withLock { $0.append(text) }
            }
        }
        let provider = MutableHintsProvider(["AlphaTerm"])
        let config = MAIFastTranscriptionConfig(
            endpoint: URL(string: "https://example.invalid")!,
            apiKey: Credential(rawValue: "fixture-key"),
            forceLocale: "auto"
        )
        let engine = MAIFastTranscriptionEngine(
            config: config,
            session: session,
            hintsProvider: provider,
            storageLocations: storageLocations
        )

        _ = try await engine.transcribe(audioData: Data([1, 2, 3]), language: Locale(identifier: "zh-Hans"))
        provider.update(["BetaTerm", "GammaTerm"])
        _ = try await engine.transcribe(audioData: Data([1, 2, 3]), language: Locale(identifier: "zh-Hans"))
        _ = try await engine.transcribe(audioData: Data([1, 2, 3]), language: Locale(identifier: "zh-Hans"), hotwords: ["PerRequestTerm"])
        _ = try await engine.withHotwords(["RebuiltViewTerm"]).transcribe(audioData: Data([1, 2, 3]), language: Locale(identifier: "zh-Hans"))

        let recorded = bodies.withLock { $0 }
        XCTAssertEqual(recorded.count, 4)
        XCTAssertTrue(recorded[0].contains(#""phrases":["AlphaTerm"]"#))
        XCTAssertFalse(recorded[0].contains(#""locales""#))
        XCTAssertTrue(recorded[1].contains(#""phrases":["BetaTerm","GammaTerm"]"#))
        XCTAssertTrue(recorded[2].contains(#""phrases":["PerRequestTerm"]"#))
        XCTAssertTrue(recorded[3].contains(#""phrases":["RebuiltViewTerm"]"#))
    }
}

private final class MAIFastStubURLProtocol: URLProtocol, @unchecked Sendable { // Sendable: test-only URLProtocol stub synchronized via static Mutex.
    static let handler = Mutex<(@Sendable (URLRequest, Data?) -> (HTTPURLResponse, Data))?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.readStream)
        guard let fn = Self.handler.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = fn(request, body)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readStream(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { data.append(buffer, count: count) } else { break }
        }
        return data
    }
}
