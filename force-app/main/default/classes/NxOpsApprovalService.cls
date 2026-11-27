/**
 * Human approval of a specific plan version. Authorization is a custom permission per tier,
 * checked here (server-side), never inferred from UI state or agent output. The decision record
 * stores the plan version and content hash; a later material change invalidates it.
 *
 * Reads run in USER_MODE (the approver must be able to see the plan). Approvers hold read-only
 * sharing on incidents, so the resulting system records (approval, execution logs, incident
 * cursor) are written through NxOpsSystemWriter only AFTER the permission and integrity checks pass.
 */
public with sharing class NxOpsApprovalService {
    public static final Set<String> DECISIONS = new Set<String>{ 'APPROVED', 'REJECTED', 'CHANGES_REQUESTED' };

    public class DecisionResult {
        @AuraEnabled public Boolean success;
        @AuraEnabled public String message;
        @AuraEnabled public String planStatus;
    }

    private static DecisionResult failure(String message, String planStatus) {
        DecisionResult r = new DecisionResult();
        r.success = false;
        r.message = message;
        r.planStatus = planStatus;
        return r;
    }

    public static DecisionResult decide(Id planId, String decision, String comments, List<String> excludeStrategies) {
        if (!DECISIONS.contains(decision)) {
            throw new NxOpsSecurityException('Unsupported decision.');
        }
        Recovery_Plan__c plan = [
            SELECT Id, Name, Incident__c, Plan_Version__c, Status__c, Strategy_Code__c, Estimated_Cost__c,
                Estimated_Delivery_Date__c, Actions_JSON__c, Plan_Hash__c, Approval_Tier__c, Approval_Status__c
            FROM Recovery_Plan__c WHERE Id = :planId WITH USER_MODE
        ];
        Recovery_Incident__c inc = [
            SELECT Id, Name, Stage__c, Active_Plan__c, State_Version__c, Replan_Count__c, Excluded_Strategies__c, Step_Count__c
            FROM Recovery_Incident__c WHERE Id = :plan.Incident__c FOR UPDATE
        ];
        if (plan.Status__c != 'PENDING_APPROVAL' || inc.Active_Plan__c != plan.Id || inc.Stage__c != 'AWAIT_APPROVAL') {
            throw new NxOpsSecurityException('Plan ' + plan.Name + ' is not awaiting approval (status ' + plan.Status__c + ').');
        }
        if (!NxOpsApprovalPolicy.canApprove(plan.Approval_Tier__c)) {
            // Return (not throw) so the audit record commits.
            NxOpsAudit.record(inc.Id, 'SECURITY', 'UNAUTHORIZED_APPROVAL_ATTEMPT', UserInfo.getUserName()
                + ' lacks permission for tier ' + plan.Approval_Tier__c, new Map<String, Object>{ 'plan' => plan.Name });
            return failure('You are not authorized to decide ' + plan.Approval_Tier__c + '-tier plans.', plan.Status__c);
        }
        String hash = NxOpsPlanHasher.hash(plan);
        if (hash != plan.Plan_Hash__c) {
            NxOpsSystemWriter.upd(new Recovery_Plan__c(Id = plan.Id, Status__c = 'BLOCKED', Approval_Status__c = 'INVALIDATED'));
            NxOpsAudit.record(inc.Id, 'SECURITY', 'PLAN_INTEGRITY_FAILURE', 'Plan content does not match its hash; decision refused.', null);
            return failure('Plan integrity check failed; the plan was modified after it was proposed.', 'BLOCKED');
        }
        if (decision != 'APPROVED' && String.isBlank(comments)) {
            throw new NxOpsSecurityException('Comments are required to reject or request changes.');
        }
        NxOpsSystemWriter.ins(new Plan_Approval__c(Recovery_Plan__c = plan.Id, Decision__c = decision, Approver__c = UserInfo.getUserId(),
            Comments__c = NxOpsJson.truncate(comments, 4000), Plan_Version__c = plan.Plan_Version__c, Plan_Hash__c = hash,
            Approval_Tier__c = plan.Approval_Tier__c, Decided_At__c = System.now(), Valid__c = decision == 'APPROVED'));

        Recovery_Incident__c upd = new Recovery_Incident__c(Id = inc.Id,
            State_Version__c = NxOpsOrchestrator.nz(inc.State_Version__c) + 1);
        DecisionResult res = new DecisionResult();
        res.success = true;
        if (decision == 'APPROVED') {
            NxOpsSystemWriter.upd(new Recovery_Plan__c(Id = plan.Id, Status__c = 'APPROVED', Approval_Status__c = 'APPROVED'));
            NxOpsSystemWriter.insAll(NxOpsExecutionAgent.buildLogs(plan));
            upd.Stage__c = 'EXECUTE';
            upd.Status__c = 'EXECUTING';
            res.planStatus = 'APPROVED';
            res.message = 'Plan v' + plan.Plan_Version__c + ' approved; execution started.';
        } else if (decision == 'REJECTED') {
            NxOpsSystemWriter.upd(new Recovery_Plan__c(Id = plan.Id, Status__c = 'REJECTED', Approval_Status__c = 'REJECTED'));
            upd.Stage__c = 'HALTED';
            upd.Status__c = 'ESCALATED';
            upd.Last_Error__c = 'Plan rejected by ' + UserInfo.getName();
            res.planStatus = 'REJECTED';
            res.message = 'Plan rejected; incident escalated for manual handling.';
        } else {
            NxOpsSystemWriter.upd(new Recovery_Plan__c(Id = plan.Id, Status__c = 'CHANGES_REQUESTED', Approval_Status__c = 'CHANGES_REQUESTED'));
            Set<String> excluded = new Set<String>();
            if (String.isNotBlank(inc.Excluded_Strategies__c)) {
                excluded.addAll(inc.Excluded_Strategies__c.split(';'));
            }
            excluded.add(plan.Strategy_Code__c);
            if (excludeStrategies != null) {
                excluded.addAll(excludeStrategies);
            }
            Integer replans = NxOpsOrchestrator.nz(inc.Replan_Count__c);
            upd.Excluded_Strategies__c = NxOpsJson.truncate(String.join(new List<String>(excluded), ';'), 255);
            if (replans >= NxOpsSettings.intValue('Max_Replans', 2)) {
                upd.Stage__c = 'HALTED';
                upd.Status__c = 'ESCALATED';
                upd.Last_Error__c = 'Changes requested but replan limit reached.';
            } else {
                upd.Replan_Count__c = replans + 1;
                upd.Stage__c = 'INVESTIGATE';
                upd.Status__c = 'INVESTIGATING';
            }
            res.planStatus = 'CHANGES_REQUESTED';
            res.message = 'Changes requested; Meridian will refresh data and propose the next-best feasible plan.';
        }
        NxOpsSystemWriter.upd(upd);
        NxOpsAudit.record(inc.Id, 'APPROVAL', 'PLAN_' + decision, res.message, new Map<String, Object>{
            'plan' => plan.Name, 'version' => plan.Plan_Version__c, 'hash' => hash, 'tier' => plan.Approval_Tier__c });
        if (NxOpsOrchestrator.RUNNABLE.contains(upd.Stage__c)) {
            NxOpsOrchestrationJob.enqueue(inc.Id, upd.Stage__c, upd.State_Version__c.intValue(), 0);
        }
        return res;
    }
}
