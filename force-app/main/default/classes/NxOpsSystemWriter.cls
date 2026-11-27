/**
 * Narrow system-context DML used by services that have ALREADY authorized the caller
 * (e.g. NxOpsApprovalService after the tier permission and plan-hash checks). Not exposed to
 * LWC, Flow or agents.
 */
public without sharing class NxOpsSystemWriter {
    public static void ins(SObject record) {
        insert record;
    }

    public static void insAll(List<SObject> records) {
        insert records;
    }

    public static void upd(SObject record) {
        update record;
    }
}
