/** Agentforce action (read-only): structured facts about an incident for the agent to explain. */
public with sharing class NxOpsIncidentBriefAction {
    public class Request {
        @InvocableVariable(label='Incident Number' description='Incident number such as INC-00001. Leave blank for the open incidents list.')
        public String incidentNumber;
    }

    public class Response {
        @InvocableVariable(label='Found') public Boolean found;
        @InvocableVariable(label='Brief') public String brief;
        @InvocableVariable(label='Stage') public String stage;
        @InvocableVariable(label='Approval Status') public String approvalStatus;
    }

    @InvocableMethod(label='Meridian: Get Incident Brief' description='Returns facts, agent findings and plan status for a Meridian incident. Changes nothing.')
    public static List<Response> run(List<Request> requests) {
        List<Response> out = new List<Response>();
        for (Request r : requests) {
            out.add(brief(r.incidentNumber));
        }
        return out;
    }

    public static Response brief(String incidentNumber) {
        Response res = new Response();
        if (String.isBlank(incidentNumber)) {
            List<String> lines = new List<String>();
            for (Recovery_Incident__c i : [
                SELECT Name, Severity__c, Status__c, Incident_Type__c, ERP_Order_Id__c, Revenue_At_Risk__c
                FROM Recovery_Incident__c WHERE Status__c NOT IN ('RESOLVED', 'CANCELLED') WITH USER_MODE
                ORDER BY CreatedDate DESC LIMIT 10
            ]) {
                lines.add(i.Name + ' | ' + i.Severity__c + ' | ' + i.Status__c + ' | ' + i.Incident_Type__c + ' | order '
                    + i.ERP_Order_Id__c + ' | revenue at risk $' + (i.Revenue_At_Risk__c == null ? '0' : i.Revenue_At_Risk__c.format()));
            }
            res.found = !lines.isEmpty();
            res.brief = lines.isEmpty() ? 'No open incidents.' : 'OPEN INCIDENTS\n' + String.join(lines, '\n');
            return res;
        }
        List<Recovery_Incident__c> incs = [
            SELECT Id, Name, Incident_Type__c, Severity__c, Status__c, Stage__c, ERP_Order_Id__c, Customer__r.Name,
                Shortfall_Qty__c, Revenue_At_Risk__c, Purchase_Order_Id__c, Supplier_Id__c, Expected_Date__c, Revised_Date__c,
                Last_Error__c, Resolution_Summary__c, Active_Plan__r.Name, Active_Plan__r.Plan_Version__c,
                Active_Plan__r.Strategy_Code__c, Active_Plan__r.Estimated_Cost__c, Active_Plan__r.Approval_Status__c,
                Active_Plan__r.Approval_Tier__c, Active_Plan__r.Status__c
            FROM Recovery_Incident__c WHERE Name = :incidentNumber.trim() WITH USER_MODE LIMIT 1
        ];
        if (incs.isEmpty()) {
            res.found = false;
            res.brief = 'No incident named ' + incidentNumber + ' is visible to you.';
            return res;
        }
        Recovery_Incident__c i = incs[0];
        List<String> lines = new List<String>{
            'FACTS',
            i.Name + ': ' + i.Incident_Type__c + ', severity ' + i.Severity__c + ', status ' + i.Status__c + ' (stage ' + i.Stage__c + ')',
            'Supplier ' + i.Supplier_Id__c + ' PO ' + i.Purchase_Order_Id__c + ': expected ' + i.Expected_Date__c + ', revised ' + i.Revised_Date__c,
            'Order ' + i.ERP_Order_Id__c + ' for ' + i.Customer__r?.Name + ': shortfall ' + i.Shortfall_Qty__c + ' units, revenue at risk $'
                + (i.Revenue_At_Risk__c == null ? '0' : i.Revenue_At_Risk__c.format()),
            'AGENT FINDINGS'
        };
        for (Agent_Task__c t : [
            SELECT Agent_Type__c, Task_Status__c, Summary__c, Stage__c FROM Agent_Task__c WHERE Incident__c = :i.Id
            WITH USER_MODE ORDER BY CreatedDate, Sequence__c
        ]) {
            lines.add('- ' + t.Agent_Type__c + ' [' + t.Stage__c + ', ' + t.Task_Status__c + ']: ' + t.Summary__c);
        }
        if (i.Active_Plan__r != null) {
            lines.add('PLAN');
            lines.add(i.Active_Plan__r.Name + ' v' + i.Active_Plan__r.Plan_Version__c + ' ' + i.Active_Plan__r.Strategy_Code__c + ', cost $'
                + i.Active_Plan__r.Estimated_Cost__c.format() + ', status ' + i.Active_Plan__r.Status__c + ', approval '
                + i.Active_Plan__r.Approval_Status__c + ' (tier ' + i.Active_Plan__r.Approval_Tier__c + ')');
        }
        if (i.Last_Error__c != null) {
            lines.add('LAST ERROR: ' + i.Last_Error__c);
        }
        if (i.Resolution_Summary__c != null) {
            lines.add('RESOLUTION: ' + i.Resolution_Summary__c);
        }
        res.found = true;
        res.brief = String.join(lines, '\n');
        res.stage = i.Stage__c;
        res.approvalStatus = i.Active_Plan__r?.Approval_Status__c;
        return res;
    }
}
