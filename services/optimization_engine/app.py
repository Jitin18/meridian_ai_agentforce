"""HTTP surface for the deterministic recovery engine.

Run:  uvicorn optimization_engine.app:app --app-dir services --port 8002
"""
import os
from typing import Optional

from fastapi import FastAPI, Header, HTTPException

from .engine import ENGINE_VERSION, OBJECTIVE_DOC, EvaluateRequest, evaluate


def create_app() -> FastAPI:
    api_key = os.environ.get("MERIDIAN_API_KEY")  # unset: every protected request is rejected
    app = FastAPI(title="Meridian Recovery Optimization Engine", version=ENGINE_VERSION,
                  description="Deterministic strategy generation, constraint checking and ranking. No LLM.")

    @app.get("/health")
    def health():
        return {"status": "ok", "engine_version": ENGINE_VERSION, "objective_function": OBJECTIVE_DOC}

    @app.post("/v1/strategies/evaluate")
    def evaluate_strategies(req: EvaluateRequest, x_api_key: Optional[str] = Header(default=None)):
        if not api_key or x_api_key != api_key:
            raise HTTPException(status_code=401, detail="missing or invalid X-API-Key")
        return evaluate(req).model_dump(mode="json")

    return app


app = create_app()
