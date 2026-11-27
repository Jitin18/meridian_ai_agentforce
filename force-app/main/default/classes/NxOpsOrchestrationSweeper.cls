/**
 * Durable-execution safety net. Re-queues incidents sitting in a runnable stage with no progress
 * for STALE_MINUTES (worker crash, limit exhaustion, org maintenance). Safe to run repeatedly:
 * stage execution is version-checked and actions are idempotent.
 *   System.schedule('Meridian sweeper', '0 0,15,30,45 * * * ?', new NxOpsOrchestrationSweeper());
 */
public without sharing class NxOpsOrchestrationSweeper implements Schedulable {
    public static final Integer STALE_MINUTES = 15;

    public void execute(SchedulableContext sc) {
        sweep();
    }

    public static Integer sweep() {
        Datetime cutoff = System.now().addMinutes(-STALE_MINUTES);
        Integer queued = 0;
        for (Recovery_Incident__c inc : [
            SELECT Id, Stage__c, State_Version__c FROM Recovery_Incident__c
            WHERE Stage__c IN :NxOpsOrchestrator.RUNNABLE AND LastModifiedDate < :cutoff
            ORDER BY LastModifiedDate LIMIT 40
        ]) {
            if (NxOpsOrchestrationJob.enqueue(inc.Id, inc.Stage__c, NxOpsOrchestrator.nz(inc.State_Version__c), 0)) {
                queued++;
            }
        }
        return queued;
    }
}
