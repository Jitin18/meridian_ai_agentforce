"""Deterministic synthetic enterprise dataset for Meridian AI.

Fictional company: Calloway Housewares (consumer goods manufacturer).

The file is the single source of truth for:
  * the ERP / WMS / SRM / TMS simulator (services/erp_simulator), and
  * Salesforce demo seed data (demo/scripts/seed_salesforce.py).

The core scenario records (ORD-1001 / PO-10082 / SUP-204 / PROD-301) are hand-authored so
demo numbers are stable and explainable. Filler records are generated with a fixed RNG seed.
Every record is SIMULATED data; nothing here comes from a real company.

Usage:  python demo/seed-data/generate_seed.py  ->  writes demo/seed-data/enterprise_seed.json
"""
import json
import random
from pathlib import Path

SEED = 20261204
OUT = Path(__file__).with_name("enterprise_seed.json")

WAREHOUSES = [
    {"warehouse_id": "WH-DAL", "name": "Dallas Distribution Center", "region": "SOUTH-CENTRAL"},
    {"warehouse_id": "WH-MEM", "name": "Memphis Fulfillment Hub", "region": "SOUTH-EAST"},
    {"warehouse_id": "WH-ATL", "name": "Atlanta Regional Warehouse", "region": "SOUTH-EAST"},
    {"warehouse_id": "WH-RNO", "name": "Reno Western Hub", "region": "WEST"},
    {"warehouse_id": "WH-CHI", "name": "Chicago Midwest Hub", "region": "MIDWEST"},
]

PRODUCTS = [
    {"product_id": "PROD-301", "name": "Aluminum Cookware Set 10pc", "component_id": "COMP-301",
     "list_price": 5.00, "standard_cost": 3.60, "production_lead_days": 2},
    {"product_id": "PROD-302", "name": "Nonstick Fry Pan 12in", "component_id": "COMP-302",
     "list_price": 8.50, "standard_cost": 5.95, "production_lead_days": 2},
    {"product_id": "PROD-303", "name": "Stainless Stock Pot 8qt", "component_id": "COMP-303",
     "list_price": 12.00, "standard_cost": 8.10, "production_lead_days": 3},
    {"product_id": "PROD-304", "name": "Ceramic Bakeware Set", "component_id": "COMP-304",
     "list_price": 9.75, "standard_cost": 6.80, "production_lead_days": 2},
    {"product_id": "PROD-305", "name": "Cast Iron Skillet 10in", "component_id": "COMP-305",
     "list_price": 14.25, "standard_cost": 9.40, "production_lead_days": 4},
]

COMPONENTS = [
    {"component_id": "COMP-301", "name": "Anodized aluminum blank 10pc kit", "standard_unit_price": 1.20,
     "primary_supplier_id": "SUP-204"},
    {"component_id": "COMP-302", "name": "PTFE-coated pan blank", "standard_unit_price": 2.10,
     "primary_supplier_id": "SUP-115"},
    {"component_id": "COMP-303", "name": "18/10 stainless drawn shell", "standard_unit_price": 3.40,
     "primary_supplier_id": "SUP-311"},
    {"component_id": "COMP-304", "name": "Glazed ceramic body", "standard_unit_price": 2.75,
     "primary_supplier_id": "SUP-509"},
    {"component_id": "COMP-305", "name": "Cast iron casting", "standard_unit_price": 4.05,
     "primary_supplier_id": "SUP-115"},
]

SUPPLIERS = [
    {"supplier_id": "SUP-204", "name": "Apex Metals Ltd", "approved_vendor": True, "reliability_score": 0.91},
    {"supplier_id": "SUP-311", "name": "Ridgeway Alloys Inc", "approved_vendor": True, "reliability_score": 0.94},
    {"supplier_id": "SUP-418", "name": "Coastal Fabrication Co", "approved_vendor": False, "reliability_score": 0.97},
    {"supplier_id": "SUP-122", "name": "Granite Industrial Supply", "approved_vendor": True, "reliability_score": 0.89},
    {"supplier_id": "SUP-115", "name": "Lakeshore Castings", "approved_vendor": True, "reliability_score": 0.93},
    {"supplier_id": "SUP-509", "name": "Sunbelt Ceramics", "approved_vendor": True, "reliability_score": 0.90},
]

