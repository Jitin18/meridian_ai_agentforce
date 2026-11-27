"""Single-process deployment: ERP simulator at / and the optimization engine at /engine.

Useful when exposing the services to Salesforce through one tunnel/host. In that case set the
NxOps_Enterprise_API named credential URL to https://<host> and NxOps_Optimization_API to
https://<host>/engine.

Run:  uvicorn combined_app:app --app-dir services --port 8000
"""
from erp_simulator.app import create_app as create_erp
from optimization_engine.app import create_app as create_engine

app = create_erp()
app.mount("/engine", create_engine())
