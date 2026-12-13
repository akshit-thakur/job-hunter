import hashlib
import json
import sqlite3
import stat
import zipfile
from contextlib import closing
from pathlib import Path

import pytest

from app.backup import RestoreError, create_backup, restore_backup
from tests.helpers import add_image_row
from app.queries import create_application, get_application, list_applications, update_application

PNG = b"\x89PNG\r\n\x1a\n"


def _data(**overrides):
    value = {
        "company": "RestoreCo", "role_title": "Engineer", "location": None,
        "work_mode": "remote", "source": "other", "jd_url": None,
        "salary_min": None, "salary_max": None, "status": "applied",
        "job_description": None, "applied_date": "2026-08-01", "notes": "original",
    }
    value.update(overrides)
    return value


def _add_upload(uploads: Path, application_id: int, name: str, payload: bytes) -> Path:
    stored = uploads / "application_images" / str(application_id) / name
    stored.parent.mkdir(parents=True, exist_ok=True)
    stored.write_bytes(payload)
    add_image_row(application_id, original_filename=name, stored_path=stored.relative_to(uploads).as_posix(), content_type="image/png", size_bytes=len(payload))
    return stored


def _rewrite(archive_path: Path, target: Path, replace: dict[str, bytes] | None = None, extra: list[tuple[zipfile.ZipInfo | str, bytes]] | None = None, manifest_update=None) -> Path:
    with zipfile.ZipFile(archive_path) as source:
        entries = {name: source.read(name) for name in source.namelist()}
    entries.update(replace or {})
    if manifest_update:
        manifest = json.loads(entries["manifest.json"])
        manifest_update(manifest)
        entries["manifest.json"] = json.dumps(manifest).encode()
    with zipfile.ZipFile(target, "w") as archive:
        for name, payload in entries.items():
            archive.writestr(name, payload)
        for info, payload in extra or []:
            archive.writestr(info, payload)
    return target


@pytest.fixture()
def store(tmp_db, tmp_path):
    uploads = tmp_path / "uploads"
    backups = tmp_path / "backups"
    application_id = create_application(_data())
    original_file = _add_upload(uploads, application_id, "posting.png", PNG + b"original screenshot bytes")
    archive = create_backup()
    return {"id": application_id, "uploads": uploads, "backups": backups, "archive": archive, "file": original_file, "db": Path(tmp_db)}


def _change_live_data(store):
    update_application(store["id"], {"company": "ChangedCo", "notes": "changed after backup"})
    other = create_application(_data(company="AddedAfterBackupCo"))
    added = _add_upload(store["uploads"], other, "later.png", PNG + b"added after the backup")
    return added


def test_restore_round_trip_replaces_data_and_keeps_previous_store(store):
    added_file = _change_live_data(store)

    result = restore_backup(store["archive"])

    restored = get_application(store["id"])
    assert restored["company"] == "RestoreCo"
    assert restored["notes"] == "original"
    assert list_applications(search="AddedAfterBackupCo", visibility="all") == []
    assert store["file"].read_bytes() == PNG + b"original screenshot bytes"
    assert not added_file.exists()
    assert result["applications"] == 1
    assert result["files"] == 1

    previous = Path(result["previous"])
    assert previous.parent == store["backups"]
    assert previous.name.startswith("previous-")
    with sqlite3.connect(previous / store["db"].name) as conn:
        companies = {row[0] for row in conn.execute("select company from applications")}
    assert companies == {"ChangedCo", "AddedAfterBackupCo"}
    assert (previous / "uploads" / added_file.relative_to(store["uploads"])).read_bytes() == PNG + b"added after the backup"
    assert not list(store["backups"].glob(".restore-*"))


def _assert_live_untouched(store, added_file):
    assert get_application(store["id"])["company"] == "ChangedCo"
    assert len(list_applications(search="AddedAfterBackupCo")) == 1
    assert added_file.read_bytes() == PNG + b"added after the backup"
    assert store["file"].read_bytes() == PNG + b"original screenshot bytes"
    assert not list(store["backups"].glob("previous-*"))
    assert not list(store["backups"].glob(".restore-*"))


def test_restore_rejects_tampered_upload_and_leaves_live_store(store, tmp_path):
    added_file = _change_live_data(store)
    name = f"uploads/application_images/{store['id']}/posting.png"
    tampered = _rewrite(store["archive"], tmp_path / "tampered.zip", replace={name: PNG + b"original screenshot byteZ"})

    with pytest.raises(RestoreError, match="checksum"):
        restore_backup(tampered)
    _assert_live_untouched(store, added_file)


