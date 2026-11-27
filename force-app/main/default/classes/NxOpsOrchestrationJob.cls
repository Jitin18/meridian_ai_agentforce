/**
 * Runs one orchestration stage per transaction and chains the next. A duplicate signature of
 * (incident, stage, state version) prevents two workers from being queued for the same state.
 */
public without sharing class NxOpsOrchestrationJob implements Queueable, Database.AllowsCallouts {
    private final Id incidentId;

    public NxOpsOrchestrationJob(Id incidentId) {
        this.incidentId = incidentId;
    }

    public void execute(QueueableContext qc) {
        NxOpsOrchestrator.RunResult r = NxOpsOrchestrator.runStage(incidentId);
        if (r.continueChain) {
            enqueue(incidentId, r.nextStage, r.stateVersion, r.delayMinutes);
        }
    }

    /** @return true when a job was queued */
    public static Boolean enqueue(Id incidentId, String stage, Integer stateVersion, Integer delayMinutes) {
        if (Test.isRunningTest() && System.isQueueable()) {
            return false; // Apex tests cannot chain queueables; each stage is tested directly
        }
        if (Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) {
            return false; // NxOpsOrchestrationSweeper will pick the incident up
        }
        AsyncOptions opts = new AsyncOptions();
        if (delayMinutes != null && delayMinutes > 0) {
            opts.MinimumQueueableDelayInMinutes = Math.min(10, delayMinutes);
        }
        opts.DuplicateSignature = QueueableDuplicateSignature.Builder()
            .addId(incidentId)
            .addString(stage + ':' + stateVersion)
            .build();
        try {
            System.enqueueJob(new NxOpsOrchestrationJob(incidentId), opts);
            return true;
        } catch (DuplicateMessageException e) {
            return false; // an identical worker is already queued
        }
    }
}
