"""Reference mapping from investigation data to an engine request.

This mirrors what the Salesforce agents do (NxOpsInventoryAgent, NxOpsSupplierAgent,
NxOpsLogisticsAgent, NxOpsCustomerAgent -> NxOpsStrategyService). It is used by tests and by
the contract-fixture generator, so Apex mocks are produced by the real services.
"""
import os
import secrets

# Tests and demos use the caller's MERIDIAN_API_KEY, or a throwaway one generated per run and never stored.
os.environ["MERIDIAN_API_KEY"] = os.environ.get("MERIDIAN_API_KEY") or secrets.token_hex(16)
KEY = {"X-API-Key": os.environ["MERIDIAN_API_KEY"]}

# Values that live in Salesforce in the real flow (Order.TotalAmount, Delivery_Commitment__c).
SALESFORCE_FACTS = {
    "ORD-1001": {"order_revenue": 250000.00, "sla_penalty_per_day": 2500.00, "max_delay_days": 0,
                 "promised_date": "2026-12-18", "service_tier": "STRATEGIC"},
}


def build_request(erp, po_id="PO-10082", evaluation_date="2026-12-08", min_margin_pct=15.0, risk_tolerance=0.5):
    impact = erp.get(f"/v1/purchase-orders/{po_id}/impacted-orders", headers=KEY).json()
    po, order = impact["purchase_order"], impact["impacted_orders"][0]
    dest = order["ship_from_warehouse_id"]
    positions = erp.get("/v1/inventory/atp", params={"product_id": order["product_id"],
                                                     "exclude_warehouse_id": dest}, headers=KEY).json()["positions"]
    sources = [p["warehouse_id"] for p in positions if p["atp"] > 0]
    quotes = erp.get("/v1/logistics/quotes", params={"to_warehouse_id": dest,
                                                     "from_warehouse_ids": ",".join(sources)}, headers=KEY).json()["quotes"]
    offers = erp.get("/v1/suppliers/alternates", params={"component_id": order["component_id"],
                                                         "exclude_supplier_id": po["supplier_id"]}, headers=KEY).json()["offers"]
    sf = SALESFORCE_FACTS[order["order_id"]]
    return {
        "incident_id": "INC-TEST-0001",
        "evaluation_date": evaluation_date,
        "product_id": order["product_id"],
        "component_id": order["component_id"],
        "shortfall_qty": order["dependent_qty"],
        "need_by_date": sf["promised_date"],
        "destination_warehouse_id": dest,
        "delayed_supply": {"po_id": po["po_id"], "supplier_id": po["supplier_id"],
                           "revised_available_date": po["revised_delivery_date"] or po["expected_delivery_date"],
                           "production_lead_days": order["production_lead_days"], "reliability_score": 0.91},
        "inventory_positions": [{"warehouse_id": p["warehouse_id"], "atp": p["atp"]} for p in positions],
        "transfer_quotes": quotes,
        "supplier_offers": offers,
        "financials": {"order_revenue": sf["order_revenue"],
                       "base_fulfillment_cost": round(order["ordered_qty"] * order["unit_standard_cost"], 2),
                       "ordered_qty": order["ordered_qty"], "sla_penalty_per_day": sf["sla_penalty_per_day"]},
        "constraints": {"max_delay_days": sf["max_delay_days"], "min_margin_pct": min_margin_pct,
                        "risk_tolerance": risk_tolerance},
    }
