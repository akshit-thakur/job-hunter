"""Start-up refuses a missing database beside used folders, and overlapping data folders."""

import pytest

import app.config
from app.db import init_db


@pytest.fixture()
def paths(tmp_path, monkeypatch):
    def point(database, uploads, backups):
        monkeypatch.setenv("DATABASE_PATH", str(database))
        monkeypatch.setattr(app.config, "UPLOADS_DIR", uploads)
        monkeypatch.setattr(app.config, "BACKUPS_DIR", backups)
        return database, uploads, backups
    return point


def test_first_start_with_empty_folders_creates_the_database(tmp_path, paths):
    database, uploads, backups = paths(tmp_path / "db" / "j.db", tmp_path / "uploads", tmp_path / "backups")
    uploads.mkdir()
    (uploads / ".DS_Store").write_bytes(b"x")
    (uploads / "._x").write_bytes(b"x")
    backups.mkdir()
    init_db()
    assert database.stat().st_size >= 512


@pytest.mark.parametrize("used", ["upload", "zip", "previous"])
@pytest.mark.parametrize("empty_file", [False, True])
def test_missing_or_empty_database_beside_used_folders_refuses_to_start(tmp_path, paths, used, empty_file):
    database, uploads, backups = paths(tmp_path / "db" / "j.db", tmp_path / "uploads", tmp_path / "backups")
    if used == "upload":
        (uploads / "application_images" / "1").mkdir(parents=True)
        (uploads / "application_images" / "1" / "a.png").write_bytes(b"png")
    elif used == "zip":
        backups.mkdir()
        (backups / "job-hunter-20261101T000000Z-abc.zip").write_bytes(b"zip")
    else:
        (backups / "previous-20261101T000000Z").mkdir(parents=True)
    if empty_file:
        database.parent.mkdir()
        database.write_bytes(b"")
    with pytest.raises(RuntimeError) as excinfo:
        init_db()
    message = str(excinfo.value)
    assert str(database) in message and str(uploads) in message and str(backups) in message
    assert ("is empty" if empty_file else "does not exist") in message
    assert database.stat().st_size == 0 if empty_file else not database.exists()


@pytest.mark.parametrize("layout", [
    lambda t: (t / "db" / "j.db", t / "data", t / "data" / "backups"),
    lambda t: (t / "db" / "j.db", t / "data" / "uploads", t / "data"),
    lambda t: (t / "uploads" / "j.db", t / "uploads", t / "backups"),
    lambda t: (t / "backups" / "db" / "j.db", t / "uploads", t / "backups"),
    lambda t: (t / "db" / "j.db", t / "same", t / "same"),
])
def test_overlapping_data_folders_refuse_to_start(tmp_path, paths, layout):
    database, uploads, backups = paths(*layout(tmp_path))
    with pytest.raises(RuntimeError, match="is inside the"):
        init_db()
    assert not database.exists()
