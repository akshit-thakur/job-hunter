from __future__ import annotations

import json
import math
import csv
import re
from contextlib import closing
from datetime import date, datetime
from io import StringIO
from typing import Any
from urllib.parse import urlparse

from app.config import IST, weekly_target as _weekly_target
from app.db import get_connection
from app.models import (
    APPLICATION_EVENT_TYPES,
    APPLICATION_FIELDS,
    CLOSED_STATUSES,
    EVENT_LABELS,
    SOURCES,
    STATUSES,
    SYSTEM_EVENT_TYPES,
    WORK_MODES,
)


# The default 131,072-character cell limit is below what the form accepts for
# a job description, so this app's own export could fail to re-import.
csv.field_size_limit(10 * 1024 * 1024)

STALE_EDIT_MESSAGE ="This application was changed elsewhere since you opened it. Reload to see the latest version."


class ApplicationConflictError(ValueError):
    """The application changed after the editor loaded it (revision mismatch)."""

SOURCE_HOST_PATTERNS = {
    "linkedin": ("linkedin.com",),
    "indeed": ("indeed.com",),
    "naukri": ("naukri.com",),
    "upwork": ("upwork.com",),
    "job_board": (
        "wellfound.com",
        "angel.co",
        "instahyre.com",
        "cutshort.io",
        "foundit.in",
        "monster.com",
        "dice.com",
        "hired.com",
    ),
    "company_portal": (
        "greenhouse.io",
        "lever.co",
        "ashbyhq.com",
        "workdayjobs.com",
        "myworkdayjobs.com",
        "icims.com",
        "smartrecruiters.com",
        "bamboohr.com",
        "workable.com",
        "jobvite.com",
        "successfactors.com",
        "oraclecloud.com",
        "taleo.net",
        "recruitee.com",
    ),
}

IMPORT_FIELD_ALIASES = {
    "title": "role_title",
    "role": "role_title",
    "url": "jd_url",
    "job_url": "jd_url",
    "job_posting_url": "jd_url",
    "mode": "work_mode",
    "jd": "job_description",
    "description": "job_description",
}

COMPANY_SUFFIX_PATTERN = re.compile(
    r"^(.+?[a-z0-9])([A-Z][A-Za-z0-9&.,' -]*(?:Group|Inc|LLC|Ltd|Limited|Corporation|Corp|Company|Technologies|Systems|Solutions|Bank)\b.*)$"
)


def ist_now() -> datetime:
    return datetime.now(IST)


def ist_now_iso() -> str:
    return ist_now().replace(microsecond=0).isoformat()


def ist_today() -> date:
    """Today in IST; use this instead of date.today(), which follows the host clock."""
    return ist_now().date()


def week_bounds(today: date) -> tuple[date, date]:
    week_start = date.fromordinal(today.toordinal() - today.weekday())
    return week_start, date.fromordinal(week_start.toordinal() + 6)


def ensure_one_row(cursor, entity: str, entity_id: int) -> None:
    if cursor.rowcount != 1:
        raise ValueError(f"{entity} {entity_id} does not exist.")


def clean_text(value: Any) -> str | None:
    if value is None:
        return None
    text = str(value).strip()
    return text or None


def clean_import_text(value: Any) -> str | None:
    text = clean_text(value)
    if text and text.startswith("\t"):
        text = text[1:]
    return text or None


def split_import_title(title: str | None) -> tuple[str | None, str | None]:
    text = clean_import_text(title)
    if not text:
        return None, None
    for separator in (" | ", " - ", " at ", " @ "):
        if separator in text:
            parts = [part.strip() for part in text.split(separator) if part.strip()]
            if len(parts) >= 2:
                return parts[0], parts[-1]
    match = COMPANY_SUFFIX_PATTERN.match(text)
    if match:
        return match.group(1).strip(), match.group(2).strip()
    return text, None


def infer_source_from_url(url: str | None) -> str | None:
    text = clean_text(url)
    if not text:
        return None
    parsed = urlparse(text if "://" in text else f"https://{text}")
    host = (parsed.hostname or "").lower()
    if host.startswith("www."):
        host = host[4:]
    if not host:
        return None
    for source, patterns in SOURCE_HOST_PATTERNS.items():
        for pattern in patterns:
            normalized = pattern.lower()
            if host == normalized or host.endswith(f".{normalized}"):
                return source
    return "company_site"


def parse_date(value: Any, field: str, errors: list[str]) -> str | None:
    text = clean_text(value)
    if not text:
        return None
    # date.fromisoformat also takes 20261027 and 2026-W43-2; stored dates must
    # be YYYY-MM-DD so BETWEEN (weekly counts) and sorting work on the text.
    try:
        parsed = date.fromisoformat(text) if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text) else None
    except ValueError:
        parsed = None
    if parsed is None:
        errors.append(f"{field} must be YYYY-MM-DD.")
        return None
    return parsed.isoformat()


ISO_TIMESTAMP_PATTERN = re.compile(r"\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2}))?")


def is_iso_timestamp(text: str) -> bool:
    """YYYY-MM-DD, or a time with seconds and a time zone, as both apps write them (and the macOS import requires)."""
    if not ISO_TIMESTAMP_PATTERN.fullmatch(text):
        return False
    try:
        datetime.fromisoformat(text)
    except ValueError:
        return False
    return True


def parse_float(value: Any, field: str, errors: list[str]) -> float | None:
    text = clean_text(value)
    if not text:
        return None
    try:
        number = float(text)
    except ValueError:
        errors.append(f"{field} must be numeric.")
        return None
    if not math.isfinite(number):
        errors.append(f"{field} must be a finite number.")
        return None
    if number < 0:
        errors.append(f"{field} must not be negative.")
        return None
    return number


