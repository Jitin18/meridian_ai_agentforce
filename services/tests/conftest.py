import pytest
from fastapi.testclient import TestClient

from erp_simulator.app import create_app as create_erp
from erp_simulator.store import Store
from optimization_engine.app import create_app as create_engine
from tests.builders import KEY  # noqa: F401  (also sets MERIDIAN_API_KEY)



@pytest.fixture()
def erp():
    return TestClient(create_erp(Store(":memory:")))


@pytest.fixture()
def engine():
    return TestClient(create_engine())
