import VoxCore

package final class WorkflowOwnedSpeechSession: SpeechSession, Sendable {
    package let base: any SpeechSession
    package init(_ base: any SpeechSession) {
        self.base = base
        base.updateFinalizationPolicy(.workflowBatchOwned)
    }
    package var finalizationPolicy: SpeechFinalizationPolicy { .workflowBatchOwned }
    package func updateFinalizationPolicy(_ policy: SpeechFinalizationPolicy) { base.updateFinalizationPolicy(policy) }
    package func isWorkflowOwned() -> Bool { true }
    package func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { base.events() }
    package func pause() async { await base.pause() }
    package func resume() async { await base.resume() }
    package func stop() async { await base.stop() }
    package func cancel() async { await base.cancel() }
}
