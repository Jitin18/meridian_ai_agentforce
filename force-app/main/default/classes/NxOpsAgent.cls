/**
 * Contract for a Meridian specialist agent. Implementations are deterministic Apex services: they
 * gather facts through NxOpsEnterpriseClient / SOQL and return structured output. They perform
 * no DML (the orchestrator commits), which keeps callouts legal and makes every agent unit-testable.
 * LLM reasoning (Agentforce) sits on top of these outputs; it never replaces them.
 */
public interface NxOpsAgent {
    String agentType();
    NxOpsAgentResult run(NxOpsAgentContext ctx);
}
