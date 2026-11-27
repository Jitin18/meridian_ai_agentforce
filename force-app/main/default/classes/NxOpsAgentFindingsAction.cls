/** Agentforce action (read-only): one specialist agent's structured output for an incident. */
public with sharing class NxOpsAgentFindingsAction {
    public static final Set<String> AGENTS = new Set<String>{
        'ORCHESTRATOR', 'INVENTORY', 'SUPPLIER', 'LOGISTICS', 'FINANCE', 'CUSTOMER', 'COMPLIANCE', 'EXECUTION' };

    public class Request {
        @InvocableVariable(label='Incident Number' required=true) public String incidentNumber;
        @InvocableVariable(label='Agent Type' required=true description='INVENTORY, SUPPLIER, LOGISTICS, FINANCE, CUSTOMER, COMPLIANCE, EXECUTION or ORCHESTRATOR') public String agentType;
    }

    public class Response {
        @InvocableVariable(label='Found') public Boolean found;
        @InvocableVariable(label='Summary') public String summary;
        @InvocableVariable(label='Findings JSON') public String findingsJson;
    }

    @InvocableMethod(label='Meridian: Get Agent Findings' description='Returns the latest structured findings from one Meridian specialist agent. Changes nothing.')
    public static List<Response> run(List<Request> requests) {
        List<Response> out = new List<Response>();
        for (Request r : requests) {
            Response res = new Response();
            String agent = r.agentType == null ? '' : r.agentType.trim().toUpperCase();
            if (!AGENTS.contains(agent)) {
                res.found = false;
                res.summary = 'Unknown agent type.';
                out.add(res);
                continue;
            }
            List<Agent_Task__c> tasks = [
                SELECT Summary__c, Output_Payload__c, Task_Status__c FROM Agent_Task__c
                WHERE Incident__r.Name = :r.incidentNumber AND Agent_Type__c = :agent WITH USER_MODE
                ORDER BY CreatedDate DESC LIMIT 1
            ];
            res.found = !tasks.isEmpty();
            res.summary = tasks.isEmpty() ? 'No findings from ' + agent + ' yet.' : tasks[0].Task_Status__c + ': ' + tasks[0].Summary__c;
            res.findingsJson = tasks.isEmpty() ? null : NxOpsJson.truncate(tasks[0].Output_Payload__c, 20000);
            out.add(res);
        }
        return out;
    }
}