def test_restore_rejects_database_failing_integrity_check(store, tmp_path):
    added_file = _change_live_data(store)
    garbage = b"SQLite format 3\x00" + b"\x00" * 200

    def point_at_garbage(manifest):
        manifest["database"]["sha256"] = hashlib.sha256(garbage).hexdigest()
        manifest["database"]["size"] = len(garbage)

    broken = _rewrite(store["archive"], tmp_path / "broken.zip", replace={"database.sqlite": garbage}, manifest_update=point_at_garbage)
    with pytest.raises(RestoreError):
        restore_backup(broken)
    _assert_live_untouched(store, added_file)


@pytest.mark.parametrize("entry", ["uploads/../../escape.png", "/etc/escape.png", "uploads/a/../../escape.png"])
def test_restore_rejects_path_traversal(store, tmp_path, entry):
    added_file = _change_live_data(store)
    payload = b"escape"

    def list_entry(manifest):
        manifest["files"].append({"path": entry.removeprefix("uploads/"), "sha256": hashlib.sha256(payload).hexdigest(), "size": len(payload)})

    evil = _rewrite(store["archive"], tmp_path / "evil.zip", extra=[(entry, payload)], manifest_update=list_entry)
    with pytest.raises(RestoreError, match="Unsafe path"):
        restore_backup(evil)
    _assert_live_untouched(store, added_file)
    assert not (tmp_path / "escape.png").exists()


@pytest.mark.parametrize("name,payload", [
    ("x.html", b"<script>alert(document.domain)</script>"),
    ("x.png", b"<script>alert(document.domain)</script>"),
    ("x.svg", b"<svg xmlns='http://www.w3.org/2000/svg'/>"),
    ("x.jpg", PNG + b"png bytes under a jpeg name"),
])
def test_restore_rejects_uploads_that_are_not_screenshots(store, tmp_path, name, payload):
    added_file = _change_live_data(store)
    path = f"application_images/{store['id']}/{name}"

    def list_entry(manifest):
        manifest["files"].append({"path": path, "sha256": hashlib.sha256(payload).hexdigest(), "size": len(payload)})

    evil = _rewrite(store["archive"], tmp_path / "evil.zip", extra=[(f"uploads/{path}", payload)], manifest_update=list_entry)
    with pytest.raises(RestoreError, match="not a PNG, JPEG, GIF or WebP"):
        restore_backup(evil)
    _assert_live_untouched(store, added_file)


def test_restore_requires_database_size_in_manifest(store, tmp_path):
    def drop_size(manifest):
        del manifest["database"]["size"]

    with pytest.raises(RestoreError, match="does not describe the database"):
        restore_backup(_rewrite(store["archive"], tmp_path / "nosize.zip", manifest_update=drop_size))


def test_restore_refuses_backups_that_unpack_too_large(store, tmp_path, monkeypatch):
    import app.backup as backup
    monkeypatch.setattr(backup, "MAX_RESTORE_BYTES", 1000)
    added_file = _change_live_data(store)
    with pytest.raises(RestoreError, match="unpacks to more than"):
        restore_backup(store["archive"])
    _assert_live_untouched(store, added_file)


def test_restore_refuses_suspiciously_compressed_entries(store, tmp_path, monkeypatch):
    import app.backup as backup
    monkeypatch.setattr(backup, "MAX_RESTORE_RATIO", 100)
    payload = PNG + bytes(4 * 1024 * 1024)
    path = f"application_images/{store['id']}/bomb.png"
    info = zipfile.ZipInfo(f"uploads/{path}")
    info.compress_type = zipfile.ZIP_DEFLATED

    def list_entry(manifest):
        manifest["files"].append({"path": path, "sha256": hashlib.sha256(payload).hexdigest(), "size": len(payload)})

    bomb = _rewrite(store["archive"], tmp_path / "bomb.zip", extra=[(info, payload)], manifest_update=list_entry)
    with pytest.raises(RestoreError, match="compressed suspiciously well"):
        restore_backup(bomb)


def test_uploads_are_served_with_nosniff(client, store):
    response = client.get("/uploads/" + store["file"].relative_to(store["uploads"]).as_posix())
    assert response.status_code == 200
    assert response.headers["x-content-type-options"] == "nosniff"


