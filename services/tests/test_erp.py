from fastapi.testclient import TestClient

from erp_simulator.app import create_app as create_erp
from erp_simulator.store import Store
from tests.builders import KEY

TRANSFER = {"product_id": "PROD-301", "from_warehouse_id": "WH-MEM", "to_warehouse_id": "WH-DAL",
            "quantity": 5000, "reference": "INC-1"}


def atp_of(erp, wh):
    pos = erp.get("/v1/inventory/atp", params={"product_id": "PROD-301"}, headers=KEY).json()["positions"]
    return {p["warehouse_id"]: p for p in pos}[wh]


def test_auth_required(erp):
    assert erp.get("/v1/inventory/atp", params={"product_id": "PROD-301"}).status_code == 401


def test_atp_distinguishes_physical_from_available(erp):
    rno = atp_of(erp, "WH-RNO")
    assert rno["on_hand"] == 4000 and rno["reserved"] == 3800 and rno["atp"] == 200
    atl = atp_of(erp, "WH-ATL")
    assert atl["on_hand"] == 2500 and atl["safety_stock"] == 500 and atl["atp"] == 2000


def test_impacted_orders_shortfall(erp):
    data = erp.get("/v1/purchase-orders/PO-10082/impacted-orders", headers=KEY).json()
    o = data["impacted_orders"][0]
    assert (o["order_id"], o["ordered_qty"], o["allocated_qty"], o["dependent_qty"]) == ("ORD-1001", 50000, 42000, 8000)
    assert data["data_provenance"]["simulated"] is True


def test_transfer_requires_idempotency_key(erp):
    r = erp.post("/v1/inventory/transfers", json=TRANSFER, headers=KEY)
    assert r.status_code == 400 and r.json()["error"]["code"] == "IDEMPOTENCY_KEY_REQUIRED"


def test_transfer_is_idempotent(erp):
    h = dict(KEY, **{"Idempotency-Key": "k-1"})
    first = erp.post("/v1/inventory/transfers", json=TRANSFER, headers=h)
    second = erp.post("/v1/inventory/transfers", json=TRANSFER, headers=h)
    assert first.status_code == second.status_code == 201
    assert first.json()["transfer"]["transfer_id"] == second.json()["transfer"]["transfer_id"]
    assert second.headers["Idempotent-Replay"] == "true"
    assert atp_of(erp, "WH-MEM")["atp"] == 0  # reserved exactly once (5000 of 5000)


def test_idempotency_key_reuse_with_different_payload_rejected(erp):
    h = dict(KEY, **{"Idempotency-Key": "k-2"})
    erp.post("/v1/inventory/transfers", json=TRANSFER, headers=h)
    r = erp.post("/v1/inventory/transfers", json=dict(TRANSFER, quantity=10), headers=h)
    assert r.status_code == 409 and r.json()["error"]["code"] == "IDEMPOTENCY_KEY_REUSED"


def test_insufficient_atp_is_permanent(erp):
    r = erp.post("/v1/inventory/transfers", json=dict(TRANSFER, from_warehouse_id="WH-RNO", quantity=500),
                 headers=dict(KEY, **{"Idempotency-Key": "k-3"}))
    assert r.status_code == 422 and r.json()["error"] == {
        "code": "INSUFFICIENT_ATP", "message": "requested 500 but only 200 available at WH-RNO", "retryable": False}


def test_fault_after_commit_is_partial_success_and_retry_is_safe(erp):
    erp.post("/v1/admin/faults", json={"operation": "create_transfer", "mode": "error_after_commit"}, headers=KEY)
    h = dict(KEY, **{"Idempotency-Key": "k-4"})
    r1 = erp.post("/v1/inventory/transfers", json=TRANSFER, headers=h)
    assert r1.status_code == 503 and r1.json()["error"]["retryable"] is True
    # the client cannot know whether it committed -> look up by idempotency key
    found = erp.get("/v1/inventory/transfers", params={"idempotency_key": "k-4"}, headers=KEY).json()["transfer"]
    assert found and found["status"] == "CONFIRMED"
    r2 = erp.post("/v1/inventory/transfers", json=TRANSFER, headers=h)
    assert r2.status_code == 201 and r2.json()["transfer"]["transfer_id"] == found["transfer_id"]
    assert atp_of(erp, "WH-MEM")["atp"] == 0


def test_fault_before_commit_leaves_no_state(erp):
    erp.post("/v1/admin/faults", json={"operation": "create_transfer", "mode": "error_before_commit"}, headers=KEY)
    r = erp.post("/v1/inventory/transfers", json=TRANSFER, headers=dict(KEY, **{"Idempotency-Key": "k-5"}))
    assert r.status_code == 503
    assert erp.get("/v1/inventory/transfers", params={"idempotency_key": "k-5"}, headers=KEY).json()["transfer"] is None
    assert atp_of(erp, "WH-MEM")["atp"] == 5000


def test_cancel_transfer_releases_reservation(erp):
    t = erp.post("/v1/inventory/transfers", json=TRANSFER, headers=dict(KEY, **{"Idempotency-Key": "k-6"})).json()
    tid = t["transfer"]["transfer_id"]
    r = erp.post(f"/v1/inventory/transfers/{tid}/cancel", headers=dict(KEY, **{"Idempotency-Key": "k-6-c"}))
    assert r.json()["transfer"]["status"] == "CANCELLED"
    assert atp_of(erp, "WH-MEM")["atp"] == 5000


def test_server_enforces_approved_vendor_and_contract(erp):
    base = {"component_id": "COMP-301", "quantity": 1000, "deliver_to_warehouse_id": "WH-DAL"}
    r1 = erp.post("/v1/purchase-orders", json=dict(base, supplier_id="SUP-418"), headers=dict(KEY, **{"Idempotency-Key": "p1"}))
    r2 = erp.post("/v1/purchase-orders", json=dict(base, supplier_id="SUP-122"), headers=dict(KEY, **{"Idempotency-Key": "p2"}))
    r3 = erp.post("/v1/purchase-orders", json=dict(base, supplier_id="SUP-311", expedite=True),
                  headers=dict(KEY, **{"Idempotency-Key": "p3"}))
    assert r1.json()["error"]["code"] == "SUPPLIER_NOT_APPROVED"
    assert r2.json()["error"]["code"] == "NO_ACTIVE_CONTRACT"
    assert r3.status_code == 201 and r3.json()["purchase_order"]["status"] == "SUBMITTED"


def test_supplier_delay_writes_outbox_atomically(erp):
    r = erp.post("/v1/admin/scenarios/supplier-delay",
                 json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22", "event_id": "EVT-10001"}, headers=KEY)
    assert r.json() == {"event_id": "EVT-10001", "status": "QUEUED_IN_OUTBOX"}
    ev = erp.get("/v1/admin/outbox", headers=KEY).json()["events"]
    assert len(ev) == 1 and ev[0]["payload"]["revised_delivery_date"] == "2026-12-22"
    assert ev[0]["payload"]["affected_product_id"] == "PROD-301"
    po = erp.get("/v1/purchase-orders/PO-10082", headers=KEY).json()["purchase_order"]
    assert po["status"] == "DELAYED"


def test_rejects_every_request_when_no_api_key_is_configured(monkeypatch):
    monkeypatch.delenv("MERIDIAN_API_KEY")
    client = TestClient(create_erp(Store(":memory:")))
    assert client.get("/v1/inventory/atp", params={"product_id": "PROD-301"}).status_code == 401
    assert client.get("/v1/inventory/atp", params={"product_id": "PROD-301"}, headers=KEY).status_code == 401

