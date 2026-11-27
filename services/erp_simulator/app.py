"""Simulated enterprise backend (ERP + WMS + SRM + TMS) for Meridian AI.

SIMULATION. This service stands in for the enterprise systems that Salesforce integrates with.
It is deliberately realistic about the parts that matter to the orchestration layer:

  * available-to-promise is computed, never stored (on_hand - reserved - safety_stock)
  * write operations require an Idempotency-Key and replay the original response on retry
  * reusing a key with a different payload is rejected (409)
  * server-side business validation (approved vendor, valid contract, ATP) is enforced here too
  * fault injection can fail an operation before commit, or AFTER commit (partial success)
  * disruptions are written to a transactional outbox and relayed by services/event_gateway

Run:  uvicorn erp_simulator.app:app --app-dir services --port 8001
"""
import json
import os
import uuid
from datetime import date
from typing import Any, Callable, Dict, List, Optional, Tuple

from fastapi import Depends, FastAPI, Header, Query, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from .store import Store, request_hash, utc_now

SYSTEM = "ERP-SIM"


class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str, retryable: bool = False):
        self.status, self.code, self.message, self.retryable = status, code, message, retryable


def provenance() -> Dict[str, Any]:
    return {"system": SYSTEM, "simulated": True, "as_of": utc_now()}


def atp(row: Dict[str, Any]) -> int:
    return max(0, int(row["on_hand"]) - int(row["reserved"]) - int(row["safety_stock"]))


# ---------------------------------------------------------------------------- request models
class TransferRequest(BaseModel):
    product_id: str = Field(min_length=1, max_length=40)
    from_warehouse_id: str = Field(min_length=1, max_length=40)
    to_warehouse_id: str = Field(min_length=1, max_length=40)
    quantity: int = Field(gt=0, le=1_000_000)
    reference: str = Field(default="", max_length=80)


class PurchaseOrderRequest(BaseModel):
    supplier_id: str = Field(min_length=1, max_length=40)
    component_id: str = Field(min_length=1, max_length=40)
    quantity: int = Field(gt=0, le=1_000_000)
    deliver_to_warehouse_id: str = Field(min_length=1, max_length=40)
    expedite: bool = False
    reference: str = Field(default="", max_length=80)


class FaultRequest(BaseModel):
    operation: str  # create_transfer | create_purchase_order | get_atp | ...
    mode: str  # error_before_commit | error_after_commit | reject
    times: int = 1  # -1 = always


class SupplierDelayRequest(BaseModel):
    po_id: str
    revised_delivery_date: date
    event_id: Optional[str] = None


