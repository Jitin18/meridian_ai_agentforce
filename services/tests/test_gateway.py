import json

import httpx
import pytest

from event_gateway.gateway import FileSink, OutboxSource, Relay, SalesforceSink, to_platform_event
from event_gateway.resilience import (CircuitBreaker, CircuitOpenError, PermanentError, RetryPolicy,
                                      TransientError)
from tests.builders import KEY


def test_retry_retries_only_transient():
    calls = {"n": 0}

    def flaky():
        calls["n"] += 1
        if calls["n"] < 3:
            raise TransientError("503")
        return "ok"

    sleeps = []
    assert RetryPolicy(sleep=sleeps.append).run(flaky) == "ok"
    assert calls["n"] == 3 and sleeps == [0.5, 1.0]

    def bad():
        calls["n"] += 1
        raise PermanentError("400")

    calls["n"] = 0
    with pytest.raises(PermanentError):
        RetryPolicy(sleep=lambda s: None).run(bad)
    assert calls["n"] == 1


def test_retry_is_bounded():
    with pytest.raises(TransientError):
        RetryPolicy(max_attempts=3, sleep=lambda s: None).run(lambda: (_ for _ in ()).throw(TransientError("x")))


def test_circuit_breaker_opens_and_half_opens():
    now = {"t": 0.0}
    cb = CircuitBreaker(failure_threshold=2, reset_timeout_s=10, clock=lambda: now["t"])

    def fail():
        raise TransientError("down")

    for _ in range(2):
        with pytest.raises(TransientError):
            cb.call(fail)
    assert cb.state == "OPEN"
    with pytest.raises(CircuitOpenError):
        cb.call(lambda: "never")
    now["t"] = 11
    assert cb.call(lambda: "ok") == "ok" and cb.state == "CLOSED"


def test_platform_event_mapping():
    pe = to_platform_event({"event_id": "EVT-1", "event_type": "SUPPLIER_DELAY", "supplier_id": "SUP-204",
                            "purchase_order_id": "PO-10082", "affected_product_id": "PROD-301",
                            "expected_delivery_date": "2026-12-15", "revised_delivery_date": "2026-12-22"})
    assert pe["Event_Id__c"] == "EVT-1" and pe["Purchase_Order_Id__c"] == "PO-10082"
    assert json.loads(pe["Payload_JSON__c"])["supplier_id"] == "SUP-204"


def _source(erp):
    return OutboxSource("http://erp", KEY["X-API-Key"], client=erp)


def test_relay_to_file_sink_acks_outbox(erp, tmp_path):
    erp.post("/v1/admin/scenarios/supplier-delay", json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22",
                                                         "event_id": "EVT-10001"}, headers=KEY)
    report = Relay(_source(erp), FileSink(tmp_path / "out.jsonl")).relay_once()
    assert report["simulated"] and [d["event_id"] for d in report["delivered"]] == ["EVT-10001"]
    assert erp.get("/v1/admin/outbox", headers=KEY).json()["events"] == []
    line = json.loads((tmp_path / "out.jsonl").read_text().splitlines()[0])
    assert line["fields"]["Event_Id__c"] == "EVT-10001"


def test_relay_to_salesforce_retries_then_succeeds(erp):
    erp.post("/v1/admin/scenarios/supplier-delay", json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22",
                                                         "event_id": "EVT-2"}, headers=KEY)
    attempts = []

    def handler(request: httpx.Request):
        attempts.append(json.loads(request.content))
        assert request.url.path.endswith("/sobjects/Operational_Disruption__e/")
        if len(attempts) == 1:
            return httpx.Response(503, text="unavailable")
        return httpx.Response(201, json={"id": "e00xx0000000001", "success": True, "errors": []})

    sink = SalesforceSink("https://example.my.salesforce.com", "token",
                          client=httpx.Client(transport=httpx.MockTransport(handler)))
    report = Relay(_source(erp), sink, retry=RetryPolicy(sleep=lambda s: None)).relay_once()
    assert len(attempts) == 2 and report["delivered"][0]["ref"] == "e00xx0000000001"


def test_relay_permanent_failure_keeps_event_pending(erp):
    erp.post("/v1/admin/scenarios/supplier-delay", json={"po_id": "PO-10082", "revised_delivery_date": "2026-12-22",
                                                         "event_id": "EVT-3"}, headers=KEY)
    sink = SalesforceSink("https://x", "t", client=httpx.Client(transport=httpx.MockTransport(
        lambda r: httpx.Response(400, json=[{"errorCode": "INVALID_FIELD"}]))))
    report = Relay(_source(erp), sink, retry=RetryPolicy(sleep=lambda s: None)).relay_once()
    assert report["failed"][0]["permanent"] is True
    pending = erp.get("/v1/admin/outbox", headers=KEY).json()["events"]
    assert pending[0]["event_id"] == "EVT-3" and pending[0]["attempts"] == 1
