/**
 * Defense in depth for approval binding: if a material field of an APPROVED plan is edited,
 * the approval is invalidated immediately. (Execution independently recomputes the hash.)
 */
public without sharing class NxOpsPlanIntegrity {
    public static final List<String> MATERIAL_FIELDS = new List<String>{
        'Strategy_Code__c', 'Estimated_Cost__c', 'Estimated_Delivery_Date__c', 'Actions_JSON__c', 'Plan_Version__c', 'Plan_Hash__c'
    };

    public static void beforeUpdate(List<Recovery_Plan__c> plans, Map<Id, Recovery_Plan__c> oldMap) {
        List<Audit_Event__c> audits = new List<Audit_Event__c>();
        for (Recovery_Plan__c p : plans) {
            Recovery_Plan__c old = oldMap.get(p.Id);
            if (old.Approval_Status__c != 'APPROVED') {
                continue;
            }
            List<String> changed = new List<String>();
            for (String f : MATERIAL_FIELDS) {
                if (p.get(f) != old.get(f)) {
                    changed.add(f);
                }
            }
            if (!changed.isEmpty()) {
                p.Approval_Status__c = 'INVALIDATED';
                p.Status__c = 'BLOCKED';
                audits.add(NxOpsAudit.build(p.Incident__c, 'SECURITY', 'APPROVAL_INVALIDATED',
                    'Material change to approved plan ' + p.Name + ': ' + String.join(changed, ', '), null));
            }
        }
        insert audits;
    }
}
