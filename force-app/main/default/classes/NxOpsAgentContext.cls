/** Shared, read-only input to agents: the incident, its classification and prior findings. */
public inherited sharing class NxOpsAgentContext {
    public Recovery_Incident__c incident;
    public Map<String, Object> classification = new Map<String, Object>();
    public Map<String, Map<String, Object>> findings = new Map<String, Map<String, Object>>();
    public NxOpsEnterpriseClient client = new NxOpsEnterpriseClient();
    public Recovery_Plan__c plan;

    public NxOpsAgentContext(Recovery_Incident__c incident) {
        this.incident = incident;
        this.classification = NxOpsJson.parse(incident.Context_JSON__c);
    }

    public Map<String, Object> finding(String agentType) {
        return findings.containsKey(agentType) ? findings.get(agentType) : new Map<String, Object>();
    }
}
