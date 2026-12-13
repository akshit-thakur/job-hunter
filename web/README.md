# Job Hunter (web)

The web half of `job-hunter`: a self-hosted, single-user job application tracker built with FastAPI, Jinja2, SQLite, Bootstrap CDN and Uvicorn. It runs locally, bound to `127.0.0.1`, with no login and no multi-user support. It has its own data and does not share a store with the macOS app in `../macos/`; move data between the two with CSV export and the reviewed import.

## Features

- Applications with company, role, location, work mode, source, job posting URL, salary range (currency-agnostic), status, job description, applied date and notes.
- Statuses: Saved, Applied, HR Screen, Tech Round, Final Round, Offer, Rejected, Withdrawn, Closed (stored as `saved`, `applied`, `hr_screen`, …). Statuses, sources and work modes use the same display names as the macOS app.
- Dashboard: Submitted This Week, Remaining This Week, Total Applications, Active Applications, Applied, Interviewing, Rejected Applications and Closed Applications tiles; an "N of T applications this week" progress bar (Monday to Sunday, IST); breakdowns by status, work mode, source and location (paged, five per page); and "Last 10 Applications": the ten most recently updated active applications whose status is not offer, rejected, withdrawn or closed. Counts leave out inactive and freelance applications; breakdowns also leave out unknown values.
- Applications list: search, status/source/work-mode filters, visibility (active, inactive, all), six sorts with the macOS app's names (Applied date, then status (the default); Recently updated; Applied date; Company; Location; Status), removable filter chips, and bulk edit. Filters are remembered in the browser's localStorage. **View** opens an application's page; **Posting** (shown when the job URL is http or https) opens the job posting.
- New and edit forms with several screenshots at once (up to 20 per save, 10 MB each). Creating an application with the same company and role as an active one asks for confirmation first. When the form comes back with a duplicate warning or an error, the screenshots you chose are kept ("N screenshots kept") and saved with the next submit. **Duplicate** opens an unsaved copy in the New form.
- Detail page with a quick status control (it returns to the same page), screenshots, activity buttons, a form for the 10 manual activity types and the timeline. The read-only `/view` page has no edit controls. Edits carry a revision number; saving over a newer version is refused with a message instead of overwriting it.
- A status change to anything but Saved (edit form, quick status, activity buttons, bulk edit, import) fills a blank applied date with today's IST date, as the macOS app does. An applied date that is already set is never changed. Imports apply exactly what the preview showed.
- Mark inactive / reactivate for applications and screenshots. Nothing is deleted. The timeline records the app-written events `created`, `status_changed`, `deactivated`, `reactivated`, `image_added`, `image_deactivated` and `image_reactivated`, using the same vocabulary as the macOS app; these are never offered as manual activities.
- CSV export, reviewed CSV/JSON import, complete backup and verified restore.
- Settings page for the weekly target.

"Today" (form defaults, captured applications, the dashboard week, `/stats`, the CSV file name) is always the IST date, whatever the host clock says. The compose file also sets `TZ=Asia/Kolkata` for the container.

> **Note:** the UI loads Bootstrap CSS from a CDN ([base.html](templates/base.html)), checked against a pinned `integrity` hash, so styling needs internet access on first load. Everything else works offline.

## Run

Requires Python 3.12. `./start.sh` creates the virtualenv on first run, installs the runtime dependencies and starts the app on http://localhost:9000:

```bash
./start.sh
PORT=8080 ./start.sh   # another port
```

`start.sh` reads `PORT` and `HOST` from the shell only; a `PORT` in `.env` does not change its port. `python -m app.main` reads `PORT` and `HOST` from the shell or `.env`.

## Run with Docker

```bash
docker compose up -d --build
PORT=9100 docker compose -p personal-job-hunter-web up -d --build   # alongside another instance
```

The host port comes from `PORT` in the shell or in `.env` (compose substitutes it) and is bound to `127.0.0.1` only; inside the container the app always listens on 9000. Three bind mounts keep the data on the host across container recreation:

| Host | Container | Holds |
|---|---|---|
| `./db/` | `/data` | `job_tracker.db` |
| `./uploads/` | `/srv/app/uploads` | screenshots |
| `./backups/` | `/srv/app/backups` | import safety backups and the previous stores kept by restore |

