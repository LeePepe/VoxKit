import Foundation
import VoxCore
import VoxSpeech

struct SenseVoiceBatchAdapter: BatchTranscribing, Sendable {
    let engine: any SenseVoiceEngine

    func transcribe(fileURL: URL, language: Locale) async throws -> String {
        _ = language
        do {
            try await engine.prepare()
            return try await SenseVoiceBatchTranscriber(engine: engine).transcribe(audioFile: fileURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw sanitizedSenseVoiceError(error)
        }
    }
}
