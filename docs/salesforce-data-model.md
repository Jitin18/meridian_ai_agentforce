# Salesforce Data Model

Status: **IMPLEMENTED, VALIDATED-IN-ORG** (check-only deploy succeeded in a Developer Edition org). Source of truth is the metadata
under `force-app/main/default/objects/`.

```mermaid
erDiagram
  Account ||--o{ Order : places
  Order ||--o{ OrderItem : contains
  Account ||--o{ Delivery_Commitment__c : "has SLA"
  Order ||--o| Delivery_Commitment__c : "committed by"
  Recovery_Incident__c }o--o| Order : "Affected_Order__c"
  Recovery_Incident__c }o--o| Account : "Customer__c"
  Recovery_Incident__c }o--o| Delivery_Commitment__c : ""
  Recovery_Incident__c ||--o{ Agent_Task__c : "MD"
  Recovery_Incident__c ||--o{ Recovery_Plan__c : "MD (versions)"
  Recovery_Incident__c |o--o| Recovery_Plan__c : "Active_Plan__c"
  Recovery_Plan__c ||--o{ Recovery_Strategy_Option__c : "MD (candidates)"
  Recovery_Plan__c ||--o{ Plan_Approval__c : "MD (decisions)"
  Recovery_Incident__c ||--o{ Execution_Log__c : "MD"
  Recovery_Plan__c ||--o{ Execution_Log__c : "lookup"
  Recovery_Incident__c ||--o{ Audit_Event__c : "lookup, Restrict delete"
  Case }o--o| Account : "created by Execution Agent"
```

## Standard objects used

| Object | Use | Changes made |
|---|---|---|
| Account | Customer | none |
| Order / OrderItem / Product2 / PricebookEntry | Revenue (`Order.TotalAmount`) is read by the Customer and Finance agents | none |
| Case | Account-team follow-up created by the Execution Agent | none |

No custom fields are added to standard objects (the org already has a prior project's fields on Order/Account/Case;
see `docs/environment-discovery.md`).

## Custom objects

### Recovery_Incident__c — the durable orchestration record (`INC-{00000}`, sharing: Public Read Only)

| Field | Type | Purpose |
|---|---|---|
| Incident_Type__c | Picklist | SUPPLIER_DELAY, INVENTORY_SHORTAGE, SLA_RISK, PRICE_CHANGE, API_FAILURE |
| Severity__c | Picklist | LOW/MEDIUM/HIGH/CRITICAL — set deterministically by `NxOpsRouter.severity` |
| Status__c | Picklist | Business lifecycle (NEW … RESOLVED/ESCALATED/FAILED) |
| Stage__c | Picklist | **State-machine cursor** (CLASSIFY … DONE/HALTED) |
| State_Version__c | Number | Optimistic-concurrency version, +1 per committed transition |
| Step_Count__c, Stage_Attempt__c, Replan_Count__c | Number | Loop guard, bounded retries, bounded replans |
| Source_Event_Id__c | Text(80) **unique ext id** | Exactly-once incident creation per event |
| Dedupe_Key__c | Text(120) **unique ext id** | `TYPE|subject` (e.g. `SUPPLIER_DELAY|PO-10082`); set while open, **cleared on resolution**, so the DB prevents two open incidents for one disruption |
| Duplicate_Event_Count__c | Number | Replayed / correlated events |
| Supplier_Id__c, Purchase_Order_Id__c, Product_Id__c, ERP_Order_Id__c, Expected_Date__c, Revised_Date__c | | Disruption facts |
| Affected_Order__c, Customer__c, Delivery_Commitment__c | Lookups | Linked CRM context |
| Active_Plan__c | Lookup(Recovery_Plan__c) | The only plan that may execute |
| Shortfall_Qty__c, Revenue_At_Risk__c | Number, Currency | Impact (shortfall reduced after partial execution) |
| Context_JSON__c | Long text | Classification contract (incident_type, severity, affected_order_ids, required_agents, execution_mode, …) |
| Required_Agents__c, Excluded_Strategies__c, Approval_Required__c | | Routing output; reviewer exclusions |
| Detected_At__c, Resolution_Deadline__c, Resolved_At__c, Resolution_Summary__c, Last_Error__c, Event_Payload__c | | Lifecycle & diagnostics |

### Agent_Task__c (`TSK-{000000}`, MD → incident)

Agent_Type__c, Stage__c, Round__c (investigation round = replan count), Task_Status__c (QUEUED/RUNNING/COMPLETED/FAILED/
SKIPPED), **Task_Key__c unique** (`incident|stage|agent|round`), Parallel_Group__c (G1/G2/V1/X), Sequence__c,
Input_Payload__c / Output_Payload__c (JSON), Summary__c, Skip_Reason__c, Started/Completed_At__c, Duration_Ms__c,
Tool_Calls__c, Retry_Count__c, Error_Code__c, Error_Message__c.

### Recovery_Plan__c (`PLN-{00000}`, MD → incident)

