from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse

from app.queries import dashboard_metrics, latest_applications
from app.web import templates


router = APIRouter()


@router.get("/", response_class=HTMLResponse)
def dashboard(request: Request, location_page: int = 1, restored: int | None = None, previous: str = ""):
    metrics = dashboard_metrics()
    location_page = max(1, location_page)
    page_size = 5
    locations = metrics["location_breakdown"]
    page_count = max(1, (len(locations) + page_size - 1) // page_size)
    location_page = min(location_page, page_count)
    start = (location_page - 1) * page_size
    metrics["location_breakdown_page"] = locations[start:start + page_size]
    metrics["location_page"] = location_page
    metrics["location_page_count"] = page_count
    return templates.TemplateResponse(
        request,
        "dashboard.html",
        {
            "metrics": metrics,
            "recent_applications": latest_applications(10),
            "restored": restored,
            "previous_store": previous,
        },
    )
