/** Supplier Intelligence: alternate suppliers with contract and approval status. Never invents prices. */
public inherited sharing class NxOpsSupplierAgent implements NxOpsAgent {
    public String agentType() {
        return 'SUPPLIER';
    }

    public NxOpsAgentResult run(NxOpsAgentContext ctx) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType());
        String component = NxOpsJson.str(ctx.classification, 'component_id');
        String primary = ctx.incident.Supplier_Id__c;
        r.input = new Map<String, Object>{ 'component_id' => component, 'exclude_supplier_id' => primary };
        Map<String, Object> res = ctx.client.get(NxOpsEnterpriseClient.ERP, '/v1/suppliers/alternates',
            new Map<String, String>{ 'component_id' => component, 'exclude_supplier_id' => primary });
        List<Object> offers = NxOpsJson.arr(res.get('offers'));
        List<String> eligible = new List<String>();
        List<String> ineligible = new List<String>();
        for (Object o : offers) {
            Map<String, Object> offer = NxOpsJson.obj(o);
            Boolean ok = NxOpsJson.bool(offer, 'approved_vendor') && NxOpsJson.str(offer, 'contract_status') == 'ACTIVE';
            if (ok) {
                eligible.add(NxOpsJson.str(offer, 'supplier_id'));
            } else {
                ineligible.add(NxOpsJson.str(offer, 'supplier_id'));
            }
        }
        r.output = new Map<String, Object>{
            'offers' => offers,
            'eligible_supplier_ids' => eligible,
            'ineligible_supplier_ids' => ineligible,
            'data_provenance' => res.get('data_provenance')
        };
        r.summary = offers.size() + ' alternate supplier(s); eligible: ' + String.join(eligible, ', ')
            + (ineligible.isEmpty() ? '' : '; not eligible (approval/contract): ' + String.join(ineligible, ', ')) + '.';
        return r;
    }
}
