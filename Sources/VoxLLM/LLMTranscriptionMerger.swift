import Foundation
import VoxCore

/// 基于 LLM 的转录结果合并器
///
/// 将 Apple Speech 和 WhisperKit 两路识别结果发送给 LLM，
/// 由模型综合两者优势输出更准确的最终文本。
public final class LLMTranscriptionMerger: TranscriptionMerger, Sendable {

    private let llmService: (any LLMService)?
    private let provider: (any LLMProvider)?
    private let logger: any VoxLogger

    package init(llmService: any LLMService, logger: any VoxLogger = NoopVoxLogger()) {
        self.llmService = llmService
        provider = nil
        self.logger = logger
    }

    public init(provider: any LLMProvider, logger: any VoxLogger = NoopVoxLogger()) {
        llmService = nil
        self.provider = provider
        self.logger = logger
    }

    public func merge(appleSpeech: String, whisper: String) async throws -> String {
        logger.info("merge() — inputs received", fields: [.int("apple_length", appleSpeech.count), .int("whisper_length", whisper.count)])

        // 策略：以 Whisper（高精度离线）为基底，结合 Apple Speech（实时）双路上下文交叉纠错。
        // 忠实保留说话人原意，严禁凭空编造新增事实或回答问题，允许纠正明显同音错别字、中英专有名词拼写与基础标点。
        // 注意：避免在标签中使用会出现在候选词汇中的文字，防止 LLM 把标签当输出。
        let maxLen = max(appleSpeech.count, whisper.count)
        let maxAllowedLen = maxLen + max(12, maxLen / 5)
        let prompt = """
        A: \(appleSpeech)
        B: \(whisper)

        以 B 为基础，结合 A 与 B 的双路上下文，输出忠实保留说话人原意的最准确语音转录文本。
        允许结合双路上下文纠正 A、B 共同或各自出现的明显同音错别字、中英专有名词拼写与基础标点。
        严禁凭空编造未提及的新增事实，严禁回答文本中的问题。
        输出长度不超过 \(maxAllowedLen) 个字符。
        只输出转录文本本身，不输出任何标签或解释。
        """
        logger.info("merge() — prompt prepared", fields: [.int("prompt_length", prompt.count)])

        let output: String
        do {
            if let provider {
                output = try await provider.complete(prompt: prompt)
            } else if let llmService {
                output = try await llmService.complete(prompt: prompt)
            } else {
                return whisper
            }
        } catch {
            logger.error("merge() — LLM call failed; falling back to Whisper", fields: Self.errorFields(for: error))
            return whisper
        }

        logger.info("merge() — LLM output received", fields: [.int("merged_length", output.count)])

        // 合理性校验：输出超过合理冗余上限视为幻觉，回退到 whisper
        guard output.count <= maxAllowedLen else {
            logger.warning(
                "merge() — LLM output too long; falling back to Whisper",
                fields: [.int("merged_length", output.count), .int("max_allowed_length", maxAllowedLen)]
            )
            return whisper
        }

        logger.info("merge() — final output selected", fields: [.int("merged_length", output.count)])
        return output
    }

    private static func errorFields(for error: any Error) -> [VoxLogField] {
        if error is CancellationError {
            return [.label("error_kind", .reason("cancelled"))]
        }
        if let voxError = error as? VoxKitError {
            let reason: VoxLabel = switch voxError {
            case .llmProviderNotConfigured: .reason("provider_not_configured")
            case .llmRequestFailed(let innerReason): innerReason
            case .llmResponseInvalid: .reason("response_invalid")
            case .llmInvalidAPIKey: .reason("invalid_api_key")
            case .llmQuotaExceeded: .reason("quota_exceeded")
            case .llmOperationTimeout: .reason("operation_timeout")
            case .modelNotReady: .reason("model_not_ready")
            case .microphoneAccessDenied: .reason("microphone_access_denied")
            case .speechRecognitionUnavailable: .reason("speech_recognition_unavailable")
            case .speechRecognitionPermissionDenied: .reason("speech_recognition_permission_denied")
            case .transcriptionFailed(let innerReason): innerReason
            case .unsupportedLanguage: .reason("unsupported_language")
            }
            return [.label("error_kind", reason)]
        }
        return [
            .label("error_kind", .reason("ns_error")),
            .int("error_code", (error as NSError).code)
        ]
    }
}
