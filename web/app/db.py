import os
import sqlite3
import threading
from contextlib import closing, contextmanager
from datetime import datetime
from pathlib import Path

from app import config
from app.config import IST, project_path
from app.migrations import run_migrations


DEFAULT_DATABASE_PATH = "db/job_tracker.db"
# Increment when the base schema changes in a way that requires migration.
SCHEMA_VERSION = "1"


def database_path() -> str:
    return str(project_path(os.getenv("DATABASE_PATH") or DEFAULT_DATABASE_PATH))


# Cleared while a restore swaps the database file, so new connections wait
# instead of opening the file mid-swap. Connections opened before the swap
# started are not blocked; they keep the file they opened.
_store_available = threading.Event()
_store_available.set()
_store_swap_lock = threading.Lock()
STORE_WAIT_SECONDS = 60


@contextmanager
def store_swap():
    """Hold new connections back while the live store is being replaced."""
    with _store_swap_lock:
        _store_available.clear()
        try:
            yield
        finally:
            _store_available.set()


def get_connection() -> sqlite3.Connection:
    if not _store_available.wait(timeout=STORE_WAIT_SECONDS):
        # Never fall through: sqlite3.connect would create an empty database
        # at the live path while the restore has the real one moved aside.
        raise sqlite3.OperationalError("The data store is being restored; try again shortly.")
    path = Path(database_path())
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path)
    conn.row_factory = sqlite3.Row
    # WAL mode improves read/write concurrency and provides atomic crash recovery.
    conn.execute("PRAGMA journal_mode=WAL")
    # NORMAL sync is safe with WAL: commits are atomic without full-fsync per write.
    conn.execute("PRAGMA synchronous=NORMAL")
    # Wait up to 5 s when a lock is held before raising OperationalError.
    conn.execute("PRAGMA busy_timeout=5000")
    conn.execute("PRAGMA foreign_keys=ON")
    return conn


def _ensure_metadata(conn: sqlite3.Connection) -> None:
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS app_metadata (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at TEXT NOT NULL
        )
        """
    )
    conn.commit()
    row = conn.execute(
        "SELECT value FROM app_metadata WHERE key = 'schema_version'"
    ).fetchone()
    if row is None:
        conn.execute(
            "INSERT INTO app_metadata (key, value, updated_at) VALUES (?, ?, ?)",
            ("schema_version", SCHEMA_VERSION, datetime.now(IST).isoformat()),
        )
        conn.commit()
    elif row[0] != SCHEMA_VERSION:
        raise RuntimeError(
            f"Database schema_version {row[0]!r} does not match "
            f"expected {SCHEMA_VERSION!r}. Manual migration required."
        )


def prepare_schema(conn: sqlite3.Connection) -> None:
    """Check the schema generation and apply pending migrations."""
    _ensure_metadata(conn)
    run_migrations(conn)


def _is_finder_file(name: str) -> bool:
    return name == ".DS_Store" or name.startswith("._")


def check_data_paths() -> None:
    """Refuse to start over overlapping data folders, or with no database beside used ones."""
    database = Path(database_path())
    uploads, backups = config.UPLOADS_DIR, config.BACKUPS_DIR
    folders = {"uploads": uploads.resolve(), "backups": backups.resolve(), "database": database.parent.resolve()}
    for name, folder in folders.items():
        for other in ("uploads", "backups"):
            if other != name and folder.is_relative_to(folders[other]):
                raise RuntimeError(
                    f"The {name} folder {folder} is inside the {other} folder {folders[other]}. "
                    f"Point DATABASE_PATH, UPLOADS_DIR and BACKUPS_DIR at three separate folders "
                    f"(database {database}, uploads {uploads}, backups {backups})."
                )
    if database.is_file() and database.stat().st_size >= 512:
        return
    used_uploads = uploads.is_dir() and any(path.is_file() and not _is_finder_file(path.name) for path in uploads.rglob("*"))
    used_backups = backups.is_dir() and (any(backups.glob("job-hunter-*.zip")) or any(backups.glob("previous-*")))
    if used_uploads or used_backups:
        state = "is empty" if database.exists() else "does not exist"
        raise RuntimeError(
            f"The database {database} {state}, but the uploads folder {uploads} or the backups folder {backups} "
            f"holds data, so this is not a first start. Starting would create an empty store. "
            f"Check DATABASE_PATH (and the volume mounts under Docker), or move the real database file to {database}; "
            f"after an interrupted restore it is in the newest previous-* folder under {backups}. "
            f"To start empty and restore a backup ZIP instead, first move the uploads and backups folders aside."
        )


def init_db() -> None:
    check_data_paths()
    with closing(get_connection()) as conn:
        prepare_schema(conn)