def normalize_application_form(form: dict[str, Any], *, infer_source: bool = True) -> tuple[dict[str, Any], list[str]]:
    errors: list[str] = []
    jd_url = clean_text(form.get("jd_url"))
    source = clean_text(form.get("source")) or "other"
    inferred_source = infer_source_from_url(jd_url)
    if infer_source and source == "other" and inferred_source:
        source = inferred_source
    data = {
        "company": clean_text(form.get("company")),
        "role_title": clean_text(form.get("role_title")),
        "location": clean_text(form.get("location")),
        "work_mode": clean_text(form.get("work_mode")) or "unknown",
        "source": source,
        "jd_url": jd_url,
        "salary_min": parse_float(form.get("salary_min"), "Minimum salary", errors),
        "salary_max": parse_float(form.get("salary_max"), "Maximum salary", errors),
        "status": clean_text(form.get("status")) or "saved",
        "job_description": clean_text(form.get("job_description")),
        "applied_date": parse_date(form.get("applied_date"), "Applied date", errors),
        "notes": clean_text(form.get("notes")),
    }

    if not data["company"]:
        errors.append("Company is required.")
    if not data["role_title"]:
        errors.append("Role title is required.")
    if data["status"] not in STATUSES:
        errors.append("Status is invalid.")
    if data["work_mode"] not in WORK_MODES:
        errors.append("Work mode is invalid.")
    if data["source"] not in SOURCES:
        errors.append("Source is invalid.")
    if (
        data["salary_min"] is not None
        and data["salary_max"] is not None
        and data["salary_min"] > data["salary_max"]
    ):
        errors.append("Minimum salary must not exceed maximum salary.")

    return data, errors


def _event_label(event_type: str) -> str:
    return EVENT_LABELS.get(event_type) or event_type.replace("_", " ").title()


def _metadata_json(metadata: dict[str, Any]) -> str:
    # Compact, sorted keys: the same text the macOS app writes.
    return json.dumps(metadata, sort_keys=True, separators=(",", ":"))


def _create_application_event(
    conn,
    application_id: int,
    event_type: str,
    *,
    note: str | None = None,
    occurred_at: str | None = None,
    metadata: dict[str, Any] | None = None,
) -> int:
    if event_type not in APPLICATION_EVENT_TYPES and event_type not in SYSTEM_EVENT_TYPES:
        raise ValueError("Event type is invalid.")
    now = ist_now_iso()
    cursor = conn.execute(
        """
        insert into application_events
            (application_id, event_type, occurred_at, note, metadata_json, created_at)
        values (?, ?, ?, ?, ?, ?)
        """,
        (
            application_id,
            event_type,
            occurred_at or now,
            clean_text(note),
            _metadata_json(metadata) if metadata else None,
            now,
        ),
    )
    return int(cursor.lastrowid)


def create_application_event(
    application_id: int,
    event_type: str,
    note: str | None = None,
    occurred_at: str | None = None,
    metadata: dict[str, Any] | None = None,
) -> int:
    """Record a manual activity; app-written types are refused."""
    if event_type not in APPLICATION_EVENT_TYPES:
        raise ValueError("Event type is invalid.")
    with closing(get_connection()) as conn:
        if not conn.execute(
            "select 1 from applications where id = ?", (application_id,)
        ).fetchone():
            raise ValueError(f"Application {application_id} does not exist.")
        event_id = _create_application_event(
            conn,
            application_id,
            event_type,
            note=note,
            occurred_at=occurred_at,
            metadata=metadata,
        )
        conn.commit()
        return event_id


def list_application_events(application_id: int) -> list[dict[str, Any]]:
    with closing(get_connection()) as conn:
        rows = conn.execute(
            """
            select * from application_events
            where application_id = ?
            order by occurred_at desc, id desc
            """,
            (application_id,),
        ).fetchall()
    events = []
    for row in rows:
        event = dict(row)
        event["label"] = _event_label(event["event_type"])
        event["metadata"] = json.loads(event["metadata_json"]) if event["metadata_json"] else {}
        events.append(event)
    return events


def list_application_images(application_id: int, *, include_inactive: bool = False) -> list[dict[str, Any]]:
    visibility_clause = "" if include_inactive else "and inactive_at is null"
    with closing(get_connection()) as conn:
        rows = conn.execute(
            f"""
            select * from application_images
            where application_id = ? {visibility_clause}
            order by created_at desc, id desc
            """,
            (application_id,),
        ).fetchall()
    return [dict(row) for row in rows]


def _touch_application(conn, application_id: int) -> None:
    # Screenshot changes count as activity for "recently updated" but are not
    # edits to the row's fields, so revision (the stale-edit check) stays put.
    conn.execute("update applications set updated_at = ? where id = ?", (ist_now_iso(), application_id))


def insert_application_image(
    conn,
    application_id: int,
    *,
    original_filename: str,
    stored_path: str,
    content_type: str,
    size_bytes: int,
    caption: str | None = None,
) -> int:
    """Insert an image row and its image_added event on conn; the caller commits."""
    filename = clean_text(original_filename) or "job-posting-image"
    cursor = conn.execute(
        """
        insert into application_images
            (application_id, original_filename, stored_path, content_type, size_bytes, caption, created_at)
        values (?, ?, ?, ?, ?, ?, ?)
        """,
        (application_id, filename, stored_path, content_type, size_bytes, clean_text(caption), ist_now_iso()),
    )
    image_id = int(cursor.lastrowid)
    _create_application_event(conn, application_id, "image_added", note=filename, metadata={"image_id": image_id})
    _touch_application(conn, application_id)
    return image_id


def get_application_image(image_id: int) -> dict[str, Any] | None:
    with closing(get_connection()) as conn:
        row = conn.execute(
            "select * from application_images where id = ?", (image_id,)
        ).fetchone()
    return dict(row) if row else None


def delete_application_image(image_id: int) -> dict[str, Any]:
    with closing(get_connection()) as conn:
        row = conn.execute(
            "select * from application_images where id = ?", (image_id,)
        ).fetchone()
        if not row:
            raise ValueError(f"Application image {image_id} does not exist.")
        if row["inactive_at"]:
            return dict(row)
        now = ist_now_iso()
        conn.execute("update application_images set inactive_at = ? where id = ?", (now, image_id))
        _create_application_event(conn, row["application_id"], "image_deactivated", note=row["original_filename"], metadata={"image_id": image_id})
        _touch_application(conn, row["application_id"])
        conn.commit()
    return dict(row)


def _initial_event_type(data: dict[str, Any]) -> str:
    status = data.get("status")
    if status == "applied":
        return "applied"
    if status == "rejected":
        return "rejected"
    if status == "withdrawn":
        return "withdrawn"
    if status == "offer":
        return "offer_received"
    return "created"


