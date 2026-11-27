"""Deterministic engine tests. Every expected number below is derived by hand in comments."""
from decimal import Decimal

import pytest
from pydantic import ValidationError

from optimization_engine.engine import EvaluateRequest, evaluate, _margin_pct
from tests.builders import KEY, build_request


def _delayed(erp):
    erp.post("/v1/admin/scenarios/supplier-delay", json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22"},
             headers=KEY)
    return EvaluateRequest(**build_request(erp))


def by_code(resp):
    return {s.strategy_code: s for s in resp.strategies}


def test_margin_example_from_spec():
    # revenue 250,000; cost 180,000 -> 28.00%; with 12,000 recovery cost -> 23.20%
    assert _margin_pct(Decimal("250000"), Decimal("180000")) == Decimal("28.00")
    assert _margin_pct(Decimal("250000"), Decimal("192000")) == Decimal("23.20")


def test_supplier_failure_scenario_recommends_cheapest_feasible(erp):
    resp = evaluate(_delayed(erp))
    s = by_code(resp)
    # WAIT: available 12-22 + 2d production = 12-24 vs need-by 12-18 -> 6 days late, strategic tier allows 0
    assert s["WAIT_SUP-204"].delay_days == 6 and "SLA_BREACH" in s["WAIT_SUP-204"].violations
    # ALT SUP-311: (2.35-1.20)*8000 + 1500 = 10,700 ; eta 12-08+5+2 = 12-15
    alt = s["ALT_SUP-311"]
    assert alt.feasible and alt.recovery_cost == Decimal("10700.00") and str(alt.eta_date) == "2026-12-15"
    # SUP-122 contract expired, SUP-418 not an approved vendor -> never feasible regardless of price
    assert "CONTRACT_INVALID" in s["ALT_SUP-122"].violations
    assert "UNAPPROVED_SUPPLIER" in s["ALT_SUP-418"].violations
    # Transfers alone: 5000 (MEM) + 2000 (ATL) + 200 (RNO) = 7200 < 8000
    assert "INSUFFICIENT_COVERAGE" in s["TRANSFER_ALL_SOURCES"].violations
    # HYBRID MEM + SUP-311: 5000*0.45+600 = 2850 ; 3000*1.15+1500 = 4950 ; total 7,800
    # p = .97*.94 = .9118 ; risk cost = .0882 * 40,000 * .5 = 1,764 ; score 9,564
    rec = s[resp.recommended_strategy_code]
    assert resp.recommended_strategy_code == "HYBRID_WH-MEM_SUP-311"
    assert rec.recovery_cost == Decimal("7800.00") and rec.objective_score == Decimal("9564.00")
    assert rec.revised_margin_pct == Decimal("24.88")  # (70,000 - 7,800) / 250,000
    assert rec.original_margin_pct == Decimal("28.00")
    assert [a.action_type for a in rec.actions] == ["TRANSFER_INVENTORY", "CREATE_PURCHASE_ORDER"]
    assert rec.actions[0].params["quantity"] == 5000 and rec.actions[1].params["quantity"] == 3000
    assert rec.requires_supplier_substitution and rec.rank == 1


def test_infeasible_strategies_are_never_ranked(erp):
    resp = evaluate(_delayed(erp))
    for st in resp.strategies:
        assert (st.rank is None) == (not st.feasible)
    ranks = [st.rank for st in resp.strategies if st.feasible]
    assert ranks == list(range(1, len(ranks) + 1))


def test_margin_floor_is_a_hard_constraint(erp):
    req = _delayed(erp)
    req.constraints.min_margin_pct = Decimal("27.5")  # every option with cost > 1,250 violates
    resp = evaluate(req)
    for st in resp.strategies:
        if st.revised_margin_pct < Decimal("27.5"):
            assert not st.feasible and "MARGIN_FLOOR" in st.violations
    assert resp.recommended_strategy_code is None


def test_relaxed_sla_makes_waiting_cheapest(erp):
    req = _delayed(erp)
    req.constraints.max_delay_days = 10
    req.financials.sla_penalty_per_day = Decimal("0")
    resp = evaluate(req)
    # WAIT: cost 0, penalty 0, risk .09*40000*.5 = 1800 < every alternative
    assert resp.recommended_strategy_code == "WAIT_SUP-204"


def test_engine_is_deterministic(erp):
    req = _delayed(erp)
    a, b = evaluate(req).model_dump_json(), evaluate(req).model_dump_json()
    assert a == b


def test_full_transfer_when_atp_is_sufficient(erp):
    req = _delayed(erp)
    req.shortfall_qty = 6000  # MEM 5000 + ATL 1000 covers it
    resp = evaluate(req)
    t = [s for s in resp.strategies if s.strategy_type == "TRANSFER"][0]
    assert t.feasible and t.strategy_code == "TRANSFER_WH-ATL+WH-MEM"
    # 5000*.45+600 = 2850 ; 1000*.55+650 = 1200 ; total 4050
    assert t.recovery_cost == Decimal("4050.00")


def test_rejects_quotes_for_wrong_destination(erp):
    raw = build_request(erp)
    raw["transfer_quotes"][0]["to_warehouse_id"] = "WH-XXX"
    with pytest.raises(ValidationError):
        EvaluateRequest(**raw)


def test_http_api_requires_key_and_returns_numbers(erp, engine):
    erp.post("/v1/admin/scenarios/supplier-delay", json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22"},
             headers=KEY)
    body = build_request(erp)
    assert engine.post("/v1/strategies/evaluate", json=body).status_code == 401
    r = engine.post("/v1/strategies/evaluate", json=body, headers=KEY)
    assert r.status_code == 200
    data = r.json()
    assert data["recommended_strategy_code"] == "HYBRID_WH-MEM_SUP-311"
    assert isinstance(data["strategies"][0]["recovery_cost"], float)
