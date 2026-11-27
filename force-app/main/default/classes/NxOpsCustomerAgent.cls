/** Customer Impact: Salesforce-native view of the affected account, order, commitment and open cases. */
public inherited sharing class NxOpsCustomerAgent implements NxOpsAgent {
    public String agentType() {
        return 'CUSTOMER';
    }

    public NxOpsAgentResult run(NxOpsAgentContext ctx) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType());
        String erpOrder = ctx.incident.ERP_Order_Id__c;
        r.input = new Map<String, Object>{ 'erp_order_id' => erpOrder };
        List<Delivery_Commitment__c> dcs = [
            SELECT Id, Account__c, Account__r.Name, Order__c, Order__r.OrderNumber, Order__r.TotalAmount,
                Promised_Date__c, Service_Tier__c, SLA_Penalty_Per_Day__c, Max_Delay_Days__c, Committed_Quantity__c
            FROM Delivery_Commitment__c WHERE ERP_Order_Id__c = :erpOrder LIMIT 1
        ];
        if (dcs.isEmpty()) {
            r.output = new Map<String, Object>{ 'commitment_found' => false };
            r.summary = 'No Salesforce delivery commitment found for ' + erpOrder + '.';
            return r;
        }
        Delivery_Commitment__c dc = dcs[0];
        Integer openCases = [SELECT COUNT() FROM Case WHERE AccountId = :dc.Account__c AND IsClosed = false];
        Integer prodLead = NxOpsJson.intVal(ctx.classification, 'production_lead_days');
        Date revisedReady = ctx.incident.Revised_Date__c == null ? null
            : ctx.incident.Revised_Date__c.addDays(prodLead == null ? 0 : prodLead);
        Boolean slaAtRisk = revisedReady != null && dc.Promised_Date__c != null && revisedReady > dc.Promised_Date__c;
        r.output = new Map<String, Object>{
            'commitment_found' => true,
            'account_id' => dc.Account__c,
            'account_name' => dc.Account__r.Name,
            'order_id' => dc.Order__c,
            'order_number' => dc.Order__r?.OrderNumber,
            'order_revenue' => dc.Order__r?.TotalAmount,
            'promised_date' => String.valueOf(dc.Promised_Date__c),
            'service_tier' => dc.Service_Tier__c,
            'sla_penalty_per_day' => dc.SLA_Penalty_Per_Day__c,
            'max_delay_days' => dc.Max_Delay_Days__c,
            'open_case_count' => openCases,
            'ready_date_if_waiting' => String.valueOf(revisedReady),
            'sla_at_risk' => slaAtRisk
        };
        r.summary = dc.Account__r.Name + ' (' + dc.Service_Tier__c + '), promised ' + dc.Promised_Date__c
            + (slaAtRisk ? '; SLA AT RISK if we wait (ready ' + revisedReady + ')' : '; SLA not at risk') + '.';
        return r;
    }
}
