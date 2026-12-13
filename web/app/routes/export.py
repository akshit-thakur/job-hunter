import shutil
import sqlite3
import tempfile
from pathlib import Path
from urllib.parse import urlencode

from fastapi import APIRouter, Request
from fastapi.responses import FileResponse, HTMLResponse, RedirectResponse, Response
from starlette.background import BackgroundTask
from starlette.datastructures import UploadFile

import app.backup as backup_module
from app.config import backup_retention
from app.backup import RestoreError, create_backup, restore_backup
from app.csv_export import applications_csv
from app.queries import ist_today
from app.web import templates


router = APIRouter()


@router.get("/export.csv")
def export_csv():
    filename = f"job_applications_{ist_today().strftime('%Y%m%d')}.csv"
    return Response(
        content=applications_csv(),
        media_type="text/csv",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@router.get("/backup.zip")
def backup(request: Request):
    # The download is built in its own folder and removed once sent, so
    # backups the user downloads do not pile up in BACKUPS_DIR.
    download_dir = None
    try:
        backup_module.BACKUPS_DIR.mkdir(parents=True, exist_ok=True)
        download_dir = Path(tempfile.mkdtemp(prefix=".download-", dir=backup_module.BACKUPS_DIR))
        path = create_backup(download_dir)
    except (RuntimeError, OSError, sqlite3.Error) as exc:
        if download_dir:
            shutil.rmtree(download_dir, ignore_errors=True)
        return templates.TemplateResponse(
            request, "error.html",
            {"title": "Backup failed", "message": f"The backup could not be made: {exc}"},
            status_code=400,
        )
    return FileResponse(
        path, media_type="application/zip", filename=path.name,
        background=BackgroundTask(shutil.rmtree, download_dir, ignore_errors=True),
    )


@router.get("/backup/restore", response_class=HTMLResponse)
def restore_form(request: Request):
    return templates.TemplateResponse(request, "restore.html", {"errors": [], "retention": backup_retention()})


@router.post("/backup/restore")
async def restore_route(request: Request):
    form = await request.form()
    upload = form.get("file")
    errors = []
    if not isinstance(upload, UploadFile) or not upload.filename:
        errors.append("Choose a backup ZIP file created by Complete Backup.")
    if not form.get("confirm"):
        errors.append("Tick the confirmation box to replace the current data.")
    if not errors:
        try:
            result = restore_backup(upload.file)
        except RestoreError as exc:
            errors.append(str(exc))
        except OSError as exc:
            errors.append(f"Restore failed and the current data was left in place: {exc}")
    if errors:
        return templates.TemplateResponse(request, "restore.html", {"errors": errors, "retention": backup_retention()}, status_code=400)
    params = {"restored": result["applications"]}
    if result["previous"]:
        params["previous"] = result["previous"].rsplit("/", 1)[-1]
    return RedirectResponse(url="/?" + urlencode(params), status_code=303)