def _status_event_type(new_status: str) -> str:
    if new_status == "rejected":
        return "rejected"
    if new_status == "withdrawn":
        return "withdrawn"
    if new_status == "offer":
        return "offer_received"
    return "status_changed"


def _log_application_changes(
    conn,
    application_id: int,
    existing: dict[str, Any],
    values: dict[str, Any],
) -> None:
    if "status" in values and values["status"] != existing.get("status"):
        _create_application_event(
            conn,
            application_id,
            _status_event_type(values["status"]),
            metadata={
                "from_status": existing.get("status"),
                "to_status": values["status"],
            },
        )
    if "notes" in values and values["notes"] and values["notes"] != existing.get("notes"):
        _create_application_event(conn, application_id, "note_added", note=values["notes"])


def _create_application_with_conn(conn, data: dict[str, Any]) -> int:
    now = ist_now_iso()
    values = {**data, "created_at": now, "updated_at": now}
    columns = [field for field in APPLICATION_FIELDS if field != "id"]
    placeholders = ", ".join("?" for _ in columns)
    cursor = conn.execute(
            f"insert into applications ({', '.join(columns)}) values ({placeholders})",
            [values.get(column) for column in columns],
        )
    application_id = int(cursor.lastrowid)
    _create_application_event(conn, application_id, _initial_event_type(data), note=data.get("notes"), occurred_at=data.get("applied_date") or now)
    return application_id


def create_application_with_conn(conn, data: dict[str, Any]) -> int:
    """Insert an application and its first event on conn; the caller commits."""
    return _create_application_with_conn(conn, data)


def update_application_with_conn(conn, application_id: int, data: dict[str, Any], *, expected_revision: int | None = None) -> None:
    """Update an application from the edit form on conn; the caller commits."""
    _update_application_with_conn(conn, application_id, data, expected_revision=expected_revision, fill_applied_date=True)


def create_application(data: dict[str, Any]) -> int:
    with closing(get_connection()) as conn:
        application_id = _create_application_with_conn(conn, data)
        conn.commit()
        return application_id


def _normalize_import_row(row: dict[str, Any]) -> dict[str, Any]:
    """Map header aliases and case variants (URL, job_url, Role, ...) to field names.

    When two columns map to the same field, the last non-blank value wins, as
    it did when the raw columns were applied in order.
    """
    normalized: dict[str, Any] = {}
    for key, value in row.items():
        if key is None:
            continue
        name = str(key).strip().lower()
        field = IMPORT_FIELD_ALIASES.get(name, name)
        if field not in normalized or clean_import_text(value) is not None:
            normalized[field] = value
    # Spellings the macOS import also accepts: display labels ("HR Screen",
    # "LinkedIn"), commas in a salary, and an id of 0 meaning no id.
    for field, allowed in (("status", STATUSES), ("source", SOURCES), ("work_mode", WORK_MODES)):
        text = clean_import_text(normalized.get(field))
        if text:
            key = text.lower().replace(" ", "_").replace("-", "_")
            if key in allowed:
                normalized[field] = key
    for field in ("salary_min", "salary_max"):
        text = clean_import_text(normalized.get(field))
        if text:
            normalized[field] = text.replace(",", "")
    raw_id = clean_import_text(normalized.get("id"))
    if raw_id:
        try:
            if int(raw_id) == 0:
                normalized["id"] = None
        except ValueError:
            pass
    return normalized


def _import_row_to_form(row: dict[str, Any], existing: dict[str, Any] | None, *, preserve_existing: bool = True, replace_fields: set[str] | None = None) -> dict[str, Any]:
    form = {
        field: existing.get(field) if existing else None
        for field in APPLICATION_FIELDS
        if field not in ("id", "created_at", "updated_at", "inactive_at")
    }
    for key, value in row.items():
        if key is None:
            continue
        normalized_key = key.strip().lower()
        field = IMPORT_FIELD_ALIASES.get(normalized_key, normalized_key)
        if field in form:
            # Imports are additive by default: omitted and blank cells never
            # erase values already stored on the application.
            cleaned = clean_import_text(value)
            if cleaned is not None and not (preserve_existing and existing and existing.get(field) not in (None, "") and field not in (replace_fields or set())):
                form[field] = cleaned
    return form


def _normalize_json_import_status(item: dict[str, Any]) -> str | None:
    raw_status = clean_import_text(item.get("status"))
    if not raw_status:
        if clean_import_text(item.get("applied_date")):
            return "applied"
        timestamp = clean_import_text(item.get("timestamp"))
        if timestamp and timestamp.lower().startswith("applied"):
            return "applied"
        return None
    status = raw_status.lower()
    if status in STATUSES:
        return status
    if "reject" in status:
        return "rejected"
    if "withdraw" in status:
        return "withdrawn"
    if "offer" in status:
        return "offer"
    if "interview" in status:
        return "hr_screen"
    if "no longer accepting" in status or "closed" in status:
        return "closed"
    if "applied" in status:
        return "applied"
    # Preserve an explicit but unsupported value so validation reports it to
    # the user instead of silently changing it to saved/applied.
    return raw_status


def _normalize_json_work_mode(item: dict[str, Any]) -> str | None:
    own = clean_import_text(item.get("work_mode"))
    raw_work_type = clean_import_text(item.get("work_type")) or own
    if not raw_work_type:
        return None
    work_type = raw_work_type.lower()
    for mode in WORK_MODES:
        if mode in work_type:
            return mode
    # An unknown value in this app's own work_mode field is kept so validation
    # reports it; free-text scraper work types are dropped.
    return own


def _json_text(item: dict[str, Any], *keys: str) -> str | None:
    for key in keys:
        value = clean_import_text(item.get(key))
        if value is not None:
            return value
    return None


JSON_IMPORT_COLUMNS = tuple(field for field in APPLICATION_FIELDS if field not in ("created_at", "updated_at"))


