# Environment & Salesforce Capability Discovery (Phase 0)

Discovery date: 2026-11-04. Everything below was observed with tools, not assumed.

## Local tooling

| Tool | Found | Notes |
|---|---|---|
| Salesforce CLI | `@salesforce/cli 2.154.4` | `sf agent` commands present: `generate agent-spec / authoring-bundle / test-spec`, `validate authoring-bundle`, `publish`, `preview`, `test`, `activate`, `adl` (Data Libraries) |
| Python | 3.9.6 (system) | Project venv `.venv` with FastAPI 0.128, Pydantic 2.13, pytest |
| Node | 24.12 | Not needed for the current slice (LWC Jest is pending) |
| Docker | **not installed** | `docker-compose.yml` is provided but **has not been run**; services were run with uvicorn and TestClient |

## Connected org

| Property | Value |
|---|---|
| Edition | Developer Edition (non-sandbox, not a Dev Hub, no scratch orgs) |
| API version | 68.0 (project source API 65.0) |
| Agentforce licensing | `Agentforce (Default)` PSL x5, `Agentforce Service Agent Builder/User`, `Einstein Agent` user licences, `Einstein Prompt Templates`, `Data Cloud` PSL |
| Agent metadata types | `AiAuthoringBundle`, `AiAgentDefinition(Version)`, `GenAiPlannerBundle`, `GenAiPlugin`, `GenAiFunction`, `GenAiPromptTemplate`, `Bot`, `AiAgentScorerDefinition` |
| Integration metadata | `NamedCredential`, `ExternalCredential`, `PlatformEventChannel(Member)`, `PlatformEventSubscriberConfig` |

### Coexistence with existing metadata

The org already held unrelated metadata, so Meridian AI is designed to **coexist without touching it**:

* new Apex uses the `NxOps*` prefix; no existing class, object or field is redefined;
* customer commitments live in a new object (`Delivery_Commitment__c`) instead of custom fields on `Order`, so this
  repo deploys to a clean org;
* permission set labels are prefixed "Meridian AI …" to avoid duplicate labels.

## Agentforce capability assessment

| Question | Finding | Source / evidence | Consequence for Meridian |
|---|---|---|---|
| Can agents be authored as source? | Yes: Agent Script in an `AiAuthoringBundle` (`.agent` file) | `sf agent generate authoring-bundle --help`; retrieved bundles | `Meridian_Ops_Commander.agent` is source-controlled and compiles (`sf agent validate authoring-bundle` → success) |
| Can agents call Apex/Flow? | Yes: `target: "apex://Class"` / `"flow://Flow"` actions on `@InvocableMethod` | retrieved bundle; [Agentforce guide: custom actions with Apex](https://developer.salesforce.com/docs/ai/agentforce/guide/agent-invocablemethod.html) | Agent actions are read-only invocables (`NxOps*Action`) |
| Can Flow/Apex invoke an agent? | Yes: per-agent "AI Agent" Flow action and Apex `Invocable.Action.createCustomAction('generateAiAgentResponse', '<agent>')` | [Salesforce Developers blog, Apr 2025](https://developer.salesforce.com/blogs/2025/04/invoke-agentforce-agents-with-apex-and-flow) | Available for narrative generation; **not used on the critical path** (pending, see plan) |
| Native agent-to-agent delegation? | Intra-agent **subagents** (formerly topics) are GA and compile in this org. Cross-agent "Orchestrate Other Agents" is listed as **Beta** in release notes; secondary sources disagree on GA status | [Agent Script docs](https://developer.salesforce.com/docs/einstein/genai/guide/agent-script.html), release-note aggregators | **Not relied on.** Durable multi-agent orchestration is implemented in Apex; Agentforce subagents provide the specialist reasoning layer |
| Arbitrary parallel agent execution? | No supported primitive | — | Agents run in dependency groups inside one Queueable transaction with per-agent failure isolation (see architecture §5) |
| Testing Center | `sf agent test` / `generate test-spec` exist | CLI help | Pending (Phase 5) |
| Data Cloud / Data Library | Licensed; `sf agent adl` present | PSL list, CLI | Pending: policy RAG via Data Library (Phase 2b) |

## Constraints that shaped the design

1. **No callout after uncommitted DML** in one Apex transaction → each orchestration stage is split into
   `gather()` (callouts, SOQL) and `apply()` (DML), one stage per Queueable.
2. **Apex tests cannot chain Queueables** → each stage is independently testable; the chaining path is covered
   separately.
3. **Salesforce cannot reach `localhost`** → live end-to-end callouts need the Python services on a reachable host
   (tunnel or cloud). Until then Apex tests use a stateful mock fed by fixtures **generated from the real services**.
4. **`WITH USER_MODE` enforces FLS** (found during validation) → read-only agent/LWC tests run as users holding the
   Meridian permission sets; approvals authorize in user context, then write through `NxOpsSystemWriter`.
5. **Master-detail children require `externalSharingModel=ControlledByParent`** (found during validation).
