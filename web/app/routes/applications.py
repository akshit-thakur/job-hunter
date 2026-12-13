from dataclasses import dataclass
from pathlib import Path
from uuid import uuid4
import time
from urllib.parse import urlencode, urlsplit, quote, parse_qs
from contextlib import closing
import json

from fastapi import APIRouter, File, HTTPException, Request, UploadFile
from fastapi.responses import HTMLResponse, RedirectResponse

from app.backup import create_backup
from app.config import UPLOADS_DIR
from app.db import get_connection
from app.models import (
    APPLICATION_EVENT_TYPES,
    APPLICATION_FIELDS,
    IMAGE_TYPES,
    SOURCES,
    STATUSES,
    WORK_MODES,
    detect_image_type,
)
from app.queries import (
    ApplicationConflictError,
    create_application_event,
    create_application_with_conn,
    insert_application_image,
    commit_import_change_set,
    delete_application,
    reactivate_application,
    reactivate_application_image,
    delete_application_image,
    bulk_update_application_fields,
    duplicate_application_template,
    duplicate_last_url,
    find_duplicate_candidate,
    get_application,
    get_application_image,
    ist_today,
    json_import_to_csv,
    preview_applications_csv,
    latest_application,
    list_application_events,
    list_application_images,
    list_applications,
    normalize_application_form,
    update_application,
    update_application_with_conn,
)
from app.web import templates


router = APIRouter()
# token -> (rows, snapshots, return_to, created_at, rows with errors)
_IMPORT_PREVIEWS: dict[str, tuple[list[dict[str, object]], dict[str, dict[str, object]], str, float, int]] = {}
_IMPORT_COMPLETIONS: dict[str, tuple[str, dict[str, object], float]] = {}
IMPORT_PREVIEW_TTL = 30 * 60
MAX_IMPORT_PREVIEWS = 32


def _import_redirect(return_to: str, summary: dict) -> RedirectResponse:
    params = {
        "imported_created": summary.get("created", 0),
        "imported_updated": summary.get("updated", 0),
        "imported_skipped": summary.get("skipped", 0),
        "imported_errors": summary.get("errors", 0) if isinstance(summary.get("errors", 0), int) else 0,
    }
    if summary.get("not_applied"):
        params["imported_not_applied"] = len(summary["not_applied"])
    return RedirectResponse(url=return_to + ("&" if "?" in return_to else "?") + urlencode(params), status_code=303)


def _safe_return_url(value: str | None) -> str:
    if not value:
        return "/applications"
    if value == "/":
        # The dashboard's "Last 10 Applications" rows return to the dashboard.
        return "/"
    parsed = urlsplit(value)
    allowed = {"q", "status", "source", "work_mode", "sort", "visibility"}
    if parsed.scheme or parsed.netloc or parsed.path != "/applications" or parsed.fragment:
        return "/applications"
    query = parse_qs(parsed.query, keep_blank_values=True)
    if any(key not in allowed for key in query):
        return "/applications"
    return parsed.path + (("?" + urlencode([(key, item) for key, values in query.items() for item in values]) ) if query else "")

MAX_IMAGE_BYTES = 10 * 1024 * 1024
MAX_IMAGES_PER_REQUEST = 20
MAX_IMPORT_BYTES = 10 * 1024 * 1024


@dataclass(frozen=True)
class PreparedImage:
    original_filename: str
    content: bytes
    content_type: str
    extension: str

# Screenshots chosen on a New/Edit form that came back with an error or a
# duplicate warning: token -> (images, created_at). The re-rendered form
# carries the token so the next save still includes them.
_STAGED_IMAGES: dict[str, tuple[list[PreparedImage], float]] = {}
MAX_STAGED_IMAGE_SETS = 16


def _stage_images(images: list[PreparedImage]) -> dict | None:
    now = time.monotonic()
    for token in [key for key, (_, created_at) in _STAGED_IMAGES.items() if now - created_at > IMPORT_PREVIEW_TTL]:
        _STAGED_IMAGES.pop(token, None)
    if not images:
        return None
    while len(_STAGED_IMAGES) >= MAX_STAGED_IMAGE_SETS:
        _STAGED_IMAGES.pop(min(_STAGED_IMAGES, key=lambda key: _STAGED_IMAGES[key][1]), None)
    token = uuid4().hex
    _STAGED_IMAGES[token] = (images, now)
    return {"token": token, "names": [image.original_filename for image in images]}