def _json_item_to_import_row(item: dict[str, Any]) -> dict[str, Any]:
    """Map one JSON object to import columns.

    This app's own field names (APPLICATION_FIELDS, plus the role/url aliases
    the CSV import accepts) come first; LinkedIn scraper fields fill the gaps.
    Scraper metadata is appended to any notes the object carries.
    """
    item = {str(key).strip().lower(): value for key, value in item.items()}
    title_role, title_company = split_import_title(item.get("title"))
    notes = _json_text(item, "notes")
    note_parts = [notes] if notes else []
    for label, key in (
        ("Job ID", "job_id"),
        ("Original status", "status"),
        ("Timestamp", "timestamp"),
        ("Scraped at", "scraped_at"),
    ):
        value = clean_import_text(item.get(key))
        if key == "status" and value and value.lower() in STATUSES:
            # One of this app's statuses is stored as is; nothing to remember.
            continue
        if value:
            note_parts.append(f"{label}: {value}")
    return {
        "id": _json_text(item, "id"),
        "company": _json_text(item, "company") or title_company,
        "role_title": _json_text(item, "role_title", "role") or title_role,
        "location": _json_text(item, "location"),
        "work_mode": _normalize_json_work_mode(item),
        "source": _json_text(item, "source"),
        "jd_url": _json_text(item, "jd_url", "url", "job_url", "job_posting_url"),
        "salary_min": _json_text(item, "salary_min"),
        "salary_max": _json_text(item, "salary_max"),
        "status": _normalize_json_import_status(item),
        "job_description": _json_text(item, "job_description", "description", "jd"),
        "applied_date": _json_text(item, "applied_date"),
        "notes": "\n".join(note_parts) or None,
        "inactive_at": _json_text(item, "inactive_at"),
    }


def json_import_to_csv(content: str) -> str:
    """Convert a JSON import (one object or an array) to CSV for the import preview."""
    try:
        payload = json.loads(content)
    except json.JSONDecodeError as exc:
        raise ValueError(f"JSON is invalid: {exc.msg}") from exc
    if isinstance(payload, dict):
        items = [payload]
    elif isinstance(payload, list):
        items = payload
    else:
        raise ValueError("JSON import must be an object or an array of objects.")
    output = StringIO()
    writer = csv.DictWriter(output, fieldnames=JSON_IMPORT_COLUMNS)
    writer.writeheader()
    for index, item in enumerate(items, start=1):
        if not isinstance(item, dict):
            raise ValueError(f"JSON item {index} must be an object.")
        writer.writerow(_json_item_to_import_row(item))
    return output.getvalue()


def _find_import_target(conn, row: dict[str, Any]) -> dict[str, Any] | None:
    raw_id = clean_import_text(row.get("id"))
    if raw_id:
        try:
            application_id = int(raw_id)
        except ValueError:
            application_id = 0
        if application_id:
            existing = conn.execute(
                "select * from applications where id = ?", (application_id,)
            ).fetchone()
            if existing:
                return dict(existing)

    company = clean_import_text(row.get("company"))
    role = clean_import_text(row.get("role_title") or row.get("role"))
    if company and role:
        candidates = conn.execute(
            "select * from applications where lower(company)=lower(?) and lower(role_title)=lower(?) order by id",
            (company, role),
        ).fetchall()
        if len(candidates) == 1:
            return dict(candidates[0])
    return None


def _import_identity_error(conn, row: dict[str, Any]) -> str | None:
    """Reject explicit identities that are missing or disagree with row identity."""
    raw_id = clean_import_text(row.get("id"))
    if not raw_id:
        return None
    try:
        application_id = int(raw_id)
    except ValueError:
        return "explicit id is invalid"
    existing = conn.execute("select company, role_title from applications where id = ?", (application_id,)).fetchone()
    if not existing:
        return "explicit id does not exist"
    company = clean_import_text(row.get("company"))
    role = clean_import_text(row.get("role_title") or row.get("role"))
    if company and company.casefold() != str(existing["company"]).casefold():
        return "explicit id does not match company"
    if role and role.casefold() != str(existing["role_title"]).casefold():
        return "explicit id does not match role"
    return None


def _import_match_count(conn, row: dict[str, Any]) -> int:
    company = clean_import_text(row.get("company"))
    role = clean_import_text(row.get("role_title") or row.get("role"))
    if not company or not role:
        return 0
    return int(conn.execute(
        "select count(*) from applications where lower(company)=lower(?) and lower(role_title)=lower(?)",
        (company, role),
    ).fetchone()[0])


def preview_applications_csv(content: str) -> dict[str, Any]:
    """Parse an import without writing; the returned rows are revalidated on commit."""
    try:
        return _preview_applications_csv(content)
    except csv.Error as exc:
        raise ValueError(f"The CSV file could not be read: {exc}.") from exc


