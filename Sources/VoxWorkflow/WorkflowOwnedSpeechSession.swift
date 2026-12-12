import VoxCore

package final class WorkflowOwnedSpeechSession: SpeechSession, Sendable {
    private let base: any SpeechSession
    package init(_ base: any SpeechSession) { self.base = base }
    package var finalizationPolicy: SpeechFinalizationPolicy { .workflowBatchOwned }
    package func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { base.events() }
    package func pause() async { await base.pause() }
    package func resume() async { await base.resume() }
    package func stop() async { await base.stop() }
    package func cancel() async { await base.cancel() }
}
