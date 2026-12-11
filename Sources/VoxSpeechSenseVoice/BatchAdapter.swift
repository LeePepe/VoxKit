import Foundation
import VoxSpeech

struct SenseVoiceBatchAdapter: BatchTranscribing, Sendable {
    let engine: any SenseVoiceEngine

    func transcribe(fileURL: URL, language: Locale) async throws -> String {
        _ = language
        return try await SenseVoiceBatchTranscriber(engine: engine).transcribe(audioFile: fileURL)
    }
}