def _preview_applications_csv(content: str) -> dict[str, Any]:
    reader = csv.DictReader(StringIO(content))
    if not reader.fieldnames:
        raise ValueError("CSV must include a header row.")
    preview = {"rows": [], "errors": [], "error_rows": 0, "skipped": 0, "snapshots": {}}
    batch_keys: set[tuple[str, str]] = set()
    batch_target_ids: set[int] = set()

    def row_error(message: str) -> None:
        preview["errors"].append(message)
        preview["error_rows"] += 1

    with closing(get_connection()) as conn:
        for index, raw_row in enumerate(reader, start=2):
            if index > 10001:
                # Refuse the whole file rather than silently importing the first 10,000 rows.
                raise ValueError("Import exceeds the 10,000-row limit; nothing was imported. Split the file and import each part.")
            row = _normalize_import_row(raw_row)
            if not any(clean_import_text(value) for value in row.values()):
                preview["skipped"] += 1
                continue
            identity_error = _import_identity_error(conn, row)
            if identity_error:
                row_error(f"Row {index}: {identity_error}.")
                continue
            existing = _find_import_target(conn, row)
            if existing and existing["id"] in batch_target_ids:
                row_error(f"Row {index}: duplicate target application in this import batch.")
                continue
            if existing:
                batch_target_ids.add(existing["id"])
            batch_key = (clean_import_text(row.get("company")) or "").casefold(), (clean_import_text(row.get("role_title") or row.get("role")) or "").casefold()
            if not clean_import_text(row.get("id")) and all(batch_key) and batch_key in batch_keys:
                row_error(f"Row {index}: duplicate company and role within this import batch.")
                continue
            if all(batch_key): batch_keys.add(batch_key)
            if not clean_import_text(row.get("id")) and _import_match_count(conn, row) > 1:
                row_error(f"Row {index}: company and role match multiple applications; provide an explicit id or resolve the duplicate.")
                continue
            # Keep a safe payload and a separately normalized candidate.  The
            # old implementation discarded populated incoming fields before
            # it could present them for review.
            safe_form = _import_row_to_form(row, existing, preserve_existing=True)
            candidate_form = _import_row_to_form(row, existing, preserve_existing=False)
            data, errors = normalize_application_form(safe_form, infer_source=False)
            if errors:
                row_error(f"Row {index}: {' '.join(errors)}")
                continue
            candidate_data, candidate_errors = normalize_application_form(candidate_form)
            if candidate_errors:
                row_error(f"Row {index}: {' '.join(candidate_errors)}")
                continue
            changes = {}
            candidates = {}
            supplied = {field for field, value in row.items() if clean_import_text(value) is not None}
            # A source the file did not set (blank or "other") but which
            # normalization inferred from the file's job URL is a derived
            # proposal: it is only valid together with that URL.
            requested_source = clean_text(candidate_form.get("source")) or "other"
            source_inferred = (
                requested_source == "other"
                and candidate_data["source"] != "other"
                and "jd_url" in supplied
                and infer_source_from_url(candidate_data.get("jd_url")) == candidate_data["source"]
            )
            if source_inferred:
                supplied.add("source")
            inactive_at = clean_import_text(row.get("inactive_at"))
            if inactive_at and not is_iso_timestamp(inactive_at):
                # "false" or "no" would otherwise create a hidden row with no
                # deactivated event. Checked on every row, as the macOS import does.
                row_error(f"Row {index}: inactive_at must be an ISO date or timestamp (YYYY-MM-DD or YYYY-MM-DDTHH:MM:SS+05:30).")
                continue
            if existing is not None:
                inactive_at = None
            if inactive_at:
                # A created row keeps the inactivity it was exported with, as the
                # macOS import does; updates never change inactivity.
                candidate_data = {**candidate_data, "inactive_at": inactive_at}
            effective_data = candidate_data if existing is None else data
            for field, value in candidate_data.items():
                before = existing.get(field) if existing else None
                if field in supplied and before != value:
                    changes[field] = {
                        "before": before,
                        "after": value,
                        "replacement_required": existing is not None and before not in (None, ""),
                    }
                    if field == "source" and source_inferred:
                        changes[field]["depends_on"] = "jd_url"
                    candidates[field] = value
            # A status past Saved dates an undated application today, as every
            # other status change does; shown here so the commit applies only
            # what was previewed, and only if the status change is approved.
            if (
                existing is not None
                and "status" in changes
                and candidate_data["status"] != "saved"
                and not existing.get("applied_date")
                and not candidate_data.get("applied_date")
            ):
                today = ist_today().isoformat()
                changes["applied_date"] = {"before": existing.get("applied_date"), "after": today, "replacement_required": False, "depends_on": "status"}
                candidates["applied_date"] = today
            preview["rows"].append({
                "row": index,
                "action": "update" if existing else "create",
                "id": existing["id"] if existing else None,
                "company": effective_data["company"],
                "role_title": effective_data["role_title"],
                "status": effective_data["status"],
                "changes": changes,
                "candidates": candidates,
                # This is the exact normalized payload approved by the user.
                "data": effective_data,
            })
            if existing:
                preview["snapshots"][str(existing["id"])] = {
                    field: existing[field] for field in APPLICATION_FIELDS
                    if field not in {"id", "created_at", "updated_at"}
                }
    return preview


IMPORT_RESULT_KEYS = ("created", "updated", "skipped", "errors", "not_applied")


def commit_import_change_set(rows: list[dict[str, Any]], snapshots: dict[str, dict[str, Any]], *, replace_fields_by_row: dict[int, set[str]] | None = None, skipped_rows: set[int] | None = None, operation_token: str | None = None, error_rows: int = 0) -> dict[str, Any]:
    """Apply the exact rows shown in an import preview in one write transaction.

    The summary counts rows the user skipped separately from rows the preview
    rejected with errors (error_rows), and lists proposed changes that were not
    applied because the value they were derived from was declined.
    """
    summary: dict[str, Any] = {"created": 0, "updated": 0, "skipped": 0, "errors": error_rows, "not_applied": []}
    replacements = replace_fields_by_row or {}
    skipped = skipped_rows or set()
    with closing(get_connection()) as conn:
        try:
            conn.execute("BEGIN IMMEDIATE")
            if operation_token:
                operation = conn.execute("select status, result_json from import_operations where token = ?", (operation_token,)).fetchone()
                if not operation or operation["status"] != "pending":
                    if operation and operation["status"] == "completed" and operation["result_json"]:
                        conn.rollback()
                        return {**json.loads(operation["result_json"]), "already_completed": True}
                    raise ValueError("Import preview expired or was cancelled; upload the file again.")
            active_ids = {str(item["id"]) for item in rows if int(item["row"]) not in skipped and item.get("id") is not None}
            for raw_id, snapshot in snapshots.items():
                if raw_id not in active_ids:
                    continue
                current = conn.execute("select * from applications where id = ?", (int(raw_id),)).fetchone()
                if not current or any(current[field] != value for field, value in snapshot.items()):
                    raise ValueError("An application changed after this preview; upload the file again.")

            for item in rows:
                if int(item["row"]) in skipped:
                    summary["skipped"] += 1
                    continue
                data = dict(item["data"])
                if item["action"] == "update":
                    current = conn.execute("select * from applications where id = ?", (int(item["id"]),)).fetchone()
                    if not current:
                        raise ValueError("An application changed after this preview; upload the file again.")
                    # Replacement approval is limited to fields actually shown in the preview.
                    approved = replacements.get(int(item["row"]), set())
                    changes = item.get("changes", {})
                    for field, change in changes.items():
                        parent = changes.get(change.get("depends_on") or "")
                        if parent and parent.get("replacement_required") and change["depends_on"] not in approved:
                            # Derived from a replacement the user declined (source
                            # inferred from a declined URL): keep the stored value.
                            data[field] = current[field]
                            if field in approved or not change.get("replacement_required"):
                                summary["not_applied"].append(
                                    f"Row {item['row']}: {field} kept as {current[field] or 'empty'} because the {change['depends_on']} replacement it was inferred from was declined."
                                )
                        elif change.get("replacement_required") and field in approved:
                            if field not in item.get("candidates", {}):
                                raise ValueError(f"Row {item['row']}: unauthorized replacement field.")
                            data[field] = item["candidates"][field]
                        elif change.get("replacement_required"):
                            data[field] = current[field]
                        elif field in item.get("candidates", {}):
                            data[field] = item["candidates"][field]
                    data, errors = normalize_application_form(data, infer_source=False)
                    if errors:
                        raise ValueError(f"Row {item['row']}: {' '.join(errors)}")
                    if all(current[field] == value for field, value in data.items()):
                        # Nothing to write: leave updated_at and revision alone, as the macOS import does.
                        summary["skipped"] += 1
                        continue
                    _update_application_with_conn(conn, int(item["id"]), data)
                    summary["updated"] += 1
                else:
                    # A create preview must remain a create; never re-match it to a later row.
                    if item.get("id") is not None:
                        raise ValueError("Import preview contains an invalid create target.")
                    candidate = conn.execute(
                        "select id from applications where lower(company)=lower(?) and lower(role_title)=lower(?) limit 1",
                        (data.get("company"), data.get("role_title")),
                    ).fetchone()
                    if candidate:
                        raise ValueError("An application changed after this preview; upload the file again.")
                    application_id = _create_application_with_conn(conn, data)
                    if data.get("inactive_at"):
                        # Arrives inactive: say so in its history, as the macOS import does.
                        _create_application_event(conn, application_id, "deactivated", occurred_at=data["inactive_at"])
                    summary["created"] += 1
            if operation_token:
                result_json = json.dumps({key: summary[key] for key in IMPORT_RESULT_KEYS})
                updated = conn.execute(
                    "update import_operations set status = 'completed', result_json = ?, completed_at = ? where token = ? and status = 'pending'",
                    (result_json, ist_now_iso(), operation_token),
                )
                if updated.rowcount != 1:
                    raise ValueError("Import operation was already completed or cancelled.")
            conn.commit()
        except Exception:
            conn.rollback()
            raise
    return summary


