"""Outbox relay: ERP simulator outbox -> Salesforce Platform Event Operational_Disruption__e.

Delivery semantics: at-least-once. The ERP outbox row is acknowledged only after Salesforce
accepts the publish; a crash between publish and ack causes a re-publish, which Salesforce
de-duplicates on Event_Id__c (see NxOpsDisruptionEventHandler).

Sinks:
  salesforce  REAL. POST /services/data/vXX.X/sobjects/Operational_Disruption__e
  file        SIMULATION. Appends JSON lines to a local file; nothing reaches Salesforce.

CLI:
  python -m event_gateway.gateway relay --sink salesforce --sf-org <org-alias>
  python -m event_gateway.gateway relay --sink file --out demo/outbox.jsonl
"""
import argparse
import json
import os
import subprocess
from pathlib import Path
from typing import Any, Dict, List, Optional

import httpx

from .resilience import (CircuitBreaker, CircuitOpenError, PermanentError, RetryPolicy, TransientError,
                         classify_status)

SF_API_VERSION = "v65.0"
EVENT_SOBJECT = "Operational_Disruption__e"


def to_platform_event(payload: Dict[str, Any]) -> Dict[str, Any]:
    """Maps an ERP outbox payload to Platform Event fields. Unknown keys stay in Payload_JSON__c."""
    return {
        "Event_Id__c": payload["event_id"],
        "Event_Type__c": payload["event_type"],
        "Source_System__c": payload.get("source_system", "ERP-SIM"),
        "Supplier_Id__c": payload.get("supplier_id"),
        "Purchase_Order_Id__c": payload.get("purchase_order_id"),
        "Product_Id__c": payload.get("affected_product_id"),
        "Warehouse_Id__c": payload.get("warehouse_id"),
        "Order_Id__c": payload.get("order_id"),
        "Expected_Date__c": payload.get("expected_delivery_date"),
        "Revised_Date__c": payload.get("revised_delivery_date"),
        "Payload_JSON__c": json.dumps(payload, sort_keys=True)[:131000],
    }


class FileSink:
    simulated = True

    def __init__(self, path: Path):
        self.path = path

    def publish(self, event: Dict[str, Any]) -> str:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with self.path.open("a") as fh:
            fh.write(json.dumps({"sobject": EVENT_SOBJECT, "fields": event, "simulated": True}) + "\n")
        return "file:" + event["Event_Id__c"]


class SalesforceSink:
    simulated = False

    def __init__(self, instance_url: str, access_token: str, client: Optional[httpx.Client] = None):
        self.url = f"{instance_url.rstrip('/')}/services/data/{SF_API_VERSION}/sobjects/{EVENT_SOBJECT}/"
        self.headers = {"Authorization": f"Bearer {access_token}", "Content-Type": "application/json"}
        self.client = client or httpx.Client(timeout=10.0)

    def publish(self, event: Dict[str, Any]) -> str:
        try:
            resp = self.client.post(self.url, headers=self.headers, json=event)
        except httpx.TransportError as exc:
            raise TransientError(str(exc)) from exc
        err = classify_status(resp.status_code)
        if err:
            raise err(f"HTTP {resp.status_code}: {resp.text[:300]}")
        body = resp.json()
        if not body.get("success", False):
            raise PermanentError(json.dumps(body.get("errors"))[:300])
        return body.get("id", "")

    @classmethod
    def from_sf_cli(cls, alias: str) -> "SalesforceSink":
        out = subprocess.run(["sf", "org", "display", "-o", alias, "--json"], capture_output=True, text=True,
                             check=True).stdout
        r = json.loads(out)["result"]
        return cls(r["instanceUrl"], r["accessToken"])


class OutboxSource:
    def __init__(self, base_url: str, api_key: str, client: Optional[httpx.Client] = None):
        self.client = client or httpx.Client(base_url=base_url, timeout=10.0)
        self.headers = {"X-API-Key": api_key}

    def pending(self, limit: int = 50) -> List[Dict[str, Any]]:
        r = self.client.get("/v1/admin/outbox", params={"status": "PENDING", "limit": limit}, headers=self.headers)
        r.raise_for_status()
        return r.json()["events"]

    def ack(self, event_id: str, delivered: bool, error: str = "") -> None:
        self.client.post(f"/v1/admin/outbox/{event_id}/ack", params={"delivered": delivered, "error": error},
                         headers=self.headers).raise_for_status()


class Relay:
    def __init__(self, source: OutboxSource, sink, retry: Optional[RetryPolicy] = None,
                 breaker: Optional[CircuitBreaker] = None):
        self.source, self.sink = source, sink
        self.retry = retry or RetryPolicy()
        self.breaker = breaker or CircuitBreaker()

    def relay_once(self) -> Dict[str, Any]:
        report = {"delivered": [], "failed": [], "skipped_circuit_open": [], "simulated": self.sink.simulated}
        for row in self.source.pending():
            event = to_platform_event(row["payload"])
            try:
                ref = self.retry.run(lambda: self.breaker.call(lambda: self.sink.publish(event)))
                self.source.ack(row["event_id"], True)
                report["delivered"].append({"event_id": row["event_id"], "ref": ref})
            except CircuitOpenError:
                report["skipped_circuit_open"].append(row["event_id"])
            except (TransientError, PermanentError) as exc:
                self.source.ack(row["event_id"], False, str(exc))
                report["failed"].append({"event_id": row["event_id"], "error": str(exc),
                                         "permanent": isinstance(exc, PermanentError)})
        return report


def main(argv: Optional[List[str]] = None) -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=["relay"])
    ap.add_argument("--erp-url", default=os.environ.get("MERIDIAN_ERP_URL", "http://localhost:8001"))
    ap.add_argument("--api-key", default=os.environ.get("MERIDIAN_API_KEY"))
    ap.add_argument("--sink", choices=["salesforce", "file"], default="file")
    ap.add_argument("--sf-org", help="sf CLI alias used to obtain an access token (dev only)")
    ap.add_argument("--out", default="demo/outbox.jsonl")
    args = ap.parse_args(argv)
    if not args.api_key:
        ap.error("set MERIDIAN_API_KEY or pass --api-key")
    if args.sink == "salesforce":
        if args.sf_org:
            sink = SalesforceSink.from_sf_cli(args.sf_org)
        else:
            sink = SalesforceSink(os.environ["SF_INSTANCE_URL"], os.environ["SF_ACCESS_TOKEN"])
    else:
        sink = FileSink(Path(args.out))
    print(json.dumps(Relay(OutboxSource(args.erp_url, args.api_key), sink).relay_once(), indent=2))


if __name__ == "__main__":
    main()
