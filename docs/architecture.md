# Meridian AI — Architecture

Enterprise autonomous operations command center on Salesforce. A disruption (for example a supplier delay)
is detected in enterprise systems, becomes a durable `Recovery_Incident__c`, and is investigated by specialist
agents. The deterministic engine then proposes a recovery strategy, a human approves the exact plan version,
the plan is executed through allowlisted actions, and the outcome is verified against the systems of record.

## 1. What is an "agent" here (precise terminology)

| Layer | What it is | Where | LLM? |
|---|---|---|---|
| **Specialist agents** (Inventory, Supplier, Logistics, Customer, Finance, Compliance, Execution) | Deterministic Apex services implementing `NxOpsAgent`; structured input/output persisted to `Agent_Task__c` | `force-app/.../classes/NxOps*Agent.cls` | No |
| **Orchestrator (Agent 0)** | Durable Apex state machine: classification, context-aware routing, fan-out, fan-in, approval gate, execution, replanning | `NxOpsOrchestrator`, `NxOpsRouter`, `NxOpsOrchestrationJob` | No |
| **Agentforce agent** `Meridian_Ops_Commander` | Conversational reasoning layer; one subagent per specialist explains that specialist's findings; **read-only actions** | `agentforce/.../Meridian_Ops_Commander.agent` | Yes |
| **Optimization engine** | Pure function ranking strategies under hard constraints | `services/optimization_engine` (Python) | No |
| **Enterprise systems** | ERP/WMS/SRM/TMS **simulator** with idempotent writes, fault injection, outbox | `services/erp_simulator` (Python) | No |

Design principle: **LLMs explain and converse; code decides and acts.** Every number shown to a user comes from
a deterministic component with recorded provenance. No LLM output is an authorization input.

## 2. System context

```mermaid
flowchart LR
  subgraph Enterprise["Enterprise systems (SIMULATED, Python/FastAPI)"]
    ERP[ERP / WMS / SRM / TMS simulator<br/>SQLite, idempotency, faults]
    OBX[(Transactional outbox)]
    ENG[Recovery optimization engine<br/>pure, deterministic]
    ERP --- OBX
  end
  GW[Event gateway<br/>retry + circuit breaker]
  subgraph SF["Salesforce (system of record & control plane)"]
    PE{{Operational_Disruption__e}}
    H[NxOpsDisruptionEventHandler<br/>validate · dedupe · correlate]
    ORC[NxOpsOrchestrator<br/>Queueable state machine]
    AG[Specialist agents<br/>Apex]
    DB[(Recovery_Incident__c · Agent_Task__c<br/>Recovery_Plan__c · Plan_Approval__c<br/>Execution_Log__c · Audit_Event__c)]
    LWC[nxOpsIncidentConsole LWC<br/>timeline · strategies · approval]
    AF[Agentforce: Meridian Ops Commander<br/>read-only actions]
  end
  OBX --> GW -->|REST publish| PE --> H --> DB
  H -->|enqueue| ORC
  ORC <--> AG
  AG -->|Named Credential callouts| ERP
  ORC -->|Named Credential| ENG
  ORC --> DB
  LWC <--> DB
  AF -->|InvocableMethods, USER_MODE| DB
  Manager((Ops manager)) --> LWC
  Manager --> AF
```

## 3. Vertical slice sequence (implemented)

