# Building, installing and rolling back

## Build and install

Run these from the `macos/` folder of the repository.

```sh
swift test                      # all tests must pass
Packaging/build-app.sh          # universal (arm64 + x86_64) app at .build/JobHunter.app
```

Before installing over an existing copy, make a backup in the app (Import / Export → **Create Backup…**) and
quit JobHunter from its menu bar item. Then:

```sh
codesign -dv --verbose=2 /Applications/JobHunter.app 2>&1 | grep Authority   # the installed app's signer
ditto -c -k --keepParent /Applications/JobHunter.app ~/Desktop/JobHunter-previous.zip   # for rollback
rm -rf /Applications/JobHunter.app
ditto .build/JobHunter.app /Applications/JobHunter.app
codesign --verify --strict /Applications/JobHunter.app
rm -rf .build/JobHunter.app     # so macOS knows only one JobHunter
```

Remove the old app before copying: `cp -R` over an existing bundle merges the two. Install only a build whose
last `build-app.sh` lines name the same "Apple Development" signer as the installed app. An ad-hoc build, or
one from another certificate, makes Safari switch the extension off and resets the Screen Recording,
Automation and notification permissions.

**Rollback:** quit JobHunter, `rm -rf /Applications/JobHunter.app`, then
`ditto -x -k ~/Desktop/JobHunter-previous.zip /Applications/`. The data folder needs nothing as long as the new
version did not change the database schema (its release notes say so when it does).

`JOBHUNTER_ARCHS=arm64 Packaging/build-app.sh` builds for one architecture. The script signs with your first
"Apple Development" certificate (a free Apple ID is enough), or `JOBHUNTER_SIGN_IDENTITY` if set, and falls
back to an ad-hoc signature. The app is for this Mac only, so it is not notarised. macOS 14 or later is required.

Launch JobHunter from Finder or Spotlight. Closing its window leaves it running in the menu bar only, out of
the Dock and ⌘Tab; **Open JobHunter** in the menu bar item, ⌘⇧J, or launching it again brings the window back.
Settings → Menu bar hides the item, and then the app keeps its Dock icon when the window is closed.

## Where the data lives

`~/Library/Application Support/JobHunter/` holds `Data/` (the database), `Attachments/`, `Backups/`,
`Staging/`, `MigrationReports/`, `autosave-token` (the key that lets browser captures save without review) and
`browser-stats.json` (the counts the browser popup shows). Reinstalling the app touches none of it. Setting the environment variable `JOBHUNTER_HOME` to another folder
redirects all of it, which is how tests and experiments avoid touching real data.

If the database file is missing, empty or cut short (under 512 bytes) in a folder JobHunter has used before
(screenshots, backups, a `Data/` or `Staging/` folder, migration reports, browser statistics or the autosave key
are there), the app stops with an explanation instead
of creating an empty database. It also stops if a data folder you chose is not there, for example on a drive that
is not connected; neither a browser capture nor **Show in Finder** creates the missing folder. That screen can restore a backup, point JobHunter at another data folder (for example one
restored from Time Machine) or go back to the default; Settings → Your data can switch folders too, but offers a new store only in a folder that has not been used,
and warns once about a folder under iCloud Drive or another cloud service. Switching only changes which folder is
opened; nothing is moved or deleted. The choice is stored in the `com.jobhunter.shared` preferences, which the
browser helper also reads.

## After a crash or power loss

On launch the app repairs what an interrupted session can leave behind, and says what it did:

- A restore or import that stopped part-way is undone, using a journal written before the first file moves.
  If it had actually finished, it is kept.
- Backup folders are written as `…-incomplete` and renamed only after verification. Leftover incomplete
  folders in `Backups/` are removed; finished backups are never touched.
- Leftover `Staging/restore-*` copies are removed. `previous-*` and `legacy-*` folders are kept.
- If an interrupted restore or import cannot be fully undone, the app does not open the store (it would
  otherwise create an empty one). It says so and names the journal in `Staging/swap-journal.json` that lists
  where each item went; put them back by hand, then reopen JobHunter.
- Screenshot files the app saved but never recorded are moved to `Staging/quarantine-<time>/`. Original
  uploads from the Docker app are recognised by their file names and left in place.

## Bringing over the original (Docker) data

Offered once on first launch, and in Settings → **Import Original Data…** while the app holds no
applications; Settings hides it once there is data. Choose `db/job_tracker.db`; the `uploads/` folder next to
`db/` is found automatically.

- The original is only read. Its files are copied into `Staging/`, and the app proves afterwards that the
  original did not change. Stop the Docker app first so the copy is a single consistent moment.
- The copy is upgraded to the native schema and compared with the original table by table and column by
  column. Any difference aborts the import and leaves your current data alone.
- Every screenshot file is copied and checked by checksum. Files that no row mentions are kept and listed.
- A report is saved to `MigrationReports/legacy-migration-<time>.json`.
- If the app already held data, it is moved to `Staging/previous-<time>/`, never deleted. To undo an import,
  quit the app, move `Data/` and `Attachments/` aside, then move `previous-<time>/job-hunter.sqlite` (with any
  `-wal` and `-shm` beside it) into a new `Data/` folder and `previous-<time>/Attachments/` back to
  `Attachments/`.
