"""Every "today" follows IST, not the host clock (the container runs on UTC)."""

from datetime import datetime

import pytest

from app.config import IST
from tests.test_api import CAPTURE_PNG


# Monday 01:00 IST is still Sunday 19:30 UTC.
MONDAY_EARLY_IST = datetime(2026, 10, 26, 1, 0, tzinfo=IST)


@pytest.fixture()
def monday_client(client, monkeypatch):
    import app.queries as queries
    monkeypatch.setattr(queries, "ist_now", lambda: MONDAY_EARLY_IST)
    return client


def test_new_form_defaults_to_ist_today(monday_client):
    assert 'value="2026-10-26"' in monday_client.get("/applications/new").text


def test_capture_and_api_use_ist_today(monday_client):
    from app.queries import get_application
    captured = monday_client.post("/applications/capture", data={"url": "https://example.com/job"},
                                  files={"image": ("posting.png", CAPTURE_PNG, "image/png")})
    created = monday_client.post("/applications", json={"company": "TzCo", "role": "Engineer"})
    assert get_application(captured.json()["id"])["applied_date"] == "2026-10-26"
    assert get_application(created.json()["id"])["applied_date"] == "2026-10-26"
    assert monday_client.get("/stats").json()["submitted_this_week"] == 2


def test_dashboard_week_and_csv_filename_use_ist_today(monday_client):
    assert "Week: 2026-10-26 to 2026-11-01" in monday_client.get("/").text
    disposition = monday_client.get("/export.csv").headers["content-disposition"]
    assert "job_applications_20261026.csv" in disposition


def test_compose_runs_the_container_in_ist():
    from app.config import PROJECT_ROOT
    assert "TZ=Asia/Kolkata" in (PROJECT_ROOT / "docker-compose.yml").read_text()
