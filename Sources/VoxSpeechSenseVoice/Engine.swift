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

public protocol SenseVoiceAudioConverting: Sendable {
    func convert(monoSamples: [Float], sampleRate: Double) throws -> [Float]
}

public struct LinearSenseVoiceAudioConverter: SenseVoiceAudioConverting, Sendable {
    public init() {}

    public func convert(monoSamples: [Float], sampleRate: Double) throws -> [Float] {
        guard sampleRate > 0, monoSamples.allSatisfy({ $0.isFinite }) else { throw SenseVoiceEngineError.invalidAudio }
        guard !monoSamples.isEmpty else { return [] }
        if sampleRate == 16_000 { return monoSamples }
        let outputCount = max(1, Int((Double(monoSamples.count) * 16_000 / sampleRate).rounded()))
        return (0..<outputCount).map { index in
            let sourcePosition = Double(index) * sampleRate / 16_000
            let lower = min(monoSamples.count - 1, Int(sourcePosition))
            let upper = min(monoSamples.count - 1, lower + 1)
            let fraction = Float(sourcePosition - Double(lower))
            return monoSamples[lower] + (monoSamples[upper] - monoSamples[lower]) * fraction
        }
    }
}

public struct SenseVoiceBatchTranscriber: Sendable {
    private let engine: any SenseVoiceEngine
    private let converter: any SenseVoiceAudioConverting

    public init(engine: any SenseVoiceEngine, converter: any SenseVoiceAudioConverting = LinearSenseVoiceAudioConverter()) {
        self.engine = engine
        self.converter = converter
    }

    public func transcribe(audioFile: URL) async throws -> String {
        let file = try AVAudioFile(forReading: audioFile)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channels = buffer.floatChannelData, format.channelCount > 0 else {
            throw SenseVoiceEngineError.invalidAudio
        }
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        let mono = (0..<frames).map { frame in
            (0..<channelCount).reduce(Float.zero) { total, channel in total + channels[channel][frame] } / Float(channelCount)
        }
        let converted = try converter.convert(monoSamples: mono, sampleRate: format.sampleRate)
        return try await engine.transcribe(pcm16: converted, sampleRate: 16_000)
    }
}
