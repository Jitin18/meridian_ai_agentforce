# Meridian AI: Operational Disruption Recovery with Salesforce Agentforce

Meridian AI turns a supply-chain disruption into a ranked, human-approved and verified recovery plan, and uses an
**Agentforce** agent to explain every step to the operations team.

It is a reference implementation built around a fictional company, Calloway Housewares. The ERP, warehouse, supplier
and freight systems are **simulated**.

> **Core rule: the LLM explains and converses; code decides and acts.**

## The business problem

When a supplier slips a delivery, an operations team has to answer several questions before the customer's promised
date is lost:

| Question | Where the answer usually lives |
|---|---|
| Which customer orders are affected, and what revenue is at risk? | ERP and CRM |
| Is there spare stock in another warehouse that is not already reserved? | Warehouse system |
| Which other suppliers are approved, under contract and have capacity? | Supplier management |
| What would a transfer cost, and would it arrive in time? | Transport system |
| What happens to the margin? Who is allowed to approve the spend? | Finance and policy documents |
| Did the fix actually happen? | Back in each system |

Handled by hand, this is slow, depends on who is on shift and leaves a thin audit trail. The obvious shortcuts carry
real risk: ordering from an unapproved supplier, taking safety stock, overspending approval authority, sending a
duplicate purchase order after a timeout, or executing a plan that changed after it was approved.

Letting an LLM make those decisions does not remove the risk. Meridian splits the work instead:

- **Deterministic code** investigates, ranks, enforces policy, executes and verifies.
- **A human** approves anything beyond the automatic spending limit or involving a supplier substitution.
- **Agentforce** lets people ask what happened and why, in plain language, with no ability to change anything.

## Worked example

Supplier SUP-204 slips purchase order PO-10082 from Dec 15 to Dec 22. A strategic customer's 50,000-unit order
($250,000) is now 8,000 units short, and its contract allows zero days of delay.

| Strategy evaluated by the engine | Cost | Outcome |
|---|---|---|
| Wait for SUP-204 | $0 | Rejected: `SLA_BREACH` (6 days late) |
| Buy from SUP-418 | $2,340 | Rejected: `UNAPPROVED_SUPPLIER`, `CONTRACT_INVALID` |
| Buy from SUP-122 | $3,150 | Rejected: `CONTRACT_INVALID` (expired) |
| Transfer stock only | n/a | Rejected: `INSUFFICIENT_COVERAGE` (7,200 available of 8,000) |
| Buy all from SUP-311 | $10,700 | Feasible, rank 2 |
| **Transfer 5,000 from Memphis and buy 3,000 from SUP-311** | **$7,800** | **Feasible, rank 1.** Margin 28.00% → 24.88% |

The cheapest options are the ones that break policy. The recommended plan needs an Operations Manager's approval
because it adds a supplier. After approval, the system creates the transfer and purchase order, opens a Case for the
account team, verifies each result and resolves the incident.

## How Agentforce is used

The `Meridian_Ops_Commander` agent is written in **Agent Script**
([source](agentforce/main/default/aiAuthoringBundles/Meridian_Ops_Commander/Meridian_Ops_Commander.agent)). It is the
conversational layer over the work that the orchestrator has already recorded in Salesforce.

```mermaid
flowchart TD
  U((Operations user)) --> R[meridian_router]
  R --> B[incident_briefing]
  R --> O[recovery_options]
  R --> F[agent_findings]
  R --> A[approval_guidance]
  R --> X[off_topic]
  B --> A1[[NxOpsIncidentBriefAction]]
  A --> A1
  O --> A2[[NxOpsRecoveryOptionsAction]]
  F --> A3[[NxOpsAgentFindingsAction]]
  A1 --> DB[(Salesforce records<br/>read in USER_MODE)]
  A2 --> DB
  A3 --> DB
```

| Subagent | Typical question | Action |
|---|---|---|
| `incident_briefing` | "What is open, and what happened on this incident?" | Get Incident Brief |
| `recovery_options` | "Why not the cheaper supplier?" | Get Recovery Options |
| `agent_findings` | "How much stock is really available?" | Get Agent Findings |
| `approval_guidance` | "Who has to approve this? Approve it for me." | Get Incident Brief (it explains and declines to approve) |
| `off_topic` | Anything unrelated | None |

Guardrails built into the agent:

