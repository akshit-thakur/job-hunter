import sys

import pytest
from fastapi.testclient import TestClient


@pytest.fixture()
def tmp_db(tmp_path, monkeypatch):
    db_file = tmp_path / "test.db"
    uploads_dir = tmp_path / "uploads"
    backups_dir = tmp_path / "backups"
    monkeypatch.setenv("DATABASE_PATH", str(db_file))
    monkeypatch.setenv("UPLOADS_DIR", str(uploads_dir))
    monkeypatch.setenv("BACKUPS_DIR", str(backups_dir))
    monkeypatch.delenv("WEEKLY_TARGET", raising=False)
    import app.config
    monkeypatch.setattr(app.config, "UPLOADS_DIR", uploads_dir)
    monkeypatch.setattr(app.config, "BACKUPS_DIR", backups_dir)
    for module_name in ("app.main", "app.routes.applications", "app.backup"):
        module = sys.modules.get(module_name)
        if module is not None:
            if hasattr(module, "UPLOADS_DIR"): monkeypatch.setattr(module, "UPLOADS_DIR", uploads_dir)
            if hasattr(module, "BACKUPS_DIR"): monkeypatch.setattr(module, "BACKUPS_DIR", backups_dir)
    from app.db import init_db
    init_db()
    yield str(db_file)


@pytest.fixture()
def client(tmp_db, monkeypatch):
    # TestClient sends Host: testserver.
    monkeypatch.setenv("ALLOWED_HOSTS", "localhost,127.0.0.1,[::1],testserver")
    from app.main import create_app
    return TestClient(create_app(), follow_redirects=False)
