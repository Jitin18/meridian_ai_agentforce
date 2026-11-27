"""Generates Apex contract fixtures from the REAL Python services.

The Apex HttpCalloutMock (NxOpsEnterpriseMock) serves these responses, so Apex tests exercise
exactly the payload shapes the services produce. tests/test_contracts.py fails if this file is
stale relative to the services.

Usage: .venv/bin/python contracts/generate_fixtures.py
Writes: contracts/fixtures/enterprise_fixtures.json
        force-app/main/default/staticresources/NxOpsContractFixtures.json (+ meta)
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "services"), str(ROOT)]

from fastapi.testclient import TestClient  # noqa: E402

from erp_simulator.app import create_app as create_erp  # noqa: E402
from erp_simulator.store import Store  # noqa: E402
from optimization_engine.engine import EvaluateRequest, evaluate  # noqa: E402
from services.tests.builders import KEY, build_request  # noqa: E402

VOLATILE = {"as_of", "created_at", "transfer_id", "po_id_generated"}


def scrub(obj):
    if isinstance(obj, dict):
        return {k: ("<volatile>" if k in VOLATILE else scrub(v)) for k, v in obj.items()}
    if isinstance(obj, list):
        return [scrub(v) for v in obj]
    return obj


def build():
    erp = TestClient(create_erp(Store(":memory:")))
    erp.post("/v1/admin/scenarios/supplier-delay", json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22",
                                                         "event_id": "EVT-10001"}, headers=KEY)
    g = lambda path, **params: scrub(erp.get(path, params=params, headers=KEY).json())
    fixtures = {
        "GET /v1/purchase-orders/PO-10082/impacted-orders": g("/v1/purchase-orders/PO-10082/impacted-orders"),
        "GET /v1/inventory/atp?product_id=PROD-301": g("/v1/inventory/atp", product_id="PROD-301",
                                                       exclude_warehouse_id="WH-DAL"),
        "GET /v1/suppliers/alternates?component_id=COMP-301": g("/v1/suppliers/alternates", component_id="COMP-301",
                                                                exclude_supplier_id="SUP-204"),
        "GET /v1/logistics/quotes?to_warehouse_id=WH-DAL": g("/v1/logistics/quotes", to_warehouse_id="WH-DAL",
                                                             from_warehouse_ids="WH-ATL,WH-MEM,WH-RNO"),
    }
    t = erp.post("/v1/inventory/transfers", json={"product_id": "PROD-301", "from_warehouse_id": "WH-MEM",
                                                   "to_warehouse_id": "WH-DAL", "quantity": 5000, "reference": "X"},
                 headers=dict(KEY, **{"Idempotency-Key": "fixture-t"})).json()
    p = erp.post("/v1/purchase-orders", json={"supplier_id": "SUP-311", "component_id": "COMP-301", "quantity": 3000,
                                              "deliver_to_warehouse_id": "WH-DAL", "expedite": True, "reference": "X"},
                 headers=dict(KEY, **{"Idempotency-Key": "fixture-p"})).json()
    fixtures["POST /v1/inventory/transfers"] = scrub(t)
    p["purchase_order"]["po_id"] = "<volatile>"
    fixtures["POST /v1/purchase-orders"] = scrub(p)
    fixtures["ERROR 422 INSUFFICIENT_ATP"] = erp.post(
        "/v1/inventory/transfers", json={"product_id": "PROD-301", "from_warehouse_id": "WH-RNO",
                                         "to_warehouse_id": "WH-DAL", "quantity": 500},
        headers=dict(KEY, **{"Idempotency-Key": "fixture-e"})).json()
    req = build_request(erp)
    # Recompute against the pre-execution state so the plan matches the investigation fixtures above.
    erp2 = TestClient(create_erp(Store(":memory:")))
    erp2.post("/v1/admin/scenarios/supplier-delay", json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22"},
              headers=KEY)
    req = build_request(erp2)
    fixtures["POST /v1/strategies/evaluate"] = evaluate(EvaluateRequest(**req)).model_dump(mode="json")
    fixtures["_engine_request_required_keys"] = sorted(EvaluateRequest.model_json_schema()["required"])
    fixtures["_meta"] = {"generator": "contracts/generate_fixtures.py", "simulated": True,
                         "scenario": "SUPPLIER_DELAY PO-10082 -> ORD-1001"}
    return fixtures


def main():
    fx = build()
    text = json.dumps(fx, indent=1, sort_keys=True) + "\n"
    (ROOT / "contracts" / "fixtures").mkdir(parents=True, exist_ok=True)
    (ROOT / "contracts" / "fixtures" / "enterprise_fixtures.json").write_text(text)
    sr = ROOT / "force-app" / "main" / "default" / "staticresources"
    sr.mkdir(parents=True, exist_ok=True)
    (sr / "NxOpsContractFixtures.json").write_text(text)
    (sr / "NxOpsContractFixtures.resource-meta.xml").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n<StaticResource xmlns="http://soap.sforce.com/2006/04/metadata">\n'
        "    <cacheControl>Private</cacheControl>\n    <contentType>application/json</contentType>\n"
        "    <description>Contract fixtures generated from the Meridian Python services for Apex tests.</description>\n"
        "</StaticResource>\n")
    print("fixtures:", len(fx))


if __name__ == "__main__":
    main()