The service uses `restart: unless-stopped`.

## Environment variables

All are optional. Copy `.env.example` to `.env` only to override something; values set in the shell win over `.env`. Relative paths are relative to `web/`, not to the directory you start the app from.

- `DATABASE_PATH`: defaults to `db/job_tracker.db`.
- `UPLOADS_DIR`: defaults to `uploads`.
- `BACKUPS_DIR`: defaults to `backups`.
- `BACKUP_RETENTION`: how many import safety backups and `previous-*` folders to keep (default 10, minimum 1).
- `WEEKLY_TARGET`: the default weekly target (1 or more, default 25). A value saved on the Settings page (1–1000, stored in the database) takes precedence.
- `ALLOWED_HOSTS`: comma-separated host names the app answers to (default `localhost,127.0.0.1,[::1]`).
- `HOST`, `PORT`: listen address and port (default `127.0.0.1:9000`); see Run for which entry point reads them from where.

## CSV export

**Export CSV** in the navigation, or `GET /export.csv`, downloads `job_applications_YYYYMMDD.csv` with 16 columns, newest update first. The export ignores the current list filters. Cells that start with a formula character are escaped.

## Import

**Applications → Import** accepts CSV (including this app's export and the macOS app's export) and JSON (one object or an array). Limits: 10 MB; a file over 10,000 rows is refused whole.

Nothing is written until you review the preview:

- An explicit `id` must exist and agree with company and role; an `id` of `0` counts as no id. Rows without an id match a unique `company + role_title`, ignoring case and surrounding spaces; ambiguous targets are flagged. Unmatched rows become creates. A second row for the same application, or for the same new company and role, is an error.
- Populated fields are kept unless you tick their replacement. Blank cells never clear stored values.
- A source inferred from the job URL is shown as a proposal. It depends on accepting the URL: declining the URL also declines the inferred source.
- A status change past Saved on an application with no applied date, from a file that gives none, also proposes today's IST date. It depends on the status change: declining the status also declines the date. Created rows are left as the file has them.
- Status, source and work mode may be written as stored (`hr_screen`) or as displayed (`HR Screen`, `LinkedIn`, `Company Site`). A source of `other` counts as unset, so one inferred from the URL is proposed instead (the macOS app keeps `other`). Salaries may contain commas (`1,200,000`).
- `applied_date` must be `YYYY-MM-DD`. `inactive_at` must be an ISO date or a timestamp with seconds and a time zone (`2026-09-01`, `2026-09-01T10:00:00+05:30` or `2026-09-01T10:00:00Z`) on every row; `2026-09-01T10:00:00`, `2026-09-01 10:00` or `false` make the row an error. It is kept on created rows, which get a `deactivated` event at that time, and ignored on updates.
- Rows can be skipped. Rows with errors are not imported and are counted separately from skips.
- Commit makes a complete backup first, applies everything in one transaction, and is idempotent per preview. A preview expires after 30 minutes and is refused if the data changed since. **Cancel** discards it. Imports never reactivate inactive records.

CSV columns (any letter case; unknown columns are ignored): `id`, `company`, `role_title` (also `role`, `title`), `location`, `work_mode` (also `mode`), `source`, `jd_url` (also `url`, `job_url`, `job_posting_url`), `salary_min`, `salary_max`, `status`, `job_description` (also `description`, `jd`), `applied_date`, `notes`, `inactive_at`. The export's `created_at` and `updated_at` are ignored.

JSON objects use the same field names first. LinkedIn scraper records also work: `title` is split into role and company when no `role_title`/`company` is given ("Role - Company", "Role at Company", …), `job_url` is the URL, `work_type` the work mode, status text such as "No longer accepting applications" is mapped to a status, and `job_id`, the original status text, `timestamp` and `scraped_at` are appended to the notes (after any `notes` the record has).

## Backup and restore

