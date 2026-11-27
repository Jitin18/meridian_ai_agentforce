trigger RecoveryPlanTrigger on Recovery_Plan__c (before update) {
    NxOpsPlanIntegrity.beforeUpdate(Trigger.new, Trigger.oldMap);
}
