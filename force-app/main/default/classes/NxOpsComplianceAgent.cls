/**
 * Compliance & Policy: deterministic enforcement of procurement, inventory and customer policies.
 * Each finding cites a policy section (docs/policies/*). The Agentforce agent may explain these
 * findings with retrieved policy text, but its view is never the authorization for an action.
 */
public inherited sharing class NxOpsComplianceAgent implements NxOpsAgent {
    public String agentType() {
        return 'COMPLIANCE';
    }

    public NxOpsAgentResult run(NxOpsAgentContext ctx) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType());
        Recovery_Plan__c p = ctx.plan;
        List<Object> actions = (List<Object>) JSON.deserializeUntyped(p.Actions_JSON__c);
        Map<String, Map<String, Object>> offers = new Map<String, Map<String, Object>>();
        for (Object o : NxOpsJson.arr(ctx.finding('SUPPLIER').get('offers'))) {
            Map<String, Object> offer = NxOpsJson.obj(o);
            offers.put(NxOpsJson.str(offer, 'supplier_id'), offer);
        }
        Map<String, Integer> atp = new Map<String, Integer>();
        for (Object o : NxOpsJson.arr(ctx.finding('INVENTORY').get('positions'))) {
            Map<String, Object> pos = NxOpsJson.obj(o);
            atp.put(NxOpsJson.str(pos, 'warehouse_id'), NxOpsJson.intVal(pos, 'atp'));
        }
        String destination = NxOpsJson.str(ctx.classification, 'ship_from_warehouse_id');
        List<Object> findings = new List<Object>();
        Boolean pass = true;
        Boolean substitution = false;
        for (Object ao : actions) {
            Map<String, Object> a = NxOpsJson.obj(ao);
            Map<String, Object> params = NxOpsJson.obj(a.get('params'));
            String type = NxOpsJson.str(a, 'action_type');
            if (type == 'CREATE_PURCHASE_ORDER') {
                substitution = true;
                String sid = NxOpsJson.str(params, 'supplier_id');
                Map<String, Object> offer = offers.get(sid);
                Boolean approved = offer != null && NxOpsJson.bool(offer, 'approved_vendor');
                Date validUntil = offer == null ? null : NxOpsJson.dateVal(offer, 'contract_valid_until');
                Boolean contractOk = offer != null && NxOpsJson.str(offer, 'contract_status') == 'ACTIVE'
                    && validUntil != null && validUntil >= p.Estimated_Delivery_Date__c;
                Integer qty = NxOpsJson.intVal(params, 'quantity');
                Boolean capacityOk = offer != null && qty <= NxOpsJson.intVal(offer, 'max_qty');
                findings.add(rule('PROC-3.1', 'Approved vendor list', approved, sid + (approved ? ' is' : ' is NOT') + ' an approved vendor'));
                findings.add(rule('PROC-3.2', 'Active contract through delivery', contractOk, sid + ' contract valid until ' + validUntil));
                findings.add(rule('PROC-3.4', 'Supplier capacity', capacityOk, qty + ' units requested from ' + sid));
                pass = pass && approved && contractOk && capacityOk;
            } else if (type == 'TRANSFER_INVENTORY') {
                String src = NxOpsJson.str(params, 'from_warehouse_id');
                Integer qty = NxOpsJson.intVal(params, 'quantity');
                Integer available = atp.containsKey(src) ? atp.get(src) : 0;
                Boolean atpOk = qty <= available;
                Boolean destOk = NxOpsJson.str(params, 'to_warehouse_id') == destination;
                findings.add(rule('INV-2.1', 'Transfer within available-to-promise', atpOk, qty + ' of ' + available + ' ATP at ' + src));
                findings.add(rule('INV-2.3', 'Transfer to fulfilling warehouse', destOk, 'destination ' + NxOpsJson.str(params, 'to_warehouse_id')));
                pass = pass && atpOk && destOk;
            }
        }
        Boolean feasible = p.Strategy_Code__c != null;
        Integer delay = p.Delay_Days__c == null ? 0 : p.Delay_Days__c.intValue();
        Integer maxDelay = NxOpsJson.intVal(ctx.finding('CUSTOMER'), 'max_delay_days');
        Boolean slaOk = maxDelay == null || delay <= maxDelay;
        findings.add(rule('CUST-4.2', 'Delivery commitment honoured', slaOk, delay + ' day(s) delay vs ' + maxDelay + ' allowed'));
        pass = pass && slaOk && feasible;
        r.output = new Map<String, Object>{
            'status' => pass ? 'PASS' : 'FAIL',
            'findings' => findings,
            'supplier_substitution' => substitution,
            'commitment_change' => delay > 0
        };
        r.summary = 'Compliance ' + (pass ? 'PASS' : 'FAIL') + ' on ' + findings.size() + ' rule check(s)'
            + (substitution ? '; supplier substitution requires approval (PROC-3.5).' : '.');
        return r;
    }

    private static Map<String, Object> rule(String code, String name, Boolean passed, String detail) {
        return new Map<String, Object>{
            'rule' => code, 'name' => name, 'passed' => passed, 'detail' => detail,
            'citation' => 'docs/policies/enterprise-recovery-policy.md#' + code.toLowerCase()
        };
    }
}