- `Staging/legacy-<time>/` keeps the snapshot of the original that was imported, as evidence. A failed
  import keeps only that snapshot.

The original Docker app and its data are not modified, so it remains available as the fallback.

## Backups and restore

Import / Export → **Create Backup…** writes `JobHunter-Backup-<time>-<id>/` containing a consistent database
snapshot (including changes not yet merged from the write-ahead log), all screenshots, and a manifest of
SHA-256 checksums. The backup is verified after it is written, and an unverifiable backup is deleted.

**Restore Backup…** closes the database, verifies the backup, stages it, checks that it opens, and only then
swaps it in. The store it replaces is moved to `Staging/previous-<time>/`; undo it the same way as an import
(above). A reviewed import also makes a verified backup first. Backup and restore both list any screenshots
the data refers to whose files are missing; they do not refuse because of them.

## Release checklist

1. `swift test` passes. The real-data migration test runs only with
   `JOBHUNTER_LEGACY_DB=~/Codes/_maintained/job-hunter/db/job_tracker.db swift test` (it reads that
   database and never changes it); otherwise it is skipped.
2. `Packaging/build-app.sh`, copy to `/Applications`, launch from Spotlight.
3. Close the window: JobHunter leaves the Dock and ⌘Tab but stays in the menu bar. Reopen it from the menu
   bar and by launching it again; the Dock icon comes back. Quit with the window closed and launch again:
   ⌘⇧J and the menu bar's **Open JobHunter** work before the window has been shown.
4. Create, edit (with salary), deactivate and reactivate an application; the activity list updates each time.
5. Quick Add from the menu bar, from ⌘⇧N, from ⌘⇧J in another app, and from
   `open "jobhunter://quick-add?company=Acme&role=Dev&url=https%3A%2F%2Flinkedin.com%2Fjobs%2F1"`.
6. Capture a screenshot in Quick Add and save; the screenshot shows in the application's detail. Without
   Screen Recording permission, Quick Add says so and links to the setting. Drag an
   image file from Finder onto an application's details, and onto the Quick Add form.
7. Start editing an application, then click another one, another sidebar section, and ⌘Q; each asks first.
   ⌘Q also asks with input typed into Quick Add or New Application, or with browser captures waiting. Press
   Return twice quickly on **Save Anyway**: one application is saved. Save an edit after changing the same
   application elsewhere: the form offers **Reload**.
8. Create a backup, restore it, add an application, quit and relaunch; the restored data and the new
   application are both there.
9. Import a CSV twice; the second review shows every row as unchanged.
10. Settings → Install Browser Helper, load the extension, and send a job from the browser. The popup shows
    the active and weekly counts.
11. Safari → Settings → Extensions → turn on JobHunter Quick Add, then send a job from Safari. Quit and reopen
    Safari; the extension is still on.
12. Send a job from the popup with **Save straight away** on: it is saved without a form and a "Saved …"
    notification appears; clicking it opens the application. Send the same job again: Quick Add opens with
    the duplicate warning. Turn the option off: Quick Add opens for review.
13. New Application: add two screenshots with the picker and one by dropping a file, remove one, save; both
    remaining screenshots show in the detail. Save the same company and role again: the duplicate warning
    appears and **Save Anyway** saves it.
14. Quick Add → **Use Active Tab** with Safari and with Chrome in front: macOS asks for Automation permission
    once per browser, then the URL, role and company fill in. Deny it once and check the message and the
    Automation settings button. Only the built app gets the prompt; a `swift run` binary is refused silently.
15. The menu bar item shows "N Applied" and, in its menu, the active, weekly and interviewing counts; they
    change after a save. Settings → Menu bar → turn counts off: only the icon remains.
16. Applications: try each sort, and Active / Inactive / All. Quit and relaunch: the search, filters, sort and
    visibility are as you left them. Click a dashboard "Recently updated" row: it opens in Applications, even
    when the current filters hide it.
17. Start editing an application, then type in search so its row disappears: the detail and the edits stay
    until you save or cancel.
18. With Quick Add open and typed into, send a job from the browser that needs review: the open form is kept,
    and the new one opens when you close it.
19. `open "jobhunter://quick-add?company=Acme&role=Dev&autosave=1"` from Terminal: Quick Add opens with
    "did not come from the JobHunter browser helper"; nothing is saved.
20. Settings → the weekly target shows the stored value at once, and the stepper is greyed out until it does.

## Not verified automatically

The test suite covers storage, import, backup, migration, the browser helper and view-independent app logic.
It does not drive the windows. On 2026-10-27, items 3 to 9 were run by driving a build of the app against a
copy of the legacy data: real file panels, Finder drag and drop, `screencapture`, ⌘⇧J from Finder, the
discard and quit prompts, and the startup error screen switching to another data folder. Items 10 to 20 need
a person: a real browser, Automation and notification permission prompts, the menu bar, and views the tests
do not drive. Closing the
window while editing does not ask, but the edit is still there when the window is reopened.
