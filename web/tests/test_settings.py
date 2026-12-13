import pytest

from app.queries import dashboard_metrics, weekly_target


def test_weekly_target_defaults_to_env_without_saved_value(client, monkeypatch):
    monkeypatch.setenv("WEEKLY_TARGET", "30")
    assert weekly_target() == 30
    assert dashboard_metrics()["weekly_target"] == 30
    page = client.get("/settings")
    assert page.status_code == 200
    assert 'name="weekly_target"' in page.text
    assert 'value="30"' in page.text


def test_saving_weekly_target_overrides_env_everywhere(client, monkeypatch):
    monkeypatch.setenv("WEEKLY_TARGET", "30")
    response = client.post("/settings", data={"weekly_target": "12"})
    assert response.status_code == 303
    assert response.headers["location"] == "/settings?saved=1"
    assert weekly_target() == 12
    assert client.get("/stats").json()["weekly_target"] == 12
    assert dashboard_metrics()["remaining_this_week"] == 12
    assert "Settings saved." in client.get(response.headers["location"]).text


@pytest.mark.parametrize("value", ["0", "1001", "abc", "2.5", "", "-3"])
def test_invalid_weekly_target_is_rejected(client, value):
    client.post("/settings", data={"weekly_target": "40"})
    response = client.post("/settings", data={"weekly_target": value})
    assert response.status_code == 400
    assert "Weekly target must be a whole number from 1 to 1000." in response.text
    assert weekly_target() == 40


def test_relative_data_paths_resolve_against_web_not_the_working_directory(monkeypatch, tmp_path):
    from app.config import PROJECT_ROOT, project_path
    from app.db import database_path
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("DATABASE_PATH", raising=False)
    assert database_path() == str(PROJECT_ROOT / "db" / "job_tracker.db")
    monkeypatch.setenv("DATABASE_PATH", "./db/other.db")
    assert database_path() == str(PROJECT_ROOT / "db" / "other.db")
    assert project_path(tmp_path / "abs.db") == tmp_path / "abs.db"
    assert project_path("uploads") == PROJECT_ROOT / "uploads"


def test_settings_lists_data_paths_and_is_in_nav(client, tmp_db, tmp_path):
    page = client.get("/settings")
    assert str(tmp_path / "test.db") in page.text
    assert str(tmp_path / "uploads") in page.text
    assert str(tmp_path / "backups") in page.text
    assert 'href="/settings"' in client.get("/").text
