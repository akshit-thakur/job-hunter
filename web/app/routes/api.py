"""JSON endpoints for scripts: /stats, POST /applications and screenshot capture."""

from __future__ import annotations

from typing import Any
from urllib.parse import urlsplit

from fastapi import APIRouter, HTTPException, File, Form, UploadFile
from pydantic import BaseModel, Field, field_validator

from app.models import STATUSES
from app.queries import create_application, ist_today, normalize_application_form, stats_for_api
from app.routes import applications as attachments


router = APIRouter(tags=["api"])


@router.post("/applications/capture", status_code=201)
async def capture_application(
    url: str = Form(...),
    image: UploadFile = File(...),
    company: str = Form(""),
    role: str = Form(""),
    notes: str = Form(""),
    source: str = Form(""),
    work_mode: str = Form(""),
):
    """Save visual evidence and a link for later manual review.

    source and work_mode are optional; an omitted source (or "other") is
    inferred from the URL, and unknown values are rejected with 422.
    """
    url = url.strip()
    try:
        parsed = urlsplit(url)
        valid_url = parsed.scheme in {"http", "https"} and bool(parsed.hostname)
    except ValueError:
        valid_url = False
    if not valid_url:
        raise HTTPException(status_code=422, detail="Enter a valid HTTP or HTTPS job link.")
    prepared = await attachments._prepare_application_images([image])
    if not prepared:
        raise HTTPException(status_code=422, detail="A screenshot is required.")
    data, errors = normalize_application_form({
        "company": company.strip() or "Needs review",
        "role_title": role.strip() or "Needs review",
        "jd_url": url,
        "status": "applied",
        "applied_date": ist_today().isoformat(),
        "notes": notes,
        "source": source.strip() or "other",
        "work_mode": work_mode.strip() or "unknown",
    })
    if errors:
        raise HTTPException(status_code=422, detail=errors)
    application_id = attachments.create_application_with_images(data, prepared)
    return {"id": application_id}


class ApplicationCreateRequest(BaseModel):
    """Compact payload for scripts; role and url are role_title and jd_url."""

    company: str = Field(..., min_length=1)
    role: str = Field(..., min_length=1)
    url: str | None = None
    status: str = "applied"
    notes: str | None = None
    job_description: str | None = None
    source: str | None = None
    work_mode: str | None = None
    location: str | None = None

    @field_validator("company", "role", mode="before")
    @classmethod
    def strip_required(cls, value: Any) -> Any:
        if isinstance(value, str):
            return value.strip()
        return value

    @field_validator(
        "url",
        "notes",
        "job_description",
        "source",
        "work_mode",
        "location",
        mode="before",
    )
    @classmethod
    def strip_optional(cls, value: Any) -> Any:
        if isinstance(value, str):
            text = value.strip()
            return text or None
        return value

    @field_validator("status", mode="before")
    @classmethod
    def normalize_status(cls, value: Any) -> Any:
        if value is None or value == "":
            return "applied"
        if isinstance(value, str):
            return value.strip()
        return value


class ApplicationCreateResponse(BaseModel):
    id: int
    company: str
    role: str
    url: str | None
    status: str
    notes: str | None
    job_description: str | None
    source: str
    work_mode: str
    location: str | None


class StatsResponse(BaseModel):
    applied: int
    interviewing: int
    active: int
    total: int
    submitted_this_week: int
    weekly_target: int


@router.get("/stats", response_model=StatsResponse)
def get_stats() -> StatsResponse:
    return StatsResponse(**stats_for_api())


@router.post("/applications", response_model=ApplicationCreateResponse, status_code=201)
def post_application(body: ApplicationCreateRequest) -> ApplicationCreateResponse:
    if body.status not in STATUSES:
        raise HTTPException(status_code=422, detail="Status is invalid.")

    form: dict[str, Any] = {
        "company": body.company,
        "role_title": body.role,
        "jd_url": body.url,
        "status": body.status,
        "notes": body.notes,
        "job_description": body.job_description,
        "work_mode": body.work_mode or "unknown",
        "source": body.source or "other",
        "location": body.location,
        "salary_min": None,
        "salary_max": None,
        "applied_date": ist_today().isoformat() if body.status != "saved" else None,
    }
    data, errors = normalize_application_form(form)
    if errors:
        raise HTTPException(status_code=422, detail=errors)

    application_id = create_application(data)
    return ApplicationCreateResponse(
        id=application_id,
        company=data["company"],
        role=data["role_title"],
        url=data["jd_url"],
        status=data["status"],
        notes=data["notes"],
        job_description=data["job_description"],
        source=data["source"],
        work_mode=data["work_mode"],
        location=data["location"],
    )
