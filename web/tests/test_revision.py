import csv
import re
from io import StringIO

import pytest

from app.queries import (
    ApplicationConflictError,
    bulk_update_application_fields,
    create_application,
    delete_application,
    get_application,
    reactivate_application,
    update_application,
)


def _data(**overrides):
    base = {
        "company": "RevisionCo", "role_title": "Engineer", "location": None,
        "work_mode": "remote", "source": "linkedin", "jd_url": None,
        "salary_min": None, "salary_max": None, "status": "saved",
        "job_description": None, "applied_date": None, "notes": None,
    }
    return {**base, **overrides}


def _form(**overrides):
    base = {
        "company": "RevisionCo", "role_title": "Engineer", "location": "", "work_mode": "remote",
        "source": "linkedin", "jd_url": "", "salary_min": "", "salary_max": "", "status": "saved",
        "job_description": "", "applied_date": "", "notes": "",
    }
    return {**base, **overrides}


def _revision(application_id):
    return get_application(application_id)["revision"]


def test_new_applications_start_at_revision_zero(tmp_db):
    assert _revision(create_application(_data())) == 0


def test_every_application_write_path_bumps_revision(client, tmp_db):
    app_id = create_application(_data())
    update_application(app_id, {"notes": "one"})
    assert _revision(app_id) == 1
    bulk_update_application_fields([app_id], {"status": "applied"})
    assert _revision(app_id) == 2
    delete_application(app_id)
    assert _revision(app_id) == 3
    delete_application(app_id)  # already inactive: no write
    assert _revision(app_id) == 3
    reactivate_application(app_id)
    assert _revision(app_id) == 4
    reactivate_application(app_id)  # already active: no write
    assert _revision(app_id) == 4
    assert client.post(f"/applications/{app_id}/status", data={"status": "hr_screen"}).status_code == 303
    assert _revision(app_id) == 5
    assert client.post(f"/applications/{app_id}/events", data={"event_type": "rejected"}).status_code == 303
    assert _revision(app_id) == 6
    assert client.post(f"/applications/{app_id}/delete").status_code == 303
    assert client.post(f"/applications/{app_id}/reactivate").status_code == 303
    assert _revision(app_id) == 8


def test_import_commit_update_bumps_revision(client, tmp_db):
    app_id = create_application(_data(company="ImportRevCo"))
    preview = client.post("/applications/import", files={"file": ("a.csv", f"id,company,role_title,location\n{app_id},ImportRevCo,Engineer,Pune\n", "text/csv")})
    token = re.search(r'name="token" value="([a-f0-9]+)"', preview.text).group(1)
    assert client.post("/applications/import/commit", data={"token": token}).status_code == 303
    assert get_application(app_id)["location"] == "Pune"
    assert _revision(app_id) == 1


def test_update_with_stale_revision_raises_and_writes_nothing(tmp_db):
    app_id = create_application(_data())
    update_application(app_id, {"notes": "newer"}, expected_revision=0)
    with pytest.raises(ApplicationConflictError, match="changed elsewhere"):
        update_application(app_id, {"notes": "stale"}, expected_revision=0)
    assert get_application(app_id)["notes"] == "newer"
    assert _revision(app_id) == 1


def test_edit_form_carries_revision(client, tmp_db):
    app_id = create_application(_data())
    update_application(app_id, {"notes": "bump"})
    page = client.get(f"/applications/{app_id}/edit")
    assert '<input type="hidden" name="revision" value="1">' in page.text


def test_stale_edit_returns_409_and_keeps_typed_values(client, tmp_db):
    app_id = create_application(_data())
    update_application(app_id, {"notes": "saved in another tab"})
    response = client.post(f"/applications/{app_id}/edit", data=_form(company="TypedCo", notes="my typed note", revision="0"))
    assert response.status_code == 409
    assert "This application was changed elsewhere since you opened it. Reload to see the latest version." in response.text
    assert 'value="TypedCo"' in response.text
    assert "my typed note" in response.text
    assert '<input type="hidden" name="revision" value="0">' in response.text
    application = get_application(app_id)
    assert application["company"] == "RevisionCo"
    assert application["notes"] == "saved in another tab"


def test_edit_with_current_revision_saves(client, tmp_db):
    app_id = create_application(_data())
    response = client.post(f"/applications/{app_id}/edit", data=_form(company="FreshCo", revision="0"))
    assert response.status_code == 303
    assert get_application(app_id)["company"] == "FreshCo"
    assert _revision(app_id) == 1


def test_csv_export_keeps_sixteen_columns_without_revision(client, tmp_db):
    create_application(_data())
    reader = csv.reader(StringIO(client.get("/export.csv").text))
    header = next(reader)
    assert len(header) == 16
    assert "revision" not in header


def test_screenshot_changes_bump_updated_at_but_not_revision(client, tmp_db):
    from contextlib import closing
    from app.db import get_connection
    from app.queries import list_application_images
    app_id = create_application(_data())

    def age():
        with closing(get_connection()) as conn:
            conn.execute("update applications set updated_at = '2000-01-01T00:00:00+05:30' where id = ?", (app_id,))
            conn.commit()

    png = b"\x89PNG\r\n\x1a\n" + b"x"
    age()
    client.post(f"/applications/{app_id}/images", files=[("images", ("one.png", png, "image/png"))])
    assert get_application(app_id)["updated_at"] > "2001"
    image_id = list_application_images(app_id)[0]["id"]
    for action in ("delete", "reactivate"):
        age()
        client.post(f"/applications/{app_id}/images/{image_id}/{action}")
        assert get_application(app_id)["updated_at"] > "2001", action
    assert _revision(app_id) == 0
    # An edit form opened before the screenshot changes still saves.
    response = client.post(f"/applications/{app_id}/edit", data=_form(notes="after screenshots", revision="0"))
    assert response.status_code == 303


@pytest.mark.parametrize("write", [
    lambda app_id: update_application(app_id, {"status": "applied"}),
    lambda app_id: bulk_update_application_fields([app_id], {"status": "applied"}),
    lambda app_id: delete_application(app_id),
    lambda app_id: (delete_application(app_id), reactivate_application(app_id)),
])
def test_writes_read_the_row_inside_the_write_transaction(tmp_db, monkeypatch, write):
    import app.queries as queries
    app_id = create_application(_data())
    statements = []
    real_get_connection = queries.get_connection

    def traced():
        conn = real_get_connection()
        conn.set_trace_callback(statements.append)
        return conn

    monkeypatch.setattr(queries, "get_connection", traced)
    write(app_id)
    reads = [index for index, sql in enumerate(statements) if sql.lstrip().lower().startswith("select") and "from applications" in sql]
    begins = [index for index, sql in enumerate(statements) if sql.strip().upper() == "BEGIN IMMEDIATE"]
    assert reads and begins
    assert all(any(begin < read for begin in begins) for read in reads)