- **Read-only.** All three actions are `@InvocableMethod` Apex that writes nothing. Approvals happen only in the
  Incident Console.
- **Grounded.** Numbers, statuses and decisions must come from action results; the agent is told to say when data is
  missing.
- **Injection-resistant by design.** Text inside findings is treated as data, and there is no write action to hijack.
- **Permission-aware.** Reads enforce object and field security, and the agent user gets a dedicated read-only
  permission set.

Why the agent does not orchestrate: routing, approval thresholds and execution are business rules that must be
testable and impossible to talk around. Cross-agent delegation in Agentforce was also Beta when this was designed, so
durable orchestration lives in Apex.

## Architecture

Salesforce is the system of record and control plane. The enterprise systems and the optimization engine run outside
it as Python services.

```mermaid
flowchart LR
  subgraph Enterprise["Enterprise systems (simulated, Python/FastAPI)"]
    ERP[ERP / WMS / SRM / TMS simulator<br/>idempotent writes, fault injection]
    OBX[(Transactional outbox)]
    ENG[Optimization engine<br/>deterministic]
    ERP --- OBX
  end
  GW[Event gateway<br/>retry and circuit breaker]
  subgraph SF["Salesforce"]
    PE{{Operational_Disruption__e}}
    H[Event handler<br/>validate, dedupe, correlate]
    ORC[Orchestrator<br/>Queueable state machine]
    AG[Specialist agents in Apex]
    DB[(Incidents, tasks, plans,<br/>approvals, execution log, audit)]
    LWC[Incident Console LWC]
    AF[Agentforce<br/>Meridian Ops Commander]
  end
  OBX --> GW -->|REST publish| PE --> H --> DB
  H -->|enqueue| ORC
  ORC <--> AG
  AG -->|Named Credential| ERP
  ORC -->|Named Credential| ENG
  ORC --> DB
  LWC <--> DB
  AF -->|read-only actions| DB
  M((Ops manager)) --> LWC
  M --> AF
```

| Layer | Implementation | Uses an LLM? |
|---|---|---|
| Orchestrator | Apex state machine (`NxOpsOrchestrator`, `NxOpsRouter`, `NxOpsOrchestrationJob`); progress is stored on the incident | No |
| Specialist agents | Inventory, Supplier, Logistics, Customer, Finance, Compliance and Execution, as deterministic Apex; each run is recorded on `Agent_Task__c` | No |
| Agentforce agent | Explains incidents, findings, options and approvals | **Yes** |
| Optimization engine | Python; enumerates strategies, applies hard constraints, ranks by cost, delay penalty and risk | No |
| Enterprise systems | Python simulator | No |

"Specialist agent" here means a component that owns one domain, has a fixed input/output contract and is logged as
its own task. It does not mean an LLM agent.

### Orchestration flow

```mermaid
stateDiagram-v2
  [*] --> CLASSIFY
  CLASSIFY --> INVESTIGATE
  CLASSIFY --> DONE: no customer impact
  INVESTIGATE --> PLAN
  PLAN --> VALIDATE
  VALIDATE --> AWAIT_APPROVAL
  VALIDATE --> EXECUTE: AUTO tier
  AWAIT_APPROVAL --> EXECUTE: approved (version and hash)
  AWAIT_APPROVAL --> INVESTIGATE: changes requested
  EXECUTE --> INVESTIGATE: permanent failure, replan remainder
  EXECUTE --> VERIFY
  VERIFY --> DONE
  CLASSIFY --> HALTED
  PLAN --> HALTED
  VALIDATE --> HALTED
  AWAIT_APPROVAL --> HALTED: rejected
  VERIFY --> HALTED: not verified
  DONE --> [*]
  HALTED --> [*]: escalated to a human
```

1. **Classify**: find the impacted orders and set severity.
2. **Investigate**: Inventory and Customer run first, then Supplier and Logistics. Agents that are not needed are
   skipped with a recorded reason.
3. **Plan**: the engine returns every candidate, including rejected ones and why.
4. **Validate**: Finance recomputes margins in Apex and Compliance re-checks supplier and stock rules, so the external
   engine is never trusted on its own.
5. **Approve**: the tier comes from custom metadata (below).
6. **Execute**: only allowlisted actions, each with an idempotency key.
7. **Verify**: results are read back from the system of record before the incident resolves.

Each stage runs in its own Queueable and commits its progress, so a failure resumes where it stopped. Retries,
replans and total steps are capped.