def _take_staged_images(token: str) -> list[PreparedImage]:
    stored = _STAGED_IMAGES.pop(token, None)
    if not stored or time.monotonic() - stored[1] > IMPORT_PREVIEW_TTL:
        return []
    return stored[0]


FORM_FIELDS = tuple(
    field for field in APPLICATION_FIELDS if field not in ("id", "created_at", "updated_at", "inactive_at")
)


def form_context(
    application=None,
    errors=None,
    mode="new",
    duplicate_warning=None,
    duplicate_from=None,
    return_to="/applications",
    staged_images=None,
):
    latest = latest_application()
    return {
        "application": application or {},
        "errors": errors or [],
        "mode": mode,
        "images": list_application_images(application["id"]) if mode == "edit" and application else [],
        "statuses": STATUSES,
        "sources": SOURCES,
        "work_modes": WORK_MODES,
        "duplicate_warning": duplicate_warning,
        "duplicate_from": duplicate_from,
        "latest_application": latest,
        "duplicate_last_url": duplicate_last_url(),
        "today": ist_today().isoformat(),
        "return_to": _safe_return_url(return_to),
        "staged_images": staged_images,
    }


def list_context(**extra):
    return {
        "duplicate_last_url": duplicate_last_url(),
        "latest_application": latest_application(),
        **extra,
    }


def _new_application_defaults() -> dict:
    today = ist_today().isoformat()
    return {
        "status": "applied",
        "applied_date": today,
        "source": "other",
        "work_mode": "unknown",
    }


async def _prepare_application_images(images: list[UploadFile], *, kept: int = 0) -> list[PreparedImage]:
    """Read and check uploaded screenshots; kept counts ones already staged for this form."""
    prepared = []
    if not images:
        return prepared
    if len([image for image in images if image.filename]) + kept > MAX_IMAGES_PER_REQUEST:
        raise HTTPException(status_code=400, detail=f"Add at most {MAX_IMAGES_PER_REQUEST} screenshots at a time.")

    for image in images:
        if not image.filename:
            continue

        # Read one byte past the limit instead of the whole file.
        content = await image.read(MAX_IMAGE_BYTES + 1)
        if len(content) > MAX_IMAGE_BYTES:
            raise HTTPException(status_code=400, detail="Images must be 10 MB or smaller.")

        detected = _detect_image_type(content)
        if detected is None:
            raise HTTPException(status_code=400, detail="Upload valid PNG, JPG, GIF, or WebP images.")

        content_type, extension = detected
        prepared.append(
            PreparedImage(
                original_filename=image.filename,
                content=content,
                content_type=content_type,
                extension=extension,
            )
        )

    return prepared


def _detect_image_type(content: bytes) -> tuple[str, str] | None:
    content_type = detect_image_type(content)
    return (content_type, IMAGE_TYPES[content_type][0]) if content_type else None


def _publish_images(conn, application_id: int, images: list[PreparedImage], published: list[Path]) -> None:
    """Write each image file, then its row and image_added event on conn."""
    image_dir = UPLOADS_DIR / "application_images" / str(application_id)
    for image in images:
        stored_name = f"{uuid4().hex}{image.extension}"
        destination = image_dir / stored_name
        image_dir.mkdir(parents=True, exist_ok=True)
        with destination.open("xb") as stream:
            published.append(destination)
            stream.write(image.content)
        insert_application_image(
            conn,
            application_id,
            original_filename=image.original_filename,
            stored_path=(Path("application_images") / str(application_id) / stored_name).as_posix(),
            content_type=image.content_type,
            size_bytes=len(image.content),
        )


def _save_with_images(write, images: list[PreparedImage]) -> int:
    """Run write(conn) -> application_id and store images in one transaction.

    Files are published before the commit; if anything fails the transaction
    is rolled back and the files written by this attempt are deleted, so a
    failure leaves no row, no event and no file.
    """
    published: list[Path] = []
    with closing(get_connection()) as conn:
        try:
            conn.execute("BEGIN IMMEDIATE")
            application_id = write(conn)
            _publish_images(conn, application_id, images, published)
            conn.commit()
        except BaseException:
            conn.rollback()
            for path in published:
                path.unlink(missing_ok=True)
            for directory in {path.parent for path in published}:
                try:
                    directory.rmdir()
                except OSError:
                    pass
            raise
    return application_id


