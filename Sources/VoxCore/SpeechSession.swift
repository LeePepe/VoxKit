import Foundation

public enum TranscriptionEvent: Sendable, Equatable {
    case partial(TranscriptionResult)
    case final(TranscriptionResult)
    case level(Float)
    case state(AudioCaptureState)
}

public enum SpeechFinalizationPolicy: Sendable, Equatable {
    case directAppleFallback
    case workflowBatchOwned
}

package protocol SpeechFinalizationPolicySetting: AnyObject, Sendable {
    func setFinalizationPolicy(_ policy: SpeechFinalizationPolicy)
}

public protocol SpeechSession: Sendable {
    var finalizationPolicy: SpeechFinalizationPolicy { get }
    func events() -> AsyncThrowingStream<TranscriptionEvent, Error>
    func pause() async
    func resume() async
    func stop() async
    func cancel() async
}

public extension SpeechSession {
    var finalizationPolicy: SpeechFinalizationPolicy { .directAppleFallback }
}
