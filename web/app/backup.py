from __future__ import annotations

import errno
import hashlib
import json
import os
import shutil
import sqlite3
import stat
import tempfile
import zipfile
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path
from typing import IO, Any
from urllib.parse import quote
from uuid import uuid4

from app.config import BACKUPS_DIR, UPLOADS_DIR, backup_retention
from app.db import database_path, prepare_schema, store_swap
from app.models import IMAGE_TYPES, detect_image_type


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def create_backup(destination: Path | None = None) -> Path:
    """Write a complete backup ZIP and return its path.

    Without a destination it is a safety backup kept in BACKUPS_DIR, and the
    oldest safety backups beyond the retention count are removed.
    """
    db_path = Path(database_path())
    if not db_path.exists():
        raise RuntimeError(f"Backup source database does not exist: {db_path}")
    BACKUPS_DIR.mkdir(parents=True, exist_ok=True)
    publish_dir = destination or BACKUPS_DIR
    name = f"job-hunter-{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')}-{uuid4().hex}.zip"
    with tempfile.TemporaryDirectory(dir=BACKUPS_DIR) as temp_name:
        root = Path(temp_name)
        snapshot = root / "database.sqlite"
        source = sqlite3.connect(f"file:{quote(str(db_path.resolve()), safe='/')}?mode=ro", uri=True)
        dest = sqlite3.connect(snapshot)
        try:
            source.backup(dest)
        finally:
            dest.close(); source.close()
        check = sqlite3.connect(snapshot)
        try:
            if check.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                raise RuntimeError("Backup aborted; SQLite snapshot failed integrity check")
            referenced_paths = [row[0] for row in check.execute("select stored_path from application_images").fetchall()]
        finally:
            check.close()
        staged: list[tuple[str, Path, str, int]] = []
        upload_root = UPLOADS_DIR.resolve()
        if UPLOADS_DIR.exists():
            # Only screenshots the database refers to: anything else in the
            # folder (Finder's .DS_Store) would make the backup unrestorable.
            for relative in sorted(set(referenced_paths)):
                if not isinstance(relative, str) or not _safe_relative_path(relative):
                    continue
                source_path = UPLOADS_DIR / relative
                # Symlinks and paths resolving outside the uploads folder are
                # left out; a screenshot they stood for is listed as missing.
                if source_path.is_symlink() or not source_path.is_file():
                    continue
                if upload_root not in source_path.resolve().parents:
                    continue
                staged_path = root / "uploads" / relative
                staged_path.parent.mkdir(parents=True, exist_ok=True)
                staged_path.write_bytes(source_path.read_bytes())
                staged.append((str(relative), staged_path, _sha256(staged_path), staged_path.stat().st_size))
        # A screenshot whose file is gone must not block every backup (and so
        # every import); it is recorded instead and restore accepts it.
        staged_names = {item[0] for item in staged}
        missing = sorted({path for path in referenced_paths if path not in staged_names})
        manifest = {"format_version": 2, "created_at": datetime.now(timezone.utc).isoformat(), "database": {"path": "database.sqlite", "sha256": _sha256(snapshot), "size": snapshot.stat().st_size}, "files": [{"path": p, "sha256": h, "size": s} for p, _, h, s in staged], "missing": missing}
        manifest_path = root / "manifest.json"
        manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
        partial = publish_dir / f".{name}.partial"
        try:
            with zipfile.ZipFile(partial, "x", zipfile.ZIP_DEFLATED) as archive:
                archive.write(snapshot, "database.sqlite"); archive.write(manifest_path, "manifest.json")
                for relative, staged_path, _, _ in staged: archive.write(staged_path, f"uploads/{relative}")
            with zipfile.ZipFile(partial) as archive:
                if hashlib.sha256(archive.read("database.sqlite")).hexdigest() != manifest["database"]["sha256"]: raise RuntimeError("Backup archive database checksum mismatch")
                for item in manifest["files"]:
                    if hashlib.sha256(archive.read(f"uploads/{item['path']}" )).hexdigest() != item["sha256"]: raise RuntimeError(f"Backup archive checksum mismatch: {item['path']}")
            final = publish_dir / name
            # Publish atomically without replacing an archive created by another run.
            os.link(partial, final)
            partial.unlink()
        except Exception:
            partial.unlink(missing_ok=True); raise
    if destination is None:
        prune_backups()
    return publish_dir / name