def create_application_with_images(data: dict, images: list[PreparedImage]) -> int:
    return _save_with_images(lambda conn: create_application_with_conn(conn, data), images)


def update_application_with_images(application_id: int, data: dict, images: list[PreparedImage], *, expected_revision: int | None = None) -> None:
    def write(conn) -> int:
        update_application_with_conn(conn, application_id, data, expected_revision=expected_revision)
        return application_id

    _save_with_images(write, images)


def add_application_images(application_id: int, images: list[PreparedImage]) -> None:
    _save_with_images(lambda conn: application_id, images)


@router.get("/applications", response_class=HTMLResponse)
def applications_list(
    request: Request,
    q: str = "",
    status: str = "",
    source: str = "",
    work_mode: str = "",
    sort: str = "applied_status_updated",
    visibility: str = "active",
    imported_created: int | None = None,
    imported_updated: int | None = None,
    imported_skipped: int | None = None,
    imported_errors: int | None = None,
    imported_not_applied: int | None = None,
    ):
    q = q.strip()
    status = status if status in STATUSES else ""
    source = source if source in SOURCES else ""
    work_mode = work_mode if work_mode in WORK_MODES else ""
    sort = sort if sort in {"applied_status_updated", "updated_desc", "applied_desc", "company_asc", "location_asc", "status_asc"} else "applied_status_updated"
    visibility = visibility if visibility in {"active", "inactive", "all"} else "active"
    applications = list_applications(
        search=q or None,
        status=status or None,
        source=source or None,
        work_mode=work_mode or None,
        sort=sort,
        visibility=visibility,
    )
    list_url = str(request.url.path)
    list_query = urlencode({key: value for key, value in {
        "q": q, "status": status, "source": source, "work_mode": work_mode,
        "sort": sort, "visibility": visibility,
    }.items() if value and not ((key == "visibility" and value == "active") or (key == "sort" and value == "applied_status_updated"))})
    if list_query:
        list_url += "?" + list_query
    filter_values = {"q": q, "status": status, "source": source, "work_mode": work_mode, "sort": sort, "visibility": visibility}
    filter_remove_urls = {}
    for field in ("q", "status", "source", "work_mode", "visibility"):
        remaining = {
            key: value for key, value in filter_values.items()
            if key != field and value and not ((key == "visibility" and value == "active") or (key == "sort" and value == "applied_status_updated"))
        }
        filter_remove_urls[field] = "/applications" + (("?" + urlencode(remaining)) if remaining else "")
    return templates.TemplateResponse(
        request,
        "applications_list.html",
        list_context(
            applications=applications,
            filters={
                "q": q,
                "status": status,
                "source": source,
                "work_mode": work_mode,
                "sort": sort,
                "visibility": visibility,
            },
            statuses=STATUSES,
            sources=SOURCES,
            work_modes=WORK_MODES,
            import_summary=(
                {
                    "created": imported_created or 0,
                    "updated": imported_updated or 0,
                    "skipped": imported_skipped or 0,
                    "errors": imported_errors or 0,
                    "not_applied": imported_not_applied or 0,
                }
                if imported_created is not None
                or imported_updated is not None
                or imported_skipped is not None
                else None
            ),
            list_url=list_url,
            filter_remove_urls=filter_remove_urls,
        ),
    )