def _fill_applied_date(existing, values: dict[str, Any]) -> None:
    """A status change to anything but saved dates an undated application today.

    An applied date that is already set is never replaced.
    """
    status = values.get("status")
    if status is None or status == "saved" or status == existing["status"]:
        return
    current = values["applied_date"] if "applied_date" in values else existing["applied_date"]
    if not current:
        values["applied_date"] = ist_today().isoformat()


def _update_application_with_conn(conn, application_id: int, data: dict[str, Any], *, expected_revision: int | None = None, fill_applied_date: bool = False) -> None:
    allowed_columns = {
        field for field in APPLICATION_FIELDS if field not in ("id", "created_at")
    }
    unexpected_columns = set(data) - allowed_columns
    if unexpected_columns:
        raise ValueError(
            f"Unsupported application fields: {', '.join(sorted(unexpected_columns))}."
        )
    existing = conn.execute(
            "select * from applications where id = ?", (application_id,)
        ).fetchone()
    if not existing:
        raise ValueError(f"Application {application_id} does not exist.")
    values = {**data, "updated_at": ist_now_iso()}
    if fill_applied_date:
        _fill_applied_date(existing, values)
    columns = [field for field in values.keys() if field != "created_at"]
    assignments = ", ".join(f"{column} = ?" for column in columns)
    where = "id = ?"
    params = [values[column] for column in columns] + [application_id]
    if expected_revision is not None:
        where += " and revision = ?"
        params.append(expected_revision)
    cursor = conn.execute(
            f"update applications set {assignments}, revision = revision + 1 where {where}",
            params,
        )
    if expected_revision is not None and cursor.rowcount == 0:
        raise ApplicationConflictError(STALE_EDIT_MESSAGE)
    ensure_one_row(cursor, "Application", application_id)
    _log_application_changes(conn, application_id, dict(existing), values)


def update_application(application_id: int, data: dict[str, Any], *, expected_revision: int | None = None) -> None:
    """Update fields; with expected_revision, refuse when the row changed since it was loaded."""
    with closing(get_connection()) as conn:
        try:
            # Read the current row inside the write lock so the logged
            # from_status is the value actually replaced.
            conn.execute("BEGIN IMMEDIATE")
            _update_application_with_conn(conn, application_id, data, expected_revision=expected_revision, fill_applied_date=True)
            conn.commit()
        except Exception:
            conn.rollback()
            raise


def delete_application(application_id: int) -> None:
    with closing(get_connection()) as conn:
        conn.execute("BEGIN IMMEDIATE")
        row = conn.execute("select * from applications where id = ?", (application_id,)).fetchone()
        if not row:
            raise ValueError(f"Application {application_id} does not exist.")
        if row["inactive_at"]:
            return
        now = ist_now_iso()
        cursor = conn.execute("update applications set inactive_at = ?, updated_at = ?, revision = revision + 1 where id = ?", (now, now, application_id))
        try:
            ensure_one_row(cursor, "Application", application_id)
        except ValueError:
            conn.rollback()
            raise
        _create_application_event(conn, application_id, "deactivated")
        conn.commit()


def reactivate_application(application_id: int) -> None:
    with closing(get_connection()) as conn:
        conn.execute("BEGIN IMMEDIATE")
        row = conn.execute("select inactive_at from applications where id = ?", (application_id,)).fetchone()
        if not row:
            raise ValueError(f"Application {application_id} does not exist.")
        if row["inactive_at"]:
            conn.execute("update applications set inactive_at = null, updated_at = ?, revision = revision + 1 where id = ?", (ist_now_iso(), application_id))
            _create_application_event(conn, application_id, "reactivated")
            conn.commit()


