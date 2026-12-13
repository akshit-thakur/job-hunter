# job-hunter

A personal job application tracker in two independent apps with the same features:

| Folder | What | Stack |
|---|---|---|
| [`macos/`](macos/) | Native Mac app with a menu bar item, Quick Add (⌘⇧J), a browser extension via a native messaging host, and a Safari extension | Swift 6, SwiftUI, system SQLite, macOS 14+ |
| [`web/`](web/) | Local website, run in Docker or with `./start.sh`, bound to `127.0.0.1` | FastAPI, Jinja2, SQLite, Python 3.12 |

The two apps share no code and no data store. Each has its own database, screenshots and backups.

## macOS app

```bash
cd macos
swift test                    # unit tests
Packaging/build-app.sh        # builds .build/JobHunter.app (with the Safari extension)
```

Data lives in `~/Library/Application Support/JobHunter/`. Releasing, signing, the manual checklist and the browser setup are in [macos/RELEASE.md](macos/RELEASE.md) and [macos/BrowserIntegration/README.md](macos/BrowserIntegration/README.md).

## Web app

```bash
cd web
./start.sh                                        # http://localhost:9000
docker compose up -d --build                      # same, in Docker (./db, ./uploads, ./backups)
PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 .venv/bin/python -m pytest -q tests/
```

Details are in [web/README.md](web/README.md).

## Moving data between the two

Backups are app-specific and not interchangeable. CSV is the bridge:

1. Export CSV from one app (macOS: **Import / Export → Export CSV…** in the sidebar; web: **Export CSV** in the navigation).
2. **Delete the `id` column** when importing into the other app for the first time. Ids are local to each store, and both importers refuse an id that does not exist there.
3. Import it in the other app and check the review. Rows are matched on company + role. Inactive rows stay inactive. Unchanged rows are left alone. Two rows with the same company and role in one file are refused, so merge those by hand.

Screenshots and the activity timeline do not travel through CSV. A status, source or work mode the app does not recognise (old data only) is exported as stored, and the other app's review flags that row rather than guessing.

## Behaviour both apps share

- Moving an application's status past **Saved** fills a blank applied date with today, so it counts toward the weekly target. An existing date is never changed.
- Creating an application with the same company and role as an active one asks first.
- Nothing is deleted from the UI: applications and screenshots are marked inactive and can be reactivated.
- "Today" is India time (`Asia/Kolkata`) in both, for the applied date and the dashboard week.
- Logging **Rejected**, **Withdrawn** or **Offer received** also sets the status; a typed note is kept as a note.
- Adding, deactivating or reactivating a screenshot counts as an update of the application. A bulk edit leaves
  untouched the rows that already hold the chosen values.
- An import that moves a status past Saved fills a blank applied date too, and the review shows that date as
  part of the status change.
- Both importers read the same files the same way: display labels such as `HR Screen` or `LinkedIn`, commas in a
  salary, an `id` of `0` (treated as no id), an `inactive_at` date or a timestamp with a time zone, spaces around
  company and role. An imported inactive row is inactive from its `inactive_at` time, with that in its history.

## Where the two apps differ on purpose

- **A CSV with two columns for one field** (for example `url` and `jd_url`): the Mac reads the first of them,
  the website the last non-blank one.
- **A source of `other` in an imported file:** the Mac keeps it; the website reads it as unset and, when the row
  has a job URL, proposes the source that URL implies (usually Company Site), marked as inferred in the review.
- **Backups:** the Mac never deletes a backup or a `previous-*` folder; the website keeps the newest
  `BACKUP_RETENTION` (default 10) of each.
- **After a crash:** the Mac keeps a journal of every file a restore or import moves and undoes an unfinished
  one on the next launch; the website undoes a failed move at once and otherwise names the `previous-*` folder.
- **The activity form:** the activity types are listed in a different order, and only the website has quick
  activity buttons and Previous / Next between applications.
- Out of scope for the website: the menu bar, the global shortcut, screen capture, the browser extension,
  switching data folders and the legacy migration.

## Which copy of the website has these fixes

A running copy of the website has a fix only once it is rebuilt from this repository
(`cd web && docker compose up -d --build`, or restart `./start.sh`). The original Docker app is kept separately and
nothing in this repository changes it.

## License

MIT, for the whole repository. See [LICENSE](LICENSE).