CONTRACTS = [
    {"contract_id": "CTR-204-A", "supplier_id": "SUP-204", "valid_from": "2026-01-01", "valid_until": "2027-12-31", "status": "ACTIVE"},
    {"contract_id": "CTR-311-A", "supplier_id": "SUP-311", "valid_from": "2026-03-01", "valid_until": "2027-06-30", "status": "ACTIVE"},
    {"contract_id": "CTR-418-P", "supplier_id": "SUP-418", "valid_from": "2026-11-01", "valid_until": "2027-10-31", "status": "PENDING_QUALIFICATION"},
    {"contract_id": "CTR-122-A", "supplier_id": "SUP-122", "valid_from": "2025-11-01", "valid_until": "2026-10-31", "status": "EXPIRED"},
    {"contract_id": "CTR-115-A", "supplier_id": "SUP-115", "valid_from": "2026-01-01", "valid_until": "2027-12-31", "status": "ACTIVE"},
    {"contract_id": "CTR-509-A", "supplier_id": "SUP-509", "valid_from": "2026-02-01", "valid_until": "2027-01-31", "status": "ACTIVE"},
]

# Supplier offers for components. Core scenario: COMP-301.
SUPPLIER_OFFERS = [
    {"supplier_id": "SUP-204", "component_id": "COMP-301", "unit_price": 1.20, "lead_time_days": 10, "max_qty": 60000, "expedite_fee": 0.00},
    {"supplier_id": "SUP-311", "component_id": "COMP-301", "unit_price": 2.35, "lead_time_days": 5, "max_qty": 20000, "expedite_fee": 1500.00},
    {"supplier_id": "SUP-418", "component_id": "COMP-301", "unit_price": 1.38, "lead_time_days": 4, "max_qty": 30000, "expedite_fee": 900.00},
    {"supplier_id": "SUP-122", "component_id": "COMP-301", "unit_price": 1.50, "lead_time_days": 6, "max_qty": 15000, "expedite_fee": 750.00},
]

# Inventory for the core scenario (PROD-301). Physical vs available is the point of WH-RNO.
CORE_INVENTORY = [
    {"warehouse_id": "WH-DAL", "product_id": "PROD-301", "on_hand": 42000, "reserved": 42000, "safety_stock": 0},
    {"warehouse_id": "WH-MEM", "product_id": "PROD-301", "on_hand": 6500, "reserved": 1500, "safety_stock": 0},
    {"warehouse_id": "WH-ATL", "product_id": "PROD-301", "on_hand": 2500, "reserved": 0, "safety_stock": 500},
    {"warehouse_id": "WH-RNO", "product_id": "PROD-301", "on_hand": 4000, "reserved": 3800, "safety_stock": 0},
    {"warehouse_id": "WH-CHI", "product_id": "PROD-301", "on_hand": 0, "reserved": 0, "safety_stock": 0},
]

# Freight lanes (TMS). cost_per_unit + fixed_cost per shipment; capacity per shipment window.
CORE_LANES = [
    {"from_warehouse_id": "WH-MEM", "to_warehouse_id": "WH-DAL", "carrier": "Delta Freightways", "mode": "LTL",
     "cost_per_unit": 0.45, "fixed_cost": 600.00, "transit_days": 2, "capacity_units": 12000, "on_time_rate": 0.97},
    {"from_warehouse_id": "WH-ATL", "to_warehouse_id": "WH-DAL", "carrier": "Peachline Logistics", "mode": "LTL",
     "cost_per_unit": 0.55, "fixed_cost": 650.00, "transit_days": 2, "capacity_units": 8000, "on_time_rate": 0.95},
    {"from_warehouse_id": "WH-RNO", "to_warehouse_id": "WH-DAL", "carrier": "Sierra Express", "mode": "FTL",
     "cost_per_unit": 0.80, "fixed_cost": 900.00, "transit_days": 3, "capacity_units": 20000, "on_time_rate": 0.92},
    {"from_warehouse_id": "WH-CHI", "to_warehouse_id": "WH-DAL", "carrier": "Prairie Haul", "mode": "FTL",
     "cost_per_unit": 0.60, "fixed_cost": 800.00, "transit_days": 3, "capacity_units": 20000, "on_time_rate": 0.96},
]

