"""A status change away from saved fills a blank applied date with IST today."""

import re
from datetime import datetime

import pytest

from app.config import IST
from app.queries import bulk_update_application_fields, create_application, get_application


TODAY = "2026-10-26"


@pytest.fixture(autouse=True)
def fixed_today(monkeypatch):
    import app.queries as queries
    monkeypatch.setattr(queries, "ist_now", lambda: datetime(2026, 10, 26, 9, 0, tzinfo=IST))


def _saved(**overrides):
    data = {
        "company": "DateCo", "role_title": "Engineer", "location": None, "work_mode": "remote",
        "source": "other", "jd_url": None, "salary_min": None, "salary_max": None,
        "status": "saved", "job_description": None, "applied_date": None, "notes": None,
    }
    return create_application({**data, **overrides})


def test_quick_status_form_dates_an_undated_application(client):
    app_id = _saved()
    client.post(f"/applications/{app_id}/status", data={"status": "applied"})
    assert get_application(app_id)["applied_date"] == TODAY


def test_existing_applied_date_is_never_replaced(client):
    app_id = _saved(applied_date="2026-09-01")
    client.post(f"/applications/{app_id}/status", data={"status": "hr_screen"})
    bulk_update_application_fields([app_id], {"status": "tech_round"})
    assert get_application(app_id)["applied_date"] == "2026-09-01"


def test_status_saved_or_unchanged_leaves_date_blank(client):
    app_id = _saved(status="applied")
    client.post(f"/applications/{app_id}/status", data={"status": "saved"})
    assert get_application(app_id)["applied_date"] is None
    other = _saved(company="SameCo")
    client.post(f"/applications/{other}/status", data={"status": "saved"})
    assert get_application(other)["applied_date"] is None


def test_bulk_status_change_dates_undated_rows(tmp_db):
    undated = _saved()
    dated = _saved(company="DatedCo", applied_date="2026-08-01")
    bulk_update_application_fields([undated, dated], {"status": "applied"})
    assert get_application(undated)["applied_date"] == TODAY
    assert get_application(dated)["applied_date"] == "2026-08-01"


def test_bulk_source_change_alone_does_not_date(tmp_db):
    app_id = _saved()
    bulk_update_application_fields([app_id], {"source": "linkedin"})
    assert get_application(app_id)["applied_date"] is None


def test_edit_form_status_change_with_blank_date_dates_it(client):
    app_id = _saved()
    form = {"company": "DateCo", "role_title": "Engineer", "status": "applied", "applied_date": "",
            "work_mode": "remote", "source": "other", "revision": "0"}
    assert client.post(f"/applications/{app_id}/edit", data=form).status_code == 303
    assert get_application(app_id)["applied_date"] == TODAY
    # Clearing the date without a status change keeps it cleared.
    client.post(f"/applications/{app_id}/edit", data={**form, "revision": "1"})
    assert get_application(app_id)["applied_date"] is None


def test_rejected_activity_dates_an_undated_application(client):
    app_id = _saved()
    client.post(f"/applications/{app_id}/events", data={"event_type": "rejected"})
    assert get_application(app_id)["applied_date"] == TODAY


def _import(client, csv_text, **choices):
    preview = client.post("/applications/import", files={"file": ("in.csv", csv_text, "text/csv")})
    token = re.search(r'name="token" value="([a-f0-9]+)"', preview.text).group(1)
    commit = client.post("/applications/import/commit", data={"token": token, **{key: "on" for key in choices}})
    return preview.text, commit


def test_p1_import_status_change_shows_today_tied_to_it_and_stores_it(client):
    app_id = _saved()
    preview, _ = _import(client, f"id,company,role_title,status\n{app_id},DateCo,Engineer,applied\n", replace_2_status=True)
    assert f"applied_date: empty → {TODAY}" in preview
    assert "today, because the status changes; applied only if the status replacement is approved too" in preview
    application = get_application(app_id)
    assert application["status"] == "applied"
    assert application["applied_date"] == TODAY


def test_p1_declining_the_import_status_change_leaves_the_date_blank(client):
    app_id = _saved()
    _, commit = _import(client, f"id,company,role_title,status,notes\n{app_id},DateCo,Engineer,applied,a note\n")
    assert commit.status_code == 303
    application = get_application(app_id)
    assert application["status"] == "saved"
    assert application["applied_date"] is None
    assert application["notes"] == "a note"


def test_import_status_change_keeps_a_date_from_the_file_or_the_store(client):
    from_file = _saved(company="FileCo")
    stored = _saved(company="StoredCo", applied_date="2026-09-01")
    preview, _ = _import(client, f"id,company,role_title,status,applied_date\n{from_file},FileCo,Engineer,applied,2026-10-01\n{stored},StoredCo,Engineer,applied,\n",
                         replace_2_status=True, replace_3_status=True)
    assert TODAY not in preview
    assert get_application(from_file)["applied_date"] == "2026-10-01"
    assert get_application(stored)["applied_date"] == "2026-09-01"


def test_import_created_row_is_left_without_a_date(client):
    from app.queries import list_applications
    _import(client, "company,role_title,status\nNewCo,Engineer,applied\n")
    assert [row["applied_date"] for row in list_applications(search="NewCo")] == [None]
