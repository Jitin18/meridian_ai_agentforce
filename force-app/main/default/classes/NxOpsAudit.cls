/** Builds append-only audit records. Callers insert them in their commit phase. */
public without sharing class NxOpsAudit {
    public static Audit_Event__c build(Id incidentId, String category, String action, String message, Object details) {
        return new Audit_Event__c(
            Incident__c = incidentId,
            Category__c = category,
            Action__c = NxOpsJson.truncate(action, 80),
            Actor__c = NxOpsJson.truncate(UserInfo.getUserName(), 120),
            Message__c = NxOpsJson.truncate(message, 255),
            Details_JSON__c = details == null ? null : NxOpsJson.truncate(JSON.serialize(details), 32000),
            Occurred_At__c = System.now()
        );
    }

    public static void record(Id incidentId, String category, String action, String message, Object details) {
        insert build(incidentId, category, action, message, details);
    }
}