CUSTOMERS = [
    {"customer_id": "CUST-HARBOR", "name": "Harborline Retail Group", "service_tier": "STRATEGIC",
     "sla_penalty_per_day": 2500.00, "max_delay_days": 0},
    {"customer_id": "CUST-PINE", "name": "Pinecrest Home Stores", "service_tier": "PREFERRED",
     "sla_penalty_per_day": 800.00, "max_delay_days": 3},
    {"customer_id": "CUST-ORCH", "name": "Orchard Lane Outfitters", "service_tier": "STANDARD",
     "sla_penalty_per_day": 250.00, "max_delay_days": 7},
]

CORE_SALES_ORDERS = [
    {"order_id": "ORD-1001", "customer_id": "CUST-HARBOR", "product_id": "PROD-301", "quantity": 50000,
     "unit_price": 5.00, "unit_standard_cost": 3.60, "ship_from_warehouse_id": "WH-DAL",
     "need_by_date": "2026-12-18", "status": "OPEN"},
]

CORE_PURCHASE_ORDERS = [
    {"po_id": "PO-10082", "supplier_id": "SUP-204", "component_id": "COMP-301", "quantity": 8000,
     "unit_price": 1.20, "expected_delivery_date": "2026-12-15", "revised_delivery_date": None,
     "status": "OPEN", "allocated_order_id": "ORD-1001", "deliver_to_warehouse_id": "WH-DAL"},
]


def _filler(rng):
    """Generates background orders/inventory so the network is not trivially small."""
    inventory, orders, lanes = [], [], []
    for p in PRODUCTS[1:]:
        for w in WAREHOUSES:
            on_hand = rng.randrange(1000, 15000, 100)
            reserved = rng.randrange(0, on_hand, 100) if on_hand else 0
            inventory.append({"warehouse_id": w["warehouse_id"], "product_id": p["product_id"],
                              "on_hand": on_hand, "reserved": reserved,
                              "safety_stock": rng.choice([0, 250, 500])})
    seq = 1002
    for c in CUSTOMERS:
        for p in PRODUCTS[1:3]:
            qty = rng.randrange(2000, 12000, 500)
            orders.append({"order_id": f"ORD-{seq}", "customer_id": c["customer_id"], "product_id": p["product_id"],
                           "quantity": qty, "unit_price": p["list_price"], "unit_standard_cost": p["standard_cost"],
                           "ship_from_warehouse_id": rng.choice(WAREHOUSES)["warehouse_id"],
                           "need_by_date": f"2026-12-{rng.randrange(10, 28):02d}", "status": "OPEN"})
            seq += 1
    core_pairs = {(lane["from_warehouse_id"], lane["to_warehouse_id"]) for lane in CORE_LANES}
    for a in WAREHOUSES:
        for b in WAREHOUSES:
            if a is b or (a["warehouse_id"], b["warehouse_id"]) in core_pairs:
                continue
            lanes.append({"from_warehouse_id": a["warehouse_id"], "to_warehouse_id": b["warehouse_id"],
                          "carrier": rng.choice(["Delta Freightways", "Prairie Haul", "Sierra Express"]),
                          "mode": rng.choice(["LTL", "FTL"]),
                          "cost_per_unit": round(rng.uniform(0.35, 0.95), 2),
                          "fixed_cost": float(rng.randrange(400, 1200, 50)),
                          "transit_days": rng.randrange(1, 5),
                          "capacity_units": rng.randrange(6000, 24000, 1000),
                          "on_time_rate": round(rng.uniform(0.88, 0.98), 2)})
    return inventory, orders, lanes


def build():
    rng = random.Random(SEED)
    inv, orders, lanes = _filler(rng)
    return {
        "meta": {"company": "Calloway Housewares (fictional)", "seed": SEED, "simulated": True,
                 "generator": "demo/seed-data/generate_seed.py", "currency": "USD"},
        "warehouses": WAREHOUSES,
        "products": PRODUCTS,
        "components": COMPONENTS,
        "suppliers": SUPPLIERS,
        "contracts": CONTRACTS,
        "supplier_offers": SUPPLIER_OFFERS,
        "inventory": CORE_INVENTORY + inv,
        "lanes": CORE_LANES + lanes,
        "customers": CUSTOMERS,
        "sales_orders": CORE_SALES_ORDERS + orders,
        "purchase_orders": CORE_PURCHASE_ORDERS,
    }


if __name__ == "__main__":
    OUT.write_text(json.dumps(build(), indent=2) + "\n")
    print(f"wrote {OUT}")