def prune_backups(keep: Path | None = None) -> None:
    """Keep the newest BACKUP_RETENTION safety ZIPs and previous-* folders.

    Names start with a UTC stamp, so they sort oldest first. keep (the folder a
    restore just made) is never removed.
    """
    retention = backup_retention()
    zips = sorted(BACKUPS_DIR.glob("job-hunter-*.zip"))
    folders = sorted(path for path in BACKUPS_DIR.glob("previous-*") if path.is_dir() and path != keep)
    for path in zips[:-retention]:
        path.unlink(missing_ok=True)
    for path in folders[:max(0, len(folders) - (retention - (1 if keep else 0)))]:
        shutil.rmtree(path, ignore_errors=True)
    # Download copies left behind by an interrupted /backup.zip response.
    for path in BACKUPS_DIR.glob(".download-*"):
        if path.is_dir() and datetime.now().timestamp() - path.stat().st_mtime > 3600:
            shutil.rmtree(path, ignore_errors=True)


# A backup larger than this when unpacked, or an entry that unpacks to more
# than MAX_RESTORE_RATIO times its compressed size, is refused as a zip bomb.
MAX_RESTORE_BYTES = 2 * 1024 * 1024 * 1024
MAX_RESTORE_RATIO = 1000


class RestoreError(ValueError):
    """Restore refused or failed; the message says whether the live store was touched."""


def data_paths() -> dict[str, str]:
    return {
        "database": str(Path(database_path()).resolve()),
        "uploads": str(UPLOADS_DIR.resolve()),
        "backups": str(BACKUPS_DIR.resolve()),
    }


def _safe_relative_path(name: str) -> bool:
    if not name or name.startswith("/") or "\\" in name or ":" in name.split("/")[0]:
        return False
    parts = name.split("/")
    return all(part not in ("", ".", "..") for part in parts)


def _is_finder_file(name: str) -> bool:
    """Finder's .DS_Store and ._* files: older backups carried them; restore leaves them out."""
    base = name.rstrip("/").rsplit("/", 1)[-1]
    return base == ".DS_Store" or base.startswith("._")


def _read_manifest(archive: zipfile.ZipFile) -> dict[str, Any]:
    try:
        manifest = json.loads(archive.read("manifest.json"))
    except KeyError as exc:
        raise RestoreError("The archive has no manifest.json; it is not a Job Tracker backup.") from exc
    except (ValueError, UnicodeDecodeError) as exc:
        raise RestoreError("The backup manifest is not valid JSON.") from exc
    if not isinstance(manifest, dict) or manifest.get("format_version") != 2:
        raise RestoreError("Only format version 2 backups (created by this web app) can be restored.")
    database = manifest.get("database")
    files = manifest.get("files")
    if not isinstance(database, dict) or database.get("path") != "database.sqlite" or not isinstance(database.get("sha256"), str) or not isinstance(database.get("size"), int):
        raise RestoreError("The backup manifest does not describe the database.")
    if not isinstance(files, list):
        raise RestoreError("The backup manifest does not list the uploaded files.")
    seen: set[str] = set()
    for item in files:
        if not isinstance(item, dict) or not isinstance(item.get("path"), str) or not isinstance(item.get("sha256"), str) or not isinstance(item.get("size"), int):
            raise RestoreError("The backup manifest has an invalid file entry.")
        if not _safe_relative_path(item["path"]):
            raise RestoreError(f"Unsafe path in the backup manifest: {item['path']}")
        if item["path"] in seen:
            raise RestoreError(f"Duplicate path in the backup manifest: {item['path']}")
        seen.add(item["path"])
    manifest["files"] = [item for item in files if not _is_finder_file(item["path"])]
    missing = manifest.setdefault("missing", [])
    if not isinstance(missing, list) or not all(isinstance(path, str) for path in missing):
        raise RestoreError("The backup manifest has an invalid list of missing screenshots.")
    return manifest


