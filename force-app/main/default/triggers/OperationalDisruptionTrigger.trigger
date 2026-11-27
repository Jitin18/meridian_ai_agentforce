trigger OperationalDisruptionTrigger on Operational_Disruption__e (after insert) {
    NxOpsDisruptionEventHandler.handleWithRetry(Trigger.new);
}
