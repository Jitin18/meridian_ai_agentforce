/**
 * Deterministic, context-aware routing. Business rules that decide WHICH agents run and when to
 * skip them are code, not prompts, so they are testable and cannot be talked out of by an LLM.
 */
public inherited sharing class NxOpsRouter {
    public static final String VERSION = 'routing-1.0';

    /** Dependency groups: agents inside a group are independent; a group may use earlier groups' output. */
    public static List<List<String>> investigationGroups(String incidentType) {
        switch on incidentType {
            when 'SUPPLIER_DELAY', 'INVENTORY_SHORTAGE' {
                return new List<List<String>>{
                    new List<String>{ 'INVENTORY', 'CUSTOMER' },
                    new List<String>{ 'SUPPLIER', 'LOGISTICS' }
                };
            }
            when 'SLA_RISK' {
                return new List<List<String>>{ new List<String>{ 'CUSTOMER', 'INVENTORY' }, new List<String>{ 'LOGISTICS' } };
            }
            when else {
                return new List<List<String>>{ new List<String>{ 'CUSTOMER' } };
            }
        }
    }

    public static List<String> requiredAgents(String incidentType) {
        List<String> out = new List<String>();
        for (List<String> g : investigationGroups(incidentType)) {
            out.addAll(g);
        }
        out.addAll(new List<String>{ 'FINANCE', 'COMPLIANCE', 'EXECUTION' });
        return out;
    }

    /** Returns a reason to skip an agent, or null to run it. */
    public static String skipReason(String agent, NxOpsAgentContext ctx) {
        Map<String, Object> inv = ctx.finding('INVENTORY');
        if (agent == 'SUPPLIER' && NxOpsJson.bool(inv, 'sufficient')) {
            return 'Transferable ATP (' + inv.get('total_transferable_atp') + ') covers the shortfall; supplier investigation not required.';
        }
        if (agent == 'LOGISTICS' && inv.containsKey('source_warehouse_ids') && NxOpsJson.arr(inv.get('source_warehouse_ids')).isEmpty()) {
            return 'No other warehouse has available-to-promise stock; no transfer lanes to quote.';
        }
        if (agent == 'CUSTOMER' && String.isBlank(ctx.incident.ERP_Order_Id__c)) {
            return 'No customer order is linked to this incident.';
        }
        return null;
    }

    public static NxOpsAgent agentFor(String agent) {
        switch on agent {
            when 'INVENTORY' { return new NxOpsInventoryAgent(); }
            when 'SUPPLIER' { return new NxOpsSupplierAgent(); }
            when 'LOGISTICS' { return new NxOpsLogisticsAgent(); }
            when 'CUSTOMER' { return new NxOpsCustomerAgent(); }
            when else { throw new NxOpsSecurityException('Agent not routable: ' + agent); }
        }
    }

    public static String severity(Decimal revenueAtRisk, Integer delayDays, String serviceTier) {
        if (revenueAtRisk >= 100000 || (serviceTier == 'STRATEGIC' && delayDays > 7)) {
            return 'CRITICAL';
        }
        if (serviceTier == 'STRATEGIC' || delayDays > 3 || revenueAtRisk >= 25000) {
            return 'HIGH';
        }
        return delayDays > 0 ? 'MEDIUM' : 'LOW';
    }
}