def test_restore_rejects_symlink_entry(store, tmp_path):
    added_file = _change_live_data(store)
    link = zipfile.ZipInfo("uploads/link.png")
    link.external_attr = (stat.S_IFLNK | 0o777) << 16
    evil = _rewrite(store["archive"], tmp_path / "symlink.zip", extra=[(link, b"/etc/passwd")])
    with pytest.raises(RestoreError, match="symbolic link"):
        restore_backup(evil)
    _assert_live_untouched(store, added_file)


def test_restore_route_round_trip_and_errors(client, store):
    _change_live_data(store)
    page = client.get("/backup/restore")
    assert page.status_code == 200
    assert "replaces everything" in page.text
    assert 'href="/backup/restore"' in client.get("/").text

    unconfirmed = client.post("/backup/restore", files={"file": ("backup.zip", store["archive"].read_bytes(), "application/zip")})
    assert unconfirmed.status_code == 400
    assert get_application(store["id"])["company"] == "ChangedCo"

    garbage = client.post("/backup/restore", data={"confirm": "1"}, files={"file": ("backup.zip", b"not a zip", "application/zip")})
    assert garbage.status_code == 400
    assert "not a ZIP archive" in garbage.text
    assert get_application(store["id"])["company"] == "ChangedCo"

    response = client.post("/backup/restore", data={"confirm": "1"}, files={"file": ("backup.zip", store["archive"].read_bytes(), "application/zip")})
    assert response.status_code == 303
    assert response.headers["location"].startswith("/?restored=1&previous=previous-")
    assert get_application(store["id"])["company"] == "RestoreCo"
    dashboard = client.get(response.headers["location"])
    assert "Backup restored: 1 application." in dashboard.text


def _failing_move(monkeypatch, store, *, rollback_fails: bool):
    import app.backup as backup
    real_move = backup._move
    live_db = store["db"]

    def move(source, destination):
        if destination == live_db and ".restore-" in str(source):
            raise OSError("injected: staged database cannot be moved in")
        if rollback_fails and destination == live_db:
            raise OSError("injected: live database cannot be moved back")
        real_move(source, destination)

    monkeypatch.setattr(backup, "_move", move)


def test_restore_moves_database_last_and_rolls_back_cleanly(store, monkeypatch):
    import app.backup as backup
    _change_live_data(store)
    order = []
    real_move = backup._move
    monkeypatch.setattr(backup, "_move", lambda source, destination: (order.append(destination), real_move(source, destination)))
    restore_backup(store["archive"])
    assert order[-1] == store["db"]
    assert all("uploads" in str(destination) for destination in order[:-2])

    _failing_move(monkeypatch, store, rollback_fails=False)
    added = _change_live_data(store)
    with pytest.raises(OSError, match="staged database"):
        restore_backup(store["archive"])
    assert get_application(store["id"])["company"] == "ChangedCo"
    assert added.read_bytes() == PNG + b"added after the backup"


def test_restore_reports_failed_rollback_with_previous_folder(store, monkeypatch):
    _change_live_data(store)
    _failing_move(monkeypatch, store, rollback_fails=True)
    with pytest.raises(RestoreError, match="partially swapped") as excinfo:
        restore_backup(store["archive"])
    previous = next(store["backups"].glob("previous-*"))
    assert str(previous) in str(excinfo.value)
    assert (previous / store["db"].name).exists()


def test_restore_route_does_not_claim_data_left_in_place_after_failed_rollback(client, store, monkeypatch):
    _change_live_data(store)
    _failing_move(monkeypatch, store, rollback_fails=True)
    page = client.post("/backup/restore", data={"confirm": "1"}, files={"file": ("backup.zip", store["archive"].read_bytes(), "application/zip")})
    assert page.status_code == 400
    assert "partially swapped" in page.text
    assert "left in place" not in page.text


def test_backup_records_missing_screenshot_and_restore_accepts_it(store):
    store["file"].unlink()
    archive = create_backup()
    with zipfile.ZipFile(archive) as opened:
        manifest = json.loads(opened.read("manifest.json"))
    expected = f"application_images/{store['id']}/posting.png"
    assert manifest["missing"] == [expected]
    assert manifest["files"] == []
    assert restore_backup(archive)["applications"] == 1


