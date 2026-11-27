"""Meridian deterministic recovery strategy engine.

Pure function: evaluate(request) -> response. No I/O, no clock, no randomness, no LLM.
The same request always yields byte-identical output (see input_hash / engine_version).

Strategy space (enumerated exhaustively; source warehouses are capped at MAX_SOURCES):
  WAIT_*       accept the delayed supply from the existing supplier
  ALT_*        buy the full shortfall from one alternate supplier
  TRANSFER_*   cover the full shortfall with transfers from a subset of warehouses
  HYBRID_*     transfers from a subset of warehouses + one alternate supplier for the remainder

Hard constraints (a violation makes a strategy infeasible; nothing downstream may override it):
  SLA_BREACH            delay_days > constraints.max_delay_days
  MARGIN_FLOOR          revised_margin_pct < constraints.min_margin_pct
  UNAPPROVED_SUPPLIER   supplier is not on the approved vendor list
  CONTRACT_INVALID      no ACTIVE contract valid through the supply ETA
  SUPPLIER_CAPACITY     quantity > supplier max_qty
  INSUFFICIENT_COVERAGE transfers cannot cover the shortfall (TRANSFER only)

Objective (minimised over feasible strategies; documented in docs/orchestration.md):
  score = recovery_cost
        + sla_penalty_per_day * delay_days
        + (1 - p_success) * revenue_at_risk * risk_tolerance
  where p_success is the product of the reliability of every leg (supplier reliability or lane
  on-time rate) and revenue_at_risk = shortfall_qty * order_revenue / ordered_qty.
  Ties break on earlier ETA, then strategy code (lexicographic) for determinism.
"""
import hashlib
import itertools
import json
from datetime import date, timedelta
from decimal import ROUND_HALF_UP, Decimal
from typing import Dict, List, Optional, Tuple

from pydantic import BaseModel, Field, field_serializer, model_validator

ENGINE_VERSION = "1.0.0"
MAX_SOURCES = 10
CENT = Decimal("0.01")


def money(x) -> Decimal:
    return Decimal(str(x)).quantize(CENT, rounding=ROUND_HALF_UP)


# ---------------------------------------------------------------------------- contract
class DelayedSupply(BaseModel):
    po_id: str
    supplier_id: str
    revised_available_date: date
    production_lead_days: int = Field(ge=0, le=60)
    reliability_score: float = Field(default=0.90, ge=0, le=1)


class InventoryPosition(BaseModel):
    warehouse_id: str
    atp: int = Field(ge=0)


class TransferQuote(BaseModel):
    from_warehouse_id: str
    to_warehouse_id: str
    carrier: str = ""
    cost_per_unit: Decimal = Field(ge=0)
    fixed_cost: Decimal = Field(ge=0)
    transit_days: int = Field(ge=0, le=60)
    capacity_units: int = Field(ge=0)
    on_time_rate: float = Field(ge=0, le=1)


class SupplierOffer(BaseModel):
    supplier_id: str
    supplier_name: str = ""
    approved_vendor: bool
    contract_status: Optional[str] = None
    contract_valid_until: Optional[date] = None
    unit_price: Decimal = Field(ge=0)
    baseline_unit_price: Decimal = Field(ge=0)
    lead_time_days: int = Field(ge=0, le=365)
    max_qty: int = Field(ge=0)
    expedite_fee: Decimal = Field(ge=0)
    reliability_score: float = Field(ge=0, le=1)


class Financials(BaseModel):
    order_revenue: Decimal = Field(gt=0)
    base_fulfillment_cost: Decimal = Field(ge=0)
    ordered_qty: int = Field(gt=0)
    sla_penalty_per_day: Decimal = Field(ge=0)


class Constraints(BaseModel):
    max_delay_days: int = Field(ge=0, le=365)
    min_margin_pct: Decimal = Field(ge=-100, le=100)
    risk_tolerance: Decimal = Field(default=Decimal("0.5"), ge=0, le=1)