def reactivate_application_image(image_id: int) -> None:
    with closing(get_connection()) as conn:
        row = conn.execute("select application_id, original_filename, inactive_at from application_images where id = ?", (image_id,)).fetchone()
        if not row:
            raise ValueError(f"Application image {image_id} does not exist.")
        if row["inactive_at"]:
            conn.execute("update application_images set inactive_at = null where id = ?", (image_id,))
            _create_application_event(conn, row["application_id"], "image_reactivated", note=row["original_filename"], metadata={"image_id": image_id})
            _touch_application(conn, row["application_id"])
            conn.commit()


def bulk_update_application_fields(application_ids: list[int], data: dict[str, str]) -> None:
    allowed_fields = {"status", "source", "work_mode"}
    unexpected_fields = set(data) - allowed_fields
    if unexpected_fields:
        raise ValueError(
            f"Unsupported bulk fields: {', '.join(sorted(unexpected_fields))}."
        )
    updates = {field: value for field, value in data.items() if value}
    if not updates:
        raise ValueError("Choose at least one field to update.")
    if not application_ids:
        raise ValueError("Select at least one application.")
    if "status" in updates and updates["status"] not in STATUSES:
        raise ValueError("Status is invalid.")
    if "source" in updates and updates["source"] not in SOURCES:
        raise ValueError("Source is invalid.")
    if "work_mode" in updates and updates["work_mode"] not in WORK_MODES:
        raise ValueError("Work mode is invalid.")

    ids = list(dict.fromkeys(application_ids))
    with closing(get_connection()) as conn:
        conn.execute("BEGIN IMMEDIATE")
        rows = conn.execute(f"select * from applications where id in ({', '.join('?' for _ in ids)})", ids).fetchall()
        existing_ids = {row["id"] for row in rows}
        missing_ids = set(ids) - existing_ids
        if missing_ids:
            raise ValueError(f"Application {min(missing_ids)} does not exist.")
        for application_id in ids:
            existing = next(row for row in rows if row["id"] == application_id)
            changes = {field: value for field, value in updates.items() if existing[field] != value}
            if not changes:
                # Already has these values: leave updated_at and revision alone.
                continue
            _fill_applied_date(existing, changes)
            assignments = ", ".join(f"{field} = ?" for field in changes)
            cursor = conn.execute(
                f"update applications set {assignments}, updated_at = ?, revision = revision + 1 where id = ?",
                [*changes.values(), ist_now_iso(), application_id],
            )
            ensure_one_row(cursor, "Application", application_id)
            _log_application_changes(conn, application_id, dict(existing), changes)
        conn.commit()


def find_duplicate_candidate(company: str, role_title: str) -> dict[str, Any] | None:
    """Return the first existing application with a matching company+role, or None."""
    if not company or not role_title:
        return None
    with closing(get_connection()) as conn:
        row = conn.execute(
            "select * from applications where inactive_at is null and lower(company)=lower(?) and lower(role_title)=lower(?) limit 1",
            (company, role_title),
        ).fetchone()
    return dict(row) if row else None


def get_application(application_id: int) -> dict[str, Any] | None:
    with closing(get_connection()) as conn:
        row = conn.execute(
            "select * from applications where id = ?", (application_id,)
        ).fetchone()
    return dict(row) if row else None


def list_applications(
    search: str | None = None,
    status: str | None = None,
    source: str | None = None,
    work_mode: str | None = None,
    sort: str = "applied_status_updated",
    visibility: str = "active",
) -> list[dict[str, Any]]:
    sort_columns = {
        "applied_status_updated": "applied_date desc, status collate nocase asc, updated_at asc, id desc",
        "updated_desc": "updated_at desc, id desc",
        "applied_desc": "applied_date desc, updated_at desc, id desc",
        "company_asc": "company collate nocase asc, role_title collate nocase asc, id desc",
        "location_asc": "location collate nocase asc, company collate nocase asc, id desc",
        "status_asc": "status collate nocase asc, updated_at desc, id desc",
    }
    order_by = sort_columns.get(sort, sort_columns["applied_status_updated"])
    clauses: list[str] = []
    params: list[Any] = []
    if search:
        clauses.append(
            "(company like ? escape '\\' or role_title like ? escape '\\' or location like ? escape '\\')"
        )
        escaped = search.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
        token = f"%{escaped}%"
        params.extend([token, token, token])
    if status:
        clauses.append("status = ?")
        params.append(status)
    if source:
        clauses.append("source = ?")
        params.append(source)
    if work_mode:
        clauses.append("work_mode = ?")
        params.append(work_mode)
    if visibility == "active":
        clauses.append("inactive_at is null")
    elif visibility == "inactive":
        clauses.append("inactive_at is not null")
    where = f"where {' and '.join(clauses)}" if clauses else ""
    with closing(get_connection()) as conn:
        rows = conn.execute(
            f"select * from applications {where} order by {order_by}", params
        ).fetchall()
    return [dict(row) for row in rows]


def _count_value(
    conn,
    column: str,
    *,
    exclude_freelance: bool = False,
    exclude_unknown: bool = False,
) -> list[dict[str, Any]]:
    if column not in {"status", "source", "location", "work_mode"}:
        raise ValueError("Unsupported breakdown column.")
    label = f"coalesce(nullif({column}, ''), 'unset')"
    clauses = ["inactive_at is null"]
    if exclude_freelance:
        clauses.append("coalesce(work_mode, '') != 'freelance'")
    if exclude_unknown:
        clauses.append(f"nullif({column}, '') is not null and lower({column}) != 'unknown'")
    where = f"where {' and '.join(clauses)}" if clauses else ""
    rows = conn.execute(
        f"select {label} as label, count(*) as count from applications {where} group by label order by count desc, label"
    ).fetchall()
    return [dict(row) for row in rows]


WEEKLY_TARGET_RANGE = (1, 1000)


def _stored_weekly_target(conn) -> int | None:
    row = conn.execute("select value from app_metadata where key = 'weekly_target'").fetchone()
    if row is None:
        return None
    try:
        value = int(row[0])
    except (TypeError, ValueError):
        return None
    low, high = WEEKLY_TARGET_RANGE
    return value if low <= value <= high else None


def weekly_target() -> int:
    """The target saved in Settings, or the WEEKLY_TARGET default when none is saved."""
    with closing(get_connection()) as conn:
        stored = _stored_weekly_target(conn)
    return stored if stored is not None else _weekly_target()


