"""Runs the enterprise-side half of the vertical slice locally and prints what happens.

  1. ERP simulator records a supplier delay (PO-10082) -> transactional outbox      [SIMULATED ERP]
  2. Event gateway relays the outbox event                                          [file sink = SIMULATED;
                                                                                     --sink salesforce = REAL publish]
  3. Investigation data the Salesforce agents read (ATP, alternates, lanes)        [SIMULATED ERP]
  4. Deterministic optimization engine ranks strategies                             [REAL engine code]
  5. Idempotent execution + partial-failure behaviour of the ERP write APIs        [SIMULATED ERP]

Steps CLASSIFY -> INVESTIGATE -> PLAN -> VALIDATE -> APPROVE -> EXECUTE -> VERIFY run in Salesforce
Apex (NxOpsOrchestrator). They are NOT re-implemented here. See docs/deployment.md.

Usage:
  .venv/bin/python demo/scripts/run_local_slice.py
  .venv/bin/python demo/scripts/run_local_slice.py --sink salesforce --sf-org <org-alias>   # publishes a real Platform Event
"""
import argparse
import json
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "services"), str(ROOT)]

from fastapi.testclient import TestClient  # noqa: E402

from erp_simulator.app import create_app  # noqa: E402
from erp_simulator.store import Store  # noqa: E402
from event_gateway.gateway import FileSink, OutboxSource, Relay, SalesforceSink  # noqa: E402
from optimization_engine.engine import EvaluateRequest, evaluate  # noqa: E402
from services.tests.builders import KEY, build_request  # noqa: E402


def banner(s):
    print(f"\n=== {s} " + "=" * max(0, 70 - len(s)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sink", choices=["file", "salesforce"], default="file")
    ap.add_argument("--sf-org")
    ap.add_argument("--event-id", default="EVT-10001")
    args = ap.parse_args()
    erp = TestClient(create_app(Store(":memory:")))

    banner("1. ERP records supplier delay (SIMULATED ERP)")
    r = erp.post("/v1/admin/scenarios/supplier-delay", headers=KEY,
                 json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22", "event_id": args.event_id}).json()
    print(json.dumps(r))

    banner(f"2. Event gateway relay -> {args.sink} sink")
    sink = SalesforceSink.from_sf_cli(args.sf_org) if args.sink == "salesforce" else \
        FileSink(Path(tempfile.gettempdir()) / "meridian-outbox.jsonl")
    print(json.dumps(Relay(OutboxSource("http://erp", KEY["X-API-Key"], client=erp), sink).relay_once(), indent=1))
    if args.sink == "file":
        print("(SIMULATED: nothing was sent to Salesforce. Use --sink salesforce --sf-org <alias> for a real publish.)")

    banner("3. Investigation data (what Inventory / Supplier / Logistics agents read)")
    for p in erp.get("/v1/inventory/atp", params={"product_id": "PROD-301", "exclude_warehouse_id": "WH-DAL"},
                     headers=KEY).json()["positions"]:
        print(f"  {p['warehouse_id']}: on_hand={p['on_hand']:>6} reserved={p['reserved']:>6} "
              f"safety={p['safety_stock']:>4} -> ATP={p['atp']}")

    banner("4. Deterministic optimization engine")
    resp = evaluate(EvaluateRequest(**build_request(erp)))
    print(f"  engine {resp.engine_version}  input_hash {resp.input_hash[:16]}…  feasible={resp.feasible_count}")
    print(f"  {'rank':>4}  {'strategy':<32} {'cost':>10} {'ETA':>11} {'delay':>5} {'margin':>7} {'risk':>6}  violations")
    for s in resp.strategies:
        print(f"  {str(s.rank or '-'):>4}  {s.strategy_code:<32} {float(s.recovery_cost):>10,.2f} {str(s.eta_date):>11} "
              f"{s.delay_days:>5} {float(s.revised_margin_pct):>6.2f}% {s.risk_level:>6}  {','.join(s.violations)}")
    rec = next(s for s in resp.strategies if s.strategy_code == resp.recommended_strategy_code)
    print(f"\n  RECOMMENDED {rec.strategy_code}: " + "; ".join(f"{c.label} = {float(c.amount):,.2f} ({c.formula})"
                                                       for c in rec.cost_breakdown))

    banner("5. ERP write APIs: idempotency and partial success (what the Execution Agent relies on)")
    t = rec.actions[0].params
    erp.post("/v1/admin/faults", headers=KEY, json={"operation": "create_transfer", "mode": "error_after_commit"})
    h = dict(KEY, **{"Idempotency-Key": "NX-demo-transfer-1"})
    first = erp.post("/v1/inventory/transfers", headers=h, json=dict(t, reference="INC-DEMO"))
    print(f"  attempt 1: HTTP {first.status_code} {first.json()['error']['code']} (committed, response lost)")
    found = erp.get("/v1/inventory/transfers", params={"idempotency_key": "NX-demo-transfer-1"}, headers=KEY).json()["transfer"]
    print(f"  lookup by key: {found['transfer_id']} status={found['status']}  -> partial success detected, not re-sent")
    again = erp.post("/v1/inventory/transfers", headers=h, json=dict(t, reference="INC-DEMO"))
    print(f"  replay with same key: HTTP {again.status_code} same id={again.json()['transfer']['transfer_id'] == found['transfer_id']}"
          f" Idempotent-Replay={again.headers['Idempotent-Replay']}")


if __name__ == "__main__":
    main()