def _check_entries(archive: zipfile.ZipFile, manifest: dict[str, Any]) -> None:
    expected = {"manifest.json", "database.sqlite", *(f"uploads/{item['path']}" for item in manifest["files"])}
    names: set[str] = set()
    for info in archive.infolist():
        name = info.filename
        if name in names:
            raise RestoreError(f"Duplicate entry in the archive: {name}")
        names.add(name)
        if stat.S_ISLNK(info.external_attr >> 16):
            raise RestoreError(f"The archive contains a symbolic link: {name}")
        if not _safe_relative_path(name.rstrip("/") if info.is_dir() else name):
            raise RestoreError(f"Unsafe path in the archive: {name}")
        if info.is_dir() or _is_finder_file(name):
            # Finder files are never extracted, so never served.
            continue
        if name not in expected:
            raise RestoreError(f"Unexpected file in the archive: {name}")
    missing = sorted(expected - names)
    if missing:
        raise RestoreError(f"The archive is missing {', '.join(missing[:5])}.")
    entries = [info for info in archive.infolist() if not info.is_dir() and not _is_finder_file(info.filename)]
    if sum(info.file_size for info in entries) > MAX_RESTORE_BYTES:
        raise RestoreError(f"The backup unpacks to more than {MAX_RESTORE_BYTES // (1024 ** 3)} GB.")
    for info in entries:
        if info.file_size > 1024 * 1024 and info.file_size > MAX_RESTORE_RATIO * max(info.compress_size, 1):
            raise RestoreError(f"{info.filename} is compressed suspiciously well; refusing to unpack it.")


def _extract_verified(archive: zipfile.ZipFile, name: str, destination: Path, sha256: str, size: int) -> None:
    info = archive.getinfo(name)
    if info.file_size != size:
        raise RestoreError(f"{name} does not match the size in the manifest.")
    destination.parent.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256()
    written = 0
    with archive.open(info) as source, destination.open("xb") as target:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            written += len(chunk)
            if written > size:
                raise RestoreError(f"{name} is larger than the manifest says.")
            digest.update(chunk)
            target.write(chunk)
    if digest.hexdigest() != sha256:
        raise RestoreError(f"{name} does not match its checksum; the backup is damaged or was changed.")


def _check_staged_database(path: Path, upload_root: Path, recorded_missing: set[str]) -> int:
    try:
        with closing(sqlite3.connect(path)) as conn:
            conn.row_factory = sqlite3.Row
            if conn.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                raise RestoreError("The backup database failed SQLite's integrity check.")
            tables = {row[0] for row in conn.execute("select name from sqlite_master where type = 'table'")}
            if not {"applications", "application_events", "application_images"} <= tables:
                raise RestoreError("The backup database is not a Job Tracker database.")
            try:
                prepare_schema(conn)
            except RuntimeError as exc:
                raise RestoreError(f"The backup database cannot be used: {exc}") from exc
            stored_paths = [row[0] for row in conn.execute("select stored_path from application_images")]
            unsafe = [stored for stored in stored_paths if not isinstance(stored, str) or not _safe_relative_path(stored)]
            if unsafe:
                raise RestoreError(f"The backup has screenshot paths outside the uploads folder: {', '.join(map(str, unsafe[:5]))}")
            # Screenshots the backup recorded as already missing when it was made are allowed.
            missing = [stored for stored in stored_paths if stored not in recorded_missing and not (upload_root / stored).is_file()]
            if missing:
                raise RestoreError(f"The backup is missing referenced screenshots: {', '.join(missing[:5])}")
            return int(conn.execute("select count(*) from applications").fetchone()[0])
    except sqlite3.DatabaseError as exc:
        raise RestoreError(f"The backup database cannot be opened: {exc}") from exc


def _move(source: Path, destination: Path) -> None:
    """Rename, or copy then remove when source and destination are on different mounts."""
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Restore target already exists: {destination}")
    try:
        os.rename(source, destination)
        return
    except OSError as exc:
        if exc.errno != errno.EXDEV:
            raise
    if source.is_dir() and not source.is_symlink():
        shutil.copytree(source, destination, symlinks=True)
        shutil.rmtree(source)
    else:
        temporary = destination.with_name(f".{destination.name}.{uuid4().hex}.tmp")
        shutil.copy2(source, temporary, follow_symlinks=False)
        os.replace(temporary, destination)
        source.unlink()


def _previous_store_folder() -> Path:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    folder = BACKUPS_DIR / f"previous-{stamp}"
    if folder.exists():
        folder = BACKUPS_DIR / f"previous-{stamp}-{uuid4().hex[:8]}"
    return folder


