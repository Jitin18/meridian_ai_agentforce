"""SQLite-backed state for the simulated ERP / WMS / SRM / TMS.

SIMULATION: this is a stand-in for real enterprise systems. Every response produced from
this store is labelled with data_provenance.simulated = true.

Concurrency model: one connection guarded by a re-entrant lock. Each business operation
(including its idempotency record and outbox row) runs inside a single SQL transaction,
so an operation is either fully committed or not at all.
"""
import hashlib
import json
import sqlite3
import threading
import uuid
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional

SEED_PATH = Path(__file__).resolve().parents[2] / "demo" / "seed-data" / "enterprise_seed.json"

SCHEMA = """
CREATE TABLE warehouses (warehouse_id TEXT PRIMARY KEY, name TEXT, region TEXT);
CREATE TABLE products (product_id TEXT PRIMARY KEY, name TEXT, component_id TEXT, list_price REAL,
    standard_cost REAL, production_lead_days INTEGER);
CREATE TABLE components (component_id TEXT PRIMARY KEY, name TEXT, standard_unit_price REAL,
    primary_supplier_id TEXT);
CREATE TABLE suppliers (supplier_id TEXT PRIMARY KEY, name TEXT, approved_vendor INTEGER, reliability_score REAL);
CREATE TABLE contracts (contract_id TEXT PRIMARY KEY, supplier_id TEXT, valid_from TEXT, valid_until TEXT, status TEXT);
CREATE TABLE supplier_offers (supplier_id TEXT, component_id TEXT, unit_price REAL, lead_time_days INTEGER,
    max_qty INTEGER, expedite_fee REAL, PRIMARY KEY (supplier_id, component_id));
CREATE TABLE inventory (warehouse_id TEXT, product_id TEXT, on_hand INTEGER, reserved INTEGER,
    safety_stock INTEGER, PRIMARY KEY (warehouse_id, product_id));
CREATE TABLE lanes (from_warehouse_id TEXT, to_warehouse_id TEXT, carrier TEXT, mode TEXT, cost_per_unit REAL,
    fixed_cost REAL, transit_days INTEGER, capacity_units INTEGER, on_time_rate REAL,
    PRIMARY KEY (from_warehouse_id, to_warehouse_id));
CREATE TABLE customers (customer_id TEXT PRIMARY KEY, name TEXT, service_tier TEXT, sla_penalty_per_day REAL,
    max_delay_days INTEGER);
CREATE TABLE sales_orders (order_id TEXT PRIMARY KEY, customer_id TEXT, product_id TEXT, quantity INTEGER,
    unit_price REAL, unit_standard_cost REAL, ship_from_warehouse_id TEXT, need_by_date TEXT, status TEXT);
CREATE TABLE purchase_orders (po_id TEXT PRIMARY KEY, supplier_id TEXT, component_id TEXT, quantity INTEGER,
    unit_price REAL, expected_delivery_date TEXT, revised_delivery_date TEXT, status TEXT,
    allocated_order_id TEXT, deliver_to_warehouse_id TEXT, expedite INTEGER DEFAULT 0, reference TEXT,
    idempotency_key TEXT UNIQUE, created_at TEXT);
CREATE TABLE transfers (transfer_id TEXT PRIMARY KEY, product_id TEXT, from_warehouse_id TEXT,
    to_warehouse_id TEXT, quantity INTEGER, status TEXT, reference TEXT, idempotency_key TEXT UNIQUE,
    created_at TEXT, cancelled_at TEXT);
CREATE TABLE idempotency (idem_key TEXT PRIMARY KEY, operation TEXT, request_hash TEXT, status_code INTEGER,
    response_json TEXT, created_at TEXT);
CREATE TABLE outbox (event_id TEXT PRIMARY KEY, event_type TEXT, payload_json TEXT, status TEXT,
    attempts INTEGER DEFAULT 0, created_at TEXT, delivered_at TEXT, last_error TEXT);
CREATE TABLE call_log (seq INTEGER PRIMARY KEY AUTOINCREMENT, method TEXT, path TEXT, idem_key TEXT,
    status_code INTEGER, at TEXT);
"""