class EvaluateRequest(BaseModel):
    incident_id: str = Field(min_length=1, max_length=80)
    evaluation_date: date
    product_id: str
    component_id: str
    shortfall_qty: int = Field(gt=0, le=10_000_000)
    need_by_date: date
    destination_warehouse_id: str
    delayed_supply: DelayedSupply
    inventory_positions: List[InventoryPosition] = Field(default_factory=list, max_length=200)
    transfer_quotes: List[TransferQuote] = Field(default_factory=list, max_length=200)
    supplier_offers: List[SupplierOffer] = Field(default_factory=list, max_length=200)
    financials: Financials
    constraints: Constraints

    @model_validator(mode="after")
    def _quotes_target_destination(self):
        for q in self.transfer_quotes:
            if q.to_warehouse_id != self.destination_warehouse_id:
                raise ValueError(f"quote {q.from_warehouse_id}->{q.to_warehouse_id} does not target destination")
        return self


class CostLine(BaseModel):
    label: str
    amount: Decimal
    formula: str
    source: str

    @field_serializer("amount")
    def _ser(self, v: Decimal) -> float:
        return float(v)


class Action(BaseModel):
    seq: int
    action_type: str  # TRANSFER_INVENTORY | CREATE_PURCHASE_ORDER | ACCEPT_DELAY
    params: Dict[str, object]


class Strategy(BaseModel):
    strategy_code: str
    strategy_type: str
    feasible: bool
    violations: List[str]
    rank: Optional[int] = None
    recovery_cost: Decimal
    cost_breakdown: List[CostLine]
    eta_date: date
    delay_days: int
    original_margin_pct: Decimal
    revised_margin_pct: Decimal
    expected_sla_penalty: Decimal
    p_success: float
    risk_pct: Decimal
    risk_level: str
    objective_score: Decimal
    requires_supplier_substitution: bool
    actions: List[Action]
    rationale: str

    @field_serializer("recovery_cost", "original_margin_pct", "revised_margin_pct", "expected_sla_penalty",
                      "risk_pct", "objective_score")
    def _ser(self, v: Decimal) -> float:
        return float(v)


class EvaluateResponse(BaseModel):
    incident_id: str
    engine_version: str
    input_hash: str
    recommended_strategy_code: Optional[str]
    feasible_count: int
    strategies: List[Strategy]
    objective_function: str


OBJECTIVE_DOC = ("score = recovery_cost + sla_penalty_per_day*delay_days + "
                 "(1-p_success)*revenue_at_risk*risk_tolerance; ties: eta_date, strategy_code")


# ---------------------------------------------------------------------------- engine
def _input_hash(req: EvaluateRequest) -> str:
    canonical = json.dumps(req.model_dump(mode="json"), sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode()).hexdigest()


def _margin_pct(revenue: Decimal, cost: Decimal) -> Decimal:
    return ((revenue - cost) / revenue * Decimal(100)).quantize(CENT, rounding=ROUND_HALF_UP)


def _risk_level(risk_pct: Decimal) -> str:
    if risk_pct < 10:
        return "LOW"
    if risk_pct < 25:
        return "MEDIUM"
    return "HIGH"


def _supplier_violations(o: SupplierOffer, qty: int, eta: date) -> List[str]:
    v = []
    if not o.approved_vendor:
        v.append("UNAPPROVED_SUPPLIER")
    if o.contract_status != "ACTIVE" or o.contract_valid_until is None or o.contract_valid_until < eta:
        v.append("CONTRACT_INVALID")
    if qty > o.max_qty:
        v.append("SUPPLIER_CAPACITY")
    return v


def _supplier_leg(req: EvaluateRequest, o: SupplierOffer, qty: int, seq: int):
    premium = (o.unit_price - o.baseline_unit_price)
    cost = money(premium * qty + o.expedite_fee)
    eta = req.evaluation_date + timedelta(days=o.lead_time_days + req.delayed_supply.production_lead_days)
    line = CostLine(label=f"Procurement premium {o.supplier_id}",
                    amount=cost,
                    formula=f"({money(o.unit_price)} - {money(o.baseline_unit_price)}) x {qty} + expedite {money(o.expedite_fee)}",
                    source=f"SRM offer {o.supplier_id}/{req.component_id}")
    action = Action(seq=seq, action_type="CREATE_PURCHASE_ORDER", params={
        "supplier_id": o.supplier_id, "component_id": req.component_id, "quantity": qty,
        "deliver_to_warehouse_id": req.destination_warehouse_id, "expedite": o.expedite_fee > 0})
    return cost, eta, line, action, _supplier_violations(o, qty, eta)