# ---------------------------------------------------------------------------- app factory
def create_app(store: Optional[Store] = None) -> FastAPI:
    store = store or Store(os.environ.get("MERIDIAN_ERP_DB", ":memory:"))
    api_key = os.environ.get("MERIDIAN_API_KEY")  # unset: every protected request is rejected
    faults: Dict[str, Dict[str, Any]] = {}
    app = FastAPI(title="Meridian ERP Simulator", version="1.0.0",
                  description="SIMULATED ERP/WMS/SRM/TMS for Meridian AI. Not a real enterprise system.")
    app.state.store = store
    app.state.faults = faults

    @app.exception_handler(ApiError)
    async def _api_error(_: Request, exc: ApiError):
        return JSONResponse(status_code=exc.status, content={"error": {
            "code": exc.code, "message": exc.message, "retryable": exc.retryable}})

    @app.middleware("http")
    async def _call_log(request: Request, call_next):
        response = await call_next(request)
        if request.url.path.startswith("/v1/") and not request.url.path.startswith("/v1/admin"):
            store.log_call(request.method, request.url.path, request.headers.get("idempotency-key"),
                           response.status_code)
        return response

    def require_key(x_api_key: Optional[str] = Header(default=None)) -> None:
        if not api_key or x_api_key != api_key:
            raise ApiError(401, "UNAUTHORIZED", "missing or invalid X-API-Key")

    def fault(operation: str, phase: str) -> None:
        spec = faults.get(operation)
        if not spec or spec["times"] == 0:
            return
        mode = spec["mode"]
        hit = (phase == "before" and mode in ("error_before_commit", "reject")) or \
              (phase == "after" and mode == "error_after_commit")
        if not hit:
            return
        if spec["times"] > 0:
            spec["times"] -= 1
        if mode == "reject":
            raise ApiError(422, "INJECTED_REJECTION", f"injected permanent failure for {operation}")
        raise ApiError(503, "SERVICE_UNAVAILABLE", f"injected transient failure for {operation} ({phase} commit)",
                       retryable=True)

    def idempotent(operation: str, key: Optional[str], payload: Dict[str, Any],
                   fn: Callable[[Any], Tuple[int, Dict[str, Any]]]) -> JSONResponse:
        if not key or len(key) > 128:
            raise ApiError(400, "IDEMPOTENCY_KEY_REQUIRED", "Idempotency-Key header (<=128 chars) is required")
        fault(operation, "before")
        req_hash = request_hash({"op": operation, **payload})
        with store.tx() as cur:
            prior = store.idempotent_lookup(cur, key)
            if prior:
                if prior["request_hash"] != req_hash or prior["operation"] != operation:
                    raise ApiError(409, "IDEMPOTENCY_KEY_REUSED",
                                   "Idempotency-Key was already used with a different request")
                return JSONResponse(status_code=prior["status_code"], content=json.loads(prior["response_json"]),
                                    headers={"Idempotent-Replay": "true"})
            status, body = fn(cur)
            store.idempotent_save(cur, key, operation, req_hash, status, body)
        fault(operation, "after")  # committed already: simulates a lost response / partial success
        return JSONResponse(status_code=status, content=body, headers={"Idempotent-Replay": "false"})

    # ------------------------------------------------------------------------ read APIs
    @app.get("/health")
    def health():
        return {"status": "ok", "system": SYSTEM, "simulated": True}

    @app.get("/v1/purchase-orders/{po_id}", dependencies=[Depends(require_key)])
    def get_po(po_id: str):
        po = store.one("SELECT * FROM purchase_orders WHERE po_id = ?", (po_id,))
        if not po:
            raise ApiError(404, "PO_NOT_FOUND", f"purchase order {po_id} not found")
        return {"purchase_order": _po_view(po), "data_provenance": provenance()}

    @app.get("/v1/purchase-orders", dependencies=[Depends(require_key)])
    def find_po(idempotency_key: str = Query(..., max_length=128)):
        po = store.one("SELECT * FROM purchase_orders WHERE idempotency_key = ?", (idempotency_key,))
        return {"purchase_order": _po_view(po) if po else None, "data_provenance": provenance()}

    @app.get("/v1/purchase-orders/{po_id}/impacted-orders", dependencies=[Depends(require_key)])
    def impacted_orders(po_id: str):
        fault("get_impacted_orders", "before")
        po = store.one("SELECT * FROM purchase_orders WHERE po_id = ?", (po_id,))
        if not po:
            raise ApiError(404, "PO_NOT_FOUND", f"purchase order {po_id} not found")
        orders = store.query(
            "SELECT so.*, p.component_id, p.production_lead_days FROM sales_orders so "
            "JOIN products p ON p.product_id = so.product_id WHERE so.order_id = ?", (po["allocated_order_id"],))
        result = []
        for so in orders:
            inv = store.one("SELECT * FROM inventory WHERE warehouse_id = ? AND product_id = ?",
                            (so["ship_from_warehouse_id"], so["product_id"])) or {"reserved": 0}
            allocated = min(int(inv["reserved"]), int(so["quantity"]))
            result.append({
                "order_id": so["order_id"], "customer_id": so["customer_id"], "product_id": so["product_id"],
                "component_id": so["component_id"], "ordered_qty": so["quantity"], "allocated_qty": allocated,
                "dependent_qty": min(int(po["quantity"]), int(so["quantity"]) - allocated),
                "ship_from_warehouse_id": so["ship_from_warehouse_id"], "need_by_date": so["need_by_date"],
                "unit_price": so["unit_price"], "unit_standard_cost": so["unit_standard_cost"],
                "production_lead_days": so["production_lead_days"]})
        return {"purchase_order": _po_view(po), "impacted_orders": result, "data_provenance": provenance()}

    @app.get("/v1/sales-orders/{order_id}", dependencies=[Depends(require_key)])
    def get_sales_order(order_id: str):
        so = store.one("SELECT * FROM sales_orders WHERE order_id = ?", (order_id,))
        if not so:
            raise ApiError(404, "ORDER_NOT_FOUND", f"sales order {order_id} not found")
        return {"sales_order": so, "data_provenance": provenance()}

    @app.get("/v1/inventory/atp", dependencies=[Depends(require_key)])
    def get_atp(product_id: str = Query(..., max_length=40), exclude_warehouse_id: Optional[str] = None):
        fault("get_atp", "before")
        rows = store.query("SELECT * FROM inventory WHERE product_id = ? ORDER BY warehouse_id", (product_id,))
        positions = [{"warehouse_id": r["warehouse_id"], "on_hand": r["on_hand"], "reserved": r["reserved"],
                      "safety_stock": r["safety_stock"], "atp": atp(r)}
                     for r in rows if r["warehouse_id"] != exclude_warehouse_id]
        return {"product_id": product_id, "positions": positions,
                "formula": "atp = max(0, on_hand - reserved - safety_stock)", "data_provenance": provenance()}

    @app.get("/v1/suppliers/alternates", dependencies=[Depends(require_key)])
    def alternates(component_id: str = Query(..., max_length=40), exclude_supplier_id: Optional[str] = None):
        fault("get_alternates", "before")
        comp = store.one("SELECT * FROM components WHERE component_id = ?", (component_id,))
        if not comp:
            raise ApiError(404, "COMPONENT_NOT_FOUND", f"component {component_id} not found")
        rows = store.query(
            "SELECT o.*, s.name, s.approved_vendor, s.reliability_score, c.contract_id, c.status AS contract_status, "
            "c.valid_until AS contract_valid_until FROM supplier_offers o JOIN suppliers s ON s.supplier_id = o.supplier_id "
            "LEFT JOIN contracts c ON c.supplier_id = o.supplier_id WHERE o.component_id = ? ORDER BY o.supplier_id",
            (component_id,))
        offers = [{"supplier_id": r["supplier_id"], "supplier_name": r["name"],
                   "approved_vendor": bool(r["approved_vendor"]), "contract_id": r["contract_id"],
                   "contract_status": r["contract_status"], "contract_valid_until": r["contract_valid_until"],
                   "unit_price": r["unit_price"], "baseline_unit_price": comp["standard_unit_price"],
                   "lead_time_days": r["lead_time_days"], "max_qty": r["max_qty"], "expedite_fee": r["expedite_fee"],
                   "reliability_score": r["reliability_score"]}
                  for r in rows if r["supplier_id"] != exclude_supplier_id]
        return {"component_id": component_id, "offers": offers, "data_provenance": provenance()}

    @app.get("/v1/logistics/quotes", dependencies=[Depends(require_key)])
    def quotes(to_warehouse_id: str = Query(..., max_length=40), from_warehouse_ids: str = Query(..., max_length=400)):
        fault("get_quotes", "before")
        sources = [s.strip() for s in from_warehouse_ids.split(",") if s.strip()][:20]
        out = []
        for src in sources:
            lane = store.one("SELECT * FROM lanes WHERE from_warehouse_id = ? AND to_warehouse_id = ?",
                             (src, to_warehouse_id))
            if lane:
                out.append(lane)
        return {"to_warehouse_id": to_warehouse_id, "quotes": out, "data_provenance": provenance()}

    @app.get("/v1/inventory/transfers/{transfer_id}", dependencies=[Depends(require_key)])
    def get_transfer(transfer_id: str):
        t = store.one("SELECT * FROM transfers WHERE transfer_id = ?", (transfer_id,))
        if not t:
            raise ApiError(404, "TRANSFER_NOT_FOUND", f"transfer {transfer_id} not found")
        return {"transfer": t, "data_provenance": provenance()}

    @app.get("/v1/inventory/transfers", dependencies=[Depends(require_key)])
    def find_transfer(idempotency_key: str = Query(..., max_length=128)):
        t = store.one("SELECT * FROM transfers WHERE idempotency_key = ?", (idempotency_key,))
        return {"transfer": t, "data_provenance": provenance()}

    # ------------------------------------------------------------------------ write APIs
    @app.post("/v1/inventory/transfers", dependencies=[Depends(require_key)], status_code=201)
    def create_transfer(body: TransferRequest, idempotency_key: Optional[str] = Header(default=None)):
        payload = body.model_dump()

        def op(cur):
            if body.from_warehouse_id == body.to_warehouse_id:
                raise ApiError(422, "INVALID_TRANSFER", "source and destination warehouse must differ")
            src = cur.execute("SELECT * FROM inventory WHERE warehouse_id = ? AND product_id = ?",
                              (body.from_warehouse_id, body.product_id)).fetchone()
            if not src:
                raise ApiError(422, "UNKNOWN_POSITION", "no inventory position at source warehouse")
            available = atp(dict(src))
            if available < body.quantity:
                raise ApiError(422, "INSUFFICIENT_ATP",
                               f"requested {body.quantity} but only {available} available at {body.from_warehouse_id}")
            transfer_id = f"TRF-{uuid.uuid4().hex[:10].upper()}"
            cur.execute("UPDATE inventory SET reserved = reserved + ? WHERE warehouse_id = ? AND product_id = ?",
                        (body.quantity, body.from_warehouse_id, body.product_id))
            cur.execute("INSERT INTO transfers VALUES (?,?,?,?,?,?,?,?,?,?)",
                        (transfer_id, body.product_id, body.from_warehouse_id, body.to_warehouse_id, body.quantity,
                         "CONFIRMED", body.reference, idempotency_key, utc_now(), None))
            row = dict(cur.execute("SELECT * FROM transfers WHERE transfer_id = ?", (transfer_id,)).fetchone())
            return 201, {"transfer": row, "data_provenance": provenance()}

        return idempotent("create_transfer", idempotency_key, payload, op)

    @app.post("/v1/inventory/transfers/{transfer_id}/cancel", dependencies=[Depends(require_key)])
    def cancel_transfer(transfer_id: str, idempotency_key: Optional[str] = Header(default=None)):
        def op(cur):
            t = cur.execute("SELECT * FROM transfers WHERE transfer_id = ?", (transfer_id,)).fetchone()
            if not t:
                raise ApiError(404, "TRANSFER_NOT_FOUND", f"transfer {transfer_id} not found")
            t = dict(t)
            if t["status"] == "CONFIRMED":
                cur.execute("UPDATE inventory SET reserved = MAX(0, reserved - ?) WHERE warehouse_id = ? AND product_id = ?",
                            (t["quantity"], t["from_warehouse_id"], t["product_id"]))
                cur.execute("UPDATE transfers SET status = 'CANCELLED', cancelled_at = ? WHERE transfer_id = ?",
                            (utc_now(), transfer_id))
            elif t["status"] != "CANCELLED":
                raise ApiError(422, "NOT_CANCELLABLE", f"transfer in status {t['status']} cannot be cancelled")
            row = dict(cur.execute("SELECT * FROM transfers WHERE transfer_id = ?", (transfer_id,)).fetchone())
            return 200, {"transfer": row, "data_provenance": provenance()}

        return idempotent("cancel_transfer", idempotency_key, {"transfer_id": transfer_id}, op)

    @app.post("/v1/purchase-orders", dependencies=[Depends(require_key)], status_code=201)
    def create_po(body: PurchaseOrderRequest, idempotency_key: Optional[str] = Header(default=None)):
        payload = body.model_dump()

        def op(cur):
            sup = cur.execute("SELECT * FROM suppliers WHERE supplier_id = ?", (body.supplier_id,)).fetchone()
            if not sup or not sup["approved_vendor"]:
                raise ApiError(422, "SUPPLIER_NOT_APPROVED", f"{body.supplier_id} is not an approved vendor")
            ctr = cur.execute("SELECT * FROM contracts WHERE supplier_id = ? AND status = 'ACTIVE' AND valid_until >= ?",
                              (body.supplier_id, date.today().isoformat())).fetchone()
            if not ctr:
                raise ApiError(422, "NO_ACTIVE_CONTRACT", f"{body.supplier_id} has no active contract")
            offer = cur.execute("SELECT * FROM supplier_offers WHERE supplier_id = ? AND component_id = ?",
                                (body.supplier_id, body.component_id)).fetchone()
            if not offer:
                raise ApiError(422, "NO_OFFER", f"{body.supplier_id} does not supply {body.component_id}")
            if body.quantity > offer["max_qty"]:
                raise ApiError(422, "EXCEEDS_SUPPLIER_CAPACITY", f"max {offer['max_qty']} units")
            po_id = f"PO-{uuid.uuid4().hex[:8].upper()}"
            cur.execute("INSERT INTO purchase_orders (po_id, supplier_id, component_id, quantity, unit_price, "
                        "expected_delivery_date, status, deliver_to_warehouse_id, expedite, reference, idempotency_key, "
                        "created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                        (po_id, body.supplier_id, body.component_id, body.quantity, offer["unit_price"],
                         None, "SUBMITTED", body.deliver_to_warehouse_id, int(body.expedite), body.reference,
                         idempotency_key, utc_now()))
            row = dict(cur.execute("SELECT * FROM purchase_orders WHERE po_id = ?", (po_id,)).fetchone())
            return 201, {"purchase_order": _po_view(row), "data_provenance": provenance()}

        return idempotent("create_purchase_order", idempotency_key, payload, op)

    # ------------------------------------------------------------------------ admin / simulation control
    @app.post("/v1/admin/reset", dependencies=[Depends(require_key)])
    def reset():
        store.reset()
        faults.clear()
        return {"status": "reset"}

    @app.post("/v1/admin/faults", dependencies=[Depends(require_key)])
    def add_fault(body: FaultRequest):
        if body.mode not in ("error_before_commit", "error_after_commit", "reject"):
            raise ApiError(422, "INVALID_FAULT_MODE", body.mode)
        faults[body.operation] = {"mode": body.mode, "times": body.times}
        return {"faults": faults}

    @app.delete("/v1/admin/faults", dependencies=[Depends(require_key)])
    def clear_faults():
        faults.clear()
        return {"faults": faults}

    @app.post("/v1/admin/scenarios/supplier-delay", dependencies=[Depends(require_key)])
    def supplier_delay(body: SupplierDelayRequest):
        """Records a supplier delay in the ERP and writes the disruption to the outbox atomically."""
        with store.tx() as cur:
            po = cur.execute("SELECT * FROM purchase_orders WHERE po_id = ?", (body.po_id,)).fetchone()
            if not po:
                raise ApiError(404, "PO_NOT_FOUND", body.po_id)
            po = dict(po)
            cur.execute("UPDATE purchase_orders SET revised_delivery_date = ?, status = 'DELAYED' WHERE po_id = ?",
                        (body.revised_delivery_date.isoformat(), body.po_id))
            product = cur.execute("SELECT product_id FROM products WHERE component_id = ?",
                                  (po["component_id"],)).fetchone()
            event_id = store.add_outbox(cur, "SUPPLIER_DELAY", {
                "event_id": body.event_id, "event_type": "SUPPLIER_DELAY", "source_system": SYSTEM,
                "supplier_id": po["supplier_id"], "purchase_order_id": po["po_id"],
                "expected_delivery_date": po["expected_delivery_date"],
                "revised_delivery_date": body.revised_delivery_date.isoformat(),
                "affected_product_id": product["product_id"] if product else None,
                "occurred_at": utc_now()})
        return {"event_id": event_id, "status": "QUEUED_IN_OUTBOX"}

    @app.get("/v1/admin/outbox", dependencies=[Depends(require_key)])
    def outbox(status: str = "PENDING", limit: int = Query(50, le=500)):
        rows = store.query("SELECT * FROM outbox WHERE status = ? ORDER BY created_at, event_id LIMIT ?", (status, limit))
        for r in rows:
            r["payload"] = json.loads(r.pop("payload_json"))
        return {"events": rows}

    @app.post("/v1/admin/outbox/{event_id}/ack", dependencies=[Depends(require_key)])
    def ack(event_id: str, delivered: bool = True, error: Optional[str] = None):
        with store.tx() as cur:
            cur.execute("UPDATE outbox SET status = ?, attempts = attempts + 1, delivered_at = ?, last_error = ? "
                        "WHERE event_id = ?", ("DELIVERED" if delivered else "PENDING",
                                               utc_now() if delivered else None, (error or "")[:500], event_id))
        return {"event_id": event_id, "delivered": delivered}

    @app.get("/v1/admin/call-log", dependencies=[Depends(require_key)])
    def call_log(limit: int = Query(200, le=2000)):
        return {"calls": store.query("SELECT * FROM call_log ORDER BY seq DESC LIMIT ?", (limit,))}

    return app


def _po_view(po: Dict[str, Any]) -> Dict[str, Any]:
    keys = ["po_id", "supplier_id", "component_id", "quantity", "unit_price", "expected_delivery_date",
            "revised_delivery_date", "status", "allocated_order_id", "deliver_to_warehouse_id", "expedite",
            "reference", "idempotency_key", "created_at"]
    return {k: po.get(k) for k in keys}


app = create_app()
