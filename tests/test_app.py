from fastapi.testclient import TestClient

from app.main import app

client = TestClient(app)


def test_root_returns_expected_payload():
    r = client.get("/")
    assert r.status_code == 200
    body = r.json()
    assert body["message"] == "Hello from DevOps Task!"
    assert body["status"] == "running"
    assert "version" in body


def test_health_ok():
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


def test_metrics_exposes_required_series():
    client.get("/")
    r = client.get("/metrics")
    assert r.status_code == 200
    text = r.text
    assert "http_requests_total" in text
    assert "http_errors_total" in text
    assert "http_request_duration_seconds_bucket" in text


def test_error_endpoint_increments_error_counter():
    before = client.get("/metrics").text
    r = client.get("/error")
    assert r.status_code == 500
    after = client.get("/metrics").text
    assert before != after
    assert 'http_errors_total{method="GET",path="/error"}' in after


def test_unknown_route_uses_bounded_label():
    r = client.get("/does-not-exist")
    assert r.status_code == 404
    assert 'path="unmatched"' in client.get("/metrics").text
