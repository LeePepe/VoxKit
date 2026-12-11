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
            throw error
        }
    }
}

struct SenseVoiceFallbackMerger: TranscriptionMerger {
    let merger: (any TranscriptionMerger)?

    func merge(appleSpeech: String, whisper: String) async throws -> String {
        guard !whisper.isEmpty else { return appleSpeech }
        guard let merger else { return whisper }
        return try await merger.merge(appleSpeech: appleSpeech, whisper: whisper)
    }
}
