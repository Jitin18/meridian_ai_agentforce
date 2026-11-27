/**
 * SHA-256 over the material content of a plan version. An approval stores this hash; execution
 * recomputes it. Any change to strategy, cost, delivery date or actions breaks the binding.
 */
public inherited sharing class NxOpsPlanHasher {
    public static String hash(Recovery_Plan__c p) {
        Decimal cost = p.Estimated_Cost__c == null ? 0 : p.Estimated_Cost__c;
        Object actions = String.isBlank(p.Actions_JSON__c) ? null : JSON.deserializeUntyped(p.Actions_JSON__c);
        String canonical = String.join(new List<String>{
            String.valueOf(p.Incident__c),
            String.valueOf(p.Plan_Version__c == null ? 0 : p.Plan_Version__c.intValue()),
            String.valueOf(p.Strategy_Code__c),
            String.valueOf(cost.setScale(2)),
            String.valueOf(p.Estimated_Delivery_Date__c),
            NxOpsJson.canonical(actions)
        }, '|');
        return EncodingUtil.convertToHex(Crypto.generateDigest('SHA-256', Blob.valueOf(canonical)));
    }

    public static String idempotencyKey(Id planId, Integer version, Integer seq, String actionType) {
        String raw = planId + '|' + version + '|' + seq + '|' + actionType;
        return 'NX-' + EncodingUtil.convertToHex(Crypto.generateDigest('SHA-256', Blob.valueOf(raw))).left(48);
    }
}