def _swap_store(staged_database: Path, staged_uploads: Path) -> Path | None:
    """Move the live store into previous-<stamp>/ and the staged copy into place.

    Uploads go first and the database last, so the database is missing from
    its live path only between its two moves. The previous store is never
    deleted. If any move fails, completed moves are reversed; if a reversal
    fails too, RestoreError says so and names the previous-<stamp> folder.
    """
    live_database = Path(database_path())
    previous = _previous_store_folder()
    moves: list[tuple[Path, Path]] = []
    if UPLOADS_DIR.exists():
        for child in sorted(UPLOADS_DIR.iterdir()):
            moves.append((child, previous / "uploads" / child.name))
    if staged_uploads.exists():
        for child in sorted(staged_uploads.iterdir()):
            moves.append((child, UPLOADS_DIR / child.name))
    for suffix in ("", "-wal", "-shm"):
        live = Path(str(live_database) + suffix)
        if live.exists():
            moves.append((live, previous / live.name))
    moves.append((staged_database, live_database))
    moved_aside = any(destination.is_relative_to(previous) for _, destination in moves)
    done: list[tuple[Path, Path]] = []
    try:
        for source, destination in moves:
            _move(source, destination)
            done.append((source, destination))
        UPLOADS_DIR.mkdir(parents=True, exist_ok=True)
    except Exception as exc:
        failures = []
        for source, destination in reversed(done):
            try:
                _move(destination, source)
            except OSError as rollback_exc:
                failures.append(f"{destination} -> {source}: {rollback_exc}")
        if failures:
            raise RestoreError(
                f"Restore failed ({exc}) and could not be fully undone, so the store may be partially swapped. "
                f"The previous data is in {previous}. Stop the app and move the files back by hand. "
                f"Failed moves: {'; '.join(failures)}"
            ) from exc
        raise
    return previous if moved_aside else None


def restore_backup(zip_path: str | Path | IO[bytes]) -> dict[str, Any]:
    """Verify a /backup.zip archive and replace the live database and uploads with it.

    Verification (manifest v2 checksums for the database and every upload,
    PRAGMA integrity_check, safe entry names, no symlinks) happens on a staged
    copy under BACKUPS_DIR before the live store is touched. The live store is
    moved to BACKUPS_DIR/previous-<UTC stamp>/; only the oldest such folders
    beyond BACKUP_RETENTION are removed later (prune_backups).
    """
    BACKUPS_DIR.mkdir(parents=True, exist_ok=True)
    staging = BACKUPS_DIR / f".restore-{uuid4().hex}"
    staging.mkdir()
    try:
        try:
            archive = zipfile.ZipFile(zip_path)
        except (zipfile.BadZipFile, OSError) as exc:
            raise RestoreError("The file is not a ZIP archive.") from exc
        with archive:
            manifest = _read_manifest(archive)
            _check_entries(archive, manifest)
            staged_database = staging / "database.sqlite"
            staged_uploads = staging / "uploads"
            _extract_verified(archive, "database.sqlite", staged_database, manifest["database"]["sha256"], manifest["database"]["size"])
            for item in manifest["files"]:
                staged_file = staged_uploads / item["path"]
                _extract_verified(archive, f"uploads/{item['path']}", staged_file, item["sha256"], item["size"])
                # Uploads are served from the app's origin, so only screenshots
                # may come back: an HTML or SVG file would be stored XSS.
                with staged_file.open("rb") as stream:
                    content_type = detect_image_type(stream.read(16))
                if content_type is None or not item["path"].lower().endswith(IMAGE_TYPES[content_type]):
                    raise RestoreError(f"{item['path']} is not a PNG, JPEG, GIF or WebP screenshot.")
        applications = _check_staged_database(staged_database, staged_uploads, set(manifest["missing"]))
        for leftover in ("-wal", "-shm"):
            Path(str(staged_database) + leftover).unlink(missing_ok=True)
        with store_swap():
            live_database = Path(database_path())
            if live_database.exists():
                # Fold the write-ahead log into the database file so the copy
                # kept in previous-<stamp>/ is complete on its own.
                with closing(sqlite3.connect(live_database)) as conn:
                    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            previous = _swap_store(staged_database, staged_uploads)
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    prune_backups(keep=previous)
    return {
        "applications": applications,
        "files": len(manifest["files"]),
        "previous": str(previous) if previous else None,
    }