- **Complete Backup** (`GET /backup.zip`) downloads a ZIP with a consistent SQLite snapshot (`database.sqlite`), every screenshot the database refers to (other files in the uploads folder are left out), and a version 2 `manifest.json` with SHA-256 checksums and sizes. Inactive records and full history are included. A screenshot whose file is missing (or is a symlink) does not stop the backup; its path is listed under `missing` in the manifest. If the backup cannot be made, the page says why.
- **Restore Backup** (`/backup/restore`) takes such a ZIP. Before touching anything it checks, on a staged copy: every checksum and size, `PRAGMA integrity_check`, safe entry names, that every upload is a PNG, JPEG, GIF or WebP file (Finder's own `.DS_Store` and `._*` files, which older backups can list, are left out rather than refused), that screenshot paths stay inside the uploads folder, and that the archive unpacks to at most 2 GB. Then it moves the live uploads and database to `BACKUPS_DIR/previous-<UTC stamp>/` and puts the backup in their place, database last. Nothing is deleted. If a move fails, completed moves are undone; if undoing fails too, the error names the `previous-*` folder so you can put the files back by hand.
- Retention: `BACKUPS_DIR` keeps the newest `BACKUP_RETENTION` (default 10) import safety backups and the newest `BACKUP_RETENTION` `previous-*` folders; older ones are deleted when a new one is made. The folder a restore has just created is never deleted. A **Complete Backup** download is built in a temporary folder and removed once sent, so it leaves no copy behind.

Web and macOS backups are different formats and are not interchangeable.

## When the app refuses to start

Start-up stops, instead of creating an empty database, in two cases. Under Docker the message is in `docker compose logs`.

- **The database is missing or empty (under 512 bytes) but the uploads folder holds screenshots or the backups folder holds a `job-hunter-*.zip` or a `previous-*` folder.** This is not a first start: usually `DATABASE_PATH` is mistyped, a Docker volume is not mounted, or a restore was interrupted. Check the paths and mounts, or move the real database back (after an interrupted restore it is in the newest `previous-*` folder under `BACKUPS_DIR`). To start empty and restore a backup ZIP instead, move the uploads and backups folders aside first.
- **One of the uploads folder, the backups folder and the database's folder is inside another of uploads or backups.** Point `DATABASE_PATH`, `UPLOADS_DIR` and `BACKUPS_DIR` at three separate folders.

## Local-only requests

The app has no login, so it only answers requests meant for this machine:

- A request whose `Host` is not in `ALLOWED_HOSTS` gets a 400. This stops DNS rebinding (a web page whose domain resolves to 127.0.0.1 reading your data).
- A POST whose `Sec-Fetch-Site` header is present and is not `same-origin` or `none` gets a 403, so another website (or another app on a different localhost port) cannot submit forms such as restore. Without that header, a POST whose `Origin` names another host or port (or is `null`) gets a 403 too. curl and scripts send neither header and are allowed.
- Screenshots under `/uploads` are served with `X-Content-Type-Options: nosniff`.

## JSON API

There is no first-party client. These endpoints are kept for scripts:

- `GET /health` → `{"status": "ok", "database": "ok"}`
- `GET /stats` → `{ applied, interviewing, active, total, submitted_this_week, weekly_target }`
- `POST /applications`: JSON `{ company, role, url?, status?, notes?, job_description?, source?, work_mode?, location? }`. Status defaults to `applied`; the applied date is today (IST) unless the status is `saved`. Source is inferred from the URL when omitted or `other`.
- `POST /applications/capture`: multipart with `url` (required, http or https), `image` (required, a PNG, JPEG, GIF or WebP screenshot up to 10 MB), and optional `company`, `role`, `notes`, `source`, `work_mode`. Status is always `applied` with today's IST date; company and role default to "Needs review". It does not take `job_description` or `location`.

## Tests

`app/requirements.txt` holds the pinned runtime dependencies (what `start.sh` and the Docker image install); `app/requirements-dev.txt` adds pytest and httpx.

```bash
.venv/bin/pip install -r app/requirements-dev.txt   # once
PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 .venv/bin/python -m pytest -q tests/
BASE_URL=http://localhost:9000 ./scripts/smoke_test.sh   # against a running instance
```

## Data safety

- Deleting from the UI marks applications and screenshots inactive. They stay recoverable and can be reactivated.
- Inactivity on an application does not cascade to its screenshots.
- Keep a backup before large imports. The import commit makes one anyway.

## Scope

A local-first, temporary personal tool. It intentionally has no React, no non-SQLite database, no authentication, no scraping or AI features, no background workers and no hosted deployment.

## License

MIT. See [LICENSE](LICENSE).
