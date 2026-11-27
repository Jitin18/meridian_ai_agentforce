/**
 * Deterministic approval policy. Tier thresholds come from NxOps_Approval_Tier__mdt.
 * An LLM never decides whether approval is needed or who may give it.
 */
public inherited sharing class NxOpsApprovalPolicy {
    public class Decision {
        public String tier;
        public Boolean approvalRequired;
        public List<String> reasons = new List<String>();
    }

    /** Lowest-rank tier whose cost ceiling and margin floor both admit the plan. */
    public static String tierFor(Decimal cost, Decimal revisedMarginPct) {
        List<NxOpsSettings.Tier> tiers = NxOpsSettings.tiers();
        for (NxOpsSettings.Tier t : tiers) {
            if (cost <= t.maxCost && revisedMarginPct >= t.minMargin) {
                return t.code;
            }
        }
        return tiers[tiers.size() - 1].code;
    }

    public static Decision evaluate(Recovery_Plan__c plan, Boolean supplierSubstitution, Boolean commitmentChanges) {
        Decision d = new Decision();
        d.tier = tierFor(plan.Estimated_Cost__c, plan.Revised_Margin_Pct__c);
        if (d.tier != 'AUTO') {
            d.reasons.add('COST_OR_MARGIN_TIER_' + d.tier);
        }
        if (supplierSubstitution) {
            d.reasons.add('SUPPLIER_SUBSTITUTION');
            if (d.tier == 'AUTO') {
                d.tier = 'MANAGER';
            }
        }
        if (commitmentChanges) {
            d.reasons.add('CUSTOMER_COMMITMENT_CHANGE');
            if (d.tier == 'AUTO') {
                d.tier = 'MANAGER';
            }
        }
        d.approvalRequired = !d.reasons.isEmpty();
        return d;
    }

    /** Whether the running user may approve at a tier. Higher authority implies lower. */
    public static Boolean canApprove(String tier) {
        Boolean director = FeatureManagement.checkPermission('NxOps_Approve_Director');
        if (tier == 'DIRECTOR') {
            return director;
        }
        if (tier == 'MANAGER') {
            return director || FeatureManagement.checkPermission('NxOps_Approve_Manager');
        }
        return false;
    }
}
