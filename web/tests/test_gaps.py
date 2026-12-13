"""Behaviour the audit found untested: health, import preview limits, week
boundaries, location paging and migrating a database from before revision."""

import re
import sqlite3
from contextlib import closing
from datetime import date

import pytest

from app.queries import create_application, dashboard_metrics, get_application, list_applications, update_application


def _data(**overrides):
    base = {
        "company": "GapCo", "role_title": "Engineer", "location": None, "work_mode": "remote",
        "source": "other", "jd_url": None, "salary_min": None, "salary_max": None,
        "status": "applied", "job_description": None, "applied_date": None, "notes": None,
    }
    return {**base, **overrides}


def _preview_token(client, company="PreviewCo"):
    response = client.post("/applications/import", files={"file": ("in.csv", f"company,role_title\n{company},Engineer\n", "text/csv")})
    assert response.status_code == 200
    return re.search(r'name="token" value="([a-f0-9]+)"', response.text).group(1)


def test_health_reports_ok_and_database_errors(client, monkeypatch):
    assert client.get("/health").json() == {"status": "ok", "database": "ok"}
    import app.main as main

    def broken():
        raise sqlite3.OperationalError("unable to open database file")

    monkeypatch.setattr(main, "get_connection", broken)
    response = client.get("/health")
    assert response.status_code == 503
    assert response.json() == {"status": "error", "database": "unable to open database file"}


def test_import_preview_expires_after_ttl(client):
    from app.routes import applications as routes
    token = _preview_token(client)
    rows, snapshots, return_to, created_at, error_rows = routes._IMPORT_PREVIEWS[token]
    routes._IMPORT_PREVIEWS[token] = (rows, snapshots, return_to, created_at - routes.IMPORT_PREVIEW_TTL - 1, error_rows)
    response = client.post("/applications/import/commit", data={"token": token})
    assert response.status_code == 400
    assert "expired" in response.text
    assert list_applications(search="PreviewCo") == []


def test_oldest_import_preview_is_evicted_past_the_cap(client, monkeypatch):
    from app.routes import applications as routes
    monkeypatch.setattr(routes, "MAX_IMPORT_PREVIEWS", 2)
    monkeypatch.setattr(routes, "_IMPORT_PREVIEWS", {})
    first = _preview_token(client, "FirstCo")
    second = _preview_token(client, "SecondCo")
    third = _preview_token(client, "ThirdCo")
    assert set(routes._IMPORT_PREVIEWS) == {second, third}
    assert client.post("/applications/import/commit", data={"token": first}).status_code == 400
    assert client.post("/applications/import/commit", data={"token": third}).status_code == 303


def test_import_over_10_mb_is_413(client):
    content = b"company,role_title\n" + b"x" * (10 * 1024 * 1024)
    response = client.post("/applications/import", files={"file": ("big.csv", content, "text/csv")})
    assert response.status_code == 413


def test_week_runs_monday_to_sunday(tmp_db):
    for company, applied in (("SunBefore", "2026-10-25"), ("Monday", "2026-10-26"), ("Sunday", "2026-11-01"), ("MonAfter", "2026-11-02")):
        create_application(_data(company=company, applied_date=applied))
    for today in (date(2026, 10, 26), date(2026, 10, 29), date(2026, 11, 1)):
        metrics = dashboard_metrics(today=today)
        assert (metrics["week_start"], metrics["week_end"]) == ("2026-10-26", "2026-11-01")
        assert metrics["submitted_this_week"] == 2
    assert dashboard_metrics(today=date(2026, 11, 2))["submitted_this_week"] == 1


def test_location_breakdown_pages_five_at_a_time(client, tmp_db):
    for index in range(7):
        create_application(_data(company=f"Loc{index}", location=f"City{index}"))
    first = client.get("/").text
    assert first.count("City") == 5
    assert 'href="/?location_page=2"' in first
    second = client.get("/?location_page=2").text
    assert second.count("City") == 2
    assert 'href="/?location_page=2" aria-current="page"' in second
    clamped = client.get("/?location_page=99").text
    assert 'href="/?location_page=2" aria-current="page"' in clamped
    assert 'href="/?location_page=1" aria-current="page"' in client.get("/?location_page=0").text


def test_populated_database_from_before_revision_migrates(tmp_path, monkeypatch):
    from app.db import _ensure_metadata, init_db
    from app.migrations import MIGRATIONS, _apply_migration, _ensure_migrations_table
    path = tmp_path / "old.db"
    with closing(sqlite3.connect(path)) as conn:
        _ensure_metadata(conn)
        _ensure_migrations_table(conn)
        for name, sql in sorted(MIGRATIONS):
            if name < "023":
                _apply_migration(conn, name, sql)
        conn.execute(
            "insert into applications (company, role_title, status, created_at, updated_at) values ('OldCo', 'Engineer', 'applied', '2026-01-01T00:00:00+05:30', '2026-01-01T00:00:00+05:30')"
        )
        conn.commit()
        assert "revision" not in {row[1] for row in conn.execute("pragma table_info(applications)")}
    monkeypatch.setenv("DATABASE_PATH", str(path))
    init_db()
    old = get_application(1)
    assert (old["company"], old["revision"], old["updated_at"]) == ("OldCo", 0, "2026-01-01T00:00:00+05:30")
    update_application(1, {"notes": "after migration"})
    assert get_application(1)["revision"] == 1
    with closing(sqlite3.connect(path)) as conn:
        assert conn.execute("select count(*) from migrations where name = '023_add_application_revision'").fetchone()[0] == 1
