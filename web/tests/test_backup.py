import hashlib
import json
import sqlite3
import zipfile

from app.backup import create_backup
from tests.helpers import add_image_row
from app.queries import create_application, delete_application, delete_application_image, get_application, list_application_images, reactivate_application


def _data(**overrides):
    value = {
        "company": "BackupCo", "role_title": "Engineer", "location": None,
        "work_mode": "remote", "source": "other", "jd_url": None,
        "salary_min": 0, "salary_max": None, "status": "saved",
        "job_description": None, "applied_date": None, "notes": "keep",
    }
    value.update(overrides)
    return value


def test_backup_round_trip_and_parent_inactivity_preserve_image(tmp_db, monkeypatch, tmp_path):
    from app import config
    uploads = tmp_path / "uploads"
    backups = tmp_path / "backups"
    monkeypatch.setattr(config, "UPLOADS_DIR", uploads)
    monkeypatch.setattr(config, "BACKUPS_DIR", backups)
    import app.backup as backup
    monkeypatch.setattr(backup, "UPLOADS_DIR", uploads)
    monkeypatch.setattr(backup, "BACKUPS_DIR", backups)

    application_id = create_application(_data())
    payload = b"exact attachment bytes"
    stored = uploads / "application_images" / str(application_id) / "posting.bin"
    stored.parent.mkdir(parents=True)
    stored.write_bytes(payload)
    add_image_row(application_id, original_filename="posting.bin", stored_path=str(stored.relative_to(uploads)), content_type="application/octet-stream", size_bytes=len(payload))

    delete_application(application_id)
    assert get_application(application_id)["inactive_at"]
    archive_path = create_backup()
    with zipfile.ZipFile(archive_path) as archive:
        manifest = json.loads(archive.read("manifest.json"))
        assert hashlib.sha256(archive.read("uploads/application_images/1/posting.bin")).hexdigest() == next(item["sha256"] for item in manifest["files"] if item["path"] == "application_images/1/posting.bin")
        assert archive.read("database.sqlite")


def test_backup_collision_does_not_overwrite_existing_archive(tmp_db, monkeypatch, tmp_path):
    from app import config
    backups = tmp_path / "backups"
    monkeypatch.setattr(config, "BACKUPS_DIR", backups)
    import app.backup as backup
    monkeypatch.setattr(backup, "BACKUPS_DIR", backups)
    application_id = create_application(_data(company="CollisionCo"))
    fixed = type("FixedUUID", (), {"hex": "fixed-token"})()
    monkeypatch.setattr(backup, "uuid4", lambda: fixed)

    first = create_backup()
    original = first.read_bytes()
    try:
        create_backup()
    except FileExistsError:
        pass
    else:
        raise AssertionError("backup publication unexpectedly overwrote a colliding archive")
    assert first.read_bytes() == original
    assert not list(backups.glob("*.partial"))


def test_backup_uses_verified_staged_bytes_when_source_changes_after_staging(tmp_db, monkeypatch, tmp_path):
    from app import config
    uploads = tmp_path / "uploads"
    backups = tmp_path / "backups"
    monkeypatch.setattr(config, "UPLOADS_DIR", uploads)
    monkeypatch.setattr(config, "BACKUPS_DIR", backups)
    import app.backup as backup
    monkeypatch.setattr(backup, "UPLOADS_DIR", uploads)
    monkeypatch.setattr(backup, "BACKUPS_DIR", backups)
    application_id = create_application(_data(company="StagedBytesCo"))
    stored = uploads / "application_images" / str(application_id) / "posting.bin"
    stored.parent.mkdir(parents=True)
    original = b"bytes captured in the archive"
    stored.write_bytes(original)
    add_image_row(application_id, original_filename="posting.bin", stored_path=str(stored.relative_to(uploads)), content_type="application/octet-stream", size_bytes=len(original))

    from pathlib import Path
    real_read_bytes = Path.read_bytes
    changed = {"done": False}
    def read_and_change(path):
        data = real_read_bytes(path)
        if path == stored and not changed["done"]:
            changed["done"] = True
            path.write_bytes(b"changed after staging")
        return data
    monkeypatch.setattr(Path, "read_bytes", read_and_change)
    archive_path = create_backup()
    with zipfile.ZipFile(archive_path) as archive:
        assert archive.read(f"uploads/application_images/{application_id}/posting.bin") == original