```mermaid
sequenceDiagram
  autonumber
  participant ERP as ERP simulator
  participant GW as Event gateway
  participant SF as Platform Event trigger
  participant O as Orchestrator (Queueable/stage)
  participant A as Specialist agents
  participant E as Optimization engine
  participant M as Manager (LWC)
  ERP->>ERP: PO-10082 delayed 12-15→12-22 (+ outbox row, same tx)
  GW->>SF: publish Operational_Disruption__e (at-least-once)
  SF->>SF: validate, dedupe on Event_Id__c / Dedupe_Key__c
  SF->>O: create incident, enqueue CLASSIFY
  O->>ERP: impacted orders → ORD-1001 short 8,000; severity HIGH
  O->>A: INVESTIGATE G1 [Inventory, Customer] → G2 [Supplier, Logistics]
  A->>ERP: ATP, alternates, freight quotes (Customer reads Salesforce)
  O->>E: PLAN: evidence → ranked strategies
  E-->>O: HYBRID_WH-MEM_SUP-311 $7,800 (2 feasible / 6)
  O->>O: VALIDATE: Finance recompute ✓, Compliance PASS, tier MANAGER
  O-->>M: AWAIT_APPROVAL (workflow paused, state persisted)
  M->>O: approve plan v1 (hash-bound) → EXECUTE
  O->>ERP: transfer 5,000 MEM→DAL; PO 3,000 SUP-311 (Idempotency-Key)
  O->>O: Case for account team (no external message)
  O->>ERP: VERIFY each action against system of record
  O->>O: RESOLVED, audit trail complete
```

## 4. Orchestration state machine

```mermaid
stateDiagram-v2
  [*] --> CLASSIFY
  CLASSIFY --> DONE: no customer impact
  CLASSIFY --> INVESTIGATE
  INVESTIGATE --> INVESTIGATE: transient failure (backoff 2^n min, bounded)
  INVESTIGATE --> PLAN
  PLAN --> VALIDATE
  VALIDATE --> AWAIT_APPROVAL: approval triggers
  VALIDATE --> EXECUTE: AUTO tier (policy approval record)
  AWAIT_APPROVAL --> EXECUTE: approved (version+hash)
  AWAIT_APPROVAL --> INVESTIGATE: changes requested (strategy excluded, data refreshed)
  AWAIT_APPROVAL --> HALTED: rejected
  EXECUTE --> EXECUTE: transient action failure (bounded attempts)
  EXECUTE --> INVESTIGATE: permanent failure → retain completed work, replan remainder
  EXECUTE --> VERIFY
  VERIFY --> DONE
  VERIFY --> HALTED: outcome not verified
  CLASSIFY --> HALTED
  PLAN --> HALTED: missing data / no feasible strategy
  VALIDATE --> HALTED: finance mismatch / compliance fail
  DONE --> [*]
  HALTED --> [*]: escalated to a human
```

Loop prevention: `Max_Steps` (30), `Max_Stage_Attempts` (3), `Max_Execution_Attempts` (3) and `Max_Replans` (2)
in `NxOps_Setting__mdt`. Every transition is audited.

## 5. Key engineering decisions

