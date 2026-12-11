import AVFoundation
import Foundation
import VoxCore

public protocol SenseVoiceEngine: Sendable {
    func prepare() async throws
    func transcribe(pcm16: [Float], sampleRate: Double) async throws -> String
}

public struct SenseVoicePCM16: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double
    public let channelCount: Int

    public init(samples: [Float], sampleRate: Double, channelCount: Int = 1) throws {
        guard sampleRate == 16_000, channelCount == 1, samples.allSatisfy({ $0.isFinite }) else {
            throw SenseVoiceEngineError.invalidAudio
        }
        self.samples = samples
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }
}

public enum SenseVoiceEngineError: Error, Sendable, Equatable {
    case unavailable
    case modelNotReady
    case invalidAudio
}

/// The runtime seam keeps the optional package free of a hard sherpa/ONNX dependency.
/// Applications that ship sherpa-onxx inject their runtime at this boundary.
public protocol SherpaOnnxSenseVoiceRuntime: Sendable {
    func load(modelURL: URL, tokensURL: URL) async throws
    func transcribe(pcm16: [Float], sampleRate: Int) async throws -> String
}

public actor SherpaOnnxSenseVoiceEngine: SenseVoiceEngine {
    private let store: SenseVoiceModelStore
    private let runtime: (any SherpaOnnxSenseVoiceRuntime)?
    private var prepared = false

    public init(store: SenseVoiceModelStore, runtime: (any SherpaOnnxSenseVoiceRuntime)? = nil) {
        self.store = store
        self.runtime = runtime
    }

    public func prepare() async throws {
        guard let runtime else { throw SenseVoiceEngineError.unavailable }
        let paths = try await store.prepare()
        try await runtime.load(modelURL: paths.modelURL, tokensURL: paths.tokensURL)
        prepared = true
    }

    public func transcribe(pcm16: [Float], sampleRate: Double) async throws -> String {
        guard let runtime else { throw SenseVoiceEngineError.unavailable }
        guard prepared else { throw SenseVoiceEngineError.modelNotReady }
        let audio = try SenseVoicePCM16(samples: pcm16, sampleRate: sampleRate)
        return try await runtime.transcribe(pcm16: audio.samples, sampleRate: 16_000)
    }
}

public struct SenseVoiceBatchTranscriber: Sendable {
    private let engine: any SenseVoiceEngine
    public init(engine: any SenseVoiceEngine) { self.engine = engine }

    public func transcribe(audioFile: URL) async throws -> String {
        let file = try AVAudioFile(forReading: audioFile)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw SenseVoiceEngineError.invalidAudio
        }
        try file.read(into: buffer)
        guard format.sampleRate == 16_000, format.channelCount == 1,
              let channels = buffer.floatChannelData else { throw SenseVoiceEngineError.invalidAudio }
        let samples = Array(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
        return try await engine.transcribe(pcm16: samples, sampleRate: 16_000)
    }
}