def _allocate(req: EvaluateRequest, subset: Tuple[TransferQuote, ...], atp: Dict[str, int]):
    """Allocates the shortfall across a subset of lanes, cheapest variable cost first.
    Returns None when the subset is dominated (some member would receive zero units)."""
    remaining = req.shortfall_qty
    legs = []
    for q in sorted(subset, key=lambda q: (q.cost_per_unit, q.fixed_cost, q.from_warehouse_id)):
        take = min(remaining, atp.get(q.from_warehouse_id, 0), q.capacity_units)
        if take <= 0:
            return None
        legs.append((q, take))
        remaining -= take
    return legs, remaining


def _build(req: EvaluateRequest, stype: str, code: str, cost_lines: List[CostLine], actions: List[Action],
           eta: date, reliabilities: List[float], violations: List[str], substitution: bool,
           rationale: str) -> Strategy:
    f, c = req.financials, req.constraints
    recovery = money(sum((l.amount for l in cost_lines), Decimal(0)))
    delay = max(0, (eta - req.need_by_date).days)
    original_margin = _margin_pct(f.order_revenue, f.base_fulfillment_cost)
    revised_margin = _margin_pct(f.order_revenue, f.base_fulfillment_cost + recovery)
    v = list(violations)
    if delay > c.max_delay_days:
        v.append("SLA_BREACH")
    if revised_margin < c.min_margin_pct:
        v.append("MARGIN_FLOOR")
    p = 1.0
    for r in reliabilities:
        p *= r
    p = round(p, 6)
    p_fail = Decimal(1) - Decimal(str(p))
    risk_pct = money(p_fail * 100)
    revenue_at_risk = f.order_revenue * req.shortfall_qty / f.ordered_qty
    penalty = money(f.sla_penalty_per_day * delay)
    score = money(recovery + penalty + p_fail * revenue_at_risk * c.risk_tolerance)
    return Strategy(strategy_code=code, strategy_type=stype, feasible=not v, violations=sorted(set(v)),
                    recovery_cost=recovery, cost_breakdown=cost_lines, eta_date=eta, delay_days=delay,
                    original_margin_pct=original_margin, revised_margin_pct=revised_margin,
                    expected_sla_penalty=penalty, p_success=p, risk_pct=risk_pct,
                    risk_level=_risk_level(risk_pct), objective_score=score,
                    requires_supplier_substitution=substitution, actions=actions, rationale=rationale)


def _sort_key(s: Strategy):
    return (0 if s.feasible else 1, s.objective_score, s.eta_date, s.strategy_code)