| Approval tier | Recovery cost | Revised margin | Who |
|---|---|---|---|
| Auto | up to $5,000 | at least 22% | Policy |
| Manager | up to $25,000 | at least 18% | Operations Manager |
| Director | anything else allowed | 15% floor | Director |

A supplier substitution always needs at least Manager approval. Full rules:
[recovery policy](docs/policies/enterprise-recovery-policy.md) (fictional).

### Safety controls

| Risk | Control |
|---|---|
| Duplicate or replayed events | Unique source event and dedupe keys on the incident |
| Two workers advancing one incident | State version with `FOR UPDATE`; duplicate-signature Queueables |
| Plan changed after approval | Approval bound to plan version and SHA-256 hash; a trigger invalidates it on edit |
| Approval without authority | Tiered custom permissions checked server-side; refused attempts are audited |
| Duplicate business actions | Idempotency keys; the ERP replays the original response |
| Prompt injection | Read-only agent; event payloads are pattern-validated |
| Leaked secrets | Salesforce holds the API key in an External Credential; services read it from the environment and reject all protected requests if it is unset |
| Traceability | Append-only `Audit_Event__c` records |

Design decisions, trade-offs and scaling notes: [docs/architecture.md](docs/architecture.md).

## Getting started

### Run locally (no Salesforce org needed)

Requires Python 3.9 or later.

```bash
python3 -m venv .venv && .venv/bin/pip install -r services/requirements.txt
.venv/bin/python -m pytest                        # 30 tests
.venv/bin/python demo/scripts/run_local_slice.py  # the disruption scenario, in process
```

To run the services over HTTP, set a key first. There is no default.

```bash
export MERIDIAN_API_KEY="$(openssl rand -hex 32)"
.venv/bin/uvicorn combined_app:app --app-dir services --port 8000   # ERP at /, engine at /engine
```

For `docker compose up`, copy `.env.example` to `.env` and fill in the key. The compose file has not been run yet.

### Deploy to Salesforce

Requires the Salesforce CLI and an org with Agentforce enabled.

```bash
demo/scripts/validate_salesforce.sh <org-alias>   # check-only deploy and Apex tests
```

Then follow [docs/deployment.md](docs/deployment.md). Two values are specific to your org and are left as
placeholders:

| Placeholder | File | Set to |
|---|---|---|
| `REPLACE_WITH_AGENT_USERNAME` | the `.agent` file | Your Agentforce agent user |
| `REPLACE_WITH_INTEGRATION_USERNAME` | the template in [org-config/](org-config/README.md) | The user that runs orchestration |

The Named Credentials point to a non-resolving `example.invalid` host until you set your own.

### Secrets

Never commit `.env` files, Salesforce access tokens, auth URLs or `sf agent publish` output (it contains org IDs and
usernames). These are covered by `.gitignore`. CI reads the optional `SF_AUTH_URL` from GitHub Actions secrets and
skips Salesforce validation when it is absent.

## Project status

| Component | State |
|---|---|
| Salesforce data model (9 objects, 1 platform event, 2 custom metadata types, 4 permission sets) | Implemented, validated in a Developer Edition org |
| Apex orchestrator, specialist agents, approval and execution (31 production classes, 2 triggers) | Implemented; 44/44 Apex tests and 93.5% coverage at the last recorded org run |
| Incident Console LWC | Implemented and compiles; Jest tests pending |
| Agentforce agent | Published and activated in a development org; agent user permission assignment pending |
| Simulator, event gateway, optimization engine | Tested with pytest |
| Live Salesforce-to-services callouts | Pending (needs a public host or tunnel) |
| Evaluation harness, dashboard, policy retrieval (RAG) | Pending; see the [implementation plan](docs/implementation-plan.md) |

## Repository layout

```
force-app/      Salesforce metadata: objects, Apex, triggers, LWC, permission sets, credentials
agentforce/     Agent Script authoring bundle
services/       ERP simulator, optimization engine, event gateway, tests
contracts/      Generates Apex test fixtures from real service responses
demo/           Seed data and demo/validation scripts
docs/           Architecture, data model, deployment, policy
org-config/     Templates for per-org settings
```

More: [architecture](docs/architecture.md) · [data model](docs/salesforce-data-model.md) ·
[deployment](docs/deployment.md) · [capability discovery](docs/environment-discovery.md)