Plan_Version__c, **Plan_Key__c unique** (`incident|vN`), Status__c (DRAFT, PENDING_APPROVAL, APPROVED, REJECTED,
CHANGES_REQUESTED, SUPERSEDED, EXECUTING, EXECUTED, FAILED, BLOCKED), Strategy_Code__c / Strategy_Type__c,
Estimated_Cost__c, Estimated_Delivery_Date__c, Delay_Days__c, Original/Revised_Margin_Pct__c, Revenue_At_Risk__c,
Risk_Level__c / Risk_Pct__c, Objective_Score__c, Approval_Tier__c (AUTO/MANAGER/DIRECTOR), Approval_Required__c,
Approval_Reasons__c, Approval_Status__c, **Plan_Hash__c** (SHA-256), Actions_JSON__c, Engine_Version__c,
Engine_Input_Hash__c, Compliance_Status__c, Compliance_Findings__c, Finance_Verified__c, Rationale__c.

Material fields (hash inputs; editing them on an approved plan invalidates the approval): Strategy_Code__c,
Estimated_Cost__c, Estimated_Delivery_Date__c, Actions_JSON__c, Plan_Version__c (+ Incident__c).

### Recovery_Strategy_Option__c (MD → plan)

Every candidate the engine evaluated, **including infeasible ones** with their violations, so the decision is explainable:
Strategy_Code__c, Rank__c (null when infeasible), Feasible__c, Recommended__c, Violations__c, Recovery_Cost__c, ETA__c,
Delay_Days__c, Revised_Margin_Pct__c, Risk_Level__c, Risk_Pct__c, Objective_Score__c, Cost_Breakdown_JSON__c, Rationale__c.

### Plan_Approval__c (`APR-{00000}`, MD → plan)

Decision__c (APPROVED/REJECTED/CHANGES_REQUESTED), Approver__c (User), Auto_Approved__c (policy AUTO tier),
Comments__c, **Plan_Version__c + Plan_Hash__c** (binding), Approval_Tier__c, Decided_At__c, Valid__c.

### Execution_Log__c (`EXE-{000000}`, MD → incident, lookup → plan)

Action_Type__c (TRANSFER_INVENTORY, CREATE_PURCHASE_ORDER, CREATE_CASE, ACCEPT_DELAY, CANCEL_TRANSFER), Sequence__c,
**Idempotency_Key__c unique** (`NX-` + SHA-256(plan|version|seq|type)), Execution_Status__c (PENDING, SUCCEEDED,
FAILED_TRANSIENT, FAILED_PERMANENT, COMPENSATED, VERIFIED, VERIFICATION_FAILED), Attempt_Count__c,
External_Reference__c, Request_JSON__c (allowlisted params only), Response_Summary__c, Error_Code__c, Error_Details__c,
Executed_At__c, Verified_At__c, Partial_Success_Detected__c.

### Audit_Event__c (`AUD-{0000000}`, lookup → incident with **Restrict** delete)

Category__c (EVENT, ROUTING, AGENT, PLAN, APPROVAL, EXECUTION, SECURITY, ERROR), Action__c, Actor__c, Message__c,
Details_JSON__c, Correlation_Id__c, Occurred_At__c. Append-only: no permission set grants edit or delete; the Restrict
lookup prevents deleting an incident that has audit history.

### Delivery_Commitment__c

Account__c, Order__c, **ERP_Order_Id__c unique ext id** (join key to ERP), Promised_Date__c, Service_Tier__c
(STRATEGIC/PREFERRED/STANDARD), SLA_Penalty_Per_Day__c, Max_Delay_Days__c, Committed_Quantity__c, Status__c.

### Agent_Evaluation__c (defined now, populated in Phase 5)

Test_Run_Id__c, **Case_Key__c unique**, Agent__c, Scenario__c, Metric__c, Expected/Actual_Result__c,
Evaluation_Score__c, Passed__c, Policy_Compliance__c, Latency_Ms__c.

## Platform Event: Operational_Disruption__e (High Volume, Publish After Commit)

Event_Id__c, Event_Type__c, Source_System__c, Supplier_Id__c, Purchase_Order_Id__c, Product_Id__c, Warehouse_Id__c,
Order_Id__c, Expected_Date__c, Revised_Date__c, Payload_JSON__c.

## Custom Metadata (configuration, no code change needed)

| Type | Records |
|---|---|
| NxOps_Approval_Tier__mdt | AUTO (≤ $5,000 and margin ≥ 22%), MANAGER (≤ $25,000 and ≥ 18%), DIRECTOR (≤ $250,000) — lowest tier whose ceiling and floor both admit the plan |
| NxOps_Setting__mdt | Max_Replans 2, Max_Stage_Attempts 3, Max_Execution_Attempts 3, Max_Steps 30, Min_Margin_Pct 15, Risk_Tolerance 0.5, Revenue_Conflict_Pct 1 |

## Indexing & ownership notes

* All hot lookups are on unique external-id fields (indexed automatically): Source_Event_Id__c, Dedupe_Key__c,
  Task_Key__c, Plan_Key__c, Idempotency_Key__c, ERP_Order_Id__c.
* Children are master-detail so access follows the incident; the incident is Public Read Only so all operations staff
  can see incidents, while writes go through the orchestrator / approval service.
* No secrets or credentials are stored in any object; payloads hold business identifiers only.
