# Calloway Housewares — Enterprise Recovery Policy (FICTIONAL, for Meridian AI demo)

These sections are cited by `NxOpsComplianceAgent` findings. The rules are **enforced in code**; this document is the
human-readable source and the corpus for policy retrieval (RAG, pending).

## Procurement

### proc-3.1 — Approved vendor list
Purchase orders may only be issued to suppliers on the approved vendor list. Suppliers pending qualification are not
approved.

### proc-3.2 — Active contract through delivery
The supplier must hold an ACTIVE contract whose validity extends through the expected delivery date.

### proc-3.4 — Supplier capacity
Order quantity may not exceed the supplier's confirmed capacity for the component.

### proc-3.5 — Supplier substitution
Substituting or adding a supplier for a customer order requires approval by an Operations Manager or higher,
regardless of cost.

## Inventory

### inv-2.1 — Available-to-promise
Transfers may only draw on available-to-promise stock: `on_hand − reserved − safety_stock`. Reserved and safety stock
are never reallocated by automation.

### inv-2.3 — Transfer destination
Recovery transfers must ship to the warehouse fulfilling the affected order.

## Customer commitments

### cust-4.2 — Delivery commitment
Recovery plans must not exceed the commitment's maximum delay (STRATEGIC customers: 0 days). Any plan that changes a
contractual delivery date requires approval and account-team notification. No external customer message may be sent
without authorization.

## Financial authority

### fin-5.1 — Approval tiers
Recovery spend up to $5,000 with revised margin ≥ 22% may be auto-approved. Up to $25,000 with margin ≥ 18% requires an
Operations Manager. Anything else requires a Director. Plans below the 15% margin floor are not permitted.