def test_backup_skips_symlinked_screenshot_and_lists_it_missing(store, tmp_path):
    outside = tmp_path / "outside.png"
    outside.write_bytes(b"outside the uploads folder")
    store["file"].unlink()
    store["file"].symlink_to(outside)
    with zipfile.ZipFile(create_backup()) as opened:
        manifest = json.loads(opened.read("manifest.json"))
        assert not [name for name in opened.namelist() if name.startswith("uploads/")]
    assert manifest["missing"] == [f"application_images/{store['id']}/posting.png"]


def test_import_commit_succeeds_with_missing_screenshot(client, store):
    store["file"].unlink()
    preview = client.post("/applications/import", files={"file": ("in.csv", b"company,role_title\nMissingFileCo,Engineer\n", "text/csv")})
    token = preview.text.split('name="token" value="', 1)[1].split('"', 1)[0]
    assert client.post("/applications/import/commit", data={"token": token}).status_code == 303
    assert len(list_applications(search="MissingFileCo")) == 1


def _with_database(archive: Path, target: Path, change) -> Path:
    with zipfile.ZipFile(archive) as opened:
        database = opened.read("database.sqlite")
    scratch = target.with_suffix(".sqlite")
    scratch.write_bytes(database)
    with closing(sqlite3.connect(scratch)) as conn:
        change(conn)
        conn.commit()
    payload = scratch.read_bytes()

    def describe(manifest):
        manifest["database"]["sha256"] = hashlib.sha256(payload).hexdigest()
        manifest["database"]["size"] = len(payload)

    return _rewrite(archive, target, replace={"database.sqlite": payload}, manifest_update=describe)


@pytest.mark.parametrize("stored_path", ["../database.sqlite", "/etc/passwd", "application_images/../../x.png"])
def test_restore_rejects_screenshot_paths_outside_uploads(store, tmp_path, stored_path):
    # "../database.sqlite" resolves to the staged database itself, so a plain
    # is_file() check would pass it.
    added_file = _change_live_data(store)
    crafted = _with_database(store["archive"], tmp_path / "crafted.zip", lambda conn: conn.execute("update application_images set stored_path = ?", (stored_path,)))
    with pytest.raises(RestoreError, match="outside the uploads folder"):
        restore_backup(crafted)
    _assert_live_untouched(store, added_file)


def test_backup_route_failure_renders_400_page(client, monkeypatch):
    import app.routes.export as export

    def fail(*args):
        raise RuntimeError("Backup source database does not exist")

    monkeypatch.setattr(export, "create_backup", fail)
    response = client.get("/backup.zip")
    assert response.status_code == 400
    assert "text/html" in response.headers["content-type"]
    assert "Backup source database does not exist" in response.text


def test_connection_refuses_to_open_while_store_swap_does_not_finish(tmp_db, monkeypatch):
    import threading
    import app.db as db
    monkeypatch.setattr(db, "STORE_WAIT_SECONDS", 0.01)
    monkeypatch.setattr(db, "_store_available", threading.Event())
    Path(tmp_db).unlink()
    with pytest.raises(sqlite3.OperationalError, match="being restored"):
        db.get_connection()
    assert not Path(tmp_db).exists()


def test_backup_with_finder_files_in_uploads_restores(store):
    (store["uploads"] / ".DS_Store").write_bytes(b"\x00\x00\x00\x01Bud1")
    (store["file"].parent / ".DS_Store").write_bytes(b"\x00\x00\x00\x01Bud1")
    (store["file"].parent / "._posting.png").write_bytes(b"\x00\x05\x16\x07")
    archive = create_backup()
    with zipfile.ZipFile(archive) as opened:
        assert [name for name in opened.namelist() if name.startswith("uploads/")] == [f"uploads/application_images/{store['id']}/posting.png"]
    assert restore_backup(archive)["files"] == 1
    assert store["file"].read_bytes() == PNG + b"original screenshot bytes"


def test_old_backup_listing_finder_files_restores_without_them(store, tmp_path):
    payload = b"\x00\x00\x00\x01Bud1"
    names = [".DS_Store", f"application_images/{store['id']}/._posting.png"]

    def list_entries(manifest):
        for name in names:
            manifest["files"].append({"path": name, "sha256": hashlib.sha256(payload).hexdigest(), "size": len(payload)})

    old = _rewrite(store["archive"], tmp_path / "old.zip", extra=[(f"uploads/{name}", payload) for name in names], manifest_update=list_entries)
    assert restore_backup(old)["files"] == 1
    assert store["file"].read_bytes() == PNG + b"original screenshot bytes"
    for name in names:
        assert not (store["uploads"] / name).exists()
