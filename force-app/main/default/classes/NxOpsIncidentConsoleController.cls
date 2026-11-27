/** Controller for the nxOpsIncidentConsole LWC (incident record page + approval center). */
public with sharing class NxOpsIncidentConsoleController {
    public class IncidentView {
        @AuraEnabled public Recovery_Incident__c incident;
        @AuraEnabled public List<Agent_Task__c> tasks;
        @AuraEnabled public Recovery_Plan__c plan;
        @AuraEnabled public List<Recovery_Strategy_Option__c> options;
        @AuraEnabled public List<Plan_Approval__c> approvals;
        @AuraEnabled public List<Execution_Log__c> logs;
        @AuraEnabled public List<Audit_Event__c> audits;
        @AuraEnabled public Boolean canApprove;
    }

    @AuraEnabled
    public static IncidentView getIncidentView(Id incidentId) {
        IncidentView v = new IncidentView();
        v.incident = [
            SELECT Id, Name, Incident_Type__c, Severity__c, Status__c, Stage__c, ERP_Order_Id__c, Customer__r.Name,
                Shortfall_Qty__c, Revenue_At_Risk__c, Supplier_Id__c, Purchase_Order_Id__c, Expected_Date__c, Revised_Date__c,
                Detected_At__c, Resolution_Deadline__c, Resolved_At__c, Resolution_Summary__c, Last_Error__c, Replan_Count__c,
                Duplicate_Event_Count__c, Active_Plan__c, Required_Agents__c
            FROM Recovery_Incident__c WHERE Id = :incidentId WITH USER_MODE
        ];
        v.tasks = [
            SELECT Id, Name, Agent_Type__c, Stage__c, Task_Status__c, Parallel_Group__c, Sequence__c, Round__c, Summary__c,
                Skip_Reason__c, Started_At__c, Completed_At__c, Duration_Ms__c, Tool_Calls__c, Retry_Count__c, Error_Code__c
            FROM Agent_Task__c WHERE Incident__c = :incidentId WITH USER_MODE ORDER BY CreatedDate, Sequence__c
        ];
        v.options = new List<Recovery_Strategy_Option__c>();
        v.approvals = new List<Plan_Approval__c>();
        v.logs = new List<Execution_Log__c>();
        if (v.incident.Active_Plan__c != null) {
            Id planId = v.incident.Active_Plan__c;
            v.plan = [
                SELECT Id, Name, Plan_Version__c, Status__c, Strategy_Code__c, Strategy_Type__c, Estimated_Cost__c,
                    Estimated_Delivery_Date__c, Delay_Days__c, Original_Margin_Pct__c, Revised_Margin_Pct__c, Risk_Level__c,
                    Approval_Tier__c, Approval_Required__c, Approval_Reasons__c, Approval_Status__c, Plan_Hash__c,
                    Compliance_Status__c, Compliance_Findings__c, Finance_Verified__c, Rationale__c, Engine_Version__c
                FROM Recovery_Plan__c WHERE Id = :planId WITH USER_MODE
            ];
            v.options = [
                SELECT Id, Strategy_Code__c, Strategy_Type__c, Rank__c, Feasible__c, Recommended__c, Violations__c,
                    Recovery_Cost__c, ETA__c, Delay_Days__c, Revised_Margin_Pct__c, Risk_Level__c, Objective_Score__c, Rationale__c
                FROM Recovery_Strategy_Option__c WHERE Recovery_Plan__c = :planId WITH USER_MODE
                ORDER BY Feasible__c DESC, Rank__c ASC NULLS LAST, Objective_Score__c
            ];
            v.approvals = [
                SELECT Id, Name, Decision__c, Approver__r.Name, Auto_Approved__c, Comments__c, Plan_Version__c,
                    Approval_Tier__c, Decided_At__c, Valid__c, Recovery_Plan__r.Name
                FROM Plan_Approval__c WHERE Recovery_Plan__r.Incident__c = :incidentId WITH USER_MODE ORDER BY Decided_At__c DESC
            ];
            v.logs = [
                SELECT Id, Name, Action_Type__c, Sequence__c, Execution_Status__c, Attempt_Count__c, External_Reference__c,
                    Response_Summary__c, Error_Code__c, Error_Details__c, Partial_Success_Detected__c, Executed_At__c,
                    Verified_At__c, Recovery_Plan__r.Name
                FROM Execution_Log__c WHERE Incident__c = :incidentId WITH USER_MODE ORDER BY CreatedDate, Sequence__c
            ];
        }
        v.audits = [
            SELECT Id, Name, Category__c, Action__c, Actor__c, Message__c, Occurred_At__c
            FROM Audit_Event__c WHERE Incident__c = :incidentId WITH USER_MODE ORDER BY Occurred_At__c DESC, Name DESC LIMIT 60
        ];
        v.canApprove = v.plan != null && v.plan.Status__c == 'PENDING_APPROVAL'
            && NxOpsApprovalPolicy.canApprove(v.plan.Approval_Tier__c);
        return v;
    }

    @AuraEnabled
    public static NxOpsApprovalService.DecisionResult decide(Id planId, String decision, String comments) {
        try {
            return NxOpsApprovalService.decide(planId, decision, comments, null);
        } catch (NxOpsSecurityException e) {
            throw new AuraHandledException(e.getMessage());
        }
    }
}
