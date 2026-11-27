import json
from pathlib import Path

from contracts.generate_fixtures import build

ROOT = Path(__file__).resolve().parents[2]


def test_apex_fixtures_are_current():
    """Fails when service responses change without regenerating the Apex fixtures."""
    committed = json.loads((ROOT / "force-app/main/default/staticresources/NxOpsContractFixtures.json").read_text())
    assert committed == json.loads(json.dumps(build(), sort_keys=True)), \
        "run: .venv/bin/python contracts/generate_fixtures.py"
