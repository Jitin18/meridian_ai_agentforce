# Implementation Plan

Each milestone has acceptance criteria that are checked by automated tests or by an org validation, not by inspection.

## Phase 0 — Discovery & architecture ✅ DONE

| Deliverable | Acceptance | Status |
|---|---|---|
| Environment + org capability inventory | Documented with evidence (`docs/environment-discovery.md`) | DONE |
| Architecture, data model, plan | `docs/architecture.md`, `docs/salesforce-data-model.md`, this file | DONE |
| Coexistence with other metadata already in the org | No name collisions; check-only deploy succeeds | DONE |

## Phase 1 — Enterprise foundation ✅ DONE (slice scope)

| Deliverable | Acceptance | Status |
|---|---|---|
| Deterministic seed dataset | `generate_seed.py` reproducible (CI diff check) | DONE |
| ERP/WMS/SRM/TMS simulator | ATP math, idempotent writes, key-reuse 409, server-side vendor/contract checks, fault injection incl. commit-then-fail, outbox | DONE · 12 pytest |
| Event gateway | Bounded exponential retry (transient only), circuit breaker, at-least-once outbox relay, real Salesforce REST sink + labelled file sink | DONE · 7 pytest |
| Salesforce data model, PE, CMDT, permission sets, credentials | Check-only deploy succeeds | VALIDATED-IN-ORG |
| Replay-safe ingestion | Duplicates ignored, correlated events merged, hostile payloads rejected + audited | DONE · 4 Apex tests |

## Phase 2 — Multi-agent intelligence (slice: Orchestrator, Inventory, Supplier, Logistics, Customer, Finance, Compliance) ✅ DONE

| Deliverable | Acceptance | Status |
|---|---|---|
| Orchestrator state machine | Every transition tested; loop guard; optimistic concurrency; durable cursor | DONE · 12 Apex tests |
| Context-aware routing | Supplier skipped when ATP suffices; Logistics skipped without sources; unsupported types → human | DONE |
| Specialist agents with structured contracts | Outputs persisted on `Agent_Task__c`; provenance carried | DONE |
| Agentforce `Meridian_Ops_Commander` (read-only, subagent per specialist) | `sf agent validate authoring-bundle` compiles | VALIDATED-IN-ORG (compile) · PUBLISH PENDING (needs approval) |
| Policy RAG via Agentforce Data Library | Citations returned for `docs/policies/*` | PENDING (2b) |
| LLM narratives via `generateAiAgentResponse` (customer notification drafts) | Draft stored, never sent without authorization | PENDING (2b) |

## Phase 3 — Enterprise execution ✅ DONE (slice) / partly pending

| Deliverable | Acceptance | Status |
|---|---|---|
| Recovery optimization engine | Hand-derived numbers asserted; hard constraints never ranked; deterministic | DONE · 9 pytest |
| Approval workflow (version + hash bound, tiered custom permissions, request-changes → replan) | Unauthorized attempt audited; tampered plan refused; old-version approval refused | DONE · 7 Apex tests |
| Allowlisted execution, idempotency, retries, partial-success detection | No re-send of completed actions; lookup-by-key on retry | DONE · 6 Apex tests |
| Compensation (retain + replan; cancel for abandonment) | Shortfall reduced by retained work; new approval required | DONE · 2 Apex tests |
| Outcome verification against system of record | Mismatch → escalation | DONE · 2 Apex tests |
| Circuit breaker on the Apex side (Platform Cache backed) | Repeated failures short-circuit callouts | PENDING |
| Orchestration signal event so post-approval execution runs as the integration user (not the approver) | Approver permission sets no longer need External Credential access | PENDING |

## Phase 4 — UI

| Deliverable | Status |
|---|---|
| `nxOpsIncidentConsole` record-page LWC: header KPIs, multi-agent timeline, strategy comparison, approval center, execution log, audit trail | IMPLEMENTED · VALIDATED-IN-ORG (compiles) · Jest tests PENDING |
| Command-center home (ops overview KPIs, live incident feed via `empApi`, AgentOps metrics) | PENDING |
| Lightning app + record page activation | PENDING (post-deploy step) |

## Phase 5 — Evaluation

| Deliverable | Status |
|---|---|
| Golden dataset ≥ 100 scenarios (generator over the seed model: delays, shortages, conflicting data, expired contracts, duplicates, rejections, injections, API faults) | PENDING |
| Metrics: routing accuracy, tool selection/argument correctness, financial accuracy (exact), feasibility, escalation correctness, duplicate prevention, E2E success, latency, tokens | PENDING |
| Regression harness with SHIP / WARN / BLOCK thresholds (config file) | PENDING |
| Agentforce Testing Center specs (`sf agent test`) for the Ops Commander | PENDING |
| CI: Python tests + fixture drift + smoke run; Salesforce check-only deploy when `SF_AUTH_URL` secret is set | IMPLEMENTED (`.github/workflows/ci.yml`, not yet run on GitHub) |

## Phase 6 — Deployment & documentation

| Deliverable | Status |
|---|---|
| `docs/deployment.md` | DONE |
| Persisted deployment to a Developer Edition org + agent publish | **DEPLOYED** 2026-11-05 (agent v1 active). Permission set assignment and seed PENDING |
| Remaining scenarios 2–5 as scripted demos with assertions | Scenario 4 (approval gate) and 5 (API failure) are covered by Apex tests; demo scripts PENDING |
| `agent-design.md`, `orchestration.md`, `security.md`, `evaluation.md`, `demo-walkthrough.md` | PENDING |

## Next milestones (proposed order)

1. **Deploy + live E2E** (after approval): deploy `force-app`, assign permission sets, run seed Apex, expose services via a
   tunnel, set the Named Credential URL + External Credential key, publish a real event, walk the incident to RESOLVED.
2. **Evaluation harness** (Phase 5) — drives every later change.
3. Publish the Ops Commander, then Testing Center specs, then policy RAG.
4. Command-center dashboard + AgentOps metrics computed from `Agent_Task__c` / `Agent_Evaluation__c`.
5. Scenarios 2, 3 (INVENTORY_SHORTAGE, SLA_RISK classification paths).
