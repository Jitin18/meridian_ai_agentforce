/**
 * Builds the optimization request from agent findings (evidence), calls the deterministic engine,
 * and maps the result to a versioned Recovery_Plan__c plus every candidate option. Selection is
 * the engine's ranking minus strategies a reviewer excluded; infeasible options can never be chosen.
 */
public inherited sharing class NxOpsStrategyService {
    public class Result {
        public Recovery_Plan__c plan;
        public List<Recovery_Strategy_Option__c> options = new List<Recovery_Strategy_Option__c>();
        public Map<String, Object> engineResponse = new Map<String, Object>();
        public String failure;
    }

    public static Map<String, Object> buildRequest(NxOpsAgentContext ctx, Date evaluationDate) {
        Map<String, Object> cls = ctx.classification;
        Map<String, Object> inv = ctx.finding('INVENTORY');
        Map<String, Object> cust = ctx.finding('CUSTOMER');
        List<Object> positions = new List<Object>();
        for (Object o : NxOpsJson.arr(inv.get('positions'))) {
            Map<String, Object> p = NxOpsJson.obj(o);
            positions.add(new Map<String, Object>{ 'warehouse_id' => p.get('warehouse_id'), 'atp' => p.get('atp') });
        }
        Decimal orderedQty = NxOpsJson.dec(cls, 'ordered_qty');
        Recovery_Incident__c inc = ctx.incident;
        return new Map<String, Object>{
            'incident_id' => inc.Name,
            'evaluation_date' => String.valueOf(evaluationDate),
            'product_id' => inc.Product_Id__c,
            'component_id' => cls.get('component_id'),
            'shortfall_qty' => inc.Shortfall_Qty__c.intValue(),
            'need_by_date' => cust.get('promised_date'),
            'destination_warehouse_id' => cls.get('ship_from_warehouse_id'),
            'delayed_supply' => new Map<String, Object>{
                'po_id' => inc.Purchase_Order_Id__c,
                'supplier_id' => inc.Supplier_Id__c,
                'revised_available_date' => String.valueOf(inc.Revised_Date__c != null ? inc.Revised_Date__c : inc.Expected_Date__c),
                'production_lead_days' => cls.get('production_lead_days'),
                'reliability_score' => 0.91
            },
            'inventory_positions' => positions,
            'transfer_quotes' => NxOpsJson.arr(ctx.finding('LOGISTICS').get('quotes')),
            'supplier_offers' => NxOpsJson.arr(ctx.finding('SUPPLIER').get('offers')),
            'financials' => new Map<String, Object>{
                'order_revenue' => cust.get('order_revenue'),
                'base_fulfillment_cost' => (orderedQty * NxOpsJson.dec(cls, 'unit_standard_cost')).setScale(2),
                'ordered_qty' => orderedQty.intValue(),
                'sla_penalty_per_day' => cust.get('sla_penalty_per_day')
            },
            'constraints' => new Map<String, Object>{
                'max_delay_days' => NxOpsJson.intVal(cust, 'max_delay_days'),
                'min_margin_pct' => NxOpsSettings.decValue('Min_Margin_Pct', 15),
                'risk_tolerance' => NxOpsSettings.decValue('Risk_Tolerance', 0.5)
            }
        };
    }

    public static Result plan(NxOpsAgentContext ctx, Integer version, Date evaluationDate) {
        Result res = new Result();
        Map<String, Object> cust = ctx.finding('CUSTOMER');
        List<String> missing = new List<String>();
        if (!ctx.findings.containsKey('INVENTORY')) {
            missing.add('inventory findings');
        }
        if (!NxOpsJson.bool(cust, 'commitment_found')) {
            missing.add('Salesforce delivery commitment');
        } else if (NxOpsJson.dec(cust, 'order_revenue') == null || NxOpsJson.dec(cust, 'order_revenue') <= 0) {
            missing.add('Salesforce order revenue');
        }
        if (ctx.incident.Shortfall_Qty__c == null || ctx.incident.Shortfall_Qty__c <= 0) {
            missing.add('shortfall quantity');
        }
        if (!missing.isEmpty()) {
            res.failure = 'Missing data, human review required: ' + String.join(missing, ', ') + '.';
            return res;
        }
        Map<String, Object> req = buildRequest(ctx, evaluationDate);
        return fromEngineResponse(ctx, version,
            ctx.client.post(NxOpsEnterpriseClient.ENGINE, '/v1/strategies/evaluate', req, null));
    }

    /** Maps an engine response to a plan + options. Pure (no callouts, no DML). */
    public static Result fromEngineResponse(NxOpsAgentContext ctx, Integer version, Map<String, Object> engineResponse) {
        Result res = new Result();
        res.engineResponse = engineResponse;
        Map<String, Object> cust = ctx.finding('CUSTOMER');
        Set<String> excluded = new Set<String>();
        if (String.isNotBlank(ctx.incident.Excluded_Strategies__c)) {
            excluded.addAll(ctx.incident.Excluded_Strategies__c.split(';'));
        }
        Map<String, Object> selected;
        for (Object o : NxOpsJson.arr(res.engineResponse.get('strategies'))) {
            Map<String, Object> s = NxOpsJson.obj(o);
            Boolean feasible = NxOpsJson.bool(s, 'feasible');
            String code = NxOpsJson.str(s, 'strategy_code');
            if (selected == null && feasible && !excluded.contains(code)) {
                selected = s;
            }
            res.options.add(new Recovery_Strategy_Option__c(
                Name = code.left(80),
                Strategy_Code__c = code,
                Strategy_Type__c = NxOpsJson.str(s, 'strategy_type'),
                Rank__c = NxOpsJson.dec(s, 'rank'),
                Feasible__c = feasible,
                Violations__c = NxOpsJson.truncate(String.join(toStrings(NxOpsJson.arr(s.get('violations'))), ';'), 255),
                Recovery_Cost__c = NxOpsJson.dec(s, 'recovery_cost'),
                ETA__c = NxOpsJson.dateVal(s, 'eta_date'),
                Delay_Days__c = NxOpsJson.dec(s, 'delay_days'),
                Revised_Margin_Pct__c = NxOpsJson.dec(s, 'revised_margin_pct'),
                Risk_Level__c = NxOpsJson.str(s, 'risk_level'),
                Risk_Pct__c = NxOpsJson.dec(s, 'risk_pct'),
                Objective_Score__c = NxOpsJson.dec(s, 'objective_score'),
                Cost_Breakdown_JSON__c = NxOpsJson.truncate(JSON.serialize(s.get('cost_breakdown')), 32000),
                Rationale__c = NxOpsJson.truncate(NxOpsJson.str(s, 'rationale'), 255)
            ));
        }
        if (selected == null) {
            res.failure = 'No feasible strategy satisfies the hard constraints'
                + (excluded.isEmpty() ? '' : ' (excluding ' + String.join(new List<String>(excluded), ', ') + ')')
                + '; human decision required.';
            return res;
        }
        String selectedCode = NxOpsJson.str(selected, 'strategy_code');
        for (Recovery_Strategy_Option__c o : res.options) {
            o.Recommended__c = o.Strategy_Code__c == selectedCode;
        }
        List<Object> actions = NxOpsJson.arr(selected.get('actions')).clone();
        String tier = NxOpsJson.str(cust, 'service_tier');
        Integer delay = NxOpsJson.intVal(selected, 'delay_days');
        if (tier == 'STRATEGIC' || tier == 'PREFERRED' || delay > 0) {
            actions.add(new Map<String, Object>{ 'seq' => actions.size() + 1, 'action_type' => 'CREATE_CASE', 'params' =>
                new Map<String, Object>{ 'account_id' => cust.get('account_id'), 'purpose' => 'ACCOUNT_TEAM_NOTIFICATION' } });
        }
        Recovery_Plan__c p = new Recovery_Plan__c(
            Incident__c = ctx.incident.Id,
            Plan_Version__c = version,
            Plan_Key__c = ctx.incident.Id + '|v' + version,
            Status__c = 'DRAFT',
            Strategy_Code__c = selectedCode,
            Strategy_Type__c = NxOpsJson.str(selected, 'strategy_type'),
            Estimated_Cost__c = NxOpsJson.dec(selected, 'recovery_cost'),
            Estimated_Delivery_Date__c = NxOpsJson.dateVal(selected, 'eta_date'),
            Delay_Days__c = delay,
            Original_Margin_Pct__c = NxOpsJson.dec(selected, 'original_margin_pct'),
            Revised_Margin_Pct__c = NxOpsJson.dec(selected, 'revised_margin_pct'),
            Revenue_At_Risk__c = ctx.incident.Revenue_At_Risk__c,
            Risk_Level__c = NxOpsJson.str(selected, 'risk_level'),
            Risk_Pct__c = NxOpsJson.dec(selected, 'risk_pct'),
            Objective_Score__c = NxOpsJson.dec(selected, 'objective_score'),
            Actions_JSON__c = JSON.serialize(actions),
            Engine_Version__c = NxOpsJson.str(res.engineResponse, 'engine_version'),
            Engine_Input_Hash__c = NxOpsJson.str(res.engineResponse, 'input_hash'),
            Rationale__c = NxOpsJson.truncate(NxOpsJson.str(selected, 'rationale') + '\nObjective: '
                + NxOpsJson.str(res.engineResponse, 'objective_function') + '\nCost lines: '
                + JSON.serialize(selected.get('cost_breakdown')), 32000)
        );
        p.Plan_Hash__c = NxOpsPlanHasher.hash(p);
        res.plan = p;
        return res;
    }

    private static List<String> toStrings(List<Object> items) {
        List<String> out = new List<String>();
        for (Object o : items) {
            out.add(String.valueOf(o));
        }
        return out;
    }
}