def set_weekly_target(value: Any) -> int:
    low, high = WEEKLY_TARGET_RANGE
    text = clean_text(value) or ""
    if not re.fullmatch(r"\d{1,4}", text) or not low <= int(text) <= high:
        raise ValueError(f"Weekly target must be a whole number from {low} to {high}.")
    target = int(text)
    with closing(get_connection()) as conn:
        conn.execute(
            """
            insert into app_metadata (key, value, updated_at) values ('weekly_target', ?, ?)
            on conflict(key) do update set value = excluded.value, updated_at = excluded.updated_at
            """,
            (str(target), ist_now_iso()),
        )
        conn.commit()
    return target


def dashboard_metrics(today: date | None = None) -> dict[str, Any]:
    today = today or ist_today()
    week_start, week_end = week_bounds(today)
    closed_placeholders = ", ".join("?" for _ in CLOSED_STATUSES)
    interviewing_placeholders = ", ".join("?" for _ in INTERVIEWING_STATUSES)
    with closing(get_connection()) as conn:
        headline = conn.execute(
            f"""
            select
                count(*) as total,
                coalesce(sum(case when applied_date between ? and ? then 1 else 0 end), 0) as submitted,
                coalesce(sum(case when status not in ({closed_placeholders}) then 1 else 0 end), 0) as active,
                coalesce(sum(case when status != 'saved' then 1 else 0 end), 0) as applied,
                coalesce(sum(case when status in ({interviewing_placeholders}) then 1 else 0 end), 0) as interviewing,
                coalesce(sum(case when status = 'rejected' then 1 else 0 end), 0) as rejected,
                coalesce(sum(case when status = 'closed' then 1 else 0 end), 0) as closed
            from applications
            where inactive_at is null and coalesce(work_mode, '') != 'freelance'
            """,
            [week_start.isoformat(), week_end.isoformat(), *CLOSED_STATUSES, *INTERVIEWING_STATUSES],
        ).fetchone()
        breakdowns = {
            "status_breakdown": _count_value(
                conn, "status", exclude_freelance=True, exclude_unknown=True
            ),
            "source_breakdown": _count_value(
                conn, "source", exclude_freelance=True, exclude_unknown=True
            ),
            "location_breakdown": _count_value(
                conn, "location", exclude_freelance=True, exclude_unknown=True
            ),
            "work_mode_breakdown": _count_value(
                conn, "work_mode", exclude_freelance=True, exclude_unknown=True
            ),
        }
    target = weekly_target()
    return {
        "submitted_this_week": headline["submitted"],
        "weekly_target": target,
        "remaining_this_week": max(target - headline["submitted"], 0),
        "total_applications": headline["total"],
        "active_applications": headline["active"],
        "applied_applications": headline["applied"],
        "interviewing_applications": headline["interviewing"],
        "weekly_progress_percent": min(100, round(headline["submitted"] * 100 / target)),
        "rejected_applications": headline["rejected"],
        "closed_applications": headline["closed"],
        "week_start": week_start.isoformat(),
        "week_end": week_end.isoformat(),
        **breakdowns,
    }


def all_applications() -> list[dict[str, Any]]:
    with closing(get_connection()) as conn:
        rows = conn.execute(
            "select * from applications order by updated_at desc, id desc"
        ).fetchall()
    return [dict(row) for row in rows]


INTERVIEWING_STATUSES = ("hr_screen", "tech_round", "final_round")


def stats_for_api() -> dict[str, Any]:
    """Compact counters for GET /stats."""
    week_start, week_end = week_bounds(ist_today())
    interviewing_placeholders = ", ".join("?" for _ in INTERVIEWING_STATUSES)
    closed_placeholders = ", ".join("?" for _ in CLOSED_STATUSES)
    with closing(get_connection()) as conn:
        stats = conn.execute(
            f"""
            select
                count(*) as total,
                coalesce(sum(case when status != 'saved' then 1 else 0 end), 0) as applied,
                coalesce(sum(case when status in ({interviewing_placeholders}) then 1 else 0 end), 0) as interviewing,
                coalesce(sum(case when status not in ({closed_placeholders}) then 1 else 0 end), 0) as active,
                coalesce(sum(case when applied_date between ? and ? then 1 else 0 end), 0) as submitted
            from applications
            where inactive_at is null and coalesce(work_mode, '') != 'freelance'
            """,
            [
                *INTERVIEWING_STATUSES,
                *CLOSED_STATUSES,
                week_start.isoformat(),
                week_end.isoformat(),
            ],
        ).fetchone()
    return {
        "applied": stats["applied"],
        "interviewing": stats["interviewing"],
        "active": stats["active"],
        "total": stats["total"],
        "submitted_this_week": stats["submitted"],
        "weekly_target": weekly_target(),
    }


def duplicate_application_template(source_id: int) -> tuple[dict[str, Any], dict[str, Any]] | None:
    """Return (form values, duplicate_from metadata) for a new application."""
    source = get_application(source_id)
    if not source:
        return None
    application = {
        field: source.get(field)
        for field in APPLICATION_FIELDS
        if field not in ("id", "created_at", "updated_at", "inactive_at")
    }
    application["company"] = ""
    application["jd_url"] = ""
    duplicate_from = {
        "id": source["id"],
        "company": source["company"],
        "role_title": source["role_title"],
    }
    return application, duplicate_from


def latest_application() -> dict[str, Any] | None:
    with closing(get_connection()) as conn:
        row = conn.execute(
            "select * from applications where inactive_at is null order by updated_at desc, id desc limit 1"
        ).fetchone()
    return dict(row) if row else None


def latest_applications(limit: int = 10) -> list[dict[str, Any]]:
    limit = max(1, min(int(limit), 50))
    closed_placeholders = ", ".join("?" for _ in CLOSED_STATUSES)
    with closing(get_connection()) as conn:
        rows = conn.execute(
            f"select * from applications where inactive_at is null and status not in ({closed_placeholders}) order by updated_at desc, id desc limit ?",
            [*CLOSED_STATUSES, limit],
        ).fetchall()
    return [dict(row) for row in rows]


def duplicate_last_url() -> str | None:
    latest = latest_application()
    if not latest:
        return None
    return f"/applications/{latest['id']}/duplicate"
