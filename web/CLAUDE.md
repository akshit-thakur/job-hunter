# CLAUDE.md

Guidance for Claude Code working in `web/` of job-hunter.

## What this is
A local-only, single-user job application tracker: FastAPI + Jinja2 + SQLite + Uvicorn, Bootstrap from a CDN. Bound to `127.0.0.1`, no authentication, no multi-user support. Do not add either.

It is the web counterpart of the macOS app in `../macos/` and aims for the same features. The two apps share no code and no data store. CSV export plus the reviewed import is the bridge. Keep the app-written event types (`created`, `status_changed`, `deactivated`, `reactivated`, `image_added`, `image_deactivated`, `image_reactivated`; never offered for manual entry), the display labels ("HR Screen", "LinkedIn", otherwise capitalised words) and the sort labels identical to the macOS app.

## Run
```bash
./start.sh                      # creates .venv, installs app/requirements.txt (runtime), serves 127.0.0.1:9000
PORT=8080 ./start.sh            # start.sh reads PORT/HOST from the shell, never .env
docker compose up -d --build    # ./db, ./uploads, ./backups bind mounts
```

## Test
```bash
.venv/bin/pip install -r app/requirements-dev.txt   # once: pytest and httpx on top of the runtime pins
PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 .venv/bin/python -m pytest -q tests/
```
Run this before considering any change complete. Tests use disposable paths from `tests/conftest.py`.

## Layout
- `app/main.py`: app factory, router registration, `/health`, the Host / Sec-Fetch-Site guard and `nosniff` on `/uploads`
- `app/config.py`: `.env` loading, `IST`, `project_path` (relative paths are relative to `web/`), `UPLOADS_DIR`, `BACKUPS_DIR`, `ALLOWED_HOSTS`, `BACKUP_RETENTION`, `WEEKLY_TARGET` default
- `app/db.py`: SQLite connection (`DATABASE_PATH`, default `db/job_tracker.db` under `web/`); connections refuse to open while a restore swap outlives its wait
- `app/migrations.py`: numbered migrations applied at startup (latest adds `applications.revision`)
- `app/models.py`: statuses, sources, work modes, manual and app-written event types, `display_label`, image type sniffing, `APPLICATION_FIELDS`
- `app/queries.py`: all SQL, `ist_today()` (use it, never `date.today()`), `normalize_application_form`, source inference, JSON-to-CSV import mapping, import preview/commit, dashboard, weekly target
- `app/backup.py`: complete backup ZIP, verified restore with store swap (uploads first, database last), retention pruning
- `app/csv_export.py`: CSV serialisation
- `app/routes/`: `dashboard`, `applications` (CRUD, images, events, import, bulk edit, duplicate), `export` (CSV, backup, restore), `settings`, `api` (JSON for scripts)
- `templates/`, `static/`: Jinja2 views, CSS and `app.js` (filter persistence, shortcuts)
- `tests/`: pytest suite; `scripts/smoke_test.sh`: check against a running instance

## Domain
- Fields: id, company, role_title, location, work_mode, source, jd_url, salary_min, salary_max, status, job_description, applied_date, notes, created_at, updated_at, inactive_at, revision.
- Statuses: saved, applied, hr_screen, tech_round, final_round, offer, rejected, withdrawn, closed.
- Nothing is deleted from the UI. Applications and images get `inactive_at`.
- A status change to anything but `saved` fills a blank `applied_date` with IST today (edit, quick status, activity buttons, bulk); it never replaces a date, and import commits are applied as previewed.
- Screenshot changes bump `updated_at` but not `revision`.
- Import rules match the macOS app's: display labels and commas in salaries are accepted, an `id` of `0` is no id, `inactive_at` is checked on every row and must be a date or a timestamp with a time zone, an imported inactive row gets a `deactivated` event, and a status change past Saved proposes today's applied date tied to it (`depends_on`). Deliberate differences are listed in the root README.
- `init_db()` refuses to start with a missing or empty database beside used uploads/backups folders, or with nested data folders (`check_data_paths()` in `app/db.py`). Backups contain only screenshots the database refers to; restore leaves out `.DS_Store` and `._*`.
- Every write to an application row's fields bumps `revision`. Edits check it: a stale edit gets a 409 and is not saved. Bulk updates do not check it (the last write wins) and leave rows that already have the chosen values untouched.

## Constraints
A temporary personal tool: prefer the smallest change that works. Do not add:
- React, TypeScript or any frontend build tool
- A non-SQLite database
- Authentication or multi-user support
- AI features, LLM calls or job scraping
- Background workers, email notifications, or hosted/TLS/reverse-proxy tooling
- A browser extension (the extension lives in `../macos/` and talks to the native app only)
