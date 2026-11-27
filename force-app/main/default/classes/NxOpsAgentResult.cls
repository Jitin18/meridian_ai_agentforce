/** Structured agent output persisted to Agent_Task__c. */
public inherited sharing class NxOpsAgentResult {
    public String agentType;
    public String status = 'COMPLETED';
    public String summary;
    public String skipReason;
    public String errorCode;
    public String errorMessage;
    public Boolean transientError = false;
    public Integer toolCalls = 0;
    public Map<String, Object> input = new Map<String, Object>();
    public Map<String, Object> output = new Map<String, Object>();
    public Datetime startedAt;
    public Datetime completedAt;
    public Long durationMs = 0;

    public NxOpsAgentResult(String agentType) {
        this.agentType = agentType;
    }

    public static NxOpsAgentResult skipped(String agentType, String reason) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType);
        r.status = 'SKIPPED';
        r.skipReason = reason;
        r.summary = 'Skipped: ' + reason;
        r.startedAt = System.now();
        r.completedAt = r.startedAt;
        return r;
    }

    public static NxOpsAgentResult failed(String agentType, NxOpsIntegrationException e) {
        NxOpsAgentResult r = new NxOpsAgentResult(agentType);
        r.status = 'FAILED';
        r.errorCode = e.errorCode;
        r.errorMessage = NxOpsJson.truncate(e.getMessage(), 255);
        r.transientError = e.isTransient;
        r.summary = 'Failed: ' + e.errorCode;
        return r;
    }

    /** Runs an agent with timing and failure isolation (one agent failing does not crash the stage). */
    public static NxOpsAgentResult execute(NxOpsAgent agent, NxOpsAgentContext ctx) {
        Datetime started = System.now();
        Long t0 = System.currentTimeMillis();
        Integer callsBefore = ctx.client.calls;
        NxOpsAgentResult r;
        try {
            r = agent.run(ctx);
        } catch (NxOpsIntegrationException e) {
            r = failed(agent.agentType(), e);
        }
        r.startedAt = started;
        r.completedAt = System.now();
        r.durationMs = System.currentTimeMillis() - t0;
        r.toolCalls = ctx.client.calls - callsBefore;
        return r;
    }
}