@router.post("/applications/bulk-update")
async def bulk_update_applications_route(request: Request):
    form = await request.form()
    try:
        application_ids = [int(value) for value in form.getlist("application_ids")]
        bulk_update_application_fields(
            application_ids,
            {
                "status": str(form.get("status", "")),
                "source": str(form.get("source", "")),
                "work_mode": str(form.get("work_mode", "")),
            },
        )
    except (TypeError, ValueError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    params = {key: str(form.get("filter_" + key, "")) for key in ("q", "status", "source", "work_mode", "sort", "visibility") if form.get("filter_" + key)}
    if form.get("q"):
        params["q"] = str(form.get("q"))
    return RedirectResponse(url="/applications" + ("?" + urlencode(params) if params else ""), status_code=303)


@router.post("/applications/import")
async def import_applications_route(request: Request, file: UploadFile = File(...)):
    if not file.filename:
        raise HTTPException(status_code=400, detail="Upload a CSV or JSON file.")
    content = await file.read(MAX_IMPORT_BYTES + 1)
    if len(content) > MAX_IMPORT_BYTES:
        raise HTTPException(status_code=413, detail="Import files must be 10 MB or smaller.")
    try:
        text = content.decode("utf-8-sig")
        if file.filename.lower().endswith(".json"):
            text = json_import_to_csv(text)
        if file.filename.lower().endswith((".csv", ".json")):
            preview = preview_applications_csv(text)
            token = uuid4().hex
            if len(_IMPORT_PREVIEWS) >= MAX_IMPORT_PREVIEWS:
                oldest = min(_IMPORT_PREVIEWS, key=lambda key: _IMPORT_PREVIEWS[key][3])
                _IMPORT_PREVIEWS.pop(oldest, None)
            return_to = _safe_return_url(str(request.query_params.get("return_to", "")))
            _IMPORT_PREVIEWS[token] = (preview.get("rows", []), preview.get("snapshots", {}), return_to, time.monotonic(), preview.get("error_rows", 0))
            with closing(get_connection()) as conn:
                # Previews nobody committed or cancelled expire; drop their rows.
                conn.execute("delete from import_operations where status = 'pending' and cast(created_at as real) < ?", (time.time() - IMPORT_PREVIEW_TTL,))
                conn.execute("insert into import_operations (token, status, return_to, created_at) values (?, 'pending', ?, ?)", (token, return_to, str(time.time())))
                conn.commit()
            return templates.TemplateResponse(request, "import_preview.html", {"preview": preview, "token": token, "return_to": return_to})
        else:
            raise HTTPException(status_code=400, detail="Upload a CSV or JSON file.")
    except UnicodeDecodeError as exc:
        raise HTTPException(status_code=400, detail="Import file must be UTF-8 encoded.") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/applications/import/cancel/{token}")
def cancel_import(token: str):
    stored = _IMPORT_PREVIEWS.pop(token, None)
    return_to = stored[2] if stored else "/applications"
    with closing(get_connection()) as conn:
        conn.execute("update import_operations set status = 'cancelled' where token = ? and status = 'pending'", (token,))
        conn.commit()
    return RedirectResponse(url=return_to, status_code=303)


@router.post("/applications/import/commit")
async def commit_import(request: Request):
    form = await request.form()
    token = str(form.get("token", ""))
    stored = _IMPORT_PREVIEWS.get(token)
    completed = _IMPORT_COMPLETIONS.get(token)
    with closing(get_connection()) as conn:
        durable = conn.execute("select status, return_to, result_json from import_operations where token = ?", (token,)).fetchone()
    if durable and durable["status"] == "completed" and durable["result_json"]:
        return _import_redirect(durable["return_to"], json.loads(durable["result_json"]))
    if completed:
        completed_return_to, completed_summary, completed_at = completed
        if time.monotonic() - completed_at <= IMPORT_PREVIEW_TTL:
            return _import_redirect(completed_return_to, completed_summary)
        _IMPORT_COMPLETIONS.pop(token, None)
    if not stored:
        raise HTTPException(status_code=400, detail="Import preview expired; upload the file again.")
    rows, snapshots, return_to, created_at, error_rows = stored
    if time.monotonic() - created_at > IMPORT_PREVIEW_TTL:
        _IMPORT_PREVIEWS.pop(token, None)
        raise HTTPException(status_code=400, detail="Import preview expired; upload the file again.")
    try:
        # Parse the choices first: a malformed form must not leave a backup behind.
        replacements: dict[int, set[str]] = {}
        skipped_rows: set[int] = set()
        for key in form:
            if key.startswith("skip_row_"):
                skipped_rows.add(int(key.removeprefix("skip_row_")))
                continue
            if key.startswith("replace_"):
                _, raw_row, field = key.split("_", 2)
                replacements.setdefault(int(raw_row), set()).add(field)
        create_backup()
        summary = commit_import_change_set(rows, snapshots, replace_fields_by_row=replacements, skipped_rows=skipped_rows, operation_token=token, error_rows=error_rows)
    except ValueError as exc:
        if "changed after this preview" in str(exc):
            raise HTTPException(status_code=409, detail=str(exc)) from exc
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    except (RuntimeError, OSError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _IMPORT_PREVIEWS.pop(token, None)
    _IMPORT_COMPLETIONS[token] = (return_to, summary, time.monotonic())
    while len(_IMPORT_COMPLETIONS) > MAX_IMPORT_PREVIEWS:
        oldest = min(_IMPORT_COMPLETIONS, key=lambda key: _IMPORT_COMPLETIONS[key][2])
        _IMPORT_COMPLETIONS.pop(oldest, None)
    return _import_redirect(return_to, summary)


@router.get("/applications/new", response_class=HTMLResponse)
def new_application(request: Request, from_id: int | None = None, return_to: str = ""):
    duplicate_from = None
    application = _new_application_defaults()
    if from_id is not None:
        duplicated = duplicate_application_template(from_id)
        if duplicated is None:
            raise HTTPException(status_code=404, detail="Application not found")
        application, duplicate_from = duplicated
    return templates.TemplateResponse(
        request,
        "application_form.html",
        form_context(
            application=application,
            mode="new",
            duplicate_from=duplicate_from,
            return_to=_safe_return_url(return_to),
        ),
    )


@router.get("/applications/{application_id}/duplicate", response_class=HTMLResponse)
def duplicate_application(request: Request, application_id: int, return_to: str = ""):
    duplicated = duplicate_application_template(application_id)
    if duplicated is None:
        raise HTTPException(status_code=404, detail="Application not found")
    application, duplicate_from = duplicated
    return templates.TemplateResponse(
        request,
        "application_form.html",
        form_context(application=application, mode="new", duplicate_from=duplicate_from, return_to=_safe_return_url(return_to)),
    )


@router.post("/applications/{application_id}/duplicate")
async def duplicate_application_draft_route(request: Request, application_id: int):
    """Open an unsaved, prefilled draft; nothing is written until it is saved."""
    if get_application(application_id) is None:
        raise HTTPException(status_code=404, detail="Application not found")
    form = await request.form()
    return_to = _safe_return_url(str(form.get("return_to", "")))
    destination = f"/applications/new?from_id={application_id}"
    if return_to != "/applications":
        destination += f"&return_to={quote(return_to, safe='')}"
    return RedirectResponse(url=destination, status_code=303)


@router.post("/applications/{application_id}/delete")
async def delete_application_route(request: Request, application_id: int):
    application = get_application(application_id)
    if not application:
        raise HTTPException(status_code=404, detail="Application not found")
    delete_application(application_id)
    form = await request.form()
    return RedirectResponse(url=_safe_return_url(str(form.get("return_to", ""))), status_code=303)


@router.post("/applications/{application_id}/reactivate")
async def reactivate_application_route(request: Request, application_id: int):
    try:
        reactivate_application(application_id)
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    form = await request.form()
    return RedirectResponse(url=_safe_return_url(str(form.get("return_to", ""))), status_code=303)


@router.post("/applications/{application_id}/images/{image_id}/reactivate")
async def reactivate_application_image_route(request: Request, application_id: int, image_id: int):
    image = get_application_image(image_id)
    if not image or image["application_id"] != application_id:
        raise HTTPException(status_code=404, detail="Image not found")
    reactivate_application_image(image_id)
    form = await request.form()
    destination = f"/applications/{application_id}"
    if _safe_return_url(str(form.get("return_to", ""))) != "/applications": destination += f"?return_to={quote(_safe_return_url(str(form.get('return_to', ''))), safe='')}"
    return RedirectResponse(url=destination, status_code=303)


@router.post("/applications/new")
async def create_application_route(request: Request):
    form = await request.form()
    return_to = _safe_return_url(str(form.get("return_to", "")))
    raw = {field: str(form.get(field, "")) for field in FORM_FIELDS}
    staged_token = str(form.get("staged_images", ""))
    new_images = await _prepare_application_images(form.getlist("images"), kept=len(_STAGED_IMAGES.get(staged_token, ([], 0))[0]))
    prepared_images = _take_staged_images(staged_token) + new_images
    duplicate_confirmed = str(form.get("duplicate_confirmed", ""))
    data, errors = normalize_application_form(raw)
    if errors:
        return templates.TemplateResponse(
            request,
            "application_form.html",
            form_context(application={**raw, **data}, errors=errors, mode="new", return_to=return_to, staged_images=_stage_images(prepared_images)),
            status_code=400,
        )
    if not duplicate_confirmed:
        duplicate = find_duplicate_candidate(data["company"], data["role_title"])
        if duplicate:
            return templates.TemplateResponse(
                request,
                "application_form.html",
                form_context(
                    application={**raw, **data},
                    mode="new",
                    duplicate_warning=duplicate,
                    return_to=return_to,
                    staged_images=_stage_images(prepared_images),
                ),
            )
    application_id = create_application_with_images(data, prepared_images)
    destination = f"/applications/{application_id}"
    if return_to != "/applications":
        destination += f"?return_to={quote(return_to, safe='')}"
    return RedirectResponse(url=destination, status_code=303)


@router.get("/applications/{application_id}/edit", response_class=HTMLResponse)
def edit_application(request: Request, application_id: int, return_to: str = ""):
    application = get_application(application_id)
    if not application:
        raise HTTPException(status_code=404, detail="Application not found")
    return templates.TemplateResponse(
        request,
        "application_form.html",
        form_context(application=application, mode="edit", return_to=return_to),
    )


@router.get("/applications/{application_id}", response_class=HTMLResponse)
@router.get("/applications/{application_id}/view", response_class=HTMLResponse)
def application_detail(request: Request, application_id: int, return_to: str = ""):
    application = get_application(application_id)
    if not application:
        raise HTTPException(status_code=404, detail="Application not found")
    current_url = _safe_return_url(return_to)
    result_set = list_applications(visibility="active")
    if "?" in current_url:
        filters = parse_qs(urlsplit(current_url).query)
        result_set = list_applications(
            search=(filters.get("q") or [None])[0],
            status=(filters.get("status") or [None])[0],
            source=(filters.get("source") or [None])[0],
            work_mode=(filters.get("work_mode") or [None])[0],
            sort=(filters.get("sort") or ["applied_status_updated"])[0],
            visibility=(filters.get("visibility") or ["active"])[0],
        )
    ids = [row["id"] for row in result_set]
    position = ids.index(application_id) if application_id in ids else -1
    return templates.TemplateResponse(
        request,
        "application_detail.html",
        {
            "application": application,
            "read_only": request.url.path.endswith("/view"),
            "events": list_application_events(application_id),
            "images": list_application_images(application_id, include_inactive=True),
            "event_types": APPLICATION_EVENT_TYPES,
            "statuses": STATUSES,
            "return_to": _safe_return_url(return_to),
            "previous_application_id": ids[position - 1] if position > 0 else None,
            "next_application_id": ids[position + 1] if position >= 0 and position + 1 < len(ids) else None,
        },
    )


@router.post("/applications/{application_id}/images")
async def upload_application_images(
    request: Request,
    application_id: int,
    images: list[UploadFile] = File(...),
):
    application = get_application(application_id)
    if not application:
        raise HTTPException(status_code=404, detail="Application not found")
    if not images:
        raise HTTPException(status_code=400, detail="Choose at least one image.")

    prepared = await _prepare_application_images(images)
    if not prepared:
        raise HTTPException(status_code=400, detail="Choose at least one image.")
    add_application_images(application_id, prepared)

    form = await request.form()
    return_to = _safe_return_url(str(form.get("return_to", "")))
    destination = f"/applications/{application_id}"
    if return_to != "/applications":
        destination += f"?return_to={quote(return_to, safe='')}"
    return RedirectResponse(url=destination, status_code=303)


@router.post("/applications/{application_id}/images/{image_id}/delete")
async def delete_application_image_route(request: Request, application_id: int, image_id: int):
    application = get_application(application_id)
    if not application:
        raise HTTPException(status_code=404, detail="Application not found")
    image = get_application_image(image_id)
    if not image or image["application_id"] != application_id:
        raise HTTPException(status_code=404, detail="Image not found")

    delete_application_image(image_id)
    form = await request.form()
    return_to = _safe_return_url(str(form.get("return_to", "")))
    destination = f"/applications/{application_id}"
    if return_to != "/applications": destination += f"?return_to={quote(return_to, safe='')}"
    return RedirectResponse(url=destination, status_code=303)


@router.post("/applications/{application_id}/events")
async def create_application_event_route(request: Request, application_id: int):
    application = get_application(application_id)
    if not application:
        raise HTTPException(status_code=404, detail="Application not found")
    form = await request.form()
    event_type = str(form.get("event_type", "")).strip()
    note = str(form.get("note", "")).strip() or None
    return_to = _safe_return_url(str(form.get("return_to", "")))

    if event_type not in APPLICATION_EVENT_TYPES:
        raise HTTPException(status_code=400, detail="Event type is invalid.")

    if event_type in {"rejected", "withdrawn"}:
        update_application(application_id, {"status": event_type})
        if note:
            create_application_event(application_id, "note_added", note=note)
    elif event_type == "offer_received":
        update_application(application_id, {"status": "offer"})
        if note:
            create_application_event(application_id, "note_added", note=note)
    else:
        create_application_event(application_id, event_type, note=note)

    destination = f"/applications/{application_id}"
    if return_to != "/applications": destination += f"?return_to={quote(return_to, safe='')}"
    return RedirectResponse(url=destination, status_code=303)


@router.post("/applications/{application_id}/status")
async def update_application_status_route(request: Request, application_id: int):
    if not get_application(application_id):
        raise HTTPException(status_code=404, detail="Application not found")
    form = await request.form()
    status = str(form.get("status", ""))
    if status not in STATUSES:
        raise HTTPException(status_code=400, detail="Status is invalid.")
    update_application(application_id, {"status": status})
    # The form lives on the detail page: go back there, keeping the list the
    # detail page came from so Previous/Next and Back to List still work.
    return_to = _safe_return_url(str(form.get("return_to", "")))
    destination = f"/applications/{application_id}"
    if return_to != "/applications":
        destination += f"?return_to={quote(return_to, safe='')}"
    return RedirectResponse(url=destination, status_code=303)


@router.post("/applications/{application_id}/edit")
async def update_application_route(request: Request, application_id: int):
    existing = get_application(application_id)
    if not existing:
        raise HTTPException(status_code=404, detail="Application not found")
    form = await request.form()
    return_to = _safe_return_url(str(form.get("return_to", "")))
    raw = {field: str(form.get(field, "")) for field in FORM_FIELDS}
    raw_revision = str(form.get("revision", "")).strip()
    expected_revision = int(raw_revision) if raw_revision.isdigit() else None
    # Re-rendered forms keep the revision the user loaded, so saving again
    # after a conflict still refuses to overwrite the newer version.
    typed = {**existing, **raw, "revision": existing.get("revision") if expected_revision is None else expected_revision}
    staged_token = str(form.get("staged_images", ""))
    new_images = await _prepare_application_images(form.getlist("images"), kept=len(_STAGED_IMAGES.get(staged_token, ([], 0))[0]))
    prepared_images = _take_staged_images(staged_token) + new_images
    data, errors = normalize_application_form(raw)
    if errors:
        return templates.TemplateResponse(
            request,
            "application_form.html",
            form_context(
                application={**typed, **data},
                errors=errors,
                mode="edit",
                return_to=return_to,
                staged_images=_stage_images(prepared_images),
            ),
            status_code=400,
        )
    try:
        update_application_with_images(application_id, data, prepared_images, expected_revision=expected_revision)
    except ApplicationConflictError as exc:
        return templates.TemplateResponse(
            request,
            "application_form.html",
            form_context(application={**typed, **data}, errors=[str(exc)], mode="edit", return_to=return_to, staged_images=_stage_images(prepared_images)),
            status_code=409,
        )
    destination = f"/applications/{application_id}"
    if return_to != "/applications":
        destination += f"?return_to={quote(return_to, safe='')}"
    return RedirectResponse(url=destination, status_code=303)
