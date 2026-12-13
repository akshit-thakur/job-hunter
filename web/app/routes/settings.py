from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse, RedirectResponse

from app.backup import data_paths
from app.config import weekly_target as default_weekly_target
from app.queries import WEEKLY_TARGET_RANGE, set_weekly_target, weekly_target
from app.web import templates


router = APIRouter()


def _settings_page(request: Request, *, target, errors=None, saved=False, status_code=200):
    return templates.TemplateResponse(
        request,
        "settings.html",
        {
            "weekly_target": target,
            "default_weekly_target": default_weekly_target(),
            "target_range": WEEKLY_TARGET_RANGE,
            "paths": data_paths(),
            "errors": errors or [],
            "saved": saved,
        },
        status_code=status_code,
    )


@router.get("/settings", response_class=HTMLResponse)
def settings(request: Request, saved: int = 0):
    return _settings_page(request, target=weekly_target(), saved=bool(saved))


@router.post("/settings")
async def save_settings(request: Request):
    form = await request.form()
    value = str(form.get("weekly_target", ""))
    try:
        set_weekly_target(value)
    except ValueError as exc:
        return _settings_page(request, target=value, errors=[str(exc)], status_code=400)
    return RedirectResponse(url="/settings?saved=1", status_code=303)