def test_backup_restore_rehearsal_preserves_rows_events_and_attachment_bytes(tmp_db, monkeypatch, tmp_path):
    from app import config
    uploads = tmp_path / "uploads"
    backups = tmp_path / "backups"
    monkeypatch.setattr(config, "UPLOADS_DIR", uploads)
    monkeypatch.setattr(config, "BACKUPS_DIR", backups)
    import app.backup as backup
    monkeypatch.setattr(backup, "UPLOADS_DIR", uploads)
    monkeypatch.setattr(backup, "BACKUPS_DIR", backups)

    application_id = create_application(_data(company="RestoreCo", notes="history survives"))
    payload = b"restore me exactly"
    stored = uploads / "application_images" / str(application_id) / "posting.bin"
    stored.parent.mkdir(parents=True)
    stored.write_bytes(payload)
    add_image_row(application_id, original_filename="posting.bin", stored_path=str(stored.relative_to(uploads)), content_type="application/octet-stream", size_bytes=len(payload))
    delete_application(application_id)

    archive_path = create_backup()
    restored = tmp_path / "restored"
    restored.mkdir()
    with zipfile.ZipFile(archive_path) as archive:
        archive.extractall(restored)
    conn = sqlite3.connect(restored / "database.sqlite")
    try:
        row = conn.execute("select company, inactive_at from applications where id = ?", (application_id,)).fetchone()
        event_count = conn.execute("select count(*) from application_events where application_id = ?", (application_id,)).fetchone()[0]
    finally:
        conn.close()
    assert row[0] == "RestoreCo"
    assert row[1]
    assert event_count >= 2
    assert (restored / "uploads" / "application_images" / str(application_id) / "posting.bin").read_bytes() == payload


def test_parent_inactivity_preserves_independent_image_inactivity(tmp_db, monkeypatch, tmp_path):
    from app import config
    uploads = tmp_path / "uploads"
    monkeypatch.setattr(config, "UPLOADS_DIR", uploads)
    application_id = create_application(_data(company="MixedInactiveCo"))
    image_rows = []
    for name in ("active.bin", "already-inactive.bin"):
        path = uploads / "application_images" / str(application_id) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(name.encode())
        image_rows.append(add_image_row(application_id, original_filename=name, stored_path=str(path.relative_to(uploads)), content_type="application/octet-stream", size_bytes=path.stat().st_size))
    delete_application_image(image_rows[1])
    delete_application(application_id)
    rows = {row["id"]: row for row in list_application_images(application_id, include_inactive=True)}
    assert rows[image_rows[0]]["inactive_at"] is None
    assert rows[image_rows[1]]["inactive_at"]
    reactivate_application(application_id)
    rows = {row["id"]: row for row in list_application_images(application_id, include_inactive=True)}
    assert rows[image_rows[0]]["inactive_at"] is None
    assert rows[image_rows[1]]["inactive_at"]


def test_safety_backups_keep_only_the_newest_retention_count(tmp_db, tmp_path, monkeypatch):
    monkeypatch.setenv("BACKUP_RETENTION", "3")
    create_application(_data())
    made = [create_backup() for _ in range(5)]
    kept = sorted((tmp_path / "backups").glob("job-hunter-*.zip"))
    assert len(kept) == 3
    assert set(kept) <= set(made)


def test_restore_prunes_old_previous_folders_but_keeps_its_own(tmp_db, tmp_path, monkeypatch):
    from app.backup import restore_backup
    monkeypatch.setenv("BACKUP_RETENTION", "2")
    backups = tmp_path / "backups"
    create_application(_data())
    archive = create_backup()
    for stamp in ("20200101T000000Z", "20200102T000000Z", "20990101T000000Z"):
        (backups / f"previous-{stamp}").mkdir(parents=True)
    result = restore_backup(archive)
    remaining = sorted(path.name for path in backups.glob("previous-*"))
    assert len(remaining) == 2
    assert result["previous"].rsplit("/", 1)[-1] in remaining
    assert "previous-20990101T000000Z" in remaining


def test_backup_download_streams_without_keeping_a_copy(client, tmp_path):
    create_application(_data())
    response = client.get("/backup.zip")
    assert response.status_code == 200
    assert response.headers["content-type"] == "application/zip"
    assert response.content.startswith(b"PK")
    backups = tmp_path / "backups"
    assert not list(backups.rglob("*.zip"))
    assert not list(backups.glob(".download-*"))


def test_stale_pending_import_operations_are_pruned(client):
    from contextlib import closing
    from app.db import get_connection
    with closing(get_connection()) as conn:
        conn.execute("insert into import_operations (token, status, return_to, created_at) values ('old', 'pending', '/applications', '0')")
        conn.execute("insert into import_operations (token, status, return_to, created_at, result_json) values ('done', 'completed', '/applications', '0', '{}')")
        conn.commit()
    client.post("/applications/import", files={"file": ("in.csv", "company,role_title\nPruneCo,Engineer\n", "text/csv")})
    with closing(get_connection()) as conn:
        tokens = {row[0]: row[1] for row in conn.execute("select token, status from import_operations")}
    assert "old" not in tokens
    assert tokens["done"] == "completed"
    assert list(tokens.values()).count("pending") == 1
