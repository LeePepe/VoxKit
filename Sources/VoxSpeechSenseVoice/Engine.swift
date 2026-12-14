import AVFoundation
import Foundation
import Synchronization
import VoxCore

public protocol SenseVoiceEngine: Sendable {
    func prepare() async throws
    func transcribe(pcm16: [Float], sampleRate: Double) async throws -> String
}

public protocol SenseVoiceRuntimeReadinessProviding: Sendable {
    var runtimeReadiness: any ModelLoadingStateProviding { get }
}

public final class SenseVoiceRuntimeReadiness: ModelLoadingStateProviding, Sendable {
    private let relay = AsyncValueRelay<ModelLoadingState>(.idle)
    public init() {}
    public var modelLoadingState: ModelLoadingState { relay.value }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> { relay.stream() }
    func update(_ value: ModelLoadingState) { relay.send(value) }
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

public actor SherpaOnnxSenseVoiceEngine: SenseVoiceEngine, SenseVoiceRuntimeReadinessProviding {
    private let store: SenseVoiceModelStore
    private let runtime: (any SherpaOnnxSenseVoiceRuntime)?
    private let readiness: SenseVoiceRuntimeReadiness
    private var runtimeReady = false
    private var loadGeneration: UInt64 = 0
    private var loadTask: (generation: UInt64, task: Task<Void, Error>)?

    public nonisolated let runtimeReadiness: any ModelLoadingStateProviding

    public init(store: SenseVoiceModelStore, runtime: (any SherpaOnnxSenseVoiceRuntime)? = nil) {
        self.store = store
        self.runtime = runtime
        let readiness = SenseVoiceRuntimeReadiness()
        self.readiness = readiness
        self.runtimeReadiness = readiness
    }

    package func prepareForTesting(existingLoadObserved: @escaping @Sendable () -> Void) async throws {
        try await prepare(existingLoadObserved: existingLoadObserved)
    }

    public func prepare() async throws {
        try await prepare(existingLoadObserved: nil)
    }

    private func prepare(existingLoadObserved: (@Sendable () -> Void)?) async throws {
        guard let runtime else { throw SenseVoiceEngineError.unavailable }
        if runtimeReady {
            try Task.checkCancellation()
            return
        }

        let generation: UInt64
        let task: Task<Void, Error>
        if let existing = loadTask {
            generation = existing.generation
            task = existing.task
            existingLoadObserved?()
        } else {
            loadGeneration &+= 1
            generation = loadGeneration
            readiness.update(.loading)
            let store = self.store
            task = Task {
                let paths = try await store.prepare()
                try Task.checkCancellation()
                try await runtime.load(modelURL: paths.modelURL, tokensURL: paths.tokensURL)
                try Task.checkCancellation()
            }
            loadTask = (generation, task)
        }

        do {
            try await task.value
        } catch is CancellationError {
            guard loadTask?.generation == generation else { throw CancellationError() }
            runtimeReady = false
            loadTask = nil
            readiness.update(.idle)
            throw CancellationError()
        } catch {
            if loadTask?.generation == generation {
                runtimeReady = false
                loadTask = nil
                readiness.update(.failed("runtime_load"))
            }
            throw sanitizedSenseVoiceError(error)
        }
        guard loadTask?.generation == generation else {
            if runtimeReady {
                try Task.checkCancellation()
                return
            }
            throw SenseVoiceEngineError.modelNotReady
        }
        runtimeReady = true
        loadTask = nil
        readiness.update(.ready)
        try Task.checkCancellation()
    }

    public func transcribe(pcm16: [Float], sampleRate: Double) async throws -> String {
        guard let runtime else { throw SenseVoiceEngineError.unavailable }
        guard runtimeReady else { throw SenseVoiceEngineError.modelNotReady }
        let audio = try SenseVoicePCM16(samples: pcm16, sampleRate: sampleRate)
        do {
            return try await runtime.transcribe(pcm16: audio.samples, sampleRate: 16_000)
        } catch {
            throw sanitizedSenseVoiceError(error)
        }
    }
}

public protocol SenseVoiceAudioConverting: Sendable {
    func convert(monoSamples: [Float], sampleRate: Double) throws -> [Float]
}

public struct LinearSenseVoiceAudioConverter: SenseVoiceAudioConverting, Sendable {
    public init() {}

    public func convert(monoSamples: [Float], sampleRate: Double) throws -> [Float] {
        guard sampleRate.isFinite, sampleRate > 0, monoSamples.allSatisfy({ $0.isFinite }) else {
            throw SenseVoiceEngineError.invalidAudio
        }
        guard !monoSamples.isEmpty else { return [] }
        if sampleRate == 16_000 { return monoSamples }
        let outputCountDouble = (Double(monoSamples.count) * 16_000 / sampleRate).rounded()
        guard outputCountDouble.isFinite, outputCountDouble >= 1,
              outputCountDouble <= Double(Int.max), outputCountDouble <= 10_000_000 else {
            throw SenseVoiceEngineError.invalidAudio
        }
        let outputCount = Int(outputCountDouble)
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
        do {
            return try await transcribeFile(audioFile)
        } catch {
            throw sanitizedSenseVoiceError(error)
        }
    }

    private func transcribeFile(_ audioFile: URL) async throws -> String {
        let file = try AVAudioFile(forReading: audioFile)
        let format = file.processingFormat
        let fileLength = file.length
        let maximumFrameCount: Int64 = 10_000_000
        guard fileLength >= 0, fileLength <= Int64(maximumFrameCount),
              let frameCount = AVAudioFrameCount(exactly: fileLength),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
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
