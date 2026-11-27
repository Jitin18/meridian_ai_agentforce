/** Agentforce action (read-only): every evaluated strategy with exact engine figures. */
public with sharing class NxOpsRecoveryOptionsAction {
    public class Request {
        @InvocableVariable(label='Incident Number' required=true) public String incidentNumber;
    }

    public class Response {
        @InvocableVariable(label='Found') public Boolean found;
        @InvocableVariable(label='Options') public String options;
        @InvocableVariable(label='Recommended Strategy') public String recommended;
    }

    @InvocableMethod(label='Meridian: Get Recovery Options' description='Lists evaluated recovery strategies, feasibility, violations, cost, ETA, margin and risk for the active plan. Changes nothing.')
    public static List<Response> run(List<Request> requests) {
        List<Response> out = new List<Response>();
        for (Request r : requests) {
            Response res = new Response();
            List<Recovery_Incident__c> incs = [
                SELECT Active_Plan__c FROM Recovery_Incident__c WHERE Name = :r.incidentNumber WITH USER_MODE LIMIT 1
            ];
            if (incs.isEmpty() || incs[0].Active_Plan__c == null) {
                res.found = false;
                res.options = 'No evaluated plan for ' + r.incidentNumber + '.';
                out.add(res);
                continue;
            }
            List<String> lines = new List<String>{ 'rank | strategy | feasible | cost | ETA | delay | margin | risk | violations' };
            for (Recovery_Strategy_Option__c o : [
                SELECT Rank__c, Strategy_Code__c, Feasible__c, Recovery_Cost__c, ETA__c, Delay_Days__c, Revised_Margin_Pct__c,
                    Risk_Level__c, Violations__c, Recommended__c
                FROM Recovery_Strategy_Option__c WHERE Recovery_Plan__c = :incs[0].Active_Plan__c WITH USER_MODE
                ORDER BY Feasible__c DESC, Rank__c ASC NULLS LAST, Objective_Score__c
            ]) {
                lines.add((o.Rank__c == null ? '-' : String.valueOf(o.Rank__c)) + ' | ' + o.Strategy_Code__c + ' | ' + o.Feasible__c
                    + ' | $' + o.Recovery_Cost__c.format() + ' | ' + o.ETA__c + ' | ' + o.Delay_Days__c + 'd | ' + o.Revised_Margin_Pct__c
                    + '% | ' + o.Risk_Level__c + ' | ' + (o.Violations__c == null ? '' : o.Violations__c));
                if (o.Recommended__c) {
                    res.recommended = o.Strategy_Code__c;
                }
            }
            res.found = true;
            res.options = String.join(lines, '\n');
            out.add(res);
        }
        return out;
    }
}
