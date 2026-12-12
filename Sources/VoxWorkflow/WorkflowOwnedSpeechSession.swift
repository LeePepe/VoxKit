import VoxCore
import Synchronization

package final class WorkflowOwnedSpeechSession: SpeechSession, Sendable {
    package let base: any SpeechSession
    private let policyApplied = Mutex(false)
    package init(_ base: any SpeechSession) {
        self.base = base
        applyWorkflowPolicyOnce()
        base.updateFinalizationPolicy(.workflowBatchOwned)
    }
    package var finalizationPolicy: SpeechFinalizationPolicy { .workflowBatchOwned }
    package func updateFinalizationPolicy(_ policy: SpeechFinalizationPolicy) {
        guard policy != .workflowBatchOwned else { applyWorkflowPolicyOnce(); return }
        base.updateFinalizationPolicy(policy)
    }

    private func applyWorkflowPolicyOnce() {
        policyApplied.withLock {
            guard !$0 else { return }
            $0 = true
            base.updateFinalizationPolicy(.workflowBatchOwned)
        }
    }
    package func isWorkflowOwned() -> Bool { true }
    package func events() -> AsyncThrowingStream<TranscriptionEvent, Error> { base.events() }
    package func pause() async { await base.pause() }
    package func resume() async { await base.resume() }
    package func stop() async { await base.stop() }
    package func cancel() async { await base.cancel() }
}
