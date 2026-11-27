/**
 * Financial Risk: independently recomputes margin impact of the selected plan from source figures
 * (Salesforce order revenue, ERP standard cost) and compares with the engine. A mismatch or a
 * revenue conflict between systems blocks automation and escalates to a human.
 */
public inherited sharing class NxOpsFinanceAgent implements NxOpsAgent {
    public String agentType() {
        return 'FINANCE';
    }

    public static Decimal marginPct(Decimal revenue, Decimal cost) {
        return ((revenue - cost) / revenue * 100).setScale(2, System.RoundingMode.HALF_UP);
    }

    public NxOpsAgentResult run(NxOpsAgentContext ctx) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType());
        Recovery_Plan__c p = ctx.plan;
        Map<String, Object> cust = ctx.finding('CUSTOMER');
        Decimal sfRevenue = NxOpsJson.dec(cust, 'order_revenue');
        Decimal orderedQty = NxOpsJson.dec(ctx.classification, 'ordered_qty');
        Decimal unitPrice = NxOpsJson.dec(ctx.classification, 'unit_price');
        Decimal unitCost = NxOpsJson.dec(ctx.classification, 'unit_standard_cost');
        Decimal erpRevenue = (orderedQty * unitPrice).setScale(2);
        Decimal baseCost = (orderedQty * unitCost).setScale(2);
        Decimal recovery = p.Estimated_Cost__c;
        Decimal original = marginPct(sfRevenue, baseCost);
        Decimal revised = marginPct(sfRevenue, baseCost + recovery);
        Decimal conflictPct = ((sfRevenue - erpRevenue).abs() / erpRevenue * 100).setScale(2, System.RoundingMode.HALF_UP);
        Decimal conflictThreshold = NxOpsSettings.decValue('Revenue_Conflict_Pct', 1);
        List<String> issues = new List<String>();
        if ((original - p.Original_Margin_Pct__c).abs() > 0.01 || (revised - p.Revised_Margin_Pct__c).abs() > 0.01) {
            issues.add('ENGINE_MARGIN_MISMATCH');
        }
        if (conflictPct > conflictThreshold) {
            issues.add('REVENUE_CONFLICT_SF_VS_ERP');
        }
        r.input = new Map<String, Object>{ 'plan_version' => p.Plan_Version__c, 'strategy' => p.Strategy_Code__c };
        r.output = new Map<String, Object>{
            'verified' => issues.isEmpty(),
            'issues' => issues,
            'salesforce_order_revenue' => sfRevenue,
            'erp_order_revenue' => erpRevenue,
            'revenue_conflict_pct' => conflictPct,
            'base_fulfillment_cost' => baseCost,
            'recovery_cost' => recovery,
            'original_margin_pct' => original,
            'revised_margin_pct' => revised,
            'margin_erosion_pts' => original - revised,
            'revenue_at_risk' => ctx.incident.Revenue_At_Risk__c,
            'formulas' => new Map<String, Object>{
                'margin_pct' => '(revenue - cost) / revenue * 100, HALF_UP to 2dp',
                'revised_cost' => 'base_fulfillment_cost + recovery_cost'
            }
        };
        r.summary = 'Margin ' + original + '% -> ' + revised + '% on $' + sfRevenue.format() + ' revenue (recovery $'
            + recovery.format() + ')' + (issues.isEmpty() ? '; engine figures verified.' : '; ISSUES: ' + String.join(issues, ', '));
        return r;
    }
}
