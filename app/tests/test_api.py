import pytest
from fastapi.testclient import TestClient

from orders_api import main
from orders_api.store import OrderStore


@pytest.fixture()
def client(monkeypatch):
    monkeypatch.setattr(main, "store", OrderStore(max_orders=2))
    return TestClient(main.app)


def test_health_endpoints(client):
    assert client.get("/healthz").json() == {"status": "ok"}
    assert client.get("/readyz").json() == {"status": "ready"}


def test_create_and_fetch_order(client):
    resp = client.post(
        "/api/orders", json={"sku": "BOOK-42", "quantity": 2, "customer_email": "a@example.com"}
    )
    assert resp.status_code == 201
    order = resp.json()
    assert order["status"] == "pending"
    assert client.get(f"/api/orders/{order['id']}").json()["sku"] == "BOOK-42"
    assert len(client.get("/api/orders").json()) == 1


@pytest.mark.parametrize(
    "payload",
    [
        {"sku": "bad sku", "quantity": 1, "customer_email": "a@example.com"},
        {"sku": "BOOK-1", "quantity": 0, "customer_email": "a@example.com"},
        {"sku": "BOOK-1", "quantity": 1, "customer_email": "not-an-email"},
    ],
)
def test_rejects_invalid_orders(client, payload):
    assert client.post("/api/orders", json=payload).status_code == 422


def test_unknown_order_is_404(client):
    assert client.get("/api/orders/does-not-exist").status_code == 404


def test_store_capacity_returns_507(client):
    body = {"sku": "BOOK-1", "quantity": 1, "customer_email": "a@example.com"}
    assert client.post("/api/orders", json=body).status_code == 201
    assert client.post("/api/orders", json=body).status_code == 201
    assert client.post("/api/orders", json=body).status_code == 507


def test_security_headers_present(client):
    headers = client.get("/").headers
    assert headers["x-content-type-options"] == "nosniff"
    assert headers["x-frame-options"] == "DENY"
    assert "frame-ancestors 'none'" in headers["content-security-policy"]


def test_version_reports_build_metadata(client, monkeypatch):
    data = client.get("/version").json()
    assert set(data) == {"app", "environment", "version", "git_commit", "image"}


def test_metrics_exposed(client):
    client.get("/healthz")
    body = client.get("/metrics").text
    assert "http_requests_total" in body