| # | Decision | Why | Trade-off |
|---|---|---|---|
| D1 | **Orchestrator in Apex, not an LLM planner** | Routing, thresholds and approvals are business rules that must be testable, explainable and unbypassable. Native cross-agent delegation is Beta. | Less flexible for novel incident types: unsupported types escalate to a human by design. |
| D2 | **One stage per Queueable; gather/apply split** | Apex forbids callouts after uncommitted DML; per-stage commits make progress durable. | Latency of a few seconds between stages; acceptable for incidents measured in hours. |
| D3 | **Optimistic concurrency** (`State_Version__c` + `FOR UPDATE` at commit) and duplicate signature `(incident, stage:version)` on Queueables | Prevents two workers advancing the same incident; replays/sweeps are safe. | A stale worker silently exits (by design); sweeper re-drives stalled work. |
| D4 | **"Parallel" = dependency groups in one transaction** with per-agent isolation | No supported parallel primitive; group 2 depends on group 1 (Logistics needs Inventory's sources). Bulkheads keep one failure from crashing the stage; completed agents are reused on retry. | Not wall-clock parallel. Upgrade path: one Queueable per agent fanned out via internal Platform Events with fan-in on task completion. |
| D5 | **Deterministic engine outside Salesforce** (Python), **re-verified in Apex** | Exhaustive combinatorial search and rich testing are easier in Python; the control plane does not trust a remote service for authorization, so Finance recomputes margins and Compliance re-checks suppliers/ATP. | Margin formula exists in two places (by intent: dual control), pinned by tests on both sides. |
| D6 | **Approval bound to plan version + SHA-256 hash** of material content | A changed plan must never ride on an earlier approval. Trigger invalidates on edit; execution recomputes the hash independently. | Any material change forces re-approval (desired). |
| D7 | **Custom approval object instead of standard Approval Process** | Needs version/hash binding, structured "request changes" (exclude strategy → replan), and API-level auditability. | Rebuilds some standard UI; delegation/escalation rules are pending. |
| D8 | **Idempotency keys derived from (plan, version, seq, action)**; retries first look up by key | Detects "committed but response lost" partial success; ERP replays original response. | Requires the external API to support key lookup (the simulator does; real systems may need an adapter). |
| D9 | **Compensation = retain completed work, replan the remainder** | Cancelling a confirmed transfer only recreates the gap; not all operations are reversible (POs). Cancellation exists for abandoned incidents. | Policy is explicit and audited (`COMPENSATION_DECISION`). |
| D10 | **Agentforce agent is read-only** | Removes the LLM from any write path; prompt injection cannot cause a business action. | Users approve in the LWC, not in chat. |
| D11 | **Contract fixtures generated from the real services** feed the Apex mock; CI fails on drift | Apex tests exercise the true payload shapes without network access. | Fixture regeneration step when APIs change. |

## 6. Data movement and trust boundaries

* **Inbound** (ERP → Salesforce): outbox → gateway → Platform Event. Payload validated against an identifier
  allowlist pattern; hostile or malformed events are rejected and audited (`EVENT_REJECTED`), never processed.
* **Outbound** (Salesforce → ERP/engine): only through `NxOpsEnterpriseClient` with fixed Named Credentials and code
  constant paths. Write bodies are rebuilt from allowlisted fields (no pass-through of plan JSON).
* **Responses are untrusted data**: parsed, never interpreted as instructions; the Agentforce system prompt states that
  text inside findings is data.
* **Secrets**: the API key lives in the External Credential principal, never in code, records or logs.

## 7. Security model (summary)

| Control | Implementation |
|---|---|
| Least privilege | 4 permission sets: Ops Manager, Director, Agent Runtime (read-only), Orchestration Runtime. No set grants delete on audit/plan objects. |
| Approval authority | Custom permissions `NxOps_Approve_Manager` / `NxOps_Approve_Director`, checked server-side in `NxOpsApprovalPolicy.canApprove` |
| CRUD/FLS | Agent actions and LWC reads use `WITH USER_MODE`; tests run as permissioned users |
| Action allowlist | `NxOpsExecutionAgent.ALLOWED_ACTIONS`; anything else throws `NxOpsSecurityException` |
| Integrity | Plan hash check in approval and execution; `RecoveryPlanTrigger` invalidates approvals on material edits |
| Audit | Append-only `Audit_Event__c` (lookup with Restrict delete); security events include unauthorized approval attempts, rejected events, integrity failures |

## 8. Scaling notes

* Event ingestion is bulk-safe (2,000-event batches, set-based dedupe). Queueable limits are checked; overflow is
  picked up by `NxOpsOrchestrationSweeper`.
* Agent outputs are stored as JSON on `Agent_Task__c` (≤131k chars). For very large payloads, move to Files/Big Objects
  or Data Cloud and store references.
* The engine is stateless and horizontally scalable; strategy enumeration is capped at 10 source warehouses
  (2^10 subsets) — beyond that, swap the enumerator for a MILP solver behind the same contract.

## 9. Status legend used across docs

`IMPLEMENTED` code exists · `TESTED` automated tests pass · `VALIDATED-IN-ORG` check-only deploy + Apex tests passed in a
Developer Edition org · `DEPLOYED` persisted in an org · `SIMULATED` stand-in for a real system ·
`PENDING` not built yet.