TABLE_KEYS = ["warehouses", "products", "components", "suppliers", "contracts", "supplier_offers",
              "inventory", "lanes", "customers", "sales_orders", "purchase_orders"]


def utc_now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def request_hash(payload: Dict[str, Any]) -> str:
    canonical = json.dumps(payload, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode()).hexdigest()


class Store:
    def __init__(self, db_path: str = ":memory:", seed_path: Path = SEED_PATH):
        self.db_path = db_path
        self.seed_path = seed_path
        if db_path != ":memory:":
            Path(db_path).parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()
        self._conn = sqlite3.connect(db_path, check_same_thread=False, isolation_level=None)
        self._conn.row_factory = sqlite3.Row
        self.reset()

    # ------------------------------------------------------------------ lifecycle
    def reset(self) -> None:
        with self._lock:
            cur = self._conn.cursor()
            tables = [r[0] for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")]
            for t in tables:
                if t != "sqlite_sequence":
                    cur.execute(f"DROP TABLE {t}")
            cur.executescript(SCHEMA)
            seed = json.loads(self.seed_path.read_text())
            cur.execute("BEGIN")
            for key in TABLE_KEYS:
                for row in seed.get(key, []):
                    cols = list(row.keys())
                    vals = [int(v) if isinstance(v, bool) else v for v in row.values()]
                    cur.execute(f"INSERT INTO {key} ({','.join(cols)}) VALUES ({','.join('?' * len(cols))})", vals)
            cur.execute("COMMIT")

    @contextmanager
    def tx(self) -> Iterator[sqlite3.Cursor]:
        with self._lock:
            cur = self._conn.cursor()
            cur.execute("BEGIN IMMEDIATE")
            try:
                yield cur
                cur.execute("COMMIT")
            except BaseException:
                cur.execute("ROLLBACK")
                raise

    def query(self, sql: str, params: tuple = ()) -> List[Dict[str, Any]]:
        with self._lock:
            return [dict(r) for r in self._conn.execute(sql, params).fetchall()]

    def one(self, sql: str, params: tuple = ()) -> Optional[Dict[str, Any]]:
        rows = self.query(sql, params)
        return rows[0] if rows else None

    # ------------------------------------------------------------------ idempotency
    def idempotent_lookup(self, cur: sqlite3.Cursor, key: str) -> Optional[Dict[str, Any]]:
        row = cur.execute("SELECT * FROM idempotency WHERE idem_key = ?", (key,)).fetchone()
        return dict(row) if row else None

    def idempotent_save(self, cur: sqlite3.Cursor, key: str, operation: str, req_hash: str,
                        status_code: int, response: Dict[str, Any]) -> None:
        cur.execute("INSERT INTO idempotency VALUES (?,?,?,?,?,?)",
                    (key, operation, req_hash, status_code, json.dumps(response), utc_now()))

    # ------------------------------------------------------------------ outbox
    def add_outbox(self, cur: sqlite3.Cursor, event_type: str, payload: Dict[str, Any]) -> str:
        event_id = payload.get("event_id") or f"EVT-{uuid.uuid4().hex[:12].upper()}"
        payload = dict(payload, event_id=event_id)
        cur.execute("INSERT INTO outbox (event_id, event_type, payload_json, status, created_at) VALUES (?,?,?,?,?)",
                    (event_id, event_type, json.dumps(payload), "PENDING", utc_now()))
        return event_id

    def log_call(self, method: str, path: str, idem_key: Optional[str], status_code: int) -> None:
        with self._lock:
            self._conn.execute("INSERT INTO call_log (method, path, idem_key, status_code, at) VALUES (?,?,?,?,?)",
                               (method, path, idem_key, status_code, utc_now()))
