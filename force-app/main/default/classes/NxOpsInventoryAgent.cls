/** Inventory Intelligence: available-to-promise across the network, physical vs available. */
public inherited sharing class NxOpsInventoryAgent implements NxOpsAgent {
    public String agentType() {
        return 'INVENTORY';
    }

    public NxOpsAgentResult run(NxOpsAgentContext ctx) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType());
        String product = ctx.incident.Product_Id__c;
        String destination = NxOpsJson.str(ctx.classification, 'ship_from_warehouse_id');
        Integer shortfall = ctx.incident.Shortfall_Qty__c == null ? 0 : ctx.incident.Shortfall_Qty__c.intValue();
        r.input = new Map<String, Object>{ 'product_id' => product, 'exclude_warehouse_id' => destination,
            'shortfall_qty' => shortfall };

        Map<String, Object> res = ctx.client.get(NxOpsEnterpriseClient.ERP, '/v1/inventory/atp',
            new Map<String, String>{ 'product_id' => product, 'exclude_warehouse_id' => destination });
        Integer totalAtp = 0;
        Integer totalOnHand = 0;
        List<String> sources = new List<String>();
        List<Object> positions = NxOpsJson.arr(res.get('positions'));
        for (Object o : positions) {
            Map<String, Object> p = NxOpsJson.obj(o);
            Integer atp = NxOpsJson.intVal(p, 'atp');
            totalAtp += atp;
            totalOnHand += NxOpsJson.intVal(p, 'on_hand');
            if (atp > 0) {
                sources.add(NxOpsJson.str(p, 'warehouse_id'));
            }
        }
        sources.sort();
        r.output = new Map<String, Object>{
            'positions' => positions,
            'total_transferable_atp' => totalAtp,
            'total_on_hand' => totalOnHand,
            'shortfall_qty' => shortfall,
            'sufficient' => totalAtp >= shortfall,
            'source_warehouse_ids' => sources,
            'destination_warehouse_id' => destination,
            'formula' => res.get('formula'),
            'data_provenance' => res.get('data_provenance')
        };
        r.summary = 'Transferable ATP ' + totalAtp + ' of ' + shortfall + ' needed across ' + sources.size()
            + ' warehouse(s); physical on-hand ' + totalOnHand + '.';
        return r;
    }
}
