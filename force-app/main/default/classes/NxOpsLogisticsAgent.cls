/** Logistics Optimization: freight quotes for transfers from source warehouses to the ship-from site. */
public inherited sharing class NxOpsLogisticsAgent implements NxOpsAgent {
    public String agentType() {
        return 'LOGISTICS';
    }

    public NxOpsAgentResult run(NxOpsAgentContext ctx) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType());
        Map<String, Object> inv = ctx.finding('INVENTORY');
        String destination = NxOpsJson.str(inv, 'destination_warehouse_id');
        List<String> sources = new List<String>();
        for (Object s : NxOpsJson.arr(inv.get('source_warehouse_ids'))) {
            sources.add(String.valueOf(s));
        }
        r.input = new Map<String, Object>{ 'to_warehouse_id' => destination, 'from_warehouse_ids' => sources };
        Map<String, Object> res = ctx.client.get(NxOpsEnterpriseClient.ERP, '/v1/logistics/quotes',
            new Map<String, String>{ 'to_warehouse_id' => destination, 'from_warehouse_ids' => String.join(sources, ',') });
        List<Object> quotes = NxOpsJson.arr(res.get('quotes'));
        String cheapest;
        Decimal best;
        for (Object o : quotes) {
            Map<String, Object> q = NxOpsJson.obj(o);
            Decimal cpu = NxOpsJson.dec(q, 'cost_per_unit');
            if (best == null || cpu < best) {
                best = cpu;
                cheapest = NxOpsJson.str(q, 'from_warehouse_id') + ' via ' + NxOpsJson.str(q, 'carrier');
            }
        }
        r.output = new Map<String, Object>{ 'quotes' => quotes, 'data_provenance' => res.get('data_provenance') };
        r.summary = quotes.size() + ' lane quote(s) to ' + destination
            + (cheapest == null ? '.' : '; lowest variable cost ' + cheapest + ' at $' + best + '/unit.');
        return r;
    }
}