def evaluate(req: EvaluateRequest) -> EvaluateResponse:
    ds = req.delayed_supply
    candidates: List[Strategy] = []

    # 1. Wait for the delayed supplier.
    wait_eta = ds.revised_available_date + timedelta(days=ds.production_lead_days)
    candidates.append(_build(
        req, "WAIT", f"WAIT_{ds.supplier_id}", [], [Action(seq=1, action_type="ACCEPT_DELAY", params={
            "po_id": ds.po_id, "revised_available_date": ds.revised_available_date.isoformat()})],
        wait_eta, [ds.reliability_score], [], False,
        f"Keep {ds.po_id}; material available {ds.revised_available_date} + {ds.production_lead_days}d production."))

    # 2. Single alternate supplier for the full shortfall.
    offers = sorted(req.supplier_offers, key=lambda o: o.supplier_id)
    for o in offers:
        if o.supplier_id == ds.supplier_id:
            continue
        cost, eta, line, action, sv = _supplier_leg(req, o, req.shortfall_qty, 1)
        candidates.append(_build(req, "ALT_SUPPLIER", f"ALT_{o.supplier_id}", [line], [action], eta,
                                 [o.reliability_score], sv, True,
                                 f"Buy {req.shortfall_qty} units of {req.component_id} from {o.supplier_id}."))

    # 3/4. Transfers (and hybrids) over every subset of source lanes.
    atp = {p.warehouse_id: p.atp for p in req.inventory_positions}
    lanes = sorted([q for q in req.transfer_quotes if atp.get(q.from_warehouse_id, 0) > 0],
                   key=lambda q: q.from_warehouse_id)[:MAX_SOURCES]
    best: Dict[str, Strategy] = {}
    for n in range(1, len(lanes) + 1):
        for subset in itertools.combinations(lanes, n):
            alloc = _allocate(req, subset, atp)
            if alloc is None:
                continue
            legs, remaining = alloc
            lines, actions, rel, etas = [], [], [], []
            for i, (q, qty) in enumerate(legs, start=1):
                amt = money(q.cost_per_unit * qty + q.fixed_cost)
                lines.append(CostLine(label=f"Freight {q.from_warehouse_id}->{q.to_warehouse_id}", amount=amt,
                                      formula=f"{qty} x {money(q.cost_per_unit)} + fixed {money(q.fixed_cost)}",
                                      source=f"TMS lane {q.from_warehouse_id}->{q.to_warehouse_id} ({q.carrier})"))
                actions.append(Action(seq=i, action_type="TRANSFER_INVENTORY", params={
                    "product_id": req.product_id, "from_warehouse_id": q.from_warehouse_id,
                    "to_warehouse_id": q.to_warehouse_id, "quantity": qty}))
                rel.append(q.on_time_rate)
                etas.append(req.evaluation_date + timedelta(days=q.transit_days))
            sources = "+".join(sorted(q.from_warehouse_id for q, _ in legs))
            if remaining == 0:
                s = _build(req, "TRANSFER", f"TRANSFER_{sources}", lines, actions, max(etas), rel, [], False,
                           f"Transfer {req.shortfall_qty} units from {sources}.")
                if "TRANSFER" not in best or _sort_key(s) < _sort_key(best["TRANSFER"]):
                    best["TRANSFER"] = s
                continue
            covered = req.shortfall_qty - remaining
            if not offers:
                s = _build(req, "TRANSFER", f"TRANSFER_{sources}", lines, actions, max(etas), rel,
                           ["INSUFFICIENT_COVERAGE"], False,
                           f"Transfers from {sources} cover only {covered} of {req.shortfall_qty} units.")
                if "TRANSFER" not in best or _sort_key(s) < _sort_key(best["TRANSFER"]):
                    best["TRANSFER"] = s
                continue
            for o in offers:
                if o.supplier_id == ds.supplier_id:
                    continue
                cost, eta, line, action, sv = _supplier_leg(req, o, remaining, len(actions) + 1)
                s = _build(req, "HYBRID", f"HYBRID_{sources}_{o.supplier_id}", lines + [line], actions + [action],
                           max(etas + [eta]), rel + [o.reliability_score], sv, True,
                           f"Transfer {covered} units from {sources}; buy remaining {remaining} from {o.supplier_id}.")
                if "HYBRID" not in best or _sort_key(s) < _sort_key(best["HYBRID"]):
                    best["HYBRID"] = s
    if "TRANSFER" not in best and lanes:
        total = sum(min(atp.get(q.from_warehouse_id, 0), q.capacity_units) for q in lanes)
        best["TRANSFER"] = _build(req, "TRANSFER", "TRANSFER_ALL_SOURCES", [], [], req.evaluation_date, [],
                                  ["INSUFFICIENT_COVERAGE"], False,
                                  f"All transfer sources together hold {total} of {req.shortfall_qty} units needed.")
    candidates.extend(best.values())

    ordered = sorted(candidates, key=_sort_key)
    rank = 0
    for s in ordered:
        if s.feasible:
            rank += 1
            s.rank = rank
    feasible = [s for s in ordered if s.feasible]
    return EvaluateResponse(incident_id=req.incident_id, engine_version=ENGINE_VERSION, input_hash=_input_hash(req),
                            recommended_strategy_code=feasible[0].strategy_code if feasible else None,
                            feasible_count=len(feasible), strategies=ordered, objective_function=OBJECTIVE_DOC)
